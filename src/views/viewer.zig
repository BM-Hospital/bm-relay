//! Pictures: a click on one, in a prompt, an answer or the composer, shows
//! it large over the window. Escape, its cross or a press outside closes it.
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("../design/tokens.zig");
const comp = @import("../design/components.zig");
const App = @import("../app/app.zig").App;

pub const State = struct {
    overlay: ui.OverlayState = .{},
    /// The picture shown: a copy, as its session may reload meanwhile. It
    /// stays until the next one, for the frame that closes it.
    bytes: []u8 = &.{},
    key: u64 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        gpa.free(s.bytes);
    }
};

/// The size of a `w` × `h` picture within `most_w` × `most_h`, its
/// proportions kept, at most `grow` times its own.
pub fn within(own: ui.Size, most_w: f32, most_h: f32, grow: f32) ui.Size {
    const s = @min(grow, @min(most_w / @max(own.w, 1), most_h / @max(own.h, 1)));
    return .{ .w = @max(1, @round(own.w * s)), .h = @max(1, @round(own.h * s)) };
}

/// A small picture within `side` × `side`, its proportions kept; a click
/// shows it large. False if it can't be decoded.
pub fn thumbnail(a: *App, c: *ui.Context, key: []const u8, bytes: []const u8, side: f32, radius: f32) bool {
    const own = ui.imageSize(c, key, bytes) orelse return false;
    const from = c.nodes.items.len;
    if (!ui.image(c, .{ .key = key, .bytes = bytes, .size = within(own, side, side, 1), .radius = radius })) return false;
    clickable(a, c, from);
    return true;
}

/// A picture filling a `side` square: as large as it must be to cover it,
/// centred, its overflow clipped by the box it is in. Shown large on a click.
pub fn cover(a: *App, c: *ui.Context, key: []const u8, bytes: []const u8, side: f32) bool {
    const own = ui.imageSize(c, key, bytes) orelse return false;
    if (own.w <= 0 or own.h <= 0) return false;
    const k = @max(side / own.w, side / own.h);
    const from = c.nodes.items.len;
    if (!ui.image(c, .{ .key = key, .bytes = bytes, .size = .{ .w = own.w * k, .h = own.h * k } })) return false;
    // Not through `clickable`: it would shrink the picture to its box's width.
    for (from..c.nodes.items.len) |i| if (c.nodes.items[i].content == .image) {
        const it = c.interact(@intCast(i), .{});
        if (it.hovered) c.cursor = .hand;
        if (it.clicked) {
            open(a, bytes);
            c.changed = true;
        }
        break;
    };
    return true;
}

/// The pictures among the boxes built since `from` (what `ui.markdown`
/// made): no wider than the box they are in, and shown large by a click.
pub fn clickable(a: *App, c: *ui.Context, from: usize) void {
    for (from..c.nodes.items.len) |i| {
        const n = &c.nodes.items[i];
        if (n.content != .image or n.style.width != .px or n.style.height != .px) continue;
        // Drawings (an SVG) come without bytes.
        const bytes = n.content.image.bytes;
        if (bytes.len == 0) continue;
        const room = if (c.rects.get(c.nodes.items[n.parent].id)) |r| r.w else room: {
            c.frameIn(1.0 / 60.0);
            break :room t.column;
        };
        const w = n.style.width.px;
        if (room >= 1 and w > room) {
            n.style.height = .{ .px = n.style.height.px * room / w };
            n.style.width = .{ .px = room };
        }
        const it = c.interact(@intCast(i), .{});
        if (it.hovered) c.cursor = .hand;
        if (it.clicked) {
            open(a, bytes);
            c.changed = true;
        }
    }
}

pub fn open(a: *App, bytes: []const u8) void {
    const v = &a.viewer;
    const copy = a.gpa.dupe(u8, bytes) catch return;
    a.gpa.free(v.bytes);
    v.bytes = copy;
    v.key = std.hash.Wyhash.hash(0, copy);
    v.overlay.show();
    a.redraw();
}

/// Room around the picture.
const margin = 48;

pub fn draw(a: *App, c: *ui.Context) void {
    const v = &a.viewer;
    const d = ui.dialog(c, &v.overlay, .{ .bare = true }) orelse return;
    defer d.end();
    d.backdropStyle().background = ui.Color.black.alpha(0.8);
    const key = c.print("view:{x}", .{v.key});
    const own = ui.imageSize(c, key, v.bytes) orelse return v.overlay.close();
    const size = within(own, @max(1, c.size.w - 2 * margin), @max(1, c.size.h - 2 * margin), 2);
    const panel = d.panelStyle();
    panel.width = .{ .px = size.w };
    panel.height = .{ .px = size.h };
    _ = ui.image(c, .{ .key = key, .bytes = v.bytes, .size = size, .radius = 8 });
    // Over the picture's corner, outside it: a small one stays uncovered.
    const x = ui.div(c).absolute().offset(size.w + 6, -34).w(32).h(32).center().rounded(16).bg(ui.Color.white.alpha(0.15)).hover(ui.Color.white.alpha(0.3)).control();
    comp.icon(c, "x", .{ .size = 16, .color = .white });
    x.end();
    if (comp.press(x)) v.overlay.close();
}

test "a picture fits with its proportions kept" {
    const expect = std.testing.expectEqual;
    try expect(ui.Size{ .w = 96, .h = 54 }, within(.{ .w = 1920, .h = 1080 }, 96, 96, 1));
    try expect(ui.Size{ .w = 24, .h = 96 }, within(.{ .w = 500, .h = 2000 }, 96, 96, 1));
    try expect(ui.Size{ .w = 20, .h = 10 }, within(.{ .w = 20, .h = 10 }, 96, 96, 1));
    try expect(ui.Size{ .w = 40, .h = 20 }, within(.{ .w = 20, .h = 10 }, 900, 900, 2));
}
