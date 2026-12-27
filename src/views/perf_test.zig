//! Frame times of the whole window (`root.view`), headless: long sessions,
//! answers streaming, tool calls coming, many sessions running at once.
//! Run with `zig build bench` (ReleaseSmall, as shipped); `zig build test`
//! skips them.
const std = @import("std");
const budget = @import("perf_budget.zig");
const myzig = @import("myzig");
const ui = myzig.ui;
const opts = @import("app_options");
const t = @import("../design/tokens.zig");
const root = @import("root.zig");
const state = @import("../app/state.zig");
const proto = @import("../acp/proto.zig");
const ct = @import("changes_test.zig");
const App = @import("../app/app.zig").App;

const io = std.testing.io;

fn nowNs() i96 {
    return std.Io.Clock.awake.now(io).toNanoseconds();
}

const Win = struct {
    a: *App,
    fn view(h: *Win, c: *ui.Context) void {
        root.view(h.a, c);
    }
};

/// A tool call's output: a listing or a test log, about 2 KB.
const output = blk: {
    var s: []const u8 = "";
    for (0..40) |i| s = s ++ std.fmt.comptimePrint("src/components/table/column-{d}.tsx:{d}: ok, 12 tests passed in 34 ms\n", .{ i, i * 7 });
    break :blk s;
};

const answer =
    \\## Kết quả
    \\
    \\Tôi đã sửa lỗi `choose-room.tsx`: khi gõ lọc rồi bấm **Enter** trước khi kết quả về, item đầu được chọn.
    \\
    \\- **Cách kiểm chứng:**
    \\  1. Tách từng biến thể ra trang riêng, không gài lớp bọc: Modal rỗng, bảng thường, bảng ảo đủ tính năng (kéo giãn/kéo thả/cài đặt cột, chọn dòng).
    \\  2. Chạy lại đúng phép đo heap ban đầu nhưng tắt lớp bọc, bản build, 2 vòng × 20 lần:
    \\     - **Modal:** DOM node 2.930 → 2.930 → 2.930, listener 711 → 711 → 711. Heap tăng 1,2 MB ở vòng đầu rồi chỉ thêm khoảng 0,2 MB.
    \\     - **Drawer:** node và listener cũng giữ nguyên; heap tăng 0,8 MB ở vòng đầu rồi chỉ thêm khoảng 0,2 MB.
    \\
    \\```ts
    \\export function chooseRoom(rooms: Room[], query: string): Room | undefined {
    \\  const q = query.trim().toLowerCase();
    \\  if (q.length === 0) return undefined;
    \\  const hits = rooms.filter((r) => r.name.toLowerCase().includes(q));
    \\  // One left: Enter picks it, even before the list shows.
    \\  return hits.length === 1 ? hits[0] : undefined;
    \\}
    \\
    \\export const columns = [
    \\  { key: 'name', title: 'Tên', width: 240 },
    \\  { key: 'floor', title: 'Tầng', width: 80 },
    \\  { key: 'beds', title: 'Giường', width: 80 },
    \\];
    \\```
    \\
    \\| Kịch bản | bm-ui | antd | bm / antd |
    \\|---|---|---|---|
    \\| Mount 200 Input / Button / Tag | 13,9 / 10,8 / 3,7 | 85,2 / 30,3 / 12,3 | 0,2–0,4× |
    \\| Mount 200 DatePicker | 33,8 | 169,3 | 0,2× |
    \\| Mount Select 20.000 mục | 70,3 | 605,1 | 0,1× |
    \\| Form 300 ô: setFieldsValue / validate / reset | 29,8 / 29,8 / 57 | 174,5 / 172 / 205,7 | 0,2–0,3× |
    \\| Table 100.000 dòng: mở / cuộn | 83,9 / 16,7 mỗi khung | 73,8 / 16,7 mỗi khung | 1,1× / ngang |
    \\
    \\Kết luận: bm-ui hiện không có lỗi rò bộ nhớ khi mở/đóng Modal, Drawer có bảng. Bạn có muốn tôi commit và push cả hai repo không?
    \\
;

var id_buf: [64]u8 = undefined;
var next_id: usize = 0;

fn toolId(ar: std.mem.Allocator) []const u8 {
    next_id += 1;
    return std.fmt.allocPrint(ar, "call-{d}", .{next_id}) catch "x";
}

