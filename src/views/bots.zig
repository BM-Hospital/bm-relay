//! The Agents page, from the sidebar: the coding agents on this computer,
//! whether each is found and signed in, a new chat on any of them; and
//! bots, an agent with a name, a manner of its own and its folder.
const std = @import("std");
const ui = @import("myzig").ui;
const App = @import("../app/app.zig").App;
const t = @import("../design/tokens.zig");
const comp = @import("../design/components.zig");
const rows = @import("settings/rows.zig");
const store_mod = @import("../host/store.zig");
const check = @import("../host/agent_check.zig");
const sessions = @import("../app/sessions.zig");

const Bot = store_mod.Bot;

/// How long what was found about the agents holds before it is looked at
/// again, as the page shows.
const fresh_ms: i64 = 60_000;

pub const State = struct {
    /// The bot being edited: its index, or the list's length for a new one.
    edit: ?usize = null,
    name: ui.TextBuffer = .{},
    persona: ?ui.TextArea = null,
    /// The form's agent and folder, by their place in the choices.
    agent: usize = 0,
    folder: usize = 0,
    lead: bool = false,
    /// Each agent's readiness, as found at `checked`.
    ready: std.ArrayList(check.Readiness) = .empty,
    checked: i64 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.persona) |*p| p.deinit();
        s.persona = null;
        s.ready.deinit(gpa);
    }
};

pub fn open(a: *App) void {
    a.page = .agents;
    a.side = .super;
    a.bots.checked = 0;
    a.redraw();
}

pub fn draw(a: *App, c: *ui.Context) void {
    if (a.bots.edit == null and c.shortcut(.{ .key = ui.Shortcut.escape })) a.page = .session;
    refresh(a);
    const frame = ui.div(c).row().grow().wFull();
    defer frame.end();
    ui.scroll(c, .{ .grow = 1, .height = .fill });
    defer ui.end(c);
    const center = ui.div(c).row().wFull().justifyCenter().px(40).pt(36).pb(48);
    defer center.end();
    const col = ui.div(c).column().wFull().maxW(680).gap(32);
    defer col.end();
    rows.pageTitle(c, "Agents", "The coding agents on this computer, and bots made from them. Everything runs here, signed in as you.");
    agentList(a, c);
    botList(a, c);
}

/// Looks again at which agents are found and signed in, once a minute
/// while the page shows: files only, no agent is started.
fn refresh(a: *App) void {
    const list = a.store.data.agents;
    const now = a.now();
    if (a.bots.ready.items.len == list.len and now - a.bots.checked < fresh_ms) return;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    a.bots.ready.resize(a.gpa, list.len) catch return;
    for (list, a.bots.ready.items) |ag, *r| r.* = check.check(arena.allocator(), a.io, a.env, ag.id, ag.command);
    a.bots.checked = now;
}

fn agentList(a: *App, c: *ui.Context) void {
    const g = ui.div(c).column().wFull().gap(10);
    defer g.end();
    var found: usize = 0;
    for (a.bots.ready.items) |r| {
        if (r != .missing) found += 1;
    }
    rows.countedTitle(c, "On this computer", "", found);
    const card = rows.card(c);
    defer card.end();
    for (a.store.data.agents, 0..) |ag, i| {
        if (ag.off) continue;
        c.keyed(i);
        if (i > 0) rows.sep(c, 60);
        const ready = if (i < a.bots.ready.items.len) a.bots.ready.items[i] else .found;
        agentRow(a, c, ag, ready);
    }
}

fn tile(c: *ui.Context, name: []const u8, color: ui.Color, dim: bool) void {
    const d = ui.div(c).w(32).h(32).center().rounded(9).bg(color.alpha(if (dim) 0.06 else 0.14)).border(color.alpha(if (dim) 0.12 else 0.28));
    defer d.end();
    const first = if (name.len > 0) name[0..1] else "?";
    ui.text(c, first, .{ .size = 14, .weight = .semibold, .color = if (dim) t.gray_700 else color });
}

