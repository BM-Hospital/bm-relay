//! The composer: the draft, its images, the `@` and `/` picker above it,
//! what waits (retries, steering, the queue), and the toolbar of attach,
//! mode, model, thinking, usage and send.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app_mod = @import("../app/app.zig");
const state = @import("../app/state.zig");
const draft = @import("../app/draft.zig");
const orchestra = @import("../app/orchestra.zig");
const agents = @import("agents.zig");
const sessions = @import("../app/sessions.zig");
const transcript = @import("../model/transcript.zig");
const turns = @import("../app/turns.zig");
const agent = @import("../app/agent.zig");
const format = @import("../app/format.zig");
const t = @import("../design/tokens.zig");
const viewer = @import("viewer.zig");
const comp = @import("../design/components.zig");
const fx = @import("../design/fx.zig");
const menus = @import("composer_menus.zig");
const schedule = @import("../app/schedule.zig");
const handoff = @import("../app/handoff.zig");

const App = app_mod.App;
const Session = state.Session;

pub fn draw(a: *App, c: *ui.Context) void {
    // Close to the panel's foot; a little room above, so the thread's last
    // line ends clear of it rather than at its edge.
    const outer = ui.div(c).column().wFull().px(40).pb(10).pt(8).itemsCenter();
    defer outer.end();
    const col = ui.div(c).column().wFull().maxW(t.column).gap(6);
    defer col.end();
    if (a.active) |s| dock(a, c, s);
    c.keyed(@as(u32, 0x9c1c));
    picker(a, c);
    // Keyed: what shows above it (the picker, the queue) must not move the
    // draft's id, which holds the keyboard's focus.
    c.keyed(@as(u32, 0xc0de));
    const holder = ui.div(c).column().wFull();
    defer holder.end();
    card(a, c);
    // Over the card: the drift on its top edge, the frost in its corners,
    // the flakes above. Its size is the card's as last laid out.
    if (a.store.data.snow) if (holder.interaction().rect) |r| {
        const over = ui.div(c).absolute().offset(0, -fx.snow_h);
        // Still while the window is behind others: no frames spent on it.
        fx.snow(c, &a.snow, r.w, r.h, if (a.window) |win| win.isFocused() else true);
        over.end();
    };
}

/// What waits above the composer: a retry, prompts steering the turn,
/// the queue.
fn dock(a: *App, c: *ui.Context, s: *Session) void {
    const handed = handedOut(a, c.alloc(), s);
    const limited = s.limit != null and !s.thread.running();
    if (s.thread.recovery == null and s.steering.items.len == 0 and s.queue.items.len == 0 and handed.len == 0 and
        s.scheduled.items.len == 0 and !limited and s.handoff == null) return;
    const d = ui.div(c).column().wFull().px(6);
    defer d.end();
    for (handed) |task| taskRow(a, c, task);
    if (s.handoff != null) if (handoffRow(a, c, s)) return;
    if (limited) if (limitRow(a, c, s)) return;
    if (scheduledRows(a, c, s)) return;
    if (s.thread.recovery) |r| {
        const row = dockRow(c);
        defer row.end();
        comp.spinnerIn(c, 12, t.amber_700);
        ui.text(c, if (r.attempt <= 1) "Retrying" else c.print("Retrying · attempt {d}", .{r.attempt}), .{ .size = 13 });
        ui.text(c, r.message, .{ .size = 13, .color = t.gray_700 });
    }
    for (s.steering.items) |said| {
        const row = dockRow(c);
        defer row.end();
        label(c, "Steering");
        clippedText(c, said);
        comp.spinner(c, 12);
    }
    var remove: ?usize = null;
    var now: ?usize = null;
    var edit: ?usize = null;
    for (s.queue.items, 0..) |q, i| {
        c.keyed(i);
        const row = dockRow(c);
        const hot = row.hovered();
        _ = row.hover(t.alpha_100);
        label(c, if (i == 0) "Next" else "Then");
        const line = q.text[0 .. std.mem.indexOfScalar(u8, q.text, '\n') orelse q.text.len];
        {
            // Its words take it back into the composer, to be changed.
            const words = ui.div(c).grow().w(0).clip().control();
            ui.text(c, if (line.len > 0) line else "Images", .{ .size = 13 });
            words.end();
            if (words.hovered()) c.cursor = .hand;
            ui.tooltip(c, words.interaction(), "Back into the composer, to change it");
            if (comp.press(words)) edit = i;
        }
        if (q.images.len > 0) ui.text(c, if (q.images.len == 1) "1 image" else c.print("{d} images", .{q.images.len}), .{ .size = 12, .color = t.gray_700 });
        // While a turn runs: send it now, into the turn or stopping it.
        if (hot and s.thread.running()) {
            const into = turns.steers(s) and q.images.len == 0 and q.text.len > 0 and q.text[0] != '/';
            const b = ui.div(c).row().h(22).px(8).gap(4).itemsCenter().rounded(6).border(t.line).hover(t.alpha_200).control();
            comp.icon(c, "arrow-up", .{ .size = 12, .color = t.gray_1000 });
            ui.text(c, if (into) "Send now" else "Stop and send", .{ .size = 12, .color = t.gray_1000 });
            b.end();
            ui.tooltip(c, b.interaction(), if (into) "Into the running turn, at its next step · Ctrl+Enter" else "Stop the turn and send this · Ctrl+Enter");
            if (comp.press(b)) now = i;
        }
        {
            const e = ui.div(c).w(20).h(20).center().rounded(5).opacity(if (hot) 1 else 0).control().hover(t.alpha_200);
            comp.icon(c, "pencil", .{ .size = 12, .color = t.gray_900 });
            e.end();
            if (hot) ui.tooltip(c, e.interaction(), "Edit");
            if (hot and comp.press(e)) edit = i;
        }
        {
            const x = ui.div(c).w(20).h(20).center().rounded(5).opacity(if (hot) 1 else 0).control().hover(t.alpha_200);
            comp.icon(c, "x", .{ .size = 12, .color = t.gray_900 });
            x.end();
            if (hot) ui.tooltip(c, x.interaction(), "Remove");
            if (hot and comp.press(x)) remove = i;
        }
        row.end();
    }
    if (remove) |i| turns.removeQueued(a, s, i) else if (now) |i| turns.sendNow(a, s, i) else if (edit) |i| {
        turns.editQueued(a, s, i);
        c.focus = a.composer.id;
    }
}

