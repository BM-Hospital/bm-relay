//! The app's own MCP server, on 127.0.0.1 only: what a lead agent calls
//! to hand work to the other agents on this computer. Each call is read
//! here, off the main thread, and answered on it (`Handler`), where the
//! sessions are; a call that is not answered yet (`wait`) is asked again
//! a second later, so the main thread never blocks.
//!
//! Two ways in: HTTP straight to it, for agents that take an MCP server by
//! URL; and `bm-relay --mcp-bridge <port>`, a line of JSON-RPC in on stdin
//! and out on stdout, for those that only start one (`bridge`).
const std = @import("std");
const mainthread = @import("mainthread");
const Io = std.Io;
const net = Io.net;

/// A request, from its connection's thread to the main thread and back.
pub const Call = struct {
    gpa: std.mem.Allocator,
    /// The bearer token it came with: which session asks.
    token: []u8,
    body: []u8,
    /// What the main thread answers: JSON, empty for a notification.
    reply: []u8 = &.{},
    status: u16 = 200,
    /// Not answered yet: asked again a second later (a `wait`).
    again: bool = false,
    /// How many times it was asked: a `wait` gives up after so many.
    asked: u32 = 0,
    done: Io.Event = .unset,
    server: *Server,

    pub fn answer(c: *Call, status: u16, reply: []u8) void {
        c.status = status;
        c.reply = reply;
        c.again = false;
        c.done.set(c.server.io);
    }

    pub fn later(c: *Call) void {
        c.again = true;
        c.done.set(c.server.io);
    }
};

pub const Handler = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, call: *Call) void,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    listener: net.Server,
    port: u16,
    handler: Handler,
    stopped: std.atomic.Value(bool) = .init(false),
    /// Connections still served: `stop` waits for them.
    open: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    /// Listens on a free port of 127.0.0.1.
    pub fn start(gpa: std.mem.Allocator, io: Io, handler: Handler) !*Server {
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        var addr = try net.IpAddress.parse("127.0.0.1", 0);
        const listener = try addr.listen(io, .{ .reuse_address = true });
        s.* = .{ .gpa = gpa, .io = io, .listener = listener, .port = listener.socket.address.getPort(), .handler = handler };
        mainthread.init() catch {};
        s.thread = try std.Thread.spawn(.{}, acceptLoop, .{s});
        return s;
    }

    /// Stops listening; waits a little for the calls still served.
    pub fn stop(s: *Server) void {
        s.stopped.store(true, .release);
        // A connection of its own wakes the accept it waits in.
        if (net.IpAddress.parse("127.0.0.1", s.port)) |addr| {
            if (addr.connect(s.io, .{ .mode = .stream })) |x| x.close(s.io) else |_| {}
        } else |_| {}
        if (s.thread) |th| th.join();
        var waited: u32 = 0;
        while (s.open.load(.acquire) > 0 and waited < 150) : (waited += 1) s.io.sleep(.fromMilliseconds(20), .awake) catch break;
        s.listener.deinit(s.io);
        if (s.open.load(.acquire) == 0) s.gpa.destroy(s);
    }

    fn acceptLoop(s: *Server) void {
        while (!s.stopped.load(.acquire)) {
            const stream = s.listener.accept(s.io) catch {
                if (s.stopped.load(.acquire)) return;
                s.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (s.stopped.load(.acquire)) {
                stream.close(s.io);
                return;
            }
            _ = s.open.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{ .stack_size = 1 << 20 }, serve, .{ s, stream }) catch {
                _ = s.open.fetchSub(1, .acq_rel);
                stream.close(s.io);
                continue;
            };
            th.detach();
        }
    }

    fn serve(s: *Server, stream: net.Stream) void {
        defer _ = s.open.fetchSub(1, .acq_rel);
        defer stream.close(s.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [4 * 1024]u8 = undefined;
        var r = stream.reader(s.io, &rbuf);
        var w = stream.writer(s.io, &wbuf);
        const head = readHead(&r.interface) orelse return;
        if (!head.post) {
            // No stream of the server's own (GET), nor sessions to end (DELETE).
            return respond(&w.interface, 405, "");
        }
        if (head.length > 8 << 20) return respond(&w.interface, 413, "");
        const body = r.interface.readAlloc(s.gpa, head.length) catch return;
        const call = s.gpa.create(Call) catch {
            s.gpa.free(body);
            return;
        };
        call.* = .{ .gpa = s.gpa, .token = s.gpa.dupe(u8, head.token()) catch &.{}, .body = body, .server = s };
        defer {
            s.gpa.free(call.token);
            s.gpa.free(call.body);
            s.gpa.free(call.reply);
            s.gpa.destroy(call);
        }
        while (true) {
            call.done = .unset;
            call.asked += 1;
            if (!mainthread.post(call, back)) s.handler.func(s.handler.ctx, call);
            // The main thread answers in a moment; at the app's end, never.
            while (true) {
                call.done.waitTimeout(s.io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }) catch {
                    if (s.stopped.load(.acquire)) return respond(&w.interface, 503, "");
                    continue;
                };
                break;
            }
            if (!call.again) break;
            s.io.sleep(.fromSeconds(1), .awake) catch return;
            if (s.stopped.load(.acquire)) return respond(&w.interface, 503, "");
        }
        respond(&w.interface, call.status, call.reply);
    }

    fn back(ctx: ?*anyopaque) callconv(.c) void {
        const call: *Call = @ptrCast(@alignCast(ctx.?));
        call.server.handler.func(call.server.handler.ctx, call);
    }
};

