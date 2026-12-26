//! The transcript: each turn's prompt and images, its work log (live
//! while it runs, folded once it is done), its answer in Markdown with a
//! copy button, the files the last turn changed; the approval, question
//! and error cards; and the session shown beside, dimmed.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app_mod = @import("../app/app.zig");
const state = @import("../app/state.zig");
const pins = @import("../app/pins.zig");
const turns = @import("../app/turns.zig");
const agent = @import("../app/agent.zig");
const sessions = @import("../app/sessions.zig");
const format = @import("../app/format.zig");
const transcript = @import("../model/transcript.zig");
const tools = @import("../model/tools.zig");
const git = @import("../host/git.zig");
const t = @import("../design/tokens.zig");
const comp = @import("../design/components.zig");
const timeline = @import("timeline.zig");
const agents = @import("agents.zig");
const prompts = @import("prompts.zig");
const composer = @import("composer.zig");
const viewer = @import("viewer.zig");
const orchestra = @import("../app/orchestra.zig");
const rewind = @import("../app/rewind.zig");

const App = app_mod.App;
const Session = state.Session;
const Turn = transcript.Turn;

/// Whether settled turns keep their boxes: tests turn it off, to compare.
pub var keeps = true;

pub fn draw(a: *App, c: *ui.Context, s: *Session) void {
    c.keyed(.{ @as(u8, 't'), s.key });
    const box = ui.div(c).column().wFull().grow().h(0);
    defer box.end();
    // Scrolled from here (a prompt sent): to the end, following it again.
    if (a.to_end == s.key) {
        const id = c.peekId(null);
        c.scroll_follow.put(c.gpa, id, true) catch {};
        _ = c.scroll_seen.remove(id);
        a.to_end = null;
    }
    // A pin picked: to its turn, the list no longer following the end.
    if (a.jump) |j| if (j.key == s.key) {
        const id = c.peekId(null);
        c.scroll_follow.put(c.gpa, id, false) catch {};
        s.rows.reveal = j.turn;
        a.jump = null;
    };
    const list_id = c.peekId(null);
    turnList(a, c, s, &s.rows, false, 40);
    toEndButton(a, c, s, box, list_id);
    pinsButton(a, c, s, box);
    selectionMenu(a, c, box);
}

/// Right-clicked with text selected: a menu to copy it.
fn selectionMenu(a: *App, c: *ui.Context, box: ui.Div) void {
    const m = &a.menus.selection;
    const was_open = m.state.open;
    if (!was_open and c.selection.text.items.len == 0) return;
    const menu = ui.contextMenu(c, m, box.interaction()) orelse return;
    defer menu.end();
    if (!was_open) {
        a.menu_text.clearRetainingCapacity();
        a.menu_text.appendSlice(a.gpa, c.selection.text.items) catch {};
    }
    if (menu.item("Copy", .{ .shortcut = "Ctrl+C", .disabled = a.menu_text.items.len == 0 })) {
        myzig.clipboard.writeText(a.menu_text.items);
        a.copiedToast("Copied");
    }
}

/// Scrolled up from the end, past a screen: a round arrow at the bottom
/// takes the reader back to the newest message, and to following it. In
/// the accent; amber while the agent waits on a question down there.
fn toEndButton(a: *App, c: *ui.Context, s: *Session, box: ui.Div, list_id: u64) void {
    const rect = c.rects.get(c.node(box.index).id) orelse return;
    const offset = c.scroll.get(list_id) orelse return;
    const limit = c.scroll_limit.get(list_id) orelse return;
    if (limit - offset < @max(240, rect.h * 0.6)) return;
    const asks = s.permission != null;
    const ground = if (asks) t.amber_700 else t.blue_700;
    const b = ui.div(c).absolute().offset(rect.w / 2 - 18, rect.h - 52).w(36).h(36).center().rounded(18).bg(ground).shadow(t.shadow_pop).control();
    const hot = b.interaction().hovered;
    if (hot) _ = b.bg(ground.mix(.hex(0xffffff), 0.12));
    comp.icon(c, "arrow-down", .{ .size = 16, .color = if (asks) .hex(0x1a1100) else .hex(0xffffff) });
    b.end();
    if (hot) c.cursor = .hand;
    if (comp.press(b)) {
        a.to_end = s.key;
        a.redraw();
    }
}