/// The tasks `s` handed out that are still going, or ended in its last turn.
fn handedOut(a: *App, ar: std.mem.Allocator, s: *Session) []*orchestra.Task {
    const all = orchestra.tasksOf(a, ar, s);
    if (all.len == 0) return all;
    const since = if (s.thread.last()) |turn| turn.started else 0;
    var out: std.ArrayList(*orchestra.Task) = .empty;
    // The oldest first, as they were handed out.
    var i = all.len;
    while (i > 0) : (i -= 1) {
        const task = all[i - 1];
        if (!task.finished() or task.ended >= since) out.append(ar, task) catch {};
    }
    return out.items;
}

/// A task in a line: who does it and what it is doing now, in words
/// ("Codex is editing src/auth.zig"); its session, and Stop, at hand.
fn taskRow(a: *App, c: *ui.Context, task: *orchestra.Task) void {
    c.keyed(.{ "task", task.id });
    const child = a.byKey(task.child);
    const lk = agents.taskLook(task, child);
    const row = dockRow(c);
    const hot = row.hovered();
    _ = row.hover(t.alpha_100);
    {
        const m = ui.div(c).w(14).h(14).center();
        defer m.end();
        if (task.status == .running and !std.mem.eql(u8, lk.label, "Waiting for you")) comp.spinnerIn(c, 12, lk.color) else comp.dot(c, lk.color);
    }
    const name = a.agentName(task.agent);
    ui.text(c, name, .{ .size = 13, .weight = .medium });
    {
        const b = ui.div(c).grow().w(0).clip();
        defer b.end();
        var buf: [32]u8 = undefined;
        const words = switch (task.status) {
            .running => if (std.mem.eql(u8, lk.label, "Waiting for you")) "waits for you to allow a step" else c.print("is {s}", .{orchestra.activity(a, c.alloc(), task)}),
            .queued => "waits for a free slot",
            .done => if (task.stat.len > 0 and task.landed == .none)
                c.print("finished {s} · {s} · {s}", .{ task.title, transcript.duration(&buf, task.ended - task.started), orchestra.statLine(task) })
            else if (task.landed == .merged)
                c.print("finished {s} · merged", .{task.title})
            else
                c.print("finished {s} · {s}", .{ task.title, transcript.duration(&buf, task.ended - task.started) }),
            .failed => c.print("failed: {s}", .{firstOf(task.report)}),
            .stopped => "was stopped",
        };
        ui.text(c, words, .{ .size = 13, .color = if (task.status == .failed) t.red_900 else t.gray_700 });
    }
    if (task.check_ok) |ok| if (task.finished()) {
        const col = if (ok) t.green_900 else t.red_900;
        const m = ui.div(c).row().gap(3).itemsCenter();
        defer m.end();
        comp.icon(c, if (ok) "check" else "x", .{ .size = 11, .color = col });
        ui.text(c, "check", .{ .size = 12, .weight = .medium, .color = col });
    };
    if (child) |ch| {
        const o = ui.div(c).row().h(22).px(8).itemsCenter().rounded(6).border(t.line).hover(t.alpha_200).control().opacity(if (hot) 1 else 0);
        ui.text(c, "Open", .{ .size = 12, .color = t.gray_1000 });
        o.end();
        if (hot and comp.press(o)) {
            row.end();
            return sessions.select(a, ch);
        }
    }
    if (task.open() and task.stat.len > 0) {
        const m = ui.div(c).row().h(22).px(8).gap(4).itemsCenter().rounded(6).border(t.line).hover(t.alpha_200).control();
        comp.icon(c, "merge", .{ .size = 11, .color = t.gray_1000 });
        ui.text(c, "Merge", .{ .size = 12, .color = t.gray_1000 });
        m.end();
        ui.tooltip(c, m.interaction(), c.print("Merge {s} into this folder", .{task.branch.?}));
        if (comp.press(m)) {
            row.end();
            _ = orchestra.finish(a, task, false);
            return;
        }
    }
    if (task.phase == .merging) comp.spinnerIn(c, 12, t.gray_700);
    if (!task.finished()) {
        const x = ui.div(c).row().h(22).px(8).gap(4).itemsCenter().rounded(6).border(t.line).hover(t.alpha_200).control();
        comp.icon(c, "square", .{ .size = 10, .color = t.gray_1000 });
        ui.text(c, "Stop", .{ .size = 12, .color = t.gray_1000 });
        x.end();
        if (comp.press(x)) {
            row.end();
            return orchestra.stop(a, task);
        }
    }
    row.end();
}

