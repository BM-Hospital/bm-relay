//! Motion: a ring turning round a folder's mark while one of its sessions
//! works (Settings, Appearance, "Working ring"), and snow over the composer
//! (Settings, Appearance, "Snow").
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("tokens.zig");

/// Sets a gradient on `d`, kept in the frame's memory.
fn gradient(c: *ui.Context, d: ui.Div, g: ui.Gradient) void {
    const ar = c.alloc();
    const p = ar.create(ui.Gradient) catch return;
    p.* = g;
    p.stops = ar.dupe(ui.Stop, g.stops) catch return;
    c.node(d.index).style.gradient = p;
}

/// Room a ring takes round its mark, on each side: the ring, and a hair
/// of the background between it and the mark.
pub const ring_pad: f32 = 3;

/// Begins a box `size` points (plus the ring) round a mark: while `on`, an
/// arc turns round it on a faint track, brightest at its head. The box is as
/// large either way, so nothing moves as the ring comes and goes. Put the
/// mark in it on a solid base (`ringBase`), and end it with `.end()`.
pub fn ring(c: *ui.Context, size: f32, radius: f32, on: bool) ui.Div {
    const box = ui.div(c).w(size + 2 * ring_pad).h(size + 2 * ring_pad).center().rounded(radius + ring_pad);
    if (on) {
        // A third of the way round, then the track: from the tail's fade
        // to the head, as light as the effects' pink goes.
        const track = t.gray_1000.alpha(0.12);
        gradient(c, box, .{ .kind = .conic, .start = 0, .oklab = true, .stops = &.{
            .{ .color = track, .at = 0 },
            .{ .color = track, .at = 0.6 },
            .{ .color = purple.alpha(0.5), .at = 0.72 },
            .{ .color = pink, .at = 0.92 },
            .{ .color = blush.mix(.white, 0.4), .at = 1 },
        } });
        // The arc turns as a motion track: frames that only turn it run
        // no view code. `steps` a turn.
        ui.motion.clockWith(c, box.index, 1.2, Turn.steps, Turn{}, Turn.apply);
    }
    return box;
}

const Turn = struct {
    const steps = 72;
    /// The gradient's start at step `at` of a turn (a clock track's value
    /// is its step, 0 to `steps`). The gradient is the frame's own
    /// (`gradient`, in its arena), made for this box alone.
    fn apply(_: Turn, at: f32, n: *ui.Node) void {
        if (n.style.gradient) |g| @constCast(g).start = at * (360.0 / @as(f32, steps));
    }
};

/// The solid base a ringed mark sits on, a hair inside the ring.
pub fn ringBase(c: *ui.Context, size: f32, radius: f32) ui.Div {
    const room = size + 2 * (ring_pad - 2);
    return ui.div(c).w(room).h(room).center().rounded(radius + ring_pad - 2).bg(t.background_200);
}

// Snow over the composer. A drift lies along the card's top edge, a faint
// light of the effects' colours behind it, frost in the card's top
// corners: still, drawn once (`frozen`). The drift rolls slowly like a
// sea's waves; flakes fall onto it, swaying; a key typed throws a puff of snow up where the draft
// ends, with a flash of light, and a draft sent throws more: these move,
// drawn each frame (`falling`), 24 frames a second, 40 while puffs fly.

/// How far over the card the snow reaches, in points.
pub const snow_h: f32 = 66;
/// The card's corner radius: the snow keeps inside its straight edge.
const corner: f32 = 20;

