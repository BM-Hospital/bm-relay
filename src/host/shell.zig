//! A command line the user wrote, run through the system's shell: a
//! folder's setup and check for its tasks. Blocks: call it off the main
//! thread.
const std = @import("std");
const Io = std.Io;

pub const Result = struct {
    ok: bool,
    /// Its exit code, when it exited.
    code: ?u8 = null,
    timed_out: bool = false,
    /// Why it could not start, or the end of what it printed.
    out: []const u8 = "",
    ms: i64 = 0,
};

const windows = @import("builtin").os.tag == .windows;
/// The variable the command is in, for cmd.exe.
const var_name = "BM_RELAY_CMD";

/// How much of the end of what it printed is kept.
pub const tail_max = 3000;

/// Runs `command` in `cwd`, for at most `seconds`; what it prints is in
/// `ar`.
pub fn run(ar: std.mem.Allocator, io: Io, cwd: []const u8, command: []const u8, env: ?*const std.process.Environ.Map, seconds: i64) Result {
    // Windows quotes each word of a command line its own way (a quote in
    // one becomes \"), which cmd.exe does not read: the command goes to it
    // in a variable, which it puts in the line as it is before reading it.
    var vars: ?std.process.Environ.Map = null;
    if (windows) if (env) |e| {
        vars = e.clone(ar) catch null;
        if (vars) |*m| m.put(var_name, command) catch {
            vars = null;
        };
    };
    const argv: []const []const u8 = if (!windows)
        &.{ "/bin/sh", "-c", command }
    else if (vars != null)
        &.{ "cmd.exe", "/d", "/s", "/c", "%" ++ var_name ++ "%" }
    else
        &.{ "cmd.exe", "/d", "/s", "/c", command };
    const t0 = Io.Clock.awake.now(io);
    const r = spawnRead(ar, io, cwd, argv, if (vars) |*m| m else env, seconds);
    const ms: i64 = @intCast(@divTrunc(t0.durationTo(Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms));
    const res = r catch |e| return .{
        .ok = false,
        .timed_out = e == error.Timeout,
        .out = switch (e) {
            error.Timeout => "",
            error.Stopped => "Stopped: the app was closing.",
            else => std.fmt.allocPrint(ar, "It could not run: {s}", .{@errorName(e)}) catch "",
        },
        .ms = ms,
    };
    const both = std.mem.concat(ar, u8, &.{ res.stdout, if (res.stdout.len > 0 and res.stderr.len > 0) "\n" else "", res.stderr }) catch res.stdout;
    const trimmed = std.mem.trim(u8, both, " \r\n\t");
    const code: ?u8 = switch (res.term) {
        .exited => |x| x,
        else => null,
    };
    return .{
        .ok = code == 0,
        .code = code,
        .out = if (trimmed.len > tail_max) trimmed[trimmed.len - tail_max ..] else trimmed,
        .ms = ms,
    };
}

/// Set as the app quits: every command running stops, and none starts.
var quitting: std.atomic.Value(bool) = .init(false);

/// Stops every command running, and what they started, at once: the app is
/// quitting, and would otherwise leave a test run or a server behind.
pub fn stopAll() void {
    quitting.store(true, .release);
}

/// Commands may run again (for tests).
fn resume_() void {
    quitting.store(false, .release);
}

const Ran = struct { term: std.process.Child.Term, stdout: []const u8, stderr: []const u8 };

/// As `std.process.run`, but in a process group of its own (not on
/// Windows): when it runs out of time or the app quits, what it started
/// goes with it (npm's node, a server left running), and what it leaves
/// behind as it exits goes too.
fn spawnRead(ar: std.mem.Allocator, io: Io, cwd: []const u8, argv: []const []const u8, env: ?*const std.process.Environ.Map, seconds: i64) !Ran {
    if (quitting.load(.acquire)) return error.Stopped;
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .create_no_window = true,
        .pgid = if (windows) null else 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const group: ?std.posix.pid_t = if (windows) null else child.id;
    defer {
        killGroup(group);
        child.kill(io);
    }
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(ar, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(seconds));
    // A look at `quitting` five times a second.
    while (true) {
        const slice = Io.Timeout{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(200) }) };
        mr.fill(64, slice) catch |e| switch (e) {
            error.EndOfStream => break,
            error.Timeout => {
                if (quitting.load(.acquire)) return error.Stopped;
                if (Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return error.Timeout;
                continue;
            },
            else => |x| return x,
        };
        if (mr.reader(0).buffered().len > 16 << 20 or mr.reader(1).buffered().len > 16 << 20) return error.StreamTooLong;
    }
    try mr.checkAnyError();
    const term = try child.wait(io);
    return .{ .term = term, .stdout = try mr.toOwnedSlice(0), .stderr = try mr.toOwnedSlice(1) };
}

/// Kills what is left of process group `group`, its leader done or not.
fn killGroup(group: ?std.posix.pid_t) void {
    if (windows) return;
    const g = group orelse return;
    if (g <= 0) return;
    std.posix.kill(-g, .KILL) catch {};
}

