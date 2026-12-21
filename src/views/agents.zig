//! The session's subagents beside it, in the changes panel's place: a list
//! of them, those at work first and the finished folded under, opened from
//! the pill under the thread; and one watched: its name, how it is doing,
//! the task it was handed, its own log as it works (following its end), and
//! its report once done, opened from the list or from its step.
const std = @import("std");
const ui = @import("myzig").ui;
const app_mod = @import("../app/app.zig");
const state = @import("../app/state.zig");
const transcript = @import("../model/transcript.zig");
const tools = @import("../model/tools.zig");
const timeline = @import("timeline.zig");
const t = @import("../design/tokens.zig");
const comp = @import("../design/components.zig");
const orchestra = @import("../app/orchestra.zig");
const sessions = @import("../app/sessions.zig");

const App = app_mod.App;
const Session = state.Session;
const Tool = transcript.Tool;

/// Which call's subagent is watched: its session, and the call's id; no
/// id for the list of them all.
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

/// The list of the session's subagents; again while it shows, closes.
pub fn openList(a: *App, s: *Session) void {
    if (a.watch) |w| if (w.session == s.key and w.len == 0) return close(a);
    a.watch = .{ .session = s.key };
    a.redraw();
}

/// The session the panel shows subagents of, if it is the one shown.
pub fn shown(a: *App) ?*Session {
    const w = a.watch orelse return null;
    const s = a.active orelse return null;
    if (s.key != w.session) return null;
    if (w.len > 0 and s.thread.findTool(w.id()) == null) return null;
    return s;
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
    if (s.key != w.session or w.len == 0) return null;
    const x = s.thread.findTool(w.id()) orelse return null;
    return .{ .s = s, .x = x };
}

pub const Look = struct { label: []const u8, color: ui.Color };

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

/// The subagents the session's turns handed work to, the newest first.
pub fn all(ar: std.mem.Allocator, s: *Session) []*Tool {
    var out: std.ArrayList(*Tool) = .empty;
    var i = s.thread.turns.items.len;
    while (i > 0) : (i -= 1) {
        const items = s.thread.turns.items[i - 1].items.items;
        var k = items.len;
        while (k > 0) : (k -= 1) if (items[k - 1] == .tool and isAgent(items[k - 1].tool)) out.append(ar, items[k - 1].tool) catch {};
    }
    return out.items;
}

/// Whether `x` works still, or waits on an answer.
fn busy(a: *App, s: *const Session, x: *const Tool) bool {
    // A task the relay handed out works on after its call came back.
    if (tools.relayed(x)) if (orchestra.ofCall(a, x)) |task| return !task.finished();
    if (asking(s)) |id| if (holds(x, id)) return true;
    return tools.live(x);
}

/// How many of the session's last turn's subagents there are, and how many
/// work still: what the pill under the thread says.
pub fn counts(a: *App, s: *Session) struct { all: usize, busy: usize, waiting: bool } {
    var n: usize = 0;
    var b: usize = 0;
    var waiting = false;
    const turn = s.thread.last() orelse return .{ .all = 0, .busy = 0, .waiting = false };
    for (turn.items.items) |it| if (it == .tool and isAgent(it.tool)) {
        n += 1;
        if (busy(a, s, it.tool)) b += 1;
        if (asking(s)) |id| if (holds(it.tool, id)) {
            waiting = true;
        };
    };
    return .{ .all = n, .busy = b, .waiting = waiting };
}

