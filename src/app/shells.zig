//! The shell the terminals run, and agents' command lines with it: the
//! one chosen in Settings → Terminal, else the first found of, on Windows,
//! Git Bash, PowerShell 7, Windows PowerShell and Command Prompt; elsewhere
//! the user's `$SHELL`. What is installed is looked for once (a few files
//! checked), then kept.
const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("app.zig");
const agent_check = @import("../host/agent_check.zig");

const App = app_mod.App;
const windows = builtin.os.tag == .windows;

pub const Kind = enum { git_bash, pwsh, powershell, cmd, wsl, bash, zsh, fish, sh };

pub const Choice = struct { kind: Kind, id: []const u8, name: []const u8 };

/// What Settings offers, in the order "Auto" tries them.
pub const choices: []const Choice = if (windows) &.{
    .{ .kind = .git_bash, .id = "git-bash", .name = "Git Bash" },
    .{ .kind = .pwsh, .id = "pwsh", .name = "PowerShell 7" },
    .{ .kind = .powershell, .id = "powershell", .name = "Windows PowerShell" },
    .{ .kind = .cmd, .id = "cmd", .name = "Command Prompt" },
    .{ .kind = .wsl, .id = "wsl", .name = "WSL" },
} else &.{
    .{ .kind = .bash, .id = "bash", .name = "bash" },
    .{ .kind = .zsh, .id = "zsh", .name = "zsh" },
    .{ .kind = .fish, .id = "fish", .name = "fish" },
    .{ .kind = .sh, .id = "sh", .name = "sh" },
};

/// Where each choice's program is, once looked for.
pub const Found = struct {
    paths: [choices.len]?[]u8 = @splat(null),

    pub fn deinit(f: *Found, gpa: std.mem.Allocator) void {
        for (f.paths) |p| if (p) |x| gpa.free(x);
        f.* = .{};
    }
};

/// The programs found, looked for the first time asked.
pub fn found(a: *App) *Found {
    if (a.terms.shells) |*f| return f;
    a.terms.shells = .{};
    const f = &a.terms.shells.?;
    var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    for (choices, 0..) |ch, i| {
        const p = locate(a, ar, ch.kind) orelse continue;
        f.paths[i] = a.gpa.dupe(u8, p) catch null;
    }
    return f;
}

/// Where choice `id`'s program is; null when it is not installed.
pub fn pathOf(a: *App, id: []const u8) ?[]const u8 {
    for (choices, 0..) |ch, i| if (std.mem.eql(u8, ch.id, id)) return found(a).paths[i];
    return null;
}

/// The shell used: the one chosen, while it is installed, else the first
/// found; null on Linux and macOS when none is chosen (the user's $SHELL).
pub fn current(a: *App) ?struct { choice: Choice, path: []const u8 } {
    const want = a.store.data.shell;
    const f = found(a);
    if (want.len > 0) for (choices, 0..) |ch, i| if (std.mem.eql(u8, ch.id, want)) if (f.paths[i]) |p| return .{ .choice = ch, .path = p };
    if (!windows) return null;
    for (choices, 0..) |ch, i| if (f.paths[i]) |p| return .{ .choice = ch, .path = p };
    return null;
}

/// What "Auto" runs, for Settings to say.
pub fn autoName(a: *App) []const u8 {
    if (!windows) return "$SHELL";
    for (choices, 0..) |ch, i| if (found(a).paths[i] != null) return ch.name;
    return "PowerShell";
}

/// The program and arguments of a terminal's interactive shell; empty for
/// the plugin's own choice ($SHELL, PowerShell). In `ar`'s memory.
pub fn interactive(a: *App, ar: std.mem.Allocator) []const []const u8 {
    const s = current(a) orelse return &.{};
    const argv: []const []const u8 = switch (s.choice.kind) {
        // A login shell reads ~/.bash_profile, and Git's /etc/profile sets
        // the PATH of its tools.
        .git_bash, .bash => &.{ s.path, "--login", "-i" },
        .pwsh, .powershell => &.{ s.path, "-NoLogo" },
        .zsh => &.{ s.path, "-l" },
        .fish => &.{ s.path, "-l" },
        .cmd, .wsl, .sh => &.{s.path},
    };
    return ar.dupe([]const u8, argv) catch &.{};
}

