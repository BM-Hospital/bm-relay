//! A diff as a block of numbered lines, added in green and removed in red,
//! as the changes panel and the approval card show it. Lines do not wrap:
//! a block wider than its room scrolls sideways (its bar, or Shift and the
//! wheel; the wheel alone scrolls what is around it).
const std = @import("std");
const ui = @import("myzig").ui;
const git = @import("../host/git.zig");
const t = @import("../design/tokens.zig");

const added_ground: ui.Color = .{ .r = @as(f32, 0x45) / 255.0, .g = @as(f32, 0xa5) / 255.0, .b = @as(f32, 0x57) / 255.0, .a = @as(f32, 0x1f) / 255.0 };
const removed_ground: ui.Color = .{ .r = @as(f32, 0xe5) / 255.0, .g = @as(f32, 0x48) / 255.0, .b = @as(f32, 0x4d) / 255.0, .a = @as(f32, 0x1a) / 255.0 };
const code: ui.TextStyle = .{ .size = 12, .mono = true };
/// A line's number column and the room after its text.
const number_w = 40;
const end_pad = 12;

/// Unchanged lines kept about a change when the rest of their run folds.
pub const margin = 3;
/// The fewest unchanged lines a fold hides: fewer show as they are.
pub const min_fold = 6;

/// `lines` with each long run of unchanged ones cut to `margin` lines at
/// either end (none at the start or end of the file), a `.fold` line in
/// place of the rest. `lines` itself when nothing folds.
pub fn fold(a: std.mem.Allocator, lines: []const git.DiffLine) []const git.DiffLine {
    var changed = false;
    for (lines) |l| if (l.kind == .added or l.kind == .removed) {
        changed = true;
        break;
    };
    if (!changed) return lines;
    var out: std.ArrayList(git.DiffLine) = .empty;
    var any = false;
    var i: usize = 0;
    while (i < lines.len) {
        if (lines[i].kind != .context) {
            out.append(a, lines[i]) catch return lines;
            i += 1;
            continue;
        }
        var e = i;
        while (e < lines.len and lines[e].kind == .context) e += 1;
        const before: usize = if (i == 0 or lines[i - 1].kind == .hunk) 0 else margin;
        const after: usize = if (e == lines.len or lines[e].kind == .hunk) 0 else margin;
        const run = e - i;
        if (run >= before + after + min_fold) {
            out.appendSlice(a, lines[i .. i + before]) catch return lines;
            const first = lines[i + before];
            out.append(a, .{ .kind = .fold, .old = run - before - after, .new = first.new, .text = "" }) catch return lines;
            out.appendSlice(a, lines[e - after .. e]) catch return lines;
            any = true;
        } else out.appendSlice(a, lines[i..e]) catch return lines;
        i = e;
    }
    return if (any) out.items else lines;
}

/// Draws at most `max` lines of `lines` (all of them when null): the
/// numbers stay where they are as the text scrolls sideways. True when a
/// folded run was clicked: the caller shows the lines whole.
pub fn block(c: *ui.Context, lines: []const git.DiffLine, max: ?usize) bool {
    return blockWith(c, lines, max, .{}).unfold;
}

/// What the changes panel adds: a line's number pressed to comment on it
/// (a + over it while the pointer is there), and a mark on those that
/// have one.
pub const Comments = struct {
    on: bool = false,
    /// Whether line `i` of the lines shown has a comment.
    ctx: ?*const anyopaque = null,
    marked: ?*const fn (ctx: ?*const anyopaque, l: git.DiffLine) bool = null,
};

pub const Pressed = struct {
    /// A folded run was clicked: show the lines whole.
    unfold: bool = false,
    /// The line whose number was pressed, to comment on.
    line: ?git.DiffLine = null,
};

pub fn blockWith(c: *ui.Context, lines: []const git.DiffLine, max: ?usize, cm: Comments) Pressed {
    var out: Pressed = .{};
    const shown = lines[0..@min(lines.len, max orelse lines.len)];
    const box = ui.div(c).row().wFull().bg(t.background_200);
    defer box.end();
    {
        const nums = ui.div(c).column().w(number_w).py(6);
        defer nums.end();
        for (shown, 0..) |l, i| {
            c.keyed(i);
            if (number(c, l, cm)) out.line = l;
        }
    }
    const view = c.open(.{ .direction = .row, .grow = 1, .width = .{ .px = 0 }, .scroll = true, .wheel_with_shift = true }, null);
    defer c.end();
    // As wide as its longest line, and at least as its room (last frame's),
    // so a line's green or red runs the whole width.
    const room = if (c.rects.get(c.node(view).id)) |r| r.w else 0;
    const wide = width(c, shown);
    const col = ui.div(c).column().w(@max(room, wide)).pt(6).pb(if (room > 0 and wide > room + 0.5) 14 else 6);
    defer col.end();
    for (shown) |l| {
        if (l.kind == .fold) {
            if (foldRow(c, l)) out.unfold = true;
        } else text(c, l);
    }
    return out;
}

/// "⋯ 24 unchanged lines", where a run folded: a click shows them all.
fn foldRow(c: *ui.Context, l: git.DiffLine) bool {
    const n = l.old orelse 0;
    const row = ui.div(c).row().wFull().h(fold_h).pr(end_pad).gap(8).itemsCenter().bg(t.alpha_100).control();
    const hot = row.hovered();
    const tone = if (hot) t.blue_900 else t.gray_700;
    ui.text(c, "\u{22EF}", .{ .size = 12, .color = tone });
    ui.text(c, c.print("{d} unchanged line{s}", .{ n, if (n == 1) "" else "s" }), .{ .size = 12, .color = tone });
    row.end();
    if (hot) c.cursor = .hand;
    return row.clicked();
}

const fold_h = 26;

