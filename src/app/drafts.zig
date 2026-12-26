//! Each session's own draft: the one composer holds that of the session
//! shown, and the others keep theirs (`Session.draft`). Drafts and prompts
//! scheduled are also kept in a file beside the store's, so they are there
//! when the app opens again: a file of their own, as one changes with every
//! key typed. Pasted images are not in it.
const std = @import("std");
const jobs = @import("../host/jobs.zig");
const state = @import("state.zig");
const schedule = @import("schedule.zig");
const Store = @import("../host/store.zig").Store;
const App = @import("app.zig").App;

const Session = state.Session;

/// What a session not shown keeps of its composer.
pub const Draft = struct {
    text: []u8 = &.{},
    attachments: std.ArrayList(state.Attachment) = .empty,

    pub fn deinit(d: *Draft, gpa: std.mem.Allocator) void {
        gpa.free(d.text);
        for (d.attachments.items) |x| x.deinit(gpa);
        d.attachments.deinit(gpa);
        d.* = .{};
    }

    fn empty(d: *const Draft) bool {
        return d.text.len == 0 and d.attachments.items.len == 0;
    }
};

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    /// From the file: those of sessions not listed (yet), and of new
    /// sessions, which are known by their folder.
    waiting: std.ArrayList(Entry) = .empty,
    /// What was last seen, and written; since when it differs (ms; 0: not).
    seen: u64 = 0,
    written: u64 = 0,
    since: i64 = 0,
    writing: bool = false,
};

/// How long typing gathers before it is written.
const delay_ms = 1000;

// ---------------------------------------------------------------------------
// The composer.

/// The composer goes from the session shown to `to`, about to be.
pub fn show(a: *App, to: *Session) void {
    if (a.active == to) return;
    if (a.active) |from| park(a, from);
    a.recall = null;
    a.picker = null;
    if (to.draft.empty() and to.id == null) if (a.workspaceOf(to)) |w| take(a, to, "", w.path);
    fill(a, to);
}

/// What the composer holds becomes `s`'s draft, and the composer empty.
fn park(a: *App, s: *Session) void {
    s.draft.deinit(a.gpa);
    s.draft = .{ .text = a.composer.text(a.gpa), .attachments = a.attachments };
    a.attachments = .empty;
    a.composer.reset("");
}

/// `s`'s draft goes into the composer. Files dropped with no session
/// shown stay in it.
fn fill(a: *App, s: *Session) void {
    if (s.draft.empty()) return;
    if (s.draft.text.len > 0) {
        a.composer.reset(s.draft.text);
        a.composer.collapse(a.composer.len());
    }
    a.attachments.appendSlice(a.gpa, s.draft.attachments.items) catch return;
    s.draft.attachments.clearRetainingCapacity();
    s.draft.deinit(a.gpa);
}

/// The conversation went on in the session shown, on another agent: the
/// draft typed in `from` goes with it.
pub fn follow(a: *App, from: *Session) void {
    if (a.active == from or a.composer.len() > 0 or a.attachments.items.len > 0) return;
    fill(a, from);
}

/// `s` is about to go: the composer lets go of its draft. Kept for when it
/// is listed again (archived, or its folder removed).
pub fn leave(a: *App, s: *Session) void {
    if (a.active == s) park(a, s);
    const id = s.id orelse return;
    if (s.draft.empty()) return;
    const st = &a.drafts;
    if (st.arena == null) st.arena = .init(a.gpa);
    const ar = st.arena.?.allocator();
    var e = entry(ar, s, s.draft.text, s.draft.attachments.items) catch return;
    e.text = ar.dupe(u8, e.text) catch return;
    e.id = ar.dupe(u8, id) catch return;
    for (@constCast(e.files)) |*f| f.* = ar.dupe(u8, f.*) catch return;
    // Prompts to send later go with the session, as before.
    e.scheduled = &.{};
    st.waiting.append(a.gpa, e) catch {};
}

/// Session `id` is deleted for good.
pub fn forget(a: *App, id: []const u8) void {
    var i: usize = 0;
    while (i < a.drafts.waiting.items.len) {
        if (std.mem.eql(u8, a.drafts.waiting.items[i].id, id)) _ = a.drafts.waiting.orderedRemove(i) else i += 1;
    }
}

// ---------------------------------------------------------------------------
// The file.

