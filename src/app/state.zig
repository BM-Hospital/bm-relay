//! The data the app holds: sessions and the folders they work in, what a
//! session waits on, and the enums for which page, tab or dialog is open.
const std = @import("std");
const ui = @import("myzig").ui;
const json = @import("../acp/json.zig");
const proto = @import("../acp/proto.zig");
const rpc = @import("../acp/rpc.zig");
const transcript = @import("../model/transcript.zig");
const tools = @import("../model/tools.zig");
const github = @import("../host/github.zig");
const git = @import("../host/git.zig");
const pickers = @import("../host/pickers.zig");
const Store = @import("../host/store.zig").Store;

pub const Status = enum { waiting, running, stopped, idle };

/// How many recent sessions keep their agent running.
pub const warm = 6;
/// How many recent sessions keep their turns once their agent is put
/// down: opened again, they show at once and resume. Those seen before
/// let their turns go, which their agent replays when they are opened.
pub const kept = 16;
pub const max_images = 8;
/// Files (not images) a prompt carries: links the agent reads.
pub const max_files = 20;
pub const max_image_bytes = 3_932_160;

/// An image to send: pasted, dropped or attached.
/// What a prompt carries besides its words: an image (its bytes), or a
/// file (its path: the agent reads it, as ACP's `resource_link`).
pub const Attachment = struct {
    mime: []const u8,
    bytes: []u8,
    name: []u8,
    /// A file's full path; empty for an image.
    path: []u8 = &.{},
    /// A file's size in bytes.
    size: u64 = 0,

    pub fn isFile(at: Attachment) bool {
        return at.path.len > 0;
    }

    pub fn deinit(at: Attachment, gpa: std.mem.Allocator) void {
        gpa.free(at.bytes);
        gpa.free(at.name);
        gpa.free(at.path);
    }
};

/// A prompt edited in place, to send again.
pub const PromptEdit = struct {
    session: u64,
    turn: usize,
    text: ui.TextArea,
};

/// A prompt waiting for the turn before it.
pub const Queued = struct {
    text: []u8,
    images: []Attachment,
    /// Tasks' reports, from the app rather than the user.
    report: bool = false,

    pub fn deinit(q: Queued, gpa: std.mem.Allocator) void {
        gpa.free(q.text);
        for (q.images) |i| i.deinit(gpa);
        gpa.free(q.images);
    }
};

/// A prompt to send at a time (`schedule.zig`): picked by the user, or
/// "continue" once the agent's usage limit resets.
pub const Scheduled = struct {
    text: []u8,
    images: []Attachment,
    /// When it goes, in milliseconds UTC.
    at: i64,
    /// Asked for by the limit's banner: "continue" once it resets.
    after_limit: bool = false,
    /// Its time passed while the app was closed: it waits for the user.
    missed: bool = false,

    pub fn deinit(q: Scheduled, gpa: std.mem.Allocator) void {
        gpa.free(q.text);
        for (q.images) |i| i.deinit(gpa);
        gpa.free(q.images);
    }
};

/// The conversation of another session, on another agent, that goes to
/// this one's agent ahead of its first prompt (`handoff.zig`).
pub const Handoff = struct {
    text: []u8,
    /// Where it came from, as the composer names it.
    title: []u8,
    agent: []u8,

    pub fn deinit(h: Handoff, gpa: std.mem.Allocator) void {
        gpa.free(h.text);
        gpa.free(h.title);
        gpa.free(h.agent);
    }
};

/// A tool call waiting for the user's approval.
pub const Pending = struct {
    arena: std.heap.ArenaAllocator,
    request: json.Value,
    tool: transcript.Tool,
    options: []proto.PermissionOption,
    preview: ?[]git.DiffLine,

    pub fn optionOf(p: *const Pending, kind: []const u8) ?[]const u8 {
        for (p.options) |o| if (std.mem.eql(u8, o.kind, kind)) return o.id;
        return null;
    }
};

