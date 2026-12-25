//! JSON-RPC 2.0 over an agent's standard input and output, one message per
//! line, as ACP speaks it. A thread reads the agent's output, parses each
//! line there (a tool's output of megabytes, a session's history replayed,
//! parse off the window's thread) and hands the message to the main
//! thread, where everything else happens: requests are written there,
//! replies call back there, and the agent's own messages reach the handler
//! there. Nothing polls and nothing is shared between threads but the
//! messages handed over and the tail of the agent's errors.
const std = @import("std");
const Io = std.Io;
const mainthread = @import("mainthread");
const json = @import("json.zig");
const proc = @import("proc.zig");

pub const Value = json.Value;

/// What a request got back. `gone` means the connection closed first:
/// the callback frees what it holds and does nothing else.
pub const Reply = union(enum) {
    ok: Value,
    err: []const u8,
    gone,
};

pub const Callback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, conn: *Conn, reply: Reply) void,
};

/// A message the agent sent of its own accord: a notification, or a
/// request when `id` is set (answer it with `respond` or `respondError`).
pub const Incoming = struct {
    method: []const u8,
    params: ?Value,
    id: ?Value,
};

pub const Handler = struct {
    ctx: *anyopaque,
    message: *const fn (ctx: *anyopaque, conn: *Conn, msg: Incoming) void,
    /// The agent's output ended without `stop`: it exited or crashed.
    exited: *const fn (ctx: *anyopaque, conn: *Conn, why: []const u8) void,
};

