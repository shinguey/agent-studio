//! What the master agent's read tools return: every workspace's agents, and
//! a chat in a few lines. Plain functions over the State (the master's
//! worker gets every workspace's events).

const std = @import("std");
const protocol = @import("protocol");

const types = protocol.types;
const Allocator = std.mem.Allocator;

/// list_agents: one line per chat of every other workspace.
/// Which chats list_agents shows: of one workspace (0: all), in a state
/// ("busy", "waiting", "idle", "" for any), a page of them.
pub const Filter = struct {
    workspace: u32 = 0,
    state: []const u8 = "",
    offset: usize = 0,
    limit: usize = 50,
};

fn matches(c: *const protocol.Chat, state: []const u8) bool {
    const eql = std.mem.eql;
    if (state.len == 0 or eql(u8, state, "any")) return true;
    if (eql(u8, state, "waiting")) return c.run.phase.waiting();
    if (eql(u8, state, "busy")) return c.run.phase.busy();
    if (eql(u8, state, "idle")) return c.run.phase == .idle;
    return true;
}

pub fn listAgents(gpa: Allocator, st: *const protocol.State) ![]const u8 {
    return listAgentsFiltered(gpa, st, .{});
}

pub fn listAgentsFiltered(gpa: Allocator, st: *const protocol.State, f: Filter) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var any = false;
    var n: usize = 0; // chats that match, before the page
    var shown: usize = 0;
    for (st.workspaces.items) |ws| {
        if (ws.master) continue;
        if (f.workspace != 0 and ws.id != f.workspace) continue;
        var header = false;
        for (ws.chats.items) |c| {
            if (!matches(c, f.state)) continue;
            n += 1;
            if (n <= f.offset or shown >= @max(f.limit, 1)) continue;
            shown += 1;
            if (!header) {
                header = true;
                try out.print(gpa, "Workspace {d} \"{s}\" ({s}, worker {t})\n", .{ ws.id, ws.name, if (ws.root.len > 0) ws.root else "no folder", ws.worker });
            }
            any = true;
            const model = if (c.last_turn) |t| types.models[@min(t.model, types.models.len - 1)].name else "-";
            const state: []const u8 = switch (c.run.phase) {
                .idle => "idle",
                .waiting_approval => "WAITING FOR THE USER'S APPROVAL",
                .waiting_answer => "WAITING FOR THE USER'S ANSWERS",
                else => c.run.label,
            };
            const kind: []const u8 = switch (c.kind) {
                .normal => "",
                .delegate => " (subagent)",
                .fork => " (fork)",
                .watch => " (a watch's checks)",
            };
            try out.print(gpa, "  chat {d}{s}: \"{s}\" - {s} - {d} prompts, {d} LLM calls, ${d:.4}, model {s}\n", .{
                c.id, kind, c.title, state, c.promptCount(), c.turns, c.totalCost(), model,
            });
        }
    }
    if (!any) try out.appendSlice(gpa, "(no chats)\n");
    if (n > f.offset + shown) try out.print(gpa, "({d} more: offset {d})\n", .{ n - f.offset - shown, f.offset + shown });
    return out.items;
}

/// The workspaces tool: every workspace (`me`: the asking one), then the chats
/// that are not idle, then the latest of each.
pub fn workspacesView(gpa: Allocator, st: *const protocol.State, me: u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const my_ws = st.workspace(me);
    const is_master = if (my_ws) |w| w.master else false;
    const my_group = if (my_ws) |w| w.group else "default";
    for (st.workspaces.items) |ws| {
        if (ws.archived) continue;
        if (!is_master and !ws.master and !st.groupsCanCommunicate(my_group, ws.group)) continue;
        var busy: usize = 0;
        var waiting: usize = 0;
        for (ws.chats.items) |c| {
            if (c.run.phase.waiting()) waiting += 1 else if (c.run.phase.busy()) busy += 1;
        }
        const unread_inbox = st.inboxUnreadCount(ws.id);
        const grp_tag = if (!std.ascii.eqlIgnoreCase(ws.group, "default")) try std.fmt.allocPrint(gpa, " [group:{s}]", .{ws.group}) else "";
        try out.print(gpa, "Workspace {d} \"{s}\"{s}{s}{s}: {s}, {d} chats ({d} at work, {d} waiting for the user){s}\n", .{
            ws.id,                                    ws.name,
            if (ws.id == me) " (this one)" else "",   if (ws.master) " (the master agent's)" else "",
            grp_tag,
            if (ws.root.len > 0) ws.root else "no folder", ws.chats.items.len,
            busy,                                     waiting,
            if (unread_inbox > 0) try std.fmt.allocPrint(gpa, ", {d} unread inbox", .{unread_inbox}) else "",
        });
        // its chats of the user's: those at work, then the latest few
        var shown: usize = 0;
        var k = ws.chats.items.len;
        while (k > 0) {
            k -= 1;
            const c = ws.chats.items[k];
            if (c.parent != 0 or c.kind == .watch) continue;
            // (a named chat is always listed: agents address it by its name)
            if (shown >= 8 and c.name.len == 0) continue;
            if (c.name.len == 0) shown += 1;
            const state: []const u8 = switch (c.run.phase) {
                .idle => "idle",
                .waiting_approval => "waiting for the user's approval",
                .waiting_answer => "waiting for the user's answers",
                else => c.run.label,
            };
            try out.print(gpa, "  chat {d}{s}{s} \"{s}\" - {s}\n", .{ c.id, if (c.name.len > 0) " @" else "", c.name, cut(c.title, 80), state });
        }
    }
    const global_unread = st.inboxUnreadCount(0);
    if (global_unread > 0) try out.print(gpa, "Global HQ inbox: {d} unread item(s)\n", .{global_unread});
    if (is_master and st.goals.items.len > 0) {
        var active_goals: usize = 0;
        for (st.goals.items) |g| if (g.status == .active) {
            if (active_goals == 0) try out.appendSlice(gpa, "Active Goals:\n");
            active_goals += 1;
            try out.print(gpa, "  goal #{d} \"{s}\" [group:{s}] ({d}/{d} tasks done)\n", .{ g.id, cut(g.title, 70), g.group, g.doneCount(), g.tasks.len });
        };
    }
    if (st.workspaces.items.len == 0) try out.appendSlice(gpa, "(no workspaces)\n");
    return out.items;
}

