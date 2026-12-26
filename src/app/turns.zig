//! Sending a prompt, steering a running turn, the queue, stopping,
//! answering questions, and the snapshots behind "Restore this turn's
//! files".
const std = @import("std");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const rpc = @import("../acp/rpc.zig");
const json = @import("../acp/json.zig");
const git = @import("../host/git.zig");
const jobs = @import("../host/jobs.zig");
const sessions = @import("sessions.zig");
const agent = @import("agent.zig");

const App = app_mod.App;
const Session = state.Session;
const draft = @import("draft.zig");
const handoff = @import("handoff.zig");
const limits = @import("limits.zig");

/// Sends the composer's text and attachments: a new turn, or while one
/// runs, steering (fx) or the queue. False when nothing could take it.
pub fn submit(a: *App, text_in: []const u8) bool {
    const s = a.active orelse return false;
    const starting = s.starting();
    const asleep = s.asleep();
    if (!s.live() and !starting and !asleep) return false;
    const text = std.mem.trim(u8, text_in, " \r\n\t");
    // Sent by the reader: they go to the end, to see it.
    a.to_end = s.key;
    const running = s.thread.running();
    if (asleep) {
        // Its agent starts again; the prompt goes once the session is open.
        if (text.len == 0 and a.attachments.items.len == 0) return false;
        deliver(a, s, text, a.attachments.toOwnedSlice(a.gpa) catch return false);
        return true;
    }
    if (text.len == 0 and a.attachments.items.len == 0) return !running and !starting and sendNext(a, s);
    const images = a.attachments.toOwnedSlice(a.gpa) catch return false;
    // No session yet: the prompt waits for the one it asks the agent for
    // (asked for as the agent is up, if it is still starting).
    if (s.id == null) {
        s.queue.append(a.gpa, .{ .text = a.gpa.dupe(u8, text) catch return false, .images = images }) catch return false;
        @import("agent.zig").create(a, s);
        a.redraw();
        return true;
    }
    if (!running) return startTurn(a, s, text, images);
    if (images.len == 0 and text.len > 0 and text[0] != '/' and std.mem.eql(u8, s.agent, "fx")) {
        steer(a, s, text);
    } else {
        s.queue.append(a.gpa, .{ .text = a.gpa.dupe(u8, text) catch return false, .images = images }) catch return false;
    }
    a.redraw();
    return true;
}

/// Sends queued prompt `i` of `s` now, not after the turn: into the turn
/// that runs where the agent takes that (Claude Code's `_session/steering`,
/// fx's steer), else stopping the turn and sending it as it ends. With
/// no turn running, it simply goes.
pub fn sendNow(a: *App, s: *Session, i: usize) void {
    if (i >= s.queue.items.len) return;
    // First in the queue: what goes next, however it goes.
    const q = s.queue.orderedRemove(i);
    s.queue.insert(a.gpa, 0, q) catch return q.deinit(a.gpa);
    if (!s.thread.running()) {
        _ = sendNext(a, s);
        return a.redraw();
    }
    const plain = q.images.len == 0 and q.text.len > 0 and q.text[0] != '/';
    if (plain and (s.caps.steers or std.mem.eql(u8, s.agent, "fx"))) {
        const first = s.queue.orderedRemove(0);
        defer first.deinit(a.gpa);
        if (s.caps.steers) steerNow(a, s, first.text) else steer(a, s, first.text);
        return a.redraw();
    }
    s.send_after_stop = true;
    stopIn(a, s);
}

/// Whether `s` takes a prompt into the turn that runs, rather than
/// stopping it first.
pub fn steers(s: *const Session) bool {
    return s.caps.steers or std.mem.eql(u8, s.agent, "fx");
}

/// `_session/steering`, asked to leave an idle session to us: the prompt
/// joins the running turn, shown as the agent takes it.
fn steerNow(a: *App, s: *Session, text: []const u8) void {
    const conn = s.conn orelse return;
    const id = s.id orelse return;
    s.steering.append(a.gpa, a.gpa.dupe(u8, text) catch return) catch return;
    const op = Op.make(a, s);
    op.text = a.gpa.dupe(u8, text) catch &.{};
    conn.request("_session/steering", .{
        .sessionId = id,
        .prompt = &[_]struct { type: []const u8 = "text", text: []const u8 }{.{ .text = text }},
        ._meta = .{ .steering = .{ .idleBehavior = "promptRequired" } },
    }, .{ .ctx = op, .func = steeredNow });
}

