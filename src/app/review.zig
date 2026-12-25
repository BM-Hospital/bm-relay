//! Comments on the lines of a diff, as a review of what the agent changed:
//! a line's number clicked in the changes panel opens a box for one; they
//! gather under the diff, each with ×, and Send to chat puts them all in
//! the composer (file, line, the line itself, the comment) for the agent.
const std = @import("std");
const ui = @import("myzig").ui;
const git = @import("../host/git.zig");

pub const Comment = struct {
    path: []u8,
    line: usize,
    /// On a removed line: `line` is in the old file.
    old: bool,
    code: []u8,
    text: []u8,

    pub fn deinit(cm: Comment, gpa: std.mem.Allocator) void {
        gpa.free(cm.path);
        gpa.free(cm.code);
        gpa.free(cm.text);
    }
};

/// The box a comment is written in, on its line.
pub const Box = struct {
    path: []u8,
    line: usize,
    old: bool,
    code: []u8,
    text: ui.TextArea,

    fn deinit(b: *Box, gpa: std.mem.Allocator) void {
        gpa.free(b.path);
        gpa.free(b.code);
        b.text.deinit();
    }
};

pub const Review = struct {
    comments: std.ArrayList(Comment) = .empty,
    box: ?Box = null,

    pub fn deinit(r: *Review, gpa: std.mem.Allocator) void {
        for (r.comments.items) |cm| cm.deinit(gpa);
        r.comments.deinit(gpa);
        r.closeBox(gpa);
    }

    pub fn closeBox(r: *Review, gpa: std.mem.Allocator) void {
        if (r.box) |*b| b.deinit(gpa);
        r.box = null;
    }

    /// Opens the box for a comment on `l` of file `path`; a box open
    /// already goes (what it held with it).
    pub fn start(r: *Review, gpa: std.mem.Allocator, path: []const u8, l: git.DiffLine) void {
        const line = (if (l.kind == .removed) l.old else l.new) orelse return;
        r.closeBox(gpa);
        const own_path = gpa.dupe(u8, path) catch return;
        const own_code = gpa.dupe(u8, l.text) catch {
            gpa.free(own_path);
            return;
        };
        r.box = .{ .path = own_path, .line = line, .old = l.kind == .removed, .code = own_code, .text = .init(gpa, "") };
    }

    /// The box's comment, kept; the box closes. Nothing for an empty one.
    pub fn add(r: *Review, gpa: std.mem.Allocator) void {
        const b = &(r.box orelse return);
        const typed = b.text.text(gpa);
        defer gpa.free(typed);
        const words = std.mem.trim(u8, typed, " \r\n\t");
        if (words.len > 0) {
            const text = gpa.dupe(u8, words) catch return;
            r.comments.append(gpa, .{ .path = b.path, .line = b.line, .old = b.old, .code = b.code, .text = text }) catch {
                gpa.free(text);
                return;
            };
            // Its path and line are the comment's now.
            b.path = &.{};
            b.code = &.{};
        }
        r.closeBox(gpa);
    }

    pub fn remove(r: *Review, gpa: std.mem.Allocator, i: usize) void {
        if (i >= r.comments.items.len) return;
        r.comments.orderedRemove(i).deinit(gpa);
    }

    /// Whether line `l` of `path` has a comment.
    pub fn marked(r: *const Review, path: []const u8, l: git.DiffLine) bool {
        const line = (if (l.kind == .removed) l.old else l.new) orelse return false;
        for (r.comments.items) |cm| {
            if (cm.line == line and cm.old == (l.kind == .removed) and std.mem.eql(u8, cm.path, path)) return true;
        }
        return false;
    }

    /// The comments as the message the agent reads, by file and line.
    pub fn message(r: *const Review, gpa: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        const w = &out.writer;
        try w.writeAll(if (r.comments.items.len == 1) "A review comment on the changes:\n" else "Review comments on the changes:\n");
        for (r.comments.items) |cm| {
            try w.print("\n{s}:{d}{s}\n", .{ cm.path, cm.line, if (cm.old) " (a removed line)" else "" });
            const code = std.mem.trim(u8, cm.code, " \t");
            if (code.len > 0) try w.print("> {s}\n", .{code});
            try w.print("{s}\n", .{cm.text});
        }
        return try out.toOwnedSlice();
    }

    /// The comments are sent: they go.
    pub fn clear(r: *Review, gpa: std.mem.Allocator) void {
        for (r.comments.items) |cm| cm.deinit(gpa);
        r.comments.clearRetainingCapacity();
    }
};

test "comments on lines, as the message the agent reads" {
    const gpa = std.testing.allocator;
    var r: Review = .{};
    defer r.deinit(gpa);
    r.start(gpa, "src/a.zig", .{ .kind = .added, .new = 42, .text = "    const x = foo();" });
    r.box.?.text.setText("rename x");
    r.add(gpa);
    // An empty box keeps nothing.
    r.start(gpa, "src/a.zig", .{ .kind = .context, .old = 3, .new = 3, .text = "a" });
    r.add(gpa);
    r.start(gpa, "b.zig", .{ .kind = .removed, .old = 7, .text = "old()" });
    r.box.?.text.setText("why remove this?");
    r.add(gpa);
    try std.testing.expectEqual(@as(usize, 2), r.comments.items.len);
    try std.testing.expect(r.box == null);
    try std.testing.expect(r.marked("src/a.zig", .{ .kind = .added, .new = 42, .text = "" }));
    try std.testing.expect(!r.marked("src/a.zig", .{ .kind = .removed, .old = 42, .text = "" }));
    const m = try r.message(gpa);
    defer gpa.free(m);
    try std.testing.expectEqualStrings(
        \\Review comments on the changes:
        \\
        \\src/a.zig:42
        \\> const x = foo();
        \\rename x
        \\
        \\b.zig:7 (a removed line)
        \\> old()
        \\why remove this?
        \\
    , m);
    r.remove(gpa, 0);
    try std.testing.expectEqual(@as(usize, 1), r.comments.items.len);
}
