//! Folders and the sessions in them: opening a folder, new sessions,
//! selecting, archiving, restoring and renaming them, the split view, and
//! what git says about each folder.
const std = @import("std");
const myzig = @import("myzig");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const agent = @import("agent.zig");
const github = @import("../host/github.zig");
const git = @import("../host/git.zig");
const pickers = @import("../host/pickers.zig");
const jobs = @import("../host/jobs.zig");
const tools = @import("../model/tools.zig");
const store_mod = @import("../host/store.zig");
const handoff = @import("handoff.zig");
const drafts = @import("drafts.zig");

const App = app_mod.App;
const Session = state.Session;
const Workspace = state.Workspace;

/// Adds the folders the store lists and their sessions, as the app starts.
pub fn loadAll(a: *App) void {
    for (a.store.data.workspaces) |p| {
        var dir = std.Io.Dir.cwd().openDir(a.io, p, .{}) catch continue;
        dir.close(a.io);
        _ = addWorkspace(a, p, false);
    }
}

fn addWorkspace(a: *App, path: []const u8, save: bool) *Workspace {
    for (a.workspaces.items) |w| if (std.ascii.eqlIgnoreCase(w.path, path)) return w;
    const w = Workspace.create(a.gpa, path);
    a.workspaces.append(a.gpa, w) catch {};
    if (save) {
        a.store.addWorkspace(path);
        a.store.save();
    }
    listSaved(a, w);
    refreshFolder(a, w);
    return w;
}

/// The sessions started in this folder, newest first; archived ones too,
/// marked as such by the store.
pub fn listSaved(a: *App, w: *Workspace) void {
    for (a.store.data.sessions) |rec| {
        if (!std.ascii.eqlIgnoreCase(rec.cwd, w.path) or rec.hidden) continue;
        if (a.byId(rec.id) != null) continue;
        const s = Session.create(a.gpa, a.newKey(), rec.agent);
        s.setId(rec.id);
        s.saved_title = a.gpa.dupe(u8, if (rec.title.len > 0) rec.title else "Untitled session") catch null;
        s.updated = rec.updated;
        s.loaded = false;
        if (rec.bot.len > 0) s.bot = a.gpa.dupe(u8, rec.bot) catch null;
        if (rec.parent.len > 0) s.parent_id = a.gpa.dupe(u8, rec.parent) catch null;
        s.lead = rec.lead;
        if (rec.worktree.len > 0) s.cwd = a.gpa.dupe(u8, rec.worktree) catch null;
        // A task's session opened again later: a session of its own now.
        if (s.parent_id != null) s.depth = 1;
        w.sessions.append(a.gpa, s) catch {};
        drafts.adopt(a, s);
    }
    sortSessions(a, w);
}

/// Lists the folder's sessions the one updated last first, tasks under
/// their lead (`session_order.zig`).
fn sortSessions(a: *App, w: *Workspace) void {
    @import("session_order.zig").sort(a.gpa, w.sessions.items);
}

/// `s` was just updated (sent something, or its agent answered): it goes
/// to the top of its folder's list.
pub fn touched(a: *App, s: *Session) void {
    s.updated = a.now();
    if (a.workspaceOf(s)) |w| sortSessions(a, w);
}

/// The archived sessions of a folder, from the store.
pub fn archived(a: *const App, w: *const Workspace, out: *std.ArrayList(*const store_mod.Saved), gpa: std.mem.Allocator) void {
    for (a.store.data.sessions) |*rec| if (rec.hidden and std.ascii.eqlIgnoreCase(rec.cwd, w.path)) out.append(gpa, rec) catch {};
    std.mem.sort(*const store_mod.Saved, out.items, {}, struct {
        fn lt(_: void, x: *const store_mod.Saved, y: *const store_mod.Saved) bool {
            return x.updated > y.updated;
        }
    }.lt);
}

// ---------------------------------------------------------------------------
// What the folder holds: its branch, skills and files, and what changed.

const FolderJob = struct {
    a: *App,
    w: *Workspace,
    path: []u8,
    home: []const u8,
    arena: std.heap.ArenaAllocator,
    branch: ?[]u8 = null,
    /// The repository's page on GitHub, if origin is there.
    repo: ?[]u8 = null,
    skills: []pickers.Skill = &.{},
    files: []const []const u8 = &.{},
    status: ?[]git.Change = null,
    with_status: bool,
};

fn alive(a: *App, w: *Workspace) bool {
    for (a.workspaces.items) |x| if (x == w) return true;
    return false;
}

