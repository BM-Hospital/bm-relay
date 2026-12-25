//! The composer's draft: images and files attached to it (chosen, pasted
//! or dropped), and the `@` and `/` pickers that complete files, skills
//! and the agent's own commands.
const std = @import("std");
const myzig = @import("myzig");
const app_mod = @import("app.zig");
const state = @import("state.zig");
const pickers = @import("../host/pickers.zig");
const prompts = @import("prompts.zig");

const App = app_mod.App;

/// The draft's text, in `gpa`'s memory.
pub fn text(a: *App) []u8 {
    return a.composer.text(a.gpa);
}

/// Replaces the draft as an edit (undo takes it back), the caret at its
/// end. An edit, not a new document: the text area's view follows edits.
pub fn setText(a: *App, t: []const u8) void {
    a.composer.setText(t);
    updatePicker(a);
}

pub fn clear(a: *App) void {
    a.composer.setText("");
    a.picker = null;
}

fn count(a: *App, files: bool) usize {
    var n: usize = 0;
    for (a.attachments.items) |at| {
        if (at.isFile() == files) n += 1;
    }
    return n;
}

pub fn attachImage(a: *App, mime: []const u8, bytes: []const u8, name: []const u8) bool {
    if (count(a, false) >= state.max_images) {
        refuse(a, a.print("A prompt carries at most {d} images.", .{state.max_images}));
        return false;
    }
    if (bytes.len > state.max_image_bytes) {
        refuse(a, "That image is larger than 3.75 MiB, the most an agent takes.");
        return false;
    }
    a.attachments.append(a.gpa, .{
        .mime = mime,
        .bytes = a.gpa.dupe(u8, bytes) catch return false,
        .name = a.gpa.dupe(u8, name) catch return false,
    }) catch return false;
    a.redraw();
    return true;
}

fn refuse(a: *App, why: []const u8) void {
    if (a.active) |s| s.setError(why) else a.failToast(why);
}

pub fn removeAttachment(a: *App, i: usize) void {
    if (i >= a.attachments.items.len) return;
    a.attachments.orderedRemove(i).deinit(a.gpa);
}

/// The image on the clipboard, if any: true when one was attached.
pub fn pasteImage(a: *App) bool {
    const png = (myzig.clipboard.readImage(a.gpa) catch null) orelse return false;
    defer a.gpa.free(png);
    return attachImage(a, "image/png", png, "Pasted image");
}

/// The files on the clipboard (copied in Explorer or Finder), attached:
/// true when there were some.
pub fn pasteFiles(a: *App) bool {
    const paths = (myzig.clipboard.readFiles(a.gpa) catch null) orelse return false;
    defer {
        for (paths) |p| a.gpa.free(p);
        a.gpa.free(paths);
    }
    if (paths.len == 0) return false;
    _ = attachFiles(a, paths);
    return true;
}

pub fn mimeOf(path: []const u8) ?[]const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    return null;
}

/// Attaches the file at `path` for the agent to read: a link to it, not
/// its bytes. False when no more can go.
pub fn attachFile(a: *App, path: []const u8, size: u64) bool {
    for (a.attachments.items) |at| if (std.mem.eql(u8, at.path, path)) return true;
    if (count(a, true) >= state.max_files) {
        refuse(a, a.print("A prompt carries at most {d} files.", .{state.max_files}));
        return false;
    }
    const name = a.gpa.dupe(u8, std.fs.path.basename(path)) catch return false;
    const owned = a.gpa.dupe(u8, path) catch {
        a.gpa.free(name);
        return false;
    };
    a.attachments.append(a.gpa, .{ .mime = "", .bytes = &.{}, .name = name, .path = owned, .size = size }) catch {
        a.gpa.free(name);
        a.gpa.free(owned);
        return false;
    };
    a.redraw();
    return true;
}

/// Attaches files by path, chosen or dropped: an image as itself (the
/// agent sees it), another file as a link the agent reads. Folders are
/// left out; how many went is the result.
pub fn attachFiles(a: *App, paths: []const []const u8) usize {
    var n: usize = 0;
    var folders: usize = 0;
    for (paths) |p| {
        const st = std.Io.Dir.cwd().statFile(a.io, p, .{}) catch continue;
        if (st.kind == .directory) {
            folders += 1;
            continue;
        }
        if (mimeOf(p)) |mime| if (st.size <= state.max_image_bytes) {
            const bytes = std.Io.Dir.cwd().readFileAlloc(a.io, p, a.gpa, .limited(state.max_image_bytes + 1)) catch continue;
            defer a.gpa.free(bytes);
            if (!attachImage(a, mime, bytes, std.fs.path.basename(p))) break;
            n += 1;
            continue;
        };
        if (!attachFile(a, p, st.size)) break;
        n += 1;
    }
    if (folders > 0 and n == 0) refuse(a, "Folders are not attached: mention one with @, or open it from Add folder.");
    return n;
}

