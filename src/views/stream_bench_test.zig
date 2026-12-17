//! Bench: a command's output sent again and again, as an agent does while
//! it runs, through what the app does with each line: parse, then apply.
const std = @import("std");
const opts = @import("app_options");
const proto = @import("../acp/proto.zig");
const tr = @import("../model/transcript.zig");

const io = std.testing.io;
fn nowNs() i96 {
    return std.Io.Clock.awake.now(io).toNanoseconds();
}

const updates = 2000;

fn lines(gpa: std.mem.Allocator, delta: bool) ![][]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const list = try gpa.alloc([]u8, updates);
    for (list, 0..) |*l, i| {
        var buf: [96]u8 = undefined;
        const chunk = try std.fmt.bufPrint(&buf, " PASS  src/feature_{d}/booking.test.ts (12 ms)\n", .{i});
        try out.appendSlice(gpa, chunk);
        var w: std.Io.Writer.Allocating = .init(gpa);
        if (delta) {
            try w.writer.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"b1\",\"_meta\":{\"terminal_output_delta\":{\"terminal_id\":\"b1\",\"data\":");
            try std.json.Stringify.value(chunk, .{}, &w.writer);
            try w.writer.writeAll("}}}");
        } else {
            try w.writer.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"b1\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
            try std.json.Stringify.value(out.items, .{}, &w.writer);
            try w.writer.writeAll("}}]}");
        }
        l.* = try w.toOwnedSlice();
    }
    return list;
}

fn run(gpa: std.mem.Allocator, name: []const u8, delta: bool) !void {
    const list = try lines(gpa, delta);
    defer {
        for (list) |l| gpa.free(l);
        gpa.free(list);
    }
    var wire: usize = 0;
    for (list) |l| wire += l.len;
    var th: tr.Thread = .init(gpa);
    defer th.deinit();
    _ = th.begin("run the tests", 0);
    th.apply(.{ .tool_call = .{ .id = "b1", .name = "Bash", .title = "pnpm test", .kind = "execute", .status = "in_progress" } }, 0);
    const t0 = nowNs();
    for (list) |l| {
        // As the connection reads a line: an arena for it, on the main thread.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), l, .{});
        th.apply(proto.parseUpdate(arena.allocator(), v), 0);
    }
    const ms = @as(f64, @floatFromInt(nowNs() - t0)) / 1e6;
    const tool = th.findTool("b1").?;
    std.debug.print("  {s}: {d} updates, {d:.1} MB sent, main thread {d:.0} ms, session holds {d:.1} MB (output {d} KB)\n", .{
        name, updates, @as(f64, @floatFromInt(wire)) / 1e6, ms, @as(f64, @floatFromInt(th.arena.queryCapacity())) / 1e6, tool.output.len / 1024,
    });
}

test "perf: a command's output sent again and again" {
    if (!opts.bench) return error.SkipZigTest;
    const gpa = std.heap.smp_allocator;
    std.debug.print("\n", .{});
    try run(gpa, "all of it each time", false);
    if (@hasField(proto.ToolChange, "term")) try run(gpa, "what is new (terminal_output_delta)", true);
}