const Head = struct {
    post: bool = false,
    length: usize = 0,
    token_buf: [256]u8 = undefined,
    token_len: usize = 0,

    fn token(h: *const Head) []const u8 {
        return h.token_buf[0..h.token_len];
    }
};

/// The request line and the headers it needs: each line taken apart as
/// it is read, before a later read moves the buffer.
fn readHead(r: *Io.Reader) ?Head {
    var h: Head = .{};
    var first = true;
    while (true) {
        const raw = r.takeDelimiterInclusive('\n') catch return null;
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (line.len == 0) break;
        if (first) {
            first = false;
            h.post = std.mem.startsWith(u8, line, "POST ");
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        var tok: ?[]const u8 = null;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            h.length = std.fmt.parseInt(usize, value, 10) catch 0;
        } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
            if (value.len > 7 and std.ascii.eqlIgnoreCase(value[0..7], "bearer ")) tok = std.mem.trim(u8, value[7..], " ");
        }
        if (tok) |x| {
            h.token_len = @min(x.len, h.token_buf.len);
            @memcpy(h.token_buf[0..h.token_len], x[0..h.token_len]);
        }
    }
    if (first) return null;
    return h;
}

fn respond(w: *Io.Writer, status: u16, body: []const u8) void {
    const why = switch (status) {
        200 => "OK",
        202 => "Accepted",
        401 => "Unauthorized",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        503 => "Service Unavailable",
        else => "Error",
    };
    const code = if (status == 200 and body.len == 0) 202 else status;
    w.print("HTTP/1.1 {d} {s}\r\n", .{ code, if (code == 202) "Accepted" else why }) catch return;
    if (body.len > 0) w.writeAll("Content-Type: application/json\r\n") catch return;
    w.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
    w.writeAll(body) catch return;
    w.flush() catch {};
}

// ---------------------------------------------------------------------------
// The bridge: `bm-relay --mcp-bridge <port>`, an MCP server on stdio that
// passes each line on to the app's, with the token in BM_RELAY_TOKEN.

const Bridge = struct {
    gpa: std.mem.Allocator,
    io: Io,
    port: u16,
    token: []const u8,
    out: Io.File,
    lock: Io.Mutex = .init,
    busy: std.atomic.Value(u32) = .init(0),
};

