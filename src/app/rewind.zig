//! Taking turns back: the folder's files are captured before each prompt
//! goes to the agent and after its turn ends (`host/checkpoint.zig`), so
//! what any turn changed can be put back, also after the app was closed.
//!
//! A prompt waits for its capture, at most `wait_ms`: an agent that starts
//! first could change files before they are read. The capture of a turn's
//! end serves as the start of the next when that comes meanwhile, as a
//! queued prompt does.
const std = @import("std");
const json = @import("../acp/json.zig");
const rpc = @import("../acp/rpc.zig");
const jobs = @import("../host/jobs.zig");
const cp = @import("../host/checkpoint.zig");
const state = @import("state.zig");
const turns = @import("turns.zig");
const App = @import("app.zig").App;

const Session = state.Session;

pub const wait_ms: i64 = 3000;

/// A prompt waiting for its capture.
pub const Held = struct {
    arena: std.heap.ArenaAllocator,
    blocks: json.Value,
    conn: *rpc.Conn,
    since: i64,

    pub fn destroy(h: *Held, gpa: std.mem.Allocator) void {
        h.arena.deinit();
        gpa.destroy(h);
    }
};

/// What a session keeps of its turns' files.
pub const State = struct {
    /// Its turns that changed files, first to last; `index` is the turn's
    /// place in the thread.
    kept: std.ArrayList(cp.Turn) = .empty,
    held: ?*Held = null,
    /// The turn that runs, once captured.
    open: ?struct { index: u32, hash: u64, at: i64, before: ?cp.Id = null } = null,
    /// Counts the captures asked for: an answer to an older one is late.
    asked: u32 = 0,
    /// The turn that ended last, while the files it left are captured.
    closing: ?cp.Turn = null,
    /// Which capture reads them.
    closing_asked: u32 = 0,
    /// How often the thread was loaded anew: its turns may have moved.
    loads: u32 = 0,
    /// Files are being put back.
    putting: bool = false,
    /// What was put back last, until the next prompt: Undo.
    undo: ?*Undo = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.kept.deinit(gpa);
        if (s.held) |h| h.destroy(gpa);
        s.held = null;
        s.clearUndo(gpa);
    }

    pub fn clearUndo(s: *State, gpa: std.mem.Allocator) void {
        if (s.undo) |u| {
            u.plan.deinit();
            gpa.destroy(u);
        }
        s.undo = null;
    }

    /// The turn at `index` of the thread, if it changed files.
    pub fn at(s: *const State, index: usize) ?*const cp.Turn {
        for (s.kept.items) |*t| if (t.index == index) return t;
        return null;
    }
};

pub const Undo = struct {
    plan: cp.Plan,
    /// The files as putting them back left them.
    after: cp.Id,
    files: usize,
};

/// The folder its agent works in: a task's may be a worktree of its own.
fn folderOf(a: *App, s: *Session) ?[]const u8 {
    if (s.cwd) |c| return c;
    return (a.workspaceOf(s) orelse return null).path;
}

// ---------------------------------------------------------------------------
// A turn's start.

const Capture = struct {
    a: *App,
    key: u64,
    asked: u32,
    path: []u8,
    tree: ?cp.Id = null,

    fn free(j: *Capture) void {
        j.a.gpa.free(j.path);
        j.a.gpa.destroy(j);
    }
};

fn captureWork(j: *Capture) void {
    j.tree = cp.capture(j.a.gpa, j.a.io, j.path);
}

fn capture(a: *App, s: *Session, comptime done: fn (*Capture) void) bool {
    const path = folderOf(a, s) orelse return false;
    const j = a.gpa.create(Capture) catch return false;
    j.* = .{ .a = a, .key = s.key, .asked = s.files.asked, .path = a.gpa.dupe(u8, path) catch {
        a.gpa.destroy(j);
        return false;
    } };
    jobs.spawn(Capture, j, captureWork, done);
    return true;
}

