//! The terminal panel, under the others: its tabs (one a terminal, named
//! by its title or folder), a new one, the panel hidden; then the terminal
//! shown, or what it needs first (Ghostty's library, downloaded once).
const std = @import("std");
const ui = @import("myzig").ui;
const terminal = @import("terminal");
const app_mod = @import("../app/app.zig");
const terms = @import("../app/terms.zig");
const t = @import("../design/tokens.zig");
const k = @import("../design/components.zig");

const App = app_mod.App;

pub fn draw(a: *App, c: *ui.Context) void {
    const col = ui.div(c).column().sizeFull();
    defer col.end();
    bar(a, c);
    // Hidden from its bar, or its last tab closed: nothing more of it.
    if (!a.terms.open) return;
    ui.div(c).wFull().h(1).bg(t.line).end();
    const s = &a.terms;
    switch (s.library) {
        .missing => return needsLibrary(a, c, false),
        .downloading => return downloading(c),
        .failed => if (s.list.items.len == 0) return needsLibrary(a, c, true),
        .unknown, .ready => {},
    }
    // Looked up after the tabs, which may have closed the one shown.
    const x = s.current() orelse return empty(a, c);
    const focus = s.focus_next;
    s.focus_next = false;
    const body = ui.div(c).column().grow().wFull().h(0).clip();
    defer body.end();
    terminal.view(c, x.term, .{ .padding = 8, .focus = focus });
    x.hold();
}

fn bar(a: *App, c: *ui.Context) void {
    const s = &a.terms;
    const row = ui.div(c).row().wFull().h(36).pl(6).pr(6).gap(2).itemsCenter();
    defer row.end();
    {
        const strip = ui.div(c).row().grow().w(0).hFull().gap(2).itemsCenter().clip();
        defer strip.end();
        // Closed after the loop: the tabs after it still draw from the list.
        var close_at: ?usize = null;
        var pick: ?usize = null;
        for (s.list.items, 0..) |x, i| {
            c.keyed(x);
            const on = i == s.active;
            const tab = ui.div(c).row().h(28).pl(8).pr(4).gap(6).itemsCenter().rounded(7).control();
            if (on) _ = tab.bg(t.alpha_200) else _ = tab.hover(t.alpha_100);
            const ink = if (x.exited) t.gray_700 else if (on) t.gray_1000 else t.gray_900;
            k.icon(c, "terminal", .{ .size = 13, .color = ink });
            const style: ui.TextStyle = .{ .size = 12, .weight = if (on) .medium else .regular, .color = ink };
            ui.text(c, k.shorten(c, x.label(), style, 200, .end), style);
            const hot = tab.hovered();
            const close = ui.div(c).w(18).h(18).center().rounded(4).hover(t.alpha_300).control();
            if (hot or on) k.icon(c, "x", .{ .size = 11, .color = t.gray_900 });
            close.end();
            c.describe(close.interaction().id, .{ .role = .button, .label = c.print("Close {s}", .{x.label()}) });
            ui.tooltip(c, close.interaction(), if (x.exited) "Close" else "End and close");
            tab.end();
            ui.tooltip(c, tab.interaction(), x.dir);
            if (k.press(close)) close_at = i else if (k.press(tab)) pick = i;
        }
        if (k.iconButton(c, "plus", 15, "New terminal")) terms.newTerminal(a);
        if (close_at) |i| terms.close(a, i) else if (pick) |i| terms.select(a, i);
    }
    if (k.iconButton(c, "x", 15, "Hide the terminal")) terms.toggle(a);
}

fn centered(c: *ui.Context) ui.Div {
    return ui.div(c).column().grow().wFull().center().gap(10).p(20);
}

fn needsLibrary(a: *App, c: *ui.Context, failed: bool) void {
    const box = centered(c);
    defer box.end();
    ui.text(c, "The terminal runs on Ghostty's emulator", .{ .size = 13, .weight = .medium });
    ui.text(c, "Its library (libghostty-vt, about 2.5 MB) is downloaded once into your cache, checked against its SHA-256.", .{ .size = 12, .color = t.gray_700, .wrap = true });
    if (a.terms.err) |e| ui.text(c, e, .{ .size = 12, .color = if (failed) t.red_900 else t.gray_700, .wrap = true });
    if (k.primaryButton(c, if (failed) "Try again" else "Download", null)) terms.download(a);
}

fn downloading(c: *ui.Context) void {
    const box = centered(c);
    defer box.end();
    k.spinner(c, 16);
    ui.text(c, "Downloading Ghostty's terminal library…", .{ .size = 12, .color = t.gray_700 });
}

fn empty(a: *App, c: *ui.Context) void {
    const box = centered(c);
    defer box.end();
    ui.text(c, "No terminal", .{ .size = 12, .color = t.gray_700 });
    if (k.outlineButton(c, "New terminal", null)) terms.newTerminal(a);
}