/// The snow's colours, and the working ring's: three, across the drift.
pub const Hue = enum {
    rose,
    ice,
    mint,
    amber,
    lilac,
    pearl,

    pub fn name(h: Hue) []const u8 {
        return switch (h) {
            .rose => "Rose",
            .ice => "Ice",
            .mint => "Mint",
            .amber => "Amber",
            .lilac => "Lilac",
            .pearl => "Pearl",
        };
    }

    pub fn colors(h: Hue) [3]ui.Color {
        return switch (h) {
            .rose => .{ .hex(0xa646c4), .hex(0xeb6db8), .hex(0xf498ce) },
            .ice => .{ .hex(0x4f7cff), .hex(0x5fb2ff), .hex(0x9fe3ff) },
            .mint => .{ .hex(0x16a37a), .hex(0x35cf9c), .hex(0x9ff0cf) },
            .amber => .{ .hex(0xe0662a), .hex(0xf5a524), .hex(0xffd27a) },
            .lilac => .{ .hex(0x6d54d8), .hex(0xac85f6), .hex(0xe0c8ff) },
            .pearl => .{ .hex(0x8f9bb3), .hex(0xc3cddd), .hex(0xf1f5fb) },
        };
    }

    pub fn parse(s: []const u8) Hue {
        return std.meta.stringToEnum(Hue, s) orelse .rose;
    }
};

/// The colours in use, set from Settings each frame (`use`).
var purple = ui.Color.hex(0xa646c4);
var pink = ui.Color.hex(0xeb6db8);
var blush = ui.Color.hex(0xf498ce);

pub fn use(h: Hue) void {
    const cs = h.colors();
    purple = cs[0];
    pink = cs[1];
    blush = cs[2];
}

/// The three colours across the drift, `u` from 0 to 1.
fn hueAt(u: f32) ui.Color {
    return if (u < 0.5) purple.mix(pink, u * 2) else pink.mix(blush, (u - 0.5) * 2);
}

/// The drift's height at `u` along it, from 0 to 1, `wave` seconds into
/// its swell: it floats, rising and sinking like snow on a slow sea, a
/// long swell passing along it while its bumps drift a little, its ends
/// sinking smoothly to nothing.
fn drift(u: f32, wave: f32) f32 {
    const e = @min(1, @min(u / 0.14, (1 - u) / 0.14));
    const s = e * e * (3 - 2 * e);
    const bumps = 0.58 + 0.22 * @sin(u * std.math.pi * 5 + 0.35 - wave * 0.35) + 0.13 * @sin(u * std.math.pi * 11 + 1.8 + wave * 0.5) + 0.07 * @cos(u * std.math.pi * 19 - 0.6 - wave * 0.7);
    const swell = 1 + 0.34 * @sin(wave * 1.15 - u * std.math.pi * 1.6);
    const bob = 1 + 0.14 * @sin(wave * 0.7 + 1.3);
    return s * s * @max(0.24, bumps) * swell * bob;
}

const drift_h: f32 = 8.4;

/// A random number from 0 to 1, the next of `seed`'s.
fn rand(seed: *u32) f32 {
    seed.* = @truncate(@as(u64, seed.*) * 16807 % 2147483647);
    return @floatCast(@as(f64, @floatFromInt(seed.* - 1)) / 2147483646.0);
}

const Flake = struct { x: f32 = 0, y: f32 = 0, vx: f32 = 0, vy: f32 = 0, r: f32 = 0, depth: f32 = 0, phase: f32 = 0, sway: f32 = 0, u: f32 = 0 };
const Puff = struct { x: f32, y: f32, vx: f32, vy: f32, r: f32, life: f32 = 0, max: f32, u: f32, star: bool };
const Flash = struct { u: f32, age: f32 = 0, max: f32, strength: f32 };

