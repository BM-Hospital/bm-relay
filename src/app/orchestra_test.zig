//! The relay's tools as a lead calls them: answered on the main thread,
//! for the session whose token they carry.
const std = @import("std");
const orchestra = @import("orchestra.zig");
const relay = @import("../host/relay.zig");
const state = @import("state.zig");
const ct = @import("../views/changes_test.zig");
const App = @import("app.zig").App;

fn ask(a: *App, srv: *relay.Server, token: []const u8, body: []const u8) !struct { status: u16, reply: []u8 } {
    const gpa = std.testing.allocator;
    var call: relay.Call = .{ .gpa = gpa, .token = try gpa.dupe(u8, token), .body = try gpa.dupe(u8, body), .server = srv };
    defer gpa.free(call.token);
    defer gpa.free(call.body);
    call.asked = 1;
    orchestra.handle(a, &call);
    return .{ .status = call.status, .reply = call.reply };
}

test "a lead's calls: who is here, a task for no agent, an unknown token" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const ws = a.workspace().?;
    const s = state.Session.create(gpa, a.newKey(), "claude");
    s.lead = true;
    s.token = try gpa.dupe(u8, "0123456789abcdef");
    try ws.sessions.append(gpa, s);
    var srv: relay.Server = undefined;
    srv.io = std.testing.io;

    const init = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}");
    defer gpa.free(init.reply);
    try std.testing.expect(std.mem.indexOf(u8, init.reply, "\"protocolVersion\":\"2025-03-26\"") != null);

    const note = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try std.testing.expectEqual(@as(u16, 202), note.status);

    const list = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    defer gpa.free(list.reply);
    for ([_][]const u8{ "list_agents", "delegate", "wait", "message", "stop_task", "merge_task", "discard_task" }) |n|
        try std.testing.expect(std.mem.indexOf(u8, list.reply, n) != null);

    const agents = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"list_agents\",\"arguments\":{}}}");
    defer gpa.free(agents.reply);
    try std.testing.expect(std.mem.indexOf(u8, agents.reply, "codex") != null);

    const none = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"delegate\",\"arguments\":{\"agent\":\"nobody\",\"task\":\"x\"}}}");
    defer gpa.free(none.reply);
    try std.testing.expect(std.mem.indexOf(u8, none.reply, "\"isError\":true") != null);
    try std.testing.expectEqual(@as(usize, 0), a.tasks.items.len);

    const waited = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"task_ids\":[\"t9\"]}}}");
    defer gpa.free(waited.reply);
    try std.testing.expect(std.mem.indexOf(u8, waited.reply, "No such task") != null);

    const refused = try ask(a, &srv, "wrong", "{}");
    try std.testing.expectEqual(@as(u16, 401), refused.status);
}

const builtin = @import("builtin");
const mainthread = @import("mainthread");
const git = @import("../host/git.zig");
const jobs = @import("../host/jobs.zig");

fn flush() void {
    const F = struct {
        var done: std.atomic.Value(bool) = .init(false);
        fn mark(_: ?*anyopaque) callconv(.c) void {
            done.store(true, .release);
        }
    };
    F.done.store(false, .release);
    if (!mainthread.post(null, F.mark)) return;
    mainthread.runUntil(&F.done);
}

fn settle() void {
    for (0..3) |_| {
        jobs.drain(std.testing.io, 20);
        flush();
    }
}

fn sh(cwd: []const u8, args: []const []const u8) !void {
    switch (git.run(std.testing.allocator, std.testing.io, cwd, args)) {
        .ok => |x| std.testing.allocator.free(x),
        .err => |e| {
            std.testing.allocator.free(e);
            return error.Git;
        },
    }
}

fn newTask(a: *App, id: u32, parent: u64, title: []const u8, after: []const u32) !*orchestra.Task {
    const gpa = std.testing.allocator;
    const t = try gpa.create(orchestra.Task);
    t.* = .{ .id = id, .parent = parent, .agent = try gpa.dupe(u8, "none"), .title = try gpa.dupe(u8, title), .prompt = try gpa.dupe(u8, title), .depth = 1, .after = try gpa.dupe(u32, after) };
    try a.tasks.append(gpa, t);
    a.next_task = id + 1;
    return t;
}

