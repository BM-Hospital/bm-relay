//! Going on when an agent stops: its usage limit reached, "continue" sent
//! once it resets; or the conversation carried to another agent. Runs
//! `tools/mock-acp.mjs` with node; skipped without it.
const std = @import("std");
const builtin = @import("builtin");
const myzig = @import("myzig");
const ui = myzig.ui;
const mainthread = @import("mainthread");
const agent = @import("agent.zig");
const turns = @import("turns.zig");
const schedule = @import("schedule.zig");
const sessions = @import("sessions.zig");
const jobs = @import("../host/jobs.zig");
const rpc = @import("../acp/rpc.zig");
const state = @import("state.zig");
const t = @import("../design/tokens.zig");
const root = @import("../views/root.zig");
const ct = @import("../views/changes_test.zig");
const App = @import("app.zig").App;

const io = std.testing.io;
const gpa = std.testing.allocator;

/// Runs what waits in the main thread's queue.
fn flush() void {
    const F = struct {
        var done: std.atomic.Value(bool) = .init(false);
        fn mark(_: ?*anyopaque) callconv(.c) void {
            done.store(true, .release);
        }
    };
    F.done.store(false, .release);
    if (!mainthread.post(null, F.mark)) return;
    mainthread.runUntil(&F.done);
}

/// Runs the main thread's queue until `done(s)`, or ten seconds passed.
pub fn until(s: *state.Session, comptime done: fn (*state.Session) bool) !void {
    const W = struct {
        s: *state.Session,
        done: std.atomic.Value(bool) = .init(false),
        timed_out: bool = false,
        deadline: i96,

        fn check(ctx: ?*anyopaque) callconv(.c) void {
            const w: *@This() = @ptrCast(@alignCast(ctx.?));
            if (done(w.s)) return w.done.store(true, .release);
            if (std.Io.Clock.awake.now(io).toNanoseconds() > w.deadline) {
                w.timed_out = true;
                return w.done.store(true, .release);
            }
            if (!mainthread.post(w, check)) w.done.store(true, .release);
        }
    };
    var w: W = .{ .s = s, .deadline = std.Io.Clock.awake.now(io).toNanoseconds() + 10 * std.time.ns_per_s };
    if (!mainthread.post(&w, W.check)) return error.SkipZigTest;
    mainthread.runUntil(&w.done);
    if (w.timed_out) return error.Timeout;
}

pub fn isOpen(s: *state.Session) bool {
    return !s.opening and s.conn != null;
}

pub fn answered(s: *state.Session) bool {
    return s.thread.turns.items.len > 0 and !s.thread.running() and s.queue.items.len == 0;
}

const Win = struct {
    a: *App,
    fn view(h: *Win, c: *ui.Context) void {
        root.view(h.a, c);
    }
};

var system: myzig.App = undefined;

/// A session on the mock agent, open, in a folder of its own, drawn in a
/// window; a second agent, "other", the same mock.
pub const Setup = struct {
    a: *App,
    s: *state.Session,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    h: Win = undefined,
    tester: ui.Tester = undefined,

    pub fn init(st: *Setup) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        mainthread.init() catch return error.SkipZigTest;
        st.env = try std.testing.environ.createMap(gpa);
        errdefer st.env.deinit();
        st.tmp = std.testing.tmpDir(.{});
        errdefer st.tmp.cleanup();
        const dir_path = try st.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir_path);
        const log_path = try std.fs.path.join(gpa, &.{ dir_path, "log" });
        defer gpa.free(log_path);
        try st.env.put("MOCK_LOG", log_path);
        try st.env.put("MOCK_QUICK", "1");
        const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
        defer gpa.free(mock);
        st.a = try ct.makeApp(gpa, &st.env);
        errdefer ct.freeApp(st.a);
        st.a.app = &system;
        st.a.store.setAgents(&.{
            .{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } },
            .{ .id = "other", .name = "Other", .command = &.{ "node", mock } },
        });
        st.a.store.data.mute = true;
        const ws = st.a.workspaces.items[0];
        gpa.free(ws.path);
        ws.path = try gpa.dupe(u8, dir_path);
        ws.name = std.fs.path.basename(ws.path);
        st.s = state.Session.create(gpa, st.a.newKey(), "mock");
        try ws.sessions.append(gpa, st.s);
        st.a.active = st.s;
        agent.connect(st.a, st.s, ws, .new);
        if (st.s.conn == null) return error.SkipZigTest; // no node
        try until(st.s, isOpen);
        st.h = .{ .a = st.a };
        try st.tester.init(gpa, .init(&st.h, Win.view), .{ .width = 1200, .height = 860, .theme = t.theme(), .dark = true });
    }

    pub fn deinit(st: *Setup) void {
        st.tester.deinit();
        for (st.a.workspaces.items) |w| for (w.sessions.items) |x| if (x.conn) |c| {
            c.stop();
            x.conn = null;
        };
        rpc.settle(io, 5000);
        jobs.drain(io, 10);
        flush();
        ct.freeApp(st.a);
        st.tmp.cleanup();
        st.env.deinit();
    }

    pub fn log(st: *Setup) ![]u8 {
        return st.tmp.dir.readFileAlloc(io, "log", gpa, .limited(1 << 20));
    }

    pub fn frames(st: *Setup, n: usize) void {
        for (0..n) |_| st.tester.frame();
    }

    /// The described control whose label starts with `prefix`, clicked.
    pub fn click(st: *Setup, prefix: []const u8) !void {
        st.tester.ctx.access.enabled = true;
        defer st.tester.ctx.access.enabled = false;
        st.tester.frame();
        var it = st.tester.ctx.access.described.iterator();
        while (it.next()) |e| if (e.value_ptr.label) |l| if (std.mem.startsWith(u8, l, prefix)) {
            const r = st.tester.ctx.rects.get(e.key_ptr.*) orelse continue;
            st.tester.click(r.x + r.w / 2, r.y + r.h / 2);
            return;
        };
        return error.NotFound;
    }
};