/// Sends `blocks` (in `arena`, taken) as the prompt of the turn just begun
/// at `index`, once the files it finds are captured.
pub fn send(a: *App, s: *Session, conn: *rpc.Conn, index: usize, prompt: []const u8, arena: std.heap.ArenaAllocator, blocks: json.Value) void {
    const f = &s.files;
    f.clearUndo(a.gpa);
    f.open = .{ .index = @intCast(index), .hash = cp.hashOf(prompt), .at = a.now() };
    const h = a.gpa.create(Held) catch @panic("out of memory");
    h.* = .{ .arena = arena, .blocks = blocks, .conn = conn, .since = a.now() };
    f.held = h;
    // The last turn's end, still being read, is this one's start; files
    // being put back are read once that is done (`putDone`).
    if (f.closing == null and !f.putting) {
        f.asked +%= 1;
        if (!capture(a, s, started)) return release(a, s);
    }
    arm(a);
}

fn started(j: *Capture) void {
    defer j.free();
    const s = j.a.byKey(j.key) orelse return;
    if (s.files.asked != j.asked or s.files.held == null) return;
    if (s.files.open) |*o| o.before = j.tree;
    release(j.a, s);
}

/// The prompt goes to the agent.
fn release(a: *App, s: *Session) void {
    const h = s.files.held orelse return;
    s.files.held = null;
    defer h.destroy(a.gpa);
    if (!s.thread.running()) return;
    if (s.conn != h.conn) return turns.finished(a, s, .{ .err = "The agent stopped before the prompt reached it." });
    turns.request(a, s, h.conn, h.blocks);
    a.redraw();
}

/// Lets go of a prompt that has not gone, as its turn is stopped. False
/// when there is none.
pub fn withhold(a: *App, s: *Session) bool {
    const h = s.files.held orelse return false;
    s.files.held = null;
    s.files.open = null;
    s.files.asked +%= 1;
    h.destroy(a.gpa);
    return true;
}

/// Sends the prompts whose capture takes too long (a slow disk, a huge
/// folder): their turns can't be taken back. Runs each frame and on the timer.
pub fn due(a: *App) void {
    const now = a.now();
    for (a.workspaces.items) |w| for (w.sessions.items) |s| if (s.files.held) |h| {
        if (now - h.since < wait_ms) continue;
        s.files.asked +%= 1;
        s.files.open = null;
        // Read any later, the last turn's end would hold this one's work.
        s.files.closing = null;
        release(a, s);
    };
}

/// A window draws no frames while nothing changes: the timer looks too.
fn arm(a: *App) void {
    if (a.window == null) return;
    @import("myzig").App.after(@intCast(wait_ms + 20), a, struct {
        fn run(ctx: ?*anyopaque) callconv(.c) void {
            due(@ptrCast(@alignCast(ctx.?)));
        }
    }.run);
}

// ---------------------------------------------------------------------------
// A turn's end.

/// The turn that ran is over: what it changed is captured and kept.
pub fn ended(a: *App, s: *Session) void {
    const o = s.files.open orelse return;
    s.files.open = null;
    const before = o.before orelse return;
    s.files.asked +%= 1;
    if (!capture(a, s, stopped)) return;
    s.files.closing_asked = s.files.asked;
    s.files.closing = .{ .index = o.index, .hash = o.hash, .at = o.at, .before = before, .after = .{} };
}

const Keep = struct {
    a: *App,
    key: u64,
    path: []u8,
    session: []u8,
    turn: cp.Turn,
    loads: u32,
    ok: bool = false,
};

fn stopped(j: *Capture) void {
    defer j.free();
    const a = j.a;
    const s = a.byKey(j.key) orelse return;
    const f = &s.files;
    const over = f.closing orelse return;
    if (f.closing_asked != j.asked) return;
    f.closing = null;
    // The next prompt came meanwhile: these files are what it finds.
    if (f.held != null) {
        if (j.tree) |t| {
            f.open.?.before = t;
            release(a, s);
        } else {
            f.asked +%= 1;
            if (!capture(a, s, started)) release(a, s);
        }
    }
    const after = j.tree orelse return;
    if (after.eql(over.before)) return;
    var t = over;
    t.after = after;
    const id = s.id orelse return;
    const k = a.gpa.create(Keep) catch return;
    k.* = .{ .a = a, .key = s.key, .path = a.gpa.dupe(u8, j.path) catch return a.gpa.destroy(k), .session = a.gpa.dupe(u8, id) catch &.{}, .turn = t, .loads = f.loads };
    jobs.spawn(Keep, k, keepWork, keepDone);
}

