//! The transcript as a virtual list: a mouse wheel scrolls it up from its
//! end, however long it is.
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("../design/tokens.zig");
const thread = @import("thread.zig");
const state = @import("../app/state.zig");
const ct = @import("changes_test.zig");
const App = @import("../app/app.zig").App;
const pins = @import("../app/pins.zig");

const TH = struct {
    a: *App,
    s: *state.Session,
    fn view(h: *TH, c: *ui.Context) void {
        ui.themes.apply(c, t.theme());
        const col = ui.div(c).column().sizeFull().bg(t.background_100);
        defer col.end();
        thread.draw(h.a, c, h.s);
    }
};

test "a long transcript scrolls up from its end by the wheel" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const s = state.Session.create(gpa, 1, "x");
    defer s.destroy();
    const answer = "## Done\n\nI changed the report.\n\n```ts\nconst a = 1;\nconst b = 2;\nconst c = 3;\n```\n\n- one\n- two\n- three\n";
    for (0..60) |i| {
        s.thread.apply(.{ .user_text = if (i % 2 == 0) "fix the report" else "and the tests" }, 0);
        s.thread.apply(.{ .text = answer }, 0);
    }
    s.thread.settle(1);
    var h: TH = .{ .a = a, .s = s };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, TH.view), .{ .width = 900, .height = 600, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..4) |_| tester.frame();
    var ids = tester.ctx.scroll_limit.iterator();
    var list: u64 = 0;
    var most: f64 = 0;
    while (ids.next()) |e| if (e.value_ptr.* > most) {
        most = e.value_ptr.*;
        list = e.key_ptr.*;
    };
    const end = tester.ctx.scroll.get(list) orelse 0;
    try std.testing.expect(end > 1000);
    tester.moveTo(450, 300);
    for (0..5) |_| tester.wheel(450, 300, 100);
    tester.advance(1);
    for (0..3) |_| tester.frame();
    const now = tester.ctx.scroll.get(list) orelse 0;
    // Five notches of 100 points: the rows above, measured as they come
    // into view, take some of it; the rest moves the view.
    try std.testing.expect(end - now >= 300);
}

/// A window on a session of its own, the same as its twin's: one keeps
/// its settled turns' boxes (`ui.memo`), one builds them every frame.
const Twin = struct {
    h: TH,
    env: std.process.Environ.Map,
    tester: ui.Tester,
    keeps: bool,

    fn init(w: *Twin, keeps: bool) !void {
        const gpa = std.testing.allocator;
        w.keeps = keeps;
        w.env = .init(gpa);
        const a = try ct.makeApp(gpa, &w.env);
        w.h = .{ .a = a, .s = state.Session.create(gpa, 1, "x") };
        a.active = w.h.s;
        w.fill("one");
        try w.tester.init(gpa, .init(&w.h, TH.view), .{ .width = 900, .height = 600, .theme = t.theme(), .dark = true });
    }

    fn deinit(w: *Twin) void {
        w.tester.deinit();
        w.h.a.active = null;
        w.h.s.destroy();
        ct.freeApp(w.h.a);
        w.env.deinit();
    }

    /// Twelve turns, `word` said in each.
    fn fill(w: *Twin, word: []const u8) void {
        const th = &w.h.s.thread;
        for (0..12) |i| {
            var id: [16]u8 = undefined;
            var say: [256]u8 = undefined;
            th.apply(.{ .user_text = if (i % 2 == 0) "fix the report" else "see https://a.io/x and the tests" }, 0);
            th.apply(.{ .tool_call = .{ .id = std.fmt.bufPrint(&id, "c{d}", .{i}) catch unreachable, .kind = "read", .status = "completed" } }, 0);
            th.apply(.{ .text = std.fmt.bufPrint(&say, "## Done {s}\n\nI changed [it](https://a.io).\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```ts\nconst a = 1;\n```\n", .{word}) catch unreachable }, 0);
        }
        th.settle(1);
    }
};

const Twins = struct {
    kept: Twin,
    built: Twin,

    fn each(p: *Twins) [2]*Twin {
        return .{ &p.kept, &p.built };
    }

    /// `n` frames, the pointer at (x, y), each painted alike.
    fn frames(p: *Twins, n: usize) !void {
        defer thread.keeps = true;
        for (0..n) |_| {
            for (p.each()) |w| {
                thread.keeps = w.keeps;
                w.tester.frame();
            }
            try p.same();
        }
    }

    fn move(p: *Twins, x: f32, y: f32) !void {
        defer thread.keeps = true;
        for (p.each()) |w| {
            thread.keeps = w.keeps;
            w.tester.moveTo(x, y);
        }
        try p.frames(4);
    }

    fn same(p: *Twins) !void {
        const x = p.kept.tester.instances.items;
        const y = p.built.tester.instances.items;
        try std.testing.expectEqual(y.len, x.len);
        try std.testing.expect(std.mem.eql(u8, std.mem.sliceAsBytes(x), std.mem.sliceAsBytes(y)));
    }
};