fn firstOf(text: []const u8) []const u8 {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    return line[0..@min(line.len, 120)];
}

/// The conversation the first prompt takes to this session's agent, from
/// the session switched from; × leaves it behind. True when it was.
fn handoffRow(a: *App, c: *ui.Context, s: *Session) bool {
    const h = s.handoff orelse return false;
    c.keyed(@as(u32, 0x4a0d));
    const row = dockRow(c);
    defer row.end();
    label(c, "Context");
    const n = handoff.tokens(h.text);
    const size = if (n < 1000) c.print("~{d} tokens", .{n}) else c.print("~{d}k tokens", .{(n + 500) / 1000});
    clippedText(c, c.print("“{s}” with {s} · {s}, sent with your first message", .{ h.title, h.agent, size }));
    if (smallButton(c, "x", "", "Start without it")) {
        h.deinit(a.gpa);
        s.handoff = null;
        a.redraw();
        return true;
    }
    return false;
}

/// The agent's usage ran out: when it resets, and "continue" sent then,
/// at a press. Nothing is scheduled until it is pressed.
fn limitRow(a: *App, c: *ui.Context, s: *Session) bool {
    const reset = s.limit orelse return false;
    if (schedule.limitOne(s) != null) return false; // shown with the scheduled
    c.keyed(@as(u32, 0x11a1));
    const row = dockRow(c);
    defer row.end();
    comp.icon(c, "clock", .{ .size = 13, .color = t.amber_900 });
    const known = reset > a.now();
    clippedText(c, if (known) c.print("Usage limit reached · resets {s}", .{schedule.when(a, reset)}) else "Usage limit reached");
    if (known) {
        if (smallButton(c, "arrow-up", "Continue after reset", "Sends “continue” a second after the limit resets")) schedule.continueAfterLimit(a, s, reset);
    } else if (smallButton(c, "arrow-up", "Continue in 1 hour", "It did not say when its limit resets")) {
        schedule.continueAfterLimit(a, s, a.now() + 60 * 60_000 - schedule.after_reset_ms);
    }
    if (smallButton(c, "x", "", "Dismiss")) {
        s.limit = null;
        a.redraw();
        return true;
    }
    return false;
}

