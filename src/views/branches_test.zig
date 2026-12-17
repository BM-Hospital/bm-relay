//! The branch menu's git, on real repositories: ↻ fetches what others
//! pushed, a remote's branch is tracked as it is chosen, ✕ deletes a
//! merged branch at once and asks first about an unmerged one.
const std = @import("std");
const builtin = @import("builtin");
const mainthread = @import("mainthread");
const branches = @import("branches.zig");
const git = @import("../host/git.zig");
const jobs = @import("../host/jobs.zig");
const ct = @import("changes_test.zig");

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

/// The jobs' work, then what they do on the main thread.
fn settle() void {
    jobs.drain(io, 20);
    flush();
    jobs.drain(io, 20);
    flush();
}

fn sh(cwd: []const u8, args: []const []const u8) !void {
    switch (git.run(gpa, io, cwd, args)) {
        .ok => |s| gpa.free(s),
        .err => |e| {
            std.debug.print("git {s}: {s}\n", .{ args[0], e });
            gpa.free(e);
            return error.Git;
        },
    }
}

const who = [_][]const u8{ "-c", "user.email=t@example.com", "-c", "user.name=T" };

fn commit(cwd: []const u8, msg: []const u8) !void {
    try sh(cwd, &(who ++ [_][]const u8{ "commit", "--allow-empty", "-q", "-m", msg }));
}

fn has(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

test "fetch, track a remote's branch, delete a merged one, and ask before an unmerged one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const up = try std.fs.path.join(gpa, &.{ base, "up" });
    defer gpa.free(up);
    const work = try std.fs.path.join(gpa, &.{ base, "work" });
    defer gpa.free(work);
    try tmp.dir.createDirPath(io, "up");
    sh(up, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try commit(up, "first");
    try sh(up, &.{ "branch", "feat/others" });
    try sh(base, &.{ "clone", "-q", up, work });
    // Pushed by someone else after the clone.
    try sh(up, &.{ "switch", "-q", "-c", "feat/late" });
    try commit(up, "late");
    try sh(up, &.{ "switch", "-q", "main" });
    // Here: one branch merged into main, one with a commit of its own.
    try sh(work, &.{ "branch", "merged" });
    try sh(work, &.{ "switch", "-q", "-c", "unmerged" });
    try commit(work, "mine");
    try sh(work, &.{ "switch", "-q", "main" });

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const w = a.workspaces.items[0];
    gpa.free(w.path);
    w.path = try gpa.dupe(u8, work);

    {
        const local = git.branches(gpa, io, work);
        defer git.freeList(gpa, local);
        const remote = git.remoteBranches(gpa, io, work, local);
        defer git.freeList(gpa, remote);
        try std.testing.expect(has(remote, "origin/feat/others"));
        try std.testing.expect(!has(remote, "origin/feat/late"));
        // Its local twin hides origin/main.
        try std.testing.expect(!has(remote, "origin/main"));
    }
    branches.fetch(a, w);
    try std.testing.expect(a.branch_fetching != null);
    settle();
    try std.testing.expect(a.branch_fetching == null);
    {
        const local = git.branches(gpa, io, work);
        defer git.freeList(gpa, local);
        const remote = git.remoteBranches(gpa, io, work, local);
        defer git.freeList(gpa, remote);
        try std.testing.expect(has(remote, "origin/feat/late"));
    }
    branches.trackRemote(a, w, "origin/feat/late");
    settle();
    {
        const now = git.branch(gpa, io, work).?;
        defer gpa.free(now);
        try std.testing.expectEqualStrings("feat/late", now);
    }
    branches.switchTo(a, w, "main");
    branches.deleteBranch(a, w, "merged", false);
    settle();
    branches.deleteBranch(a, w, "unmerged", false);
    settle();
    {
        const local = git.branches(gpa, io, work);
        defer git.freeList(gpa, local);
        try std.testing.expect(!has(local, "merged"));
        // Not deleted: asked about.
        try std.testing.expect(has(local, "unmerged"));
    }
    try std.testing.expect(a.dialog != null and a.dialog.? == .delete_branch);
    try std.testing.expectEqualStrings("unmerged", a.branch_doomed.?[1]);
    a.dialog = null;
    branches.deleteDoomed(a);
    try std.testing.expect(a.branch_doomed == null);
    settle();
    const local = git.branches(gpa, io, work);
    defer git.freeList(gpa, local);
    try std.testing.expect(!has(local, "unmerged"));
}
