//! A session's agent: starting its process, greeting it, opening the
//! session in it (new, or loaded again), the updates and questions it
//! sends, setting its options, and putting idle ones down. One process
//! per session, as fx-ui runs fx: a session's agent, model and mode are
//! its own.
const std = @import("std");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const rpc = @import("../acp/rpc.zig");
const proto = @import("../acp/proto.zig");
const json = @import("../acp/json.zig");
const transcript = @import("../model/transcript.zig");
const tools = @import("../model/tools.zig");
const turns = @import("turns.zig");
const npx = @import("../host/npx.zig");
const agent_terms = @import("agent_terms.zig");
const orchestra = @import("orchestra.zig");
const handoff = @import("handoff.zig");

const App = app_mod.App;
const Session = state.Session;
const Workspace = state.Workspace;

pub const version = @import("app_options").version;

pub const Open = union(enum) {
    new,
    /// Loads the session of this id again: its turns replay.
    load,
};

/// What a request carries to its callback: which session, and why.
const Op = struct {
    a: *App,
    key: u64,
    open: Open = .new,
    /// Opening a session whose turns are still here: `session/resume`,
    /// which replays nothing, then `session/load` if that fails.
    keep_turns: bool = false,
    /// The option being set, for `optionSet`.
    option: [64]u8 = undefined,
    option_len: usize = 0,

    fn make(a: *App, s: *Session, open: Open) *Op {
        const op = a.gpa.create(Op) catch @panic("out of memory");
        op.* = .{ .a = a, .key = s.key, .open = open };
        return op;
    }

    fn free(op: *Op) void {
        op.a.gpa.destroy(op);
    }

    /// The session, if it is still there and still on this connection.
    fn session(op: *Op, conn: *rpc.Conn) ?*Session {
        const s = op.a.byKey(op.key) orelse return null;
        return if (s.conn == conn) s else null;
    }
};

fn sessionOf(a: *App, conn: *rpc.Conn) ?*Session {
    for (a.workspaces.items) |w| for (w.sessions.items) |s| if (s.conn == conn) return s;
    return null;
}

/// Starts the agent of `s` in its folder and opens it there.
pub fn connect(a: *App, s: *Session, ws: *Workspace, open: Open) void {
    s.setError(null);
    agent_terms.gone(a, s);
    if (s.conn) |c| c.stop();
    s.conn = null;
    const prof = a.store.agent(s.agent) orelse {
        s.setError(a.print("There is no agent named “{s}” in Settings.", .{s.agent}));
        return;
    };
    if (prof.command.len == 0) {
        s.setError(a.print("{s} has no command to start it. Set one in Settings → Agents.", .{prof.name}));
        return;
    }
    // An agent started ahead for this folder: its start is behind it.
    const spare = if (s.cwd == null) take(a, s, ws, prof.command) orelse borrow(a, s, ws) else null;
    const conn = spare orelse switch (start(a, s.cwd orelse ws.path, prof.command)) {
        .conn => |c| c,
        .failed => |f| return s.setError(startFailed(a, prof.name, f.exe, f.err)),
    };
    s.conn = conn;
    s.opening = true;
    s.opening_since = a.now();
    s.opening_step = .starting;
    // A new session's options are those the agent offered last time: its
    // models show, and can be picked, while the agent starts.
    if (open == .new) showOptions(a, s);
    // Put down while idle, its turns still here as they were: they need no
    // replay, which for a long session is most of its opening.
    const keep = open == .load and s.rested and s.thread.turns.items.len > 0;
    s.rested = false;
    if (open == .load) {
        s.clearPermission();
        s.dropReplay();
        if (!keep) replayInto(a, s);
    }
    const op = Op.make(a, s, open);
    op.keep_turns = keep;
    if (spare != null) return greeted(a, conn, op, s);
    greet(a, conn, prof.command, .{ .ctx = op, .func = initialized });
}

/// An agent's process, or why it did not start.
const Started = union(enum) {
    conn: *rpc.Conn,
    failed: struct { exe: []const u8, err: anyerror },
};

/// Starts an agent's process in folder `dir`.
fn start(a: *App, dir: []const u8, command: []const []const u8) Started {
    // An agent npx starts runs from npx's cache with node: npx would first
    // ask the registry for a newer version, a second or two each time.
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const argv = npx.direct(arena.allocator(), a.io, a.env, command) orelse command;
    npx.check(a.gpa, a.io, a.env, command);
    var with_cli = cliEnv(a, arena.allocator(), command);
    const env = if (with_cli) |*m| m else a.env;
    const conn = rpc.Conn.start(a.gpa, a.io, .{ .argv = argv, .cwd = dir, .env = env }, .{ .ctx = a, .message = onMessage, .exited = onExited }) catch |e|
        return .{ .failed = .{ .exe = a.print("{s}", .{argv[0]}), .err = e } };
    return .{ .conn = conn };
}

/// The environment Claude Code's adapter starts in when it is to run the
/// Claude Code installed here: CLAUDE_CODE_EXECUTABLE naming it. Without it
/// the adapter runs the copy its SDK ships, whose models are those of the
/// day the adapter was released, however often `claude` was updated since.
/// Null when the adapter runs its own: set so, or no `claude` found, or
/// the variable set already.
fn cliEnv(a: *App, ar: std.mem.Allocator, command: []const []const u8) ?std.process.Environ.Map {
    if (!runsClaudeCode(command) or !a.store.data.claude_cli) return null;
    if (a.env.get("CLAUDE_CODE_EXECUTABLE") != null) return null;
    const check = @import("../host/agent_check.zig");
    // On Windows, the native claude.exe, else npm's claude.cmd (the
    // adapter finds the exe it runs); never npm's sh script beside them.
    const ends: []const []const u8 = if (@import("builtin").os.tag == .windows) &.{ ".exe", ".cmd" } else &.{""};
    const exe = check.which(ar, a.io, a.env, "claude", ends) orelse return null;
    var m = a.env.clone(ar) catch return null;
    m.put("CLAUDE_CODE_EXECUTABLE", exe) catch return null;
    return m;
}