/// The turns as a virtual list, the cards after them as its last row: only
/// what is in view is built, so a session of thousands of turns draws as
/// fast as a short one. It follows its end as turns come, until scrolled.
fn turnList(a: *App, c: *ui.Context, s: *Session, rows_state: *ui.MeasuredListState, dimmed: bool, side: f32) void {
    const items = s.thread.turns.items;
    var rows = ui.measuredList(c, rows_state, .{
        .count = items.len + 1,
        .estimate = 320,
        .gap = 20,
        .padding = .{ .top = 24, .bottom = 24, .left = side, .right = side },
        .follow_end = true,
    });
    const ws = a.workspaceOf(s);
    while (rows.next()) |i| {
        const center = ui.div(c).column().wFull().itemsCenter();
        defer center.end();
        const col = ui.div(c).column().wFull().maxW(t.column).gap(20);
        defer col.end();
        if (i == items.len) {
            tail(a, c, s, dimmed);
            continue;
        }
        const turn = items[i];
        c.keyed(turn);
        const last = i + 1 == items.len;
        const files = if (last and !dimmed and ws != null) tools.touched(c.alloc(), turn, ws.?.path, ws.?.status) else &[_]git.Change{};
        const style: ui.Style = .{ .width = .fill, .direction = .column };
        if (keeps and !last and settled(a, s, i, turn)) {
            ui.memo(c, style, shows(a, s, i, turn, if (c.rects.get(c.node(col.index).id)) |r| r.w else 0), Settled{ .a = a, .s = s, .index = i, .turn = turn }, Settled.view);
        } else {
            // The same box, so what is in it keeps its ids.
            ui.column(c, style);
            defer ui.end(c);
            drawTurn(a, c, s, i, turn, files);
        }
    }
    rows.end();
}

/// Whether a turn is done, its work log folded and its prompt not edited:
/// it stays as it is, and its boxes are kept (`ui.memo`).
fn settled(a: *const App, s: *const Session, index: usize, turn: *const Turn) bool {
    if (turn.running() or s.expanded.contains(index) or turns.stepOpen(s, index, prompt_open)) return false;
    return if (a.prompt_edit) |e| e.session != s.key or e.turn != index else true;
}

const Settled = struct {
    a: *App,
    s: *Session,
    index: usize,
    turn: *Turn,

    fn view(x: Settled, c: *ui.Context) void {
        drawTurn(x.a, c, x.s, x.index, x.turn, &.{});
    }
};

/// Everything a settled turn shows that can change. What only shows under
/// the pointer (`promptActions`) needs none: it runs again there.
fn shows(a: *App, s: *Session, index: usize, turn: *const Turn, width: f32) struct { u64, [5]usize, ?[]const u8, u64, bool, ui.Color, f32, f32, bool, i64, bool } {
    var said: usize = 0;
    for (turn.items.items) |it| switch (it) {
        .text, .thought => |b| said += b.items.len,
        .tool => {},
    };
    var buf: [128]u8 = undefined;
    return .{
        turn.serial,
        .{ turn.prompt.items.len, turn.images.items.len, turn.files.items.len, turn.items.items.len, said },
        turn.stop,
        // By its letters: the agent may put another name where it lay.
        std.hash.Wyhash.hash(0, modelOf(a, s, &buf)),
        t.is_dark,
        t.accent,
        a.store.data.text_size,
        // Pictures are as wide as the column lets them.
        width,
        pins.has(a, s, index),
        // The files it changed, and whether they can go back now.
        if (s.files.at(index)) |k| k.at else 0,
        rewind.can(s),
    };
}

/// What comes after the turns: loading, the approval and question cards,
/// the error, what was put back.
fn tail(a: *App, c: *ui.Context, s: *Session, dimmed: bool) void {
    const items = s.thread.turns.items;
    if (items.len == 0) {
        if (s.opening) loading(c, openingText(a, c, s)) else if (!s.loaded) loading(c, "Loading…");
    }
    if (dimmed) {
        if (s.permission != null) ui.text(c, "Waiting on your answer. Click to work in this one.", .{ .size = 13, .color = t.amber_700 });
        return;
    }
    if (s.opening and items.len > 0) loading(c, "Loading the session…");
    agents.pill(a, c, s);
    if (s.permission) |p| prompts.permission(a, c, s, p);
    taskAsks(a, c, s);
    pausedRow(a, c, s);
    if (s.question(c.alloc())) |q| prompts.question(a, c, s, q.turn, q.q);
    if (s.err) |e| errorCard(a, c, s, e);
    if (s.files.undo) |u| undoRow(a, c, s, u.files);
}