/// Prompts waiting for their time: Send now, ×. True when one was taken.
fn scheduledRows(a: *App, c: *ui.Context, s: *Session) bool {
    var cancel: ?usize = null;
    var now: ?usize = null;
    for (s.scheduled.items, 0..) |q, i| {
        c.keyed(@as(u64, 0x5c4ed000) + i);
        const row = dockRow(c);
        const hot = row.hovered();
        _ = row.hover(t.alpha_100);
        comp.icon(c, "clock", .{ .size = 13, .color = t.gray_900 });
        if (q.missed)
            ui.text(c, c.print("Missed {s}, the app was closed", .{schedule.when(a, q.at)}), .{ .size = 12, .color = t.amber_900 })
        else
            ui.text(c, schedule.when(a, q.at), .{ .size = 12, .color = t.gray_700 });
        const line = q.text[0 .. std.mem.indexOfScalar(u8, q.text, '\n') orelse q.text.len];
        clippedText(c, if (q.after_limit) "“continue”, after the limit resets" else if (line.len > 0) line else "Images");
        if ((hot or q.missed) and smallButton(c, "arrow-up", "Send now", "")) now = i;
        if (smallButton(c, "x", "", "Cancel")) cancel = i;
        row.end();
    }
    if (cancel) |i| {
        schedule.cancel(a, s, i);
        return true;
    }
    if (now) |i| {
        schedule.sendNow(a, s, i);
        return true;
    }
    return false;
}

/// A small button of a dock row: an icon, and words when given.
fn smallButton(c: *ui.Context, icon: []const u8, words: []const u8, tip: []const u8) bool {
    const b = if (words.len > 0)
        ui.div(c).row().h(22).px(8).gap(4).itemsCenter().rounded(6).border(t.line).hover(t.alpha_200).control()
    else
        ui.div(c).w(20).h(20).center().rounded(5).control().hover(t.alpha_200);
    comp.icon(c, icon, .{ .size = 12, .color = t.gray_1000 });
    if (words.len > 0) ui.text(c, words, .{ .size = 12, .color = t.gray_1000 });
    b.end();
    if (tip.len > 0) ui.tooltip(c, b.interaction(), tip);
    // Its tooltip as its name for a screen reader (and the tests).
    if (tip.len > 0 or words.len > 0) c.describe(b.interaction().id, .{ .role = .button, .label = if (words.len > 0) words else tip });
    return comp.press(b);
}

fn dockRow(c: *ui.Context) ui.Div {
    return ui.div(c).row().wFull().h(30).px(10).gap(10).itemsCenter().rounded(8);
}

fn label(c: *ui.Context, s: []const u8) void {
    const l = ui.div(c).w(56);
    defer l.end();
    ui.text(c, s, .{ .size = 12, .color = t.gray_700 });
}

fn clippedText(c: *ui.Context, s: []const u8) void {
    // `w(0)`: it takes the room left, not its words' width (which pushed
    // the row past the composer and over its cross).
    const b = ui.div(c).grow().w(0).clip();
    defer b.end();
    ui.text(c, s, .{ .size = 13 });
}

/// The list the `@` and `/` triggers open, above the card.
fn picker(a: *App, c: *ui.Context) void {
    const p = a.picker orelse return;
    const list = draft.items(a, c.alloc());
    if (list.len == 0) return;
    const box = ui.div(c).column().wFull().p(6).rounded(12).bg(t.background_100).border(t.alpha_400).shadow(t.shadow_pop);
    defer box.end();
    for (list, 0..) |it, i| {
        c.keyed(i);
        const row = ui.div(c).row().wFull().h(34).px(10).gap(10).itemsCenter().rounded(6).control();
        if (i == p.selected) _ = row.bg(t.alpha_200);
        _ = row.hover(t.alpha_200);
        const look = originLook(it);
        comp.icon(c, look.icon, .{ .size = 14, .color = look.color });
        {
            // A long name is cut too, its description first.
            const name = ui.div(c).maxW(260).clip();
            defer name.end();
            ui.text(c, it.title, .{ .size = 13, .mono = p.kind == '@' });
        }
        {
            const rest = ui.div(c).grow().w(0).clip();
            defer rest.end();
            ui.text(c, it.detail, .{ .size = 12, .color = t.gray_700 });
        }
        // Where it comes from: the folder, home, or the agent itself.
        if (it.origin != null) {
            const tag = ui.div(c).row().h(20).px(7).itemsCenter().rounded(5).bg(look.color.alpha(0.14));
            ui.text(c, draft.originLabel(a, it), .{ .size = 11, .weight = .medium, .color = look.color });
            tag.end();
            if (it.path.len > 0) ui.tooltip(c, tag.interaction(), it.path);
        }
        row.end();
        if (comp.press(row)) {
            a.picker.?.selected = i;
            draft.acceptPick(a);
            // The click took the keyboard: give it back to the draft.
            c.focus = a.composer.id;
        }
    }
}