/// Lists agent `agent_id`'s models anew: what it offered before is
/// forgotten, its adapter (started by npx) is fetched again if npm has a
/// newer one, and its idle sessions start a new process, which lists them.
/// Returns how many sessions did.
pub fn refreshModels(a: *App, agent_id: []const u8) usize {
    a.store.forgetModels(agent_id);
    a.store.save();
    if (a.store.agent(agent_id)) |prof| npx.refresh(prof.command);
    if (a.spare) |sp| if (std.mem.eql(u8, sp.agent, agent_id)) drop(a, true);
    var n: usize = 0;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (!std.mem.eql(u8, s.agent, agent_id) or s.conn == null or s.thread.running()) continue;
        reload(a, s);
        n += 1;
    };
    return n;
}

/// Greets an agent's process: `initialize`, answered to `cb`.
fn greet(a: *App, conn: *rpc.Conn, command: []const []const u8, cb: rpc.Callback) void {
    // Terminals, while Ghostty's library is at hand: an agent that runs
    // its commands in the client's (`terminal/create`) runs them in
    // bm-relay's, where the user sees them as a terminal shows them.
    const has_terms = agent_terms.available(a);
    const fs = .{ .readTextFile = false, .writeTextFile = false };
    const info = .{ .name = "bm-relay", .title = "BM Relay", .version = version };
    // Subagents shown: Codex's adapter then sends what they do, as sessions
    // of their own. Claude Code's would hide its Task calls in that form;
    // without it, it stamps a subagent's updates with the call instead.
    //
    // Claude Code's adapter sends a command's output as it runs, as what came
    // since (`terminal_output_delta`), when told the client takes it: the
    // output shows while the command runs, and each update carries only what
    // is new rather than all of it again.
    const term = .{ .terminal_output = true, .terminal_output_delta = true };
    if (runsClaudeCode(command))
        conn.request("initialize", .{ .protocolVersion = 1, .clientCapabilities = .{ .fs = fs, .terminal = has_terms, ._meta = term }, .clientInfo = info }, cb)
    else
        conn.request("initialize", .{ .protocolVersion = 1, .clientCapabilities = .{ .fs = fs, .terminal = has_terms, .subagents = .{} }, .clientInfo = info }, cb);
}

/// Why an agent's command did not start, said so the user can fix it.
pub fn startFailed(a: *App, name: []const u8, exe: []const u8, e: anyerror) []const u8 {
    if (e == error.FileNotFound) {
        const base = std.fs.path.stem(exe);
        if (std.mem.eql(u8, base, "npx") or std.mem.eql(u8, base, "node") or std.mem.eql(u8, base, "npm"))
            return a.print("{s} runs on Node.js, which is not installed (or not on PATH). Install it from nodejs.org, then restart the app.", .{name});
        return a.print("Could not start {s}: `{s}` is not installed, or not on PATH. Install it, or set its command in Settings → Agents.", .{ name, exe });
    }
    return a.print("Could not start {s} (`{s}`): {s}", .{ name, exe, @errorName(e) });
}

/// Gets `s` ready for its turns to replay: one it showed before keeps
/// showing them while it does.
fn replayInto(a: *App, s: *Session) void {
    if (s.thread.turns.items.len > 0) s.replay = .init(a.gpa) else s.thread.reset();
}

pub fn runsClaudeCode(command: []const []const u8) bool {
    for (command) |w| if (std.mem.indexOf(u8, w, "claude-agent-acp") != null or std.mem.indexOf(u8, w, "claude-code-acp") != null) return true;
    return false;
}

fn initialized(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const op: *Op = @ptrCast(@alignCast(ctx.?));
    const a = op.a;
    const s = op.session(conn) orelse return op.free();
    switch (reply) {
        .gone => return op.free(),
        .err => |e| {
            op.free();
            fail(a, s, a.print("The agent did not start: {s}", .{e}));
            return;
        },
        .ok => |v| {
            _ = s.caps_arena.reset(.free_all);
            s.caps = proto.parseCapabilities(s.caps_arena.allocator(), v);
        },
    }
    greeted(a, conn, op, s);
}

/// The agent of `s` is up and greeted: its session is opened in it. And
/// the next session's agent starts, ahead of it; for a new session, only
/// once something is written in it (`opened`): until then its own agent is
/// the one that waits, and an older session opened takes that (`borrow`).
fn greeted(a: *App, conn: *rpc.Conn, op: *Op, s: *Session) void {
    const ws = a.workspaceOf(s) orelse return op.free();
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const servers = mcpServers(a, arena.allocator(), s);
    switch (op.open) {
        .load => {
            park(a, s.agent, ws);
            const id = s.id orelse return op.free();
            if (!s.caps.load) {
                op.free();
                s.opening = false;
                s.loaded = true;
                s.setError(a.print("{s} can't open past sessions, so this one can't be shown. Start a new session to go on.", .{a.agentName(s.agent)}));
                a.redraw();
                return;
            }
            if (op.keep_turns and s.caps.resumes) {
                conn.request("session/resume", .{ .sessionId = id, .cwd = s.cwd orelse ws.path, .mcpServers = servers }, .{ .ctx = op, .func = resumed });
                return;
            }
            if (op.keep_turns) replayInto(a, s);
            op.keep_turns = false;
            s.opening_step = .reading;
            conn.request("session/load", .{ .sessionId = id, .cwd = s.cwd orelse ws.path, .mcpServers = servers }, .{ .ctx = op, .func = opened });
        },
        .new => {
            // No session yet: the agent makes one at the first prompt
            // (`create`), so sessions nobody wrote in are not kept by it.
            op.free();
            s.opening = false;
            // A prompt sent while it started: the session it asks for.
            if (s.queue.items.len > 0) create(a, s);
            if (a.first_prompt) |p| {
                a.first_prompt = null;
                defer a.gpa.free(p);
                if (a.active == s) _ = turns.submit(a, p);
            }
            a.redraw();
        },
    }
}

