//! A turn's work log: what the agent said on the way, its thoughts, and
//! its steps, like calls folded together, a failure's output under it;
//! and the card of the files a turn changed.
const std = @import("std");
const ui = @import("myzig").ui;
const app_mod = @import("../app/app.zig");
const state = @import("../app/state.zig");
const turns = @import("../app/turns.zig");
const transcript = @import("../model/transcript.zig");
const tools = @import("../model/tools.zig");
const git = @import("../host/git.zig");
const t = @import("../design/tokens.zig");
const comp = @import("../design/components.zig");
const agent_terms = @import("../app/agent_terms.zig");
const results = @import("../model/results.zig");
const diff = @import("diff.zig");
const agents = @import("agents.zig");

const App = app_mod.App;
const Session = state.Session;
const Tool = transcript.Tool;
const Item = transcript.Item;

/// `live`: still coming, the turn's last item. `ms`: how long it went on,
/// when it was timed here.
pub const Thought = struct { body: []const u8, at: usize, open: bool, live: bool = false, ms: ?i64 = null };

pub const Entry = union(enum) {
    say: struct { body: []const u8, at: usize },
    thought: Thought,
    /// `summary`: what a folded run did, in a sentence ("Read 3 files,
    /// searched for 2 patterns"), shown instead of its first call.
    step: struct { tool: *Tool, more: usize, group: ?usize, open: bool, summary: ?[]const u8 = null },
    output: []const u8,
    /// A failed step's first line of what went wrong, under it while it is
    /// folded: no need to open it to see why.
    err: []const u8,
    /// An edit's lines: small ones always, any as its step is opened.
    /// `whole`: where a click on a folded run keeps that the lines show
    /// whole (a step key); null where they always do.
    diff: struct { lines: []const git.DiffLine, max: ?usize, whole: ?usize = null },
    /// A command opened: all of it and what it printed, in a card.
    run: *Tool,
    /// A subagent's own log, folded under the step that started it.
    agent: struct { tool: *Tool, at: usize, open: bool },
};

fn settled(x: *const Tool) bool {
    return !tools.failed(x) and !tools.live(x) and tools.delegated(x) == null;
}

/// Whether the done calls `x` and `next` fold into one step: of one kind
/// (but edits), or both only looking (reads, searches, fetches: Claude Code's own log
/// folds those into a sentence).
fn folds(x: *const Tool, next: *const Tool) bool {
    if (!settled(next)) return false;
    // Edits stand alone, each with its lines, as Claude Code's log has them.
    if (std.mem.eql(u8, x.kind, "edit") or std.mem.eql(u8, next.kind, "edit")) return false;
    return std.mem.eql(u8, next.kind, x.kind) or (tools.looks(x) and tools.looks(next));
}

