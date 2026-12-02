//! The protocol between the agent server and the UI.
//!
//! - The UI sends `Request`s (a command and an id). The server answers each
//!   with a `Reply`, and with events for what the command changed.
//! - The server sends `ServerMsg`s: `hello` (first, on connect), `event`
//!   (numbered, `seq`) or `reply`.
//! - Every change of the server's state is an event. The server keeps them
//!   all in a log; `subscribe { since }` replays the log from `since`, then
//!   sends the new ones as they happen. A UI that connects, reconnects or
//!   opens a second window uses this one path.
//! - Both sides fold the events into a `State` with the same function
//!   (state.zig, `State.apply`), so they cannot disagree on what a chat is.
//! - Waiting for the user (an approval, questions) is state on the server,
//!   not a blocking call: the run stays paused if no UI is connected.
//!
//! Encoding: one JSON object per message (std.json; a tagged union is
//! `{"tag": payload}`). Transport: WebSocket text messages (src/net/ws.zig),
//! or in-process (the UI with the mock built in).
//!
//! Connecting: the server sends `hello` with the id of its event log. A UI
//! that already has the state of that log subscribes from the last `seq`
//! it applied; otherwise (first time, or the server's log was replaced) it
//! starts from an empty state and subscribes from 0.

const std = @import("std");
pub const types = @import("types.zig");
pub const state = @import("state.zig");

pub const State = state.State;
pub const WorkerState = state.WorkerState;
pub const ChatKind = state.ChatKind;
pub const worker = @import("worker.zig");
pub const Chat = state.Chat;
pub const Workspace = state.Workspace;
pub const RunPhase = state.RunPhase;
pub const RunStatus = state.RunStatus;

pub const Message = types.Message;
pub const Tool = types.Tool;
pub const Ask = types.Ask;
pub const Answer = types.Answer;
pub const AskState = types.AskState;
pub const Thinking = types.Thinking;
pub const PermMode = types.PermMode;
pub const Rule = types.Rule;
pub const Decision = types.Decision;
pub const McpServer = types.McpServer;

pub const version: u32 = 15;

// ---------------------------------------------------------------------------
//  Server -> UI
// ---------------------------------------------------------------------------