/// The tasks' reports that woke a lead, in place of a prompt: a line a
/// task, and all it was told on a click.
fn reports(a: *App, c: *ui.Context, s: *Session, index: usize, text: []const u8) void {
    const col = ui.div(c).column().wFull().gap(6);
    defer col.end();
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        // "## t3: its title (its agent)".
        if (!std.mem.startsWith(u8, l, "## t") or l.len < 5 or !std.ascii.isDigit(l[4])) continue;
        c.keyed(lines.index orelse text.len);
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        comp.icon(c, "users", .{ .size = 12, .color = t.pink_900 });
        ui.text(c, "Report", .{ .size = 13, .weight = .medium });
        const n = ui.div(c).grow().w(0).clip();
        defer n.end();
        ui.text(c, l[3..], .{ .size = 13, .color = t.gray_700 });
    }
    const open = turns.stepOpen(s, index, prompt_open);
    if (open) {
        const box = ui.div(c).column().wFull().px(14).py(10).rounded(10).bg(t.alpha_100);
        c.node(box.index).style.selectable = true;
        defer box.end();
        ui.text(c, text, .{ .size = 13, .wrap = true, .leading = 1.45 });
    }
    if (comp.textButton(c, if (open) "Hide what it was told" else "Show what it was told")) {
        turns.toggleStep(a, s, index, prompt_open);
        a.redraw();
    }
}

/// A lead woken many times over with no word from the user asks first.
fn pausedRow(a: *App, c: *ui.Context, s: *Session) void {
    if (!orchestra.paused(a, s)) return;
    const box = ui.div(c).row().wFull().gap(10).px(14).py(10).itemsCenter().rounded(10).border(t.alpha_300);
    defer box.end();
    {
        const words = ui.div(c).column().grow();
        defer words.end();
        ui.text(c, c.print("Went on by itself {d} times in a row. More reports are in: go on?", .{orchestra.wakes_max}), .{ .size = 13, .wrap = true });
    }
    if (comp.outlineButton(c, "Go on", null)) orchestra.goOn(a, s);
}

/// The approvals the tasks `s` handed out wait on, answered here: the
/// user stays in the lead's session.
fn taskAsks(a: *App, c: *ui.Context, s: *Session) void {
    for (orchestra.tasksOf(a, c.alloc(), s)) |task| {
        if (task.status != .running) continue;
        const child = a.byKey(task.child) orelse continue;
        const p = child.permission orelse continue;
        c.keyed(.{ "task-ask", task.id });
        const box = ui.div(c).column().wFull().gap(6);
        defer box.end();
        {
            const h = ui.div(c).row().wFull().gap(8).px(4).itemsCenter();
            defer h.end();
            comp.icon(c, "users", .{ .size = 12, .color = t.pink_900 });
            ui.text(c, a.agentName(task.agent), .{ .size = 12, .weight = .semibold });
            {
                const n = ui.div(c).grow().w(0).clip();
                defer n.end();
                ui.text(c, c.print("t{d} · {s}", .{ task.id, task.title }), .{ .size = 12, .color = t.gray_700 });
            }
            if (comp.textButton(c, "Open")) return sessions.select(a, child);
        }
        prompts.permission(a, c, child, p);
    }
}

/// What the opening waits on, and for how long once it is more than a
/// moment: the agent starting, or the agent reading the session (a long
/// one is read whole before any of it comes).
fn openingText(a: *App, c: *ui.Context, s: *const Session) []const u8 {
    const name = a.agentName(s.agent);
    const what = switch (s.opening_step) {
        .starting => c.print("Starting {s}…", .{name}),
        .reading => c.print("{s} is reading the session…", .{name}),
    };
    if (s.opening_since == 0) return what;
    const secs = @divTrunc(a.now() - s.opening_since, 1000);
    c.frameIn(1);
    if (secs < 3) return what;
    return c.print("{s} {d}s", .{ what, secs });
}

fn loading(c: *ui.Context, what: []const u8) void {
    const r = ui.div(c).row().gap(8).itemsCenter().h(24);
    defer r.end();
    comp.spinner(c, 14);
    ui.text(c, what, .{ .size = 13, .color = t.gray_700 });
}

fn errorCard(a: *App, c: *ui.Context, s: *Session, e: []const u8) void {
    const wrap = ui.div(c).column().wFull().gap(8);
    defer wrap.end();
    comp.errorCard(c, if (s.conn == null and !s.opening) "The agent stopped" else "Something went wrong", e);
    const row = ui.div(c).row().gap(8).pl(4);
    defer row.end();
    if (s.conn == null and !s.opening) {
        if (comp.textButton(c, "Restart the agent")) agent.reload(a, s);
        if (comp.textButton(c, "Agent settings")) @import("settings/settings.zig").open(a);
    }
    if (comp.textButton(c, "Dismiss")) s.setError(null);
}