/// "passed in 4s", "failed (exit 1) in 9s", "timed out after 10m".
pub fn verdict(ar: std.mem.Allocator, r: Result) []const u8 {
    var buf: [32]u8 = undefined;
    const took = @import("../model/transcript.zig").duration(&buf, r.ms);
    if (r.timed_out) return std.fmt.allocPrint(ar, "timed out after {s}", .{took}) catch "timed out";
    if (r.ok) return std.fmt.allocPrint(ar, "passed in {s}", .{took}) catch "passed";
    if (r.code) |c| return std.fmt.allocPrint(ar, "failed (exit {d}) in {s}", .{ c, took }) catch "failed";
    return std.fmt.allocPrint(ar, "failed in {s}", .{took}) catch "failed";
}

test "a command's verdict, and the end of what it printed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const ok = run(ar, io, ".", "echo hi", null, 10);
    try std.testing.expect(ok.ok);
    try std.testing.expectEqualStrings("hi", ok.out);
    try std.testing.expect(std.mem.startsWith(u8, verdict(ar, ok), "passed in "));
    const bad = run(ar, io, ".", "echo nope >&2; exit 3", null, 10);
    try std.testing.expect(!bad.ok);
    try std.testing.expectEqual(@as(?u8, 3), bad.code);
    try std.testing.expectEqualStrings("nope", bad.out);
    try std.testing.expect(std.mem.startsWith(u8, verdict(ar, bad), "failed (exit 3) in "));
    const slow = run(ar, io, ".", "sleep 5", null, 1);
    try std.testing.expect(slow.timed_out and !slow.ok);
}

test "commands that go wrong: missing, hung with a child, very talkative, nowhere to run, waiting for input" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const io = std.testing.io;
    const missing = run(ar, io, ".", "no-such-command-here", null, 10);
    try std.testing.expect(!missing.ok);
    try std.testing.expectEqual(@as(?u8, 127), missing.code);
    // The shell waits on a child: the limit still holds.
    const hung = run(ar, io, ".", "sleep 4; echo late", null, 1);
    try std.testing.expect(hung.timed_out);
    try std.testing.expect(hung.ms < 2500);
    try std.testing.expectEqualStrings("timed out after 1s", verdict(ar, hung));
    // Only the end of a long output is kept.
    const talk = run(ar, io, ".", "i=0; while [ $i -lt 3000 ]; do echo line $i; i=$((i+1)); done; echo last", null, 20);
    try std.testing.expect(talk.ok);
    try std.testing.expect(talk.out.len <= tail_max);
    try std.testing.expect(std.mem.endsWith(u8, talk.out, "line 2999\nlast"));
    const nowhere = run(ar, io, "/no/such/folder/at/all", "true", null, 10);
    try std.testing.expect(!nowhere.ok and !nowhere.timed_out);
    try std.testing.expect(std.mem.startsWith(u8, nowhere.out, "It could not run: "));
    // Nothing to read: a prompt gets the end of its input, not a wait.
    const asks = run(ar, io, ".", "read x; echo got:$x", null, 5);
    try std.testing.expect(!asks.timed_out);
    try std.testing.expectEqualStrings("got:", asks.out);
}

/// Process `pid` is running (not gone, not a zombie). Linux only.
fn alive(pid: []const u8) bool {
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/proc/{s}/stat", .{std.mem.trim(u8, pid, " \r\n")}) catch return false;
    var data: [256]u8 = undefined;
    const got = std.Io.Dir.cwd().readFile(std.testing.io, path, &data) catch return false;
    const close = std.mem.lastIndexOfScalar(u8, got, ')') orelse return false;
    return got.len > close + 2 and got[close + 2] != 'Z';
}

fn waitGone(pid: []const u8) bool {
    for (0..50) |_| {
        if (!alive(pid)) return true;
        std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return false;
}

test "what a command started goes with it: when it runs out of time, and when it leaves it running" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", ar);
    var buf: [64]u8 = undefined;

    // npm running node, as a test run: out of time, both go.
    const hung = run(ar, io, dir, "sleep 30 & echo $! > child; wait", null, 1);
    try std.testing.expect(hung.timed_out);
    const child = try tmp.dir.readFile(io, "child", &buf);
    try std.testing.expect(waitGone(child));

    // A server started and left behind: it goes once the command is done.
    const left = run(ar, io, dir, "sleep 30 >/dev/null 2>&1 & echo $! > server; echo up", null, 10);
    try std.testing.expect(left.ok);
    try std.testing.expectEqualStrings("up", left.out);
    try std.testing.expect(left.ms < 2000);
    const server = try tmp.dir.readFile(io, "server", &buf);
    try std.testing.expect(waitGone(server));
}

test "the app quitting stops a command running, and what it started" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", ar);
    defer resume_();
    const T = struct {
        fn quitSoon() void {
            std.testing.io.sleep(.fromMilliseconds(300), .awake) catch {};
            stopAll();
        }
    };
    const th = try std.Thread.spawn(.{}, T.quitSoon, .{});
    const r = run(ar, io, dir, "sleep 30 & echo $! > child; wait", null, 60);
    th.join();
    try std.testing.expect(!r.ok and !r.timed_out);
    try std.testing.expect(r.ms < 1500);
    try std.testing.expectEqualStrings("Stopped: the app was closing.", r.out);
    var buf: [64]u8 = undefined;
    try std.testing.expect(waitGone(try tmp.dir.readFile(io, "child", &buf)));
    // And none starts after.
    try std.testing.expect(!run(ar, io, dir, "echo hi", null, 5).ok);
}
