//! What a folder held before and after each turn, kept in its git
//! repository: whole work trees as git trees, under refs of the app's own
//! (`prefix`), so a turn can be taken back after the app has closed and git
//! has cleaned up. The user's branch, staging and stash are never touched,
//! and `git log` lists none of it. Every function blocks: call them off
//! the main thread.
const std = @import("std");
const git = @import("git.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const prefix = "refs/bm-relay/turns/";
/// An untracked file larger than this is noted, not kept: a build's output
/// nobody ignored would grow the repository by its size at every turn.
pub const max_file: u64 = 20 << 20;
/// How long a turn can be taken back.
pub const keep_ms: i64 = 30 * 86_400_000;
/// What stands for a file too large to keep.
const too_large = "bm-relay: too large to keep\n";

/// A git object's name.
pub const Id = struct {
    buf: [64]u8 = undefined,
    len: u8 = 0,

    pub fn of(s: []const u8) ?Id {
        if (s.len != 40 and s.len != 64) return null;
        var id: Id = .{ .len = @intCast(s.len) };
        for (s, 0..) |ch, i| {
            if (!std.ascii.isHex(ch)) return null;
            id.buf[i] = ch;
        }
        return id;
    }

    pub fn str(id: *const Id) []const u8 {
        return id.buf[0..id.len];
    }

    pub fn eql(a: Id, b: Id) bool {
        return std.mem.eql(u8, a.buf[0..a.len], b.buf[0..b.len]);
    }
};

/// One turn that changed files: which of the session's, its prompt's hash,
/// when, how much, and the trees around it.
pub const Turn = struct {
    index: u32,
    hash: u64,
    at: i64,
    files: u32 = 0,
    added: u32 = 0,
    removed: u32 = 0,
    before: Id,
    after: Id,
};

/// The same for the same words in every version of the app.
pub fn hashOf(prompt: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(std.mem.trim(u8, prompt, " \r\n\t"));
}

fn scratch(gpa: Allocator, io: Io, what: []const u8) ![]u8 {
    const N = struct {
        var next: std.atomic.Value(u32) = .init(0);
    };
    const now = Io.Clock.real.now(io).toMicroseconds();
    return std.fmt.allocPrint(gpa, "{s}{c}bm-relay-{s}-{d}-{d}", .{ git.temp_dir, std.fs.path.sep, what, now, N.next.fetchAdd(1, .monotonic) });
}

fn drop(gpa: Allocator, io: Io, path: []u8) void {
    Io.Dir.cwd().deleteFile(io, path) catch {};
    gpa.free(path);
}

fn sameDir(io: Io, a: []const u8, b: []const u8) bool {
    var ba: [std.fs.max_path_bytes]u8 = undefined;
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const ra = Io.Dir.cwd().realPathFile(io, a, &ba) catch return false;
    const rb = Io.Dir.cwd().realPathFile(io, b, &bb) catch return false;
    return std.ascii.eqlIgnoreCase(ba[0..ra], bb[0..rb]);
}

fn ok(gpa: Allocator, o: git.Out) bool {
    switch (o) {
        .ok => |s| gpa.free(s),
        .err => |e| {
            gpa.free(e);
            return false;
        },
    }
    return true;
}

/// The work tree at `cwd` as a tree: what git tracks and what it would,
/// not what it ignores. Null outside the top of a repository.
///
/// It is written through a copy of the user's index: git then reads only
/// the files that changed. The copy keeps the index's own time: git takes
/// a file as new as its index for one that may have changed, and against a
/// newer copy it would miss an edit made right after `git add`.
pub fn capture(gpa: Allocator, io: Io, cwd: []const u8) ?Id {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const where = switch (git.run(ar, io, cwd, &.{ "rev-parse", "--show-toplevel", "--git-path", "index" })) {
        .ok => |s| s,
        .err => return null,
    };
    var lines = std.mem.tokenizeAny(u8, where, "\r\n");
    const top = lines.next() orelse return null;
    if (!sameDir(io, top, cwd)) return null;
    // Files would be kept, and put back, without the filters they need.
    if (git.ownFilters(gpa, io, cwd)) return null;
    const theirs = std.fs.path.resolve(ar, &.{ cwd, lines.next() orelse return null }) catch return null;

    const index = scratch(gpa, io, "index") catch return null;
    defer drop(gpa, io, index);
    copyIndex(io, theirs, index);
    const with: []const [2][]const u8 = &.{.{ "GIT_INDEX_FILE", index }};

    const large = largeFiles(ar, io, cwd) orelse return null;
    if (large.len == 0) {
        if (!ok(ar, git.runWith(ar, io, cwd, &.{ "add", "-A" }, with))) return null;
    } else {
        const spec = scratch(gpa, io, "paths") catch return null;
        defer drop(gpa, io, spec);
        var text: std.ArrayList(u8) = .empty;
        text.appendSlice(ar, ":/\x00") catch return null;
        for (large) |p| text.print(ar, ":(top,exclude,literal){s}\x00", .{p}) catch return null;
        Io.Dir.cwd().writeFile(io, .{ .sub_path = spec, .data = text.items }) catch return null;
        const from = std.fmt.allocPrint(ar, "--pathspec-from-file={s}", .{spec}) catch return null;
        if (!ok(ar, git.runWith(ar, io, cwd, &.{ "add", "-A", from, "--pathspec-file-nul" }, with))) return null;
        const mark = markOf(ar, io, cwd) orelse return null;
        var rest = large;
        while (rest.len > 0) {
            const n = @min(rest.len, 50);
            var args: std.ArrayList([]const u8) = .empty;
            args.appendSlice(ar, &.{ "update-index", "--add" }) catch return null;
            for (rest[0..n]) |p| args.appendSlice(ar, &.{ "--cacheinfo", "100644", mark.str(), p }) catch return null;
            if (!ok(ar, git.runWith(ar, io, cwd, args.items, with))) return null;
            rest = rest[n..];
        }
    }
    return switch (git.runWith(ar, io, cwd, &.{"write-tree"}, with)) {
        .ok => |s| Id.of(std.mem.trim(u8, s, " \r\n\t")),
        .err => null,
    };
}

fn copyIndex(io: Io, from: []const u8, to: []const u8) void {
    const dir = Io.Dir.cwd();
    // None yet, in a new repository: git starts an empty one.
    const st = dir.statFile(io, from, .{}) catch return;
    dir.copyFile(from, dir, to, io, .{}) catch return dir.deleteFile(io, to) catch {};
    // Without its time it can't be trusted: git reads every file instead.
    setTime(io, to, st.mtime) catch dir.deleteFile(io, to) catch {};
}

/// Through the file opened: by its path, Zig's `Dir.setTimestamps` is not
/// written for Windows yet, and panics there, in a release build too.
fn setTime(io: Io, path: []const u8, mtime: Io.Timestamp) !void {
    const f = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer f.close(io);
    try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = mtime } });
}