/// The log's entries, in `ar`'s memory: thoughts in a row join, calls of
/// one kind in a row fold into one step, and so do calls that only look
/// (opened, they list each).
pub fn entries(ar: std.mem.Allocator, s: *const Session, turn: usize, work: []const Item) []Entry {
    var out: std.ArrayList(Entry) = .empty;
    // The turn itself, for its thoughts' times; a subagent's log has none.
    const own: ?*const transcript.Turn = if (turn & sub_bit == 0 and turn < s.thread.turns.items.len) s.thread.turns.items[turn] else null;
    var i: usize = 0;
    while (i < work.len) {
        const at = i;
        switch (work[i]) {
            .text => |body| {
                if (std.mem.trim(u8, body.items, " \r\n\t").len > 0) out.append(ar, .{ .say = .{ .body = body.items, .at = at } }) catch {};
                i += 1;
                continue;
            },
            .thought => |body| {
                const b = std.mem.trim(u8, body.items, " \r\n\t");
                i += 1;
                if (b.len == 0) continue;
                const live = if (own) |o| o.thinking(at) else false;
                const ms = if (own) |o| o.thoughtFor(at) else null;
                if (out.items.len > 0 and out.items[out.items.len - 1] == .thought) {
                    const last = &out.items[out.items.len - 1].thought;
                    last.body = std.fmt.allocPrint(ar, "{s}\n\n{s}", .{ last.body, b }) catch last.body;
                    last.live = live;
                    if (ms) |m| last.ms = (last.ms orelse 0) + m;
                } else {
                    // Open as it comes, folded once it ended: each with a
                    // key of its own, so folding one while it came leaves the
                    // other as it was.
                    const open = if (live) !turns.stepOpen(s, turn, at | live_bit) else turns.stepOpen(s, turn, at);
                    out.append(ar, .{ .thought = .{ .body = b, .at = at, .open = open, .live = live, .ms = ms } }) catch {};
                }
                continue;
            },
            .tool => {},
        }
        const tool = work[i].tool;
        var run: usize = 1;
        if (settled(tool)) {
            while (i + run < work.len and work[i + run] == .tool) {
                if (!folds(tool, work[i + run].tool)) break;
                run += 1;
            }
        }
        const more = run - 1;
        // A run's key apart from its first call's, which opens on its own.
        const key = if (more > 0) at | group_bit else at;
        const is_open = turns.stepOpen(s, turn, key);
        if (more > 0 and is_open) {
            // Its sentence heads it, and folds it again; under it each call,
            // each opening on what it did.
            var said: []const u8 = "";
            if (ar.alloc(*const Tool, run)) |calls| {
                for (calls, work[i .. i + run]) |*x, it| x.* = it.tool;
                said = tools.sentence(ar, calls);
            } else |_| {}
            const head = if (said.len > 0) said else std.fmt.allocPrint(ar, "{d} steps", .{run}) catch "Steps";
            out.append(ar, .{ .step = .{ .tool = tool, .more = more, .group = key, .open = true, .summary = head } }) catch {};
            for (work[i .. i + run], 0..) |it, n| {
                const can = results.opens(it.tool);
                const o = can and turns.stepOpen(s, turn, at + n);
                out.append(ar, .{ .step = .{ .tool = it.tool, .more = 0, .group = if (can) at + n else null, .open = o } }) catch {};
                if (o) openedDetail(ar, &out, s, turn, at + n, it.tool);
            }
            i += run;
            continue;
        }
        var summary: ?[]const u8 = null;
        if (more > 0 and tools.looks(tool)) {
            if (ar.alloc(*const Tool, run)) |calls| {
                for (calls, work[i .. i + run]) |*x, it| x.* = it.tool;
                summary = tools.sentence(ar, calls);
            } else |_| {}
        }
        i += run;
        // A step of its own opens on what it did: an edit's diff, the output.
        const can_open = more == 0 and results.opens(tool);
        const open_now = can_open and is_open;
        out.append(ar, .{ .step = .{ .tool = tool, .more = more, .group = if (more > 0 or can_open) key else null, .open = open_now, .summary = summary } }) catch {};
        if (tool.children.items.len > 0) out.append(ar, .{ .agent = .{ .tool = tool, .at = at, .open = turns.stepOpen(s, turn, at) } }) catch {};
        if (open_now) {
            openedDetail(ar, &out, s, turn, key, tool);
            continue;
        }
        // Folded, a step shows nothing under it, as Claude's own log has
        // it: a click opens it. A command running shows what it prints
        // last, as it prints it.
        const running = more == 0 and tools.live(tool) and std.mem.eql(u8, tool.kind, "execute");
        if (running) if (lastLines(ar, tool.output, 4)) |l| out.append(ar, .{ .output = l }) catch {};
        if (more == 0 and tools.failed(tool)) if (firstLine(ar, tool.output)) |l| out.append(ar, .{ .err = l }) catch {};
    }
    return out.items;
}

/// Where a run of calls keeps whether it is open: apart from its first
/// call's own key, its index in the turn.
const group_bit: usize = 1 << 30;
/// Where a thought keeps whether it was folded as it came.
const live_bit: usize = 1 << 29;
/// A subagent's log, drawn with its own turn numbers.
const sub_bit: usize = 1 << 31;
/// Where an opened edit keeps that its unchanged lines show whole.
const whole_bit: usize = 1 << 28;

/// What an opened step shows: an edit's lines; a command, all of it and
/// what it printed; anything else, the start of what it gave back.
fn openedDetail(ar: std.mem.Allocator, out: *std.ArrayList(Entry), s: *const Session, turn: usize, key: usize, tool: *Tool) void {
    if (std.mem.eql(u8, tool.kind, "edit") or std.mem.eql(u8, tool.kind, "move")) {
        if (results.editLines(ar, tool)) |l| {
            const whole = key | whole_bit;
            const lines = if (turns.stepOpen(s, turn, whole)) l else diff.fold(ar, l);
            out.append(ar, .{ .diff = .{ .lines = lines, .max = 400, .whole = whole } }) catch {};
        }
    } else if (std.mem.eql(u8, tool.kind, "execute")) {
        out.append(ar, .{ .run = tool }) catch {};
    } else {
        const ls = results.lines(ar, tool.output);
        const cut = ls[0..@min(ls.len, 80)];
        if (cut.len > 0) out.append(ar, .{ .output = std.mem.join(ar, "\n", cut) catch "" }) catch {};
    }
}