test "a task works in a worktree of its own; what it changed is counted, the next starts from it, and it merges" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    sh(repo, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "a\n" });
    try sh(repo, &.{ "add", "-A" });
    try sh(repo, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "first" });

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, repo);
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    lead.token = try gpa.dupe(u8, "0123456789abcdef");
    try ws.sessions.append(gpa, lead);

    const t1 = try newTask(a, 1, lead.key, "Add b", &.{});
    const t2 = try newTask(a, 2, lead.key, "Add c", &.{1});
    orchestra.pump(a);
    try std.testing.expectEqual(orchestra.Task.Status.queued, t2.status);
    settle();
    try std.testing.expectEqual(orchestra.Task.Status.running, t1.status);
    const wt = t1.worktree orelse return error.NoWorktree;
    try std.testing.expectEqualStrings("relay/t1-add-b", t1.branch.?);
    const child = a.byKey(t1.child).?;
    try std.testing.expectEqualStrings(wt, child.cwd.?);
    try std.testing.expect(std.mem.indexOf(u8, child.queue.items[0].text, "relay/t1-add-b") != null);

    // It writes a file, and ends.
    const b_path = try std.fs.path.join(gpa, &.{ wt, "b.txt" });
    defer gpa.free(b_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = b_path, .data = "b\nb\n" });
    // (No agent here took its prompt.)
    for (child.queue.items) |q| q.deinit(gpa);
    child.queue.clearRetainingCapacity();
    orchestra.turnEnded(a, child, .done);
    try std.testing.expect(!t1.finished());
    settle();
    try std.testing.expect(t1.finished());
    try std.testing.expectEqual(orchestra.Task.Status.done, t1.status);
    try std.testing.expect(std.mem.startsWith(u8, t1.stat, "1 file, +2 −0"));
    try std.testing.expect(std.mem.indexOf(u8, t1.stat, "b.txt") != null);

    // The task after it starts from its branch: b.txt is there.
    settle();
    try std.testing.expectEqual(orchestra.Task.Status.running, t2.status);
    const b2 = try std.fs.path.join(gpa, &.{ t2.worktree.?, "b.txt" });
    defer gpa.free(b2);
    try std.Io.Dir.cwd().access(io, b2, .{});

    var srv: relay.Server = undefined;
    srv.io = io;
    const waited = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"task_ids\":[\"t1\"]}}}");
    defer gpa.free(waited.reply);
    try std.testing.expect(std.mem.indexOf(u8, waited.reply, "on branch relay/t1-add-b") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.reply, "merge_task") != null);

    // Merged into the folder: the file is there, the worktree gone.
    const body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"merge_task\",\"arguments\":{\"task_id\":\"t1\"}}}";
    var call: relay.Call = .{ .gpa = gpa, .token = try gpa.dupe(u8, "0123456789abcdef"), .body = try gpa.dupe(u8, body), .server = &srv };
    defer gpa.free(call.token);
    defer gpa.free(call.body);
    call.asked = 1;
    orchestra.handle(a, &call);
    try std.testing.expect(call.again);
    settle();
    call.again = false;
    call.asked = 2;
    orchestra.handle(a, &call);
    defer gpa.free(call.reply);
    try std.testing.expect(std.mem.indexOf(u8, call.reply, "Merged into the folder") != null);
    try std.testing.expectEqual(orchestra.Task.Landed.merged, t1.landed);
    try tmp.dir.access(io, "repo/b.txt", .{});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, wt, .{}));

    // Kept for the next run.
    try std.testing.expectEqual(@as(usize, 2), a.store.data.tasks.len);
    try std.testing.expectEqualStrings("merged", a.store.data.tasks[0].landed);

    // The other is stopped and thrown away.
    orchestra.stop(a, t2);
    settle();
    try std.testing.expect(orchestra.finish(a, t2, true));
    settle();
    try std.testing.expectEqual(orchestra.Task.Landed.discarded, t2.landed);
}

/// Task `t` writes `name` in its worktree, and ends.
fn writeAndEnd(a: *App, t: *orchestra.Task, name: []const u8) !void {
    const gpa = std.testing.allocator;
    const path = try std.fs.path.join(gpa, &.{ t.worktree.?, name });
    defer gpa.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "x\n" });
    const child = a.byKey(t.child).?;
    for (child.queue.items) |q| q.deinit(gpa);
    child.queue.clearRetainingCapacity();
    orchestra.turnEnded(a, child, .done);
    settle();
}