/// A change of the server's state. Chats and workspaces are named by id;
/// messages by their index in the chat (they are only ever appended).
pub const Event = union(enum) {
    /// `root`: its folder, where the tools work ("": none, the tools are simulated).
    /// `master`: the workspace of the master agent (it sees every workspace).
    workspace_added: struct { id: u32, name: []const u8, open: bool = true, root: []const u8 = "", master: bool = false },
    workspace_renamed: struct { workspace: u32, name: []const u8 },
    workspace_configured: struct { workspace: u32, root: []const u8 },
    /// The process that runs the agent loops and tools of the workspace.
    worker_status: struct { workspace: u32, state: WorkerState, pid: u32 = 0, detail: []const u8 = "" },
    /// With its chats.
    workspace_removed: struct { workspace: u32 },
    /// `parent`: a subagent's chat (0: a chat of the user). A fork starts
    /// with the parent's first `fork_at` messages as its history.
    /// `from_chat`: a request of another workspace's agent (ask_workspace)
    /// made it; `hops`: how many requests led to it.
    /// `companion_of`: a chat to talk about that one while it works.
    /// `cost`: what the chat has cost so far, in the structure only (a client
    /// that loads chats on demand has no totals of its own); null elsewhere.
    chat_added: struct { id: u32, workspace: u32, title: []const u8, parent: u32 = 0, kind: ChatKind = .normal, fork_at: u32 = 0, from_chat: u32 = 0, hops: u8 = 0, companion_of: u32 = 0, cost: ?f64 = null, cost_unknown: bool = false },
    chat_renamed: struct { chat: u32, title: []const u8 },
    /// A short handle for the chat (types.validChatName), unique on the
    /// server; "": none. Agents and agentctl address it by that name.
    chat_named: struct { chat: u32, name: []const u8 },
    /// One line of what the chat does or did last (the board shows it for
    /// chats whose messages a client has not loaded); `approve`: the index
    /// of the tool call that waits for an approval.
    chat_glance: struct { chat: u32, text: []const u8, approve: ?u32 = null },
    chat_removed: struct { chat: u32 },
    /// A run of the user's chat finished and nobody has looked at it since
    /// (true), or someone did (false: Command.chat_seen).
    chat_unread: struct { chat: u32, unread: bool },

    /// A new message at the end of the chat (`index` = its position).
    message_added: struct { chat: u32, index: u32, msg: Message },
    /// More text of an agent message. `at`: where it starts in the message's
    /// text (what is already there is not added again: a live delta and the
    /// saved one that repeats it give the text once); null: at the end (a
    /// worker's, and the logs of version 1).
    text_delta: struct { chat: u32, index: u32, text: []const u8, at: ?u32 = null },
    /// More reasoning; `seconds` and `tokens` are the totals so far; `at` as
    /// for text_delta.
    thinking_delta: struct { chat: u32, index: u32, text: []const u8, seconds: f64, tokens: u64, at: ?u32 = null },
    /// `signature`: of a real model's block (sent back with it).
    thinking_done: struct { chat: u32, index: u32, seconds: f64, tokens: u64, signature: []const u8 = "", replay: bool = true },
    /// The new state of a tool call (approval, output, status...).
    tool_updated: struct { chat: u32, index: u32, tool: Tool },
    /// The questions were answered, skipped or cancelled.
    ask_updated: struct {
        chat: u32,
        index: u32,
        state: AskState,
        answers: []const Answer,
        reply: []const u8 = "",
        wait_seconds: f64 = 0,
    },

    /// What the agent loop of the chat is doing.
    run_status: struct { chat: u32, status: RunStatus },

    mcp_servers: struct { servers: []const McpServer },
    /// The MCP variables whose value the server keeps (its secret store):
    /// names only, never the values.
    mcp_secrets: struct { names: []const []const u8 },
    /// The hosts of the `ssh` tool (without their secrets).
    ssh_hosts: struct { hosts: []const types.SshHost },
    /// The tool outputs of the chat's messages before `before` are left out
    /// of what its model reads (context editing: the context got large).
    chat_context: struct { chat: u32, cleared_before: u32 },
    /// The master agent's triggers (its workspace).
    master_triggers: struct { workspace: u32, triggers: types.MasterTriggers },
    permissions: struct { mode: PermMode, rules: []const Rule },
    /// Whether the agents keep notes across chats (memory.zig).
    memory_setting: struct { on: bool },
    /// What happens to a chat waiting for the user while no app is connected.
    unattended_setting: types.Unattended,
    /// When memory dreams run by themselves (types.DreamSetting).
    dream_setting: types.DreamSetting,
    /// An item added to or updated in a workspace/global inbox.
    inbox_item: types.InboxItem,
    /// An inbox item removed (e.g., Undo of an inbox send).
    inbox_removed: struct { id: u64 },
    /// Accept/dismiss counters for dream/proactive inbox proposals.
    inbox_stats: types.InboxStats,
    /// Per-workspace inbox auto-pickup policy.
    workspace_inbox: struct { workspace: u32, setting: types.InboxSetting },
    /// A long-term Goal created or updated (with its task list).
    goal_updated: types.Goal,
    /// A Goal removed.
    goal_removed: struct { id: u64 },
    /// A workspace's isolation group and archive state.
    workspace_meta: struct { workspace: u32, group: []const u8 = "default", archived: bool = false },
    /// Per-group provider allowlists and explicit cross-group bridges.
    group_policies: struct { policies: []const types.GroupPolicy },
    /// A top-level chat moved from one workspace to another.
    chat_moved: struct { chat: u32, from_workspace: u32, to_workspace: u32 },
    /// A scheduled routine created or updated.
    routine_updated: types.Routine,
    /// A scheduled routine removed.
    routine_removed: struct { id: u64 },
    /// Outbound alert hook settings (no secrets).
    alert_setting: types.AlertConfig,
    /// Enterprise Microsoft Teams bridge configuration (no secrets).
    teams_setting: types.TeamsConfig,
    /// A reminder / "Waiting On Others" commitment created or updated.
    followup_updated: types.FollowUp,
    /// A reminder / commitment removed.
    followup_removed: struct { id: u64 },
    /// A reminder / commitment reached its due time (UI shows a desktop toast).
    followup_fired: struct { id: u64, title: []const u8, kind: types.FollowUpKind = .reminder, person: []const u8 = "", group: []const u8 = "default" },
    /// Cache-safe role model tiers & soft spend guardrails.
    model_policy: types.ModelPolicy,
    /// Soft daily or monthly spend cap exceeded (UI / Teams alert).
    budget_alert: struct { period: []const u8, spent: f64, limit: f64 },
    /// Pluggable Voice / Audio STT configuration.
    stt_setting: types.SttConfig,
    /// A background task of the chat started or ended (not its output, nor
    /// its progress: a long job must not fill the log).
    task_updated: struct { chat: u32, task: types.BgTask },
    /// Whether a task that ends prompts the chat's model by itself.
    chat_tasks_auto: struct { chat: u32, on: bool },
    /// Plan mode: the chat's agent explores and proposes, and changes nothing
    /// until the user approves its plan.
    chat_plan_mode: struct { chat: u32, on: bool },
    /// The chat's own permission mode (null: as its parent's, else the server's).
    chat_perm_mode: struct { chat: u32, mode: ?types.PermMode },
    /// A subagent that runs on its own: when it ends, the chat that started it
    /// is told (off again once told, or stopped).
    chat_report_parent: struct { chat: u32, on: bool },
    /// The agent's task list for this chat, the whole of it (todo_write).
    chat_todos: struct { chat: u32, todos: []const types.Todo },
    /// The messages the user sent while the agent worked, not read yet (the
    /// whole list).
    chat_queue: struct { chat: u32, items: []const types.Queued },
    /// The agent that asked for this chat's work (from_chat) is told when its
    /// run ends (true), or not any more (false: told, or it was stopped).
    /// `from`, `hops`: an existing chat that takes a request (ask_workspace
    /// with its chat): whose it is now.
    chat_request: struct { chat: u32, open: bool, from: u32 = 0, hops: u8 = 0 },
    /// The side questions of the chat (/btw) and their answers (the whole
    /// list); `spent`: what all its side questions ever cost (in its total).
    chat_side: struct { chat: u32, items: []const types.SideAnswer, spent: f64 = 0 },
    /// The chat's own git worktree, or none (null).
    chat_worktree: struct { chat: u32, wt: ?types.Worktree },
    /// A watch of the chat was created or changed.
    watch_updated: struct { chat: u32, watch: types.Watch },
    /// A check of a watch ended.
    watch_record: struct { chat: u32, watch: u32, record: types.WatchRecord },

    /// An event about a chat's messages (what a client that loads chats on
    /// demand only gets for the chats it opened).
    pub fn isContent(e: Event) bool {
        return switch (e) {
            .message_added, .text_delta, .thinking_delta, .thinking_done, .tool_updated, .ask_updated, .chat_context => true,
            else => false,
        };
    }

    pub fn chatId(e: Event) ?u32 {
        return switch (e) {
            .chat_renamed => |x| x.chat,
            .chat_named => |x| x.chat,
            .chat_glance => |x| x.chat,
            .message_added => |x| x.chat,
            .text_delta => |x| x.chat,
            .thinking_delta => |x| x.chat,
            .thinking_done => |x| x.chat,
            .tool_updated => |x| x.chat,
            .ask_updated => |x| x.chat,
            .run_status => |x| x.chat,
            .chat_context => |x| x.chat,
            .chat_added => |x| x.id,
            .chat_removed => |x| x.chat,
            .chat_unread => |x| x.chat,
            .task_updated => |x| x.chat,
            .chat_tasks_auto => |x| x.chat,
            .chat_plan_mode => |x| x.chat,
            .chat_perm_mode => |x| x.chat,
            .chat_report_parent => |x| x.chat,
            .chat_todos => |x| x.chat,
            .chat_queue => |x| x.chat,
            .chat_request => |x| x.chat,
            .chat_side => |x| x.chat,
            .chat_worktree => |x| x.chat,
            .watch_updated => |x| x.chat,
            .watch_record => |x| x.chat,
            else => null,
        };
    }
};

