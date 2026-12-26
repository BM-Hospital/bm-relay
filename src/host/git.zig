//! Git through its command line: the branch, what changed, diffs,
//! staging (what a turn changed: `checkpoint.zig`). Every function blocks:
//! call them off the main thread.
//!
//! A repository's own config can name programs git runs as it only reads
//! (`core.fsmonitor`, a filter, an external diff, a hook), and a folder
//! someone sent brings its config along. So what the app runs on its own is
//! guarded: the repository's programs do not run (`guard`). What the user
//! asks for (`asked`: staging, switching, fetching) runs as in a terminal.
const std = @import("std");
const Io = std.Io;

/// The environment git runs with: the app's, with prompts off. Set once
/// by `init`, then only read.
var env: ?std.process.Environ.Map = null;
/// The same for guarded runs: they reach no remote. A partial clone would
/// fetch what it lacks, through programs its config names.
var guarded_env: ?std.process.Environ.Map = null;
pub var temp_dir: []const u8 = ".";

pub fn init(gpa: std.mem.Allocator, base: *const std.process.Environ.Map) void {
    var m = base.clone(gpa) catch return;
    m.put("GIT_TERMINAL_PROMPT", "0") catch {};
    m.put("GIT_OPTIONAL_LOCKS", "0") catch {};
    m.put("LC_ALL", "C") catch {};
    env = m;
    if (m.clone(gpa)) |copy| {
        var g = copy;
        g.put("GIT_NO_LAZY_FETCH", "1") catch {};
        g.put("GIT_ALLOW_PROTOCOL", "none") catch {};
        guarded_env = g;
    } else |_| {}
    temp_dir = base.get("TEMP") orelse base.get("TMPDIR") orelse base.get("TMP") orelse "/tmp";
}

/// The environment, for a guarded command run elsewhere (with `no_hooks`).
pub fn environ() ?*const std.process.Environ.Map {
    return if (guarded_env) |*m| m else null;
}

pub fn deinit() void {
    if (env) |*m| m.deinit();
    env = null;
    if (guarded_env) |*m| m.deinit();
    guarded_env = null;
    lookups = @splat(.{});
}

pub const Change = struct {
    path: []const u8,
    code: u8,
    staged: bool,
    added: usize,
    removed: usize,
};

/// `fold`: a run of unchanged lines the view leaves out, `old` of them
/// from line `new` on (see views/diff.zig).
pub const Line = enum { context, added, removed, hunk, fold };

pub const DiffLine = struct {
    kind: Line,
    old: ?usize = null,
    new: ?usize = null,
    text: []const u8,
};

/// What a command printed, or why it failed.
pub const Out = union(enum) { ok: []u8, err: []const u8 };

/// Commands the user, or a lead the user set to work, asked for.
const asked = [_][]const u8{ "add", "branch", "checkout", "commit", "fetch", "merge", "restore", "switch", "worktree" };
/// Those that may run the repository's filters or its file monitor.
const reads_files = [_][]const u8{ "add", "checkout", "diff", "ls-files", "status", "update-index" };

pub const no_hooks = [_][]const u8{ "-c", "core.hooksPath=/dev/null", "-c", "log.showSignature=false" };