/// The options the agent's last new session offered, with the defaults
/// chosen since: what the composer shows before this one exists.
fn showOptions(a: *App, s: *Session) void {
    const text = a.store.agentOptions(s.agent) orelse return;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const v = std.json.parseFromSliceLeaky(json.Value, arena.allocator(), text, .{}) catch return;
    s.setOptions(proto.parseOptions(a.gpa, v));
    for ([_][]const u8{ "model", "mode", "thought_level" }) |cat| {
        const want = a.store.default(a.print("{s}.{s}", .{ s.agent, cat })) orelse continue;
        const o = s.option(cat) orelse continue;
        for (o.choices) |c| if (std.mem.eql(u8, c.value, want)) {
            s.options.setCurrent(o.id, want);
            break;
        };
    }
}

/// Asks the agent for the session of `s`, which has none yet: its first
/// prompt is waiting in the queue, and goes once the session is made.
pub fn create(a: *App, s: *Session) void {
    if (s.id != null or s.opening) return;
    const conn = s.conn orelse return;
    const ws = a.workspaceOf(s) orelse return;
    s.opening = true;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const servers = mcpServers(a, arena.allocator(), s);
    const op = Op.make(a, s, .new);
    const text = instructionsFor(a, arena.allocator(), s);
    const Params = struct {
        cwd: []const u8,
        mcpServers: json.Value,
        systemPrompt: ?[]const struct { type: []const u8 = "text", text: []const u8 } = null,
        _meta: ?json.Value = null,
    };
    var p: Params = .{ .cwd = s.cwd orelse ws.path, .mcpServers = servers };
    if (text.len > 0 and takesInstructions(a, s)) {
        if (std.mem.eql(u8, s.agent, "fx")) {
            p.systemPrompt = &.{.{ .text = text }};
        } else {
            p._meta = metaPrompt(arena.allocator(), text);
        }
    }
    conn.request("session/new", p, .{ .ctx = op, .func = opened });
    a.redraw();
}

/// What a session is told before its first prompt: Settings' instructions,
/// then the manner of the bot it was started as.
pub fn instructionsFor(a: *App, ar: std.mem.Allocator, s: *const Session) []const u8 {
    const own = std.mem.trim(u8, a.store.data.instructions, " \r\n\t");
    const bot = if (s.bot) |id| a.store.bot(id) else null;
    const manner = if (bot) |b| std.mem.trim(u8, b.persona, " \r\n\t") else "";
    if (manner.len == 0) return own;
    if (own.len == 0) return manner;
    return std.fmt.allocPrint(ar, "{s}\n\n{s}", .{ own, manner }) catch own;
}

/// Whether the agent of `s` takes instructions with the session: fx as
/// its system prompt, Claude Code appended to its own. Others are told
/// them in the first prompt.
pub fn takesInstructions(a: *App, s: *const Session) bool {
    if (std.mem.eql(u8, s.agent, "fx")) return true;
    const ag = a.store.agent(s.agent) orelse return false;
    return runsClaudeCode(ag.command);
}

/// `_meta.systemPrompt.append`, which Claude Code's adapter reads.
fn metaPrompt(a: std.mem.Allocator, text: []const u8) ?json.Value {
    var inner: std.json.ObjectMap = .empty;
    inner.put(a, "append", .{ .string = text }) catch return null;
    var outer: std.json.ObjectMap = .empty;
    outer.put(a, "systemPrompt", .{ .object = inner }) catch return null;
    return .{ .object = outer };
}

/// The MCP servers set up in Settings, as ACP passes them to a session.
fn mcpServers(a: *App, ar: std.mem.Allocator, s: *Session) json.Value {
    const caps = s.caps;
    var list = std.json.Array.init(ar);
    // A lead's own: the relay, to hand work to the other agents.
    if (orchestra.server(a, ar, s, caps.mcp_http)) |relay| list.append(relay) catch {};
    for (a.store.data.mcp) |m| {
        if (m.off) continue;
        var o: std.json.ObjectMap = .empty;
        o.put(ar, "name", .{ .string = m.name }) catch continue;
        if (std.mem.eql(u8, m.kind, "stdio")) {
            o.put(ar, "command", .{ .string = m.command }) catch continue;
            var args = std.json.Array.init(ar);
            for (m.args) |x| args.append(.{ .string = x }) catch {};
            o.put(ar, "args", .{ .array = args }) catch continue;
            o.put(ar, "env", pairs(ar, m.env)) catch continue;
        } else {
            if (std.mem.eql(u8, m.kind, "http") and !caps.mcp_http) continue;
            if (std.mem.eql(u8, m.kind, "sse") and !caps.mcp_sse) continue;
            o.put(ar, "type", .{ .string = m.kind }) catch continue;
            o.put(ar, "url", .{ .string = m.url }) catch continue;
            o.put(ar, "headers", pairs(ar, m.headers)) catch continue;
        }
        list.append(.{ .object = o }) catch {};
    }
    return .{ .array = list };
}