/// The last `n` lines of `text` that hold something, without the colours a
/// terminal would show (ANSI escapes) or the fence a command's output came
/// in as Markdown.
fn lastLines(ar: std.mem.Allocator, text: []const u8, n: usize) ?[]const u8 {
    // From the end: a long command's output is read back no further than
    // the lines shown.
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (lines.items.len == n) break;
        const l = std.mem.trimEnd(u8, plain(ar, raw), "\r");
        const bare = std.mem.trim(u8, l, " \t");
        if (bare.len == 0 or std.mem.startsWith(u8, bare, "```")) continue;
        lines.append(ar, l) catch {};
    }
    if (lines.items.len == 0) return null;
    std.mem.reverse([]const u8, lines.items);
    return std.mem.join(ar, "\n", lines.items) catch null;
}

/// The first line of `text` that holds something, without colours or a
/// Markdown fence.
fn firstLine(ar: std.mem.Allocator, text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, plain(ar, raw), " \t\r");
        if (l.len == 0 or std.mem.startsWith(u8, l, "```")) continue;
        return l;
    }
    return null;
}

/// How many lines of `text` hold something, a fence's aside.
fn countLines(text: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or std.mem.startsWith(u8, l, "```")) continue;
        n += 1;
    }
    return n;
}

/// `line` without ANSI escapes (colours, the cursor's moves); itself when it
/// has none.
fn plain(ar: std.mem.Allocator, line: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, line, 0x1b) == null) return line;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] != 0x1b) {
            out.append(ar, line[i]) catch return line;
            i += 1;
            continue;
        }
        i += 1;
        if (i < line.len and line[i] == '[') {
            // CSI: parameters, then a final byte from @ to ~.
            i += 1;
            while (i < line.len and !(line[i] >= 0x40 and line[i] <= 0x7e)) i += 1;
            i += 1;
        } else if (i < line.len and line[i] == ']') {
            // OSC: to BEL or ESC \.
            while (i < line.len and line[i] != 0x07 and line[i] != 0x1b) i += 1;
            i += if (i < line.len and line[i] == 0x1b) 2 else 1;
        } else i += 1;
    }
    return out.items;
}

fn isStep(list: []const Entry, i: usize) bool {
    if (i >= list.len) return false;
    return list[i] == .step or list[i] == .thought;
}

/// Draws the entries; `asking` is the id of the call waiting for approval.
pub fn draw(a: *App, c: *ui.Context, s: *Session, turn: usize, list: []const Entry, asking: ?[]const u8) void {
    const col = ui.div(c).column().wFull();
    defer col.end();
    // A turn's steps sit in a box of their own, apart from what the agent
    // says between them; a subagent's log is in its box already.
    const boxed = turn & (1 << 31) == 0;
    var box: ?ui.Div = null;
    for (list, 0..) |e, i| {
        if (boxed and e != .say and box == null) {
            c.keyed(.{ turn, i, 1 });
            box = ui.div(c).column().wFull().px(4).py(4).rounded(10).bg(t.alpha_100.alpha(0.35)).border(t.line);
        } else if (e == .say) if (box) |bx| {
            bx.end();
            box = null;
        };
        c.keyed(.{ turn, i });
        const above = i > 0 and isStep(list, i - 1);
        const below = isStep(list, i + 1);
        switch (e) {
            .say => |x| say(a, c, s, x.body),
            .thought => |x| thought(a, c, s, turn, x, above, below and !x.open),
            .output => |body| output(c, body),
            .err => |line| errLine(c, line),
            .diff => |d| if (diffRow(c, d.lines, d.max)) if (d.whole) |w| turns.toggleStep(a, s, turn, w),
            .run => |x| runCard(a, c, s, x),
            .agent => |x| agent(a, c, s, turn, x.tool, x.at, x.open, asking),
            .step => |x| {
                const waiting = if (asking) |id| std.mem.eql(u8, id, x.tool.id) else false;
                step(a, c, s, turn, x.tool, x.more, x.group, x.open, above, below, waiting, x.summary);
            },
        }
    }
    if (box) |bx| bx.end();
}

/// The vertical rule of the log, with the step's mark on it.
fn gutterOpen(c: *ui.Context, above: bool) ui.Div {
    const g = ui.div(c).column().w(16).hFull().itemsCenter();
    ui.div(c).w(1).h(8).bg(if (above) t.alpha_300 else t.alpha_300.alpha(0)).end();
    return g;
}

fn gutterClose(c: *ui.Context, g: ui.Div, below: bool) void {
    ui.div(c).w(1).grow().bg(if (below) t.alpha_300 else t.alpha_300.alpha(0)).end();
    g.end();
}

pub fn chevron(c: *ui.Context, open: bool, tone: ui.Color) void {
    comp.icon(c, if (open) "chevron-down" else "chevron-right", .{ .size = 12, .color = tone });
}

fn say(a: *App, c: *ui.Context, s: *Session, body: []const u8) void {
    const d = ui.div(c).wFull().pt(5).pb(7);
    defer d.end();
    const from = c.nodes.items.len;
    const r = ui.markdown(c, std.mem.trim(u8, body, " \r\n\t"), .{ .extensions = @import("thread.zig").md_ext, .size = 14, .copy_markdown = true, .images = @import("../app/pictures.zig").reader(a, c, s) });
    @import("viewer.zig").clickable(a, c, from);
    if (r.link) |url| _ = @import("myzig").shell.openUrl(url);
}