fn oneOf(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// The command in `args`, past the settings given ahead of it.
fn command(args: []const []const u8) usize {
    var i: usize = 0;
    while (i + 2 < args.len and std.mem.eql(u8, args[i], "-c")) i += 2;
    return i;
}

/// What a repository's config sets that would run a program, put back to
/// what the user's own config says, or to nothing.
const Own = struct {
    /// As git takes them: "-c", "key=value".
    args: []const []const u8 = &.{},
    /// It has filters of its own, which are off then.
    filters: bool = false,
};

/// What `own` found lately: a refresh runs several commands in a moment.
const Lookup = struct { cwd: u64 = 0, at: i64 = 0, clean: bool = false };
var lookups: [8]Lookup = @splat(.{});
var lookups_lock: Io.Mutex = .init;
const lookup_ms = 1000;

fn own(ar: std.mem.Allocator, io: Io, cwd: []const u8) error{ OutOfMemory, Refused }!Own {
    const id = std.hash.Wyhash.hash(1, cwd);
    const now = Io.Clock.awake.now(io).toMilliseconds();
    {
        lookups_lock.lockUncancelable(io);
        defer lookups_lock.unlock(io);
        for (lookups) |l| if (l.cwd == id and l.clean and now - l.at < lookup_ms) return .{};
    }
    const found = try read(ar, io, cwd);
    // Only that there is nothing is kept: the usual answer.
    lookups_lock.lockUncancelable(io);
    defer lookups_lock.unlock(io);
    var slot = &lookups[0];
    for (&lookups) |*l| {
        if (l.cwd == id) {
            slot = l;
            break;
        }
        if (l.at < slot.at) slot = l;
    }
    slot.* = .{ .cwd = id, .at = now, .clean = found.args.len == 0 };
    return found;
}

fn read(ar: std.mem.Allocator, io: Io, cwd: []const u8) error{ OutOfMemory, Refused }!Own {
    const text = switch (exec(ar, io, cwd, &.{ "config", "--show-scope", "-z", "--get-regexp", "^(core\\.fsmonitor|filter\\..+\\.(clean|smudge|process))$" }, environ())) {
        .ok => |s| s,
        // It fails without a word when nothing is set.
        .err => |e| return if (std.mem.eql(u8, e, "git failed")) .{} else error.Refused,
    };
    return parseOwn(ar, text);
}

/// Reads git's "scope NUL key LF value NUL" list.
fn parseOwn(ar: std.mem.Allocator, text: []const u8) error{ OutOfMemory, Refused }!Own {
    const Set = struct { theirs: bool, key: []const u8, value: []const u8 };
    var sets: std.ArrayList(Set) = .empty;
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |scope| {
        const kv = it.next() orelse break;
        const nl = std.mem.indexOfScalar(u8, kv, '\n');
        const mine = std.mem.eql(u8, scope, "global") or std.mem.eql(u8, scope, "system") or std.mem.eql(u8, scope, "command");
        try sets.append(ar, .{ .theirs = !mine, .key = kv[0 .. nl orelse kv.len], .value = if (nl) |i| kv[i + 1 ..] else "true" });
    }
    var out: std.ArrayList([]const u8) = .empty;
    var filters = false;
    for (sets.items) |x| {
        if (!x.theirs) continue;
        const monitor = std.mem.eql(u8, x.key, "core.fsmonitor");
        // Git's own monitor, or none: no program of theirs.
        if (monitor and (std.mem.eql(u8, x.value, "true") or std.mem.eql(u8, x.value, "false"))) continue;
        // Can't be named on a command line, so can't be put back.
        if (std.mem.indexOfScalar(u8, x.key, '=') != null) return error.Refused;
        var to: ?[]const u8 = null;
        for (sets.items) |y| if (!y.theirs and std.mem.eql(u8, x.key, y.key)) {
            to = y.value;
        };
        try out.appendSlice(ar, &.{ "-c", try std.fmt.allocPrint(ar, "{s}={s}", .{ x.key, to orelse if (monitor) "false" else "" }) });
        if (monitor) continue;
        if (to != null and std.mem.eql(u8, to.?, x.value)) continue;
        filters = true;
        // Else git fails on a file whose filter is missing.
        const name = x.key[0..std.mem.lastIndexOfScalar(u8, x.key, '.').?];
        if (to == null) try out.appendSlice(ar, &.{ "-c", try std.fmt.allocPrint(ar, "{s}.required=false", .{name}) });
    }
    return .{ .args = out.items, .filters = filters };
}

/// Whether the repository at `cwd` has filters of its own (git-crypt's):
/// guarded, git would read and write its files without them. True when it
/// can't be told.
pub fn ownFilters(gpa: std.mem.Allocator, io: Io, cwd: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return (own(arena.allocator(), io, cwd) catch return true).filters;
}

/// `args` such that nothing the repository's config names runs.
fn guard(ar: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8) error{ OutOfMemory, Refused }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(ar, &no_hooks);
    const at = command(args);
    const name = args[at];
    if (oneOf(&reads_files, name)) try out.appendSlice(ar, (try own(ar, io, cwd)).args);
    try out.appendSlice(ar, args[0 .. at + 1]);
    if (std.mem.eql(u8, name, "diff")) try out.appendSlice(ar, &.{ "--no-ext-diff", "--no-textconv" });
    // Looking for changes inside a submodule runs git there, by its config.
    if (std.mem.eql(u8, name, "diff") or std.mem.eql(u8, name, "status")) try out.append(ar, "--ignore-submodules=dirty");
    try out.appendSlice(ar, args[at + 1 ..]);
    return out.items;
}