fn pairs(ar: std.mem.Allocator, kvs: anytype) json.Value {
    var list = std.json.Array.init(ar);
    for (kvs) |kv| {
        var o: std.json.ObjectMap = .empty;
        o.put(ar, "name", .{ .string = kv.key }) catch continue;
        o.put(ar, "value", .{ .string = kv.value }) catch continue;
        list.append(.{ .object = o }) catch {};
    }
    return .{ .array = list };
}

/// A session resumed, its turns kept; one the agent would not resume
/// loads instead, its turns replayed.
fn resumed(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const op: *Op = @ptrCast(@alignCast(ctx.?));
    if (reply != .err) return opened(ctx, conn, reply);
    const a = op.a;
    const s = op.session(conn) orelse return op.free();
    const ws = a.workspaceOf(s) orelse return op.free();
    const id = s.id orelse return op.free();
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    op.keep_turns = false;
    replayInto(a, s);
    s.opening_step = .reading;
    conn.request("session/load", .{ .sessionId = id, .cwd = s.cwd orelse ws.path, .mcpServers = mcpServers(a, arena.allocator(), s) }, .{ .ctx = op, .func = opened });
}

fn opened(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const op: *Op = @ptrCast(@alignCast(ctx.?));
    defer op.free();
    const a = op.a;
    const s = op.session(conn) orelse return;
    s.opening = false;
    const v = switch (reply) {
        .gone => return s.dropReplay(),
        .err => |e| return fail(a, s, explain(a, s, e)),
        .ok => |v| v,
    };
    s.setOptions(proto.parseOptions(a.gpa, v));
    keepModels(a, s);
    if (op.open == .new) if (json.stringify(a.gpa, v)) |text| {
        defer a.gpa.free(text);
        a.store.setAgentOptions(s.agent, text);
    } else |_| {};
    switch (op.open) {
        .load => {
            s.takeReplay();
            s.thread.settle(a.now());
            @import("rewind.zig").load(a, s);
            s.loaded = true;
            // Opened to read: at its newest turn.
            a.to_end = s.key;
            // Sent while it was put down (a scheduled prompt): it goes now.
            if (s.queue.items.len > 0 and !s.thread.running()) _ = turns.sendNext(a, s);
        },
        .new => {
            const id = json.str(v, "sessionId") orelse return fail(a, s, "The agent gave the session no id.");
            // Kept in the store from its first prompt: an empty one is not listed.
            s.setId(id);
            applyDefaults(a, s);
            if (a.workspaceOf(s)) |ws| park(a, s.agent, ws);
            // The prompt that asked for it.
            _ = turns.sendNext(a, s);
        },
    }
    a.redraw();
}

/// Words for a failure to open a session, with what to do about it.
fn explain(a: *App, s: *Session, e: []const u8) []const u8 {
    const lower = std.ascii.allocLowerString(a.gpa, e) catch return e;
    defer a.gpa.free(lower);
    if (std.mem.indexOf(u8, lower, "auth") != null or std.mem.indexOf(u8, lower, "login") != null or std.mem.indexOf(u8, lower, "sign in") != null) {
        const how = if (std.mem.eql(u8, s.agent, "claude")) "run `claude` in a terminal and sign in" else if (std.mem.eql(u8, s.agent, "codex")) "run `codex login` in a terminal" else if (std.mem.eql(u8, s.agent, "gemini")) "run `gemini` in a terminal and sign in" else if (std.mem.eql(u8, s.agent, "pi")) "set up a provider in `pi` (see `pi auth`)" else if (std.mem.eql(u8, s.agent, "opencode")) "run `opencode auth` in a terminal and add a provider" else "sign in with its own command line";
        return a.print("{s} needs you to sign in first: {s}, then start a new session. ({s})", .{ a.agentName(s.agent), how, e });
    }
    return a.print("The session did not open: {s}", .{e});
}

fn fail(a: *App, s: *Session, why: []const u8) void {
    s.opening = false;
    s.dropReplay();
    s.setError(why);
    agent_terms.gone(a, s);
    if (s.conn) |c| c.stop();
    s.conn = null;
    a.redraw();
}

