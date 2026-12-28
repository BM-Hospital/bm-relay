//! The terminals: the user's shell in a folder, shown in the panel under
//! the others, in tabs. myzig's terminal plugin runs them (Ghostty's
//! emulator, libghostty-vt, loaded at run time; a PTY, ConPTY on Windows):
//! the program's output is read and parsed on threads of its own, and the
//! window hears of it once per batch. A terminal keeps running while the
//! panel is hidden; closing its tab ends it.
const std = @import("std");
const builtin = @import("builtin");
const terminal = @import("terminal");
const app_mod = @import("app.zig");
const jobs = @import("../host/jobs.zig");
pub const agent_terms = @import("agent_terms.zig");
const shells = @import("shells.zig");
const Job = if (builtin.os.tag == .windows) @import("../host/shell_job.zig").Job else void;

const App = app_mod.App;

/// One terminal: its program, and the folder it started in.
pub const Term = struct {
    term: *terminal.Terminal,
    /// The folder it started in (its workspace's), and that folder's name.
    dir: []u8,
    folder: []u8,
    exited: bool = false,
    /// Its title, as the program last set it (OSC 0, 2); empty for none.
    title: []u8 = &.{},
    /// An agent's command (ACP `terminal/create`): what it asked and is
    /// owed. Its tab shows only once the user opens it (`agent_terms.show`).
    agent: ?*agent_terms.Agent = null,
    /// Its program and arguments, kept until the program starts.
    argv: ?std.heap.ArenaAllocator = null,
    /// Its shell with all it starts (Windows).
    job: ?Job = null,

    pub fn destroy(x: *Term, gpa: std.mem.Allocator) void {
        // On Windows closing the console asks the shell to end, and one still
        // starting misses it: `destroy` then waited for it for ever, and the
        // window with it. Ended first, there is nothing to miss.
        if (builtin.os.tag == .windows) {
            x.term.kill();
            // Git's bash.exe started the one that is on the console.
            if (x.job) |j| j.end(x.term.io);
        }
        x.term.destroy();
        if (x.argv) |*m| m.deinit();
        if (x.agent) |g| g.destroy(gpa);
        gpa.free(x.dir);
        gpa.free(x.folder);
        gpa.free(x.title);
        gpa.destroy(x);
    }

    /// Its program may just have started: from then on, what it starts is
    /// known, to be ended with it.
    pub fn hold(x: *Term) void {
        if (builtin.os.tag != .windows or x.job != null) return;
        if (x.term.pty) |*p| x.job = Job.hold(p.process, p.pid);
    }

    /// What its tab says: its title, else its folder.
    pub fn label(x: *const Term) []const u8 {
        return if (x.title.len > 0) x.title else x.folder;
    }
};

/// Whether Ghostty's library was found, and getting it if not.
pub const Library = enum { unknown, ready, missing, downloading, failed };

pub const State = struct {
    list: std.ArrayList(*Term) = .empty,
    /// Agents' commands that no tab shows: run, read and ended at their
    /// agent's asking, their output shown in the call's card.
    agents: std.ArrayList(*Term) = .empty,
    active: usize = 0,
    /// The panel shows.
    open: bool = false,
    /// Its height, dragged by its top edge.
    height: f32 = 300,
    library: Library = .unknown,
    /// The terminal shown takes the keyboard in the next frame.
    focus_next: bool = false,
    /// Why the last terminal could not start.
    err: ?[]const u8 = null,
    /// The shells installed, looked for once (`shells.found`).
    shells: ?shells.Found = null,

    pub fn current(s: *State) ?*Term {
        if (s.active >= s.list.items.len) return null;
        return s.list.items[s.active];
    }

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        for (s.list.items) |x| x.destroy(gpa);
        s.list.deinit(gpa);
        for (s.agents.items) |x| x.destroy(gpa);
        s.agents.deinit(gpa);
        if (s.shells) |*f| f.deinit(gpa);
        s.* = .{};
    }
};

/// In dark, the terminal's ground is the panels' (#141415); in light, white.
pub const dark_theme: terminal.Theme = blk: {
    var th = terminal.Theme.dark;
    th.background = 0x141415;
    th.foreground = 0xededed;
    break :blk th;
};
pub const light_theme: terminal.Theme = blk: {
    var th = terminal.Theme.light;
    th.background = 0xffffff;
    th.foreground = 0x171717;
    break :blk th;
};

/// Shows the panel, with a terminal in the folder if none runs; or hides it.
pub fn toggle(a: *App) void {
    const s = &a.terms;
    if (s.open) {
        s.open = false;
    } else {
        s.open = true;
        if (s.list.items.len == 0) newTerminal(a) else s.focus_next = true;
    }
    a.redraw();
}

/// A new terminal in the folder shown, the user's shell in it.
pub fn newTerminal(a: *App) void {
    const w = a.workspace() orelse return a.toast("Open a folder first");
    newIn(a, w.path, w.name);
}

