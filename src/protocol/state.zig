//! The state both sides build from the events: workspaces, chats and their
//! messages, MCP servers, permissions. `apply` is the only way it changes,
//! on the server as in the UI.

const std = @import("std");
const heap = @import("heap");
const types = @import("types.zig");
const protocol = @import("protocol.zig");
const Event = protocol.Event;
const Message = types.Message;

/// What the agent loop of a chat is doing.
pub const RunPhase = enum {
    idle,
    /// Between steps (calling the LLM).
    running,
    thinking,
    writing,
    /// The model writes a tool call.
    calling,
    /// A tool runs.
    tool,
    /// The model writes its questions.
    asking,
    waiting_answer,
    waiting_approval,

    pub fn busy(p: RunPhase) bool {
        return p != .idle;
    }
    pub fn waiting(p: RunPhase) bool {
        return p == .waiting_answer or p == .waiting_approval;
    }
};

pub const RunStatus = struct {
    phase: RunPhase = .idle,
    /// "Running bash", "Needs approval"...
    label: []const u8 = "Idle",
    /// Number of the LLM call in progress; 0: none.
    turn: u32 = 0,
    model: u8 = 0,
    thinking: types.Thinking = .medium,
    /// Totals of the prompt so far (finished turns).
    prompt: types.PromptInfo = .{},
    /// Seconds already spent when the event was sent. The UI adds the
    /// time since it received it (the clocks of the two machines differ).
    prompt_elapsed: f64 = 0,
    turn_elapsed: f64 = 0,
    wait_elapsed: f64 = 0,
    /// Times the run went on after the server or its worker restarted (the
    /// hub stops it after a few: something keeps failing).
    resumes: u8 = 0,
    /// What the whole chat has cost so far (its calls and side questions),
    /// filled in by the hub: a client that has not loaded the chat has no
    /// totals of its own (null: an older hub).
    total: ?f64 = null,
    total_unknown: bool = false,
};

/// normal: the user's; delegate: a subagent with a task (fresh history);
/// fork: a subagent that goes on from its parent's history.
pub const ChatKind = enum { normal, delegate, fork, watch };

pub const Chat = struct {
    id: u32,
    workspace: u32,
    title: []const u8,
    /// Its short name (Event.chat_named; "": none).
    name: []const u8 = "",
    /// What it does or did last, in a line, and the tool call that waits
    /// for an approval (Event.chat_glance).
    glance: []const u8 = "",
    glance_approve: ?u32 = null,
    /// A subagent: the chat that started it (0: none).
    parent: u32 = 0,
    kind: ChatKind = .normal,
    /// A fork: how many of the parent's messages its history starts with.
    fork_at: u32 = 0,
    messages: std.ArrayList(Message) = .empty,
    /// Sum of every LLM call of the chat.
    usage: types.Usage = .{},
    cost: f64 = 0,
    /// Some call's cost is not known (a model without a price): `cost` is
    /// less than was spent.
    cost_unknown: bool = false,
    seconds: f64 = 0,
    turns: u32 = 0,
    /// Tokens of the conversation itself (without system prompt and tools).
    history: u64 = 0,
    last_turn: ?types.TurnInfo = null,
    last_prompt: ?types.PromptInfo = null,
    run: RunStatus = .{},
    /// Its clock when `run` arrived, in seconds (the app: its own; the hub:
    /// Unix time, to age the run's times in the structure it sends).
    run_at: f64 = 0,
    /// What the chat has cost, as the hub last said (chat_added in the
    /// structure, each run_status): kept when the chat is not loaded, or
    /// unloaded (`cost` is then 0). null: not known.
    cost_hub: ?f64 = null,
    cost_hub_unknown: bool = false,
    /// Tool outputs of the messages before this one are not sent to the
    /// model any more (context editing).
    cleared_before: u32 = 0,
    /// Its messages are here. A client that loads chats on demand (State.lazy)
    /// has them only for the chats it opened: the others are what the sidebar
    /// shows (title, run), their counts and totals are 0.
    loaded: bool = true,
    /// A run finished since the user last looked at it (Event.chat_unread).
    unread: bool = false,
    /// Its background tasks (in the state's allocator: not messages, a chat
    /// not loaded has them too).
    tasks: std.ArrayList(types.BgTask) = .empty,
    /// A task that ends prompts its model by itself.
    tasks_auto: bool = true,
    /// Its agent explores and proposes, and changes nothing until the user
    /// approves its plan (a subagent of it too).
    plan_mode: bool = false,
    /// When its agent asks before using a tool (null: as its parent's chat,
    /// else the server's mode).
    perm_mode: ?types.PermMode = null,
    /// A subagent running on its own: its parent is to be told when it ends.
    report_parent: bool = false,
    /// The agent's task list (same memory as `tasks`).
    todos: []const types.Todo = &.{},
    /// What the user sent while the agent worked, not read yet (same memory).
    queue: []const types.Queued = &.{},
    /// Made for another workspace's agent (ask_workspace): its chat, how many
    /// requests led here, whether it waits to be told of the end.
    from_chat: u32 = 0,
    hops: u8 = 0,
    request_open: bool = false,
    /// A chat to talk about that one (Command.companion_create).
    companion_of: u32 = 0,
    /// Its own git worktree (its subagents work in it too).
    worktree: ?types.Worktree = null,
    /// Its side questions and their answers (/btw; same memory), and what
    /// they all cost (not in `cost`: no message carries it).
    side: []const types.SideAnswer = &.{},
    side_cost: f64 = 0,
    /// Its watches, and what their checks found (the latest; same memory).
    watches: std.ArrayList(types.Watch) = .empty,
    watch_records: std.ArrayList(WatchRecordOf) = .empty,
    /// Where its messages live when it was loaded on demand (freed with them);
    /// null: in the state's allocator.
    arena: ?*std.heap.ArenaAllocator = null,

    /// What the chat cost: its model calls and its side questions.
    pub fn totalCost(c: *const Chat) f64 {
        return c.cost + c.side_cost;
    }

    pub fn promptCount(c: *const Chat) usize {
        var n: usize = 0;
        for (c.messages.items) |m| {
            if (m == .user) n += 1;
        }
        return n;
    }

    pub fn runningTasks(c: *const Chat) usize {
        var n: usize = 0;
        for (c.tasks.items) |t| {
            if (t.state == .running) n += 1;
        }
        return n;
    }

    pub fn task(c: *const Chat, id: u32) ?types.BgTask {
        for (c.tasks.items) |t| if (t.id == id) return t;
        return null;
    }

    pub fn watch(c: *const Chat, id: u32) ?types.Watch {
        for (c.watches.items) |x| if (x.id == id) return x;
        return null;
    }

    pub fn activeWatches(c: *const Chat) usize {
        var n: usize = 0;
        for (c.watches.items) |x| {
            if (x.state != .ended) n += 1;
        }
        return n;
    }

    pub fn toolCount(c: *const Chat) usize {
        var n: usize = 0;
        for (c.messages.items) |m| {
            if (m == .tool or m == .ask) n += 1;
        }
        return n;
    }
};

