//! The whole window as it looks: folders in the sidebar with sessions in
//! each state (waiting on the user, working, finished unseen, stopped,
//! idle) and one open. Set `shot_dir` to write pictures of it.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const t = @import("../design/tokens.zig");
const state = @import("../app/state.zig");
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

fn session(a: *App, w: *state.Workspace, key: u64, prompt: []const u8, ago_min: i64) *state.Session {
    const s = state.Session.create(a.gpa, key, "claude");
    s.loaded = true;
    _ = s.thread.begin(prompt, 0);
    s.thread.apply(.{ .text = "Done: the change is in, and the tests pass." }, 0);
    s.thread.finish(.{ .stop = "end_turn" }, 1);
    s.updated = a.now() - ago_min * 60 * 1000;
    w.sessions.append(a.gpa, s) catch unreachable;
    return s;
}

fn waitOn(s: *state.Session) void {
    const p = s.gpa.create(state.Pending) catch unreachable;
    p.* = .{
        .arena = .init(s.gpa),
        .request = .null,
        .tool = .{ .id = "p1", .name = "Bash", .title = "rm -rf build", .kind = "execute", .status = "pending", .input = null },
        .options = &.{},
        .preview = null,
    };
    s.permission = p;
}

test "the window: sidebar marks for each state, rows found by what needs the user" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    if (@hasField(myzig.App, "dark")) system.dark = true;
    a.app = &system;
    a.store.data.sidebar_width = 268;
    try a.workspaces.append(gpa, state.Workspace.create(gpa, "/work/api"));

    const demo = a.workspaces.items[0];
    const api = a.workspaces.items[1];
    const open = session(a, demo, 1, "Sidebar like Herdr: status marks and quieter lines", 2);
    _ = session(a, demo, 2, "Fix editor crash", 30);
    const done = session(a, demo, 3, "Bench code blocks", 50);
    done.unseen = true;
    const run = session(a, demo, 4, "Refresh the model list from the installed CLI", 90);
    _ = run.thread.begin("and the Windows build too", 0);
    const ask = session(a, api, 5, "Remove build dir", 200);
    waitOn(ask);
    const stopped = session(a, api, 6, "Migrate the store to the new schema", 60 * 26);
    _ = stopped.thread.begin("go on", 0);
    stopped.thread.finish(.{ .err = "The agent exited." }, 2);
    _ = session(a, api, 7, "Paginate sessions", 60 * 50);

    // Shown as select does, without starting its agent.
    a.active = open;
    a.page = .session;

    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1400, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    appearance.test_dark = true;
    defer appearance.test_dark = null;
    for (0..4) |_| tester.frame();

    try std.testing.expect(tester.containsText("Needs you"));
    // Waiting and finished unseen come first in their folders.
    const y_done = (tester.findText("Bench code blocks") orelse return error.NotFound).y;
    const y_old = (tester.findText("Fix editor crash") orelse return error.NotFound).y;
    try std.testing.expect(y_done < y_old);
    const y_ask = (tester.findText("Remove build dir") orelse return error.NotFound).y;
    const y_page = (tester.findText("Paginate sessions") orelse return error.NotFound).y;
    try std.testing.expect(y_ask < y_page);
    if (shot_dir) |d| {
        var buf: [256]u8 = undefined;
        try tester.screenshot(try std.fmt.bufPrint(&buf, "{s}/window_dark.png", .{d}));
        appearance.test_dark = false;
        for (0..3) |_| tester.frame();
        try tester.screenshot(try std.fmt.bufPrint(&buf, "{s}/window_light.png", .{d}));
        appearance.test_dark = true;
    }

    // Opened, a session finished unseen is seen.
    // (Marked opening: its agent is not started.)
    a.active = null;
    done.opening = true;
    @import("../app/sessions.zig").select(a, done);
    done.opening = false;
    try std.testing.expect(!done.unseen);
    ask.clearPermission();
}