/// A step's whole detail for its tooltip: a long command cut into lines
/// a tooltip can show, and at most so much of it.
fn fullDetail(c: *ui.Context, text: []const u8) ?[]const u8 {
    const t0 = std.mem.trim(u8, text, " \r\n\t");
    if (t0.len <= 60 and std.mem.indexOfScalar(u8, t0, '\n') == null) return null;
    const most = 1200;
    const shown = t0[0..@min(t0.len, most)];
    var out: std.ArrayList(u8) = .empty;
    var col: usize = 0;
    for (shown) |ch| {
        if (ch == '\n') col = 0 else if (col >= 96 and (ch & 0xc0) != 0x80) {
            out.append(c.alloc(), '\n') catch {};
            col = 0;
        }
        out.append(c.alloc(), ch) catch {};
        if (ch != '\n' and (ch & 0xc0) != 0x80) col += 1;
    }
    if (t0.len > most) out.appendSlice(c.alloc(), "…") catch {};
    return out.items;
}

/// A tip whose words wrap in its box, as a long command's must.
fn tip(c: *ui.Context, anchor: ui.Interaction, words: []const u8) void {
    _ = ui.tooltipBase(c, anchor) orelse return;
    ui.text(c, words, .{ .size = 12, .mono = true, .color = t.background_100, .wrap = true });
    ui.tooltipEnd(c, anchor);
}

/// "Thinking…" while it comes, open on what it thinks; then "Thought for
/// 8s", folded.
fn thought(a: *App, c: *ui.Context, s: *Session, turn: usize, x: Thought, above: bool, below: bool) void {
    const body = x.body;
    const open = x.open;
    const col = ui.div(c).column().wFull();
    defer col.end();
    const row = ui.div(c).row().wFull().h(30).px(6).gap(10).rounded(6).hover(t.alpha_100).control();
    const hot = row.hovered();
    {
        const g = gutterOpen(c, above);
        if (x.live) comp.spinner(c, 14) else comp.icon(c, "ellipsis", .{ .size = 14, .color = t.purple_900.alpha(0.8) });
        gutterClose(c, g, below);
    }
    {
        const r = ui.div(c).row().grow().w(0).hFull().gap(8).itemsCenter().clip();
        defer r.end();
        var buf: [32]u8 = undefined;
        const label = if (x.live) "Thinking…" else if (x.ms) |ms| c.print("Thought for {s}", .{thoughtTime(&buf, ms)}) else "Thought";
        ui.text(c, label, .{ .size = 12, .color = if (x.live) t.gray_900 else t.gray_700 });
        if (!open) {
            const d = ui.div(c).grow().w(0).clip();
            defer d.end();
            ui.text(c, tools.firstLine(body), .{ .size = 12, .color = t.gray_600 });
        }
        chevron(c, open, if (hot) t.gray_1000 else t.gray_700);
    }
    row.end();
    if (hot) c.cursor = .hand;
    if (comp.press(row)) turns.toggleStep(a, s, turn, if (x.live) x.at | live_bit else x.at);
    if (open) {
        const d = ui.div(c).wFull().pl(32).pr(6).pb(8);
        c.node(d.index).style.selectable = true;
        defer d.end();
        ui.text(c, body, .{ .size = 13, .color = t.gray_700, .wrap = true, .leading = 1.4 });
    }
}

/// A thought's length as Claude Code says it: "1s" at the least, then
/// seconds, then minutes and seconds.
fn thoughtTime(buf: []u8, ms: i64) []const u8 {
    const secs: i64 = @max(1, @divFloor(ms + 500, 1000));
    if (secs < 60) return std.fmt.bufPrint(buf, "{d}s", .{secs}) catch "";
    return std.fmt.bufPrint(buf, "{d}m {d}s", .{ @divFloor(secs, 60), @mod(secs, 60) }) catch "";
}

fn errLine(c: *ui.Context, line: []const u8) void {
    const pad = ui.div(c).wFull().pl(32).pr(6).pb(6).clip();
    defer pad.end();
    ui.text(c, line, .{ .size = 12, .mono = true, .color = t.red_900 });
}