/// Remembers the models the agent offers, for the model menu.
fn keepModels(a: *App, s: *Session) void {
    const m = s.option("model") orelse return;
    if (m.choices.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const values = arena.allocator().alloc([]const u8, m.choices.len) catch return;
    const names = arena.allocator().alloc([]const u8, m.choices.len) catch return;
    for (m.choices, values, names) |c, *v, *n| {
        v.* = c.value;
        n.* = c.name;
    }
    a.store.setModels(s.agent, values, names);
}

/// Sets the options the user chose as defaults where the new session's
/// differ: its model, mode and thinking.
fn applyDefaults(a: *App, s: *Session) void {
    for ([_][]const u8{ "model", "mode", "thought_level" }) |cat| {
        const want = a.store.default(a.print("{s}.{s}", .{ s.agent, cat })) orelse continue;
        const o = s.option(cat) orelse continue;
        if (std.mem.eql(u8, o.current, want)) continue;
        for (o.choices) |c| if (std.mem.eql(u8, c.value, want)) {
            setOption(a, s, cat, want);
            break;
        };
    }
}

/// Sets one of a session's options, as ACP has it set.
pub fn setOption(a: *App, s: *Session, key: []const u8, value: []const u8) void {
    const o = s.option(key) orelse return;
    const id = s.id orelse {
        // No session yet: the choice is the agent's default, which the
        // session gets as it is made (`applyDefaults`).
        a.store.setDefault(a.print("{s}.{s}", .{ s.agent, o.category }), value);
        a.store.save();
        s.options.setCurrent(o.id, value);
        return a.redraw();
    };
    const conn = s.conn orelse return;
    const op = Op.make(a, s, .new);
    const n = @min(o.id.len, op.option.len);
    @memcpy(op.option[0..n], o.id[0..n]);
    op.option_len = n;
    const cb: rpc.Callback = .{ .ctx = op, .func = optionSet };
    switch (o.via) {
        .config => conn.request("session/set_config_option", .{ .sessionId = id, .configId = o.id, .value = value }, cb),
        .model => conn.request("session/set_model", .{ .sessionId = id, .modelId = value }, cb),
        .mode => conn.request("session/set_mode", .{ .sessionId = id, .modeId = value }, cb),
    }
    s.options.setCurrent(o.id, value);
    a.redraw();
}

fn optionSet(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const op: *Op = @ptrCast(@alignCast(ctx.?));
    defer op.free();
    const s = op.session(conn) orelse return;
    switch (reply) {
        .gone => {},
        .err => |e| s.setError(op.a.print("Could not change {s}: {s}", .{ op.option[0..op.option_len], e })),
        .ok => |v| if (json.get(v, "configOptions") != null) {
            s.setOptions(proto.parseOptions(op.a.gpa, v));
            keepModels(op.a, s);
        },
    }
    op.a.redraw();
}

// ---------------------------------------------------------------------------
// What the agent sends of its own accord.

fn onMessage(ctx: *anyopaque, conn: *rpc.Conn, msg: rpc.Incoming) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    const s = sessionOf(a, conn) orelse {
        if (msg.id) |id| conn.respondError(id, -32603, "No such session");
        return;
    };
    const eq = std.mem.eql;
    if (eq(u8, msg.method, "session/update")) return update(a, s, msg.params);
    if (eq(u8, msg.method, "session/request_permission")) {
        if (msg.id) |id| return permission(a, s, conn, id, msg.params);
        return;
    }
    if (msg.id) |id| if (agent_terms.request(a, s, conn, id, msg.method, msg.params)) return;
    if (msg.id) |id| conn.respondError(id, -32601, "Method not found");
}

pub fn update(a: *App, s: *Session, params: ?json.Value) void {
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const raw = json.get(params, "update");
    const u = proto.parseUpdate(arena.allocator(), raw);
    defer bindCard(a, s, u);
    // A subagent's: stamped with the call that started it (Claude Code), or
    // sent under its own session's id (subagents run as sessions).
    const from = json.str(params, "sessionId");
    const child = if (from) |f| (if (s.id) |id| !std.mem.eql(u8, f, id) else false) else false;
    if (proto.parentOf(raw) orelse if (child) from else null) |parent| {
        s.target().applyUnder(parent, u, a.now());
        if (onScreen(a, s)) a.redraw();
        return;
    }
    switch (u) {
        .user_text => |text| if (s.steering.items.len > 0) {
            var at: usize = 0;
            for (s.steering.items, 0..) |x, i| if (std.mem.eql(u8, x, text)) {
                at = i;
                break;
            };
            a.gpa.free(s.steering.orderedRemove(at));
        },
        .mode => |m| s.options.setCurrent("mode", m),
        .options => |v| {
            var o: std.json.ObjectMap = .empty;
            o.put(arena.allocator(), "configOptions", v) catch {};
            s.setOptions(proto.parseOptions(a.gpa, .{ .object = o }));
        },
        .title => |t| if (s.id) |id| {
            a.store.putSession(.{ .id = id, .agent = "", .cwd = "", .title = t });
            a.store.save();
        },
        .notice => |n| a.settings.noteSkillWarnings(a.gpa, n),
        else => {},
    }
    s.target().apply(u, a.now());
    // A replay off screen moves nothing.
    if (s.replay != null) return;
    // A session off screen draws nothing of it: its row's mark and time
    // move on with their own clock, and its state changes (done, a
    // permission asked) redraw where they happen. As Herdr's panes out of
    // view: twenty agents at work cost the frames of the one shown.
    if (!onScreen(a, s) and u != .title) return;
    // The list follows its end by itself while the reader is there; one
    // scrolled up to read is left where they are.
    a.redraw();
}

/// A card showing a command run in one of bm-relay's terminals, once the
/// call is in the transcript: it shows what the command printed so far.
fn bindCard(a: *App, s: *Session, u: proto.Update) void {
    switch (u) {
        .tool_call => |call| if (call.terminal) |tid| agent_terms.bind(a, s, tid, call.id),
        .tool_change => |ch| if (ch.terminal) |tid| agent_terms.bind(a, s, tid, ch.id),
        else => {},
    }
}

/// Whether the window shows anything of `s` that its updates change: it is
/// open or beside the open one, a task of the open lead's (its step shows
/// how it goes), or Home lists the sessions' last words.
fn onScreen(a: *const App, s: *const Session) bool {
    if (a.page != .session or a.active == s or a.beside == s) return true;
    const lead = a.active orelse return false;
    const lid = lead.id orelse return false;
    const pid = s.parent_id orelse return false;
    return std.mem.eql(u8, lid, pid);
}