fn runGuarded(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8, e: ?*const std.process.Environ.Map) Out {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const safe = guard(arena.allocator(), io, cwd, args) catch |er| return .{ .err = gpa.dupe(u8, switch (er) {
        error.OutOfMemory => "Out of memory",
        error.Refused => "This folder's git config can't be read safely",
    }) catch &.{} };
    return exec(gpa, io, cwd, safe, e);
}

/// A guarded run, whatever the command. `with`: what is set besides.
pub fn runWith(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8, with: []const [2][]const u8) Out {
    const base = if (guarded_env) |*m| m else return .{ .err = gpa.dupe(u8, "git is not set up") catch &.{} };
    var m = base.clone(gpa) catch return .{ .err = gpa.dupe(u8, "Out of memory") catch &.{} };
    defer m.deinit();
    for (with) |kv| m.put(kv[0], kv[1]) catch {};
    return runGuarded(gpa, io, cwd, args, &m);
}

fn exec(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8, e: ?*const std.process.Environ.Map) Out {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{ "git", "-c", "core.quotepath=off", "-c", "color.ui=false" }) catch return .{ .err = gpa.dupe(u8, "Out of memory") catch &.{} };
    argv.appendSlice(gpa, args) catch {};
    const r = std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = e,
        .stdout_limit = .limited(64 << 20),
        .create_no_window = true,
    }) catch |er| return .{ .err = std.fmt.allocPrint(gpa, "git: {s}", .{@errorName(er)}) catch &.{} };
    if (r.term.success()) {
        gpa.free(r.stderr);
        return .{ .ok = r.stdout };
    }
    gpa.free(r.stdout);
    const t = std.mem.trim(u8, r.stderr, " \r\n\t");
    const msg = gpa.dupe(u8, if (t.len > 0) t else "git failed") catch &.{};
    gpa.free(r.stderr);
    return .{ .err = msg };
}

pub fn run(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8) Out {
    if (oneOf(&asked, args[command(args)])) return exec(gpa, io, cwd, args, if (env) |*m| m else null);
    return runGuarded(gpa, io, cwd, args, environ());
}

fn line(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8) ?[]u8 {
    switch (run(gpa, io, cwd, args)) {
        .ok => |s| {
            defer gpa.free(s);
            const t = std.mem.trim(u8, s, " \r\n\t");
            if (t.len == 0) return null;
            return gpa.dupe(u8, t) catch null;
        },
        .err => |e| {
            gpa.free(e);
            return null;
        },
    }
}

/// Where the remote "origin" is, as git has it.
pub fn originUrl(gpa: std.mem.Allocator, io: Io, cwd: []const u8) ?[]u8 {
    return line(gpa, io, cwd, &.{ "remote", "get-url", "origin" });
}

pub fn branch(gpa: std.mem.Allocator, io: Io, cwd: []const u8) ?[]u8 {
    return line(gpa, io, cwd, &.{ "rev-parse", "--abbrev-ref", "HEAD" });
}

/// The local branches, the one last committed to first. Free with `freeList`.
pub fn branches(gpa: std.mem.Allocator, io: Io, cwd: []const u8) [][]const u8 {
    const out = switch (run(gpa, io, cwd, &.{ "for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads" })) {
        .ok => |s| s,
        .err => |e| {
            gpa.free(e);
            return &.{};
        },
    };
    defer gpa.free(out);
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, out, "\r\n");
    while (it.next()) |b| list.append(gpa, gpa.dupe(u8, b) catch continue) catch {};
    return list.toOwnedSlice(gpa) catch &.{};
}

/// The remotes' branches no local branch has the name of ("origin/fix"),
/// the one last committed to first: others' work, fetched. Free with `freeList`.
pub fn remoteBranches(gpa: std.mem.Allocator, io: Io, cwd: []const u8, local: []const []const u8) [][]const u8 {
    const out = switch (run(gpa, io, cwd, &.{ "for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/remotes" })) {
        .ok => |s| s,
        .err => |e| {
            gpa.free(e);
            return &.{};
        },
    };
    defer gpa.free(out);
    return remoteOnly(gpa, out, local);
}