pub const Tally = struct {
    before: []git.Change,
    from: usize,
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    /// The app's own name for it, stable while it is open.
    key: u64,
    /// The agent's id for it, once it has one.
    id: ?[]u8 = null,
    agent: []u8,
    saved_title: ?[]u8 = null,
    /// The bot it was started as (`Store.bot`): its manner goes to the agent
    /// with the session.
    bot: ?[]u8 = null,
    /// It may hand work to the other agents here (`orchestra`), through the
    /// relay's tools; `token` is how the relay knows it.
    lead: bool = false,
    token: ?[]u8 = null,
    /// How many hands the work went through to reach it: 0 for the user's.
    depth: u8 = 0,
    /// The task it works on, and the session that handed it out (by id).
    task: ?u32 = null,
    parent_id: ?[]u8 = null,
    /// The folder its agent works in when not its workspace's: a task's
    /// git worktree.
    cwd: ?[]u8 = null,
    updated: i64 = 0,
    /// Its turns have been loaded (or it is new).
    loaded: bool = true,
    /// Its agent is starting or replaying it.
    opening: bool = false,
    /// While opening: since when (ms), and how far it got, for the wait
    /// shown: the agent starting, then reading the session (`session/load`).
    opening_since: i64 = 0,
    opening_step: enum { starting, reading } = .starting,
    /// Its turn finished while another session showed: marked "done" in
    /// the sidebar until it is opened.
    unseen: bool = false,
    /// Its agent was put down while its turns stayed here (`restIdle`):
    /// opened again, it resumes them rather than replaying them all.
    rested: bool = false,
    /// Since when nobody uses it (ms), while its agent runs; else 0 (`idle`).
    idle_since: i64 = 0,
    thread: transcript.Thread,
    /// The turns the agent replays as a session it already showed loads
    /// again: the old ones stay on screen until the new ones are all in.
    replay: ?transcript.Thread = null,
    /// When the user stopped the running turn (ms), while the agent has
    /// not said it stopped.
    stopping: ?i64 = null,
    /// The turn was stopped to send the queue's first prompt now: it goes
    /// as the turn ends, however it ends.
    send_after_stop: bool = false,
    options: proto.Options,
    caps_arena: std.heap.ArenaAllocator,
    caps: proto.Capabilities = .{},
    permission: ?*Pending = null,
    expanded: std.AutoHashMapUnmanaged(usize, void) = .empty,
    open_steps: std.AutoHashMapUnmanaged(u64, void) = .empty,
    err: ?[]u8 = null,
    conn: ?*rpc.Conn = null,
    tally: ?Tally = null,
    steering: std.ArrayList([]u8) = .empty,
    queue: std.ArrayList(Queued) = .empty,
    /// Turns it was woken for by its tasks' reports since the user last
    /// wrote in it (`orchestra.wakes_max`).
    woken: u32 = 0,
    /// Since when it waits on the user's approval (ms), kept until its
    /// task's clock has taken that off; 0 when it does not.
    asked_since: i64 = 0,
    /// Prompts to send later, soonest first.
    scheduled: std.ArrayList(Scheduled) = .empty,
    /// Its agent's last turn ended on its usage limit: when that resets
    /// (ms UTC; 0 when it did not say), until a turn goes again.
    limit: ?i64 = null,
    /// Another session's conversation, for its agent's first prompt.
    handoff: ?Handoff = null,
    /// The turn whose question the user skipped.
    skipped: ?usize = null,
    grants: std.ArrayList([]u8) = .empty,
    /// The calls the app allowed without asking (by a rule of `grants`, or
    /// as only reading): their steps carry a shield.
    allowed_ahead: std.StringHashMapUnmanaged(void) = .empty,
    /// What was typed in it, while another is shown (`drafts`).
    draft: @import("drafts.zig").Draft = .{},
    /// The files its turns found and left (`rewind`).
    files: @import("rewind.zig").State = .{},
    /// Its turns as a virtual list (`ui.measuredList`): only those in view
    /// are built, however long it is. Beside: as the dimmed one shown there.
    rows: ui.MeasuredListState = .{},
    rows_beside: ui.MeasuredListState = .{},

    /// Whether it belongs to the Super Agent tab: a lead, or a task one handed out.
    pub fn superSide(s: *const Session) bool {
        return s.lead or s.parent_id != null or s.task != null;
    }

    pub fn side(s: *const Session) Side {
        return if (s.superSide()) .super else .chat;
    }

    pub fn create(gpa: std.mem.Allocator, key: u64, agent: []const u8) *Session {
        const s = gpa.create(Session) catch @panic("out of memory");
        s.* = .{
            .gpa = gpa,
            .key = key,
            .agent = gpa.dupe(u8, agent) catch @panic("out of memory"),
            .thread = .init(gpa),
            .options = .empty(gpa),
            .caps_arena = .init(gpa),
        };
        return s;
    }

    /// The thread updates go to: the replay while one loads.
    pub fn target(s: *Session) *transcript.Thread {
        return if (s.replay) |*r| r else &s.thread;
    }

    /// The replay, done: it becomes the thread.
    pub fn takeReplay(s: *Session) void {
        const r = s.replay orelse return;
        s.replay = null;
        s.thread.deinit();
        s.thread = r;
        // Other turns: their heights are measured anew.
        s.rows.reset();
        s.rows_beside.reset();
    }

    pub fn dropReplay(s: *Session) void {
        if (s.replay) |*r| r.deinit();
        s.replay = null;
    }

    pub fn destroy(s: *Session) void {
        const gpa = s.gpa;
        if (s.conn) |c| c.stop();
        s.clearPermission();
        if (s.id) |x| gpa.free(x);
        gpa.free(s.agent);
        if (s.saved_title) |x| gpa.free(x);
        if (s.bot) |x| gpa.free(x);
        if (s.token) |x| gpa.free(x);
        if (s.parent_id) |x| gpa.free(x);
        if (s.cwd) |x| gpa.free(x);
        s.thread.deinit();
        s.dropReplay();
        s.options.deinit();
        s.caps_arena.deinit();
        s.expanded.deinit(gpa);
        s.open_steps.deinit(gpa);
        s.rows.deinit(gpa);
        s.rows_beside.deinit(gpa);
        if (s.err) |e| gpa.free(e);
        s.clearTally();
        for (s.steering.items) |x| gpa.free(x);
        s.steering.deinit(gpa);
        for (s.queue.items) |q| q.deinit(gpa);
        s.queue.deinit(gpa);
        for (s.scheduled.items) |q| q.deinit(gpa);
        s.scheduled.deinit(gpa);
        if (s.handoff) |h| h.deinit(gpa);
        s.clearGrants();
        s.grants.deinit(gpa);
        var ids = s.allowed_ahead.keyIterator();
        while (ids.next()) |k| gpa.free(k.*);
        s.allowed_ahead.deinit(gpa);
        s.files.deinit(gpa);
        s.draft.deinit(gpa);
        gpa.destroy(s);
    }

    pub fn setId(s: *Session, id: []const u8) void {
        if (s.id) |x| s.gpa.free(x);
        s.id = s.gpa.dupe(u8, id) catch null;
    }

    pub fn setAgent(s: *Session, agent: []const u8) void {
        const n = s.gpa.dupe(u8, agent) catch return;
        s.gpa.free(s.agent);
        s.agent = n;
    }

    pub fn setError(s: *Session, msg: ?[]const u8) void {
        if (s.err) |e| s.gpa.free(e);
        s.err = if (msg) |m| s.gpa.dupe(u8, m) catch null else null;
    }

    pub fn setOptions(s: *Session, o: proto.Options) void {
        s.options.deinit();
        s.options = o;
    }

    pub fn clearPermission(s: *Session) void {
        if (s.permission) |p| {
            p.arena.deinit();
            s.gpa.destroy(p);
        }
        s.permission = null;
    }

    pub fn clearTally(s: *Session) void {
        if (s.tally) |t| git.freeChanges(s.gpa, t.before);
        s.tally = null;
    }

    pub fn clearGrants(s: *Session) void {
        for (s.grants.items) |g| s.gpa.free(g);
        s.grants.clearRetainingCapacity();
    }

    pub fn option(s: *const Session, key: []const u8) ?*proto.ConfigOption {
        return s.options.find(key);
    }

    /// The name shown for it: the user's, the agent's, or its first prompt.
    pub fn label(s: *const Session, st: *const Store) []const u8 {
        if (s.id) |id| if (st.session(id)) |rec| if (rec.name.len > 0) return rec.name;
        if (s.thread.title) |t| return t;
        if (s.saved_title) |t| if (t.len > 0) return t;
        if (s.thread.turns.items.len > 0) {
            const p = s.thread.turns.items[0].prompt.items;
            if (p.len > 0) return tools.firstLine(p);
        }
        return "New session";
    }

    /// Nothing has been said in it yet.
    pub fn isEmpty(s: *const Session) bool {
        return s.thread.turns.items.len == 0 and s.saved_title == null;
    }

    pub fn status(s: *const Session) Status {
        if (s.permission != null) return .waiting;
        if (s.thread.running()) return .running;
        if (s.thread.last()) |t| if (t.stop != null) return .stopped;
        return .idle;
    }

    /// The question the last turn asks, while nothing else is going on.
    pub fn question(s: *const Session, a: std.mem.Allocator) ?struct { turn: usize, q: tools.Question } {
        const n = s.thread.turns.items.len;
        if (n == 0) return null;
        const t = s.thread.turns.items[n - 1];
        if (t.running() or s.skipped == n - 1 or s.permission != null or s.queue.items.len > 0) return null;
        const q = tools.asked(a, t) orelse return null;
        return .{ .turn = n - 1, .q = q };
    }

    /// Its agent is up and takes prompts. A new session has no id yet:
    /// the agent makes one at its first prompt (`agent.create`).
    pub fn live(s: *const Session) bool {
        return s.conn != null and !s.opening;
    }

    /// Its agent is stopped, by the user or as nobody looked, with nothing
    /// wrong: the next prompt starts it again.
    pub fn asleep(s: *const Session) bool {
        return s.conn == null and !s.opening and s.err == null;
    }

    /// A new session whose agent is still starting: a prompt sent now
    /// waits in the queue, and goes once it is up.
    pub fn starting(s: *const Session) bool {
        return s.conn != null and s.opening and s.id == null;
    }
};

