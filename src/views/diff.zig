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

/// Draws at most `max` lines of `lines` (all of them when null): the
/// numbers stay where they are as the text scrolls sideways.
pub fn block(c: *ui.Context, lines: []const git.DiffLine, max: ?usize) void {
    const shown = lines[0..@min(lines.len, max orelse lines.len)];
    const box = ui.div(c).row().wFull().bg(t.background_200);
    defer box.end();
    {
        const nums = ui.div(c).column().w(number_w).py(6);
        defer nums.end();
        for (shown) |l| number(c, l);
    }
    const view = c.open(.{ .direction = .row, .grow = 1, .width = .{ .px = 0 }, .scroll = true, .wheel_with_shift = true }, null);
    defer c.end();
    // As wide as its longest line, and at least as its room (last frame's),
    // so a line's green or red runs the whole width.
    const room = if (c.rects.get(c.node(view).id)) |r| r.w else 0;
    const wide = width(c, shown);
    const col = ui.div(c).column().w(@max(room, wide)).pt(6).pb(if (room > 0 and wide > room + 0.5) 14 else 6);
    defer col.end();
    for (shown) |l| text(c, l);
}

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
        .added => .{ .ground = added_ground, .tone = t.green_900, .number = l.new, .h = 22 },
        .removed => .{ .ground = removed_ground, .tone = t.red_900, .number = l.old, .h = 22 },
        else => .{ .ground = null, .tone = t.gray_600, .number = l.new, .h = 22 },
    };
}

fn number(c: *ui.Context, l: git.DiffLine) void {
    const k = look(l);
    const cell = ui.div(c).row().wFull().h(k.h).pr(12).itemsCenter().justifyEnd();
    if (k.ground) |g| _ = cell.bg(g);
    defer cell.end();
    if (k.number) |n| ui.text(c, c.print("{d}", .{n}), .{ .size = 12, .mono = true, .color = k.tone });
}

fn text(c: *ui.Context, l: git.DiffLine) void {
    const k = look(l);
    const row = ui.div(c).row().wFull().h(k.h).pr(end_pad).itemsCenter();
    if (k.ground) |g| _ = row.bg(g);
    defer row.end();
    const color = switch (l.kind) {
        .hunk => t.gray_700,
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