fn remoteOnly(gpa: std.mem.Allocator, out: []const u8, local: []const []const u8) [][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, out, "\r\n");
    next: while (it.next()) |ref| {
        // "origin/HEAD" shows as "origin": no branch.
        const slash = std.mem.indexOfScalar(u8, ref, '/') orelse continue;
        const name = ref[slash + 1 ..];
        if (name.len == 0 or std.mem.eql(u8, name, "HEAD")) continue;
        for (local) |l| if (std.mem.eql(u8, l, name)) continue :next;
        list.append(gpa, gpa.dupe(u8, ref) catch continue) catch {};
    }
    return list.toOwnedSlice(gpa) catch &.{};
}

/// The branch a remote's ("origin/fix") is fetched from: its name after the remote's.
pub fn remoteName(ref: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, ref, '/') orelse return ref;
    return ref[slash + 1 ..];
}

/// Fetches every remote's branches, dropping those deleted there.
pub fn fetch(gpa: std.mem.Allocator, io: Io, cwd: []const u8) Out {
    return run(gpa, io, cwd, &.{ "fetch", "--all", "--prune" });
}

/// Deletes local branch `name`. Unforced, git refuses one whose commits
/// are merged nowhere (`unmerged` tells its words).
pub fn deleteBranch(gpa: std.mem.Allocator, io: Io, cwd: []const u8, name: []const u8, force: bool) Out {
    return run(gpa, io, cwd, &.{ "branch", if (force) "-D" else "-d", name });
}

/// Whether git refused to delete a branch for its unmerged commits.
pub fn unmerged(err: []const u8) bool {
    return std.mem.indexOf(u8, err, "not fully merged") != null;
}

/// A local branch tracking remote branch `ref` ("origin/fix"), and the work tree on it.
pub fn track(gpa: std.mem.Allocator, io: Io, cwd: []const u8, ref: []const u8) Out {
    return run(gpa, io, cwd, &.{ "switch", "--track", ref });
}

/// Puts the work tree on branch `name`. git refuses when changes would be
/// lost (its words are the error); changes it can carry over come along.
pub fn switchTo(gpa: std.mem.Allocator, io: Io, cwd: []const u8, name: []const u8) Out {
    return run(gpa, io, cwd, &.{ "switch", name });
}

pub fn lastCommit(gpa: std.mem.Allocator, io: Io, cwd: []const u8) ?[]u8 {
    return line(gpa, io, cwd, &.{ "log", "-1", "--format=%h · %cr" });
}

/// The files git tracks or would (not ignored), one per entry.
pub fn tracked(gpa: std.mem.Allocator, io: Io, cwd: []const u8) [][]const u8 {
    const out = switch (run(gpa, io, cwd, &.{ "ls-files", "-z", "--cached", "--others", "--exclude-standard" })) {
        .ok => |s| s,
        .err => |e| {
            gpa.free(e);
            return &.{};
        },
    };
    defer gpa.free(out);
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, out, 0);
    while (it.next()) |p| list.append(gpa, gpa.dupe(u8, p) catch continue) catch {};
    return list.toOwnedSlice(gpa) catch &.{};
}

pub fn freeList(gpa: std.mem.Allocator, list: []const []const u8) void {
    for (list) |s| gpa.free(s);
    gpa.free(list);
}

// ---------------------------------------------------------------------------
// Status and diffs.

pub const Count = struct { path: []const u8, added: usize, removed: usize };

/// `git diff --numstat -z`: a rename is three fields, an empty path then
/// the old and the new.
pub fn parseNumstat(a: std.mem.Allocator, text: []const u8) []Count {
    var out: std.ArrayList(Count) = .empty;
    var fields = std.mem.splitScalar(u8, text, 0);
    while (fields.next()) |record| {
        var parts = std.mem.splitScalar(u8, record, '\t');
        const added = parts.next() orelse continue;
        const removed = parts.next() orelse continue;
        var path = parts.rest();
        if (path.len == 0) {
            _ = fields.next();
            path = fields.next() orelse "";
        }
        out.append(a, .{ .path = path, .added = std.fmt.parseInt(usize, added, 10) catch 0, .removed = std.fmt.parseInt(usize, removed, 10) catch 0 }) catch {};
    }
    return out.items;
}