/// What a done step came to, at its row's end, in a word: a command's
/// exit code, a file's lines read, a search's results.
fn stepStat(c: *ui.Context, x: *const Tool) void {
    if (tools.live(x) or tools.failed(x)) return;
    const eq = std.mem.eql;
    if (eq(u8, x.kind, "execute")) {
        const code = x.exit orelse return;
        ui.text(c, c.print("exit {d}", .{code}), .{ .size = 12, .mono = true, .color = if (code == 0) t.gray_600 else t.red_900 });
        return;
    }
    const n = if (eq(u8, x.kind, "read") or eq(u8, x.kind, "search")) countLines(x.output) else return;
    if (n == 0) return;
    const word = if (eq(u8, x.kind, "read")) (if (n == 1) "line" else "lines") else if (n == 1) "result" else "results";
    ui.text(c, c.print("{d} {s}", .{ n, word }), .{ .size = 12, .color = t.gray_600 });
}

fn output(c: *ui.Context, body: []const u8) void {
    const pad = ui.div(c).wFull().pl(32).pr(6).pt(2).pb(8);
    defer pad.end();
    // A shade on the box it is in, not a hole of black through it.
    const box = ui.div(c).column().wFull().px(12).py(8).rounded(8).bg(t.alpha_100).border(t.line).clip();
    c.node(box.index).style.selectable = true;
    defer box.end();
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| ui.text(c, l, .{ .size = 12, .mono = true, .color = t.gray_700 });
}

/// An edit's lines, under its step.
/// True when a folded run was clicked.
fn diffRow(c: *ui.Context, lines: []const git.DiffLine, max: ?usize) bool {
    const pad = ui.div(c).wFull().pl(32).pr(6).pt(2).pb(8);
    defer pad.end();
    // A pixel in, so its lines' colours leave the border whole.
    const box = ui.div(c).column().wFull().p(1).rounded(8).border(t.line).clip();
    defer box.end();
    const clicked = diff.block(c, lines, max);
    if (max) |m| if (lines.len > m) diff.moreLines(c, lines.len - m);
    return clicked;
}

/// A command opened, as Claude Code's own log boxes it: the whole command
/// after `$`, then what it printed, each with its own copy button.
fn runCard(a: *App, c: *ui.Context, s: *Session, x: *Tool) void {
    const pad = ui.div(c).wFull().pl(32).pr(6).pt(2).pb(10);
    defer pad.end();
    const box = ui.div(c).column().wFull().rounded(8).border(t.line).bg(t.background_100).clip();
    defer box.end();
    const command = std.mem.trim(u8, tools.field(x, "command") orelse tools.field(x, "cmd") orelse tools.step(x)[1], " \r\n\t");
    // A bar names each part and copies it; the part itself is a column,
    // so its words wrap at the card's width.
    // Run in one of bm-relay's terminals (ACP `terminal/create`): opened in
    // a tab, it shows as a terminal does, and takes keys.
    const term = agent_terms.ofTool(a, s, x.id);
    if (bar(c, "Command", if (x.exit) |code| (if (code != 0) c.print("exit {d}", .{code}) else null) else null, "Copy the command")) @import("myzig").clipboard.writeText(command);
    if (term) |tm| {
        const row = ui.div(c).row().wFull().px(12).pb(8);
        defer row.end();
        if (comp.outlineButton(c, "Show in terminal", null)) agent_terms.show(a, tm);
    }
    {
        const d = ui.div(c).column().wFull().px(12).pb(10);
        defer d.end();
        c.node(d.index).style.selectable = true;
        ui.text(c, c.print("$ {s}", .{command}), .{ .size = 12, .mono = true, .color = t.gray_900, .wrap = true, .leading = 1.45 });
    }
    const ls = results.lines(c.alloc(), x.output);
    ui.div(c).wFull().h(1).bg(t.alpha_200).end();
    if (ls.len == 0) {
        const none = ui.div(c).wFull().px(12).py(8);
        ui.text(c, if (tools.live(x)) "Running…" else "No output", .{ .size = 12, .color = t.gray_600 });
        none.end();
        return;
    }
    if (bar(c, "Output", null, "Copy the output")) @import("myzig").clipboard.writeText(std.mem.join(c.alloc(), "\n", ls) catch x.output);
    // As tall as so many lines, then it scrolls, as Claude's own log does.
    const box_out = ui.div(c).column().wFull().maxH(260).scrollY();
    defer box_out.end();
    const col = ui.div(c).column().wFull().px(12).pb(10).gap(1);
    defer col.end();
    c.node(col.index).style.selectable = true;
    // Its end tells most: the last lines, and how many came before.
    const most = 400;
    const cut = ls[ls.len -| most..];
    if (ls.len > most) ui.text(c, c.print("… {d} earlier line{s}", .{ ls.len - most, if (ls.len - most == 1) "" else "s" }), .{ .size = 12, .color = t.gray_600 });
    for (cut) |l| ui.text(c, if (l.len > 0) l else " ", .{ .size = 12, .mono = true, .color = if (tools.failed(x)) t.red_900 else t.gray_700, .wrap = true, .leading = 1.45 });
}

