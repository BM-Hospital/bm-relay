//! Agents' commands in bm-relay's terminals: the client side of ACP's
//! `terminal/*`. An agent told the client has terminals asks it to run a
//! command (`terminal/create`), reads what it printed (`terminal/output`),
//! waits for it (`terminal/wait_for_exit`), kills it (`terminal/kill`) and
//! lets it go (`terminal/release`). Each runs in a terminal of its own, on
//! Ghostty's emulator in a PTY as the user's do: colors, progress bars and
//! prompts come out as a terminal shows them, and a command that asks
//! something can be answered in its tab.
//!
//! No tab shows one until the user opens it from the call's card ("Show in
//! terminal"); the card shows what it prints meanwhile, at most every
//! `sync_ms`. A command released while no tab shows it ends and goes; one
//! the user opened stays, as their own terminal, until they close it.
const std = @import("std");
const builtin = @import("builtin");
const terminal = @import("terminal");
const json = @import("../acp/json.zig");
const rpc = @import("../acp/rpc.zig");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const terms = @import("terms.zig");

const App = app_mod.App;
const Session = state.Session;
const Term = terms.Term;

/// What a card shows of a command at most this often while it prints.
pub const sync_ms = 150;
/// What `terminal/output` keeps when the agent sets no limit, and what a
/// card shows at most.
const default_limit = 1 << 20;
/// The size an agent's terminal starts at, before a tab sizes it.
const cols = 120;
const rows = 32;

/// A request's id, kept to answer it later.
const Id = union(enum) {
    int: i64,
    str: []u8,

    fn of(gpa: std.mem.Allocator, v: json.Value) ?Id {
        return switch (v) {
            .integer => |n| .{ .int = n },
            .string => |s| .{ .str = gpa.dupe(u8, s) catch return null },
            else => null,
        };
    }

    fn value(id: Id) json.Value {
        return switch (id) {
            .int => |n| .{ .integer = n },
            .str => |s| .{ .string = s },
        };
    }

    fn free(id: Id, gpa: std.mem.Allocator) void {
        if (id == .str) gpa.free(id.str);
    }
};

/// What an agent's command owes it.
pub const Agent = struct {
    /// Its `terminalId`.
    id: []u8,
    /// The session (`Session.key`) and the connection that asked: a
    /// connection gone or replaced is owed nothing.
    session: u64,
    conn: *rpc.Conn,
    /// The call whose card shows it (`toolCallId`), once a card names it.
    tool: ?[]u8 = null,
    /// What the command was, for its tab.
    command: []u8,
    limit: usize,
    /// `terminal/wait_for_exit`s not answered yet.
    waits: std.ArrayList(Id) = .empty,
    /// The agent let it go: nothing more is asked of it.
    released: bool = false,
    /// Printed since the card last showed it.
    dirty: bool = false,
    synced_at: i64 = 0,

    pub fn destroy(g: *Agent, gpa: std.mem.Allocator) void {
        for (g.waits.items) |w| w.free(gpa);
        g.waits.deinit(gpa);
        gpa.free(g.id);
        if (g.tool) |t| gpa.free(t);
        gpa.free(g.command);
        gpa.destroy(g);
    }
};

/// Whether agents are told the client has terminals: Ghostty's library is
/// at hand (its lookup only checks a few paths).
pub fn available(a: *App) bool {
    terminal.library.load(a.gpa, a.io) catch return false;
    if (a.terms.library == .unknown or a.terms.library == .missing) a.terms.library = .ready;
    return true;
}

