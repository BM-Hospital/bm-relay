//! A subagent watched beside the session: its name, how it is doing, the
//! task it was handed, its own log as it works (following its end), and
//! its report once done. Opened from its step in the work log, in the
//! changes panel's place; chips switch between the subagents of the turn.
const std = @import("std");
const ui = @import("myzig").ui;
const app_mod = @import("../app/app.zig");
const state = @import("../app/state.zig");
const transcript = @import("../model/transcript.zig");
const tools = @import("../model/tools.zig");
const timeline = @import("timeline.zig");
const t = @import("../design/tokens.zig");
const comp = @import("../design/components.zig");

const App = app_mod.App;
const Session = state.Session;
const Tool = transcript.Tool;

/// Which call's subagent is watched: its session, and the call's id.
pub const Watch = struct {
    session: u64,
    buf: [128]u8 = undefined,
    len: usize = 0,

    pub fn id(w: *const Watch) []const u8 {
        return w.buf[0..w.len];
    }
};

/// Whether `x` hands work to a subagent, whose log can be watched.
pub fn isAgent(x: *const Tool) bool {
    return tools.delegated(x) != null or std.mem.eql(u8, x.name, "subagent_session");
}

/// Watches `x`'s subagent; again on the one watched, closes.
pub fn open(a: *App, s: *Session, x: *const Tool) void {
    if (watching(a, s, x)) return close(a);
    var w: Watch = .{ .session = s.key };
    w.len = @min(x.id.len, w.buf.len);
    @memcpy(w.buf[0..w.len], x.id[0..w.len]);
    a.watch = w;
    a.redraw();
}

pub fn close(a: *App) void {
    a.watch = null;
    a.redraw();
}

pub fn watching(a: *const App, s: *const Session, x: *const Tool) bool {
    const w = a.watch orelse return false;
    return w.session == s.key and std.mem.eql(u8, w.id(), x.id);
}

/// The watched call, if its session is the one shown and still has it.
pub fn target(a: *App) ?struct { s: *Session, x: *Tool } {
    const w = a.watch orelse return null;
    const s = a.active orelse return null;
    if (s.key != w.session) return null;
    const x = s.thread.findTool(w.id()) orelse return null;
    return .{ .s = s, .x = x };
}

const Look = struct { label: []const u8, color: ui.Color };

fn look(s: *const Session, x: *const Tool) Look {
    if (asking(s)) |id| if (holds(x, id)) return .{ .label = "Waiting for you", .color = t.amber_700 };
    if (tools.failed(x)) return .{ .label = "Failed", .color = t.red_900 };
    if (tools.stopped(x)) return .{ .label = "Stopped", .color = t.gray_700 };
    if (tools.live(x)) return .{ .label = "Working", .color = t.green_900 };
    return .{ .label = "Done", .color = t.gray_700 };
}

fn asking(s: *const Session) ?[]const u8 {
    const p = s.permission orelse return null;
    return p.tool.id;
}

/// Whether call `id` is `x`'s, or one of its subagent's.
fn holds(x: *const Tool, id: []const u8) bool {
    if (std.mem.eql(u8, x.id, id)) return true;
    for (x.children.items) |it| if (it == .tool and holds(it.tool, id)) return true;
    return false;
}

/// The subagents of the session's last turn, the watched one among them.
fn others(ar: std.mem.Allocator, s: *Session, watched: *Tool) []*Tool {
    var out: std.ArrayList(*Tool) = .empty;
    if (s.thread.last()) |turn| for (turn.items.items) |it| if (it == .tool and isAgent(it.tool)) out.append(ar, it.tool) catch {};
    for (out.items) |x| if (x == watched) return out.items;
    out.insert(ar, 0, watched) catch {};
    return out.items;
}