pub const Workspace = struct {
    gpa: std.mem.Allocator,
    path: []u8,
    name: []const u8,
    branch: ?[]u8 = null,
    sessions: std.ArrayList(*Session) = .empty,
    show_all: bool = false,
    /// Its sessions are folded away in the sidebar.
    collapsed: bool = false,
    /// Skills and files, from the last look at the folder.
    found: std.heap.ArenaAllocator,
    skills: []pickers.Skill = &.{},
    files: []const []const u8 = &.{},
    status: []git.Change = &.{},
    /// The pull request of `pr_for`, the branch it was looked up for, and
    /// when (milliseconds): looked up again as the branch changes, or at
    /// most each two minutes.
    pr: ?github.Pr = null,
    pr_for: ?[]u8 = null,
    pr_at: i64 = 0,
    pr_looking: bool = false,
    /// The repository's page on GitHub, when origin is there.
    repo: ?[]u8 = null,
    /// A look at the folder (`sessions.refreshFolder`) is running, and
    /// another was asked for meanwhile (with git's status when `again_status`).
    looking: bool = false,
    again: bool = false,
    again_status: bool = false,

    pub fn create(gpa: std.mem.Allocator, path: []const u8) *Workspace {
        const w = gpa.create(Workspace) catch @panic("out of memory");
        const p = gpa.dupe(u8, path) catch @panic("out of memory");
        w.* = .{ .gpa = gpa, .path = p, .name = std.fs.path.basename(p), .found = .init(gpa) };
        if (w.name.len == 0) w.name = p;
        return w;
    }

    pub fn destroy(w: *Workspace) void {
        for (w.sessions.items) |s| s.destroy();
        w.sessions.deinit(w.gpa);
        if (w.branch) |b| w.gpa.free(b);
        git.freeChanges(w.gpa, w.status);
        w.setPr(null, null);
        w.setRepo(null);
        w.found.deinit();
        w.gpa.free(w.path);
        w.gpa.destroy(w);
    }

    pub fn setStatus(w: *Workspace, list: []git.Change) void {
        git.freeChanges(w.gpa, w.status);
        w.status = list;
    }

    pub fn setPr(w: *Workspace, pr: ?github.Pr, branch: ?[]u8) void {
        if (w.pr) |p| p.deinit(w.gpa);
        if (w.pr_for) |b| w.gpa.free(b);
        w.pr = pr;
        w.pr_for = branch;
    }

    /// The pull request of the branch checked out now, if it has one.
    pub fn currentPr(w: *const Workspace) ?github.Pr {
        const b = w.branch orelse return null;
        const f = w.pr_for orelse return null;
        if (!std.mem.eql(u8, b, f)) return null;
        return w.pr;
    }

    pub fn setRepo(w: *Workspace, r: ?[]u8) void {
        if (w.repo) |x| w.gpa.free(x);
        w.repo = r;
    }

    pub fn setBranch(w: *Workspace, b: ?[]u8) void {
        if (w.branch) |x| w.gpa.free(x);
        w.branch = b;
    }

    pub fn sessionStatus(w: *const Workspace) Status {
        var running = false;
        for (w.sessions.items) |s| switch (s.status()) {
            .waiting => return .waiting,
            .running => running = true,
            else => {},
        };
        return if (running) .running else .idle;
    }

    pub fn indexOf(w: *const Workspace, s: *const Session) ?usize {
        for (w.sessions.items, 0..) |x, i| if (x == s) return i;
        return null;
    }
};