/// Answers `terminal/*` from `s`'s agent; false for another method.
pub fn request(a: *App, s: *Session, conn: *rpc.Conn, id: json.Value, method: []const u8, params: ?json.Value) bool {
    const eq = std.mem.eql;
    if (!std.mem.startsWith(u8, method, "terminal/")) return false;
    if (eq(u8, method, "terminal/create")) {
        create(a, s, conn, id, params);
        return true;
    }
    const tid = json.str(params, "terminalId") orelse {
        conn.respondError(id, -32602, "terminalId is missing");
        return true;
    };
    const x = find(a, conn, tid) orelse {
        conn.respondError(id, -32602, "No such terminal");
        return true;
    };
    const g = x.agent.?;
    if (eq(u8, method, "terminal/output")) {
        const text = x.term.text(a.gpa);
        defer a.gpa.free(text);
        const out = tail(text, g.limit);
        if (x.term.exitCode()) |code|
            conn.respond(id, .{ .output = out, .truncated = out.len < text.len, .exitStatus = .{ .exitCode = code, .signal = null } })
        else
            conn.respond(id, .{ .output = out, .truncated = out.len < text.len });
    } else if (eq(u8, method, "terminal/wait_for_exit")) {
        if (x.term.exitCode()) |code| {
            conn.respond(id, .{ .exitCode = code, .signal = null });
        } else if (Id.of(a.gpa, id)) |w| {
            g.waits.append(a.gpa, w) catch w.free(a.gpa);
        }
    } else if (eq(u8, method, "terminal/kill")) {
        x.term.kill();
        conn.respond(id, .{});
    } else if (eq(u8, method, "terminal/release")) {
        release(a, x);
        conn.respond(id, .{});
    } else conn.respondError(id, -32601, "Method not found");
    return true;
}

/// Runs the command `params` names, in a terminal of its own.
fn create(a: *App, s: *Session, conn: *rpc.Conn, id: json.Value, params: ?json.Value) void {
    const command = json.str(params, "command") orelse return conn.respondError(id, -32602, "command is missing");
    var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    // A command with no arguments is a command line, as agents send it
    // ("npm test -- --watch=false"): the shell runs it, as Zed's does.
    var argv: std.ArrayList([]const u8) = .empty;
    const args = json.array(params, "args");
    if (args.len == 0) {
        argv.appendSlice(ar, shellFor(command)) catch return;
    } else {
        argv.append(ar, command) catch return;
        for (args) |v| if (v == .string) argv.append(ar, v.string) catch return;
    }
    // A pager would wait for keys no one presses (git log, man): the
    // output goes straight through.
    var env: std.ArrayList([]const u8) = .empty;
    env.appendSlice(ar, &.{ "PAGER=cat", "GIT_PAGER=cat", "GH_PAGER=cat" }) catch return;
    for (json.array(params, "env")) |v| {
        const name = json.str(v, "name") orelse continue;
        env.append(ar, std.fmt.allocPrint(ar, "{s}={s}", .{ name, json.strOr(v, "value", "") }) catch continue) catch {};
    }
    const cwd = json.str(params, "cwd") orelse s.cwd orelse if (a.workspace()) |w| w.path else null;
    const limit: usize = if (json.int(params, "outputByteLimit")) |n| @intCast(@max(1, n)) else default_limit;

    const g = a.gpa.create(Agent) catch return conn.respondError(id, -32603, "Out of memory");
    g.* = .{ .id = &.{}, .session = s.key, .conn = conn, .command = &.{}, .limit = limit };
    g.id = std.fmt.allocPrint(a.gpa, "term-{d}", .{a.newKey()}) catch &.{};
    g.command = a.gpa.dupe(u8, command) catch &.{};
    if (g.id.len == 0) {
        g.destroy(a.gpa);
        return conn.respondError(id, -32603, "Out of memory");
    }
    const dir = a.gpa.dupe(u8, cwd orelse ".") catch return {
        g.destroy(a.gpa);
        conn.respondError(id, -32603, "Out of memory");
    };
    const t = terminal.Terminal.create(a.gpa, a.io, .{
        .command = argv.items,
        .dir = dir,
        .env = env.items,
        .theme = terms.light_theme,
        .dark_theme = terms.dark_theme,
        .font_size = 13,
        // Its text is the command's output, read by the agent.
        .note_exit = false,
        .on_event = .{ .ctx = a, .func = terms.onEvent },
    }) catch |err| {
        a.gpa.free(dir);
        g.destroy(a.gpa);
        return conn.respondError(id, -32603, if (err == error.GhosttyMissing) "Terminals are unavailable: Ghostty's library is missing" else @errorName(err));
    };
    const x = a.gpa.create(Term) catch {
        t.destroy();
        a.gpa.free(dir);
        g.destroy(a.gpa);
        return conn.respondError(id, -32603, "Out of memory");
    };
    x.* = .{ .term = t, .dir = dir, .folder = a.gpa.dupe(u8, std.fs.path.basename(dir)) catch &.{}, .agent = g };
    a.terms.agents.append(a.gpa, x) catch {
        x.destroy(a.gpa);
        return conn.respondError(id, -32603, "Out of memory");
    };
    // Started now, at a size of its own: no tab sizes it yet. The command
    // line, kept by the terminal until then, is read here.
    t.resize(cols, rows, 8, 17);
    conn.respond(id, .{ .terminalId = g.id });
}