test "a task after two others starts with both their branches merged" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    sh(repo, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "a\n" });
    try sh(repo, &.{ "add", "-A" });
    try sh(repo, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "first" });

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, repo);
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    try ws.sessions.append(gpa, lead);

    const t1 = try newTask(a, 1, lead.key, "Code", &.{});
    const t2 = try newTask(a, 2, lead.key, "Tests", &.{});
    const t3 = try newTask(a, 3, lead.key, "Review", &.{ 1, 2 });
    orchestra.pump(a);
    settle();
    try writeAndEnd(a, t1, "code.txt");
    try writeAndEnd(a, t2, "test.txt");
    settle();
    try std.testing.expectEqual(orchestra.Task.Status.running, t3.status);
    for ([_][]const u8{ "code.txt", "test.txt" }) |name| {
        const p = try std.fs.path.join(gpa, &.{ t3.worktree.?, name });
        defer gpa.free(p);
        try std.Io.Dir.cwd().access(io, p, .{});
    }
    try std.testing.expectEqualStrings("", t3.note);
    // Its own changes count from the merge: none yet.
    try writeAndEnd(a, t3, "review.txt");
    try std.testing.expect(std.mem.startsWith(u8, t3.stat, "1 file"));
    try std.testing.expect(std.mem.indexOf(u8, t3.stat, "review.txt") != null);
}

test "a folder's setup runs in a task's worktree, and its check once the task is done" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    sh(repo, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = "node_modules\n" });
    try sh(repo, &.{ "add", "-A" });
    try sh(repo, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "first" });

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, repo);
    a.store.setFolderTask(.{ .path = repo, .setup = "mkdir -p node_modules && echo x > node_modules/dep", .check = "test -f code.txt && test -f node_modules/dep || { echo 'no code.txt'; exit 2; }" });
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    try ws.sessions.append(gpa, lead);

    const t1 = try newTask(a, 1, lead.key, "Code", &.{});
    const t2 = try newTask(a, 2, lead.key, "Nothing", &.{});
    orchestra.pump(a);
    settle();
    try std.testing.expect(std.mem.startsWith(u8, t1.setup, "`mkdir -p node_modules && echo x > node_modules/dep` passed in "));
    const dep = try std.fs.path.join(gpa, &.{ t1.worktree.?, "node_modules", "dep" });
    defer gpa.free(dep);
    try std.Io.Dir.cwd().access(io, dep, .{});
    // The task is told what is run once it is done.
    try std.testing.expect(std.mem.indexOf(u8, a.byKey(t1.child).?.queue.items[0].text, "is run there") != null);

    try writeAndEnd(a, t1, "code.txt");
    try std.testing.expectEqual(@as(?bool, true), t1.check_ok);
    try std.testing.expect(std.mem.indexOf(u8, t1.check, "passed in ") != null);
    // What the setup made stays off the branch.
    try std.testing.expect(std.mem.startsWith(u8, t1.stat, "1 file"));

    try writeAndEnd(a, t2, "other.txt");
    try std.testing.expectEqual(@as(?bool, false), t2.check_ok);
    try std.testing.expect(std.mem.indexOf(u8, t2.check, "failed (exit 2) in ") != null);
    try std.testing.expectEqualStrings("no code.txt", t2.check_out);
    try std.testing.expect(t2.check_out.len > 0);
    try std.testing.expectEqualStrings(t2.check, a.store.data.tasks[1].check);
}