/// A card's bar: what the part under it is, a note in red, and a button
/// that copies it. True when pressed.
fn bar(c: *ui.Context, name: []const u8, note: ?[]const u8, copy: []const u8) bool {
    const row = ui.div(c).row().wFull().h(30).pl(12).pr(2).gap(8).itemsCenter();
    defer row.end();
    ui.text(c, name, .{ .size = 11, .weight = .medium, .color = t.gray_600 });
    ui.div(c).grow().end();
    if (note) |n| ui.text(c, n, .{ .size = 11, .mono = true, .color = t.red_900 });
    return comp.iconButton(c, "copy", 13, copy);
}

/// A subagent's log, as the panel watching it shows it.
pub fn drawLog(a: *App, c: *ui.Context, s: *Session, x: *Tool, asking: ?[]const u8) void {
    const key = nested(x);
    draw(a, c, s, key, entries(c.alloc(), s, key, x.children.items), asking);
}

/// Where a subagent's log keeps which of its steps are open: a key of its
/// own, apart from the turns' (`turns.stepOpen`).
fn nested(x: *const Tool) usize {
    return @as(usize, @as(u31, @truncate(@intFromPtr(x) >> 3))) | (1 << 31);
}

/// A subagent's log under its step: folded, how many steps it took and
/// what it does now; open, the log itself in a box.
fn agent(a: *App, c: *ui.Context, s: *Session, turn: usize, x: *Tool, at: usize, open: bool, asking: ?[]const u8) void {
    const live = tools.live(x);
    // A column as wide as the log, not a box that grows into a row: the
    // Markdown inside is measured at its width.
    const body = ui.div(c).column().wFull().pl(26).pr(6).pb(6);
    defer body.end();
    const head = ui.div(c).row().h(26).px(8).gap(8).itemsCenter().rounded(6).hover(t.alpha_100).control();
    {
        chevron(c, open, t.gray_700);
        const n = x.childCount();
        ui.text(c, c.print("{d} step{s}", .{ n, if (n == 1) "" else "s" }), .{ .size = 12, .weight = .medium, .color = t.gray_900 });
        if (!open) if (x.lastChild()) |last| {
            const words = if (asking != null and std.mem.eql(u8, asking.?, last.id)) tools.awaiting(last) else tools.step(last);
            ui.text(c, "·", .{ .size = 12, .color = t.gray_600 });
            ui.text(c, words[0], .{ .size = 12, .color = if (live) t.gray_1000 else t.gray_700 });
            const d = ui.div(c).maxW(360).clip();
            defer d.end();
            ui.text(c, tools.firstLine(tools.relative(a.cwdOf(s), words[1])), .{ .size = 12, .mono = true, .color = t.gray_700 });
        };
    }
    head.end();
    if (comp.press(head)) turns.toggleStep(a, s, turn, at);
    if (!open) return;
    const log = ui.div(c).column().wFull().px(8).py(4).rounded(8).bg(t.alpha_100.alpha(0.5)).border(t.alpha_200);
    defer log.end();
    const key = nested(x);
    draw(a, c, s, key, entries(c.alloc(), s, key, x.children.items), asking);
}

fn stepIcon(x: *const Tool) []const u8 {
    if (tools.delegated(x) != null or std.mem.eql(u8, x.name, "subagent") or std.mem.eql(u8, x.name, "subagent_session")) return "user";
    if (std.mem.eql(u8, x.name, "ask_user_question")) return "lines";
    const eq = std.mem.eql;
    if (eq(u8, x.kind, "read")) return "file";
    if (eq(u8, x.kind, "edit")) return "pencil";
    if (eq(u8, x.kind, "search")) return "search";
    if (eq(u8, x.kind, "fetch")) return "globe";
    if (eq(u8, x.kind, "delete")) return "trash";
    if (eq(u8, x.kind, "think")) return "ellipsis";
    return "terminal";
}

/// A step's icon color, by what it does: reading blue, searching purple,
/// editing amber, running green, fetching teal, deleting red, a subagent
/// pink. The words stay gray: color marks the kind, not the text.
pub fn stepColor(x: *const Tool) ui.Color {
    const eq = std.mem.eql;
    if (tools.delegated(x) != null or eq(u8, x.name, "subagent") or eq(u8, x.name, "subagent_session")) return t.pink_900;
    if (eq(u8, x.name, "ask_user_question")) return t.blue_900;
    if (eq(u8, x.kind, "read")) return t.blue_900;
    if (eq(u8, x.kind, "search")) return t.purple_900;
    if (eq(u8, x.kind, "edit") or eq(u8, x.kind, "move")) return t.amber_900;
    if (eq(u8, x.kind, "execute")) return t.green_900;
    if (eq(u8, x.kind, "fetch")) return t.teal_900;
    if (eq(u8, x.kind, "delete")) return t.red_900;
    return t.gray_700;
}

