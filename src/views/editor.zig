//! The editor panel: the folder's files as a tree, and those opened in
//! tabs, edited with syntax colors and saved. Files and folders are made,
//! renamed and deleted from the tree. How it edits (colors, wrapping,
//! line numbers, size, indentation), Settings' Editor page says.
const std = @import("std");
const ui = @import("myzig").ui;
const files = @import("../app/files.zig");
const App = @import("../app/app.zig").App;

pub const draw = @import("editor_view.zig").draw;

pub const Open = struct {
    path: []u8,
    code: ui.CodeEditor,
    /// The text's version as it was read or last saved.
    saved: u64,
    /// When the file changed on disk, as last read.
    mtime: i96,
    /// The language the editor colors in, as settings last said (none when off).
    colored: ?bool = null,

    pub fn dirty(o: *const Open) bool {
        return o.code.area.doc.version != o.saved;
    }

    pub fn name(o: *const Open) []const u8 {
        return files.base(o.path);
    }
};

/// The name being typed in the tree: of a new file or folder, or the chosen
/// item's new name.
pub const Prompt = enum { none, new_file, new_dir, rename };

pub const State = struct {
    /// The folder, as the workspace's path.
    root: []u8,
    /// Every path the tree has shown, kept once until the panel closes:
    /// the outline's open items and its choice point into it, and stay
    /// good as the folders are read again.
    pool: std.heap.ArenaAllocator,
    interned: std.StringHashMapUnmanaged(void) = .empty,
    /// Each folder read, by its path ("" for the root): the paths it
    /// holds, its folders first.
    kids: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    /// The paths read as folders.
    dirs: std.StringHashMapUnmanaged(void) = .empty,
    /// The tree: its open folders and the item chosen.
    outline: ui.OutlineState([]const u8) = .{},
    tabs: std.ArrayList(*Open) = .empty,
    active: usize = 0,
    prompt: Prompt = .none,
    name: ui.TextBuffer = .{},
    focus_name: bool = false,
    /// What went wrong last, shown above the tree until the next action.
    err: ?[]const u8 = null,
    /// When the open file was last looked at on disk (ms).
    checked: i64 = 0,

    pub fn init(gpa: std.mem.Allocator, root: []const u8) !State {
        return .{ .root = try gpa.dupe(u8, root), .pool = .init(gpa) };
    }

    pub fn deinit(e: *State, gpa: std.mem.Allocator) void {
        e.forget(gpa);
        e.kids.deinit(gpa);
        e.dirs.deinit(gpa);
        e.interned.deinit(gpa);
        e.outline.deinit(gpa);
        e.pool.deinit();
        for (e.tabs.items) |o| closeOpen(gpa, o);
        e.tabs.deinit(gpa);
        gpa.free(e.root);
    }

    /// The pool's copy of `path`.
    pub fn intern(e: *State, gpa: std.mem.Allocator, path: []const u8) []const u8 {
        if (e.interned.getKey(path)) |k| return k;
        const copy = e.pool.allocator().dupe(u8, path) catch return "";
        e.interned.put(gpa, copy, {}) catch {};
        return copy;
    }

    /// Drops what was read of the folders: read again as shown.
    pub fn forget(e: *State, gpa: std.mem.Allocator) void {
        var it = e.kids.valueIterator();
        while (it.next()) |v| gpa.free(v.*);
        e.kids.clearRetainingCapacity();
        e.dirs.clearRetainingCapacity();
    }

    /// What folder `rel` holds, read the first time it is asked for.
    pub fn children(e: *State, a: *App, rel: []const u8) []const []const u8 {
        if (e.kids.get(rel)) |k| return k;
        const key = e.intern(a.gpa, rel);
        const list = files.list(a.gpa, a.io, e.root, rel, a.store.data.editor_hidden) catch &.{};
        defer files.free(a.gpa, list);
        const paths = a.gpa.alloc([]const u8, list.len) catch return &.{};
        for (list, paths) |x, *p| {
            p.* = e.intern(a.gpa, x.path);
            if (x.dir) e.dirs.put(a.gpa, p.*, {}) catch {};
        }
        e.kids.put(a.gpa, key, paths) catch {
            a.gpa.free(paths);
            return &.{};
        };
        return paths;
    }

    pub fn isDir(e: *const State, path: []const u8) bool {
        return e.dirs.contains(path);
    }

    pub fn setOpen(e: *State, gpa: std.mem.Allocator, path: []const u8, open: bool) void {
        e.outline.setOpen(gpa, e.intern(gpa, path), open);
    }

    /// The item chosen in the tree, "" for none.
    pub fn chosen(e: *const State) []const u8 {
        return e.outline.selected orelse "";
    }

    pub fn choose(e: *State, gpa: std.mem.Allocator, path: []const u8) void {
        e.outline.selected = if (path.len == 0) null else e.intern(gpa, path);
    }

    pub fn current(e: *State) ?*Open {
        return if (e.active < e.tabs.items.len) e.tabs.items[e.active] else null;
    }

    /// Whether the chosen item is a folder (as the tree last read it).
    pub fn chosenIsDir(e: *State) bool {
        return e.isDir(e.chosen());
    }

    /// The folder a new file goes in: the chosen folder, or the chosen
    /// file's.
    pub fn target(e: *State) []const u8 {
        const c = e.chosen();
        if (c.len == 0) return "";
        return if (e.chosenIsDir()) c else files.parent(c);
    }

    pub fn anyDirty(e: *const State) bool {
        for (e.tabs.items) |o| if (o.dirty()) return true;
        return false;
    }
};