/// The snow's state: its flakes, the puffs flying, the flashes of light.
pub const Snow = struct {
    flakes: [30]Flake = @splat(.{}),
    puffs: [48]Puff = undefined,
    n_puffs: usize = 0,
    flashes: [6]Flash = undefined,
    n_flashes: usize = 0,
    seed: u32 = 20261211,
    started: bool = false,
    last: f64 = 0,
    /// Seconds the drift has rolled: on only while the snow moves, so it
    /// picks up where it stopped.
    wave: f32 = 0,
    /// The draft's length as last seen: longer, a key was typed; emptied, sent.
    len: usize = 0,
    /// When the person last did something (a key, the pointer, the wheel),
    /// and where the pointer was: the snow stops `idle_s` after.
    active_at: f64 = 0,
    mouse: ui.Point = .{ .x = -1, .y = -1 },

    /// Whether the snow moves this frame: the window in front (`moving`),
    /// and something done in the last `idle_s` or snow still thrown up. An
    /// idle window otherwise drew 24 frames a second for ever, as Winc's
    /// caret stops blinking after the same while.
    pub fn awake(s: *Snow, in: *const ui.Input, now: f64, moving: bool) bool {
        const acted = in.pressed or in.released or in.scroll.x != 0 or in.scroll.y != 0 or in.key != null or
            in.key_down != null or in.chars.len > 0 or in.mouse.x != s.mouse.x or in.mouse.y != s.mouse.y;
        s.mouse = in.mouse;
        if (acted or s.busy() or s.active_at == 0) s.active_at = now;
        return moving and now - s.active_at < idle_s;
    }

    fn flake(s: *Snow, w: f32, anywhere: bool) Flake {
        const depth = 0.45 + rand(&s.seed) * 0.55;
        const u = 0.04 + rand(&s.seed) * 0.92;
        const left = corner + 2;
        return .{
            .x = left + u * @max(40, w - 2 * left),
            .y = if (anywhere) 4 + rand(&s.seed) * (snow_h - 8) else 2 + rand(&s.seed) * 10,
            .vx = (rand(&s.seed) - 0.5) * 4.2,
            .vy = (6.5 + rand(&s.seed) * 9.5) * depth,
            .r = (0.45 + rand(&s.seed) * 0.68) * depth,
            .depth = depth,
            .phase = rand(&s.seed) * std.math.tau,
            .sway = 3.2 + rand(&s.seed) * 4.2,
            .u = u,
        };
    }

    /// Snow thrown up from the drift at `u`: a few for a key, more, from
    /// the middle and wider, for a draft sent.
    fn puff(s: *Snow, w: f32, u: f32, big: bool) void {
        const n: usize = if (big) 18 else 6;
        const left = corner + 4;
        for (0..n) |_| {
            if (s.n_puffs == s.puffs.len) break;
            const at = std.math.clamp(u + (rand(&s.seed) - 0.5) * @as(f32, if (big) 0.88 else 0.24), 0.06, 0.94);
            const star = rand(&s.seed) < @as(f32, if (big) 0.36 else 0.24);
            s.puffs[s.n_puffs] = .{
                .x = left + at * @max(40, w - 2 * left),
                .y = snow_h - drift_h * drift(at, s.wave),
                .vx = (rand(&s.seed) - 0.5) * @as(f32, if (big) 68 else 48),
                .vy = -(if (big) 34 + rand(&s.seed) * 48 else 22 + rand(&s.seed) * 34),
                .r = if (star) 0.95 + rand(&s.seed) * 0.48 else 0.58 + rand(&s.seed) * 0.42,
                .max = @as(f32, if (big) 0.8 else 0.64) + rand(&s.seed) * 0.4,
                .u = at,
                .star = star,
            };
            s.n_puffs += 1;
        }
        if (s.n_flashes == s.flashes.len) {
            std.mem.copyForwards(Flash, s.flashes[0 .. s.flashes.len - 1], s.flashes[1..]);
            s.n_flashes -= 1;
        }
        s.flashes[s.n_flashes] = .{ .u = if (big) 0.5 else u, .max = if (big) 0.85 else 0.58, .strength = if (big) 1 else 0.72 };
        s.n_flashes += 1;
    }

    fn busy(s: *const Snow) bool {
        return s.n_puffs > 0 or s.n_flashes > 0;
    }

    /// Moves it all on to `now`, over a card `w` points wide.
    fn step(s: *Snow, w: f32, now: f64) void {
        if (!s.started) {
            for (&s.flakes) |*f| f.* = s.flake(w, true);
            s.started = true;
            s.last = now;
        }
        const dt: f32 = @floatCast(std.math.clamp(now - s.last, 0.004, 0.05));
        s.last = now;
        s.wave = @mod(s.wave + dt, 1000 * std.math.tau);
        const t_: f32 = @floatCast(@mod(now, 1000));
        const left = corner + 2;
        const right = w - corner - 2;
        for (&s.flakes) |*f| {
            f.y += f.vy * dt;
            f.x += (f.vx + @sin(t_ * 0.95 + f.phase) * f.sway) * dt;
            if (f.y > snow_h - 2 or f.x < left or f.x > right) f.* = s.flake(w, false);
        }
        var i: usize = 0;
        while (i < s.n_puffs) {
            const p = &s.puffs[i];
            p.life += dt;
            p.vy += 112 * dt;
            p.vx *= std.math.pow(f32, 0.28, dt);
            p.x += p.vx * dt;
            p.y += p.vy * dt;
            if (p.life >= p.max or p.y > snow_h + 1 or p.x < corner + 8 or p.x > w - corner - 8) {
                s.puffs[i] = s.puffs[s.n_puffs - 1];
                s.n_puffs -= 1;
            } else i += 1;
        }
        i = 0;
        while (i < s.n_flashes) {
            s.flashes[i].age += dt;
            if (s.flashes[i].age >= s.flashes[i].max) {
                std.mem.copyForwards(Flash, s.flashes[i .. s.n_flashes - 1], s.flashes[i + 1 .. s.n_flashes]);
                s.n_flashes -= 1;
            } else i += 1;
        }
    }
};