/// Under the thread while its last turn handed work to subagents: how many
/// work, or that they are done; pressed, the list of them beside.
pub fn pill(a: *App, c: *ui.Context, s: *Session) void {
    const n = counts(a, s);
    if (n.all == 0) return;
    const on = if (a.watch) |w| w.session == s.key else false;
    const tone = if (n.waiting) t.amber_700 else if (n.busy > 0) t.blue_900 else t.gray_900;
    const b = ui.div(c).row().h(28).px(10).gap(7).itemsCenter().rounded(8).bg(tone.alpha(if (on) 0.18 else 0.1)).hover(tone.alpha(0.18)).control();
    if (n.waiting) comp.dot(c, tone) else if (n.busy > 0) comp.spinnerIn(c, 12, tone) else comp.icon(c, "user", .{ .size = 13, .color = tone });
    const plural = if (n.all == 1) "" else "s";
    const words = if (n.waiting)
        c.print("A subagent waits for you", .{})
    else if (n.busy > 0)
        c.print("{d} subagent{s} working", .{ n.busy, if (n.busy == 1) "" else "s" })
    else
        c.print("{d} subagent{s} done", .{ n.all, plural });
    ui.text(c, words, .{ .size = 13, .weight = .medium, .color = tone });
    b.end();
    if (b.hovered()) c.cursor = .hand;
    ui.tooltip(c, b.interaction(), if (on) "Hide the subagents" else "Show the subagents");
    if (comp.press(b)) openList(a, s);
}

pub fn draw(a: *App, c: *ui.Context) void {
    const s = shown(a) orelse return close(a);
    if (target(a) == null) return list(a, c, s);
    watched(a, c);
}

/// Every subagent of the session: those at work, then those done, folded
/// under how many.
fn list(a: *App, c: *ui.Context, s: *Session) void {
    const xs = all(c.alloc(), s);
    {
        const row = ui.div(c).row().wFull().h(44).pl(16).pr(10).gap(10).itemsCenter();
        defer row.end();
        comp.icon(c, "user", .{ .size = 14, .color = t.pink_900 });
        {
            const n = ui.div(c).row().grow().w(0).gap(10).itemsCenter().clip();
            defer n.end();
            ui.text(c, "Subagents", .{ .size = 13, .weight = .semibold });
            ui.text(c, c.print("{d}", .{xs.len}), .{ .size = 12, .color = t.gray_700 });
        }
        if (comp.iconButton(c, "x", 14, "Close")) return close(a);
    }
    comp.hairline(c);
    _ = c.open(.{ .direction = .column, .width = .fill, .grow = 1, .height = .{ .px = 0 }, .scroll = true, .gap = 6, .padding = .{ .left = 10, .right = 10, .top = 10, .bottom = 16 } }, null);
    defer c.end();
    var done: usize = 0;
    for (xs) |x| {
        if (busy(a, s, x)) item(a, c, s, x) else done += 1;
    }
    if (done == 0) return;
    {
        const head = ui.div(c).row().h(30).px(6).gap(6).itemsCenter().rounded(6).hover(t.alpha_100).control();
        ui.text(c, c.print("Finished {d}", .{done}), .{ .size = 12, .weight = .medium, .color = t.gray_700 });
        timeline.chevron(c, !a.agents_folded, t.gray_700);
        head.end();
        if (head.hovered()) c.cursor = .hand;
        if (comp.press(head)) {
            a.agents_folded = !a.agents_folded;
            a.redraw();
        }
    }
    if (a.agents_folded) return;
    for (xs) |x| if (!busy(a, s, x)) item(a, c, s, x);
}