test "settled turns kept from frame to frame show what they would built each frame" {
    const gpa = std.testing.allocator;
    var p: Twins = undefined;
    try p.kept.init(true);
    defer p.kept.deinit();
    try p.built.init(false);
    defer p.built.deinit();
    defer t.use(true, .green);
    try p.frames(8);
    // They are kept: fewer boxes are built than the twin builds.
    try std.testing.expect(p.kept.tester.ctx.island.memos.count() > 0);

    // The wheel, up through the turns.
    for (0..40) |_| {
        for (p.each()) |w| {
            w.tester.ctx.input.mouse = .{ .x = 450, .y = 300 };
            _ = w.tester.ctx.applyScroll(90);
        }
        try p.frames(1);
    }
    try p.frames(6);
    // The pointer over prompts, links, answers and their buttons.
    var y: f32 = 20;
    while (y < 600) : (y += 37) {
        try p.move(780, y);
        try p.move(120, y);
    }
    // Work logs opened and folded again.
    for (0..2) |_| {
        for (p.each()) |w| for (0..12) |i| if (!w.h.s.expanded.remove(i)) try w.h.s.expanded.put(gpa, i, {});
        try p.frames(5);
    }
    // The colors, the window's width.
    t.use(false, .blue);
    try p.frames(5);
    for (p.each()) |w| w.tester.size = .{ .w = 700, .h = 500 };
    try p.frames(5);
    // The session loads again, its turns as long as before.
    for (p.each()) |w| {
        w.h.s.thread.reset();
        w.fill("two");
    }
    try p.frames(20);
}

test "a long file name is cut in its middle and keeps its extension" {
    const gpa = std.testing.allocator;
    const comp = @import("../design/components.zig");
    const V = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            ui.themes.apply(c, t.theme());
        }
    };
    var v: V = .{};
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&v, V.view), .{ .width = 400, .height = 200, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    tester.frame();
    const c = &tester.ctx;
    const style: ui.TextStyle = .{ .size = 13 };
    const name = "bao-cao-tong-hop-ket-qua-kham-chua-benh-quy-4-nam-2026-ban-chinh-thuc-final-v3.xlsx";
    const cut = comp.shorten(c, name, style, 200, .middle);
    try std.testing.expect(std.mem.endsWith(u8, cut, "-v3.xlsx"));
    try std.testing.expect(std.mem.startsWith(u8, cut, "bao-cao"));
    try std.testing.expect(std.mem.indexOf(u8, cut, "…") != null);
    try std.testing.expect(c.text.width(cut, style) <= 201);
    // Short enough: whole.
    try std.testing.expectEqualStrings("a.ts", comp.shorten(c, "a.ts", style, 200, .middle));
    // At the end, by letters, never inside one.
    const vi = comp.shorten(c, "Tối ưu render danh sách bệnh nhân rất dài", style, 120, .end);
    try std.testing.expect(std.mem.endsWith(u8, vi, "…"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(vi));
}

test "a reader scrolled up stays there as the agent writes, and another session opens" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const s = state.Session.create(gpa, 1, "x");
    defer s.destroy();
    const answer = "## Done\n\nI changed the report.\n\n- one\n- two\n- three\n";
    for (0..40) |_| {
        s.thread.apply(.{ .user_text = "fix the report" }, 0);
        s.thread.apply(.{ .text = answer }, 0);
    }
    s.thread.settle(1);
    s.thread.apply(.{ .user_text = "and the tests" }, 2);
    var h: TH = .{ .a = a, .s = s };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, TH.view), .{ .width = 900, .height = 600, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..4) |_| tester.frame();
    var ids = tester.ctx.scroll_limit.iterator();
    var list: u64 = 0;
    var most: f64 = 0;
    while (ids.next()) |e| if (e.value_ptr.* > most) {
        most = e.value_ptr.*;
        list = e.key_ptr.*;
    };
    tester.moveTo(450, 300);
    for (0..8) |_| tester.wheel(450, 300, 100);
    tester.advance(1);
    for (0..3) |_| tester.frame();
    const read_at = tester.ctx.scroll.get(list).?;
    try std.testing.expect(tester.ctx.scroll_limit.get(list).? - read_at > 400);
    // The answer streams in, and another session is opened elsewhere.
    for (0..20) |_| {
        s.thread.apply(.{ .text = "More of the answer, a line at a time.\n\n" }, 3);
        tester.frame();
    }
    a.to_end = 99;
    for (0..3) |_| tester.frame();
    try std.testing.expectEqual(read_at, tester.ctx.scroll.get(list).?);
    try std.testing.expectEqual(@as(?u64, 99), a.to_end);
    // A prompt the reader sends takes them to the end.
    a.to_end = s.key;
    for (0..4) |_| tester.frame();
    try std.testing.expectEqual(@as(?u64, null), a.to_end);
    try std.testing.expect(tester.ctx.scroll_limit.get(list).? - tester.ctx.scroll.get(list).? < 1);
}