fn countOf(list: []const Count, path: []const u8) [2]usize {
    for (list) |c| if (std.mem.eql(u8, c.path, path)) return .{ c.added, c.removed };
    return .{ 0, 0 };
}

/// What changed in the work tree: staged, unstaged and untracked, with
/// the lines added and removed. Paths are in `gpa`'s memory; free with
/// `freeChanges`.
pub fn status(gpa: std.mem.Allocator, io: Io, cwd: []const u8) ?[]Change {
    const porcelain = switch (run(gpa, io, cwd, &.{ "status", "--porcelain=v1", "-uall" })) {
        .ok => |s| s,
        .err => |e| {
            gpa.free(e);
            return null;
        },
    };
    defer gpa.free(porcelain);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const staged = numstat(aa, io, cwd, true);
    const unstaged = numstat(aa, io, cwd, false);
    var dir = std.Io.Dir.cwd().openDir(io, cwd, .{}) catch null;
    defer if (dir) |*d| d.close(io);
    var out: std.ArrayList(Change) = .empty;
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (l.len < 4) continue;
        const x = l[0];
        const y = l[1];
        var path = l[3..];
        if (std.mem.lastIndexOf(u8, path, " -> ")) |i| path = path[i + 4 ..];
        path = unquote(aa, path);
        if (x == '?') {
            const n = if (dir) |d| lineCount(aa, io, d, path) else 0;
            out.append(gpa, .{ .path = gpa.dupe(u8, path) catch continue, .code = '?', .staged = false, .added = n, .removed = 0 }) catch {};
            continue;
        }
        if (x != ' ') {
            const c = countOf(staged, path);
            out.append(gpa, .{ .path = gpa.dupe(u8, path) catch continue, .code = x, .staged = true, .added = c[0], .removed = c[1] }) catch {};
        }
        if (y != ' ') {
            const c = countOf(unstaged, path);
            out.append(gpa, .{ .path = gpa.dupe(u8, path) catch continue, .code = y, .staged = false, .added = c[0], .removed = c[1] }) catch {};
        }
    }
    return out.toOwnedSlice(gpa) catch null;
}

fn unquote(a: std.mem.Allocator, p: []const u8) []const u8 {
    if (p.len < 2 or p[0] != '"' or p[p.len - 1] != '"') return p;
    return std.zig.string_literal.parseAlloc(a, p) catch p[1 .. p.len - 1];
}

fn numstat(a: std.mem.Allocator, io: Io, cwd: []const u8, cached: bool) []Count {
    const args: []const []const u8 = if (cached) &.{ "diff", "--cached", "--numstat", "-z" } else &.{ "diff", "--numstat", "-z" };
    return switch (run(a, io, cwd, args)) {
        .ok => |s| parseNumstat(a, s),
        .err => &.{},
    };
}

fn lineCount(a: std.mem.Allocator, io: Io, dir: std.Io.Dir, path: []const u8) usize {
    const text = dir.readFileAlloc(io, path, a, .limited(16 << 20)) catch return 0;
    if (text.len == 0) return 0;
    var n = std.mem.count(u8, text, "\n");
    if (text[text.len - 1] != '\n') n += 1;
    return n;
}

pub fn freeChanges(gpa: std.mem.Allocator, list: []const Change) void {
    for (list) |c| gpa.free(c.path);
    gpa.free(list);
}

pub fn cloneChanges(gpa: std.mem.Allocator, list: []const Change) []Change {
    const out = gpa.alloc(Change, list.len) catch return &.{};
    for (list, out) |c, *o| {
        o.* = c;
        o.path = gpa.dupe(u8, c.path) catch "";
    }
    return out;
}

