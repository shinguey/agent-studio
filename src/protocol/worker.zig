//! Between the hub (the server process the clients talk to) and a worker
//! (one process per workspace, that runs its agent loops and tools).
//! One JSON object per line, on the worker's stdin and stdout.
//!
//! The worker keeps a State like everyone else, but only of its workspace
//! (and the global parts: MCP servers, permissions):
//! - the hub first sends `init`, then the events of the log that concern the
//!   workspace, then the new ones as they happen, except those the worker
//!   made itself;
//! - the worker applies the events it makes at once, then sends them; the
//!   hub numbers them, logs them and sends them to the clients. The worker
//!   is the only one that writes the messages of its chats, so both sides
//!   compute the same message indices.
//! - the commands of the clients for a chat (prompt, stop, approve, answer,
//!   attach) go to the worker with the client and request ids; the worker
//!   answers each with `reply`.

const protocol = @import("protocol.zig");
const types = @import("types.zig");

pub const SshSecret = struct { name: []const u8, secret: []const u8 };

pub const ToWorker = union(enum) {
    init: struct { workspace: u32, version: u32 = protocol.version },
    /// Same shape as ServerMsg.event: the hub sends its log lines as they are.
    event: struct { seq: u64, ev: protocol.Event },
    /// The events before are the state at start: the worker can begin.
    ready: void,
    command: struct { client: u32, id: u32, cmd: protocol.Command },
    /// The answer to `create_chat`.
    chat_created: struct { req: u32, chat: u32 },
    /// The outcome of a master agent's `command`.
    command_done: struct { req: u32, ok: bool, err: []const u8 = "" },
    /// After a restart (of the server, or of this worker): the run of the
    /// chat that was going on goes on from what its chat says (a real
    /// model's; its run_status, with `resumes` counted, came just before).
    @"resume": struct { chat: u32 },
    /// The passwords and passphrases of the ssh hosts (by name), and the
    /// file of the hosts' keys the server trusts. Sent at the start and when
    /// they change; never in the log.
    ssh_secrets: struct { secrets: []const SshSecret = &.{}, known_hosts: []const u8 = "" },
    /// The server read models.json again: read its snapshot again.
    models_reload: void,
    /// The answer to a request about other workspaces (xrequest, xmessage,
    /// xquery): `output` for the model; `chat`: the chat made (xrequest).
    xanswer: struct { req: u32, ok: bool, output: []const u8 = "", chat: u32 = 0 },
    /// A chat that worked for `chat`'s agent (ask_workspace) ended: its
    /// answer, for the waiting call or as an automatic message.
    xended: struct { chat: u32, from: u32, text: []const u8 },
    /// Stop the runs and exit.
    shutdown: void,
};