fn keepWork(k: *Keep) void {
    k.ok = cp.keep(k.a.gpa, k.a.io, k.path, k.session, &k.turn);
}

fn keepDone(k: *Keep) void {
    const a = k.a;
    defer {
        a.gpa.free(k.path);
        a.gpa.free(k.session);
        a.gpa.destroy(k);
    }
    const s = a.byKey(k.key) orelse return;
    if (!k.ok) return;
    if (k.loads == s.files.loads) {
        s.files.kept.append(a.gpa, k.turn) catch {};
    } else match(a.gpa, &s.files.kept, s.thread.turns.items, &.{k.turn});
    a.redraw();
}

// ---------------------------------------------------------------------------
// The turns kept from before.

const List = struct {
    a: *App,
    key: u64,
    path: []u8,
    session: []u8,
    now: i64,
    found: []cp.Turn = &.{},
};

/// Reads which turns of `s`, just loaded, can be taken back.
pub fn load(a: *App, s: *Session) void {
    s.files.loads +%= 1;
    const id = s.id orelse return;
    const path = folderOf(a, s) orelse return;
    const j = a.gpa.create(List) catch return;
    j.* = .{ .a = a, .key = s.key, .now = a.now(), .path = a.gpa.dupe(u8, path) catch return a.gpa.destroy(j), .session = a.gpa.dupe(u8, id) catch &.{} };
    jobs.spawn(List, j, listWork, listDone);
}

fn listWork(j: *List) void {
    j.found = cp.list(j.a.gpa, j.a.io, j.path, j.session, j.now);
}

fn listDone(j: *List) void {
    const a = j.a;
    defer {
        a.gpa.free(j.path);
        a.gpa.free(j.session);
        a.gpa.free(j.found);
        a.gpa.destroy(j);
    }
    const s = a.byKey(j.key) orelse return;
    // Those kept as it read are not in what it found.
    var all: std.ArrayList(cp.Turn) = .empty;
    defer all.deinit(a.gpa);
    all.appendSlice(a.gpa, j.found) catch return;
    for (s.files.kept.items) |t| {
        for (j.found) |o| {
            if (o.at == t.at and o.hash == t.hash) break;
        } else all.append(a.gpa, t) catch return;
    }
    s.files.kept.clearRetainingCapacity();
    match(a.gpa, &s.files.kept, s.thread.turns.items, all.items);
    std.mem.sort(cp.Turn, s.files.kept.items, {}, struct {
        fn less(_: void, x: cp.Turn, y: cp.Turn) bool {
            return x.index < y.index;
        }
    }.less);
    a.redraw();
}

/// Finds the thread's turn of each kept one. An agent may replay a session
/// with other turns than it was had in (a prompt sent into a running turn is
/// one of its own then): one at the same place with the same prompt, or the
/// only one with that prompt. Any other is left out, never guessed at.
fn match(gpa: std.mem.Allocator, out: *std.ArrayList(cp.Turn), thread: anytype, found: []const cp.Turn) void {
    for (found) |t| {
        var at: ?usize = null;
        if (t.index < thread.len and cp.hashOf(thread[t.index].prompt.items) == t.hash) at = t.index else {
            var n: usize = 0;
            for (thread, 0..) |x, i| if (cp.hashOf(x.prompt.items) == t.hash) {
                n += 1;
                at = i;
            };
            for (found) |o| n += @intFromBool(o.hash == t.hash);
            if (n != 2) continue;
        }
        var x = t;
        x.index = @intCast(at orelse continue);
        out.append(gpa, x) catch {};
    }
}

const Forget = struct { a: *App, path: []u8, session: []u8 };