fn steeredNow(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const op: *Op = @ptrCast(@alignCast(ctx.?));
    defer op.free();
    const a = op.a;
    const s = a.byKey(op.key) orelse return;
    if (s.conn != conn) return;
    for (s.steering.items, 0..) |x, i| if (std.mem.eql(u8, x, op.text)) {
        a.gpa.free(s.steering.orderedRemove(i));
        break;
    };
    defer a.redraw();
    const outcome = switch (reply) {
        .gone => return,
        .err => |e| {
            // Not lost: back at the queue's head, to go after the turn.
            s.queue.insert(a.gpa, 0, .{ .text = a.gpa.dupe(u8, op.text) catch return, .images = &.{} }) catch {};
            a.failToast(a.print("Could not send it now: {s}", .{firstLine(e)}));
            return;
        },
        .ok => |v| json.strOr(v, "outcome", "injected"),
    };
    // The turn had just ended: a turn of its own.
    if (std.mem.eql(u8, outcome, "promptRequired")) {
        if (s.thread.running()) {
            s.queue.insert(a.gpa, 0, .{ .text = a.gpa.dupe(u8, op.text) catch return, .images = &.{} }) catch {};
        } else _ = startTurn(a, s, op.text, &.{});
        return;
    }
    // Taken into the turn: the agent echoes none of it, so it shows here,
    // a turn of its own after the work so far.
    s.thread.apply(.{ .user_text = op.text }, a.now());
    a.to_end = s.key;
}

/// Sends `text` (with `images`, taken) in `s` as the user would, whatever
/// its agent is doing: now when it is idle, after the turn when one runs,
/// once it is up when it starts or was put down. Scheduled prompts go so.
pub fn deliver(a: *App, s: *Session, text: []const u8, images: []state.Attachment) void {
    deliverAs(a, s, text, images, false);
}

/// Sends lead `s` its tasks' reports (`orchestra.wake`), as `deliver` does.
pub fn deliverReport(a: *App, s: *Session, text: []const u8) void {
    deliverAs(a, s, text, &.{}, true);
}

fn deliverAs(a: *App, s: *Session, text: []const u8, images: []state.Attachment, report: bool) void {
    if (s.live() and s.id != null and !s.thread.running()) {
        _ = startTurnAs(a, s, text, images, report);
        return;
    }
    const own = a.gpa.dupe(u8, text) catch {
        for (images) |x| x.deinit(a.gpa);
        a.gpa.free(images);
        return;
    };
    s.queue.append(a.gpa, .{ .text = own, .images = images, .report = report }) catch {
        a.gpa.free(own);
        for (images) |x| x.deinit(a.gpa);
        a.gpa.free(images);
        return;
    };
    if (s.live() and s.id == null) {
        agent.create(a, s);
    } else if (s.conn == null) {
        // Put down, or its agent gone: started again, the queue goes once
        // the session is open.
        const ws = a.workspaceOf(s) orelse return;
        s.loaded = true;
        agent.connect(a, s, ws, if (s.id != null) .load else .new);
    }
    a.redraw();
}

pub fn sendNext(a: *App, s: *Session) bool {
    if (s.queue.items.len == 0) return false;
    const q = s.queue.orderedRemove(0);
    defer a.gpa.free(q.text);
    return startTurnAs(a, s, q.text, q.images, q.report);
}

const Op = struct {
    a: *App,
    key: u64,
    text: []u8 = &.{},

    fn make(a: *App, s: *Session) *Op {
        const op = a.gpa.create(Op) catch @panic("out of memory");
        op.* = .{ .a = a, .key = s.key };
        return op;
    }

    fn free(op: *Op) void {
        op.a.gpa.free(op.text);
        op.a.gpa.destroy(op);
    }
};

