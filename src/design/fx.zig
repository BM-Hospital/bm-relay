//! Motion that says the app works: a ring turning round a folder's mark
//! while one of its sessions works, and a band of waves over the composer
//! that swells as keys are typed and drifts while the agent works. Still
//! when nothing happens, so an idle app asks for no frames; off altogether
//! in Settings, Appearance ("Motion").
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("tokens.zig");

/// Frames a second the effects ask for while they move.
const fps: f32 = 30;

fn tick(c: *ui.Context) void {
    c.frameIn(1.0 / fps);
}

/// Sets a gradient on `d`, kept in the frame's memory.
fn gradient(c: *ui.Context, d: ui.Div, g: ui.Gradient) void {
    const ar = c.alloc();
    const p = ar.create(ui.Gradient) catch return;
    p.* = g;
    p.stops = ar.dupe(ui.Stop, g.stops) catch return;
    c.node(d.index).style.gradient = p;
}

/// Room a ring takes round its mark, on each side.
pub const ring_pad: f32 = 2;

/// Begins a box `size` points (plus the ring) round a mark: while `on`, a
/// ring of the effects' colours turns round it. The box is as large either
/// way, so nothing moves as the ring comes and goes. End it with `.end()`.
pub fn ring(c: *ui.Context, size: f32, radius: f32, on: bool) ui.Div {
    const box = ui.div(c).w(size + 2 * ring_pad).h(size + 2 * ring_pad).center().rounded(radius + ring_pad);
    if (on) {
        const turn: f32 = @floatCast(@mod(c.time, 1.4) / 1.4 * 360);
        gradient(c, box, .{ .kind = .conic, .start = turn, .stops = &.{
            .{ .color = t.purple_900.alpha(0), .at = 0 },
            .{ .color = t.purple_900.alpha(0.2), .at = 0.35 },
            .{ .color = t.pink_900, .at = 0.8 },
            .{ .color = t.blue_900, .at = 1 },
        } });
        tick(c);
    }
    return box;
}

/// The band's state: when a key was last typed.
pub const Waves = struct {
    kick: f64 = -100,
    /// The draft's length as last seen: typing kicks the band, a draft
    /// cleared by sending does not.
    len: usize = 0,
};

/// How much a typed key still swells the band: 1 as it is typed, gone in
/// most of a second.
fn energy(w: *const Waves, now: f64) f32 {
    const since: f32 = @floatCast(now - w.kick);
    if (since < 0 or since > 0.9) return 0;
    const x = 1 - since / 0.9;
    return x * x;
}

const Band = struct { time: f32, e: f32, working: bool };

fn drawBand(b: Band, p: *ui.Painter) void {
    const w = p.size.w;
    const h = p.size.h;
    const hues = [_]ui.Color{ t.pink_900, t.purple_900, t.blue_900 };
    const layers = [_]struct { amp: f32, freq: f32, speed: f32, alpha: f32 }{
        .{ .amp = 1, .freq = 0.018, .speed = 0.9, .alpha = 0.42 },
        .{ .amp = 0.8, .freq = 0.027, .speed = -1.3, .alpha = 0.34 },
        .{ .amp = 0.6, .freq = 0.041, .speed = 1.7, .alpha = 0.3 },
    };
    const calm: f32 = if (b.working) 4 else 3;
    for (layers, 0..) |l, i| {
        var path = p.path();
        path.moveTo(0, h);
        const steps: usize = 64;
        for (0..steps + 1) |k| {
            const x = w * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(steps));
            // Its two ends sink to nothing: the band fades out at its sides.
            const edge = @sin(std.math.pi * x / w);
            const slow = @sin(x * l.freq + b.time * l.speed + @as(f32, @floatFromInt(i)));
            const fast = @sin(x * l.freq * 3.1 + b.time * 9 * l.speed);
            const lift = (calm * (1 + slow) + b.e * 14 * (0.6 + 0.4 * fast)) * l.amp * edge;
            path.lineTo(x, h - 2 - lift);
        }
        path.lineTo(w, h);
        path.close();
        const a = @min(1, l.alpha * (1 + b.e));
        p.fill(&path, .{ .linear = .{ .from = .{ 0, 0 }, .to = .{ w, 0 }, .stops = &.{
            .{ .offset = 0, .color = hues[0].alpha(0) },
            .{ .offset = 0.2, .color = hues[i % 3].alpha(a) },
            .{ .offset = 0.5, .color = hues[(i + 1) % 3].alpha(a) },
            .{ .offset = 0.8, .color = hues[(i + 2) % 3].alpha(a) },
            .{ .offset = 1, .color = hues[2].alpha(0) },
        } } });
    }
}

/// The band over the composer, `width` points wide: still when nothing
/// happens, drifting while the agent works, swelling as keys are typed.
pub fn waves(c: *ui.Context, w: *const Waves, width: f32, working: bool) void {
    const e = energy(w, c.time);
    const moving = working or e > 0;
    // Still, it keeps the time it stopped at: the same picture, not drawn again.
    const time: f32 = if (moving) @floatCast(@mod(c.time, 1000)) else 0;
    if (moving) tick(c);
    _ = ui.canvas(c, .{ .w = width, .h = 30 }, .{}, Band{ .time = time, .e = e, .working = working }, drawBand);
}

/// Notes a key typed in the draft, now `len` long.
pub fn typed(w: *Waves, c: *ui.Context, len: usize) void {
    if (len > w.len) w.kick = c.time;
    w.len = len;
}

test "a key typed swells the band, gone in most of a second; a draft sent does not" {
    var w: Waves = .{};
    var c: ui.Context = undefined;
    c.time = 10;
    typed(&w, &c, 1);
    try std.testing.expectEqual(@as(f32, 1), energy(&w, 10));
    try std.testing.expect(energy(&w, 10.5) > 0 and energy(&w, 10.5) < 1);
    try std.testing.expectEqual(@as(f32, 0), energy(&w, 11));
    // Sent: the draft is cleared, and nothing swells.
    c.time = 20;
    typed(&w, &c, 0);
    try std.testing.expectEqual(@as(f32, 0), energy(&w, 20));
}
