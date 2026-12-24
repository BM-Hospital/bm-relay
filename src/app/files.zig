//! The editor's files: a folder's entries, a file read and written, and
//! files and folders made, renamed and deleted. Every path is relative to
//! the folder the editor is open on (`root`), and stays inside it.
const std = @import("std");
const Io = std.Io;

pub const Entry = struct {
    /// From the root, with `/` between its parts: the tree's key.
    path: []u8,
    dir: bool,

    pub fn name(e: Entry) []const u8 {
        return base(e.path);
    }
};

/// The largest file the editor opens.
pub const max_bytes = 8 << 20;

pub const Error = error{ BadName, Binary, TooLarge, Exists, NotFound, Failed };

/// The last part of `path`.
pub fn base(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
}

/// The folder `path` is in, "" at the root.
pub fn parent(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
}

/// A name a file or a folder may have: not empty, no `/` or `\`, not `.`
/// or `..`.
pub fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > 255) return false;
    if (std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) return false;
    for (n) |ch| if (ch == '/' or ch == '\\' or ch == 0 or ch == ':') return false;
    return true;
}

/// `dir/name`, or `name` at the root.
pub fn join(gpa: std.mem.Allocator, dir: []const u8, n: []const u8) ![]u8 {
    if (dir.len == 0) return gpa.dupe(u8, n);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, n });
}

/// A relative path that stays under the root: no `..`, not absolute.
fn safe(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or rel[0] == '\\') return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| if (!validName(part)) return false;
    return true;
}

fn openRoot(io: Io, root: []const u8, iterate: bool) Error!Io.Dir {
    return Io.Dir.cwd().openDir(io, root, .{ .iterate = iterate }) catch error.NotFound;
}

/// What the folder `rel` holds ("" for the root), its folders first, each
/// part by name; `.git` is left out, and names that start with a dot
/// unless `hidden`.
pub fn list(gpa: std.mem.Allocator, io: Io, root: []const u8, rel: []const u8, hidden: bool) Error![]Entry {
    if (rel.len > 0 and !safe(rel)) return error.BadName;
    var r = try openRoot(io, root, false);
    defer r.close(io);
    var d = (if (rel.len == 0) r.openDir(io, ".", .{ .iterate = true }) else r.openDir(io, rel, .{ .iterate = true })) catch return error.NotFound;
    defer d.close(io);
    var out: std.ArrayList(Entry) = .empty;
    errdefer free(gpa, out.items);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (std.mem.eql(u8, e.name, ".git")) continue;
        if (!hidden and e.name.len > 0 and e.name[0] == '.') continue;
        const is_dir = switch (e.kind) {
            .directory => true,
            .sym_link => blk: {
                var sub = d.openDir(io, e.name, .{}) catch break :blk false;
                sub.close(io);
                break :blk true;
            },
            else => false,
        };
        const p = join(gpa, rel, e.name) catch return error.Failed;
        out.append(gpa, .{ .path = p, .dir = is_dir }) catch {
            gpa.free(p);
            return error.Failed;
        };
    }
    std.mem.sort(Entry, out.items, {}, before);
    return out.toOwnedSlice(gpa) catch error.Failed;
}

fn before(_: void, x: Entry, y: Entry) bool {
    if (x.dir != y.dir) return x.dir;
    return std.ascii.lessThanIgnoreCase(x.name(), y.name());
}

pub fn free(gpa: std.mem.Allocator, entries: []const Entry) void {
    for (entries) |e| gpa.free(e.path);
    gpa.free(entries);
}

/// The file's bytes. Not a file of text (a NUL in its first 8 KB):
/// `error.Binary`.
pub fn read(gpa: std.mem.Allocator, io: Io, root: []const u8, rel: []const u8) Error![]u8 {
    if (!safe(rel)) return error.BadName;
    var r = try openRoot(io, root, false);
    defer r.close(io);
    const bytes = r.readFileAlloc(io, rel, gpa, .limited(max_bytes)) catch |e| return switch (e) {
        error.StreamTooLong => error.TooLarge,
        error.FileNotFound => error.NotFound,
        else => error.Failed,
    };
    if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, 8192)], 0) != null) {
        gpa.free(bytes);
        return error.Binary;
    }
    return bytes;
}

