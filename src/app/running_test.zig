//! Settings → Running agents with the mock agent, and saved prompts from
//! the page to the draft.
const std = @import("std");
const ui = @import("myzig").ui;
const running = @import("running.zig");
const turns = @import("turns.zig");
const draft = @import("draft.zig");
const state = @import("state.zig");
const settings = @import("../views/settings/settings.zig");
const ct = @import("continue_test.zig");

const gpa = std.testing.allocator;

fn listed(st: *ct.Setup) usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return running.list(st.a, arena.allocator()).len;
}

test "an agent stopped from its list keeps its turns, and the next message starts it again" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "first"));
    try ct.until(st.s, ct.answered);
    settings.openAt(st.a, .running);
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 1), listed(&st));
    // Measured off the thread, then shown.
    the = &st.a.running;
    try ct.until(st.s, struct {
        fn measured(s: *state.Session) bool {
            _ = s;
            return !the.busy and the.samples.items.len == 1;
        }
    }.measured);
    st.frames(1);
    try std.testing.expect(st.tester.containsText("Idle"));
    // Windows gives a console program a host for its console.
    try std.testing.expect(st.tester.containsText(if (@import("builtin").os.tag == .windows) "2 processes ·" else "1 process ·"));
    try st.tester.clickText("Stop");
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 0), listed(&st));
    try std.testing.expect(st.s.conn == null);
    try std.testing.expectEqual(@as(usize, 1), st.s.thread.turns.items.len);
    try std.testing.expect(st.tester.containsText("No agent is running"));
    // Its next message: the agent starts, opens the session, takes it.
    st.a.page = .session;
    st.frames(2);
    try std.testing.expect(turns.submit(st.a, "second"));
    try std.testing.expect(st.s.conn != null);
    try ct.until(st.s, struct {
        fn second(s: *state.Session) bool {
            const last = s.thread.last() orelse return false;
            return !s.opening and !s.thread.running() and s.queue.items.len == 0 and std.mem.eql(u8, last.prompt.items, "second");
        }
    }.second);
    st.frames(1);
    const log = try st.log();
    defer gpa.free(log);
    try ct.has(log, "prompt:plain:second");
}

/// `until` takes no context: the state it waits on.
var the: *running.State = undefined;

test "a turn that runs is stopped only when asked twice" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try std.testing.expect(turns.submit(st.a, "first"));
    try ct.until(st.s, struct {
        fn runs(s: *state.Session) bool {
            return s.thread.running();
        }
    }.runs);
    settings.openAt(st.a, .running);
    st.frames(2);
    try std.testing.expect(st.tester.containsText("Working"));
    try st.tester.clickText("Stop");
    st.frames(2);
    try std.testing.expect(st.s.thread.running());
    try st.tester.clickText("Stop its turn?");
    st.frames(2);
    try std.testing.expect(!st.s.thread.running() and st.s.conn == null and st.s.err == null);
    try std.testing.expectEqual(@as(usize, 1), st.s.thread.turns.items.len);
}

test "the agent kept ready is stopped with its switch, and not started again" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    st.a.spares = true;
    const agent = @import("agent.zig");
    agent.park(st.a, "mock", st.a.workspaces.items[0]);
    try std.testing.expect(st.a.spare != null);
    settings.openAt(st.a, .running);
    st.frames(2);
    try std.testing.expect(st.tester.containsText("Kept ready for the next session"));
    st.a.store.data.keep_spare = false;
    agent.dropSpare(st.a);
    st.frames(2);
    try std.testing.expect(!st.tester.containsText("Kept ready for the next session"));
    agent.park(st.a, "mock", st.a.workspaces.items[0]);
    try std.testing.expect(st.a.spare == null);
}

test "a prompt saved in Settings is offered by / and goes in the draft; removed, it is gone" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    const a = st.a;
    @import("../views/settings/prompts.zig").startWith(a, "Review the branch.\nList the bugs first.");
    st.frames(2);
    a.settings.prompt_slug.set("/review it");
    try st.tester.clickText("Save");
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 1), a.store.data.prompts.len);
    try std.testing.expectEqualStrings("review-it", a.store.data.prompts[0].slug);
    try std.testing.expect(st.tester.containsText("/review-it"));
    // In the composer: found by its name, its text in place of it.
    a.page = .session;
    st.frames(2);
    draft.setText(a, "/revi");
    st.frames(1);
    try std.testing.expect(st.tester.containsText("Saved prompt"));
    draft.acceptPick(a);
    st.frames(1);
    const typed = draft.text(a);
    defer gpa.free(typed);
    try std.testing.expectEqualStrings("Review the branch.\nList the bugs first.", typed);
    // Kept to another agent, it is not offered with this one.
    var other = [_]@import("../host/store.zig").Prompt{a.store.data.prompts[0]};
    other[0].agent = "other";
    a.store.data.prompts = &other;
    draft.setText(a, "/revi");
    try std.testing.expect(a.picker == null);
    // Removed from its form, drawn on.
    settings.openAt(a, .prompts);
    st.frames(1);
    try st.tester.clickText("Edit");
    st.frames(2);
    try st.tester.clickText("Remove");
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 0), a.store.data.prompts.len);
    try std.testing.expect(st.tester.containsText("No prompts yet"));
}
