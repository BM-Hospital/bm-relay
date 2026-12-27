//! The editor panel's frame times and memory: a folder of thousands of
//! files open in the tree, a file of 50 000 lines scrolled and typed in,
//! and the panel opened and closed again and again. Frame times run with
//! `zig build bench` (ReleaseSmall); the memory check runs in
//! `zig build test` too.
const std = @import("std");
const budget = @import("perf_budget.zig");
const myzig = @import("myzig");
const ui = myzig.ui;
const opts = @import("app_options");
const t = @import("../design/tokens.zig");
const state = @import("../app/state.zig");
const ct = @import("changes_test.zig");
const ed = @import("editor.zig");
const App = @import("../app/app.zig").App;

const io = std.testing.io;

/// What the app holds, counted: the bytes live now and at most.
pub const Counting = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(s: *Counting) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grew(s: *Counting, old: usize, new: usize) void {
        s.live = s.live - old + new;
        s.peak = @max(s.peak, s.live);
    }
    fn alloc(p: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *Counting = @ptrCast(@alignCast(p));
        const r = s.child.rawAlloc(len, al, ra) orelse return null;
        s.grew(0, len);
        return r;
    }
    fn resize(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        const s: *Counting = @ptrCast(@alignCast(p));
        if (!s.child.rawResize(m, al, n, ra)) return false;
        s.grew(m.len, n);
        return true;
    }
    fn remap(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const s: *Counting = @ptrCast(@alignCast(p));
        const r = s.child.rawRemap(m, al, n, ra) orelse return null;
        s.grew(m.len, n);
        return r;
    }
    fn free(p: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const s: *Counting = @ptrCast(@alignCast(p));
        s.child.rawFree(m, al, ra);
        s.grew(m.len, 0);
    }
};

const Win = struct {
    a: *App,
    fn view(h: *Win, c: *ui.Context) void {
        @import("root.zig").view(h.a, c);
    }
};

fn nowNs() i96 {
    return std.Io.Clock.awake.now(io).toNanoseconds();
}

/// A folder: `wide` files in one folder, a few others, and a source file
/// of `lines` lines.
fn folder(gpa: std.mem.Allocator, dir: std.Io.Dir, wide: usize, lines: usize) !void {
    try dir.createDirPath(io, "many");
    try dir.createDirPath(io, "src");
    var name: [64]u8 = undefined;
    for (0..wide) |i| {
        const n = try std.fmt.bufPrint(&name, "many/component-{d}.tsx", .{i});
        try dir.writeFile(io, .{ .sub_path = n, .data = "" });
    }
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    for (0..lines) |i| try big.print(gpa, "pub fn step{d}(x: u32) u32 {{ return x + {d}; }} // line {d}\n", .{ i, i, i });
    try dir.writeFile(io, .{ .sub_path = "src/big.zig", .data = big.items });
    try dir.writeFile(io, .{ .sub_path = "src/small.zig", .data = "const a = 1;\n" });
}

const Times = struct {
    name: []const u8,
    xs: std.ArrayList(f64) = .empty,

    fn frame(s: *Times, tester: *ui.Tester) void {
        const t0 = nowNs();
        tester.frame();
        s.xs.append(std.testing.allocator, @as(f64, @floatFromInt(nowNs() - t0)) / 1e6) catch {};
    }

    fn report(s: *Times, tester: *ui.Tester) !void {
        defer s.xs.deinit(std.testing.allocator);
        const xs = s.xs.items;
        std.mem.sort(f64, xs, {}, std.sort.asc(f64));
        var sum: f64 = 0;
        var slow: usize = 0;
        for (xs) |v| {
            sum += v;
            if (v > 16) slow += 1;
        }
        std.debug.print("{s:<40} frames={d:>4} avg={d:>6.2}ms p50={d:>6.2} p95={d:>6.2} max={d:>6.2} | nodes={d} | >16ms={d}\n", .{
            s.name, xs.len, sum / @as(f64, @floatFromInt(xs.len)), xs[xs.len / 2], xs[@min(xs.len - 1, xs.len * 95 / 100)], xs[xs.len - 1], tester.ctx.stats.nodes, slow,
        });
        try budget.check(s.name, xs[@min(xs.len - 1, xs.len * 95 / 100)]);
    }
};

