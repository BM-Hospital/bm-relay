//! A session whose agent was put down while idle opens again by resuming
//! (`session/resume`): its turns stay as they were, nothing replays. An
//! agent that will not resume it loads it, its turns replayed. Runs
//! `tools/mock-acp.mjs` with node; skipped where node is not on PATH.
const std = @import("std");
const builtin = @import("builtin");
const mainthread = @import("mainthread");
const agent = @import("agent.zig");
const turns = @import("turns.zig");
const jobs = @import("../host/jobs.zig");
const rpc = @import("../acp/rpc.zig");
const state = @import("state.zig");
const ct = @import("../views/changes_test.zig");
const App = @import("app.zig").App;

const io = std.testing.io;
const gpa = std.testing.allocator;

/// Runs the main thread's queue until `s` is open, or ten seconds passed.
fn untilOpen(s: *state.Session) !void {
    return until(s, isOpen);
}

fn isOpen(s: *state.Session) bool {
    return !s.opening and s.conn != null;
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

/// The methods the mock agent was asked, one a line.
fn methods(dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, "log", gpa, .limited(1 << 20));
}

fn opened(refuse: bool) !struct { log: []u8, prompts: [2][]const u8, turns: usize } {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const log_path = try std.fs.path.join(gpa, &.{ dir_path, "log" });
    defer gpa.free(log_path);
    try env.put("MOCK_LOG", log_path);
    if (refuse) try env.put("MOCK_NO_RESUME", "1");
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } }});
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, dir_path);
    ws.name = std.fs.path.basename(ws.path);

    // A session shown here, then put down while idle.
    const s = state.Session.create(gpa, 1, "mock");
    try ws.sessions.append(gpa, s);
    s.setId("mock-kept");
    _ = s.thread.begin("A prompt sent here", 0);
    s.thread.apply(.{ .text = "Its answer." }, 0);
    s.thread.finish(.{ .stop = "end_turn" }, 1);
    s.rested = true;
    s.loaded = false;

    agent.connect(a, s, ws, .load);
    if (s.conn == null) return error.SkipZigTest; // no node
    try untilOpen(s);
    try std.testing.expect(s.err == null);
    try std.testing.expect(s.loaded);
    try std.testing.expect(s.replay == null);
    const th = &s.thread;
    const first = try gpa.dupe(u8, th.turns.items[0].prompt.items);
    const last = try gpa.dupe(u8, th.last().?.prompt.items);
    const n = th.turns.items.len;
    if (s.conn) |c| c.stop();
    s.conn = null;
    // Its connection goes once its readers end: before the app does.
    rpc.settle(io, 5000);
    return .{ .log = try methods(tmp.dir), .prompts = .{ first, last }, .turns = n };
}

test "a session put down while idle resumes, its turns kept" {
    const r = try opened(false);
    defer gpa.free(r.log);
    defer for (r.prompts) |p| gpa.free(p);
    try std.testing.expect(std.mem.indexOf(u8, r.log, "session/resume") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.log, "session/load") == null);
    try std.testing.expectEqual(@as(usize, 1), r.turns);
    try std.testing.expectEqualStrings("A prompt sent here", r.prompts[0]);
}

test "a session the agent won't resume loads, its turns replayed" {
    const r = try opened(true);
    defer gpa.free(r.log);
    defer for (r.prompts) |p| gpa.free(p);
    try std.testing.expect(std.mem.indexOf(u8, r.log, "session/resume") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.log, "session/load") != null);
    // The mock's history replaces the one shown.
    try std.testing.expectEqualStrings("An earlier prompt", r.prompts[0]);
}

fn sentAndAnswered(s: *state.Session) bool {
    // Answered, or asking to run a tool: the mock's prompt does.
    return s.id != null and s.queue.items.len == 0 and s.thread.turns.items.len > 0 and (s.permission != null or !s.thread.running());
}

