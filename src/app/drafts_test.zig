//! Each session keeps its own draft, and drafts and scheduled prompts are
//! there when the app opens again.
const std = @import("std");
const state = @import("state.zig");
const drafts = @import("drafts.zig");
const draft = @import("draft.zig");
const schedule = @import("schedule.zig");
const sessions = @import("sessions.zig");
const agent = @import("agent.zig");
const jobs = @import("../host/jobs.zig");
const ct = @import("../views/changes_test.zig");
const live = @import("continue_test.zig");
const App = @import("app.zig").App;

const io = std.testing.io;
const gpa = std.testing.allocator;

/// The composer holds this.
fn holds(a: *App, text: []const u8) !void {
    const got = draft.text(a);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(text, got);
}

/// The app as it opens on the state in `path`, its folders listed.
fn open(env: *std.process.Environ.Map, path: []const u8, folder: []const u8) !*App {
    const a = try ct.makeApp(gpa, env);
    a.store.path = path;
    a.store.load();
    drafts.load(a);
    const w = a.workspaces.items[0];
    gpa.free(w.path);
    w.path = try gpa.dupe(u8, folder);
    w.name = std.fs.path.basename(w.path);
    sessions.listSaved(a, w);
    return a;
}

/// Shown without starting its agent.
fn show(a: *App, s: *state.Session) void {
    s.loaded = true;
    s.setError("no agent here");
    sessions.select(a, s);
}

test "drafts and prompts to send later are there when the app opens again; one missed waits" {
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "state.json" });
    defer gpa.free(path);
    const note = try std.fs.path.join(gpa, &.{ dir, "note.txt" });
    defer gpa.free(note);
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "n" });
    {
        const a = try open(&env, path, dir);
        defer ct.freeApp(a);
        for ([_][]const u8{ "one", "two" }) |id| a.store.putSession(.{ .id = id, .agent = "claude", .cwd = dir, .title = id, .updated = 1 });
        a.store.save();
        sessions.listSaved(a, a.workspaces.items[0]);
        show(a, a.byId("one").?);
        draft.setText(a, "for one");
        try std.testing.expect(draft.attachFile(a, note, 1));
        show(a, a.byId("two").?);
        try holds(a, "");
        try std.testing.expectEqual(@as(usize, 0), a.attachments.items.len);
        draft.setText(a, "for two");
        // One's draft comes back as it was; undo brings none of two's.
        show(a, a.byId("one").?);
        try holds(a, "for one");
        try std.testing.expectEqual(@as(usize, 1), a.attachments.items.len);
        a.composer.undo();
        try holds(a, "for one");
        const two = a.byId("two").?;
        schedule.add(a, two, "in an hour", &.{}, a.now() + 3_600_000, false);
        schedule.add(a, two, "soon", &.{}, a.now() + 150, false);
        const pic = try gpa.alloc(state.Attachment, 1);
        pic[0] = .{ .mime = "image/png", .bytes = try gpa.dupe(u8, "x"), .name = try gpa.dupe(u8, "x") };
        schedule.add(a, two, "with a picture", pic, a.now() + 3_700_000, false);
        // A new session's, which has no id yet.
        const new = state.Session.create(gpa, a.newKey(), "claude");
        try a.workspaces.items[0].sessions.append(gpa, new);
        show(a, new);
        draft.setText(a, "not begun");
    }
    try io.sleep(.fromMilliseconds(200), .awake);
    {
        const a = try open(&env, path, dir);
        defer ct.freeApp(a);
        const two = a.byId("two").?;
        // Its time passed: it is there, and does not go on its own.
        schedule.due(a);
        try std.testing.expectEqual(@as(usize, 2), two.scheduled.items.len);
        try std.testing.expect(two.scheduled.items[0].missed);
        try std.testing.expectEqualStrings("soon", two.scheduled.items[0].text);
        try std.testing.expectEqual(@as(?usize, 1), schedule.next(two));
        try std.testing.expectEqualStrings("in an hour", two.scheduled.items[1].text);
        show(a, two);
        try holds(a, "for two\n\nwith a picture");
        show(a, a.byId("one").?);
        try holds(a, "for one");
        try std.testing.expectEqualStrings(note, a.attachments.items[0].path);
        const new = state.Session.create(gpa, a.newKey(), "claude");
        try a.workspaces.items[0].sessions.append(gpa, new);
        show(a, new);
        try holds(a, "not begun");
        // Archived, a session's draft leaves the composer, and is back with it.
        show(a, a.byId("one").?);
        sessions.removeSession(a, a.byId("one").?);
        try holds(a, "");
        try std.testing.expectEqual(@as(usize, 0), a.attachments.items.len);
        a.store.sessionMut("one").?.hidden = false;
        sessions.listSaved(a, a.workspaces.items[0]);
        show(a, a.byId("one").?);
        try holds(a, "for one");
        // Written as the app runs too, not only as it quits.
        draft.setText(a, "typed just now");
        _ = drafts.tick(a);
        a.drafts.since -= 2000;
        _ = drafts.tick(a);
        jobs.drain(io, 5);
        const text = try tmp.dir.readFileAlloc(io, "state-drafts.json", gpa, .limited(1 << 20));
        defer gpa.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "typed just now") != null);
        sessions.deleteSession(a, a.byId("one").?);
    }
    const a = try open(&env, path, dir);
    defer ct.freeApp(a);
    try std.testing.expect(a.byId("one") == null);
    for (a.drafts.waiting.items) |e| try std.testing.expect(!std.mem.eql(u8, e.id, "one"));
}

test "a draft goes along to another agent, and stays behind for another session" {
    var st: live.Setup = undefined;
    try st.init();
    defer st.deinit();
    const a = st.a;
    try std.testing.expect(@import("turns.zig").submit(a, "hello"));
    try live.until(st.s, live.answered);
    draft.setText(a, "and then");
    st.frames(2);
    agent.pickModel(a, "other", "mock-fast");
    try std.testing.expect(a.active != st.s);
    try holds(a, "and then");
    st.frames(2);
    sessions.select(a, st.s);
    try holds(a, "");
    draft.setText(a, "meant for the first");
    st.frames(2);
    nextUp(a);
    try holds(a, "and then");
    // The missed one says so, and goes when told to.
    schedule.put(a, a.active.?, "late", &.{}, a.now() - 60_000, false, true);
    st.frames(3);
    try std.testing.expect(st.tester.containsText("Missed"));
    try std.testing.expect(!st.tester.containsText("meant for the first"));
    try st.click("Send now");
    st.frames(2);
    try std.testing.expectEqual(@as(usize, 0), a.active.?.scheduled.items.len);
    try live.until(a.active.?, live.answered);
}

/// To the other session, as Ctrl+J does.
fn nextUp(a: *App) void {
    for (a.workspaces.items[0].sessions.items) |s| if (s != a.active) {
        s.unseen = true;
        return @import("../views/shell.zig").nextUp(a);
    };
}