/// The sidebar's tabs: the chats as they were, and lead sessions with
/// the tasks they hand out.
pub const Side = enum { chat, super };

pub const Page = enum { session, settings, agents };
pub const HomeTab = enum { recent, running, history, archived };

/// Which popover of the composer is open.
pub const Pop = enum { none, attach, mode, model, thinking, usage, agent };

pub const Picker = struct {
    kind: u8,
    query: []const u8 = "",
    selected: usize = 0,
};

pub const Dialog = union(enum) {
    remove: *Session,
    rename: *Session,
    discard: git.Change,
    full_access: []const u8,
    remove_folder: usize,
    /// Deleting a session for good: from the list, or from Archived (by
    /// its saved id).
    delete: *Session,
    delete_saved: []const u8,
    /// Deleting a session from its agent's own history (History's ✕):
    /// which one, `history.State.doomed` says.
    delete_history,
    /// Freeing Storage: what, `storage.State.plan_*` says.
    purge_storage,
    /// Deleting a branch with commits merged nowhere: which, `App.branch_doomed` says.
    delete_branch,
    /// Deleting the editor's chosen file or folder from disk.
    delete_file,
    /// Putting files back as a turn found them: which, `App.restoring` says.
    restore_files,
    /// Closing an editor tab with unsaved edits: which.
    discard_edits: usize,
};