/// Under a turn that changed files: how many (unless its card says so
/// above), and going back to before it.
fn filesRow(a: *App, c: *ui.Context, s: *Session, index: usize, said: bool) void {
    const kept = s.files.at(index) orelse return;
    const r = ui.div(c).row().gap(8).h(24).itemsCenter();
    defer r.end();
    if (!said) {
        ui.text(c, c.print("{d} file{s} changed", .{ kept.files, if (kept.files == 1) "" else "s" }), .{ .size = 13, .color = t.gray_700 });
        comp.stat(c, kept.added, kept.removed);
    }
    if (rewind.can(s) and comp.textButton(c, "Restore files to before this")) rewind.ask(a, s, index);
}

/// Files were put back: said, until the next prompt, with a way back.
fn undoRow(a: *App, c: *ui.Context, s: *Session, files: usize) void {
    const r = ui.div(c).row().gap(8).itemsCenter();
    defer r.end();
    comp.icon(c, "check", .{ .size = 13, .color = t.green_900 });
    ui.text(c, c.print("Restored {d} file{s}", .{ files, if (files == 1) "" else "s" }), .{ .size = 13, .color = t.gray_900 });
    if (rewind.can(s) and comp.textButton(c, "Undo")) rewind.undo(a, s);
}

fn drawTurn(a: *App, c: *ui.Context, s: *Session, index: usize, turn: *Turn, files: []const git.Change) void {
    const col = ui.div(c).column().wFull().gap(20);
    defer col.end();
    if (turn.prompt.items.len > 0 or turn.images.items.len > 0 or turn.files.items.len > 0) {
        if (std.mem.startsWith(u8, turn.prompt.items, orchestra.report_mark)) reports(a, c, s, index, turn.prompt.items) else {
            const editing = if (a.prompt_edit) |e| e.session == s.key and e.turn == index else false;
            if (editing) editBox(a, c, s) else {
                const p = ui.div(c).column().wFull().itemsEnd().gap(4);
                defer p.end();
                const hot = p.hovered();
                if (turn.prompt.items.len > 0) longPrompt(a, c, s, index, turn.prompt.items);
                if (turn.images.items.len > 0) thumbnails(a, c, turn);
                if (turn.files.items.len > 0) fileChips(c, turn);
                promptActions(a, c, s, index, turn, hot and a.active == s);
            }
        }
    }
    const work = turn.work();
    var any_work = false;
    for (work) |it| switch (it) {
        .text, .thought => |b| {
            if (std.mem.trim(u8, b.items, " \r\n\t").len > 0) any_work = true;
        },
        .tool => any_work = true,
    };
    if (turn.running()) working(a, c, s, index, turn) else if (any_work) worked(a, c, s, index, turn);
    const whole = turn.answer(c.alloc());
    const answer = flow(c, turn, whole);
    if (std.mem.trim(u8, answer, " \r\n\t").len > 0) {
        const ans = ui.div(c).column().wFull().gap(14);
        defer ans.end();
        if (turn.md == null) turn.md = ui.Markdown.init(a.gpa);
        const from = c.nodes.items.len;
        const streaming = turn.running() or answer.len < whole.len;
        // While it streams the answer only grows: a key of it lets the
        // document compare its ends, not the whole reply, each frame. A
        // tool call after it starts another answer: another key.
        const key: ?u64 = if (streaming) std.hash.Wyhash.hash(0, std.mem.asBytes(&[4]u64{ s.key, index, turn.answerStart(), @bitCast(turn.started) })) else null;
        const r = ui.markdown(c, answer, .{ .state = &turn.md.?, .streaming = streaming, .stream = key, .extensions = md_ext, .size = 14, .copy_markdown = true, .images = @import("../app/pictures.zig").reader(a, c, s) });
        if (r.link) |url| _ = myzig.shell.openUrl(url);
        viewer.clickable(a, c, from);
        if (r.copied != null) a.copiedToast("Copied");
        if (!turn.running()) footer(a, c, s, index, turn, answer);
    }
    if (files.len > 0) timeline.filesCard(a, c, files);
    filesRow(a, c, s, index, files.len > 0);
    if (turn.stop) |why| ui.text(c, why, .{ .size = 13, .color = t.gray_700, .wrap = true });
}