/// fx takes a prompt into a running turn: `_meta.fx.steer`.
fn steer(a: *App, s: *Session, text: []const u8) void {
    const conn = s.conn orelse return;
    const id = s.id orelse return;
    s.steering.append(a.gpa, a.gpa.dupe(u8, text) catch return) catch return;
    const op = Op.make(a, s);
    op.text = a.gpa.dupe(u8, text) catch &.{};
    conn.request("session/prompt", .{
        .sessionId = id,
        .prompt = &[_]struct { type: []const u8 = "text", text: []const u8 }{.{ .text = text }},
        ._meta = .{ .fx = .{ .steer = true } },
    }, .{ .ctx = op, .func = steered });
}

fn steered(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const op: *Op = @ptrCast(@alignCast(ctx.?));
    defer op.free();
    const a = op.a;
    const s = a.byKey(op.key) orelse return;
    if (s.conn != conn) return;
    const absorbed = switch (reply) {
        .gone => return,
        .err => false,
        .ok => |v| !std.mem.eql(u8, json.strOr(json.at(v, &.{ "_meta", "fx" }), "steering", ""), "dropped"),
    };
    var waiting: ?usize = null;
    for (s.steering.items, 0..) |x, i| if (std.mem.eql(u8, x, op.text)) {
        waiting = i;
        break;
    };
    if (waiting) |i| a.gpa.free(s.steering.orderedRemove(i));
    if (!absorbed and waiting != null) {
        s.queue.insert(a.gpa, 0, .{ .text = a.gpa.dupe(u8, op.text) catch return, .images = &.{} }) catch {};
        if (reply == .err and !s.thread.running()) _ = sendNext(a, s);
    }
    a.redraw();
}

/// A prompt beginning `/name` that names a skill on disk becomes an
/// instruction to read and follow it. Agents with commands of their own
/// (Claude Code's `/review`) take theirs as typed.
fn expandSkill(a: *App, s: *Session, text: []const u8) []const u8 {
    if (text.len < 2 or text[0] != '/') return text;
    const rest = text[1..];
    const sp = std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len;
    const name = rest[0..sp];
    for (s.thread.commands) |c| if (std.mem.eql(u8, c.name, name)) return text;
    const ws = a.workspaceOf(s) orelse return text;
    for (ws.skills) |sk| if (!sk.command and std.mem.eql(u8, sk.name, name)) {
        const args = std.mem.trim(u8, rest[sp..], " \t\n");
        return std.fmt.allocPrint(a.gpa, "Use the `{s}` skill: read {s} first and follow it.\n\n{s}", .{ name, sk.path, args }) catch text;
    };
    return text;
}

/// Sends the prompt of turn `index` again, as a new turn: with `text` in
/// place of its words when given (edited), and its images. The agent keeps
/// what came before; ACP (v1) has no way to take a turn back.
pub fn resend(a: *App, s: *Session, index: usize, text: ?[]const u8) bool {
    if (index >= s.thread.turns.items.len or s.thread.running() or !s.live()) return false;
    const turn = s.thread.turns.items[index];
    var images: std.ArrayList(state.Attachment) = .empty;
    for (turn.images.items) |img| {
        const bytes = a.gpa.dupe(u8, img.bytes) catch continue;
        const name = a.gpa.dupe(u8, "image") catch {
            a.gpa.free(bytes);
            continue;
        };
        images.append(a.gpa, .{ .mime = img.mime, .bytes = bytes, .name = name }) catch {};
    }
    // Its files: linked again, as they are now (a replayed one's URI too).
    for (turn.files.items) |f| {
        const name = a.gpa.dupe(u8, f.name) catch continue;
        const path = a.gpa.dupe(u8, f.path) catch {
            a.gpa.free(name);
            continue;
        };
        images.append(a.gpa, .{ .mime = "", .bytes = &.{}, .name = name, .path = path }) catch {};
    }
    const words = a.gpa.dupe(u8, text orelse turn.prompt.items) catch return false;
    defer a.gpa.free(words);
    const owned = images.toOwnedSlice(a.gpa) catch return false;
    a.to_end = s.key;
    return startTurn(a, s, std.mem.trim(u8, words, " \r\n\t"), owned);
}

/// Starts editing the prompt of turn `index` in place.
pub fn startEdit(a: *App, s: *Session, index: usize) void {
    if (index >= s.thread.turns.items.len) return;
    endEdit(a);
    a.prompt_edit = .{ .session = s.key, .turn = index, .text = .init(a.gpa, "") };
    // As an edit: the caret at its end, where more is typed.
    a.prompt_edit.?.text.setText(s.thread.turns.items[index].prompt.items);
    a.redraw();
}