test "a session loading again shows its turns until the replay is in" {
    const gpa = std.testing.allocator;
    const s = Session.create(gpa, 1, "claude");
    defer s.destroy();
    _ = s.thread.begin("old", 0);
    s.replay = .init(gpa);
    s.target().apply(.{ .user_text = "replayed" }, 1);
    s.target().apply(.{ .text = "answer" }, 1);
    try std.testing.expectEqualStrings("old", s.thread.turns.items[0].prompt.items);
    s.takeReplay();
    try std.testing.expect(s.replay == null);
    try std.testing.expectEqualStrings("replayed", s.thread.turns.items[0].prompt.items);
    // One dropped (the agent failed) leaves the turns as they were.
    s.replay = .init(gpa);
    s.target().apply(.{ .user_text = "lost" }, 2);
    s.dropReplay();
    try std.testing.expectEqualStrings("replayed", s.thread.turns.items[0].prompt.items);
}

test "a session says where it stands" {
    const gpa = std.testing.allocator;
    const s = Session.create(gpa, 1, "claude");
    defer s.destroy();
    try std.testing.expectEqual(Status.idle, s.status());
    _ = s.thread.begin("go", 0);
    try std.testing.expectEqual(Status.running, s.status());
    s.thread.finish(.{ .err = "the agent exited" }, 1);
    try std.testing.expectEqual(Status.stopped, s.status());
    _ = s.thread.begin("again", 2);
    s.thread.finish(.{ .stop = "end_turn" }, 3);
    try std.testing.expectEqual(Status.idle, s.status());
    _ = ui;
}