/// Notes the draft, now `len` long, on a card `w` points wide, its caret
/// `caret_x` points from the card's left: a key typed throws a puff over
/// the caret (or, not knowing it, where the draft's end would be); a draft
/// emptied at once, sent, more, from the middle.
pub fn typed(s: *Snow, w: f32, len: usize, caret_x: ?f32) void {
    if (len > s.len) s.puff(w, if (caret_x) |x| along(w, x) else guess(len), false) else if (len == 0 and s.len > 0) s.puff(w, 0.5, true);
    s.len = len;
}

/// How far along the drift `x` points from the card's left is, 0 to 1.
fn along(w: f32, x: f32) f32 {
    const left = corner + 4;
    return std.math.clamp((x - left) / @max(40, w - 2 * left), 0.06, 0.94);
}

/// Where along the drift the draft's end is, near enough.
fn guess(len: usize) f32 {
    return std.math.clamp(0.06 + @as(f32, @floatFromInt(len)) * 0.0075, 0.06, 0.94);
}

/// A soft round light: `color` at `alpha` at its middle, gone at `r`.
fn glow(p: *ui.Painter, x: f32, y: f32, r: f32, color: ui.Color, alpha: f32) void {
    p.fillCircle(x, y, r, .{ .radial = .{ .center = .{ x, y }, .radius = r, .stops = &.{
        .{ .offset = 0, .color = color.alpha(alpha) },
        .{ .offset = 0.28, .color = color.alpha(alpha * 0.42) },
        .{ .offset = 0.62, .color = color.alpha(alpha * 0.1) },
        .{ .offset = 1, .color = color.alpha(0) },
    } } });
}

/// A light flattened along the drift, `rx` wide and `ry` tall, at `x` on its foot.
fn ellipse(p: *ui.Painter, x: f32, foot: f32, rx: f32, ry: f32, inner: ui.Color, outer: ui.Color, a_in: f32, a_out: f32) void {
    const k = ry / rx;
    var path = p.path();
    path.ellipse(x, foot, rx, ry);
    p.fill(&path, .{ .radial = .{ .center = .{ x, foot }, .radius = rx, .stops = &.{
        .{ .offset = 0, .color = inner.alpha(a_in) },
        .{ .offset = 0.45, .color = outer.alpha(a_out) },
        .{ .offset = 1, .color = outer.alpha(0) },
    }, .transform = .{ .d = k, .f = foot * (1 - k) } } });
}