test "setup and check: a setup that fails, a task stopped, one in the folder itself, one sent back, and what the lead reads" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    sh(repo, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "a\n" });
    try sh(repo, &.{ "add", "-A" });
    try sh(repo, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "first" });

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, repo);
    // The check passes once fixed.txt is there, and says what is missing.
    a.store.setFolderTask(.{ .path = repo, .setup = "echo 'npm ERR! missing lockfile'; exit 1", .check = "test -f fixed.txt || { echo 'FAIL: fixed.txt missing'; exit 1; }" });
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    lead.token = try gpa.dupe(u8, "0123456789abcdef");
    try ws.sessions.append(gpa, lead);

    const t1 = try newTask(a, 1, lead.key, "Fix", &.{});
    const t2 = try newTask(a, 2, lead.key, "Stopped", &.{});
    const t3 = try newTask(a, 3, lead.key, "In place", &.{});
    t3.isolate = false;
    orchestra.pump(a);
    settle();

    // A setup that fails: the task works all the same, told why.
    try std.testing.expectEqual(orchestra.Task.Status.running, t1.status);
    try std.testing.expect(std.mem.indexOf(u8, t1.setup, "failed (exit 1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, t1.note, "npm ERR! missing lockfile") != null);
    const brief = a.byKey(t1.child).?.queue.items[0].text;
    try std.testing.expect(std.mem.indexOf(u8, brief, "npm ERR! missing lockfile") != null);
    try std.testing.expect(std.mem.indexOf(u8, brief, "Its setup ran before you") == null);
    // In the folder itself: no setup, no check.
    try std.testing.expectEqualStrings("", t3.setup);
    try std.testing.expect(std.mem.indexOf(u8, a.byKey(t3.child).?.queue.items[0].text, "is run there") == null);

    // Stopped: committed, not checked.
    orchestra.stop(a, t2);
    settle();
    try std.testing.expect(t2.finished());
    try std.testing.expectEqualStrings("", t2.check);
    try std.testing.expectEqual(@as(?bool, null), t2.check_ok);

    // Done without the fix: the check fails, and the lead reads why.
    try writeAndEnd(a, t1, "half.txt");
    try std.testing.expectEqual(@as(?bool, false), t1.check_ok);
    var srv: relay.Server = undefined;
    srv.io = io;
    const waited = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"task_ids\":[\"t1\"]}}}");
    defer gpa.free(waited.reply);
    try std.testing.expect(std.mem.indexOf(u8, waited.reply, "Check `test -f fixed.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.reply, "failed (exit 1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.reply, "FAIL: fixed.txt missing") != null);

    // Sent back: the old verdict goes, and the new one comes once it is done.
    const sent = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"message\",\"arguments\":{\"task_id\":\"t1\",\"text\":\"Add fixed.txt\"}}}");
    defer gpa.free(sent.reply);
    try std.testing.expect(std.mem.indexOf(u8, sent.reply, "Sent to t1") != null);
    try std.testing.expectEqual(orchestra.Task.Status.running, t1.status);
    try std.testing.expectEqual(@as(?bool, null), t1.check_ok);
    try std.testing.expectEqualStrings("", t1.check_out);
    const child = a.byKey(t1.child).?;
    for (child.queue.items) |q| q.deinit(gpa);
    child.queue.clearRetainingCapacity();
    const fixed = try std.fs.path.join(gpa, &.{ t1.worktree.?, "fixed.txt" });
    defer gpa.free(fixed);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fixed, .data = "ok\n" });
    orchestra.turnEnded(a, child, .done);
    // While it settles, the lead reads that its check runs.
    try std.testing.expect(std.mem.indexOf(u8, orchestra.activity(a, std.testing.allocator, t1), "running its check") != null);
    settle();
    try std.testing.expectEqual(@as(?bool, true), t1.check_ok);
    try std.testing.expect(std.mem.startsWith(u8, t1.stat, "2 files"));
}

