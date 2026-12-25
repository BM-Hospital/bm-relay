//! An agent's "out of usage" answer, and when it says the limit resets:
//! Claude Code's "You've hit your limit · resets 3pm" or its older
//! "Claude AI usage limit reached|1767225600", Codex's "try again in 2
//! hours" or "try again at 3:05 PM". The composer offers to send
//! "continue" once it resets (`schedule.zig`).
const std = @import("std");

/// Whether `text` is an agent telling it ran out of its usage.
pub fn isLimit(text: []const u8) bool {
    if (text.len == 0 or text.len > 2000) return false;
    const phrases = [_][]const u8{
        "usage limit",
        "hit your limit",
        "hit your session limit",
        "hit your weekly limit",
        "hour limit reached",
        "session limit reached",
        "weekly limit reached",
        "limit reached",
        "out of extra usage",
        "rate limit",
        "quota exceeded",
        "usage_limit_exceeded",
    };
    for (phrases) |p| if (indexOfIgnoreCase(text, p) != null) return true;
    return false;
}

/// When the limit `text` names resets, in milliseconds UTC; null when it
/// names no time this can read. `now` is the time it was said, `offset`
/// the local time zone's minutes from UTC: a time of day ("resets 3pm")
/// is local, the next one to come.
pub fn resetAt(text: []const u8, now: i64, offset: i64) ?i64 {
    // "…limit reached|1767225600": seconds since 1970.
    if (std.mem.lastIndexOfScalar(u8, text, '|')) |bar| {
        const digits = std.mem.trim(u8, text[bar + 1 ..], " \r\n\t.");
        if (digits.len >= 9 and digits.len <= 11) if (std.fmt.parseInt(i64, digits, 10)) |secs| {
            const at = secs * 1000;
            if (at > now) return at;
        } else |_| {};
    }
    // "try again in 2 hours 5 minutes", "resets in 45 minutes".
    if (afterWord(text, " in ")) |rest| if (relative(rest)) |ms| return now + ms;
    // "resets 3pm", "resets at 11:30am", "try again at 3:05 PM", "resets 15:00".
    for ([_][]const u8{ "resets at ", "reset at ", "resets ", "try again at ", "available again at " }) |w| {
        if (afterWord(text, w)) |rest| if (clock(rest)) |hm| return next(now, offset, hm[0], hm[1]);
    }
    return null;
}

/// Where `needle` first is in `hay`, letter case ignored (ASCII).
pub fn indexOfIgnoreCase(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// The text after the first `word` (letter case ignored).
fn afterWord(text: []const u8, word: []const u8) ?[]const u8 {
    const at = indexOfIgnoreCase(text, word) orelse return null;
    return text[at + word.len ..];
}

/// "2 hours 5 minutes", "45 minutes", "1h 30m", "3 days": milliseconds.
fn relative(text: []const u8) ?i64 {
    var total: i64 = 0;
    var found = false;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and text[i] == ' ') i += 1;
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == start) break;
        const n = std.fmt.parseInt(i64, text[start..i], 10) catch return null;
        while (i < text.len and text[i] == ' ') i += 1;
        const ws = i;
        while (i < text.len and std.ascii.isAlphabetic(text[i])) i += 1;
        const unit = text[ws..i];
        const ms: i64 = if (unit.len == 0) return null else switch (std.ascii.toLower(unit[0])) {
            'd' => 86_400_000,
            'h' => 3_600_000,
            'm' => if (unit.len >= 2 and std.ascii.toLower(unit[1]) == 'o') return null else 60_000,
            's' => 1000,
            else => return null,
        };
        total += n * ms;
        found = true;
        while (i < text.len and (text[i] == ',' or text[i] == ' ')) i += 1;
        if (i + 3 <= text.len and std.ascii.eqlIgnoreCase(text[i .. i + 3], "and")) i += 3;
    }
    return if (found and total > 0) total else null;
}