const Later = struct {
    text: []const u8 = "",
    at: i64 = 0,
    after_limit: bool = false,
    files: []const []const u8 = &.{},
    /// How many images it had, which are not kept.
    images: usize = 0,
};

const Entry = struct {
    /// The session's; empty for a new one, known by its folder.
    id: []const u8 = "",
    folder: []const u8 = "",
    lead: bool = false,
    text: []const u8 = "",
    files: []const []const u8 = &.{},
    scheduled: []const Later = &.{},
};

const File = struct { drafts: []const Entry = &.{} };

fn paths(ar: std.mem.Allocator, list: []const state.Attachment) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |x| if (x.isFile()) try out.append(ar, x.path);
    return out.items;
}

/// `s` as the file has it; its strings are not copied.
fn entry(ar: std.mem.Allocator, s: *const Session, text: []const u8, attached: []const state.Attachment) !Entry {
    const later = try ar.alloc(Later, s.scheduled.items.len);
    for (later, s.scheduled.items) |*l, q| {
        const files = try paths(ar, q.images);
        l.* = .{ .text = q.text, .at = q.at, .after_limit = q.after_limit, .files = files, .images = q.images.len - files.len };
    }
    return .{ .id = s.id orelse "", .lead = s.lead, .text = text, .files = try paths(ar, attached), .scheduled = later };
}

/// The file's path: "state.json" has "state-drafts.json" beside it.
fn pathOf(a: *App, buf: []u8) ?[]const u8 {
    const p = a.store.path orelse return null;
    const ext = std.fs.path.extension(p);
    return std.fmt.bufPrint(buf, "{s}-drafts.json", .{p[0 .. p.len - ext.len]}) catch null;
}

/// Reads the file, as the app starts, before the sessions are listed.
pub fn load(a: *App) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = pathOf(a, &buf) orelse return;
    const bytes = std.Io.Dir.cwd().readFileAlloc(a.io, path, a.gpa, .limited(32 << 20)) catch return;
    defer a.gpa.free(bytes);
    const st = &a.drafts;
    if (st.arena == null) st.arena = .init(a.gpa);
    const f = std.json.parseFromSliceLeaky(File, st.arena.?.allocator(), bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
    for (f.drafts) |e| {
        // Its session is gone from the store.
        if (e.id.len > 0 and a.store.session(e.id) == null) continue;
        st.waiting.append(a.gpa, e) catch return;
    }
}

/// `s`, just listed, gets what the file kept for it.
pub fn adopt(a: *App, s: *Session) void {
    if (s.id) |id| take(a, s, id, "");
}

fn take(a: *App, s: *Session, id: []const u8, folder: []const u8) void {
    const list = &a.drafts.waiting;
    const e = for (list.items, 0..) |x, i| {
        if (!std.mem.eql(u8, x.id, id)) continue;
        if (id.len == 0 and (x.lead != s.lead or !std.mem.eql(u8, x.folder, folder))) continue;
        break list.orderedRemove(i);
    } else return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a.gpa);
    text.appendSlice(a.gpa, e.text) catch return;
    attach(a, &s.draft.attachments, e.files);
    const now = a.now();
    for (e.scheduled) |q| {
        // Not as the user left it, or of a session never begun: back to
        // the draft, for the user to send.
        if (q.images > 0 or id.len == 0) {
            if (text.items.len > 0) text.appendSlice(a.gpa, "\n\n") catch return;
            text.appendSlice(a.gpa, q.text) catch return;
            attach(a, &s.draft.attachments, q.files);
            continue;
        }
        var files: std.ArrayList(state.Attachment) = .empty;
        attach(a, &files, q.files);
        const own = files.toOwnedSlice(a.gpa) catch return;
        schedule.put(a, s, q.text, own, q.at, q.after_limit, q.at <= now);
    }
    a.gpa.free(s.draft.text);
    s.draft.text = text.toOwnedSlice(a.gpa) catch &.{};
}

fn attach(a: *App, to: *std.ArrayList(state.Attachment), files: []const []const u8) void {
    for (files) |p| {
        // Deleted since.
        const st = std.Io.Dir.cwd().statFile(a.io, p, .{}) catch continue;
        const name = a.gpa.dupe(u8, std.fs.path.basename(p)) catch return;
        const path = a.gpa.dupe(u8, p) catch return a.gpa.free(name);
        to.append(a.gpa, .{ .mime = "", .bytes = &.{}, .name = name, .path = path, .size = st.size }) catch {
            a.gpa.free(name);
            return a.gpa.free(path);
        };
    }
}