pub fn endEdit(a: *App) void {
    if (a.prompt_edit) |*e| e.text.deinit();
    a.prompt_edit = null;
    a.redraw();
}

/// Sends the edited prompt; the edit ends when it went.
pub fn sendEdit(a: *App, s: *Session) void {
    const e = &(a.prompt_edit orelse return);
    const text = e.text.text(a.gpa);
    defer a.gpa.free(text);
    if (std.mem.trim(u8, text, " \r\n\t").len == 0) return;
    if (resend(a, s, e.turn, text)) endEdit(a);
}

fn startTurn(a: *App, s: *Session, text: []const u8, images: []state.Attachment) bool {
    return startTurnAs(a, s, text, images, false);
}

/// `report`: the text is tasks' reports the app wakes a lead with, not the
/// user's words.
fn startTurnAs(a: *App, s: *Session, text: []const u8, images: []state.Attachment, report: bool) bool {
    defer {
        for (images) |i| i.deinit(a.gpa);
        a.gpa.free(images);
    }
    const conn = s.conn orelse return false;
    const id = s.id orelse return false;
    if (s.thread.running()) return false;
    const ws = a.workspaceOf(s) orelse return false;
    const prompt = expandSkill(a, s, text);
    defer if (prompt.ptr != text.ptr) a.gpa.free(prompt);

    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var blocks = std.json.Array.init(ar);
    // Another agent's conversation, switched from: ahead of the first
    // prompt, as the instructions are; the thread shows what was typed.
    if (s.handoff) |h| if (s.thread.turns.items.len == 0) {
        var o: std.json.ObjectMap = .empty;
        o.put(ar, "type", .{ .string = "text" }) catch {};
        o.put(ar, "text", .{ .string = ar.dupe(u8, h.text) catch h.text }) catch {};
        blocks.append(.{ .object = o }) catch {};
    };
    // An agent that takes no instructions with its session is told them
    // ahead of its first prompt; the thread shows only what was typed.
    if (s.thread.turns.items.len == 0 and !agent.takesInstructions(a, s)) {
        const told = agent.instructionsFor(a, ar, s);
        if (told.len > 0) {
            var o: std.json.ObjectMap = .empty;
            o.put(ar, "type", .{ .string = "text" }) catch {};
            o.put(ar, "text", .{ .string = std.fmt.allocPrint(ar, "<instructions>\n{s}\n</instructions>\n\n", .{told}) catch told }) catch {};
            blocks.append(.{ .object = o }) catch {};
        }
    }
    // The user's: the reports a lead was not woken for go along. Not ahead of a command, which must come first.
    if (!report) {
        s.woken = 0;
        if (prompt.len > 0 and prompt[0] != '/') if (@import("orchestra.zig").takeReports(a, ar, s)) |r| {
            var o: std.json.ObjectMap = .empty;
            o.put(ar, "type", .{ .string = "text" }) catch {};
            o.put(ar, "text", .{ .string = std.fmt.allocPrint(ar, handoff.reports_open ++ "\n{s}\n" ++ handoff.reports_close ++ "\n\n", .{r}) catch r }) catch {};
            blocks.append(.{ .object = o }) catch {};
        };
    }
    if (prompt.len > 0) {
        var o: std.json.ObjectMap = .empty;
        o.put(ar, "type", .{ .string = "text" }) catch {};
        o.put(ar, "text", .{ .string = prompt }) catch {};
        blocks.append(.{ .object = o }) catch {};
    }
    for (images) |img| {
        var o: std.json.ObjectMap = .empty;
        if (img.isFile()) {
            // A link the agent reads (ACP's `resource_link`, which every
            // agent takes), not the file's bytes.
            const uri = if (std.mem.startsWith(u8, img.path, "file:")) img.path else draft.fileUri(ar, img.path);
            o.put(ar, "type", .{ .string = "resource_link" }) catch {};
            o.put(ar, "uri", .{ .string = uri }) catch {};
            o.put(ar, "name", .{ .string = img.name }) catch {};
            if (img.size > 0) o.put(ar, "size", .{ .integer = @intCast(img.size) }) catch {};
            blocks.append(.{ .object = o }) catch {};
            continue;
        }
        const enc = std.base64.standard.Encoder;
        const data = ar.alloc(u8, enc.calcSize(img.bytes.len)) catch continue;
        _ = enc.encode(data, img.bytes);
        o.put(ar, "type", .{ .string = "image" }) catch {};
        o.put(ar, "mimeType", .{ .string = img.mime }) catch {};
        o.put(ar, "data", .{ .string = data }) catch {};
        blocks.append(.{ .object = o }) catch {};
    }

    const turn = s.thread.begin(text, a.now());
    if (s.handoff) |h| {
        h.deinit(a.gpa);
        s.handoff = null;
    }
    s.limit = null;
    for (images) |img| {
        if (img.isFile()) s.thread.keepFile(turn, img.name, img.path) else s.thread.keepImage(turn, img.mime, img.bytes);
    }
    snapshot(a, s, false);
    if (s.tally == null) s.tally = .{ .before = git.cloneChanges(a.gpa, ws.status), .from = s.thread.turns.items.len - 1 };
    if (s.option("model")) |m| a.store.putSession(.{ .id = id, .agent = s.agent, .cwd = ws.path, .model = m.current, .updated = a.now() }) else a.store.putSession(.{ .id = id, .agent = s.agent, .cwd = ws.path, .updated = a.now() });
    // What it was started as, kept for when it opens again.
    if (s.thread.turns.items.len == 1) a.store.putSession(.{ .id = id, .agent = "", .cwd = "", .bot = s.bot orelse "", .lead = s.lead, .parent = s.parent_id orelse "", .worktree = s.cwd orelse "" });
    if (s.thread.turns.items.len == 1) a.store.putSession(.{ .id = id, .agent = "", .cwd = "", .title = firstLine(text) });
    a.store.save();
    a.settings.clearSkipped(a.gpa);
    s.setError(null);
    sessions.touched(a, s);

    conn.request("session/prompt", .{ .sessionId = id, .prompt = json.Value{ .array = blocks } }, .{ .ctx = Op.make(a, s), .func = prompted });
    a.redraw();
    return true;
}

