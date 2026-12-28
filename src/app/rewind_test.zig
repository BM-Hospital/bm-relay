//! Taking turns back from the window, with the mock agent, which writes
//! files the moment a prompt reaches it; staying awake; the next session
//! that needs the user.
const std = @import("std");
const git = @import("../host/git.zig");
const jobs = @import("../host/jobs.zig");
const awake = @import("awake.zig");
const rewind = @import("rewind.zig");
const turns = @import("turns.zig");
const state = @import("state.zig");
const shell = @import("../views/shell.zig");
const ct = @import("continue_test.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

/// `st`, its folder a repository with a.txt in it.
fn repo(st: *ct.Setup) !void {
    try st.init();
    errdefer st.deinit();
    git.init(gpa, &st.env);
    try ready(st);
    try write(st, ".gitignore", "log\n");
    try write(st, "a.txt", "a0\n");
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "config", "core.autocrlf", "false" }, &.{ "add", "-A" }, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "x" } }) |args| {
        switch (git.run(gpa, io, st.a.workspaces.items[0].path, args)) {
            .ok => |s| gpa.free(s),
            .err => |e| {
                gpa.free(e);
                return error.Git;
            },
        }
    }
}

/// The agent has given the session its id: a prompt goes at once.
fn ready(st: *ct.Setup) !void {
    @import("agent.zig").create(st.a, st.s);
    try ct.until(st.s, struct {
        fn f(s: *state.Session) bool {
            return s.id != null and !s.opening;
        }
    }.f);
}

fn done(st: *ct.Setup) void {
    st.deinit();
    git.deinit();
}

fn write(st: *ct.Setup, path: []const u8, text: []const u8) !void {
    try st.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
}

fn expect(st: *ct.Setup, path: []const u8, text: ?[]const u8) !void {
    const got = st.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |e| {
        if (text == null and e == error.FileNotFound) return;
        return e;
    };
    defer gpa.free(got);
    try std.testing.expectEqualStrings(text orelse "(no file)", got);
}

/// Its turn is over, and the files it left are read.
fn read(s: *state.Session) bool {
    return ct.answered(s) and rewind.can(s);
}

/// Its turns are over, and what they changed is kept.
fn kept(comptime n: usize) fn (*state.Session) bool {
    return struct {
        fn f(s: *state.Session) bool {
            return ct.answered(s) and s.files.kept.items.len == n;
        }
    }.f;
}

fn undoable(s: *state.Session) bool {
    return s.files.undo != null;
}

fn undone(s: *state.Session) bool {
    return s.files.undo == null;
}

var asked: *@import("app.zig").App = undefined;
fn asking(_: *state.Session) bool {
    return asked.restoring != null;
}

test "a prompt waits for its files: a turn, not the last, goes back from the window, and undoes" {
    var st: ct.Setup = undefined;
    try repo(&st);
    defer done(&st);
    asked = st.a;
    try std.testing.expect(turns.submit(st.a, "write a.txt a1\nwrite new.txt n1"));
    // Not sent yet: what it finds is being read.
    try std.testing.expect(st.s.files.held != null and st.s.thread.running());
    // One that comes while the turn runs goes right after it.
    try std.testing.expect(turns.submit(st.a, "write a.txt a2"));
    try ct.until(st.s, kept(2));
    try std.testing.expect(turns.submit(st.a, "just talk"));
    try ct.until(st.s, read);
    try std.testing.expectEqual(@as(u32, 0), st.s.files.kept.items[0].index);
    try std.testing.expectEqual(@as(u32, 2), st.s.files.kept.items[0].files);
    try std.testing.expectEqual(@as(u32, 1), st.s.files.kept.items[1].files);
    // The user's own, before going back.
    try write(&st, "mine.txt", "m\n");
    st.frames(3);
    try std.testing.expect(st.tester.containsText("2 files changed"));

    rewind.ask(st.a, st.s, 0);
    try ct.until(st.s, asking);
    st.frames(3);
    try std.testing.expect(st.tester.containsText("Restore 2 files?"));
    try st.tester.clickText("Cancel");
    st.frames(2);
    try expect(&st, "a.txt", "a2\n");

    // Not while another session works in the same folder.
    rewind.clearAsked(st.a);
    const other = state.Session.create(gpa, st.a.newKey(), "mock");
    try st.a.workspaces.items[0].sessions.append(gpa, other);
    _ = other.thread.begin("busy", 0);
    rewind.ask(st.a, st.s, 0);
    jobs.drain(io, 10);
    try std.testing.expect(st.a.restoring == null and st.a.dialog == null);
    other.thread.finish(.{ .stop = "end_turn" }, 0);

    try st.tester.clickText("Restore files to before this");
    try ct.until(st.s, asking);
    const first = st.a.restoring.?.index == 0;
    st.frames(3);
    try st.tester.clickText("Restore");
    st.frames(2);
    try ct.until(st.s, undoable);
    try expect(&st, "a.txt", if (first) "a0\n" else "a1\n");
    try expect(&st, "new.txt", if (first) null else "n1\n");
    try expect(&st, "mine.txt", "m\n");
    st.frames(3);
    try st.tester.clickText("Undo");
    st.frames(2);
    try ct.until(st.s, undone);
    jobs.drain(io, 10);
    try ct.until(st.s, ct.answered);
    try expect(&st, "a.txt", "a2\n");
    try expect(&st, "new.txt", "n1\n");
}

