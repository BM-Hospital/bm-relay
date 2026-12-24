//! The editor panel: files opened, edited and saved, made, renamed and
//! deleted, as a user does them.
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("../design/tokens.zig");
const state = @import("../app/state.zig");
const ct = @import("changes_test.zig");
const ed = @import("editor.zig");
const App = @import("../app/app.zig").App;

const V = struct {
    a: *App,
    fn view(h: *V, c: *ui.Context) void {
        @import("root.zig").view(h.a, c);
    }
};

fn readBack(gpa: std.mem.Allocator, root: []const u8, rel: []const u8) ![]u8 {
    return @import("../app/files.zig").read(gpa, std.testing.io, root, rel);
}

test "a file opened from the tree, edited and saved; another made, renamed and deleted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "hello\n" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "const a = 1;\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.workspaces.items[0].destroy();
    a.workspaces.items[0] = state.Workspace.create(gpa, root);
    var h: V = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, V.view), .{ .width = 1400, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();

    ed.toggle(a);
    for (0..3) |_| tester.frame();
    try std.testing.expect(tester.containsText("Choose a file to edit"));
    try std.testing.expect(tester.containsText("src"));
    try tester.clickText("README.md");
    for (0..2) |_| tester.frame();
    const e = &a.editor.?;
    try std.testing.expectEqual(@as(usize, 1), e.tabs.items.len);
    try std.testing.expect(tester.containsText("Ln 1, Col 1"));
    tester.typeText("# ");
    for (0..2) |_| tester.frame();
    try std.testing.expect(e.current().?.dirty());
    try std.testing.expect(tester.containsText("Save"));
    _ = tester.shortcut(.{ .key = 's', .cmd = true });
    try std.testing.expect(!e.current().?.dirty());
    {
        const b = try readBack(gpa, root, "README.md");
        defer gpa.free(b);
        try std.testing.expectEqualStrings("# hello\n", b);
    }

    // A new file in src, chosen in the tree.
    e.choose(gpa, "src");
    ed.ask(a, .new_file);
    for (0..2) |_| tester.frame();
    try std.testing.expect(tester.containsText("New file in src"));
    tester.typeText("util.zig");
    tester.key(.enter);
    for (0..2) |_| tester.frame();
    try std.testing.expectEqualStrings("src/util.zig", e.chosen());
    try std.testing.expectEqualStrings("src/util.zig", e.current().?.path);
    try std.testing.expect(tester.containsText("util.zig"));

    // Renamed: its tab follows.
    ed.ask(a, .rename);
    for (0..2) |_| tester.frame();
    e.name.set("");
    tester.typeText("helpers.zig");
    tester.key(.enter);
    for (0..2) |_| tester.frame();
    try std.testing.expectEqualStrings("src/helpers.zig", e.current().?.path);
    try std.testing.expectError(error.NotFound, readBack(gpa, root, "src/util.zig"));

    // Deleted, as the dialog confirms: its tab closes.
    @import("dialogs.zig").ask(a, .delete_file);
    for (0..3) |_| tester.frame();
    try std.testing.expect(tester.containsText("Delete helpers.zig?"));
    try tester.clickText("Delete");
    for (0..3) |_| tester.frame();
    try std.testing.expectError(error.NotFound, readBack(gpa, root, "src/helpers.zig"));
    try std.testing.expectEqual(@as(usize, 1), e.tabs.items.len);

    // An edit not saved: closing asks.
    tester.typeText("x");
    for (0..2) |_| tester.frame();
    try std.testing.expect(e.current().?.dirty());
    ed.toggle(a);
    try std.testing.expect(a.editor != null);
}

fn clickNamed(tester: *ui.Tester, label: []const u8) !void {
    tester.ctx.access.enabled = true;
    defer tester.ctx.access.enabled = false;
    tester.frame();
    var it = tester.ctx.access.described.iterator();
    while (it.next()) |e| if (e.value_ptr.label) |l| if (std.mem.eql(u8, l, label)) {
        const r = tester.ctx.rects.get(e.key_ptr.*) orelse continue;
        tester.click(r.x + r.w / 2, r.y + r.h / 2);
        return;
    };
    return error.NotFound;
}

test "the editor closed from its bar, and the tab shown closed from its strip, draw on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "two\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.workspaces.items[0].destroy();
    a.workspaces.items[0] = state.Workspace.create(gpa, root);
    var h: V = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, V.view), .{ .width = 1400, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();

    // The tab shown closed with its ×: the next shows, or none.
    ed.toggle(a);
    tester.frame();
    ed.openFile(a, "a.txt");
    ed.openFile(a, "b.txt");
    for (0..2) |_| tester.frame();
    try std.testing.expectEqual(@as(usize, 1), a.editor.?.active);
    try clickNamed(&tester, "Close b.txt");
    for (0..2) |_| tester.frame();
    try std.testing.expectEqual(@as(usize, 1), a.editor.?.tabs.items.len);
    try clickNamed(&tester, "Close a.txt");
    for (0..2) |_| tester.frame();
    try std.testing.expectEqual(@as(usize, 0), a.editor.?.tabs.items.len);
    try std.testing.expect(tester.containsText("Choose a file to edit"));

    // Closed from its bar, a file open in it.
    ed.openFile(a, "a.txt");
    for (0..2) |_| tester.frame();
    try clickNamed(&tester, "Close the editor");
    for (0..3) |_| tester.frame();
    try std.testing.expect(a.editor == null);
    // And open again, then closed again with nothing open.
    ed.toggle(a);
    for (0..2) |_| tester.frame();
    try clickNamed(&tester, "Close the editor");
    for (0..2) |_| tester.frame();
    try std.testing.expect(a.editor == null);
}

/// The system's app: the window reads only whether it shows dark (Windows).
var system: @import("myzig").App = undefined;

fn makeApp(gpa: std.mem.Allocator, env: *std.process.Environ.Map) !*App {
    const a = try ct.makeApp(gpa, env);
    if (@hasField(@import("myzig").App, "dark")) system.dark = true;
    a.app = &system;
    return a;
}