/// An agent's own colour, the same each time.
fn agentColor(id: []const u8) ui.Color {
    const eq = std.mem.eql;
    if (eq(u8, id, "claude")) return t.amber_900;
    if (eq(u8, id, "codex")) return t.blue_900;
    if (eq(u8, id, "gemini")) return t.purple_900;
    if (eq(u8, id, "opencode")) return t.teal_900;
    if (eq(u8, id, "fx")) return t.pink_900;
    if (eq(u8, id, "pi")) return t.green_900;
    return t.gray_900;
}

fn agentRow(a: *App, c: *ui.Context, ag: store_mod.Agent, ready: check.Readiness) void {
    const r = rows.row(c);
    defer r.end();
    tile(c, ag.name, agentColor(ag.id), ready == .missing);
    {
        const col = ui.div(c).column().grow().w(0).gap(3);
        defer col.end();
        {
            const line = ui.div(c).row().gap(8).itemsCenter();
            defer line.end();
            ui.text(c, ag.name, .{ .size = 14, .weight = .medium, .color = if (ready == .missing) t.gray_700 else t.gray_1000 });
            switch (ready) {
                .ready => comp.pill(c, "Ready", t.green_900),
                .found => comp.pill(c, "Installed", t.green_900),
                .sign_in => comp.pill(c, "Sign in", t.amber_900),
                .missing => comp.pill(c, "Not found", t.gray_700),
            }
            if (std.mem.eql(u8, a.store.data.agent, ag.id)) comp.pill(c, "Default", t.blue_900);
        }
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        const detail = switch (ready) {
            .sign_in => check.signInHint(ag.id),
            .missing => c.print("`{s}` is not on the PATH", .{if (ag.command.len > 0) ag.command[0] else ag.id}),
            else => c.print("{s}", .{store_mod.joinCommand(arena.allocator(), ag.command)}),
        };
        const d = ui.div(c).wFull().clip();
        defer d.end();
        ui.text(c, detail, .{ .size = 12, .mono = ready != .sign_in, .color = if (ready == .sign_in) t.amber_900 else t.gray_700 });
    }
    if (ready != .missing) {
        // A chat that may hand work to the other agents here.
        const lead = ui.div(c).row().h(28).px(10).gap(6).itemsCenter().rounded(7).hover(t.alpha_200).control();
        comp.icon(c, "users", .{ .size = 13, .color = t.pink_900 });
        ui.text(c, "Lead", .{ .size = 13, .weight = .medium, .color = t.pink_900 });
        lead.end();
        if (lead.hovered()) c.cursor = .hand;
        ui.tooltip(c, lead.interaction(), "A chat that can hand tasks to the other agents here, side by side");
        if (comp.press(lead)) sessions.startWith(a, ag.id, null, true);
        if (comp.outlineButton(c, "New chat", null)) sessions.startWith(a, ag.id, null, false);
    }
}

fn botList(a: *App, c: *ui.Context) void {
    const g = ui.div(c).column().wFull().gap(10);
    defer g.end();
    {
        const head = ui.div(c).row().wFull().px(2).gap(8).itemsCenter();
        defer head.end();
        ui.text(c, "Bots", .{ .size = 13, .weight = .medium });
        ui.spacer(c);
        if (a.bots.edit == null and comp.textButton(c, "New bot")) startEdit(a, a.store.data.bots.len);
    }
    const list = a.store.data.bots;
    const card = rows.card(c);
    defer card.end();
    if (list.len == 0 and a.bots.edit == null) rows.textRow(c, "No bots yet", "A bot is one of the agents above with a name and a manner of its own: a reviewer that only reads, a tester that runs the suite, a writer for the docs. It is told its manner as its sessions start.");
    for (list, 0..) |b, i| {
        c.keyed(i);
        if (i > 0) rows.sep(c, 60);
        if (a.bots.edit == i) form(a, c, i) else botRow(a, c, b, i);
    }
    if (a.bots.edit) |e| if (e >= list.len) {
        if (list.len > 0) rows.sep(c, 16);
        form(a, c, list.len);
    };
}

