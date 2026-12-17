//! The pull request of a branch, as GitHub's own CLI (`gh`) finds it with
//! the user's sign-in: none when `gh` is not there, not signed in, or the
//! branch has no pull request.
const std = @import("std");
const Io = std.Io;

pub const State = enum { open, draft, merged, closed };

pub const Pr = struct {
    number: u32,
    url: []u8,
    state: State,

    pub fn deinit(p: Pr, gpa: std.mem.Allocator) void {
        gpa.free(p.url);
    }
};

/// The pull request whose head is `branch`, in the repository at `cwd`.
pub fn prFor(gpa: std.mem.Allocator, io: Io, cwd: []const u8, branch: []const u8) ?Pr {
    if (std.mem.eql(u8, branch, "HEAD")) return null;
    const r = std.process.run(gpa, io, .{
        .argv = &.{ "gh", "pr", "view", branch, "--json", "number,url,state,isDraft" },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1 << 20),
        .create_no_window = true,
    }) catch return null;
    defer gpa.free(r.stderr);
    defer gpa.free(r.stdout);
    if (!r.term.success()) return null;
    return parse(gpa, r.stdout);
}

/// `gh pr view --json number,url,state,isDraft`'s answer.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) ?Pr {
    const P = struct { number: u32 = 0, url: []const u8 = "", state: []const u8 = "", isDraft: bool = false };
    const v = std.json.parseFromSlice(P, gpa, text, .{ .ignore_unknown_fields = true }) catch return null;
    defer v.deinit();
    const p = v.value;
    if (p.number == 0 or !std.mem.startsWith(u8, p.url, "https://")) return null;
    const state: State = if (std.ascii.eqlIgnoreCase(p.state, "merged")) .merged else if (std.ascii.eqlIgnoreCase(p.state, "closed")) .closed else if (p.isDraft) .draft else .open;
    return .{ .number = p.number, .url = gpa.dupe(u8, p.url) catch return null, .state = state };
}

/// The repository's page on GitHub for a remote's URL, in any of git's
/// spellings ("git@github.com:o/r.git", "https://github.com/o/r",
/// "ssh://git@github.com/o/r.git"); null for a remote elsewhere.
pub fn webUrl(gpa: std.mem.Allocator, remote: []const u8) ?[]u8 {
    const r = std.mem.trim(u8, remote, " \r\n\t");
    const prefixes = [_][]const u8{ "git@github.com:", "https://github.com/", "http://github.com/", "ssh://git@github.com/", "git://github.com/" };
    var rest: []const u8 = for (prefixes) |p| {
        if (std.mem.startsWith(u8, r, p)) break r[p.len..];
    } else blk: {
        // "https://user@github.com/o/r": a name before the host.
        const at = std.mem.indexOf(u8, r, "@github.com/") orelse return null;
        if (!std.mem.startsWith(u8, r, "https://")) return null;
        break :blk r[at + "@github.com/".len ..];
    };
    rest = std.mem.trimEnd(u8, rest, "/");
    if (std.mem.endsWith(u8, rest, ".git")) rest = rest[0 .. rest.len - 4];
    // Owner and name, nothing more.
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0 or slash == rest.len - 1 or std.mem.indexOfScalarPos(u8, rest, slash + 1, '/') != null) return null;
    return std.fmt.allocPrint(gpa, "https://github.com/{s}", .{rest}) catch null;
}

test "a remote's GitHub page, from any of git's spellings" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "git@github.com:BM-Hospital/bm-relay.git", "https://github.com/BM-Hospital/bm-relay" },
        .{ "https://github.com/o/r", "https://github.com/o/r" },
        .{ "https://github.com/o/r.git\n", "https://github.com/o/r" },
        .{ "ssh://git@github.com/o/r.git", "https://github.com/o/r" },
        .{ "https://me@github.com/o/r.git", "https://github.com/o/r" },
    };
    for (cases) |cs| {
        const got = webUrl(gpa, cs[0]).?;
        defer gpa.free(got);
        try std.testing.expectEqualStrings(cs[1], got);
    }
    try std.testing.expect(webUrl(gpa, "git@gitlab.com:o/r.git") == null);
    try std.testing.expect(webUrl(gpa, "/srv/git/r.git") == null);
    try std.testing.expect(webUrl(gpa, "https://github.com/o") == null);
}

test "a pull request read from gh's answer" {
    const gpa = std.testing.allocator;
    const p = parse(gpa, "{\"isDraft\":false,\"number\":42,\"state\":\"OPEN\",\"url\":\"https://github.com/o/r/pull/42\"}").?;
    defer p.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 42), p.number);
    try std.testing.expectEqual(State.open, p.state);
    const d = parse(gpa, "{\"isDraft\":true,\"number\":7,\"state\":\"OPEN\",\"url\":\"https://github.com/o/r/pull/7\"}").?;
    defer d.deinit(gpa);
    try std.testing.expectEqual(State.draft, d.state);
    const m = parse(gpa, "{\"isDraft\":false,\"number\":8,\"state\":\"MERGED\",\"url\":\"https://github.com/o/r/pull/8\"}").?;
    defer m.deinit(gpa);
    try std.testing.expectEqual(State.merged, m.state);
    try std.testing.expect(parse(gpa, "no pull requests found") == null);
    try std.testing.expect(parse(gpa, "{\"number\":1,\"url\":\"javascript:x\"}") == null);
}
