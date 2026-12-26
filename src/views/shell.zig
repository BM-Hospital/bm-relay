//! The sidebar, the tab bar shown while it is closed, the header above a
//! session, and the menus they open.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app_mod = @import("../app/app.zig");
const state = @import("../app/state.zig");
const sessions = @import("../app/sessions.zig");
const format = @import("../app/format.zig");
const t = @import("../design/tokens.zig");
const fx = @import("../design/fx.zig");
const k = @import("../design/components.zig");
const palette = @import("palette.zig");
const changes = @import("changes.zig");
const settings = @import("settings/settings.zig");
const branches = @import("branches.zig");

const App = app_mod.App;
const Session = state.Session;
const Workspace = state.Workspace;

/// How many sessions a folder lists before "Show more".
const recent = 5;

// ---------------------------------------------------------------------------
// Pieces shared with Home.

/// A session's state as a mark: amber waiting, a spinner running, red
/// stopped; false (nothing drawn) when idle.
pub fn statusMark(c: *ui.Context, st: state.Status) bool {
    switch (st) {
        .waiting => k.dot(c, t.amber_700),
        .running => k.spinner(c, 12),
        .stopped => k.dot(c, t.red_700),
        .idle => return false,
    }
    return true;
}

/// A session's status, counting an error it shows as stopped and an agent
/// starting as running.
pub fn statusOf(s: *const Session) state.Status {
    const st = s.status();
    if (st == .idle and s.err != null) return .stopped;
    if (st == .idle and s.opening) return .running;
    return st;
}

/// One line of text that takes the room left in its row and is cut off
/// where it runs out.
pub fn clipped(c: *ui.Context, text: []const u8, style: ui.TextStyle) void {
    k.fitted(c, text, style, .end);
}

/// The first letter of the user's name, in a circle.
pub fn avatar(a: *App, c: *ui.Context) void {
    const b = ui.div(c).w(24).h(24).rounded(12).bg(t.gray_300).center();
    defer b.end();
    const name = userName(a);
    const letter: u8 = if (name.len > 0) std.ascii.toUpper(name[0]) else 'U';
    ui.text(c, c.print("{c}", .{letter}), .{ .size = 11, .weight = .semibold });
}

pub fn userName(a: *App) []const u8 {
    return a.env.get("USERNAME") orelse a.env.get("USER") orelse "You";
}

fn toggleSidebar(a: *App, c: *ui.Context) void {
    if (k.iconButton(c, "panel-left", 16, if (a.sidebar_open) "Hide the sidebar" else "Show the sidebar"))
        a.sidebar_open = !a.sidebar_open;
}

// ---------------------------------------------------------------------------
// The sidebar.

pub fn sidebar(a: *App, c: *ui.Context) void {
    const outer = ui.div(c).column().wFull().hFull();
    defer outer.end();
    {
        // As tall as the panel's top margin and its header: the lines under
        // both run on as one, across the window.
        const top = ui.div(c).row().wFull().h(8 + header_h).pl(16).pr(14).gap(6).itemsCenter();
        defer top.end();
        k.logo(c, 20);
        ui.text(c, "BM Relay", .{ .size = 14, .weight = .semibold });
        ui.spacer(c);
        sideTabs(a, c);
        toggleSidebar(a, c);
    }
    // The line under the header only once the list is scrolled under it,
    // as Claude's sidebar: at the top, nothing to set apart.
    const under = sidebarScrolled(a, c);
    ui.div(c).wFull().h(1).bg(if (under) t.line else t.line.alpha(0)).end();
    const col = ui.div(c).column().wFull().grow().h(0).px(8).pb(8);
    defer col.end();
    {
        // The actions and the folders scroll as one.
        const list = ui.div(c).column().wFull().grow().h(0).pr(6).pt(4).scrollY();
        defer list.end();
        a.side_list = c.node(list.index).id;
        nav(a, c);
        for (a.workspaces.items, 0..) |w, wi| group(a, c, w, wi);
        if (a.workspaces.items.len == 0) noWorkspaces(c) else addFolderRow(a, c);
    }
    // The account apart from the list: a card of its own.
    ui.div(c).wFull().h(8).end();
    accountRow(a, c);
}

fn navRow(c: *ui.Context, name: []const u8, label: []const u8, keys: []const u8, on: bool, tint: ui.Color) bool {
    const r = ui.div(c).row().wFull().h(30).px(8).gap(10).itemsCenter().rounded(7).control();
    if (on) _ = r.bg(t.alpha_200);
    _ = r.hover(t.alpha_100);
    // One quiet colour for all three: a rainbow of icons reads as noise.
    _ = tint;
    k.icon(c, name, .{ .size = 16, .color = if (on) t.gray_1000 else t.gray_900 });
    clipped(c, label, .{ .size = 13 });
    if (keys.len > 0) ui.text(c, keys, .{ .size = 12, .color = t.gray_700 });
    r.end();
    return k.press(r);
}

