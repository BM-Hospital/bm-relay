//! What the draft names, shown as it is typed: a skill or command at the
//! prompt's start (`/name`) and the files it mentions (`@path`), each a
//! colored run on a faint pill. Only names the agent or the folder knows
//! are marked, so a misspelt one stays plain. The run keeps the text's
//! weight: a bolder one is wider than the pill, measured on plain text.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const App = @import("../app/app.zig").App;
const t = @import("../design/tokens.zig");

pub fn of(a: *App) ui.TextAreaDecor {
    return .{ .ctx = a, .spans = spans, .marks = marks };
}

/// A run of a line the draft names, in the line's bytes.
pub const Run = struct { start: u32, end: u32 };

/// The runs of `line` (number `n` of the draft) that name a known skill,
/// command or file, in order.
pub fn runs(a: *App, ar: std.mem.Allocator, n: usize, line: []const u8) []Run {
    var out: std.ArrayList(Run) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const at_start = i == 0 or std.ascii.isWhitespace(line[i - 1]);
        const ch = line[i];
        if (!at_start or (ch != '/' and ch != '@')) {
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < line.len and !std.ascii.isWhitespace(line[end])) end += 1;
        const name = line[i + 1 .. end];
        // A command is the prompt's first word; a file is named anywhere.
        const known = if (ch == '/') n == 0 and i == 0 and command(a, name) else file(a, name);
        if (known) out.append(ar, .{ .start = @intCast(i), .end = @intCast(end) }) catch break;
        i = end;
    }
    return out.items;
}

/// Whether the session's agent offers `name`, or the folder has a skill so named.
pub fn command(a: *App, name: []const u8) bool {
    if (name.len == 0) return false;
    if (a.active) |s| for (s.thread.commands) |cm| {
        if (std.mem.eql(u8, cm.name, name)) return true;
    };
    const ws = a.workspace() orelse return false;
    for (ws.skills) |sk| if (std.mem.eql(u8, sk.name, name)) return true;
    return false;
}

fn file(a: *App, path: []const u8) bool {
    if (path.len == 0) return false;
    const ws = a.workspace() orelse return false;
    for (ws.files) |f| if (std.mem.eql(u8, f, path)) return true;
    return false;
}

fn spans(ctx: *anyopaque, c: *ui.Context, line: usize, str: []const u8) []const ui.Span {
    const a: *App = @ptrCast(@alignCast(ctx));
    const rs = runs(a, c.alloc(), line, str);
    const out = c.alloc().alloc(ui.Span, rs.len) catch return &.{};
    for (rs, out) |r, *s| s.* = .{ .start = r.start, .end = r.end, .color = t.blue_900 };
    return out;
}

fn marks(ctx: *anyopaque, c: *ui.Context, line: usize, start: usize, str: []const u8) []const ui.TextMark {
    _ = start;
    const a: *App = @ptrCast(@alignCast(ctx));
    const rs = runs(a, c.alloc(), line, str);
    const out = c.alloc().alloc(ui.TextMark, rs.len) catch return &.{};
    for (rs, out) |r, *m| m.* = .{ .start = r.start, .end = r.end, .color = t.blue_700.alpha(0.16) };
    return out;
}
