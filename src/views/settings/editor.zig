//! The Editor page: how the editor panel shows and edits code.
const std = @import("std");
const ui = @import("myzig").ui;
const App = @import("../../app/app.zig").App;
const rows = @import("rows.zig");

pub fn draw(a: *App, c: *ui.Context) void {
    rows.pageTitle(c, "Editor", "How the editor panel shows and edits files. Changes show at once.");
    const d = &a.store.data;
    const card = rows.card(c);
    defer card.end();
    toggle(a, c, "Syntax highlighting", "Colors code by its language, from the file's extension: Zig, TypeScript, Go, Python, Rust, C and some sixty more", &d.editor_highlight);
    rows.sep(c, 16);
    toggle(a, c, "Line numbers", "A gutter of line numbers beside the text", &d.editor_line_numbers);
    rows.sep(c, 16);
    toggle(a, c, "Wrap long lines", "Lines wrap at the panel's width, rather than scrolling sideways", &d.editor_wrap);
    rows.sep(c, 16);
    toggle(a, c, "Indent guides", "A faint line at each level of indentation", &d.editor_guides);
    rows.sep(c, 16);
    {
        const r = rows.row(c);
        defer r.end();
        rows.rowText(c, "Text size", "The code's size, in points");
        const sizes = [_]f32{ 12, 13, 14, 16 };
        var on: usize = 1;
        for (sizes, 0..) |s, i| if (s == d.editor_size) {
            on = i;
        };
        if (choice(c, &.{ "12", "13", "14", "16" }, on)) |i| set(a, &d.editor_size, sizes[i]);
    }
    rows.sep(c, 16);
    {
        const r = rows.row(c);
        defer r.end();
        rows.rowText(c, "Indentation", "What Tab types, and how wide a tab is");
        const widths = [_]u32{ 2, 4, 8 };
        const on: usize = if (d.editor_hard_tabs) 3 else for (widths, 0..) |w, i| {
            if (w == d.editor_tab) break i;
        } else 1;
        if (choice(c, &.{ "2 spaces", "4 spaces", "8 spaces", "Tab" }, on)) |i| {
            d.editor_hard_tabs = i == 3;
            if (i < 3) d.editor_tab = widths[i];
            a.store.save();
            a.redraw();
        }
    }
    rows.sep(c, 16);
    {
        const r = rows.row(c);
        defer r.end();
        rows.rowText(c, "Hidden files", "The tree shows files and folders whose names start with a dot (.env, .github). .git is never shown");
        if (choice(c, &.{ "Show", "Hide" }, if (d.editor_hidden) 0 else 1)) |i| if ((i == 0) != d.editor_hidden) {
            d.editor_hidden = i == 0;
            a.store.save();
            if (a.editor) |*e| e.forget(a.gpa);
            a.redraw();
        };
    }
}

fn toggle(a: *App, c: *ui.Context, title: []const u8, detail: []const u8, v: *bool) void {
    c.keyed(@intFromPtr(v));
    const r = rows.row(c);
    defer r.end();
    rows.rowText(c, title, detail);
    if (choice(c, &.{ "On", "Off" }, if (v.*) 0 else 1)) |i| set(a, v, i == 0);
}

fn set(a: *App, field: anytype, value: @TypeOf(field.*)) void {
    if (field.* == value) return;
    field.* = value;
    a.store.save();
    a.redraw();
}

fn choice(c: *ui.Context, labels: []const []const u8, on: usize) ?usize {
    // Right-aligned in its row, as wide as its choices.
    const box = ui.div(c).row().w(@as(f32, @floatFromInt(labels.len)) * 72).justifyEnd();
    defer box.end();
    return rows.segments(c, labels, on);
}

test {
    std.testing.refAllDecls(@This());
}