const Look = struct { icon: []const u8, color: ui.Color };

/// A picker row's icon and color: a file; the folder's skill or command,
/// home's, or the agent's own.
fn originLook(it: draft.Item) Look {
    const o = it.origin orelse return .{ .icon = "file", .color = t.blue_900 };
    return switch (o) {
        .project => .{ .icon = if (it.command) "terminal" else "folder", .color = t.green_900 },
        .global => .{ .icon = if (it.command) "terminal" else "globe", .color = t.purple_900 },
        .agent => .{ .icon = "bolt", .color = t.amber_700 },
        .saved => .{ .icon = "bookmark", .color = t.blue_900 },
    };
}

fn card(a: *App, c: *ui.Context) void {
    const s = a.active;
    const box = ui.div(c).column().wFull().gap(8).pt(if (a.attachments.items.len == 0) 12 else 10).px(10).pb(10).rounded(20).bg(t.gray_100.alpha(0.96)).shadow(t.shadow_composer);
    defer box.end();
    // Files dragged over it: it says so, in the accent.
    const over = dropTarget(a, c, box.index);
    if (over) {
        const hint = ui.div(c).row().wFull().gap(8).px(6).pt(2).itemsCenter();
        defer hint.end();
        comp.icon(c, "paperclip", .{ .size = 14, .color = t.accent });
        ui.text(c, "Drop to attach the files", .{ .size = 13, .weight = .medium, .color = t.accent });
    }
    attachments(a, c);
    // A box's id follows where it is, and the draft moves: from Home to the
    // session its first prompt starts, below attachments as they come. The
    // keyboard it had moves with it, or Enter, Escape and typing go nowhere.
    const id = c.peekId(null);
    if (a.composer.id != 0 and a.composer.id != id and c.focus == a.composer.id) c.focus = id;
    const focused = c.focus == id;
    _ = box.border(if (over) t.accent else if (focused) t.alpha_300.mix(t.gray_600, 0.4) else t.alpha_400);
    if (over) _ = box.bg(t.gray_100.mix(t.accent, 0.08));
    keys(a, c, focused);
    const hint = if (s) |x| (if (x.isEmpty())
        "Describe a change. @ to mention files, / for skills"
    else if (x.thread.running())
        (if (turns.steers(x)) "Enter to queue, Ctrl+Enter to send now" else "Enter to queue, Ctrl+Enter to stop and send")
    else
        "Reply, or type @ for files and / for skills") else "Describe a change. @ to mention files, / for skills";
    const r = ui.textArea(c, &a.composer, .{ .lines = .{ 1, 12 }, .placeholder = hint, .bare = true, .size = 14, .decor = @import("composer_decor.zig").of(a) });
    if (r.changed) draft.updatePicker(a);
    if (a.store.data.snow) {
        // The caret as the text area laid it out: the puff rises over it.
        const rect = box.interaction().rect;
        const caret: ?f32 = if (c.focused_text) |ft| (if (ft.id == a.composer.id) (if (rect) |b| ft.caret_rect.x - b.x else null) else null) else null;
        fx.typed(&a.snow, if (rect) |b| b.w else 0, a.composer.len(), caret);
    }
    // Nothing else holds the keyboard: the draft takes it.
    if (c.focus == 0 and a.composer.id != 0 and a.dialog == null and !a.viewer.overlay.open and !a.palette.open) c.focus = a.composer.id;
    if (box.clicked() and !focused) c.focus = a.composer.id;
    toolbar(a, c, if (box.interaction().rect) |rect| rect.w else 0);
}

