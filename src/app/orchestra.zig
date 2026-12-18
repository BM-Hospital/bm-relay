//! A lead agent handing work to the other agents on this computer: the
//! tools of the app's own MCP server (`host/relay.zig`), answered on the
//! main thread, and the tasks they start. Each task is a session of its
//! own in the lead's folder, as any other: its agent asks for approvals
//! there, and it stays to be read once done. At most `max_running` run at
//! once, the rest wait; a task may hand work on in turn, `max_depth` deep.
const std = @import("std");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const agent = @import("agent.zig");
const turns = @import("turns.zig");
const tools = @import("../model/tools.zig");
const relay = @import("../host/relay.zig");
const check = @import("../host/agent_check.zig");
const json = @import("../acp/json.zig");

const App = app_mod.App;
const Session = state.Session;
const Value = std.json.Value;

pub const max_running = 3;
/// A lead's tasks are 1 deep; theirs 2, and those hand nothing on.
pub const max_depth = 2;
/// How long a `wait` holds before it says how the tasks are doing (s): under
/// the minute an agent like Codex gives a tool by default.
pub const wait_default = 45;

pub const Task = struct {
    id: u32,
    /// The lead's session, and the task's own once it started.
    parent: u64,
    child: u64 = 0,
    agent: []u8,
    bot: ?[]u8 = null,
    title: []u8,
    prompt: []u8,
    depth: u8,
    status: Status = .queued,
    /// What it answered as it ended, or why it failed.
    report: []u8 = &.{},
    started: i64 = 0,
    ended: i64 = 0,

    pub const Status = enum { queued, running, done, failed, stopped };

    pub fn finished(t: *const Task) bool {
        return t.status != .queued and t.status != .running;
    }

    fn deinit(t: *Task, gpa: std.mem.Allocator) void {
        gpa.free(t.agent);
        if (t.bot) |b| gpa.free(b);
        gpa.free(t.title);
        gpa.free(t.prompt);
        gpa.free(t.report);
        gpa.destroy(t);
    }
};

pub fn deinit(a: *App) void {
    if (a.relay) |r| r.stop();
    a.relay = null;
    for (a.tasks.items) |t| t.deinit(a.gpa);
    a.tasks.deinit(a.gpa);
}

/// Whether `s` is given the relay's tools: a lead, not too deep.
pub fn leads(s: *const Session) bool {
    return s.lead and s.depth < max_depth;
}