/// One finished turn as Claude Code sends it: a thought, `tools` calls
/// with their outputs, an answer in Markdown.
fn fullTurn(s: *state.Session, ar: std.mem.Allocator, tools: usize) void {
    const th = &s.thread;
    th.apply(.{ .user_text = "đang gõ có item 1 đã chọn Enter ko đc, sửa giúp tôi và chạy lại typecheck" }, 0);
    th.apply(.{ .thought = "Tôi đang thêm xử lý cho trường hợp bấm Enter trước khi kết quả lọc kịp về: nếu chỉ còn một phòng thì chọn luôn." }, 0);
    for (0..tools) |i| toolInto(th, ar, i, true);
    var k: usize = 0;
    while (k < answer.len) : (k += 64) th.apply(.{ .text = answer[k..@min(answer.len, k + 64)] }, 0);
    th.finish(.{ .stop = "end_turn" }, 1);
}

fn toolInto(th: anytype, ar: std.mem.Allocator, i: usize, done: bool) void {
    const id = toolId(ar);
    const edit = i % 3 == 0;
    th.apply(.{ .tool_call = .{
        .id = id,
        .name = if (edit) "Edit" else "Bash",
        .title = if (edit) "apps\\web\\src\\shell\\choose-room.tsx" else "pnpm typecheck 2>&1 | grep -E \"error\" | head; npx oxlint apps/web/src/shell/choose-room.tsx",
        .kind = if (edit) "edit" else "execute",
        .status = "in_progress",
        .diff = if (edit) .{ .path = "apps/web/src/shell/choose-room.tsx", .old = "const a = 1;\nconst b = 2;\n", .new = "const a = 1;\nconst b = 3;\nconst c = 4;\n" } else null,
    } }, 0);
    if (done) th.apply(.{ .tool_change = .{ .id = id, .status = "completed", .output = output } }, 0);
}

fn session(a: *App, key: u64, turns: usize, tools: usize) *state.Session {
    const s = state.Session.create(a.gpa, key, "claude");
    s.loaded = true;
    const ar = s.thread.arena.allocator();
    for (0..turns) |_| fullTurn(s, ar, tools);
    s.thread.settle(1);
    a.workspaces.items[0].sessions.append(a.gpa, s) catch unreachable;
    return s;
}

/// Starts a turn that runs: its prompt, a thought, some calls done.
fn startTurn(s: *state.Session) void {
    const ar = s.thread.arena.allocator();
    _ = s.thread.begin("khi tôi tìm kiếm ra 1 item thì auto check rồi nhưng tôi xóa hay tìm từ khác thì item auto check đó phải tự uncheck", 0);
    s.thread.apply(.{ .thought = "Đọc lại choose-room.tsx." }, 0);
    for (0..4) |i| toolInto(&s.thread, ar, i, true);
}

const Stats = struct {
    name: []const u8,
    total: std.ArrayList(f64) = .empty,
    build: f64 = 0,
    layout: f64 = 0,
    paint: f64 = 0,
    apply: f64 = 0,
    nodes: usize = 0,
    passes: usize = 0,
    /// Frames the picture atlas was emptied in, and frames over 16 ms.
    resets: usize = 0,
    slow: usize = 0,

    fn add(st: *Stats, tester: *ui.Tester, wall_ms: f64, apply_ms: f64) void {
        const x = tester.ctx.stats;
        st.total.append(std.testing.allocator, wall_ms) catch {};
        st.build += x.build_ms;
        st.layout += x.layout_ms;
        st.paint += x.paint_ms;
        st.apply += apply_ms;
        st.nodes = @max(st.nodes, x.nodes);
        st.passes = @max(st.passes, x.passes);
        if (tester.text.images.reset_during_frame) st.resets += 1;
        if (wall_ms > 16) {
            st.slow += 1;
            std.debug.print("    slow {d:.1} ms: build {d:.1} layout {d:.1} paint {d:.1} apply {d:.1} ({s})\n", .{ wall_ms, x.build_ms, x.layout_ms, x.paint_ms, apply_ms, st.name });
        }
    }

    fn report(st: *Stats) !void {
        defer st.total.deinit(std.testing.allocator);
        const xs = st.total.items;
        if (xs.len == 0) return;
        std.mem.sort(f64, xs, {}, std.sort.asc(f64));
        const n: f64 = @floatFromInt(xs.len);
        var sum: f64 = 0;
        for (xs) |v| sum += v;
        std.debug.print("{s:<44} frames={d:>4}  avg={d:>7.2}ms  p50={d:>7.2}  p95={d:>7.2}  max={d:>7.2} | build={d:>6.2} layout={d:>6.2} paint={d:>6.2} apply={d:>6.3} | nodes={d} passes<={d} | >16ms={d} atlas-resets={d}\n", .{
            st.name,        xs.len,                                  sum / n,
            xs[xs.len / 2], xs[@min(xs.len - 1, xs.len * 95 / 100)], xs[xs.len - 1],
            st.build / n,   st.layout / n,                           st.paint / n,
            st.apply / n,   st.nodes,                                st.passes,
            st.slow,        st.resets,
        });
        try budget.check(st.name, xs[@min(xs.len - 1, xs.len * 95 / 100)]);
    }
};

