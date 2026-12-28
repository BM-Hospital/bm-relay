//! What a folder held around turns, kept and put back, on real repositories.
const std = @import("std");
const git = @import("git.zig");
const cp = @import("checkpoint.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

pub const Repo = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    path: [:0]u8,

    pub fn init(r: *Repo) !void {
        r.env = try std.testing.environ.createMap(gpa);
        errdefer r.env.deinit();
        git.init(gpa, &r.env);
        errdefer git.deinit();
        r.tmp = std.testing.tmpDir(.{});
        errdefer r.tmp.cleanup();
        r.path = try r.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(r.path);
        try r.sh(&.{ "init", "-q" });
        // Git for Windows turns line ends into its own unless told not to.
        try r.sh(&.{ "config", "core.autocrlf", "false" });
    }

    pub fn deinit(r: *Repo) void {
        gpa.free(r.path);
        r.tmp.cleanup();
        git.deinit();
        r.env.deinit();
    }

    fn sh(r: *Repo, args: []const []const u8) !void {
        gpa.free(try r.out(args));
    }

    fn out(r: *Repo, args: []const []const u8) ![]u8 {
        switch (git.run(gpa, io, r.path, args)) {
            .ok => |s| return s,
            .err => |e| {
                std.debug.print("git {s}: {s}\n", .{ args[0], e });
                gpa.free(e);
                return error.Git;
            },
        }
    }

    fn commit(r: *Repo) !void {
        try r.sh(&.{ "add", "-A" });
        try r.sh(&.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "x" });
    }

    fn write(r: *Repo, path: []const u8, text: []const u8) !void {
        if (std.fs.path.dirnamePosix(path)) |d| try r.tmp.dir.createDirPath(io, d);
        try r.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }

    fn expect(r: *Repo, path: []const u8, text: ?[]const u8) !void {
        const got = r.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |e| {
            if (text == null and e == error.FileNotFound) return;
            std.debug.print("{s}: {s}\n", .{ path, @errorName(e) });
            return e;
        };
        defer gpa.free(got);
        try std.testing.expectEqualStrings(text orelse "(no file)", got);
    }

    fn capture(r: *Repo) !cp.Id {
        return cp.capture(gpa, io, r.path) orelse error.Git;
    }

    fn turn(r: *Repo, index: u32, before: cp.Id) !cp.Turn {
        return .{ .index = index, .hash = cp.hashOf("p"), .at = index, .before = before, .after = try r.capture() };
    }

    fn back(r: *Repo, turns: []const cp.Turn) !cp.Plan {
        return cp.plan(gpa, io, r.path, turns) orelse error.Git;
    }

    fn apply(r: *Repo, items: []const cp.Item, expected: cp.Id) !cp.Id {
        switch (cp.apply(gpa, io, r.path, items, expected)) {
            .ok => |d| return d.after,
            .moved => return error.Moved,
            .err => |e| {
                std.debug.print("{s}\n", .{e});
                gpa.free(e);
                return error.Failed;
            },
        }
    }
};

/// A name git would take for a pattern; Windows allows no `*` in one.
const odd = if (@import("builtin").os.tag == .windows) "odd [1].txt" else "odd [1]*.txt";

test "a file edited right after git add, as long as before, is captured as it is" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    for (0..3) |i| {
        try r.write("f", "aaaa");
        try r.sh(&.{ "add", "f" });
        const text = [_]u8{ 'b', 'b', 'b', '0' + @as(u8, @intCast(i)) };
        try r.write("f", &text);
        // The copy of the index is made in a later second than the edit.
        try io.sleep(.fromMilliseconds(1050), .awake);
        const tree = try r.capture();
        const got = try r.out(&.{ "cat-file", "-p", c: {
            var buf: [70]u8 = undefined;
            break :c try std.fmt.bufPrint(&buf, "{s}:f", .{tree.str()});
        } });
        defer gpa.free(got);
        try std.testing.expectEqualStrings(&text, got);
    }
}