/// Asks for files, any and several, and attaches them.
pub fn chooseFiles(a: *App) void {
    const paths = (myzig.dialog.open(a.gpa, .{ .title = "Attach files", .button = "Attach", .multiple = true }) catch null) orelse return;
    defer myzig.dialog.freePaths(a.gpa, paths);
    _ = attachFiles(a, paths);
}

/// A file's path as a `file://` URI: forward slashes, a drive letter
/// after a third slash, and what a URI can't hold escaped.
pub fn fileUri(ar: std.mem.Allocator, path: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(ar, "file://") catch return "";
    if (path.len > 0 and path[0] != '/' and path[0] != '\\') out.append(ar, '/') catch {};
    for (path) |ch| {
        const keep = std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~/:", ch) != null;
        if (ch == '\\') {
            out.append(ar, '/') catch {};
        } else if (keep) {
            out.append(ar, ch) catch {};
        } else {
            out.print(ar, "%{X:0>2}", .{ch}) catch {};
        }
    }
    return out.items;
}

test "a path as a file URI" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try std.testing.expectEqualStrings("file:///D:/BM/my%20notes/a.txt", fileUri(ar, "D:\\BM\\my notes\\a.txt"));
    try std.testing.expectEqualStrings("file:///home/x/%C3%A9.md", fileUri(ar, "/home/x/\xc3\xa9.md"));
}

// ---------------------------------------------------------------------------
// Pickers.

pub const Item = struct {
    title: []const u8,
    detail: []const u8,
    insert: []const u8,
    /// Where a `/` item comes from (null for a file).
    origin: ?pickers.Origin = null,
    /// A command file, not a skill.
    command: bool = false,
    /// Its file on disk, when it has one.
    path: []const u8 = "",
};

/// What a `/` item is, as the picker labels it: "Project skill", "Global
/// command", or the agent's name for its own.
pub fn originLabel(a: *const App, it: Item) []const u8 {
    const o = it.origin orelse return "";
    return switch (o) {
        .project => if (it.command) "Project command" else "Project skill",
        .global => if (it.command) "Global command" else "Global skill",
        .agent => if (a.active) |s| a.agentName(s.agent) else "Agent",
        .saved => "Saved prompt",
    };
}

/// The skill on disk named `name`, else the command file.
fn onDisk(list: []const pickers.Skill, name: []const u8) ?pickers.Skill {
    var file: ?pickers.Skill = null;
    for (list) |sk| if (std.mem.eql(u8, sk.name, name)) {
        if (!sk.command) return sk;
        file = file orelse sk;
    };
    return file;
}

/// What the picker lists now, in `ar`'s memory.
pub fn items(a: *App, ar: std.mem.Allocator) []Item {
    const p = a.picker orelse return &.{};
    const ws = a.workspace() orelse return &.{};
    var out: std.ArrayList(Item) = .empty;
    if (p.kind == '/') {
        // The agent's commands, each labelled by the skill or command file
        // of its name on disk (it lists those too), then the skills on disk
        // it does not list. A command file it does not list, it would not run.
        var all: std.ArrayList(Item) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        if (a.active) |s| for (s.thread.commands) |cm| {
            var it: Item = .{ .title = cm.name, .detail = cm.description, .insert = "", .origin = .agent };
            if (onDisk(ws.skills, cm.name)) |sk| {
                it.origin = pickers.originOf(sk.path, ws.path);
                it.command = sk.command;
                it.path = sk.path;
            }
            all.append(ar, it) catch {};
            names.append(ar, cm.name) catch {};
        };
        for (ws.skills) |sk| {
            if (sk.command) continue;
            var dup = false;
            for (names.items) |n| if (std.mem.eql(u8, n, sk.name)) {
                dup = true;
            };
            if (dup) continue;
            all.append(ar, .{ .title = sk.name, .detail = sk.description, .insert = "", .origin = pickers.originOf(sk.path, ws.path), .path = sk.path }) catch {};
            names.append(ar, sk.name) catch {};
        }
        // The prompts saved in Settings: their text goes in the draft.
        for (a.store.data.prompts) |pr| {
            if (!prompts.offered(a, pr, ws.path)) continue;
            all.append(ar, .{ .title = pr.slug, .detail = prompts.firstLine(pr.text), .insert = pr.text, .origin = .saved }) catch {};
            names.append(ar, pr.slug) catch {};
        }
        for (rankCommands(ar, names.items, all.items, p.query)) |i| {
            var it = all.items[i];
            if (it.origin != .saved) it.insert = std.fmt.allocPrint(ar, "/{s} ", .{it.title}) catch continue;
            out.append(ar, it) catch {};
        }
    } else {
        for (pickers.rank(ar, ws.files, p.query, 8)) |i| {
            const f = ws.files[i];
            const cut = std.mem.lastIndexOfScalar(u8, f, '/');
            out.append(ar, .{
                .title = if (cut) |c| f[c + 1 ..] else f,
                .detail = if (cut) |c| f[0..c] else "",
                .insert = std.fmt.allocPrint(ar, "@{s} ", .{f}) catch continue,
            }) catch {};
        }
    }
    return out.items;
}