pub const FromWorker = union(enum) {
    event: protocol.Event,
    reply: struct { client: u32, reply: protocol.Reply },
    /// "Always allow": the rules are the hub's (all workspaces share them).
    add_rule: types.Rule,
    /// What it found when it started a real MCP server (or why it failed).
    mcp_tools: struct { server: []const u8, tools: []const types.McpTool, status: []const u8 },
    /// A chat for a subagent (the hub owns the ids): answered by chat_created.
    create_chat: struct { req: u32, parent: u32, title: []const u8, kind: protocol.ChatKind, fork_at: u32 = 0 },
    /// The master agent acts on another chat: prompt or stop only
    /// (answered by command_done).
    command: struct { req: u32, cmd: protocol.Command },
    /// The memory tool saved or removed a note (the clients are told).
    memory_changed: struct { scope: []const u8 },
    /// ask_workspace: a new chat in another workspace works on `text`
    /// (answered by xanswer; its end by xended).
    /// `chat`: an idle chat there to go on with (0: a new one).
    xrequest: struct { req: u32, from_chat: u32, workspace: []const u8, text: []const u8, model: u8, thinking: types.Thinking = .medium, max_cost: f64 = 0, wait: bool = true, chat: u32 = 0, chat_name: []const u8 = "" },
    /// propose_task, allowed by the user: a new chat of this workspace starts
    /// on `text` (in a worktree of its own when `worktree`). Answered by
    /// xanswer with the chat.
    start_task: struct { req: u32, from_chat: u32, title: []const u8, text: []const u8, model: u8, worktree: bool = true },
    /// message_chat: to a chat of any workspace (queued if it works).
    xmessage: struct { req: u32, from_chat: u32, chat: u32, text: []const u8, chat_name: []const u8 = "" },
    /// workspaces, chat_status: what the hub sees.
    /// search_chats, read_chat: the memory tool's, of another workspace's
    /// chats (`workspace`: its name or id; `query`, `message` as the tool's).
    xquery: struct { req: u32, from_chat: u32, kind: enum { workspaces, chat_status, search_chats, read_chat }, chat: u32 = 0, last: u32 = 10, chat_name: []const u8 = "", workspace: []const u8 = "", query: []const u8 = "", message: usize = 0 },
    /// The asking call was stopped: the chat that works for it is not to
    /// tell it of its end.
    xquiet: struct { chat: u32 },
    /// Workspace/global inbox tool operations (answered by xanswer).
    inbox_op: struct {
        req: u32,
        from_chat: u32,
        action: enum { send, list, read, update, reroute },
        id: u64 = 0,
        target_workspace: []const u8 = "",
        subject: []const u8 = "",
        body: []const u8 = "",
        kind: types.InboxKind = .note,
        priority: types.InboxPriority = .normal,
        state: []const u8 = "",
        outcome: []const u8 = "",
        due_at: i64 = 0,
        worktree: bool = true,
        scope: []const u8 = "",
    },
    /// Long-term Goal tool operations (answered by xanswer).
    goal_op: struct {
        req: u32,
        from_chat: u32,
        action: enum { list, read, create, update, add_task, update_task, dispatch_task },
        id: u64 = 0,
        task_id: u32 = 0,
        title: []const u8 = "",
        summary: []const u8 = "",
        brief: []const u8 = "",
        detail: []const u8 = "",
        status: []const u8 = "",
        workspace: []const u8 = "",
        outcome: []const u8 = "",
        due_at: i64 = 0,
        target_at: i64 = 0,
        auto_review: ?bool = null,
        dispatch: bool = false,
        start_now: bool = false,
        worktree: bool = true,
        group: []const u8 = "",
    },
    /// Personal Toolbox operations (answered by xanswer).
    toolbox_op: struct {
        req: u32,
        from_chat: u32,
        action: enum { list, search, run, register, promote, export_skill },
        name: []const u8 = "",
        query: []const u8 = "",
        args_json: []const u8 = "{}",
        description: []const u8 = "",
        runtime: []const u8 = "python",
        entry: []const u8 = "run.py",
        parameters: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
        risk: []const u8 = "exec",
        script_body: []const u8 = "",
        source_file: []const u8 = "",
        global: bool = false,
    },
    /// Read-only Enterprise Microsoft Teams context tool (answered by xanswer).
    teams_op: struct {
        req: u32,
        from_chat: u32,
        action: enum { list_chats, list_channels, read_messages },
        target_id: []const u8 = "",
        team_id: []const u8 = "",
        kind: enum { chat, channel } = .chat,
        limit: u32 = 20,
    },
    /// Entrance `propose_move` approved by the user (sent right after the HQ chat
    /// finishes cleanly to `.idle`): move `chat` to `workspace` (or create a new
    /// Managed Topic `new_topic_name` in `group`), switch model if disallowed by
    /// the target group, and auto-continue with `next_step`.
    propose_move_exec: struct {
        chat: u32,
        workspace: []const u8 = "",
        new_topic_name: []const u8 = "",
        group: []const u8 = "default",
        reason: []const u8 = "",
        next_step: []const u8 = "",
        model: u8 = 0,
        thinking: types.Thinking = .medium,
    },
    /// Reminder & "Waiting On Others" agent tool operations (answered by xanswer).
    followup_op: struct {
        req: u32,
        from_chat: u32,
        action: enum { list, add, done, snooze, cancel },
        id: u64 = 0,
        kind: types.FollowUpKind = .reminder,
        title: []const u8 = "",
        detail: []const u8 = "",
        person: []const u8 = "",
        due_at: i64 = 0,
        due_in_minutes: u32 = 0,
        snooze_minutes: u32 = 60,
        group: []const u8 = "",
        goal_id: u64 = 0,
    },
    /// Microsoft 365 Calendar, Email (read + draft-only), and Meeting Transcripts tool (answered by xanswer).
    m365_op: struct {
        req: u32,
        from_chat: u32,
        action: enum { calendar_today, calendar_range, mail_list, mail_read, mail_draft, transcripts_list, transcript_read },
        start_iso: []const u8 = "",
        end_iso: []const u8 = "",
        query: []const u8 = "",
        message_id: []const u8 = "",
        meeting_id: []const u8 = "",
        transcript_id: []const u8 = "",
        to: []const u8 = "",
        subject: []const u8 = "",
        body: []const u8 = "",
        limit: u32 = 15,
    },
};
