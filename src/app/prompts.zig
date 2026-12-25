//! Prompts kept to be used again (`Store.data.prompts`): `/slug` in the
//! composer puts one's text in the draft, to be sent as it is or changed.
const std = @import("std");
const app_mod = @import("app.zig");
const store = @import("../host/store.zig");

const App = app_mod.App;
const Prompt = store.Prompt;

/// Whether `/` offers `p` in `folder`, with the agent of the session open.
pub fn offered(a: *const App, p: Prompt, folder: []const u8) bool {
    if (p.folder.len > 0 and !std.mem.eql(u8, p.folder, folder)) return false;
    if (p.agent.len == 0) return true;
    return std.mem.eql(u8, p.agent, if (a.active) |s| s.agent else a.defaultAgent());
}

/// What the picker says of a prompt: the first line with words.
pub fn firstLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const x = std.mem.trim(u8, l, " \r\t");
        if (x.len > 0) return x;
    }
    return "";
}

/// A name as `/` takes it: no slash ahead, a dash for each run of spaces.
pub fn slugOf(ar: std.mem.Allocator, name: []const u8) []const u8 {
    var words = std.mem.tokenizeAny(u8, std.mem.trimStart(u8, name, "/ \t"), " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    while (words.next()) |w| {
        if (out.items.len > 0) out.append(ar, '-') catch return "";
        out.appendSlice(ar, w) catch return "";
    }
    return out.items;
}

/// Keeps `p` in place of prompt `i`, or as a new one when `i` is past the
/// last. Says why not, when it is not kept.
pub fn save(a: *App, i: usize, p: Prompt) ?[]const u8 {
    if (p.slug.len == 0) return "Give the prompt a name to type after /.";
    if (std.mem.trim(u8, p.text, " \r\n\t").len == 0) return "Write what the prompt says.";
    const st = &a.store;
    for (st.data.prompts, 0..) |x, j| {
        if (j != i and std.ascii.eqlIgnoreCase(x.slug, p.slug) and std.mem.eql(u8, x.folder, p.folder) and std.mem.eql(u8, x.agent, p.agent))
            return "There is a prompt of that name already.";
    }
    const own: Prompt = .{ .slug = st.dupe(p.slug), .text = st.dupe(p.text), .folder = st.dupe(p.folder), .agent = st.dupe(p.agent) };
    var list: std.ArrayList(Prompt) = .empty;
    list.appendSlice(st.a(), st.data.prompts) catch return "Out of memory.";
    if (i < list.items.len) list.items[i] = own else list.append(st.a(), own) catch return "Out of memory.";
    st.data.prompts = list.items;
    st.save();
    return null;
}

pub fn remove(a: *App, i: usize) void {
    var list: std.ArrayList(Prompt) = .empty;
    for (a.store.data.prompts, 0..) |x, j| if (j != i) list.append(a.store.a(), x) catch return;
    a.store.data.prompts = list.items;
    a.store.save();
}

test "a name as / takes it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("review-this-PR", slugOf(arena.allocator(), " /review this  PR "));
    try std.testing.expectEqualStrings("", slugOf(arena.allocator(), " / "));
    try std.testing.expectEqualStrings("b", firstLine("\n  \n b \nc"));
}
