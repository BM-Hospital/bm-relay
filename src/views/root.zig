//! The window's frame: the sidebar (or the tab bar while it is closed),
//! the main panel with its header and page, the session beside it, the
//! changes panel, and what floats over them. Also the window's shortcuts.
const std = @import("std");
const ui = @import("myzig").ui;
const app_mod = @import("../app/app.zig");
const t = @import("../design/tokens.zig");
const sessions = @import("../app/sessions.zig");
const turns = @import("../app/turns.zig");
const shell = @import("shell.zig");
const home = @import("home.zig");
const thread = @import("thread.zig");
const composer = @import("composer.zig");
const changes = @import("changes.zig");
const agents = @import("agents.zig");
const palette = @import("palette.zig");
const dialogs = @import("dialogs.zig");
const settings = @import("settings/settings.zig");
const appearance = @import("../app/appearance.zig");

const App = app_mod.App;

pub fn view(a: *App, c: *ui.Context) void {
    appearance.apply(a, c);
    @import("../design/fx.zig").use(.parse(a.store.data.snow_hue));
    shortcuts(a, c);
    if (a.anyRunning()) c.frameIn(1);
    // The settings file, written a moment after it changed, off this thread.
    if (a.store.tick()) |due| c.frameIn(due);
    if (@import("../app/drafts.zig").tick(a)) |due| c.frameIn(due);
    turns.tick(a);
    @import("../app/idle.zig").frame(a);
    @import("../app/rewind.zig").due(a);
    @import("../app/awake.zig").update(a);
    @import("../app/schedule.zig").due(a);
    @import("../app/orchestra.zig").tick(a);

    const root = ui.div(c).sizeFull().bg(t.background_200);
    defer root.end();
    if (a.sidebar_open) {
        const row = ui.div(c).row().sizeFull();
        defer row.end();
        {
            const side = ui.div(c).w(a.sidebarWidth() - handle_w).hFull().clip();
            defer side.end();
            shell.sidebar(a, c);
        }
        sidebarHandle(a, c);
        body(a, c, .{ .top = 8, .right = 8, .bottom = 8 });
    } else {
        const col = ui.div(c).column().sizeFull();
        defer col.end();
        shell.tabs(a, c);
        body(a, c, .{ .left = 8, .right = 8, .bottom = 8 });
    }
    palette.draw(a, c);
    dialogs.draw(a, c);
    @import("viewer.zig").draw(a, c);
    _ = ui.toasts(c, &a.toasts);
    escapeStops(a, c);
    ui.perfHud(c, &a.hud);
}

/// Escape stops the running turn from anywhere in the window. Asked last
/// in the frame: a picker, a menu or a dialog that takes it comes first.
fn escapeStops(a: *App, c: *ui.Context) void {
    if (a.dialog != null or a.viewer.overlay.open or a.palette.open or a.picker != null or a.page != .session) return;
    const s = a.active orelse return;
    if (!s.thread.running() or s.permission != null) return;
    if (c.shortcut(.{ .key = ui.Shortcut.escape })) turns.stop(a);
}

fn panel(c: *ui.Context) ui.Div {
    return ui.div(c).column().grow().hFull().rounded(12).clip().bg(t.background_100).border(t.line).shadow(t.shadow_panel);
}

/// The panels, and the terminal's under them while it shows: as wide as
/// they are, its top edge dragged to make it taller.
fn body(a: *App, c: *ui.Context, pad: ui.Edges) void {
    if (!a.terms.open) return panels(a, c, pad);
    const col = ui.div(c).column().grow().hFull();
    defer col.end();
    var top = pad;
    top.bottom = 0;
    panels(a, c, top);
    terminalHandle(a, c, pad);
    const room = ui.div(c).row().wFull().h(a.terms.height).pl(pad.left).pr(pad.right).pb(pad.bottom);
    defer room.end();
    const p = panel(c);
    defer p.end();
    @import("terminal_view.zig").draw(a, c);
}

/// The terminal panel's top edge: dragged, it sets the panel's height,
/// leaving the panels above at least 240 points.
fn terminalHandle(a: *App, c: *ui.Context, pad: ui.Edges) void {
    const h = ui.div(c).wFull().h(8).control();
    h.end();
    const it = h.interaction();
    if (it.hovered or it.pressed) c.cursor = .resize_up_down;
    if (it.double_clicked) a.terms.height = 300;
    if (it.pressed) {
        const bottom = c.size.h - pad.bottom;
        a.terms.height = std.math.clamp(bottom - c.input.mouse.y - 4, 120, @max(120, c.size.h - pad.top - 240));
        c.wants_moves = true;
    }
}

fn panels(a: *App, c: *ui.Context, pad: ui.Edges) void {
    // No gap of the row's own: what stands between panels is 8 points,
    // the changes panel's handle being that room.
    ui.row(c, .{ .grow = 1, .width = .fill, .height = .fill, .padding = pad });
    defer ui.end(c);
    {
        const main = panel(c);
        defer main.end();
        shell.header(a, c);
        page(a, c);
    }
    if (a.page != .session) return;
    if (a.beside) |b| {
        ui.div(c).w(8).end();
        const side = panel(c);
        defer side.end();
        thread.beside(a, c, b);
    }
    const watched = agents.shown(a) != null;
    if (a.watch != null and !watched) a.watch = null;
    if (watched or a.changes != null or a.editor != null) {
        resizeHandle(a, c);
        // The session keeps room for its composer.
        const room = c.size.w - (if (a.sidebar_open) a.sidebarWidth() else 0) - 16 - 560;
        const width = std.math.clamp(@min(a.changes_width, room), 320, 960);
        const p = ui.div(c).column().w(width).hFull().rounded(12).clip().bg(t.background_100).border(t.line).shadow(t.shadow_panel);
        defer p.end();
        if (watched) agents.draw(a, c) else if (a.editor != null) @import("editor.zig").draw(a, c) else changes.draw(a, c);
    }
}