test "a pinned answer is listed at the top, and picking it scrolls to it" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const s = state.Session.create(gpa, 1, "x");
    defer s.destroy();
    s.id = try gpa.dupe(u8, "sess-1");
    a.store.putSession(.{ .id = "sess-1", .agent = "claude", .cwd = "/tmp" });
    const answer = "## Done\n\nI changed the report.\n\n- one\n- two\n- three\n- four\n";
    for (0..40) |i| {
        s.thread.apply(.{ .user_text = if (i == 5) "rename the export button" else "and the tests" }, 0);
        s.thread.apply(.{ .text = answer }, 0);
    }
    s.thread.settle(1);
    var h: TH = .{ .a = a, .s = s };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, TH.view), .{ .width = 900, .height = 600, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..4) |_| tester.frame();
    // Nothing pinned: no button.
    try std.testing.expect(!tester.containsText("Session start"));
    pins.toggle(a, s, 5);
    try std.testing.expect(pins.has(a, s, 5));
    try std.testing.expectEqualStrings("rename the export button", a.store.session("sess-1").?.pins[0].label);
    for (0..3) |_| tester.frame();
    // At the end, turn 5 is far above.
    try std.testing.expect(!tester.containsText("rename the export button"));
    try tester.clickText("1");
    for (0..2) |_| tester.frame();
    try std.testing.expect(tester.containsText("Session start"));
    const item = tester.findText("rename the export button").?;
    tester.click(item.x + item.w / 2, item.y + item.h / 2);
    for (0..4) |_| tester.frame();
    // The menu shut; the turn itself in view, and it stays as frames go.
    try std.testing.expect(!tester.containsText("Session start"));
    try std.testing.expect(tester.containsText("rename the export button"));
    tester.advance(1);
    for (0..4) |_| tester.frame();
    try std.testing.expect(tester.containsText("rename the export button"));
    // Unpinned: the button goes.
    pins.toggle(a, s, 5);
    try std.testing.expectEqual(@as(usize, 0), pins.list(a, s).len);
}

const HeaderView = struct {
    a: *App,
    fn view(h: *HeaderView, c: *ui.Context) void {
        ui.themes.apply(c, t.theme());
        const col = ui.div(c).column().sizeFull().bg(t.background_100);
        defer col.end();
        @import("shell.zig").header(h.a, c);
    }
};

test "the header shows the branch's pull request, and none without one" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const w = a.workspaces.items[0];
    const s = state.Session.create(gpa, 1, "x");
    try w.sessions.append(gpa, s);
    s.thread.apply(.{ .user_text = "fix it" }, 0);
    s.thread.apply(.{ .text = "done" }, 0);
    s.thread.settle(1);
    a.active = s;
    defer a.active = null;
    w.setBranch(try gpa.dupe(u8, "fix/popup"));
    var h: HeaderView = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, HeaderView.view), .{ .width = 900, .height = 120, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    tester.frame();
    try std.testing.expect(!tester.containsText("#42"));
    w.setPr(.{ .number = 42, .url = try gpa.dupe(u8, "https://github.com/o/r/pull/42"), .state = .open }, try gpa.dupe(u8, "fix/popup"));
    tester.frame();
    try std.testing.expect(tester.containsText("#42"));
    // Another branch checked out: that pull request is not its.
    w.setBranch(try gpa.dupe(u8, "main"));
    tester.frame();
    try std.testing.expect(!tester.containsText("#42"));
}

test "a pin too long for its menu is cut with an ellipsis" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const s = state.Session.create(gpa, 1, "x");
    defer s.destroy();
    s.id = try gpa.dupe(u8, "sess-1");
    a.store.putSession(.{ .id = "sess-1", .agent = "claude", .cwd = "/tmp" });
    s.thread.apply(.{ .user_text = "sddasdasdasdsadasdsadasdasdsadsadsadasdasdasdsadasdadasdsadasdsadasd" }, 0);
    s.thread.apply(.{ .text = "Done." }, 0);
    s.thread.settle(1);
    var h: TH = .{ .a = a, .s = s };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, TH.view), .{ .width = 900, .height = 600, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..3) |_| tester.frame();
    pins.toggle(a, s, 0);
    for (0..3) |_| tester.frame();
    try tester.clickText("1");
    for (0..3) |_| tester.frame();
    const start = tester.findText("Session start").?;
    var found = false;
    for (tester.ctx.nodes.items) |n| switch (n.content) {
        // The prompt itself, in the thread, starts the same and wraps: the
        // menu's is the one cut.
        .text => |tx| if (std.mem.startsWith(u8, tx.str, "sddas") and std.mem.endsWith(u8, tx.str, "…")) {
            found = true;
            // Inside the menu: no further right than its widest (360).
            try std.testing.expect(n.rect.x + n.rect.w <= start.x - 24 + 360);
        },
        else => {},
    };
    try std.testing.expect(found);
}