fn frameTimed(tester: *ui.Tester, st: *Stats, apply_ms: f64) void {
    const t0 = nowNs();
    tester.frame();
    const ms: f64 = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
    st.add(tester, ms, apply_ms);
}

/// The system's app: the view reads only whether it shows dark.
var system: myzig.App = undefined;

fn open(gpa: std.mem.Allocator, env: *std.process.Environ.Map) !*App {
    const a = try ct.makeApp(gpa, env);
    if (@hasField(myzig.App, "dark")) system.dark = true;
    a.app = &system;
    a.store.data.sidebar_width = 264;
    return a;
}

fn window(tester: *ui.Tester, h: *Win) !void {
    try tester.init(std.testing.allocator, .init(h, Win.view), .{ .width = 1600, .height = 1000, .theme = t.theme(), .dark = true });
    for (0..6) |_| tester.frame();
}

/// The scenarios, for one session of `turns` turns of `tools` calls each.
fn longSession(turns: usize, tools: usize) !void {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try open(gpa, &env);
    defer ct.freeApp(a);
    const s = session(a, 1, turns, tools);
    a.active = s;
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try window(&tester, &h);
    defer tester.deinit();

    var label: [64]u8 = undefined;
    {
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "idle, {d} turns x {d} tools", .{ turns, tools }) };
        for (0..60) |_| frameTimed(&tester, &st, 0);
        try st.report();
    }
    startTurn(s);
    for (0..4) |_| tester.frame();
    {
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "tool calls coming, {d} turns", .{turns}) };
        const ar = s.thread.arena.allocator();
        for (0..120) |i| {
            const t0 = nowNs();
            toolInto(&s.thread, ar, i, i % 2 == 0);
            const ap: f64 = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
            frameTimed(&tester, &st, ap);
        }
        try st.report();
    }
    {
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "answer streaming, {d} turns", .{turns}) };
        var k: usize = 0;
        for (0..3) |_| {
            k = 0;
            while (k < answer.len) : (k += 12) {
                const t0 = nowNs();
                s.thread.apply(.{ .text = answer[k..@min(answer.len, k + 12)] }, 0);
                const ap: f64 = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
                frameTimed(&tester, &st, ap);
            }
        }
        try st.report();
    }
    {
        // Scrolled up into the history while the answer streams.
        tester.moveTo(1000, 400);
        for (0..20) |_| tester.wheel(1000, 400, 600);
        tester.advance(1);
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "scrolled up, streaming, {d} turns", .{turns}) };
        var k: usize = 0;
        while (k < answer.len) : (k += 12) {
            s.thread.apply(.{ .text = answer[k..@min(answer.len, k + 12)] }, 0);
            frameTimed(&tester, &st, 0);
        }
        try st.report();
        var sw: Stats = .{ .name = try std.fmt.bufPrint(&label, "wheel through history, {d} turns", .{turns}) };
        for (0..80) |_| {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            _ = tester.ctx.applyScroll(120);
            frameTimed(&tester, &sw, 0);
        }
        try sw.report();
    }
}

test "perf: one long session" {
    if (!opts.bench) return error.SkipZigTest;
    std.debug.print("\n", .{});
    try longSession(10, 10);
    try longSession(60, 25);
    try longSession(200, 30);
}

