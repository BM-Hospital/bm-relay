//! A terminal's shell and all it starts, held together on Windows, so that
//! closing the terminal leaves nothing on its console.
//!
//! Git's `bin\bash.exe` only starts the real one and waits for it, and bash
//! forks as it reads its profile. Closing a console asks what is on it to
//! end, but a process still starting misses that: it stays, the console
//! never closes, and whoever waits for it (the window) waits for ever. Who
//! started whom does not find it, as those between are gone by then. A job
//! does: what a member starts is a member too.
const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

const Entry = extern struct {
    size: u32 = @sizeOf(Entry),
    usage: u32 = 0,
    pid: u32 = 0,
    heap: usize = 0,
    module: u32 = 0,
    threads: u32 = 0,
    parent: u32 = 0,
    priority: i32 = 0,
    flags: u32 = 0,
    name: [260]u16 = undefined,
};
const IdList = extern struct {
    assigned: u32 = 0,
    listed: u32 = 0,
    ids: [256]usize = undefined,
};

const JobObjectBasicProcessIdList: u32 = 3;
const TH32CS_SNAPPROCESS: u32 = 0x2;
const PROCESS_TERMINATE: u32 = 0x1;
const PROCESS_SET_QUOTA: u32 = 0x100;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const SYNCHRONIZE: u32 = 0x100000;

extern "kernel32" fn CreateJobObjectW(attrs: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn QueryInformationJobObject(job: windows.HANDLE, class: u32, info: *anyopaque, len: u32, got: ?*u32) callconv(.winapi) i32;
extern "kernel32" fn CreateToolhelp32Snapshot(flags: u32, pid: u32) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn Process32FirstW(snap: windows.HANDLE, e: *Entry) callconv(.winapi) i32;
extern "kernel32" fn Process32NextW(snap: windows.HANDLE, e: *Entry) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn TerminateProcess(process: windows.HANDLE, code: u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(h: windows.HANDLE, ms: u32) callconv(.winapi) u32;
extern "kernel32" fn GetProcessTimes(process: windows.HANDLE, made: *align(4) u64, exited: *align(4) u64, kernel: *align(4) u64, user: *align(4) u64) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimeAsFileTime(now: *align(4) u64) callconv(.winapi) void;
extern "kernel32" fn QueryFullProcessImageNameW(process: windows.HANDLE, flags: u32, name: [*]u16, len: *u32) callconv(.winapi) i32;

pub const Job = struct {
    handle: windows.HANDLE,

    /// Takes in `process`, a shell just started, and what it started before
    /// this. Null when Windows would not.
    pub fn hold(process: windows.HANDLE, pid: u32) ?Job {
        const job = CreateJobObjectW(null, null) orelse return null;
        if (AssignProcessToJobObject(job, process) == 0) {
            windows.CloseHandle(job);
            return null;
        }
        var pids: [64]u32 = undefined;
        pids[0] = pid;
        var n: usize = 1;
        var before: usize = 0;
        while (before != n) {
            before = n;
            const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if (snap == windows.INVALID_HANDLE_VALUE) break;
            defer windows.CloseHandle(snap);
            var e: Entry = .{};
            var more = Process32FirstW(snap, &e);
            while (more != 0 and n < pids.len) : (more = Process32NextW(snap, &e)) {
                if (std.mem.indexOfScalar(u32, pids[0..n], e.parent) == null) continue;
                if (std.mem.indexOfScalar(u32, pids[0..n], e.pid) != null) continue;
                pids[n] = e.pid;
                n += 1;
                const h = OpenProcess(PROCESS_TERMINATE | PROCESS_SET_QUOTA, 0, e.pid) orelse continue;
                defer windows.CloseHandle(h);
                _ = AssignProcessToJobObject(job, h);
            }
        }
        return .{ .handle = job };
    }

    /// Ends what could keep the console from closing, and lets the rest go:
    /// each bash, and console programs just started (bash's profile runs
    /// git, and more). One with a window, that the user opened from the
    /// terminal (an editor, a browser), goes on, as when a console closes.
    pub fn end(j: Job, io: std.Io) void {
        defer windows.CloseHandle(j.handle);
        // Again until none is left: one may start another as it is ended.
        for (0..50) |_| {
            var list: IdList = .{};
            _ = QueryInformationJobObject(j.handle, JobObjectBasicProcessIdList, &list, @sizeOf(IdList), null);
            var ended = false;
            for (list.ids[0..@min(list.listed, list.ids.len)]) |id| {
                const h = OpenProcess(PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, 0, @intCast(id)) orelse continue;
                defer windows.CloseHandle(h);
                if (!inTheWay(io, h)) continue;
                _ = TerminateProcess(h, 1);
                _ = WaitForSingleObject(h, 200);
                ended = true;
            }
            if (!ended) return;
        }
    }
};

/// How long after its start a program may still miss its console closing:
/// far more than it takes, as a busy computer starts them slowly.
const starting_100ns: u64 = 10 * 10_000_000;

fn inTheWay(io: std.Io, process: windows.HANDLE) bool {
    var wide: [1024]u16 = undefined;
    var len: u32 = wide.len;
    if (QueryFullProcessImageNameW(process, 0, &wide, &len) == 0) return false;
    var buf: [3 * wide.len]u8 = undefined;
    const path = buf[0 .. std.unicode.utf16LeToUtf8(&buf, wide[0..len]) catch return false];
    if (std.ascii.endsWithIgnoreCase(path, "\\bash.exe")) return true;
    var made: u64 = 0;
    var other: [3]u64 = undefined;
    if (GetProcessTimes(process, &made, &other[0], &other[1], &other[2]) == 0) return false;
    var now: u64 = 0;
    GetSystemTimeAsFileTime(&now);
    return now -| made < starting_100ns and isConsole(io, path);
}

/// Whether the program at `path` is a console's, by its PE header.
fn isConsole(io: std.Io, path: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const head = std.Io.Dir.cwd().readFile(io, path, &buf) catch return false;
    if (head.len < 0x40) return false;
    const pe = std.mem.readInt(u32, head[0x3c..0x40], .little);
    if (pe > head.len -| 0x5e or !std.mem.eql(u8, head[pe..][0..4], "PE\x00\x00")) return false;
    return std.mem.readInt(u16, head[pe + 0x5c ..][0..2], .little) == 3;
}

test "tells a console's program from one with a window" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    try std.testing.expect(isConsole(io, "C:\\Windows\\System32\\cmd.exe"));
    try std.testing.expect(!isConsole(io, "C:\\Windows\\explorer.exe"));
    try std.testing.expect(!isConsole(io, "C:\\Windows\\win.ini"));
}