fn botRow(a: *App, c: *ui.Context, b: Bot, i: usize) void {
    const r = rows.row(c);
    defer r.end();
    tile(c, b.name, agentColor(b.agent), false);
    {
        const col = ui.div(c).column().grow().w(0).gap(3);
        defer col.end();
        {
            const line = ui.div(c).row().gap(8).itemsCenter();
            defer line.end();
            ui.text(c, b.name, .{ .size = 14, .weight = .medium });
            comp.pill(c, a.agentName(b.agent), agentColor(b.agent));
            if (b.lead) comp.pill(c, "Lead", t.pink_900);
            if (b.folder.len > 0) ui.text(c, std.fs.path.basename(b.folder), .{ .size = 12, .color = t.gray_700 });
        }
        const d = ui.div(c).wFull().clip();
        defer d.end();
        const manner = std.mem.trim(u8, b.persona, " \r\n\t");
        ui.text(c, if (manner.len > 0) firstLine(manner) else "No manner of its own", .{ .size = 12, .color = t.gray_700 });
    }
    if (a.bots.edit == null and comp.textButton(c, "Edit")) startEdit(a, i);
    if (comp.outlineButton(c, "Chat", null)) {
        if (a.store.agent(b.agent) != null) sessions.startWith(a, b.agent, b.id, false);
    }
}

fn firstLine(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
}

/// The agents a bot can be: those not turned off.
fn choices(a: *App, ar: std.mem.Allocator) []const store_mod.Agent {
    var out: std.ArrayList(store_mod.Agent) = .empty;
    for (a.store.data.agents) |ag| if (!ag.off) out.append(ar, ag) catch {};
    return out.items;
}

fn startEdit(a: *App, i: usize) void {
    const s = &a.bots;
    s.edit = i;
    if (s.persona) |*p| p.deinit();
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const ags = choices(a, arena.allocator());
    s.agent = 0;
    s.folder = 0;
    s.lead = false;
    if (i < a.store.data.bots.len) {
        const b = a.store.data.bots[i];
        s.lead = b.lead;
        s.name.set(b.name);
        s.persona = ui.TextArea.init(a.gpa, b.persona);
        for (ags, 0..) |ag, j| if (std.mem.eql(u8, ag.id, b.agent)) {
            s.agent = j;
        };
        for (a.workspaces.items, 0..) |w, j| if (std.mem.eql(u8, w.path, b.folder)) {
            s.folder = j + 1;
        };
    } else {
        s.name.clear();
        s.persona = ui.TextArea.init(a.gpa, "");
        for (ags, 0..) |ag, j| if (std.mem.eql(u8, ag.id, a.defaultAgent())) {
            s.agent = j;
        };
    }
}

