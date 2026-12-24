//! The editor panel, drawn: its bar of actions, the folder's tree, and the
//! open files in tabs over the editor.
const std = @import("std");
const ui = @import("myzig").ui;
const t = @import("../design/tokens.zig");
const k = @import("../design/components.zig");
const files = @import("../app/files.zig");
const App = @import("../app/app.zig").App;
const ed = @import("editor.zig");
const shell = @import("shell.zig");

pub fn draw(a: *App, c: *ui.Context) void {
    const e = &(a.editor orelse return);
    ed.follow(a);
    // Another folder chosen: the panel follows it, unless edits would be lost.
    if (a.workspace()) |w| if (!std.mem.eql(u8, w.path, e.root) and !e.anyDirty()) {
        ed.close(a);
        a.editor = ed.State.init(a.gpa, w.path) catch return;
        return draw(a, c);
    };
    if (c.shortcut(.{ .key = 's', .cmd = true })) if (e.current()) |o| ed.save(a, o);
    // Closed from its bar: its state is gone, nothing more to draw of it.
    if (bar(a, c, e)) return;
    ui.div(c).wFull().h(1).bg(t.line).end();
    const body = ui.div(c).row().wFull().grow().h(0);
    defer body.end();
    side(a, c, e);
    ui.div(c).w(1).hFull().bg(t.line).end();
    const main = ui.div(c).column().grow().w(0).hFull();
    defer main.end();
    if (e.current() != null) {
        tabs(a, c, e);
        // Looked up again: the tab shown may have closed in its strip.
        if (e.current()) |o| {
            ui.div(c).wFull().h(1).bg(t.line).end();
            editor(a, c, o);
        } else empty(c, e);
    } else empty(c, e);
}

/// The panel's bar; true when it closed the panel, its state freed.
fn bar(a: *App, c: *ui.Context, e: *ed.State) bool {
    const b = ui.div(c).row().wFull().h(shell.header_h).pl(16).pr(8).gap(4).itemsCenter();
    defer b.end();
    k.icon(c, "code", .{ .size = 15, .color = t.gray_900 });
    ui.div(c).w(4).end();
    ui.text(c, "Editor", .{ .size = 13, .weight = .medium });
    shell.clipped(c, files.base(e.root), .{ .size = 13, .color = t.gray_700 });
    if (k.iconButton(c, "file-plus", 15, "New file")) ed.ask(a, .new_file);
    if (k.iconButton(c, "folder-plus", 15, "New folder")) ed.ask(a, .new_dir);
    if (e.chosen().len > 0) {
        if (k.iconButton(c, "pencil", 14, c.print("Rename {s}", .{files.base(e.chosen())}))) ed.ask(a, .rename);
        if (k.iconButton(c, "trash", 14, c.print("Delete {s}", .{files.base(e.chosen())}))) @import("dialogs.zig").ask(a, .delete_file);
    }
    if (k.iconButton(c, "refresh", 14, "Read the folder again")) ed.refresh(a);
    if (k.iconButton(c, "x", 15, "Close the editor")) {
        ed.toggle(a);
        return a.editor == null;
    }
    return false;
}

/// The tree, and the name being typed above it.
fn side(a: *App, c: *ui.Context, e: *ed.State) void {
    const col = ui.div(c).column().w(232).hFull();
    defer col.end();
    if (e.prompt != .none) prompt(a, c, e);
    if (e.err) |msg| {
        const r = ui.div(c).wFull().px(12).py(6);
        defer r.end();
        ui.text(c, msg, .{ .size = 12, .color = t.red_900, .wrap = true });
    }
    // An outline builds only the rows in view: a folder of thousands of
    // files costs what a screenful does.
    var p: Provider = .{ .a = a, .e = e };
    const was = e.chosen();
    const by_key = c.input.key != null;
    var rows = ui.outline([]const u8, c, &e.outline, e.children(a, ""), &p, .{ .row_height = 26, .indent = 14, .padding = .all(6) });
    while (rows.next()) |r| {
        const dir = e.isDir(r.item);
        k.icon(c, if (dir) "folder" else "file", .{ .size = 13, .color = t.gray_700 });
        shell.clipped(c, files.base(r.item), .{ .size = 13, .color = t.gray_1000 });
    }
    const res = rows.end();
    const now = e.chosen();
    if (now.len == 0) return;
    const moved = now.ptr != was.ptr;
    if (e.isDir(now)) {
        // A folder clicked opens or closes, as in an editor's sidebar;
        // the keys' Right and Left do it from the keyboard.
        if ((moved and !by_key) or res.submitted) e.setOpen(a.gpa, now, !e.outline.isOpen(now));
    } else if (moved or res.submitted) ed.openFile(a, now);
}

/// The outline's children: a folder's paths, read as it opens. A folder
/// not yet read has one stand-in, for its arrow; no row shows it.
const Provider = struct {
    a: *App,
    e: *ed.State,
    const stand_in: []const []const u8 = &.{""};

    pub fn children(p: *Provider, item: []const u8) []const []const u8 {
        if (!p.e.isDir(item)) return &.{};
        if (!p.e.outline.isOpen(item) and !p.e.kids.contains(item)) return stand_in;
        return p.e.children(p.a, item);
    }
};