/// The six to show: as they match, but the saved prompts first with
/// nothing typed yet, or an agent's many commands would hide them.
fn rankCommands(ar: std.mem.Allocator, names: []const []const u8, all: []const Item, query: []const u8) []usize {
    const max = 6;
    if (query.len > 0) return pickers.rank(ar, names, query, max);
    var out: std.ArrayList(usize) = .empty;
    for ([_]bool{ true, false }) |saved| for (all, 0..) |it, i| {
        if (out.items.len == max) return out.items;
        if ((it.origin == .saved) == saved) out.append(ar, i) catch {};
    };
    return out.items;
}

/// Opens, moves or closes the picker after the draft changed.
pub fn updatePicker(a: *App) void {
    const t = text(a);
    defer a.gpa.free(t);
    const old = a.picker;
    const trig = pickers.trigger(t) orelse {
        a.picker = null;
        return;
    };
    // The query is kept in the picker's own buffer: the draft changes.
    a.picker = .{ .kind = trig.kind, .query = keepQuery(a, trig.query) };
    if (old) |o| if (o.kind == trig.kind and std.mem.eql(u8, o.query, a.picker.?.query)) {
        a.picker.?.selected = o.selected;
    };
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    if (items(a, arena.allocator()).len == 0) a.picker = null;
}

var query_buf: [256]u8 = undefined;

fn keepQuery(a: *App, q: []const u8) []const u8 {
    _ = a;
    const n = @min(q.len, query_buf.len);
    @memcpy(query_buf[0..n], q[0..n]);
    return query_buf[0..n];
}

pub fn pickerStep(a: *App, step: isize) void {
    const p = &(a.picker orelse return);
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const n = items(a, arena.allocator()).len;
    if (n == 0) return;
    const cur: isize = @intCast(p.selected);
    a.picker.?.selected = @intCast(@mod(cur + step, @as(isize, @intCast(n))));
}

/// Puts the chosen item into the draft.
pub fn acceptPick(a: *App) void {
    const p = a.picker orelse return;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const list = items(a, arena.allocator());
    if (p.selected >= list.len) return;
    const insert = list[p.selected].insert;
    a.picker = null;
    if (p.kind == '/') return setText(a, insert);
    const t = text(a);
    defer a.gpa.free(t);
    const start = std.mem.lastIndexOfScalar(u8, t, '@') orelse t.len;
    const next = std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ t[0..start], insert }) catch return;
    setText(a, next);
    a.picker = null;
}

/// Starts a mention at the end of the draft.
pub fn mention(a: *App) void {
    const t = text(a);
    defer a.gpa.free(t);
    const sep: []const u8 = if (t.len == 0 or std.ascii.isWhitespace(t[t.len - 1])) "" else " ";
    const next = std.fmt.allocPrint(a.gpa, "{s}{s}@", .{ t, sep }) catch return;
    defer a.gpa.free(next);
    setText(a, next);
}

test "the / picker says where each item comes from" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const ct = @import("../views/changes_test.zig");
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "proj/.claude/skills/demo", "proj/.claude/commands", "home/.agents/skills/pdf" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.claude/skills/demo/SKILL.md", .data = "---\ndescription: A demo\n---\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.claude/commands/ship.md", .data = "---\ndescription: Ship it\n---\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.claude/commands/unlisted.md", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.agents/skills/pdf/SKILL.md", .data = "---\ndescription: PDFs\n---\n" });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", ar);
    const proj = try std.fs.path.join(ar, &.{ base, "proj" });
    const home = try std.fs.path.join(ar, &.{ base, "home" });
    const ws = a.workspace().?;
    const old_path = ws.path;
    ws.path = proj;
    defer ws.path = old_path;
    ws.skills = pickers.skills(ar, io, proj, home);
    defer ws.skills = &.{};
    try std.testing.expectEqual(@as(usize, 2), pickers.skillsOnly(ws.skills).len);
    // The agent lists a command of its own, and the command file.
    const s = state.Session.create(gpa, 1, "claude");
    defer s.destroy();
    var cmds = [_]@import("../acp/proto.zig").Command{
        .{ .name = "init", .description = "", .hint = "" },
        .{ .name = "ship", .description = "Ship it", .hint = "" },
    };
    s.thread.commands = &cmds;
    defer s.thread.commands = &.{};
    a.active = s;
    defer a.active = null;
    a.picker = .{ .kind = '/', .query = "" };
    const got = items(a, ar);
    var labels: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (got) |it| try labels.put(ar, it.title, originLabel(a, it));
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("Project skill", labels.get("demo").?);
    try std.testing.expectEqualStrings("Global skill", labels.get("pdf").?);
    try std.testing.expectEqualStrings("Project command", labels.get("ship").?);
    try std.testing.expectEqualStrings(a.agentName("claude"), labels.get("init").?);
    // A command file the agent does not list is not offered.
    try std.testing.expect(labels.get("unlisted") == null);
}