/// As much of a streamed answer as has flowed out: each frame a little
/// more of what is still to show, a fifth of it or two letters at the least,
/// so an answer the agent sends in lumps reads as it is written. A turn
/// that did not run here, or that has caught up, shows all of it.
/// Models write steps as "Then:" and "2. Run it" on the next line: a list.
pub const md_ext: ui.MarkdownExtensions = .{ .any_number_interrupts = true };

fn flow(c: *ui.Context, turn: *Turn, whole: []const u8) []const u8 {
    if (!turn.timed or turn.shown >= whole.len) {
        turn.shown = whole.len;
        return whole;
    }
    // Caught up when the turn ended: the rest at once, nothing waits on it.
    if (!turn.running() and turn.shown == 0) {
        turn.shown = whole.len;
        return whole;
    }
    const left = whole.len - turn.shown;
    const more = @max(2, (left * 18 + 99) / 100);
    var n = @min(whole.len, turn.shown + more);
    while (n < whole.len and n > 0 and (whole[n] & 0xc0) == 0x80) n += 1;
    turn.shown = n;
    if (n < whole.len) c.frameIn(1.0 / 60.0);
    return whole[0..n];
}

/// Under a prompt, while the pointer is on it: when it was sent, and
/// buttons to send it again, edit it, and copy it. The row keeps its room
/// when hidden: nothing moves as the pointer comes and goes.
fn promptActions(a: *App, c: *ui.Context, s: *Session, index: usize, turn: *Turn, show: bool) void {
    const row = ui.div(c).row().h(26).gap(2).itemsCenter();
    defer row.end();
    if (!show) return;
    if (turn.timed) {
        var buf: [32]u8 = undefined;
        const t0 = ui.div(c).pr(6);
        ui.text(c, format.ago(&buf, a.now(), turn.started), .{ .size = 12, .color = t.gray_700 });
        t0.end();
    }
    const can = !s.thread.running() and s.live();
    if (can and comp.iconButton(c, "arrow.clockwise", 14, "Send again")) _ = turns.resend(a, s, index, null);
    if (can and comp.iconButton(c, "pencil", 14, "Edit and send again")) turns.startEdit(a, s, index);
    // The turns before it go along; this one waits in the composer, to change.
    if (comp.iconButton(c, "branch", 14, "Edit in a new session")) return sessions.fork(a, s, index, turn.prompt.items);
    if (comp.iconButton(c, "copy", 14, "Copy")) {
        myzig.clipboard.writeText(turn.prompt.items);
        a.copiedToast("Copied the prompt");
    }
}

/// A prompt edited in place: Enter sends it as a new turn, Escape lets go.
fn editBox(a: *App, c: *ui.Context, s: *Session) void {
    const e = &a.prompt_edit.?;
    const col = ui.div(c).column().wFull().itemsEnd().gap(8);
    defer col.end();
    {
        const box = ui.div(c).column().wFull().maxW(560).px(14).py(10).rounded(18).bg(t.gray_200).border(t.alpha_400);
        defer box.end();
        const id = c.peekId(null);
        if (c.focus != id and e.text.id == 0) c.focus = id;
        if (c.focus == id) {
            if (composer.takeKey(c, .escape)) return turns.endEdit(a);
            if (composer.takeKey(c, .enter)) return turns.sendEdit(a, s);
        }
        _ = ui.textArea(c, &e.text, .{ .lines = .{ 1, 12 }, .bare = true, .size = 14 });
    }
    const row = ui.div(c).row().gap(8).itemsCenter();
    defer row.end();
    ui.text(c, "Sent as a new turn; the agent keeps what came before.", .{ .size = 12, .color = t.gray_700 });
    if (comp.outlineButton(c, "Cancel", "Esc")) return turns.endEdit(a);
    if (comp.primaryButton(c, "Send", "⏎")) turns.sendEdit(a, s);
}

/// The step key under which a turn keeps its long prompt open.
const prompt_open = std.math.maxInt(u32);
/// A prompt longer than this shows its start, and a button for the rest:
/// a pasted file is otherwise a bubble many screens tall.
const prompt_lines = 12;
const prompt_bytes = 1600;

/// Where `text` is cut to show its start: after `prompt_lines` lines or
/// about `prompt_bytes` bytes (at a character's start); null when it is
/// short enough to show whole.
pub fn promptCut(text: []const u8) ?usize {
    var lines: usize = 0;
    for (text, 0..) |ch, i| {
        if (ch == '\n') {
            lines += 1;
            if (lines == prompt_lines and i + 1 < text.len) return i;
        }
        if (i >= prompt_bytes and (ch & 0xc0) != 0x80) return i;
    }
    return null;
}