/// Session `id` is deleted for good: what was kept of its turns goes too.
pub fn forget(a: *App, cwd: []const u8, id: []const u8) void {
    if (cwd.len == 0) return;
    const j = a.gpa.create(Forget) catch return;
    j.* = .{ .a = a, .path = a.gpa.dupe(u8, cwd) catch return a.gpa.destroy(j), .session = a.gpa.dupe(u8, id) catch &.{} };
    jobs.spawn(Forget, j, struct {
        fn work(x: *Forget) void {
            if (x.session.len > 0) cp.forget(x.a.gpa, x.a.io, x.path, x.session);
        }
    }.work, struct {
        fn done(x: *Forget) void {
            x.a.gpa.free(x.path);
            x.a.gpa.free(x.session);
            x.a.gpa.destroy(x);
        }
    }.done);
}

// ---------------------------------------------------------------------------
// Putting files back.

/// What the dialog shows, and does when confirmed.
pub const Asked = struct { key: u64, index: usize, plan: cp.Plan };

pub fn clearAsked(a: *App) void {
    if (a.restoring) |*r| r.plan.deinit();
    a.restoring = null;
}

const busy = "Another session is working in this folder: wait until it is done";

const Look = struct {
    a: *App,
    key: u64,
    path: []u8,
    index: usize,
    turns: []cp.Turn,
    again: bool,
    plan: ?cp.Plan = null,
};

/// Whether the files of `s` can be put back now: not while its agent
/// works, nor while what it left is read.
pub fn can(s: *const Session) bool {
    return !s.thread.running() and s.files.held == null and s.files.closing == null and !s.files.putting;
}

/// Whether another session's agent works in the folder of `s`: it would
/// have its files changed under it.
fn shared(a: *App, s: *Session) bool {
    const path = folderOf(a, s) orelse return false;
    for (a.workspaces.items) |w| for (w.sessions.items) |x| {
        if (x == s or !x.thread.running()) continue;
        if (std.mem.eql(u8, folderOf(a, x) orelse continue, path)) return true;
    };
    return false;
}

/// Works out what going back to before turn `index` does, then asks.
pub fn ask(a: *App, s: *Session, index: usize) void {
    look(a, s, index, false);
}

fn look(a: *App, s: *Session, index: usize, again: bool) void {
    if (!can(s)) return;
    if (shared(a, s)) return a.failToast(busy);
    const path = folderOf(a, s) orelse return;
    var from: std.ArrayList(cp.Turn) = .empty;
    for (s.files.kept.items) |t| if (t.index >= index) from.append(a.gpa, t) catch {};
    const j = a.gpa.create(Look) catch return from.deinit(a.gpa);
    j.* = .{ .a = a, .key = s.key, .index = index, .again = again, .turns = from.toOwnedSlice(a.gpa) catch &.{}, .path = a.gpa.dupe(u8, path) catch &.{} };
    jobs.spawn(Look, j, struct {
        fn work(x: *Look) void {
            x.plan = cp.plan(x.a.gpa, x.a.io, x.path, x.turns);
        }
    }.work, looked);
}

fn looked(j: *Look) void {
    const a = j.a;
    defer {
        a.gpa.free(j.path);
        a.gpa.free(j.turns);
        a.gpa.destroy(j);
    }
    var plan = j.plan orelse return a.failToast("git could not read the folder's files");
    const s = a.byKey(j.key);
    if (s == null or !can(s.?) or a.dialog != null) return plan.deinit();
    if (plan.items.len == 0) {
        defer plan.deinit();
        return a.toast(if (plan.left > 0) "Those files can't be put back" else "The files are as they were already");
    }
    clearAsked(a);
    a.restoring = .{ .key = j.key, .index = j.index, .plan = plan };
    if (j.again) a.toast("The files changed meanwhile: look again");
    @import("../views/dialogs.zig").ask(a, .restore_files);
}

const Put = struct {
    a: *App,
    key: u64,
    path: []u8,
    plan: cp.Plan,
    /// The turn gone back to before.
    index: usize = 0,
    /// Null for putting back; else undoing that, from these files.
    undo: ?cp.Id,
    done: cp.Done = .moved,
};