fn step(a: *App, c: *ui.Context, s: *Session, turn: usize, x: *Tool, more: usize, group: ?usize, open: bool, above: bool, below: bool, waiting: bool, summary: ?[]const u8) void {
    var words: [2][]const u8 = if (summary) |line| .{ line, "" } else if (waiting) tools.awaiting(x) else tools.step(x);
    // A task for another agent here: the agent by its name.
    if (summary == null and tools.relayed(x)) words[0] = a.agentName(words[0]);
    const bad = tools.failed(x);
    const now = tools.live(x) and !waiting;
    const tone = if (bad) t.red_900 else if (now) t.gray_900 else t.gray_700;
    const deleg = agents.isAgent(x);
    const watched = deleg and agents.watching(a, s, x);
    // Room on both sides: the pill under the pointer does not touch the
    // icon or the chevron.
    const row = ui.div(c).row().wFull().h(30).px(6).gap(10).rounded(6);
    // What opens shows it as the pointer comes on it.
    if (group != null or deleg) _ = row.control().hover(t.alpha_100);
    const hot = row.hovered();
    if (watched) _ = row.bg(t.alpha_100);
    {
        const g = gutterOpen(c, above);
        if (waiting) {
            const d = ui.div(c).w(14).h(14).center();
            defer d.end();
            comp.dot(c, t.amber_700);
        } else if (now) comp.spinner(c, 14) else comp.icon(c, stepIcon(x), .{ .size = 14, .color = if (bad) t.red_900 else if (tools.stopped(x)) t.gray_600 else stepColor(x) });
        gutterClose(c, g, below);
    }
    {
        // As tall as the row, so the words sit level with the step's mark.
        const r = ui.div(c).row().grow().w(0).hFull().gap(8).itemsCenter();
        defer r.end();
        // A subagent's name stands out from the task after it.
        ui.text(c, words[0], .{ .size = 12, .weight = if (deleg) .medium else .regular, .color = if (deleg and !bad) t.gray_1000 else tone });
        {
            const d = ui.div(c).grow().w(0).clip();
            const detail = tools.relative(a.cwdOf(s), words[1]);
            ui.text(c, tools.firstLine(detail), .{ .size = 12, .mono = true, .color = if (now) t.gray_900 else t.gray_600 });
            d.end();
            // Cut off here: all of it under the pointer.
            if (group == null or deleg) if (fullDetail(c, detail)) |full| tip(c, d.interaction(), full);
        }
        if (std.mem.eql(u8, x.kind, "edit") and !bad) if (tools.editStat(c.alloc(), x)) |st| comp.stat(c, st[0], st[1]);
        if (more == 0 and summary == null and !deleg) stepStat(c, x);
        // Allowed by the app, not by a click: a shield says so.
        if (more == 0 and s.allowed_ahead.contains(x.id)) comp.icon(c, "shield", .{ .size = 12, .color = t.gray_600 });
        if (more > 0 and summary == null) ui.text(c, c.print("+{d} more", .{more}), .{ .size = 12, .color = t.gray_700 });
        // Whatever opens says so with its chevron, folded until clicked.
        if (group != null) chevron(c, open, if (hot) t.gray_1000 else t.gray_700);
        if (deleg and (hot or watched)) {
            comp.icon(c, "panel-right", .{ .size = 13, .color = if (watched) t.pink_900 else t.gray_700 });
            ui.text(c, if (watched) "Watching" else "Watch", .{ .size = 12, .color = if (watched) t.pink_900 else t.gray_700 });
        }
    }
    row.end();
    if (hot and (group != null or deleg)) c.cursor = .hand;
    if (deleg) {
        if (comp.press(row)) agents.open(a, s, x);
    } else if (group) |at| if (comp.press(row)) turns.toggleStep(a, s, turn, at);
}

/// "3 files changed", their lines, and Review, which opens the changes panel.
pub fn filesCard(a: *App, c: *ui.Context, files: []const git.Change) void {
    var added: usize = 0;
    var removed: usize = 0;
    for (files) |f| {
        added += f.added;
        removed += f.removed;
    }
    const card = ui.div(c).column().wFull().rounded(12).border(t.alpha_400).clip();
    defer card.end();
    {
        const head = ui.div(c).row().wFull().h(40).px(14).gap(8).itemsCenter().bg(t.gray_100);
        defer head.end();
        ui.text(c, c.print("{d} file{s} changed", .{ files.len, if (files.len == 1) "" else "s" }), .{ .size = 13, .weight = .medium });
        comp.stat(c, added, removed);
        ui.spacer(c);
        const r = ui.div(c).row().gap(8).itemsCenter().control();
        const hot = r.hovered();
        ui.text(c, "Review", .{ .size = 13, .color = if (hot) t.gray_1000 else t.gray_900 });
        comp.icon(c, "chevron-right", .{ .size = 12, .color = t.gray_900 });
        r.end();
        if (comp.press(r) and a.changes == null) @import("changes.zig").toggle(a);
    }
    for (files, 0..) |f, i| {
        c.keyed(i);
        const row = ui.div(c).column().wFull();
        defer row.end();
        comp.hairline(c);
        const r = ui.div(c).row().wFull().h(36).px(14).gap(10).itemsCenter();
        defer r.end();
        {
            const p = ui.div(c).grow().w(0).clip();
            defer p.end();
            ui.text(c, f.path, .{ .size = 12, .mono = true });
        }
        comp.stat(c, f.added, f.removed);
    }
}