/// One look at a folder at a time: asked again while one runs, one more
/// follows it. Each finished turn asked for one (branch, origin, skills,
/// every tracked file, git's status), so agents ending turns together
/// started as many processes at once, and an older look finishing last
/// put back what it had read; Winc's git refresh runs the same way.
fn startFolderJob(a: *App, w: *Workspace, with_status: bool) void {
    if (w.looking) {
        w.again = true;
        w.again_status = w.again_status or with_status;
        return;
    }
    const job = a.gpa.create(FolderJob) catch return;
    job.* = .{ .a = a, .w = w, .path = a.gpa.dupe(u8, w.path) catch return a.gpa.destroy(job), .home = a.home, .arena = .init(a.gpa), .with_status = with_status };
    w.looking = true;
    jobs.spawn(FolderJob, job, folderWork, folderDone);
}

/// Looks at a folder again: branch, skills, files.
pub fn refreshFolder(a: *App, w: *Workspace) void {
    startFolderJob(a, w, true);
}

/// What git says changed, and the lines each finished turn moved.
pub fn refreshStatus(a: *App, w: *Workspace) void {
    startFolderJob(a, w, true);
}

fn folderWork(j: *FolderJob) void {
    const gpa = j.a.gpa;
    const io = j.a.io;
    j.branch = git.branch(gpa, io, j.path);
    if (git.originUrl(gpa, io, j.path)) |o| {
        defer gpa.free(o);
        j.repo = github.webUrl(gpa, o);
    }
    const ar = j.arena.allocator();
    j.skills = pickers.skills(ar, io, j.path, j.home);
    const files = git.tracked(gpa, io, j.path);
    defer git.freeList(gpa, files);
    if (ar.alloc([]const u8, files.len)) |kept| {
        for (files, kept) |f, *k| k.* = ar.dupe(u8, f) catch "";
        j.files = kept;
    } else |_| {}
    if (j.with_status) j.status = git.status(gpa, io, j.path);
}

fn folderDone(j: *FolderJob) void {
    const a = j.a;
    defer {
        a.gpa.free(j.path);
        a.gpa.destroy(j);
    }
    if (!alive(a, j.w)) {
        if (j.branch) |b| a.gpa.free(b);
        if (j.repo) |r| a.gpa.free(r);
        if (j.status) |st| git.freeChanges(a.gpa, st);
        j.arena.deinit();
        return;
    }
    const w = j.w;
    w.looking = false;
    defer if (w.again) {
        w.again = false;
        const st = w.again_status;
        w.again_status = false;
        startFolderJob(a, w, st);
    };
    w.setBranch(j.branch);
    w.setRepo(j.repo);
    lookUpPr(a, w);
    w.found.deinit();
    w.found = j.arena;
    w.skills = j.skills;
    w.files = j.files;
    if (j.status) |st| {
        w.setStatus(st);
        tallyTurns(a, w);
    }
    a.redraw();
}

/// Looks up the pull request of the branch checked out, off the main
/// thread: as the branch changes, or two minutes after the last look.
pub fn lookUpPr(a: *App, w: *Workspace) void {
    // Tests ask GitHub nothing: they set a pull request themselves.
    if (@import("builtin").is_test) return;
    const b = w.branch orelse return;
    if (w.pr_looking) return;
    const same = if (w.pr_for) |f| std.mem.eql(u8, f, b) else false;
    if (same and a.now() - w.pr_at < 120_000) return;
    const job = a.gpa.create(PrJob) catch return;
    job.* = .{ .a = a, .w = w, .path = a.gpa.dupe(u8, w.path) catch return a.gpa.destroy(job), .branch = a.gpa.dupe(u8, b) catch {
        a.gpa.free(job.path);
        return a.gpa.destroy(job);
    } };
    w.pr_looking = true;
    jobs.spawn(PrJob, job, prWork, prDone);
}

const PrJob = struct {
    a: *App,
    w: *Workspace,
    path: []u8,
    branch: []u8,
    pr: ?github.Pr = null,
};

fn prWork(j: *PrJob) void {
    j.pr = github.prFor(j.a.gpa, j.a.io, j.path, j.branch);
}

fn prDone(j: *PrJob) void {
    const a = j.a;
    defer {
        a.gpa.free(j.path);
        a.gpa.destroy(j);
    }
    if (!alive(a, j.w)) {
        if (j.pr) |p| p.deinit(a.gpa);
        a.gpa.free(j.branch);
        return;
    }
    j.w.pr_looking = false;
    j.w.pr_at = a.now();
    j.w.setPr(j.pr, j.branch);
    a.redraw();
}