pub const Conn = struct {
    gpa: std.mem.Allocator,
    io: Io,
    p: proc.Proc,
    handler: Handler,
    pending: std.AutoHashMapUnmanaged(i64, Callback) = .empty,
    next_id: i64 = 0,
    /// The main thread's, the output reader's and the error reader's.
    refs: std.atomic.Value(u32) = .init(3),
    stopped: bool = false,
    /// The last of what the agent wrote to its standard error.
    err_lock: Io.Mutex = .init,
    err_tail: [2048]u8 = undefined,
    err_len: usize = 0,
    /// Anything the app hangs on the connection (its session, say).
    user: ?*anyopaque = null,

    pub fn start(gpa: std.mem.Allocator, io: Io, opts: proc.Options, handler: Handler) !*Conn {
        mainthread.init() catch {};
        const c = try gpa.create(Conn);
        errdefer gpa.destroy(c);
        c.* = .{ .gpa = gpa, .io = io, .p = try proc.spawn(io, opts), .handler = handler };
        _ = live.fetchAdd(1, .acq_rel);
        errdefer _ = live.fetchSub(1, .acq_rel);
        const out = std.Thread.spawn(.{ .stack_size = 1 << 20 }, readLoop, .{c}) catch |e| {
            c.p.kill(io);
            c.p.stdout.close(io);
            if (c.p.stderr) |f| f.close(io);
            return e;
        };
        out.detach();
        if (c.p.stderr) |f| {
            c.p.stderr = null;
            // As big as the reader's: glibc refuses a smaller stack than a
            // thread's TLS needs (EINVAL, which Zig takes for a bug).
            if (std.Thread.spawn(.{ .stack_size = 1 << 20 }, errLoop, .{ c, f })) |t| t.detach() else |_| {
                f.close(io);
                _ = c.refs.fetchSub(1, .acq_rel);
            }
        } else _ = c.refs.fetchSub(1, .acq_rel);
        return c;
    }

    /// Ends the agent. Callbacks still waiting get `gone`, now; the
    /// handler hears nothing more. Main thread.
    pub fn stop(c: *Conn) void {
        if (c.stopped) return;
        c.stopped = true;
        c.p.kill(c.io);
        c.failPending();
        c.release();
    }

    /// What the agent last wrote to its standard error, trimmed.
    pub fn errors(c: *Conn, buf: []u8) []const u8 {
        c.err_lock.lockUncancelable(c.io);
        defer c.err_lock.unlock(c.io);
        const n = @min(buf.len, c.err_len);
        @memcpy(buf[0..n], c.err_tail[c.err_len - n .. c.err_len]);
        return std.mem.trim(u8, buf[0..n], " \r\n\t");
    }

    pub fn request(c: *Conn, method: []const u8, params: anytype, cb: Callback) void {
        if (c.stopped) return cb.func(cb.ctx, c, .gone);
        const id = c.next_id;
        c.next_id += 1;
        c.pending.put(c.gpa, id, cb) catch return cb.func(cb.ctx, c, .{ .err = "Out of memory" });
        c.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }) catch {
            _ = c.pending.remove(id);
            cb.func(cb.ctx, c, .{ .err = "The agent is not reading its input" });
        };
    }

    pub fn notify(c: *Conn, method: []const u8, params: anytype) void {
        c.send(.{ .jsonrpc = "2.0", .method = method, .params = params }) catch {};
    }

    pub fn respond(c: *Conn, id: Value, result: anytype) void {
        c.send(.{ .jsonrpc = "2.0", .id = id, .result = result }) catch {};
    }

    pub fn respondError(c: *Conn, id: Value, code: i64, message: []const u8) void {
        c.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } }) catch {};
    }

    fn send(c: *Conn, msg: anytype) !void {
        const stdin = c.p.stdin orelse return error.Closed;
        var line: Io.Writer.Allocating = .init(c.gpa);
        defer line.deinit();
        try std.json.Stringify.value(msg, .{ .emit_null_optional_fields = false }, &line.writer);
        try line.writer.writeByte('\n');
        try stdin.writeStreamingAll(c.io, line.written());
    }

    fn failPending(c: *Conn) void {
        var it = c.pending.iterator();
        var cbs: std.ArrayList(Callback) = .empty;
        defer cbs.deinit(c.gpa);
        while (it.next()) |e| cbs.append(c.gpa, e.value_ptr.*) catch {};
        c.pending.clearRetainingCapacity();
        for (cbs.items) |cb| cb.func(cb.ctx, c, .gone);
    }

    fn release(c: *Conn) void {
        if (c.refs.fetchSub(1, .acq_rel) != 1) return;
        c.pending.deinit(c.gpa);
        c.gpa.destroy(c);
        _ = live.fetchSub(1, .acq_rel);
    }

    /// One message from the agent, parsed, on the main thread; `a` holds it.
    fn handleMessage(c: *Conn, a: std.mem.Allocator, msg: Value) void {
        if (c.stopped) return;
        const method = json.str(msg, "method");
        const id = json.get(msg, "id");
        if (method == null) {
            const n = if (id) |v| (if (v == .integer) v.integer else return) else return;
            const cb = (c.pending.fetchRemove(n) orelse return).value;
            if (json.get(msg, "error")) |e| {
                const text = innerMessage(a, json.str(e, "message") orelse "The request failed");
                const data = json.get(e, "data");
                const detail = if (data) |d| (if (d == .string) d.string else json.stringify(a, d) catch "") else "";
                const why = if (detail.len > 0 and !std.mem.eql(u8, detail, text)) std.fmt.allocPrint(a, "{s}: {s}", .{ text, detail }) catch text else text;
                cb.func(cb.ctx, c, .{ .err = why });
            } else cb.func(cb.ctx, c, .{ .ok = json.get(msg, "result") orelse .null });
            return;
        }
        c.handler.message(c.handler.ctx, c, .{ .method = method.?, .params = json.get(msg, "params"), .id = id });
    }

    fn handleEnd(c: *Conn) void {
        if (!c.stopped) {
            c.stopped = true;
            if (c.p.stdin) |f| f.close(c.io);
            c.p.stdin = null;
            c.failPending();
            var buf: [600]u8 = undefined;
            const tail = c.errors(&buf);
            c.handler.exited(c.handler.ctx, c, if (tail.len > 0) tail else "The agent exited");
            c.p.kill(c.io);
            c.release();
        }
        c.release();
    }
};