/// Chat, as it always was, and Super Agent: lead sessions handing tasks to
/// the other agents, and the agents and bots themselves. Two icons in the
/// header, as Claude's chat and code, each named by its tooltip.
/// The sidebar's list is scrolled under its header: the header's line shows.
pub fn sidebarScrolled(a: *const App, c: *ui.Context) bool {
    return (c.scroll.get(a.side_list) orelse 0) > 0.5;
}

fn sideTabs(a: *App, c: *ui.Context) void {
    const bar = ui.div(c).row().h(28).p(2).gap(2).rounded(7).bg(t.alpha_100).border(t.line);
    defer bar.end();
    inline for (.{ .{ state.Side.chat, "Chat", "message" }, .{ state.Side.super, "Super Agent", "users" } }) |x| {
        const on = a.side == x[0];
        const seg = ui.div(c).w(28).hFull().center().rounded(5).control();
        if (on) _ = seg.bg(t.background_100).border(t.alpha_300) else _ = seg.hover(t.alpha_200);
        k.icon(c, x[2], .{ .size = 14, .color = if (on) (if (x[0] == .super) t.pink_900 else t.gray_1000) else t.gray_700 });
        seg.end();
        const it = seg.interaction();
        c.describe(it.id, .{ .role = .tab, .label = x[1], .selected = on });
        ui.tooltip(c, it, x[1]);
        if (seg.hovered()) c.cursor = .hand;
        if (k.press(seg)) sessions.switchSide(a, x[0]);
    }
}

fn nav(a: *App, c: *ui.Context) void {
    const col = ui.div(c).column().wFull().gap(1).pt(6);
    defer col.end();
    const home = a.page == .session and a.workspace() != null and (if (a.active) |s| s.isEmpty() else true);
    if (a.side == .super) {
        if (navRow(c, "compose", "New lead session", "", home, t.pink_900)) sessions.newLead(a);
        if (navRow(c, "search", "Search", ui.keys.label("⌘K"), a.palette.open, t.blue_900)) palette.toggle(a);
        if (navRow(c, "bot", "Agents & bots", "", a.page == .agents, t.pink_900)) @import("bots.zig").open(a);
        return;
    }
    if (navRow(c, "compose", "New session", ui.keys.label("⌘N"), home, t.green_900)) sessions.newSession(a);
    if (navRow(c, "search", "Search", ui.keys.label("⌘K"), a.palette.open, t.blue_900)) palette.toggle(a);
    if (navRow(c, "folder", "Open folder", ui.keys.label("⌘O"), false, t.amber_900)) sessions.openFolder(a);
}

fn noWorkspaces(c: *ui.Context) void {
    const col = ui.div(c).column().wFull().pt(20).px(8).gap(2);
    defer col.end();
    ui.text(c, "No folders yet", .{ .size = 12, .weight = .medium, .color = t.gray_900 });
    ui.text(c, "Sessions show up here once you add a folder.", .{ .size = 12, .color = t.gray_700, .wrap = true });
}

fn addFolderRow(a: *App, c: *ui.Context) void {
    const pad = ui.div(c).column().wFull().pt(16);
    defer pad.end();
    const r = ui.div(c).row().wFull().h(30).px(8).gap(8).itemsCenter().rounded(6).control();
    const hot = r.hovered();
    _ = r.hover(t.alpha_200);
    clipped(c, "Add folder", .{ .size = 13, .color = if (hot) t.gray_1000 else t.gray_700 });
    ui.text(c, ui.keys.label("⌘O"), .{ .size = 12, .color = t.gray_700 });
    r.end();
    if (k.press(r)) sessions.openFolder(a);
}

/// Whether the sidebar lists `s`: sent something, and of the tab shown.
fn listed(a: *const App, s: *const Session) bool {
    return !s.isEmpty() and s.side() == a.side;
}

/// Within the last hour: its time shows in green, its folder a dot.
pub const recent_ms = 3600 * 1000;

/// When a listed session of `w` was updated last; 0 with none.
fn latest(a: *const App, w: *const Workspace) i64 {
    var t_max: i64 = 0;
    for (w.sessions.items) |s| if (listed(a, s)) {
        t_max = @max(t_max, s.updated);
    };
    return t_max;
}

/// The sessions of the open folder as its group lists them (those that
/// wait on you first), at most `buf.len`: what Ctrl+1–9 and Ctrl+Shift+[
/// and ] step through.
pub fn order(a: *const App, buf: []*Session) []*Session {
    const w = a.workspace() orelse return buf[0..0];
    var n: usize = 0;
    for ([_]bool{ true, false }) |first| {
        for (w.sessions.items) |s| {
            if (!listed(a, s) or urgent(s) != first) continue;
            if (n == buf.len) return buf;
            buf[n] = s;
            n += 1;
        }
    }
    return buf[0..n];
}