test "a prompt sent while a new session's agent starts waits, then goes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } }});
    a.store.data.mute = true; // no window to tell
    // What the agent offered last time.
    a.store.setAgentOptions("mock",
        \\{"sessionId":"x","models":{"currentModelId":"m1","availableModels":[{"modelId":"m1","name":"One"},{"modelId":"m2","name":"Two"}]}}
    );
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, dir_path);
    ws.name = std.fs.path.basename(ws.path);

    const s = state.Session.create(gpa, 1, "mock");
    try ws.sessions.append(gpa, s);
    a.active = s;
    agent.connect(a, s, ws, .new);
    if (s.conn == null) return error.SkipZigTest; // no node
    // Its models show at once, before the agent is up.
    try std.testing.expect(s.opening);
    try std.testing.expect(s.option("model") != null);
    // And a prompt is taken.
    try std.testing.expect(s.starting());
    try std.testing.expect(turns.submit(a, "hello while starting"));
    try std.testing.expectEqual(@as(usize, 1), s.queue.items.len);
    try until(s, sentAndAnswered);
    try std.testing.expect(s.err == null);
    try std.testing.expectEqualStrings("hello while starting", s.thread.turns.items[0].prompt.items);
    if (s.conn) |c| c.stop();
    s.conn = null;
    rpc.settle(io, 5000);
    // The folder's git look the turn began: its end too, before the app's.
    jobs.drain(io, 10);
    flush();
}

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

fn tookIt(s: *state.Session) bool {
    return isOpen(s);
}

test "a new session takes the agent started ahead of it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const log_path = try std.fs.path.join(gpa, &.{ dir_path, "log" });
    defer gpa.free(log_path);
    try env.put("MOCK_LOG", log_path);
    try env.put("MOCK_QUICK", "1");
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.spares = true;
    current = a;
    defer current = null;
    a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } }});
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, dir_path);
    ws.name = std.fs.path.basename(ws.path);

    // The first session starts its agent cold; written in, one more ahead.
    const one = state.Session.create(gpa, 1, "mock");
    try ws.sessions.append(gpa, one);
    agent.connect(a, one, ws, .new);
    if (one.conn == null) return error.SkipZigTest; // no node
    try untilOpen(one);
    try std.testing.expect(a.spare == null);
    a.active = one;
    defer a.active = null;
    a.store.data.mute = true;
    try std.testing.expect(@import("turns.zig").submit(a, "first"));
    try until(one, settled);
    const sp = a.spare orelse return error.TestUnexpectedResult;
    const ahead = sp.conn;
    try until(one, spareGreeted);
    // The next takes it: up at once, nothing to wait for.
    const two = state.Session.create(gpa, 2, "mock");
    try ws.sessions.append(gpa, two);
    agent.connect(a, two, ws, .new);
    try std.testing.expect(two.conn == ahead);
    try std.testing.expect(two.live());
    // Nobody wrote in it: none starts ahead of the one after.
    try std.testing.expect(a.spare == null);
    agent.stopAll(a);
    rpc.settle(io, 5000);
    // Two processes greeted, one for each session.
    const log = try methods(tmp.dir);
    defer gpa.free(log);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "initialize"));
}

fn settled(s: *state.Session) bool {
    return s.id != null and !s.thread.running() and s.queue.items.len == 0 and s.tally == null;
}

fn spareGreeted(s: *state.Session) bool {
    _ = s;
    const a = current orelse return true;
    return if (a.spare) |sp| sp.greeting != null else true;
}
var current: ?*App = null;

test "a session whose turns were let go loads them again as it opens" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const log_path = try std.fs.path.join(gpa, &.{ dir_path, "log" });
    defer gpa.free(log_path);
    try env.put("MOCK_LOG", log_path);
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } }});
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, dir_path);
    ws.name = std.fs.path.basename(ws.path);

    const s = state.Session.create(gpa, 1, "mock");
    try ws.sessions.append(gpa, s);
    s.setId("mock-kept");
    _ = s.thread.begin("A prompt sent here", 0);
    s.thread.finish(.{ .stop = "end_turn" }, 1);
    s.caps.load = true;
    s.caps.resumes = true;
    s.rested = true;
    s.loaded = false;
    agent.release(a, s);
    try std.testing.expectEqual(@as(usize, 0), s.thread.turns.items.len);

    agent.connect(a, s, ws, .load);
    if (s.conn == null) return error.SkipZigTest; // no node
    try untilOpen(s);
    try std.testing.expect(s.err == null and s.loaded);
    // Replayed by its agent: nothing here to resume.
    try std.testing.expect(s.thread.turns.items.len > 0);
    try std.testing.expectEqualStrings("An earlier prompt", s.thread.turns.items[0].prompt.items);
    if (s.conn) |c| c.stop();
    s.conn = null;
    rpc.settle(io, 5000);
    const log = try methods(tmp.dir);
    defer gpa.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "session/load") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "session/resume") == null);
}

fn asks(s: *state.Session) bool {
    return s.permission != null;
}

fn answered(s: *state.Session) bool {
    return s.thread.turns.items.len > 0 and !s.thread.running() and s.queue.items.len == 0;
}