/// The relay's entry for `s` in `session/new`'s `mcpServers`, starting
/// the server as the first lead needs it; null when it could not start.
pub fn server(a: *App, ar: std.mem.Allocator, s: *Session, http: bool) ?Value {
    if (!leads(s)) return null;
    if (a.relay == null) {
        a.relay = relay.Server.start(a.gpa, a.io, .{ .ctx = a, .func = handle }) catch |e| {
            std.log.warn("relay: {s}", .{@errorName(e)});
            return null;
        };
    }
    const port = a.relay.?.port;
    if (s.token == null) {
        var raw: [16]u8 = undefined;
        a.io.random(&raw);
        s.token = std.fmt.allocPrint(a.gpa, "{x}", .{&raw}) catch return null;
    }
    const token = s.token.?;
    var o: std.json.ObjectMap = .empty;
    o.put(ar, "name", .{ .string = "relay" }) catch return null;
    if (http) {
        o.put(ar, "type", .{ .string = "http" }) catch return null;
        o.put(ar, "url", .{ .string = std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/mcp", .{port}) catch return null }) catch return null;
        o.put(ar, "headers", pair(ar, "Authorization", std.fmt.allocPrint(ar, "Bearer {s}", .{token}) catch return null)) catch return null;
    } else {
        // Agents that only start servers: this app, as a bridge on stdio.
        const exe = std.process.executablePathAlloc(a.io, ar) catch return null;
        o.put(ar, "command", .{ .string = exe }) catch return null;
        var args = std.json.Array.init(ar);
        args.append(.{ .string = "--mcp-bridge" }) catch return null;
        args.append(.{ .string = std.fmt.allocPrint(ar, "{d}", .{port}) catch return null }) catch return null;
        o.put(ar, "args", .{ .array = args }) catch return null;
        o.put(ar, "env", pair(ar, "BM_RELAY_TOKEN", token)) catch return null;
    }
    return .{ .object = o };
}

fn pair(ar: std.mem.Allocator, name: []const u8, value: []const u8) Value {
    var list = std.json.Array.init(ar);
    var o: std.json.ObjectMap = .empty;
    o.put(ar, "name", .{ .string = name }) catch {};
    o.put(ar, "value", .{ .string = value }) catch {};
    list.append(.{ .object = o }) catch {};
    return .{ .array = list };
}

fn byToken(a: *App, token: []const u8) ?*Session {
    if (token.len == 0) return null;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (s.token) |x| if (same(x, token)) return s;
    };
    return null;
}

/// Equal, in a time that does not tell how much of them matched.
fn same(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    var d: u8 = 0;
    for (x, y) |p, q| d |= p ^ q;
    return d == 0;
}

pub fn find(a: *App, id: u32) ?*Task {
    for (a.tasks.items) |t| if (t.id == id) return t;
    return null;
}

/// The task session `s` works on.
pub fn taskOf(a: *App, s: *const Session) ?*Task {
    const id = s.task orelse return null;
    return find(a, id);
}

/// The tasks `s` handed out, the newest first, into `ar`'s memory.
pub fn tasksOf(a: *App, ar: std.mem.Allocator, s: *const Session) []*Task {
    var out: std.ArrayList(*Task) = .empty;
    var i = a.tasks.items.len;
    while (i > 0) : (i -= 1) if (a.tasks.items[i - 1].parent == s.key) out.append(ar, a.tasks.items[i - 1]) catch {};
    return out.items;
}

// ---------------------------------------------------------------------------
// MCP, on the main thread.

const protocol = "2025-06-18";

pub fn handle(ctx: *anyopaque, call: *relay.Call) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    const s = byToken(a, call.token) orelse return call.answer(401, &.{});
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const msg = std.json.parseFromSliceLeaky(Value, ar, call.body, .{}) catch
        return call.answer(200, encode(a, rpcError(ar, .null, -32700, "Not JSON")));
    const method = json.str(msg, "method") orelse "";
    const id = json.get(msg, "id") orelse return call.answer(202, &.{});
    const params = json.get(msg, "params");
    if (std.mem.eql(u8, method, "initialize")) {
        const asked = json.str(params, "protocolVersion") orelse protocol;
        return call.answer(200, encode(a, result(ar, id, .{
            .protocolVersion = asked,
            .capabilities = .{ .tools = .{ .listChanged = false } },
            .serverInfo = .{ .name = "bm-relay", .version = agent.version },
            .instructions = instructions,
        })));
    }
    if (std.mem.eql(u8, method, "ping")) return call.answer(200, encode(a, result(ar, id, .{})));
    if (std.mem.eql(u8, method, "tools/list")) return call.answer(200, encode(a, result(ar, id, .{ .tools = tool_list })));
    if (!std.mem.eql(u8, method, "tools/call")) return call.answer(200, encode(a, rpcError(ar, id, -32601, "No such method")));
    const name = json.str(params, "name") orelse "";
    const args = json.get(params, "arguments");
    const said: Said = if (std.mem.eql(u8, name, "list_agents"))
        listAgents(a, ar)
    else if (std.mem.eql(u8, name, "delegate"))
        delegate(a, ar, s, args)
    else if (std.mem.eql(u8, name, "wait"))
        wait(a, ar, s, args, call.asked)
    else if (std.mem.eql(u8, name, "stop_task"))
        stopTask(a, ar, s, args)
    else if (std.mem.eql(u8, name, "message"))
        message(a, ar, s, args)
    else
        .{ .err = "No such tool" };
    switch (said) {
        .later => call.later(),
        .text => |x| call.answer(200, encode(a, result(ar, id, .{ .content = &[_]Text{.{ .text = x }}, .isError = false }))),
        .err => |x| call.answer(200, encode(a, result(ar, id, .{ .content = &[_]Text{.{ .text = x }}, .isError = true }))),
    }
}

const Said = union(enum) { text: []const u8, err: []const u8, later };
const Text = struct { type: []const u8 = "text", text: []const u8 };

fn encode(a: *App, v: anytype) []u8 {
    return std.json.Stringify.valueAlloc(a.gpa, v, .{ .emit_null_optional_fields = false }) catch &.{};
}

