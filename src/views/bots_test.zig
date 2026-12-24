const std = @import("std");
const ui = @import("myzig").ui;
const App = @import("../app/app.zig").App;
const state = @import("../app/state.zig");
const t = @import("../design/tokens.zig");
const ct = @import("changes_test.zig");
const bots = @import("bots.zig");
const agent = @import("../app/agent.zig");

/// The system's app: the window reads only whether it shows dark (Windows).
var system: @import("myzig").App = undefined;

fn makeApp(gpa: std.mem.Allocator, env: *std.process.Environ.Map) !*App {
    const a = try ct.makeApp(gpa, env);
    if (@hasField(@import("myzig").App, "dark")) system.dark = true;
    a.app = &system;
    return a;
}

const AView = struct {
    a: *App,
    fn view(h: *AView, c: *ui.Context) void {
        @import("root.zig").view(h.a, c);
    }
};

test "the Agents page says which agents are here, and a bot is made and told its manner" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // npx is here (Claude Code, Codex and pi start with it), Gemini CLI too;
    // nothing is signed in.
    const exe = if (@import("builtin").os.tag == .windows) ".exe" else "";
    inline for (.{ "npx", "gemini" }) |n| (try tmp.dir.createFile(io, n ++ exe, .{})).close(io);
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    try env.put("PATH", dir);
    try env.put("HOME", dir);
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    var h: AView = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, AView.view), .{ .width = 1200, .height = 1500, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    bots.open(a);
    for (0..3) |_| tester.frame();
    try std.testing.expect(tester.containsText("On this computer"));
    try std.testing.expect(tester.containsText("Run `claude` once and sign in"));
    try std.testing.expect(tester.containsText("`opencode` is not on the PATH"));
    try std.testing.expect(tester.containsText("No bots yet"));
    // A new bot: named, on Codex, with a manner.
    try tester.clickText("New bot");
    for (0..2) |_| tester.frame();
    a.bots.name.set("Code Reviewer");
    a.bots.persona.?.setText("You review changes and never edit files.");
    // The form's choice, under the list's row of the same name.
    var last: ?ui.Rect = null;
    for (tester.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, "Codex")) {
            last = n.rect;
        },
        else => {},
    };
    tester.click(last.?.x + last.?.w / 2, last.?.y + last.?.h / 2);
    for (0..2) |_| tester.frame();
    try tester.clickText("Save");
    for (0..2) |_| tester.frame();
    try std.testing.expectEqual(@as(usize, 1), a.store.data.bots.len);
    const b = a.store.data.bots[0];
    try std.testing.expectEqualStrings("code-reviewer", b.id);
    try std.testing.expectEqualStrings("codex", b.agent);
    try std.testing.expect(tester.containsText("Code Reviewer"));
    // Its session is told Settings' instructions, then its manner; Codex
    // takes them in the first prompt, not with the session.
    a.store.data.instructions = "Be brief.";
    const s = state.Session.create(gpa, 99, "codex");
    defer s.destroy();
    s.bot = try gpa.dupe(u8, "code-reviewer");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Be brief.\n\nYou review changes and never edit files.", agent.instructionsFor(a, arena.allocator(), s));
    try std.testing.expect(!agent.takesInstructions(a, s));
}

test "the sidebar's Chat tab lists chats as before; Super Agent, leads and their tasks" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const w = a.workspaces.items[0];
    // On no agent: opened, none starts.
    const plain = state.Session.create(gpa, a.newKey(), "none");
    plain.saved_title = try gpa.dupe(u8, "Fix the login bug");
    try w.sessions.append(gpa, plain);
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    lead.saved_title = try gpa.dupe(u8, "Split the refactor");
    try w.sessions.append(gpa, lead);
    const task = state.Session.create(gpa, a.newKey(), "none");
    task.task = 1;
    task.saved_title = try gpa.dupe(u8, "Move tokens into the store");
    try w.sessions.append(gpa, task);
    a.active = plain;
    defer a.active = null;
    var h: AView = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, AView.view), .{ .width = 1280, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..3) |_| tester.frame();
    try std.testing.expect(tester.containsText("Fix the login bug"));
    try std.testing.expect(!tester.containsText("Split the refactor"));
    try std.testing.expect(!tester.containsText("Agents & bots"));
    try clickNamed(&tester, "Super Agent");
    for (0..3) |_| tester.frame();
    try std.testing.expectEqual(state.Side.super, a.side);
    try std.testing.expect(a.active == lead);
    try std.testing.expect(tester.containsText("Agents & bots"));
    try std.testing.expect(tester.containsText("Move tokens into the store"));
    try std.testing.expect(!tester.containsText("Fix the login bug"));
    try clickNamed(&tester, "Chat");
    for (0..3) |_| tester.frame();
    try std.testing.expect(a.active == plain);
}

test "a task's approval is answered in its lead's session" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const w = a.workspaces.items[0];
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    lead.saved_title = try gpa.dupe(u8, "Split the refactor");
    try w.sessions.append(gpa, lead);
    const child = state.Session.create(gpa, a.newKey(), "codex");
    child.task = 1;
    child.depth = 1;
    try w.sessions.append(gpa, child);
    const orchestra = @import("../app/orchestra.zig");
    const tk = try gpa.create(orchestra.Task);
    tk.* = .{ .id = 1, .parent = lead.key, .child = child.key, .agent = try gpa.dupe(u8, "codex"), .title = try gpa.dupe(u8, "Run the tests"), .prompt = try gpa.dupe(u8, "x"), .depth = 1, .status = .running };
    try a.tasks.append(gpa, tk);
    const p = try gpa.create(state.Pending);
    p.* = .{ .arena = .init(gpa), .request = .null, .tool = .{ .id = "c1", .name = "", .kind = "execute", .title = "npm test", .status = "pending", .input = null }, .options = &.{}, .preview = null };
    const opts = try p.arena.allocator().alloc(@TypeOf(p.options[0]), 2);
    opts[0] = .{ .id = "ok", .name = "Allow", .kind = "allow_once" };
    opts[1] = .{ .id = "no", .name = "Reject", .kind = "reject_once" };
    p.options = opts;
    child.permission = p;
    a.active = lead;
    a.side = .super;
    a.page = .session;
    defer a.active = null;
    var h: AView = .{ .a = a };
    var tester: ui.Tester = undefined;
    try tester.init(gpa, .init(&h, AView.view), .{ .width = 1280, .height = 860, .theme = t.theme(), .dark = true });
    defer tester.deinit();
    for (0..3) |_| tester.frame();
    try std.testing.expect(tester.containsText("t1 · Run the tests"));
    try std.testing.expect(tester.containsText("Run"));
    try tester.clickText("Deny");
    for (0..3) |_| tester.frame();
    try std.testing.expect(child.permission == null);
    try std.testing.expect(!tester.containsText("t1 · Run the tests"));
}

/// Clicks the box assistive technology knows by `label`: a button drawn as
/// an icon, named by its description.
fn clickNamed(tester: *ui.Tester, label: []const u8) !void {
    tester.ctx.access.enabled = true;
    tester.frame();
    var it = tester.ctx.access.described.iterator();
    while (it.next()) |e| if (e.value_ptr.label) |l| if (std.mem.eql(u8, l, label)) {
        const r = tester.ctx.rects.get(e.key_ptr.*) orelse continue;
        tester.click(r.x + r.w / 2, r.y + r.h / 2);
        return;
    };
    return error.NotFound;
}