const Frozen = struct { w: f32, h: f32, dark: bool, hue: [3]ui.Color };

/// What stays still: the light behind the drift, the frost.
fn drawFrozen(f: Frozen, p: *ui.Painter) void {
    const foot = snow_h;
    const left = corner + 2;
    const right = f.w - corner - 2;
    const span = @max(40, right - left);
    // The light behind, in three colours along the edge.
    p.save();
    p.clipRect(.{ .x = corner, .y = 0, .w = f.w - 2 * corner, .h = foot });
    for ([_][2]f32{ .{ 0.24, 0.22 }, .{ 0.5, 0.3 }, .{ 0.76, 0.22 } }, [_]ui.Color{ purple, pink, blush }) |at, hue| {
        const x = left + at[0] * span;
        const rx = @min(span * at[1], @max(16, @min(x - corner, f.w - corner - x)));
        ellipse(p, x, foot - 1, rx, @min(28, snow_h - 16), hue, hue, if (f.dark) 0.15 else 0.11, if (f.dark) 0.05 else 0.04);
    }
    p.restore();
    // Frost in the card's two top corners: a light, needles, crumbs.
    var card = p.path();
    card.roundRect(1, foot + 1, f.w - 2, f.h - foot - 2, corner - 1, corner - 1);
    p.save();
    p.clip(&card, .nonzero);
    const k: f32 = if (f.dark) 1 else 0.62;
    var seed: u32 = 918273;
    for ([_]f32{ -1, 1 }) |side| {
        const x0 = if (side < 0) @as(f32, 3) else f.w - 3;
        const inward = -side;
        const hue = if (side < 0) purple else blush;
        // Small enough to fade out within the card's padding: what lies in
        // the card (a file, a picture) is not frosted over, and nothing is
        // cut off along a straight edge.
        glow(p, x0 + inward * 3, foot + 3, 13, hue.mix(.white, 0.42), 0.16 * k);
        const needle = hue.mix(.white, 0.52);
        for (0..9) |_| {
            const d = std.math.pow(f32, rand(&seed), 1.35);
            const x = x0 + inward * d * 6;
            const y = foot + 2 + (1 - d * 0.4) * rand(&seed) * 7;
            const len = 3 + rand(&seed) * 5;
            const ang = (if (inward > 0) @as(f32, 0.42) else std.math.pi - 0.42) + (rand(&seed) - 0.5) * 1.15;
            const x1 = x + @cos(ang) * len;
            const y1 = y + @sin(ang) * len;
            const al = (0.1 + rand(&seed) * 0.1) * (1 - d * 0.45) * k;
            p.line(x, y, x1, y1, 0.5 + rand(&seed) * 0.3, needle.alpha(al));
            if (len > 6) {
                const mx = x + (x1 - x) * 0.55;
                const my = y + (y1 - y) * 0.55;
                const b = ang + @as(f32, if (rand(&seed) < 0.5) 0.55 else -0.55);
                p.line(mx, my, mx + @cos(b) * len * 0.42, my + @sin(b) * len * 0.42, 0.45, needle.alpha(al * 0.72));
            }
        }
        const crumb = hue.mix(.white, 0.65);
        for (0..10) |_| {
            const d = std.math.pow(f32, rand(&seed), 1.6) * 12;
            const ang = if (inward > 0) rand(&seed) * std.math.pi * 0.48 else std.math.pi - rand(&seed) * std.math.pi * 0.48;
            p.fillCircle(x0 + @cos(ang) * d, foot + 2 + @sin(ang) * d * 0.9, 0.4 + rand(&seed) * 0.5, .color(crumb.alpha((0.08 + rand(&seed) * 0.1) * (1 - d / 14) * k)));
        }
    }
    p.restore();
}