test "turns go back file by file: what they did not touch stays, and undo brings all of it again" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.write("a.txt", "a0\n");
    try r.write("b.txt", "b0\n");
    try r.write("mine.txt", "m0\n");
    try r.write(odd, "o0\n");
    try r.commit();
    // Staged by the user, and left so.
    try r.write("mine.txt", "m1\n");
    try r.sh(&.{ "add", "mine.txt" });
    const staged = try r.out(&.{ "diff", "--cached" });
    defer gpa.free(staged);

    var kept: [2]cp.Turn = undefined;
    const s0 = try r.capture();
    try r.write("a.txt", "a1\n");
    try r.write("deep/er/new.txt", "n1\n");
    try r.write(odd, "o1\n");
    kept[0] = try r.turn(0, s0);
    // The user's, between the turns: the second does not touch it.
    try r.write("mine.txt", "m2\n");
    try r.write("b.txt", "b-user\n");
    const s1 = try r.capture();
    try r.write("a.txt", "a2\n");
    try r.write("b.txt", "b2\n");
    try r.tmp.dir.deleteFile(io, odd);
    kept[1] = try r.turn(1, s1);
    // And after them: one the agent wrote, and one it did not.
    try r.write("a.txt", "a-user\n");
    try r.write("mine.txt", "m3\n");

    // The second alone.
    {
        var p = try r.back(kept[1..]);
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 3), p.items.len);
        try std.testing.expectEqual(@as(usize, 1), p.edited());
        try std.testing.expectEqualStrings("a.txt", p.items[0].path);
        const after = try r.apply(p.items, p.now);
        try r.expect("a.txt", "a1\n");
        try r.expect("b.txt", "b-user\n");
        try r.expect(odd, "o1\n");
        try r.expect("deep/er/new.txt", "n1\n");
        try r.expect("mine.txt", "m3\n");
        const undo = cp.reversed(p.arena.allocator(), p.items, p.now);
        const again = try r.apply(undo, after);
        try std.testing.expect(again.eql(p.now));
        try r.expect("a.txt", "a-user\n");
        try r.expect(odd, null);
    }
    // Both: to before the first.
    var p = try r.back(&kept);
    defer p.deinit();
    const after = try r.apply(p.items, p.now);
    try r.expect("a.txt", "a0\n");
    // First touched by the second turn: as that found it, the user's edit in.
    try r.expect("b.txt", "b-user\n");
    try r.expect(odd, "o0\n");
    try r.expect("mine.txt", "m3\n");
    // The file made is gone, with the folders it leaves empty.
    try r.expect("deep/er/new.txt", null);
    try std.testing.expectError(error.FileNotFound, r.tmp.dir.access(io, "deep", .{}));
    const now_staged = try r.out(&.{ "diff", "--cached" });
    defer gpa.free(now_staged);
    try std.testing.expectEqualStrings(staged, now_staged);
    // Nothing is touched once the files have moved on.
    try r.write("mine.txt", "m4\n");
    const undo = cp.reversed(p.arena.allocator(), p.items, p.now);
    try std.testing.expectError(error.Moved, r.apply(undo, after));
    try r.expect("a.txt", "a0\n");
}

test "a file of the user's that was ignored is never deleted, nor one too large to keep" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.write(".gitignore", ".env\n");
    try r.write("a.txt", "a0\n");
    try r.commit();
    try r.write(".env", "SECRET\n");
    const big = try gpa.alloc(u8, cp.max_file + 1);
    defer gpa.free(big);
    @memset(big, 'x');
    try r.write("big.bin", big);

    const s0 = try r.capture();
    // The turn stops ignoring it: it now looks like a file the turn made.
    try r.write(".gitignore", "\n");
    try r.write("made.txt", "x\n");
    // And makes a small one of the large one.
    try r.write("big.bin", "small\n");
    const t = try r.turn(0, s0);
    var p = try r.back(&.{t});
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.left);
    _ = try r.apply(p.items, p.now);
    try r.expect(".gitignore", ".env\n");
    try r.expect("made.txt", null);
    try r.expect(".env", "SECRET\n");
    try r.expect("big.bin", "small\n");
}

test "one that fails midway leaves the files as they were" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.write("a.txt", "a0\n");
    try r.write("b", "b0\n");
    try r.commit();
    const s0 = try r.capture();
    try r.write("a.txt", "a1\n");
    try r.tmp.dir.deleteFile(io, "b");
    const t = try r.turn(0, s0);
    // A folder stands where the file was, with something in it.
    try r.write("b/keep.txt", "k\n");
    var p = try r.back(&.{t});
    defer p.deinit();
    switch (cp.apply(gpa, io, r.path, p.items, p.now)) {
        .err => |e| gpa.free(e),
        else => try std.testing.expectEqual(@as(usize, 1), p.left),
    }
    try r.expect("b/keep.txt", "k\n");
}

test "turns are kept through git's clean-up, out of the log, and go when old or forgotten" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.write("a.txt", "one\ntwo\n");
    try r.commit();
    const s0 = try r.capture();
    try r.write("a.txt", "one\n2\nthree\n");
    var t = try r.turn(4, s0);
    const day = 86_400_000;
    t.at = 100 * day;
    try std.testing.expect(cp.keep(gpa, io, r.path, "ses/1", &t));
    var old = t;
    old.at = 60 * day;
    old.index = 1;
    old.files = 0;
    try std.testing.expect(cp.keep(gpa, io, r.path, "ses/1", &old));
    try r.sh(&.{ "gc", "-q", "--prune=now" });

    const list = cp.list(gpa, io, r.path, "ses/1", 101 * day);
    defer gpa.free(list);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(t.index, list[0].index);
    try std.testing.expectEqual(t.hash, list[0].hash);
    try std.testing.expectEqual([3]u32{ 1, 2, 1 }, [3]u32{ list[0].files, list[0].added, list[0].removed });
    const refs = try r.out(&.{ "for-each-ref", cp.prefix });
    defer gpa.free(refs);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, refs, "\n"));
    const log = try r.out(&.{ "log", "--all", "--oneline" });
    defer gpa.free(log);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "\n"));

    var p = try r.back(list);
    defer p.deinit();
    _ = try r.apply(p.items, p.now);
    try r.expect("a.txt", "one\ntwo\n");

    cp.forget(gpa, io, r.path, "ses/1");
    const none = cp.list(gpa, io, r.path, "ses/1", 101 * day);
    defer gpa.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "a new repository with no commit, and a folder that is none" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    const s0 = try r.capture();
    try r.write("a.txt", "a\n");
    const t = try r.turn(0, s0);
    var p = try r.back(&.{t});
    defer p.deinit();
    _ = try r.apply(p.items, p.now);
    try r.expect("a.txt", null);
    try r.tmp.dir.createDirPath(io, "inside");
    const inside = try std.fs.path.join(gpa, &.{ r.path, "inside" });
    defer gpa.free(inside);
    try std.testing.expect(cp.capture(gpa, io, inside) == null);
}