/// A check of watch `watch` of the chat.
pub const WatchRecordOf = struct { watch: u32, record: types.WatchRecord };

/// What a chat keeps of its watches' checks.
pub const max_watch_records = 300;

pub const WorkerState = enum { stopped, starting, running, crashed };

pub const Workspace = struct {
    id: u32,
    name: []const u8,
    /// The master agent's workspace.
    master: bool = false,
    /// Its folder ("": none, simulated tools).
    root: []const u8 = "",
    worker: WorkerState = .stopped,
    worker_pid: u32 = 0,
    worker_detail: []const u8 = "",
    /// UI only: unfolded in the sidebar.
    open: bool = true,
    /// The master agent's: when it is prompted by itself.
    triggers: types.MasterTriggers = .{},
    /// Per-workspace inbox auto-pickup setting (off by default).
    inbox: types.InboxSetting = .{},
    /// Isolation group (e.g. "default", "work", "personal").
    group: []const u8 = "default",
    /// Archived workspaces stay searchable on demand while hidden from active lists.
    archived: bool = false,
    chats: std.ArrayList(*Chat) = .empty,
};

pub const State = struct {
    gpa: std.mem.Allocator,
    workspaces: std.ArrayList(*Workspace) = .empty,
    /// Persistent inbox items across all workspaces (target_workspace == 0: global HQ).
    inbox: std.ArrayList(types.InboxItem) = .empty,
    /// Accept/dismiss counts for dream/proactive inbox proposals.
    inbox_stats: types.InboxStats = .{},
    /// Long-term Goals / Visions above individual workspaces.
    goals: std.ArrayList(types.Goal) = .empty,
    /// Per-group isolation & provider allowlist policies.
    group_policies: []const types.GroupPolicy = &.{},
    /// Scheduled personal routines (briefings, weekly roll-ups, stale checks).
    routines: std.ArrayList(types.Routine) = .empty,
    /// Outbound webhook / Telegram alert hook configuration.
    alerts: types.AlertConfig = .{},
    /// Enterprise Microsoft Teams bridge configuration.
    teams: types.TeamsConfig = .{},
    /// Unified one-shot reminders, "Waiting on X", and "Promised X" commitments.
    followups: std.ArrayList(types.FollowUp) = .empty,
    /// Cache-safe role model tiers & soft spend guardrails.
    model_policy: types.ModelPolicy = .{},
    /// Pluggable Voice / Audio STT settings.
    stt: types.SttConfig = .{},
    mcp: []const types.McpServer = &.{},
    /// The MCP variables with a value in the server's secret store (names).
    mcp_secrets: []const []const u8 = &.{},
    ssh_hosts: []const types.SshHost = &.{},
    /// The server's mode: of the chats that have none of their own.
    perm_mode: types.PermMode = .ask_writes,
    rules: []const types.Rule = &.{},
    /// The agents keep notes across chats (memory_setting).
    memory_on: bool = true,
    /// A chat that waits for the user with no app connected (types.Unattended).
    unattended: types.Unattended = .{},
    /// When memory dreams run by themselves (dream_setting).
    dream: types.DreamSetting = .{},
    /// seq of the last event applied.
    seq: u64 = 0,
    /// Streamed texts we own: address -> capacity (appends in place).
    grow: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// The chats added are not loaded (a client that loads chats on demand:
    /// loadChat, unloadChat); their message events are ignored until then.
    lazy: bool = false,
    /// Each chat added gets an arena of its own for its messages (the
    /// worker: a chat that is removed gives its memory back).
    chat_arenas: bool = false,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{ .gpa = gpa };
    }

    /// When a chat's agent asks before using a tool: the chat's own mode,
    /// else its parent's (a subagent's), else the server's.
    pub fn permModeOf(s: *const State, c0: *const Chat) types.PermMode {
        var c = c0;
        for (0..16) |_| {
            if (c.perm_mode) |m| return m;
            if (c.parent == 0) break;
            c = s.chat(c.parent) orelse break;
        }
        return s.perm_mode;
    }

    /// True if isolation group `grp` is permitted to interact with Enterprise Microsoft Teams.
    pub fn teamsAllowsGroup(s: *const State, grp: []const u8) bool {
        if (!s.teams.enabled) return false;
        const g = if (grp.len > 0) grp else "default";
        for (s.teams.allowed_groups) |ag| {
            if (std.ascii.eqlIgnoreCase(ag, "*") or std.ascii.eqlIgnoreCase(ag, g)) return true;
        }
        return false;
    }

    pub fn teamsAllowsWorkspace(s: *const State, ws_id: u32) bool {
        if (!s.teams.enabled) return false;
        const ws = s.workspace(ws_id) orelse return false;
        if (ws.master) return s.teams.allowed_groups.len > 0;
        return s.teamsAllowsGroup(ws.group);
    }

    pub fn m365AllowsWorkspace(s: *const State, ws_id: u32) bool {
        if (!s.teamsAllowsWorkspace(ws_id)) return false;
        return s.teams.m365_calendar or s.teams.m365_mail_read or s.teams.m365_mail_draft or s.teams.m365_transcripts;
    }

    pub fn chat(s: *const State, id: u32) ?*Chat {
        for (s.workspaces.items) |ws| {
            for (ws.chats.items) |c| if (c.id == id) return c;
        }
        return null;
    }

    /// The chat named `name` (a leading '@' is left out).
    pub fn chatByName(s: *const State, name0: []const u8) ?*Chat {
        const name = if (std.mem.startsWith(u8, name0, "@")) name0[1..] else name0;
        if (name.len == 0) return null;
        for (s.workspaces.items) |ws| {
            for (ws.chats.items) |c| if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }

    /// A chat by its id ("12") or its name ("reviewer", "@reviewer").
    pub fn chatByRef(s: *const State, ref: []const u8) ?*Chat {
        const t = std.mem.trim(u8, ref, " \t\r\n");
        if (std.fmt.parseInt(u32, t, 10)) |id| return s.chat(id) else |_| return s.chatByName(t);
    }

    pub fn workspace(s: *const State, id: u32) ?*Workspace {
        for (s.workspaces.items) |ws| if (ws.id == id) return ws;
        return null;
    }

    pub fn inboxItem(s: *const State, id: u64) ?*types.InboxItem {
        for (s.inbox.items) |*it| if (it.id == id) return it;
        return null;
    }

    pub fn inboxItemConst(s: *const State, id: u64) ?types.InboxItem {
        for (s.inbox.items) |it| if (it.id == id) return it;
        return null;
    }

    /// Count of unread inbox items (ws_filter == null: all workspaces + global).
    pub fn inboxUnreadCount(s: *const State, ws_filter: ?u32) usize {
        var n: usize = 0;
        for (s.inbox.items) |it| {
            if (it.state != .unread) continue;
            if (ws_filter) |ws| if (it.target_workspace != ws) continue;
            n += 1;
        }
        return n;
    }

    /// Count of open inbox items (unread, read, in_progress).
    pub fn inboxOpenCount(s: *const State, ws_filter: ?u32) usize {
        var n: usize = 0;
        for (s.inbox.items) |it| {
            if (!it.isOpen()) continue;
            if (ws_filter) |ws| if (it.target_workspace != ws) continue;
            n += 1;
        }
        return n;
    }

    pub fn goalItem(s: *const State, id: u64) ?*types.Goal {
        for (s.goals.items) |*g| if (g.id == id) return g;
        return null;
    }

    pub fn goalConst(s: *const State, id: u64) ?types.Goal {
        for (s.goals.items) |g| if (g.id == id) return g;
        return null;
    }

    pub fn goalBySlug(s: *const State, slug: []const u8) ?types.Goal {
        for (s.goals.items) |g| if (std.ascii.eqlIgnoreCase(g.slug, slug)) return g;
        return null;
    }

    pub fn activeGoalCount(s: *const State) usize {
        var n: usize = 0;
        for (s.goals.items) |g| if (g.status == .active) {
            n += 1;
        };
        return n;
    }

    pub fn followup(s: *State, id: u64) ?*types.FollowUp {
        for (s.followups.items) |*f| if (f.id == id) return f;
        return null;
    }

    pub fn followupConst(s: *const State, id: u64) ?types.FollowUp {
        for (s.followups.items) |f| if (f.id == id) return f;
        return null;
    }

    pub fn openFollowUpCount(s: *const State) usize {
        var n: usize = 0;
        for (s.followups.items) |f| if (f.isOpen()) {
            n += 1;
        };
        return n;
    }

    pub fn groupPolicy(s: *const State, group: []const u8) ?types.GroupPolicy {
        const g = if (group.len > 0) group else "default";
        for (s.group_policies) |p| if (std.ascii.eqlIgnoreCase(p.group, g)) return p;
        return null;
    }

    /// True if workspaces in group `a` and group `b` may share memory, inbox,
    /// cross-workspace asks, or Goal dispatches.
    pub fn groupsCanCommunicate(s: *const State, a0: []const u8, b0: []const u8) bool {
        const a = if (a0.len > 0) a0 else "default";
        const b = if (b0.len > 0) b0 else "default";
        if (std.ascii.eqlIgnoreCase(a, b)) return true;
        if (s.groupPolicy(a)) |pa| {
            for (pa.bridge_groups) |bg| if (std.ascii.eqlIgnoreCase(bg, b)) return true;
        }
        if (s.groupPolicy(b)) |pb| {
            for (pb.bridge_groups) |bg| if (std.ascii.eqlIgnoreCase(bg, a)) return true;
        }
        return false;
    }

    /// True if `provider_name` ("openai", "gemini", "anthropic", "deepseek") is permitted by `group`.
    pub fn groupAllowsProvider(s: *const State, group: []const u8, provider_name: []const u8) bool {
        const pol = s.groupPolicy(group) orelse return true;
        if (pol.allowed_providers.len == 0) return true;
        for (pol.allowed_providers) |allow| {
            if (std.ascii.eqlIgnoreCase(allow, provider_name)) return true;
        }
        return false;
    }

    /// True if `model_idx` is permitted by `group`'s provider/model allowlist.
    pub fn groupAllowsModel(s: *const State, group: []const u8, model_idx: u8) bool {
        const pol = s.groupPolicy(group) orelse return true;
        if (pol.allowed_providers.len == 0) return true;
        if (model_idx >= types.models.len) return false;
        const m = types.models[model_idx];
        const prov = @tagName(m.provider);
        for (pol.allowed_providers) |allow| {
            if (std.ascii.eqlIgnoreCase(allow, prov) or std.ascii.eqlIgnoreCase(allow, m.name)) return true;
        }
        return false;
    }

    pub fn serverOf(s: *const State, tool: []const u8) ?usize {
        for (s.mcp, 0..) |srv, i| {
            for (srv.tools) |t| if (std.mem.eql(u8, t, tool)) return i;
        }
        return null;
    }

    pub const McpRef = struct { server: usize, def: types.McpTool };

    /// A tool of a real MCP server, by the name the agent calls.
    pub fn mcpTool(s: *const State, name: []const u8) ?McpRef {
        for (s.mcp, 0..) |srv, i| {
            for (srv.defs) |d| if (std.mem.eql(u8, d.name, name)) return .{ .server = i, .def = d };
        }
        return null;
    }

    pub fn riskOf(s: *const State, tool: []const u8) types.Risk {
        if (s.mcpTool(tool)) |ref| return if (ref.def.read_only) .read else .external;
        // an MCP tool not known yet: nothing says it is harmless
        if (std.mem.indexOf(u8, tool, "__") != null) return .external;
        return types.riskOf(tool);
    }

    pub fn mcpEnabledCount(s: *const State) usize {
        var n: usize = 0;
        for (s.mcp) |srv| {
            if (srv.enabled) n += 1;
        }
        return n;
    }

    /// System prompt + the tools of the enabled servers that are declared.
    pub fn baseTokens(s: *const State) u64 {
        var n: u64 = types.system_tokens;
        for (s.mcp) |srv| {
            if (srv.enabled and !s.mcpHidden(srv)) n += srv.schema_tokens;
        }
        return n;
    }

    /// The server's tools wait for tool_search (types.McpExposure).
    pub fn mcpHidden(s: *const State, srv: types.McpServer) bool {
        if (!srv.isReal() or !srv.enabled) return false;
        switch (srv.exposure) {
            .always => return false,
            .on_demand => return true,
            .auto => {
                var total: u64 = 0;
                for (s.mcp) |x| {
                    if (x.isReal() and x.enabled and x.exposure == .auto) total += x.schema_tokens;
                }
                return total > types.mcp_auto_hide_tokens;
            },
        }
    }

    pub fn contextTokens(s: *const State, c: *const Chat) u64 {
        // a real model counted it: what its last call read and wrote
        if (c.last_turn) |t| {
            if (t.model < types.models.len and types.models[t.model].provider != .mock) return t.context;
        }
        // the mock: an estimate (system prompt, tool definitions, the chat)
        return s.baseTokens() + c.history;
    }

    pub const ApplyError = error{ OutOfMemory, UnknownChat, UnknownWorkspace, BadIndex };

    /// Where the messages of `c` allocate.
    fn chatAlloc(s: *const State, c: *const Chat) std.mem.Allocator {
        return if (c.arena) |a| a.allocator() else s.gpa;
    }

    /// The messages of chat `id` (the server's `chat` message), which live in
    /// `arena` (the chat owns it from now on; unloadChat frees it). Its counts
    /// and totals are made again from them.
    pub fn loadChat(s: *State, id: u32, arena: *std.heap.ArenaAllocator, messages: []const Message, cleared_before: u32) ApplyError!void {
        const c = s.chat(id) orelse return error.UnknownChat;
        s.unloadChat(id);
        c.arena = arena;
        c.loaded = true;
        try c.messages.ensureTotalCapacity(arena.allocator(), messages.len);
        for (messages, 0..) |m, i| try s.apply(s.seq, .{ .message_added = .{ .chat = id, .index = @intCast(i), .msg = m } });
        c.cleared_before = cleared_before;
    }

    /// The chat keeps what the sidebar shows; its messages go (and their
    /// memory, if it was loaded on demand).
    pub fn unloadChat(s: *State, id: u32) void {
        const c = s.chat(id) orelse return;
        // (the texts that grew in place: their memory is going)
        for (c.messages.items) |m| switch (m) {
            .agent => |text| _ = s.grow.remove(@intFromPtr(text.ptr)),
            .thinking => |t| _ = s.grow.remove(@intFromPtr(t.text.ptr)),
            else => {},
        };
        if (c.arena) |a| {
            a.deinit();
            heap.gpa.destroy(a);
        }
        c.arena = null;
        c.messages = .empty;
        c.usage = .{};
        c.cost = 0;
        c.cost_unknown = false;
        c.seconds = 0;
        c.turns = 0;
        c.history = 0;
        c.last_turn = null;
        c.last_prompt = null;
        c.cleared_before = 0;
        c.loaded = false;
    }

    /// A removed chat's messages and their arena (chat_arenas).
    fn freeChatArena(s: *State, c: *Chat) void {
        const a = c.arena orelse return;
        for (c.messages.items) |m| switch (m) {
            .agent => |text| _ = s.grow.remove(@intFromPtr(text.ptr)),
            .thinking => |t| _ = s.grow.remove(@intFromPtr(t.text.ptr)),
            else => {},
        };
        c.messages = .empty;
        c.arena = null;
        a.deinit();
        heap.gpa.destroy(a);
    }

    /// Every chat's messages (a process that ends, in a leak check).
    pub fn freeChatArenas(s: *State) void {
        for (s.workspaces.items) |ws| for (ws.chats.items) |c| s.freeChatArena(c);
    }

    /// The allocator of chat `id`'s messages (null: no such chat).
    pub fn chatAllocOf(s: *const State, id: u32) ?std.mem.Allocator {
        const c = s.chat(id) orelse return null;
        return s.chatAlloc(c);
    }

    /// A new arena for a chat loaded on demand (loadChat takes it).
    pub fn newChatArena() !*std.heap.ArenaAllocator {
        const a = try heap.gpa.create(std.heap.ArenaAllocator);
        a.* = .init(heap.gpa);
        return a;
    }

    /// Folds an event that has no seq (a live delta) into the state.
    pub fn applyLive(s: *State, ev: Event) ApplyError!void {
        return s.apply(s.seq, ev);
    }

    /// Folds one event into the state.
    pub fn apply(s: *State, seq: u64, ev: Event) ApplyError!void {
        const gpa = s.gpa;
        s.seq = seq;
        // the messages of a chat that is not loaded: not here
        if (ev.isContent()) if (ev.chatId()) |id| if (s.chat(id)) |c| if (!c.loaded) return;
        switch (ev) {
            .workspace_added => |x| {
                const ws = try gpa.create(Workspace);
                ws.* = .{ .id = x.id, .name = x.name, .open = x.open, .root = x.root, .master = x.master };
                try s.workspaces.append(gpa, ws);
            },
            .chat_added => |x| {
                const ws = s.workspace(x.workspace) orelse return error.UnknownWorkspace;
                const c = try gpa.create(Chat);
                c.* = .{ .id = x.id, .workspace = x.workspace, .title = x.title, .parent = x.parent, .kind = x.kind, .fork_at = x.fork_at, .from_chat = x.from_chat, .hops = x.hops, .companion_of = x.companion_of, .loaded = !s.lazy, .cost_hub = x.cost, .cost_hub_unknown = x.cost_unknown };
                if (s.chat_arenas) c.arena = try newChatArena();
                try ws.chats.append(gpa, c);
            },
            .workspace_renamed => |x| (s.workspace(x.workspace) orelse return error.UnknownWorkspace).name = x.name,
            .workspace_configured => |x| (s.workspace(x.workspace) orelse return error.UnknownWorkspace).root = x.root,
            .worker_status => |x| {
                const ws = s.workspace(x.workspace) orelse return error.UnknownWorkspace;
                ws.worker = x.state;
                ws.worker_pid = x.pid;
                ws.worker_detail = x.detail;
            },
            .workspace_removed => |x| {
                for (s.workspaces.items, 0..) |ws, i| if (ws.id == x.workspace) {
                    if (s.chat_arenas) for (ws.chats.items) |c| s.freeChatArena(c);
                    _ = s.workspaces.orderedRemove(i);
                    // drop inbox items targeted at the deleted workspace
                    var k: usize = 0;
                    while (k < s.inbox.items.len) {
                        if (s.inbox.items[k].target_workspace == x.workspace) {
                            _ = s.inbox.orderedRemove(k);
                        } else k += 1;
                    }
                    return;
                };
                return error.UnknownWorkspace;
            },
            .chat_renamed => |x| (s.chat(x.chat) orelse return error.UnknownChat).title = x.title,
            .chat_named => |x| (s.chat(x.chat) orelse return error.UnknownChat).name = x.name,
            .chat_glance => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                c.glance = x.text;
                c.glance_approve = x.approve;
            },
            .chat_unread => |x| (s.chat(x.chat) orelse return error.UnknownChat).unread = x.unread,
            .chat_removed => |x| {
                for (s.workspaces.items) |ws| {
                    for (ws.chats.items, 0..) |c, i| if (c.id == x.chat) {
                        if (s.chat_arenas) s.freeChatArena(c);
                        _ = ws.chats.orderedRemove(i);
                        return;
                    };
                }
                return error.UnknownChat;
            },
            .message_added => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                if (x.index != c.messages.items.len) return error.BadIndex;
                var m = x.msg;
                // a live thinking block is open while it streams
                if (m == .thinking and !m.thinking.done) m.thinking.expanded = true;
                try c.messages.append(s.chatAlloc(c), m);
                switch (m) {
                    .turn => |t| {
                        c.usage = c.usage.add(t.usage);
                        c.cost += t.cost;
                        if (t.cost_kind == .unknown) c.cost_unknown = true;
                        c.seconds += t.llm_seconds + t.tool_seconds;
                        c.turns += 1;
                        c.last_turn = t;
                        c.history = t.context -| s.baseTokens();
                    },
                    .summary => |p| c.last_prompt = p,
                    // the call that wrote the summary costs, it is no turn;
                    // what the model reads is now about the summary
                    .compacted => |k| {
                        c.usage = c.usage.add(k.usage);
                        c.cost += k.cost;
                        if (k.cost_kind == .unknown) c.cost_unknown = true;
                        c.seconds += k.seconds;
                        // (tokens_after counts the system prompt and tools, like a turn's context)
                        c.history = k.tokens_after -| s.baseTokens();
                    },
                    else => {},
                }
            },
            .text_delta => |x| {
                const m = try s.message(x.chat, x.index);
                if (m.* != .agent) return error.BadIndex;
                m.* = .{ .agent = try s.appendAt(s.chatAlloc(s.chat(x.chat).?), m.agent, x.at, x.text) };
            },
            .thinking_delta => |x| {
                const m = try s.message(x.chat, x.index);
                if (m.* != .thinking) return error.BadIndex;
                m.thinking.text = try s.appendAt(s.chatAlloc(s.chat(x.chat).?), m.thinking.text, x.at, x.text);
                m.thinking.seconds = x.seconds;
                m.thinking.tokens = x.tokens;
            },
            .thinking_done => |x| {
                const m = try s.message(x.chat, x.index);
                if (m.* != .thinking) return error.BadIndex;
                m.thinking.done = true;
                m.thinking.expanded = false;
                m.thinking.seconds = x.seconds;
                m.thinking.tokens = x.tokens;
                m.thinking.signature = x.signature;
                m.thinking.replay = x.replay;
            },
            .tool_updated => |x| {
                const m = try s.message(x.chat, x.index);
                if (m.* != .tool) return error.BadIndex;
                m.tool = x.tool;
            },
            .ask_updated => |x| {
                const m = try s.message(x.chat, x.index);
                if (m.* != .ask) return error.BadIndex;
                const a = m.ask;
                a.state = x.state;
                a.reply = x.reply;
                a.wait_seconds = x.wait_seconds;
                if (x.answers.len == a.answers.len) {
                    a.answers = try s.chatAlloc(s.chat(x.chat).?).dupe(types.Answer, x.answers);
                }
            },
            .run_status => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                c.run = x.status;
                if (x.status.total) |t| {
                    c.cost_hub = t;
                    c.cost_hub_unknown = x.status.total_unknown;
                }
            },
            .mcp_servers => |x| s.mcp = x.servers,
            .mcp_secrets => |x| s.mcp_secrets = x.names,
            .ssh_hosts => |x| s.ssh_hosts = x.hosts,
            .master_triggers => |x| (s.workspace(x.workspace) orelse return error.UnknownWorkspace).triggers = x.triggers,
            .chat_context => |x| (s.chat(x.chat) orelse return error.UnknownChat).cleared_before = x.cleared_before,
            .permissions => |x| {
                s.perm_mode = x.mode;
                s.rules = x.rules;
            },
            .memory_setting => |x| s.memory_on = x.on,
            .unattended_setting => |x| s.unattended = x,
            .dream_setting => |x| s.dream = x,
            .inbox_item => |x| {
                var item = x;
                item.subject = try gpa.dupe(u8, x.subject);
                item.body = try gpa.dupe(u8, x.body);
                item.outcome = try gpa.dupe(u8, x.outcome);
                for (s.inbox.items) |*old| if (old.id == item.id) {
                    old.* = item;
                    return;
                };
                try s.inbox.append(gpa, item);
            },
            .inbox_removed => |x| {
                for (s.inbox.items, 0..) |it, i| if (it.id == x.id) {
                    _ = s.inbox.orderedRemove(i);
                    return;
                };
            },
            .inbox_stats => |x| s.inbox_stats = x,
            .workspace_inbox => |x| (s.workspace(x.workspace) orelse return error.UnknownWorkspace).inbox = x.setting,
            .goal_updated => |x| {
                var g = x;
                g.slug = try gpa.dupe(u8, x.slug);
                g.title = try gpa.dupe(u8, x.title);
                g.summary = try gpa.dupe(u8, x.summary);
                g.group = try gpa.dupe(u8, x.group);
                const tasks = try gpa.alloc(types.GoalTask, x.tasks.len);
                for (x.tasks, tasks) |t0, *dst| {
                    var t = t0;
                    t.title = try gpa.dupe(u8, t0.title);
                    t.detail = try gpa.dupe(u8, t0.detail);
                    t.outcome = try gpa.dupe(u8, t0.outcome);
                    dst.* = t;
                }
                g.tasks = tasks;
                for (s.goals.items) |*old| if (old.id == g.id) {
                    old.* = g;
                    return;
                };
                try s.goals.append(gpa, g);
            },
            .goal_removed => |x| {
                for (s.goals.items, 0..) |g, i| if (g.id == x.id) {
                    _ = s.goals.orderedRemove(i);
                    return;
                };
            },
            .workspace_meta => |x| {
                const ws = s.workspace(x.workspace) orelse return error.UnknownWorkspace;
                ws.group = try gpa.dupe(u8, if (x.group.len > 0) x.group else "default");
                ws.archived = x.archived;
            },
            .group_policies => |x| {
                const out = try gpa.alloc(types.GroupPolicy, x.policies.len);
                for (x.policies, out) |p0, *dst| {
                    const provs = try gpa.alloc([]const u8, p0.allowed_providers.len);
                    for (p0.allowed_providers, provs) |s0, *d| d.* = try gpa.dupe(u8, s0);
                    const brs = try gpa.alloc([]const u8, p0.bridge_groups.len);
                    for (p0.bridge_groups, brs) |s0, *d| d.* = try gpa.dupe(u8, s0);
                    dst.* = .{
                        .group = try gpa.dupe(u8, p0.group),
                        .allowed_providers = provs,
                        .bridge_groups = brs,
                    };
                }
                s.group_policies = out;
            },
            .chat_moved => |x| {
                const from_ws = s.workspace(x.from_workspace);
                const to_ws = s.workspace(x.to_workspace);
                var moved_chat: ?*Chat = null;
                if (from_ws) |fw| {
                    for (fw.chats.items, 0..) |c, i| if (c.id == x.chat) {
                        moved_chat = fw.chats.orderedRemove(i);
                        break;
                    };
                }
                if (moved_chat) |c| {
                    c.workspace = x.to_workspace;
                    if (to_ws) |tw| {
                        try tw.chats.append(gpa, c);
                    } else if (s.chat_arenas) {
                        s.freeChatArena(c);
                    }
                }
            },
            .routine_updated => |x| {
                var r = x;
                r.name = try gpa.dupe(u8, x.name);
                r.group = try gpa.dupe(u8, x.group);
                r.prompt = try gpa.dupe(u8, x.prompt);
                for (s.routines.items) |*old| if (old.id == r.id) {
                    old.* = r;
                    return;
                };
                try s.routines.append(gpa, r);
            },
            .routine_removed => |x| {
                for (s.routines.items, 0..) |r, i| if (r.id == x.id) {
                    _ = s.routines.orderedRemove(i);
                    return;
                };
            },
            .alert_setting => |x| {
                var a = x;
                a.webhook_url = try gpa.dupe(u8, x.webhook_url);
                a.telegram_chat_id = try gpa.dupe(u8, x.telegram_chat_id);
                s.alerts = a;
            },
            .teams_setting => |x| {
                var t = x;
                t.tenant_id = try gpa.dupe(u8, x.tenant_id);
                t.client_id = try gpa.dupe(u8, x.client_id);
                t.self_chat_id = try gpa.dupe(u8, x.self_chat_id);
                t.workflow_webhook_url = try gpa.dupe(u8, x.workflow_webhook_url);
                t.graph_base_url = try gpa.dupe(u8, x.graph_base_url);
                t.auth_base_url = try gpa.dupe(u8, x.auth_base_url);
                const grps = try gpa.alloc([]const u8, x.allowed_groups.len);
                for (x.allowed_groups, grps) |g0, *d| d.* = try gpa.dupe(u8, g0);
                t.allowed_groups = grps;
                const cmap = try gpa.alloc(types.TeamsChannelMap, x.channel_map.len);
                for (x.channel_map, cmap) |m0, *d| d.* = .{
                    .team_id = try gpa.dupe(u8, m0.team_id),
                    .channel_id = try gpa.dupe(u8, m0.channel_id),
                    .workspace_id = m0.workspace_id,
                    .label = try gpa.dupe(u8, m0.label),
                };
                t.channel_map = cmap;
                s.teams = t;
            },
            .followup_updated => |x| {
                var f = x;
                f.title = try gpa.dupe(u8, x.title);
                f.detail = try gpa.dupe(u8, x.detail);
                f.person = try gpa.dupe(u8, x.person);
                f.group = try gpa.dupe(u8, if (x.group.len > 0) x.group else "default");
                for (s.followups.items) |*old| if (old.id == f.id) {
                    old.* = f;
                    return;
                };
                try s.followups.append(gpa, f);
            },
            .followup_removed => |x| {
                for (s.followups.items, 0..) |f, i| if (f.id == x.id) {
                    _ = s.followups.orderedRemove(i);
                    return;
                };
            },
            .followup_fired, .budget_alert => {},
            .model_policy => |x| {
                var p = x;
                p.fast_model = try gpa.dupe(u8, x.fast_model);
                p.strong_model = try gpa.dupe(u8, x.strong_model);
                s.model_policy = p;
            },
            .stt_setting => |x| {
                var c = x;
                c.whisper_bin = try gpa.dupe(u8, x.whisper_bin);
                c.whisper_model = try gpa.dupe(u8, x.whisper_model);
                c.language = try gpa.dupe(u8, x.language);
                c.openai_base_url = try gpa.dupe(u8, x.openai_base_url);
                c.gemini_base_url = try gpa.dupe(u8, x.gemini_base_url);
                s.stt = c;
            },
            .task_updated => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                var t = x.task;
                t.command = try gpa.dupe(u8, t.command);
                t.host = try gpa.dupe(u8, t.host);
                t.file = try gpa.dupe(u8, t.file);
                t.remote = try gpa.dupe(u8, t.remote);
                t.why = try gpa.dupe(u8, t.why);
                for (c.tasks.items) |*old| if (old.id == t.id) {
                    old.* = t;
                    return;
                };
                try c.tasks.append(gpa, t);
            },
            .chat_tasks_auto => |x| (s.chat(x.chat) orelse return error.UnknownChat).tasks_auto = x.on,
            .chat_plan_mode => |x| (s.chat(x.chat) orelse return error.UnknownChat).plan_mode = x.on,
            .chat_perm_mode => |x| (s.chat(x.chat) orelse return error.UnknownChat).perm_mode = x.mode,
            .chat_report_parent => |x| (s.chat(x.chat) orelse return error.UnknownChat).report_parent = x.on,
            .chat_request => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                c.request_open = x.open;
                if (x.open and x.from != 0) {
                    c.from_chat = x.from;
                    c.hops = x.hops;
                }
            },
            .chat_worktree => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                c.worktree = if (x.wt) |w0| blk: {
                    var w = w0;
                    w.path = try gpa.dupe(u8, w0.path);
                    w.folder = try gpa.dupe(u8, w0.folder);
                    w.repo = try gpa.dupe(u8, w0.repo);
                    w.branch = try gpa.dupe(u8, w0.branch);
                    w.base = try gpa.dupe(u8, w0.base);
                    w.base_commit = try gpa.dupe(u8, w0.base_commit);
                    w.note = try gpa.dupe(u8, w0.note);
                    w.pr_url = try gpa.dupe(u8, w0.pr_url);
                    w.setup = try gpa.dupe(u8, w0.setup);
                    const copied = try gpa.alloc([]const u8, w0.copied.len);
                    for (copied, w0.copied) |*d, f| d.* = try gpa.dupe(u8, f);
                    w.copied = copied;
                    break :blk w;
                } else null;
            },
            .chat_side => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                const list = try gpa.alloc(types.SideAnswer, x.items.len);
                for (list, x.items) |*d, q| {
                    d.* = q;
                    d.question = try gpa.dupe(u8, q.question);
                    d.answer = try gpa.dupe(u8, q.answer);
                }
                c.side = list;
                c.side_cost = x.spent;
            },
            .chat_queue => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                const list = try gpa.alloc(types.Queued, x.items.len);
                for (list, x.items) |*d, q| {
                    const imgs = try gpa.alloc(types.Image, q.images.len);
                    for (imgs, q.images) |*di, si| di.* = .{ .mime = try gpa.dupe(u8, si.mime), .data = try gpa.dupe(u8, si.data) };
                    d.* = q;
                    d.text = try gpa.dupe(u8, q.text);
                    d.images = imgs;
                }
                c.queue = list;
            },
            .chat_todos => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                const list = try gpa.alloc(types.Todo, x.todos.len);
                for (list, x.todos) |*d, t| d.* = .{ .content = try gpa.dupe(u8, t.content), .status = t.status };
                c.todos = list;
            },
            .watch_updated => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                var y = x.watch;
                y.title = try gpa.dupe(u8, y.title);
                y.brief = try gpa.dupe(u8, y.brief);
                y.host = try gpa.dupe(u8, y.host);
                y.why = try gpa.dupe(u8, y.why);
                y.notes = try gpa.dupe(u8, y.notes);
                y.marker = try gpa.dupe(u8, y.marker);
                y.reason = try gpa.dupe(u8, y.reason);
                const dupeList = struct {
                    fn f(a: std.mem.Allocator, list: []const []const u8) ![]const []const u8 {
                        const out = try a.alloc([]const u8, list.len);
                        for (list, out) |l, *o| o.* = try a.dupe(u8, l);
                        return out;
                    }
                }.f;
                y.observe = try dupeList(gpa, y.observe);
                y.recover = try dupeList(gpa, y.recover);
                for (c.watches.items) |*old| if (old.id == y.id) {
                    old.* = y;
                    return;
                };
                try c.watches.append(gpa, y);
            },
            .watch_record => |x| {
                const c = s.chat(x.chat) orelse return error.UnknownChat;
                var y = x.record;
                y.marker = try gpa.dupe(u8, y.marker);
                y.summary = try gpa.dupe(u8, y.summary);
                y.next_why = try gpa.dupe(u8, y.next_why);
                if (c.watch_records.items.len >= max_watch_records) _ = c.watch_records.orderedRemove(0);
                try c.watch_records.append(gpa, .{ .watch = x.watch, .record = y });
            },
        }
    }

    fn message(s: *const State, chat_id: u32, index: u32) ApplyError!*Message {
        const c = s.chat(chat_id) orelse return error.UnknownChat;
        if (index >= c.messages.items.len) return error.BadIndex;
        return &c.messages.items[index];
    }

    /// old ++ more. A text that streams grows in a buffer of ours, with room
    /// to spare (amortized O(1) per delta); other texts (constants, decoded
    /// events) are copied once. The bytes of `old` are never changed.
    /// `more` written at `at` (null: at the end): the part of it the text
    /// already has is not added again. A gap (`at` past the end) is an error:
    /// text is missing.
    fn appendAt(s: *State, a: std.mem.Allocator, old: []const u8, at: ?u32, more: []const u8) ApplyError![]const u8 {
        const pos = at orelse return s.appendText(a, old, more);
        if (pos > old.len) return error.BadIndex;
        const have = old.len - pos;
        if (have >= more.len) return old;
        return s.appendText(a, old, more[have..]);
    }

    fn appendText(s: *State, a: std.mem.Allocator, old: []const u8, more: []const u8) ![]const u8 {
        if (more.len == 0) return old;
        const need = old.len + more.len;
        if (old.len > 0) if (s.grow.get(@intFromPtr(old.ptr))) |cap| if (need <= cap) {
            const buf: [*]u8 = @constCast(old.ptr);
            @memcpy(buf[old.len..need], more);
            return buf[0..need];
        };
        const cap = @max(need * 2, 256);
        const buf = try a.alloc(u8, cap);
        @memcpy(buf[0..old.len], old);
        @memcpy(buf[old.len..need], more);
        if (old.len > 0) _ = s.grow.remove(@intFromPtr(old.ptr));
        try s.grow.put(s.gpa, @intFromPtr(buf.ptr), cap);
        return buf[0..need];
    }
};