fn longPrompt(a: *App, c: *ui.Context, s: *Session, index: usize, prompt: []const u8) void {
    const cut = promptCut(prompt) orelse return bubble(c, prompt);
    const open = turns.stepOpen(s, index, prompt_open);
    bubble(c, if (open) prompt else c.print("{s}…", .{std.mem.trimEnd(u8, prompt[0..cut], " \r\n\t")}));
    const lines = std.mem.count(u8, prompt, "\n") + 1;
    const label = if (open) "Show less" else c.print("Show all {d} lines", .{lines});
    if (comp.textButton(c, label)) {
        turns.toggleStep(a, s, index, prompt_open);
        a.redraw();
    }
}

fn bubble(c: *ui.Context, prompt: []const u8) void {
    const b = ui.div(c).maxW(520).px(16).py(10).rounded(18).bg(t.gray_200);
    c.node(b.index).style.selectable = true;
    defer b.end();
    // With a link in it: drawn as Markdown that says nothing but the words
    // as typed (`format.plainMarkdown`), so the link opens.
    if (format.hasLink(prompt)) {
        const r = ui.markdown(c, format.plainMarkdown(c.alloc(), prompt), .{ .size = 14 });
        if (r.link) |url| _ = myzig.shell.openUrl(url);
        return;
    }
    ui.text(c, prompt, .{ .size = 14, .wrap = true, .leading = 1.45 });
}

fn thumbnails(a: *App, c: *ui.Context, turn: *Turn) void {
    const row = ui.div(c).row().gap(8).justifyEnd();
    defer row.end();
    for (turn.images.items, 0..) |img, i| {
        c.keyed(i);
        const box = ui.div(c).minW(40).center().rounded(10).border(t.alpha_300).clip();
        c.node(box.index).style.min_height = 40;
        defer box.end();
        if (!viewer.thumbnail(a, c, img.key, img.bytes, 96, 10)) comp.icon(c, "file", .{ .size = 16, .color = t.gray_700 });
    }
}

/// The files the prompt linked, under its words; a click opens one.
/// The widest a file under a prompt is drawn.
const chip_w: f32 = 360;

fn fileChips(c: *ui.Context, turn: *Turn) void {
    const col = ui.div(c).column().itemsEnd().gap(6);
    defer col.end();
    for (turn.files.items, 0..) |f, i| {
        c.keyed(i);
        // As wide as its name, up to a limit: a longer name is cut in its
        // middle, the extension kept, and shows whole on hover.
        const style: ui.TextStyle = .{ .size = 13 };
        const natural = c.text.width(f.name, style) + 13 + 8 + 20 + 6;
        const chip = ui.div(c).row().w(@min(chip_w, natural)).h(34).px(10).gap(8).itemsCenter().rounded(9).bg(t.alpha_100).border(t.alpha_300).hover(t.alpha_200).control();
        comp.icon(c, "paperclip", .{ .size = 13, .color = t.blue_900 });
        comp.fitted(c, f.name, style, .middle);
        chip.end();
        const it = chip.interaction();
        if (it.hovered) c.cursor = .hand;
        if (natural > chip_w) ui.tooltip(c, it, f.name);
        if (comp.press(chip)) {
            const shell = @import("myzig").shell;
            _ = if (std.mem.startsWith(u8, f.path, "file:")) shell.openUrl(f.path) else shell.openPath(f.path);
        }
    }
}

fn actionCount(c: *ui.Context, turn: *const Turn) []const u8 {
    const n = turn.toolCount();
    return c.print("{d} action{s}", .{ n, if (n == 1) "" else "s" });
}

/// What a done turn's calls did, in a sentence ("Read 3 files, edited 2
/// files, ran 4 commands"); its count of actions when that says nothing.
fn didWhat(c: *ui.Context, turn: *const Turn) []const u8 {
    var calls: std.ArrayList(*const transcript.Tool) = .empty;
    for (turn.items.items) |it| if (it == .tool) calls.append(c.alloc(), it.tool) catch {};
    const line = tools.sentence(c.alloc(), calls.items);
    return if (line.len > 0) line else actionCount(c, turn);
}

fn timed(a: *App, turn: *const Turn) bool {
    return turn.timed and turn.elapsed(a.now()) >= 1000;
}

