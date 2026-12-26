//! What agents' processes use: each with all it started (npx, node, the
//! adapter, the agent itself), as one. Read off the window's thread
//! (`app/running.zig`): on Linux it walks /proc.
//!
//! - Windows: the job each agent runs in counts its processes and their
//!   CPU time, those that ended too; memory is their private working sets,
//!   as Task Manager shows it (their private bytes before Windows 10 22H2).
//! - Linux: the process, its group and whatever descends from it; memory
//!   that is theirs alone (resident less shared).
//! - macOS: its process group; the physical footprint, as Activity Monitor
//!   shows it.
const std = @import("std");
const builtin = @import("builtin");
const Proc = @import("../acp/proc.zig").Proc;
const windows = std.os.windows;

const os = builtin.os.tag;

pub const Usage = struct {
    /// Processes running.
    count: u32 = 0,
    memory: u64 = 0,
    /// CPU time used since they started, in nanoseconds.
    cpu_ns: u64 = 0,
};

/// An agent's processes, to be measured on another thread: it stays good
/// when the agent is stopped meanwhile. `close` it.
pub const Target = struct {
    /// Windows: a handle of its own to the job. Elsewhere: the first
    /// process, which leads the group.
    id: if (os == .windows) windows.HANDLE else std.posix.pid_t,

    pub fn of(p: *const Proc) ?Target {
        if (os == .windows) {
            const job = p.job orelse return null;
            var own: ?windows.HANDLE = null;
            const me = GetCurrentProcess();
            if (DuplicateHandle(me, job, me, &own, 0, 0, DUPLICATE_SAME_ACCESS) == 0) return null;
            return .{ .id = own orelse return null };
        }
        return .{ .id = p.child.id orelse return null };
    }

    pub fn close(t: Target) void {
        if (os == .windows) windows.CloseHandle(t.id);
    }
};

/// Measures each of `targets` into `out`, as long as it.
pub fn measure(gpa: std.mem.Allocator, io: std.Io, targets: []const Target, out: []Usage) void {
    @memset(out, .{});
    switch (os) {
        .windows => for (targets, out) |t, *u| {
            u.* = jobUsage(t.id);
        },
        .linux => linuxUsage(gpa, io, targets, out),
        .macos => for (targets, out) |t, *u| {
            u.* = groupUsage(t.id);
        },
        else => {},
    }
}

// Linux ---------------------------------------------------------------

const Stat = struct { pid: i32, parent: i32, group: i32, ticks: u64 };

/// The fields used of /proc/<pid>/stat: "12 (a name) S 1 12 …". The name
/// may hold spaces and parentheses: the fields start after the last one.
fn parseStat(text: []const u8) ?Stat {
    const open = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    var s: Stat = .{ .pid = std.fmt.parseInt(i32, text[0..open], 10) catch return null, .parent = 0, .group = 0, .ticks = 0 };
    var i: usize = 3;
    while (it.next()) |f| : (i += 1) switch (i) {
        4 => s.parent = std.fmt.parseInt(i32, f, 10) catch return null,
        5 => s.group = std.fmt.parseInt(i32, f, 10) catch return null,
        // User and system time, its own and its ended children's.
        14, 15, 16, 17 => s.ticks += std.fmt.parseInt(u64, f, 10) catch 0,
        18 => return s,
        else => {},
    };
    return null;
}

fn linuxUsage(gpa: std.mem.Allocator, io: std.Io, targets: []const Target, out: []Usage) void {
    if (os != .linux) return;
    var dir = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var all: std.ArrayList(Stat) = .empty;
    defer all.deinit(gpa);
    var it = dir.iterate();
    var name: [64]u8 = undefined;
    var buf: [1024]u8 = undefined;
    while (it.next(io) catch null) |e| {
        if (e.name.len == 0 or !std.ascii.isDigit(e.name[0])) continue;
        const path = std.fmt.bufPrint(&name, "{s}/stat", .{e.name}) catch continue;
        const text = dir.readFile(io, path, &buf) catch continue;
        all.append(gpa, parseStat(text) orelse continue) catch return;
    }
    for (all.items) |s| for (targets, out) |t, *u| {
        if (!within(all.items, s, t.id)) continue;
        u.count += 1;
        // The kernel's tick is 1/100 s to every program (USER_HZ).
        u.cpu_ns += s.ticks * (std.time.ns_per_s / 100);
        const path = std.fmt.bufPrint(&name, "{d}/statm", .{s.pid}) catch break;
        const text = dir.readFile(io, path, &buf) catch break;
        var fields = std.mem.tokenizeAny(u8, text, " \n");
        _ = fields.next();
        const resident = std.fmt.parseInt(u64, fields.next() orelse break, 10) catch break;
        const shared = std.fmt.parseInt(u64, fields.next() orelse break, 10) catch break;
        u.memory += (resident -| shared) * std.heap.pageSize();
        break;
    };
}

/// Whether `s` is of the group `lead` leads, or descends from it.
fn within(all: []const Stat, s: Stat, lead: i32) bool {
    if (s.pid == lead or s.group == lead) return true;
    var parent = s.parent;
    // As deep as a tree may be: the list is not of one moment, so it could
    // hold a circle.
    for (0..32) |_| {
        if (parent == lead) return true;
        if (parent <= 1) return false;
        parent = for (all) |x| {
            if (x.pid == parent) break x.parent;
        } else return false;
    }
    return false;
}

// macOS ---------------------------------------------------------------