pub const Reply = struct {
    /// The id of the request.
    id: u32,
    ok: bool = true,
    err: []const u8 = "",
    /// chat_create, workspace_create: the new chat.
    chat: ?u32 = null,
    /// ssh_host_test: what the host answered (or the error). task_read: the
    /// piece of the output.
    output: []const u8 = "",
    /// task_read: where the piece starts, and all the bytes the task wrote.
    first: u64 = 0,
    total: u64 = 0,
    /// memory_list: the notes.
    memory: ?types.MemoryList = null,
};

pub const Hello = struct {
    server: []const u8,
    version: u32,
    /// Identifies the event log: seqs of another log mean nothing.
    log_id: []const u8,
    /// The last event of the log.
    seq: u64,
    /// The oldest seq a client can catch up from: the log was compacted at
    /// this point (what came before is now a snapshot). A client whose state
    /// is older (0 < its seq < base) starts over.
    base: u64 = 0,
    /// The models it runs, with their prices (turns store indices into it;
    /// `hidden` ones are not offered).
    models: []const types.Model = &.{},
    /// What models.json has that could not be used ("": nothing).
    model_errors: []const u8 = "",
};

pub const ServerMsg = union(enum) {
    hello: Hello,
    event: struct { seq: u64, ev: Event },
    reply: Reply,
    /// An event that is not in the log and has no seq: the text and thinking
    /// deltas as they stream (with `at`). The log keeps them saved together,
    /// at most about a second later, as ordinary events.
    live: Event,
    /// A client that loads chats on demand (`subscribe` with `all` false),
    /// from 0: the state without the chats' messages, as events, as it is at
    /// `seq` (the client is then at `seq`).
    structure: struct { seq: u64, events: []const Event },
    /// The messages of a chat, as they are now (the answer to `chat_open`;
    /// its events come after it, as long as it is open).
    chat: struct { chat: u32, messages: []const types.Message, cleared_before: u32 = 0 },
    /// A note was saved or removed (by an agent or a client): a panel that
    /// shows the memory reads it again (memory_list). Not in the log: the
    /// notes are files.
    memory_changed: struct { workspace: u32, scope: []const u8 },
    /// The server read models.json again (models_reload): its models now,
    /// at the same indexes for those it had, and what it could not use.
    models: struct { models: []const types.Model, errors: []const u8 = "" },
};