test "streamed text grows in place" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var s: State = .init(arena.allocator());
    try s.apply(1, .{ .workspace_added = .{ .id = 1, .name = "w" } });
    try s.apply(2, .{ .chat_added = .{ .id = 2, .workspace = 1, .title = "c" } });
    try s.apply(3, .{ .message_added = .{ .chat = 2, .index = 0, .msg = .{ .agent = "He" } } });
    var seq: u64 = 4;
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(arena.allocator(), "He");
    var moves: usize = 0;
    var last: [*]const u8 = s.chat(2).?.messages.items[0].agent.ptr;
    for (0..2000) |i| {
        const piece: []const u8 = if (i % 2 == 0) "llo " else "wörld ";
        try s.apply(seq, .{ .text_delta = .{ .chat = 2, .index = 0, .text = piece } });
        seq += 1;
        try want.appendSlice(arena.allocator(), piece);
        const now = s.chat(2).?.messages.items[0].agent;
        if (now.ptr != last) moves += 1;
        last = now.ptr;
    }
    try std.testing.expectEqualStrings(want.items, s.chat(2).?.messages.items[0].agent);
    try std.testing.expect(moves < 20); // doubling, not a copy per delta
}

test "deltas with `at`: what the text has already is not added again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var s: State = .init(arena.allocator());
    try s.apply(1, .{ .workspace_added = .{ .id = 1, .name = "w" } });
    try s.apply(2, .{ .chat_added = .{ .id = 2, .workspace = 1, .title = "c" } });
    try s.apply(3, .{ .message_added = .{ .chat = 2, .index = 0, .msg = .{ .agent = "" } } });
    // live deltas (no seq)
    try s.applyLive(.{ .text_delta = .{ .chat = 2, .index = 0, .text = "Hello", .at = 0 } });
    try s.applyLive(.{ .text_delta = .{ .chat = 2, .index = 0, .text = " wor", .at = 5 } });
    try std.testing.expectEqual(@as(u64, 3), s.seq);
    // the saved delta that repeats them: nothing added, the seq moves on
    try s.apply(4, .{ .text_delta = .{ .chat = 2, .index = 0, .text = "Hello wor", .at = 0 } });
    try std.testing.expectEqualStrings("Hello wor", s.chat(2).?.messages.items[0].agent);
    try std.testing.expectEqual(@as(u64, 4), s.seq);
    // overlapping: only the new part
    try s.applyLive(.{ .text_delta = .{ .chat = 2, .index = 0, .text = "world!", .at = 6 } });
    try std.testing.expectEqualStrings("Hello world!", s.chat(2).?.messages.items[0].agent);
    // a gap: refused, the text stays as it is
    try std.testing.expectError(error.BadIndex, s.applyLive(.{ .text_delta = .{ .chat = 2, .index = 0, .text = "x", .at = 99 } }));
    // no `at` (version 1): appended
    try s.apply(5, .{ .text_delta = .{ .chat = 2, .index = 0, .text = " Bye." } });
    try std.testing.expectEqualStrings("Hello world! Bye.", s.chat(2).?.messages.items[0].agent);
    // thinking, the same
    try s.apply(6, .{ .message_added = .{ .chat = 2, .index = 1, .msg = .{ .thinking = .{ .done = false } } } });
    try s.applyLive(.{ .thinking_delta = .{ .chat = 2, .index = 1, .text = "abc", .seconds = 1, .tokens = 3, .at = 0 } });
    try s.apply(7, .{ .thinking_delta = .{ .chat = 2, .index = 1, .text = "abcdef", .seconds = 2, .tokens = 6, .at = 0 } });
    try std.testing.expectEqualStrings("abcdef", s.chat(2).?.messages.items[1].thinking.text);
    try std.testing.expectEqual(@as(u64, 6), s.chat(2).?.messages.items[1].thinking.tokens);
}