/// Agents pass on their provider's errors as JSON inside the message,
/// sometimes JSON inside that: the words are in the innermost "message".
pub fn innerMessage(a: std.mem.Allocator, text: []const u8) []const u8 {
    var cur = text;
    var depth: usize = 0;
    while (depth < 4) : (depth += 1) {
        const at = std.mem.indexOfScalar(u8, cur, '{') orelse return cur;
        const v = std.json.parseFromSliceLeaky(Value, a, cur[at..], .{}) catch return cur;
        cur = json.str(json.get(v, "error"), "message") orelse json.str(v, "message") orelse return cur;
    }
    return cur;
}

test "an error's words, from the JSON around them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const raw = "Internal error: {\"message\":\"{\\\"type\\\":\\\"error\\\",\\\"status\\\":400,\\\"error\\\":{\\\"type\\\":\\\"invalid_request_error\\\",\\\"message\\\":\\\"The model is not supported.\\\"}}\",\"codex_error_info\":\"other\"}";
    try std.testing.expectEqualStrings("The model is not supported.", innerMessage(arena.allocator(), raw));
    try std.testing.expectEqualStrings("plain words", innerMessage(arena.allocator(), "plain words"));
}

const Line = struct {
    c: *Conn,
    /// The message, parsed on the reader's thread, and what holds it.
    arena: std.heap.ArenaAllocator,
    msg: Value,

    /// Parses `text` into a message to hand over: null when it is not a
    /// JSON object. Its strings are its own, not `text`'s.
    fn parse(c: *Conn, text: []const u8) ?*Line {
        const l = c.gpa.create(Line) catch return null;
        l.* = .{ .c = c, .arena = .init(c.gpa), .msg = .null };
        l.msg = std.json.parseFromSliceLeaky(Value, l.arena.allocator(), text, .{ .allocate = .alloc_always }) catch .null;
        if (l.msg != .object) {
            l.free();
            return null;
        }
        return l;
    }

    fn free(l: *Line) void {
        const gpa = l.c.gpa;
        l.arena.deinit();
        gpa.destroy(l);
    }

    fn run(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Line = @ptrCast(@alignCast(ctx.?));
        defer l.free();
        l.c.handleMessage(l.arena.allocator(), l.msg);
    }
};

fn ended(ctx: ?*anyopaque) callconv(.c) void {
    const c: *Conn = @ptrCast(@alignCast(ctx.?));
    c.handleEnd();
}

/// Connections not freed yet: their agents' ends are still to come.
var live: std.atomic.Value(u32) = .init(0);

/// At quitting, once every agent was stopped: runs the main thread's queue
/// until their connections are freed (their ends are handled there), or
/// `ms` went by. Main thread only.
pub fn settle(io: Io, ms: u32) void {
    if (live.load(.acquire) == 0) return;
    var done: std.atomic.Value(bool) = .init(false);
    const W = struct {
        fn wait(d: *std.atomic.Value(bool), wio: Io, limit: u32) void {
            var waited: u32 = 0;
            while (waited < limit and live.load(.acquire) > 0) : (waited += 10) wio.sleep(.fromMilliseconds(10), .awake) catch break;
            if (!mainthread.post(d, set)) d.store(true, .release);
        }
        fn set(ctx: ?*anyopaque) callconv(.c) void {
            const d: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            d.store(true, .release);
        }
    };
    const t = std.Thread.spawn(.{}, W.wait, .{ &done, io, ms }) catch return;
    mainthread.runUntil(&done);
    t.join();
}

fn readLoop(c: *Conn) void {
    readLines(c);
    c.p.stdout.close(c.io);
    // The last this thread does: once the end is handled, the connection
    // is freed, and at quitting (`settle`) the allocator may go too.
    if (!mainthread.post(c, ended)) _ = c.refs.fetchSub(1, .acq_rel);
}