const Falling = struct { s: *const Snow, w: f32, dark: bool };

/// What moves: the drift rolling, flashes over it, flakes falling, puffs
/// flying.
fn drawFalling(f: Falling, p: *ui.Painter) void {
    const s = f.s;
    const foot = snow_h;
    const left = corner + 2;
    const right = f.w - corner - 2;
    const span = @max(40, right - left);
    {
        const whiten: f32 = if (f.dark) 0.32 else 0;
        // The drift, near white, tinted along it.
        const n: usize = 112;
        var body = p.path();
        var crest = p.path();
        for (0..n + 1) |k| {
            const u = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
            const x = left + u * span;
            const y = foot - drift_h * drift(u, s.wave);
            if (k == 0) body.moveTo(x, y) else body.lineTo(x, y);
            if (k == 0) crest.moveTo(x, y + 0.55) else crest.lineTo(x, y + 0.55);
        }
        body.lineTo(right, foot + 0.5);
        body.lineTo(left, foot + 0.5);
        body.close();
        const a: f32 = if (f.dark) 0.88 else 0.55;
        const tint = [3]ui.Color{ purple.mix(.white, whiten), pink.mix(.white, whiten + 0.04), blush.mix(.white, whiten + 0.1) };
        p.fill(&body, .{ .linear = .{ .from = .{ left, 0 }, .to = .{ right, 0 }, .stops = &.{
            .{ .offset = 0, .color = tint[0].alpha(0) },
            .{ .offset = 0.06, .color = tint[0].alpha(a * 0.6) },
            .{ .offset = 0.16, .color = tint[0].alpha(a) },
            .{ .offset = 0.5, .color = tint[1].alpha(a) },
            .{ .offset = 0.84, .color = tint[2].alpha(a) },
            .{ .offset = 0.94, .color = tint[2].alpha(a * 0.6) },
            .{ .offset = 1, .color = tint[2].alpha(0) },
        } } });
        // Lit in the dark; on white, the crest is the colour itself, deeper.
        const lit = if (f.dark) [3]ui.Color{ purple.mix(.white, 0.58), pink.mix(.white, 0.64), blush.mix(.white, 0.68) } else [3]ui.Color{ purple, pink, pink.mix(blush, 0.5) };
        p.stroke(&crest, .{ .linear = .{ .from = .{ left, 0 }, .to = .{ right, 0 }, .stops = &.{
            .{ .offset = 0, .color = lit[0].alpha(0) },
            .{ .offset = 0.14, .color = lit[0].alpha(0.86) },
            .{ .offset = 0.5, .color = lit[1].alpha(0.9) },
            .{ .offset = 0.86, .color = lit[2].alpha(0.86) },
            .{ .offset = 1, .color = lit[2].alpha(0) },
        } } }, .{ .width = 1.25, .cap = .round });
    }
    p.save();
    p.clipRect(.{ .x = corner, .y = 0, .w = f.w - 2 * corner, .h = foot });
    for (s.flashes[0..s.n_flashes]) |fl| {
        const t_ = fl.age / fl.max;
        const strength = @sin(t_ * std.math.pi) * fl.strength;
        const u = std.math.clamp(fl.u, 0.04, 0.96);
        const fade = @min(1, @min(u / 0.14, (1 - u) / 0.14));
        const x = left + u * span;
        const rx = @min(@max(24, span * (0.045 + t_ * 0.18)), @max(12, @min(x - corner, f.w - corner - x)));
        const hue = hueAt(u);
        ellipse(p, x, foot - 1, rx, @min(32, rx * 0.62), hue.mix(.white, 0.55), hue, @as(f32, if (f.dark) 0.56 else 0.44) * strength * fade, @as(f32, if (f.dark) 0.24 else 0.18) * strength * fade);
    }
    p.restore();
    for (s.flakes) |fl| {
        const in_ = std.math.clamp((fl.y - 2) / 18, 0, 1);
        const out = std.math.clamp((foot - 2 - fl.y) / 12, 0, 1);
        const sides = std.math.clamp(@min(fl.x - left, right - fl.x) / 44, 0, 1);
        const a = in_ * in_ * (3 - 2 * in_) * out * sides * (0.46 + 0.44 * fl.depth) * @as(f32, if (f.dark) 0.9 else 0.76);
        if (a <= 0.015) continue;
        const tint = hueAt(fl.u).mix(.white, if (f.dark) 0.38 else 0.16);
        glow(p, fl.x, fl.y, fl.r * 2.1, tint.mix(.white, 0.3), 0.42 * a * 0.55);
        p.fillCircle(fl.x, fl.y, fl.r, .color(tint.alpha(a)));
    }
    for (s.puffs[0..s.n_puffs]) |pf| {
        const t_ = pf.life / pf.max;
        const life = if (t_ < 0.12) t_ / 0.12 else std.math.pow(f32, 1 - (t_ - 0.12) / 0.88, 1.35);
        const sides = std.math.clamp(@min(pf.x - (corner + 8), f.w - corner - 8 - pf.x) / 40, 0, 1);
        const rise = std.math.clamp((pf.y - 4) / 16, 0, 1);
        const a = life * sides * rise * @as(f32, if (f.dark) 0.96 else 0.84);
        if (a <= 0.015) continue;
        const tint = hueAt(pf.u).mix(.white, if (f.dark) 0.28 else 0.1);
        const r = pf.r * (0.85 + 0.22 * (1 - t_));
        glow(p, pf.x, pf.y, r * 2.4, tint.mix(.white, 0.3), 0.42 * a * 0.72);
        p.fillCircle(pf.x, pf.y, r, .color(ui.Color.white.mix(tint, if (f.dark) 0 else 0.6).alpha(a)));
        if (pf.star and life > 0.28) {
            const arm = r * 2.2;
            const c = tint.mix(.white, 0.55).alpha(a * 0.78);
            p.line(pf.x - arm, pf.y, pf.x + arm, pf.y, 0.68, c);
            p.line(pf.x, pf.y - arm, pf.x, pf.y + arm, 0.68, c);
        }
    }
}