/// `n` sessions running at once, each with a long history; one shown.
fn manySessions(n: usize, turns: usize) !void {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try open(gpa, &env);
    defer ct.freeApp(a);
    var list: [16]*state.Session = undefined;
    for (0..n) |i| {
        list[i] = session(a, i + 1, turns, 25);
        startTurn(list[i]);
    }
    a.active = list[0];
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try window(&tester, &h);
    defer tester.deinit();
    var label: [64]u8 = undefined;
    var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "{d} sessions streaming, {d} turns each", .{ n, turns }) };
    var k: usize = 0;
    var round: usize = 0;
    while (round < 200) : (round += 1) {
        // A frame per chunk of each session, as the window gets them.
        const t0 = nowNs();
        for (list[0..n], 0..) |s, i| {
            if ((round + i) % 10 == 0) toolInto(&s.thread, s.thread.arena.allocator(), round, true) else s.thread.apply(.{ .text = answer[k..@min(answer.len, k + 12)] }, 0);
        }
        const ap: f64 = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
        frameTimed(&tester, &st, ap);
        k += 12;
        if (k >= answer.len) k = 0;
    }
    try st.report();
}

test "perf: many sessions at once" {
    if (!opts.bench) return error.SkipZigTest;
    std.debug.print("\n", .{});
    try manySessions(1, 60);
    try manySessions(4, 60);
    try manySessions(8, 60);
}

/// The transcript's list where the slow scrolling is: flung through turns
/// never shown, jumped about as a scroll bar is dragged, its width changed
/// every frame as the sidebar is dragged, every work log open, one turn of
/// hundreds of calls; and a sidebar of hundreds of sessions.
fn listCases(turns: usize) !void {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try open(gpa, &env);
    defer ct.freeApp(a);
    const s = session(a, 1, turns, 25);
    a.active = s;
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try window(&tester, &h);
    defer tester.deinit();
    var label: [64]u8 = undefined;
    const list_id = blk: {
        var ids = tester.ctx.scroll_limit.iterator();
        var best: u64 = 0;
        var most: f64 = 0;
        while (ids.next()) |e| if (e.value_ptr.* > most) {
            most = e.value_ptr.*;
            best = e.key_ptr.*;
        };
        break :blk best;
    };
    {
        // A touchpad's fling: 2400 points a frame, through turns never built.
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "fling up, unseen turns, {d} turns", .{turns}) };
        var n: usize = 0;
        while (n < 400) : (n += 1) {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            if (!tester.ctx.applyScroll(2400)) break;
            frameTimed(&tester, &st, 0);
        }
        try st.report();
    }
    {
        // The scroll bar dragged: a far place each frame.
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "scroll bar jumps, {d} turns", .{turns}) };
        var rng = std.Random.DefaultPrng.init(7);
        for (0..120) |_| {
            const limit = tester.ctx.scroll_limit.get(list_id) orelse 0;
            tester.ctx.scroll.put(gpa, list_id, rng.random().float(f32) * limit) catch {};
            frameTimed(&tester, &st, 0);
        }
        try st.report();
    }
    {
        // The sidebar dragged: the transcript's width changes every frame,
        // and every row's height with it.
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "width changing each frame, {d} turns", .{turns}) };
        for (0..120) |i| {
            const d: f32 = @floatFromInt(i % 60);
            a.store.data.sidebar_width = 240 + d * 3;
            frameTimed(&tester, &st, 0);
        }
        try st.report();
        var w2: Stats = .{ .name = try std.fmt.bufPrint(&label, "window resized each frame, {d} turns", .{turns}) };
        for (0..60) |i| {
            const d: f32 = @floatFromInt(i % 30);
            tester.resize(1600 - d * 8, 1000);
            frameTimed(&tester, &w2, 0);
        }
        tester.resize(1600, 1000);
        try w2.report();
    }
    {
        for (0..s.thread.turns.items.len) |i| s.expanded.put(a.gpa, i, {}) catch {};
        tester.ctx.scroll.put(gpa, list_id, 0) catch {};
        for (0..3) |_| tester.frame();
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "work logs open, wheel down, {d} turns", .{turns}) };
        var n: usize = 0;
        while (n < 300) : (n += 1) {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            if (!tester.ctx.applyScroll(-600)) break;
            frameTimed(&tester, &st, 0);
        }
        try st.report();
    }
    {
        // One turn of 300 calls, its log open, its answer long.
        const big = state.Session.create(a.gpa, 99, "claude");
        big.loaded = true;
        fullTurn(big, big.thread.arena.allocator(), 300);
        big.thread.settle(1);
        big.expanded.put(a.gpa, 0, {}) catch {};
        a.workspaces.items[0].sessions.append(a.gpa, big) catch unreachable;
        a.active = big;
        for (0..4) |_| tester.frame();
        var st: Stats = .{ .name = "one turn of 300 calls, log open, wheel" };
        var n: usize = 0;
        while (n < 200) : (n += 1) {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            if (!tester.ctx.applyScroll(400)) break;
            frameTimed(&tester, &st, 0);
        }
        try st.report();
        a.active = s;
    }
    {
        // A sidebar of 300 sessions, all shown, one of them working.
        const w = a.workspaces.items[0];
        for (0..300) |i| {
            const x = state.Session.create(a.gpa, 1000 + i, "claude");
            x.saved_title = std.fmt.allocPrint(a.gpa, "Fix the report filter, take {d}", .{i}) catch unreachable;
            w.sessions.append(a.gpa, x) catch unreachable;
        }
        w.show_all = true;
        for (0..4) |_| tester.frame();
        var st: Stats = .{ .name = "sidebar of 300 sessions, idle" };
        for (0..60) |_| frameTimed(&tester, &st, 0);
        try st.report();
        var sw: Stats = .{ .name = "sidebar of 300 sessions, wheel" };
        for (0..80) |_| {
            tester.ctx.input.mouse = .{ .x = 120, .y = 500 };
            _ = tester.ctx.applyScroll(-120);
            frameTimed(&tester, &sw, 0);
        }
        try sw.report();
    }
}