const RusageInfo = extern struct {
    uuid: [16]u8,
    user_time: u64,
    system_time: u64,
    pkg_idle_wkups: u64,
    interrupt_wkups: u64,
    pageins: u64,
    wired_size: u64,
    resident_size: u64,
    phys_footprint: u64,
    start_abstime: u64,
    exit_abstime: u64,
};
const Timebase = extern struct { numer: u32, denom: u32 };

extern "c" fn proc_listpgrppids(group: c_int, buf: *anyopaque, size: c_int) c_int;
extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, info: *RusageInfo) c_int;
extern "c" fn mach_timebase_info(info: *Timebase) c_int;

fn groupUsage(group: i32) Usage {
    if (os != .macos) return .{};
    var u: Usage = .{};
    var pids: [256]c_int = undefined;
    const n = proc_listpgrppids(group, &pids, @sizeOf(@TypeOf(pids)));
    if (n <= 0) return u;
    var base: Timebase = .{ .numer = 1, .denom = 1 };
    _ = mach_timebase_info(&base);
    for (pids[0..@min(@as(usize, @intCast(n)), pids.len)]) |pid| {
        var r: RusageInfo = undefined;
        if (proc_pid_rusage(pid, 0, &r) != 0) continue;
        u.count += 1;
        u.memory += r.phys_footprint;
        // In the clock's own ticks, which are not nanoseconds on Apple silicon.
        u.cpu_ns += (r.user_time + r.system_time) * base.numer / @max(1, base.denom);
    }
    return u;
}

// Windows -------------------------------------------------------------

const DUPLICATE_SAME_ACCESS: u32 = 2;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const JobObjectBasicAccountingInformation: u32 = 1;
const JobObjectBasicProcessIdList: u32 = 3;

const Accounting = extern struct {
    user_time: i64 = 0,
    kernel_time: i64 = 0,
    period_user_time: i64 = 0,
    period_kernel_time: i64 = 0,
    page_faults: u32 = 0,
    processes: u32 = 0,
    active: u32 = 0,
    terminated: u32 = 0,
};
const IdList = extern struct {
    assigned: u32 = 0,
    listed: u32 = 0,
    ids: [256]usize = undefined,
};
const Memory = extern struct {
    size: u32,
    page_faults: u32 = 0,
    peak_working_set: usize = 0,
    working_set: usize = 0,
    peak_paged_pool: usize = 0,
    paged_pool: usize = 0,
    peak_nonpaged_pool: usize = 0,
    nonpaged_pool: usize = 0,
    pagefile: usize = 0,
    peak_pagefile: usize = 0,
    private: usize = 0,
    // PROCESS_MEMORY_COUNTERS_EX2's, from Windows 10 22H2.
    private_working_set: usize = 0,
    shared_commit: u64 = 0,
};

// Integers, not BOOL: whether zero is all that is asked.
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
extern "kernel32" fn DuplicateHandle(from: windows.HANDLE, h: windows.HANDLE, to: windows.HANDLE, out: *?windows.HANDLE, access: u32, inherit: i32, options: u32) callconv(.winapi) i32;
extern "kernel32" fn QueryInformationJobObject(job: windows.HANDLE, class: u32, info: *anyopaque, len: u32, got: ?*u32) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn K32GetProcessMemoryInfo(process: windows.HANDLE, m: *Memory, size: u32) callconv(.winapi) i32;

fn jobUsage(job: anytype) Usage {
    if (os != .windows) return .{};
    var u: Usage = .{};
    var acc: Accounting = .{};
    if (QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &acc, @sizeOf(Accounting), null) == 0) return u;
    u.count = acc.active;
    // In steps of 100 ns.
    u.cpu_ns = @as(u64, @intCast(@max(0, acc.user_time) + @max(0, acc.kernel_time))) * 100;
    var list: IdList = .{};
    // More processes than fit: those that do are listed all the same.
    _ = QueryInformationJobObject(job, JobObjectBasicProcessIdList, &list, @sizeOf(IdList), null);
    for (list.ids[0..@min(list.listed, list.ids.len)]) |id| {
        const p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, @intCast(id)) orelse continue;
        defer windows.CloseHandle(p);
        var m: Memory = .{ .size = @sizeOf(Memory) };
        if (K32GetProcessMemoryInfo(p, &m, @sizeOf(Memory)) != 0) {
            u.memory += m.private_working_set;
            continue;
        }
        const old: u32 = @offsetOf(Memory, "private_working_set");
        m = .{ .size = old };
        if (K32GetProcessMemoryInfo(p, &m, old) != 0) u.memory += m.private;
    }
    return u;
}

test "reads a process's line, whatever its name holds" {
    const s = parseStat("42 (a (b) c) S 7 40 40 0 -1 4194304 1 2 3 4 10 20 30 40 20 0 1 0 5 6 7").?;
    try std.testing.expectEqual(Stat{ .pid = 42, .parent = 7, .group = 40, .ticks = 100 }, s);
    try std.testing.expect(parseStat("42 (cut") == null);
}

test "an agent counts with what it started" {
    if (os != .linux and os != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    const proc = @import("../acp/proc.zig");
    var p = try proc.spawn(io, .{ .argv = &.{ "sh", "-c", "sleep 30 & sleep 30 & wait" }, .cwd = "." });
    defer {
        p.kill(io);
        p.stdout.close(io);
        if (p.stderr) |f| f.close(io);
    }
    const t = Target.of(&p).?;
    defer t.close();
    var out: [1]Usage = undefined;
    for (0..200) |_| {
        measure(std.testing.allocator, io, &.{t}, &out);
        if (out[0].count == 3) break;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 3), out[0].count);
    try std.testing.expect(out[0].memory > 0);
}