fn form(a: *App, c: *ui.Context, i: usize) void {
    const s = &a.bots;
    const adding = i >= a.store.data.bots.len;
    const col = ui.div(c).column().wFull().gap(14).p(16);
    defer col.end();
    ui.text(c, if (adding) "New bot" else "Edit bot", .{ .size = 14, .weight = .medium });
    const submitted = rows.field(c, "Name", &s.name, "Reviewer").submitted;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const ags = choices(a, ar);
    {
        const g = ui.div(c).column().wFull().gap(6);
        defer g.end();
        ui.text(c, "Agent", .{ .size = 12, .weight = .medium, .color = t.gray_900 });
        var names: std.ArrayList([]const u8) = .empty;
        for (ags) |ag| names.append(ar, ag.name) catch {};
        if (rows.segments(c, names.items, s.agent)) |j| s.agent = j;
    }
    {
        const g = ui.div(c).column().wFull().gap(6);
        defer g.end();
        ui.text(c, "Folder", .{ .size = 12, .weight = .medium, .color = t.gray_900 });
        var names: std.ArrayList([]const u8) = .empty;
        names.append(ar, "The open one") catch {};
        for (a.workspaces.items[0..@min(a.workspaces.items.len, 4)]) |w| names.append(ar, w.name) catch {};
        if (rows.segments(c, names.items, @min(s.folder, names.items.len - 1))) |j| s.folder = j;
    }
    {
        const g = ui.div(c).column().wFull().gap(6);
        defer g.end();
        ui.text(c, "Manner", .{ .size = 12, .weight = .medium, .color = t.gray_900 });
        const box = ui.div(c).column().wFull().rounded(10).bg(t.background_100).border(t.alpha_300).px(6).py(4);
        defer box.end();
        if (s.persona) |*p| _ = ui.textArea(c, p, .{
            .placeholder = "For example: you review changes. Read the diff, run the tests, and list what is wrong; don't edit files.",
            .lines = .{ 3, 10 },
            .bare = true,
            .size = 13,
        });
    }
    rows.footnote(c, "Claude Code and fx take the manner with the session; the other agents are told it ahead of the first prompt. Settings' instructions come first.");
    {
        const g = ui.div(c).row().wFull().gap(12).itemsCenter();
        defer g.end();
        rows.rowText(c, "Leads other agents", "It may hand tasks to the agents and bots here, side by side");
        if (comp.switchOn(c, s.lead)) s.lead = !s.lead;
    }
    const r = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer r.end();
    if (!adding and comp.textButton(c, "Remove")) return remove(a, i);
    ui.spacer(c);
    if (comp.outlineButton(c, "Cancel", null)) {
        s.edit = null;
        return;
    }
    if (comp.primaryButton(c, "Save", null) or submitted) save(a, i, ags);
}

fn save(a: *App, i: usize, ags: []const store_mod.Agent) void {
    const s = &a.bots;
    const name = std.mem.trim(u8, s.name.text(), " \t");
    if (name.len == 0 or ags.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const persona = if (s.persona) |*p| p.text(ar) else "";
    const folder = if (s.folder > 0 and s.folder <= a.workspaces.items.len) a.workspaces.items[s.folder - 1].path else "";
    const agent_id = ags[@min(s.agent, ags.len - 1)].id;
    var list: std.ArrayList(Bot) = .empty;
    list.appendSlice(ar, a.store.data.bots) catch return;
    const bot: Bot = .{
        .id = if (i < list.items.len) list.items[i].id else newId(a, ar, name),
        .name = name,
        .agent = agent_id,
        .persona = std.mem.trim(u8, persona, " \r\n\t"),
        .folder = folder,
        .lead = s.lead,
    };
    if (i < list.items.len) list.items[i] = bot else list.append(ar, bot) catch return;
    a.store.setBots(list.items);
    a.store.save();
    s.edit = null;
}

/// An id for a bot named `name`: its letters, and a number when taken.
fn newId(a: *App, ar: std.mem.Allocator, name: []const u8) []const u8 {
    var base: std.ArrayList(u8) = .empty;
    for (name) |ch| {
        if (std.ascii.isAlphanumeric(ch)) base.append(ar, std.ascii.toLower(ch)) catch {} else if (base.items.len > 0 and base.items[base.items.len - 1] != '-') base.append(ar, '-') catch {};
    }
    const stem = if (base.items.len > 0) std.mem.trim(u8, base.items, "-") else "bot";
    var id: []const u8 = stem;
    var n: usize = 2;
    while (a.store.bot(id) != null) : (n += 1) id = std.fmt.allocPrint(ar, "{s}-{d}", .{ stem, n }) catch return stem;
    return id;
}

fn remove(a: *App, i: usize) void {
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    var kept: std.ArrayList(Bot) = .empty;
    for (a.store.data.bots, 0..) |b, j| if (j != i) kept.append(arena.allocator(), b) catch return;
    a.store.setBots(kept.items);
    a.store.save();
    a.bots.edit = null;
}