pub fn has(log: []const u8, line: []const u8) !void {
    if (std.mem.indexOf(u8, log, line) == null) {
        std.debug.print("\nmissing {s} in:\n{s}\n", .{ line, log });
        return error.TestUnexpectedResult;
    }
}

test "out of usage: Continue after reset sends “continue” once the limit resets" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "use up the limit"));
    try until(st.s, answered);
    st.frames(2);
    // Its reset, read from its words: later today or tomorrow, 3pm local.
    const reset = st.s.limit orelse return error.TestUnexpectedResult;
    try std.testing.expect(reset > st.a.now() and reset <= st.a.now() + 86_400_000);
    try std.testing.expect(st.tester.containsText("Usage limit reached · resets"));
    // Nothing goes until it is pressed; pressed, "continue" waits for it.
    try std.testing.expectEqual(@as(usize, 0), st.s.scheduled.items.len);
    try st.click("Continue after reset");
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 1), st.s.scheduled.items.len);
    try std.testing.expectEqual(reset + schedule.after_reset_ms, st.s.scheduled.items[0].at);
    try std.testing.expect(st.tester.containsText("after the limit resets"));
    // Cancelled from its ×, drawn on; asked again.
    try st.click("Cancel");
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 0), st.s.scheduled.items.len);
    try st.click("Continue after reset");
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 1), st.s.scheduled.items.len);
    // Its time come (the clock moved on): it goes, as a prompt.
    st.s.scheduled.items[0].at = st.a.now() - 1;
    st.frames(1);
    try std.testing.expectEqual(@as(usize, 0), st.s.scheduled.items.len);
    try std.testing.expect(st.s.limit == null);
    try until(st.s, struct {
        fn two(s: *state.Session) bool {
            return s.thread.turns.items.len == 2 and !s.thread.running();
        }
    }.two);
    try std.testing.expectEqualStrings("continue", st.s.thread.turns.items[1].prompt.items);
    const log = try st.log();
    defer gpa.free(log);
    try has(log, "prompt:plain:continue");
}

test "a draft sent later goes at its time; into the queue while a turn runs" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    st.frames(2);
    st.a.composer.setText("write the notes");
    schedule.draftAt(st.a, st.a.now() + 3_600_000);
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 0), st.a.composer.len());
    try std.testing.expectEqual(@as(usize, 1), st.s.scheduled.items.len);
    try std.testing.expect(st.tester.containsText("write the notes"));
    // Due while the agent answers another: it goes after that turn.
    try std.testing.expect(turns.submit(st.a, "first"));
    try until(st.s, struct {
        fn running(s: *state.Session) bool {
            return s.thread.running();
        }
    }.running);
    st.s.scheduled.items[0].at = st.a.now() - 1;
    st.frames(1);
    try std.testing.expectEqual(@as(usize, 0), st.s.scheduled.items.len);
    try std.testing.expectEqual(@as(usize, 1), st.s.queue.items.len);
    try until(st.s, struct {
        fn two(s: *state.Session) bool {
            return s.thread.turns.items.len == 2 and !s.thread.running() and s.queue.items.len == 0;
        }
    }.two);
    try std.testing.expectEqualStrings("write the notes", st.s.thread.turns.items[1].prompt.items);
}

test "another agent picked mid-conversation takes the conversation with its first prompt" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "fix the login test"));
    try until(st.s, answered);
    st.frames(2);
    agent.pickModel(st.a, "other", "m1");
    const n = st.a.active orelse return error.TestUnexpectedResult;
    try std.testing.expect(n != st.s);
    try std.testing.expectEqualStrings("other", n.agent);
    const h = n.handoff orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, h.text, "fix the login test") != null);
    st.frames(2);
    try std.testing.expect(st.tester.containsText("sent with your first message"));
    try until(n, isOpen);
    try std.testing.expect(turns.submit(st.a, "now the signup test"));
    try until(n, answered);
    st.frames(2);
    // Sent ahead of the prompt; the thread shows what was typed.
    try std.testing.expect(n.handoff == null);
    try std.testing.expectEqualStrings("now the signup test", n.thread.turns.items[0].prompt.items);
    try std.testing.expect(!st.tester.containsText("sent with your first message"));
    const log = try st.log();
    defer gpa.free(log);
    try has(log, "prompt:carried:now the signup test");
    // The session it came from stays as it was.
    try std.testing.expectEqual(@as(usize, 1), st.s.thread.turns.items.len);
}