/// The snow over and on a card `w` by `h` points: put it after the card,
/// in a box placed `snow_h` above the card's top, as wide as it. It holds
/// still, asking for no frames, unless `moving` (the window in front) and
/// the person did something in the last `idle_s` (`Snow.awake`).
pub fn snow(c: *ui.Context, s: *Snow, w: f32, h: f32, moving: bool) void {
    if (w < 80 or h < 20) return;
    if (s.awake(&c.input, c.time, moving)) {
        s.step(w, c.time);
        c.frameIn(if (s.busy()) 1.0 / 40.0 else 1.0 / 24.0);
    } else s.last = c.time;
    const box = ui.div(c).w(w).h(snow_h + h);
    defer box.end();
    _ = ui.canvas(c, .{ .w = w, .h = snow_h + h }, .{}, Frozen{ .w = w, .h = snow_h + h, .dark = t.is_dark, .hue = .{ purple, pink, blush } }, drawFrozen);
    const over = ui.div(c).absolute().offset(0, 0).w(w).h(snow_h);
    _ = ui.canvas(c, .{ .w = w, .h = snow_h }, .{}, Falling{ .s = s, .w = w, .dark = t.is_dark }, drawFalling);
    over.end();
}

/// Seconds without a key, the pointer or the wheel before the snow stops.
const idle_s = 10;