/// The untracked files over `max_file`; null when git can't say.
fn largeFiles(ar: Allocator, io: Io, cwd: []const u8) ?[]const []const u8 {
    const text = switch (git.run(ar, io, cwd, &.{ "ls-files", "-z", "--others", "--exclude-standard" })) {
        .ok => |s| s,
        .err => return null,
    };
    if (text.len == 0) return &.{};
    var dir = Io.Dir.cwd().openDir(io, cwd, .{}) catch return null;
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, 0);
    while (it.next()) |p| {
        const st = dir.statFile(io, p, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .file and st.size > max_file) out.append(ar, p) catch return null;
    }
    return out.items;
}

fn markOf(ar: Allocator, io: Io, cwd: []const u8) ?Id {
    const path = scratch(ar, io, "mark") catch return null;
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = too_large }) catch return null;
    return switch (git.run(ar, io, cwd, &.{ "hash-object", "-w", "--no-filters", path })) {
        .ok => |s| Id.of(std.mem.trim(u8, s, " \r\n\t")),
        .err => null,
    };
}

// ---------------------------------------------------------------------------
// The turns kept.

/// `session` as part of a ref's name: git refuses some characters.
fn refPart(ar: Allocator, session: []const u8) []const u8 {
    const out = ar.dupe(u8, session) catch return "_";
    for (out) |*ch| if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '-') {
        ch.* = '_';
    };
    return if (out.len == 0) "_" else out;
}

