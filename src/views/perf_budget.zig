//! What `zig build bench` holds frame times to: a scenario whose frames
//! are over it fails the bench, so the app does not get slower a change at
//! a time without anyone seeing it. `zig build test` runs no `perf:` test.
const std = @import("std");

/// One frame at 60 Hz, ms.
pub const frame_60hz = 1000.0 / 60.0;

/// The most the 95th percentile of a scenario's frames may take, ms: a
/// frame at 60 Hz. Taken from measuring (ReleaseSmall, a Linux container):
/// most scenarios' p95 are 2–6 ms, the slowest 9.5 ms (a transcript of
/// 3000 lines of code with logs of 5000 lines open, the wheel going up).
/// Measured on a slower machine, or with longer scenarios, it may need
/// measuring again.
pub const p95_ms = frame_60hz;

/// Fails when `p95` (ms) of the scenario `name` is over the budget.
pub fn check(name: []const u8, p95: f64) !void {
    if (p95 <= p95_ms) return;
    std.debug.print("  OVER BUDGET: {s}: p95 {d:.2} ms, budget {d:.1} ms\n", .{ name, p95, p95_ms });
    return error.OverBudget;
}