// ---------------------------------------------------------------------------
//  UI -> server
// ---------------------------------------------------------------------------

pub const Command = union(enum) {
    /// Send the events after `since` (0: all), then the new ones.
    /// `all` false: the events about the chats' messages only for the chats
    /// opened with `chat_open` (from 0: one `structure` message instead of
    /// the log). What the app does: its memory does not grow with history.
    subscribe: struct { since: u64 = 0, all: bool = true },
    /// The messages of the chat (a `chat` message), then its events, until
    /// `chat_close` (for a client that subscribed with `all` false).
    chat_open: struct { chat: u32 },
    chat_close: struct { chat: u32 },
    /// The user looked at the chat: it is not unread any more.
    chat_seen: struct { chat: u32 },

    /// Also creates its first chat (in the reply).
    /// `topic`: when true and `root` is empty, auto-create `<data>/workspaces/<slug>/`.
    workspace_create: struct { name: []const u8, root: []const u8 = "", master: bool = false, topic: bool = false, group: []const u8 = "default" },
    /// `root`: an existing folder (absolute path), or "" for none.
    workspace_configure: struct { workspace: u32, root: []const u8 },
    chat_create: struct { workspace: u32 },
    workspace_rename: struct { workspace: u32, name: []const u8 },
    /// Stops its runs and removes it with its chats.
    workspace_delete: struct { workspace: u32 },
    chat_rename: struct { chat: u32, title: []const u8 },
    /// Its name (Event.chat_named; "" takes it away).
    chat_name: struct { chat: u32, name: []const u8 },
    chat_delete: struct { chat: u32 },

    /// A prompt. If the agent of the chat waits for the user, it is the
    /// reply instead: it answers the open questions, or denies the tool
    /// call that waits for approval and tells the agent what to do. If the
    /// agent works, it is queued (Event.chat_queue): read at its next step.
    /// `from_agent`: another agent's message (message_chat): queued while
    /// the agent waits for the user, never taken as the user's reply.
    /// `max_cost`: the run stops when it has spent this (0: no limit).
    prompt: struct { chat: u32, text: []const u8, model: u8 = 0, thinking: Thinking = .medium, images: []const types.Image = &.{}, from_agent: bool = false, max_cost: f64 = 0 },
    stop: struct { chat: u32 },
    /// A queued message taken back (not read by the agent yet).
    queue_remove: struct { chat: u32, id: u32 },
    /// Stop the agent, and send the queued messages now, as a prompt.
    queue_send_now: struct { chat: u32 },
    /// A side answer taken off the chat.
    side_dismiss: struct { chat: u32, id: u32 },
    /// The chat works in a git worktree of its own from now on (a chat of
    /// the user's that changed no file yet).
    /// `then_prompt`: when the worktree is made (or could not be), the chat's
    /// agent starts on it, with `model` (a task the user allowed).
    worktree_create: struct { chat: u32, then_prompt: []const u8 = "", model: u8 = 0 },
    /// What the chat's worktree bar does; diff: the reply's `output`.
    worktree_action: struct { chat: u32, action: types.WorktreeAction },
    /// A new chat of the same workspace to talk about `chat` while it works
    /// (its agent reads it, and can tell it something): the reply's chat.
    companion_create: struct { chat: u32 },
    /// The decision on the tool call of message `index`.
    approve: struct { chat: u32, index: u32, decision: Decision, feedback: []const u8 = "" },
    /// The answers to the questions of message `index` (state: answered or skipped).
    answer: struct { chat: u32, index: u32, state: AskState, answers: []const Answer = &.{} },
    attach: struct { chat: u32 },
    /// Stops a background task of the chat.
    task_stop: struct { chat: u32, task: u32 },
    /// The user starts a command as a background task of the chat, in its
    /// folder (reply: `chat` is the task's id). Its input is open
    /// (task_input); the agent can read it; its end prompts no one.
    task_run: struct { chat: u32, command: []const u8 },
    /// Text to a running task's input (one started with its input open);
    /// `close`: then the input ends.
    task_input: struct { chat: u32, task: u32, text: []const u8, close: bool = false },
    /// A piece of a background task's output (the reply's `output`): from
    /// `start`, or its end (null), at most `max` bytes.
    task_read: struct { chat: u32, task: u32, start: ?u64 = null, max: u32 = 64 * 1024 },
    /// A command's whole output, as saved (`id` from its note: "12-3fa91c2a"):
    /// a piece from `start`, at most `max` bytes (reply: output, first, total).
    output_read: struct { chat: u32, id: []const u8, start: ?u64 = null, max: u32 = 8 << 20 },
    /// Whether a task that ends prompts the chat's model by itself.
    task_auto: struct { chat: u32, on: bool },
    /// Plan mode on or off (also "/plan" and "/plan off" as a prompt).
    plan_mode: struct { chat: u32, on: bool },
    /// Pause, go on, stop, check now, or (`minutes`) the longest gap.
    watch_control: struct { chat: u32, watch: u32, action: types.WatchAction, minutes: u32 = 0 },

    mcp_set: struct { server: u32, enabled: bool },
    /// A real MCP server: `command` starts it (stdio). Enabled at once.
    mcp_add: struct { name: []const u8, command: []const []const u8, description: []const u8 = "", env: []const []const u8 = &.{} },
    mcp_remove: struct { server: u32 },
    /// The skills of a workspace (its folder's and the user's): the reply's
    /// `output` is a JSON array of {name, description, source, user}.
    skills_list: struct { workspace: u32 },
    /// Reads models.json again (a model keeps its index; one removed stays,
    /// hidden): the clients get `models`, the workers the new list. The
    /// reply's `output` says what was read.
    models_reload: struct {},
    /// Keeps the value of an MCP server's variable (types.McpServer.env) in
    /// the server's secret store, encrypted; it wins over the server's
    /// environment. "": removed.
    mcp_secret_set: struct { name: []const u8, value: []const u8 = "" },
    /// How a real server's tools reach the model.
    mcp_exposure: struct { server: u32, exposure: types.McpExposure },
    /// Adds the host, or changes the one of that name. `secret`: its password
    /// or passphrase; null keeps the one the server has (a change of the
    /// address only). The server keeps it apart, encrypted.
    ssh_host_set: struct { host: types.SshHost, secret: ?[]const u8 = null },
    ssh_host_remove: struct { name: []const u8 },
    /// Logs in and runs a harmless command; the reply's `output` says what
    /// happened (ok false: why it failed).
    ssh_host_test: struct { name: []const u8 },
    /// Two small requests to the model (a tool call, its result back): the
    /// reply's `output` says how it went (ok false: it did not work).
    model_test: struct { name: []const u8, thinking: Thinking = .low },
    /// The server's mode, or (`chat`) that chat's own (`mode` null: back to
    /// its parent's, or the server's).
    perm_mode: struct { mode: ?PermMode = null, chat: ?u32 = null },
    rule_remove: struct { index: u32 },
    /// Memory on or off for every agent of the server.
    memory_set: struct { on: bool },
    /// The server's unattended setting (types.Unattended; minutes 0: off).
    unattended_set: types.Unattended,
    /// When memory dreams run by themselves (types.DreamSetting).
    dream_set: types.DreamSetting,
    /// A memory dream in the workspace now, in a new chat (the reply's
    /// `chat`); `observe` null: as the setting says (off: observe).
    memory_dream: struct { workspace: u32, observe: ?bool = null },
    /// The project notes of a folder that moved or was renamed go to the
    /// workspace's folder (`from`: the old folder, or its notes' key).
    memory_rekey: struct { workspace: u32, from: []const u8 },
    /// The folders that have project notes (the reply's `output`, as text);
    /// `dreams`: each workspace's last dream and its diary instead.
    memory_projects: struct { dreams: bool = false },
    /// The notes of a workspace: both scopes (the reply's `memory`).
    memory_list: struct { workspace: u32 },
    /// A note's whole file (the reply's `output`). `scope`: "user", "project".
    memory_get: struct { workspace: u32, scope: []const u8, name: []const u8 },
    /// Saves a note as the user: the same checks as the agent's (name,
    /// limits, secrets), no approval. The reply's `err` says why not.
    memory_put: struct { workspace: u32, scope: []const u8, name: []const u8, description: []const u8, body: []const u8 = "" },
    memory_delete: struct { workspace: u32, scope: []const u8, name: []const u8 },
    /// Undo of the memory call of message `index`: the note as it was.
    memory_undo: struct { chat: u32, index: u32 },
    /// A rule made by the user (a trusted SSH host: "ssh", "lab1:").
    rule_add: struct { rule: types.Rule },
    /// When the master agent (of this workspace) is prompted by itself.
    master_triggers: struct { workspace: u32, triggers: types.MasterTriggers },
    /// Queue an item in a workspace's inbox (0: global HQ inbox).
    /// Reply: `total` = new item id; `chat` = started chat id if `start_now`.
    inbox_send: struct {
        target_workspace: u32 = 0,
        subject: []const u8,
        body: []const u8 = "",
        kind: types.InboxKind = .note,
        priority: types.InboxPriority = .normal,
        from_kind: types.InboxFrom = .user,
        from_workspace: u32 = 0,
        from_chat: u32 = 0,
        goal_id: u64 = 0,
        due_at: i64 = 0,
        expires_at: i64 = 0,
        worktree: bool = true,
        start_now: bool = false,
    },
    /// Change an inbox item's state (read receipt, in_progress, done + outcome,
    /// dismissed, or rerouted to `target_workspace`).
    inbox_update: struct {
        id: u64,
        state: types.InboxState,
        by_chat: u32 = 0,
        outcome: []const u8 = "",
        target_workspace: u32 = 0,
    },
    /// Start a chat in the item's target workspace to work on it (Reply: `chat`).
    inbox_start: struct { id: u64, model: u8 = 0, worktree: ?bool = null },
    /// Remove an inbox item (Undo / cleanup).
    inbox_remove: struct { id: u64 },
    /// Set a workspace's opt-in inbox auto-pickup policy.
    workspace_inbox_set: struct { workspace: u32, setting: types.InboxSetting },
    /// Create a long-term Goal + HQ discussion chat + `<data>/goals/<slug>.md`.
    /// Reply: `total` = goal id, `chat` = HQ chat id.
    goal_create: struct {
        title: []const u8,
        summary: []const u8 = "",
        brief: []const u8 = "",
        group: []const u8 = "default",
        target_at: i64 = 0,
        auto_review: bool = false,
    },
    /// Update a Goal's metadata, status, or narrative brief.
    goal_update: struct {
        id: u64,
        title: ?[]const u8 = null,
        summary: ?[]const u8 = null,
        brief: ?[]const u8 = null,
        status: ?types.GoalStatus = null,
        target_at: ?i64 = null,
        auto_review: ?bool = null,
        group: ?[]const u8 = null,
    },
    /// Add a task under a Goal (optionally dispatch to target workspace inbox / start now).
    /// Reply: `total` = task id, `chat` = started chat id if `start_now`.
    goal_task_add: struct {
        goal_id: u64,
        title: []const u8,
        detail: []const u8 = "",
        workspace_id: u32 = 0,
        status: types.GoalTaskStatus = .ready,
        due_at: i64 = 0,
        dispatch: bool = false,
        start_now: bool = false,
        worktree: bool = true,
    },
    /// Alter, reassign, drop, or dispatch an existing Goal task.
    goal_task_update: struct {
        goal_id: u64,
        task_id: u32,
        title: ?[]const u8 = null,
        detail: ?[]const u8 = null,
        status: ?types.GoalTaskStatus = null,
        workspace_id: ?u32 = null,
        outcome: ?[]const u8 = null,
        dispatch: bool = false,
        start_now: bool = false,
        worktree: bool = true,
    },
    /// Read `<data>/goals/<slug>.md` (Reply: `output`).
    goal_read_brief: struct { id: u64 },
    /// Delete a Goal.
    goal_delete: struct { id: u64 },
    /// Start a Meeting / Quick-Capture triage chat in HQ with current workspaces & Goals context.
    /// Reply: `chat` = triage chat id.
    meeting_capture: struct { title: []const u8 = "", notes: []const u8, model: u8 = 0, group: []const u8 = "default" },
    /// Set a workspace's isolation group and/or archive status (optional exit distillation dream).
    workspace_set_meta: struct { workspace: u32, group: ?[]const u8 = null, archived: ?bool = null, exit_dream: bool = false },
    /// Set or clear an isolation group's provider allowlist and cross-group bridges.
    group_policy_set: types.GroupPolicy,
    /// Move an idle top-level chat (and optional project memory notes & inbox items) to another workspace.
    /// Optional `continue_prompt` immediately starts the target workspace agent after moving.
    chat_move: struct {
        chat: u32,
        to_workspace: u32,
        move_notes: []const []const u8 = &.{},
        move_inbox: []const u64 = &.{},
        continue_prompt: []const u8 = "",
        model: ?u8 = null,
    },
    /// Spin off selected notes, inbox items, and a handoff summary into a new (or existing) workspace.
    /// Reply: `total` = target workspace id, `chat` = seeded handoff chat id.
    workspace_spinoff: struct {
        from_workspace: u32,
        from_chat: u32 = 0,
        to_workspace: u32 = 0,
        new_name: []const u8 = "",
        new_root: []const u8 = "",
        topic: bool = true,
        group: []const u8 = "",
        handoff: []const u8 = "",
        move_notes: []const []const u8 = &.{},
        move_inbox: []const u64 = &.{},
    },
    /// Batch move/promote/demote memory notes across scopes or workspaces.
    memory_batch_move: struct {
        from_workspace: u32,
        from_scope: []const u8,
        to_workspace: u32 = 0,
        to_scope: []const u8,
        names: []const []const u8,
    },
    /// List personal/workspace Toolbox entries (Reply: `output` JSON array).
    toolbox_list: struct { workspace: u32 = 0 },
    /// Register a script into the global or workspace-local Toolbox.
    toolbox_register: struct {
        workspace: u32 = 0,
        global: bool = false,
        name: []const u8,
        description: []const u8,
        runtime: []const u8 = "python",
        entry: []const u8 = "run.py",
        parameters: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
        secrets: []const []const u8 = &.{},
        risk: []const u8 = "exec",
        script_body: []const u8 = "",
        source_file: []const u8 = "",
        from_chat: u32 = 0,
    },
    /// Execute a Toolbox tool directly with zero LLM tokens (Reply: `output`, `ok`).
    toolbox_run: struct { workspace: u32 = 0, name: []const u8, args_json: []const u8 = "{}" },
    /// Promote a workspace-local tool into the global Toolbox.
    toolbox_promote: struct { workspace: u32, name: []const u8 },
    /// Export a Toolbox tool into `.agents/skills/<name>/` (or `~/.agents/skills/<name>/`).
    toolbox_export_skill: struct { workspace: u32 = 0, name: []const u8 },
    /// Create or update a scheduled routine (id == 0 creates a new one; Reply: `total` = id).
    routine_set: types.Routine,
    /// Remove a scheduled routine.
    routine_remove: struct { id: u64 },
    /// Trigger a scheduled routine immediately (Reply: `chat`).
    routine_run_now: struct { id: u64 },
    /// Configure outbound webhook / Telegram alert hook (no secrets).
    alert_set: types.AlertConfig,
    /// Store an alert or toolbox secret in the server's secret store (prefix "alert:" or "toolbox:").
    alert_secret_set: struct { key: []const u8, value: []const u8 = "" },
    /// Fire a test alert through the configured webhook / Telegram channel.
    alert_test: struct { message: []const u8 = "Agent Studio test alert" },
    /// Configure Enterprise Microsoft Teams bridge (no secrets).
    teams_set: types.TeamsConfig,
    /// Start OAuth 2.0 Device Code flow for Microsoft Graph (Reply: `output` JSON with user_code, verification_uri, device_code).
    teams_auth_start: struct { include_channels: bool = false },
    /// Poll OAuth 2.0 Device Code flow token exchange; saves refresh token in secret_store and discovers self-chat.
    teams_auth_poll: struct { device_code: []const u8 },
    /// Run one immediate Teams delta poll cycle (for CLI/testing).
    teams_poll_now: struct {},
    /// Send a styled test message to the configured Teams self-chat or Workflows fallback.
    teams_test: struct { message: []const u8 = "Agent Studio Teams bridge test" },
    /// Ensure HQ/Entrance exists and return an Entrance lobby chat (reusing the latest idle
    /// Entrance chat unless `new_chat` is true). Reply: `chat` = chat id, `total` = HQ workspace id.
    entrance_open: struct { new_chat: bool = false, group: []const u8 = "" },
    /// List global (and optional workspace-local) prompt/workflow templates (Reply: `output` JSON array of TemplateInfo).
    templates_list: struct { workspace: u32 = 0 },
    /// Create or overwrite a Markdown prompt template (Reply: `output` = slug).
    template_save: struct {
        workspace: u32 = 0,
        global: bool = true,
        slug: []const u8,
        title: []const u8,
        description: []const u8 = "",
        group: []const u8 = "default",
        pinned: bool = false,
        body: []const u8,
    },
    /// Delete a Markdown prompt template.
    template_delete: struct { workspace: u32 = 0, global: bool = true, slug: []const u8 },
    /// Unified cross-workspace search across workspaces, chats, Goals, Inbox, FollowUps, Toolbox, Templates, and Memory.
    /// Reply: `output` = JSON array of SearchHit.
    global_search: struct { query: []const u8 = "", workspace: u32 = 0, limit: u32 = 30 },
    /// Create a reminder, "Waiting on X" item, or "Promised X" commitment (Reply: `total` = id).
    followup_add: struct {
        kind: types.FollowUpKind = .reminder,
        title: []const u8,
        detail: []const u8 = "",
        person: []const u8 = "",
        due_at: i64 = 0,
        group: []const u8 = "default",
        workspace_id: u32 = 0,
        goal_id: u64 = 0,
        chat_id: u32 = 0,
    },
    /// Update, snooze, complete, or cancel a reminder/commitment.
    followup_update: struct {
        id: u64,
        state: ?types.FollowUpState = null,
        due_at: ?i64 = null,
        snooze_minutes: u32 = 0,
        title: ?[]const u8 = null,
        detail: ?[]const u8 = null,
        person: ?[]const u8 = null,
    },
    /// Delete a reminder/commitment.
    followup_remove: struct { id: u64 },
    /// Configure role model tiers & soft spend guardrails.
    model_policy_set: types.ModelPolicy,
    /// Query today's and this month's LLM spend vs configured guardrails (Reply: `output` JSON).
    spend_summary: struct {},
    /// Run one immediate M365 Auto Meeting Prep check for upcoming calendar events (Reply: `total` = prepped count).
    m365_prep_now: struct {},
    /// Fetch a Teams meeting transcript via Graph and launch HQ Meeting Triage (Reply: `chat` = triage chat id).
    m365_triage_transcript: struct { meeting_id: []const u8, transcript_id: []const u8, title: []const u8 = "" },
    /// Configure Voice / Audio STT settings (local whisper.cpp or cloud OpenAI/Gemini).
    stt_set: types.SttConfig,
    /// Transcribe an audio file or base64 WAV buffer (Reply: `output` = transcript, `chat` = triage chat if `triage`).
    stt_transcribe: struct {
        workspace: u32 = 0,
        file_path: []const u8 = "",
        audio_base64: []const u8 = "",
        mime: []const u8 = "audio/wav",
        triage: bool = false,
        title: []const u8 = "",
    },
};

pub const Request = struct {
    id: u32 = 0,
    cmd: Command,
};

// ---------------------------------------------------------------------------
//  Encoding
// ---------------------------------------------------------------------------

/// One JSON line (without the '\n').
pub fn encode(gpa: std.mem.Allocator, v: anytype) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(gpa, v, .{});
}

/// Parses a line. Strings are copied: the result does not point into `line`.
pub fn decode(comptime T: type, gpa: std.mem.Allocator, line: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, gpa, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

test {
    _ = state;
    _ = @import("protocol_test.zig");
}