fn permission(a: *App, s: *Session, conn: *rpc.Conn, id: json.Value, params: ?json.Value) void {
    if (s.permission) |old| conn.respond(old.request, .{ .outcome = .{ .outcome = "cancelled" } });
    s.clearPermission();
    const p = a.gpa.create(state.Pending) catch return conn.respondError(id, -32603, "Out of memory");
    p.* = .{ .arena = .init(a.gpa), .request = .null, .tool = undefined, .options = &.{}, .preview = null };
    const ar = p.arena.allocator();
    p.request = json.clone(ar, id) catch .null;
    const call = proto.parseToolCall(ar, json.get(params, "toolCall"));
    // The call as the transcript knows it fills in what the request leaves out.
    const known = s.thread.findTool(call.id);
    p.tool = .{
        .id = ar.dupe(u8, call.id) catch "",
        .name = ar.dupe(u8, if (call.name.len > 0) call.name else if (known) |k| k.name else "") catch "",
        .title = ar.dupe(u8, if (call.title.len > 0) call.title else if (known) |k| k.title else "") catch "",
        .kind = ar.dupe(u8, if (call.kind.len > 0) call.kind else if (known) |k| k.kind else "") catch "",
        .status = "pending",
        .input = if (call.input) |v| json.clone(ar, v) catch null else if (known) |k| k.input else null,
        .diff = if (call.diff) |d| .{ .path = ar.dupe(u8, d.path) catch "", .old = if (d.old) |o| ar.dupe(u8, o) catch null else null, .new = ar.dupe(u8, d.new) catch "" } else if (known) |k| k.diff else null,
        .location = if (call.location) |l| ar.dupe(u8, l) catch null else if (known) |k| k.location else null,
    };
    const opts = proto.permissionOptions(ar, params);
    for (opts) |*o| o.* = .{ .id = ar.dupe(u8, o.id) catch "", .name = ar.dupe(u8, o.name) catch "", .kind = ar.dupe(u8, o.kind) catch "" };
    p.options = opts;
    if (ahead(a, s, p)) |opt| {
        conn.respond(p.request, .{ .outcome = .{ .outcome = "selected", .optionId = opt } });
        if (!s.allowed_ahead.contains(p.tool.id)) if (a.gpa.dupe(u8, p.tool.id)) |k| {
            s.allowed_ahead.put(a.gpa, k, {}) catch a.gpa.free(k);
        } else |_| {};
        p.arena.deinit();
        a.gpa.destroy(p);
        a.redraw();
        return;
    }
    const cwd = a.cwdOf(s);
    p.preview = tools.editPreview(ar, a.io, &p.tool, cwd);
    s.permission = p;
    orchestra.asks(a, s);
    a.notify(a.label(s), tools.question(&p.tool));
    // Not scrolled to: a reader up the transcript sees the arrow to the
    // end turn amber, and the window's notice.
    a.redraw();
}

fn onExited(ctx: *anyopaque, conn: *rpc.Conn, why: []const u8) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    if (a.spare) |sp| if (sp.conn == conn) return drop(a, false);
    const s = sessionOf(a, conn) orelse return;
    agent_terms.gone(a, s);
    s.conn = null;
    s.opening = false;
    s.clearPermission();
    s.dropReplay();
    const msg = a.print("{s} stopped: {s}", .{ a.agentName(s.agent), why });
    if (s.thread.running()) s.thread.finish(.{ .err = msg }, a.now());
    orchestra.agentGone(a, s, msg);
    s.setError(msg);
    a.redraw();
}

/// The option that lets `p` go ahead unasked: a call that only reads (when
/// the settings allow that), or one an Always allow of this session covers.
fn ahead(a: *App, s: *Session, p: *const state.Pending) ?[]const u8 {
    const opt = p.optionOf("allow_once") orelse p.optionOf("allow_always") orelse return null;
    if (a.store.data.read_freely and tools.onlyReads(&p.tool)) return opt;
    // A task in a worktree of its own, where the user let those run.
    if (a.store.data.task_auto_allow and s.task != null and s.cwd != null) return opt;
    var buf: [256]u8 = undefined;
    const g = tools.grant(&buf, &p.tool);
    for (s.grants.items) |x| if (std.mem.eql(u8, x, g)) return opt;
    return null;
}

/// Answers the waiting approval with the option of `kind`, or cancels it.
pub fn answerPermission(a: *App, s: *Session, kind: ?[]const u8) void {
    const p = s.permission orelse return;
    const conn = s.conn orelse return s.clearPermission();
    // Always allow, of an agent that offers no such option: allowed once,
    // and the app allows the like of it from now on itself.
    const always = if (kind) |k| std.mem.eql(u8, k, "allow_always") else false;
    const chosen: ?[]const u8 = if (kind) |k| p.optionOf(k) orelse (if (always) p.optionOf("allow_once") else null) else null;
    if (chosen) |opt| {
        conn.respond(p.request, .{ .outcome = .{ .outcome = "selected", .optionId = opt } });
        if (always) {
            var buf: [256]u8 = undefined;
            const g = tools.grant(&buf, &p.tool);
            var dup = false;
            for (s.grants.items) |x| if (std.mem.eql(u8, x, g)) {
                dup = true;
            };
            if (!dup) s.grants.append(a.gpa, a.gpa.dupe(u8, g) catch return) catch {};
        }
    } else conn.respond(p.request, .{ .outcome = .{ .outcome = "cancelled" } });
    s.clearPermission();
    a.redraw();
}

// ---------------------------------------------------------------------------
// Putting agents down and picking them up.

/// Stops the agent of `s` and what it started, at the user's word: a turn
/// it runs ends there. The turns stay, and the next prompt, or opening the
/// session again, starts the agent and goes on (`turns.submit`, `load`).
pub fn putDown(a: *App, s: *Session) void {
    const conn = s.conn orelse return;
    const cut = s.thread.running();
    agent_terms.gone(a, s);
    s.conn = null;
    conn.stop();
    s.opening = false;
    s.stopping = null;
    s.send_after_stop = false;
    s.clearPermission();
    s.dropReplay();
    if (cut) {
        s.thread.finish(.{ .stop = "cancelled" }, a.now());
        orchestra.turnEnded(a, s, .stopped);
    }
    s.loaded = false;
    s.rested = s.id != null and s.thread.turns.items.len > 0;
    a.redraw();
}