/// The last turn's closing words when they are an agent saying it ran out
/// of usage ("You've hit your limit · resets 3pm"): short, naming the
/// limit and when it lifts. Empty otherwise.
fn lastWords(s: *Session) []const u8 {
    const turn = s.thread.last() orelse return "";
    const items = turn.items.items;
    if (items.len == 0 or items[items.len - 1] != .text) return "";
    const words = std.mem.trim(u8, items[items.len - 1].text.items, " \r\n\t");
    if (words.len > 400 or !limits.isLimit(words)) return "";
    const lifts = limits.indexOfIgnoreCase(words, "reset") != null or
        limits.indexOfIgnoreCase(words, "try again") != null or
        std.mem.indexOfScalar(u8, words, '|') != null;
    return if (lifts) words else "";
}

fn firstLine(t: []const u8) []const u8 {
    const line = t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
    return line[0..@min(line.len, 120)];
}

fn prompted(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const op: *Op = @ptrCast(@alignCast(ctx.?));
    defer op.free();
    const a = op.a;
    const s = a.byKey(op.key) orelse return;
    if (s.conn != conn and reply != .gone) return;
    s.stopping = null;
    // Stopped here already: the agent's late answer changes nothing.
    if (!s.thread.running()) return;
    var finished = false;
    switch (reply) {
        .gone => if (s.thread.running()) s.thread.finish(.{ .stop = "cancelled" }, a.now()),
        .err => |e| s.thread.finish(.{ .err = e }, a.now()),
        .ok => |v| {
            const reason = json.strOr(v, "stopReason", "end_turn");
            finished = std.mem.eql(u8, reason, "end_turn");
            s.thread.finish(.{ .stop = reason }, a.now());
        },
    }
    // Out of usage: the composer offers to go on once it resets.
    const said = switch (reply) {
        .err => |e| if (limits.isLimit(e)) e else "",
        .ok => lastWords(s),
        .gone => "",
    };
    if (said.len > 0) {
        const now = a.now();
        s.limit = limits.resetAt(said, now, @import("../host/clock.zig").offsetMinutes(now)) orelse 0;
    }
    a.notify(a.label(s), if (s.limit != null) "Usage limit reached" else if (reply == .err) "Stopped with an error" else "Done");
    if (finished and !(a.page == .session and a.active == s)) s.unseen = true;
    s.clearPermission();
    defer @import("orchestra.zig").turnEnded(a, s, switch (reply) {
        .err => |e| .{ .failed = e },
        .gone => .{ .failed = "Its agent stopped." },
        .ok => |v| if (std.mem.eql(u8, json.strOr(v, "stopReason", "end_turn"), "cancelled")) .stopped else .done,
    });
    if (a.workspaceOf(s)) |ws| sessions.refreshStatus(a, ws);
    // Its answer is its last update: to the top of its folder, then and
    // when the app opens again.
    sessions.touched(a, s);
    if (s.id) |id| if (a.workspaceOf(s)) |ws| a.store.putSession(.{ .id = id, .agent = s.agent, .cwd = ws.path, .updated = s.updated });
    a.store.save();
    snapshot(a, s, true);
    if (finished or s.send_after_stop) {
        s.send_after_stop = false;
        _ = sendNext(a, s);
    }
    if (a.changes != null) @import("../views/changes.zig").refresh(a);
    a.redraw();
}

