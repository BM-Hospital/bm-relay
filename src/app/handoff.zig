//! A conversation carried to another agent. Switching agents in the
//! model menu opens a session on the other agent; its first prompt takes
//! with it the conversation so far, as text: what the user asked, what
//! the agent answered and the calls it made (one line each), the newest
//! turns kept when it is long. Thoughts stay behind. The files are those
//! the other agent left, in the same folder.
const std = @import("std");
const transcript = @import("../model/transcript.zig");

/// About 12k tokens: room for the work, not the whole of a long session.
pub const budget: usize = 48 * 1024;
/// One answer's words, at most: its start and its end are kept.
const answer_max: usize = 6 * 1024;
const prompt_max: usize = 4 * 1024;

pub const open_tag = "<previous-conversation";
pub const close_tag = "</previous-conversation>";
/// Tasks' reports sent along with a prompt of the user's.
pub const reports_open = "<task-reports>";
pub const reports_close = "</task-reports>";

/// The conversation of `th`, held with agent `agent`, as the text that
/// goes ahead of the next agent's first prompt. Null when it has no turns.
pub fn build(gpa: std.mem.Allocator, th: *const transcript.Thread, agent: []const u8) !?[]u8 {
    return buildTurns(gpa, th.turns.items, agent);
}

/// The conversation of `turns` (a thread's first ones, for a fork).
pub fn buildTurns(gpa: std.mem.Allocator, turns: []const *transcript.Turn, agent: []const u8) !?[]u8 {
    if (turns.len == 0) return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();

    // Each turn as text, then the newest that fit.
    var parts: std.ArrayList([]const u8) = .empty;
    for (turns) |turn| try parts.append(ar, try turnText(ar, turn));
    var used: usize = 0;
    var first = parts.items.len;
    while (first > 0) {
        const n = parts.items[first - 1].len;
        if (used + n > budget and first < parts.items.len) break;
        used += n;
        first -= 1;
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("{s} agent=\"{s}\">\n", .{ open_tag, agent });
    try w.print("This conversation began in another session, with a coding agent ({s}), in this same folder, and continues here with you. ", .{agent});
    try w.writeAll("The files, uncommitted changes included, are as it left them: check them (git status, git diff) rather than trust this summary. ");
    try w.writeAll("Here is the conversation so far, oldest first; tool calls are one line each and thinking is left out.");
    if (first > 0) try w.print(" The first {d} turn{s} did not fit and {s} left out.", .{ first, if (first == 1) "" else "s", if (first == 1) "is" else "are" });
    try w.writeAll("\n\n");
    for (parts.items[first..]) |p| try w.writeAll(p);
    try w.print("{s}\n\n", .{close_tag});
    return try out.toOwnedSlice();
}

fn turnText(ar: std.mem.Allocator, turn: *const transcript.Turn) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(ar);
    const w = &out.writer;
    try w.writeAll("## User\n");
    try w.writeAll(cut(ar, std.mem.trim(u8, turn.prompt.items, " \r\n\t"), prompt_max));
    for (turn.files.items) |f| try w.print("\n(attached: {s})", .{f.name});
    if (turn.images.items.len > 0) try w.print("\n({d} image{s} attached)", .{ turn.images.items.len, if (turn.images.items.len == 1) "" else "s" });
    try w.writeAll("\n\n## Assistant\n");
    var words: std.ArrayList(u8) = .empty;
    var any = false;
    for (turn.items.items) |item| switch (item) {
        .text => |x| try words.appendSlice(ar, x.items),
        .thought => {},
        .tool => |tool| {
            if (words.items.len > 0) {
                try w.writeAll(cut(ar, std.mem.trim(u8, words.items, " \r\n\t"), answer_max));
                try w.writeAll("\n");
                words.clearRetainingCapacity();
            }
            try w.print("- [{s}] {s}{s}\n", .{ if (tool.kind.len > 0) tool.kind else "tool", oneLine(tool.title), statusNote(ar, tool) });
            any = true;
        },
    };
    if (words.items.len > 0) {
        try w.writeAll(cut(ar, std.mem.trim(u8, words.items, " \r\n\t"), answer_max));
        try w.writeAll("\n");
        any = true;
    }
    if (!any) try w.writeAll("(no answer)\n");
    if (turn.stop) |why| if (!std.mem.eql(u8, why, "end_turn")) try w.print("(the turn ended: {s})\n", .{oneLine(why)});
    try w.writeAll("\n");
    return out.written();
}