/// A new terminal in `dir`, shown in the panel.
pub fn newIn(a: *App, dir: []const u8, name: []const u8) void {
    const s = &a.terms;
    s.open = true;
    s.err = null;
    // Kept as the terminal's own: its program starts at the first frame
    // that sizes it, and reads the folder then.
    const own_dir = a.gpa.dupe(u8, dir) catch return;
    const own_name = a.gpa.dupe(u8, name) catch {
        a.gpa.free(own_dir);
        return;
    };
    // The shell chosen in Settings → Terminal (Git Bash first on Windows).
    var argv_mem: std.heap.ArenaAllocator = .init(a.gpa);
    const argv = shells.interactive(a, argv_mem.allocator());
    const term = terminal.Terminal.create(a.gpa, a.io, .{
        .command = argv,
        .dir = own_dir,
        .theme = light_theme,
        .dark_theme = dark_theme,
        .font_size = 13,
        .on_event = .{ .ctx = a, .func = onEvent },
    }) catch |err| {
        argv_mem.deinit();
        a.gpa.free(own_dir);
        a.gpa.free(own_name);
        s.library = if (err == error.GhosttyMissing) .missing else .failed;
        if (err != error.GhosttyMissing) s.err = @errorName(err);
        a.redraw();
        return;
    };
    s.library = .ready;
    const x = a.gpa.create(Term) catch {
        term.destroy();
        argv_mem.deinit();
        a.gpa.free(own_dir);
        a.gpa.free(own_name);
        return;
    };
    x.* = .{ .term = term, .dir = own_dir, .folder = own_name, .argv = argv_mem };
    s.list.append(a.gpa, x) catch return x.destroy(a.gpa);
    s.active = s.list.items.len - 1;
    s.focus_next = true;
    a.redraw();
}

/// Ends terminal `i`'s program and closes its tab. The panel hides with
/// the last.
pub fn close(a: *App, i: usize) void {
    const s = &a.terms;
    if (i >= s.list.items.len) return;
    s.list.orderedRemove(i).destroy(a.gpa);
    if (s.active >= s.list.items.len and s.active > 0) s.active -= 1;
    if (s.list.items.len == 0) s.open = false else s.focus_next = true;
    a.redraw();
}

pub fn select(a: *App, i: usize) void {
    const s = &a.terms;
    if (i >= s.list.items.len) return;
    s.active = i;
    s.focus_next = true;
    a.redraw();
}

/// The terminal shown has the keyboard: the app's shortcuts let Ctrl's
/// keys through to it (Ctrl+K, Ctrl+N… are the shell's), but on macOS,
/// where they are Command's.
pub fn typing(a: *const App) bool {
    if (builtin.os.tag == .macos) return false;
    const s = &a.terms;
    if (!s.open or s.active >= s.list.items.len) return false;
    return s.list.items[s.active].term.view_state.focused;
}

fn indexOf(a: *App, t: *terminal.Terminal) ?usize {
    for (a.terms.list.items, 0..) |x, i| if (x.term == t) return i;
    return null;
}

/// A terminal's events, on the main thread. Output redraws only while it
/// shows: a terminal hidden or in another tab draws nothing.
pub fn onEvent(ctx: ?*anyopaque, t: *terminal.Terminal, ev: terminal.Event) void {
    const a: *App = @ptrCast(@alignCast(ctx.?));
    const i = indexOf(a, t) orelse {
        // An agent's command no tab shows: its card shows what it prints.
        for (a.terms.agents.items) |x| if (x.term == t) {
            if (ev == .exit) x.exited = true;
            agent_terms.onEvent(a, x, ev);
        };
        return;
    };
    const x = a.terms.list.items[i];
    const shown = a.terms.open and a.terms.active == i;
    if (x.agent != null) agent_terms.onEvent(a, x, ev);
    switch (ev) {
        .output => if (shown) a.redraw(),
        .title => {
            const title = t.title(a.gpa) catch return;
            a.gpa.free(x.title);
            x.title = title;
            if (a.terms.open) a.redraw();
        },
        .bell, .notify => {},
        .exit => {
            x.exited = true;
            if (a.terms.open) a.redraw();
        },
    }
}

// ---------------------------------------------------------------------------
// Ghostty's library, downloaded once into the user's cache.

const Fetch = struct {
    a: *App,
    ok: bool = false,
};

/// Downloads libghostty-vt (and ConPTY on Windows) from mygo's releases,
/// checked against their SHA-256, then opens a terminal.
pub fn download(a: *App) void {
    const s = &a.terms;
    if (s.library == .downloading) return;
    s.library = .downloading;
    s.err = null;
    const job = a.gpa.create(Fetch) catch return;
    job.* = .{ .a = a };
    jobs.spawn(Fetch, job, fetchWork, fetchDone);
    a.redraw();
}

fn fetchWork(job: *Fetch) void {
    terminal.download.fetchAll(job.a.gpa, job.a.io) catch return;
    job.ok = true;
}

fn fetchDone(job: *Fetch) void {
    const a = job.a;
    defer a.gpa.destroy(job);
    if (!job.ok) {
        a.terms.library = .failed;
        a.terms.err = "The download failed. Check the connection and try again.";
        return a.redraw();
    }
    a.terms.library = .unknown;
    if (a.terms.list.items.len == 0) newTerminal(a);
    a.redraw();
}
