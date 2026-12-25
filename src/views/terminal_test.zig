//! The terminal panel in the whole window: shown with a shell in the
//! folder, typed into, a second one in a tab; its tabs closed with their
//! ×, the panel hidden from its bar and closed with its last tab, each
//! drawn on after. The terminals need Ghostty's library: without it the
//! panel offers to download it, and the tests that run a shell skip.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const terminal = @import("terminal");
const t = @import("../design/tokens.zig");
const state = @import("../app/state.zig");
const terms = @import("../app/terms.zig");
const root = @import("root.zig");
const appearance = @import("../app/appearance.zig");
const ct = @import("changes_test.zig");
const App = @import("../app/app.zig").App;

pub const shot_dir: ?[]const u8 = null;

const Win = struct {
    a: *App,
    fn view(h: *Win, c: *ui.Context) void {
        root.view(h.a, c);
    }
};

var system: myzig.App = undefined;

/// The described control whose label starts with `prefix`, clicked: of
/// several, the rightmost (the last tab's).
fn clickLabel(tester: *ui.Tester, prefix: []const u8) !void {
    tester.ctx.access.enabled = true;
    defer tester.ctx.access.enabled = false;
    tester.frame();
    var best: ?ui.Rect = null;
    var it = tester.ctx.access.described.iterator();
    while (it.next()) |e| if (e.value_ptr.label) |l| if (std.mem.startsWith(u8, l, prefix)) {
        const r = tester.ctx.rects.get(e.key_ptr.*) orelse continue;
        if (best == null or r.x > best.?.x) best = r;
    };
    const r = best orelse return error.NotFound;
    tester.click(r.x + r.w / 2, r.y + r.h / 2);
}

fn frames(tester: *ui.Tester, n: usize) void {
    for (0..n) |_| tester.frame();
}

test "the terminal panel runs a shell in the folder, in tabs closed with their x" {
    terminal.library.load(std.testing.allocator, std.testing.io) catch |err| switch (err) {
        error.GhosttyMissing => return error.SkipZigTest,
        else => return err,
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.app = &system;
    a.workspaces.items[0].destroy();
    a.workspaces.items[0] = state.Workspace.create(gpa, dir);
    appearance.test_dark = true;
    defer appearance.test_dark = null;

    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1400, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    frames(&tester, 2);

    // Shown: a shell in the folder, which takes the keyboard.
    terms.toggle(a);
    frames(&tester, 3);
    try std.testing.expect(a.terms.open);
    try std.testing.expectEqual(@as(usize, 1), a.terms.list.items.len);
    try std.testing.expect(terms.typing(a) or @import("builtin").os.tag == .macos);
    const first = a.terms.list.items[0].term;
    try std.testing.expect(first.view_state.focused);
    // Typed into, it answers. PowerShell draws the line again at each key,
    // so the answer can come after a hundred pieces of output or more.
    var seen = first.waitOutput(0);
    first.send("echo bm-relay-$((40+2))\r");
    var tries: usize = 0;
    while (tries < 1000) : (tries += 1) {
        seen = first.waitOutput(seen);
        const text = first.text(gpa);
        defer gpa.free(text);
        if (std.mem.indexOf(u8, text, "bm-relay-42") != null) break;
    }
    try std.testing.expect(tries < 1000);
    frames(&tester, 2);
    if (shot_dir) |d| {
        var buf: [256]u8 = undefined;
        try tester.screenshot(try std.fmt.bufPrint(&buf, "{s}/terminal_dark.png", .{d}));
    }

    // A second, from the bar's +: in its own tab, shown.
    try clickLabel(&tester, "New terminal");
    frames(&tester, 2);
    try std.testing.expectEqual(@as(usize, 2), a.terms.list.items.len);
    try std.testing.expectEqual(@as(usize, 1), a.terms.active);

    // The tab shown closed with its x: the other shows; drawn on.
    try clickLabel(&tester, "Close ");
    frames(&tester, 2);
    try std.testing.expectEqual(@as(usize, 1), a.terms.list.items.len);
    try std.testing.expect(a.terms.open);

    // Hidden from its bar: the terminal keeps running, shown again as it was.
    try clickLabel(&tester, "Hide the terminal");
    frames(&tester, 2);
    try std.testing.expect(!a.terms.open);
    try std.testing.expect(!terms.typing(a));
    try std.testing.expectEqual(@as(usize, 1), a.terms.list.items.len);
    terms.toggle(a);
    frames(&tester, 2);
    try std.testing.expect(a.terms.open);
    try std.testing.expectEqual(first, a.terms.list.items[0].term);

    // Its last tab closed: the panel closes with it; drawn on.
    try clickLabel(&tester, "Close ");
    frames(&tester, 3);
    try std.testing.expect(!a.terms.open);
    try std.testing.expectEqual(@as(usize, 0), a.terms.list.items.len);
}

test "without Ghostty's library the panel offers to download it" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.app = &system;
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1200, .height = 800, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    a.terms.open = true;
    a.terms.library = .missing;
    frames(&tester, 2);
    try std.testing.expect(tester.containsText("The terminal runs on Ghostty's emulator"));
    try std.testing.expect(tester.containsText("Download"));
    // Hidden from its bar while it asks: drawn on.
    try clickLabel(&tester, "Hide the terminal");
    frames(&tester, 2);
    try std.testing.expect(!a.terms.open);
}