fn closeOpen(gpa: std.mem.Allocator, o: *Open) void {
    o.code.deinit();
    gpa.free(o.path);
    gpa.destroy(o);
}

/// Opens the panel on the folder, or closes it; the changes panel gives
/// way to it.
pub fn toggle(a: *App) void {
    if (a.editor) |*e| {
        if (e.anyDirty()) {
            a.toast("Save or close the edited files first");
            return;
        }
        e.deinit(a.gpa);
        a.editor = null;
    } else {
        const w = a.workspace() orelse return;
        a.editor = State.init(a.gpa, w.path) catch return;
        if (a.changes != null) @import("changes.zig").toggle(a);
    }
    a.redraw();
}

pub fn close(a: *App) void {
    if (a.editor) |*e| {
        e.deinit(a.gpa);
        a.editor = null;
    }
}

/// Shows the file in a tab: its own, if open.
pub fn openFile(a: *App, path: []const u8) void {
    const e = &(a.editor orelse return);
    e.err = null;
    for (e.tabs.items, 0..) |o, i| if (std.mem.eql(u8, o.path, path)) {
        e.active = i;
        o.code.focus_next = .editor;
        return;
    };
    const bytes = files.read(a.gpa, a.io, e.root, path) catch |err| {
        e.err = files.describe(err);
        return;
    };
    defer a.gpa.free(bytes);
    const o = a.gpa.create(Open) catch return;
    o.* = .{
        .path = a.gpa.dupe(u8, path) catch return a.gpa.destroy(o),
        .code = .init(a.gpa, bytes, null),
        .saved = 0,
        .mtime = files.modified(a.io, e.root, path),
    };
    o.saved = o.code.area.doc.version;
    o.code.focus_next = .editor;
    e.tabs.append(a.gpa, o) catch return closeOpen(a.gpa, o);
    e.active = e.tabs.items.len - 1;
}

/// Writes the open file.
pub fn save(a: *App, o: *Open) void {
    const e = &(a.editor orelse return);
    const text = o.code.area.text(a.gpa);
    defer a.gpa.free(text);
    files.write(a.io, e.root, o.path, text) catch |err| {
        e.err = files.describe(err);
        return;
    };
    o.saved = o.code.area.doc.version;
    o.mtime = files.modified(a.io, e.root, o.path);
    e.err = null;
}