/// Opens the `i`th session of the open folder's list.
pub fn openNth(a: *App, i: usize) void {
    var buf: [64]*Session = undefined;
    const list = order(a, &buf);
    if (i < list.len) sessions.select(a, list[i]);
}

/// Opens the session before (`step` -1) or after (1) the one open, in its
/// folder's list; round from the end to the start.
pub fn step(a: *App, by: isize) void {
    var buf: [64]*Session = undefined;
    const list = order(a, &buf);
    if (list.len == 0) return;
    var at: ?usize = null;
    for (list, 0..) |s, i| {
        if (a.active == s) at = i;
    }
    const n: isize = @intCast(list.len);
    const from: isize = if (at) |i| @intCast(i) else if (by > 0) -1 else n;
    const next: usize = @intCast(@mod(from + by, n));
    sessions.select(a, list[next]);
}

/// How soon a session wants the user: it waits on an answer, it failed, it
/// finished unseen. Null when it does not.
fn wants(s: *const Session) ?u8 {
    if (statusOf(s) == .waiting) return 0;
    if (!s.unseen) return null;
    return if (statusOf(s) == .stopped) 1 else 2;
}

/// Ctrl+J: opens the next session of any folder that wants the user, those
/// that wait on an answer first, then the failed, then the done; of each
/// the one that has waited longest. From one of them, the one after it.
pub fn nextUp(a: *App) void {
    const open = if (a.page == .session) a.active else null;
    var first: ?*Session = null;
    var after: ?*Session = null;
    for (a.workspaces.items) |w| for (w.sessions.items) |s| {
        if (s == open or wants(s) == null) continue;
        if (first == null or sooner(s, first.?)) first = s;
        const from = open orelse continue;
        if (wants(from) == null or sooner(s, from)) continue;
        if (after == null or sooner(s, after.?)) after = s;
    };
    const s = after orelse first orelse return a.toast("Nothing needs you");
    sessions.select(a, s);
}

fn sooner(x: *const Session, y: *const Session) bool {
    const wx = wants(x).?;
    const wy = wants(y).?;
    if (wx != wy) return wx < wy;
    return if (x.updated != y.updated) x.updated < y.updated else x.key < y.key;
}

fn listedCount(a: *const App, w: *const Workspace) usize {
    var n: usize = 0;
    for (w.sessions.items) |s| {
        if (listed(a, s)) n += 1;
    }
    return n;
}

/// A folder: its heading (folded or not, with how many sessions it has),
/// then its sessions, indented along a guide line.
fn group(a: *App, c: *ui.Context, w: *Workspace, wi: usize) void {
    c.keyed(w);
    // Folders close together: a folded one is its row and a line.
    const col = ui.div(c).column().wFull().gap(2).pt(if (wi == 0) 10 else 4);
    defer col.end();
    if (wi > 0) {
        const line = ui.div(c).wFull().px(8).pb(4);
        defer line.end();
        k.hairline(c);
    }
    const total = listedCount(a, w);
    const current = a.folder == wi;
    {
        const head = ui.div(c).row().wFull().h(30).pl(6).pr(4).gap(8).itemsCenter().rounded(7).control();
        const hi = head.interaction();
        _ = head.hover(t.alpha_100);
        if (hi.hovered) c.cursor = .hand;
        folderMark(c, w.name, current, a.store.data.motion and working(w));
        clipped(c, w.name, .{ .size = 13, .weight = .semibold, .color = if (current) t.gray_1000 else t.gray_900 });
        // A session of it updated within the hour: a green dot, found
        // without opening it or scrolling through its sessions.
        const last = latest(a, w);
        if (last > 0 and a.now() - last < recent_ms) {
            const dot = ui.div(c).w(7).h(7).rounded(4).bg(t.green_900);
            dot.end();
            var buf: [32]u8 = undefined;
            ui.tooltip(c, dot.interaction(), c.print("Updated {s}", .{format.ago(&buf, a.now(), last)}));
        }
        // Its count, or on hover a new session in it and the fold: the
        // plus is always built, a box that came and went would move the ids
        // after it.
        if (!hi.hovered and total > 0) ui.text(c, c.print("{d}", .{total}), .{ .size = 12, .weight = .medium, .color = t.gray_700 });
        {
            const plus = ui.div(c).w(if (hi.hovered) 22 else 0).h(22).center().rounded(5).control();
            if (hi.hovered) {
                _ = plus.hover(t.alpha_300);
                k.icon(c, "plus", .{ .size = 14, .color = t.gray_900 });
            }
            plus.end();
            if (hi.hovered) ui.tooltip(c, plus.interaction(), if (a.side == .super) "New lead session in this folder" else "New session in this folder");
            if (hi.hovered and k.press(plus)) newIn(a, w) else if (hi.clicked) w.collapsed = !w.collapsed;
        }
        k.icon(c, if (w.collapsed) "chevron-right" else "chevron-down", .{ .size = 12, .color = if (hi.hovered or w.collapsed) t.gray_700 else t.gray_700.alpha(0) });
        head.end();
        folderMenu(a, c, w, wi, hi);
    }
    if (w.collapsed) return;
    if (total == 0) {
        const none = ui.div(c).wFull().pl(38).py(4);
        defer none.end();
        ui.text(c, if (a.side == .super) "No lead sessions yet" else "No sessions yet", .{ .size = 12, .color = t.gray_700 });
        return;
    }
    const shown = if (w.show_all) total else @min(total, recent);
    // The sessions hang from the folder along a guide line.
    const body = ui.div(c).row().wFull().pl(15).pb(2).itemsStretch();
    defer body.end();
    ui.div(c).w(1).bg(t.alpha_300).end();
    const list = ui.div(c).column().grow().w(0).pl(4).gap(1);
    defer list.end();
    // Those that need the user, or finished unseen, first: found without
    // scrolling; the rest by when they were last updated.
    var n: usize = 0;
    for ([_]bool{ true, false }) |first| {
        for (w.sessions.items) |s| {
            if (!listed(a, s) or urgent(s) != first) continue;
            if (n == shown) break;
            n += 1;
            sessionRow(a, c, s);
        }
    }
    if (total > recent) {
        const r = ui.div(c).row().wFull().h(28).px(8).itemsCenter().rounded(6).control();
        const hot = r.hovered();
        ui.text(c, if (w.show_all) "Show fewer" else c.print("Show {d} more", .{total - recent}), .{ .size = 12, .weight = .medium, .color = if (hot) t.gray_1000 else t.gray_700 });
        r.end();
        if (k.press(r)) w.show_all = !w.show_all;
    }
}

