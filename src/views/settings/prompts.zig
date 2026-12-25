//! The Prompts page: prompts kept to be used again, each offered in the
//! composer as `/name`, everywhere or only in one folder or with one agent.
const std = @import("std");
const ui = @import("myzig").ui;
const App = @import("../../app/app.zig").App;
const t = @import("../../design/tokens.zig");
const comp = @import("../../design/components.zig");
const prompts = @import("../../app/prompts.zig");
const Prompt = @import("../../host/store.zig").Prompt;
const settings = @import("settings.zig");
const rows = @import("rows.zig");

pub fn draw(a: *App, c: *ui.Context) void {
    rows.pageTitle(c, "Prompts", "Prompts you use often. Type / and a name in the composer: its text goes in the draft, to send or change first.");
    const list = a.store.data.prompts;
    const edit = a.settings.prompt_edit;
    {
        const g = ui.div(c).column().wFull().gap(10);
        defer g.end();
        rows.countedTitle(c, "Yours", "", list.len);
        const card = rows.card(c);
        defer card.end();
        if (list.len == 0 and edit == null) rows.textRow(c, "No prompts yet", "Add one here, or save a draft from the composer's + menu");
        for (list, 0..) |p, i| {
            c.keyed(i);
            if (i > 0) rows.sep(c, 16);
            // The list may have changed: the next frame draws it.
            if (edit == i) {
                if (form(a, c, i)) return a.redraw();
            } else promptRow(a, c, p, i);
        }
        if (edit) |e| if (e >= list.len) {
            c.keyed(list.len);
            if (list.len > 0) rows.sep(c, 16);
            if (form(a, c, list.len)) return a.redraw();
        };
    }
    if (edit == null and comp.outlineButton(c, "Add a prompt", null)) startEdit(a, list.len);
}

fn promptRow(a: *App, c: *ui.Context, p: Prompt, i: usize) void {
    const r = rows.row(c);
    defer r.end();
    {
        const col = ui.div(c).column().grow().w(0).gap(2);
        defer col.end();
        {
            const line = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer line.end();
            ui.text(c, c.print("/{s}", .{p.slug}), .{ .size = 14 });
            if (p.folder.len > 0) comp.pill(c, std.fs.path.basename(p.folder), t.green_900);
            if (p.agent.len > 0) comp.pill(c, a.agentName(p.agent), t.amber_900);
        }
        const text = ui.div(c).wFull().clip();
        defer text.end();
        ui.text(c, prompts.firstLine(p.text), .{ .size = 13, .color = t.gray_900 });
    }
    if (a.settings.prompt_edit == null and comp.textButton(c, "Edit")) startEdit(a, i);
}

/// Opens the page on a new prompt that says `text`.
pub fn startWith(a: *App, text: []const u8) void {
    settings.openAt(a, .prompts);
    startEdit(a, a.store.data.prompts.len);
    a.settings.prompt_text.?.setText(text);
}

fn startEdit(a: *App, i: usize) void {
    const s = &a.settings;
    s.prompt_edit = i;
    s.clearNote(a.gpa);
    const p: Prompt = if (i < a.store.data.prompts.len) a.store.data.prompts[i] else .{ .slug = "", .text = "" };
    s.prompt_slug.set(p.slug);
    if (s.prompt_text) |*x| x.deinit();
    s.prompt_text = .init(a.gpa, p.text);
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    s.prompt_here = 0;
    for (folders(a, arena.allocator()), 0..) |f, j| if (p.folder.len > 0 and std.mem.eql(u8, f, p.folder)) {
        s.prompt_here = j;
    };
    s.prompt_agent = 0;
    for (a.store.data.agents, 1..) |ag, j| if (std.mem.eql(u8, ag.id, p.agent)) {
        s.prompt_agent = j;
    };
}