/// Stops the running turn.
pub fn stop(a: *App) void {
    const s = a.active orelse return;
    stopIn(a, s);
}

/// Asks the agent to stop the turn, and shows it stopping. Asked again,
/// or the agent still at it after `stop_wait` ms, the turn ends here and
/// the agent is put down (`forceStop`).
pub fn stopIn(a: *App, s: *Session) void {
    if (!s.thread.running()) return;
    if (s.stopping != null) return forceStop(a, s);
    const conn = s.conn orelse return forceStop(a, s);
    const id = s.id orelse return;
    s.stopping = a.now();
    if (s.permission != null) @import("agent.zig").answerPermission(a, s, null);
    conn.notify("session/cancel", .{ .sessionId = id });
    s.thread.stopCalls();
    a.redraw();
}

/// How long an agent may take to stop before the app stops it.
pub const stop_wait: i64 = 8000;

/// Ends the turn without the agent: it did not stop when asked. One that
/// can load sessions starts again and loads this one; the turns stay on
/// screen while it does.
pub fn forceStop(a: *App, s: *Session) void {
    s.stopping = null;
    s.send_after_stop = false;
    s.clearPermission();
    s.thread.stopCalls();
    s.thread.finish(.{ .stop = "cancelled" }, a.now());
    @import("orchestra.zig").turnEnded(a, s, .stopped);
    if (s.conn != null and s.caps.load and s.id != null) {
        if (s.conn) |c| c.stop();
        s.conn = null;
        @import("agent.zig").reload(a, s);
    }
    a.redraw();
}

/// Stops, for good, the turns whose agent did not stop in time.
pub fn tick(a: *App) void {
    const now = a.now();
    for (a.workspaces.items) |w| for (w.sessions.items) |s| if (s.stopping) |at| {
        if (!s.thread.running()) {
            s.stopping = null;
        } else if (now - at > stop_wait) forceStop(a, s);
    };
}

pub fn answerQuestion(a: *App, answer: []const u8) void {
    _ = submit(a, answer);
}

pub fn skipQuestion(a: *App) void {
    const s = a.active orelse return;
    if (s.thread.turns.items.len > 0) s.skipped = s.thread.turns.items.len - 1;
    a.redraw();
}

pub fn toggleTurn(a: *App, index: usize) void {
    const s = a.active orelse return;
    if (s.expanded.remove(index)) return;
    s.expanded.put(a.gpa, index, {}) catch {};
}

pub fn toggleStep(a: *App, s: *Session, turn: usize, step: usize) void {
    const k: u64 = (@as(u64, turn) << 32) | step;
    if (s.open_steps.remove(k)) return;
    s.open_steps.put(a.gpa, k, {}) catch {};
}

pub fn stepOpen(s: *const Session, turn: usize, step: usize) bool {
    return s.open_steps.contains((@as(u64, turn) << 32) | step);
}

