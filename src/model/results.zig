//! What a step came to, as Claude Code's own log shows it under the call:
//! "Found 12 files", "No matches found", "Read 240 lines", a command's first
//! lines, an edit's diff. Read from the call's output (its text, without
//! the Markdown fence or a terminal's colours) and its input.
const std = @import("std");
const transcript = @import("transcript.zig");
const tools = @import("tools.zig");
const git = @import("../host/git.zig");
const Tool = transcript.Tool;

const eq = std.mem.eql;

/// The lines of `text` that a reader sees: no fence lines (a command's
/// output comes as Markdown), no terminal escapes, none blank at the end.
pub fn lines(a: std.mem.Allocator, text: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "```")) continue;
        out.append(a, plain(a, l)) catch break;
    }
    while (out.items.len > 0 and std.mem.trim(u8, out.items[out.items.len - 1], " \t").len == 0) out.items.len -= 1;
    var start: usize = 0;
    while (start < out.items.len and std.mem.trim(u8, out.items[start], " \t").len == 0) start += 1;
    return out.items[start..];
}

/// `line` without a terminal's escapes (colours, titles).
pub fn plain(a: std.mem.Allocator, line: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, line, 0x1b) == null) return line;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] != 0x1b) {
            out.append(a, line[i]) catch return line;
            i += 1;
            continue;
        }
        i += 1;
        if (i >= line.len) break;
        if (line[i] == '[') {
            // CSI: up to its final byte.
            i += 1;
            while (i < line.len and (line[i] < 0x40 or line[i] > 0x7e)) i += 1;
            i += 1;
        } else if (line[i] == ']') {
            // OSC: up to BEL or ESC \.
            while (i < line.len and line[i] != 0x07 and !(line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '\\')) i += 1;
            i += if (i < line.len and line[i] == 0x07) 1 else 2;
        } else i += 1;
    }
    return out.items;
}

/// A step's outcome: a line that says it ("Found 3 files"), or the first
/// lines of what it printed and how many more there are.
pub const Result = struct {
    shown: []const []const u8,
    more: usize = 0,
};

const preview = 3;

/// What a settled step came to, when there is something to say.
pub fn result(a: std.mem.Allocator, t: *const Tool) ?Result {
    if (tools.live(t) or tools.failed(t) or tools.delegated(t) != null) return null;
    const kind = t.kind;
    if (eq(u8, kind, "edit") or eq(u8, kind, "move") or eq(u8, kind, "think")) return null;
    const ls = lines(a, t.output);
    if (eq(u8, kind, "search")) {
        if (ls.len == 0 or none(ls)) return one(a, "No matches found");
        if (std.mem.startsWith(u8, ls[0], "Found ")) return one(a, ls[0]);
        const glob = std.ascii.eqlIgnoreCase(t.name, "glob");
        return one(a, std.fmt.allocPrint(a, "Found {d} {s}{s}", .{ ls.len, if (glob) "file" else "match", plural(ls.len, glob) }) catch return null);
    }
    if (eq(u8, kind, "read")) {
        if (ls.len == 0) return null;
        return one(a, std.fmt.allocPrint(a, "Read {d} line{s}", .{ ls.len, if (ls.len == 1) "" else "s" }) catch return null);
    }
    if (ls.len == 0) return if (eq(u8, kind, "execute")) one(a, "No output") else null;
    const n = @min(ls.len, preview);
    return .{ .shown = ls[0..n], .more = ls.len - n };
}

fn plural(n: usize, glob: bool) []const u8 {
    if (n == 1) return "";
    return if (glob) "s" else "es";
}

fn none(ls: []const []const u8) bool {
    if (ls.len > 2) return false;
    for (ls) |l| if (std.mem.indexOf(u8, l, "No matches") != null or std.mem.indexOf(u8, l, "No files found") != null) return true;
    return false;
}

fn one(a: std.mem.Allocator, line: []const u8) ?Result {
    const s = a.alloc([]const u8, 1) catch return null;
    s[0] = line;
    return .{ .shown = s };
}

/// The lines of an edit, those it left as they were included (the view
/// folds long runs of them).
pub fn editLines(a: std.mem.Allocator, t: *const Tool) ?[]git.DiffLine {
    if (tools.editTexts(t)) |x| return git.lineDiff(a, x[0], x[1], null);
    if (t.diff) |d| return git.lineDiff(a, d.old orelse "", d.new, null);
    if (tools.field(t, "content")) |new| return git.lineDiff(a, "", new, null);
    return null;
}

/// Whether opening the step shows more than its row: a diff, or output.
pub fn opens(t: *const Tool) bool {
    if (tools.delegated(t) != null) return false;
    if (eq(u8, t.kind, "edit") or eq(u8, t.kind, "move")) return tools.editTexts(t) != null or t.diff != null or tools.field(t, "content") != null;
    // A command opens on all of it, printed something or not.
    if (eq(u8, t.kind, "execute")) return true;
    return std.mem.trim(u8, t.output, " \r\n\t`").len > 0;
}

fn mk(a: std.mem.Allocator, kind: []const u8, name: []const u8, output: []const u8) !*Tool {
    const t = try a.create(Tool);
    t.* = .{ .id = "x", .name = name, .title = "", .kind = kind, .status = "completed", .input = null, .output = output };
    return t;
}

test "what a step came to" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("No matches found", result(a, try mk(a, "search", "Grep", "")).?.shown[0]);
    try std.testing.expectEqualStrings("No matches found", result(a, try mk(a, "search", "Grep", "No matches found")).?.shown[0]);
    try std.testing.expectEqualStrings("Found 2 files", result(a, try mk(a, "search", "Grep", "Found 2 files\na.zig\nb.zig\n")).?.shown[0]);
    try std.testing.expectEqualStrings("Found 3 files", result(a, try mk(a, "search", "Glob", "a\nb\nc\n")).?.shown[0]);
    try std.testing.expectEqualStrings("Read 2 lines", result(a, try mk(a, "read", "Read", "```\nconst a = 1;\nconst b = 2;\n```\n")).?.shown[0]);
    const run = result(a, try mk(a, "execute", "Bash", "```\n\x1b[32mok\x1b[0m one\ntwo\nthree\nfour\nfive\n```")).?;
    try std.testing.expectEqual(@as(usize, 3), run.shown.len);
    try std.testing.expectEqualStrings("ok one", run.shown[0]);
    try std.testing.expectEqual(@as(usize, 2), run.more);
    try std.testing.expectEqualStrings("No output", result(a, try mk(a, "execute", "Bash", "")).?.shown[0]);
}