/// It waits on the user, or finished while another session showed.
fn urgent(s: *const Session) bool {
    return s.unseen or statusOf(s) == .waiting;
}

/// A session row's mark, as Herdr's: "Needs you" while it waits on the
/// user, a spinner while it works, a blue dot once it finished unseen, a
/// red one when it stopped. False (nothing drawn) when idle.
fn rowMark(c: *ui.Context, s: *const Session) bool {
    const st = statusOf(s);
    switch (st) {
        .waiting => k.needsYou(c),
        .running => k.spinner(c, 12),
        .stopped => k.dot(c, t.red_700),
        .idle => if (s.unseen) {
            const d = ui.div(c).w(7).h(7).rounded(4).bg(t.blue_900);
            d.end();
            ui.tooltip(c, d.interaction(), "Done");
        } else return false,
    }
    return true;
}

/// A new session in `w`, of the tab shown.
fn newIn(a: *App, w: *Workspace) void {
    if (a.side == .super) sessions.newLeadIn(a, w) else sessions.newSessionIn(a, w);
}

/// Colours a folder's mark can take, one picked by its name: folders side
/// by side tell apart at a glance, and a folder keeps its colour.
fn markColor(name: []const u8) ui.Color {
    return switch (std.hash.Wyhash.hash(0, name) % 7) {
        0 => t.blue_900,
        1 => t.green_900,
        2 => t.amber_900,
        3 => t.purple_900,
        4 => t.pink_900,
        5 => t.teal_900,
        else => t.red_900,
    };
}

/// A folder's mark: the first letter of its name on its colour, brighter
/// for the folder the open session is in.
/// A ring turns round it while one of the folder's sessions works.
fn folderMark(c: *ui.Context, name: []const u8, current: bool, on: bool) void {
    const hue = markColor(name);
    const r = fx.ring(c, 20, 5, on);
    defer r.end();
    // Solid under its colour: the ring shows round it, not through it.
    const base = fx.ringBase(c, 20, 5);
    defer base.end();
    const b = ui.div(c).w(20).h(20).center().rounded(5).bg(hue.alpha(if (current) 0.26 else 0.16));
    defer b.end();
    const letter: u8 = if (name.len > 0) std.ascii.toUpper(name[0]) else '?';
    ui.text(c, c.print("{c}", .{letter}), .{ .size = 11, .weight = .bold, .color = hue });
}

/// Whether any of the folder's sessions works.
fn working(w: *const Workspace) bool {
    for (w.sessions.items) |s| if (statusOf(s) == .running) return true;
    return false;
}

/// Opens a folder where the system shows files.
const reveal_label = switch (@import("builtin").os.tag) {
    .windows => "Reveal in File Explorer",
    .macos => "Reveal in Finder",
    else => "Open in file manager",
};