/// Takes the queued prompt `i` back into the composer to be changed: its
/// words before what the draft holds, its images with the draft's.
pub fn editQueued(a: *App, s: *Session, i: usize) void {
    if (i >= s.queue.items.len) return;
    const q = s.queue.orderedRemove(i);
    defer a.gpa.free(q.text);
    defer a.gpa.free(q.images);
    for (q.images) |im| a.attachments.append(a.gpa, im) catch im.deinit(a.gpa);
    const had = a.composer.text(a.gpa);
    defer a.gpa.free(had);
    const kept = std.mem.trim(u8, had, " \r\n\t");
    const both = if (kept.len == 0) a.gpa.dupe(u8, q.text) catch return else std.fmt.allocPrint(a.gpa, "{s}\n\n{s}", .{ q.text, kept }) catch return;
    defer a.gpa.free(both);
    draft.setText(a, both);
}

pub fn removeQueued(a: *App, s: *Session, i: usize) void {
    if (i >= s.queue.items.len) return;
    s.queue.orderedRemove(i).deinit(a.gpa);
}

// ---------------------------------------------------------------------------
// Snapshots, off the main thread.

const SnapJob = struct {
    a: *App,
    key: u64,
    path: []u8,
    ended: bool,
    tree: ?[]u8 = null,
};

fn snapshot(a: *App, s: *Session, ended: bool) void {
    const ws = a.workspaceOf(s) orelse return;
    const job = a.gpa.create(SnapJob) catch return;
    job.* = .{ .a = a, .key = s.key, .path = a.gpa.dupe(u8, ws.path) catch return a.gpa.destroy(job), .ended = ended };
    jobs.spawn(SnapJob, job, snapWork, snapDone);
}

fn snapWork(j: *SnapJob) void {
    j.tree = git.snapshot(j.a.gpa, j.a.io, j.path);
}

fn snapDone(j: *SnapJob) void {
    const a = j.a;
    defer {
        a.gpa.free(j.path);
        a.gpa.destroy(j);
    }
    const s = a.byKey(j.key) orelse {
        if (j.tree) |t| a.gpa.free(t);
        return;
    };
    const tree = j.tree orelse return s.clearSnap();
    if (!j.ended) {
        s.clearSnap();
        s.snap = .{ .before = tree };
    } else if (s.snap) |*sn| {
        if (sn.after) |x| a.gpa.free(x);
        // A turn that changed nothing has nothing to restore.
        if (std.mem.eql(u8, sn.before, tree)) {
            a.gpa.free(tree);
            s.clearSnap();
        } else sn.after = tree;
    } else a.gpa.free(tree);
    a.redraw();
}

const RestoreJob = struct {
    a: *App,
    key: u64,
    path: []u8,
    before: []u8,
    after: []u8,
    err: ?[]const u8 = null,
};

/// Puts the files the last turn changed back as they were.
pub fn restoreTurn(a: *App) void {
    const s = a.active orelse return;
    const sn = s.snap orelse return;
    const after = sn.after orelse return;
    const ws = a.workspaceOf(s) orelse return;
    const job = a.gpa.create(RestoreJob) catch return;
    job.* = .{
        .a = a,
        .key = s.key,
        .path = a.gpa.dupe(u8, ws.path) catch return,
        .before = a.gpa.dupe(u8, sn.before) catch return,
        .after = a.gpa.dupe(u8, after) catch return,
    };
    jobs.spawn(RestoreJob, job, restoreWork, restoreDone);
}

fn restoreWork(j: *RestoreJob) void {
    j.err = git.restore(j.a.gpa, j.a.io, j.path, j.before, j.after);
}

fn restoreDone(j: *RestoreJob) void {
    const a = j.a;
    defer {
        if (j.err) |e| a.gpa.free(e);
        a.gpa.free(j.path);
        a.gpa.free(j.before);
        a.gpa.free(j.after);
        a.gpa.destroy(j);
    }
    if (a.byKey(j.key)) |s| {
        if (j.err) |e| s.setError(e) else {
            s.clearSnap();
            a.toast("Restored this turn's files");
        }
        if (a.workspaceOf(s)) |ws| sessions.refreshStatus(a, ws);
    }
    if (a.changes != null) @import("../views/changes.zig").refresh(a);
    a.redraw();
}