/// Adds what finished turns changed to each session's running count.
fn tallyTurns(a: *App, w: *Workspace) void {
    var dirty = false;
    for (w.sessions.items) |s| {
        if (s.thread.running()) continue;
        const t = s.tally orelse continue;
        const id = s.id orelse {
            s.clearTally();
            continue;
        };
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        const from = @min(t.from, s.thread.turns.items.len);
        const d = tools.delta(arena.allocator(), s.thread.turns.items[from..], w.path, t.before, w.status);
        s.clearTally();
        if (d[0] + d[1] == 0) continue;
        if (a.store.sessionMut(id)) |rec| {
            rec.added += d[0];
            rec.removed += d[1];
            dirty = true;
        }
    }
    if (dirty) a.store.save();
}

// ---------------------------------------------------------------------------
// Folders.

/// Asks for a folder, adds it, and starts a session in it.
pub fn openFolder(a: *App) void {
    const paths = (myzig.dialog.open(a.gpa, .{ .title = "Open a folder", .button = "Open", .files = false, .directories = true }) catch null) orelse return;
    defer myzig.dialog.freePaths(a.gpa, paths);
    if (paths.len == 0) return;
    openPath(a, paths[0]);
}

pub fn openPath(a: *App, path: []const u8) void {
    const w = addWorkspace(a, path, true);
    newSessionIn(a, w);
}

pub fn removeFolder(a: *App, index: usize) void {
    if (index >= a.workspaces.items.len) return;
    const w = a.workspaces.orderedRemove(index);
    for (w.sessions.items) |s| {
        drafts.leave(a, s);
        if (a.active == s) a.active = null;
        if (a.beside == s) a.beside = null;
    }
    a.store.removeWorkspace(w.path);
    a.store.save();
    w.destroy();
    if (a.folder) |f| {
        if (f == index) a.folder = if (a.workspaces.items.len > 0) 0 else null else if (f > index) a.folder = f - 1;
    }
    a.dialog = null;
    a.redraw();
}

// ---------------------------------------------------------------------------
// Sessions.

pub fn newSession(a: *App) void {
    if (a.workspace()) |w| return newSessionIn(a, w);
    if (a.workspaces.items.len > 0) return newSessionIn(a, a.workspaces.items[0]);
    openFolder(a);
}

/// Shows the folder's empty session, or starts one on the default agent.
pub fn newSessionIn(a: *App, w: *Workspace) void {
    a.page = .session;
    a.folder = a.workspaceIndex(w);
    for (w.sessions.items) |s| if (s.isEmpty() and !s.superSide() and std.mem.eql(u8, s.agent, a.defaultAgent())) {
        show(a, s);
        if (s.conn == null and !s.opening and s.err == null) agent.connect(a, s, w, .new);
        return;
    };
    const s = Session.create(a.gpa, a.newKey(), a.defaultAgent());
    w.sessions.insert(a.gpa, 0, s) catch return s.destroy();
    show(a, s);
    agent.connect(a, s, w, .new);
    a.redraw();
}

/// A new lead session in `w`, on the default agent (its empty one, if
/// there is one): the Super Agent tab's new session.
pub fn newLeadIn(a: *App, w: *Workspace) void {
    a.page = .session;
    a.folder = a.workspaceIndex(w);
    for (w.sessions.items) |s| if (s.isEmpty() and s.lead and std.mem.eql(u8, s.agent, a.defaultAgent())) {
        show(a, s);
        if (s.conn == null and !s.opening and s.err == null) agent.connect(a, s, w, .new);
        return;
    };
    const s = Session.create(a.gpa, a.newKey(), a.defaultAgent());
    s.lead = true;
    w.sessions.insert(a.gpa, 0, s) catch return s.destroy();
    show(a, s);
    agent.connect(a, s, w, .new);
    a.redraw();
}

pub fn newLead(a: *App) void {
    if (a.workspace()) |w| return newLeadIn(a, w);
    if (a.workspaces.items.len > 0) return newLeadIn(a, a.workspaces.items[0]);
    openFolder(a);
}