test "a monorepo's package: the worktree beside the repository, env files copied in and kept off the branch, {root} for the setup" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/apps/web");
    try tmp.dir.createDirPath(io, "repo/packages/utils");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    const web = try std.fs.path.join(gpa, &.{ repo, "apps", "web" });
    defer gpa.free(web);
    sh(repo, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = ".env*\nnode_modules\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/apps/web/index.js", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/packages/utils/index.js", .data = "1\n" });
    try sh(repo, &.{ "add", "-A" });
    try sh(repo, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "first" });
    // Not in git: only here.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/apps/web/.env", .data = "API_URL=http://api.local\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/packages/utils/.env.local", .data = "K=V\n" });

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    try std.testing.expect(a.store.path == null);
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, web);
    // The setup runs at the top, the check in the package.
    a.store.setFolderTask(.{ .path = web, .setup = "cd {root} && mkdir -p node_modules && pwd > node_modules/where", .check = "test -f .env && test -f {root}/node_modules/where" });
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    try ws.sessions.append(gpa, lead);
    const tk = try newTask(a, 1, lead.key, "Web", &.{});
    orchestra.pump(a);
    settle();
    const wt = tk.worktree.?;
    // Beside the repository, not in it.
    try std.testing.expect(!std.mem.startsWith(u8, wt, repo));
    try std.testing.expectEqualStrings(base, std.fs.path.dirname(std.fs.path.dirname(wt).?).?);
    try std.testing.expect(std.mem.indexOf(u8, tk.setup, "passed") != null);
    try std.testing.expect(std.mem.indexOf(u8, tk.setup, "after copying 2 env files") != null);
    const where = try std.fs.path.join(gpa, &.{ wt, "node_modules", "where" });
    defer gpa.free(where);
    const said = try std.Io.Dir.cwd().readFileAlloc(io, where, gpa, .limited(4096));
    defer gpa.free(said);
    try std.testing.expectEqualStrings(wt, std.mem.trim(u8, said, "\n"));
    try writeAndEnd(a, tk, "form.js");
    try std.testing.expectEqual(@as(?bool, true), tk.check_ok);
    // Only what it wrote is on its branch.
    try std.testing.expect(std.mem.startsWith(u8, tk.stat, "1 file"));
    try std.testing.expect(std.mem.indexOf(u8, tk.stat, "form.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, tk.stat, ".env") == null);
}

test "tasks done at once run their checks one at a time" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    sh(repo, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "a\n" });
    try sh(repo, &.{ "add", "-A" });
    try sh(repo, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "first" });
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, repo);
    // As a test that takes a port: it fails while another holds it.
    const check = try std.fmt.allocPrint(gpa, "mkdir '{s}/port' 2>/dev/null || {{ echo busy; exit 1; }}; sleep 0.3; rmdir '{s}/port'", .{ base, base });
    defer gpa.free(check);
    a.store.setFolderTask(.{ .path = repo, .check = check });
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    try ws.sessions.append(gpa, lead);
    var tks: [3]*orchestra.Task = undefined;
    for (&tks, 0..) |*x, i| x.* = try newTask(a, @intCast(i + 1), lead.key, "Same port", &.{});
    orchestra.pump(a);
    settle();
    for (tks) |tk| {
        const child = a.byKey(tk.child).?;
        for (child.queue.items) |q| q.deinit(gpa);
        child.queue.clearRetainingCapacity();
        orchestra.turnEnded(a, child, .done);
    }
    for (tks) |tk| while (!tk.finished()) settle();
    for (tks) |tk| try std.testing.expectEqual(@as(?bool, true), tk.check_ok);
}

test "{root} in a command is the worktree, quoted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("npm ci", orchestra.withRoot(arena.allocator(), "npm ci", "/w t"));
    const out = orchestra.withRoot(arena.allocator(), "cd {root} && npm ci --prefix {root}", "/w t");
    try std.testing.expectEqualStrings("cd \"/w t\" && npm ci --prefix \"/w t\"", out);
}

test "git's numstat in words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const s = orchestra.summarize(arena.allocator(), "10\t2\tsrc/a.zig\n-\t-\timg.png\n3\t0\tREADME.md\n");
    try std.testing.expectEqualStrings("3 files, +13 −2\n  src/a.zig +10 −2\n  img.png (binary)\n  README.md +3 −0", s);
    try std.testing.expectEqualStrings("", orchestra.summarize(arena.allocator(), ""));
}

