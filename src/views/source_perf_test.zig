//! Large sources, timed: a file of 80 000 lines (7 MB) and one of a single
//! 2 MB line in the editor, jumped through, searched; a reply of 3000
//! lines of code and a tool's output of 5000 lines in the transcript,
//! wheeled through. And memory: big files and long sessions opened and
//! closed, round after round. `zig build bench`.
const std = @import("std");
const budget = @import("perf_budget.zig");
const myzig = @import("myzig");
const ui = myzig.ui;
const opts = @import("app_options");
const t = @import("../design/tokens.zig");
const state = @import("../app/state.zig");
const ct = @import("changes_test.zig");
const ed = @import("editor.zig");
const Counting = @import("editor_perf_test.zig").Counting;
const App = @import("../app/app.zig").App;

const io = std.testing.io;

const Win = struct {
    a: *App,
    fn view(h: *Win, c: *ui.Context) void {
        @import("root.zig").view(h.a, c);
    }
};

fn nowNs() i96 {
    return std.Io.Clock.awake.now(io).toNanoseconds();
}

fn ms(t0: i96) f64 {
    return @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
}

const Times = struct {
    name: []const u8,
    xs: std.ArrayList(f64) = .empty,

    fn frame(s: *Times, tester: *ui.Tester) void {
        const t0 = nowNs();
        tester.frame();
        s.xs.append(std.testing.allocator, ms(t0)) catch {};
    }

    fn report(s: *Times, tester: *ui.Tester) !void {
        defer s.xs.deinit(std.testing.allocator);
        const xs = s.xs.items;
        if (xs.len == 0) return;
        std.mem.sort(f64, xs, {}, std.sort.asc(f64));
        var sum: f64 = 0;
        var slow: usize = 0;
        for (xs) |v| {
            sum += v;
            if (v > 16) slow += 1;
        }
        std.debug.print("{s:<46} frames={d:>4} avg={d:>6.2}ms p50={d:>6.2} p95={d:>6.2} max={d:>6.2} | nodes={d} | >16ms={d}\n", .{
            s.name, xs.len, sum / @as(f64, @floatFromInt(xs.len)), xs[xs.len / 2], xs[@min(xs.len - 1, xs.len * 95 / 100)], xs[xs.len - 1], tester.ctx.stats.nodes, slow,
        });
        try budget.check(s.name, xs[@min(xs.len - 1, xs.len * 95 / 100)]);
    }
};

fn useFolder(a: *App, gpa: std.mem.Allocator, root: []const u8) void {
    a.workspaces.items[0].destroy();
    a.workspaces.items[0] = state.Workspace.create(gpa, root);
}

fn bigFiles(gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    for (0..80_000) |i| try big.print(gpa, "export function handler{d}(req: Request): Response {{ return json({{ ok: true, n: {d} }}); }}\n", .{ i, i });
    try dir.writeFile(io, .{ .sub_path = "big.ts", .data = big.items });
    big.clearRetainingCapacity();
    for (0..40_000) |i| try big.print(gpa, "var a{d}=function(b){{return b+{d}}};", .{ i, i });
    try dir.writeFile(io, .{ .sub_path = "min.js", .data = big.items });
}

