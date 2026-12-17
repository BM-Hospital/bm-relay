//! Pinned answers: the user marks a turn's answer, the thread lists the
//! marks, and picking one scrolls to it. Kept in the session's record, so
//! they stay when the app opens again.
const std = @import("std");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const store = @import("../host/store.zig");

const App = app_mod.App;
const Session = state.Session;

/// The pins of `s`, the first turn first.
pub fn list(a: *const App, s: *const Session) []const store.Pin {
    const id = s.id orelse return &.{};
    const rec = a.store.session(id) orelse return &.{};
    return rec.pins;
}

pub fn has(a: *const App, s: *const Session, turn: usize) bool {
    for (list(a, s)) |p| if (p.turn == turn) return true;
    return false;
}

/// Pins turn `turn` of `s`, or unpins it.
pub fn toggle(a: *App, s: *Session, turn: usize) void {
    const id = s.id orelse return a.failToast("Pin once the session has started");
    const rec = a.store.sessionMut(id) orelse return a.failToast("This session is not saved yet");
    var out: std.ArrayList(store.Pin) = .empty;
    const ar = a.store.a();
    var dropped = false;
    for (rec.pins) |p| {
        if (p.turn == turn) dropped = true else out.append(ar, p) catch return;
    }
    if (!dropped) {
        const prompt = if (turn < s.thread.turns.items.len) s.thread.turns.items[turn].prompt.items else "";
        out.append(ar, .{ .turn = turn, .label = a.store.dupe(label(prompt)) }) catch return;
        std.mem.sort(store.Pin, out.items, {}, struct {
            fn lt(_: void, x: store.Pin, y: store.Pin) bool {
                return x.turn < y.turn;
            }
        }.lt);
    }
    rec.pins = out.items;
    a.store.save();
    a.redraw();
}

/// Scrolls the thread of `s` to turn `turn` (`thread.draw` does it).
pub fn jump(a: *App, s: *Session, turn: usize) void {
    a.jump = .{ .key = s.key, .turn = turn };
    a.redraw();
}

/// A prompt's first line, as much of it as a menu shows.
pub fn label(prompt: []const u8) []const u8 {
    const t0 = std.mem.trim(u8, prompt, " \r\n\t");
    const line = t0[0 .. std.mem.indexOfScalar(u8, t0, '\n') orelse t0.len];
    if (line.len == 0) return "Pinned answer";
    var n = @min(line.len, 64);
    while (n < line.len and n > 0 and (line[n] & 0xc0) == 0x80) n -= 1;
    return line[0..n];
}

test "a pin's name is its prompt's first line, cut where a letter ends" {
    try std.testing.expectEqualStrings("fix the popup", label("  fix the popup\nand more"));
    try std.testing.expectEqualStrings("Pinned answer", label("\n"));
    const long = "ờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờờ";
    const cut = label(long);
    try std.testing.expect(cut.len <= 64 and std.unicode.utf8ValidateSlice(cut));
}