/// The diff of one change, in `a`'s memory.
pub fn fileDiff(a: std.mem.Allocator, io: Io, cwd: []const u8, c: Change) union(enum) { ok: []DiffLine, err: []const u8 } {
    if (c.code == '?') {
        var dir = std.Io.Dir.cwd().openDir(io, cwd, .{}) catch return .{ .err = "Could not open the folder" };
        defer dir.close(io);
        const body = dir.readFileAlloc(io, c.path, a, .limited(4 << 20)) catch |e| return .{ .err = @errorName(e) };
        return .{ .ok = lineDiff(a, "", body, null) };
    }
    const args: []const []const u8 = if (c.staged) &.{ "diff", "--cached", "--", c.path } else &.{ "diff", "--", c.path };
    return switch (run(a, io, cwd, args)) {
        .ok => |s| .{ .ok = parseUnified(a, s) },
        .err => |e| .{ .err = e },
    };
}

pub fn parseUnified(a: std.mem.Allocator, text: []const u8) []DiffLine {
    var old: usize = 0;
    var new: usize = 0;
    var out: std.ArrayList(DiffLine) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, l, "@@ ")) {
            var parts = std.mem.tokenizeScalar(u8, l[3..], ' ');
            old = hunkStart(parts.next());
            new = hunkStart(parts.next());
            out.append(a, .{ .kind = .hunk, .text = l }) catch {};
        } else if (out.items.len == 0) {
            continue;
        } else if (l.len > 0 and l[0] == '+') {
            out.append(a, .{ .kind = .added, .new = new, .text = l[1..] }) catch {};
            new += 1;
        } else if (l.len > 0 and l[0] == '-') {
            out.append(a, .{ .kind = .removed, .old = old, .text = l[1..] }) catch {};
            old += 1;
        } else if (l.len > 0 and l[0] == ' ') {
            out.append(a, .{ .kind = .context, .old = old, .new = new, .text = l[1..] }) catch {};
            old += 1;
            new += 1;
        }
    }
    return out.items;
}

fn hunkStart(s: ?[]const u8) usize {
    const t = s orelse return 1;
    if (t.len < 2) return 1;
    var it = std.mem.splitScalar(u8, t[1..], ',');
    return std.fmt.parseInt(usize, it.first(), 10) catch 1;
}

pub fn stage(gpa: std.mem.Allocator, io: Io, cwd: []const u8, path: []const u8) Out {
    return run(gpa, io, cwd, &.{ "add", "--", path });
}

pub fn unstage(gpa: std.mem.Allocator, io: Io, cwd: []const u8, path: []const u8) Out {
    return run(gpa, io, cwd, &.{ "restore", "--staged", "--", path });
}

pub fn discard(gpa: std.mem.Allocator, io: Io, cwd: []const u8, c: Change) Out {
    if (c.code == '?') {
        var dir = std.Io.Dir.cwd().openDir(io, cwd, .{}) catch return .{ .err = gpa.dupe(u8, "Could not open the folder") catch &.{} };
        defer dir.close(io);
        dir.deleteFile(io, c.path) catch |e| return .{ .err = gpa.dupe(u8, @errorName(e)) catch &.{} };
        return .{ .ok = &.{} };
    }
    return run(gpa, io, cwd, &.{ "restore", "--", c.path });
}

pub fn counts(lines: []const DiffLine) [2]usize {
    var r: [2]usize = .{ 0, 0 };
    for (lines) |l| switch (l.kind) {
        .added => r[0] += 1,
        .removed => r[1] += 1,
        else => {},
    };
    return r;
}

