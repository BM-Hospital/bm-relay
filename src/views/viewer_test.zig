//! Pictures in the transcript and the composer: their proportions, and
//! shown large by a click.
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("../design/tokens.zig");
const thread = @import("thread.zig");
const composer = @import("composer.zig");
const viewer = @import("viewer.zig");
const draft = @import("../app/draft.zig");
const state = @import("../app/state.zig");
const ct = @import("changes_test.zig");
const App = @import("../app/app.zig").App;

const H = struct {
    a: *App,
    s: *state.Session,
    fn view(h: *H, c: *ui.Context) void {
        ui.themes.apply(c, t.theme());
        const col = ui.div(c).column().sizeFull().bg(t.background_100);
        defer col.end();
        thread.draw(h.a, c, h.s);
        composer.draw(h.a, c);
        viewer.draw(h.a, c);
    }
};

/// The pictures of the last frame, each `ratio` times as wide as high.
fn pictures(tester: *ui.Tester, ratio: f32) !usize {
    var n: usize = 0;
    for (tester.ctx.nodes.items) |x| if (x.content == .image and x.content.image.bytes.len > 0) {
        n += 1;
        try std.testing.expectApproxEqAbs(ratio, x.rect.w / x.rect.h, 0.1);
        try std.testing.expect(x.rect.w <= tester.size.w);
    };
    return n;
}

fn first(tester: *ui.Tester) ui.Rect {
    for (tester.ctx.nodes.items) |x| if (x.content == .image and x.content.image.bytes.len > 0) return x.rect;
    unreachable;
}

test "pictures keep their proportions, and a click shows one large" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const s = state.Session.create(gpa, 1, "x");
    defer s.destroy();
    a.active = s;
    defer a.active = null;

    // 1600 × 400: wider than the column.
    const px = try gpa.alloc(u8, 1600 * 400 * 4);
    defer gpa.free(px);
    @memset(px, 255);
    const png = try ui.png.encode(gpa, .{ .bytes = px, .width = 1600, .height = 400 });
    defer gpa.free(png);
    const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png);
    s.thread.apply(.{ .user_text = "look" }, 0);
    s.thread.apply(.{ .user_image = .{ .mime = "image/png", .data = b64 } }, 0);
    s.thread.apply(.{ .text = "Here:" }, 0);
    s.thread.apply(.{ .agent_image = .{ .mime = "image/png", .data = b64 } }, 0);
    s.thread.settle(1);
    try std.testing.expect(draft.attachImage(a, "image/png", png, "Pasted image"));

    var h: H = .{ .a = a, .s = s };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, H.view), .{ .width = 600, .height = 700, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    tester.text.images.sync = true;
    for (0..6) |_| tester.frame();
    // In the prompt, the answer and the composer.
    try std.testing.expectEqual(3, try pictures(&tester, 4));

    const r = first(&tester);
    tester.click(r.x + r.w / 2, r.y + r.h / 2);
    for (0..3) |_| tester.frame();
    try std.testing.expect(a.viewer.overlay.open);
    try std.testing.expectEqual(4, try pictures(&tester, 4));
    // Its session reloads: the picture stays.
    s.thread.reset();
    for (0..3) |_| tester.frame();
    try std.testing.expect(a.viewer.overlay.open);
    // A press on it keeps it; one outside closes it.
    tester.click(300, 350);
    try std.testing.expect(a.viewer.overlay.open);
    tester.click(300, 20);
    for (0..2) |_| tester.frame();
    try std.testing.expect(!a.viewer.overlay.open);
    // The composer's, closed by Escape.
    const d = first(&tester);
    tester.click(d.x + d.w / 2, d.y + d.h / 2);
    for (0..2) |_| tester.frame();
    try std.testing.expect(a.viewer.overlay.open);
    tester.key(.escape);
    tester.frame();
    try std.testing.expect(!a.viewer.overlay.open);
    try std.testing.expectEqual(1, a.attachments.items.len);
}
