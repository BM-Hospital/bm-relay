//! Agents' commands in bm-relay's terminals (ACP `terminal/*`): the mock
//! agent, told the client has terminals, runs a command in one, waits for
//! it, reads it and lets it go; another it kills. Runs
//! `tools/mock-acp.mjs` with node, and needs Ghostty's library; skipped
//! without either.
const std = @import("std");
const builtin = @import("builtin");
const mainthread = @import("mainthread");
const terminal = @import("terminal");
const agent = @import("agent.zig");
const turns = @import("turns.zig");
const terms = @import("terms.zig");
const agent_terms = @import("agent_terms.zig");
const jobs = @import("../host/jobs.zig");
const rpc = @import("../acp/rpc.zig");
const state = @import("state.zig");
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
fn until(s: *state.Session, comptime done: fn (*state.Session) bool) !void {
    const W = struct {
        s: *state.Session,
        done: std.atomic.Value(bool) = .init(false),
        timed_out: bool = false,
        // The clock, read by the check itself: a thread that slept ten
        // seconds wrote into this frame long after it returned, on the
        // stack of whichever test ran then.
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

fn isOpen(s: *state.Session) bool {
    return !s.opening and s.conn != null;
}

fn answered(s: *state.Session) bool {
    return s.thread.turns.items.len > 0 and !s.thread.running() and s.queue.items.len == 0;
}

var the_app: ?*App = null;

fn started(_: *state.Session) bool {
    return the_app.?.terms.agents.items.len > 0;
}

/// A session on the mock agent, open, in a folder of its own; the
/// mock's log at `log_path`.
const Setup = struct {
    a: *App,
    s: *state.Session,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,

    fn init(st: *Setup) !void {
        mainthread.init() catch return error.SkipZigTest;
        terminal.library.load(gpa, io) catch return error.SkipZigTest;
        st.env = try std.testing.environ.createMap(gpa);
        errdefer st.env.deinit();
        st.tmp = std.testing.tmpDir(.{});
        errdefer st.tmp.cleanup();
        const dir_path = try st.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir_path);
        const log_path = try std.fs.path.join(gpa, &.{ dir_path, "log" });
        defer gpa.free(log_path);
        try st.env.put("MOCK_LOG", log_path);
        const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
        defer gpa.free(mock);
        st.a = try ct.makeApp(gpa, &st.env);
        errdefer ct.freeApp(st.a);
        the_app = st.a;
        st.a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } }});
        st.a.store.data.mute = true;
        const ws = st.a.workspaces.items[0];
        gpa.free(ws.path);
        ws.path = try gpa.dupe(u8, dir_path);
        ws.name = std.fs.path.basename(ws.path);
        st.s = state.Session.create(gpa, 1, "mock");
        try ws.sessions.append(gpa, st.s);
        st.a.active = st.s;
        agent.connect(st.a, st.s, ws, .new);
        if (st.s.conn == null) return error.SkipZigTest; // no node
        try until(st.s, isOpen);
    }

    fn deinit(st: *Setup) void {
        if (st.s.conn) |c| c.stop();
        st.s.conn = null;
        rpc.settle(io, 5000);
        jobs.drain(io, 10);
        // What the agent's end left in the main thread's queue runs while
        // its app is here: run by the next test, it wrote into freed memory.
        flush();
        ct.freeApp(st.a);
        the_app = null;
        st.tmp.cleanup();
        st.env.deinit();
    }

    fn log(st: *Setup) ![]u8 {
        return st.tmp.dir.readFileAlloc(io, "log", gpa, .limited(1 << 20));
    }

    fn run(st: *Setup) *@import("../model/transcript.zig").Tool {
        var it = st.s.thread.calls.valueIterator();
        while (it.next()) |x| if (std.mem.eql(u8, x.*.kind, "execute")) return x.*;
        unreachable;
    }
};

fn has(log: []const u8, line: []const u8) !void {
    if (std.mem.indexOf(u8, log, line) == null) {
        std.debug.print("not in the log: {s}\n{s}\n", .{ line, log });
        return error.TestUnexpectedResult;
    }
}

test "an agent runs a command in a terminal of the app's, waits, reads it and lets it go" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "run it in a terminal"));
    try until(st.s, answered);
    const log = try st.log();
    defer gpa.free(log);
    try has(log, "created:term-");
    // Its exit code, its output as a terminal shows it (no escapes), the
    // variable it was given, and nothing once let go.
    try has(log, "exit:3");
    try has(log, "output:\"ok one\\ntwo from-env\"");
    try has(log, "status:3");
    try has(log, "released:true");
    // Let go while no tab showed it: it ended and went.
    try std.testing.expectEqual(@as(usize, 0), st.a.terms.agents.items.len);
    try std.testing.expectEqual(@as(usize, 0), st.a.terms.list.items.len);
    // Its card shows what it printed, and how it ended.
    const x = st.run();
    try std.testing.expectEqualStrings("failed", x.status);
    try std.testing.expectEqualStrings("ok one\ntwo from-env", x.output);
    try std.testing.expectEqual(@as(i64, 3), x.exit.?);
}

test "an agent kills its command; one the user opened stays in its tab once let go" {
    var st: Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "terminal kill"));
    try until(st.s, started);
    // Opened from its card while it runs: a tab of the panel.
    const x = st.a.terms.agents.items[0];
    try until(st.s, struct {
        fn bound(_: *state.Session) bool {
            return the_app.?.terms.agents.items[0].agent.?.tool != null;
        }
    }.bound);
    try std.testing.expect(agent_terms.ofTool(st.a, st.s, x.agent.?.tool.?) == x);
    agent_terms.show(st.a, x);
    try std.testing.expect(st.a.terms.open);
    try std.testing.expectEqual(@as(usize, 1), st.a.terms.list.items.len);
    try std.testing.expectEqualStrings("sleep 60", st.a.terms.list.items[0].label());
    try until(st.s, answered);
    const log = try st.log();
    defer gpa.free(log);
    // Killed: the signal's exit (128 + 9); Windows has no signals.
    try has(log, if (builtin.os.tag == .windows) "exit:1\n" else "exit:137");
    try has(log, "released:true");
    // Let go, it stays the user's, in its tab, until they close it.
    try std.testing.expectEqual(@as(usize, 1), st.a.terms.list.items.len);
    try std.testing.expect(st.a.terms.list.items[0].agent.?.released);
    terms.close(st.a, 0);
    try std.testing.expectEqual(@as(usize, 0), st.a.terms.list.items.len);
    try std.testing.expect(!st.a.terms.open);
}

test "the agent is told the client has terminals only while Ghostty's library is at hand" {
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const found = if (terminal.library.load(gpa, io)) |_| true else |_| false;
    try std.testing.expectEqual(found, agent_terms.available(a));
}