fn result(ar: std.mem.Allocator, id: Value, r: anytype) struct { jsonrpc: []const u8 = "2.0", id: Value, result: @TypeOf(r) } {
    _ = ar;
    return .{ .id = id, .result = r };
}

fn rpcError(ar: std.mem.Allocator, id: Value, code: i32, text: []const u8) struct { jsonrpc: []const u8 = "2.0", id: Value, @"error": struct { code: i32, message: []const u8 } } {
    _ = ar;
    return .{ .id = id, .@"error" = .{ .code = code, .message = text } };
}

const instructions =
    \\Hand work to the other coding agents on this computer (Claude Code, Codex, Gemini, opencode, fx and the user's bots).
    \\list_agents says which there are. delegate starts a task on one and answers at once with its id; several run side by side.
    \\wait gives their reports as they finish. Each task is a session the user can open; it works in the same folder, so give
    \\tasks that change files separate parts of the code.
;

const Prop = struct { type: []const u8, description: []const u8, items: ?struct { type: []const u8 = "string" } = null };

const tool_list = [_]struct {
    name: []const u8,
    description: []const u8,
    inputSchema: struct {
        type: []const u8 = "object",
        properties: Props,
        required: []const []const u8,
    },
}{
    .{
        .name = "list_agents",
        .description = "The coding agents and bots on this computer that tasks can go to: their ids, names, and whether each is ready (installed and signed in).",
        .inputSchema = .{ .properties = .{}, .required = &.{} },
    },
    .{
        .name = "delegate",
        .description = "Hands a task to another agent here, as a session of its own in this folder. Answers at once with the task's id; call wait for its report. Write the task whole: the agent sees nothing of this conversation.",
        .inputSchema = .{ .properties = .{
            .agent = .{ .type = "string", .description = "An agent or bot id from list_agents, e.g. codex" },
            .task = .{ .type = "string", .description = "What to do, with all it needs to know" },
            .title = .{ .type = "string", .description = "A few words naming the task, shown to the user" },
        }, .required = &.{ "agent", "task" } },
    },
    .{
        .name = "wait",
        .description = "Waits for tasks to finish and gives their reports. Returns when all of them are done, or after timeout_seconds (45 by default) with how each is doing: call it again then.",
        .inputSchema = .{ .properties = .{
            .task_ids = .{ .type = "array", .description = "Ids from delegate", .items = .{} },
            .timeout_seconds = .{ .type = "number", .description = "At most how long to wait, in seconds (1 to 600)" },
        }, .required = &.{"task_ids"} },
    },
    .{
        .name = "message",
        .description = "Sends a finished task a follow-up (a correction, the next step): it goes on in the same session. Call wait for its new report.",
        .inputSchema = .{ .properties = .{
            .task_id = .{ .type = "string", .description = "An id from delegate" },
            .text = .{ .type = "string", .description = "The follow-up" },
        }, .required = &.{ "task_id", "text" } },
    },
    .{
        .name = "stop_task",
        .description = "Stops a task that is waiting or working.",
        .inputSchema = .{ .properties = .{
            .task_id = .{ .type = "string", .description = "An id from delegate" },
        }, .required = &.{"task_id"} },
    },
};

const Props = struct {
    agent: ?Prop = null,
    task: ?Prop = null,
    title: ?Prop = null,
    task_ids: ?Prop = null,
    timeout_seconds: ?Prop = null,
    task_id: ?Prop = null,
    text: ?Prop = null,
};

fn listAgents(a: *App, ar: std.mem.Allocator) Said {
    var b: std.ArrayList(u8) = .empty;
    b.appendSlice(ar, "Agents (id: name, state):\n") catch {};
    for (a.store.data.agents) |ag| {
        if (ag.off) continue;
        const r = check.check(ar, a.io, a.env, ag.id, ag.command);
        const word = switch (r) {
            .ready => "ready",
            .found => "installed",
            .sign_in => "installed, not signed in",
            .missing => "not installed",
        };
        b.print(ar, "- {s}: {s}, {s}\n", .{ ag.id, ag.name, word }) catch {};
    }
    if (a.store.data.bots.len > 0) {
        b.appendSlice(ar, "\nBots (id: name, on agent; manner):\n") catch {};
        for (a.store.data.bots) |bot| {
            const manner = std.mem.trim(u8, bot.persona, " \r\n\t");
            const first = manner[0 .. std.mem.indexOfScalar(u8, manner, '\n') orelse manner.len];
            b.print(ar, "- {s}: {s}, on {s}; {s}\n", .{ bot.id, bot.name, bot.agent, first[0..@min(first.len, 160)] }) catch {};
        }
    }
    return .{ .text = b.items };
}

fn delegate(a: *App, ar: std.mem.Allocator, s: *Session, args: ?Value) Said {
    const who = json.str(args, "agent") orelse return .{ .err = "Name an agent: an id from list_agents." };
    const task = std.mem.trim(u8, json.str(args, "task") orelse "", " \r\n\t");
    if (task.len == 0) return .{ .err = "Say what the task is." };
    if (s.depth + 1 > max_depth) return .{ .err = "Tasks can't hand work on this deep." };
    // A bot is an agent with a manner.
    const bot = a.store.bot(who);
    const agent_id = if (bot) |x| x.agent else who;
    const prof = a.store.agent(agent_id) orelse return .{ .err = std.fmt.allocPrint(ar, "There is no agent \"{s}\" here. list_agents says which there are.", .{who}) catch "No such agent." };
    if (prof.off) return .{ .err = "That agent is turned off in Settings." };
    if (check.check(ar, a.io, a.env, prof.id, prof.command) == .missing) return .{ .err = std.fmt.allocPrint(ar, "{s} is not installed on this computer.", .{prof.name}) catch "Not installed." };
    const t = a.gpa.create(Task) catch return .{ .err = "Out of memory" };
    const title_in = std.mem.trim(u8, json.str(args, "title") orelse "", " \r\n\t");
    const title = if (title_in.len > 0) title_in else firstWords(task);
    t.* = .{
        .id = a.next_task,
        .parent = s.key,
        .agent = a.gpa.dupe(u8, prof.id) catch return .{ .err = "Out of memory" },
        .bot = if (bot) |x| a.gpa.dupe(u8, x.id) catch null else null,
        .title = a.gpa.dupe(u8, title) catch &.{},
        .prompt = a.gpa.dupe(u8, task) catch &.{},
        .depth = s.depth + 1,
    };
    a.next_task += 1;
    a.tasks.append(a.gpa, t) catch {
        t.deinit(a.gpa);
        return .{ .err = "Out of memory" };
    };
    pump(a);
    a.redraw();
    const name = if (bot) |x| x.name else prof.name;
    return .{ .text = std.fmt.allocPrint(ar, "Task t{d} {s} {s}. Call wait with [\"t{d}\"] for its report.", .{ t.id, if (t.status == .running) "started on" else "is queued for", name, t.id }) catch "Started." };
}

fn firstWords(text: []const u8) []const u8 {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (line.len <= 60) return line;
    var cut: usize = 60;
    while (cut > 0 and line[cut] != ' ') cut -= 1;
    return line[0..if (cut > 20) cut else 60];
}

fn parseId(text: []const u8) ?u32 {
    const bare = std.mem.trim(u8, text, " t#T");
    return std.fmt.parseInt(u32, bare, 10) catch null;
}

/// Task `text` of `s`'s, by its id.
fn own(a: *App, s: *const Session, text: []const u8) ?*Task {
    const t = find(a, parseId(text) orelse return null) orelse return null;
    return if (t.parent == s.key) t else null;
}

fn wait(a: *App, ar: std.mem.Allocator, s: *Session, args: ?Value, asked: u32) Said {
    const ids = json.array(args, "task_ids");
    if (ids.len == 0) return .{ .err = "Give task_ids: the ids delegate answered with." };
    var limit: i64 = wait_default;
    if (json.get(args, "timeout_seconds")) |v| switch (v) {
        .integer => |n| limit = n,
        .float => |f| limit = @intFromFloat(f),
        else => {},
    };
    limit = std.math.clamp(limit, 1, 600);
    var all_done = true;
    for (ids) |v| {
        const t = own(a, s, if (v == .string) v.string else "") orelse continue;
        if (!t.finished()) all_done = false;
    }
    if (!all_done and asked < limit) return .later;
    return .{ .text = statusText(a, ar, s, ids) };
}

/// How each of `ids` does: a finished one's report whole, the others in a line.
fn statusText(a: *App, ar: std.mem.Allocator, s: *Session, ids: []const Value) []const u8 {
    var b: std.ArrayList(u8) = .empty;
    var pending: usize = 0;
    for (ids) |v| {
        const text = if (v == .string) v.string else "";
        const t = own(a, s, text) orelse {
            b.print(ar, "## {s}\nNo such task.\n\n", .{text}) catch {};
            continue;
        };
        b.print(ar, "## t{d}: {s} ({s})\n", .{ t.id, t.title, a.agentName(t.agent) }) catch {};
        switch (t.status) {
            .queued => {
                pending += 1;
                b.appendSlice(ar, "Waiting for a free slot.\n\n") catch {};
            },
            .running => {
                pending += 1;
                b.print(ar, "Working: {s}.\n\n", .{activity(a, ar, t)}) catch {};
            },
            .done => b.print(ar, "Done.\n{s}\n\n", .{if (t.report.len > 0) t.report else "(It said nothing as it ended.)"}) catch {},
            .failed => b.print(ar, "Failed: {s}\n\n", .{t.report}) catch {},
            .stopped => b.appendSlice(ar, "Stopped by the user.\n\n") catch {},
        }
    }
    if (pending > 0) b.print(ar, "{d} still going: call wait again for {s}.\n", .{ pending, if (pending == 1) "it" else "them" }) catch {};
    return b.items;
}

fn stopTask(a: *App, ar: std.mem.Allocator, s: *Session, args: ?Value) Said {
    _ = ar;
    const t = own(a, s, json.str(args, "task_id") orelse "") orelse return .{ .err = "No such task." };
    stop(a, t);
    return .{ .text = "Stopped." };
}

fn message(a: *App, ar: std.mem.Allocator, s: *Session, args: ?Value) Said {
    const t = own(a, s, json.str(args, "task_id") orelse "") orelse return .{ .err = "No such task." };
    const text = std.mem.trim(u8, json.str(args, "text") orelse "", " \r\n\t");
    if (text.len == 0) return .{ .err = "Say what to send." };
    const child = a.byKey(t.child) orelse return .{ .err = "Its session is gone: delegate a new task." };
    if (!t.finished()) return .{ .err = "It is still working: wait for it first." };
    t.status = .running;
    t.ended = 0;
    child.queue.append(a.gpa, .{ .text = a.gpa.dupe(u8, text) catch return .{ .err = "Out of memory" }, .images = &.{} }) catch return .{ .err = "Out of memory" };
    if (child.conn == null) {
        if (a.workspaceOf(child)) |ws| agent.connect(a, child, ws, .load);
    } else if (!child.thread.running()) _ = turns.sendNext(a, child);
    a.redraw();
    return .{ .text = std.fmt.allocPrint(ar, "Sent to t{d}. Call wait for its new report.", .{t.id}) catch "Sent." };
}

// ---------------------------------------------------------------------------
// Tasks.

/// Starts tasks waiting while fewer than `max_running` run.
pub fn pump(a: *App) void {
    var running: usize = 0;
    for (a.tasks.items) |t| {
        if (t.status == .running) running += 1;
    }
    for (a.tasks.items) |t| {
        if (running >= max_running) return;
        if (t.status != .queued) continue;
        launch(a, t);
        if (t.status == .running) running += 1;
    }
}

fn launch(a: *App, t: *Task) void {
    const parent = a.byKey(t.parent) orelse return fail(a, t, "The session that asked for it is gone.");
    const ws = a.workspaceOf(parent) orelse return fail(a, t, "Its folder is gone.");
    const s = Session.create(a.gpa, a.newKey(), t.agent);
    if (t.bot) |b| s.bot = a.gpa.dupe(u8, b) catch null;
    s.depth = t.depth;
    s.task = t.id;
    s.lead = if (t.bot) |b| (if (a.store.bot(b)) |x| x.lead else false) else false;
    if (parent.id) |pid| s.parent_id = a.gpa.dupe(u8, pid) catch null;
    s.saved_title = a.gpa.dupe(u8, t.title) catch null;
    s.updated = a.now();
    const lead_name = a.agentName(parent.agent);
    const told = std.fmt.allocPrint(a.gpa, "{s}\n\n(Handed to you by {s}, another agent working in this folder. End with a short report of what you did and found: it is passed back.)", .{ t.prompt, lead_name }) catch return fail(a, t, "Out of memory");
    s.queue.append(a.gpa, .{ .text = told, .images = &.{} }) catch {
        a.gpa.free(told);
        s.destroy();
        return fail(a, t, "Out of memory");
    };
    // Under its lead in the sidebar.
    var at: usize = 0;
    for (ws.sessions.items, 0..) |x, i| if (x == parent) {
        at = i + 1;
    };
    ws.sessions.insert(a.gpa, at, s) catch {
        s.destroy();
        return fail(a, t, "Out of memory");
    };
    t.child = s.key;
    t.status = .running;
    t.started = a.now();
    agent.connect(a, s, ws, .new);
}

fn fail(a: *App, t: *Task, why: []const u8) void {
    t.status = .failed;
    a.gpa.free(t.report);
    t.report = a.gpa.dupe(u8, why) catch &.{};
    t.ended = a.now();
}

/// The user, or the lead, stops task `t`.
pub fn stop(a: *App, t: *Task) void {
    switch (t.status) {
        .queued => {},
        .running => if (a.byKey(t.child)) |c| if (c.thread.running()) turns.stopIn(a, c),
        else => return,
    }
    t.status = .stopped;
    t.ended = a.now();
    pump(a);
    a.redraw();
}

pub const Ending = union(enum) { done, stopped, failed: []const u8 };

/// A turn of `s` ended: when it is a task's, its report is in.
pub fn turnEnded(a: *App, s: *Session, how: Ending) void {
    const t = taskOf(a, s) orelse return;
    if (t.status != .running) return;
    // More of the lead's for it, sent as it worked: not done yet.
    if (how == .done and (s.thread.running() or s.queue.items.len > 0)) return;
    a.gpa.free(t.report);
    t.report = &.{};
    if (how == .failed) {
        t.status = .failed;
        t.report = a.gpa.dupe(u8, how.failed) catch &.{};
    } else if (how == .stopped) {
        t.status = .stopped;
    } else {
        t.status = .done;
        if (s.thread.last()) |turn| {
            var arena: std.heap.ArenaAllocator = .init(a.gpa);
            defer arena.deinit();
            const text = std.mem.trim(u8, turn.answer(arena.allocator()), " \r\n\t");
            t.report = a.gpa.dupe(u8, text[0..@min(text.len, 24_000)]) catch &.{};
        }
    }
    t.ended = a.now();
    pump(a);
    a.redraw();
}

/// The agent of `s` stopped: a task it worked on failed.
pub fn agentGone(a: *App, s: *Session, why: []const u8) void {
    const t = taskOf(a, s) orelse return;
    if (t.status != .running) return;
    fail(a, t, why);
    pump(a);
}

/// What task `t` does now, in a few words: "editing src/auth.zig".
pub fn activity(a: *App, ar: std.mem.Allocator, t: *const Task) []const u8 {
    const s = a.byKey(t.child) orelse return "starting";
    if (s.permission != null) return "waiting for the user to allow a step";
    if (s.opening or s.thread.last() == null) return "starting";
    const turn = s.thread.last().?;
    if (!turn.running()) return "finishing";
    const x = turn.lastTool() orelse return "thinking";
    const w = tools.step(x);
    const cwd = if (a.workspaceOf(s)) |ws| ws.path else "";
    const detail = tools.firstLine(tools.relative(cwd, w[1]));
    if (detail.len == 0) return std.ascii.allocLowerString(ar, w[0]) catch w[0];
    const verb = std.ascii.allocLowerString(ar, w[0]) catch w[0];
    return std.fmt.allocPrint(ar, "{s} {s}", .{ verb, detail[0..@min(detail.len, 80)] }) catch verb;
}

/// The task a relay `delegate` call started, by what it answered.
pub fn ofCall(a: *App, x: *const @import("../model/transcript.zig").Tool) ?*Task {
    const at = std.mem.indexOf(u8, x.output, "Task t") orelse return null;
    var end = at + 6;
    while (end < x.output.len and std.ascii.isDigit(x.output[end])) end += 1;
    const id = std.fmt.parseInt(u32, x.output[at + 6 .. end], 10) catch return null;
    return find(a, id);
}