pub fn draw(a: *App, c: *ui.Context) void {
    const w = target(a) orelse return close(a);
    const s = w.s;
    const x = w.x;
    const d = tools.delegated(x) orelse [2][]const u8{ x.title, "" };
    const lk = look(s, x);
    {
        const row = ui.div(c).row().wFull().h(44).pl(16).pr(10).gap(10).itemsCenter();
        defer row.end();
        comp.icon(c, "user", .{ .size = 14, .color = t.pink_900 });
        {
            const n = ui.div(c).row().grow().w(0).gap(10).itemsCenter().clip();
            defer n.end();
            ui.text(c, d[0], .{ .size = 13, .weight = .semibold });
            status(c, lk, tools.live(x));
            const steps = x.childCount();
            ui.text(c, c.print("{d} step{s}", .{ steps, if (steps == 1) "" else "s" }), .{ .size = 12, .color = t.gray_700 });
        }
        if (comp.iconButton(c, "x", 14, "Close")) return close(a);
    }
    chips(a, c, s, x);
    if (d[1].len > 0) {
        const task = ui.div(c).column().wFull().px(16).pb(10).gap(4);
        defer task.end();
        ui.text(c, "Task", .{ .size = 11, .weight = .medium, .color = t.gray_700 });
        const box = ui.div(c).wFull().maxH(96).clip();
        c.node(box.index).style.selectable = true;
        ui.text(c, d[1], .{ .size = 12, .color = t.gray_900, .wrap = true, .leading = 1.4 });
        box.end();
    }
    comp.hairline(c);
    // Its log, following its end as it works, until scrolled.
    _ = c.open(.{ .direction = .column, .width = .fill, .grow = 1, .height = .{ .px = 0 }, .scroll = true, .follow_end = true, .padding = .{ .left = 12, .right = 16, .top = 10, .bottom = 16 } }, null);
    defer c.end();
    if (x.children.items.len == 0) {
        const e = ui.div(c).row().wFull().h(30).gap(10).itemsCenter().pl(4);
        defer e.end();
        if (tools.live(x)) comp.spinner(c, 13);
        ui.text(c, if (tools.live(x)) "Starting…" else "It took no steps.", .{ .size = 13, .color = t.gray_700 });
    } else timeline.drawLog(a, c, s, x, asking(s));
    if (!tools.live(x)) if (tools.report(c.alloc(), x)) |text| {
        ui.div(c).wFull().h(12).end();
        const r = ui.div(c).column().wFull().px(14).py(12).gap(6).rounded(10).bg(t.background_200).border(t.alpha_200);
        defer r.end();
        ui.text(c, "Report", .{ .size = 11, .weight = .medium, .color = t.gray_700 });
        _ = ui.markdown(c, std.mem.trim(u8, text, " \r\n\t"), .{ .size = 13 });
    };
}

fn status(c: *ui.Context, lk: Look, live: bool) void {
    const chip = ui.div(c).row().h(20).px(7).gap(6).itemsCenter().rounded(10).bg(lk.color.alpha(0.12));
    defer chip.end();
    if (live) comp.spinnerIn(c, 10, lk.color) else comp.dot(c, lk.color);
    ui.text(c, lk.label, .{ .size = 11, .weight = .medium, .color = lk.color });
}

/// The turn's subagents, to switch between: a dot by how each is doing.
fn chips(a: *App, c: *ui.Context, s: *Session, watched: *Tool) void {
    const list = others(c.alloc(), s, watched);
    if (list.len < 2) return;
    _ = c.open(.{ .direction = .row, .width = .fill, .scroll = true, .wheel_with_shift = true, .scrollbar = false, .gap = 6, .padding = .{ .left = 16, .right = 16, .bottom = 10 } }, null);
    defer c.end();
    for (list) |x| {
        c.keyed(x.id);
        const on = x == watched;
        const lk = look(s, x);
        const b = ui.div(c).row().h(26).px(10).gap(6).itemsCenter().rounded(13).border(if (on) t.alpha_400 else t.alpha_200).control();
        if (on) _ = b.bg(t.alpha_200) else _ = b.hover(t.alpha_100);
        if (tools.live(x)) comp.spinnerIn(c, 10, lk.color) else comp.dot(c, lk.color);
        const name = (tools.delegated(x) orelse [2][]const u8{ x.title, "" })[0];
        ui.text(c, name, .{ .size = 12, .color = if (on) t.gray_1000 else t.gray_900 });
        b.end();
        if (b.hovered()) c.cursor = .hand;
        if (!on and comp.press(b)) open(a, s, x);
    }
}