test "a prompt sent while files are put back waits for them, and its turn goes back to them" {
    var st: ct.Setup = undefined;
    try repo(&st);
    defer done(&st);
    asked = st.a;
    try std.testing.expect(turns.submit(st.a, "write a.txt a1"));
    try ct.until(st.s, kept(1));
    rewind.ask(st.a, st.s, 0);
    try ct.until(st.s, asking);
    st.a.dialog = null;
    rewind.confirmed(st.a);
    try std.testing.expect(!rewind.can(st.s));
    try std.testing.expect(turns.submit(st.a, "write a.txt a2"));
    try std.testing.expect(st.s.files.held != null);
    try ct.until(st.s, kept(2));
    try expect(&st, "a.txt", "a2\n");
    rewind.ask(st.a, st.s, 1);
    try ct.until(st.s, asking);
    st.a.dialog = null;
    rewind.confirmed(st.a);
    try ct.until(st.s, undoable);
    try expect(&st, "a.txt", "a0\n");
}

test "the turns kept are there again when the session is loaded" {
    var st: ct.Setup = undefined;
    try repo(&st);
    defer done(&st);
    try std.testing.expect(turns.submit(st.a, "write a.txt a1"));
    try ct.until(st.s, kept(1));
    jobs.drain(io, 10);
    st.s.files.kept.clearRetainingCapacity();
    rewind.load(st.a, st.s);
    try ct.until(st.s, kept(1));
    try std.testing.expectEqual(@as(u32, 0), st.s.files.kept.items[0].index);
}

test "stopped before it went, a prompt never reaches the agent; the next does" {
    var st: ct.Setup = undefined;
    try repo(&st);
    defer done(&st);
    try std.testing.expect(turns.submit(st.a, "write a.txt never"));
    turns.stopIn(st.a, st.s);
    try std.testing.expect(!st.s.thread.running() and st.s.files.held == null);
    try std.testing.expect(turns.submit(st.a, "write b.txt b1"));
    try ct.until(st.s, kept(1));
    try expect(&st, "a.txt", "a0\n");
    try expect(&st, "b.txt", "b1\n");
    const log = try st.log();
    defer gpa.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "never") == null);
}

test "files that take too long to read hold the prompt no longer than that" {
    var st: ct.Setup = undefined;
    try repo(&st);
    defer done(&st);
    try std.testing.expect(turns.submit(st.a, "write a.txt a1"));
    st.s.files.held.?.since -= rewind.wait_ms;
    rewind.due(st.a);
    try std.testing.expect(st.s.files.held == null and st.s.thread.running());
    try ct.until(st.s, ct.answered);
    jobs.drain(io, 10);
    // It went unread, so it can't be taken back, rather than wrongly.
    try std.testing.expectEqual(@as(usize, 0), st.s.files.kept.items.len);
    try expect(&st, "a.txt", "a1\n");
}

test "awake while an agent works or a prompt waits its time, not while it waits on the user" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    try ready(&st);
    try std.testing.expect(!awake.wanted(st.a));
    try std.testing.expect(turns.submit(st.a, "work"));
    try std.testing.expect(st.a.awake.on);
    st.a.store.data.stay_awake = false;
    try std.testing.expect(!awake.wanted(st.a));
    st.a.store.data.stay_awake = true;
    try ct.until(st.s, ct.answered);
    try std.testing.expect(!st.a.awake.on);
    @import("schedule.zig").add(st.a, st.s, "later", &.{}, st.a.now() + 3_600_000, false);
    try std.testing.expect(awake.wanted(st.a));
}

test "Ctrl+J goes through the sessions that need the user: failed, then done, the oldest first" {
    var st: ct.Setup = undefined;
    try st.init();
    defer st.deinit();
    const ws = st.a.workspaces.items[0];
    var made: [3]*state.Session = undefined;
    for (&made, 0..) |*m, i| {
        const s = state.Session.create(gpa, st.a.newKey(), "mock");
        try ws.sessions.append(gpa, s);
        s.setError("shown, not connected");
        s.thread.finish(.{ .stop = "end_turn" }, 0);
        s.unseen = true;
        s.updated = @intCast(100 - i);
        m.* = s;
    }
    made[0].setError(null);
    made[0].opening = false;
    made[0].loaded = true;
    // Failed: 2 is older than 1. Done: 0.
    shell.nextUp(st.a);
    try std.testing.expect(st.a.active == made[2]);
    shell.nextUp(st.a);
    try std.testing.expect(st.a.active == made[1]);
    shell.nextUp(st.a);
    try std.testing.expect(st.a.active == made[0]);
    shell.nextUp(st.a);
    try std.testing.expect(st.a.active == made[0]);
    st.frames(2);
}