fn prompt(a: *App, c: *ui.Context, e: *ed.State) void {
    const wrap = ui.div(c).column().wFull().px(8).pt(8).gap(4);
    defer wrap.end();
    const where = if (e.prompt == .rename) files.parent(e.chosen()) else e.target();
    const what = switch (e.prompt) {
        .new_file => "New file in",
        .new_dir => "New folder in",
        .rename => "Rename, in",
        .none => "",
    };
    ui.text(c, c.print("{s} {s}", .{ what, if (where.len == 0) files.base(e.root) else where }), .{ .size = 11, .color = t.gray_700 });
    const field = ui.div(c).row().wFull().h(30).px(8).itemsCenter().rounded(6).bg(t.background_200).border(t.accent);
    defer field.end();
    c.next_key = "editor-name";
    const id = c.peekId(null);
    if (e.focus_name) {
        c.focus = id;
        e.focus_name = false;
    }
    const r = ui.textField(c, &e.name, .{ .width = .fill, .bare = true, .size = 13, .label = "Name" });
    if (r.submitted) ed.submit(a);
    if (c.focus == id and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        e.prompt = .none;
        e.err = null;
    }
}

fn tabs(a: *App, c: *ui.Context, e: *ed.State) void {
    const row = ui.div(c).row().wFull().h(36).px(6).gap(2).itemsCenter();
    defer row.end();
    {
        const strip = ui.div(c).row().grow().w(0).hFull().gap(2).itemsCenter().clip();
        defer strip.end();
        var close_at: ?usize = null;
        for (e.tabs.items, 0..) |o, i| {
            c.keyed(i);
            const on = i == e.active;
            const tab = ui.div(c).row().h(28).pl(10).pr(4).gap(6).itemsCenter().rounded(6).control();
            if (on) _ = tab.bg(t.alpha_200) else _ = tab.hover(t.alpha_100);
            ui.text(c, o.name(), .{ .size = 12, .weight = if (on) .medium else .regular, .color = if (on) t.gray_1000 else t.gray_900 });
            const hot = tab.hovered();
            const x = ui.div(c).w(18).h(18).center().rounded(4).hover(t.alpha_300).control();
            if (o.dirty() and !x.hovered()) {
                ui.div(c).w(7).h(7).rounded(4).bg(t.gray_900).end();
            } else if (hot or on) k.icon(c, "x", .{ .size = 11, .color = t.gray_900 });
            x.end();
            c.describe(x.interaction().id, .{ .role = .button, .label = c.print("Close {s}", .{o.name()}) });
            ui.tooltip(c, x.interaction(), if (o.dirty()) "Unsaved · Close" else "Close");
            tab.end();
            ui.tooltip(c, tab.interaction(), o.path);
            if (k.press(x)) close_at = i else if (k.press(tab)) {
                e.active = i;
                o.code.focus_next = .editor;
            }
        }
        if (close_at) |i| {
            if (e.tabs.items[i].dirty()) @import("dialogs.zig").ask(a, .{ .discard_edits = i }) else ed.closeTab(a, i);
        }
    }
    const o = e.current() orelse return;
    if (o.dirty() and k.outlineButton(c, "Save", ui.keys.label("⌘S"))) ed.save(a, o);
}

fn editor(a: *App, c: *ui.Context, o: *ed.Open) void {
    const d = &a.store.data;
    if (o.colored != d.editor_highlight) {
        o.code.setLanguage(if (d.editor_highlight) o.path else null);
        o.colored = d.editor_highlight;
    }
    o.code.wrap = d.editor_wrap;
    const tab: usize = std.math.clamp(d.editor_tab, 1, 8);
    o.code.indent = .{ .unit = if (d.editor_hard_tabs) "\t" else "        "[0..tab], .tab_size = tab };
    o.code.background = t.background_100;
    o.code.guides = if (d.editor_guides) c.theme.text.alpha(0.08) else null;
    const box = ui.div(c).column().wFull().grow().h(0);
    defer box.end();
    c.keyed(@intFromPtr(o));
    _ = ui.codeEditor(c, &o.code, .{ .size = d.editor_size, .line_numbers = d.editor_line_numbers });
    // Where the caret is, and the language.
    const foot = ui.div(c).row().wFull().h(26).px(12).gap(12).itemsCenter().bg(t.background_100);
    defer foot.end();
    const ta = &o.code.area;
    const line = ta.caretLine();
    const col = ta.sel.caret - ta.doc.lineStart(line);
    shell.clipped(c, o.path, .{ .size = 11, .color = t.gray_700 });
    ui.text(c, c.print("Ln {d}, Col {d}", .{ line + 1, col + 1 }), .{ .size = 11, .color = t.gray_700 });
    const name = o.name();
    const ext = if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name[i + 1 ..] else name;
    const known = d.editor_highlight and ui.languageFor(o.path) != null;
    ui.text(c, if (known) ext else "Plain text", .{ .size = 11, .color = t.gray_700 });
}

fn empty(c: *ui.Context, e: *ed.State) void {
    const box = ui.div(c).column().sizeFull().center().gap(8).p(24);
    defer box.end();
    k.icon(c, "code", .{ .size = 28, .color = t.gray_600 });
    ui.text(c, "Choose a file to edit", .{ .size = 14, .weight = .medium });
    ui.text(c, c.print("Files of {s}. Make, rename and delete them from the bar above.", .{files.base(e.root)}), .{ .size = 12, .color = t.gray_700, .wrap = true });
}
