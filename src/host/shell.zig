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
    const r = std.process.run(ar, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = if (vars) |*m| m else env,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(16 << 20),
        .create_no_window = true,
        .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(seconds) }) },
    });
    const ms: i64 = @intCast(@divTrunc(t0.durationTo(Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms));
    const res = r catch |e| return .{
        .ok = false,
        .timed_out = e == error.Timeout,
        .out = if (e == error.Timeout) "" else std.fmt.allocPrint(ar, "It could not run: {s}", .{@errorName(e)}) catch "",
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