/// The shell that runs a command line: the user's on Linux and macOS,
/// PowerShell on Windows.
fn shellFor(command: []const u8) []const []const u8 {
    const S = struct {
        var argv: [4][]const u8 = undefined;
    };
    if (builtin.os.tag == .windows) {
        S.argv = .{ "powershell.exe", "-NoProfile", "-Command", command };
        return S.argv[0..4];
    }
    const sh: []const u8 = if (std.c.getenv("SHELL")) |p| std.mem.span(p) else "/bin/sh";
    S.argv = .{ sh, "-c", command, "" };
    return S.argv[0..3];
}

/// The last `limit` bytes of `text`, from a character's start.
fn tail(text: []const u8, limit: usize) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, " \n");
    if (trimmed.len <= limit) return trimmed;
    var at = trimmed.len - limit;
    while (at < trimmed.len and trimmed[at] & 0xc0 == 0x80) at += 1;
    return trimmed[at..];
}

/// The agent's command `tid`, asked by `conn`.
fn find(a: *App, conn: *rpc.Conn, tid: []const u8) ?*Term {
    for ([_][]*Term{ a.terms.agents.items, a.terms.list.items }) |list| for (list) |x| {
        const g = x.agent orelse continue;
        if (g.conn == conn and !g.released and std.mem.eql(u8, g.id, tid)) return x;
    };
    return null;
}

/// The command `tid` of `s`'s agent, which a card names.
pub fn ofTool(a: *App, s: *const Session, tool: []const u8) ?*Term {
    for ([_][]*Term{ a.terms.agents.items, a.terms.list.items }) |list| for (list) |x| {
        const g = x.agent orelse continue;
        if (g.session != s.key) continue;
        if (g.tool) |t| if (std.mem.eql(u8, t, tool)) return x;
    };
    return null;
}

/// Ties the agent's command `tid` to the card of call `tool`, which shows
/// what it printed so far.
pub fn bind(a: *App, s: *Session, tid: []const u8, tool: []const u8) void {
    for ([_][]*Term{ a.terms.agents.items, a.terms.list.items }) |list| for (list) |x| {
        const g = x.agent orelse continue;
        if (g.session != s.key or !std.mem.eql(u8, g.id, tid)) continue;
        if (g.tool) |old| {
            if (std.mem.eql(u8, old, tool)) return;
            a.gpa.free(old);
        }
        g.tool = a.gpa.dupe(u8, tool) catch null;
        sync(a, x);
        return;
    };
}

/// An agent's command's event (terms.onEvent sends them here).
pub fn onEvent(a: *App, x: *Term, ev: terminal.Event) void {
    const g = x.agent orelse return;
    switch (ev) {
        .output => {
            g.dirty = true;
            if (a.now() - g.synced_at >= sync_ms) sync(a, x) else later(a);
        },
        .exit => {
            sync(a, x);
            const code = x.term.exitCode() orelse -1;
            if (owner(a, g)) |s| {
                for (g.waits.items) |w| s.conn.?.respond(w.value(), .{ .exitCode = code, .signal = null });
            }
            for (g.waits.items) |w| w.free(a.gpa);
            g.waits.clearRetainingCapacity();
        },
        else => {},
    }
}

