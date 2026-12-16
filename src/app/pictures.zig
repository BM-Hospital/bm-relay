//! Pictures an answer shows. Markdown's `![…](path)` of a file (in the
//! session's folder, or anywhere by its absolute path), read once and kept;
//! and images the agent sent (`agent_image` updates), which the thread
//! keeps under `bmimg:` names. Web addresses show their description: the
//! app fetches nothing.
const std = @import("std");
const ui = @import("myzig").ui;
const app_mod = @import("app.zig");
const state = @import("state.zig");

const App = app_mod.App;
const Session = state.Session;

/// The files read, by path: their bytes, or empty for one that could not be.
/// In two generations, as dario keeps the heights of its lines: those shown
/// since the last turn over (`now`), and those before (`before`). Once
/// `now` holds `kept` bytes it becomes `before`, and what `before` held and
/// nothing showed since is let go: a day of screenshots shown does not stay
/// in memory till the app quits.
pub const Cache = struct {
    now: Map = .empty,
    before: Map = .empty,
    /// What `now` holds.
    bytes: usize = 0,

    pub const empty: Cache = .{};

    /// The bytes of `path`, read with `load` if neither generation has
    /// them; in `now` either way. Bytes given out this frame stay: they are
    /// in `now`, and a turn over only lets `before` go.
    fn get(cache: *Cache, gpa: std.mem.Allocator, path: []const u8, ctx: anytype, comptime reader_fn: fn (@TypeOf(ctx), []const u8) ?[]u8) ?[]u8 {
        if (cache.now.get(path)) |b| return b;
        var key: []u8 = undefined;
        var bytes: []u8 = undefined;
        if (cache.before.fetchRemove(path)) |kv| {
            key = @constCast(kv.key);
            bytes = kv.value;
        } else {
            bytes = reader_fn(ctx, path) orelse return null;
            key = gpa.dupe(u8, path) catch {
                gpa.free(bytes);
                return null;
            };
        }
        if (cache.bytes + bytes.len > kept and cache.now.count() > 0) cache.turnOver(gpa);
        cache.now.put(gpa, key, bytes) catch {
            gpa.free(key);
            gpa.free(bytes);
            return null;
        };
        cache.bytes += bytes.len;
        return bytes;
    }

    fn turnOver(cache: *Cache, gpa: std.mem.Allocator) void {
        free(gpa, &cache.before);
        cache.before = cache.now;
        cache.now = .empty;
        cache.bytes = 0;
    }
};

const Map = std.StringHashMapUnmanaged([]u8);

/// What the pictures shown lately may take.
const kept = 64 << 20;

fn free(gpa: std.mem.Allocator, map: *Map) void {
    var it = map.iterator();
    while (it.next()) |e| {
        gpa.free(e.key_ptr.*);
        gpa.free(e.value_ptr.*);
    }
    map.deinit(gpa);
}

pub fn deinit(gpa: std.mem.Allocator, cache: *Cache) void {
    free(gpa, &cache.now);
    free(gpa, &cache.before);
}

const Ctx = struct { a: *App, s: *Session };

/// The reader a session's Markdown shows pictures with, for this frame.
pub fn reader(a: *App, c: *ui.Context, s: *Session) ?ui.MarkdownImageReader {
    const ctx = c.alloc().create(Ctx) catch return null;
    ctx.* = .{ .a = a, .s = s };
    return .{ .ctx = ctx, .read = read };
}

const most = 16 << 20;

fn read(ctx_ptr: *anyopaque, c: *ui.Context, url: []const u8) ?ui.MarkdownImage {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_ptr));
    const a = ctx.a;
    if (std.mem.startsWith(u8, url, "bmimg:")) {
        const img = ctx.s.thread.picture(url) orelse return null;
        return .{ .key = img.key, .bytes = img.bytes, .svg = std.mem.eql(u8, img.mime, "image/svg+xml") };
    }
    if (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "data:")) return null;
    const path = resolve(c.alloc(), a, ctx.s, url) orelse return null;
    if (!picture(path)) return null;
    const bytes = a.pictures.get(a.gpa, path, a, load) orelse return null;
    if (bytes.len == 0) return null;
    return .{ .key = c.print("pic:{s}", .{path}), .bytes = bytes, .svg = std.ascii.endsWithIgnoreCase(path, ".svg") };
}

fn load(a: *App, path: []const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(a.io, path, a.gpa, .limited(most)) catch a.gpa.alloc(u8, 0) catch null;
}

/// A destination as a path: `file://` taken off, `%20` read, a relative
/// one from the session's folder.
fn resolve(ar: std.mem.Allocator, a: *App, s: *Session, url: []const u8) ?[]const u8 {
    var p = url;
    if (std.mem.startsWith(u8, p, "file:///")) p = p["file:///".len..] else if (std.mem.startsWith(u8, p, "file://")) p = p["file://".len..];
    const decoded = std.mem.replaceOwned(u8, ar, p, "%20", " ") catch return null;
    if (std.fs.path.isAbsolute(decoded)) return decoded;
    const w = a.workspaceOf(s) orelse return null;
    return std.fs.path.join(ar, &.{ w.path, decoded }) catch null;
}

fn picture(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".svg" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

test "a picture's path" {
    try std.testing.expect(picture("docs/shot.PNG") and picture("a.svg") and !picture("notes.md"));
}

test "pictures shown long ago are let go, those shown lately kept" {
    const gpa = std.testing.allocator;
    var cache: Cache = .empty;
    defer deinit(gpa, &cache);
    const L = struct {
        var loads: usize = 0;
        fn load(_: void, _: []const u8) ?[]u8 {
            loads += 1;
            return std.testing.allocator.alloc(u8, kept / 3) catch null;
        }
    };
    const names = [_][]const u8{ "a.png", "b.png", "c.png", "d.png", "e.png", "f.png", "g.png" };
    for (names) |n| _ = cache.get(gpa, n, {}, L.load).?;
    try std.testing.expectEqual(names.len, L.loads);
    // Never more than two generations' worth.
    try std.testing.expect(cache.now.count() + cache.before.count() <= 6);
    // The last shown is there without a read; the first is read again.
    _ = cache.get(gpa, "g.png", {}, L.load).?;
    try std.testing.expectEqual(names.len, L.loads);
    _ = cache.get(gpa, "a.png", {}, L.load).?;
    try std.testing.expectEqual(names.len + 1, L.loads);
}