/// Shows the sidebar's tab `side`: the session open stays when it is of
/// that tab, else the tab's newest one (or a new chat; the Agents page).
pub fn switchSide(a: *App, side: state.Side) void {
    if (a.side == side) return;
    a.side = side;
    defer a.redraw();
    if (a.page == .agents and side == .chat) a.page = .session;
    if (a.page != .session) return;
    if (a.active) |s| if (s.side() == side) return;
    const ws = a.workspace() orelse if (a.workspaces.items.len > 0) a.workspaces.items[0] else return;
    var newest: ?*Session = null;
    for (ws.sessions.items) |s| {
        if (s.side() != side or s.isEmpty()) continue;
        if (newest == null or s.updated > newest.?.updated) newest = s;
    }
    if (newest) |s| return select(a, s);
    if (side == .chat) newSessionIn(a, ws) else newLeadIn(a, ws);
}

/// A new session on agent `agent_id`, as bot `bot_id` when given, in its
/// folder (the bot's, else the open one). `lead`: it may hand work to the
/// other agents (as it may when its bot leads).
pub fn startWith(a: *App, agent_id: []const u8, bot_id: ?[]const u8, lead: bool) void {
    const bot = if (bot_id) |id| a.store.bot(id) else null;
    var w: ?*Workspace = null;
    if (bot) |b| if (b.folder.len > 0) {
        for (a.workspaces.items) |x| if (std.mem.eql(u8, x.path, b.folder)) {
            w = x;
        };
    };
    if (w == null) w = a.workspace() orelse if (a.workspaces.items.len > 0) a.workspaces.items[0] else null;
    const ws = w orelse return openFolder(a);
    a.page = .session;
    a.folder = a.workspaceIndex(ws);
    const s = Session.create(a.gpa, a.newKey(), agent_id);
    if (bot_id) |id| s.bot = a.gpa.dupe(u8, id) catch null;
    s.lead = lead or (if (bot) |b| b.lead else false);
    ws.sessions.insert(a.gpa, 0, s) catch return s.destroy();
    show(a, s);
    agent.connect(a, s, ws, .new);
    a.redraw();
}

/// A new session on `s`'s agent, in its folder, whose first prompt takes
/// `s`'s first `upto` turns with it (`handoff`): the conversation forked
/// there, to try another way; `s` stays as it is. `prompt`, when given,
/// waits in the composer to be changed and sent (a prompt edited anew).
pub fn fork(a: *App, s: *Session, upto: usize, prompt: ?[]const u8) void {
    const ws = a.workspaceOf(s) orelse return;
    const n_turns = @min(upto, s.thread.turns.items.len);
    const name = a.agentName(s.agent);
    const carried = handoff.buildTurns(a.gpa, s.thread.turns.items[0..n_turns], name) catch null;
    const n = Session.create(a.gpa, a.newKey(), s.agent);
    if (s.bot) |b| n.bot = a.gpa.dupe(u8, b) catch null;
    if (s.cwd) |d| n.cwd = a.gpa.dupe(u8, d) catch null;
    if (carried) |text| {
        const title = a.gpa.dupe(u8, a.label(s)) catch null;
        const from = a.gpa.dupe(u8, name) catch null;
        if (title != null and from != null) {
            n.handoff = .{ .text = text, .title = title.?, .agent = from.? };
        } else {
            a.gpa.free(text);
            if (title) |x| a.gpa.free(x);
            if (from) |x| a.gpa.free(x);
        }
    }
    ws.sessions.insert(a.gpa, 0, n) catch return n.destroy();
    a.page = .session;
    show(a, n);
    agent.connect(a, n, ws, .new);
    if (prompt) |p| @import("draft.zig").setText(a, p);
    a.toast(if (prompt != null) "Edit it in a new session; the turns before it go along" else "Forked into a new session");
    a.redraw();
}

fn show(a: *App, s: *Session) void {
    drafts.show(a, s);
    a.active = s;
    s.unseen = false;
    // Its tab shows in the sidebar.
    a.side = s.side();
    if (a.workspaceOf(s)) |w| a.folder = a.workspaceIndex(w);
    a.to_end = s.key;
}

pub fn select(a: *App, s: *Session) void {
    a.recent.insert(a.gpa, 0, s.key) catch {};
    var i: usize = 1;
    while (i < a.recent.items.len) {
        if (a.recent.items[i] == s.key) _ = a.recent.orderedRemove(i) else i += 1;
    }
    if (a.recent.items.len > state.kept) a.recent.shrinkRetainingCapacity(state.kept);
    agent.restIdle(a, .{ a.active, s });
    show(a, s);
    a.page = .session;
    a.picker = null;
    load(a, s);
    if (a.beside == s) a.beside = null;
    if (a.changes != null) @import("../views/changes.zig").refresh(a);
    a.redraw();
}