const testing = std.testing;

test "like calls fold, failures stand alone, and all of it opens on a click" {
    var th = transcript.Thread.init(testing.allocator);
    defer th.deinit();
    _ = th.begin("go", 0);
    th.apply(.{ .text = "first" }, 0);
    inline for (.{ "a", "b", "c" }) |id| th.apply(.{ .tool_call = .{ .id = id, .kind = "read", .status = "completed" } }, 0);
    th.apply(.{ .tool_call = .{ .id = "d", .kind = "execute", .status = "failed", .output = "a\n\nb\n" } }, 0);
    th.apply(.{ .tool_call = .{ .id = "e", .kind = "execute", .status = "completed" } }, 0);
    const s = state.Session.create(testing.allocator, 1, "x");
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = entries(arena.allocator(), s, 0, th.turns.items[0].items.items);
    // Folded, nothing shows under a step but a failure's first line: the
    // rest of its output a click away.
    try testing.expectEqual(@as(usize, 5), list.len);
    try testing.expectEqual(@as(usize, 2), list[1].step.more);
    try testing.expect(list[2].step.group != null and !list[2].step.open);
    try testing.expectEqualStrings("a", list[3].err);
    // Opened, a sentence heads the run and each call stands under it,
    // each opening on its own.
    try s.open_steps.put(testing.allocator, 1 | group_bit, {});
    const opened = entries(arena.allocator(), s, 0, th.turns.items[0].items.items);
    try testing.expectEqual(@as(usize, 8), opened.len);
    try testing.expect(opened[1].step.open);
    try testing.expectEqual(@as(?usize, null), opened[2].step.group);
    // A done command opens on a card: all of it, what it printed.
    try s.open_steps.put(testing.allocator, 5, {});
    const ran = entries(arena.allocator(), s, 0, th.turns.items[0].items.items);
    try testing.expect(ran[ran.len - 1] == .run);
}

test "a running command shows its last lines, plain" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    try testing.expectEqualStrings("c\nd", lastLines(ar, "a\n\nb\nc\n\x1b[32md\x1b[0m\n", 2).?);
    try testing.expectEqualStrings("a.txt", lastLines(ar, "```console\na.txt\n```", 6).?);
    try testing.expectEqualStrings("title", plain(ar, "\x1b]0;x\x07title"));
    try testing.expect(lastLines(ar, "\n \n", 3) == null);
}

test "a search and an edit stay folded, and open on what they did" {
    var th = transcript.Thread.init(testing.allocator);
    defer th.deinit();
    _ = th.begin("go", 0);
    th.apply(.{ .tool_call = .{ .id = "g", .name = "Grep", .kind = "search", .status = "completed", .output = "Found 2 files\na.zig\nb.zig" } }, 0);
    th.apply(.{ .text = "then" }, 0);
    th.apply(.{ .tool_call = .{ .id = "e", .kind = "edit", .status = "completed", .diff = .{ .path = "a.zig", .old = "const a = 1;\n", .new = "const a = 2;\n" } } }, 0);
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..30) |i| try big.print(testing.allocator, "line {d}\n", .{i});
    th.apply(.{ .tool_call = .{ .id = "w", .kind = "edit", .status = "completed", .diff = .{ .path = "b.zig", .old = null, .new = big.items } } }, 0);
    const s = state.Session.create(testing.allocator, 1, "x");
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = entries(arena.allocator(), s, 0, th.turns.items[0].items.items);
    // search; words; edit; the big edit: each folded, each opening.
    try testing.expectEqual(@as(usize, 4), list.len);
    for ([_]usize{ 0, 2, 3 }) |n| try testing.expect(list[n].step.group != null and !list[n].step.open);
    try s.open_steps.put(testing.allocator, 2, {});
    try s.open_steps.put(testing.allocator, 3, {});
    const opened = entries(arena.allocator(), s, 0, th.turns.items[0].items.items);
    try testing.expectEqual(@as(usize, 2), git.counts(opened[3].diff.lines)[0] + git.counts(opened[3].diff.lines)[1]);
    try testing.expectEqual(@as(usize, 30), git.counts(opened[5].diff.lines)[0]);
}