/// The session that asked for `g`, while the connection that asked is its.
fn owner(a: *App, g: *const Agent) ?*Session {
    const s = a.byKey(g.session) orelse return null;
    if (s.conn != g.conn) return null;
    return s;
}

/// Shows in `x`'s card what its command printed so far.
pub fn sync(a: *App, x: *Term) void {
    const g = x.agent orelse return;
    g.dirty = false;
    g.synced_at = a.now();
    const tool = g.tool orelse return;
    const s = a.byKey(g.session) orelse return;
    const text = x.term.text(a.gpa);
    defer a.gpa.free(text);
    s.target().apply(.{ .tool_change = .{ .id = tool, .term = .{ .data = tail(text, @min(g.limit, default_limit)), .append = false } } }, a.now());
    if (x.term.exitCode()) |code| s.target().apply(.{ .tool_change = .{ .id = tool, .exit = code } }, a.now());
    if (a.active == s or a.beside == s) a.redraw();
}

var later_queued = false;

/// Shows what printed since, a moment later: a card keeps up with a
/// command without its text taken at every batch.
fn later(a: *App) void {
    if (later_queued or a.window == null) return;
    later_queued = true;
    const myzig = @import("myzig");
    myzig.App.after(sync_ms, a, struct {
        fn run(ctx: ?*anyopaque) callconv(.c) void {
            later_queued = false;
            const app: *App = @ptrCast(@alignCast(ctx.?));
            syncAll(app);
        }
    }.run);
}

/// Shows in their cards what the agents' commands printed since.
pub fn syncAll(a: *App) void {
    for ([_][]*Term{ a.terms.agents.items, a.terms.list.items }) |list| for (list) |x| {
        if (x.agent) |g| if (g.dirty) sync(a, x);
    };
}

/// The agent let `x` go: it ends, unless the user opened it in a tab,
/// where it stays theirs until they close it.
fn release(a: *App, x: *Term) void {
    const g = x.agent.?;
    sync(a, x);
    g.released = true;
    for (g.waits.items) |w| w.free(a.gpa);
    g.waits.clearRetainingCapacity();
    for (a.terms.agents.items, 0..) |y, i| if (y == x) {
        _ = a.terms.agents.orderedRemove(i);
        x.destroy(a.gpa);
        return;
    };
}

/// Opens the agent's command `x` in a tab of the panel: the user sees it
/// as a terminal shows it, and can type into it.
pub fn show(a: *App, x: *Term) void {
    const s = &a.terms;
    for (s.list.items, 0..) |y, i| if (y == x) {
        s.open = true;
        terms.select(a, i);
        return;
    };
    for (s.agents.items, 0..) |y, i| if (y == x) {
        s.list.append(a.gpa, x) catch return;
        _ = s.agents.orderedRemove(i);
        if (x.title.len == 0) x.title = a.gpa.dupe(u8, x.agent.?.command) catch &.{};
        s.open = true;
        terms.select(a, s.list.items.len - 1);
        return;
    };
}

/// Whether a command of `s`'s agent still runs.
pub fn running(a: *App, s: *const Session) bool {
    for ([_][]*Term{ a.terms.agents.items, a.terms.list.items }) |list| for (list) |x| {
        const g = x.agent orelse continue;
        if (g.session == s.key and !g.released and !x.exited) return true;
    };
    return false;
}

/// `s`'s agent stopped, or its connection went: its commands no tab shows
/// end, and those in tabs are owed nothing more.
pub fn gone(a: *App, s: *const Session) void {
    var i: usize = 0;
    while (i < a.terms.agents.items.len) {
        const x = a.terms.agents.items[i];
        if (x.agent.?.session == s.key) {
            _ = a.terms.agents.orderedRemove(i);
            x.destroy(a.gpa);
        } else i += 1;
    }
    for (a.terms.list.items) |x| if (x.agent) |g| if (g.session == s.key) {
        g.released = true;
        for (g.waits.items) |w| w.free(a.gpa);
        g.waits.clearRetainingCapacity();
    };
}
