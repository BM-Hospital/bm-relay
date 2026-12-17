//! The folder's branch, and switching it: a button with the branch's name
//! (cut in its middle when long) whose menu lists the local branches, the
//! one last committed to first, then the remotes' branches none of them
//! has (others' work, as last fetched). ↻ fetches the remotes; a remote's
//! branch chosen is tracked by a local one of its name. A local branch's
//! ✕ deletes it, as git would (`git branch -d`): one whose commits are
//! merged nowhere is asked about first. Git runs off the main thread; what
//! it refuses, its words say why.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app_mod = @import("../app/app.zig");
const state = @import("../app/state.zig");
const sessions = @import("../app/sessions.zig");
const format = @import("../app/format.zig");
const git = @import("../host/git.zig");
const jobs = @import("../host/jobs.zig");
const t = @import("../design/tokens.zig");
const comp = @import("../design/components.zig");

const App = app_mod.App;
const Workspace = state.Workspace;

/// Where a button is: its own menu, and how much of a name it shows.
pub const Place = struct { menu: *ui.Menu, chars: usize, height: f32 };

/// The branch button of `w`, and its menu while open.
pub fn button(a: *App, c: *ui.Context, w: *Workspace, place: Place) void {
    const name = w.branch orelse return;
    const b = ui.div(c).row().h(place.height).px(10).gap(6).itemsCenter().rounded(6).clip().control();
    if (place.menu.isOpen()) _ = b.bg(t.alpha_200) else _ = b.hover(t.alpha_200);
    comp.icon(c, "branch", .{ .size = 14, .color = t.purple_900 });
    var buf: [256]u8 = undefined;
    const shown = format.middle(&buf, name, place.chars);
    ui.text(c, shown, .{ .size = 12, .mono = true, .color = t.gray_900 });
    comp.icon(c, "chevron-down", .{ .size = 12, .color = t.gray_700 });
    b.end();
    const it = b.interaction();
    if (it.hovered) c.cursor = .hand;
    if (!place.menu.isOpen()) ui.tooltip(c, it, if (shown.len != name.len) c.print("{s} · Switch branch", .{name}) else "Switch branch");
    const m = ui.buttonMenu(c, place.menu, it) orelse return forget(a);
    defer m.end();
    if (a.branch_list == null) a.branch_list = git.branches(a.gpa, a.io, w.path);
    if (a.branch_remote == null) a.branch_remote = git.remoteBranches(a.gpa, a.io, w.path, a.branch_list.?);
    const busy = running(w);
    header(a, c, w);
    if (busy) _ = m.item("A turn is running in this folder", .{ .disabled = true, .icon = "alert" });
    {
        // Every branch, however many: the list scrolls.
        const list = ui.div(c).column().wFull().minW(300).maxH(@min(440, c.size.h * 0.6)).scrollY();
        defer list.end();
        for (a.branch_list.?) |br| {
            const here = std.mem.eql(u8, br, name);
            switch (row(c, br, .{ .here = here, .busy = busy, .deletable = !here })) {
                .pick => if (!here) {
                    place.menu.close();
                    switchTo(a, w, br);
                },
                .delete => deleteBranch(a, w, br, false),
                .none => {},
            }
        }
        const remote = a.branch_remote.?;
        if (remote.len > 0) {
            const l = ui.div(c).row().wFull().px(8).pt(8).pb(4);
            ui.text(c, "On the remote", .{ .size = 11, .weight = .medium, .color = t.gray_700 });
            l.end();
        }
        for (remote) |ref| switch (row(c, ref, .{ .remote = true, .busy = busy })) {
            .pick => {
                place.menu.close();
                trackRemote(a, w, ref);
            },
            else => {},
        };
    }
    m.separator();
    if (m.item("Copy branch name", .{ .icon = "copy" })) {
        myzig.clipboard.writeText(name);
        a.copiedToast("Copied the branch name");
    }
}

