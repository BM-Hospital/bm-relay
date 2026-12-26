//! The local clock: the time zone's offset from UTC, which Zig's standard
//! library does not know. Day headings and reset times ("resets 3pm") are
//! in the user's local time.
const std = @import("std");
const builtin = @import("builtin");

/// The local time zone's offset from UTC at `now_ms` (milliseconds since
/// 1970, UTC), in minutes: +420 in Vietnam.
pub fn offsetMinutes(now_ms: i64) i64 {
    if (builtin.os.tag == .windows) {
        var tz: TimeZoneInformation = undefined;
        const r = GetTimeZoneInformation(&tz);
        if (r == 0xFFFFFFFF) return 0;
        const extra: i32 = if (r == 2) tz.DaylightBias else tz.StandardBias;
        return -@as(i64, tz.Bias + extra);
    }
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return 0;
    // libc's local time of `now`, read back as if it were UTC: the
    // difference is the offset, daylight saving included.
    const t: c_long = @intCast(@divFloor(now_ms, 1000));
    var tm: Tm = undefined;
    if (localtime_r(&t, &tm) == null) return 0;
    const days = daysFromCivil(@as(i64, tm.year) + 1900, @intCast(tm.mon + 1), @intCast(tm.mday));
    const local = days * 86400 + @as(i64, tm.hour) * 3600 + @as(i64, tm.min) * 60 + tm.sec;
    return @divFloor(local - t, 60);
}

/// Days since 1970-01-01 of a date of the proleptic Gregorian calendar.
pub fn daysFromCivil(year: i64, month: u32, day: u32) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The hour and minute shown for `ms` at `offset` minutes from UTC.
pub fn hourMinute(ms: i64, offset: i64) struct { h: u32, m: u32 } {
    const mins = @mod(@divFloor(ms, 60_000) + offset, 24 * 60);
    return .{ .h = @intCast(@divFloor(mins, 60)), .m = @intCast(@mod(mins, 60)) };
}

/// The start of the local day holding `ms`, in milliseconds UTC.
pub fn dayStart(ms: i64, offset: i64) i64 {
    const local = ms + offset * 60_000;
    return @divFloor(local, 86_400_000) * 86_400_000 - offset * 60_000;
}

// The fields every libc's `struct tm` starts with; glibc and macOS add
// more after them (gmtoff, zone), for which room is left.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    rest: [8]usize = undefined,
};
extern "c" fn localtime_r(t: *const c_long, tm: *Tm) ?*Tm;

const SystemTime = extern struct { a: [8]u16 };
const TimeZoneInformation = extern struct {
    Bias: i32,
    StandardName: [32]u16,
    StandardDate: SystemTime,
    StandardBias: i32,
    DaylightName: [32]u16,
    DaylightDate: SystemTime,
    DaylightBias: i32,
};
extern "kernel32" fn GetTimeZoneInformation(tz: *TimeZoneInformation) callconv(.winapi) u32;

test "days from a date, and a day's start at an offset" {
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, 20447), daysFromCivil(2025, 12, 25));
    try std.testing.expectEqual(@as(i64, 11016), daysFromCivil(2000, 2, 29));
    // 2025-12-25 01:00 at UTC+7 is still the 24th in UTC.
    const at = 20447 * 86_400_000 - 6 * 3_600_000;
    try std.testing.expectEqual(@as(i64, 20447 * 86_400_000 - 7 * 3_600_000), dayStart(at, 420));
    const hm = hourMinute(at, 420);
    try std.testing.expectEqual(@as(u32, 1), hm.h);
    // The offset is whole minutes, within a day.
    const off = offsetMinutes(at);
    try std.testing.expect(off > -24 * 60 and off < 24 * 60);
}
