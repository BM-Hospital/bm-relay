//! The Running agents page: each agent's processes with what they use,
//! and Stop. Then whether one is kept ready for the next session.
const std = @import("std");
const ui = @import("myzig").ui;
const App = @import("../../app/app.zig").App;
const t = @import("../../design/tokens.zig");
const comp = @import("../../design/components.zig");
const running = @import("../../app/running.zig");
const agent = @import("../../app/agent.zig");
const sessions = @import("../../app/sessions.zig");
const sizeText = @import("../../app/purge.zig").size;
const rows = @import("rows.zig");

pub fn draw(a: *App, c: *ui.Context) void {
    rows.pageTitle(c, "Running agents", "Each session's agent is a program of its own (Node.js, for most) with what it starts. Stopped, the session keeps its history, and your next message starts the agent again.");
    const list = running.list(a, c.alloc());
    running.poll(a, list);
    c.frameIn(@as(f32, running.every_ms) / 1000);
    var stop: ?running.Row = null;
    var open: ?*@import("../../app/state.zig").Session = null;
    {
        const g = ui.div(c).column().wFull().gap(10);
        defer g.end();
        rows.countedTitle(c, "Running now", total(a, c, list), list.len);
        const card = rows.card(c);
        defer card.end();
        if (list.len == 0) rows.textRow(c, "No agent is running", "One starts when you open a session or send a message");
        for (list, 0..) |r, i| {
            c.keyed(r.conn);
            if (i > 0) rows.sep(c, 16);
            switch (rowOf(a, c, r)) {
                .none => {},
                .stop => stop = r,
                .open => open = r.whose.session,
            }
        }
    }
    {
        const card = rows.card(c);
        defer card.end();
        const r = rows.row(c);
        defer r.end();
        rows.rowText(c, "Keep one agent ready", "Starts an agent ahead of your next session, which then opens a second or more sooner. Off: one program fewer in memory");
        if (comp.switchOn(c, a.store.data.keep_spare)) {
            a.store.data.keep_spare = !a.store.data.keep_spare;
            a.store.save();
            if (!a.store.data.keep_spare) agent.dropSpare(a);
        }
    }
    rows.footnote(c, "CPU is of one core: 200% is two cores busy. Memory is what the agent and all it started hold for themselves.");
    // After all is drawn: the agent, or this page, goes.
    if (stop) |r| running.stop(a, r) else if (open) |s| sessions.select(a, s);
}

/// What they use together: "12% CPU · 640.0 MB".
fn total(a: *App, c: *ui.Context, list: []const running.Row) []const u8 {
    var mem: u64 = 0;
    var cpu: ?f64 = null;
    for (list) |r| if (a.running.of(r.conn)) |x| {
        mem += x.usage.memory;
        if (x.cpu) |n| cpu = (cpu orelse 0) + n;
    };
    if (mem == 0) return "";
    var buf: [32]u8 = undefined;
    const size = sizeText(&buf, mem);
    return if (cpu) |n| c.print("{d:.0}% CPU · {s}", .{ n * 100, size }) else c.print("{s}", .{size});
}

const Pressed = enum { none, stop, open };

fn rowOf(a: *App, c: *ui.Context, r: running.Row) Pressed {
    var pressed: Pressed = .none;
    const row = rows.row(c);
    defer row.end();
    const s = switch (r.whose) {
        .session => |x| x,
        else => null,
    };
    const busy = if (s) |x| x.thread.running() else false;
    const word: []const u8, const color: ui.Color = switch (r.whose) {
        .session => |x| if (x.permission != null) .{ "Needs you", t.amber_900 } else if (busy) .{ "Working", t.green_900 } else if (x.opening) .{ "Starting", t.blue_900 } else .{ "Idle", t.gray_900 },
        .spare => .{ "Ready", t.blue_900 },
        .history, .storage => .{ "Listing", t.gray_900 },
    };
    {
        const col = ui.div(c).column().grow().w(0).gap(3);
        defer col.end();
        {
            const line = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer line.end();
            const title = switch (r.whose) {
                .session => |x| if (x.isEmpty()) "New session" else a.label(x),
                .spare => "Kept ready for the next session",
                .history => "Lists sessions for History",
                .storage => "Lists sessions for Storage",
            };
            const name = ui.div(c).maxW(360).clip();
            if (s != null) _ = name.control();
            ui.text(c, title, .{ .size = 14, .color = if (s != null and name.hovered()) t.blue_900 else t.gray_1000 });
            name.end();
            if (s != null and comp.press(name)) pressed = .open;
            comp.pill(c, word, color);
        }
        ui.text(c, detail(a, c, r), .{ .size = 12, .color = t.gray_900 });
    }
    if (s) |x| if (!running.canStop(x)) {
        // Stopped, its conversation could not go on.
        ui.text(c, "Can't be resumed", .{ .size = 12, .color = t.gray_700 });
        return pressed;
    };
    // A turn runs: asked once more, it would be cut off.
    if (busy) {
        if (a.running.sure == s.?.key) {
            if (comp.outlineButton(c, "Stop its turn?", null)) pressed = .stop;
        } else if (comp.outlineButton(c, "Stop", null)) a.running.sure = s.?.key;
    } else if (comp.outlineButton(c, "Stop", null)) pressed = .stop;
    return pressed;
}

/// "Claude Code · 3 processes · 4% CPU · 320.5 MB".
fn detail(a: *App, c: *ui.Context, r: running.Row) []const u8 {
    const name = a.agentName(r.agent);
    const x = a.running.of(r.conn) orelse return c.print("{s} · measuring…", .{name});
    var buf: [32]u8 = undefined;
    const size = sizeText(&buf, x.usage.memory);
    const n = x.usage.count;
    const some = if (n == 1) "process" else "processes";
    const cpu = x.cpu orelse return c.print("{s} · {d} {s} · {s}", .{ name, n, some, size });
    return c.print("{s} · {d} {s} · {d:.0}% CPU · {s}", .{ name, n, some, cpu * 100, size });
}