test "what the lead and the agents read: names, a check's output tidied, a failure that came from before" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    mainthread.init() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    sh(repo, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest; // no git
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "a\n" });
    try sh(repo, &.{ "add", "-A" });
    try sh(repo, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "first" });

    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    a.store.data.mute = true;
    const ws = a.workspaces.items[0];
    gpa.free(ws.path);
    ws.path = try gpa.dupe(u8, repo);
    // Fails while broken.txt is there, in colour, with its path whole, a
    // rule and a timing.
    a.store.setFolderTask(.{ .path = repo, .check = "if test -f broken.txt; then printf '\\033[31mFAIL\\033[0m %s/broken.txt took %sms\\n\\n\\n────────────\\nDuration 3ms\\n' \"$PWD\" $$; exit 1; fi" });
    a.store.setBots(&.{
        .{ .id = "cto", .name = "CTO", .agent = "claude", .persona = "Lead.", .lead = true },
        .{ .id = "dev", .name = "Dev", .agent = "nobody-has-this", .persona = "Codes." },
    });
    const lead = state.Session.create(gpa, a.newKey(), "none");
    lead.lead = true;
    lead.bot = try gpa.dupe(u8, "cto");
    lead.token = try gpa.dupe(u8, "0123456789abcdef");
    try ws.sessions.append(gpa, lead);
    var srv: relay.Server = undefined;
    srv.io = io;

    const t1 = try newTask(a, 1, lead.key, "Break", &.{});
    t1.bot = try gpa.dupe(u8, "dev");
    const t2 = try newTask(a, 2, lead.key, "Review", &.{1});
    orchestra.pump(a);
    settle();
    // Handed out by the lead's bot, by name.
    try std.testing.expect(std.mem.indexOf(u8, a.byKey(t1.child).?.queue.items[0].text, "Handed to you by CTO,") != null);
    try writeAndEnd(a, t1, "broken.txt");
    try std.testing.expectEqual(@as(?bool, false), t1.check_ok);
    try std.testing.expect(std.mem.startsWith(u8, t1.check_out, "FAIL broken.txt took "));
    try std.testing.expect(std.mem.indexOf(u8, t1.check_out, base) == null);
    try std.testing.expect(std.mem.indexOf(u8, t1.check_out, "\x1b") == null);
    try std.testing.expect(std.mem.indexOf(u8, t1.check_out, "Duration") == null);
    try std.testing.expect(std.mem.indexOf(u8, t1.check_out, "───") == null);

    // The next is told the work it holds fails its check, and fails the
    // same way: said so, not blamed, its output not repeated.
    while (t2.child == 0 or t2.phase != .none) settle();
    try std.testing.expect(std.mem.indexOf(u8, a.byKey(t2.child).?.queue.items[0].text, "Its check did not pass") != null);
    try writeAndEnd(a, t2, "review.txt");
    try std.testing.expectEqual(@as(?bool, false), t2.check_ok);
    try std.testing.expect(std.mem.indexOf(u8, t2.check, "the same way it did for t1") != null);
    try std.testing.expectEqualStrings("", t2.check_out);

    // The lead reads bots by name, and no agent it can't hand work to.
    const w = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"task_ids\":[\"t1\",\"t2\"]}}}");
    defer gpa.free(w.reply);
    try std.testing.expect(std.mem.indexOf(u8, w.reply, "## t1: Break (Dev)") != null);
    const list = try ask(a, &srv, "0123456789abcdef", "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"list_agents\",\"arguments\":{}}}");
    defer gpa.free(list.reply);
    try std.testing.expect(std.mem.indexOf(u8, list.reply, "- dev:") == null);
}

test "a check's output tidied" {
    const ar = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(ar);
    defer arena.deinit();
    const out = "\x1b[1m RUN \x1b[22m v1.6.0 /w/t1\r\n\n ✓ /w/t1/src/a.test.ts (2)\n\n\n\n⎯⎯⎯⎯⎯ Failed Tests 1 ⎯⎯⎯⎯⎯\n FAIL /w/t1/apps/web/b.ts\n⎯⎯⎯⎯⎯[1/1]⎯\n  Start at  10:41:02\n  Duration  1.2s\n--- a\n";
    const got = orchestra.tidy(arena.allocator(), out, &.{ "/w/t1/apps/web", "/w/t1" });
    try std.testing.expectEqualStrings(" ✓ src/a.test.ts (2)\n\n FAIL b.ts\n--- a", got);
}

test "the same failure, but for timings and the order test files ended in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try std.testing.expect(orchestra.sameBut(ar, " ❯ b.test.ts 7ms\n ✓ a.test.ts 3ms\nFAIL b", " ✓ a.test.ts 1ms\n ❯ b.test.ts 12ms\nFAIL b"));
    try std.testing.expect(!orchestra.sameBut(ar, " ✓ a.test.ts\nFAIL b", " ✓ a.test.ts\nFAIL c"));
    try std.testing.expect(!orchestra.sameBut(ar, "", ""));
}

test "a branch's name from a Vietnamese title" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try std.testing.expectEqualStrings("module-gio-hang-src-cart-ts", orchestra.slug(ar, "Module giỏ hàng src/cart.ts"));
    try std.testing.expectEqualStrings("sua-loi-dang-nhap", orchestra.slug(ar, "Sửa lỗi ĐĂNG NHẬP!"));
    try std.testing.expectEqualStrings("fix-login", orchestra.slug(ar, "  Fix login  "));
    try std.testing.expectEqualStrings("", orchestra.slug(ar, "日本語"));
}
