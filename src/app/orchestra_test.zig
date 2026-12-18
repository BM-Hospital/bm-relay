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
    for ([_][]const u8{ "list_agents", "delegate", "wait", "message", "stop_task" }) |n|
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