/// read_chat: the last `last` messages of a chat, as short lines.
pub fn readChat(gpa: Allocator, st: *const protocol.State, chat_id: u32, last: usize) ![]const u8 {
    const c = st.chat(chat_id) orelse return error.UnknownChat;
    var out: std.ArrayList(u8) = .empty;
    try out.print(gpa, "Chat {d} \"{s}\", {s}\n", .{ c.id, c.title, if (c.run.phase == .idle) "idle" else c.run.label });
    const msgs = c.messages.items;
    const from = msgs.len -| @max(last, 1);
    if (from > 0) try out.print(gpa, "({d} earlier messages)\n", .{from});
    for (msgs[from..]) |m| switch (m) {
        .user => |u| try out.print(gpa, "USER: {s}\n", .{cut(u.text, 600)}),
        .agent => |t| if (t.len > 0) try out.print(gpa, "AGENT: {s}\n", .{cut(t, 1200)}),
        .tool => |t| try out.print(gpa, "TOOL {s} [{t}{s}]: {s} -> {s}\n", .{
            t.name, t.status, if (t.approval == .pending) ", waiting for approval" else "", cut(t.input, 200), cut(t.output, 300),
        }),
        .ask => |a| try out.print(gpa, "QUESTIONS to the user ({d}), {t}\n", .{ a.questions.len, a.state }),
        .notice => |n| try out.print(gpa, "NOTICE: {s}\n", .{cut(n, 300)}),
        .summary => |p| try out.print(gpa, "(prompt {s}: {d} LLM calls, ${d:.4})\n", .{ if (p.stopped) "stopped" else "done", p.turns, p.cost }),
        .compacted => |k| try out.print(gpa, "(context compacted: {d} -> about {d} tokens) SUMMARY: {s}\n", .{ k.tokens_before, k.tokens_after, cut(k.text, 1200) }),
        .thinking, .turn => {},
    };
    return out.items;
}

fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

test "the master's view" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var st: protocol.State = .init(gpa);
    try st.apply(1, .{ .workspace_added = .{ .id = 1, .name = "Web" } });
    try st.apply(2, .{ .workspace_added = .{ .id = 2, .name = "Boss", .master = true } });
    try st.apply(3, .{ .chat_added = .{ .id = 3, .workspace = 1, .title = "Fix the build" } });
    try st.apply(4, .{ .message_added = .{ .chat = 3, .index = 0, .msg = .{ .user = .{ .text = "fix it" } } } });
    try st.apply(5, .{ .message_added = .{ .chat = 3, .index = 1, .msg = .{ .tool = .{ .name = "bash", .input = "zig build", .approval = .pending } } } });
    try st.apply(6, .{ .run_status = .{ .chat = 3, .status = .{ .phase = .waiting_approval, .label = "Needs approval" } } });
    const list = try listAgents(gpa, &st);
    try std.testing.expect(std.mem.indexOf(u8, list, "chat 3: \"Fix the build\" - WAITING FOR THE USER'S APPROVAL") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "Boss") == null);
    const read = try readChat(gpa, &st, 3, 10);
    try std.testing.expect(std.mem.indexOf(u8, read, "TOOL bash [running, waiting for approval]: zig build") != null);
}
