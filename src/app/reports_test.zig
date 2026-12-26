//! A lead told of its tasks as they end, with the mock agent: woken by a
//! report, not woken by what the user stopped, asked before it goes on too
//! long; and a task's time, that stands still while the user is asked.
const std = @import("std");
const orchestra = @import("orchestra.zig");
const relay = @import("../host/relay.zig");
const turns = @import("turns.zig");
const state = @import("state.zig");
const ct = @import("continue_test.zig");

const gpa = std.testing.allocator;

/// The session of `st` as a lead, one turn into its work.
fn lead(st: *ct.Setup) !void {
    st.s.lead = true;
    st.s.token = try gpa.dupe(u8, "0123456789abcdef");
    try std.testing.expect(turns.submit(st.a, "split the work"));
    try ct.until(st.s, ct.answered);
}

/// Calls tool `name` with `args` as the session with `token`.
fn tool(st: *ct.Setup, token: []const u8, name: []const u8, args: []const u8) ![]u8 {
    var srv: relay.Server = undefined;
    srv.io = std.testing.io;
    const body = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, args });
    var call: relay.Call = .{ .gpa = gpa, .token = try gpa.dupe(u8, token), .body = body, .server = &srv };
    defer gpa.free(call.token);
    defer gpa.free(body);
    call.asked = 1;
    orchestra.handle(st.a, &call);
    return call.reply;
}

fn hand(st: *ct.Setup, token: []const u8, title: []const u8) !*orchestra.Task {
    const args = try std.fmt.allocPrint(gpa, "{{\"agent\":\"other\",\"task\":\"do {s}\",\"title\":\"{s}\",\"isolate\":false}}", .{ title, title });
    defer gpa.free(args);
    const said = try tool(st, token, "delegate", args);
    defer gpa.free(said);
    try ct.has(said, "\"isError\":false");
    return st.a.tasks.items[st.a.tasks.items.len - 1];
}

/// Its last turn is a report's, and over.
fn reported(s: *state.Session) bool {
    const last = s.thread.last() orelse return false;
    return !last.running() and std.mem.startsWith(u8, last.prompt.items, orchestra.report_mark);
}

fn idle(s: *state.Session) bool {
    return s.conn != null and !s.opening and !s.thread.running() and s.queue.items.len == 0;
}

test "a task's end wakes its lead, which ended its turn, with the report" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    const t = try hand(&st, "0123456789abcdef", "Fix login");
    try std.testing.expect(!st.s.thread.running());
    try ct.until(st.s, reported);
    try std.testing.expect(t.told);
    try std.testing.expectEqual(@as(usize, 2), st.s.thread.turns.items.len);
    try std.testing.expectEqual(@as(u32, 1), st.s.woken);
    const prompt = st.s.thread.last().?.prompt.items;
    try ct.has(prompt, "## t1: Fix login (Other)");
    try ct.has(prompt, "Done.");
    // Shown as a report, not as the user's words.
    st.a.side = .super;
    st.frames(3);
    try std.testing.expect(st.tester.containsText("t1: Fix login (Other)"));
    try std.testing.expect(!st.tester.containsText("This comes from the app"));
    try st.tester.clickText("Show what it was told");
    st.frames(2);
    try std.testing.expect(st.tester.containsText("This comes from the app"));
    // The user's next prompt starts the count anew, and is told nothing twice.
    try std.testing.expect(turns.submit(st.a, "thanks"));
    try std.testing.expectEqual(@as(u32, 0), st.s.woken);
    try ct.until(st.s, ct.answered);
    const log = try st.log();
    defer gpa.free(log);
    try ct.has(log, "prompt:plain:thanks");
}

test "a lead put down while its task worked is started again for the report" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    _ = try hand(&st, "0123456789abcdef", "Fix login");
    @import("agent.zig").putDown(st.a, st.s);
    try std.testing.expect(st.s.conn == null);
    try ct.until(st.s, reported);
    try std.testing.expect(st.s.conn != null);
}

test "a task the user stopped wakes nobody: it is told with the user's next prompt" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    const t = try hand(&st, "0123456789abcdef", "Fix login");
    orchestra.stop(st.a, t);
    try std.testing.expect(t.finished() and !t.told);
    try std.testing.expect(!st.s.thread.running());
    try std.testing.expect(turns.submit(st.a, "do it otherwise"));
    try std.testing.expect(t.told);
    try std.testing.expectEqualStrings("do it otherwise", st.s.thread.last().?.prompt.items);
    try ct.until(st.s, ct.answered);
    const log = try st.log();
    defer gpa.free(log);
    try ct.has(log, "prompt:told:do it otherwise");
}