test "perf: the long lists" {
    if (!opts.bench) return error.SkipZigTest;
    std.debug.print("\n", .{});
    try listCases(60);
    try listCases(200);
}

const agent = @import("../app/agent.zig");
const json = @import("../acp/json.zig");

/// Feeds the recorded line `line` through the app as the agent's reader
/// does (`rpc.handleLine` then `agent.update`); its time in ms.
fn feed(a: *App, s: *state.Session, line: []const u8) f64 {
    const t0 = nowNs();
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const msg = std.json.parseFromSliceLeaky(json.Value, arena.allocator(), line, .{}) catch return 0;
    if (std.mem.eql(u8, json.str(msg, "method") orelse "", "session/update")) agent.update(a, s, json.get(msg, "params"));
    return @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
}

fn readLines(gpa: std.mem.Allocator, path: []const u8) !struct { bytes: []u8, lines: [][]const u8 } {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30));
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |l| if (l.len > 0) try list.append(gpa, l);
    return .{ .bytes = bytes, .lines = try list.toOwnedSlice(gpa) };
}

/// Prints the slowest lines' handling, by kind.
fn slowest(lines: []const []const u8, times: []const f64) void {
    var order: [8]usize = @splat(0);
    var best: [8]f64 = @splat(-1);
    for (times, 0..) |x, i| {
        var k: usize = 0;
        while (k < 8 and best[k] >= x) : (k += 1) {}
        if (k == 8) continue;
        var j: usize = 7;
        while (j > k) : (j -= 1) {
            best[j] = best[j - 1];
            order[j] = order[j - 1];
        }
        best[k] = x;
        order[k] = i;
    }
    for (order, best) |i, x| if (x >= 0) {
        const l = lines[i];
        const at = std.mem.indexOf(u8, l, "\"sessionUpdate\":\"") orelse 0;
        const kind = if (at > 0) l[at + 17 .. @min(l.len, at + 17 + 22)] else "?";
        std.debug.print("    {d:>8.2} ms  {d:>7} KB  {s}\n", .{ x, l.len / 1000, kind });
    };
}