/// The folder heading's menu: a right click on it.
fn folderMenu(a: *App, c: *ui.Context, w: *Workspace, wi: usize, target: ui.Interaction) void {
    const m = ui.contextMenu(c, &a.menus.folders, target) orelse return;
    defer m.end();
    if (m.item(if (a.side == .super) "New lead session" else "New session", .{ .icon = "plus" })) newIn(a, w);
    if (m.item(reveal_label, .{ .icon = "folder" })) _ = myzig.shell.openPath(w.path);
    if (m.item("Copy path", .{ .icon = "doc.on.doc" })) myzig.clipboard.writeText(w.path);
    if (m.item("Open in terminal", .{ .icon = "terminal" })) @import("../app/terms.zig").newIn(a, w.path, w.name);
    m.separator();
    if (m.item("Remove folder", .{ .icon = "trash" })) {
        a.dialog = .{ .remove_folder = wi };
        a.dialog_state.show();
    }
}

fn sessionRow(a: *App, c: *ui.Context, s: *Session) void {
    c.keyed(s);
    const selected = a.page == .session and a.active == s;
    const r = ui.div(c).row().wFull().h(30).pl(8).pr(8).gap(6).itemsCenter().rounded(7).control();
    const it = r.interaction();
    const menu_open = a.menus.row.isOpen() and a.menus.row.owner == it.id;
    if (selected or menu_open) _ = r.bg(t.alpha_200);
    _ = r.hover(t.alpha_100);
    if (it.hovered) c.cursor = .hand;
    // A task another agent handed out, under its lead; a lead, marked.
    if (s.parent_id != null or s.task != null) {
        _ = r.pl(16);
        k.icon(c, "corner-down-right", .{ .size = 12, .color = t.gray_600 });
    } else if (s.lead) k.icon(c, "users", .{ .size = 12, .color = t.pink_900 });
    // The open session: its row filled, its name brighter and bolder.
    clipped(c, a.label(s), .{ .size = 13, .weight = if (selected) .medium else .regular, .color = if (selected) t.gray_1000 else t.gray_900 });
    {
        const tail = ui.div(c).row().h(20).gap(6).itemsCenter().justifyEnd();
        defer tail.end();
        // The "…" is always built, and shows on hover: a box that came and
        // went would move the ids after it.
        const show_more = it.hovered or menu_open;
        const b = ui.div(c).w(if (show_more) 20 else 0).h(20).center().rounded(5).control();
        if (menu_open) _ = b.bg(t.alpha_300) else if (show_more) _ = b.hover(t.alpha_300);
        if (show_more) k.icon(c, "ellipsis", .{ .size = 14, .color = t.gray_1000 });
        b.end();
        if (show_more) {
            if (k.press(b) and !menu_open) {
                a.menus.row.openBelow(b.interaction().rect orelse .{});
                a.menus.row.owner = it.id;
                // Owned as of now, or contextMenu takes it for a row gone and closes it.
                a.menus.row.owner_frame = c.frame;
            }
        } else if (!rowMark(c, s)) {
            var buf: [32]u8 = undefined;
            const fresh = s.updated > 0 and a.now() - s.updated < recent_ms;
            ui.text(c, format.ago(&buf, a.now(), s.updated), .{ .size = 12, .weight = if (fresh) .medium else .regular, .color = if (fresh) t.green_900 else t.gray_700 });
        }
    }
    r.end();
    if (it.clicked) sessions.select(a, s);
    sessionMenu(a, c, s, &a.menus.row, it);
}

/// A session's menu, from its row (right click or its "…") or its tab.
/// The whole conversation on the clipboard, as Markdown.
pub fn copyMarkdown(a: *App, s: *Session) void {
    const md = @import("../app/handoff.zig").markdown(a.gpa, a.label(s), &s.thread) catch return;
    defer a.gpa.free(md);
    myzig.clipboard.writeText(md);
    a.copiedToast("Copied the conversation as Markdown");
}

fn sessionMenu(a: *App, c: *ui.Context, s: *Session, menu: *ui.Menu, target: ui.Interaction) void {
    const m = ui.contextMenu(c, menu, target) orelse return;
    defer m.end();
    sessionItems(a, s, m);
}