/// "Branches", and ↻ to fetch what others pushed (a spinner while it does).
fn header(a: *App, c: *ui.Context, w: *Workspace) void {
    const h = ui.div(c).row().wFull().h(28).pl(8).pr(2).itemsCenter().justifyBetween();
    defer h.end();
    ui.text(c, "Branches", .{ .size = 11, .weight = .medium, .color = t.gray_700 });
    if (a.branch_fetching != null) {
        const s = ui.div(c).w(24).h(24).center();
        comp.spinnerIn(c, 13, t.gray_900);
        s.end();
        return;
    }
    const b = ui.div(c).w(24).h(24).center().rounded(5).hover(t.alpha_200).control();
    const hot = b.hovered();
    comp.icon(c, "refresh", .{ .size = 14, .color = if (hot) t.gray_1000 else t.gray_900 });
    b.end();
    ui.tooltip(c, b.interaction(), "Fetch the branches others pushed");
    if (hot) c.cursor = .hand;
    if (comp.press(b)) fetch(a, w);
}

const RowOptions = struct { here: bool = false, remote: bool = false, busy: bool = false, deletable: bool = false };
const Pick = enum { none, pick, delete };

/// A branch in the list: a check by the current one, a cloud by a remote's;
/// hovered, a local one shows its red ✕.
fn row(c: *ui.Context, ref: []const u8, o: RowOptions) Pick {
    c.keyed(ref);
    const r = ui.div(c).row().wFull().h(28).pl(8).pr(4).gap(8).itemsCenter().rounded(5).control();
    const hot = r.hovered();
    if (hot and !o.busy) _ = r.bg(c.theme.surface_hover);
    if (o.busy) _ = r.opacity(0.4);
    {
        const mark = ui.div(c).w(14).center();
        if (o.here) comp.icon(c, "check", .{ .size = 12, .color = t.gray_1000 });
        if (o.remote) comp.icon(c, "cloud", .{ .size = 13, .color = t.gray_700 });
        mark.end();
    }
    var lbuf: [256]u8 = undefined;
    comp.fitted(c, format.middle(&lbuf, if (o.remote) git.remoteName(ref) else ref, 60), .{ .size = 13, .color = if (o.remote) t.gray_900 else t.gray_1000 }, .middle);
    if (o.remote) ui.text(c, ref[0 .. ref.len - git.remoteName(ref).len - 1], .{ .size = 11, .mono = true, .color = t.gray_700 });
    var del = false;
    // Its room kept, so the names do not move as the pointer does.
    const x = ui.div(c).w(22).h(22).center().rounded(5);
    const shows_x = o.deletable and hot;
    if (shows_x) {
        _ = x.control().hover(t.red_700.alpha(0.18));
        comp.icon(c, "x", .{ .size = 13, .color = t.red_900 });
    }
    x.end();
    if (shows_x) {
        ui.tooltip(c, x.interaction(), "Delete branch");
        del = comp.press(x);
    }
    r.end();
    if (hot) c.cursor = .hand;
    if (del) return .delete;
    if (!o.busy and comp.press(r)) return .pick;
    return .none;
}

/// The lists are read again each time a menu opens: branches come and go.
fn forget(a: *App) void {
    if (a.menus.branch.isOpen() or a.menus.branch_composer.isOpen()) return;
    reread(a);
}

/// The lists, read again as the menu is next drawn.
fn reread(a: *App) void {
    if (a.branch_list) |l| git.freeList(a.gpa, l);
    if (a.branch_remote) |l| git.freeList(a.gpa, l);
    a.branch_list = null;
    a.branch_remote = null;
}

fn running(w: *const Workspace) bool {
    for (w.sessions.items) |s| if (s.thread.running()) return true;
    return false;
}

const Kind = enum { switch_to, track, delete, force_delete, fetch };