/// Enter sends, Shift+Enter breaks the line; the picker takes the arrows,
/// Tab and Escape while it is open; Ctrl+V pastes an image.
fn keys(a: *App, c: *ui.Context, focused: bool) void {
    if (!focused) return;
    const S = ui.Shortcut;
    _ = S;
    if (a.picker != null) {
        if (takeKey(c, .up)) draft.pickerStep(a, -1);
        if (takeKey(c, .down)) draft.pickerStep(a, 1);
        if (takeKey(c, .tab) or takeKey(c, .enter)) draft.acceptPick(a);
        if (takeKey(c, .escape)) a.picker = null;
        return;
    }
    if (recall(a, c)) return;
    // While a turn runs: into it now, not after it (an empty draft sends
    // the queue's first).
    if (takeCtrlEnter(c)) {
        const s = a.active orelse return;
        const text = draft.text(a);
        defer a.gpa.free(text);
        const empty = std.mem.trim(u8, text, " \r\n\t").len == 0 and a.attachments.items.len == 0;
        if (!s.thread.running()) {
            if (empty) _ = turns.submit(a, "") else send(a, text);
            return;
        }
        if (empty) {
            if (s.queue.items.len > 0) turns.sendNow(a, s, 0);
            return;
        }
        const before = s.queue.items.len;
        if (!turns.submit(a, text)) return;
        draft.clear(a);
        if (s.queue.items.len > before) turns.sendNow(a, s, s.queue.items.len - 1);
        return;
    }
    if (takeKey(c, .enter)) {
        const s = a.active;
        const text = draft.text(a);
        defer a.gpa.free(text);
        const empty = std.mem.trim(u8, text, " \r\n\t").len == 0;
        if (empty and a.attachments.items.len == 0) {
            if (s) |x| if (x.permission != null) return agent.answerPermission(a, x, "allow_once");
        }
        send(a, text);
        return;
    }
    // Files copied in Explorer (Finder) or a picture on the clipboard are
    // attached; text pastes as usual (it never comes here on Windows: the
    // field takes it first).
    if (c.input.shortcut) |sc| if (sc.key == 'v' and (sc.cmd or sc.ctrl) and !sc.shift and !sc.alt) {
        if (draft.pasteFiles(a) or draft.pasteImage(a)) _ = c.shortcut(sc);
    };
    if (takeKey(c, .escape)) if (a.active) |s| {
        if (s.permission != null) agent.answerPermission(a, s, "reject_once") else if (s.thread.running()) turns.stop(a);
    };
}

/// Takes a key without modifiers before the draft's editing sees it. On
/// Windows, Up, Down, Tab and Escape come first as a key combination
/// (`input.shortcut`), which the draft takes as its own (moving the caret,
/// letting go) unless it is taken here: they never come as a key then.
/// ↑ in an empty composer shows the prompt sent last, again for the one
/// before; ↓ goes back the other way, to an empty draft. Only while the
/// draft is empty or is the prompt it shows: typed text keeps its arrows.
fn recall(a: *App, c: *ui.Context) bool {
    const s = a.active orelse return false;
    const key = c.input.key orelse return false;
    if (key != .up and key != .down) return false;
    const turns_all = s.thread.turns.items;
    const typed = draft.text(a);
    defer a.gpa.free(typed);
    const back: usize = if (a.recall) |r| (if (r.session == s.key and r.back >= 1 and r.back <= turns_all.len and
        std.mem.eql(u8, typed, recalled(turns_all[turns_all.len - r.back]))) r.back else 0) else 0;
    if (back == 0 and (std.mem.trim(u8, typed, " \r\n\t").len > 0 or a.attachments.items.len > 0)) return false;
    if (key == .up) {
        // Past the turns its tasks' reports made: nobody typed those.
        var to = back + 1;
        while (to <= turns_all.len and reported(turns_all[turns_all.len - to])) to += 1;
        if (to > turns_all.len) return false;
        if (!takeKey(c, .up)) return false;
        a.recall = .{ .session = s.key, .back = to };
        draft.setText(a, recalled(turns_all[turns_all.len - to]));
        return true;
    }
    if (back == 0) return false;
    if (!takeKey(c, .down)) return false;
    var to = back - 1;
    while (to > 0 and reported(turns_all[turns_all.len - to])) to -= 1;
    if (to == 0) {
        a.recall = null;
        draft.setText(a, "");
    } else {
        a.recall = .{ .session = s.key, .back = to };
        draft.setText(a, recalled(turns_all[turns_all.len - to]));
    }
    return true;
}

/// The turn was the app's, telling a lead of its tasks.
fn reported(turn: *const @import("../model/transcript.zig").Turn) bool {
    return std.mem.startsWith(u8, turn.prompt.items, orchestra.report_mark);
}

/// A sent prompt as ↑ shows it: what was typed, without what the app sent ahead of it.
fn recalled(turn: *const @import("../model/transcript.zig").Turn) []const u8 {
    return std.mem.trim(u8, handoff.strip(turn.prompt.items), " \r\n\t");
}

pub fn takeKey(c: *ui.Context, k: @typeInfo(@TypeOf(@as(ui.Context, undefined).input.key)).optional.child) bool {
    const in = &c.input;
    if (in.key == k and !in.shift and !in.ctrl and !in.cmd) {
        in.key = null;
        c.changed = true;
        return true;
    }
    const S = ui.Shortcut;
    const code: u21 = switch (k) {
        .up => S.up,
        .down => S.down,
        .tab => S.tab,
        .escape => S.escape,
        .enter => S.enter,
        else => return false,
    };
    const sc = in.shortcut orelse return false;
    if (sc.key != code or sc.shift or sc.ctrl or sc.alt or sc.cmd) return false;
    in.shortcut = null;
    c.shortcut_taken = true;
    c.changed = true;
    return true;
}