test "a command's output comes in pieces from an agent told the client takes them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    // Its command names Claude Code's adapter: the app says it takes the
    // terminal's deltas, as it says to that adapter.
    a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock, "claude-agent-acp" } }});
    a.store.data.mute = true; // no window to tell
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, dir_path);
    ws.name = std.fs.path.basename(ws.path);

    const s = state.Session.create(gpa, 1, "mock");
    try ws.sessions.append(gpa, s);
    a.active = s;
    agent.connect(a, s, ws, .new);
    if (s.conn == null) return error.SkipZigTest; // no node
    try untilOpen(s);
    try std.testing.expect(turns.submit(a, "check the status"));
    try until(s, asks);
    agent.answerPermission(a, s, "allow_once");
    try until(s, answered);
    try std.testing.expect(s.err == null);
    var it = s.thread.calls.valueIterator();
    const run = while (it.next()) |x| {
        if (std.mem.eql(u8, x.*.kind, "execute")) break x.*;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("completed", run.status);
    try std.testing.expectEqualStrings(" M README.md\n\x1b[31m?? notes.md\x1b[0m\n?? todo.md\n", run.output);
    try std.testing.expectEqual(@as(i64, 0), run.exit.?);
    if (s.conn) |c| c.stop();
    s.conn = null;
    rpc.settle(io, 5000);
    jobs.drain(io, 10);
    flush();
}

fn steeredIn(s: *state.Session) bool {
    return s.thread.turns.items.len == 2 and s.steering.items.len == 0;
}

fn restarted(s: *state.Session) bool {
    return s.thread.turns.items.len == 2 and s.permission != null;
}

/// A session on the mock agent, open: as Claude Code's adapter when
/// `claude`, which takes prompts into the running turn.
fn steeringSession(a: *App, dir_path: []const u8, mock: []const u8, claude: bool) !*state.Session {
    if (claude)
        a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock, "claude-agent-acp" } }})
    else
        a.store.setAgents(&.{.{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } }});
    a.store.data.mute = true;
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, dir_path);
    ws.name = std.fs.path.basename(ws.path);
    const s = state.Session.create(gpa, 1, "mock");
    try ws.sessions.append(gpa, s);
    a.active = s;
    agent.connect(a, s, ws, .new);
    if (s.conn == null) return error.SkipZigTest; // no node
    try untilOpen(s);
    return s;
}

test "a queued prompt sent now joins the running turn where the agent steers" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const s = try steeringSession(a, dir_path, mock, true);
    try std.testing.expect(s.caps.steers);
    try std.testing.expect(turns.submit(a, "check the status"));
    try until(s, asks);
    // Sent while the turn runs: queued, then sent now, into the turn.
    try std.testing.expect(turns.submit(a, "keep the old name"));
    try std.testing.expectEqual(@as(usize, 1), s.queue.items.len);
    turns.sendNow(a, s, 0);
    try std.testing.expectEqual(@as(usize, 0), s.queue.items.len);
    try until(s, steeredIn);
    try std.testing.expectEqualStrings("keep the old name", s.thread.turns.items[1].prompt.items);
    // The turn goes on, not stopped, and its answer takes the steer in.
    agent.answerPermission(a, s, "allow_once");
    try until(s, answered);
    try std.testing.expectEqual(@as(usize, 2), s.thread.turns.items.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const answer = s.thread.turns.items[1].answer(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, answer, "Steered: keep the old name") != null);
    if (s.conn) |c| c.stop();
    s.conn = null;
    rpc.settle(io, 5000);
    jobs.drain(io, 10);
    flush();
}

test "a queued prompt sent now stops the turn and goes where the agent cannot steer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const s = try steeringSession(a, dir_path, mock, false);
    try std.testing.expect(!s.caps.steers);
    try std.testing.expect(turns.submit(a, "check the status"));
    try until(s, asks);
    try std.testing.expect(turns.submit(a, "do the other thing first"));
    turns.sendNow(a, s, 0);
    // Stopped, then the prompt went as a turn of its own.
    try until(s, restarted);
    try std.testing.expect(s.thread.turns.items[0].stop != null);
    try std.testing.expectEqualStrings("do the other thing first", s.thread.turns.items[1].prompt.items);
    try std.testing.expect(!s.send_after_stop);
    agent.answerPermission(a, s, "allow_once");
    try until(s, answered);
    if (s.conn) |c| c.stop();
    s.conn = null;
    rpc.settle(io, 5000);
    jobs.drain(io, 10);
    flush();
}