/// Opens a session listed from before: its agent starts and replays it.
pub fn load(a: *App, s: *Session) void {
    if (s.loaded and (s.conn != null or s.opening or s.err != null)) return;
    if (s.conn != null or s.opening) return;
    const w = a.workspaceOf(s) orelse return;
    s.loaded = true;
    agent.connect(a, s, w, if (s.id != null) .load else .new);
}

/// Archives a session: it leaves the list, and Home's Archived tab holds it.
pub fn removeSession(a: *App, s: *Session) void {
    const w = a.workspaceOf(s) orelse return;
    const i = w.indexOf(s) orelse return;
    if (s.id) |id| {
        if (a.store.sessionMut(id)) |rec| {
            rec.hidden = true;
            if (rec.title.len == 0) rec.title = a.store.dupe(a.label(s));
        }
        a.store.save();
    }
    drafts.leave(a, s);
    _ = w.sessions.orderedRemove(i);
    if (a.active == s) a.active = null;
    if (a.beside == s) a.beside = null;
    if (a.menus.row_for == s) a.menus.row_for = null;
    for (a.recent.items, 0..) |k, ri| if (k == s.key) {
        _ = a.recent.orderedRemove(ri);
        break;
    };
    s.destroy();
    a.dialog = null;
    a.redraw();
}

pub fn restoreSession(a: *App, w: *Workspace, id: []const u8) void {
    if (a.store.sessionMut(id)) |rec| rec.hidden = false;
    a.store.save();
    listSaved(a, w);
    a.home_tab = .recent;
    if (a.byId(id)) |s| select(a, s);
}

/// Deletes an archived session for good: from this app, and Claude Code's
/// files of it (`purge.zig`).
pub fn purgeArchived(a: *App, id: []const u8) void {
    const purge = @import("purge.zig");
    const rec = a.store.session(id) orelse return;
    const claude = purge.isClaude(a, rec.agent);
    @import("rewind.zig").forget(a, rec.cwd, id);
    var buf: [64]u8 = undefined;
    const n = @min(id.len, buf.len);
    @memcpy(buf[0..n], id[0..n]);
    deleteArchived(a, id);
    if (claude) purge.claudeFiles(a, buf[0..n]);
}

/// Forgets an archived session for good (the agent may keep its own copy).
pub fn deleteArchived(a: *App, id: []const u8) void {
    drafts.forget(a, id);
    a.store.forgetSession(id);
    a.store.save();
    a.redraw();
}

/// Deletes a listed session for good: its agent stops, and the app
/// forgets it (the agent may keep its own copy).
pub fn deleteSession(a: *App, s: *Session) void {
    const purge = @import("purge.zig");
    var buf: [256]u8 = undefined;
    const id: ?[]const u8 = if (s.id) |x| (if (x.len <= buf.len) blk: {
        @memcpy(buf[0..x.len], x);
        break :blk buf[0..x.len];
    } else null) else null;
    // Gone from the agent's store too: Claude Code's files are removed here;
    // another agent that deletes is asked on the session's own connection,
    // which outlives the session until it answers.
    const claude = purge.isClaude(a, s.agent);
    var ask: ?*@import("../acp/rpc.zig").Conn = null;
    if (!claude and id != null and s.caps.delete and s.conn != null and !s.opening) {
        ask = s.conn;
        s.conn = null;
    }
    // Its folder, not a worktree of its own that may be gone: they share refs.
    if (id) |x| if (a.workspaceOf(s)) |w| @import("rewind.zig").forget(a, w.path, x);
    removeSession(a, s);
    if (id) |x| {
        deleteArchived(a, x);
        if (claude) purge.claudeFiles(a, x) else if (ask) |c| purge.askThenStop(a, c, x);
    }
}

pub fn renameSession(a: *App, s: *Session, name: []const u8) void {
    if (s.id) |id| {
        const n = std.mem.trim(u8, name, " \t\r\n");
        if (a.store.sessionMut(id)) |rec| rec.name = a.store.dupe(n) else a.store.putSession(.{ .id = id, .agent = s.agent, .cwd = if (a.workspaceOf(s)) |w| w.path else "", .name = n });
        a.store.save();
    }
    a.dialog = null;
    a.redraw();
}

pub fn openBeside(a: *App, s: *Session) void {
    if (a.active == s or s.id == null) return;
    a.beside = s;
    load(a, s);
    a.redraw();
}

pub fn swapBeside(a: *App) void {
    const b = a.beside orelse return;
    a.beside = if (a.active) |cur| (if (cur.isEmpty()) null else cur) else null;
    select(a, b);
}

pub fn closeBeside(a: *App) void {
    a.beside = null;
    a.redraw();
}