/// What tells one moment's drafts from another's, read each frame: the
/// draft typed by its version, not its words.
fn mark(a: *const App) u64 {
    var h: std.hash.Wyhash = .init(0);
    const add = struct {
        fn n(x: *std.hash.Wyhash, v: u64) void {
            x.update(std.mem.asBytes(&v));
        }
    }.n;
    add(&h, a.composer.doc.version);
    add(&h, if (a.active) |s| s.key else 0);
    for (a.attachments.items) |x| h.update(x.path);
    add(&h, a.drafts.waiting.items.len);
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (s.draft.empty() and s.scheduled.items.len == 0) continue;
        add(&h, s.key);
        add(&h, @intFromPtr(s.draft.text.ptr));
        add(&h, s.draft.text.len);
        for (s.scheduled.items) |q| {
            add(&h, @bitCast(q.at));
            add(&h, @intFromPtr(q.text.ptr));
        }
    };
    return h.final();
}

/// Everything there is to keep, as the file has it.
fn written(a: *App) ?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var out: std.ArrayList(Entry) = .empty;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        const shown = a.active == s;
        const text = if (shown) blk: {
            const x = a.composer.text(a.gpa);
            defer a.gpa.free(x);
            break :blk ar.dupe(u8, x) catch return null;
        } else s.draft.text;
        var e = entry(ar, s, text, if (shown) a.attachments.items else s.draft.attachments.items) catch return null;
        if (std.mem.trim(u8, e.text, " \r\n\t").len == 0 and e.files.len == 0 and e.scheduled.len == 0) continue;
        e.folder = w.path;
        out.append(ar, e) catch return null;
    };
    out.appendSlice(ar, a.drafts.waiting.items) catch return null;
    return std.json.Stringify.valueAlloc(a.gpa, File{ .drafts = out.items }, .{ .whitespace = .indent_1 }) catch null;
}

const Write = struct { a: *App, path: []u8, text: []u8 };

/// Each frame: writes the file once changes have gathered, off the
/// window's thread. The seconds until then, for a frame; null for none.
pub fn tick(a: *App) ?f32 {
    const st = &a.drafts;
    if (a.store.path == null) return null;
    const m = mark(a);
    const now = a.now();
    if (m != st.seen) {
        st.seen = m;
        if (st.since == 0) st.since = now;
    }
    if (st.since == 0) return null;
    // A clock set back waits no longer than it would have.
    const left = delay_ms - std.math.clamp(now - st.since, 0, delay_ms);
    if (left > 0) return @as(f32, @floatFromInt(left)) / 1000;
    if (st.writing) return 0.1;
    st.since = 0;
    const text = fresh(a) orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const j = a.gpa.create(Write) catch {
        a.gpa.free(text);
        return null;
    };
    j.* = .{ .a = a, .text = text, .path = a.gpa.dupe(u8, pathOf(a, &buf) orelse "") catch &.{} };
    st.writing = true;
    jobs.spawn(Write, j, struct {
        fn work(x: *Write) void {
            if (x.path.len > 0) Store.writeFile(x.a.io, x.path, x.text);
        }
    }.work, struct {
        fn done(x: *Write) void {
            x.a.drafts.writing = false;
            x.a.gpa.free(x.path);
            x.a.gpa.free(x.text);
            x.a.gpa.destroy(x);
        }
    }.done);
    return null;
}

/// The file's text when it differs from what is there.
fn fresh(a: *App) ?[]u8 {
    const text = written(a) orelse return null;
    const h = std.hash.Wyhash.hash(0, text);
    if (h == a.drafts.written) {
        a.gpa.free(text);
        return null;
    }
    a.drafts.written = h;
    return text;
}

/// Writes what is left to write, as the app quits.
pub fn deinit(a: *App) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (pathOf(a, &buf)) |path| if (fresh(a)) |text| {
        defer a.gpa.free(text);
        Store.writeFile(a.io, path, text);
    };
    a.drafts.waiting.deinit(a.gpa);
    if (a.drafts.arena) |ar| ar.deinit();
    a.drafts = .{};
}