fn sessionItems(a: *App, s: *Session, m: *ui.MenuPanel) void {
    if (m.item("Rename", .{ .icon = "pencil" })) startRename(a, s);
    if (m.item("Show changes", .{ .icon = "doc.text", .shortcut = ui.keys.label("⌘\\") })) {
        if (a.active != s) sessions.select(a, s);
        if (a.changes == null) changes.toggle(a);
    }
    if (a.active != s and s.id != null) {
        if (m.item("Open beside", .{ .icon = "rectangle.on.rectangle" })) sessions.openBeside(a, s);
    }
    if (s.thread.turns.items.len > 0) {
        if (m.item("Copy as Markdown", .{ .icon = "doc.on.doc" })) copyMarkdown(a, s);
    }
    if (s.id) |id| {
        if (m.item("Copy session id", .{ .icon = "doc.on.doc" })) myzig.clipboard.writeText(id);
    }
    m.separator();
    if (a.workspaceOf(s)) |w| {
        if (m.item("Open project folder", .{ .icon = "folder" })) _ = myzig.shell.openPath(w.path);
    }
    // Claude Code and Codex keep each session in a file of its own.
    if (s.id) |id| if (@import("../app/storage.zig").kindOf(a, s.agent)) |store| if (store != .opencode) {
        if (m.item("Reveal history file", .{ .icon = "doc.text" })) revealHistory(a, s.agent, id);
    };
    m.separator();
    if (m.item("Archive", .{ .icon = "archive" })) {
        a.dialog = .{ .remove = s };
        a.dialog_state.show();
    }
    if (m.item("Delete", .{ .icon = "trash" })) {
        a.dialog = .{ .delete = s };
        a.dialog_state.show();
    }
}

/// File Explorer, the session's history file selected in its folder.
fn revealHistory(a: *App, agent_id: []const u8, id: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const file = @import("../app/storage.zig").historyFile(a, arena.allocator(), agent_id, id) orelse
        return a.failToast("Its history file is not there: the agent may keep it elsewhere, or it was deleted.");
    myzig.shell.showInFolder(file);
}

fn startRename(a: *App, s: *Session) void {
    a.rename.set(a.label(s));
    a.rename.select(0, a.rename.text().len);
    a.dialog = .{ .rename = s };
    a.dialog_state.show();
}

/// Who is using the app, and what the session runs on: opens Settings.
fn accountRow(a: *App, c: *ui.Context) void {
    const r = ui.div(c).row().wFull().h(48).px(8).gap(10).itemsCenter().rounded(10).bg(t.alpha_100).border(t.line).control();
    if (a.page == .settings) _ = r.bg(t.alpha_200) else _ = r.hover(t.alpha_200);
    avatar(a, c);
    {
        const col = ui.div(c).column().grow().w(0).clip();
        defer col.end();
        ui.text(c, userName(a), .{ .size = 13 });
        const agent_id = if (a.active) |s| s.agent else a.defaultAgent();
        ui.text(c, a.agentName(agent_id), .{ .size = 12, .color = t.gray_700 });
    }
    k.icon(c, "settings", .{ .size = 16, .color = t.gray_900 });
    r.end();
    if (k.press(r)) settings.open(a);
}

// ---------------------------------------------------------------------------
// The tab bar, in place of the sidebar.

pub fn tabs(a: *App, c: *ui.Context) void {
    const bar = ui.div(c).row().wFull().h(48).pl(12).pr(12).gap(8).itemsCenter();
    defer bar.end();
    toggleSidebar(a, c);
    foldersButton(a, c);
    ui.div(c).w(1).h(16).bg(t.alpha_300).end();
    {
        const strip = ui.div(c).row().grow().w(0).gap(2).itemsCenter().clip();
        defer strip.end();
        const room = c.size.w - 420;
        const fit: usize = @intFromFloat(std.math.clamp(room / 150, 2, 8));
        const open: ?*Session = if (a.page == .session) a.active else null;
        if (a.workspace()) |w| {
            var shown: [8]*Session = undefined;
            var n: usize = 0;
            var kept: ?*Session = null;
            for (w.sessions.items) |s| {
                if (s.isEmpty()) continue;
                if (n < fit) {
                    shown[n] = s;
                    n += 1;
                } else if (open == s) kept = s;
            }
            // The open session keeps a tab, in the last place.
            if (kept) |s| shown[n - 1] = s;
            for (shown[0..n]) |s| tab(a, c, s, open == s);
        }
        const home = if (a.active) |s| s.isEmpty() else true;
        const nb = ui.div(c).w(28).h(28).center().rounded(8).control();
        if (home and a.page == .session) _ = nb.bg(t.alpha_200) else _ = nb.hover(t.alpha_200);
        k.icon(c, "plus", .{ .size = 14, .color = t.gray_900 });
        nb.end();
        ui.tooltip(c, nb.interaction(), "New session");
        if (k.press(nb)) sessions.newSession(a);
    }
    if (k.iconButton(c, "search", 16, "Search")) palette.toggle(a);
    if (k.iconButton(c, "settings", 16, "Settings")) settings.open(a);
    {
        const av = ui.div(c).control();
        avatar(a, c);
        av.end();
        if (k.press(av)) settings.open(a);
    }
}