/// One subagent in the list: how it does, its name and task, its steps.
fn item(a: *App, c: *ui.Context, s: *Session, x: *Tool) void {
    c.keyed(x.id);
    if (tools.relayed(x)) if (orchestra.ofCall(a, x)) |task| return relayItem(a, c, s, x, task);
    const lk = look(s, x);
    const d = tools.delegated(x) orelse [2][]const u8{ x.title, "" };
    const b = ui.div(c).row().wFull().h(48).px(12).gap(10).itemsCenter().rounded(8).bg(t.alpha_100.alpha(0.5)).border(t.line).hover(t.alpha_100).control();
    {
        const m = ui.div(c).w(14).h(14).center();
        if (tools.live(x) and !std.mem.eql(u8, lk.label, "Waiting for you")) comp.spinnerIn(c, 12, lk.color) else comp.dot(c, lk.color);
        m.end();
    }
    {
        const col = ui.div(c).column().grow().w(0).gap(2).clip();
        defer col.end();
        ui.text(c, d[0], .{ .size = 13, .weight = .medium, .color = t.gray_1000 });
        if (d[1].len > 0) ui.text(c, tools.firstLine(d[1]), .{ .size = 12, .color = t.gray_700 });
    }
    const steps = x.childCount();
    ui.text(c, c.print("{d} step{s}", .{ steps, if (steps == 1) "" else "s" }), .{ .size = 12, .color = t.gray_700 });
    if (!std.mem.eql(u8, lk.label, "Done")) ui.text(c, lk.label, .{ .size = 12, .weight = .medium, .color = lk.color });
    comp.icon(c, "chevron-right", .{ .size = 12, .color = t.gray_700 });
    b.end();
    if (b.hovered()) c.cursor = .hand;
    if (comp.press(b)) open(a, s, x);
}

/// A task handed to another agent here: its bot, its title, how long it took.
fn relayItem(a: *App, c: *ui.Context, s: *Session, x: *Tool, task: *orchestra.Task) void {
    const lk = taskLook(task, a.byKey(task.child));
    const b = ui.div(c).row().wFull().h(48).px(12).gap(10).itemsCenter().rounded(8).bg(t.alpha_100.alpha(0.5)).border(t.line).hover(t.alpha_100).control();
    {
        const m = ui.div(c).w(14).h(14).center();
        if (task.status == .running and !std.mem.eql(u8, lk.label, "Waiting for you")) comp.spinnerIn(c, 12, lk.color) else comp.dot(c, lk.color);
        m.end();
    }
    {
        const col = ui.div(c).column().grow().w(0).gap(2).clip();
        defer col.end();
        ui.text(c, if (task.bot) |id| (if (a.store.bot(id)) |bt| bt.name else id) else a.agentName(task.agent), .{ .size = 13, .weight = .medium, .color = t.gray_1000 });
        ui.text(c, tools.firstLine(task.title), .{ .size = 12, .color = t.gray_700 });
    }
    if (task.started > 0) {
        var buf: [32]u8 = undefined;
        const upto = if (task.ended > 0) task.ended else a.now();
        ui.text(c, transcript.duration(&buf, upto - task.started), .{ .size = 12, .color = t.gray_700 });
    }
    if (task.status != .done) ui.text(c, lk.label, .{ .size = 12, .weight = .medium, .color = lk.color });
    comp.icon(c, "chevron-right", .{ .size = 12, .color = t.gray_700 });
    b.end();
    if (b.hovered()) c.cursor = .hand;
    if (comp.press(b)) open(a, s, x);
}

/// Back to the list of the session's subagents.
fn back(a: *App, s: *Session) void {
    a.watch = .{ .session = s.key };
    a.redraw();
}

fn watched(a: *App, c: *ui.Context) void {
    const w = target(a) orelse return close(a);
    const s = w.s;
    const x = w.x;
    if (tools.relayed(x)) if (orchestra.ofCall(a, x)) |task| return relayWatched(a, c, s, task);
    const d = tools.delegated(x) orelse [2][]const u8{ x.title, "" };
    const lk = look(s, x);
    {
        const row = ui.div(c).row().wFull().h(44).pl(8).pr(10).gap(8).itemsCenter();
        defer row.end();
        if (comp.iconButton(c, "chevron-left", 14, "All subagents")) return back(a, s);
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
        _ = ui.markdown(c, std.mem.trim(u8, text, " \r\n\t"), .{ .extensions = @import("thread.zig").md_ext, .size = 13, .copy_markdown = true });
    };
}

