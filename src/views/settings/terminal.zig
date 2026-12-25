//! The Terminal page: the shell the terminal panel runs, and agents'
//! commands with it. Each shell installed is a row; one not installed is
//! named, greyed. A change applies to terminals opened after it.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("myzig").ui;
const t = @import("../../design/tokens.zig");
const comp = @import("../../design/components.zig");
const App = @import("../../app/app.zig").App;
const shells = @import("../../app/shells.zig");
const rows = @import("rows.zig");

pub fn draw(a: *App, c: *ui.Context) void {
    rows.pageTitle(c, "Terminal", "The shell the terminal panel opens, and that runs the commands agents run in it. Terminals already open keep theirs.");
    const d = &a.store.data;
    rows.sectionTitle(c, "Shell");
    const card = rows.card(c);
    defer card.end();
    const auto = c.print("Auto: {s}", .{shells.autoName(a)});
    const auto_detail = if (builtin.os.tag == .windows) "The first installed of Git Bash, PowerShell 7, Windows PowerShell and Command Prompt" else "Your login shell ($SHELL)";
    if (option(c, "", auto, auto_detail, false, d.shell.len == 0, true)) choose(a, "");
    for (shells.choices) |ch| {
        rows.sep(c, 16);
        const path = shells.pathOf(a, ch.id);
        if (option(c, ch.id, ch.name, path orelse "Not installed", path != null, std.mem.eql(u8, d.shell, ch.id), path != null)) choose(a, ch.id);
    }
}

/// A row with a check while chosen; pressed, it is chosen. `path`: the
/// detail is a program's path, in mono.
fn option(c: *ui.Context, id: []const u8, name: []const u8, detail: []const u8, path: bool, on: bool, can: bool) bool {
    c.keyed(std.hash.Wyhash.hash(0, id));
    const r = rows.row(c);
    if (can) _ = r.control().hover(t.alpha_100);
    defer r.end();
    {
        const col = ui.div(c).column().grow().gap(1);
        defer col.end();
        ui.text(c, name, .{ .size = 14, .color = if (can) t.gray_1000 else t.gray_700 });
        ui.text(c, detail, .{ .size = 12, .mono = path, .color = t.gray_700, .wrap = true });
    }
    if (on) comp.icon(c, "check", .{ .size = 16, .color = t.accent });
    return can and !on and comp.press(r);
}

fn choose(a: *App, id: []const u8) void {
    a.store.data.shell = id;
    a.store.save();
    a.redraw();
}