/// Ctrl+Enter (Cmd+Enter), before the draft takes it for a new line.
fn takeCtrlEnter(c: *ui.Context) bool {
    const in = &c.input;
    if (in.key == .enter and (in.ctrl or in.cmd) and !in.shift) {
        in.key = null;
        c.changed = true;
        return true;
    }
    const sc = in.shortcut orelse return false;
    if (sc.key != ui.Shortcut.enter or !(sc.ctrl or sc.cmd) or sc.shift or sc.alt) return false;
    in.shortcut = null;
    c.shortcut_taken = true;
    c.changed = true;
    return true;
}

fn send(a: *App, text: []const u8) void {
    if (turns.submit(a, text)) draft.clear(a);
}

fn attachments(a: *App, c: *ui.Context) void {
    if (a.attachments.items.len == 0) return;
    const all = ui.div(c).column().wFull().gap(8).pb(4);
    defer all.end();
    var remove: ?usize = null;
    // The files, three a line, as wide as each other.
    var files: usize = 0;
    for (a.attachments.items) |at| {
        if (at.isFile()) files += 1;
    }
    var line: ?ui.Div = null;
    var in_line: usize = 0;
    for (a.attachments.items, 0..) |f, i| {
        if (!f.isFile()) continue;
        if (line == null) line = ui.div(c).row().wFull().gap(8);
        c.keyed(i);
        if (fileChip(c, f)) remove = i;
        in_line += 1;
        if (in_line == 3) {
            line.?.end();
            line = null;
            in_line = 0;
        }
    }
    if (line) |l| {
        // A short last line keeps a third each.
        while (in_line < 3) : (in_line += 1) ui.div(c).grow().w(0).end();
        l.end();
    }
    // The images, on a line of their own.
    var shots: ?ui.Div = null;
    defer if (shots) |r| r.end();
    for (a.attachments.items, 0..) |img, i| {
        if (img.isFile()) continue;
        if (shots == null) shots = ui.div(c).row().gap(8);
        c.keyed(i);
        const shot = ui.div(c).w(56).h(56);
        const hot = shot.hovered();
        // Keyed by its bytes: every pasted picture is named "Pasted image",
        // and a key is decoded once, so a name showed the first one pasted.
        {
            // Filled, its middle shown: no bars above and below a wide one.
            const fit = ui.div(c).w(56).h(56).center().rounded(10).clip().bg(t.alpha_100).border(t.line);
            defer fit.end();
            _ = viewer.cover(a, c, c.print("draft:{x}:{d}", .{ @intFromPtr(img.bytes.ptr), img.bytes.len }), img.bytes, 56);
        }
        {
            const x = ui.div(c).absolute().offset(40, -6).w(22).h(22).center().rounded(11).bg(t.gray_100).opacity(if (hot) 1 else 0);
            {
                const inner = ui.div(c).w(18).h(18).center().rounded(9).bg(t.gray_1000);
                defer inner.end();
                comp.icon(c, "x", .{ .size = 10, .color = t.background_100 });
            }
            x.end();
            if (hot and comp.press(x)) remove = i;
        }
        shot.end();
    }
    if (remove) |i| draft.removeAttachment(a, i);
}

/// A file attached: its icon, name and size; a cross on hover removes it
/// (true then).
fn fileChip(c: *ui.Context, f: state.Attachment) bool {
    const chip = ui.div(c).row().grow().w(0).h(52).pl(10).pr(10).gap(10).itemsCenter().rounded(10).bg(t.alpha_100).border(t.alpha_300);
    const hot = chip.hovered();
    {
        const tile = ui.div(c).w(32).h(32).center().rounded(8).bg(t.blue_900.alpha(0.14));
        defer tile.end();
        comp.icon(c, "file", .{ .size = 16, .color = t.blue_900 });
    }
    {
        const col = ui.div(c).column().grow().w(0).gap(2).clip();
        defer col.end();
        {
            const name = ui.div(c).row().wFull();
            defer name.end();
            comp.fitted(c, f.name, .{ .size = 13, .weight = .medium }, .middle);
        }
        var buf: [32]u8 = undefined;
        const ext = std.fs.path.extension(f.name);
        const kind = if (ext.len > 1) c.print("{s} · ", .{ext[1..]}) else "";
        ui.text(c, c.print("{s}{s}", .{ kind, @import("../app/purge.zig").size(&buf, f.size) }), .{ .size = 11, .color = t.gray_700 });
    }
    var gone = false;
    {
        const x = ui.div(c).w(18).h(18).center().rounded(9).bg(t.gray_1000).opacity(if (hot) 1 else 0);
        comp.icon(c, "x", .{ .size = 10, .color = t.background_100 });
        x.end();
        if (hot and comp.press(x)) gone = true;
    }
    chip.end();
    ui.tooltip(c, chip.interaction(), f.name);
    return gone;
}

