//! Keeps the computer awake while an agent works, or a prompt waits for
//! its time: asleep, the work stops where it is. The display may turn off.
//! One that waits on the user's approval lets it sleep: nothing goes on.
const std = @import("std");
const system = @import("myzig").system;
const App = @import("app.zig").App;

pub const State = struct {
    /// Asked for, and held when the system could.
    on: bool = false,
    held: ?system.Blocker = null,
};

/// Whether there is something to stay awake for.
pub fn wanted(a: *const App) bool {
    if (!a.store.data.stay_awake) return false;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (@import("schedule.zig").next(s) != null) return true;
        if (s.thread.running() and s.permission == null) return true;
    };
    return false;
}

/// Asks the system, or lets go, as that changes.
pub fn update(a: *App) void {
    const want = wanted(a);
    if (want == a.awake.on) return;
    if (!want) return release(a);
    // Asked once: a system that can't is not asked again each frame.
    a.awake.on = true;
    if (a.window != null) a.awake.held = system.preventSleep(a.app, "An agent is working", .system) catch null;
}

pub fn release(a: *App) void {
    if (a.awake.held) |b| b.release();
    a.awake = .{};
}