test "perf: a recorded session replayed" {
    if (!opts.bench or opts.bench_replay.len == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const rec = try readLines(gpa, opts.bench_replay);
    defer gpa.free(rec.bytes);
    defer gpa.free(rec.lines);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    std.debug.print("\n{d} lines, {d:.1} MB\n", .{ rec.lines.len, @as(f64, @floatFromInt(rec.bytes.len)) / 1e6 });

    // Loading it: a frame after each line, as the window asks for one.
    {
        const a = try open(gpa, &env);
        defer ct.freeApp(a);
        const s = state.Session.create(a.gpa, 1, "claude");
        a.workspaces.items[0].sessions.append(a.gpa, s) catch unreachable;
        a.active = s;
        var h: Win = .{ .a = a };
        var tester: ui.Tester = undefined;
        try window(&tester, &h);
        defer tester.deinit();
        const times = try gpa.alloc(f64, rec.lines.len);
        defer gpa.free(times);
        var st: Stats = .{ .name = "loading: a frame after each line" };
        const t0 = nowNs();
        for (rec.lines, times, 0..) |l, *x, li| {
            x.* = feed(a, s, l);
            frameTimed(&tester, &st, x.*);
            const last = st.total.items[st.total.items.len - 1];
            if (last > 16) {
                const at = std.mem.indexOf(u8, l, "\"sessionUpdate\":\"") orelse 0;
                const x2 = tester.ctx.stats;
                std.debug.print("  slow frame {d:.1} ms after line {d} ({s}, {d} KB): build {d:.1} layout {d:.1} paint {d:.1}\n", .{ last, li, if (at > 0) l[at + 17 .. @min(l.len, at + 17 + 18)] else "?", l.len / 1000, x2.build_ms, x2.layout_ms, x2.paint_ms });
            }
        }
        s.thread.settle(1);
        s.loaded = true;
        const all: f64 = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
        try st.report();
        var sum: f64 = 0;
        for (times) |x| sum += x;
        std.debug.print("  load total {d:.0} ms (handling lines {d:.0} ms), {d} turns; slowest lines:\n", .{ all, sum, s.thread.turns.items.len });
        slowest(rec.lines, times);

        var idle: Stats = .{ .name = "loaded, idle at the end" };
        for (0..60) |_| frameTimed(&tester, &idle, 0);
        try idle.report();
        var sw: Stats = .{ .name = "loaded, wheel up through all of it" };
        var n: usize = 0;
        while (n < 3000) : (n += 1) {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            if (!tester.ctx.applyScroll(240)) break;
            frameTimed(&tester, &sw, 0);
        }
        try sw.report();
        // Every work log open, wheeled through again.
        for (0..s.thread.turns.items.len) |i| s.expanded.put(a.gpa, i, {}) catch {};
        var ex: Stats = .{ .name = "loaded, work logs open, wheel down" };
        n = 0;
        while (n < 6000) : (n += 1) {
            tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
            if (!tester.ctx.applyScroll(-240)) break;
            frameTimed(&tester, &ex, 0);
        }
        try ex.report();
    }

    // Eight long sessions loaded; the user goes from one to the next,
    // three rounds, each shown from its end.
    {
        const a = try open(gpa, &env);
        defer ct.freeApp(a);
        var list: [8]*state.Session = undefined;
        for (0..8) |i| {
            list[i] = state.Session.create(a.gpa, i + 1, "claude");
            a.workspaces.items[0].sessions.append(a.gpa, list[i]) catch unreachable;
            for (rec.lines) |l| _ = feed(a, list[i], l);
            list[i].thread.settle(1);
            list[i].loaded = true;
        }
        a.active = list[0];
        var h: Win = .{ .a = a };
        var tester: ui.Tester = undefined;
        try window(&tester, &h);
        defer tester.deinit();
        var st: Stats = .{ .name = "8 sessions, switching between them" };
        var worst: f64 = 0;
        for (0..3) |_| for (list) |s| {
            a.active = s;
            a.to_end = s.key;
            var sum: f64 = 0;
            for (0..3) |_| {
                frameTimed(&tester, &st, 0);
                sum += st.total.items[st.total.items.len - 1];
            }
            worst = @max(worst, sum);
        };
        try st.report();
        std.debug.print("  worst switch (3 frames): {d:.0} ms\n", .{worst});
        // Each read through once, then each again: pictures evicted for
        // the others' decode again.
        for ([_][]const u8{ "8 sessions, each read up, first time", "8 sessions, each read up, again" }) |name| {
            var sw: Stats = .{ .name = name };
            for (list) |s| {
                a.active = s;
                a.to_end = s.key;
                for (0..3) |_| tester.frame();
                for (0..400) |_| {
                    tester.ctx.input.mouse = .{ .x = 1000, .y = 400 };
                    if (!tester.ctx.applyScroll(240)) break;
                    frameTimed(&tester, &sw, 0);
                }
            }
            try sw.report();
        }
    }

    // Running live: the lines come as a turn's would, in `n` sessions
    // at once, a frame after each.
    for ([_]usize{ 1, 4, 8 }) |n| {
        const a = try open(gpa, &env);
        defer ct.freeApp(a);
        var list: [8]*state.Session = undefined;
        for (0..n) |i| {
            list[i] = state.Session.create(a.gpa, i + 1, "claude");
            a.workspaces.items[0].sessions.append(a.gpa, list[i]) catch unreachable;
            list[i].loaded = true;
        }
        a.active = list[0];
        var h: Win = .{ .a = a };
        var tester: ui.Tester = undefined;
        try window(&tester, &h);
        defer tester.deinit();
        var label: [64]u8 = undefined;
        var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "live in {d} session(s), a frame per line", .{n}) };
        const t0 = nowNs();
        for (rec.lines) |l| for (list[0..n]) |s| {
            const ap = feed(a, s, l);
            frameTimed(&tester, &st, ap);
        };
        const all: f64 = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
        try st.report();
        std.debug.print("  {d} lines in {d:.0} ms\n", .{ rec.lines.len * n, all });
    }
}