fn tab(a: *App, c: *ui.Context, s: *Session, on: bool) void {
    c.keyed(s);
    const b = ui.div(c).row().h(32).px(12).gap(8).itemsCenter().rounded(8).maxW(220).minW(64).clip().control();
    if (on) _ = b.bg(t.gray_100).border(t.alpha_300) else _ = b.hover(t.alpha_100);
    _ = statusMark(c, statusOf(s));
    ui.text(c, a.label(s), .{ .size = 13, .color = if (on) t.gray_1000 else t.gray_900, .weight = if (on) .medium else .regular });
    b.end();
    const it = b.interaction();
    if (k.press(b)) sessions.select(a, s);
    sessionMenu(a, c, s, &a.menus.row, it);
}

fn foldersButton(a: *App, c: *ui.Context) void {
    const wi = a.folder orelse 0;
    var elsewhere = false;
    for (a.workspaces.items, 0..) |w, i| {
        if (i != wi and w.sessionStatus() == .waiting) elsewhere = true;
    }
    const b = ui.div(c).row().h(28).px(8).gap(6).itemsCenter().rounded(8).control();
    if (a.menus.folders.isOpen()) _ = b.bg(t.alpha_200);
    _ = b.hover(t.alpha_200);
    {
        const name = ui.div(c).maxW(160).clip();
        ui.text(c, if (a.workspace()) |w| w.name else "No folder", .{ .size = 13, .color = t.gray_900 });
        name.end();
    }
    if (elsewhere) _ = statusMark(c, .waiting);
    k.icon(c, "chevron-down", .{ .size = 12, .color = t.gray_700 });
    b.end();
    const it = b.interaction();
    if (it.hovered) c.cursor = .hand;
    const m = ui.buttonMenu(c, &a.menus.folders, it) orelse return;
    defer m.end();
    for (a.workspaces.items, 0..) |w, i| {
        const st = w.sessionStatus();
        const mark = if (st == .waiting) "  · waiting" else if (st == .running) "  · running" else "";
        if (m.item(c.print("{s}{s}", .{ w.name, mark }), .{ .icon = "folder", .checked = a.folder == i })) sessions.newSessionIn(a, w);
    }
    m.separator();
    if (m.item("Add folder", .{ .icon = "plus", .shortcut = ui.keys.label("⌘O") })) sessions.openFolder(a);
}

// ---------------------------------------------------------------------------
// The header.

/// The header's height, in the panel; the sidebar's top matches it.
pub const header_h = 44;

/// The line under the header, setting it apart from what is below.
fn rule(c: *ui.Context) void {
    ui.div(c).wFull().h(1).bg(t.line).end();
}

fn plainHeader(c: *ui.Context, label: []const u8) void {
    defer rule(c);
    const bar = ui.div(c).row().wFull().h(header_h).pl(20).pr(10).gap(8).itemsCenter();
    defer bar.end();
    clipped(c, label, .{ .size = 13, .color = t.gray_900 });
}

/// A new session's header: where it starts, and the branch to switch.
fn newHeader(a: *App, c: *ui.Context, w: *Workspace, label: []const u8) void {
    defer rule(c);
    const bar = ui.div(c).row().wFull().h(header_h).pl(20).pr(10).gap(8).itemsCenter();
    defer bar.end();
    clipped(c, label, .{ .size = 13, .color = t.gray_900 });
    branches.button(a, c, w, .{ .menu = &a.menus.branch, .chars = 32, .height = 28 });
}

pub fn header(a: *App, c: *ui.Context) void {
    if (a.page == .settings) return plainHeader(c, "Settings");
    if (a.page == .agents) return plainHeader(c, "Agents");
    const w = a.workspace() orelse return plainHeader(c, "Welcome");
    const s = a.active orelse return plainHeader(c, w.name);
    if (s.isEmpty()) return newHeader(a, c, w, c.print("{s} · New session on {s}", .{ w.name, a.agentName(s.agent) }));

    defer rule(c);
    const bar = ui.div(c).row().wFull().h(header_h).pl(20).pr(10).gap(8).itemsCenter();
    defer bar.end();
    ui.text(c, w.name, .{ .size = 13, .color = t.gray_900 });
    k.icon(c, "chevron-right", .{ .size = 12, .color = t.gray_600 });
    clipped(c, a.label(s), .{ .size = 13, .weight = .medium });
    editorButton(a, c);
    terminalButton(a, c);
    repoButton(c, w);
    prButton(c, w);
    branches.button(a, c, w, .{ .menu = &a.menus.branch, .chars = 32, .height = 28 });
    if (a.changes == null) changesToggle(a, c, w);
    const more = ui.div(c).w(28).h(28).center().rounded(6).control();
    if (a.menus.header.isOpen()) _ = more.bg(t.alpha_200);
    const hot = more.hovered();
    _ = more.hover(t.alpha_200);
    k.icon(c, "ellipsis", .{ .size = 16, .color = if (hot) t.gray_1000 else t.gray_900 });
    more.end();
    const it = more.interaction();
    if (it.hovered) c.cursor = .hand;
    if (ui.buttonMenu(c, &a.menus.header, it)) |m| {
        defer m.end();
        sessionItems(a, s, m);
    }
}