/// Stops the agent of `s`, which does nothing: its turns stay, and opened
/// again it resumes them. One nobody wrote in starts afresh.
pub fn rest(a: *App, s: *Session) void {
    const conn = s.conn orelse return;
    agent_terms.gone(a, s);
    conn.stop();
    s.conn = null;
    s.loaded = false;
    s.rested = s.id != null;
}

/// Stops the agents of sessions nobody is looking at, that do nothing and
/// can be loaded again: their turns replay when they are opened.
pub fn restIdle(a: *App, keep: [2]?*Session) void {
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (s == keep[0] or s == keep[1] or s == a.beside) continue;
        if (s.conn != null) {
            if (s.thread.running() or s.permission != null or s.tally != null or s.opening) continue;
            if (s.isEmpty() or s.id == null or !s.caps.load) continue;
            if (seen(a, s, state.warm)) continue;
            // A command it started still runs (a server, a watcher): the
            // agent stays, to read it and end it.
            if (agent_terms.running(a, s)) continue;
            rest(a, s);
        }
        // Put down and not seen lately: its turns go too.
        if (s.rested and !seen(a, s, state.kept)) release(a, s);
    };
}

/// The system is short of memory (myzig has let its own caches go): the
/// sessions not on screen let go of what they can make again. Those put
/// down let their turns go; the others their answers' parsed Markdown,
/// parsed again when shown. Critical: idle agents are put down too.
pub fn lowMemory(a: *App, level: @import("myzig").MemoryPressure) void {
    if (level == .critical) restIdle(a, .{ a.active, a.beside });
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (s == a.active or s == a.beside) continue;
        if (s.rested and s.conn == null) {
            release(a, s);
            continue;
        }
        for (s.thread.turns.items) |turn| if (turn.md) |*m| {
            m.deinit();
            turn.md = null;
        };
    };
    a.redraw();
}

/// `s` is among the last `n` sessions shown.
fn seen(a: *App, s: *Session, n: usize) bool {
    for (a.recent.items[0..@min(n, a.recent.items.len)]) |k| if (k == s.key) return true;
    return false;
}

/// Lets the turns of `s` go, as it was before it was first opened as the
/// app started: its name stays in the sidebar, and opened again its agent
/// replays them (`session/load`). Its agent must be down.
pub fn release(a: *App, s: *Session) void {
    std.debug.assert(s.conn == null);
    // Its name, which may be its thread's.
    const name = a.gpa.dupe(u8, s.label(&a.store)) catch return;
    if (s.saved_title) |t| a.gpa.free(t);
    s.saved_title = name;
    s.thread.reset();
    s.dropReplay();
    s.expanded.clearAndFree(a.gpa);
    s.open_steps.clearAndFree(a.gpa);
    s.rows.deinit(a.gpa);
    s.rows_beside.deinit(a.gpa);
    s.skipped = null;
    s.rested = false;
    s.loaded = false;
}

/// Stops every agent not running a turn, as the app quits.
pub fn stopAll(a: *App) void {
    drop(a, true);
    for (a.workspaces.items) |w| for (w.sessions.items) |s| if (s.conn) |c| {
        agent_terms.gone(a, s);
        c.stop();
        s.conn = null;
    };
}

/// Switches the active session to `model` of the agent `agent_id`. Within
/// its own agent the option changes; another agent needs another session.
pub fn pickModel(a: *App, agent_id: []const u8, model: []const u8) void {
    const s = a.active orelse return;
    a.store.setDefault(a.print("{s}.model", .{agent_id}), model);
    if (std.mem.eql(u8, s.agent, agent_id)) {
        a.store.save();
        return setOption(a, s, "model", model);
    }
    if (s.thread.running()) {
        s.setError("Stop this turn before switching to another agent.");
        return a.redraw();
    }
    a.store.data.agent = a.store.dupe(agent_id);
    a.store.save();
    const ws = a.workspaceOf(s) orelse return;
    if (s.isEmpty()) {
        s.setAgent(agent_id);
        if (s.id) |x| a.gpa.free(x);
        s.id = null;
        s.setOptions(.empty(a.gpa));
        connect(a, s, ws, .new);
    } else {
        // Another agent: a session of its own, which its first prompt
        // tells the conversation so far (`handoff`). This one stays.
        const carried = handoff.build(a.gpa, &s.thread, a.agentName(s.agent)) catch null;
        const title = a.gpa.dupe(u8, a.label(s)) catch null;
        const from = a.gpa.dupe(u8, a.agentName(s.agent)) catch null;
        @import("sessions.zig").newSessionIn(a, ws);
        @import("drafts.zig").follow(a, s);
        if (carried != null and title != null and from != null and a.active != null and a.active.? != s) {
            const n = a.active.?;
            if (n.handoff) |h| h.deinit(a.gpa);
            n.handoff = .{ .text = carried.?, .title = title.?, .agent = from.? };
            a.toast(a.print("New session on {s}, with this conversation", .{a.agentName(agent_id)}));
        } else {
            if (carried) |x| a.gpa.free(x);
            if (title) |x| a.gpa.free(x);
            if (from) |x| a.gpa.free(x);
            a.toast(a.print("New session on {s}", .{a.agentName(agent_id)}));
        }
    }
    a.redraw();
}

/// Reloads the session, as after its agent stopped: a new process, the
/// same session.
pub fn reload(a: *App, s: *Session) void {
    if (s.thread.running()) return;
    const ws = a.workspaceOf(s) orelse return;
    s.clearGrants();
    for (s.steering.items) |x| a.gpa.free(x);
    s.steering.clearRetainingCapacity();
    s.skipped = null;
    connect(a, s, ws, if (s.id != null) .load else .new);
}