test "a lead woken many times over asks the user before it goes on" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    st.s.woken = orchestra.wakes_max;
    const t = try hand(&st, "0123456789abcdef", "Fix login");
    the = t;
    try ct.until(st.s, struct {
        fn over(_: *state.Session) bool {
            return the.finished();
        }
    }.over);
    try std.testing.expect(!t.told and !st.s.thread.running());
    st.a.side = .super;
    st.frames(3);
    try std.testing.expect(st.tester.containsText("Went on by itself 10 times"));
    // On a line or two beside its button, in a box no taller than that.
    const nodes = st.tester.ctx.nodes.items;
    for (nodes) |n| if (n.content == .text and std.mem.startsWith(u8, n.content.text.str, "Went on")) {
        const box = nodes[nodes[n.parent].parent].rect;
        try std.testing.expect(n.rect.w > 300 and box.h < 90);
    };
    try st.tester.clickText("Go on");
    st.frames(2);
    try std.testing.expect(!st.tester.containsText("Went on by itself"));
    try std.testing.expect(t.told and st.s.thread.running());
    try ct.until(st.s, reported);
}

test "a report does not take the place of a question the lead asks; skipped, it goes on" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    const t = try hand(&st, "0123456789abcdef", "Fix login");
    // Its turn, over, asked something.
    const asked = try std.json.parseFromSlice(std.json.Value, gpa, "{\"questions\":[{\"question\":\"Which way?\",\"options\":[\"Left\",\"Right\"]}]}", .{});
    defer asked.deinit();
    const turn = st.s.thread.last().?;
    const ended = turn.ended;
    turn.ended = null;
    st.s.thread.apply(.{ .tool_call = .{ .id = "q", .name = "ask_user_question", .title = "ask_user_question", .status = "completed", .input = asked.value } }, 1);
    turn.ended = ended;
    the = t;
    try ct.until(st.s, struct {
        fn over(_: *state.Session) bool {
            return the.finished();
        }
    }.over);
    st.a.side = .super;
    st.frames(3);
    try std.testing.expect(st.tester.containsText("Which way?"));
    try std.testing.expect(!t.told and !st.s.thread.running());
    try st.tester.clickText("Skip");
    st.frames(2);
    try std.testing.expect(t.told and st.s.thread.running());
    try ct.until(st.s, reported);
}

/// `until` takes no context: the task it waits on.
var the: *orchestra.Task = undefined;

test "a task that handed work on ends once that came back, not with its first turn" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    const up = try hand(&st, "0123456789abcdef", "Big part");
    const mid = st.a.byKey(up.child).?;
    mid.lead = true;
    mid.token = try gpa.dupe(u8, "fedcba9876543210");
    const down = try hand(&st, "fedcba9876543210", "Small part");
    try std.testing.expectEqual(up.child, down.parent);
    try ct.until(mid, reported);
    try std.testing.expect(down.told);
    try std.testing.expectEqual(@as(usize, 2), mid.thread.turns.items.len);
    try ct.until(st.s, reported);
    try std.testing.expectEqual(orchestra.Task.Status.done, up.status);
    // One report to the lead: the big part's, once.
    try std.testing.expectEqual(@as(usize, 2), st.s.thread.turns.items.len);
    try ct.until(st.s, idle);
}

test "the time a task waits on the user is not its own" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    const t = try hand(&st, "0123456789abcdef", "Fix login");
    const child = st.a.byKey(t.child).?;
    const min = 60_000;
    st.a.store.data.task_minutes = 30;
    // 40 minutes in, 35 of them waiting on an approval, given just now.
    t.started = st.a.now() - 40 * min;
    child.asked_since = st.a.now() - 35 * min;
    orchestra.tick(st.a);
    try std.testing.expectEqual(orchestra.Task.Status.running, t.status);
    try std.testing.expect(t.waited >= 35 * min);
    try std.testing.expectEqual(@as(i64, 0), child.asked_since);
    // The rest is its own: past 30 minutes of that it is stopped.
    t.started -= 30 * min;
    orchestra.tick(st.a);
    try std.testing.expectEqual(orchestra.Task.Status.failed, t.status);
    try ct.until(st.s, reported);
    try ct.has(st.s.thread.last().?.prompt.items, "It ran past 30 minutes");
}

test "a long report is cut for the lead, and read whole when asked for" {
    try std.testing.expectEqualStrings("short", orchestra.gist("short"));
    const long: [orchestra.gist_max + 50]["ế".len]u8 = @splat("ế".*);
    try std.testing.expectEqual(@as(usize, orchestra.gist_max * "ế".len), orchestra.gist(std.mem.sliceAsBytes(&long)).len);
    const as: [1000]u8 = @splat('a');
    const bs: [1000]u8 = @splat('b');
    const lines = as ++ "\n" ++ bs;
    try std.testing.expectEqualStrings(&as, orchestra.gist(lines));

    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try lead(&st);
    const t = try hand(&st, "0123456789abcdef", "Fix login");
    try ct.until(st.s, reported);
    gpa.free(t.report);
    t.report = try gpa.dupe(u8, lines);
    const cut = try tool(&st, "0123456789abcdef", "wait", "{\"task_ids\":[\"t1\"]}");
    defer gpa.free(cut);
    try ct.has(cut, "read_report t1 gives the rest");
    try std.testing.expect(std.mem.indexOf(u8, cut, "bbb") == null);
    const whole = try tool(&st, "0123456789abcdef", "read_report", "{\"task_id\":\"t1\"}");
    defer gpa.free(whole);
    try ct.has(whole, &bs);
}
