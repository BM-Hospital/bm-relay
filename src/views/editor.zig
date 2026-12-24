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
    /// Each folder read, by its path ("" for the root): what it holds.
    kids: std.StringHashMapUnmanaged([]files.Entry) = .empty,
    /// Each folder shown open in the tree, by its path.
    opened: std.StringHashMapUnmanaged(*bool) = .empty,
    /// The tree's chosen item, and our own copy of its key.
    chosen: []const u8 = "",
    chosen_own: ?[]u8 = null,
    tabs: std.ArrayList(*Open) = .empty,
    active: usize = 0,
    prompt: Prompt = .none,
    name: ui.TextBuffer = .{},
    focus_name: bool = false,
    /// What went wrong last, shown above the tree until the next action.
    err: ?[]const u8 = null,
    /// When the open file was last looked at on disk (ms).
    checked: i64 = 0,

    pub fn deinit(e: *State, gpa: std.mem.Allocator) void {
        e.forget(gpa);
        var it = e.opened.iterator();
        while (it.next()) |x| {
            gpa.free(x.key_ptr.*);
            gpa.destroy(x.value_ptr.*);
        }
        e.opened.deinit(gpa);
        e.kids.deinit(gpa);
        for (e.tabs.items) |o| closeOpen(gpa, o);
        e.tabs.deinit(gpa);
        if (e.chosen_own) |x| gpa.free(x);
        gpa.free(e.root);
    }

    /// Drops what was read of the folders: read again as shown.
    pub fn forget(e: *State, gpa: std.mem.Allocator) void {
        var it = e.kids.iterator();
        while (it.next()) |x| {
            gpa.free(x.key_ptr.*);
            files.free(gpa, x.value_ptr.*);
        }
        e.kids.clearRetainingCapacity();
    }

    /// What folder `rel` holds, read the first time it is asked for.
    pub fn children(e: *State, a: *App, rel: []const u8) []const files.Entry {
        if (e.kids.get(rel)) |k| return k;
        const list = files.list(a.gpa, a.io, e.root, rel, a.store.data.editor_hidden) catch &.{};
        const key = a.gpa.dupe(u8, rel) catch return list;
        e.kids.put(a.gpa, key, @constCast(list)) catch {
            a.gpa.free(key);
            return list;
        };
        return list;
    }

    /// The flag the tree opens and closes folder `rel` by.
    pub fn openFlag(e: *State, gpa: std.mem.Allocator, rel: []const u8) *bool {
        if (e.opened.get(rel)) |f| return f;
        const f = gpa.create(bool) catch unreachable;
        f.* = false;
        const key = gpa.dupe(u8, rel) catch unreachable;
        e.opened.put(gpa, key, f) catch unreachable;
        return f;
    }

    /// The tree chose another item: keeps a copy of its key, as the
    /// entries it points into are read again.
    pub fn keepChosen(e: *State, gpa: std.mem.Allocator) void {
        if (e.chosen_own) |own| if (own.ptr == e.chosen.ptr) return;
        const copy = gpa.dupe(u8, e.chosen) catch return;
        if (e.chosen_own) |own| gpa.free(own);
        e.chosen_own = copy;
        e.chosen = copy;
    }

    pub fn choose(e: *State, gpa: std.mem.Allocator, path: []const u8) void {
        const copy = gpa.dupe(u8, path) catch return;
        if (e.chosen_own) |own| gpa.free(own);
        e.chosen_own = copy;
        e.chosen = copy;
    }

    pub fn current(e: *State) ?*Open {
        return if (e.active < e.tabs.items.len) e.tabs.items[e.active] else null;
    }

    /// Whether the chosen item is a folder (as the tree last read it).
    pub fn chosenIsDir(e: *State) bool {
        if (e.chosen.len == 0) return false;
        const kids = e.kids.get(files.parent(e.chosen)) orelse return false;
        for (kids) |k| if (std.mem.eql(u8, k.path, e.chosen)) return k.dir;
        return false;
    }

    /// The folder a new file goes in: the chosen folder, or the chosen
    /// file's.
    pub fn target(e: *State) []const u8 {
        if (e.chosen.len == 0) return "";
        return if (e.chosenIsDir()) e.chosen else files.parent(e.chosen);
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
        a.editor = .{ .root = a.gpa.dupe(u8, w.path) catch return };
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
    if (p == .rename and e.chosen.len == 0) return;
    e.prompt = p;
    e.name.set(if (p == .rename) files.base(e.chosen) else "");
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
    const dir = if (e.prompt == .rename) files.parent(e.chosen) else e.target();
    const path = files.join(a.gpa, dir, n) catch return;
    defer a.gpa.free(path);
    const r = switch (e.prompt) {
        .none => return,
        .new_file, .new_dir => files.create(a.io, e.root, path, e.prompt == .new_dir),
        .rename => files.rename(a.io, e.root, e.chosen, path),
    };
    r catch |err| {
        e.err = files.describe(err);
        return;
    };
    if (e.prompt == .rename) movedTabs(a, e.chosen, path);
    if (dir.len > 0) e.openFlag(a.gpa, dir).* = true;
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
    if (e.chosen.len == 0) return;
    files.remove(a.io, e.root, e.chosen) catch |err| {
        e.err = files.describe(err);
        return;
    };
    var i: usize = e.tabs.items.len;
    while (i > 0) {
        i -= 1;
        const p = e.tabs.items[i].path;
        if (std.mem.startsWith(u8, p, e.chosen) and (p.len == e.chosen.len or p[e.chosen.len] == '/')) closeTab(a, i);
    }
    const up = a.gpa.dupe(u8, files.parent(e.chosen)) catch return;
    defer a.gpa.free(up);
    e.forget(a.gpa);
    e.choose(a.gpa, up);
}

/// The folder changed under the panel: read again.
pub fn refresh(a: *App) void {
    const e = &(a.editor orelse return);
    e.forget(a.gpa);
    e.err = null;
    a.redraw();
}