/// Runs the bridge until stdin ends; each request in a thread of its own,
/// so a long `wait` holds no other call up.
pub fn bridge(gpa: std.mem.Allocator, io: Io, port_text: []const u8, token: []const u8) void {
    const port = std.fmt.parseInt(u16, port_text, 10) catch return;
    var b: Bridge = .{ .gpa = gpa, .io = io, .port = port, .token = token, .out = Io.File.stdout() };
    var buf: [64 * 1024]u8 = undefined;
    var in = Io.File.stdin().reader(io, &buf);
    while (true) {
        const raw = in.interface.takeDelimiter('\n') catch break orelse break;
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0) continue;
        const own = gpa.dupe(u8, line) catch continue;
        _ = b.busy.fetchAdd(1, .acq_rel);
        const th = std.Thread.spawn(.{ .stack_size = 1 << 20 }, pass, .{ &b, own }) catch {
            pass(&b, own);
            continue;
        };
        th.detach();
    }
    // Stdin ended: the agent is done with it. Calls under way finish first.
    var waited: u32 = 0;
    while (b.busy.load(.acquire) > 0 and waited < 100) : (waited += 1) io.sleep(.fromMilliseconds(20), .awake) catch break;
}

fn pass(b: *Bridge, line: []u8) void {
    defer _ = b.busy.fetchSub(1, .acq_rel);
    defer b.gpa.free(line);
    const reply = post(b.gpa, b.io, b.port, b.token, line) orelse return;
    defer b.gpa.free(reply);
    const body = std.mem.trim(u8, reply, " \r\n");
    if (body.len == 0) return;
    b.lock.lockUncancelable(b.io);
    defer b.lock.unlock(b.io);
    var wbuf: [4096]u8 = undefined;
    var w = b.out.writer(b.io, &wbuf);
    w.interface.writeAll(body) catch return;
    w.interface.writeAll("\n") catch return;
    w.interface.flush() catch {};
}

/// POSTs `body` to the app's server; the body of its answer, in `gpa`'s memory.
pub fn post(gpa: std.mem.Allocator, io: Io, port: u16, token: []const u8, body: []const u8) ?[]u8 {
    var addr = net.IpAddress.parse("127.0.0.1", port) catch return null;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return null;
    defer stream.close(io);
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.print("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ token, body.len }) catch return null;
    w.interface.writeAll(body) catch return null;
    w.interface.flush() catch return null;
    var rbuf: [16 * 1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    const all = r.interface.allocRemaining(gpa, .limited(16 << 20)) catch return null;
    defer gpa.free(all);
    const at = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return null;
    return gpa.dupe(u8, all[at + 4 ..]) catch null;
}

test "a call over HTTP is answered by the handler, a wait asked again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const H = struct {
        fn handle(_: *anyopaque, call: *Call) void {
            if (std.mem.indexOf(u8, call.body, "wait") != null and call.asked < 2) return call.later();
            if (!std.mem.eql(u8, call.token, "secret")) return call.answer(401, &.{});
            const out = std.fmt.allocPrint(call.gpa, "{{\"echo\":{s},\"asked\":{d}}}", .{ call.body, call.asked }) catch return call.answer(500, &.{});
            call.answer(200, out);
        }
    };
    const Client = struct {
        port: u16,
        got: [3]?[]u8 = .{ null, null, null },
        done: std.atomic.Value(bool) = .init(false),
        fn run(c: *@This()) void {
            c.got[0] = post(std.testing.allocator, std.testing.io, c.port, "secret", "{\"id\":1}");
            c.got[1] = post(std.testing.allocator, std.testing.io, c.port, "secret", "\"wait\"");
            c.got[2] = post(std.testing.allocator, std.testing.io, c.port, "nope", "{}");
            c.done.store(true, .release);
            // The main thread waits for work: some, to see it is done.
            _ = mainthread.post(null, nothing);
        }
        fn nothing(_: ?*anyopaque) callconv(.c) void {}
    };
    var dummy: u8 = 0;
    const s = try Server.start(gpa, io, .{ .ctx = &dummy, .func = H.handle });
    defer s.stop();
    // Calls are answered on this thread, as the app's are on its main one.
    var client: Client = .{ .port = s.port };
    const th = try std.Thread.spawn(.{}, Client.run, .{&client});
    mainthread.runUntil(&client.done);
    th.join();
    defer for (client.got) |g| if (g) |x| gpa.free(x);
    try std.testing.expectEqualStrings("{\"echo\":{\"id\":1},\"asked\":1}", client.got[0].?);
    try std.testing.expectEqualStrings("{\"echo\":\"wait\",\"asked\":2}", client.got[1].?);
    try std.testing.expectEqualStrings("", client.got[2].?);
}