test "perf: the editor, a wide folder and a long file" {
    if (!opts.bench) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try folder(gpa, tmp.dir, 3000, 50_000);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.workspaces.items[0].destroy();
    a.workspaces.items[0] = state.Workspace.create(gpa, root);
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1600, .height = 1000, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..4) |_| tester.frame();

    {
        var s: Times = .{ .name = "editor: opened" };
        const t0 = nowNs();
        ed.toggle(a);
        s.frame(&tester);
        std.debug.print("editor: open, first frame {d:.2} ms\n", .{@as(f64, @floatFromInt(nowNs() - t0)) / 1e6});
        for (0..60) |_| s.frame(&tester);
        try s.report(&tester);
    }
    const e = &a.editor.?;
    {
        var s: Times = .{ .name = "editor: 3000 files shown, idle" };
        e.setOpen(gpa, "many", true);
        for (0..60) |_| s.frame(&tester);
        try s.report(&tester);
    }
    {
        var s: Times = .{ .name = "editor: 3000 files, tree scrolled" };
        for (0..60) |_| {
            tester.wheel(200, 500, -120);
            s.frame(&tester);
        }
        try s.report(&tester);
    }
    e.setOpen(gpa, "many", false);
    {
        const t0 = nowNs();
        ed.openFile(a, "src/big.zig");
        tester.frame();
        std.debug.print("editor: 50 000 lines opened, first frame {d:.2} ms\n", .{@as(f64, @floatFromInt(nowNs() - t0)) / 1e6});
    }
    {
        var s: Times = .{ .name = "editor: 50 000 lines, idle" };
        for (0..60) |_| s.frame(&tester);
        try s.report(&tester);
    }
    {
        var s: Times = .{ .name = "editor: 50 000 lines, scrolled" };
        for (0..120) |_| {
            tester.wheel(1200, 500, -400);
            s.frame(&tester);
        }
        try s.report(&tester);
    }
    {
        var s: Times = .{ .name = "editor: 50 000 lines, typed in" };
        for (0..120) |_| {
            tester.ctx.input.chars = "x";
            s.frame(&tester);
        }
        tester.ctx.input.chars = "";
        try s.report(&tester);
    }
    {
        const t0 = nowNs();
        ed.save(a, e.current().?);
        std.debug.print("editor: 50 000 lines saved in {d:.2} ms\n", .{@as(f64, @floatFromInt(nowNs() - t0)) / 1e6});
    }
}

// The panel opened and closed, files opened, edited, saved and closed,
// the folder read again: what the app holds goes back to where it was.
test "memory: the editor opened and closed holds nothing after" {
    var counting: Counting = .{ .child = std.testing.allocator };
    const gpa = counting.allocator();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try folder(std.testing.allocator, tmp.dir, 200, 2000);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.workspaces.items[0].destroy();
    a.workspaces.items[0] = state.Workspace.create(gpa, root);
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&h, Win.view), .{ .width = 1400, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..4) |_| tester.frame();

    var after: [12]usize = undefined;
    for (&after) |*x| {
        ed.toggle(a);
        const e = &a.editor.?;
        e.setOpen(gpa, "src", true);
        e.setOpen(gpa, "many", true);
        for (0..2) |_| tester.frame();
        ed.openFile(a, "src/big.zig");
        ed.openFile(a, "src/small.zig");
        for (0..2) |_| tester.frame();
        tester.ctx.input.chars = "y";
        tester.frame();
        tester.ctx.input.chars = "";
        ed.save(a, e.current().?);
        a.store.data.editor_highlight = !a.store.data.editor_highlight;
        ed.refresh(a);
        for (0..2) |_| tester.frame();
        // Undo what was typed, so every round reads the same files.
        _ = tester.shortcut(.{ .key = 'z', .cmd = true });
        ed.save(a, e.current().?);
        ed.closeTab(a, 1);
        ed.closeTab(a, 0);
        ed.toggle(a);
        try std.testing.expect(a.editor == null);
        for (0..2) |_| tester.frame();
        x.* = counting.live;
    }
    // The first rounds warm caches; past them, nothing grows round by round.
    std.debug.print("editor memory, live after each round (bytes): {any} peak={d}\n", .{ after, counting.peak });
    try std.testing.expect(after[after.len - 1] <= after[3] + 4096);
}

/// The system's app: the window reads only whether it shows dark (Windows).
var system: @import("myzig").App = undefined;

fn makeApp(gpa: std.mem.Allocator, env: *std.process.Environ.Map) !*App {
    const a = try ct.makeApp(gpa, env);
    if (@hasField(@import("myzig").App, "dark")) system.dark = true;
    a.app = &system;
    return a;
}