/// When the file last changed, in nanoseconds; 0 when it can't be read.
pub fn modified(io: Io, root: []const u8, rel: []const u8) i96 {
    if (!safe(rel)) return 0;
    var r = openRoot(io, root, false) catch return 0;
    defer r.close(io);
    const st = r.statFile(io, rel, .{}) catch return 0;
    return st.mtime.nanoseconds;
}

pub fn write(io: Io, root: []const u8, rel: []const u8, data: []const u8) Error!void {
    if (!safe(rel)) return error.BadName;
    var r = try openRoot(io, root, false);
    defer r.close(io);
    r.writeFile(io, .{ .sub_path = rel, .data = data }) catch return error.Failed;
}

/// Makes an empty file, or a folder, where there is none.
pub fn create(io: Io, root: []const u8, rel: []const u8, dir: bool) Error!void {
    if (!safe(rel)) return error.BadName;
    var r = try openRoot(io, root, false);
    defer r.close(io);
    if (r.statFile(io, rel, .{})) |_| return error.Exists else |_| {}
    if (dir) {
        r.createDirPath(io, rel) catch return error.Failed;
    } else {
        const f = r.createFile(io, rel, .{ .exclusive = true }) catch |e| return if (e == error.PathAlreadyExists) error.Exists else error.Failed;
        f.close(io);
    }
}

/// Moves `from` to `to`, where there is nothing.
pub fn rename(io: Io, root: []const u8, from: []const u8, to: []const u8) Error!void {
    if (!safe(from) or !safe(to)) return error.BadName;
    var r = try openRoot(io, root, false);
    defer r.close(io);
    if (r.statFile(io, to, .{})) |_| return error.Exists else |_| {}
    Io.Dir.rename(r, from, r, to, io) catch return error.Failed;
}

/// Deletes a file, or a folder and all it holds.
pub fn remove(io: Io, root: []const u8, rel: []const u8) Error!void {
    if (!safe(rel)) return error.BadName;
    var r = try openRoot(io, root, false);
    defer r.close(io);
    r.deleteTree(io, rel) catch return error.Failed;
}

pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.BadName => "That name can't be used.",
        error.Binary => "This file isn't text.",
        error.TooLarge => "This file is too large to open (8 MB at most).",
        error.Exists => "Something by that name is already there.",
        error.NotFound => "It isn't there any more.",
        error.Failed => "That didn't work.",
    };
}

test "files made, listed, read, renamed and deleted under a root" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try create(io, root, "src", true);
    try create(io, root, "src/main.zig", false);
    try create(io, root, "README.md", false);
    try create(io, root, ".env", false);
    try std.testing.expectError(error.Exists, create(io, root, "README.md", false));
    try std.testing.expectError(error.BadName, create(io, root, "../out", false));
    try write(io, root, "src/main.zig", "const a = 1;\n");

    {
        const l = try list(gpa, io, root, "", false);
        defer free(gpa, l);
        try std.testing.expectEqual(@as(usize, 2), l.len);
        try std.testing.expectEqualStrings("src", l[0].path);
        try std.testing.expect(l[0].dir);
        try std.testing.expectEqualStrings("README.md", l[1].path);
    }
    {
        const l = try list(gpa, io, root, "", true);
        defer free(gpa, l);
        try std.testing.expectEqual(@as(usize, 3), l.len);
    }
    {
        const l = try list(gpa, io, root, "src", false);
        defer free(gpa, l);
        try std.testing.expectEqualStrings("src/main.zig", l[0].path);
        try std.testing.expectEqualStrings("main.zig", l[0].name());
    }
    const bytes = try read(gpa, io, root, "src/main.zig");
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("const a = 1;\n", bytes);
    try std.testing.expect(modified(io, root, "src/main.zig") != 0);

    try rename(io, root, "src/main.zig", "src/app.zig");
    try std.testing.expectError(error.NotFound, read(gpa, io, root, "src/main.zig"));
    try std.testing.expectError(error.Exists, rename(io, root, "src", "README.md"));
    try remove(io, root, "src");
    const l = try list(gpa, io, root, "", false);
    defer free(gpa, l);
    try std.testing.expectEqual(@as(usize, 1), l.len);
}

test "names" {
    try std.testing.expect(validName("main.zig"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName(".."));
    try std.testing.expect(!validName("a/b"));
    try std.testing.expectEqualStrings("b.zig", base("a/b.zig"));
    try std.testing.expectEqualStrings("a", parent("a/b.zig"));
    try std.testing.expectEqualStrings("", parent("b.zig"));
}