/// The program and arguments that run command line `line`, as agents send
/// it. In `ar`'s memory.
pub fn commandLine(a: *App, ar: std.mem.Allocator, line: []const u8) []const []const u8 {
    const argv: []const []const u8 = if (current(a)) |s| switch (s.choice.kind) {
        .git_bash, .bash, .zsh, .fish, .sh => &.{ s.path, "-c", line },
        .pwsh, .powershell => &.{ s.path, "-NoProfile", "-Command", line },
        .cmd => &.{ s.path, "/d", "/s", "/c", line },
        .wsl => &.{ s.path, "-e", "sh", "-c", line },
    } else if (windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", line }
    else
        &.{ if (std.c.getenv("SHELL")) |p| std.mem.span(p) else "/bin/sh", "-c", line };
    return ar.dupe([]const u8, argv) catch &.{};
}

/// Where `kind`'s program is, in `ar`'s memory.
fn locate(a: *App, ar: std.mem.Allocator, kind: Kind) ?[]const u8 {
    const io = a.io;
    const env = a.env;
    const exe: []const []const u8 = &.{".exe"};
    return switch (kind) {
        .git_bash => gitBash(a, ar),
        .pwsh => agent_check.which(ar, io, env, "pwsh", exe) orelse
            inFolder(a, ar, "ProgramFiles", "PowerShell\\7\\pwsh.exe"),
        .powershell => agent_check.which(ar, io, env, "powershell", exe) orelse
            inFolder(a, ar, "SystemRoot", "System32\\WindowsPowerShell\\v1.0\\powershell.exe"),
        .cmd => if (env.get("ComSpec") orelse env.get("COMSPEC")) |p| (if (exists(a, p)) p else null) else agent_check.which(ar, io, env, "cmd", exe),
        .wsl => inFolder(a, ar, "SystemRoot", "System32\\wsl.exe"),
        .bash, .zsh, .fish, .sh => agent_check.which(ar, io, env, @tagName(kind), &.{""}),
    };
}

/// Git for Windows' bash (`Git\bin\bash.exe`, which sets up its tools),
/// where its installer puts it, or beside the git on the PATH. Not
/// System32's bash.exe, which is WSL's.
fn gitBash(a: *App, ar: std.mem.Allocator) ?[]const u8 {
    const places = [_][2][]const u8{
        .{ "ProgramFiles", "Git\\bin\\bash.exe" },
        .{ "ProgramW6432", "Git\\bin\\bash.exe" },
        .{ "ProgramFiles(x86)", "Git\\bin\\bash.exe" },
        .{ "LOCALAPPDATA", "Programs\\Git\\bin\\bash.exe" },
        .{ "USERPROFILE", "scoop\\apps\\git\\current\\bin\\bash.exe" },
    };
    for (places) |p| if (inFolder(a, ar, p[0], p[1])) |x| return x;
    // git.exe on the PATH is in Git\cmd, Git\bin or Git\mingw64\bin.
    const git = agent_check.which(ar, a.io, a.env, "git", &.{".exe"}) orelse return null;
    var dir = std.fs.path.dirname(git) orelse return null;
    for (0..3) |_| {
        dir = std.fs.path.dirname(dir) orelse return null;
        const p = std.fs.path.join(ar, &.{ dir, "bin", "bash.exe" }) catch return null;
        if (exists(a, p)) return p;
    }
    return null;
}

/// `rel` in the folder environment variable `name` names, if it is there.
fn inFolder(a: *App, ar: std.mem.Allocator, name: []const u8, rel: []const u8) ?[]const u8 {
    const base = a.env.get(name) orelse return null;
    const p = std.fs.path.join(ar, &.{ base, rel }) catch return null;
    return if (exists(a, p)) p else null;
}

fn exists(a: *App, path: []const u8) bool {
    std.Io.Dir.cwd().access(a.io, path, .{}) catch return false;
    return true;
}

test "a command line runs in the shell chosen, its words left as they are" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const ct = @import("../views/changes_test.zig");
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    if (windows) try env.put("SystemRoot", "C:\\Windows") else try env.put("PATH", "/usr/bin:/bin");
    const a = try ct.makeApp(std.testing.allocator, &env);
    defer ct.freeApp(a);
    // Nothing chosen: the user's shell (PowerShell on Windows).
    const line = "npm test && echo \"done $X\"";
    const plain = commandLine(a, ar, line);
    try std.testing.expectEqualStrings(line, plain[plain.len - 1]);
    if (windows) return;
    // sh chosen, as it is on every Linux and macOS.
    a.store.data.shell = "sh";
    const sh = current(a) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Kind.sh, sh.choice.kind);
    const argv = commandLine(a, ar, line);
    try std.testing.expectEqualStrings("-c", argv[1]);
    try std.testing.expectEqualStrings(line, argv[2]);
    try std.testing.expect(std.mem.endsWith(u8, interactive(a, ar)[0], "sh"));
    // Chosen but not installed: the user's shell, as with none.
    a.store.data.shell = "git-bash";
    try std.testing.expect(current(a) == null);
}