test {
    _ = transcript;
    _ = @import("resume_test.zig");
    _ = @import("release_test.zig");
}

// ---------------------------------------------------------------------------
// The spare: as dario keeps one, an agent started and greeted before the
// session that takes it. A new session, or one opened again, on the same
// agent in the same folder takes it and skips its agent's start: node
// loading the adapter, a second or more on Windows. One at most, the agent
// and folder last used: one process more, idle.

pub const Spare = struct {
    conn: *rpc.Conn,
    agent: []u8,
    /// Its command, its words joined by NULs: an agent set up anew since
    /// starts anew.
    command: []u8,
    folder: []u8,
    /// Its answer to `initialize`, once it came.
    greeting: ?[]u8 = null,

    fn free(sp: *Spare, gpa: std.mem.Allocator) void {
        gpa.free(sp.agent);
        gpa.free(sp.command);
        gpa.free(sp.folder);
        if (sp.greeting) |g| gpa.free(g);
        gpa.destroy(sp);
    }
};

fn joined(gpa: std.mem.Allocator, words: []const []const u8) ?[]u8 {
    return std.mem.join(gpa, "\x00", words) catch null;
}

fn same(sp: *const Spare, agent_id: []const u8, folder: []const u8, command: []const []const u8) bool {
    if (!std.mem.eql(u8, sp.agent, agent_id) or !std.mem.eql(u8, sp.folder, folder)) return false;
    var at: usize = 0;
    for (command, 0..) |w, i| {
        if (i > 0) {
            if (at >= sp.command.len or sp.command[at] != 0) return false;
            at += 1;
        }
        if (!std.mem.startsWith(u8, sp.command[at..], w)) return false;
        at += w.len;
    }
    return at == sp.command.len;
}

/// Starts the agent `agent_id` in `ws`'s folder, ahead of the session that
/// will take it, unless one is there already.
pub fn park(a: *App, agent_id: []const u8, ws: *Workspace) void {
    if (!a.spares or !a.store.data.keep_spare) return;
    const prof = a.store.agent(agent_id) orelse return;
    if (prof.command.len == 0) return;
    if (a.spare) |sp| {
        if (same(sp, agent_id, ws.path, prof.command)) return;
        drop(a, true);
    }
    const sp = a.gpa.create(Spare) catch return;
    const agent = a.gpa.dupe(u8, agent_id) catch return a.gpa.destroy(sp);
    const command = joined(a.gpa, prof.command) orelse {
        a.gpa.free(agent);
        return a.gpa.destroy(sp);
    };
    const folder = a.gpa.dupe(u8, ws.path) catch {
        a.gpa.free(agent);
        a.gpa.free(command);
        return a.gpa.destroy(sp);
    };
    const conn = switch (start(a, ws.path, prof.command)) {
        .conn => |c| c,
        .failed => {
            a.gpa.free(agent);
            a.gpa.free(command);
            a.gpa.free(folder);
            return a.gpa.destroy(sp);
        },
    };
    sp.* = .{ .conn = conn, .agent = agent, .command = command, .folder = folder };
    a.spare = sp;
    greet(a, conn, prof.command, .{ .ctx = a, .func = spareGreeted });
}

fn spareGreeted(ctx: ?*anyopaque, conn: *rpc.Conn, reply: rpc.Reply) void {
    const a: *App = @ptrCast(@alignCast(ctx.?));
    const sp = a.spare orelse return;
    if (sp.conn != conn) return;
    switch (reply) {
        .gone => {},
        .err => drop(a, true),
        .ok => |v| sp.greeting = json.stringify(a.gpa, v) catch return drop(a, true),
    }
}

/// The spare, if it suits `s` and is greeted: its connection, now the
/// session's, its capabilities the session's.
fn take(a: *App, s: *Session, ws: *Workspace, command: []const []const u8) ?*rpc.Conn {
    const sp = a.spare orelse return null;
    const greeting = sp.greeting orelse return null;
    if (!same(sp, s.agent, ws.path, command)) return null;
    _ = s.caps_arena.reset(.free_all);
    const v = std.json.parseFromSliceLeaky(json.Value, s.caps_arena.allocator(), greeting, .{}) catch return null;
    s.caps = proto.parseCapabilities(s.caps_arena.allocator(), v);
    const conn = sp.conn;
    a.spare = null;
    sp.free(a.gpa);
    return conn;
}

/// The agent of a session of `ws` nobody wrote in, nor looks at, now that
/// of `s`: greeted, and with no session made in it yet. That session starts
/// another when it is shown again.
fn borrow(a: *App, s: *Session, ws: *Workspace) ?*rpc.Conn {
    if (!a.spares or !a.store.data.keep_spare) return null;
    for (ws.sessions.items) |x| {
        if (x == s or x == a.active or x == a.beside or x.cwd != null) continue;
        if (x.id != null or x.opening or !x.isEmpty() or x.queue.items.len > 0) continue;
        if (!std.mem.eql(u8, x.agent, s.agent)) continue;
        const conn = x.conn orelse continue;
        x.conn = null;
        // What it can do was read into the memory of `x`.
        std.mem.swap(std.heap.ArenaAllocator, &x.caps_arena, &s.caps_arena);
        s.caps = x.caps;
        x.caps = .{};
        _ = x.caps_arena.reset(.free_all);
        return conn;
    }
    return null;
}

/// Stops the spare, if there is one.
pub fn dropSpare(a: *App) void {
    drop(a, true);
}

/// Lets the spare go: its process stopped too where `stop`.
fn drop(a: *App, stop: bool) void {
    const sp = a.spare orelse return;
    a.spare = null;
    if (stop) sp.conn.stop();
    sp.free(a.gpa);
}