const Job = struct {
    a: *App,
    kind: Kind,
    path: []u8,
    name: []u8,
    out: git.Out = .{ .err = "" },

    fn work(j: *Job) void {
        const gpa = j.a.gpa;
        const io = j.a.io;
        j.out = switch (j.kind) {
            .switch_to => git.switchTo(gpa, io, j.path, j.name),
            .track => git.track(gpa, io, j.path, j.name),
            .delete => git.deleteBranch(gpa, io, j.path, j.name, false),
            .force_delete => git.deleteBranch(gpa, io, j.path, j.name, true),
            .fetch => git.fetch(gpa, io, j.path),
        };
    }

    fn done(j: *Job) void {
        const a = j.a;
        defer {
            switch (j.out) {
                .ok => |s| a.gpa.free(s),
                .err => |e| if (e.len > 0) a.gpa.free(e),
            }
            a.gpa.free(j.path);
            a.gpa.free(j.name);
            a.gpa.destroy(j);
        }
        if (j.kind == .fetch) if (a.branch_fetching) |p| {
            a.gpa.free(p);
            a.branch_fetching = null;
        };
        reread(a);
        switch (j.out) {
            .ok => switch (j.kind) {
                .switch_to => a.toast(a.print("On {s}", .{j.name})),
                .track => a.toast(a.print("On {s}", .{git.remoteName(j.name)})),
                .delete, .force_delete => a.toast(a.print("Deleted {s}", .{j.name})),
                .fetch => a.toast("Fetched the remotes' branches"),
            },
            .err => |e| if (j.kind == .delete and git.unmerged(e)) {
                // Its commits would go with it: asked first.
                if (a.branch_doomed) |d| for (d) |x| a.gpa.free(x);
                a.branch_doomed = .{ a.gpa.dupe(u8, j.path) catch return, a.gpa.dupe(u8, j.name) catch return };
                @import("dialogs.zig").ask(a, .delete_branch);
            } else a.failToast(firstLines(a, e)),
        }
        if (j.kind == .switch_to or j.kind == .track) {
            for (a.workspaces.items) |w| if (std.mem.eql(u8, w.path, j.path)) sessions.refreshFolder(a, w);
            if (a.changes != null) @import("changes.zig").refresh(a);
        }
        a.redraw();
    }
};

/// The first lines of what git said: why it would not switch.
fn firstLines(a: *App, text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    const t0 = if (std.mem.startsWith(u8, trimmed, "error: ")) trimmed["error: ".len..] else trimmed;
    var end: usize = t0.len;
    var n: usize = 0;
    for (t0, 0..) |ch, i| if (ch == '\n') {
        n += 1;
        if (n == 3) {
            end = i;
            break;
        }
    };
    return a.print("{s}", .{t0[0..@min(end, 300)]});
}

fn spawn(a: *App, kind: Kind, path: []const u8, name: []const u8) void {
    const j = a.gpa.create(Job) catch return;
    j.* = .{
        .a = a,
        .kind = kind,
        .path = a.gpa.dupe(u8, path) catch return a.gpa.destroy(j),
        .name = a.gpa.dupe(u8, name) catch {
            a.gpa.free(j.path);
            return a.gpa.destroy(j);
        },
    };
    jobs.spawn(Job, j, Job.work, Job.done);
}

pub fn switchTo(a: *App, w: *Workspace, name: []const u8) void {
    if (running(w)) return a.failToast("A turn is running in this folder: switch when it ends.");
    spawn(a, .switch_to, w.path, name);
}

/// Onto a remote's branch ("origin/fix"): a local one tracking it.
pub fn trackRemote(a: *App, w: *Workspace, ref: []const u8) void {
    if (running(w)) return a.failToast("A turn is running in this folder: switch when it ends.");
    spawn(a, .track, w.path, ref);
}

/// Deletes local branch `name` as git would; `force` past unmerged commits.
pub fn deleteBranch(a: *App, w: *Workspace, name: []const u8, force: bool) void {
    spawn(a, if (force) .force_delete else .delete, w.path, name);
}

/// The branch the dialog asked about, deleted though unmerged.
pub fn deleteDoomed(a: *App) void {
    const d = a.branch_doomed orelse return;
    defer {
        for (d) |x| a.gpa.free(x);
        a.branch_doomed = null;
    }
    spawn(a, .force_delete, d[0], d[1]);
}

/// Fetches `w`'s remotes, once at a time.
pub fn fetch(a: *App, w: *Workspace) void {
    if (a.branch_fetching != null) return;
    a.branch_fetching = a.gpa.dupe(u8, w.path) catch return;
    spawn(a, .fetch, w.path, "");
}

test {
    std.testing.refAllDecls(@This());
}