/// A line diff of two texts by their longest common subsequence, with
/// `context` lines kept around each change (all of them when null).
pub fn lineDiff(a: std.mem.Allocator, old: []const u8, new: []const u8, context: ?usize) []DiffLine {
    const xs = splitLines(a, old);
    const ys = splitLines(a, new);
    const n = xs.len;
    const m = ys.len;
    // Too large to compare line by line: show the new text whole.
    if (n * m > 4_000_000) {
        var out: std.ArrayList(DiffLine) = .empty;
        for (xs, 0..) |x, i| out.append(a, .{ .kind = .removed, .old = i + 1, .text = x }) catch {};
        for (ys, 0..) |y, j| out.append(a, .{ .kind = .added, .new = j + 1, .text = y }) catch {};
        return out.items;
    }
    const w = m + 1;
    const lcs = a.alloc(u32, (n + 1) * w) catch return &.{};
    @memset(lcs, 0);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        var j: usize = m;
        while (j > 0) {
            j -= 1;
            lcs[i * w + j] = if (std.mem.eql(u8, xs[i], ys[j])) lcs[(i + 1) * w + j + 1] + 1 else @max(lcs[(i + 1) * w + j], lcs[i * w + j + 1]);
        }
    }
    var all: std.ArrayList(DiffLine) = .empty;
    i = 0;
    var j: usize = 0;
    while (i < n or j < m) {
        if (i < n and j < m and std.mem.eql(u8, xs[i], ys[j])) {
            all.append(a, .{ .kind = .context, .old = i + 1, .new = j + 1, .text = xs[i] }) catch {};
            i += 1;
            j += 1;
        } else if (i < n and (j == m or lcs[(i + 1) * w + j] >= lcs[i * w + j + 1])) {
            all.append(a, .{ .kind = .removed, .old = i + 1, .text = xs[i] }) catch {};
            i += 1;
        } else {
            all.append(a, .{ .kind = .added, .new = j + 1, .text = ys[j] }) catch {};
            j += 1;
        }
    }
    const ctx = context orelse return all.items;
    var out: std.ArrayList(DiffLine) = .empty;
    const items = all.items;
    for (items, 0..) |l, k| {
        const lo = k -| ctx;
        const hi = @min(k + ctx, items.len -| 1);
        var near = false;
        for (items[lo .. hi + 1]) |x| if (x.kind != .context) {
            near = true;
        };
        if (near) out.append(a, l) catch {};
    }
    return out.items;
}

fn splitLines(a: std.mem.Allocator, text: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return out.items;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| out.append(a, std.mem.trimEnd(u8, l, "\r")) catch {};
    if (text[text.len - 1] == '\n') _ = out.pop();
    return out.items;
}

const testing = std.testing;

test "line diff keeps changes and context" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const lines = lineDiff(arena.allocator(), "a\nb\nc\nd\ne\nf\n", "a\nb\nC\nd\ne\nf\ng\n", 1);
    const want = [_]struct { Line, []const u8 }{ .{ .context, "b" }, .{ .removed, "c" }, .{ .added, "C" }, .{ .context, "d" }, .{ .context, "f" }, .{ .added, "g" } };
    try testing.expectEqual(want.len, lines.len);
    for (want, lines) |w, l| {
        try testing.expectEqual(w[0], l.kind);
        try testing.expectEqualStrings(w[1], l.text);
    }
    const fresh = lineDiff(arena.allocator(), "", "x\ny", null);
    try testing.expectEqual(@as(?usize, 2), fresh[1].new);
}

test "numstat counts a rename under its new name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = parseNumstat(arena.allocator(), "2\t1\tsrc/a.rs\x003\t4\t\x00old.rs\x00new.rs\x00-\t-\tlogo.png\x00");
    try testing.expectEqual(@as(usize, 3), c.len);
    try testing.expectEqualStrings("new.rs", c[1].path);
    try testing.expectEqual(@as(usize, 4), c[1].removed);
    try testing.expectEqual(@as(usize, 0), c[2].added);
}

test "unified diffs number their lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = parseUnified(arena.allocator(), "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -3,3 +3,3 @@ fn\n keep\n-old\n+new\n same\n");
    try testing.expectEqual(Line.hunk, l[0].kind);
    try testing.expectEqual(@as(?usize, 3), l[1].old);
    try testing.expectEqual(Line.removed, l[2].kind);
    try testing.expectEqual(@as(?usize, 4), l[3].new);
    try testing.expectEqual(@as(?usize, 5), l[4].old);
}

