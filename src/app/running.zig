//! The agents running now, for Settings → Running agents: whose each is,
//! what its processes use, and stopping one. A session whose agent is
//! stopped keeps its turns; its next prompt starts the agent again.
const std = @import("std");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const agent = @import("agent.zig");
const rpc = @import("../acp/rpc.zig");
const procs = @import("../host/procs.zig");
const jobs = @import("../host/jobs.zig");

const App = app_mod.App;
const Session = state.Session;

/// How often the processes are measured while the page shows.
pub const every_ms = 2000;

/// The last measure of one agent, known by its connection.
pub const Sample = struct {
    conn: usize,
    usage: procs.Usage,
    /// The share of one core it used since the measure before: 1 is a
    /// whole core. Null at its first.
    cpu: ?f64 = null,
};

pub const State = struct {
    samples: std.ArrayList(Sample) = .empty,
    /// When they were taken (ns, awake), and asked for (ms).
    at: i96 = 0,
    asked: i64 = 0,
    busy: bool = false,
    /// The session whose Stop was pressed while its turn runs: pressed
    /// again, it stops.
    sure: ?u64 = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.samples.deinit(gpa);
        s.samples = .empty;
    }

    pub fn of(s: *const State, conn: *const rpc.Conn) ?Sample {
        for (s.samples.items) |x| if (x.conn == @intFromPtr(conn)) return x;
        return null;
    }
};

pub const Whose = union(enum) {
    session: *Session,
    /// Started ahead of the next session.
    spare,
    /// Listing sessions for Home's History, and for Settings → Storage.
    history,
    storage,
};

pub const Row = struct { conn: *rpc.Conn, agent: []const u8, whose: Whose };

/// Every agent running, in `ar`'s memory: the sessions' first.
pub fn list(a: *App, ar: std.mem.Allocator) []Row {
    var out: std.ArrayList(Row) = .empty;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| if (s.conn) |c| {
        out.append(ar, .{ .conn = c, .agent = s.agent, .whose = .{ .session = s } }) catch {};
    };
    if (a.spare) |sp| out.append(ar, .{ .conn = sp.conn, .agent = sp.agent, .whose = .spare }) catch {};
    if (a.history.conn) |c| out.append(ar, .{ .conn = c, .agent = a.history.agent, .whose = .history }) catch {};
    if (a.storage.conn) |c| out.append(ar, .{ .conn = c, .agent = a.storage.agent[0..a.storage.agent_len], .whose = .storage }) catch {};
    return out.items;
}

/// Whether the session's agent can be stopped and its conversation go on
/// later: it has none yet, or the agent opens sessions again.
pub fn canStop(s: *const Session) bool {
    return s.isEmpty() or (s.id != null and s.caps.load);
}

/// Stops what `r` shows. `r` and its connection are gone after it.
pub fn stop(a: *App, r: Row) void {
    switch (r.whose) {
        .session => |s| agent.putDown(a, s),
        .spare => agent.dropSpare(a),
        .history => a.history.deinit(),
        .storage => {
            r.conn.stop();
            a.storage.conn = null;
            a.storage.ready = false;
        },
    }
    a.running.sure = null;
    a.redraw();
}

const Job = struct {
    a: *App,
    gpa: std.mem.Allocator,
    io: std.Io,
    conns: []usize,
    targets: []procs.Target,
    usage: []procs.Usage,
    at: i96 = 0,

    fn work(j: *Job) void {
        procs.measure(j.gpa, j.io, j.targets, j.usage);
        j.at = std.Io.Clock.awake.now(j.io).toNanoseconds();
    }

    fn done(j: *Job) void {
        const a = j.a;
        const st = &a.running;
        const secs = @as(f64, @floatFromInt(j.at - st.at)) / std.time.ns_per_s;
        var next: std.ArrayList(Sample) = .empty;
        for (j.conns, j.usage) |conn, u| {
            var x: Sample = .{ .conn = conn, .usage = u };
            for (st.samples.items) |old| if (old.conn == conn and secs > 0) {
                x.cpu = @as(f64, @floatFromInt(u.cpu_ns -| old.usage.cpu_ns)) / std.time.ns_per_s / secs;
            };
            next.append(a.gpa, x) catch {};
        }
        st.samples.deinit(a.gpa);
        st.samples = next;
        st.at = j.at;
        st.busy = false;
        j.free();
        a.redraw();
    }

    fn free(j: *Job) void {
        for (j.targets) |t| t.close();
        j.gpa.free(j.conns);
        j.gpa.free(j.targets);
        j.gpa.free(j.usage);
        j.gpa.destroy(j);
    }
};

/// Measures `rows` again when it is time: the page calls it as it draws.
pub fn poll(a: *App, rows: []const Row) void {
    const st = &a.running;
    const now = a.now();
    if (st.busy or rows.len == 0) return;
    // An agent not measured yet is measured now.
    const all_known = for (rows) |r| {
        if (st.of(r.conn) == null) break false;
    } else true;
    const gap: i64 = if (all_known) every_ms else 250;
    if (now >= st.asked and now - st.asked < gap) return;
    st.asked = now;
    var conns: std.ArrayList(usize) = .empty;
    var targets: std.ArrayList(procs.Target) = .empty;
    for (rows) |r| {
        const t = procs.Target.of(&r.conn.p) orelse continue;
        targets.append(a.gpa, t) catch {
            t.close();
            break;
        };
        conns.append(a.gpa, @intFromPtr(r.conn)) catch {
            targets.pop().?.close();
            break;
        };
    }
    start(a, &conns, &targets) catch {
        for (targets.items) |t| t.close();
        targets.deinit(a.gpa);
        conns.deinit(a.gpa);
    };
}

fn start(a: *App, conns: *std.ArrayList(usize), targets: *std.ArrayList(procs.Target)) !void {
    const usage = try a.gpa.alloc(procs.Usage, targets.items.len);
    errdefer a.gpa.free(usage);
    const j = try a.gpa.create(Job);
    errdefer a.gpa.destroy(j);
    const own_conns = try a.gpa.dupe(usize, conns.items);
    errdefer a.gpa.free(own_conns);
    const own_targets = try a.gpa.dupe(procs.Target, targets.items);
    j.* = .{ .a = a, .gpa = a.gpa, .io = a.io, .conns = own_conns, .targets = own_targets, .usage = usage };
    conns.deinit(a.gpa);
    targets.deinit(a.gpa);
    a.running.busy = true;
    jobs.spawn(Job, j, Job.work, Job.done);
}