test "the snow stops 10 s after the last key or move, and behind other windows" {
    var s: Snow = .{};
    var in: ui.Input = .{ .mouse = .{ .x = 5, .y = 5 } };
    try std.testing.expect(s.awake(&in, 1, true));
    try std.testing.expect(!s.awake(&in, 1, false));
    try std.testing.expect(s.awake(&in, 10.5, true));
    try std.testing.expect(!s.awake(&in, 11.5, true));
    in.chars = "a";
    try std.testing.expect(s.awake(&in, 20, true));
    in.chars = "";
    try std.testing.expect(s.awake(&in, 29, true));
    in.mouse.x = 6;
    try std.testing.expect(s.awake(&in, 40, true));
}

test "a key throws a puff of snow, a draft sent more, and they settle" {
    var s: Snow = .{};
    s.step(600, 1);
    try std.testing.expect(!s.busy());
    typed(&s, 600, 1, null);
    try std.testing.expectEqual(@as(usize, 6), s.n_puffs);
    // Not knowing the caret: where the draft's end would be; knowing it, over it.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0675), s.flashes[0].u, 0.001);
    typed(&s, 600, 2, 300);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), s.flashes[1].u, 0.001);
    try std.testing.expect(s.busy());
    // Emptied at once, as a draft sent: a bigger puff, from the middle.
    typed(&s, 600, 0, null);
    try std.testing.expectEqual(@as(usize, 6 + 6 + 18), s.n_puffs);
    var now: f64 = 1;
    while (now < 3) : (now += 0.04) s.step(600, now);
    try std.testing.expect(!s.busy());
    // The flakes stay over the card, inside its corners.
    for (s.flakes) |f| try std.testing.expect(f.x >= corner and f.x <= 600 - corner and f.y <= snow_h);
}

/// Work under way: an arc a quarter and more of the way round, fading to
/// its tail, turning once in 0.8 s, on a faint track. Drawn once; the turn
/// is a motion track, so frames that only turn it run no view code.
pub fn spinner(c: *ui.Context, size: f32, color: ui.Color) void {
    const box = ui.div(c).w(size).h(size);
    _ = ui.canvas(c, .{ .w = size, .h = size }, .{}, Arc{ .turn = 0, .color = color }, drawArc);
    box.end();
    // In 12 steps a turn, as Herdr caps its spinners: 15 frames a second
    // for each where a smooth turn asks every refresh, and as busy to the eye.
    ui.motion.spinSteps(c, box.index, 0.8, 12);
}

const Arc = struct { turn: f32, color: ui.Color };

fn drawArc(a: Arc, p: *ui.Painter) void {
    const r = p.size.w / 2;
    const width = @max(1.4, r * 0.24);
    const ring_r = r - width / 2 - 0.25;
    var track = p.path();
    track.circle(r, r, ring_r);
    p.stroke(&track, .color(a.color.alpha(0.16)), .{ .width = width });
    // The arc in pieces, each brighter toward the head.
    const head = a.turn * std.math.tau - std.math.pi / 2.0;
    const sweep: f32 = std.math.pi * 0.62;
    const pieces: usize = 10;
    for (0..pieces) |k| {
        const f0 = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(pieces));
        const f1 = @as(f32, @floatFromInt(k + 1)) / @as(f32, @floatFromInt(pieces));
        var seg = p.path();
        seg.arc(r, r, ring_r, head - sweep + sweep * f0, head - sweep + sweep * f1 + 0.02, false);
        p.stroke(&seg, .color(a.color.alpha(0.12 + 0.88 * f1 * f1)), .{ .width = width, .cap = if (k == pieces - 1) .round else .butt });
    }
}

test "a ring's arc goes a quarter of the way round in a quarter of its steps" {
    var g: ui.Gradient = .{ .kind = .conic, .start = 0, .stops = &.{} };
    var n: ui.Node = undefined;
    n.style.gradient = &g;
    Turn.apply(.{}, Turn.steps / 4, &n);
    try std.testing.expectApproxEqAbs(@as(f32, 90), g.start, 0.01);
}