test "perf: large sources in the editor" {
    if (!opts.bench) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try bigFiles(gpa, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    useFolder(a, gpa, root);
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1600, .height = 1000, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..4) |_| tester.frame();
    std.debug.print("\n", .{});
    ed.toggle(a);
    tester.frame();
    const e = &a.editor.?;

    {
        const t0 = nowNs();
        ed.openFile(a, "big.ts");
        tester.frame();
        std.debug.print("source: 80 000 lines ({d:.1} MB) opened, first frame {d:.1} ms\n", .{ @as(f64, @floatFromInt(e.current().?.code.area.doc.len())) / 1e6, ms(t0) });
    }
    {
        var s: Times = .{ .name = "source 80k: wheel" };
        for (0..120) |_| {
            tester.wheel(1200, 500, -400);
            s.frame(&tester);
        }
        try s.report(&tester);
    }
    {
        // The scroll bar dragged: a far line each frame.
        var s: Times = .{ .name = "source 80k: jump to far lines" };
        var rng = std.Random.DefaultPrng.init(3);
        for (0..60) |_| {
            e.current().?.code.goToLine(rng.random().intRangeAtMost(usize, 1, 80_000));
            s.frame(&tester);
        }
        try s.report(&tester);
    }
    {
        var s: Times = .{ .name = "source 80k: typing" };
        for (0..120) |_| {
            tester.ctx.input.chars = "x";
            s.frame(&tester);
        }
        tester.ctx.input.chars = "";
        try s.report(&tester);
    }
    {
        const o = e.current().?;
        o.code.openFind(false);
        o.code.find.query.set("handler7777");
        const t0 = nowNs();
        tester.frame();
        std.debug.print("source 80k: find 'handler7777', first frame {d:.1} ms, {d} matches\n", .{ ms(t0), o.code.find.matches.items.len });
        var s: Times = .{ .name = "source 80k: find open, next match" };
        for (0..60) |_| {
            o.code.findNext(false);
            s.frame(&tester);
        }
        try s.report(&tester);
        o.code.closeBars();
    }
    {
        const t0 = nowNs();
        ed.save(a, e.current().?);
        std.debug.print("source 80k: saved in {d:.1} ms\n", .{ms(t0)});
    }
    {
        const t0 = nowNs();
        ed.openFile(a, "min.js");
        tester.frame();
        std.debug.print("source: one line of {d:.1} MB opened, first frame {d:.1} ms\n", .{ @as(f64, @floatFromInt(e.current().?.code.area.doc.len())) / 1e6, ms(t0) });
        var s: Times = .{ .name = "one 1.3 MB line: idle" };
        for (0..60) |_| s.frame(&tester);
        try s.report(&tester);
        var w: Times = .{ .name = "one 1.3 MB line: scrolled sideways" };
        for (0..60) |_| {
            tester.ctx.input.mouse = .{ .x = 1200, .y = 300 };
            tester.ctx.input.shift = true;
            tester.wheel(1200, 300, -400);
            tester.ctx.input.shift = false;
            w.frame(&tester);
        }
        try w.report(&tester);
        var ty: Times = .{ .name = "one 1.3 MB line: typing" };
        for (0..60) |_| {
            tester.ctx.input.chars = "x";
            ty.frame(&tester);
        }
        tester.ctx.input.chars = "";
        try ty.report(&tester);
        a.store.data.editor_wrap = true;
        const t1 = nowNs();
        tester.frame();
        std.debug.print("one 1.3 MB line: wrapped, first frame {d:.1} ms\n", .{ms(t1)});
        var wr: Times = .{ .name = "one 1.3 MB line, wrapped: wheel" };
        for (0..60) |_| {
            tester.wheel(1200, 500, -400);
            wr.frame(&tester);
        }
        try wr.report(&tester);
        a.store.data.editor_wrap = false;
    }
    ed.closeTab(a, 1);
    ed.closeTab(a, 0);
}

/// A session whose replies are code: `code` lines in one block, and a
/// tool's output of `out` lines, its log open.
fn codeSession(a: *App, code: usize, out: usize) !*state.Session {
    const s = state.Session.create(a.gpa, 7, "claude");
    s.loaded = true;
    const ar = s.thread.arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(ar, "Here is the whole file:\n\n```ts\n");
    for (0..code) |i| try text.print(ar, "export const row{d} = {{ id: {d}, name: 'Phòng {d}', beds: [1, 2, 3] }};\n", .{ i, i, i });
    try text.appendSlice(ar, "```\n\nDone.\n");
    var log: std.ArrayList(u8) = .empty;
    for (0..out) |i| try log.print(ar, "src/components/table/column-{d}.tsx:{d}:12  warning  'x' is assigned a value but never used\n", .{ i, i });
    for (0..6) |turn| {
        s.thread.apply(.{ .user_text = "show me the whole file and lint it" }, 0);
        const id = try std.fmt.allocPrint(ar, "lint-{d}", .{turn});
        s.thread.apply(.{ .tool_call = .{ .id = id, .name = "Bash", .kind = "execute", .title = "npx eslint src", .status = "completed", .output = log.items } }, 0);
        s.thread.apply(.{ .text = text.items }, 0);
        s.thread.finish(.{ .stop = "end_turn" }, 1);
        try s.expanded.put(a.gpa, turn, {});
    }
    s.thread.settle(1);
    try a.workspaces.items[0].sessions.append(a.gpa, s);
    return s;
}

test "perf: large sources in the transcript" {
    if (!opts.bench) return error.SkipZigTest;
    inline for (.{ .{ 3000, 5000, true }, .{ 3000, 0, false }, .{ 0, 5000, true }, .{ 3000, 5000, false } }) |x| try transcriptCase(x[0], x[1], x[2]);
}