const handle_w: f32 = 6;

/// The sidebar's edge: dragged, it widens or narrows the sidebar, saved
/// as it is let go; a double click sets it back.
fn sidebarHandle(a: *App, c: *ui.Context) void {
    const h = ui.div(c).w(handle_w).hFull().center().control();
    const it = h.interaction();
    // A line shows where to take it.
    ui.div(c).w(if (it.hovered or it.pressed) 2 else 0).hFull().rounded(1).bg(t.accent.alpha(0.7)).end();
    // The header's line, on from the sidebar's to the panel's, while the
    // sidebar's shows: once its list is scrolled.
    if (shell.sidebarScrolled(a, c)) ui.div(c).absolute().offset(0, 8 + shell.header_h).w(handle_w).h(1).bg(t.line).end();
    h.end();
    if (it.hovered or it.pressed) c.cursor = .resize_left_right;
    if (it.double_clicked) {
        a.store.data.sidebar_width = 264;
        a.store.save();
        return;
    }
    if (it.pressed) {
        a.store.data.sidebar_width = std.math.clamp(c.input.mouse.x + handle_w / 2, App.sidebar_min, App.sidebar_max);
        a.sidebar_dragged = true;
        c.wants_moves = true;
    } else if (a.sidebar_dragged) {
        a.sidebar_dragged = false;
        a.store.save();
    }
}

/// The edge of the changes panel, dragged to widen it.
fn resizeHandle(a: *App, c: *ui.Context) void {
    const h = ui.div(c).w(8).hFull().control();
    h.end();
    const it = h.interaction();
    if (it.hovered or it.pressed) c.cursor = .resize_left_right;
    if (it.pressed) {
        const right = c.size.w - 8;
        a.changes_width = std.math.clamp(right - c.input.mouse.x, 360, 960);
        c.wants_moves = true;
    }
}

fn page(a: *App, c: *ui.Context) void {
    if (a.page == .settings) return settings.draw(a, c);
    if (a.page == .agents) return @import("bots.zig").draw(a, c);
    const s = a.active orelse return home.draw(a, c);
    if (s.isEmpty() and s.err == null) return home.draw(a, c);
    if (s.isEmpty()) {
        const col = ui.div(c).column().grow().wFull();
        defer col.end();
        thread.empty(a, c, s);
        composer.draw(a, c);
        return;
    }
    const col = ui.div(c).column().grow().wFull();
    defer col.end();
    thread.draw(a, c, s);
    composer.draw(a, c);
}

fn shortcuts(a: *App, c: *ui.Context) void {
    if (c.shortcut(.{ .key = '`', .ctrl = true })) @import("../app/terms.zig").toggle(a);
    // The terminal shown has the keyboard: Ctrl's keys are its program's.
    if (@import("../app/terms.zig").typing(a)) return;
    if (c.shortcut(.{ .key = 'n', .cmd = true })) sessions.newSession(a);
    if (c.shortcut(.{ .key = 'k', .cmd = true })) palette.toggle(a);
    if (c.shortcut(.{ .key = ',', .cmd = true })) settings.open(a);
    if (c.shortcut(.{ .key = '\\', .cmd = true })) changes.toggle(a);
    if (c.shortcut(.{ .key = 'e', .cmd = true, .shift = true })) @import("editor.zig").toggle(a);
    if (c.shortcut(.{ .key = 'o', .cmd = true })) sessions.openFolder(a);
    if (c.shortcut(.{ .key = 'b', .cmd = true })) a.sidebar_open = !a.sidebar_open;
    if (c.shortcut(.{ .key = '.', .cmd = true })) turns.stop(a);
    if (c.shortcut(.{ .key = '=', .cmd = true }) or c.shortcut(.{ .key = '+', .cmd = true })) appearance.stepTextSize(a, 1);
    if (c.shortcut(.{ .key = '-', .cmd = true })) appearance.stepTextSize(a, -1);
    if (c.shortcut(.{ .key = '0', .cmd = true })) appearance.setTextSize(a, 1);
    if (c.shortcut(.{ .key = 'j', .cmd = true })) shell.nextUp(a);
    // Ctrl+1–9: the open folder's sessions as the sidebar lists them.
    inline for ("123456789", 0..) |key, i| {
        if (c.shortcut(.{ .key = key, .cmd = true })) shell.openNth(a, i);
    }
    if (c.shortcut(.{ .key = '[', .cmd = true, .shift = true }) or c.shortcut(.{ .key = '{', .cmd = true, .shift = true })) shell.step(a, -1);
    if (c.shortcut(.{ .key = ']', .cmd = true, .shift = true }) or c.shortcut(.{ .key = '}', .cmd = true, .shift = true })) shell.step(a, 1);
}