/// The folders to choose from, "" (every folder) first: the open ones, and
/// the one the edited prompt is kept to when it is not open.
fn folders(a: *App, ar: std.mem.Allocator) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    out.append(ar, "") catch return &.{};
    for (a.workspaces.items) |w| out.append(ar, w.path) catch {};
    if (a.settings.prompt_edit) |i| if (i < a.store.data.prompts.len) {
        const own = a.store.data.prompts[i].folder;
        for (out.items) |f| {
            if (std.mem.eql(u8, f, own)) break;
        } else out.append(ar, own) catch {};
    };
    return out.items;
}

/// The prompt being written. True once it closed (saved, removed or
/// cancelled): the list is another one then.
fn form(a: *App, c: *ui.Context, i: usize) bool {
    const s = &a.settings;
    const adding = i >= a.store.data.prompts.len;
    const col = ui.div(c).column().wFull().gap(14).p(16);
    defer col.end();
    ui.text(c, if (adding) "New prompt" else "Edit prompt", .{ .size = 14, .weight = .medium });
    const submitted = rows.field(c, "Name", &s.prompt_slug, "review").submitted;
    {
        const f = ui.div(c).column().wFull().gap(6);
        defer f.end();
        ui.text(c, "Prompt", .{ .size = 12, .weight = .medium, .color = t.gray_900 });
        _ = ui.textArea(c, &s.prompt_text.?, .{ .lines = .{ 4, 14 }, .size = 13, .placeholder = "Review the changes in this branch: look for…" });
    }
    const dirs = folders(a, c.alloc());
    const agents = a.store.data.agents;
    {
        const r = ui.div(c).row().wFull().gap(12);
        defer r.end();
        const dir_names = c.alloc().alloc([]const u8, dirs.len) catch return false;
        for (dirs, dir_names) |d, *n| n.* = if (d.len == 0) "Every folder" else std.fs.path.basename(d);
        const agent_names = c.alloc().alloc([]const u8, agents.len + 1) catch return false;
        agent_names[0] = "Every agent";
        for (agents, agent_names[1..]) |ag, *n| n.* = ag.name;
        choice(c, "Offered in", &s.prompt_here, dir_names, &s.prompt_here_box);
        choice(c, "With", &s.prompt_agent, agent_names, &s.prompt_agent_box);
    }
    const r = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer r.end();
    if (!adding and comp.textButton(c, "Remove")) {
        prompts.remove(a, i);
        s.prompt_edit = null;
        s.clearNote(a.gpa);
        return true;
    }
    ui.spacer(c);
    if (comp.outlineButton(c, "Cancel", null)) {
        s.prompt_edit = null;
        s.clearNote(a.gpa);
        return true;
    }
    if (!comp.primaryButton(c, "Save", null) and !submitted) return false;
    const text = s.prompt_text.?.text(a.gpa);
    defer a.gpa.free(text);
    const p: Prompt = .{
        .slug = prompts.slugOf(c.alloc(), s.prompt_slug.text()),
        .text = std.mem.trim(u8, text, " \r\n\t"),
        .folder = if (s.prompt_here < dirs.len) dirs[s.prompt_here] else "",
        .agent = if (s.prompt_agent > 0 and s.prompt_agent <= agents.len) agents[s.prompt_agent - 1].id else "",
    };
    if (prompts.save(a, i, p)) |why| {
        s.setNote(a.gpa, why, true);
        return false;
    }
    s.prompt_edit = null;
    s.setNote(a.gpa, a.print("Saved. Type /{s} in the composer to use it.", .{p.slug}), false);
    return true;
}

fn choice(c: *ui.Context, label: []const u8, on: *usize, names: []const []const u8, box: *ui.SelectState) void {
    const col = ui.div(c).column().grow().gap(6);
    defer col.end();
    ui.text(c, label, .{ .size = 12, .weight = .medium, .color = t.gray_900 });
    if (on.* >= names.len) on.* = 0;
    _ = ui.select(c, on, names, box, .{ .width = .fill, .size = 13 });
}