test "perf: the settings file saved" {
    if (!opts.bench) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "store.json" });
    defer gpa.free(path);
    inline for (.{ 100, 500, 2000 }) |n| {
        var st = @import("../host/store.zig").Store.init(gpa, io, path);
        defer st.deinit();
        for (0..n) |i| {
            var id: [40]u8 = undefined;
            st.putSession(.{ .id = try std.fmt.bufPrint(&id, "0b7c1e2a-{d:0>8}", .{i}), .agent = "claude", .cwd = "C:\\Users\\DELL\\code\\his-web", .title = "Nâng cấp bm-pdf lên 0.1.5 và sửa lỗi hiển thị mã khoa", .updated = 1_766_000_000_000 + @as(i64, @intCast(i)) });
        }
        var best: f64 = 1e9;
        for (0..5) |_| {
            const t0 = nowNs();
            st.save();
            best = @min(best, @as(f64, @floatFromInt(nowNs() - t0)) / 1e6);
        }
        const t1 = nowNs();
        st.putSession(.{ .id = "0b7c1e2a-00000001", .agent = "claude", .cwd = "x", .updated = 1 });
        const put: f64 = @as(f64, @floatFromInt(nowNs() - t1)) / 1e6;
        std.debug.print("store: {d} sessions, save {d:.2} ms, putSession {d:.3} ms\n", .{ n, best, put });
    }
}

/// A terminal printing `per_frame` lines a frame under a session of
/// `turns` turns, shown: the whole window's frames as the output comes.
fn terminalFlood(turns: usize, per_frame: usize) !void {
    const terminal = @import("terminal");
    terminal.library.load(std.testing.allocator, io) catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try open(gpa, &env);
    defer ct.freeApp(a);
    const s = session(a, 1, turns, 25);
    a.active = s;
    a.page = .session;
    // A terminal with no program, fed here as a program's output.
    const term = try terminal.Terminal.create(gpa, io, .{ .no_program = true });
    const x = try gpa.create(@import("../app/terms.zig").Term);
    x.* = .{ .term = term, .dir = try gpa.dupe(u8, "/work/demo"), .folder = try gpa.dupe(u8, "demo") };
    try a.terms.list.append(gpa, x);
    a.terms.open = true;
    var h: Win = .{ .a = a };
    var tester: ui.Tester = undefined;
    try window(&tester, &h);
    defer tester.deinit();
    var label: [64]u8 = undefined;
    var st: Stats = .{ .name = try std.fmt.bufPrint(&label, "terminal {d} lines/frame, session {d} turns", .{ per_frame, turns }) };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (0..200) |round| {
        out.clearRetainingCapacity();
        for (0..per_frame) |i| try out.print(gpa, "\x1b[32m PASS \x1b[0m src/components/table/column-{d}.test.tsx \x1b[2m({d} ms)\x1b[0m\r\n", .{ round * per_frame + i, i % 97 });
        const t0 = nowNs();
        term.feed(out.items);
        const ap: f64 = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
        frameTimed(&tester, &st, ap);
    }
    try st.report();
}

test "perf: a terminal flooding under a session" {
    if (!opts.bench) return error.SkipZigTest;
    std.debug.print("\n", .{});
    try terminalFlood(10, 1);
    try terminalFlood(10, 300);
    try terminalFlood(200, 300);
}
