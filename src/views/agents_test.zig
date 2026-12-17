//! A subagent watched beside the session: its step opens the panel, which
//! shows its task, its log as it grows, and its report; the pill under the
//! thread opens the list of them all, those at work first.
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("../design/tokens.zig");
const thread = @import("thread.zig");
const agents = @import("agents.zig");
const state = @import("../app/state.zig");
const proto = @import("../acp/proto.zig");
const ct = @import("changes_test.zig");
const App = @import("../app/app.zig").App;

pub const shot_dir: ?[]const u8 = null;

const TH = struct {
    a: *App,
    s: *state.Session,
    fn view(h: *TH, c: *ui.Context) void {
        ui.themes.apply(c, t.theme());
        const row = ui.div(c).row().sizeFull().bg(t.background_100).gap(8);
        defer row.end();
        {
            const main = ui.div(c).column().grow().hFull();
            defer main.end();
            thread.draw(h.a, c, h.s);
        }
        if (agents.shown(h.a) != null) {
            const p = ui.div(c).column().w(420).hFull().border(t.alpha_200);
            defer p.end();
            agents.draw(h.a, c);
        }
    }
};

fn task(ar: std.mem.Allocator, kind: []const u8, what: []const u8) !std.json.Value {
    const text = try std.fmt.allocPrint(ar, "{{\"subagent_type\":\"{s}\",\"description\":\"{s}\"}}", .{ kind, what });
    return std.json.parseFromSliceLeaky(std.json.Value, ar, text, .{});
}

test "a subagent's step opens a panel that follows its work" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const s = state.Session.create(gpa, 1, "x");
    defer s.destroy();
    a.active = s;
    defer a.active = null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const th = &s.thread;
    _ = th.begin("review the store rename", 0);
    th.apply(.{ .text = "I'll hand the review to two agents." }, 0);
    th.apply(.{ .tool_call = .{ .id = "t1", .name = "Task", .kind = "think", .status = "in_progress", .input = try task(ar, "review-pr", "Review the rename of SessionStore.load to restore") } }, 0);
    th.apply(.{ .tool_call = .{ .id = "t2", .name = "Task", .kind = "think", .status = "in_progress", .input = try task(ar, "docs-sync", "Update docs/sessions.md") } }, 0);
    th.applyUnder("t1", .{ .tool_call = .{ .id = "r1", .name = "Read", .kind = "read", .status = "completed", .title = "Read crates/session/src/store.rs", .output = "```\nfn restore() {}\n```" } }, 1);
    th.applyUnder("t1", .{ .tool_call = .{ .id = "g1", .name = "Grep", .kind = "search", .status = "completed", .title = "SessionStore::load", .output = "No matches found" } }, 1);
    th.applyUnder("t1", .{ .text = "The rename is complete." }, 1);
    th.applyUnder("t2", .{ .tool_call = .{ .id = "e1", .name = "Edit", .kind = "edit", .status = "completed", .diff = .{ .path = "docs/sessions.md", .old = "`SessionStore::load` rebuilds the list.\n", .new = "`SessionStore::restore` rebuilds the list.\n" } } }, 1);

    var h: TH = .{ .a = a, .s = s };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, TH.view), .{ .width = 1100, .height = 640, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..3) |_| tester.frame();
    try std.testing.expect(a.watch == null);
    try std.testing.expect(tester.containsText("2 subagents working"));
    // The subagent's step, pressed: the panel opens on it.
    try tester.clickText("review-pr");
    for (0..3) |_| tester.frame();
    try std.testing.expect(agents.target(a) != null);
    try std.testing.expect(tester.containsText("Review the rename of SessionStore.load to restore"));
    // Its reads and searches fold into a sentence, as the turn's own do.
    try std.testing.expect(tester.containsText("searched for 1 pattern"));
    try std.testing.expect(tester.containsText("Working"));
    // It goes on: the panel shows the new step as it comes.
    th.applyUnder("t1", .{ .tool_call = .{ .id = "b1", .name = "Bash", .kind = "execute", .status = "completed", .input = try std.json.parseFromSliceLeaky(std.json.Value, ar, "{\"command\":\"cargo test -p session\"}", .{}), .output = "test result: ok. 12 passed" } }, 2);
    th.apply(.{ .tool_change = .{ .id = "t1", .status = "completed", .output = "Looks right: no caller of load is left." } }, 3);
    for (0..3) |_| tester.frame();
    try std.testing.expect(tester.containsText("cargo test -p session"));
    try std.testing.expect(tester.containsText("Report"));
    try std.testing.expect(tester.containsText("Done"));
    if (shot_dir) |d| try tester.screenshot(try std.fmt.allocPrint(ar, "{s}/agent_panel.png", .{d}));
    // The pill counts what still works, and opens the list: at work
    // first, the finished under.
    try tester.clickText("1 subagent working");
    for (0..3) |_| tester.frame();
    try std.testing.expect(agents.shown(a) != null and agents.target(a) == null);
    try std.testing.expect(tester.containsText("Subagents"));
    try std.testing.expect(tester.containsText("Finished 1"));
    try std.testing.expect(tester.containsText("Update docs/sessions.md"));
    if (shot_dir) |d| try tester.screenshot(try std.fmt.allocPrint(ar, "{s}/agent_list.png", .{d}));
    // A row opens its subagent; the pill again, while the list shows, shuts it.
    try tester.clickText("Update docs/sessions.md");
    for (0..3) |_| tester.frame();
    try std.testing.expectEqualStrings("t2", a.watch.?.id());
    try tester.clickText("1 subagent working");
    for (0..3) |_| tester.frame();
    try std.testing.expect(agents.target(a) == null);
    try tester.clickText("1 subagent working");
    tester.frame();
    try std.testing.expect(a.watch == null);
    try tester.clickText("1 subagent working");
    tester.frame();
    agents.close(a);
    tester.frame();
    try std.testing.expect(a.watch == null);
    try std.testing.expect(!tester.containsText("Report"));
}