test "Settings → Terminal chooses the shell new terminals and agents' commands run" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.app = &system;
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1200, .height = 900, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    @import("settings/settings.zig").openAt(a, .terminal);
    frames(&tester, 2);
    // Auto at first: the user's own shell.
    try std.testing.expect(tester.containsText("Auto: $SHELL"));
    try std.testing.expectEqualStrings("", a.store.data.shell);
    // sh, on every Linux and macOS, chosen by its row.
    const sh = tester.findText("sh") orelse return error.NotFound;
    tester.click(sh.x + sh.w / 2, sh.y + sh.h / 2);
    frames(&tester, 2);
    try std.testing.expectEqualStrings("sh", a.store.data.shell);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const shells = @import("../app/shells.zig");
    try std.testing.expect(std.mem.endsWith(u8, shells.interactive(a, ar)[0], "/sh"));
    const line = shells.commandLine(a, ar, "echo hi");
    try std.testing.expect(std.mem.endsWith(u8, line[0], "/sh"));
    try std.testing.expectEqualStrings("echo hi", line[2]);
    // Back to Auto.
    const auto = tester.findText("Auto: $SHELL") orelse return error.NotFound;
    tester.click(auto.x + auto.w / 2, auto.y + auto.h / 2);
    frames(&tester, 2);
    try std.testing.expectEqualStrings("", a.store.data.shell);
}

test "on Windows each shell installed answers, and one closed as it starts does not hold the window" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    terminal.library.load(std.testing.allocator, std.testing.io) catch |err| switch (err) {
        error.GhosttyMissing => return error.SkipZigTest,
        else => return err,
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const shells = @import("../app/shells.zig");
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    // This machine's own shells.
    for ([_][]const u8{ "PATH", "ProgramFiles", "LOCALAPPDATA", "USERPROFILE", "SystemRoot", "ComSpec" }) |name| {
        const v = (try terminal.library.env(gpa, name)) orelse continue;
        defer gpa.free(v);
        try env.put(name, v);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.app = &system;
    a.workspaces.items[0].destroy();
    a.workspaces.items[0] = state.Workspace.create(gpa, dir);
    appearance.test_dark = true;
    defer appearance.test_dark = null;
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1400, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();

    for (shells.choices) |ch| {
        // WSL may be there with no Linux in it.
        if (ch.kind == .wsl or shells.pathOf(a, ch.id) == null) continue;
        a.store.data.shell = ch.id;
        terms.newTerminal(a);
        frames(&tester, 3);
        const term = a.terms.current().?.term;
        var seen = term.waitOutput(0);
        // What is typed never holds the answer itself.
        term.send(if (ch.kind == .cmd) "echo bm-relay-^4^2\r" else "echo bm-relay-$((40+2))\r");
        var tries: usize = 0;
        while (tries < 1000) : (tries += 1) {
            seen = term.waitOutput(seen);
            const text = term.text(gpa);
            defer gpa.free(text);
            if (std.mem.indexOf(u8, text, "bm-relay-42") != null) break;
        }
        try std.testing.expect(tries < 1000);
        terms.close(a, a.terms.active);
        frames(&tester, 2);
        // Closed while it starts, at once and a little later.
        for ([_]u32{ 0, 30, 150, 400 }) |ms| {
            terms.newTerminal(a);
            frames(&tester, 3);
            if (ms > 0) try io.sleep(.fromMilliseconds(ms), .awake);
            terms.close(a, a.terms.active);
            frames(&tester, 2);
        }
        try std.testing.expectEqual(@as(usize, 0), a.terms.list.items.len);
    }
    a.store.data.shell = "";
}