test "the conversation left behind with its ×: the first prompt goes alone" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "fix the login test"));
    try until(st.s, answered);
    agent.pickModel(st.a, "other", "m1");
    const n = st.a.active orelse return error.TestUnexpectedResult;
    st.frames(2);
    try st.click("Start without it");
    st.frames(2);
    try std.testing.expect(n.handoff == null);
    try std.testing.expect(!st.tester.containsText("sent with your first message"));
    try until(n, isOpen);
    try std.testing.expect(turns.submit(st.a, "fresh start"));
    try until(n, answered);
    const log = try st.log();
    defer gpa.free(log);
    try has(log, "prompt:plain:fresh start");
}

test "forked from an answer: a new session takes the turns up to it; the old one stays" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "fix the login test"));
    try until(st.s, answered);
    st.frames(2);
    try st.click("Fork from here");
    st.frames(2);
    const n = st.a.active orelse return error.TestUnexpectedResult;
    try std.testing.expect(n != st.s);
    try std.testing.expectEqualStrings("mock", n.agent);
    const h = n.handoff orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, h.text, "fix the login test") != null);
    try std.testing.expect(st.tester.containsText("sent with your first message"));
    try until(n, isOpen);
    try std.testing.expect(turns.submit(st.a, "try it another way"));
    try until(n, answered);
    const log = try st.log();
    defer gpa.free(log);
    try has(log, "prompt:carried:try it another way");
    try std.testing.expectEqual(@as(usize, 1), st.s.thread.turns.items.len);
    // An old prompt edited in a new session: in its composer, to change.
    sessions.fork(st.a, st.s, 0, "fix the login test");
    st.frames(2);
    const e = st.a.active orelse return error.TestUnexpectedResult;
    try std.testing.expect(e != st.s and e != n);
    try std.testing.expect(e.handoff == null);
    const typed = st.a.composer.text(gpa);
    defer gpa.free(typed);
    try std.testing.expectEqualStrings("fix the login test", typed);
}

test "↑ in an empty composer brings back what was sent; ↓ goes back to empty" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "first"));
    try until(st.s, answered);
    try std.testing.expect(turns.submit(st.a, "second"));
    try until(st.s, struct {
        fn two(s: *state.Session) bool {
            return s.thread.turns.items.len == 2 and !s.thread.running();
        }
    }.two);
    st.frames(3);
    const Expect = struct {
        fn draft(a: *App, want: []const u8) !void {
            const got = a.composer.text(gpa);
            defer gpa.free(got);
            try std.testing.expectEqualStrings(want, got);
        }
    };
    st.tester.key(.up);
    st.frames(1);
    try Expect.draft(st.a, "second");
    st.tester.key(.up);
    st.frames(1);
    try Expect.draft(st.a, "first");
    // At the first: ↑ stays there.
    st.tester.key(.up);
    st.frames(1);
    try Expect.draft(st.a, "first");
    st.tester.key(.down);
    st.frames(1);
    try Expect.draft(st.a, "second");
    st.tester.key(.down);
    st.frames(1);
    try Expect.draft(st.a, "");
    // Typed text keeps its arrows.
    st.a.composer.setText("mine");
    st.tester.key(.up);
    st.frames(1);
    try Expect.draft(st.a, "mine");
}

test "Ctrl+1–9 opens the folder's sessions as listed; Ctrl+Shift+] the next" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "one"));
    try until(st.s, answered);
    const ws = st.a.workspaces.items[0];
    const b = state.Session.create(gpa, 2, "mock");
    try ws.sessions.append(gpa, b);
    _ = b.thread.begin("two", 1);
    b.thread.finish(.{ .stop = "end_turn" }, 2);
    st.frames(1);
    _ = st.tester.shortcut(.{ .key = '2', .cmd = true });
    st.frames(1);
    try std.testing.expectEqual(b, st.a.active.?);
    _ = st.tester.shortcut(.{ .key = ']', .cmd = true, .shift = true });
    st.frames(1);
    try std.testing.expectEqual(st.s, st.a.active.?);
    _ = st.tester.shortcut(.{ .key = '[', .cmd = true, .shift = true });
    st.frames(1);
    try std.testing.expectEqual(b, st.a.active.?);
    // No ninth: nothing changes.
    _ = st.tester.shortcut(.{ .key = '9', .cmd = true });
    st.frames(1);
    try std.testing.expectEqual(b, st.a.active.?);
}
