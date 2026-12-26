//! Prompts sent later: the draft at a time the user picks ("in an hour",
//! "tomorrow at 9:00"), or "continue" once the agent's usage limit resets.
//! Each waits in its session's `scheduled`, shown above the composer with
//! Send now and ×, and goes when its time comes; into the queue, after
//! the turn, when one runs. Kept when the app closes (`drafts.zig`); one
//! whose time passes meanwhile waits for the user to send it: the agent
//! does not start on work, hours late, as the app opens.
const std = @import("std");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const turns = @import("turns.zig");
const draft = @import("draft.zig");
const clock = @import("../host/clock.zig");

const App = app_mod.App;
const Session = state.Session;

/// What "continue" sends once a limit resets, and how long after it.
pub const continue_text = "continue";
pub const after_reset_ms: i64 = 1000;

/// Waits `text` (with `images`, taken) to send in `s` at `at`.
pub fn add(a: *App, s: *Session, text: []const u8, images: []state.Attachment, at: i64, after_limit: bool) void {
    put(a, s, text, images, at, after_limit, false);
}

/// As `add`, for one kept from before: `missed`, its time has passed.
pub fn put(a: *App, s: *Session, text: []const u8, images: []state.Attachment, at: i64, after_limit: bool, missed: bool) void {
    const own = a.gpa.dupe(u8, text) catch return freeImages(a, images);
    var i: usize = 0;
    while (i < s.scheduled.items.len and s.scheduled.items[i].at <= at) i += 1;
    s.scheduled.insert(a.gpa, i, .{ .text = own, .images = images, .at = at, .after_limit = after_limit, .missed = missed }) catch {
        a.gpa.free(own);
        return freeImages(a, images);
    };
    arm(a);
    a.redraw();
}

fn freeImages(a: *App, images: []state.Attachment) void {
    for (images) |x| x.deinit(a.gpa);
    a.gpa.free(images);
}

/// The draft, with what it attaches, to go at `at`: the composer is
/// cleared for the next.
pub fn draftAt(a: *App, at: i64) void {
    const s = a.active orelse return;
    const text = draft.text(a);
    defer a.gpa.free(text);
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0 and a.attachments.items.len == 0) return;
    const images = a.attachments.toOwnedSlice(a.gpa) catch return;
    add(a, s, trimmed, images, at, false);
    draft.clear(a);
    a.toast(a.print("Scheduled for {s}", .{when(a, at)}));
}

/// "continue" once `s`'s limit resets (or at `at` when it said no time).
pub fn continueAfterLimit(a: *App, s: *Session, at: i64) void {
    for (s.scheduled.items) |q| if (q.after_limit) return;
    add(a, s, continue_text, &.{}, at + after_reset_ms, true);
}

/// The one asked for by the limit's banner, if any.
pub fn limitOne(s: *const Session) ?usize {
    for (s.scheduled.items, 0..) |q, i| if (q.after_limit) return i;
    return null;
}

pub fn cancel(a: *App, s: *Session, i: usize) void {
    if (i >= s.scheduled.items.len) return;
    s.scheduled.orderedRemove(i).deinit(a.gpa);
    a.redraw();
}

/// Sends scheduled prompt `i` of `s` now.
pub fn sendNow(a: *App, s: *Session, i: usize) void {
    if (i >= s.scheduled.items.len) return;
    const q = s.scheduled.orderedRemove(i);
    deliver(a, s, q);
}

/// Sends what is due, in every session. Runs each frame and on the timer.
pub fn due(a: *App) void {
    const now = a.now();
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        while (next(s)) |i| {
            if (s.scheduled.items[i].at > now) break;
            deliver(a, s, s.scheduled.orderedRemove(i));
        }
    };
}

fn deliver(a: *App, s: *Session, q: state.Scheduled) void {
    defer a.gpa.free(q.text);
    s.limit = null;
    turns.deliver(a, s, q.text, q.images);
    a.redraw();
}

/// The one of `s` that goes next, by itself.
pub fn next(s: *const Session) ?usize {
    for (s.scheduled.items, 0..) |q, i| if (!q.missed) return i;
    return null;
}

/// The time the next one is due, if any.
fn soonest(a: *App) ?i64 {
    var best: ?i64 = null;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| if (next(s)) |i| {
        const at = s.scheduled.items[i].at;
        if (best == null or at < best.?) best = at;
    };
    return best;
}

/// The time the timer set last fires: none set for later than needed.
var armed_for: i64 = std.math.maxInt(i64);

/// Wakes the app for the next one due: a window draws no frames while
/// nothing changes, and a prompt due in three hours must still go. At
/// most half a minute ahead, so a computer that slept sends it soon after.
pub fn arm(a: *App) void {
    if (a.window == null) return;
    const at = soonest(a) orelse return;
    const now = a.now();
    const wait: i64 = std.math.clamp(at - now, 50, 30_000);
    if (armed_for <= now + wait and armed_for > now) return;
    armed_for = now + wait;
    @import("myzig").App.after(@intCast(wait), a, struct {
        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const app: *App = @ptrCast(@alignCast(ctx.?));
            armed_for = std.math.maxInt(i64);
            due(app);
            arm(app);
        }
    }.run);
}

/// "15:00", "tomorrow 9:00", "Fri 9:00": when `at` is, as the composer says it.
pub fn when(a: *App, at: i64) []const u8 {
    const now = a.now();
    const offset = clock.offsetMinutes(now);
    const hm = clock.hourMinute(at, offset);
    const today = clock.dayStart(now, offset);
    const day = clock.dayStart(at, offset);
    if (day == today) return a.print("{d}:{d:0>2}", .{ hm.h, hm.m });
    if (day == today + 86_400_000) return a.print("tomorrow {d}:{d:0>2}", .{ hm.h, hm.m });
    const names = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const wd: usize = @intCast(@mod(@divFloor(day + offset * 60_000, 86_400_000), 7));
    return a.print("{s} {d}:{d:0>2}", .{ names[wd], hm.h, hm.m });
}

/// What the "Send later" choices mean, from `now`: in so many minutes, or
/// tomorrow at 9:00 local.
pub fn presetAt(now: i64, which: Preset) i64 {
    return switch (which) {
        .half_hour => now + 30 * 60_000,
        .hour => now + 60 * 60_000,
        .three_hours => now + 3 * 60 * 60_000,
        .tomorrow_morning => blk: {
            const offset = clock.offsetMinutes(now);
            break :blk clock.dayStart(now, offset) + 86_400_000 + 9 * 3_600_000;
        },
    };
}

pub const Preset = enum { half_hour, hour, three_hours, tomorrow_morning };
