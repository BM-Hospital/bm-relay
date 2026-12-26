//! Lets go of agents nobody uses. Each is a program of its own, a hundred
//! megabytes and more: Claude Code's takes about 250 with a session open.
//! A session left for ten minutes has its agent put down, its turns kept:
//! opened again, it resumes. The agents started only to list sessions
//! (Home's History, Settings' Storage) stop a minute after their page went.
const std = @import("std");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const agent = @import("agent.zig");
const agent_terms = @import("agent_terms.zig");
const orchestra = @import("orchestra.zig");
const transcript = @import("../model/transcript.zig");
const json = @import("../acp/json.zig");

const App = app_mod.App;
const Session = state.Session;

/// How long a session's agent stays, unused, once another session shows.
pub const session_ms: i64 = 10 * 60_000;
/// How long the agent behind a list stays once the list no longer shows.
pub const list_ms: i64 = 60_000;

/// When a list was last left: 0 while it shows.
pub const Away = struct {
    /// The frame being drawn, or the last one, shows it.
    shown: bool = false,
    since: i64 = 0,

    fn look(w: *Away, now: i64) void {
        if (w.shown) w.since = 0 else if (w.since == 0) w.since = now;
    }

    fn over(w: *const Away, now: i64) bool {
        return w.since != 0 and now - w.since >= list_ms;
    }
};

/// Before each frame: what the last one showed, then what is due.
pub fn frame(a: *App) void {
    due(a, a.now());
    // The frame says anew whether it shows them.
    a.history.away.shown = false;
    a.storage.away.shown = false;
    arm(a);
}

/// Stops what has been idle long enough.
fn due(a: *App, now: i64) void {
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (s.conn == null or !unused(a, s)) {
            s.idle_since = 0;
            continue;
        }
        if (s.idle_since == 0) s.idle_since = now;
        if (now - s.idle_since < session_ms) continue;
        // Asked only now, as it reads the session's calls. Asked again
        // after as long.
        if (background(&s.thread)) {
            s.idle_since = now;
            continue;
        }
        s.idle_since = 0;
        agent.rest(a, s);
    };
    a.history.away.look(now);
    a.storage.away.look(now);
    if (a.history.conn != null and !a.history.loading and a.history.away.over(now)) a.history.deinit();
    const st = &a.storage;
    // Its scan goes with it: the page scans again when it is opened.
    if (st.conn != null and !st.loading and !st.deleting and st.away.over(now)) st.deinitAll(a.gpa);
}

/// Whether nobody looks at `s`, nothing goes on in it, and its agent can
/// be started again as it was.
fn unused(a: *App, s: *const Session) bool {
    if (s == a.active or s == a.beside) return false;
    if (s.opening or s.thread.running() or s.permission != null or s.tally != null or s.stopping != null) return false;
    if (s.queue.items.len > 0) return false;
    // One nobody wrote in: its agent has nothing to lose.
    if (s.id == null) return s.isEmpty();
    if (!s.caps.load or s.isEmpty()) return false;
    return !agent_terms.running(a, s) and !orchestra.handedOn(a, s);
}

/// Whether a call of the turns that ran here left something going in the
/// agent's own process, which would end with it: a command or a subagent
/// in the background, a watch, a wake-up set for later. Nothing says when
/// those end, so once is enough: the agent stays.
fn background(th: *const transcript.Thread) bool {
    for (th.turns.items) |t| {
        // Replayed: what it left went with an earlier process.
        if (t.timed and leftGoing(t.items.items)) return true;
    }
    return false;
}

fn leftGoing(items: []const transcript.Item) bool {
    for (items) |it| if (it == .tool) {
        const x = it.tool;
        // Claude Code's Bash and Agent, then Monitor, ScheduleWakeup and
        // CronCreate, known by what they are given: an agent need not send
        // its tools' names.
        if (json.boolean(x.input, "run_in_background")) return true;
        for ([_][]const u8{ "persistent", "delaySeconds", "cron" }) |key| if (json.has(x.input, key)) return true;
        // Put there without being asked for: the answer is short and says so.
        if (x.output.len < 2000) for ([_][]const u8{ "in background", "in the background", "Async agent launched", "running with session ID" }) |words| {
            if (std.mem.indexOf(u8, x.output, words) != null) return true;
        };
        if (leftGoing(x.children.items)) return true;
    };
    return false;
}

/// Whether an agent runs that may be due later.
fn waits(a: *App) bool {
    if (a.history.conn != null or a.storage.conn != null) return true;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| if (s.conn != null and s != a.active) return true;
    return false;
}

/// Whether a timer is set.
var armed = false;

/// Looks again in a minute: a window draws no frames while nothing
/// changes, which is when agents are idle.
fn arm(a: *App) void {
    if (armed or a.window == null) return;
    if (!waits(a)) return;
    armed = true;
    @import("myzig").App.after(60_000, a, struct {
        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const app: *App = @ptrCast(@alignCast(ctx.?));
            armed = false;
            due(app, app.now());
            arm(app);
        }
    }.run);
}
