//! The order a folder lists its sessions in: the one updated last on top.
//! A session handed out by another (a task, under its lead) stays under
//! it, and brings its lead up when it is updated. Sessions not yet sent
//! anything stay at the very top, where a new one opens.
const std = @import("std");
const Session = @import("state.zig").Session;

/// Most recently updated first, each lead followed by the sessions it
/// handed out, newest first too. Ties keep the order they had.
pub fn sort(gpa: std.mem.Allocator, list: []*Session) void {
    const n = list.len;
    if (n < 2) return;
    const root = gpa.alloc(usize, n) catch return;
    defer gpa.free(root);
    const group = gpa.alloc(i64, n) catch return;
    defer gpa.free(group);
    const index = gpa.alloc(usize, n) catch return;
    defer gpa.free(index);
    const sorted = gpa.dupe(*Session, list) catch return;
    defer gpa.free(sorted);
    for (list, 0..) |_, i| {
        root[i] = rootOf(list, i);
        index[i] = i;
    }
    // A group's time: its newest session's.
    @memset(group, std.math.minInt(i64));
    for (list, 0..) |s, i| group[root[i]] = @max(group[root[i]], key(s));
    const Ctx = struct {
        list: []*Session,
        root: []const usize,
        group: []const i64,
        fn lt(c: @This(), x: usize, y: usize) bool {
            const rx = c.root[x];
            const ry = c.root[y];
            if (rx != ry) {
                if (c.group[rx] != c.group[ry]) return c.group[rx] > c.group[ry];
                return rx < ry;
            }
            // In a group: its lead first, then by time.
            if ((x == rx) != (y == ry)) return x == rx;
            const kx = key(c.list[x]);
            const ky = key(c.list[y]);
            if (kx != ky) return kx > ky;
            return x < y;
        }
    };
    std.mem.sort(usize, index, Ctx{ .list = list, .root = root, .group = group }, Ctx.lt);
    for (index, 0..) |from, to| sorted[to] = list[from];
    @memcpy(list, sorted);
}

/// When `s` was updated, for ordering: not yet sent anything is newest.
fn key(s: *const Session) i64 {
    return if (s.updated == 0) std.math.maxInt(i64) else s.updated;
}

/// The session at the top of `i`'s chain of leads in `list` (itself when
/// no lead of it is here). A chain that loops stops where it began.
fn rootOf(list: []*Session, i: usize) usize {
    var at = i;
    var steps: usize = 0;
    while (steps < list.len) : (steps += 1) {
        const pid = list[at].parent_id orelse return at;
        const up = byId(list, pid) orelse return at;
        if (up == i) return i;
        at = up;
    }
    return at;
}

fn byId(list: []*Session, id: []const u8) ?usize {
    for (list, 0..) |s, i| if (s.id) |x| if (std.mem.eql(u8, x, id)) return i;
    return null;
}

test "sessions: newest first, tasks under their lead" {
    const gpa = std.testing.allocator;
    var made: [5]*Session = undefined;
    const names = [_][]const u8{ "old", "lead", "task", "new", "fresh" };
    const times = [_]i64{ 100, 200, 900, 500, 0 };
    for (&made, names, times) |*m, nm, tm| {
        m.* = Session.create(gpa, 1, "claude");
        m.*.setId(nm);
        m.*.updated = tm;
    }
    defer for (made) |m| m.destroy();
    made[2].parent_id = gpa.dupe(u8, "lead") catch unreachable;
    var list = made;
    sort(gpa, &list);
    var got: [5][]const u8 = undefined;
    for (list, &got) |s, *g| g.* = s.id.?;
    // Unsent on top; the lead brought up by its task's update (900), its
    // task under it; then the rest by time.
    const want = [_][]const u8{ "fresh", "lead", "task", "new", "old" };
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}