fn putWork(j: *Put) void {
    const gpa = j.a.gpa;
    j.done = if (j.undo) |after|
        cp.apply(gpa, j.a.io, j.path, cp.reversed(j.plan.arena.allocator(), j.plan.items, j.plan.now), after)
    else
        cp.apply(gpa, j.a.io, j.path, j.plan.items, j.plan.now);
}

/// Puts back what the dialog showed.
pub fn confirmed(a: *App) void {
    const r = a.restoring orelse return;
    a.restoring = null;
    const s = a.byKey(r.key);
    if (s == null or !can(s.?) or shared(a, s.?)) {
        var p = r.plan;
        p.deinit();
        return a.failToast("An agent is working in this folder: nothing was restored");
    }
    put(a, s.?, r.plan, r.index, null);
}

/// Takes the last putting back, back.
pub fn undo(a: *App, s: *Session) void {
    const u = s.files.undo orelse return;
    if (!can(s)) return;
    if (shared(a, s)) return a.failToast(busy);
    s.files.undo = null;
    defer a.gpa.destroy(u);
    put(a, s, u.plan, 0, u.after);
}

fn put(a: *App, s: *Session, plan: cp.Plan, index: usize, from: ?cp.Id) void {
    var p = plan;
    const path = folderOf(a, s) orelse return p.deinit();
    const j = a.gpa.create(Put) catch return p.deinit();
    j.* = .{ .a = a, .key = s.key, .path = a.gpa.dupe(u8, path) catch &.{}, .plan = p, .index = index, .undo = from };
    s.files.putting = true;
    jobs.spawn(Put, j, putWork, putDone);
}

fn putDone(j: *Put) void {
    const a = j.a;
    defer {
        a.gpa.free(j.path);
        a.gpa.destroy(j);
    }
    const s = a.byKey(j.key) orelse {
        if (j.done == .err) a.gpa.free(j.done.err);
        return j.plan.deinit();
    };
    s.files.putting = false;
    // A prompt sent meanwhile waits for this.
    if (s.files.held != null) {
        s.files.asked +%= 1;
        if (!capture(a, s, started)) release(a, s);
    }
    switch (j.done) {
        .ok => |d| if (j.undo == null) {
            s.files.clearUndo(a.gpa);
            if (a.gpa.create(Undo)) |u| {
                u.* = .{ .plan = j.plan, .after = d.after, .files = d.files };
                s.files.undo = u;
            } else |_| j.plan.deinit();
            // A prompt sent meanwhile: what it finds is no longer this.
            if (s.thread.running()) s.files.clearUndo(a.gpa);
        } else {
            j.plan.deinit();
            a.toast("The files are as they were before you restored them");
        },
        .moved => {
            defer j.plan.deinit();
            if (j.undo != null) {
                a.failToast("The files have changed since, so nothing was undone");
            } else look(a, s, j.index, true);
        },
        .err => |e| {
            defer j.plan.deinit();
            defer a.gpa.free(e);
            s.setError(e);
        },
    }
    if (a.workspaceOf(s)) |ws| @import("sessions.zig").refreshStatus(a, ws);
    if (a.changes != null) @import("../views/changes.zig").refresh(a);
    a.redraw();
}

test "a kept turn finds its place among the turns replayed, or none" {
    const gpa = std.testing.allocator;
    var th = @import("../model/transcript.zig").Thread.init(gpa);
    defer th.deinit();
    for ([_][]const u8{ "fix it", "also this", "continue", "continue", "last" }) |p| _ = th.begin(p, 0);
    const T = struct {
        fn t(index: u32, prompt: []const u8) cp.Turn {
            return .{ .index = index, .hash = cp.hashOf(prompt), .at = index, .before = .{}, .after = .{} };
        }
    };
    var out: std.ArrayList(cp.Turn) = .empty;
    defer out.deinit(gpa);
    // Had with "also this" sent into the first turn: one less then.
    match(gpa, &out, th.turns.items, &.{ T.t(0, "fix it"), T.t(1, "continue"), T.t(3, "last"), T.t(4, "gone") });
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqual(@as(u32, 0), out.items[0].index);
    try std.testing.expectEqual(@as(u32, 4), out.items[1].index);
    try std.testing.expectEqual(cp.hashOf("last"), out.items[1].hash);
}