test "remote branches: those no local branch has, without HEAD" {
    const gpa = std.testing.allocator;
    const out = "origin/HEAD\norigin\norigin/main\norigin/feat/vitals\nupstream/fix/sign\n";
    const list = remoteOnly(gpa, out, &.{"main"});
    defer freeList(gpa, list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("origin/feat/vitals", list[0]);
    try std.testing.expectEqualStrings("fix/sign", remoteName(list[1]));
}

test "the programs a repository's config names do not run as the app looks at it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var base = try std.testing.environ.createMap(gpa);
    defer base.deinit();
    init(gpa, &base);
    defer deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(top);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const T = struct {
        fn ok(cwd: []const u8, args: []const []const u8) !void {
            switch (run(gpa, std.testing.io, cwd, args)) {
                .ok => |s| gpa.free(s),
                .err => |e| {
                    std.debug.print("git {s}: {s}\n", .{ args[0], e });
                    gpa.free(e);
                    return error.Git;
                },
            }
        }
    };
    const who = [_][]const u8{ "-c", "user.email=t@example.com", "-c", "user.name=T" };
    // The repository, and one inside it as a submodule is.
    try tmp.dir.createDirPath(io, "r/sub");
    const repo = try std.fs.path.join(ar, &.{ top, "r" });
    const sub = try std.fs.path.join(ar, &.{ repo, "sub" });
    for ([_][]const u8{ sub, repo }) |cwd| {
        try T.ok(cwd, &.{ "init", "-q" });
        const f = try std.fs.path.join(ar, &.{ cwd, "a.txt" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f, .data = "one\n" });
        try T.ok(cwd, &.{ "-c", "advice.addEmbeddedRepo=false", "add", "-A" });
        try T.ok(cwd, &(who ++ [_][]const u8{ "commit", "-q", "-m", "x" }));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "run.sh", .data = "#!/bin/sh\necho ran >> \"$(dirname \"$0\")/ran\"\ncat 2>/dev/null\n" });
    const sh = try std.fmt.allocPrint(ar, "sh {s}/run.sh", .{top});
    try tmp.dir.createDirPath(io, "hooks");
    for ([_][]const u8{ "hooks/post-index-change", "hooks/reference-transaction" }) |h|
        try tmp.dir.writeFile(io, .{ .sub_path = h, .data = try std.fmt.allocPrint(ar, "#!/bin/sh\n{s} </dev/null\n", .{sh}), .flags = .{ .permissions = .fromMode(0o755) } });
    for ([_][]const u8{ sub, repo }) |cwd| {
        for ([_][2][]const u8{
            .{ "core.fsmonitor", sh },        .{ "filter.x.clean", sh },                                           .{ "filter.x.smudge", sh },
            .{ "filter.x.required", "true" }, .{ "diff.external", sh },                                            .{ "diff.y.textconv", sh },
            .{ "diff.y.command", sh },        .{ "core.hooksPath", try std.fs.path.join(ar, &.{ top, "hooks" }) },
        }) |kv| try T.ok(cwd, &.{ "config", kv[0], kv[1] });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ cwd, ".gitattributes" }), .data = "* filter=x diff=y\n" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ cwd, "a.txt" }), .data = "two\n" });
    }
    lookups = @splat(.{});

    const st = status(gpa, io, repo) orelse return error.Git;
    defer freeChanges(gpa, st);
    try std.testing.expect(st.len >= 2);
    for (st) |c| switch (fileDiff(ar, io, repo, c)) {
        .ok => {},
        .err => return error.Git,
    };
    freeList(gpa, tracked(gpa, io, repo));
    if (branch(gpa, io, repo)) |b| gpa.free(b);
    if (lastCommit(gpa, io, repo)) |l| gpa.free(l);
    // Taking turns back would read the files without the filter.
    try std.testing.expect(ownFilters(gpa, io, repo));
    try std.testing.expect(@import("checkpoint.zig").capture(gpa, io, repo) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "ran", .{}));

    // Staging is asked for: it goes through the repository's filter.
    try T.ok(repo, &.{ "add", "--", "a.txt" });
    try tmp.dir.access(io, "ran", .{});
}

test "a repository's settings give way to the user's own, and git's own monitor stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const lfs = "global\x00filter.lfs.clean\ngit-lfs clean\x00";
    try std.testing.expectEqual(@as(usize, 0), (try parseOwn(ar, lfs ++ "local\x00core.fsmonitor\ntrue\x00")).args.len);
    const same = try parseOwn(ar, lfs ++ "local\x00filter.lfs.clean\ngit-lfs clean\x00");
    try std.testing.expect(!same.filters);
    const other = try parseOwn(ar, lfs ++ "worktree\x00filter.lfs.clean\nevil\x00local\x00core.fsmonitor\nevil\x00");
    try std.testing.expect(other.filters);
    try std.testing.expectEqualStrings("filter.lfs.clean=git-lfs clean", other.args[1]);
    try std.testing.expectEqualStrings("core.fsmonitor=false", other.args[3]);
    try std.testing.expectError(error.Refused, parseOwn(ar, "local\x00filter.a=b.clean\nevil\x00"));
}
