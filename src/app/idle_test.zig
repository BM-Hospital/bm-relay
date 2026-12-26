//! Agents nobody uses are stopped, and start again when they are needed.
//! Runs `tools/mock-acp.mjs` with node; skipped without it.
const std = @import("std");
const agent = @import("agent.zig");
const idle = @import("idle.zig");
const json = @import("../acp/json.zig");
const sessions = @import("sessions.zig");
const storage = @import("storage.zig");
const state = @import("state.zig");
const turns = @import("turns.zig");
const ct = @import("continue_test.zig");

const gpa = std.testing.allocator;

/// As if `s` had been left `idle.session_ms` ago.
fn leaveLong(s: *state.Session) void {
    s.idle_since -= idle.session_ms;
}

/// Answered, and git asked what the turn changed.
fn settled(s: *state.Session) bool {
    return ct.answered(s) and s.tally == null;
}

/// A second session, shown in place of the first.
fn another(st: *ct.Setup) !*state.Session {
    const x = state.Session.create(gpa, st.a.newKey(), "other");
    try st.a.workspaces.items[0].sessions.append(gpa, x);
    x.setId("kept");
    st.a.active = x;
    return x;
}

test "a session left ten minutes has its agent stopped, and resumes when opened" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "first"));
    try ct.until(st.s, settled);
    st.frames(2);
    // On screen it stays, however long.
    try std.testing.expectEqual(@as(i64, 0), st.s.idle_since);
    _ = try another(&st);
    st.frames(2);
    try std.testing.expect(st.s.idle_since != 0 and st.s.conn != null);
    // Something waits to be sent: not idle.
    try st.s.queue.append(gpa, .{ .text = try gpa.dupe(u8, "next"), .images = &.{} });
    st.frames(1);
    try std.testing.expectEqual(@as(i64, 0), st.s.idle_since);
    st.s.queue.pop().?.deinit(gpa);
    st.frames(1);
    leaveLong(st.s);
    st.frames(2);
    try std.testing.expect(st.s.conn == null and st.s.rested);
    try std.testing.expectEqual(@as(usize, 1), st.s.thread.turns.items.len);
    sessions.select(st.a, st.s);
    try ct.until(st.s, ct.isOpen);
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 1), st.s.thread.turns.items.len);
    const log = try st.log();
    defer gpa.free(log);
    try ct.has(log, "session/resume");
}

test "an agent with something in the background stays" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cases = [_]struct { input: []const u8, output: []const u8 = "", stays: bool }{
        .{ .input = "{\"command\":\"npm run dev\",\"run_in_background\":true}", .stays = true },
        .{ .input = "{\"delaySeconds\":600,\"prompt\":\"look again\"}", .stays = true },
        .{ .input = "{\"command\":\"npm run dev\"}", .output = "Command running in background with ID: b1.", .stays = true },
        .{ .input = "{\"command\":\"npm test\",\"run_in_background\":false}", .output = "ok", .stays = false },
    };
    for (cases) |x| {
        var st: ct.Setup = undefined;
        try st.init();
        defer st.deinit();
        try std.testing.expect(turns.submit(st.a, "first"));
        try ct.until(st.s, settled);
        const input = try std.json.parseFromSliceLeaky(json.Value, arena.allocator(), x.input, .{});
        st.s.thread.apply(.{ .tool_call = .{ .id = "bg", .name = "", .title = "run", .kind = "execute", .status = "completed", .input = input, .output = x.output } }, 0);
        _ = try another(&st);
        st.frames(2);
        leaveLong(st.s);
        st.frames(2);
        try std.testing.expectEqual(x.stays, st.s.conn != null);
    }
}

test "a new session starts no second agent, until it is written in" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    st.a.spares = true;
    defer agent.dropSpare(st.a);
    try std.testing.expect(st.a.spare == null);
    try std.testing.expect(turns.submit(st.a, "first"));
    try ct.until(st.s, settled);
    try std.testing.expect(st.a.spare != null);
}

test "an older session opened takes the agent of the empty one" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    st.a.spares = true;
    defer agent.dropSpare(st.a);
    const old = state.Session.create(gpa, st.a.newKey(), "mock");
    try st.a.workspaces.items[0].sessions.append(gpa, old);
    old.setId("mock-old");
    old.loaded = false;
    const conn = st.s.conn.?;
    sessions.select(st.a, old);
    try std.testing.expect(old.conn == conn and st.s.conn == null);
    try ct.until(old, ct.isOpen);
    st.frames(2);
    try std.testing.expect(old.caps.load and old.thread.turns.items.len > 0);
    // The empty one, shown again, has an agent of its own.
    sessions.select(st.a, st.s);
    try std.testing.expect(st.s.conn != null and st.s.conn != conn);
    try ct.until(st.s, ct.isOpen);
    st.frames(2);
}

/// `until` takes no context: the app it looks at.
var the: *@import("app.zig").App = undefined;

test "the agent that listed History stops once the tab is left, and lists again" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    const a = st.a;
    the = a;
    defer a.history.deinit();
    const w = a.workspaces.items[0];
    const listed = struct {
        fn f(_: *state.Session) bool {
            return !the.history.loading and the.history.items.items.len > 0;
        }
    }.f;
    a.home_tab = .history;
    a.active = null;
    st.frames(2);
    if (a.history.conn == null) @import("history.zig").fetch(a, w, false);
    try ct.until(st.s, listed);
    st.frames(3);
    try std.testing.expectEqual(@as(i64, 0), a.history.away.since);
    a.active = st.s;
    a.home_tab = .recent;
    st.frames(3);
    try std.testing.expect(a.history.away.since != 0 and a.history.conn != null);
    a.history.away.since -= idle.list_ms;
    st.frames(2);
    try std.testing.expect(a.history.conn == null);
    a.home_tab = .history;
    a.active = null;
    st.frames(2);
    try std.testing.expect(a.history.conn != null);
    try ct.until(st.s, listed);
    st.frames(2);
}

test "the agent that listed Storage stops once the page is left, and scans again" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    const a = st.a;
    the = a;
    defer a.storage.deinitAll(gpa);
    // Its store is weighed: an empty one of the test's.
    try st.env.put("HOME", a.workspaces.items[0].path);
    try st.env.put("CODEX_HOME", a.workspaces.items[0].path);
    const mock = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "tools/mock-acp.mjs", gpa);
    defer gpa.free(mock);
    a.store.setAgents(&.{
        .{ .id = "mock", .name = "Mock", .command = &.{ "node", mock } },
        .{ .id = "codex", .name = "Codex", .command = &.{ "node", mock, "codex" } },
    });
    const scanned = struct {
        fn f(_: *state.Session) bool {
            return !the.storage.loading and the.storage.scan != null;
        }
    }.f;
    a.page = .settings;
    a.settings.section = .storage;
    storage.choose(a, .codex);
    try ct.until(st.s, scanned);
    st.frames(3);
    try std.testing.expectEqual(@as(i64, 0), a.storage.away.since);
    a.page = .session;
    st.frames(3);
    try std.testing.expect(a.storage.away.since != 0 and a.storage.conn != null);
    a.storage.away.since -= idle.list_ms;
    st.frames(2);
    try std.testing.expect(a.storage.conn == null and a.storage.scan == null);
    a.page = .settings;
    st.frames(2);
    try std.testing.expect(a.storage.conn != null);
    try ct.until(st.s, scanned);
    st.frames(2);
}