/// Hands over the agent's lines until its output ends.
fn readLines(c: *Conn) void {
    var buf: [64 * 1024]u8 = undefined;
    var r = c.p.stdout.readerStreaming(c.io, &buf);
    var line: Io.Writer.Allocating = .init(c.gpa);
    defer line.deinit();
    while (true) {
        line.clearRetainingCapacity();
        _ = r.interface.streamDelimiter(&line.writer, '\n') catch return;
        r.interface.toss(1);
        const text = std.mem.trim(u8, line.written(), " \r\t");
        if (text.len == 0) continue;
        const l = Line.parse(c, text) orelse continue;
        if (!mainthread.post(l, Line.run)) l.free();
    }
}

fn errLoop(c: *Conn, f: Io.File) void {
    defer c.release();
    defer f.close(c.io);
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = f.readStreaming(c.io, &.{&buf}) catch break;
        if (n == 0) break;
        c.err_lock.lockUncancelable(c.io);
        defer c.err_lock.unlock(c.io);
        const room = c.err_tail.len;
        const take = @min(n, room);
        const chunk = buf[n - take .. n];
        if (c.err_len + take > room) {
            const keep = room - take;
            std.mem.copyForwards(u8, c.err_tail[0..keep], c.err_tail[c.err_len - keep .. c.err_len]);
            c.err_len = keep;
        }
        @memcpy(c.err_tail[c.err_len .. c.err_len + take], chunk);
        c.err_len += take;
    }
}

test "a line parsed off the main thread keeps its strings when the line is gone" {
    const gpa = std.testing.allocator;
    var c: Conn = undefined;
    c.gpa = gpa;
    var text = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"text\":\"xin chào\"}}".*;
    const l = Line.parse(&c, &text).?;
    defer l.free();
    @memset(&text, 'x');
    try std.testing.expectEqualStrings("session/update", json.str(l.msg, "method").?);
    try std.testing.expectEqualStrings("xin chào", json.str(json.get(l.msg, "params").?, "text").?);
    try std.testing.expect(Line.parse(&c, "[1,2]") == null);
    try std.testing.expect(Line.parse(&c, "not json") == null);
}

test "an agent's lines reach the handler parsed, all of them, in order" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const H = struct {
        seen: std.ArrayList(i64) = .empty,
        big: usize = 0,
        done: std.atomic.Value(bool) = .init(false),
        fn message(ctx: *anyopaque, _: *Conn, msg: Incoming) void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            const p = msg.params orelse return;
            if (json.get(p, "n")) |n| h.seen.append(std.testing.allocator, n.integer) catch {};
            if (json.str(p, "out")) |o| h.big = o.len;
        }
        fn exited(ctx: *anyopaque, _: *Conn, _: []const u8) void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            h.done.store(true, .release);
        }
    };
    var h: H = .{};
    defer h.seen.deinit(gpa);
    // 500 notifications, a line that isn't JSON, and one of 2 MB.
    const script =
        \\i=0; while [ $i -lt 500 ]; do printf '{"jsonrpc":"2.0","method":"m","params":{"n":%d}}\n' $i; i=$((i+1)); done
        \\echo 'not json'
        \\printf '{"jsonrpc":"2.0","method":"m","params":{"out":"'; head -c 2000000 /dev/zero | tr '\0' 'a'; printf '"}}\n'
    ;
    // Its end frees the connection: nothing to stop after.
    _ = try Conn.start(gpa, io, .{ .argv = &.{ "sh", "-c", script }, .cwd = "." }, .{ .ctx = &h, .message = H.message, .exited = H.exited });
    mainthread.runUntil(&h.done);
    settle(io, 1000);
    try std.testing.expectEqual(@as(usize, 500), h.seen.items.len);
    for (h.seen.items, 0..) |n, i| try std.testing.expectEqual(@as(i64, @intCast(i)), n);
    try std.testing.expectEqual(@as(usize, 2_000_000), h.big);
}
