//! Whether an agent can run on this computer: its command found on the
//! PATH, and, for the agents whose sign-in leaves a file, whether there is
//! one. Only files are looked at, no program is started: the Agents page
//! asks this for six agents at once, and it takes a few dozen lookups.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");

pub const Readiness = enum {
    /// Found, and signed in (or holding a key in the environment).
    ready,
    /// Found; whether it is signed in can't be told from its files.
    found,
    /// Found, but no sign-in or key was seen.
    sign_in,
    /// Its command is not on the PATH.
    missing,
};

/// How `command` (an agent's, as Settings keeps it) stands on this computer.
pub fn check(ar: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, id: []const u8, command: []const []const u8) Readiness {
    if (command.len == 0) return .missing;
    if (!onPath(ar, io, env, command[0])) return .missing;
    const signed = signedIn(ar, io, env, id) orelse return .found;
    return if (signed) .ready else .sign_in;
}

/// Whether `name` is a program: a path that exists, or a name found in a
/// folder of the PATH (on Windows, with the endings it runs).
pub fn onPath(ar: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8) bool {
    const ends: []const []const u8 = if (builtin.os.tag == .windows) &.{ "", ".exe", ".cmd", ".bat", ".ps1" } else &.{""};
    return which(ar, io, env, name, ends) != null;
}

/// Where program `name` is: the path itself when it has folders, else the
/// first folder of the PATH holding it with one of `ends`, in `ar`'s memory.
pub fn which(ar: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8, ends: []const []const u8) ?[]const u8 {
    const cwd = Io.Dir.cwd();
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return if (exists(io, cwd, name)) name else null;
    const path = env.get("PATH") orelse env.get("Path") orelse return null;
    var it = std.mem.splitScalar(u8, path, std.fs.path.delimiter);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        for (ends) |end| {
            const full = std.fmt.allocPrint(ar, "{s}{c}{s}{s}", .{ dir, std.fs.path.sep, name, end }) catch continue;
            if (exists(io, cwd, full)) return full;
        }
    }
    return null;
}

fn exists(io: Io, dir: Io.Dir, path: []const u8) bool {
    dir.access(io, path, .{}) catch return false;
    return true;
}

/// Whether agent `id` left a sign-in where it keeps one, or has a key in
/// the environment; null for an agent whose sign-in this does not know.
fn signedIn(ar: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, id: []const u8) ?bool {
    const home = env.get("USERPROFILE") orelse env.get("HOME") orelse return null;
    const cwd = Io.Dir.cwd();
    const eq = std.mem.eql;
    const at = struct {
        fn f(a: std.mem.Allocator, parts: []const []const u8) []const u8 {
            return std.fs.path.join(a, parts) catch "";
        }
    }.f;
    if (eq(u8, id, "claude")) {
        if (env.get("ANTHROPIC_API_KEY") != null) return true;
        // On a Mac the token is in the Keychain; `.claude.json` names the
        // account it signed in with everywhere.
        if (exists(io, cwd, at(ar, &.{ home, ".claude", ".credentials.json" }))) return true;
        const cfg = cwd.readFileAlloc(io, at(ar, &.{ home, ".claude.json" }), ar, .limited(4 << 20)) catch return false;
        return std.mem.indexOf(u8, cfg, "\"oauthAccount\"") != null;
    }
    if (eq(u8, id, "codex")) {
        if (env.get("OPENAI_API_KEY") != null) return true;
        const base = if (env.get("CODEX_HOME")) |d| d else at(ar, &.{ home, ".codex" });
        return exists(io, cwd, at(ar, &.{ base, "auth.json" }));
    }
    if (eq(u8, id, "gemini")) {
        if (env.get("GEMINI_API_KEY") != null or env.get("GOOGLE_API_KEY") != null) return true;
        return exists(io, cwd, at(ar, &.{ home, ".gemini", "oauth_creds.json" }));
    }
    if (eq(u8, id, "opencode")) {
        const data = if (env.get("XDG_DATA_HOME")) |d| at(ar, &.{ d, "opencode" }) else at(ar, &.{ home, ".local", "share", "opencode" });
        return exists(io, cwd, at(ar, &.{ data, "auth.json" }));
    }
    return null;
}

/// What to run to sign agent `id` in, for the page to say.
pub fn signInHint(id: []const u8) []const u8 {
    const eq = std.mem.eql;
    if (eq(u8, id, "claude")) return "Run `claude` once and sign in";
    if (eq(u8, id, "codex")) return "Run `codex login`";
    if (eq(u8, id, "gemini")) return "Run `gemini` once and sign in";
    if (eq(u8, id, "opencode")) return "Run `opencode auth login`";
    if (eq(u8, id, "pi")) return "Run `pi auth`";
    return "Sign in with its own command";
}

test "a program is found on the PATH, and one that is not is missing" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const name = if (builtin.os.tag == .windows) "myagent.exe" else "myagent";
    (try tmp.dir.createFile(io, name, .{})).close(io);
    const dir = try tmp.dir.realPathFileAlloc(io, ".", ar);
    try env.put("PATH", dir);
    try std.testing.expect(onPath(ar, io, &env, "myagent"));
    try std.testing.expect(!onPath(ar, io, &env, "nothere"));
    try std.testing.expectEqual(Readiness.missing, check(ar, io, &env, "x", &.{"nothere"}));
    try std.testing.expectEqual(Readiness.found, check(ar, io, &env, "x", &.{"myagent"}));
    // Codex signed in: its auth file in CODEX_HOME.
    try env.put("HOME", dir);
    try env.put("CODEX_HOME", dir);
    try std.testing.expectEqual(Readiness.sign_in, check(ar, io, &env, "codex", &.{"myagent"}));
    (try tmp.dir.createFile(io, "auth.json", .{})).close(io);
    try std.testing.expectEqual(Readiness.ready, check(ar, io, &env, "codex", &.{"myagent"}));
}

test "a program found on the PATH, with its folder" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "claude", .data = "" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const path = try std.fmt.allocPrint(gpa, "/nowhere{c}{s}", .{ std.fs.path.delimiter, dir });
    defer gpa.free(path);
    try env.put("PATH", path);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const found = which(arena.allocator(), io, &env, "claude", &.{""}).?;
    try std.testing.expect(std.mem.startsWith(u8, found, dir));
    try std.testing.expect(std.mem.endsWith(u8, found, "claude"));
    try std.testing.expect(which(arena.allocator(), io, &env, "codex", &.{""}) == null);
}