/// Counts what `t` changed, and keeps it for `session`. False when its
/// changes can't be read.
pub fn keep(gpa: Allocator, io: Io, cwd: []const u8, session: []const u8, t: *Turn) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const stat = switch (git.run(ar, io, cwd, &.{ "diff", "--numstat", "-z", "--no-renames", t.before.str(), t.after.str() })) {
        .ok => |s| s,
        .err => return false,
    };
    for (git.parseNumstat(ar, stat)) |x| {
        t.files += 1;
        t.added +|= std.math.lossyCast(u32, x.added);
        t.removed +|= std.math.lossyCast(u32, x.removed);
    }
    // All of it in the name: read back with one command, and nothing in
    // the history but two trees.
    const name = std.fmt.allocPrint(ar, prefix ++ "{s}/{d}-{x}-{d}-{d}-{d}-{d}", .{ refPart(ar, session), t.index, t.hash, t.at, t.files, t.added, t.removed }) catch return true;
    const text = std.fmt.allocPrint(ar, "update {s}/before {s}\nupdate {s}/after {s}\n", .{ name, t.before.str(), name, t.after.str() }) catch return true;
    updateRefs(io, cwd, text);
    return true;
}

/// Runs `git update-ref --stdin` on `text`: any number of refs at once.
fn updateRefs(io: Io, cwd: []const u8, text: []const u8) void {
    const m = git.environ() orelse return;
    var child = std.process.spawn(io, .{
        .argv = &([_][]const u8{"git"} ++ git.no_hooks ++ [_][]const u8{ "update-ref", "--stdin" }),
        .cwd = .{ .path = cwd },
        .environ_map = m,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return;
    child.stdin.?.writeStreamingAll(io, text) catch {};
    child.stdin.?.close(io);
    child.stdin = null;
    _ = child.wait(io) catch {};
}

fn parseRef(name: []const u8) ?struct { session: []const u8, turn: Turn, after: bool } {
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    var parts = std.mem.splitScalar(u8, name[prefix.len..], '/');
    const session = parts.next() orelse return null;
    const what = parts.next() orelse return null;
    const end = parts.next() orelse return null;
    var f = std.mem.splitScalar(u8, what, '-');
    const P = struct {
        fn n(comptime T: type, x: ?[]const u8, base: u8) ?T {
            return std.fmt.parseInt(T, x orelse return null, base) catch null;
        }
    };
    return .{ .session = session, .after = std.mem.eql(u8, end, "after"), .turn = .{
        .index = P.n(u32, f.next(), 10) orelse return null,
        .hash = P.n(u64, f.next(), 16) orelse return null,
        .at = P.n(i64, f.next(), 10) orelse return null,
        .files = P.n(u32, f.next(), 10) orelse return null,
        .added = P.n(u32, f.next(), 10) orelse return null,
        .removed = P.n(u32, f.next(), 10) orelse return null,
        .before = .{},
        .after = .{},
    } };
}

/// The turns kept of `session`, first to last, in `gpa`'s memory. Those of
/// any session older than `keep_ms` go.
pub fn list(gpa: Allocator, io: Io, cwd: []const u8, session: []const u8, now: i64) []Turn {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const text = switch (git.run(ar, io, cwd, &.{ "for-each-ref", "--format=%(objectname) %(refname)", prefix })) {
        .ok => |s| s,
        .err => return &.{},
    };
    const mine = refPart(ar, session);
    var out: std.ArrayList(Turn) = .empty;
    var old: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |l| {
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse continue;
        const id = Id.of(l[0..sp]) orelse continue;
        const ref = parseRef(l[sp + 1 ..]) orelse continue;
        if (now - ref.turn.at > keep_ms) {
            old.print(ar, "delete {s}\n", .{l[sp + 1 ..]}) catch {};
            continue;
        }
        if (!std.mem.eql(u8, ref.session, mine)) continue;
        const t = for (out.items) |*t| {
            if (t.index == ref.turn.index and t.at == ref.turn.at) break t;
        } else blk: {
            out.append(gpa, ref.turn) catch continue;
            break :blk &out.items[out.items.len - 1];
        };
        if (ref.after) t.after = id else t.before = id;
    }
    if (old.items.len > 0) updateRefs(io, cwd, old.items);
    var i: usize = 0;
    while (i < out.items.len) {
        if (out.items[i].before.len == 0 or out.items[i].after.len == 0) _ = out.orderedRemove(i) else i += 1;
    }
    std.mem.sort(Turn, out.items, {}, struct {
        fn less(_: void, x: Turn, y: Turn) bool {
            return x.at < y.at;
        }
    }.less);
    return out.toOwnedSlice(gpa) catch blk: {
        out.deinit(gpa);
        break :blk &.{};
    };
}

/// Lets go of every turn of `session`.
pub fn forget(gpa: Allocator, io: Io, cwd: []const u8, session: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const under = std.fmt.allocPrint(ar, prefix ++ "{s}/", .{refPart(ar, session)}) catch return;
    const text = switch (git.run(ar, io, cwd, &.{ "for-each-ref", "--format=delete %(refname)", under })) {
        .ok => |s| s,
        .err => return,
    };
    if (text.len > 0) updateRefs(io, cwd, text);
}

// ---------------------------------------------------------------------------
// Taking turns back.

/// A file to put back.
pub const Item = struct {
    path: []const u8,
    /// What is done to it: M written over, D brought back, A deleted.
    code: u8,
    /// The tree it is taken from; null deletes it.
    from: ?Id,
    /// Whether it was there when the plan was made.
    had: bool,
    /// Changed since the agent last wrote it: that is lost.
    edited: bool,
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item = &.{},
    /// The work tree the plan was made on.
    now: Id = .{},
    /// Files the turns changed that can't be put back (too large to keep,
    /// a repository inside this one, or ignored by now).
    left: usize = 0,

    pub fn deinit(p: *Plan) void {
        p.arena.deinit();
    }

    pub fn edited(p: *const Plan) usize {
        var n: usize = 0;
        for (p.items) |i| n += @intFromBool(i.edited);
        return n;
    }
};

/// A file in a tree: its mode and content, or absent.
const Blob = struct {
    mode: []const u8 = "",
    id: []const u8 = "",

    fn gone(b: Blob) bool {
        return b.mode.len == 0;
    }
    fn eql(a: Blob, b: Blob) bool {
        return std.mem.eql(u8, a.mode, b.mode) and std.mem.eql(u8, a.id, b.id);
    }
};

const Touched = struct { want: Blob, from: Id, left: Blob };

/// What taking back `turns` (a session's, from one to its last) does: each
/// file they changed goes back to what it held before the first that
/// touched it. Files they did not change are left alone. Null when git
/// can't read them.
pub fn plan(gpa: Allocator, io: Io, cwd: []const u8, turns: []const Turn) ?Plan {
    const now = capture(gpa, io, cwd) orelse return null;
    var p: Plan = .{ .arena = .init(gpa), .now = now };
    fill(&p, io, cwd, turns) catch {
        p.deinit();
        return null;
    };
    return p;
}

fn fill(p: *Plan, io: Io, cwd: []const u8, turns: []const Turn) !void {
    const ar = p.arena.allocator();
    var touched: std.StringArrayHashMapUnmanaged(Touched) = .empty;
    for (turns) |*t| {
        const raw = switch (git.run(ar, io, cwd, &.{ "diff-tree", "-r", "-z", "--raw", "--no-renames", t.before.str(), t.after.str() })) {
            .ok => |s| s,
            .err => return error.Git,
        };
        var f = std.mem.tokenizeScalar(u8, raw, 0);
        while (f.next()) |head| {
            const path = f.next() orelse break;
            // ":100644 100644 <old> <new> M".
            var w = std.mem.tokenizeScalar(u8, head, ' ');
            const old_mode = (w.next() orelse continue)[1..];
            const new_mode = w.next() orelse continue;
            const old: Blob = blobOf(old_mode, w.next() orelse continue);
            const new: Blob = blobOf(new_mode, w.next() orelse continue);
            const e = try touched.getOrPut(ar, path);
            if (!e.found_existing) e.value_ptr.* = .{ .want = old, .from = t.before, .left = new };
            e.value_ptr.left = new;
        }
    }
    var here: std.StringHashMapUnmanaged(Blob) = .empty;
    const all = switch (git.run(ar, io, cwd, &.{ "ls-tree", "-r", "-z", p.now.str() })) {
        .ok => |s| s,
        .err => return error.Git,
    };
    var rows = std.mem.tokenizeScalar(u8, all, 0);
    while (rows.next()) |r| {
        // "100644 blob <id>\t<path>".
        const tab = std.mem.indexOfScalar(u8, r, '\t') orelse continue;
        if (!touched.contains(r[tab + 1 ..])) continue;
        var w = std.mem.tokenizeScalar(u8, r[0..tab], ' ');
        const mode = w.next() orelse continue;
        _ = w.next();
        try here.put(ar, r[tab + 1 ..], .{ .mode = mode, .id = w.next() orelse continue });
    }
    const mark = markOf(ar, io, cwd) orelse return error.Git;
    var dir = try Io.Dir.cwd().openDir(io, cwd, .{});
    defer dir.close(io);
    var out: std.ArrayList(Item) = .empty;
    var it = touched.iterator();
    while (it.next()) |e| {
        const x = e.value_ptr.*;
        const cur = here.get(e.key_ptr.*) orelse Blob{};
        if (cur.eql(x.want)) continue;
        const held = held: {
            for ([_]Blob{ x.want, cur }) |b| {
                if (std.mem.eql(u8, b.id, mark.str()) or std.mem.eql(u8, b.mode, "160000")) break :held false;
            }
            // On disk but not in the tree: git ignores it by now, so what it
            // holds is not known, and could not be brought back.
            if (cur.gone()) if (dir.statFile(io, e.key_ptr.*, .{ .follow_symlinks = false })) |_| break :held false else |_| {};
            break :held true;
        };
        if (!held) {
            p.left += 1;
            continue;
        }
        try out.append(ar, .{
            .path = e.key_ptr.*,
            .code = if (x.want.gone()) 'A' else if (cur.gone()) 'D' else 'M',
            .from = if (x.want.gone()) null else x.from,
            .had = !cur.gone(),
            .edited = !cur.eql(x.left),
        });
    }
    // What would be lost first, to be seen.
    std.mem.sort(Item, out.items, {}, struct {
        fn less(_: void, a: Item, b: Item) bool {
            if (a.edited != b.edited) return a.edited;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    p.items = out.items;
}

fn blobOf(mode: []const u8, id: []const u8) Blob {
    return if (std.mem.eql(u8, mode, "000000")) .{} else .{ .mode = mode, .id = id };
}

pub const Done = union(enum) {
    /// The work tree after it, and how many files it put back.
    ok: struct { after: Id, files: usize },
    /// The files are no longer as `expect` had them; nothing was touched.
    moved,
    err: []const u8,
};

/// Puts `items` back, if the work tree still is `expect`. One that fails
/// midway puts back what it did.
pub fn apply(gpa: Allocator, io: Io, cwd: []const u8, items: []const Item, expect: Id) Done {
    const now = capture(gpa, io, cwd) orelse return .{ .err = gpa.dupe(u8, "git could not read the folder's files") catch &.{} };
    if (!now.eql(expect)) return .moved;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var files: usize = 0;
    if (put(ar, io, cwd, items, &files)) |e| {
        var was: usize = 0;
        const back = put(ar, io, cwd, reversed(ar, items, now), &was);
        const text = if (back) |b| std.fmt.allocPrint(gpa, "{s}. Putting the files back failed too: {s}", .{ e, b }) else gpa.dupe(u8, e);
        return .{ .err = text catch &.{} };
    }
    const after = capture(gpa, io, cwd) orelse now;
    return .{ .ok = .{ .after = after, .files = files } };
}

/// What takes `items` back again: each file as `now`, before them, had it.
pub fn reversed(ar: Allocator, items: []const Item, now: Id) []Item {
    const out = ar.alloc(Item, items.len) catch return &.{};
    for (items, out) |i, *o| {
        o.* = i;
        o.from = if (i.had) now else null;
        o.had = i.from != null;
        o.edited = false;
    }
    return out;
}

/// Returns why it failed, in `ar`'s memory.
fn put(ar: Allocator, io: Io, cwd: []const u8, items: []const Item, files: *usize) ?[]const u8 {
    var dir = Io.Dir.cwd().openDir(io, cwd, .{}) catch return "Could not open the folder";
    defer dir.close(io);
    for (items) |i| if (i.from != null) {
        // git would remove the folder, and what the user keeps in it.
        const st = dir.statFile(io, i.path, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) return std.fmt.allocPrint(ar, "{s} is a folder now", .{i.path}) catch "A file is a folder now";
    };
    // What to ignore first: it says which of the files made were there
    // before, ignored, and are the user's.
    var rules = false;
    for (items) |i| if (isRules(i.path)) {
        rules = true;
        if (i.from == null) if (remove(ar, io, dir, i.path, files)) |e| return e;
    };
    if (git.ownFilters(ar, io, cwd)) return "This repository has git filters of its own, which the app does not run";
    const index = scratch(ar, io, "index") catch return "Out of memory";
    defer Io.Dir.cwd().deleteFile(io, index) catch {};
    const spec = scratch(ar, io, "paths") catch return "Out of memory";
    defer Io.Dir.cwd().deleteFile(io, spec) catch {};
    const by_file = std.fmt.allocPrint(ar, "--pathspec-from-file={s}", .{spec}) catch return "Out of memory";
    // One run a tree, the paths in a file: a command line holds only so many.
    for (items, 0..) |first, n| {
        const tree = first.from orelse continue;
        const seen = for (items[0..n]) |i| {
            if (i.from) |x| if (x.eql(tree)) break true;
        } else false;
        if (seen) continue;
        var text: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        for (items[n..]) |i| if (i.from) |x| if (x.eql(tree)) {
            text.print(ar, "{s}\x00", .{i.path}) catch return "Out of memory";
            count += 1;
        };
        Io.Dir.cwd().writeFile(io, .{ .sub_path = spec, .data = text.items }) catch return "Could not write a temporary file";
        // Through git, so its line endings and filters (LFS) apply.
        switch (git.runWith(ar, io, cwd, &.{ "checkout", tree.str(), by_file, "--pathspec-file-nul" }, &.{ .{ "GIT_INDEX_FILE", index }, .{ "GIT_LITERAL_PATHSPECS", "1" } })) {
            .ok => files.* += count,
            .err => |e| return e,
        }
    }
    var made: std.ArrayList([]const u8) = .empty;
    for (items) |i| if (i.from == null and !isRules(i.path)) made.append(ar, i.path) catch return "Out of memory";
    for (made.items) |p| {
        if (rules and ignored(ar, io, cwd, p)) continue;
        if (remove(ar, io, dir, p, files)) |e| return e;
    }
    return null;
}

fn isRules(path: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basenamePosix(path), ".gitignore");
}

/// Whether git ignores `path` as things stand; taken as so when it can't say.
fn ignored(ar: Allocator, io: Io, cwd: []const u8, path: []const u8) bool {
    return switch (git.run(ar, io, cwd, &.{ "check-ignore", "-q", "--no-index", "--", path })) {
        .ok => true,
        // It says nothing, and fails, for one that is not.
        .err => |e| !std.mem.eql(u8, e, "git failed"),
    };
}

/// Deletes the file, and the folders it leaves empty, as git does.
fn remove(ar: Allocator, io: Io, dir: Io.Dir, path: []const u8, files: *usize) ?[]const u8 {
    // Behind a link by now: not a file of this folder.
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, at, '/')) |i| : (at = i + 1) {
        const st = dir.statFile(io, path[0..i], .{ .follow_symlinks = false }) catch return null;
        if (st.kind != .directory) return std.fmt.allocPrint(ar, "{s} is behind a link now", .{path}) catch "A file is behind a link now";
    }
    dir.deleteFile(io, path) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return std.fmt.allocPrint(ar, "{s}: {s}", .{ path, @errorName(e) }) catch "Could not delete a file",
    };
    files.* += 1;
    var parent = std.fs.path.dirnamePosix(path);
    while (parent) |d| : (parent = std.fs.path.dirnamePosix(d)) dir.deleteDir(io, d) catch break;
    return null;
}