/// Closes tab `i`, unsaved edits and all (the view asks first).
pub fn closeTab(a: *App, i: usize) void {
    const e = &(a.editor orelse return);
    if (i >= e.tabs.items.len) return;
    closeOpen(a.gpa, e.tabs.orderedRemove(i));
    if (e.active >= e.tabs.items.len and e.active > 0) e.active -= 1;
    if (e.current()) |o| o.code.focus_next = .editor;
}

/// An open file changed on disk (an agent edited it) and has no edits of
/// its own here: it is read again. Looked at once a second.
pub fn follow(a: *App) void {
    const e = &(a.editor orelse return);
    const now = a.now();
    if (now - e.checked < 1000) return;
    e.checked = now;
    const o = e.current() orelse return;
    if (o.dirty()) return;
    const m = files.modified(a.io, e.root, o.path);
    if (m == 0 or m == o.mtime) return;
    const bytes = files.read(a.gpa, a.io, e.root, o.path) catch return;
    defer a.gpa.free(bytes);
    const caret = o.code.area.sel.caret;
    o.code.area.reset(bytes);
    o.code.area.collapse(@min(caret, o.code.area.doc.len()));
    o.saved = o.code.area.doc.version;
    o.mtime = m;
    a.redraw();
}

/// Starts typing a name: of a new file or folder, or the chosen item's.
pub fn ask(a: *App, p: Prompt) void {
    const e = &(a.editor orelse return);
    if (p == .rename and e.chosen().len == 0) return;
    e.prompt = p;
    e.name.set(if (p == .rename) files.base(e.chosen()) else "");
    e.focus_name = true;
    e.err = null;
}

/// Does what the name was typed for.
pub fn submit(a: *App) void {
    const e = &(a.editor orelse return);
    const n = std.mem.trim(u8, e.name.text(), " ");
    if (!files.validName(n)) {
        e.err = files.describe(error.BadName);
        return;
    }
    const was_chosen = e.chosen();
    const dir = if (e.prompt == .rename) files.parent(was_chosen) else e.target();
    const path = files.join(a.gpa, dir, n) catch return;
    defer a.gpa.free(path);
    const r = switch (e.prompt) {
        .none => return,
        .new_file, .new_dir => files.create(a.io, e.root, path, e.prompt == .new_dir),
        .rename => files.rename(a.io, e.root, was_chosen, path),
    };
    r catch |err| {
        e.err = files.describe(err);
        return;
    };
    if (e.prompt == .rename) movedTabs(a, was_chosen, path);
    if (dir.len > 0) e.setOpen(a.gpa, dir, true);
    const was = e.prompt;
    e.prompt = .none;
    e.forget(a.gpa);
    e.choose(a.gpa, path);
    if (was == .new_file) openFile(a, path);
}

/// Tabs of what moved follow it.
fn movedTabs(a: *App, from: []const u8, to: []const u8) void {
    const e = &a.editor.?;
    for (e.tabs.items) |o| {
        const under = std.mem.startsWith(u8, o.path, from) and (o.path.len == from.len or o.path[from.len] == '/');
        if (!under) continue;
        const p = std.mem.concat(a.gpa, u8, &.{ to, o.path[from.len..] }) catch continue;
        a.gpa.free(o.path);
        o.path = p;
        o.colored = null;
    }
}

/// Deletes the chosen item, as the dialog confirmed; its tabs close.
pub fn deleteChosen(a: *App) void {
    const e = &(a.editor orelse return);
    const doomed = e.chosen();
    if (doomed.len == 0) return;
    files.remove(a.io, e.root, doomed) catch |err| {
        e.err = files.describe(err);
        return;
    };
    var i: usize = e.tabs.items.len;
    while (i > 0) {
        i -= 1;
        const p = e.tabs.items[i].path;
        if (std.mem.startsWith(u8, p, doomed) and (p.len == doomed.len or p[doomed.len] == '/')) closeTab(a, i);
    }
    e.forget(a.gpa);
    e.choose(a.gpa, files.parent(doomed));
}

/// The folder changed under the panel: read again.
pub fn refresh(a: *App) void {
    const e = &(a.editor orelse return);
    e.forget(a.gpa);
    e.err = null;
    a.redraw();
}