fn statusNote(ar: std.mem.Allocator, tool: *const transcript.Tool) []const u8 {
    if (tool.exit) |code| if (code != 0) return std.fmt.allocPrint(ar, " — failed, exit {d}", .{code}) catch "";
    if (std.mem.eql(u8, tool.status, "failed")) return " — failed";
    return "";
}

fn oneLine(s: []const u8) []const u8 {
    const line = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
    return line[0..@min(line.len, 200)];
}

/// `s` within `max` bytes: its start and its end, cut where a character starts.
fn cut(ar: std.mem.Allocator, s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var head = max / 2;
    while (head > 0 and s[head] & 0xc0 == 0x80) head -= 1;
    var tail = s.len - max / 2;
    while (tail < s.len and s[tail] & 0xc0 == 0x80) tail += 1;
    return std.fmt.allocPrint(ar, "{s}\n[… {d} bytes left out …]\n{s}", .{ s[0..head], tail - head, s[tail..] }) catch s[0..head];
}

/// The whole conversation as Markdown, to copy: each prompt and answer in
/// full, each call on a line with the head of what it printed (at most
/// `output_lines`), thinking left out.
pub fn markdown(gpa: std.mem.Allocator, title: []const u8, th: *const transcript.Thread) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("# {s}\n", .{oneLine(title)});
    for (th.turns.items) |turn| {
        try w.writeAll("\n## You\n\n");
        try w.writeAll(std.mem.trim(u8, strip(turn.prompt.items), " \r\n\t"));
        for (turn.files.items) |f| try w.print("\n\n(attached: {s})", .{f.name});
        try w.writeAll("\n\n## Agent\n\n");
        var last_tool = false;
        for (turn.items.items) |item| switch (item) {
            .text => |x| {
                const words = std.mem.trim(u8, x.items, " \r\n\t");
                if (words.len == 0) continue;
                if (last_tool) try w.writeAll("\n");
                try w.print("{s}\n\n", .{words});
                last_tool = false;
            },
            .thought => {},
            .tool => |tool| {
                var nb: [48]u8 = undefined;
                var fba: std.heap.FixedBufferAllocator = .init(&nb);
                try w.print("- **{s}** {s}{s}\n", .{ if (tool.kind.len > 0) tool.kind else "tool", oneLine(tool.title), statusNote(fba.allocator(), tool) });
                const printed = std.mem.trim(u8, tool.output, " \r\n\t");
                if (printed.len > 0) {
                    var lines = std.mem.splitScalar(u8, printed, '\n');
                    var n: usize = 0;
                    try w.writeAll("  ```\n");
                    while (lines.next()) |l| : (n += 1) {
                        if (n == output_lines) {
                            try w.print("  … {d} more lines\n", .{std.mem.count(u8, printed, "\n") + 1 - n});
                            break;
                        }
                        try w.print("  {s}\n", .{l[0..@min(l.len, 300)]});
                    }
                    try w.writeAll("  ```\n");
                }
                last_tool = true;
            },
        };
        if (last_tool) try w.writeAll("\n");
    }
    return try out.toOwnedSlice();
}

pub const output_lines = 8;