fn working(a: *App, c: *ui.Context, s: *Session, index: usize, turn: *Turn) void {
    const col = ui.div(c).column().wFull().gap(8);
    defer col.end();
    {
        const head = ui.div(c).row().h(24).gap(8).itemsCenter();
        defer head.end();
        comp.spinner(c, 14);
        var buf: [32]u8 = undefined;
        ui.text(c, if (s.stopping != null) "Stopping…" else if (s.permission != null) "Waiting for you" else "Working", .{ .size = 13 });
        ui.text(c, c.print("{s} · {s}", .{ transcript.duration(&buf, turn.elapsed(a.now())), actionCount(c, turn) }), .{ .size = 13, .color = t.gray_700 });
    }
    const list = timeline.entries(c.alloc(), s, index, turn.work());
    const recent = list[list.len -| 6..];
    if (recent.len > 0) timeline.draw(a, c, s, index, recent, if (s.permission) |p| p.tool.id else null);
    if (s.thread.plan.len > 0) plan(c, s);
}

/// The agent's plan, as Claude Code's to-do list keeps it.
fn plan(c: *ui.Context, s: *Session) void {
    const box = ui.div(c).column().wFull().gap(4).pl(26).pt(4);
    defer box.end();
    for (s.thread.plan, 0..) |e, i| {
        c.keyed(i);
        const row = ui.div(c).row().gap(8).itemsCenter();
        defer row.end();
        const done = std.mem.eql(u8, e.status, "completed");
        const now = std.mem.eql(u8, e.status, "in_progress");
        comp.icon(c, if (done) "check" else if (now) "chevron-right" else "square", .{ .size = 12, .color = if (done) t.green_900 else if (now) t.blue_900 else t.gray_600 });
        ui.text(c, e.content, .{ .size = 13, .color = if (done) t.gray_700 else if (now) t.gray_1000 else t.gray_900 });
    }
}

fn worked(a: *App, c: *ui.Context, s: *Session, index: usize, turn: *Turn) void {
    const open = s.expanded.contains(index);
    const tone = if (open) t.gray_1000 else t.gray_900;
    const col = ui.div(c).column().wFull().gap(8);
    defer col.end();
    {
        // A button, not a line of words: a pill as the pointer comes on it.
        const head = ui.div(c).row().h(26).px(8).gap(6).itemsCenter().rounded(6).hover(t.alpha_100).control();
        var buf: [32]u8 = undefined;
        const is_timed = timed(a, turn);
        ui.text(c, if (is_timed) c.print("Worked for {s}", .{transcript.duration(&buf, turn.elapsed(a.now()))}) else "Worked", .{ .size = 13, .color = tone });
        // What it did, cut short where the column ends.
        {
            const d = ui.div(c).maxW(560).clip();
            defer d.end();
            ui.text(c, c.print("· {s}", .{didWhat(c, turn)}), .{ .size = 13, .color = t.gray_700 });
        }
        timeline.chevron(c, open, tone);
        head.end();
        if (comp.press(head)) turns.toggleTurn(a, index);
    }
    if (open) timeline.draw(a, c, s, index, timeline.entries(c.alloc(), s, index, turn.work()), null);
}

fn footer(a: *App, c: *ui.Context, s: *Session, index: usize, turn: *Turn, answer: []const u8) void {
    const row = ui.div(c).row().h(28).gap(2).itemsCenter();
    defer row.end();
    if (comp.iconButton(c, "copy", 14, "Copy the answer")) {
        myzig.clipboard.writeText(answer);
        a.copiedToast("Copied the answer");
    }
    pinButton(a, c, s, index);
    // The conversation up to this answer, in a session of its own.
    if (!turn.running() and comp.iconButton(c, "branch", 14, "Fork from here")) return sessions.fork(a, s, index + 1, null);
    if (!turn.timed) return;
    var buf: [128]u8 = undefined;
    var dbuf: [32]u8 = undefined;
    const m = modelOf(a, s, &buf);
    const note = if (timed(a, turn)) c.print("{s} · {s}", .{ m, transcript.duration(&dbuf, turn.elapsed(a.now())) }) else m;
    const p = ui.div(c).pl(6);
    defer p.end();
    ui.text(c, note, .{ .size = 12, .color = t.gray_700 });
}

/// Pins the answer, or unpins it: in the accent while pinned.
fn pinButton(a: *App, c: *ui.Context, s: *Session, index: usize) void {
    const on = pins.has(a, s, index);
    const b = ui.div(c).w(28).h(28).center().rounded(6).control();
    const hot = b.hovered();
    _ = b.hover(t.alpha_200);
    comp.icon(c, "pin", .{ .size = 14, .color = if (on) t.accent else if (hot) t.gray_1000 else t.gray_900 });
    b.end();
    ui.tooltip(c, b.interaction(), if (on) "Unpin" else "Pin this answer");
    if (comp.press(b)) pins.toggle(a, s, index);
}