/// "3pm", "3 pm", "11:30am", "3:05 PM", "15:00": the hour and minute, on
/// a 24-hour clock. Null when a day comes first ("resets Mon 9am",
/// "resets Jan 5"): a time of day alone is read.
fn clock(text: []const u8) ?[2]u32 {
    var i: usize = 0;
    while (i < text.len and text[i] == ' ') i += 1;
    const start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == start or i - start > 2) return null;
    var h = std.fmt.parseInt(u32, text[start..i], 10) catch return null;
    var m: u32 = 0;
    var colon = false;
    if (i < text.len and text[i] == ':') {
        const ms = i + 1;
        i = ms;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i - ms != 2) return null;
        m = std.fmt.parseInt(u32, text[ms..i], 10) catch return null;
        colon = true;
    }
    while (i < text.len and text[i] == ' ') i += 1;
    const rest = text[i..];
    const am = std.ascii.startsWithIgnoreCase(rest, "am") or std.ascii.startsWithIgnoreCase(rest, "a.m");
    const pm = std.ascii.startsWithIgnoreCase(rest, "pm") or std.ascii.startsWithIgnoreCase(rest, "p.m");
    if (am or pm) {
        if (h == 0 or h > 12) return null;
        h = (h % 12) + (if (pm) @as(u32, 12) else 0);
    } else if (!colon) return null; // "resets 5" is no time
    if (h > 23 or m > 59) return null;
    return .{ h, m };
}

/// The next `h`:`m` local time after `now`.
fn next(now: i64, offset: i64, h: u32, m: u32) i64 {
    const day = @import("../host/clock.zig").dayStart(now, offset);
    var at = day + (@as(i64, h) * 60 + m) * 60_000;
    if (at <= now) at += 86_400_000;
    return at;
}

test "limits read as limits; answers that only mention one do not" {
    try std.testing.expect(isLimit("You've hit your limit · resets 3pm (Asia/Saigon)"));
    try std.testing.expect(isLimit("Claude AI usage limit reached|1767225600"));
    try std.testing.expect(isLimit("5-hour limit reached ∙ resets 11pm"));
    try std.testing.expect(isLimit("You've hit your usage limit. Upgrade to Pro or try again in 2 hours 5 minutes."));
    try std.testing.expect(!isLimit("Done: the tests pass."));
    try std.testing.expect(!isLimit(""));
}

test "when a limit resets: epoch, relative, and a local time of day" {
    // 2025-12-25 10:00 at UTC+7 (03:00 UTC).
    const day = @import("../host/clock.zig").daysFromCivil(2025, 12, 25) * 86_400_000;
    const now = day + 3 * 3_600_000;
    try std.testing.expectEqual(@as(?i64, 1767225600 * 1000), resetAt("Claude AI usage limit reached|1767225600", now, 420));
    try std.testing.expectEqual(@as(?i64, now + 2 * 3_600_000 + 5 * 60_000), resetAt("try again in 2 hours 5 minutes.", now, 420));
    try std.testing.expectEqual(@as(?i64, now + 90 * 60_000), resetAt("Resets in 1h 30m", now, 420));
    // 3pm local, today: 08:00 UTC.
    try std.testing.expectEqual(@as(?i64, day + 8 * 3_600_000), resetAt("You've hit your limit · resets 3pm (Asia/Saigon)", now, 420));
    try std.testing.expectEqual(@as(?i64, day + 8 * 3_600_000 + 5 * 60_000), resetAt("Try again at 3:05 PM.", now, 420));
    // 9am local has passed: tomorrow's.
    try std.testing.expectEqual(@as(?i64, day + 86_400_000 + 2 * 3_600_000), resetAt("resets at 9am", now, 420));
    try std.testing.expectEqual(@as(?i64, day + 11 * 3_600_000 + 30 * 60_000), resetAt("resets 18:30", now, 420));
    // A day first: not read.
    try std.testing.expectEqual(@as(?i64, null), resetAt("Weekly limit reached · resets Mon 9am", now, 420));
    try std.testing.expectEqual(@as(?i64, null), resetAt("You've hit your limit", now, 420));
}
