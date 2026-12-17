//! Sessions put down and not seen lately let their turns go; their names
//! stay, and those seen lately keep theirs.
const std = @import("std");
const agent = @import("agent.zig");
const state = @import("state.zig");
const ct = @import("../views/changes_test.zig");

test "sessions not seen lately let their turns go, their names kept" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const a = try ct.makeApp(gpa, &env);
    defer ct.freeApp(a);
    const ws = a.workspaces.items[0];
    const n = state.kept + 4;
    var list: [n]*state.Session = undefined;
    for (&list, 0..) |*slot, i| {
        const s = state.Session.create(gpa, i + 1, "claude");
        try ws.sessions.append(gpa, s);
        var buf: [32]u8 = undefined;
        s.setId(try std.fmt.bufPrint(&buf, "id-{d}", .{i}));
        _ = s.thread.begin("fix the report", 0);
        s.thread.apply(.{ .text = "Done." }, 0);
        s.thread.finish(.{ .stop = "end_turn" }, 1);
        // One named by its agent: the name must outlive the turns.
        if (i == 0) s.thread.title = "Report fixes";
        s.caps.load = true;
        s.rested = true;
        s.loaded = false;
        slot.* = s;
    }
    // Shown most lately first: the last `kept` of them.
    for (list[n - state.kept ..]) |s| try a.recent.insert(gpa, 0, s.key);
    agent.restIdle(a, .{ null, null });
    for (list, 0..) |s, i| {
        if (i < n - state.kept) {
            try std.testing.expectEqual(@as(usize, 0), s.thread.turns.items.len);
            try std.testing.expect(!s.rested and !s.loaded);
            try std.testing.expect(!s.isEmpty()); // still listed
        } else {
            try std.testing.expectEqual(@as(usize, 1), s.thread.turns.items.len);
            try std.testing.expect(s.rested);
        }
    }
    try std.testing.expectEqualStrings("Report fixes", a.label(list[0]));
    try std.testing.expectEqualStrings("fix the report", a.label(list[1]));
}