/// At the thread's top left while anything is pinned: a button with how
/// many, whose menu lists them, the session's start first; picking one
/// scrolls to it.
fn pinsButton(a: *App, c: *ui.Context, s: *Session, box: ui.Div) void {
    const list = pins.list(a, s);
    if (list.len == 0) return;
    _ = c.rects.get(c.node(box.index).id) orelse return;
    const b = ui.div(c).absolute().offset(12, 12).row().h(28).px(8).gap(6).itemsCenter().rounded(8).bg(t.background_100).border(t.alpha_300).shadow(t.shadow_pop).control();
    if (a.menus.pins.isOpen()) _ = b.bg(t.gray_100) else _ = b.hover(t.gray_100);
    comp.icon(c, "pin", .{ .size = 13, .color = t.accent });
    ui.text(c, c.print("{d}", .{list.len}), .{ .size = 12, .weight = .medium, .color = t.gray_900 });
    b.end();
    const it = b.interaction();
    if (!a.menus.pins.isOpen()) ui.tooltip(c, it, "Pinned answers");
    const m = ui.buttonMenu(c, &a.menus.pins, it) orelse return;
    defer m.end();
    if (m.item("Session start", .{ .icon = "arrow-up" })) pins.jump(a, s, 0);
    m.separator();
    for (list) |p| {
        c.keyed(p.turn);
        // Cut with "…" to the menu's widest (360) less its padding, the pin
        // and the gap: a menu item does not cut its own text.
        const name = comp.shorten(c, p.label, .{ .size = 13 }, 300, .end);
        if (m.item(name, .{ .icon = "pin" })) pins.jump(a, s, p.turn);
    }
}

/// The model a session answers with, or its agent.
fn modelOf(a: *App, s: *const Session, buf: []u8) []const u8 {
    return if (s.option("model")) |o| format.modelName(buf, o.current, nameOf(o)) else a.agentName(s.agent);
}

fn nameOf(o: anytype) []const u8 {
    for (o.choices) |ch| if (std.mem.eql(u8, ch.value, o.current)) return ch.name;
    return "";
}

/// A session with nothing said yet: its agent starting, or what failed.
pub fn empty(a: *App, c: *ui.Context, s: *Session) void {
    const box = ui.div(c).column().wFull().grow().px(40).pb(12).itemsCenter().justifyEnd();
    defer box.end();
    const col = ui.div(c).column().wFull().maxW(t.column).gap(16);
    defer col.end();
    if (s.err) |e| errorCard(a, c, s, e) else if (s.opening) loading(c, c.print("Starting {s}…", .{a.agentName(s.agent)}));
}

/// The session beside the active one: dimmed, read only; a click on it
/// swaps the two.
pub fn beside(a: *App, c: *ui.Context, s: *Session) void {
    const col = ui.div(c).column().sizeFull();
    defer col.end();
    {
        const head = ui.div(c).row().wFull().h(44).pl(20).pr(10).gap(8).itemsCenter();
        defer head.end();
        {
            const l = ui.div(c).grow().w(0).clip();
            defer l.end();
            ui.text(c, a.label(s), .{ .size = 13, .color = t.gray_900 });
        }
        if (s.permission != null) comp.dot(c, t.amber_700) else if (s.thread.running()) comp.spinner(c, 12);
        if (comp.iconButton(c, "x", 14, "Close")) sessions.closeBeside(a);
    }
    c.keyed(.{ @as(u8, 'b'), s.key });
    const scroll = ui.div(c).column().wFull().grow().h(0).opacity(0.6).control();
    turnList(a, c, s, &s.rows_beside, true, 24);
    scroll.end();
    const it = scroll.interaction();
    if (it.hovered) c.cursor = .hand;
    if (it.clicked) sessions.swapBeside(a);
}

test "a long prompt shows its start" {
    try std.testing.expect(promptCut("short\nprompt") == null);
    var buf: [400]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (0..20) |i| try w.print("line {d}\n", .{i});
    const text = w.buffered();
    const cut = promptCut(text).?;
    try std.testing.expectEqual(@as(usize, prompt_lines - 1), std.mem.count(u8, text[0..cut], "\n"));
    var wbuf: [2000]u8 = undefined;
    for (0..1000) |i| @memcpy(wbuf[i * 2 ..][0..2], "é");
    const wide: []const u8 = &wbuf;
    const at = promptCut(wide).?;
    try std.testing.expect(at >= prompt_bytes and std.unicode.utf8ValidateSlice(wide[0..at]));
}