fn status(c: *ui.Context, lk: Look, live: bool) void {
    const chip = ui.div(c).row().h(20).px(7).gap(6).itemsCenter().rounded(10).bg(lk.color.alpha(0.12));
    defer chip.end();
    if (live) comp.spinnerIn(c, 10, lk.color) else comp.dot(c, lk.color);
    ui.text(c, lk.label, .{ .size = 11, .weight = .medium, .color = lk.color });
}

/// A task the relay handed to another agent here: how it does, the task,
/// its session's last turn as it works, its report; and its session, to
/// open.
fn relayWatched(a: *App, c: *ui.Context, s: *Session, task: *orchestra.Task) void {
    const child = a.byKey(task.child);
    const lk = taskLook(task, child);
    {
        const row = ui.div(c).row().wFull().h(44).pl(8).pr(10).gap(8).itemsCenter();
        defer row.end();
        if (comp.iconButton(c, "chevron-left", 14, "All subagents")) return back(a, s);
        comp.icon(c, "users", .{ .size = 14, .color = t.pink_900 });
        {
            const n = ui.div(c).row().grow().w(0).gap(10).itemsCenter().clip();
            defer n.end();
            ui.text(c, a.agentName(task.agent), .{ .size = 13, .weight = .semibold });
            status(c, lk, task.status == .running);
        }
        if (child) |ch| if (comp.textButton(c, "Open")) return sessions.select(a, ch);
        if (comp.iconButton(c, "x", 14, "Close")) return close(a);
    }
    {
        const box = ui.div(c).column().wFull().px(16).pb(10).gap(4);
        defer box.end();
        ui.text(c, "Task", .{ .size = 11, .weight = .medium, .color = t.gray_700 });
        const b = ui.div(c).wFull().maxH(96).clip();
        c.node(b.index).style.selectable = true;
        ui.text(c, task.prompt, .{ .size = 12, .color = t.gray_900, .wrap = true, .leading = 1.4 });
        b.end();
    }
    comp.hairline(c);
    _ = c.open(.{ .direction = .column, .width = .fill, .grow = 1, .height = .{ .px = 0 }, .scroll = true, .follow_end = true, .padding = .{ .left = 12, .right = 16, .top = 10, .bottom = 16 } }, null);
    defer c.end();
    const ch = child orelse {
        ui.text(c, if (task.status == .queued) "Waiting for a free slot: at most 3 tasks run at once." else "Its session is gone.", .{ .size = 13, .color = t.gray_700, .wrap = true });
        return;
    };
    // Its log, built only while it is watched here.
    const n = ch.thread.turns.items.len;
    if (n == 0 and task.finished()) {
        report(c, task, task.report);
        return branchBox(a, c, task);
    }
    if (n == 0) {
        const e = ui.div(c).row().wFull().h(30).gap(10).itemsCenter().pl(4);
        defer e.end();
        comp.spinner(c, 13);
        ui.text(c, "Starting…", .{ .size = 13, .color = t.gray_700 });
        return;
    }
    const turn = ch.thread.turns.items[n - 1];
    timeline.draw(a, c, ch, n - 1, timeline.entries(c.alloc(), ch, n - 1, turn.work()), if (ch.permission) |p| p.tool.id else null);
    if (ch.permission != null) {
        ui.div(c).wFull().h(8).end();
        const r = ui.div(c).row().wFull().px(12).py(10).gap(8).itemsCenter().rounded(8).bg(t.amber_700.alpha(0.12));
        comp.dot(c, t.amber_700);
        ui.text(c, "It waits for you to allow a step", .{ .size = 12, .weight = .medium, .color = t.amber_900 });
        ui.spacer(c);
        if (comp.textButton(c, "Open")) {
            r.end();
            return sessions.select(a, ch);
        }
        r.end();
    }
    if (task.finished()) report(c, task, if (task.report.len > 0) task.report else turn.answer(c.alloc()));
    branchBox(a, c, task);
}