/// How wide the text of the block's longest line is drawn, the room after it included.
pub fn width(c: *ui.Context, lines: []const git.DiffLine) f32 {
    // A mono font: the line of the most characters is the widest (measured,
    // so a wide character counts), but at least as many as a digit.
    var most: usize = 0;
    var longest: []const u8 = "";
    for (lines) |l| {
        const n = (std.unicode.utf8CountCodepoints(l.text) catch l.text.len) + std.mem.count(u8, l.text, "\t") * 3;
        if (n > most) {
            most = n;
            longest = l.text;
        }
    }
    if (most == 0) return 0;
    const measured = c.text.width(untab(c.alloc(), longest), code);
    const by_count = @as(f32, @floatFromInt(most)) * c.text.width("0", code);
    return @max(measured, by_count) + end_pad;
}

const Look = struct { ground: ?ui.Color, tone: ui.Color, number: ?usize, h: f32 };

fn look(l: git.DiffLine) Look {
    return switch (l.kind) {
        .hunk => .{ .ground = null, .tone = t.gray_700, .number = null, .h = 26 },
        .fold => .{ .ground = t.alpha_100, .tone = t.gray_700, .number = null, .h = fold_h },
        .added => .{ .ground = added_ground, .tone = t.green_900, .number = l.new, .h = 22 },
        .removed => .{ .ground = removed_ground, .tone = t.red_900, .number = l.old, .h = 22 },
        else => .{ .ground = null, .tone = t.gray_600, .number = l.new, .h = 22 },
    };
}

/// A line's number; true when it was pressed, to comment on the line.
fn number(c: *ui.Context, l: git.DiffLine, cm: Comments) bool {
    const k = look(l);
    const can = cm.on and k.number != null;
    const cell = ui.div(c).row().wFull().h(k.h).pr(12).gap(4).itemsCenter().justifyEnd();
    if (k.ground) |g| _ = cell.bg(g);
    if (can) _ = cell.control();
    const hot = can and cell.hovered();
    const has = can and if (cm.marked) |f| f(cm.ctx, l) else false;
    if (hot) {
        _ = cell.bg(t.blue_700.alpha(0.18));
        ui.text(c, "+", .{ .size = 13, .weight = .medium, .color = t.blue_900 });
    } else if (has) ui.div(c).w(6).h(6).rounded(3).bg(t.blue_900).end();
    if (k.number) |n| ui.text(c, c.print("{d}", .{n}), .{ .size = 12, .mono = true, .color = if (hot or has) t.blue_900 else k.tone });
    cell.end();
    if (!can) return false;
    if (hot) c.cursor = .hand;
    if (k.number) |n| c.describe(cell.interaction().id, .{ .role = .button, .label = c.print("Comment on {s}line {d}", .{ if (l.kind == .removed) "removed " else "", n }) });
    return cell.clicked();
}

fn text(c: *ui.Context, l: git.DiffLine) void {
    const k = look(l);
    const row = ui.div(c).row().wFull().h(k.h).pr(end_pad).itemsCenter();
    if (k.ground) |g| _ = row.bg(g);
    defer row.end();
    const color = switch (l.kind) {
        .hunk, .fold => t.gray_700,
        .context => t.gray_900,
        else => t.gray_1000,
    };
    ui.text(c, if (l.text.len > 0) untab(c.alloc(), l.text) else " ", .{ .size = 12, .mono = true, .color = color });
}

/// Tabs as four spaces, as the block draws them.
fn untab(a: std.mem.Allocator, s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '\t') == null) return s;
    const out = a.alloc(u8, s.len + 3 * std.mem.count(u8, s, "\t")) catch return s;
    var w: usize = 0;
    for (s) |ch| {
        if (ch == '\t') {
            @memcpy(out[w .. w + 4], "    ");
            w += 4;
        } else {
            out[w] = ch;
            w += 1;
        }
    }
    return out[0..w];
}

/// "Show N more lines", under a block cut short.
pub fn moreLines(c: *ui.Context, n: usize) void {
    _ = showMore(c, n);
}

/// "Show N more lines", under a block cut short: true when clicked.
pub fn showMore(c: *ui.Context, n: usize) bool {
    const b = ui.div(c).row().wFull().h(30).center().control();
    const hot = b.hovered();
    ui.text(c, c.print("Show {d} more line{s}", .{ n, if (n == 1) "" else "s" }), .{ .size = 12, .color = if (hot) t.gray_1000 else t.gray_700 });
    b.end();
    if (hot) c.cursor = .hand;
    return b.clicked();
}

test "tabs become four spaces" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a    b", untab(arena.allocator(), "a\tb"));
    try std.testing.expectEqualStrings("ab", untab(arena.allocator(), "ab"));
}

test "long unchanged runs fold, keeping three lines about each change" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..30) |i| {
        try old.print(a, "line {d}\n", .{i});
        try new.print(a, "line {d}{s}\n", .{ i, if (i == 15) "!" else "" });
    }
    const all = git.lineDiff(a, old.items, new.items, null);
    const f = fold(a, all);
    // 15 before the change: 3 kept; 14 after: 3 kept.
    try std.testing.expectEqual(git.Line.fold, f[0].kind);
    try std.testing.expectEqual(@as(?usize, 12), f[0].old);
    try std.testing.expectEqual(git.Line.fold, f[f.len - 1].kind);
    try std.testing.expectEqual(@as(?usize, 11), f[f.len - 1].old);
    try std.testing.expectEqual(@as(usize, 1 + 3 + 2 + 3 + 1), f.len);
    // A short run, and a diff of no change, stay whole.
    const short = git.lineDiff(a, "a\nb\nc\n", "a\nB\nc\n", null);
    try std.testing.expectEqual(short.ptr, fold(a, short).ptr);
}