/// Shows the terminal panel (a shell in the folder, the first time), or
/// hides it; its terminals keep running.
fn terminalButton(a: *App, c: *ui.Context) void {
    const on = a.terms.open;
    const b = ui.div(c).row().h(28).px(10).gap(6).itemsCenter().rounded(6).border(t.alpha_400).hover(t.alpha_200).control();
    if (on) _ = b.bg(t.alpha_200);
    const hot = b.hovered() or on;
    k.icon(c, "terminal", .{ .size = 14, .color = if (hot) t.gray_1000 else t.gray_900 });
    ui.text(c, "Terminal", .{ .size = 12, .weight = .medium, .color = if (hot) t.gray_1000 else t.gray_900 });
    b.end();
    ui.tooltip(c, b.interaction(), c.print("{s} the terminal · Ctrl+`", .{if (on) "Hide" else "Show"}));
    if (k.press(b)) @import("../app/terms.zig").toggle(a);
}

/// Opens the editor panel on the folder's files, or closes it.
fn editorButton(a: *App, c: *ui.Context) void {
    const on = a.editor != null;
    const b = ui.div(c).row().h(28).px(10).gap(6).itemsCenter().rounded(6).border(t.alpha_400).hover(t.alpha_200).control();
    if (on) _ = b.bg(t.alpha_200);
    const hot = b.hovered() or on;
    k.icon(c, "code", .{ .size = 14, .color = if (hot) t.gray_1000 else t.gray_900 });
    ui.text(c, "Editor", .{ .size = 12, .weight = .medium, .color = if (hot) t.gray_1000 else t.gray_900 });
    b.end();
    ui.tooltip(c, b.interaction(), c.print("{s} the editor · {s}", .{ if (on) "Close" else "Open", ui.keys.label("⌘⇧E") }));
    if (k.press(b)) @import("editor.zig").toggle(a);
}

/// The branch's pull request on GitHub, by its number, in its state's
/// colour; pressed, it opens in the browser. None without one.
/// The repository on GitHub, when the folder's origin is there.
fn repoButton(c: *ui.Context, w: *Workspace) void {
    const url = w.repo orelse return;
    const b = ui.div(c).w(28).h(28).center().rounded(6).border(t.alpha_400).hover(t.alpha_200).control();
    const hot = b.hovered();
    k.icon(c, "github", .{ .size = 15, .color = if (hot) t.gray_1000 else t.gray_900 });
    b.end();
    ui.tooltip(c, b.interaction(), c.print("Open {s} on GitHub", .{url["https://github.com/".len..]}));
    if (k.press(b)) _ = @import("myzig").shell.openUrl(url);
}

fn prButton(c: *ui.Context, w: *Workspace) void {
    const pr = w.currentPr() orelse return;
    const icon, const tone, const word = switch (pr.state) {
        .open => .{ "pull-request", t.green_900, "Open" },
        .draft => .{ "pull-request-draft", t.gray_900, "Draft" },
        .merged => .{ "merge", t.purple_900, "Merged" },
        .closed => .{ "pull-request-closed", t.red_900, "Closed" },
    };
    const b = ui.div(c).row().h(28).px(10).gap(6).itemsCenter().rounded(6).border(t.alpha_400).hover(t.alpha_200).control();
    k.icon(c, icon, .{ .size = 14, .color = tone });
    ui.text(c, c.print("#{d}", .{pr.number}), .{ .size = 12, .weight = .medium, .color = t.gray_1000 });
    b.end();
    ui.tooltip(c, b.interaction(), c.print("{s} pull request #{d} · Open on GitHub", .{ word, pr.number }));
    if (k.press(b)) _ = @import("myzig").shell.openUrl(pr.url);
}

fn changesToggle(a: *App, c: *ui.Context, w: *Workspace) void {
    var added: usize = 0;
    var removed: usize = 0;
    for (w.status) |ch| {
        added += ch.added;
        removed += ch.removed;
    }
    const b = ui.div(c).row().h(28).px(10).gap(6).itemsCenter().rounded(6).border(t.alpha_400).hover(t.alpha_200).control();
    if (w.status.len == 0) ui.text(c, "No changes", .{ .size = 12, .color = t.gray_900 }) else k.stat(c, added, removed);
    b.end();
    ui.tooltip(c, b.interaction(), "Show the changes panel");
    if (k.press(b)) changes.toggle(a);
}