/// Files dragged from Explorer (or Finder) onto the composer: attached.
/// True while some are over it.
fn dropTarget(a: *App, c: *ui.Context, card_index: u32) bool {
    const transfer = @import("myzig").transfer;
    const target = a.dnd.target(c, card_index, .{ .formats = &.{ transfer.file_list, transfer.uri_list } });
    if (target.dropped) |drop| {
        const paths = drop.data.files(c.alloc()) catch &.{};
        _ = draft.attachFiles(a, paths);
        c.focus = a.composer.id;
    }
    return target.over;
}

/// The composer's buttons. `width` is the composer's, last frame: one too
/// narrow for them all leaves the branch out (the header shows it), and
/// what is left of the middle is cut, never the send button.
fn toolbar(a: *App, c: *ui.Context, width: f32) void {
    const s = a.active;
    const roomy = width == 0 or width >= 660;
    const row = ui.div(c).row().wFull().gap(4).itemsCenter();
    defer row.end();
    menus.attach(a, c);
    if (s) |x| if (x.option("mode")) |m| menus.mode(a, c, x, m);
    {
        const mid = ui.div(c).row().grow().w(0).gap(4).itemsCenter().justifyEnd().clip();
        defer mid.end();
        if (s) |x| {
            menus.model(a, c, x);
            if (x.option("thought_level")) |e| menus.thinking(a, c, x, e);
            if (x.isEmpty() and roomy) branch(a, c);
            if (x.thread.usage) |u| if (!x.isEmpty() and u[1] > 0) menus.usage(a, c, u[0], u[1]);
            if (x.opening) comp.spinner(c, 14);
        } else if (roomy) branch(a, c);
    }
    sendButton(a, c);
}

fn branch(a: *App, c: *ui.Context) void {
    const w = a.workspace() orelse return;
    @import("branches.zig").button(a, c, w, .{ .menu = &a.menus.branch_composer, .chars = 22, .height = 32 });
}

fn stopButton(a: *App, c: *ui.Context) void {
    const s = a.active orelse return;
    const b = ui.div(c).w(32).h(32).center().rounded(16).border(t.alpha_400).hover(t.alpha_200).control();
    ui.div(c).w(10).h(10).rounded(2).bg(t.gray_1000).end();
    b.end();
    ui.tooltip(c, b.interaction(), if (s.stopping != null) "Stop now" else "Stop (Esc)");
    if (comp.press(b)) turns.stop(a);
}

fn sendButton(a: *App, c: *ui.Context) void {
    const s = a.active;
    const running = if (s) |x| x.thread.running() else false;
    const drafted = a.composer.len() > 0 or a.attachments.items.len > 0;
    const stop = running and !drafted;
    // Starting, a new session takes its prompt: it waits for the agent.
    const ready = if (s) |x| x.live() or x.starting() or x.asleep() else false;
    // A draft typed while it runs goes in the queue; stopping stays a press away.
    if (running and drafted) stopButton(a, c);
    const b = ui.div(c).w(32).h(32).center().rounded(16).bg(if (ready or stop) t.accent else t.gray_500).control();
    if (ready or stop) _ = b.hover(t.accent_hover);
    if (stop) ui.div(c).w(10).h(10).rounded(2).bg(t.on_accent).end() else comp.icon(c, "arrow-up", .{ .size = 16, .color = if (ready or stop) t.on_accent else t.background_100 });
    b.end();
    ui.tooltip(c, b.interaction(), if (stop) "Stop (Esc)" else if (ready) "Send (Enter)" else "The agent is starting…");
    if (!comp.press(b)) return;
    if (stop) return turns.stop(a);
    const text = draft.text(a);
    defer a.gpa.free(text);
    send(a, text);
}

test "the model name of an id" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Gpt 5", format.modelName(&buf, "gpt-5", ""));
}