fn transcriptCase(code: usize, out: usize, logs_open: bool) !void {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    const s = try codeSession(a, code, out);
    if (!logs_open) s.expanded.clearRetainingCapacity();
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1600, .height = 1000, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    tester.frame();
    var label: [96]u8 = undefined;
    var label2: [96]u8 = undefined;
    {
        const t0 = nowNs();
        a.active = s;
        tester.frame();
        const x = tester.ctx.stats;
        std.debug.print("transcript ({d} code lines, {d}-line logs {s}): opened, first frame {d:.1} ms (build {d:.1} layout {d:.1} paint {d:.1})\n", .{ code, out, if (logs_open) "open" else "shut", ms(t0), x.build_ms, x.layout_ms, x.paint_ms });
    }
    for (0..3) |_| tester.frame();
    {
        var st: Times = .{ .name = try std.fmt.bufPrint(&label, "  code {d}, log {d} {s}: wheel up", .{ code, out, if (logs_open) "open" else "shut" }) };
        var n: usize = 0;
        while (n < 600) : (n += 1) {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            if (!tester.ctx.applyScroll(300)) break;
            st.frame(&tester);
        }
        try st.report(&tester);
    }
    {
        var st: Times = .{ .name = try std.fmt.bufPrint(&label2, "  code {d}, log {d} {s}: fling down", .{ code, out, if (logs_open) "open" else "shut" }) };
        var n: usize = 0;
        while (n < 300) : (n += 1) {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            if (!tester.ctx.applyScroll(-2400)) break;
            st.frame(&tester);
        }
        try st.report(&tester);
    }
    a.active = null;
}

// Big files opened and closed in the editor, round after round: what the
// app holds comes back each time (the window's own memory, its caches of
// text laid out, counted apart: it rises and falls, bounded).
test "perf: memory over rounds of large files" {
    if (!opts.bench) return error.SkipZigTest;
    var app_mem: Counting = .{ .child = std.testing.allocator };
    var win_mem: Counting = .{ .child = std.testing.allocator };
    const gpa = app_mem.allocator();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try bigFiles(std.testing.allocator, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    useFolder(a, gpa, root);
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(win_mem.allocator(), .init(&h, Win.view), .{ .width = 1600, .height = 1000, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..3) |_| tester.frame();
    var app: [8]usize = undefined;
    var win: [8]usize = undefined;
    var open_peak: usize = 0;
    for (&app, &win) |*x, *y| {
        ed.toggle(a);
        ed.openFile(a, "big.ts");
        ed.openFile(a, "min.js");
        for (0..3) |_| tester.frame();
        open_peak = @max(open_peak, app_mem.live);
        ed.closeTab(a, 1);
        ed.closeTab(a, 0);
        ed.toggle(a);
        for (0..2) |_| tester.frame();
        x.* = app_mem.live;
        y.* = win_mem.live;
    }
    std.debug.print("memory: editor with 7.5 MB + 1.5 MB files open {d:.1} MB; after each close, app (bytes) {any}\n", .{ @as(f64, @floatFromInt(open_peak)) / 1e6, app });
    std.debug.print("memory: the window's own after each close (bytes) {any}\n", .{win});
    for (app[1..]) |x| try std.testing.expectEqual(app[0], x);
}

// A long session opened, scrolled through and closed, round after round.
// The window's memory and the app's counted as one (a list's rows are the
// window's, freed with their session): bounded, not growing.
test "perf: memory over rounds of large sessions" {
    if (!opts.bench) return error.SkipZigTest;
    var counting: Counting = .{ .child = std.testing.allocator };
    const gpa = counting.allocator();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, Win.view), .{ .width = 1600, .height = 1000, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..3) |_| tester.frame();
    var sessions: [8]usize = undefined;
    var shown_peak: usize = 0;
    for (&sessions) |*x| {
        const s = try codeSession(a, 3000, 5000);
        a.active = s;
        for (0..3) |_| tester.frame();
        for (0..40) |_| {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            _ = tester.ctx.applyScroll(2400);
            tester.frame();
        }
        shown_peak = @max(shown_peak, counting.live);
        a.active = null;
        _ = a.workspaces.items[0].sessions.pop();
        s.destroy();
        for (0..2) |_| tester.frame();
        x.* = counting.live;
    }
    std.debug.print("memory: code session shown {d:.1} MB; after each close (bytes) {any}\n", .{ @as(f64, @floatFromInt(shown_peak)) / 1e6, sessions });
    const early = @max(sessions[1], @max(sessions[2], sessions[3]));
    for (sessions[4..]) |x| try std.testing.expect(x <= early + early / 10);
}

/// The system's app: the window reads only whether it shows dark (Windows).
var system: @import("myzig").App = undefined;

fn makeApp(gpa: std.mem.Allocator, env: *std.process.Environ.Map) !*App {
    const a = try ct.makeApp(gpa, env);
    if (@hasField(@import("myzig").App, "dark")) system.dark = true;
    a.app = &system;
    return a;
}