/// `text` without the blocks the app sent ahead of a prompt (another
/// agent's conversation, the instructions, tasks' reports), as an agent replays it.
pub fn strip(text: []const u8) []const u8 {
    var rest = text;
    while (true) {
        const t = std.mem.trimStart(u8, rest, " \r\n\t");
        if (std.mem.startsWith(u8, t, open_tag)) {
            const end = std.mem.indexOf(u8, t, close_tag) orelse return rest;
            rest = t[end + close_tag.len ..];
        } else if (std.mem.startsWith(u8, t, "<instructions>")) {
            const end = std.mem.indexOf(u8, t, "</instructions>") orelse return rest;
            rest = t[end + "</instructions>".len ..];
        } else if (std.mem.startsWith(u8, t, reports_open)) {
            const end = std.mem.indexOf(u8, t, reports_close) orelse return rest;
            rest = t[end + reports_close.len ..];
        } else return if (rest.ptr == text.ptr) text else t;
    }
}

/// Roughly how many tokens `text` is: four bytes each.
pub fn tokens(text: []const u8) usize {
    return (text.len + 3) / 4;
}

test "the conversation as Markdown, to copy" {
    const gpa = std.testing.allocator;
    var th: transcript.Thread = .init(gpa);
    defer th.deinit();
    _ = th.begin("<instructions>be brief</instructions>\n\nfix it", 1);
    th.apply(.{ .thought = "hmm" }, 2);
    th.apply(.{ .text = "Running the tests." }, 2);
    th.apply(.{ .tool_call = .{ .id = "t1", .title = "npm test", .kind = "execute", .status = "completed", .output = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10" } }, 3);
    th.apply(.{ .text = "Fixed." }, 4);
    const md = try markdown(gpa, "Fix it", &th);
    defer gpa.free(md);
    try std.testing.expect(std.mem.startsWith(u8, md, "# Fix it\n\n## You\n\nfix it\n\n## Agent\n\nRunning the tests.\n\n- **execute** npm test\n  ```\n  1\n"));
    try std.testing.expect(std.mem.indexOf(u8, md, "  8\n  … 2 more lines\n  ```\n\nFixed.\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "hmm") == null);
}

test "a conversation carried: asked, answered, calls in a line, thoughts left out" {
    const gpa = std.testing.allocator;
    var th: transcript.Thread = .init(gpa);
    defer th.deinit();
    _ = th.begin("fix the login test", 1);
    th.apply(.{ .thought = "secret musing" }, 2);
    th.apply(.{ .tool_call = .{ .id = "t1", .title = "npm test\nmore", .kind = "execute", .status = "completed", .input = null } }, 3);
    th.apply(.{ .text = "The token check was off by one; fixed in auth.ts." }, 4);
    th.finish(.{ .stop = "end_turn" }, 5);
    const text = (try build(gpa, &th, "Claude Code")).?;
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "<previous-conversation agent=\"Claude Code\">"));
    try std.testing.expect(std.mem.indexOf(u8, text, "## User\nfix the login test") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "- [execute] npm test\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "off by one") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "secret musing") == null);
    // Replayed by the next agent: only what the user typed shows.
    const sent = try std.mem.concat(gpa, u8, &.{ text, "and now the signup test" });
    defer gpa.free(sent);
    try std.testing.expectEqualStrings("and now the signup test", strip(sent));
    try std.testing.expectEqualStrings("plain", strip("plain"));
    try std.testing.expectEqualStrings("merge it", strip(reports_open ++ "\nt1 done\n" ++ reports_close ++ "\n\nmerge it"));
}

test "a long conversation keeps its newest turns, within the budget" {
    const gpa = std.testing.allocator;
    var th: transcript.Thread = .init(gpa);
    defer th.deinit();
    const big = try gpa.alloc(u8, 5000);
    defer gpa.free(big);
    @memset(big, 'x');
    for (0..30) |i| {
        var buf: [32]u8 = undefined;
        _ = th.begin(try std.fmt.bufPrint(&buf, "prompt {d}", .{i}), @intCast(i));
        th.apply(.{ .text = big }, @intCast(i));
        th.finish(.{ .stop = "end_turn" }, @intCast(i));
    }
    const text = (try build(gpa, &th, "Codex")).?;
    defer gpa.free(text);
    try std.testing.expect(text.len < budget + 2048);
    try std.testing.expect(std.mem.indexOf(u8, text, "prompt 29") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "prompt 0\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "did not fit and are left out") != null);
}