fn report(c: *ui.Context, task: *const orchestra.Task, raw: []const u8) void {
    const text = std.mem.trim(u8, raw, " \r\n\t");
    if (text.len == 0) return;
    ui.div(c).wFull().h(12).end();
    const r = ui.div(c).column().wFull().px(14).py(12).gap(6).rounded(10).bg(t.background_200).border(t.alpha_200);
    defer r.end();
    ui.text(c, if (task.status == .failed) "Why it failed" else "Report", .{ .size = 11, .weight = .medium, .color = t.gray_700 });
    _ = ui.markdown(c, text, .{ .extensions = @import("thread.zig").md_ext, .size = 13, .copy_markdown = true });
}

/// A task's branch: what changed there, and Merge or Discard while it is
/// its own.
fn branchBox(a: *App, c: *ui.Context, task: *orchestra.Task) void {
    const br = task.branch orelse return;
    if (!task.finished() and task.phase != .merging) return;
    ui.div(c).wFull().h(12).end();
    const r = ui.div(c).column().wFull().px(14).py(12).gap(8).rounded(10).bg(t.background_200).border(t.alpha_200);
    defer r.end();
    {
        const h = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer h.end();
        comp.icon(c, "branch", .{ .size = 12, .color = t.gray_700 });
        {
            const n = ui.div(c).grow().w(0).clip();
            defer n.end();
            ui.text(c, br, .{ .size = 12, .mono = true, .color = t.gray_900 });
        }
        switch (task.landed) {
            .merged => ui.text(c, "Merged", .{ .size = 12, .weight = .medium, .color = t.green_900 }),
            .discarded => ui.text(c, "Thrown away", .{ .size = 12, .color = t.gray_700 }),
            .none => if (task.phase == .merging) {
                comp.spinnerIn(c, 12, t.gray_700);
            } else {
                if (task.stat.len > 0 and comp.outlineButton(c, "Merge", null)) _ = orchestra.finish(a, task, false);
                if (comp.textButton(c, "Discard")) _ = orchestra.finish(a, task, true);
            },
        }
    }
    if (task.stat.len > 0) {
        const b = ui.div(c).wFull().maxH(180).clip();
        c.node(b.index).style.selectable = true;
        ui.text(c, task.stat, .{ .size = 12, .mono = true, .color = t.gray_900, .wrap = true, .leading = 1.4 });
        b.end();
    } else ui.text(c, "It changed no files.", .{ .size = 12, .color = t.gray_700 });
    if (task.setup.len > 0) ui.text(c, c.print("Setup {s}", .{task.setup}), .{ .size = 12, .color = t.gray_700, .wrap = true });
    if (task.check.len > 0) {
        ui.text(c, c.print("Check {s}", .{task.check}), .{ .size = 12, .weight = .medium, .color = if (task.check_ok == true) t.green_900 else t.red_900, .wrap = true });
        if (task.check_ok == false and task.check_out.len > 0) {
            const b = ui.div(c).wFull().maxH(180).clip().px(8).py(6).rounded(6).bg(t.background_100);
            c.node(b.index).style.selectable = true;
            ui.text(c, task.check_out, .{ .size = 11, .mono = true, .color = t.gray_900, .wrap = true, .leading = 1.4 });
            b.end();
        }
    }
    if (task.merge_err.len > 0) ui.text(c, c.print("Not merged: {s}", .{task.merge_err}), .{ .size = 12, .color = t.red_900, .wrap = true });
}

pub fn taskLook(task: *const orchestra.Task, child: ?*const Session) Look {
    if (child) |ch| if (ch.permission != null and task.status == .running) return .{ .label = "Waiting for you", .color = t.amber_700 };
    return switch (task.status) {
        .queued => .{ .label = "Queued", .color = t.gray_700 },
        .running => .{ .label = "Working", .color = t.green_900 },
        .done => .{ .label = "Done", .color = t.gray_700 },
        .failed => .{ .label = "Failed", .color = t.red_900 },
        .stopped => .{ .label = "Stopped", .color = t.gray_700 },
    };
}
