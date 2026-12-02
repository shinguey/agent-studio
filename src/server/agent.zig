//! The worker: the agent loops and the tools of one workspace.
//!
//! It talks to the hub with protocol/worker.zig messages (JSON lines): the
//! host feeds it the hub's lines with `input`, calls `tick` regularly, and
//! sends what `drain` returns. In the server, the host is a process of its
//! own (worker_main.zig); in the UI's in-process mode and in the tests, it
//! is inproc.zig.
//!
//! Two kinds of runs, by the chat's model:
//! - a real model (Anthropic, anthropic.zig): each LLM call streams its
//!   thinking, text and tool calls into the chat; then the calls run in
//!   order (approval, questions, Stop: as for the mock), their results go
//!   back to the model (llm.zig builds what it sees), until it stops calling
//!   tools;
//! - the mock: scripts.zig decides what to think, say and call ("/tool NAME
//!   {json}" makes it call any tool). The built-in tools are
//! real when the workspace has a folder (tools.zig), simulated (the script's
//! output) otherwise. The tools of real MCP servers (mcp.zig) are always
//! real: the worker starts the enabled servers, in the workspace's folder.
//!
//! Not thread-safe: one caller at a time (tool jobs run on their own tasks
//! and only set their result).

const std = @import("std");
const heap = @import("heap");
const protocol = @import("protocol");
const scripts = @import("scripts.zig");
const tools = @import("tools.zig");
const mcp = @import("mcp.zig");
const script_bridge = @import("script_bridge.zig");
const anthropic = @import("anthropic.zig");
const llm = @import("llm.zig");
const master = @import("master.zig");
const journal_mod = @import("journal.zig");
const watcher_mod = @import("watcher.zig");
const worktree_mod = @import("worktree.zig");
const bg = @import("bgtasks.zig");
const fts = @import("fts");
const skills = @import("skills.zig");
const memory = @import("memory.zig");
const pastchats = @import("pastchats.zig");
const hooks = @import("hooks.zig");
const watches = @import("watch.zig");
const toolbox = @import("toolbox.zig");

const types = protocol.types;
const wire = protocol.worker;
const Event = protocol.Event;
const Chat = protocol.Chat;
const RunPhase = protocol.RunPhase;
const Message = types.Message;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.worker);

/// A command or an MCP call runs at most this long.
const tool_timeout: f64 = 300.0;

/// A call stopped at its time limit: the label (where its output does not
/// have it yet, as a Python cell's) and what to do instead, for the model.
fn timeoutNote(ru: *Run, j: *tools.Job, output: []const u8) []const u8 {
    var out = output;
    if (std.mem.indexOf(u8, out, "[timed out after") == null)
        out = ru.fmt("{s}\n[timed out after {d} s: stopped]", .{ out, j.limit_s });
    const what: []const u8 = if (std.mem.eql(u8, j.name, "bash"))
        "It ran past its time limit. For a long command, run it again with \"background\": true (no time limit; you are told when it ends)."
    else if (std.mem.eql(u8, j.name, "ssh"))
        "It ran past its time limit. Give timeout_minutes (up to 60) for a longer one, or \"background\": true (no time limit; you are told when it ends)."
    else if (std.mem.eql(u8, j.name, "python") or std.mem.eql(u8, j.name, "ssh_run_script"))
        "It ran past its time limit. Give timeout_minutes (up to 60) for a longer one."
    else
        return out;
    return ru.fmt("{s}\n{s}", .{ out, what });
}
/// File transfers (ssh_upload, ssh_download) may take longer.
const transfer_timeout: f64 = 1800.0;
/// An MCP server must be ready within this (seconds).
const mcp_start_timeout = 60.0;

/// A tool call that runs for real.
const Job = union(enum) {
    builtin: *tools.Job,
    mcp: *mcp.Call,
    /// Its MCP server is still starting.
    /// `server`: its name (a restart replaces the client: the call goes
    /// to the new one).
    mcp_start: struct { client: *mcp.Client, tool: []const u8, input: []const u8, server: []const u8 = "" },
    /// A subagent: its chat is being created (chat 0), then it runs; done
    /// with its last answer.
    child: struct {
        req: u32,
        chat: u32 = 0,
        task: []const u8,
        model: u8,
        kind: protocol.ChatKind,
        done: bool = false,
        result: tools.Result = .{ .output = "" },
        /// Its limits: dollars, LLM calls (0: the worker's).
        budget: f64 = 1.0,
        max_calls: u32 = 0,
        /// The call ends as soon as it has begun; its parent is told when it ends.
        background: bool = false,
    },
    /// A command of the master agent, sent to the hub.
    remote: struct { req: u32, what: []const u8, done: bool = false, result: tools.Result = .{ .output = "" } },
    /// workspaces, ask_workspace, message_chat, chat_status: the hub answers
    /// (xanswer); a request that waits ends with the other chat (xended).
    xwait: struct { req: u32, kind: enum { query, request, message }, background: bool = false, chat: u32 = 0, done: bool = false, result: tools.Result = .{ .output = "" } },
    /// Answered by the worker itself, at once.
    done: tools.Result,
    /// A background task that is starting: the call ends when it has begun.
    task_start: struct { chat: u32, id: u32 },
    /// task_wait: a task's output is looked at until a text shows up, the
    /// task ends, or the time is up.
    task_wait: *TaskWait,
};

/// What task_wait waits for (in the run's memory).
const TaskWait = struct {
    chat: u32,
    id: u32,
    /// A plain text, or a regex (null: the end of the task).
    literal: []const u8 = "",
    regex: ?*const fts.Regex = null,
    /// As the model gave it (for the answer).
    pattern: []const u8 = "",
    timeout_s: f64,
    /// The bytes of its output looked at so far (whole lines).
    scanned: u64 = 0,
    /// All it had written when only an unfinished line was left: nothing to
    /// look at until it writes more.
    caught: u64 = std.math.maxInt(u64),

    fn wantsText(x: *const TaskWait) bool {
        return x.literal.len > 0 or x.regex != null;
    }

    fn matches(x: *const TaskWait, line: []const u8) bool {
        if (x.regex) |re| return re.isMatch(line) catch false;
        return std.mem.indexOf(u8, line, x.literal) != null;
    }
};

/// A worktree's git work (worktree.zig) on a task of its own: what it needs,
/// copied, and what it found. `action` null: making it.
const WtOp = struct {
    arena: std.heap.ArenaAllocator,
    chat: u32,
    client: u32,
    req: u32,
    action: ?types.WorktreeAction,
    env: ?*const std.process.Environ.Map,
    wt: types.Worktree = undefined,
    root: []const u8 = "",
    dest: []const u8 = "",
    title: []const u8 = "",
    future: std.Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),
    ok: bool = false,
    text: []const u8 = "",
    made: ?types.Worktree = null,
    refreshed: ?types.Worktree = null,
    conflicts: []const u8 = "",
    url: []const u8 = "",
    /// No reply (the bar refreshed after a run).
    quiet: bool = false,
    /// Its chat was deleted: its work saved, the worktree removed.
    drop: bool = false,
    /// Made for a task the user allowed: its agent starts on this then.
    then_prompt: []const u8 = "",
    then_model: u8 = 0,
};

fn runWtOp(op: *WtOp, io: std.Io) void {
    defer op.done.store(true, .release);
    const a = op.arena.allocator();
    const env = op.env;
    if (op.drop) {
        const r = worktree_mod.saveAndRemove(a, io, env, op.wt, op.chat);
        op.ok = r.ok;
        op.text = r.text;
        return;
    }
    const action = op.action orelse {
        switch (worktree_mod.create(a, io, env, op.root, op.dest, op.chat, op.title)) {
            .ok => |wt| {
                op.made = worktree_mod.refresh(a, io, env, wt);
                op.ok = true;
            },
            .fail => |why| op.text = why,
        }
        return;
    };
    switch (action) {
        .refresh => op.ok = true,
        .diff => {
            const d = worktree_mod.diff(a, io, env, op.wt);
            op.ok = d.ok;
            op.text = d.text;
            return;
        },
        .update => {
            const u = worktree_mod.update(a, io, env, op.wt);
            op.ok = u.ok;
            op.text = u.text;
            op.conflicts = u.conflicts;
        },
        .merge => {
            const m = worktree_mod.merge(a, io, env, op.wt);
            op.ok = m.ok;
            op.text = m.text;
        },
        .discard => {
            const d = worktree_mod.discard(a, io, env, op.wt);
            op.ok = d.ok;
            op.text = d.text;
            return;
        },
        .bring => {
            const b = worktree_mod.bring(a, io, env, op.wt);
            op.ok = b.ok;
            op.text = b.text;
        },
        .pr => {
            const r = worktree_mod.pr(a, io, env, op.wt);
            op.ok = r.ok;
            op.text = r.text;
            op.url = r.url;
        },
    }
    op.refreshed = worktree_mod.refresh(a, io, env, op.wt);
}

/// A copy of `wt` in `a` (a task reads it while the state changes).
fn copyWorktree(a: Allocator, wt: types.Worktree) !types.Worktree {
    var c = wt;
    c.path = try a.dupe(u8, wt.path);
    c.folder = try a.dupe(u8, wt.folder);
    c.repo = try a.dupe(u8, wt.repo);
    c.branch = try a.dupe(u8, wt.branch);
    c.base = try a.dupe(u8, wt.base);
    c.base_commit = try a.dupe(u8, wt.base_commit);
    c.note = try a.dupe(u8, wt.note);
    c.pr_url = try a.dupe(u8, wt.pr_url);
    c.setup = try a.dupe(u8, wt.setup);
    const copied = try a.alloc([]const u8, wt.copied.len);
    for (copied, wt.copied) |*d, f| d.* = try a.dupe(u8, f);
    c.copied = copied;
    return c;
}

/// A side question (/btw) being answered: one request, apart from any run.
const Side = struct {
    chat: u32,
    id: u32,
    model: u8,
    call: *anthropic.Call,
    text: std.ArrayList(u8) = .empty,
    usage: anthropic.Usage = .{},
    failure: []const u8 = "",
    last_event: f64 = 0,
};

/// More changes than this under one top folder at once: one entry for it.
const rollup_files = 200;

/// How a side question is put to the model.
const side_intro = "(A side question from the user, while you work. Answer it briefly from what is above, as plain text; do not call any tool. Your answer is shown to the user apart: it is not added to the conversation, and your work goes on as before. A call that shows as not finished is still running.)\n\n";

/// Background tasks running at once in a chat.
const max_tasks_per_chat = 8;
/// Subagents running on their own at once, per chat.
const max_background_subagents = 4;
/// A task's end prompts the model at most this many times in a row without
/// the user saying anything (a model that keeps starting tasks would go on
/// by itself, spending tokens).
const max_auto_prompts = 3;
const ru_limit_note = "\n(You were not prompted about this: 3 automatic messages in a row. The user will read it.)";

/// A real model's call that runs. The calls of one answer run at the same
/// time, except one that changes things (not read-only, not a subagent):
/// that one runs alone.
const Exec = struct {
    /// Its tool message.
    msg: u32,
    job: ?Job = null,
    /// Why it cannot run (no job).
    err: []const u8 = "",
    t0: f64,
};

/// A subagent stops when its prompt has cost this much (dollars), unless
/// its caller gives another limit (max_cost).
const default_budget = 1.0;

/// A script's MCP call (script_bridge.zig).
const BridgeCall = struct {
    req: *script_bridge.Req,
    client: *mcp.Client,
    /// The server's own name of the tool.
    tool: []const u8,
    /// null: its server is starting.
    call: ?*mcp.Call = null,
    /// Its chat was stopped: it ends now.
    stopped: bool = false,
};

/// A script's MCP call that waits for the user: a question card in its
/// chat (Allow, Always allow, Deny), as an approval would be.
const BridgeAsk = struct {
    req: *script_bridge.Req,
    chat: u32,
    /// Its question card.
    msg: u32,
    client: *mcp.Client,
    tool: []const u8,
};

/// One MCP call a script made (or that was refused).
const BridgeLog = struct { chat: u32, t: f64, name: []const u8, failed: bool };

/// How a command's result says which MCP tools its scripts called.
const bridge_marker = "[MCP calls from the script:";

/// A form an MCP server asked the user to fill, shown as a question card.
const OpenForm = struct {
    chat: u32,
    /// Its question card.
    msg: u32,
    client: *mcp.Client,
    id_json: []const u8,
    fields: []const Field,

    const Field = struct {
        key: []const u8,
        kind: enum { text, number, integer, boolean, choice, choices },
        /// choice / choices: the values the server wants (the card shows
        /// their titles).
        values: []const []const u8 = &.{},
        required: bool = false,
        /// number / integer: the range; choices: how many.
        min: ?f64 = null,
        max: ?f64 = null,
    };
};

/// Subagents of subagents of... stop here.
const max_depth = 2;

/// A real model's run stops after this many LLM calls for one prompt.
const default_max_calls = 40;
/// A request that sends nothing for this long (seconds) is given up.
const llm_idle_timeout = 600.0;
/// A request that takes longer than this (seconds) is given up.
const llm_total_timeout = 1800.0;

/// Steps of the loop. wait: questions to the user; approve: a tool call waits
/// for permission. The mock: start, think, gen, stream, ask_gen. A real
/// model: llm_start (send the request), llm_stream (read it), llm_tools (run
/// the calls of the answer, one by one).
const Phase = enum { start, think, gen, exec, stream, ask_gen, wait, approve, llm_start, llm_stream, llm_tools, hook };

/// A hook's command that runs (hooks.zig).
const HookJob = struct {
    job: *tools.Job,
    hook: hooks.Hook,
    /// When it started (real time, ms: the command is real, whatever the clock of tests).
    t0_ms: i64,
    /// A tool event's call (its message).
    msg: u32 = 0,
    timed_out: bool = false,
};

/// A hook's command that ended, and what it did.
const HookResult = struct { h: HookJob, out: tools.HookOut };

/// What a run waits for its hooks to decide.
const HookAfter = enum { none, prompt, pre_tool, stop, queued };

/// A block of the answer being streamed.
const LlmBlock = struct {
    kind: anthropic.BlockKind = .other,
    /// Its message in the chat (none for ask_user until it is complete).
    msg: ?u32 = null,
    id: []const u8 = "",
    name: []const u8 = "",
    input: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
    chars: usize = 0,
    t0: f64 = 0,
};

/// What a check of a watch reported (check_report).
const CheckReport = struct {
    status: types.WatchStatus,
    marker: []const u8 = "",
    summary: []const u8 = "",
    notes: []const u8 = "",
    next_minutes: u32 = 0,
    reason: []const u8 = "",
};

/// The agent loop of one chat, for one prompt.
const Run = struct {
    /// What the run allocates (its texts, its lists), freed when it is over
    /// (freeRun). What goes into the chat is copied there (Worker.emit).
    arena: std.heap.ArenaAllocator,
    chat: *Chat,
    steps: []const scripts.Step,
    step: usize = 0,
    phase: Phase = .start,
    phase_t0: f64 = 0,
    /// Index of the message the current step writes into.
    msg: u32 = 0,
    /// How much of the text of the step was sent.
    shown: usize = 0,
    last_emit: f64 = 0,
    model: u8,
    thinking: types.Thinking,
    prompt_t0: f64,
    prompt: types.PromptInfo = .{},
    // the LLM call in progress
    turn_open: bool = false,
    turn_t0: f64 = 0,
    turn_created: i64 = 0,
    llm: f64 = 0,
    tool: f64 = 0,
    think_tokens: u64 = 0,
    out_chars: u64 = 0,
    /// New input tokens since the last call (the prompt, tool results).
    pending_in: u64 = 0,
    /// The mock's tool call in progress.
    job: ?Job = null,
    /// What a change that waits for the user would do, being worked out.
    preview: ?*tools.Job = null,
    preview_msg: u32 = 0,
    /// A real model's calls in progress (several at once).
    execs: std.ArrayList(Exec) = .empty,
    /// When they began running (the turn's tool time is the wall time).
    execs_t0: f64 = 0,
    /// The output of the last tool ("{last_output}" in the next message).
    last_output: []const u8 = "",
    // waiting for the user
    ask_msg: ?u32 = null,
    wait_t0: f64 = 0,
    /// The answers as the agent reads them ("{answers}" in its next message).
    answers_md: []const u8 = "",
    /// The text being streamed (the step's, with "{answers}" replaced).
    say_text: []const u8 = "",
    // what run_status says
    status_phase: RunPhase = .running,
    status_label: []const u8 = "Running",
    // a real model's run
    llm_mode: bool = false,
    /// When the stream last sent something.
    last_event: f64 = 0,
    /// The index of the prompt (the run's first message).
    first_msg: u32 = 0,
    call: ?*anthropic.Call = null,
    calls: u32 = 0,
    blocks: std.ArrayList(LlmBlock) = .empty,
    resp_model: []const u8 = "",
    usage: anthropic.Usage = .{},
    stop_reason: []const u8 = "",
    failure: []const u8 = "",
    /// The calls of the answer, in order (message indices), and the next one.
    queue: std.ArrayList(u32) = .empty,
    queue_pos: usize = 0,
    finished: bool = false,
    errored: bool = false,
    /// Entrance `propose_move` approved by the user: emitted to hub right after `endRun` finishes to `.idle`.
    pending_move: ?@FieldType(protocol.worker.FromWorker, "propose_move_exec") = null,
    // subagents
    /// The run that started this one (a subagent's).
    parent: ?*Run = null,
    depth: u8 = 0,
    /// What the agent that started it said while it ran: read at its next step.
    inbox: std.ArrayList([]const u8) = .empty,
    /// It was about to end with that unread: one more step, once.
    inbox_retried: bool = false,
    /// The user's queued messages (Chat.queue, by id) its prompt hooks
    /// were asked about: given to the model next.
    queue_ids: std.ArrayList(u32) = .empty,
    /// A hook refused the prompt: it ends, nothing more is sent.
    refused: bool = false,
    /// The other chats at work in this folder it was told of (their ids and
    /// changed files): told again when that changes.
    peers_seen: []const u8 = "",
    /// The journal (Worker.jr): where it caught up to, where the run began
    /// in it (0: not yet), and when it last read each file (the seq then).
    journal_seen: u64 = 0,
    journal_start: u64 = 0,
    reads: std.StringHashMapUnmanaged(u64) = .empty,
    /// Stop it at the next tick (its parent stopped).
    stop_requested: bool = false,
    /// Where the current LLM call's messages begin.
    call_first_msg: u32 = 0,
    /// Hooks the run waits for (prompt, pre_tool, stop), and those after
    /// tool results (the next request waits for them).
    hook_jobs: std.ArrayList(HookJob) = .empty,
    post_hooks: std.ArrayList(HookJob) = .empty,
    hook_after: HookAfter = .none,
    /// The call whose pre_tool hooks said yes (they do not run again).
    pre_hooked: ?u32 = null,
    prompt_hooked: bool = false,
    /// A prompt the user typed (not an automatic one): prompt hooks.
    user_prompt: bool = false,
    /// Times stop hooks sent the agent back to work, in a row.
    stop_rounds: u32 = 0,
    hook_errors_told: bool = false,
    /// The hooks of `hook_jobs` that ended, until all have.
    hook_done: std.ArrayList(HookResult) = .empty,
    /// A subagent's limits (0: none / the worker's).
    budget: f64 = 0,
    /// Told that its budget cannot be kept (a model without a price).
    budget_warned: bool = false,
    max_calls: u32 = 0,
    /// Answers cut at the output limit that were continued.
    continues: u8 = 0,
    /// Times it went on after a restart (run_status says it).
    resumes: u8 = 0,
    // compaction (llm.needsCompaction, /compact)
    /// The request in progress writes a summary of the context (it makes no
    /// messages: its text is the `compacted` message).
    compacting: bool = false,
    /// /compact: the run only compacts.
    compact_only: bool = false,
    /// A compaction failed in this run: not tried again in it.
    no_compact: bool = false,
    compact_text: std.ArrayList(u8) = .empty,
    compact_before: u64 = 0,
    /// The request's system prompt and tool definitions, about (tokens).
    est_system: u64 = 0,
    est_tools: u64 = 0,
    /// When the shown input of a streaming call was last updated.
    input_shown_at: f64 = 0,
    // a check of a watch
    /// The watch (0: not a check), and the chat that has it.
    watch: u32 = 0,
    watch_chat: u32 = 0,
    /// What it reported.
    report: ?CheckReport = null,
    /// It ended an answer without reporting, and was told to.
    report_asked: bool = false,
    /// What the chat's model is told of its watches, for this whole run (the
    /// system prompt stays the same from call to call: the cache).
    watch_note: ?[]const u8 = null,

    fn mem(ru: *Run) Allocator {
        return ru.arena.allocator();
    }

    fn fmt(ru: *Run, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(ru.mem(), f, args) catch "";
    }
};

const WatchReq = struct { req: u32, chat: u32, watch: u32 };

pub const Worker = struct {
    gpa: Allocator,
    /// For the tool jobs (they allocate on their own tasks).
    job_gpa: Allocator = heap.gpa,
    io: std.Io,
    st: protocol.State,
    workspace: u32 = 0,
    ready: bool = false,
    /// The hub asked it to stop.
    exiting: bool = false,
    /// Lines for the hub, taken by `drain`.
    out: std.ArrayList([]const u8) = .empty,
    runs: std.ArrayList(*Run) = .empty,
    /// Chats whose queued messages start a run once their run is gone.
    queue_now: std.ArrayList(u32) = .empty,
    /// The ids of queued messages.
    queue_seq: u32 = 0,
    /// The file tools' changes of this workspace's chats while they work
    /// (journal.zig): made when first needed, emptied when no run is left.
    jr: ?journal_mod.Journal = null,
    /// The folder's changes by anyone (watcher.zig), while the journal is in
    /// use; the file tools' own writes (not news twice), and the chats whose
    /// commands ended a moment ago (what they wrote may still come).
    watcher: ?*watcher_mod.Watcher = null,
    /// (real time, ms: the system's news comes in real time)
    tool_paths: std.StringHashMapUnmanaged(i64) = .empty,
    cmd_recent: std.ArrayList(struct { chat: u32, until: i64 }) = .empty,
    /// The MCP servers (programs) started again in a chat's worktree: its
    /// chat (the one that has the worktree), the client.
    mcp_wt: std.ArrayList(struct { chat: u32, client: *mcp.Client }) = .empty,
    /// Worktrees' git work under way (WtOp); the command being handled (its
    /// reply waits for that work when `reply_deferred`).
    wt_ops: std.ArrayList(*WtOp) = .empty,
    cur_client: u32 = 0,
    cur_req: u32 = 0,
    reply_deferred: bool = false,
    /// Side questions being answered (/btw), and their ids.
    sides: std.ArrayList(*Side) = .empty,
    side_seq: u32 = 0,
    /// Jobs of stopped runs, still ending: freed when they are done.
    orphans: std.ArrayList(*tools.Job) = .empty,
    /// The MCP servers it runs.
    mcp_clients: std.ArrayList(*mcp.Client) = .empty,
    /// Stopped MCP clients, joined when their task ends.
    mcp_dead: std.ArrayList(*mcp.Client) = .empty,
    /// Scripts' MCP calls (script_bridge.zig) that run, or wait for their
    /// server to start.
    bridge_calls: std.ArrayList(BridgeCall) = .empty,
    /// The scripts' MCP calls lately (the footer of a command's result).
    bridge_log: std.ArrayList(BridgeLog) = .empty,
    /// Scripts' MCP calls waiting for the user's decision.
    bridge_asks: std.ArrayList(BridgeAsk) = .empty,
    next_ask_id: u32 = 1,
    /// Requests to the hub (subagent chats, master commands).
    next_req: u32 = 1,
    /// For the real models (the host sets it from its environment).
    /// Keys and addresses of the providers (the host sets them).
    providers: llm.Configs = .{},
    /// The ssh hosts' passwords and passphrases (by name), and the server's
    /// file of known host keys (ToWorker.ssh_secrets).
    ssh_secrets: []const wire.SshSecret = &.{},
    ssh_known_hosts: []const u8 = "",
    /// The file of the system prompt ("" or missing: the built-in one; the
    /// host sets it: system_prompt.md in the server's data folder).
    system_prompt_file: []const u8 = "",
    /// hooks.json (the host sets it; "": none). Read at each event.
    hooks_file: []const u8 = "",
    /// <data>/memory (the host or a test sets it; "": in the data folder
    /// when there is one, else beside the tasks' folder).
    memory_dir: []const u8 = "",
    /// Each chat's memory index (its top chat's: subagents use that one),
    /// taken at its first request, again after a compaction and on /memory
    /// reload: the system prompt stays the same from call to call (the
    /// cache), whatever other chats save. In w.gpa.
    memory_snaps: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    /// What the prompt being handled gives the model besides its text.
    prompt_context: []const u8 = "",
    /// LLM calls for one prompt (AGENT_MAX_CALLS).
    max_calls: u32 = default_max_calls,
    /// Requests at once to one provider, from this worker (the others wait).
    max_requests: u32 = 4,
    /// MCP servers' forms waiting for the user.
    forms: std.ArrayList(OpenForm) = .empty,
    /// The background tasks that run, those of removed chats still ending.
    tasks: std.ArrayList(*bg.Task) = .empty,
    dying_tasks: std.ArrayList(*bg.Task) = .empty,
    /// At the next tick: the tasks the state says run (a restart).
    recover_tasks: bool = false,
    /// Check chats asked of the hub, not made yet.
    watch_reqs: std.ArrayList(WatchReq) = .empty,
    /// A command's reply: the piece of output of a task_read.
    reply_piece: ?bg.Piece = null,
    /// A command's reply: its `chat` (task_run: the task's id), and the
    /// words of its error (in `reply_gpa`).
    reply_chat: ?u32 = null,
    reply_text: []const u8 = "",
    reply_gpa: Allocator = undefined,
    t0: std.Io.Timestamp,
    /// Tests: the time, set by hand.
    fake_now: ?f64 = null,

    pub fn create(gpa: Allocator, io: std.Io) !*Worker {
        const w = try gpa.create(Worker);
        w.* = .{ .gpa = gpa, .io = io, .st = .init(gpa), .t0 = std.Io.Clock.awake.now(io) };
        // a removed chat's memory goes with it
        w.st.chat_arenas = true;
        return w;
    }

    // -----------------------------------------------------------------------
    //  Transport side
    // -----------------------------------------------------------------------

    /// One line from the hub.
    pub fn input(w: *Worker, line: []const u8) void {
        // (decoded in a scratch arena: what is kept is copied, the events
        // into their chat's memory)
        var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer scratch.deinit();
        const msg = protocol.decode(wire.ToWorker, scratch.allocator(), line) catch |err| {
            log.warn("bad line from the hub ({t}): {s}", .{ err, line[0..@min(line.len, 200)] });
            return;
        };
        switch (msg) {
            .init => |x| w.workspace = x.workspace,
            .ssh_secrets => {
                // (kept: decoded again in w.gpa; rare)
                const kept = protocol.decode(wire.ToWorker, w.gpa, line) catch return;
                w.ssh_secrets = kept.ssh_secrets.secrets;
                w.ssh_known_hosts = kept.ssh_secrets.known_hosts;
                // the MCP variables' stored values: a server whose values changed starts again
                tools.setStoredVars(w.gpa, w.ssh_secrets, "mcp:");
                w.syncMcp();
            },
            .event => |x| {
                // (before it goes from the state)
                if (x.ev == .chat_removed) {
                    if (w.st.chat(x.ev.chat_removed.chat)) |gone| w.dropWorktree(gone);
                    w.dropMemorySnap(x.ev.chat_removed.chat);
                    w.dropChatTasks(x.ev.chat_removed.chat);
                    tools.removeSavedOf(w.job_gpa, w.io, x.ev.chat_removed.chat);
                }
                w.st.apply(w.st.seq + 1, w.owned(x.ev)) catch |err| {
                    log.warn("event {t} of chat {?d} (message {d}, it has {d}; ready {}, seq {d}) does not apply: {t}", .{ x.ev, x.ev.chatId(), if (x.ev == .message_added) x.ev.message_added.index else 0, if (x.ev.chatId()) |id| (if (w.st.chat(id)) |c| c.messages.items.len else 0) else 0, w.ready, w.st.seq, err });
                    return;
                };
                // a chat that went away takes its run with it
                if (x.ev == .chat_removed or x.ev == .workspace_removed) w.dropGoneRuns();
                // and its Python interpreters
                if (x.ev == .chat_removed) {
                    var buf: [32]u8 = undefined;
                    tools.closeKernelsOf(w.io, std.fmt.bufPrint(&buf, "chat{d}", .{x.ev.chat_removed.chat}) catch "");
                }
                // the MCP servers to run (or their folder) changed
                if (x.ev == .mcp_servers or x.ev == .workspace_configured) w.syncMcp();
            },
            .ready => {
                w.ready = true;
                for (w.st.workspaces.items) |ws| for (ws.chats.items) |c| for (c.messages.items) |m| {
                    if (m == .ask) w.next_ask_id = @max(w.next_ask_id, m.ask.id + 1);
                };
                w.syncMcp();
                w.recover_tasks = true;
            },
            .command => |x| {
                var rep: protocol.Reply = .{ .id = x.id };
                w.reply_gpa = scratch.allocator();
                w.reply_piece = null;
                w.reply_chat = null;
                w.reply_text = "";
                w.cur_client = x.client;
                w.cur_req = x.id;
                w.reply_deferred = false;
                w.command(x.cmd) catch |err| {
                    rep.ok = false;
                    rep.err = if (w.reply_text.len > 0) w.reply_text else @errorName(err);
                    w.reply_deferred = false;
                };
                rep.chat = w.reply_chat;
                // (its work goes on: the reply comes when it ends)
                if (w.reply_deferred) return;
                if (w.reply_piece) |p| {
                    rep.output = p.text;
                    rep.first = p.first;
                    rep.total = p.total;
                }
                w.send(.{ .reply = .{ .client = x.client, .reply = rep } });
            },
            .chat_created => |x| w.onChatCreated(x.req, x.chat),
            .models_reload => {
                const models = @import("models.zig");
                if (models.snapshot_path.len == 0) return;
                const reg = models.loadSnapshot(w.gpa, w.io, models.snapshot_path) catch return;
                models.use(reg);
                tools.more_secrets = reg.secret_vars;
                // (what commands get: the keys models.json names are out of it)
                if (tools.server_environ) |e| tools.setEnviron(w.gpa, e) catch {};
                tools.setMcpOnly(w.gpa, w.st.mcp);
                log.info("models: read again ({d} from models.json)", .{reg.count});
            },
            .@"resume" => |x| if (w.st.chat(x.chat)) |c| w.resumeRun(c),
            .command_done => |x| w.onCommandDone(x.req, x.ok, x.err),
            .xanswer => |x| w.onXAnswer(x.req, x.ok, x.output, x.chat),
            .xended => |x| w.onXEnded(x.chat, x.from, x.text),
            .shutdown => {
                w.exiting = true;
                w.closeTasks();
                // git work under way: it ends first (a worktree half made...)
                while (w.wt_ops.items.len > 0) w.awaitWtOp(w.wt_ops.items[0]);
                // side questions: not answered any more
                for (w.sides.items) |sd| {
                    sd.call.cancel();
                    sd.call.finish();
                }
                w.sides.clearRetainingCapacity();
                for (w.runs.items) |ru| {
                    w.abandonJob(ru);
                    // an open request: closed (its task must end)
                    if (ru.call) |call| {
                        call.cancel();
                        call.finish();
                        ru.call = null;
                    }
                }
                for (w.mcp_clients.items) |c| {
                    c.stop();
                    w.mcp_dead.append(w.gpa, c) catch {};
                }
                w.mcp_clients.clearRetainingCapacity();
                for (w.mcp_wt.items) |x| {
                    x.client.stop();
                    w.mcp_dead.append(w.gpa, x.client) catch {};
                }
                w.mcp_wt.clearRetainingCapacity();
            },
        }
    }

    /// Advances the agent loops.
    pub fn tick(w: *Worker) void {
        w.tickMcp();
        w.tickBridge();
        // ssh sessions idle for long: closed
        tools.reapSessions(w.io);
        var k: usize = 0;
        while (k < w.orphans.items.len) {
            const j = w.orphans.items[k];
            if (j.isDone()) {
                j.finish();
                _ = w.orphans.swapRemove(k);
            } else k += 1;
        }
        // shutting down: what runs ends, nothing new starts (a run would send
        // its next request)
        if (w.exiting) return;
        // the log is still coming: a task that "ended" here would write in a chat
        // only half known, at the wrong place, and it would stay wrong
        if (!w.ready) return;
        var i: usize = 0;
        while (i < w.runs.items.len) {
            const ru = w.runs.items[i];
            if (w.tickRun(ru)) i += 1 else {
                _ = w.runs.orderedRemove(i);
                w.freeRun(ru);
            }
        }
        w.tickSides();
        w.tickWtOps();
        w.tickWatcher();
        w.trimJournal();
        // what the user queued while a run that ended worked: a new run
        while (w.queue_now.pop()) |id| {
            const c = w.st.chat(id) orelse continue;
            if (w.runOf(c) == null and c.queue.len > 0) w.startQueued(c);
        }
        w.tickTasks();
    }

    /// The lines to send to the hub since the last call; give them back
    /// with `freeDrained` once written. (In job_gpa, not w.gpa: in the
    /// worker's arena every line ever sent would be kept.)
    pub fn drain(w: *Worker) []const []const u8 {
        if (w.out.items.len == 0) return &.{};
        return w.out.toOwnedSlice(w.job_gpa) catch &.{};
    }

    pub fn freeDrained(w: *Worker, lines: []const []const u8) void {
        if (lines.len == 0) return;
        for (lines) |l| w.job_gpa.free(l);
        w.job_gpa.free(lines);
    }

    fn send(w: *Worker, m: wire.FromWorker) void {
        const line = protocol.encode(w.job_gpa, m) catch return;
        w.out.append(w.job_gpa, line) catch w.job_gpa.free(line);
    }

    /// Applies the event here, and sends it to the hub.
    fn emit(w: *Worker, ev: Event) void {
        w.st.apply(w.st.seq + 1, w.owned(ev)) catch |err| {
            log.err("event {t} not applied: {t}", .{ ev, err });
            return;
        };
        w.send(.{ .event = ev });
    }

    /// The event with its texts copied where the state keeps them: a chat's
    /// into the chat's memory (freed with it), others into w.gpa. Then what
    /// made it (a run, a decoded line) can be freed. (The deltas: the state
    /// copies their text itself.)
    fn owned(w: *Worker, ev: Event) Event {
        switch (ev) {
            .text_delta, .thinking_delta, .chat_removed, .workspace_removed => return ev,
            else => {},
        }
        const a = if (ev.chatId()) |id| w.st.chatAllocOf(id) orelse w.gpa else w.gpa;
        const line = protocol.encode(w.job_gpa, ev) catch return ev;
        defer w.job_gpa.free(line);
        return protocol.decode(Event, a, line) catch |err| {
            log.err("event {t} not copied: {t}", .{ ev, err });
            return ev;
        };
    }

    /// A run that is over (out of `runs`): its memory goes. Its subagents
    /// forget it.
    fn freeRun(w: *Worker, ru: *Run) void {
        for (w.runs.items) |r2| if (r2.parent == ru) {
            r2.parent = null;
        };
        ru.arena.deinit();
        w.job_gpa.destroy(ru);
    }

    fn dropGoneRuns(w: *Worker) void {
        var i: usize = 0;
        while (i < w.runs.items.len) {
            const ru = w.runs.items[i];
            if (w.st.chat(ru.chat.id) == null) {
                w.abandonJob(ru);
                _ = w.runs.orderedRemove(i);
                w.freeRun(ru);
            } else i += 1;
        }
    }

    /// Kills the run's commands and MCP calls, stops its subagents.
    fn abandonJob(w: *Worker, ru: *Run) void {
        w.dropHooks(ru);
        w.dropPreview(ru);
        w.abandonSlot(&ru.job);
        for (ru.execs.items) |*e| w.abandonSlot(&e.job);
    }

    fn abandonSlot(w: *Worker, slot: *?Job) void {
        const job = slot.* orelse return;
        slot.* = null;
        switch (job) {
            .builtin => |j| {
                // freed when it ends
                j.cancel();
                w.orphans.append(w.gpa, j) catch {};
            },
            .mcp => |call| {
                call.cancel();
                call.finish();
            },
            // (a background task goes on: it is meant to outlive the run)
            .mcp_start, .remote, .done, .task_start, .task_wait => {},
            // the other workspace's chat goes on (the user stops it there),
            // but this one is not to be told of its end
            .xwait => |x| if (x.kind == .request and x.chat != 0 and !x.done) w.send(.{ .xquiet = .{ .chat = x.chat } }),
            // its subagent stops too
            .child => |x| if (x.chat != 0) {
                for (w.runs.items) |r2| {
                    if (r2.chat.id == x.chat) r2.stop_requested = true;
                }
            },
        }
    }

    // -----------------------------------------------------------------------
    //  Subagents, and the master agent's tools
    // -----------------------------------------------------------------------

    /// The tools that are the worker's own: subagents, the master's.
    fn agentTool(w: *Worker, ru: *Run, name: []const u8, args: []const u8) ?Job {
        const eql = std.mem.eql;
        const gpa = ru.mem();
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        if (eql(u8, name, "list_subagents") or eql(u8, name, "message_agent") or eql(u8, name, "stop_agent")) return w.subagentTool(ru, name, args);
        if (eql(u8, name, "propose_task")) return w.proposeTask(ru, args);
        if (eql(u8, name, "workspaces") or eql(u8, name, "ask_workspace") or eql(u8, name, "message_chat") or eql(u8, name, "chat_status") or eql(u8, name, "inbox") or eql(u8, name, "goal") or eql(u8, name, "toolbox") or eql(u8, name, "teams") or eql(u8, name, "m365") or eql(u8, name, "reminder")) return w.workspaceTool(ru, name, args);
        if (eql(u8, name, "delegate_task") or eql(u8, name, "fork_agent")) {
            const fork = eql(u8, name, "fork_agent");
            const A = struct { task: []const u8 = "", title: []const u8 = "", model: []const u8 = "", max_cost: f64 = default_budget, max_calls: u32 = 0 };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
            if (std.mem.trim(u8, a.task, " \t\r\n").len == 0) return .{ .done = .{ .output = "no task", .failed = true } };
            if (ru.depth >= max_depth) return .{ .done = .{ .output = "Subagents cannot start more subagents here.", .failed = true } };
            const On = struct { background: bool = false };
            const on_its_own = (std.json.parseFromSliceLeaky(On, gpa, args, opts) catch On{}).background;
            if (w.backgroundRefused(ru, on_its_own)) |why| return .{ .done = .{ .output = why, .failed = true } };
            // a fork: the same model, by design (its history is this one's)
            var model = ru.model;
            if (!fork and a.model.len > 0) {
                model = types.modelIndex(a.model) orelse return .{ .done = .{ .output = ru.fmt("There is no model named '{s}'.", .{a.model}), .failed = true } };
            }
            const req = w.next_req;
            w.next_req += 1;
            const title = ru.fmt("{s} {s}", .{ if (fork) "fork:" else "->", if (a.title.len > 0) a.title else titleFrom(gpa, a.task, 30) });
            w.send(.{ .create_chat = .{
                .req = req,
                .parent = ru.chat.id,
                .title = title,
                .kind = if (fork) .fork else .delegate,
                .fork_at = if (fork) ru.msg else 0,
            } });
            return .{ .child = .{ .req = req, .background = on_its_own, .task = a.task, .model = model, .kind = if (fork) .fork else .delegate, .budget = if (a.max_cost > 0) a.max_cost else default_budget, .max_calls = a.max_calls } };
        }
        const is_master = if (w.st.workspace(w.workspace)) |ws| ws.master else false;
        if (eql(u8, name, "propose_move")) {
            if (!is_master) return .{ .done = .{ .output = "Only HQ / Entrance chats can propose moving to another workspace.", .failed = true } };
            if (ru.chat.parent != 0 or ru.chat.kind != .normal) return .{ .done = .{ .output = "Only top-level user chats can be moved to another workspace.", .failed = true } };
            const P = struct {
                workspace: []const u8 = "",
                new_topic_name: []const u8 = "",
                group: []const u8 = "default",
                reason: []const u8 = "",
                next_step: []const u8 = "",
            };
            const p = std.json.parseFromSliceLeaky(P, gpa, args, opts) catch return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
            const ws_ref = std.mem.trim(u8, p.workspace, " \t\r\n");
            const topic = std.mem.trim(u8, p.new_topic_name, " \t\r\n");
            if (ws_ref.len == 0 and topic.len == 0) {
                return .{ .done = .{ .output = "Specify either `workspace` (existing workspace name or id) or `new_topic_name`.", .failed = true } };
            }
            const grp = std.mem.trim(u8, p.group, " \t\r\n");
            ru.pending_move = .{
                .chat = ru.chat.id,
                .workspace = ws_ref,
                .new_topic_name = topic,
                .group = if (grp.len > 0) grp else "default",
                .reason = std.mem.trim(u8, p.reason, " \t\r\n"),
                .next_step = std.mem.trim(u8, p.next_step, " \t\r\n"),
                .model = ru.model,
                .thinking = ru.thinking,
            };
            const label = if (topic.len > 0) ru.fmt("new Topic \"{s}\"", .{topic}) else ru.fmt("workspace \"{s}\"", .{ws_ref});
            return .{ .done = .{ .output = ru.fmt("Move approved by the user. Handing off this chat to {s} and continuing there now.", .{label}) } };
        }
        const master_tool = eql(u8, name, "list_agents") or eql(u8, name, "read_chat") or eql(u8, name, "send_prompt") or eql(u8, name, "stop_chat");
        if (!master_tool) return null;
        if (!is_master) return .{ .done = .{ .output = "Only the master agent has this tool.", .failed = true } };
        const A = struct { chat: u32 = 0, last: usize = 15, text: []const u8 = "", model: []const u8 = "", workspace: u32 = 0, state: []const u8 = "", offset: usize = 0, limit: usize = 50 };
        const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        if (eql(u8, name, "list_agents")) {
            return .{ .done = .{ .output = master.listAgentsFiltered(gpa, &w.st, .{ .workspace = a.workspace, .state = a.state, .offset = a.offset, .limit = a.limit }) catch "failed" } };
        }
        if (eql(u8, name, "read_chat")) {
            const text = master.readChat(gpa, &w.st, a.chat, a.last) catch return .{ .done = .{ .output = ru.fmt("There is no chat {d}.", .{a.chat}), .failed = true } };
            return .{ .done = .{ .output = text } };
        }
        const target = w.st.chat(a.chat) orelse return .{ .done = .{ .output = ru.fmt("There is no chat {d}.", .{a.chat}), .failed = true } };
        const req = w.next_req;
        w.next_req += 1;
        if (eql(u8, name, "send_prompt")) {
            if (a.text.len == 0) return .{ .done = .{ .output = "no text", .failed = true } };
            const model = if (a.model.len > 0)
                types.modelIndex(a.model) orelse return .{ .done = .{ .output = ru.fmt("There is no model named '{s}'.", .{a.model}), .failed = true } }
            else if (target.last_turn) |t| t.model else ru.model;
            w.send(.{ .command = .{ .req = req, .cmd = .{ .prompt = .{ .chat = a.chat, .text = a.text, .model = model, .thinking = ru.thinking } } } });
            return .{ .remote = .{ .req = req, .what = "The prompt was sent: that chat's agent runs it (read_chat to follow it)." } };
        }
        w.send(.{ .command = .{ .req = req, .cmd = .{ .stop = .{ .chat = a.chat } } } });
        return .{ .remote = .{ .req = req, .what = "Stopped." } };
    }

    /// propose_task (a dream's; the user allowed it): the hub starts a new
    /// chat on it.
    fn proposeTask(w: *Worker, ru: *Run, args: []const u8) Job {
        const A = struct { title: []const u8 = "", why: []const u8 = "", prompt: []const u8 = "", worktree: bool = true };
        const a = std.json.parseFromSliceLeaky(A, ru.mem(), args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        if (ru.chat.parent != 0 or w.dreamOf(ru.chat) != .propose) return .{ .done = .{ .output = "Only a memory dream that proposes has this tool.", .failed = true } };
        const prompt = std.mem.trim(u8, a.prompt, " \t\r\n");
        if (prompt.len == 0 or std.mem.trim(u8, a.title, " \t\r\n").len == 0) return .{ .done = .{ .output = "a title and a prompt are needed", .failed = true } };
        const req = w.next_req;
        w.next_req += 1;
        w.send(.{ .start_task = .{ .req = req, .from_chat = ru.chat.id, .title = a.title, .text = prompt, .model = ru.model, .worktree = a.worktree } });
        return .{ .xwait = .{ .req = req, .kind = .query } };
    }

    /// Human-friendly card note for Entrance `propose_move` showing the target
    /// workspace's isolation group and any automatic model switch required.
    fn proposeMoveNote(w: *Worker, ru: *Run, args: []const u8) []const u8 {
        const P = struct { workspace: []const u8 = "", new_topic_name: []const u8 = "", group: []const u8 = "" };
        const p = std.json.parseFromSliceLeaky(P, ru.mem(), args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return "Entrance suggests moving this chat to another workspace and continuing there.";
        const topic = std.mem.trim(u8, p.new_topic_name, " \t\r\n");
        const ws_ref = std.mem.trim(u8, p.workspace, " \t\r\n");
        var target_group: []const u8 = if (std.mem.trim(u8, p.group, " \t\r\n").len > 0) std.mem.trim(u8, p.group, " \t\r\n") else "default";
        var target_label: []const u8 = topic;
        if (topic.len == 0 and ws_ref.len > 0) {
            target_label = ws_ref;
            const parsed_id = std.fmt.parseInt(u32, ws_ref, 10) catch 0;
            for (w.st.workspaces.items) |ws| {
                if ((parsed_id != 0 and ws.id == parsed_id) or std.ascii.eqlIgnoreCase(ws.name, ws_ref)) {
                    target_label = ws.name;
                    target_group = ws.group;
                    break;
                }
            }
        }
        const switch_note: []const u8 = if (!w.st.groupAllowsModel(target_group, ru.model))
            " Model will auto-switch to a provider allowed by this group."
        else
            "";
        if (topic.len > 0) {
            return ru.fmt("Entrance suggests creating Managed Topic \"{s}\" [group: {s}] and continuing there.{s}", .{ target_label, target_group, switch_note });
        }
        return ru.fmt("Entrance suggests moving this chat to \"{s}\" [group: {s}] and continuing there.{s}", .{ target_label, target_group, switch_note });
    }

    /// The other workspaces: the hub has them (this worker knows only its own).
    fn workspaceTool(w: *Worker, ru: *Run, name: []const u8, args: []const u8) Job {
        const eql = std.mem.eql;
        const gpa = ru.mem();
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const bad: Job = .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        if (ru.chat.parent != 0 or ru.watch != 0) return .{ .done = .{ .output = "Only a chat of the user's talks to other workspaces.", .failed = true } };
        const req = w.next_req;
        w.next_req += 1;
        const me = ru.chat.id;
        if (eql(u8, name, "workspaces")) {
            w.send(.{ .xquery = .{ .req = req, .from_chat = me, .kind = .workspaces } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "inbox")) {
            const A = struct {
                action: []const u8 = "",
                workspace: std.json.Value = .null,
                subject: []const u8 = "",
                body: []const u8 = "",
                kind: []const u8 = "",
                priority: []const u8 = "",
                worktree: bool = true,
                id: u64 = 0,
                state: []const u8 = "",
                outcome: []const u8 = "",
                scope: []const u8 = "",
            };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const act = std.meta.stringToEnum(@FieldType(@FieldType(wire.FromWorker, "inbox_op"), "action"), std.mem.trim(u8, a.action, " \t\r\n")) orelse
                return .{ .done = .{ .output = "action must be send, list, read, update, or reroute", .failed = true } };
            const where: []const u8 = switch (a.workspace) {
                .string => |s| std.mem.trim(u8, s, " \t\r\n"),
                .integer => |n| ru.fmt("{d}", .{n}),
                else => "",
            };
            const kind = if (a.kind.len > 0) std.meta.stringToEnum(types.InboxKind, a.kind) orelse .note else .note;
            const prio = if (a.priority.len > 0) std.meta.stringToEnum(types.InboxPriority, a.priority) orelse .normal else .normal;
            w.send(.{ .inbox_op = .{
                .req = req,
                .from_chat = me,
                .action = act,
                .id = a.id,
                .target_workspace = where,
                .subject = a.subject,
                .body = a.body,
                .kind = kind,
                .priority = prio,
                .state = a.state,
                .outcome = a.outcome,
                .worktree = a.worktree,
                .scope = a.scope,
            } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "goal")) {
            const A = struct {
                action: []const u8 = "",
                id: u64 = 0,
                task_id: u32 = 0,
                title: []const u8 = "",
                summary: []const u8 = "",
                brief: []const u8 = "",
                detail: []const u8 = "",
                status: []const u8 = "",
                workspace: std.json.Value = .null,
                outcome: []const u8 = "",
                group: []const u8 = "",
                auto_review: ?bool = null,
                dispatch: bool = false,
                start_now: bool = false,
                worktree: bool = true,
            };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const act = std.meta.stringToEnum(@FieldType(@FieldType(wire.FromWorker, "goal_op"), "action"), std.mem.trim(u8, a.action, " \t\r\n")) orelse
                return .{ .done = .{ .output = "action must be list, read, create, update, add_task, update_task, or dispatch_task", .failed = true } };
            const where: []const u8 = switch (a.workspace) {
                .string => |s| std.mem.trim(u8, s, " \t\r\n"),
                .integer => |n| ru.fmt("{d}", .{n}),
                else => "",
            };
            w.send(.{ .goal_op = .{
                .req = req,
                .from_chat = me,
                .action = act,
                .id = a.id,
                .task_id = a.task_id,
                .title = a.title,
                .summary = a.summary,
                .brief = a.brief,
                .detail = a.detail,
                .status = a.status,
                .workspace = where,
                .outcome = a.outcome,
                .auto_review = a.auto_review,
                .dispatch = a.dispatch,
                .start_now = a.start_now,
                .worktree = a.worktree,
                .group = a.group,
            } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "toolbox")) {
            const A = struct {
                action: []const u8 = "",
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
            };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const act = std.meta.stringToEnum(@FieldType(@FieldType(wire.FromWorker, "toolbox_op"), "action"), std.mem.trim(u8, a.action, " \t\r\n")) orelse
                return .{ .done = .{ .output = "action must be list, search, run, register, promote, or export_skill", .failed = true } };
            w.send(.{ .toolbox_op = .{
                .req = req,
                .from_chat = me,
                .action = act,
                .name = a.name,
                .query = a.query,
                .args_json = a.args_json,
                .description = a.description,
                .runtime = a.runtime,
                .entry = a.entry,
                .parameters = a.parameters,
                .risk = a.risk,
                .script_body = a.script_body,
                .source_file = a.source_file,
                .global = a.global,
            } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "teams")) {
            const A = struct {
                action: []const u8 = "",
                kind: []const u8 = "chat",
                target_id: []const u8 = "",
                team_id: []const u8 = "",
                limit: u32 = 20,
            };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const act = std.meta.stringToEnum(@FieldType(@FieldType(wire.FromWorker, "teams_op"), "action"), std.mem.trim(u8, a.action, " \t\r\n")) orelse
                return .{ .done = .{ .output = "action must be list_chats, list_channels, or read_messages", .failed = true } };
            const kind = std.meta.stringToEnum(@FieldType(@FieldType(wire.FromWorker, "teams_op"), "kind"), std.mem.trim(u8, a.kind, " \t\r\n")) orelse .chat;
            w.send(.{ .teams_op = .{
                .req = req,
                .from_chat = me,
                .action = act,
                .kind = kind,
                .target_id = a.target_id,
                .team_id = a.team_id,
                .limit = @min(@max(a.limit, 1), 50),
            } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "m365")) {
            const A = struct {
                action: []const u8 = "",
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
            };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const act = std.meta.stringToEnum(@FieldType(@FieldType(wire.FromWorker, "m365_op"), "action"), std.mem.trim(u8, a.action, " \t\r\n")) orelse
                return .{ .done = .{ .output = "action must be calendar_today, calendar_range, mail_list, mail_read, mail_draft, transcripts_list, or transcript_read", .failed = true } };
            w.send(.{ .m365_op = .{
                .req = req,
                .from_chat = me,
                .action = act,
                .start_iso = a.start_iso,
                .end_iso = a.end_iso,
                .query = a.query,
                .message_id = a.message_id,
                .meeting_id = a.meeting_id,
                .transcript_id = a.transcript_id,
                .to = a.to,
                .subject = a.subject,
                .body = a.body,
                .limit = @min(@max(a.limit, 1), 30),
            } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "reminder")) {
            const A = struct {
                action: []const u8 = "",
                kind: []const u8 = "reminder",
                title: []const u8 = "",
                person: []const u8 = "",
                detail: []const u8 = "",
                due_in_minutes: u32 = 0,
                due_at: i64 = 0,
                snooze_minutes: u32 = 60,
                id: u64 = 0,
                group: []const u8 = "",
                goal_id: u64 = 0,
            };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const act = std.meta.stringToEnum(@FieldType(@FieldType(wire.FromWorker, "followup_op"), "action"), std.mem.trim(u8, a.action, " \t\r\n")) orelse
                return .{ .done = .{ .output = "action must be list, add, done, snooze, or cancel", .failed = true } };
            const kind = std.meta.stringToEnum(types.FollowUpKind, std.mem.trim(u8, a.kind, " \t\r\n")) orelse .reminder;
            w.send(.{ .followup_op = .{
                .req = req,
                .from_chat = me,
                .action = act,
                .id = a.id,
                .kind = kind,
                .title = a.title,
                .detail = a.detail,
                .person = a.person,
                .due_at = a.due_at,
                .due_in_minutes = a.due_in_minutes,
                .snooze_minutes = if (a.snooze_minutes > 0) a.snooze_minutes else 60,
                .group = a.group,
                .goal_id = a.goal_id,
            } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "chat_status")) {
            const A = struct { chat: std.json.Value = .null, last: u32 = 10 };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const ref = chatRefArg(a.chat);
            if (ref.id == 0 and ref.name.len == 0) return .{ .done = .{ .output = "no chat", .failed = true } };
            w.send(.{ .xquery = .{ .req = req, .from_chat = me, .kind = .chat_status, .chat = ref.id, .chat_name = ref.name, .last = @min(@max(a.last, 1), 50) } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, name, "message_chat")) {
            const A = struct { chat: std.json.Value = .null, text: []const u8 = "" };
            const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
            const text = std.mem.trim(u8, a.text, " \t\r\n");
            const ref = chatRefArg(a.chat);
            if ((ref.id == 0 and ref.name.len == 0) or text.len == 0) return .{ .done = .{ .output = "a chat and a text are needed", .failed = true } };
            if (ref.id == me or (ref.name.len > 0 and std.mem.eql(u8, ref.name, ru.chat.name))) return .{ .done = .{ .output = "That is this chat.", .failed = true } };
            w.send(.{ .xmessage = .{ .req = req, .from_chat = me, .chat = ref.id, .chat_name = ref.name, .text = text } });
            return .{ .xwait = .{ .req = req, .kind = .message } };
        }
        // ask_workspace (the workspace: its name, or its id as a number)
        const A = struct { workspace: std.json.Value = .null, request: []const u8 = "", wait: bool = true, model: []const u8 = "", max_cost: f64 = 0, chat: std.json.Value = .null };
        const a = std.json.parseFromSliceLeaky(A, gpa, args, opts) catch return bad;
        const where: []const u8 = switch (a.workspace) {
            .string => |s| std.mem.trim(u8, s, " \t\r\n"),
            .integer => |n| ru.fmt("{d}", .{n}),
            else => "",
        };
        const request = std.mem.trim(u8, a.request, " \t\r\n");
        if (where.len == 0 or request.len == 0) return .{ .done = .{ .output = "a workspace and a request are needed", .failed = true } };
        const model = if (a.model.len > 0)
            types.modelIndex(a.model) orelse return .{ .done = .{ .output = ru.fmt("There is no model named '{s}'.", .{a.model}), .failed = true } }
        else
            ru.model;
        w.send(.{ .xrequest = .{ .req = req, .from_chat = me, .workspace = where, .text = request, .model = model, .thinking = ru.thinking, .max_cost = @max(a.max_cost, 0), .wait = a.wait, .chat = chatRefArg(a.chat).id, .chat_name = chatRefArg(a.chat).name } });
        return .{ .xwait = .{ .req = req, .kind = .request, .background = !a.wait } };
    }

    /// A tool's "chat": its id (a number, or digits), else its name.
    fn chatRefArg(v: std.json.Value) struct { id: u32 = 0, name: []const u8 = "" } {
        switch (v) {
            .integer => |n| return .{ .id = std.math.cast(u32, n) orelse 0 },
            .string => |s0| {
                var s = std.mem.trim(u8, s0, " \t\r\n");
                if (std.fmt.parseInt(u32, s, 10)) |id| return .{ .id = id } else |_| {}
                if (std.mem.startsWith(u8, s, "@")) s = s[1..];
                return .{ .name = s };
            },
            else => return .{},
        }
    }

    /// The hub answered a workspace tool's call.
    fn onXAnswer(w: *Worker, req: u32, ok: bool, output: []const u8, chat: u32) void {
        for (w.runs.items) |ru| {
            var i: usize = 0;
            const job = while (jobSlot(ru, i)) |slot| : (i += 1) {
                if (slot.*) |*j| if (j.* == .xwait and j.xwait.req == req) break j;
            } else continue;
            const x = &job.xwait;
            const text = ru.mem().dupe(u8, output) catch "";
            if (!ok) {
                x.done = true;
                x.result = .{ .output = ru.fmt("Refused: {s}", .{text}), .failed = true };
            } else if (x.kind != .request or x.background) {
                x.chat = chat;
                x.done = true;
                x.result = .{ .output = text };
            } else x.chat = chat; // (its end answers the call)
            return;
        }
    }

    /// A chat of another workspace that worked for `chat_id` ended: the
    /// call that waits for it gets its answer; else an automatic message.
    fn onXEnded(w: *Worker, chat_id: u32, from: u32, text: []const u8) void {
        for (w.runs.items) |ru| {
            var i: usize = 0;
            while (jobSlot(ru, i)) |slot| : (i += 1) {
                if (slot.*) |*j| if (j.* == .xwait and j.xwait.kind == .request and j.xwait.chat == from and !j.xwait.done) {
                    j.xwait.done = true;
                    j.xwait.result = .{ .output = ru.mem().dupe(u8, text) catch "" };
                    return;
                };
            }
        }
        const c = w.st.chat(chat_id) orelse return;
        const line = std.fmt.allocPrint(w.gpa, "(automatic) {s}", .{text}) catch return;
        if (w.runOf(c)) |ru| {
            // read at its next step
            ru.inbox.append(ru.mem(), ru.mem().dupe(u8, line) catch line) catch {};
            return;
        }
        const model: u8 = if (c.last_turn) |t| t.model else 0;
        _ = w.startRunImages(c, line, model, .medium, &.{}, true);
    }

    /// Why a subagent may not run on its own from here (null: it may).
    fn backgroundRefused(w: *Worker, ru: *Run, on_its_own: bool) ?[]const u8 {
        if (!on_its_own) return null;
        if (ru.chat.parent != 0) return "A subagent cannot start others that run on their own: wait for them, or leave it to the chat that started you.";
        if (ru.watch != 0) return "A check cannot start subagents.";
        const ws = w.st.workspace(w.workspace) orelse return null;
        var running: usize = 0;
        for (ws.chats.items) |c| {
            if (c.parent == ru.chat.id and c.report_parent) running += 1;
        }
        if (running >= max_background_subagents) return ru.fmt("{d} subagents of this chat run on their own, the most it may: wait for one, or stop one with stop_agent.", .{running});
        return null;
    }

    /// `c` was started by `me`, or by one it started.
    fn startedBy(w: *Worker, c0: *const Chat, me: u32) bool {
        var c = c0;
        for (0..16) |_| {
            if (c.parent == 0) return false;
            if (c.parent == me) return true;
            c = w.st.chat(c.parent) orelse return false;
        }
        return false;
    }

    /// list_subagents, message_agent, stop_agent.
    fn subagentTool(w: *Worker, ru: *Run, name: []const u8, args: []const u8) Job {
        const eql = std.mem.eql;
        const a = ru.mem();
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const bad: Job = .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        if (eql(u8, name, "list_subagents")) {
            var out: std.ArrayList(u8) = .empty;
            const ws = w.st.workspace(w.workspace) orelse return .{ .done = .{ .output = "You started no subagents." } };
            for (ws.chats.items) |c| {
                if (c.parent != ru.chat.id or c.kind == .watch) continue;
                var last: []const u8 = "";
                for (c.messages.items) |m| {
                    if (m == .agent and m.agent.len > 0) last = m.agent;
                }
                const state: []const u8 = if (w.runOf(c) != null or c.run.phase.busy()) "running" else "finished";
                out.print(a, "- {d}: {s} ({s}){s}{s}\n", .{ c.id, c.title, state, if (last.len > 0) ": " else "", firstLine(last, 120) }) catch {};
            }
            return .{ .done = .{ .output = if (out.items.len > 0) out.items else "You started no subagents." } };
        }
        const A = struct { agent: u32 = 0, message: []const u8 = "", background: bool = false, max_cost: f64 = default_budget, max_calls: u32 = 0 };
        const x = std.json.parseFromSliceLeaky(A, a, args, opts) catch return bad;
        const target = w.st.chat(x.agent) orelse return .{ .done = .{ .output = ru.fmt("There is no subagent {d}: list_subagents lists yours.", .{x.agent}), .failed = true } };
        if (!w.startedBy(target, ru.chat.id) or target.kind == .watch) return .{ .done = .{ .output = ru.fmt("Chat {d} is not a subagent you started: list_subagents lists yours.", .{x.agent}), .failed = true } };
        const running = w.runOf(target);
        if (eql(u8, name, "stop_agent")) {
            if (target.report_parent) w.emit(.{ .chat_report_parent = .{ .chat = target.id, .on = false } });
            const r2 = running orelse return .{ .done = .{ .output = ru.fmt("Subagent {d} is not running.", .{x.agent}) } };
            r2.stop_requested = true;
            return .{ .done = .{ .output = ru.fmt("Stopping subagent {d}.", .{x.agent}) } };
        }
        if (std.mem.trim(u8, x.message, " \t\r\n").len == 0) return .{ .done = .{ .output = "no message", .failed = true } };
        // (the call's card goes to its chat)
        if (ru.msg < ru.chat.messages.items.len and ru.chat.messages.items[ru.msg] == .tool) {
            var t = ru.chat.messages.items[ru.msg].tool;
            t.link = target.id;
            w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = ru.msg, .tool = t } });
        }
        const text = ru.fmt("(From the agent that started you)\n\n{s}", .{x.message});
        if (running) |r2| {
            // read at its next step (its memory: this run may end first)
            r2.inbox.append(r2.mem(), r2.mem().dupe(u8, text) catch text) catch {};
            return .{ .done = .{ .output = ru.fmt("Subagent {d} is running: it reads this at its next step.", .{x.agent}) } };
        }
        if (target.run.phase.busy()) return .{ .done = .{ .output = ru.fmt("Subagent {d} is coming back after a restart: try again in a moment.", .{x.agent}), .failed = true } };
        if (w.backgroundRefused(ru, x.background)) |why| return .{ .done = .{ .output = why, .failed = true } };
        const model = if (target.last_turn) |t| t.model else ru.model;
        if (x.background) w.emit(.{ .chat_report_parent = .{ .chat = target.id, .on = true } });
        const child = w.startRun(target, text, model, ru.thinking) orelse
            return .{ .done = .{ .output = "the subagent did not start", .failed = true } };
        child.depth = ru.depth + 1;
        child.budget = if (x.max_cost > 0) x.max_cost else default_budget;
        child.max_calls = x.max_calls;
        if (x.background) return .{ .done = .{ .output = ru.fmt("Subagent {d} goes on, on its own. You will get an automatic message with its answer when it ends.", .{target.id}) } };
        child.parent = ru;
        return .{ .child = .{ .req = 0, .chat = target.id, .task = x.message, .model = model, .kind = target.kind } };
    }

    /// Those subagents that ran on their own and ended: their parent is told,
    /// once it is idle. (From the state, so a restart loses none.)
    fn tellParents(w: *Worker, ws: anytype) void {
        for (ws.chats.items) |p| {
            if (w.runOf(p) != null or p.run.phase.busy()) continue;
            var arena: std.heap.ArenaAllocator = .init(w.job_gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var text: std.ArrayList(u8) = .empty;
            var count: usize = 0;
            for (ws.chats.items) |c| {
                if (c.parent != p.id or !c.report_parent) continue;
                if (w.runOf(c) != null or c.run.phase.busy()) continue;
                var answer: []const u8 = "";
                var i = c.messages.items.len;
                while (i > 0) {
                    i -= 1;
                    const m = c.messages.items[i];
                    if (m == .user) break;
                    if (m == .agent and m.agent.len > 0) {
                        answer = m.agent;
                        break;
                    }
                }
                text.print(a, "\n\nSubagent {d} ({s}) ended{s}\n{s}", .{ c.id, c.title, if (answer.len > 0) ":" else ", without an answer.", answer }) catch return;
                count += 1;
                w.emit(.{ .chat_report_parent = .{ .chat = c.id, .on = false } });
            }
            if (count == 0) continue;
            const over_limit = autoStreak(p) >= max_auto_prompts;
            const line = std.fmt.allocPrint(a, "(automatic){s}\n\nmessage_agent can ask more of it.{s}", .{ text.items, if (over_limit) ru_limit_note else "" }) catch return;
            const model = if (p.last_turn) |t| t.model else 0;
            if (over_limit) {
                w.pushUserMsg(p, line, &.{}, true);
            } else {
                _ = w.startRunImages(p, line, model, .medium, &.{}, true);
            }
        }
    }

    /// The hub made a subagent's chat: its run starts.
    fn onChatCreated(w: *Worker, req: u32, chat_id: u32) void {
        // the chat of a watch's checks
        for (w.watch_reqs.items, 0..) |x, k| {
            if (x.req != req) continue;
            _ = w.watch_reqs.swapRemove(k);
            const c = w.st.chat(x.chat) orelse return;
            var y = c.watch(x.watch) orelse return;
            y.check_chat = chat_id;
            w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = y } });
            return;
        }
        for (w.runs.items) |ru| {
            var i: usize = 0;
            const job = while (jobSlot(ru, i)) |slot| : (i += 1) {
                if (slot.*) |*j| if (j.* == .child and j.child.req == req) break j;
            } else continue;
            const x = &job.child;
            x.chat = chat_id;
            // the call's card links to the subagent's chat
            const msg_index: u32 = if (i == 0) ru.msg else ru.execs.items[i - 1].msg;
            if (msg_index < ru.chat.messages.items.len and ru.chat.messages.items[msg_index] == .tool) {
                var t = ru.chat.messages.items[msg_index].tool;
                t.link = chat_id;
                w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = msg_index, .tool = t } });
            }
            const c = w.st.chat(chat_id) orelse {
                x.done = true;
                x.result = .{ .output = "the subagent's chat could not be made", .failed = true };
                return;
            };
            const prompt = if (x.kind == .fork)
                ru.fmt("You are a fork of the agent above: you have its history up to here, and a task of your own, given by it:\n\n{s}\n\nDo only this task, with your tools. Your last message is all the agent will see: end with a clear and complete answer.", .{x.task})
            else
                ru.fmt("You are a subagent: another agent gave you this task.\n\n{s}\n\nDo it with your tools. Your last message is all that agent will see: end with a clear and complete answer.", .{x.task});
            const child = w.startRun(c, prompt, x.model, ru.thinking) orelse {
                x.done = true;
                x.result = .{ .output = "the subagent did not start", .failed = true };
                return;
            };
            child.depth = ru.depth + 1;
            child.budget = x.budget;
            child.max_calls = x.max_calls;
            if (x.background) {
                w.emit(.{ .chat_report_parent = .{ .chat = c.id, .on = true } });
                x.done = true;
                x.result = .{ .output = ru.fmt("Subagent {d} started: it runs on its own. You will get an automatic message with its answer when it ends; message_agent can tell it more meanwhile, stop_agent stops it. Now go on with other work, or end your turn: do not wait for it or keep checking it.", .{c.id}) };
            } else {
                child.parent = ru;
            }
            return;
        }
    }

    /// The hub ran a master agent's command.
    fn onCommandDone(w: *Worker, req: u32, ok: bool, err: []const u8) void {
        for (w.runs.items) |ru| {
            var i: usize = 0;
            const job = while (jobSlot(ru, i)) |slot| : (i += 1) {
                if (slot.*) |*j| if (j.* == .remote and j.remote.req == req) break j;
            } else continue;
            const x = &job.remote;
            x.done = true;
            x.result = if (ok) .{ .output = x.what } else .{ .output = ru.fmt("Refused: {s}", .{err}), .failed = true };
            return;
        }
    }

    /// A subagent is over: its last answer is its parent's tool result.
    fn childEnded(w: *Worker, ru: *Run, stopped: bool) void {
        _ = w;
        const p = ru.parent orelse return;
        var i: usize = 0;
        const job = while (jobSlot(p, i)) |slot| : (i += 1) {
            if (slot.*) |*j| if (j.* == .child and j.child.chat == ru.chat.id) break j;
        } else return;
        // of this run: a chat that goes on has older answers
        var answer: []const u8 = "";
        for (ru.chat.messages.items[@min(ru.first_msg, ru.chat.messages.items.len)..]) |m| {
            if (m == .agent and m.agent.len > 0) answer = m.agent;
        }
        const x = &job.child;
        x.done = true;
        // (in the parent's memory: this run's goes, its chat may go)
        x.result = if (!stopped and answer.len > 0)
            .{ .output = p.fmt("{s}\n\n[Subagent {d}: message_agent can ask it more, and it remembers this work.]", .{ answer, ru.chat.id }) }
        else if (stopped)
            .{ .output = if (answer.len > 0) p.fmt("The subagent was stopped. Its last message:\n\n{s}", .{answer}) else "The subagent was stopped before it answered.", .failed = true }
        else
            .{ .output = if (answer.len > 0) p.mem().dupe(u8, answer) catch "" else "(the subagent ended without an answer)" };
    }

    /// Whether every job and MCP server has ended (the worker can exit).
    pub fn idle(w: *Worker) bool {
        for (w.runs.items) |ru| if (ru.job != null or ru.execs.items.len > 0 or ru.call != null) return false;
        return w.orphans.items.len == 0 and w.mcp_clients.items.len == 0 and w.mcp_wt.items.len == 0 and w.mcp_dead.items.len == 0;
    }

    // -----------------------------------------------------------------------
    //  MCP servers
    // -----------------------------------------------------------------------

    /// A server's form, as a question card in the chat whose call of that
    /// server runs (none: declined at once).
    fn showForm(w: *Worker, c: *mcp.Client, f: mcp.Form) void {
        const gpa = w.gpa;
        const ru: *Run = for (w.runs.items) |r2| {
            var i: usize = 0;
            const uses = while (jobSlot(r2, i)) |slot| : (i += 1) {
                const j = slot.* orelse continue;
                switch (j) {
                    .mcp => |call| if (call.client == c) break true,
                    .mcp_start => |x| if (x.client == c) break true,
                    else => {},
                }
            } else false;
            if (uses) break r2;
        } else {
            c.answerForm(f.id_json, "decline", "");
            return;
        };
        // the questions, from the schema's properties (a flat object:
        // string (formats), number / integer (ranges), boolean, a single
        // choice: enum (+ enumNames) or oneOf {const, title}, several:
        // array of items.enum or items.anyOf); defaults are the draft
        var fields: std.ArrayList(OpenForm.Field) = .empty;
        var questions: std.ArrayList(types.Question) = .empty;
        var drafts: std.ArrayList(types.Answer) = .empty;
        const schema = std.json.parseFromSliceLeaky(std.json.Value, gpa, f.schema, .{}) catch std.json.Value{ .null = {} };
        const props = if (schema == .object) schema.object.get("properties") orelse .null else .null;
        var required: []const std.json.Value = &.{};
        if (schema == .object) if (schema.object.get("required")) |r| if (r == .array) {
            required = r.array.items;
        };
        if (props == .object) {
            var it = props.object.iterator();
            while (it.next()) |e| {
                const key = e.key_ptr.*;
                const p = e.value_ptr.*;
                if (p != .object) continue;
                const ty = jstr(p, "type");
                const title = if (jstr(p, "title").len > 0) jstr(p, "title") else key;
                const desc = jstr(p, "description");
                var field: OpenForm.Field = .{ .key = key, .kind = .text, .min = jnum(p, "minimum"), .max = jnum(p, "maximum") };
                for (required) |rq| {
                    if (rq == .string and std.mem.eql(u8, rq.string, key)) field.required = true;
                }
                var q: types.Question = .{ .header = title[0..@min(title.len, 14)], .text = "", .kind = .text, .allow_other = false };
                var draft: types.Answer = .{};
                const default = p.object.get("default");
                // the choices, from wherever the schema puts them
                const items = p.object.get("items") orelse .null;
                const source = if (std.mem.eql(u8, ty, "array")) items else p;
                var values: std.ArrayList([]const u8) = .empty;
                var options: std.ArrayList(types.QuestionOption) = .empty;
                if (source == .object) {
                    if (source.object.get("enum")) |en| if (en == .array) {
                        const names = if (source.object.get("enumNames")) |n| (if (n == .array) n.array.items else &.{}) else &.{};
                        for (en.array.items, 0..) |v, k| {
                            const value = if (v == .string) v.string else std.json.Stringify.valueAlloc(gpa, v, .{}) catch "";
                            values.append(gpa, value) catch {};
                            options.append(gpa, .{ .label = if (k < names.len and names[k] == .string) names[k].string else value }) catch {};
                        }
                    };
                    for ([_][]const u8{ "oneOf", "anyOf" }) |name| {
                        if (source.object.get(name)) |alts| if (alts == .array) for (alts.array.items) |alt| {
                            if (alt != .object) continue;
                            const value = jstr(alt, "const");
                            values.append(gpa, value) catch {};
                            options.append(gpa, .{ .label = if (jstr(alt, "title").len > 0) jstr(alt, "title") else value }) catch {};
                        };
                    }
                }
                if (values.items.len > 0) {
                    field.values = values.items;
                    q.options = options.items;
                    if (std.mem.eql(u8, ty, "array")) {
                        field.kind = .choices;
                        q.kind = .multi;
                        field.min = jnum(p, "minItems");
                        field.max = jnum(p, "maxItems");
                    } else {
                        field.kind = .choice;
                        q.kind = .single;
                    }
                    // the default(s) selected
                    if (default) |d| for (values.items, 0..) |v, k| {
                        const hit = switch (d) {
                            .string => |x| std.mem.eql(u8, x, v),
                            .array => |arr| for (arr.items) |x| {
                                if (x == .string and std.mem.eql(u8, x.string, v)) break true;
                            } else false,
                            else => false,
                        };
                        if (hit and k < 32) draft.selected |= @as(u32, 1) << @intCast(k);
                    };
                } else if (std.mem.eql(u8, ty, "boolean")) {
                    field.kind = .boolean;
                    q.kind = .single;
                    q.options = &.{ .{ .label = "Yes" }, .{ .label = "No" } };
                    if (default) |d| if (d == .bool) {
                        draft.selected = if (d.bool) 1 else 2;
                    };
                } else {
                    field.kind = if (std.mem.eql(u8, ty, "number")) .number else if (std.mem.eql(u8, ty, "integer")) .integer else .text;
                    const fmt_name = jstr(p, "format");
                    q.placeholder = switch (field.kind) {
                        .number, .integer => if (field.min != null and field.max != null)
                            w.fmt("{s} from {d} to {d}", .{ if (field.kind == .integer) "a whole number" else "a number", field.min.?, field.max.? })
                        else if (field.kind == .integer) "a whole number" else "a number",
                        else => if (std.mem.eql(u8, fmt_name, "email")) "an email address" else if (std.mem.eql(u8, fmt_name, "uri")) "a URL" else if (std.mem.eql(u8, fmt_name, "date")) "a date: YYYY-MM-DD" else if (std.mem.eql(u8, fmt_name, "date-time")) "a date and time: YYYY-MM-DDTHH:MM:SSZ" else "",
                    };
                    if (default) |d| draft.text = switch (d) {
                        .string => |x| x,
                        .integer, .float, .number_string => std.json.Stringify.valueAlloc(gpa, d, .{}) catch "",
                        else => "",
                    };
                }
                q.text = w.fmt("{s}{s}{s}{s}", .{ title, if (desc.len > 0) ": " else "", desc, if (field.required) "" else " (optional)" });
                fields.append(gpa, field) catch {};
                questions.append(gpa, q) catch {};
                drafts.append(gpa, draft) catch {};
            }
        }
        if (questions.items.len == 0) {
            // nothing to fill: a confirmation
            questions.append(gpa, .{ .header = "Confirm", .text = "Accept?", .kind = .single, .options = &.{ .{ .label = "Yes" }, .{ .label = "No" } }, .allow_other = false }) catch return;
            drafts.append(gpa, .{}) catch return;
        }
        // the server's message goes first
        var first = questions.items[0];
        first.text = w.fmt("{s} asks: {s}\n\n{s}", .{ c.name, f.message, first.text });
        questions.items[0] = first;
        const answers = gpa.dupe(types.Answer, drafts.items) catch return;
        const a = gpa.create(types.Ask) catch return;
        a.* = .{ .id = w.next_ask_id, .questions = questions.items, .answers = answers, .form = c.name };
        w.next_ask_id += 1;
        const index: u32 = @intCast(ru.chat.messages.items.len);
        w.push(ru.chat, .{ .ask = a });
        w.forms.append(gpa, .{ .chat = ru.chat.id, .msg = index, .client = c, .id_json = f.id_json, .fields = fields.items }) catch return;
        ru.wait_t0 = w.now();
        w.setStatus(ru, .waiting_answer, w.fmt("Waiting for you: a form of {s}", .{c.name}));
    }

    /// The user answered (or skipped: declined) a form.
    fn answerForm(w: *Worker, k: usize, state: types.AskState, answers: []const types.Answer) CommandError!void {
        const f = w.forms.items[k];
        const c = w.st.chat(f.chat) orelse return error.UnknownChat;
        const a = c.messages.items[f.msg].ask;
        var content: std.ArrayList(u8) = .empty;
        if (state == .answered) {
            if (answers.len != a.questions.len) return error.Incomplete;
            try content.append(w.gpa, '{');
            var n: usize = 0;
            for (f.fields, 0..) |field, i| {
                if (i >= answers.len) break;
                const ans = answers[i];
                if (!types.answerComplete(a.questions[i], ans)) {
                    if (field.required) return error.Incomplete;
                    continue;
                }
                if (n > 0) try content.append(w.gpa, ',');
                n += 1;
                try content.print(w.gpa, "{f}:", .{std.json.fmt(field.key, .{})});
                const text = std.mem.trim(u8, ans.text, " \t\r\n");
                switch (field.kind) {
                    .text => try content.print(w.gpa, "{f}", .{std.json.fmt(text, .{})}),
                    .number, .integer => {
                        const v: f64 = if (field.kind == .integer)
                            @floatFromInt(std.fmt.parseInt(i64, text, 10) catch return error.Incomplete)
                        else
                            std.fmt.parseFloat(f64, text) catch return error.Incomplete;
                        if (field.min) |lo| if (v < lo) return error.Incomplete;
                        if (field.max) |hi| if (v > hi) return error.Incomplete;
                        if (field.kind == .integer) try content.print(w.gpa, "{d}", .{@as(i64, @intFromFloat(v))}) else try content.print(w.gpa, "{d}", .{v});
                    },
                    .boolean => try content.appendSlice(w.gpa, if (ans.isSelected(0)) "true" else "false"),
                    .choice => {
                        // one of its options (a form's choice has no "Other")
                        const pick = for (field.values, 0..) |v, j| {
                            if (ans.isSelected(j)) break v;
                        } else return error.Incomplete;
                        try content.print(w.gpa, "{f}", .{std.json.fmt(pick, .{})});
                    },
                    .choices => {
                        var picked: usize = 0;
                        try content.append(w.gpa, '[');
                        for (field.values, 0..) |v, j| {
                            if (!ans.isSelected(j)) continue;
                            if (picked > 0) try content.append(w.gpa, ',');
                            picked += 1;
                            try content.print(w.gpa, "{f}", .{std.json.fmt(v, .{})});
                        }
                        try content.append(w.gpa, ']');
                        if (field.min) |lo| if (@as(f64, @floatFromInt(picked)) < lo) return error.Incomplete;
                        if (field.max) |hi| if (@as(f64, @floatFromInt(picked)) > hi) return error.Incomplete;
                    },
                }
            }
            try content.append(w.gpa, '}');
        } else if (state != .skipped) return error.BadIndex;
        const ru = w.runOf(c);
        const wait = if (ru) |r2| w.now() - r2.wait_t0 else 0;
        w.emit(.{ .ask_updated = .{ .chat = f.chat, .index = f.msg, .state = state, .answers = if (state == .answered) answers else a.answers, .wait_seconds = wait } });
        f.client.answerForm(f.id_json, if (state == .answered) "accept" else "decline", content.items);
        _ = w.forms.orderedRemove(k);
        if (ru) |r2| {
            r2.prompt.wait_seconds += wait;
            if (r2.llm_mode) {
                w.setStatus(r2, .tool, "Running");
                w.execStatus(r2);
            } else w.setStatus(r2, .tool, "Running");
        }
    }

    /// The forms of a chat whose run ends: cancelled (the server is told).
    fn cancelForms(w: *Worker, chat_id: u32) void {
        var k: usize = 0;
        while (k < w.forms.items.len) {
            const f = w.forms.items[k];
            if (f.chat != chat_id) {
                k += 1;
                continue;
            }
            f.client.answerForm(f.id_json, "cancel", "");
            if (w.st.chat(f.chat)) |c| {
                const a = c.messages.items[f.msg].ask;
                w.emit(.{ .ask_updated = .{ .chat = f.chat, .index = f.msg, .state = .cancelled, .answers = a.answers } });
            }
            _ = w.forms.orderedRemove(k);
        }
    }

    const Target = struct { client: *mcp.Client, tool: []const u8 };

    /// "<server>__<tool>", for a server this worker runs: the server's own
    /// name of the tool (ours may be cleaned up, see mcp.apiName).
    fn mcpTarget(w: *Worker, name: []const u8) ?Target {
        const sep = std.mem.indexOf(u8, name, "__") orelse return null;
        const c = w.mcpClient(name[0..sep]) orelse return null;
        for (c.getDefs()) |d| if (std.mem.eql(u8, d.name, name)) return .{ .client = c, .tool = d.tool };
        return .{ .client = c, .tool = name[sep + 2 ..] };
    }

    fn mcpClient(w: *Worker, name: []const u8) ?*mcp.Client {
        for (w.mcp_clients.items) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// As mcpTarget, for a chat: in its own worktree, a server that runs as
    /// a program runs there too (started on first use, the workspace's
    /// folder in its arguments made the worktree's); one over HTTP is shared.
    fn mcpTargetFor(w: *Worker, c: *const Chat, name: []const u8) ?Target {
        const main = w.mcpTarget(name) orelse return null;
        const own = w.worktreeChat(c) orelse return main;
        if (main.client.http) return main;
        const client = w.mcpClientFor(own.chat, own.wt, main.client.name) orelse return main;
        return .{ .client = client, .tool = main.tool };
    }

    /// The chat that has the worktree `c` works in (itself, or the chat that
    /// started it), while it is there.
    fn worktreeChat(w: *Worker, c0: *const Chat) ?struct { chat: u32, wt: types.Worktree } {
        var c = c0;
        for (0..16) |_| {
            if (c.worktree) |wt| return if (wt.state == .discarded) null else .{ .chat = c.id, .wt = wt };
            if (c.parent == 0) return null;
            c = w.st.chat(c.parent) orelse return null;
        }
        return null;
    }

    /// The worktree's copy of server `name` (started now if it is not).
    fn mcpClientFor(w: *Worker, chat: u32, wt: types.Worktree, name: []const u8) ?*mcp.Client {
        for (w.mcp_wt.items) |x| if (x.chat == chat and std.mem.eql(u8, x.client.name, name)) return x.client;
        const srv = for (w.st.mcp) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return null;
        if (!srv.isReal() or !srv.enabled or srv.command.len == 0) return null;
        const argv = worktreeArgv(w.gpa, srv.command, w.root(), wt.folder) catch return null;
        const c = mcp.Client.startIn(w.job_gpa, w.io, srv.name, argv, wt.folder, srv.env, w.root(), wt.folder) catch |err| {
            log.warn("chat {d}: the MCP server {s} did not start in its worktree: {t}", .{ chat, name, err });
            return null;
        };
        w.mcp_wt.append(w.gpa, .{ .chat = chat, .client = c }) catch {};
        log.info("chat {d}: the MCP server {s} started in its worktree {s}", .{ chat, name, wt.folder });
        return c;
    }

    /// The worktree's copies of the servers stop, and are waited for (a
    /// process in the folder keeps Windows from removing it).
    fn stopWtMcp(w: *Worker, chat: u32) void {
        var i: usize = 0;
        while (i < w.mcp_wt.items.len) {
            const x = w.mcp_wt.items[i];
            if (x.chat != chat) {
                i += 1;
                continue;
            }
            _ = w.mcp_wt.swapRemove(i);
            x.client.stop();
            x.client.join();
        }
    }

    /// A worktree's copies: forms, the start's time limit; gone when their
    /// worktree is (or their server's command changed: `check_config`).
    fn tickWtMcp(w: *Worker, check_config: bool) void {
        var i: usize = 0;
        while (i < w.mcp_wt.items.len) {
            const x = w.mcp_wt.items[i];
            const c = x.client;
            while (c.takeForm()) |f| w.showForm(c, f);
            if (c.getState() == .starting and c.age() > mcp_start_timeout) {
                c.status = "did not answer within 60 s";
                c.stop();
            }
            const keep = blk: {
                if (w.exiting) break :blk false;
                const ch = w.st.chat(x.chat) orelse break :blk false;
                const wt = ch.worktree orelse break :blk false;
                if (wt.state == .discarded) break :blk false;
                if (!check_config) break :blk true;
                for (w.st.mcp) |srv| {
                    if (!std.mem.eql(u8, srv.name, c.name)) continue;
                    if (!srv.isReal() or !srv.enabled) break :blk false;
                    var arena: std.heap.ArenaAllocator = .init(w.job_gpa);
                    defer arena.deinit();
                    const argv = worktreeArgv(arena.allocator(), srv.command, w.root(), wt.folder) catch break :blk false;
                    break :blk sameArgv(argv, c.argv) and sameArgv(srv.env, c.env) and c.env_sig == tools.envSignature(srv.env);
                }
                break :blk false;
            };
            if (keep) {
                i += 1;
                continue;
            }
            c.stop();
            w.mcp_dead.append(w.gpa, c) catch {};
            _ = w.mcp_wt.swapRemove(i);
        }
    }

    /// Runs the enabled real MCP servers, no other: started, stopped, or
    /// restarted when their command or the folder changed.
    fn syncMcp(w: *Worker) void {
        // what the servers get for themselves is no command's
        tools.setMcpOnly(w.gpa, w.st.mcp);
        if (!w.ready or w.exiting) return;
        const folder = w.root();
        var i: usize = 0;
        while (i < w.mcp_clients.items.len) {
            const c = w.mcp_clients.items[i];
            const keep = for (w.st.mcp) |srv| {
                if (std.mem.eql(u8, srv.name, c.name)) break srv.isReal() and srv.enabled and sameArgv(srv.command, c.argv) and sameArgv(srv.env, c.env) and c.env_sig == tools.envSignature(srv.env) and std.mem.eql(u8, folder, c.cwd);
            } else false;
            if (keep) {
                i += 1;
                continue;
            }
            c.stop();
            w.mcp_dead.append(w.gpa, c) catch {};
            _ = w.mcp_clients.swapRemove(i);
        }
        // the worktrees' copies: as their servers
        w.tickWtMcp(true);
        for (w.st.mcp) |srv| {
            if (!srv.isReal() or !srv.enabled or srv.command.len == 0 or w.mcpClient(srv.name) != null) continue;
            const c = mcp.Client.startWith(w.job_gpa, w.io, srv.name, srv.command, folder, srv.env) catch |err| {
                w.send(.{ .mcp_tools = .{ .server = srv.name, .tools = &.{}, .status = w.fmt("cannot start: {t}", .{err}) } });
                continue;
            };
            w.mcp_clients.append(w.gpa, c) catch {};
        }
    }

    /// Tells the hub what the servers that just started (or failed) have;
    /// gives up on servers that do not answer.
    fn tickMcp(w: *Worker) void {
        w.tickWtMcp(false);
        for (w.mcp_clients.items) |c| {
            while (c.takeForm()) |f| w.showForm(c, f);
            const state = c.getState();
            if (state == .starting and c.age() > mcp_start_timeout) {
                c.status = "did not answer within 60 s";
                c.stop();
            }
            // its tools changed while it runs (tools/list_changed): again
            if (state == .ready and c.changed.swap(false, .acq_rel)) c.reported = false;
            if (state == .starting or c.reported) continue;
            c.reported = true;
            w.send(.{ .mcp_tools = .{ .server = c.name, .tools = if (state == .ready) c.getDefs() else &.{}, .status = c.status } });
        }
        var i: usize = 0;
        while (i < w.mcp_dead.items.len) {
            const c = w.mcp_dead.items[i];
            // a stdio client ends when its process does; an HTTP one is
            // cancelled (it may wait on the network)
            if (c.getState() == .starting and !c.http) {
                i += 1;
                continue;
            }
            c.join();
            _ = w.mcp_dead.swapRemove(i);
        }
    }

    // -----------------------------------------------------------------------
    //  Scripts' MCP calls (script_bridge.zig)
    // -----------------------------------------------------------------------

    /// Answers the requests of scripts, runs their calls.
    fn tickBridge(w: *Worker) void {
        const b = script_bridge.active orelse return;
        const t = w.now();
        const new = b.take(w.gpa);
        defer if (new.len > 0) w.gpa.free(new);
        for (new) |r| {
            r.t0 = t;
            if (w.exiting) {
                r.fail(503, "the agent server is stopping");
                continue;
            }
            w.bridgeStart(r);
        }
        // a card left unanswered past the calls' time limit, or whose chat went
        var q: usize = 0;
        while (q < w.bridge_asks.items.len) {
            const ba = w.bridge_asks.items[q];
            if (t - ba.req.t0 > tool_timeout or w.st.chat(ba.chat) == null or w.exiting) {
                w.closeBridgeAsk(q, "no answer in time");
            } else q += 1;
        }
        var i: usize = 0;
        while (i < w.bridge_calls.items.len) {
            if (w.bridgeStep(&w.bridge_calls.items[i], t)) {
                i += 1;
            } else {
                _ = w.bridge_calls.orderedRemove(i);
            }
        }
        // (kept an hour: a command's footer looks back to its start)
        while (w.bridge_log.items.len > 0 and (t - w.bridge_log.items[0].t > 3600 or w.bridge_log.items.len > 2000)) {
            w.gpa.free(w.bridge_log.items[0].name);
            _ = w.bridge_log.orderedRemove(0);
        }
    }

    /// A request taken: answered at once, or its call starts.
    fn bridgeStart(w: *Worker, r: *script_bridge.Req) void {
        const a = r.arena.allocator();
        const c = w.st.chat(r.chat) orelse return r.fail(403, "this chat is gone");
        if (c.workspace != w.workspace) return r.fail(403, "not a chat of this workspace");
        switch (r.kind) {
            .tools => w.bridgeTools(r),
            .call => {
                const target = w.mcpTargetFor(c, r.tool) orelse return r.fail(404, std.fmt.allocPrint(a, "no MCP tool named '{s}' runs here: the names are \"<server>__<tool>\" (agentctl mcp-tools lists them)", .{r.tool}) catch "no such tool");
                // a tool the server has (not just a name with "__")
                const known = for (target.client.getDefs()) |d| {
                    if (std.mem.eql(u8, d.name, r.tool)) break true;
                } else false;
                if (!known and target.client.getState() == .ready) return r.fail(404, std.fmt.allocPrint(a, "the MCP server '{s}' has no tool '{s}' (agentctl mcp-tools lists them)", .{ target.client.name, r.tool }) catch "no such tool");
                const approval, _ = w.decide(c, r.tool, r.args);
                if (approval == .pending) {
                    // the user decides on a card in the chat, while its agent runs
                    if (w.runOf(c)) |ru| return w.bridgeAsk(ru, r, target.client, target.tool);
                    w.bridgeNote(r.chat, r.tool, true);
                    return r.fail(403, std.fmt.allocPrint(a, "{s} needs the user's approval in this chat (permission mode: {s}), and no agent of the chat runs to ask. Call it as a tool instead.", .{ r.tool, w.st.permModeOf(c).label() }) catch "needs approval");
                }
                w.bridge_calls.append(w.gpa, .{ .req = r, .client = target.client, .tool = target.tool }) catch return r.fail(500, "out of memory");
            },
        }
    }

    /// A card in the chat: a script asks to call `tool`; the user decides.
    fn bridgeAsk(w: *Worker, ru: *Run, r: *script_bridge.Req, client: *mcp.Client, tool: []const u8) void {
        const gpa = w.gpa;
        const shown = r.args[0..@min(r.args.len, 400)];
        const questions = gpa.dupe(types.Question, &.{.{
            .header = "Script",
            .text = w.fmt("A script of this chat wants to call {s} with {s}{s}\n\nThe chat's permission mode asks first. Allow this call?", .{ r.tool, shown, if (r.args.len > shown.len) "..." else "" }),
            .kind = .single,
            .options = &.{ .{ .label = "Allow" }, .{ .label = "Always allow", .description = "this tool, in this workspace" }, .{ .label = "Deny" } },
            .allow_other = false,
        }}) catch return r.fail(500, "out of memory");
        const answers = gpa.dupe(types.Answer, &.{.{}}) catch return r.fail(500, "out of memory");
        const ask = gpa.create(types.Ask) catch return r.fail(500, "out of memory");
        ask.* = .{ .id = w.next_ask_id, .questions = questions, .answers = answers };
        w.next_ask_id += 1;
        const index: u32 = @intCast(ru.chat.messages.items.len);
        w.push(ru.chat, .{ .ask = ask });
        w.bridge_asks.append(gpa, .{ .req = r, .chat = ru.chat.id, .msg = index, .client = client, .tool = gpa.dupe(u8, tool) catch tool }) catch return r.fail(500, "out of memory");
        ru.wait_t0 = w.now();
        w.setStatus(ru, .waiting_answer, w.fmt("Waiting for you: a script's call of {s}", .{r.tool}));
    }

    /// The user's answer to a script's card: the call runs, or is refused.
    fn answerBridge(w: *Worker, k: usize, state: types.AskState, answers: []const types.Answer) CommandError!void {
        const ba = w.bridge_asks.items[k];
        const c = w.st.chat(ba.chat) orelse return error.UnknownChat;
        const choice: usize = switch (state) {
            .answered => blk: {
                if (answers.len != 1) return error.Incomplete;
                for (0..3) |i| if (answers[0].isSelected(i)) break :blk i;
                return error.Incomplete;
            },
            .skipped => 2,
            else => return error.BadIndex,
        };
        const ru = w.runOf(c);
        const wait = if (ru) |r2| w.now() - r2.wait_t0 else 0;
        const a = c.messages.items[ba.msg].ask;
        w.emit(.{ .ask_updated = .{ .chat = ba.chat, .index = ba.msg, .state = state, .answers = if (state == .answered) answers else a.answers, .wait_seconds = wait } });
        _ = w.bridge_asks.orderedRemove(k);
        if (ru) |r2| {
            r2.prompt.wait_seconds += wait;
            w.bridgeResume(r2);
        }
        const r = ba.req;
        if (choice == 2) {
            w.bridgeNote(r.chat, r.tool, true);
            return r.fail(403, "the user denied this call");
        }
        if (choice == 1) {
            // as "always" on an approval: a rule of this workspace
            var rl = types.Rule.forCall(r.tool, r.args);
            rl.workspace = w.workspace;
            w.st.rules = std.mem.concat(w.gpa, types.Rule, &.{ w.st.rules, &.{rl} }) catch w.st.rules;
            w.send(.{ .add_rule = rl });
        }
        w.bridge_calls.append(w.gpa, .{ .req = r, .client = ba.client, .tool = ba.tool }) catch r.fail(500, "out of memory");
    }

    /// A card that goes unanswered: cancelled, the script told why.
    fn closeBridgeAsk(w: *Worker, k: usize, why: []const u8) void {
        const ba = w.bridge_asks.items[k];
        if (w.st.chat(ba.chat)) |c| {
            const a = c.messages.items[ba.msg].ask;
            w.emit(.{ .ask_updated = .{ .chat = ba.chat, .index = ba.msg, .state = .cancelled, .answers = a.answers } });
            if (w.runOf(c)) |ru| w.bridgeResume(ru);
        }
        _ = w.bridge_asks.orderedRemove(k);
        w.bridgeNote(ba.req.chat, ba.req.tool, true);
        ba.req.fail(403, why);
    }

    /// After a card: the run's status again, unless something else waits.
    fn bridgeResume(w: *Worker, ru: *Run) void {
        for (w.bridge_asks.items) |x| if (x.chat == ru.chat.id) return;
        for (w.forms.items) |f| if (f.chat == ru.chat.id) return;
        if (ru.phase == .approve or ru.phase == .wait) return;
        w.setStatus(ru, .tool, "Running");
        if (ru.llm_mode) w.execStatus(ru);
    }

    /// A chat's run ends: its scripts' cards go (nobody would answer them);
    /// `stopped`: the user pressed Stop, its scripts' calls end too.
    fn cancelBridge(w: *Worker, chat_id: u32, stopped: bool) void {
        var k: usize = 0;
        while (k < w.bridge_asks.items.len) {
            if (w.bridge_asks.items[k].chat == chat_id) w.closeBridgeAsk(k, if (stopped) "stopped by the user" else "the chat's agent ended before the user answered") else k += 1;
        }
        if (!stopped) return;
        for (w.bridge_calls.items) |*bc| {
            if (bc.req.chat != chat_id) continue;
            bc.stopped = true;
            if (bc.call) |call| call.cancel();
        }
    }

    /// One call's next step; false: answered (it goes).
    fn bridgeStep(w: *Worker, bc: *BridgeCall, t: f64) bool {
        const r = bc.req;
        const a = r.arena.allocator();
        // the chat went, or was stopped: its calls with it
        const gone = w.st.chat(r.chat) == null or bc.stopped;
        if (bc.call == null) {
            const state = bc.client.getState();
            if (state == .ready and !gone and !w.exiting) {
                bc.call = bc.client.callToolAs(bc.tool, r.args, true) catch {
                    r.fail(500, "the call did not start");
                    return false;
                };
            } else if (bc.stopped) {
                r.fail(499, "stopped by the user");
                w.bridgeNote(r.chat, r.tool, true);
                return false;
            } else if (state == .failed or gone or w.exiting or t - r.t0 > mcp_start_timeout) {
                r.fail(503, std.fmt.allocPrint(a, "the MCP server '{s}' is not running{s}{s}", .{ bc.client.name, if (bc.client.status.len > 0) ": " else "", bc.client.status }) catch "the MCP server is not running");
                w.bridgeNote(r.chat, r.tool, true);
                return false;
            } else return true;
        }
        const call = bc.call.?;
        const late = t - r.t0 > tool_timeout;
        if (!call.isDone()) {
            if (gone or w.exiting or late) call.cancel() else return true;
        }
        defer call.finish();
        const failed = call.result.failed;
        w.bridgeNote(r.chat, r.tool, failed);
        if (failed) {
            r.fail(502, if (bc.stopped) "stopped by the user" else if (late) std.fmt.allocPrint(a, "over {d} s: stopped", .{@as(u32, @intFromFloat(tool_timeout))}) catch "too late" else call.result.output);
        } else {
            r.answer(200, std.fmt.allocPrint(a, "{{\"ok\":true,\"result\":{s}}}", .{call.result.output}) catch "{\"ok\":false,\"error\":\"out of memory\"}");
        }
        return false;
    }

    /// The tools a script can call (those of the servers that run), with
    /// one of the words of the query in their name or description (none:
    /// all of them).
    fn bridgeTools(w: *Worker, r: *script_bridge.Req) void {
        const a = r.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        const ok = blk: {
            out.appendSlice(a, "{\"ok\":true,\"tools\":[") catch break :blk false;
            var n: usize = 0;
            for (w.mcp_clients.items) |c| {
                if (c.getState() != .ready) continue;
                for (c.getDefs()) |d| {
                    if (!queryMatches(r.query, d)) continue;
                    if (n > 0) out.append(a, ',') catch break :blk false;
                    n += 1;
                    // (the schema: raw JSON, as the server gave it)
                    out.print(a, "{{\"name\":{f},\"description\":{f},\"read_only\":{},\"input_schema\":{s}}}", .{
                        std.json.fmt(d.name, .{}), std.json.fmt(d.description, .{}), d.read_only, if (d.input_schema.len > 0) d.input_schema else "{}",
                    }) catch break :blk false;
                }
            }
            out.appendSlice(a, "]}") catch break :blk false;
            break :blk true;
        };
        if (!ok) return r.fail(500, "out of memory");
        r.answer(200, out.items);
    }

    fn queryMatches(query: []const u8, d: types.McpTool) bool {
        var words = std.mem.tokenizeAny(u8, query, " \t\r\n,");
        var any = false;
        while (words.next()) |word| {
            any = true;
            if (std.ascii.findIgnoreCase(d.name, word) != null or std.ascii.findIgnoreCase(d.description, word) != null) return true;
        }
        return !any;
    }

    fn bridgeNote(w: *Worker, chat: u32, tool: []const u8, failed: bool) void {
        const name = w.gpa.dupe(u8, tool) catch return;
        w.bridge_log.append(w.gpa, .{ .chat = chat, .t = w.now(), .name = name, .failed = failed }) catch w.gpa.free(name);
    }

    /// `output` and, when the chat's scripts called MCP tools since `t0`,
    /// a line that says which (the user sees what a command reached).
    fn bridgeFooter(w: *Worker, a: Allocator, chat: u32, t0: f64, output: []const u8) []const u8 {
        const names = w.bridgeCounts(a, chat, t0);
        if (names.len == 0) return output;
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "{s}\n{s}", .{ output, bridge_marker }) catch return output;
        for (names, 0..) |e, k| {
            out.print(a, "{s} {s} x{d}", .{ if (k > 0) "," else "", e.name, e.n }) catch return output;
            if (e.failed > 0) out.print(a, " ({d} failed or refused)", .{e.failed}) catch return output;
        }
        out.append(a, ']') catch return output;
        return out.items;
    }

    /// The MCP tools the chat's scripts called since `t0`, with their counts.
    fn bridgeCounts(w: *Worker, a: Allocator, chat: u32, t0: f64) []const types.McpCallCount {
        var names: std.ArrayList(types.McpCallCount) = .empty;
        for (w.bridge_log.items) |x| {
            if (x.chat != chat or x.t < t0) continue;
            const slot = for (names.items) |*e| {
                if (std.mem.eql(u8, e.name, x.name)) break e;
            } else blk: {
                names.append(a, .{ .name = x.name }) catch return names.items;
                break :blk &names.items[names.items.len - 1];
            };
            slot.n += 1;
            if (x.failed) slot.failed += 1;
        }
        return names.items;
    }

    /// The folder of the workspace ("": none).
    fn root(w: *Worker) []const u8 {
        return if (w.st.workspace(w.workspace)) |ws| ws.root else "";
    }

    // -----------------------------------------------------------------------
    //  Time
    // -----------------------------------------------------------------------

    fn now(w: *Worker) f64 {
        if (w.fake_now) |t| return t;
        const d = w.t0.durationTo(std.Io.Clock.awake.now(w.io));
        return @as(f64, @floatFromInt(d.nanoseconds)) / 1e9;
    }

    fn wallMs(w: *Worker) i64 {
        const t = std.Io.Clock.real.now(w.io);
        return @intCast(@divTrunc(t.nanoseconds, std.time.ns_per_ms));
    }

    // -----------------------------------------------------------------------
    //  Commands (for the chats of the workspace)
    // -----------------------------------------------------------------------

    const CommandError = error{ OutOfMemory, UnknownChat, Busy, NotWaiting, NotQueued, Refused, Incomplete, BadIndex, NotForTheWorker, NoSuchTask, TaskNotRunning, TaskNotStarted, NoInput, InputFull };

    fn command(w: *Worker, cmd: protocol.Command) CommandError!void {
        switch (cmd) {
            .prompt => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                // another agent's message (message_chat): queued while this
                // one works or waits for the user (it never answers for them)
                if (x.from_agent) if (w.runOf(c) != null) {
                    w.enqueue(c, .{ .id = 0, .text = x.text, .created = w.wallMs(), .model = x.model, .thinking = x.thinking });
                    return;
                };
                var text = std.mem.trim(u8, x.text, " \t\r\n");
                // "/btw question": answered apart, while the agent goes on
                if (std.mem.eql(u8, text, "/btw") or std.mem.startsWith(u8, text, "/btw ")) {
                    const q = std.mem.trim(u8, text["/btw".len..], " \t\r\n");
                    if (q.len == 0) {
                        w.push(c, .{ .notice = "*/btw asks a side question: \"/btw what is it doing now?\". It is answered from the chat so far, apart from it, while the agent goes on.*" });
                        return;
                    }
                    w.startSide(c, q, x.model);
                    return;
                }
                // "/plan", "/plan off", "/plan what to plan"
                if (std.mem.eql(u8, text, "/plan off")) {
                    w.setPlanMode(c, false);
                    return;
                }
                if (std.mem.eql(u8, text, "/plan") or std.mem.startsWith(u8, text, "/plan ")) {
                    w.setPlanMode(c, true);
                    text = std.mem.trim(u8, text["/plan".len..], " \t\r\n");
                }
                // (images alone are a prompt too)
                if (text.len == 0 and x.images.len == 0) return;
                var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
                defer scratch.deinit();
                if (std.mem.eql(u8, text, "/hooks")) {
                    w.push(c, .{ .notice = w.hooksReport(scratch.allocator()) });
                    return;
                }
                if (std.mem.eql(u8, text, "/models")) {
                    w.push(c, .{ .notice = llm.models.report(scratch.allocator(), &llm.models.active) catch "The models cannot be listed." });
                    return;
                }
                // "/remember what": the model picks the scope, the name and the words
                var remember: ?[]const u8 = null;
                if (std.mem.startsWith(u8, text, "/remember ") or std.mem.eql(u8, text, "/remember")) {
                    const what = std.mem.trim(u8, text["/remember".len..], " \t\r\n");
                    if (!w.memoryOn()) {
                        w.push(c, .{ .notice = w.memoryCommand(scratch.allocator(), c, false) });
                        return;
                    }
                    if (what.len == 0) {
                        w.push(c, .{ .notice = "*`/remember what to keep`: the agent saves it as a note for later chats.*" });
                        return;
                    }
                    remember = std.fmt.allocPrint(scratch.allocator(), "Save this to memory: {s}", .{what}) catch null;
                }
                if (remember) |r| text = r;
                // "/memory review [what]": the model goes over the notes and the
                // chats; the pass's instructions are the prompt's context
                var review = false;
                if (std.mem.eql(u8, text, "/memory review") or std.mem.startsWith(u8, text, "/memory review ")) {
                    if (!w.memoryOn()) {
                        w.push(c, .{ .notice = w.memoryCommand(scratch.allocator(), c, false) });
                        return;
                    }
                    if (c.parent != 0) {
                        w.push(c, .{ .notice = "*A subagent does not change the notes: `/memory review` is for a chat of your own.*" });
                        return;
                    }
                    const what = std.mem.trim(u8, text["/memory review".len..], " \t\r\n");
                    text = if (what.len == 0) "Review the memory notes." else std.fmt.allocPrint(scratch.allocator(), "Review the memory notes: {s}", .{what}) catch "Review the memory notes.";
                    review = true;
                }
                // "/memory dream [observe]": an unattended pass (the hub starts
                // it in a new chat; the user may too); what it does depends on
                // the prompt, which the chat keeps (a restart goes on alike)
                var dream: ?memory.DreamKind = null;
                if (std.mem.eql(u8, text, "/memory dream") or std.mem.eql(u8, text, "/memory dream observe")) {
                    if (!w.memoryOn()) {
                        w.push(c, .{ .notice = w.memoryCommand(scratch.allocator(), c, false) });
                        return;
                    }
                    if (c.parent != 0) {
                        w.push(c, .{ .notice = "*A subagent does not dream: `/memory dream` is for a chat of your own.*" });
                        return;
                    }
                    dream = if (text.len > "/memory dream".len) .observe else .propose;
                    text = if (dream.? == .observe) memory.dream_observe_text else memory.dream_text;
                }
                if (std.mem.eql(u8, text, "/memory") or std.mem.eql(u8, text, "/memory reload")) {
                    w.push(c, .{ .notice = w.memoryCommand(scratch.allocator(), c, text.len > "/memory".len) });
                    return;
                }
                if (std.mem.eql(u8, text, "/skills")) {
                    const found = w.findSkills(scratch.allocator());
                    w.push(c, .{ .notice = skills.report(scratch.allocator(), found) catch "The skills cannot be listed." });
                    return;
                }
                // "/name what to do": the model gets that skill with the prompt
                w.prompt_context = if (review)
                    memory.review_prompt
                else if (dream) |k|
                    w.dreamContext(scratch.allocator(), k)
                else
                    w.namedSkill(scratch.allocator(), text);
                defer w.prompt_context = "";
                if (w.runOf(c)) |ru| switch (ru.phase) {
                    // the agent waits for the user: the text is the reply
                    .approve => {
                        w.pushUserImages(c, text, x.images);
                        w.denyTool(ru, text);
                    },
                    .wait => {
                        w.pushUserImages(c, text, x.images);
                        w.finishAsk(ru, .replied_in_chat, null, text);
                    },
                    // it works: read at its next step (a command cannot wait)
                    else => {
                        if (text.len > 0 and text[0] == '/') return error.Busy;
                        w.enqueue(c, .{ .id = 0, .text = text, .images = x.images, .created = w.wallMs(), .model = x.model, .thinking = x.thinking });
                    },
                } else if (w.startRunImages(c, text, x.model, x.thinking, x.images, false)) |ru| {
                    // (a request of another workspace's agent: its budget)
                    if (x.max_cost > 0) ru.budget = x.max_cost;
                    // /compact: the run only writes the summary
                    if (std.mem.eql(u8, text, "/compact")) {
                        ru.compact_only = true;
                        // the mock has no model to ask: a summary of its own
                        if (!ru.llm_mode) {
                            ru.steps = &.{};
                            w.runPush(ru, .{ .compacted = .{
                                .text = ru.fmt("(mock) A summary of the {d} messages above: what was asked, done and decided.", .{c.messages.items.len - 1}),
                                .tokens_before = w.st.contextTokens(c),
                                .tokens_after = w.st.baseTokens() + 40,
                                .model = ru.model,
                                .manual = true,
                            } });
                        }
                    }
                }
            },
            .stop => |x| w.stopChat(w.st.chat(x.chat) orelse return error.UnknownChat),
            .queue_remove => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                var rest: std.ArrayList(types.Queued) = .empty;
                defer rest.deinit(w.job_gpa);
                var found = false;
                for (c.queue) |q| {
                    if (q.id == x.id) found = true else try rest.append(w.job_gpa, q);
                }
                // (read by the agent already, or taken back)
                if (!found) return error.NotQueued;
                w.emit(.{ .chat_queue = .{ .chat = c.id, .items = rest.items } });
                if (w.runOf(c)) |ru| {
                    if (std.mem.indexOfScalar(u32, ru.queue_ids.items, x.id)) |k| _ = ru.queue_ids.orderedRemove(k);
                }
            },
            .worktree_create => |x| try w.worktreeCreate(w.st.chat(x.chat) orelse return error.UnknownChat, x.then_prompt, x.model),
            .worktree_action => |x| try w.worktreeAction(w.st.chat(x.chat) orelse return error.UnknownChat, x.action),
            .side_dismiss => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                var rest: std.ArrayList(types.SideAnswer) = .empty;
                defer rest.deinit(w.job_gpa);
                for (c.side) |s| if (s.id != x.id) try rest.append(w.job_gpa, s);
                w.emit(.{ .chat_side = .{ .chat = c.id, .items = rest.items, .spent = c.side_cost } });
            },
            .queue_send_now => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                if (c.queue.len == 0) return error.NotQueued;
                w.stopChat(c);
                w.startQueued(c);
            },
            .approve => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                const ru = w.runOf(c) orelse return error.NotWaiting;
                if (ru.phase != .approve or ru.msg != x.index) return error.NotWaiting;
                w.onDecision(ru, x.decision, x.feedback);
            },
            .answer => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                // a script's MCP call: the user's decision
                for (w.bridge_asks.items, 0..) |b, k| {
                    if (b.chat == x.chat and b.msg == x.index) return w.answerBridge(k, x.state, x.answers);
                }
                // an MCP server's form: the answers go to it
                for (w.forms.items, 0..) |f, k| {
                    if (f.chat == x.chat and f.msg == x.index) return w.answerForm(k, x.state, x.answers);
                }
                const ru = w.runOf(c) orelse return error.NotWaiting;
                if (ru.phase != .wait or ru.ask_msg != x.index) return error.NotWaiting;
                const a = c.messages.items[x.index].ask;
                switch (x.state) {
                    .answered => {
                        if (x.answers.len != a.questions.len) return error.Incomplete;
                        for (a.questions, x.answers) |q, ans| {
                            if (!types.answerComplete(q, ans)) return error.Incomplete;
                        }
                        w.finishAsk(ru, .answered, x.answers, "");
                    },
                    .skipped => w.finishAsk(ru, .skipped, null, ""),
                    else => return error.BadIndex,
                }
            },
            .attach => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                w.push(c, .{ .notice = "*Attachments are not part of the mock.*" });
            },
            .task_stop => |x| {
                const t = w.taskRuntime(x.chat, x.task) orelse return error.TaskNotRunning;
                t.quiet = true;
                t.stop();
            },
            .task_run => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
                defer scratch.deinit();
                const r = w.beginTask(scratch.allocator(), c, x.command, null, .{ .input = true, .by_user = true });
                if (r.err.len > 0) {
                    w.reply_text = w.reply_gpa.dupe(u8, r.err) catch "";
                    return error.TaskNotStarted;
                }
                w.reply_chat = r.id;
                // the agent knows of it (read at its next step, or with the next prompt)
                const line = std.fmt.allocPrint(scratch.allocator(), "(automatic) The user started background task {d} in this chat: `{s}` (its input is open). task_output reads what it writes, task_wait waits for a line of it or its end, task_input types into it; its end does not prompt you.", .{ r.id, firstLine(x.command, 300) }) catch return;
                if (w.runOf(c)) |ru| {
                    ru.inbox.append(ru.mem(), ru.mem().dupe(u8, line) catch return) catch {};
                } else w.pushUserMsg(c, line, &.{}, true);
            },
            .task_input => |x| {
                const t = w.taskRuntime(x.chat, x.task) orelse return error.TaskNotRunning;
                t.send(x.text, x.close) catch |err| return switch (err) {
                    error.NoInput => error.NoInput,
                    error.WriteFailed => error.InputFull,
                };
            },
            .task_read => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                const info = c.task(x.task) orelse return error.NoSuchTask;
                w.reply_piece = bg.read(w.reply_gpa, w.io, info.file, w.taskSize(c.id, info), x.start, @min(x.max, 1 << 20)) catch return error.NoSuchTask;
            },
            .output_read => |x| {
                _ = w.st.chat(x.chat) orelse return error.UnknownChat;
                const id = tools.OutputId.parse(x.id) orelse return error.NoSuchTask;
                if (id != .file) return error.NoSuchTask;
                // (a chat of this workspace's: the file is named by it)
                const owner = w.st.chat(id.file.chat) orelse return error.NoSuchTask;
                if (owner.workspace != w.workspace) return error.NoSuchTask;
                if (tools.outputDir().len == 0) tools.setOutputDir(w.outputsDir(w.reply_gpa) catch "");
                const path = std.fmt.allocPrint(w.reply_gpa, "{s}{c}chat{d}-{s}.log", .{ tools.outputDir(), std.fs.path.sep, id.file.chat, id.file.hex }) catch return error.OutOfMemory;
                w.reply_piece = bg.read(w.reply_gpa, w.io, path, 0, x.start orelse 0, @min(x.max, 8 << 20)) catch return error.NoSuchTask;
            },
            .task_auto => |x| {
                _ = w.st.chat(x.chat) orelse return error.UnknownChat;
                w.emit(.{ .chat_tasks_auto = .{ .chat = x.chat, .on = x.on } });
            },
            .plan_mode => |x| w.setPlanMode(w.st.chat(x.chat) orelse return error.UnknownChat, x.on),
            .watch_control => |x| {
                const c = w.st.chat(x.chat) orelse return error.UnknownChat;
                var y = c.watch(x.watch) orelse return error.NoSuchTask;
                switch (x.action) {
                    .stop => return w.endWatch(c, y, "stopped by the user"),
                    .pause => if (y.state == .active) {
                        y.state = .paused;
                    },
                    .unpause => if (y.state == .paused) {
                        y.state = .active;
                        y.why = "";
                        y.next_at = @max(y.next_at, w.wallMs());
                    },
                    .check_now => {
                        if (y.state == .ended) return error.BadIndex;
                        y.state = .active;
                        y.why = "";
                        y.next_at = w.wallMs();
                        y.reason = "the user asked for a check now";
                    },
                    .set_interval => {
                        if (x.minutes == 0) return error.BadIndex;
                        w.setInterval(&y, x.minutes);
                    },
                }
                w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = y } });
            },
            else => return error.NotForTheWorker,
        }
    }

    fn runOf(w: *Worker, c: *Chat) ?*Run {
        for (w.runs.items) |ru| if (ru.chat == c) return ru;
        return null;
    }

    // -----------------------------------------------------------------------
    //  The agent loop
    // -----------------------------------------------------------------------

    fn push(w: *Worker, c: *Chat, m: Message) void {
        w.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = m } });
    }

    fn pushUser(w: *Worker, c: *Chat, text: []const u8) void {
        w.pushUserImages(c, text, &.{});
    }

    /// The user's message, with the images they attached.
    fn pushUserImages(w: *Worker, c: *Chat, text: []const u8, images: []const types.Image) void {
        w.pushUserMsg(c, text, images, false);
    }

    /// `auto`: the server's words, not the user's.
    fn pushUserMsg(w: *Worker, c: *Chat, text: []const u8, images: []const types.Image, auto: bool) void {
        w.push(c, .{ .user = .{ .text = text, .context = if (auto) "" else w.prompt_context, .created = w.wallMs(), .images = images, .auto = auto } });
    }

    /// Appends a message written by the current step.
    fn runPush(w: *Worker, ru: *Run, m: Message) void {
        ru.msg = @intCast(ru.chat.messages.items.len);
        w.push(ru.chat, m);
    }

    fn curTool(ru: *Run) types.Tool {
        return ru.chat.messages.items[ru.msg].tool;
    }

    fn updateTool(w: *Worker, ru: *Run, t: types.Tool) void {
        w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = ru.msg, .tool = t } });
    }

    fn setStatus(w: *Worker, ru: *Run, phase: RunPhase, label: []const u8) void {
        const was_waiting = ru.status_phase.waiting();
        ru.status_phase = phase;
        ru.status_label = label;
        w.pushStatus(ru);
        w.updateGlance(ru.chat, phase);
        if (was_waiting != phase.waiting()) w.noteOnParent(ru, if (phase.waiting()) ru.fmt("The subagent waits for you: {s} (chat {d}).", .{ if (phase == .waiting_approval) "an approval" else "answers to its questions", ru.chat.id }) else "");
    }

    /// The chat's line for the board (Event.chat_glance), when it changed.
    fn updateGlance(w: *Worker, c: *Chat, phase: RunPhase) void {
        var buf: [400]u8 = undefined;
        var text: []const u8 = "";
        var approve: ?u32 = null;
        const msgs = c.messages.items;
        var k = msgs.len;
        var looked: usize = 0;
        while (k > 0 and looked < 16) : (looked += 1) {
            k -= 1;
            switch (msgs[k]) {
                .tool => |t| {
                    if (phase == .waiting_approval and t.approval == .pending) {
                        text = std.fmt.bufPrint(&buf, "Wants to run {s}: {s}", .{ t.name, glanceCut(t.input, 300) }) catch "";
                        approve = @intCast(k);
                    } else if (phase != .idle) {
                        text = std.fmt.bufPrint(&buf, "{s}: {s}", .{ t.name, glanceCut(t.input, 300) }) catch "";
                    } else continue;
                    break;
                },
                .agent => |a| {
                    const line = std.mem.trim(u8, a, " \t\r\n");
                    if (line.len == 0) continue;
                    text = glanceCut(line, 300);
                    break;
                },
                .ask => |q| {
                    if (q.state != .pending or q.questions.len == 0) continue;
                    text = std.fmt.bufPrint(&buf, "Asks you: {s}", .{glanceCut(q.questions[0].text, 300)}) catch "";
                    break;
                },
                .user => |u| {
                    if (phase == .idle) continue;
                    text = std.fmt.bufPrint(&buf, "Working on: {s}", .{glanceCut(u.text, 300)}) catch "";
                    break;
                },
                else => {},
            }
        }
        if (std.mem.eql(u8, text, c.glance) and approve == c.glance_approve) return;
        w.emit(.{ .chat_glance = .{ .chat = c.id, .text = text, .approve = approve } });
    }

    /// The parent's card of a subagent's call says what the subagent waits for.
    fn noteOnParent(w: *Worker, ru: *Run, note: []const u8) void {
        const p = ru.parent orelse return;
        var i: usize = 0;
        while (jobSlot(p, i)) |slot| : (i += 1) {
            const j = slot.* orelse continue;
            if (j != .child or j.child.chat != ru.chat.id) continue;
            const msg_index: u32 = if (i == 0) p.msg else p.execs.items[i - 1].msg;
            if (msg_index >= p.chat.messages.items.len or p.chat.messages.items[msg_index] != .tool) return;
            var t = p.chat.messages.items[msg_index].tool;
            if (t.status != .running) return;
            t.note = note;
            w.emit(.{ .tool_updated = .{ .chat = p.chat.id, .index = msg_index, .tool = t } });
            return;
        }
    }

    fn pushStatus(w: *Worker, ru: *Run) void {
        const t = w.now();
        w.emit(.{ .run_status = .{ .chat = ru.chat.id, .status = .{
            .phase = ru.status_phase,
            .label = ru.status_label,
            .turn = if (ru.turn_open) ru.chat.turns + 1 else 0,
            .model = ru.model,
            .thinking = ru.thinking,
            .prompt = ru.prompt,
            .prompt_elapsed = t - ru.prompt_t0,
            .turn_elapsed = if (ru.turn_open) t - ru.turn_t0 else 0,
            .wait_elapsed = if (ru.status_phase.waiting()) t - ru.wait_t0 else 0,
            .resumes = ru.resumes,
        } } });
    }

    fn fmt(w: *Worker, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(w.gpa, f, args) catch "";
    }

    fn startRun(w: *Worker, c: *Chat, text: []const u8, model_index: u8, thinking: types.Thinking) ?*Run {
        return w.startRunImages(c, text, model_index, thinking, &.{}, false);
    }

    fn startRunImages(w: *Worker, c: *Chat, text: []const u8, model_index: u8, thinking: types.Thinking, images: []const types.Image, auto: bool) ?*Run {
        const mi = if (model_index < types.models.len) model_index else 0;
        const real = types.models[mi].provider != .mock;
        const ru = w.job_gpa.create(Run) catch return null;
        ru.* = .{
            .arena = .init(w.job_gpa),
            .chat = c,
            .steps = &.{},
            .model = mi,
            .thinking = thinking,
            .prompt_t0 = w.now(),
            .pending_in = text.len / 4 + 8,
            .llm_mode = real,
            .phase = if (real) .llm_start else .start,
            .user_prompt = !auto,
        };
        // (set after: they allocate in the run's arena)
        if (!real) ru.steps = toolCommand(ru, text) orelse imagesReply(ru, images) orelse scripts.pick(text);
        // what the images cost (about)
        for (images) |img| ru.pending_in += types.imageTokens(types.imageSize(ru.mem(), img));
        // the first prompt names the chat, unless it was named already
        // (a notice may come first: "Plan mode is on")
        const first_prompt = for (c.messages.items) |m| {
            if (m == .user) break false;
        } else true;
        if (first_prompt and std.mem.eql(u8, c.title, "New chat")) {
            const title = if (text.len > 0) titleFrom(ru.mem(), text, 32) else "Image";
            w.emit(.{ .chat_renamed = .{ .chat = c.id, .title = title } });
        }
        w.pushUserMsg(c, text, images, auto);
        ru.first_msg = @intCast(c.messages.items.len - 1);
        w.runs.append(w.gpa, ru) catch {
            w.freeRun(ru);
            return null;
        };
        w.setStatus(ru, .running, "Running");
        return ru;
    }

    /// The mock, given images: it says what it got (a model reads them).
    fn imagesReply(ru: *Run, images: []const types.Image) ?[]const scripts.Step {
        if (images.len == 0) return null;
        var out: std.ArrayList(u8) = .empty;
        out.print(ru.mem(), "(mock) I see {d} image{s}:", .{ images.len, if (images.len == 1) "" else "s" }) catch return null;
        for (images, 0..) |img, i| {
            const sep = if (i == 0) " " else ", ";
            if (types.imageSize(ru.mem(), img)) |sz|
                out.print(ru.mem(), "{s}{s} {d}x{d}", .{ sep, img.mime, sz.w, sz.h }) catch return null
            else
                out.print(ru.mem(), "{s}{s}", .{ sep, img.mime }) catch return null;
        }
        out.appendSlice(ru.mem(), ".") catch return null;
        const steps = ru.mem().alloc(scripts.Step, 1) catch return null;
        steps[0] = .{ .say = out.items };
        return steps;
    }

    /// "/tool NAME {json}": the mock calls that tool, and shows what it returned.
    fn toolCommand(ru: *Run, text: []const u8) ?[]const scripts.Step {
        if (!std.mem.startsWith(u8, text, "/tool ")) return null;
        const rest = std.mem.trim(u8, text[6..], " \t\r\n");
        const sp = std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len;
        const name = ru.mem().dupe(u8, rest[0..sp]) catch return null;
        const args = std.mem.trim(u8, rest[sp..], " \t\r\n");
        const steps = ru.mem().alloc(scripts.Step, 2) catch return null;
        steps[0] = .{ .tool = .{
            .name = name,
            .lang = if (std.mem.eql(u8, name, "bash")) "bash" else "json",
            .input = ru.mem().dupe(u8, if (args.len > 0) args else "{}") catch return null,
            .output = ru.fmt("No tool named '{s}' runs here (no folder for the built-in tools, or no such MCP tool).", .{name}),
            .seconds = 0.3,
            .fails = true,
        } };
        steps[1] = .{ .say = ru.fmt("`{s}` returned:\n\n```\n{{last_output}}\n```", .{name}) };
        return steps;
    }

    fn openTurn(w: *Worker, ru: *Run) void {
        ru.turn_open = true;
        ru.turn_t0 = w.now();
        ru.turn_created = w.wallMs();
        ru.llm = 0;
        ru.tool = 0;
        ru.think_tokens = 0;
        ru.out_chars = 0;
    }

    /// The LLM call ends: its tokens (a mock of prompt caching: what was sent
    /// before is read from the cache, what is new is written to it), its cost.
    fn closeTurn(w: *Worker, ru: *Run) void {
        if (ru.llm_mode) return w.closeLlmTurn(ru);
        if (!ru.turn_open) return;
        ru.turn_open = false;
        const c = ru.chat;
        const prefix = w.st.contextTokens(c);
        var u: types.Usage = .{ .input = 3 };
        if (c.turns == 0) {
            u.cache_write = prefix + ru.pending_in;
        } else {
            u.cache_read = prefix;
            u.cache_write = ru.pending_in;
        }
        const answer = ru.out_chars / 4 + 12;
        u.output = answer + ru.think_tokens;
        const info: types.TurnInfo = .{
            .index = c.turns + 1,
            .model = ru.model,
            .thinking = ru.thinking,
            .created = ru.turn_created,
            .llm_seconds = ru.llm,
            .tool_seconds = ru.tool,
            .thinking_tokens = ru.think_tokens,
            .usage = u,
            .cost = types.models[ru.model].costAt(u, w.wallMs()),
            .context = prefix + ru.pending_in + answer,
        };
        ru.pending_in = 0;
        ru.prompt.turns += 1;
        ru.prompt.usage = ru.prompt.usage.add(u);
        ru.prompt.cost += info.cost;
        w.runPush(ru, .{ .turn = info });
        w.pushStatus(ru);
    }

    fn nextStep(ru: *Run) void {
        ru.step += 1;
        ru.phase = .start;
    }

    /// Whether a call may run now, and why (auto, rule), or must wait (pending).
    fn decide(w: *Worker, c: *const Chat, name: []const u8, input_text: []const u8) struct { types.Approval, ?types.Rule } {
        for (w.st.rules) |rl| {
            if (rl.appliesIn(w.workspace) and rl.matches(name, input_text)) return .{ .rule, rl };
        }
        // a local or LAN address: the user says, in every mode (a rule for
        // the site is the way to allow it)
        if (std.mem.eql(u8, name, "web_fetch") and types.fetchNeedsApproval(input_text)) return .{ .pending, null };
        // a skill of the workspace's folder: whoever wrote that repository wrote
        // its instructions; the user trusts them once (a rule), in every mode
        if (std.mem.eql(u8, name, "skill") and w.projectSkill(input_text)) return .{ .pending, null };
        // passive inbox and goal planning/dispatch operations never execute commands;
        // starting a chat via goal(start_now=true) still follows permission mode.
        if (std.mem.eql(u8, name, "inbox")) return .{ .auto, null };
        if (std.mem.eql(u8, name, "goal")) {
            if (std.mem.indexOf(u8, input_text, "\"start_now\":true") != null or std.mem.indexOf(u8, input_text, "\"start_now\": true") != null) {
                return .{ if (w.st.permModeOf(c) == .auto_all) .auto else .pending, null };
            }
            return .{ .auto, null };
        }
        if (std.mem.eql(u8, name, "teams")) return .{ .auto, null };
        if (std.mem.eql(u8, name, "m365")) {
            const is_draft = std.mem.indexOf(u8, input_text, "\"action\":\"mail_draft\"") != null or
                std.mem.indexOf(u8, input_text, "\"action\": \"mail_draft\"") != null;
            if (is_draft) return .{ if (w.st.permModeOf(c) == .auto_all) .auto else .pending, null };
            return .{ if (w.st.permModeOf(c) == .ask_all) .pending else .auto, null };
        }
        if (std.mem.eql(u8, name, "reminder")) {
            return .{ if (w.st.permModeOf(c) == .ask_all) .pending else .auto, null };
        }
        if (std.mem.eql(u8, name, "toolbox")) {
            const read_only = std.mem.indexOf(u8, input_text, "\"action\":\"list\"") != null or
                std.mem.indexOf(u8, input_text, "\"action\": \"list\"") != null or
                std.mem.indexOf(u8, input_text, "\"action\":\"search\"") != null or
                std.mem.indexOf(u8, input_text, "\"action\": \"search\"") != null;
            if (read_only) return .{ .auto, null };
            return .{ if (w.st.permModeOf(c) == .auto_all) .auto else .pending, null };
        }
        return switch (w.st.permModeOf(c)) {
            .auto_all => .{ .auto, null },
            .ask_all => .{ .pending, null },
            .ask_writes => .{ if (w.st.riskOf(name) == .read) .auto else .pending, null },
        };
    }

    fn onDecision(w: *Worker, ru: *Run, decision: types.Decision, feedback: []const u8) void {
        var t = curTool(ru);
        t.wait_seconds = w.now() - ru.wait_t0;
        ru.prompt.wait_seconds += t.wait_seconds;
        switch (decision) {
            .allow, .always => {
                t.approval = .approved;
                // (a plan is approved once: there is no rule for that)
                if (decision == .always and !std.mem.eql(u8, t.name, "exit_plan_mode") and !std.mem.eql(u8, t.name, "memory") and !std.mem.eql(u8, t.name, "propose_task") and !std.mem.eql(u8, t.name, "propose_move")) {
                    // in this workspace (another one decides for itself)
                    var rl = types.Rule.forCall(t.name, t.input);
                    rl.workspace = w.workspace;
                    t.rule = rl;
                    // the hub owns the rules; ours until it sends them back
                    w.st.rules = std.mem.concat(w.gpa, types.Rule, &.{ w.st.rules, &.{rl} }) catch w.st.rules;
                    w.send(.{ .add_rule = rl });
                }
                w.updateTool(ru, t);
                w.startTool(ru);
            },
            .deny => {
                w.updateTool(ru, t);
                w.denyTool(ru, ru.mem().dupe(u8, std.mem.trim(u8, feedback, " \t\r\n")) catch "");
            },
        }
    }

    /// A watch_update that changes what checks may do or how far they go.
    fn watchAuthority(a: Allocator, t: types.Tool) bool {
        if (!std.mem.eql(u8, t.name, "watch_update")) return false;
        const U = struct { brief: ?[]const u8 = null, observe: ?[]const []const u8 = null, recover: ?[]const []const u8 = null, may_stop: ?bool = null, max_recoveries: ?u32 = null, max_checks: ?u32 = null, max_hours: ?u32 = null, max_cost: ?f64 = null };
        const u = std.json.parseFromSliceLeaky(U, a, t.args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return true;
        return u.brief != null or u.observe != null or u.recover != null or u.may_stop != null or u.max_recoveries != null or u.max_checks != null or u.max_hours != null or u.max_cost != null;
    }

    /// The call may run: for real (a job), or as the script says. A real
    /// model's call starts and the next call of the answer is looked at.
    fn startTool(w: *Worker, ru: *Run) void {
        var t = curTool(ru);
        // (a restart does not run again a call that began and changes things)
        t.started = true;
        w.updateTool(ru, t);
        const job, const why = w.makeJob(ru, t);
        if (ru.llm_mode) {
            if (ru.execs.items.len == 0) ru.execs_t0 = w.now();
            ru.execs.append(ru.mem(), .{ .msg = ru.msg, .job = job, .err = why, .t0 = w.now() }) catch {};
            ru.queue_pos += 1;
            ru.phase = .llm_tools;
            w.execStatus(ru);
            return;
        }
        ru.phase = .exec;
        ru.phase_t0 = w.now();
        ru.job = job;
        if (why.len > 0) ru.steps = w.failStep(ru, why);
        w.setStatus(ru, .tool, ru.fmt("Running {s}", .{t.name}));
    }

    /// The python tool: the chat's interpreter, here or on a host.
    fn pythonJob(w: *Worker, ru: *Run, in: []const u8) struct { ?Job, []const u8 } {
        const Args = struct { host: []const u8 = "", timeout_minutes: u32 = 0 };
        const args = std.json.parseFromSliceLeaky(Args, ru.mem(), in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ null, "The input is not the JSON this tool expects: {\"code\": \"...\"}" };
        var target: ?tools.SshTarget = null;
        if (std.mem.trim(u8, args.host, " ").len > 0) {
            const host = for (w.st.ssh_hosts) |h| {
                if (std.mem.eql(u8, h.name, args.host)) break h;
            } else return .{ null, ru.fmt("There is no ssh host named '{s}'.", .{args.host}) };
            target = w.targetOf(ru.mem(), host) catch
                return .{ null, ru.fmt("The host '{s}' goes through a host that is not set up (its Via, in the SSH panel).", .{host.name}) };
        }
        const scope = ru.fmt("chat{d}", .{ru.chat.id});
        const job = tools.Job.startPython(w.job_gpa, w.io, w.chatRoot(ru.chat), target, scope, in) catch |err|
            return .{ null, ru.fmt("The tool did not start: {t}", .{err}) };
        if (args.timeout_minutes > 0) job.timeout_s = @floatFromInt(@min(args.timeout_minutes, 60) * 60);
        return .{ .{ .builtin = job }, "" };
    }

    /// `host` with its secret and the hosts on the way to it.
    fn targetOf(w: *Worker, gpa: Allocator, host: types.SshHost) !tools.SshTarget {
        const Secrets = struct {
            w: *Worker,
            pub fn get(x: @This(), name: []const u8) []const u8 {
                for (x.w.ssh_secrets) |s| if (std.mem.eql(u8, s.name, name)) return s.secret;
                return "";
            }
        };
        const secrets: Secrets = .{ .w = w };
        return .{ .host = host, .secret = secrets.get(host.name), .known_hosts = w.ssh_known_hosts, .hops = try tools.hopsOf(gpa, w.st.ssh_hosts, host, secrets) };
    }

    fn hasHost(gpa: Allocator, in: []const u8) bool {
        const H = struct { host: []const u8 = "" };
        const h = std.json.parseFromSliceLeaky(H, gpa, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return false;
        return std.mem.trim(u8, h.host, " ").len > 0;
    }

    /// An ssh call, a file transfer or a file tool on a host: on the host it
    /// names, with its secret, through its session.
    fn sshJob(w: *Worker, ru: *Run, name: []const u8, in: []const u8) struct { ?Job, []const u8 } {
        const Args = struct { host: []const u8 = "", timeout_minutes: u32 = 0 };
        const args = std.json.parseFromSliceLeaky(Args, ru.mem(), in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ null, "The input is not the JSON this tool expects: {\"host\": \"...\", \"command\": \"...\"}" };
        const host = for (w.st.ssh_hosts) |h| {
            if (std.mem.eql(u8, h.name, args.host)) break h;
        } else {
            var names: std.ArrayList(u8) = .empty;
            for (w.st.ssh_hosts, 0..) |h, i| names.print(ru.mem(), "{s}{s}", .{ if (i > 0) ", " else "", h.name }) catch {};
            return .{ null, ru.fmt("There is no ssh host named '{s}'. The hosts: {s}.", .{ args.host, if (names.items.len > 0) names.items else "none" }) };
        };
        const target = w.targetOf(ru.mem(), host) catch
            return .{ null, ru.fmt("The host '{s}' goes through a host that is not set up (its Via, in the SSH panel).", .{host.name}) };
        const job = tools.Job.startRemote(w.job_gpa, w.io, name, w.chatRoot(ru.chat), target, in) catch |err|
            return .{ null, ru.fmt("The tool did not start: {t}", .{err}) };
        // a longer limit, asked for (a long analysis): 1 to 60 minutes
        if (args.timeout_minutes > 0) job.timeout_s = @floatFromInt(@min(args.timeout_minutes, 60) * 60);
        return .{ .{ .builtin = job }, "" };
    }

    // -----------------------------------------------------------------------
    //  Background tasks (bgtasks.zig): "bash" or "ssh" with "background"
    // -----------------------------------------------------------------------

    /// The folder of the tasks' output: beside the server's data, else a
    /// temporary one (no data folder: in-process).
    fn tasksDir(w: *Worker, a: Allocator) ![]const u8 {
        if (std.fs.path.dirname(w.ssh_known_hosts)) |d| return std.fs.path.join(a, &.{ d, "tasks" });
        const base = blk: {
            if (tools.child_environ) |e| for ([_][]const u8{ "TEMP", "TMP", "TMPDIR" }) |n| if (e.get(n)) |v| if (v.len > 0) break :blk v;
            break :blk if (@import("builtin").os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";
        };
        return std.fs.path.join(a, &.{ base, "agent-tasks" });
    }

    /// The folder of the long outputs (tools.Sink): beside the server's data,
    /// else a temporary one (no data folder: in-process).
    fn outputsDir(w: *Worker, a: Allocator) ![]const u8 {
        if (std.fs.path.dirname(w.ssh_known_hosts)) |d| return std.fs.path.join(a, &.{ d, "outputs" });
        const tasks = try w.tasksDir(a);
        return std.fs.path.join(a, &.{ std.fs.path.dirname(tasks) orelse ".", "agent-outputs" });
    }

    /// read_output: a saved output (a job: it may search a large file), or the
    /// output of a tool message, whichever chat of this workspace has it.
    fn readOutputJob(w: *Worker, ru: *Run, in: []const u8) struct { ?Job, []const u8 } {
        const a = ru.mem();
        const args = std.json.parseFromSliceLeaky(tools.ReadOutputArgs, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ null, "The input is not the JSON this tool expects." };
        const id = tools.OutputId.parse(args.id) orelse return .{ null, ru.fmt("'{s}' is not the id of an output: the note of a long output gives it.", .{args.id}) };
        const chat_id = switch (id) {
            inline else => |x| x.chat,
        };
        const ws = w.st.workspace(w.workspace);
        const owner = if (ws) |s| for (s.chats.items) |c| {
            if (c.id == chat_id) break c;
        } else null else null;
        const c = owner orelse return .{ null, ru.fmt("Output {s} is no longer kept: its chat is gone.", .{args.id}) };
        switch (id) {
            .file => {
                const job = tools.Job.start(w.job_gpa, w.io, "", "read_output", in) catch |err|
                    return .{ null, ru.fmt("The tool did not start: {t}", .{err}) };
                return .{ .{ .builtin = job }, "" };
            },
            .message => |m| {
                if (m.index >= c.messages.items.len or c.messages.items[m.index] != .tool)
                    return .{ null, ru.fmt("There is no output {s}.", .{args.id}) };
                const r = tools.readOutputText(a, c.messages.items[m.index].tool.output, args) catch
                    return .{ null, "out of memory" };
                return .{ .{ .done = r }, "" };
            },
        }
    }

    fn isBackground(a: Allocator, in: []const u8) bool {
        const B = struct { background: bool = false };
        const b = std.json.parseFromSliceLeaky(B, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return false;
        return b.background;
    }

    /// A call with "background": the task starts; the call's answer comes as
    /// soon as it began.
    fn startTask(w: *Worker, ru: *Run, t: types.Tool, in: []const u8) struct { ?Job, []const u8 } {
        const a = ru.mem();
        const A = struct { command: []const u8 = "", host: []const u8 = "", input: bool = false };
        const args = std.json.parseFromSliceLeaky(A, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ null, "The input is not the JSON this tool expects." };
        const cmd_line = std.mem.trim(u8, args.command, " \t\r\n");
        if (cmd_line.len == 0) return .{ null, "no command" };
        const c = ru.chat;
        if (c.parent != 0) return .{ null, "A subagent cannot start background tasks: run the command in the foreground, or leave it to the chat that started you." };
        var target: ?tools.SshTarget = null;
        if (std.mem.eql(u8, t.name, "ssh")) {
            const host = for (w.st.ssh_hosts) |h| {
                if (std.mem.eql(u8, h.name, args.host)) break h;
            } else return .{ null, ru.fmt("There is no ssh host named '{s}'.", .{args.host}) };
            if (host.kind == .fts) return .{ null, ru.fmt("{s} is an fts host: background tasks run here or on ssh hosts. Run it in the foreground (timeout_minutes), or start it detached yourself.", .{host.name}) };
            target = w.targetOf(a, host) catch
                return .{ null, ru.fmt("The host '{s}' goes through a host that is not set up (its Via, in the SSH panel).", .{host.name}) };
        }
        if (args.input and target != null) return .{ null, "\"input\" works for tasks here only, not on an ssh host." };
        const r = w.beginTask(a, c, cmd_line, target, .{ .input = args.input, .model = ru.model, .thinking = ru.thinking });
        if (r.err.len > 0) return .{ null, r.err };
        return .{ .{ .task_start = .{ .chat = c.id, .id = r.id } }, "" };
    }

    const TaskOpts = struct { input: bool = false, by_user: bool = false, model: u8 = 0, thinking: types.Thinking = .medium };

    /// Starts a background task of `c` (`err` says why it did not).
    fn beginTask(w: *Worker, a: Allocator, c: *Chat, cmd_line: []const u8, target: ?tools.SshTarget, o: TaskOpts) struct { id: u32 = 0, err: []const u8 = "" } {
        const cmd = std.mem.trim(u8, cmd_line, " \t\r\n");
        if (cmd.len == 0) return .{ .err = "no command" };
        if (c.runningTasks() >= max_tasks_per_chat) return .{ .err = std.fmt.allocPrint(a, "This chat has {d} background tasks running, the most it may: wait for one, or stop one with task_stop.", .{max_tasks_per_chat}) catch "too many tasks" };
        if (target == null and w.chatRoot(c).len == 0) return .{ .err = "This chat has no folder (its workspace has none, or its worktree was removed): the shell tool does not run here." };
        var id: u32 = 1;
        for (c.tasks.items) |x| id = @max(id, x.id + 1);
        var rnd: [4]u8 = undefined;
        w.io.random(&rnd);
        const dir = w.tasksDir(a) catch return .{ .err = "out of memory" };
        const name = std.fmt.allocPrint(a, "chat{d}-task{d}-{x}.log", .{ c.id, id, &rnd }) catch return .{ .err = "out of memory" };
        const file = std.fs.path.join(a, &.{ dir, name }) catch return .{ .err = "out of memory" };
        const remote = if (target != null) std.fmt.allocPrint(a, "c{d}-t{d}-{x}", .{ c.id, id, &rnd }) catch "" else "";
        const task = bg.start(w.io, .{ .chat = c.id, .id = id, .command = cmd, .root = w.chatRoot(c), .file = file, .target = target, .remote = remote, .input = o.input }) catch |err|
            return .{ .err = std.fmt.allocPrint(a, "The task did not start: {t}", .{err}) catch "The task did not start" };
        w.tasks.append(w.gpa, task) catch {};
        w.emit(.{ .task_updated = .{ .chat = c.id, .task = .{
            .id = id,
            .command = cmd,
            .host = if (target) |x| x.host.name else "",
            .started = w.wallMs(),
            .file = file,
            .remote = remote,
            .model = o.model,
            .thinking = o.thinking,
            .by_user = o.by_user,
            .input = o.input and target == null,
        } } });
        return .{ .id = id };
    }

    fn taskRuntime(w: *Worker, chat: u32, id: u32) ?*bg.Task {
        for (w.tasks.items) |t| if (t.chat == chat and t.id == id) return t;
        return null;
    }

    /// All the task wrote so far (0: the files say).
    fn taskSize(w: *Worker, chat: u32, info: types.BgTask) u64 {
        return if (w.taskRuntime(chat, info.id)) |t| t.size.load(.acquire) else info.size;
    }

    /// "task_output", "task_stop": null for another tool.
    fn taskTool(w: *Worker, ru: *Run, name: []const u8, in: []const u8) ?Job {
        const eql = std.mem.eql;
        if (eql(u8, name, "task_wait")) return w.taskWaitStart(ru, in);
        if (eql(u8, name, "task_input")) {
            const A = struct { id: u32 = 0, text: []const u8 = "", enter: bool = true, close: bool = false };
            const args = std.json.parseFromSliceLeaky(A, ru.mem(), in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
                return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
            const info = ru.chat.task(args.id) orelse return .{ .done = .{ .output = ru.fmt("This chat has no background task {d}.", .{args.id}), .failed = true } };
            if (!info.input) return .{ .done = .{ .output = ru.fmt("Task {d}'s input is not open: only a task started with \"input\": true (or by the user) takes input.", .{args.id}), .failed = true } };
            const t = w.taskRuntime(ru.chat.id, args.id) orelse return .{ .done = .{ .output = ru.fmt("Task {d} is not running: {t}.", .{ args.id, info.state }), .failed = true } };
            const text = if (args.enter) ru.fmt("{s}\n", .{args.text}) else args.text;
            t.send(text, args.close) catch |err| return .{ .done = .{ .output = switch (err) {
                error.NoInput => ru.fmt("Task {d}'s input is closed.", .{args.id}),
                error.WriteFailed => ru.fmt("Task {d} has 1 MB of input waiting already: it does not read its input.", .{args.id}),
            }, .failed = true } };
            return .{ .done = .{ .output = ru.fmt("Sent {d} bytes to task {d}{s}. task_wait or task_output shows what it does with them.", .{ text.len, args.id, if (args.close) " and closed its input" else "" }) } };
        }
        const output = eql(u8, name, "task_output");
        if (!output and !eql(u8, name, "task_stop")) return null;
        const a = ru.mem();
        const A = struct { id: u32 = 0, start: ?u64 = null, bytes: usize = 8 * 1024 };
        const args = std.json.parseFromSliceLeaky(A, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        // a check: the tasks of the chat that has the watch
        const c = if (ru.watch != 0) w.st.chat(ru.watch_chat) orelse ru.chat else ru.chat;
        if (output and args.id == 0) {
            if (c.tasks.items.len == 0) return .{ .done = .{ .output = "This chat has no background tasks." } };
            var out: std.ArrayList(u8) = .empty;
            for (c.tasks.items) |x| out.print(a, "- {s}\n", .{w.taskLine(a, c.id, x)}) catch {};
            return .{ .done = .{ .output = out.items } };
        }
        const info = c.task(args.id) orelse return .{ .done = .{ .output = ru.fmt("This chat has no background task {d} (task_output without an id lists them).", .{args.id}), .failed = true } };
        if (!output) {
            const t = w.taskRuntime(c.id, args.id) orelse return .{ .done = .{ .output = ru.fmt("Task {d} is not running: {t}.", .{ args.id, info.state }) } };
            // (what asked knows: it does not prompt anyone when it ends)
            t.quiet = true;
            t.stop();
            return .{ .done = .{ .output = ru.fmt("Stopping task {d} (`{s}`).", .{ args.id, firstLine(info.command, 200) }) } };
        }
        const max = @min(if (args.bytes > 0) args.bytes else 8 * 1024, 16 * 1024);
        const p = bg.read(a, w.io, info.file, w.taskSize(c.id, info), args.start, max) catch |err|
            return .{ .done = .{ .output = ru.fmt("Its output cannot be read: {t}", .{err}), .failed = true } };
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "{s}\nBytes {d}-{d} of {d}.", .{ w.taskLine(a, c.id, info), p.first, p.first + p.text.len, p.total }) catch {};
        if (p.gone > 0) out.print(a, " ({d} bytes before them are gone: only the start and the latest output are kept.)", .{p.gone}) catch {};
        out.print(a, "\n\n{s}", .{if (p.text.len > 0) p.text else "(no output yet)"}) catch {};
        return .{ .done = .{ .output = out.items } };
    }

    /// The longest task_wait (seconds), and its default.
    const task_wait_max_s: u32 = 1800;
    const task_wait_default_s: u32 = 300;

    /// task_wait: the job that waits, or the answer at once.
    fn taskWaitStart(w: *Worker, ru: *Run, in: []const u8) Job {
        const a = ru.mem();
        const A = struct { id: u32 = 0, match: []const u8 = "", regex: []const u8 = "", timeout_seconds: u32 = task_wait_default_s, new_only: bool = false };
        const args = std.json.parseFromSliceLeaky(A, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        const c = ru.chat;
        const info = c.task(args.id) orelse return .{ .done = .{ .output = ru.fmt("This chat has no background task {d} (task_output without an id lists them).", .{args.id}), .failed = true } };
        if (args.match.len > 0 and args.regex.len > 0) return .{ .done = .{ .output = "Give \"match\" or \"regex\", not both.", .failed = true } };
        const x = a.create(TaskWait) catch return .{ .done = .{ .output = "out of memory", .failed = true } };
        x.* = .{
            .chat = c.id,
            .id = args.id,
            .literal = args.match,
            .pattern = if (args.regex.len > 0) args.regex else args.match,
            .timeout_s = @floatFromInt(std.math.clamp(args.timeout_seconds, 1, task_wait_max_s)),
            .scanned = if (args.new_only) w.taskSize(c.id, info) else 0,
        };
        if (args.regex.len > 0) {
            if (fts.regexUnsupported(args.regex)) |why| return .{ .done = .{ .output = ru.fmt("'{s}': {s}.", .{ args.regex, why }), .failed = true } };
            // (in the run's memory: it goes with the run)
            const re = a.create(fts.Regex) catch return .{ .done = .{ .output = "out of memory", .failed = true } };
            re.* = fts.Regex.compile(a, args.regex) catch |err| return .{ .done = .{
                .output = ru.fmt("'{s}' is not a regex ({t}). The syntax is PCRE's: classes, \\d \\w \\s, [[:alpha:]], groups, lookaround, backreferences, (?i). Or \"match\" with a plain text.", .{ args.regex, err }),
                .failed = true,
            } };
            x.regex = re;
        }
        if (!x.wantsText() and info.state != .running) {
            w.markTold(c, info);
            return .{ .done = .{ .output = w.taskWaitAnswer(a, x, info, "It has ended already.", "") } };
        }
        return .{ .task_wait = x };
    }

    /// The answer of task_wait: what happened, the task's line, its latest output.
    fn taskWaitAnswer(w: *Worker, a: Allocator, x: *const TaskWait, info: types.BgTask, head: []const u8, line: []const u8) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "{s}\n{s}", .{ head, w.taskLine(a, x.chat, info) }) catch {};
        if (line.len > 0) out.print(a, "\n\nThe line: {s}", .{firstLine(line, 2000)}) catch {};
        const p = bg.read(a, w.io, info.file, w.taskSize(x.chat, info), null, 2048) catch null;
        if (p) |q| out.print(a, "\n\nIts latest output:\n{s}", .{if (q.text.len > 0) q.text else "(none)"}) catch {};
        return out.items;
    }

    /// task_wait's job: its answer once it is over (null: it waits on).
    fn pollTaskWait(w: *Worker, ru: *Run, x: *TaskWait, elapsed: f64) ?tools.Result {
        const a = ru.mem();
        const c = w.st.chat(x.chat) orelse return .{ .output = "Its chat has gone.", .failed = true };
        const info = c.task(x.id) orelse return .{ .output = ru.fmt("Task {d} is gone.", .{x.id}), .failed = true };
        const ended = info.state != .running;
        if (x.wantsText()) {
            // (up to 1 MB at a time: a chatty task is read over several ticks)
            const size = w.taskSize(x.chat, info);
            var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
            defer scratch.deinit();
            var rounds: usize = 0;
            while (x.scanned < size and (x.caught != size or ended) and rounds < 4) : (rounds += 1) {
                const max: usize = 1 << 20;
                const p = bg.read(scratch.allocator(), w.io, info.file, size, x.scanned, max) catch break;
                if (p.text.len == 0) break;
                // whole lines only, unless it ended (or a line is longer than all of it)
                var upto = p.text.len;
                if (!ended) {
                    if (std.mem.lastIndexOfScalar(u8, p.text, '\n')) |nl| {
                        upto = nl + 1;
                    } else if (p.text.len + 4 < max) upto = 0; // (its line is not finished yet)
                }
                var seen: ?[]const u8 = null;
                if (upto > 0) {
                    var lines = std.mem.splitScalar(u8, p.text[0..upto], '\n');
                    while (lines.next()) |l0| {
                        const l = std.mem.trimEnd(u8, l0, "\r");
                        if (x.matches(l)) {
                            seen = l;
                            break;
                        }
                    }
                }
                // (the last line, not finished: a prompt such as "name? " waits
                // for input without a line break; looked at, not counted read)
                const tail = std.mem.trimEnd(u8, p.text[upto..], "\r");
                if (seen == null and tail.len > 0 and p.first + p.text.len >= size and x.matches(tail)) seen = tail;
                if (seen) |l| {
                    const line = a.dupe(u8, l) catch "";
                    const head = ru.fmt("Seen in task {d}'s output: {s}", .{ x.id, x.pattern });
                    if (ended) w.markTold(c, info);
                    return .{ .output = w.taskWaitAnswer(a, x, info, head, line) };
                }
                x.scanned = p.first + upto;
                if (p.first + p.text.len >= size) x.caught = size;
                if (upto == 0) break;
            }
            if (ended and x.scanned >= size) {
                w.markTold(c, info);
                return .{ .output = w.taskWaitAnswer(a, x, info, ru.fmt("Task {d} ended without writing \"{s}\".", .{ x.id, x.pattern }), "") };
            }
        } else if (ended) {
            w.markTold(c, info);
            return .{ .output = w.taskWaitAnswer(a, x, info, ru.fmt("Task {d} ended.", .{x.id}), "") };
        }
        if (elapsed >= x.timeout_s) {
            const what = if (x.wantsText()) ru.fmt("\"{s}\" did not show up", .{x.pattern}) else "It did not end";
            return .{ .output = w.taskWaitAnswer(a, x, info, ru.fmt("{s} within {d:.0} s: task {d} runs on (task_wait again to wait longer, task_stop to stop it).", .{ what, x.timeout_s, x.id }), "") };
        }
        return null;
    }

    /// The model saw how a task ended (task_wait): no automatic message for it.
    fn markTold(w: *Worker, c: *Chat, info: types.BgTask) void {
        if (info.told or info.state == .running) return;
        var told = info;
        told.told = true;
        w.emit(.{ .task_updated = .{ .chat = c.id, .task = told } });
    }

    /// "Task 3 (`make test`, on lab1): running for 2 min"
    fn taskLine(w: *Worker, a: Allocator, chat: u32, x: types.BgTask) []const u8 {
        const end = if (x.ended > 0) x.ended else w.wallMs();
        const mins = @as(f64, @floatFromInt(end - x.started)) / 60000.0;
        const took = if (mins >= 1) std.fmt.allocPrint(a, "{d:.0} min", .{mins}) catch "" else std.fmt.allocPrint(a, "{d:.0} s", .{mins * 60}) catch "";
        const what: []const u8 = switch (x.state) {
            .running => std.fmt.allocPrint(a, "running for {s}, {d} bytes of output so far", .{ took, w.taskSize(chat, x) }) catch "",
            .done => std.fmt.allocPrint(a, "finished with exit code 0 after {s}", .{took}) catch "",
            .failed => if (x.why.len > 0) std.fmt.allocPrint(a, "failed after {s}: {s}", .{ took, x.why }) catch "" else std.fmt.allocPrint(a, "failed with exit code {d} after {s}", .{ x.exit_code, took }) catch "",
            .stopped => std.fmt.allocPrint(a, "stopped after {s}", .{took}) catch "",
            .lost => std.fmt.allocPrint(a, "lost after {s}: {s}", .{ took, x.why }) catch "",
        };
        return std.fmt.allocPrint(a, "Task {d} (`{s}`{s}{s}): {s}", .{ x.id, firstLine(x.command, 200), if (x.host.len > 0) ", on " else "", x.host, what }) catch "";
    }

    // -----------------------------------------------------------------------
    //  Watches (watch.zig): checks of a long job, from time to time
    // -----------------------------------------------------------------------

    fn setInterval(w: *Worker, y: *types.Watch, minutes: u32) void {
        y.interval = watches.minutesToSeconds(@max(minutes, 1));
        y.min_interval = @min(y.min_interval, y.interval);
        // (a shorter gap counts at once)
        if (y.state != .ended) y.next_at = @min(y.next_at, w.wallMs() + @as(i64, y.interval) * 1000);
    }

    /// The tools of a chat's model for its watches, and check_report: null for
    /// another tool.
    fn watchTool(w: *Worker, ru: *Run, name: []const u8, in: []const u8) ?Job {
        const eql = std.mem.eql;
        const a = ru.mem();
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const bad: Job = .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        if (eql(u8, name, "check_report")) {
            if (ru.watch == 0) return .{ .done = .{ .output = "Only a check of a watch reports.", .failed = true } };
            const A = struct { status: []const u8 = "", marker: []const u8 = "", summary: []const u8 = "", notes: []const u8 = "", next_check_minutes: u32 = 0, reason: []const u8 = "" };
            const r = std.json.parseFromSliceLeaky(A, a, in, opts) catch return bad;
            const status = std.meta.stringToEnum(types.WatchStatus, r.status) orelse .none;
            if (status == .none or status == .unknown) return .{ .done = .{ .output = "status must be one of ok, stuck, recovering, recovered, needs_attention, done, failed.", .failed = true } };
            ru.report = .{
                .status = status,
                .marker = watches.clip(r.marker, watches.max_marker),
                .summary = watches.clip(r.summary, watches.max_summary),
                .notes = watches.clip(r.notes, watches.max_notes),
                .next_minutes = r.next_check_minutes,
                .reason = watches.clip(r.reason, 200),
            };
            return .{ .done = .{ .output = "Recorded." } };
        }
        const is_create = eql(u8, name, "watch_create");
        const status = eql(u8, name, "watch_status");
        const update = eql(u8, name, "watch_update");
        const stop = eql(u8, name, "watch_stop");
        if (!is_create and !status and !update and !stop) return null;
        const c = ru.chat;
        if (c.parent != 0) return .{ .done = .{ .output = "Only a chat of the user's has watches.", .failed = true } };
        if (is_create) return w.watchCreate(ru, in);
        const Id = struct { id: u32 = 0 };
        const id = (std.json.parseFromSliceLeaky(Id, a, in, opts) catch return bad).id;
        if (status and id == 0) {
            if (c.watches.items.len == 0) return .{ .done = .{ .output = "This chat has no watches." } };
            var out: std.ArrayList(u8) = .empty;
            for (c.watches.items) |x| out.print(a, "- Watch {d} \"{s}\": {t}, last check {t}, {d} checks\n", .{ x.id, x.title, x.state, x.status, x.checks }) catch {};
            return .{ .done = .{ .output = out.items } };
        }
        var y = c.watch(id) orelse return .{ .done = .{ .output = ru.fmt("This chat has no watch {d} (watch_status lists them).", .{id}), .failed = true } };
        if (status) {
            const kid_cost = if (w.st.chat(y.check_chat)) |k| k.cost else 0;
            return .{ .done = .{ .output = watches.statusText(a, c, y, w.wallMs(), kid_cost) catch "out of memory" } };
        }
        if (stop) {
            if (y.state == .ended) return .{ .done = .{ .output = ru.fmt("Watch {d} has ended already.", .{id}) } };
            w.endWatch(c, y, "stopped by the agent");
            return .{ .done = .{ .output = ru.fmt("Watch {d} ended: no more checks. The job itself goes on.", .{id}) } };
        }
        const U = struct { interval_minutes: u32 = 0, min_interval_minutes: u32 = 0, pinned: ?bool = null, paused: ?bool = null, check_now: bool = false, note: []const u8 = "", brief: []const u8 = "", observe: ?[]const []const u8 = null, recover: ?[]const []const u8 = null, may_stop: ?bool = null, max_recoveries: ?u32 = null, max_checks: u32 = 0, max_hours: u32 = 0, max_cost: f64 = 0 };
        const u = std.json.parseFromSliceLeaky(U, a, in, opts) catch return bad;
        if (y.state == .ended) return .{ .done = .{ .output = ru.fmt("Watch {d} has ended: create a new one.", .{id}), .failed = true } };
        if (u.interval_minutes > 0) w.setInterval(&y, u.interval_minutes);
        if (u.min_interval_minutes > 0) y.min_interval = @min(watches.minutesToSeconds(u.min_interval_minutes), y.interval);
        if (u.pinned) |v| y.pinned = v;
        if (u.brief.len > 0) y.brief = u.brief;
        if (u.observe) |v| y.observe = v;
        if (u.recover) |v| y.recover = v;
        if (u.may_stop) |v| y.may_stop = v;
        if (u.max_recoveries) |v| y.max_recoveries = v;
        if (u.max_checks > 0) y.max_checks = u.max_checks;
        if (u.max_hours > 0) y.expires = w.wallMs() + @as(i64, u.max_hours) * 3600 * 1000;
        if (u.max_cost > 0) y.max_cost = u.max_cost;
        if (u.note.len > 0) y.notes = watches.clip(ru.fmt("{s}{s}From the user, through the chat: {s}", .{ y.notes, if (y.notes.len > 0) "\n" else "", u.note }), watches.max_notes * 2);
        if (u.paused) |v| {
            if (v) y.state = .paused else if (y.state == .paused) {
                y.state = .active;
                y.why = "";
                y.next_at = @max(y.next_at, w.wallMs());
            }
        }
        if (u.check_now) {
            y.state = .active;
            y.why = "";
            y.next_at = w.wallMs();
            y.reason = "the user asked for a check ms";
        }
        w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = y } });
        const left = @divTrunc(@max(y.next_at - w.wallMs(), 0), 60000);
        return .{ .done = .{ .output = ru.fmt("Watch {d} changed: {t}, at most every {d} min, next check in {d} min.", .{ id, y.state, y.interval / 60, left }) } };
    }

    fn watchCreate(w: *Worker, ru: *Run, in: []const u8) Job {
        const a = ru.mem();
        const c = ru.chat;
        const A = struct { title: []const u8 = "", brief: []const u8 = "", task: u32 = 0, host: []const u8 = "", observe: []const []const u8 = &.{}, recover: []const []const u8 = &.{}, may_stop: bool = false, interval_minutes: u32 = 30, min_interval_minutes: u32 = 2, pinned: bool = false, first_check_minutes: ?u32 = null, max_recoveries: u32 = 2, max_checks: u32 = 500, max_hours: u32 = 168, max_cost: f64 = 5, check_model: []const u8 = "" };
        const fail = struct {
            fn f(text: []const u8) Job {
                return .{ .done = .{ .output = text, .failed = true } };
            }
        }.f;
        const x = std.json.parseFromSliceLeaky(A, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return fail("the input is not the JSON this tool expects");
        const brief = std.mem.trim(u8, x.brief, " \t\r\n");
        if (brief.len == 0) return fail("no brief");
        if (c.activeWatches() >= watches.max_per_chat) return fail(ru.fmt("This chat has {d} watches at work, the most it may: stop one with watch_stop.", .{watches.max_per_chat}));
        if (x.task == 0 and x.observe.len == 0) return fail("Nothing to look at: give the background task it follows (task), or the commands to look with (observe).");
        var host = x.host;
        if (x.task != 0) {
            const t = c.task(x.task) orelse return fail(ru.fmt("This chat has no background task {d}.", .{x.task}));
            if (host.len > 0 and !std.mem.eql(u8, host, t.host)) return fail(ru.fmt("Task {d} runs {s}{s}, not on {s}: its watch's commands run where it does.", .{ x.task, if (t.host.len > 0) "on " else "here", t.host, host }));
            host = t.host;
        }
        if (host.len > 0) {
            for (w.st.ssh_hosts) |h| {
                if (std.mem.eql(u8, h.name, host)) break;
            } else return fail(ru.fmt("There is no ssh host named '{s}'.", .{host}));
        } else if (w.root().len == 0 and (x.observe.len > 0 or x.recover.len > 0)) return fail("This workspace has no folder: commands cannot run here. Name the host.");
        var check_model = watches.cheapModel(ru.model);
        if (x.check_model.len > 0) check_model = types.modelIndex(x.check_model) orelse return fail(ru.fmt("There is no model named '{s}'.", .{x.check_model}));
        var id: u32 = 1;
        for (c.watches.items) |k| id = @max(id, k.id + 1);
        const interval = watches.minutesToSeconds(@max(x.interval_minutes, 1));
        const ms = w.wallMs();
        const first: i64 = if (x.first_check_minutes) |m| watches.minutesToSeconds(m) else interval;
        const y: types.Watch = .{
            .id = id,
            .title = if (x.title.len > 0) watches.clip(x.title, 80) else titleFrom(a, brief, 40),
            .brief = brief,
            .task = x.task,
            .host = host,
            .observe = x.observe,
            .recover = x.recover,
            .may_stop = x.may_stop,
            .interval = interval,
            .min_interval = @min(watches.minutesToSeconds(@max(x.min_interval_minutes, 1)), interval),
            .pinned = x.pinned,
            .next_at = ms + first * 1000,
            .created = ms,
            .expires = ms + @as(i64, @max(x.max_hours, 1)) * 3600 * 1000,
            .model = ru.model,
            .check_model = check_model,
            .thinking = ru.thinking,
            .max_checks = x.max_checks,
            .max_recoveries = x.max_recoveries,
            .max_cost = if (x.max_cost > 0) x.max_cost else 5,
        };
        w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = y } });
        w.askCheckChat(c, y);
        return .{ .done = .{ .output = ru.fmt("Watch {d} created: the first check in {d} min, then at most every {d} min. The server runs them by itself and the chat shows what matters: tell the user, and do not wait or poll for it.", .{ id, @divTrunc(first, 60), interval / 60 }) } };
    }

    /// Asks the hub for the chat of the watch's checks.
    fn askCheckChat(w: *Worker, c: *Chat, x: types.Watch) void {
        for (w.watch_reqs.items) |r| if (r.chat == c.id and r.watch == x.id) return;
        const req = w.next_req;
        w.next_req += 1;
        w.watch_reqs.append(w.gpa, .{ .req = req, .chat = c.id, .watch = x.id }) catch return;
        var buf: [120]u8 = undefined;
        w.send(.{ .create_chat = .{ .req = req, .parent = c.id, .title = std.fmt.bufPrint(&buf, "watch: {s}", .{watches.clip(x.title, 100)}) catch "watch", .kind = .watch } });
    }

    /// No more checks; the check that runs is stopped.
    fn endWatch(w: *Worker, c: *Chat, x0: types.Watch, why: []const u8) void {
        var x = x0;
        if (x.state == .ended) return;
        x.state = .ended;
        x.why = why;
        x.checking = false;
        w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = x } });
        for (w.runs.items) |ru| if (ru.watch == x.id and ru.watch_chat == c.id) {
            ru.stop_requested = true;
        };
    }

    /// What is due: a check, or the end of a watch.
    fn tickWatches(w: *Worker) void {
        const ws = w.st.workspace(w.workspace) orelse return;
        const ms = w.wallMs();
        for (ws.chats.items) |c| {
            if (c.watches.items.len == 0) continue;
            var k: usize = 0;
            while (k < c.watches.items.len) : (k += 1) {
                var x = c.watches.items[k];
                if (x.state != .active or x.checking) continue;
                if (x.check_chat == 0 or w.st.chat(x.check_chat) == null) {
                    w.askCheckChat(c, x);
                    continue;
                }
                // the task it follows: stopped: there is nothing to look at;
                // ended: a check at once
                if (x.task != 0 and !x.task_end_seen) {
                    if (c.task(x.task)) |t| if (t.state != .running) {
                        x.task_end_seen = true;
                        if (t.state == .stopped) {
                            w.endWatch(c, x, "its task was stopped");
                            continue;
                        }
                        x.next_at = ms;
                        x.reason = "its task ended";
                        w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = x } });
                    };
                }
                if (ms >= x.expires) {
                    w.endWatch(c, x, "its time limit passed");
                    w.tellWatch(c, x, "Its time limit passed: no more checks.");
                    continue;
                }
                if (x.checks >= x.max_checks) {
                    w.endWatch(c, x, "its limit of checks was reached");
                    w.tellWatch(c, x, "Its limit of checks was reached: no more checks.");
                    continue;
                }
                const spent = w.st.chat(x.check_chat).?.cost;
                if (spent >= x.max_cost) {
                    x.state = .paused;
                    x.why = "its limit of dollars was reached";
                    w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = x } });
                    w.tellWatch(c, x, "Paused: its checks reached their limit of dollars. Raise max_cost to go on.");
                    continue;
                }
                if (ms >= x.next_at) w.startCheck(c, x);
            }
        }
    }

    /// A row in the chat (the model does not read it: its system prompt has
    /// the watches).
    fn tellWatch(w: *Worker, c: *Chat, x: types.Watch, text: []const u8) void {
        var buf: [1024]u8 = undefined;
        w.push(c, .{ .notice = std.fmt.bufPrint(&buf, "**Watch {d} \"{s}\":** {s}", .{ x.id, watches.clip(x.title, 80), watches.clip(text, 800) }) catch "A watch has news: see Tasks." });
    }

    fn startCheck(w: *Worker, c: *Chat, x0: types.Watch) void {
        const kid = w.st.chat(x0.check_chat) orelse return;
        if (w.runOf(kid) != null) return;
        var arena: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var x = x0;
        var records: std.ArrayList(types.WatchRecord) = .empty;
        for (c.watch_records.items) |r| if (r.watch == x.id) records.append(a, r.record) catch {};
        const ms = w.wallMs();
        var facts: watches.Check = .{ .watch = x, .now = ms, .records = records.items };
        if (x.task != 0) if (c.task(x.task)) |t| {
            facts.task_line = w.taskLine(a, c.id, t);
            if (bg.read(a, w.io, t.file, w.taskSize(c.id, t), null, watches.max_output)) |p| {
                facts.new_bytes = p.total -| x.seen_bytes;
                x.seen_bytes = p.total;
                const fresh = @min(facts.new_bytes, p.text.len);
                facts.output = p.text[p.text.len - fresh..];
                facts.skipped_bytes = facts.new_bytes - fresh;
            } else |_| {}
        };
        const text = watches.checkPrompt(a, facts) catch return;
        const deep = x.escalate or x.check_model == x.model;
        const model = if (deep) x.model else x.check_model;
        const ru = w.startRunImages(kid, text, model, if (deep) x.thinking else .low, &.{}, true) orelse return;
        ru.watch = x.id;
        ru.watch_chat = c.id;
        ru.budget = watches.check_budget;
        ru.max_calls = watches.check_max_calls;
        ru.no_compact = true;
        x.checking = true;
        x.checks += 1;
        x.escalate = false;
        x.reason = "";
        x.last_check = ms;
        w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = x } });
    }

    /// Why a check may not make this call ("": it may). Nobody is there to
    /// ask, so it is refused, not put to the user; whatever the permission
    /// mode: the lists are what the user approved for a run unattended.
    fn checkRefusal(w: *Worker, ru: *Run, t: types.Tool) []const u8 {
        const eql = std.mem.eql;
        const a = ru.mem();
        const c = w.st.chat(ru.watch_chat) orelse return "Its chat has gone.";
        var x = c.watch(ru.watch) orelse return "Its watch has gone.";
        const name = t.name;
        const reads = [_][]const u8{ "read_file", "list_dir", "grep", "glob", "task_output", "read_output", "check_report" };
        for (reads) |n| if (eql(u8, n, name)) {
            const H = struct { host: []const u8 = "" };
            const h = std.json.parseFromSliceLeaky(H, a, t.args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "the input is not the JSON this tool expects";
            if (h.host.len > 0 and !eql(u8, h.host, x.host)) return ru.fmt("A check of this watch reads only {s}{s}, not {s}.", .{ if (x.host.len > 0) "on " else "here", x.host, h.host });
            return "";
        };
        if (eql(u8, name, "task_stop")) {
            if (!x.may_stop) return "This watch may not stop its task. Report needs_attention.";
            const I = struct { id: u32 = 0 };
            const i = std.json.parseFromSliceLeaky(I, a, t.args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "the input is not the JSON this tool expects";
            if (i.id != x.task or x.task == 0) return "A check may stop only the task it follows.";
            return "";
        }
        if (!eql(u8, name, "bash") and !eql(u8, name, "ssh")) return ru.fmt("A check cannot use {s}. Report needs_attention.", .{name});
        const A = struct { command: []const u8 = "", host: []const u8 = "", background: bool = false };
        const args = std.json.parseFromSliceLeaky(A, a, t.args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "the input is not the JSON this tool expects";
        if (args.background) return "A check cannot start background tasks.";
        if (eql(u8, name, "ssh") != (x.host.len > 0)) return if (x.host.len > 0) ru.fmt("This watch's commands run with the ssh tool on {s}.", .{x.host}) else "This watch's commands run here, with the bash tool.";
        if (x.host.len > 0 and !eql(u8, args.host, x.host)) return ru.fmt("This watch's commands run on {s}, not on {s}.", .{ x.host, args.host });
        const cmd = std.mem.trim(u8, args.command, " \t\r\n");
        if (watches.commandAllowed(x.observe, cmd)) return "";
        if (!watches.commandAllowed(x.recover, cmd)) return "This command is not on the watch's lists, so it did not run. Do not try variants: report needs_attention and say what you would run and why.";
        if (ru.model != x.model) return "This is a routine check: it does not run recovery commands. Report stuck: a deeper check follows at once and decides.";
        if (x.recoveries >= x.max_recoveries) return ru.fmt("This watch has used its {d} recoveries, so it did not run. Report needs_attention or failed, as the brief says.", .{x.max_recoveries});
        if (w.runOf(c) != null) return "The chat's agent is at work ms, and may be doing something on the same job, so this did not run. Report stuck and ask for the next check in a few minutes.";
        x.recoveries += 1;
        w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = x } });
        return "";
    }

    /// A check is over: its report goes into the watch, and when the next one
    /// comes. No report: it is tried again soon, and the watch goes on.
    fn checkEnded(w: *Worker, ru: *Run, stopped: bool) void {
        if (ru.watch == 0) return;
        const c = w.st.chat(ru.watch_chat) orelse return;
        var x = c.watch(ru.watch) orelse return;
        const ms = w.wallMs();
        const a = ru.mem();
        x.checking = false;
        var rec: types.WatchRecord = .{ .at = ms, .model = ru.model, .cost = ru.prompt.cost, .marker = x.marker };
        var tell: []const u8 = "";
        const before = x.status;
        if (ru.report) |rep| {
            x.failures = 0;
            rec.status = rep.status;
            rec.summary = rep.summary;
            rec.next_why = rep.reason;
            if (rep.marker.len > 0) {
                if (!std.mem.eql(u8, rep.marker, x.marker)) {
                    x.marker = rep.marker;
                    x.marker_since = ms;
                }
                rec.marker = rep.marker;
            }
            if (rep.notes.len > 0) x.notes = rep.notes;
            x.status = rep.status;
            const cheap = ru.model != x.model;
            const task_over = x.task != 0 and if (c.task(x.task)) |t| t.state != .running else true;
            if (cheap and rep.status.trouble()) {
                // the chat's model looks at once (it may act; this one may
                // not), and what it finds is what the user is told
                x.status = before;
                x.escalate = true;
                x.next_at = ms;
                x.reason = ru.fmt("a routine check reported {t}: {s}", .{ rep.status, rep.summary });
                rec.next_why = "a deeper check follows";
            } else if (rep.status == .done or rep.status == .failed) {
                x.state = .ended;
                x.why = rep.summary;
                tell = rep.summary;
            } else if (task_over and x.observe.len == 0 and x.recover.len == 0 and x.state == .active) {
                // nothing is left that a check could look at
                x.state = .ended;
                x.why = rep.summary;
                tell = rep.summary;
            } else {
                rec.next = watches.nextSeconds(x, rep.next_minutes);
                x.next_at = ms + @as(i64, rec.next) * 1000;
                // what changed, not every check
                if (rep.status != before and !(rep.status == .ok and (before == .none or before == .unknown))) tell = rep.summary;
            }
        } else {
            x.failures += 1;
            rec.status = .unknown;
            rec.summary = if (stopped) "The check was stopped before it reported." else "The check ended without a report.";
            rec.next = @min(watches.retry_seconds, x.interval);
            x.next_at = ms + @as(i64, rec.next) * 1000;
            x.status = .unknown;
            if (x.failures == watches.failures_to_tell) tell = ru.fmt("{d} checks in a row ended without a report (see its checks' chat). It keeps trying.", .{x.failures});
        }
        // (ended meanwhile: whoever ended it knows)
        if (c.watch(ru.watch).?.state == .ended) tell = "";
        rec.notify = tell.len > 0;
        w.emit(.{ .watch_record = .{ .chat = c.id, .watch = x.id, .record = rec } });
        w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = x } });
        if (tell.len > 0) {
            const label = if (ru.report) |rep| std.fmt.allocPrint(a, "{t}: {s}", .{ rep.status, tell }) catch tell else tell;
            w.tellWatch(c, x, label);
        }
    }

    /// After a restart: a check that ran is gone (the hub closed its run): it
    /// runs again.
    fn recoverWatches(w: *Worker) void {
        const ws = w.st.workspace(w.workspace) orelse return;
        for (ws.chats.items) |c| {
            var k: usize = 0;
            while (k < c.watches.items.len) : (k += 1) {
                var x = c.watches.items[k];
                if (!x.checking) continue;
                x.checking = false;
                x.next_at = w.wallMs();
                x.reason = "the server restarted during the last check";
                w.emit(.{ .watch_updated = .{ .chat = c.id, .watch = x } });
            }
        }
    }

    /// Whether a task of the chat is followed by a watch at work: the checks
    /// deal with its end, the chat's model is not prompted.
    fn taskWatched(c: *const Chat, task: u32) bool {
        for (c.watches.items) |x| if (x.task == task and x.state == .active) return true;
        return false;
    }

    /// The automatic messages in a row at the end of the chat.
    fn autoStreak(c: *const Chat) usize {
        var n: usize = 0;
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            const m = c.messages.items[i];
            if (m != .user) continue;
            if (!m.user.auto) break;
            n += 1;
        }
        return n;
    }

    /// What ended goes into the state; the chats that are idle are told.
    fn tickTasks(w: *Worker) void {
        if (w.recover_tasks) {
            w.recover_tasks = false;
            w.recoverTasks();
            w.recoverWatches();
        }
        var i: usize = 0;
        while (i < w.tasks.items.len) {
            const t = w.tasks.items[i];
            if (!t.ended.load(.acquire)) {
                i += 1;
                continue;
            }
            _ = w.tasks.swapRemove(i);
            w.taskEnded(t);
            t.destroy();
        }
        // those of removed chats: their files go when they have stopped
        i = 0;
        while (i < w.dying_tasks.items.len) {
            const t = w.dying_tasks.items[i];
            if (!t.ended.load(.acquire)) {
                i += 1;
                continue;
            }
            _ = w.dying_tasks.swapRemove(i);
            bg.removeFiles(w.job_gpa, w.io, t.file);
            t.destroy();
        }
        const ws = w.st.workspace(w.workspace) orelse return;
        for (ws.chats.items) |c| {
            if (c.tasks.items.len > 0 and w.runOf(c) == null) w.tellChat(c);
            // the worktree's setup that ended while the agent works: read
            // at its next step (not after the run)
            if (w.runOf(c)) |ru| w.tellSetup(c, ru);
        }
        w.tellParents(ws);
        w.tickWatches();
    }

    fn taskEnded(w: *Worker, t: *bg.Task) void {
        const c = w.st.chat(t.chat) orelse return;
        var info = c.task(t.id) orelse return;
        info.state = t.state;
        info.exit_code = t.exit_code;
        info.ended = w.wallMs();
        info.size = t.size.load(.acquire);
        info.why = t.why;
        info.quiet = t.quiet or info.by_user;
        // it did not start: the call said so
        info.told = t.start_err.len > 0;
        w.emit(.{ .task_updated = .{ .chat = t.chat, .task = info } });
    }

    /// The tasks of `c` that ended and it was not told of: one message. Its
    /// model answers, unless the user turned that off or stopped them, or it
    /// has happened too often without the user saying anything.
    fn tellSetup(w: *Worker, c: *Chat, ru: *Run) void {
        const wt = c.worktree orelse return;
        if (wt.setup_task == 0) return;
        const t = c.task(wt.setup_task) orelse return;
        if (t.state == .running or t.told) return;
        var told = t;
        told.told = true;
        w.emit(.{ .task_updated = .{ .chat = c.id, .task = told } });
        const line = std.fmt.allocPrint(ru.mem(), "(automatic) The worktree's setup command ended: {s}", .{w.taskLine(ru.mem(), c.id, t)}) catch return;
        ru.inbox.append(ru.mem(), line) catch {};
    }

    fn tellChat(w: *Worker, c: *Chat) void {
        var arena: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        var first: ?types.BgTask = null;
        var all_quiet = true;
        var pending: std.ArrayList(types.BgTask) = .empty;
        for (c.tasks.items) |x| {
            if (x.state == .running or x.told) continue;
            if (first == null) first = x;
            if (!x.quiet and !taskWatched(c, x.id)) all_quiet = false;
            pending.append(a, x) catch return;
            text.print(a, "\n- {s}", .{w.taskLine(a, c.id, x)}) catch return;
        }
        const task = first orelse return;
        for (pending.items) |x| {
            var told = x;
            told.told = true;
            w.emit(.{ .task_updated = .{ .chat = c.id, .task = told } });
        }
        const over_limit = autoStreak(c) >= max_auto_prompts;
        const prompt = c.tasks_auto and !all_quiet and !over_limit;
        const note: []const u8 = if (over_limit and c.tasks_auto and !all_quiet) ru_limit_note else "";
        const line = std.fmt.allocPrint(a, "(automatic) Background task{s} ended:{s}{s}", .{ if (pending.items.len == 1) "" else "s", text.items, note }) catch return;
        if (prompt) {
            _ = w.startRunImages(c, line, task.model, task.thinking, &.{}, true);
        } else w.pushUserMsg(c, line, &.{}, true);
    }

    /// After a restart: what ran here is gone; what ran on a host is followed
    /// again.
    fn recoverTasks(w: *Worker) void {
        const ws = w.st.workspace(w.workspace) orelse return;
        var arena: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (ws.chats.items) |c| {
            for (c.tasks.items) |x| {
                if (x.state != .running or w.taskRuntime(c.id, x.id) != null) continue;
                var why: []const u8 = "the server restarted while it ran";
                if (x.remote.len > 0) {
                    const followed = blk: {
                        const host = for (w.st.ssh_hosts) |h| {
                            if (std.mem.eql(u8, h.name, x.host)) break h;
                        } else {
                            why = "its host is not set up any more";
                            break :blk false;
                        };
                        const target = w.targetOf(a, host) catch break :blk false;
                        const t = bg.start(w.io, .{ .chat = c.id, .id = x.id, .command = x.command, .file = x.file, .target = target, .remote = x.remote, .follow = true }) catch break :blk false;
                        w.tasks.append(w.gpa, t) catch {};
                        break :blk true;
                    };
                    if (followed) continue;
                }
                var lost = x;
                lost.state = .lost;
                lost.ended = w.wallMs();
                lost.why = why;
                lost.size = if (bg.read(a, w.io, x.file, 0, null, 0)) |p| p.total else |_| 0;
                w.emit(.{ .task_updated = .{ .chat = c.id, .task = lost } });
            }
        }
    }

    /// A chat goes away: its tasks stop, their files go.
    fn dropChatTasks(w: *Worker, chat: u32) void {
        if (w.st.chat(chat)) |c| for (c.tasks.items) |x| {
            if (w.taskRuntime(chat, x.id) == null) bg.removeFiles(w.job_gpa, w.io, x.file);
        };
        var i: usize = 0;
        while (i < w.tasks.items.len) {
            const t = w.tasks.items[i];
            if (t.chat != chat) {
                i += 1;
                continue;
            }
            t.stop();
            _ = w.tasks.swapRemove(i);
            w.dying_tasks.append(w.gpa, t) catch {};
        }
    }

    /// The worker exits: tasks here are killed, a host's go on there.
    pub fn closeTasks(w: *Worker) void {
        for (w.tasks.items) |t| t.abandon();
        for (w.dying_tasks.items) |t| t.abandon();
        for (w.tasks.items) |t| t.destroy();
        for (w.dying_tasks.items) |t| t.destroy();
        w.tasks.clearRetainingCapacity();
        w.dying_tasks.clearRetainingCapacity();
    }

    /// The job that runs a call; none (with why, for a real model) when it
    /// cannot run. The mock simulates the built-in tools without a folder.
    fn makeJob(w: *Worker, ru: *Run, t: types.Tool) struct { ?Job, []const u8 } {
        const folder = w.chatRoot(ru.chat);
        // a real model's arguments (JSON), or the mock's input
        const in = if (t.args.len > 0) t.args else t.input;
        if (tools.outputDir().len == 0) tools.setOutputDir(w.outputsDir(ru.mem()) catch "");
        if (std.mem.eql(u8, t.name, "read_output")) return w.readOutputJob(ru, in);
        if (std.mem.eql(u8, t.name, "folder_changes")) return .{ .{ .done = .{ .output = w.folderChanges(ru, in) } }, "" };
        if (std.mem.eql(u8, t.name, "write_file") and !hasHost(ru.mem(), in)) if (w.staleWrite(ru, in)) |why| return .{ .{ .done = .{ .output = why, .failed = true } }, "" };
        // (the watcher sees the write while the call runs: not news)
        if ((std.mem.eql(u8, t.name, "write_file") or std.mem.eql(u8, t.name, "edit_file")) and !hasHost(ru.mem(), in)) w.markToolWrite(ru, in);
        if (w.planTool(ru, t.name, in)) |job| return .{ job, "" };
        if (w.skillTool(ru, t.name, in)) |job| return .{ job, "" };
        if (w.memoryTool(ru, t.name, in)) |job| return .{ job, "" };
        if (w.toolSearch(ru, t.name, in)) |job| return .{ job, "" };
        if (w.watchTool(ru, t.name, in)) |job| return .{ job, "" };
        if (w.agentTool(ru, t.name, in)) |job| return .{ job, "" };
        if (w.taskTool(ru, t.name, in)) |job| return .{ job, "" };
        if ((std.mem.eql(u8, t.name, "bash") or std.mem.eql(u8, t.name, "ssh")) and isBackground(ru.mem(), in)) return w.startTask(ru, t, in);
        if (std.mem.eql(u8, t.name, "python")) return w.pythonJob(ru, in);
        if (tools.isRemote(t.name)) return w.sshJob(ru, t.name, in);
        // a file tool with "host": on that host
        if (tools.isFileTool(t.name) and hasHost(ru.mem(), in)) return w.sshJob(ru, t.name, in);
        if (w.mcpTargetFor(ru.chat, t.name)) |target| {
            // a real MCP server's tool ("<server>__<tool>"): the server
            // may still be starting, its tools not even known yet
            return .{ .{ .mcp_start = .{ .client = target.client, .tool = target.tool, .input = in, .server = t.name[0 .. std.mem.indexOf(u8, t.name, "__") orelse 0] } }, "" };
        }
        if (w.st.mcpTool(t.name)) |ref| {
            const srv = w.st.mcp[ref.server];
            return .{ null, ru.fmt("The MCP server '{s}' does not run here ({s}).", .{ srv.name, if (!srv.enabled) "disabled" else if (srv.status.len > 0) srv.status else "not started" }) };
        }
        if (tools.isBuiltin(t.name) and (folder.len > 0 or !tools.needsFolder(t.name))) {
            if (tools.Job.startInChat(w.job_gpa, w.io, folder, t.name, in, ru.chat.id)) |j| return .{ .{ .builtin = j }, "" } else |err| {
                log.err("tool {s} not started: {t}", .{ t.name, err });
                return .{ null, ru.fmt("The tool did not start: {t}", .{err}) };
            }
        }
        if (!ru.llm_mode) return .{ null, "" };
        return .{ null, if (tools.isBuiltin(t.name)) "This workspace has no folder: the file and shell tools do not run here." else ru.fmt("There is no tool named '{s}'.", .{t.name}) };
    }

    /// "Running read_file", "Running 3 tools" (while nothing waits for the user).
    fn execStatus(w: *Worker, ru: *Run) void {
        if (ru.phase != .llm_tools) return;
        switch (ru.execs.items.len) {
            0 => w.setStatus(ru, .running, "Running"),
            1 => w.setStatus(ru, .tool, ru.fmt("Running {s}", .{ru.chat.messages.items[ru.execs.items[0].msg].tool.name})),
            else => |n| w.setStatus(ru, .tool, ru.fmt("Running {d} tools", .{n})),
        }
    }

    /// The results of the calls that ended, into their messages.
    fn pollExecs(w: *Worker, ru: *Run) void {
        if (ru.execs.items.len == 0) return;
        const t = w.now();
        var changed = false;
        var i: usize = 0;
        while (i < ru.execs.items.len) {
            const e = ru.execs.items[i];
            var slot = e.job;
            const res = (if (slot != null) pollJobImpl(w, ru, &slot, t - e.t0) else tools.Result{
                .output = if (e.err.len > 0) e.err else "This tool is not available here.",
                .failed = true,
            }) orelse {
                // the job may have changed (an MCP server became ready)
                ru.execs.items[i].job = slot;
                w.showProgress(ru, e.msg, slot);
                i += 1;
                continue;
            };
            var tool = ru.chat.messages.items[e.msg].tool;
            tool.output = res.output;
            if (std.mem.eql(u8, tool.name, "bash") or std.mem.eql(u8, tool.name, "python")) {
                tool.output = w.bridgeFooter(ru.mem(), ru.chat.id, e.t0, tool.output);
                tool.mcp_calls = w.bridgeCounts(ru.mem(), ru.chat.id, e.t0);
            }
            tool.images = res.images;
            tool.diff = res.diff;
            tool.activates = res.activates;
            tool.memory_undo = res.memory_undo;
            tool.note = "";
            tool.status = if (res.failed) .failed else .ok;
            tool.seconds = t - e.t0;
            w.noteFileTool(ru, tool, e.msg);
            w.noteCommandEnd(ru, tool);
            w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = e.msg, .tool = tool } });
            ru.prompt.tools += 1;
            ru.last_output = res.output;
            _ = ru.execs.orderedRemove(i);
            _ = w.startToolHooks(ru, .post_tool, e.msg, &ru.post_hooks);
            changed = true;
        }
        if (!changed) return;
        if (ru.execs.items.len == 0) ru.tool += t - ru.execs_t0;
        w.execStatus(ru);
    }

    /// An MCP server's progress on a call, onto its card (when it changed).
    fn showProgress(w: *Worker, ru: *Run, msg: u32, slot: ?Job) void {
        const j = slot orelse return;
        if (j != .mcp or msg >= ru.chat.messages.items.len or ru.chat.messages.items[msg] != .tool) return;
        var buf: [160]u8 = undefined;
        const text = j.mcp.progressText(&buf);
        const tool = ru.chat.messages.items[msg].tool;
        if (text.len == 0 or std.mem.endsWith(u8, tool.note, text)) return;
        var t2 = tool;
        t2.note = ru.fmt("Progress {s}", .{text});
        w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = msg, .tool = t2 } });
    }

    /// Changes things: runs alone (the subagents run side by side).
    fn exclusive(w: *Worker, name: []const u8) bool {
        if (std.mem.eql(u8, name, "delegate_task") or std.mem.eql(u8, name, "fork_agent")) return false;
        return w.st.riskOf(name) != .read;
    }

    /// The folders of the skills: the workspace's, then the user's.
    /// The skill a `skill` call names comes from the workspace's folder (not
    /// the user's own skills).
    fn projectSkill(w: *Worker, call_input: []const u8) bool {
        var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const A = struct { name: []const u8 = "" };
        const args = std.json.parseFromSliceLeaky(A, a, call_input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return false;
        const skill = skills.find(w.findSkills(a).skills, args.name) orelse return false;
        return std.mem.eql(u8, skill.source, "project");
    }

    fn findSkills(w: *Worker, a: Allocator) skills.Found {
        const none: skills.Found = .{ .skills = &.{}, .problems = &.{} };
        return skills.discover(a, w.io, skills.rootsFor(a, w.root(), tools.child_environ)) catch none;
    }

    /// "/name ...": what the model gets of the skill of that name ("": no such
    /// skill: it is a prompt like any other, say a path).
    fn namedSkill(w: *Worker, a: Allocator, text: []const u8) []const u8 {
        if (text.len < 2 or text[0] != '/') return "";
        const end = std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
        const name = text[1..end];
        if (!skills.validName(name)) return "";
        const skill = skills.find(w.findSkills(a).skills, name) orelse return "";
        if (!skill.user) return "";
        const loaded = skills.load(a, w.io, skill, "") catch return "";
        if (loaded.failed) return loaded.text;
        return std.fmt.allocPrint(a, "(The user's prompt below names the skill {s}. Follow it.)\n\n{s}", .{ name, loaded.text }) catch "";
    }

    /// tool_search: what it finds is declared from the next request on.
    fn toolSearch(w: *Worker, ru: *Run, name: []const u8, in: []const u8) ?Job {
        if (!std.mem.eql(u8, name, "tool_search")) return null;
        const a = ru.mem();
        const A = struct { query: []const u8 = "", max_results: usize = 5 };
        const args = std.json.parseFromSliceLeaky(A, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        if (std.mem.trim(u8, args.query, " \t\r\n").len == 0) return .{ .done = .{ .output = "no query", .failed = true } };
        const max_res = @min(if (args.max_results > 0) args.max_results else 5, 10);
        const hits = llm.searchTools(a, &w.st, args.query, max_res) catch
            return .{ .done = .{ .output = "out of memory", .failed = true } };
        // Also search Personal Toolbox (global + workspace-local) via BM25 so agents discover reusable scripts.
        const gdir = toolbox.globalDir(a, null, w.memoryRoot(a)) catch "";
        const ldir = if (w.root().len > 0) toolbox.localDir(a, w.root()) catch "" else "";
        const tb_all = if (gdir.len > 0) toolbox.scan(a, w.io, gdir, ldir) catch &.{} else &.{};
        const tb_hits = if (tb_all.len > 0) toolbox.searchBm25(a, tb_all, args.query, max_res) catch &.{} else &.{};
        if (hits.len == 0 and tb_hits.len == 0) return .{ .done = .{ .output = ru.fmt("No tool matches '{s}'. Other words may: the servers and their tools are listed under \"More tools\" in your instructions.", .{args.query}) } };
        var out: std.ArrayList(u8) = .empty;
        const names = a.alloc([]const u8, hits.len) catch return .{ .done = .{ .output = "out of memory", .failed = true } };
        if (hits.len > 0) {
            out.appendSlice(a, "Loaded: you can call these from your next step.\n") catch {};
            for (hits, names) |h, *n| {
                n.* = h.name;
                out.print(a, "\n- {s}: {s}", .{ h.name, firstLine(h.description, 200) }) catch {};
            }
        }
        if (tb_hits.len > 0) {
            if (out.items.len > 0) out.appendSlice(a, "\n\n") catch {};
            out.appendSlice(a, "Personal Toolbox matches (run via `toolbox(action=\"run\", name=...)`):\n") catch {};
            for (tb_hits) |e| {
                out.print(a, "\n- {s} ({s}, {s}): {s}", .{ e.manifest.name, e.scope, e.manifest.runtime, firstLine(e.manifest.description, 200) }) catch {};
            }
        }
        return .{ .done = .{ .output = out.items, .activates = names } };
    }

    /// The skill tool.
    fn skillTool(w: *Worker, ru: *Run, name: []const u8, in: []const u8) ?Job {
        if (!std.mem.eql(u8, name, "skill")) return null;
        const a = ru.mem();
        const A = struct { name: []const u8 = "", file: []const u8 = "" };
        const args = std.json.parseFromSliceLeaky(A, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        const found = w.findSkills(a);
        const skill = skills.find(found.skills, args.name) orelse {
            var names: std.ArrayList(u8) = .empty;
            for (found.skills) |s| if (s.model) names.print(a, "{s}{s}", .{ if (names.items.len > 0) ", " else "", s.name }) catch {};
            return .{ .done = .{ .output = ru.fmt("There is no skill '{s}'. The skills: {s}.", .{ args.name, if (names.items.len > 0) names.items else "none" }), .failed = true } };
        };
        if (!skill.model) return .{ .done = .{ .output = ru.fmt("The skill {s} is only for the user to start, with /{s}.", .{ skill.name, skill.name }), .failed = true } };
        const loaded = skills.load(a, w.io, skill, args.file) catch |err|
            return .{ .done = .{ .output = ru.fmt("The skill cannot be read: {t}", .{err}), .failed = true } };
        return .{ .done = .{ .output = loaded.text, .failed = loaded.failed } };
    }

    // -----------------------------------------------------------------------
    //  Memory (memory.zig): notes across chats
    // -----------------------------------------------------------------------

    fn memoryOn(w: *Worker) bool {
        return w.st.memory_on;
    }

    /// What the worker holds that must not go into a note: the providers'
    /// keys, the search key, the ssh passwords and passphrases.
    fn knownSecrets(w: *Worker, a: Allocator) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ w.providers.anthropic.api_key, w.providers.deepseek.api_key, w.providers.openai.api_key, w.providers.gemini.api_key, tools.search_key }) |k| {
            if (k.len > 0) out.append(a, k) catch {};
        }
        for (w.ssh_secrets) |s| if (s.secret.len > 0) out.append(a, s.secret) catch {};
        return out.items;
    }

    /// Whether a save or remove of the memory tool waits for the user: only
    /// when the chat read outside content since the user's last prompt (in
    /// every permission mode: a page or a host's output may ask the model
    /// to remember something).
    fn memoryApproval(w: *Worker, c: *const Chat, args: []const u8) types.Approval {
        var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer scratch.deinit();
        const m = memoryArgs(scratch.allocator(), args) orelse return .auto;
        const move = std.mem.eql(u8, m.action, "move");
        if (!std.mem.eql(u8, m.action, "save") and !std.mem.eql(u8, m.action, "remove") and !move) return .auto;
        // a dream's changes (no one watched it), and a note leaving this
        // scope: always the user's
        if (move or w.dreamOf(c) != null) return .pending;
        return if (memoryTainted(scratch.allocator(), c)) .pending else .auto;
    }

    /// A dream's instructions, with the last dream's diary (it may be outside
    /// what the file tools reach).
    fn dreamContext(w: *Worker, a: Allocator, k: memory.DreamKind) []const u8 {
        const prompt = if (k == .observe) memory.dream_observe_prompt else memory.dream_propose_prompt;
        const dir = w.memoryDir(a, .project) catch return prompt;
        const dreams = std.fs.path.join(a, &.{ dir, "dreams" }) catch return prompt;
        const diary = memory.latestDiary(a, w.io, dreams, 6 * 1024) orelse
            return std.fmt.allocPrint(a, "{s}\n\n(This workspace has had no dream before.)", .{prompt}) catch prompt;
        return std.fmt.allocPrint(a, "{s}\n\n# The last dream's diary\n\n{s}", .{ prompt, diary }) catch prompt;
    }

    /// A memory dream's kind, while the chat works on one: the latest prompt
    /// of the user's is a dream's (a subagent: its top chat's).
    fn dreamOf(w: *Worker, c0: *const Chat) ?memory.DreamKind {
        const c = w.topChat(c0);
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.messages.items[i]) {
                .user => |u| if (!u.auto) return memory.dreamKind(u.text),
                else => {},
            }
        }
        return null;
    }

    /// The chat has read outside content since the last prompt the user
    /// typed: a page, a search, a host, an MCP server, or a subagent's answer
    /// (it may have read any of those).
    fn memoryTainted(a: Allocator, c: *const Chat) bool {
        const outside = [_][]const u8{ "web_fetch", "web_search", "fetch", "search", "ssh", "ssh_run_script", "ssh_download", "read_output", "delegate_task", "fork_agent", "message_agent", "teams", "m365" };
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.messages.items[i]) {
                .user => |u| if (!u.auto) return false,
                .tool => |t| {
                    if (t.approval == .denied or t.status == .running) continue;
                    for (outside) |n| if (std.mem.eql(u8, t.name, n)) return true;
                    // an MCP server's tool, also through a script
                    if (std.mem.indexOf(u8, t.name, "__") != null) return true;
                    if (std.mem.indexOf(u8, t.output, bridge_marker) != null) return true;
                    // an earlier chat: it may hold what a page or a host said then
                    if (std.mem.eql(u8, t.name, "memory")) {
                        if (memoryArgs(a, t.args)) |m| {
                            if (std.mem.eql(u8, m.action, "search_chats") or std.mem.eql(u8, m.action, "read_chat")) return true;
                            // another workspace's notes: written by agents that read who knows what
                            if (m.project.len > 0 or m.workspace.len > 0) return true;
                        }
                    }
                    // reading a non-user inbox item (from another agent/dream/goal/routine) taints memory saves
                    if (std.mem.eql(u8, t.name, "inbox")) {
                        if (std.mem.indexOf(u8, t.output, "From: agent") != null or
                            std.mem.indexOf(u8, t.output, "From: dream") != null or
                            std.mem.indexOf(u8, t.output, "From: routine") != null or
                            std.mem.indexOf(u8, t.output, "From: goal") != null) return true;
                    }
                    if (std.mem.eql(u8, t.name, "goal") and std.mem.indexOf(u8, t.output, "Outcome:") != null) return true;
                    // the file tools and python on a host
                    if (tools.isFileTool(t.name) or std.mem.eql(u8, t.name, "python")) {
                        if (hasHost(a, if (t.args.len > 0) t.args else t.input)) return true;
                    }
                },
                else => {},
            }
        }
        return false;
    }

    /// <data>/memory, else a temporary folder (no data folder: in-process).
    fn memoryRoot(w: *Worker, a: Allocator) []const u8 {
        if (w.memory_dir.len > 0) return w.memory_dir;
        return memory.rootIn(a, std.fs.path.dirname(w.ssh_known_hosts) orelse "") catch "";
    }

    fn memoryDir(w: *Worker, a: Allocator, scope: memory.Scope) ![]const u8 {
        return memory.scopeDir(a, w.memoryRoot(a), scope, try memory.projectKey(a, w.root(), w.workspace));
    }

    /// The chat at the top of a subagent's line (itself for a chat of the user's).
    fn topChat(w: *Worker, c0: *const Chat) *const Chat {
        var c = c0;
        for (0..16) |_| {
            if (c.parent == 0) return c;
            c = w.st.chat(c.parent) orelse return c;
        }
        return c;
    }

    /// The Memory part of the system prompt: the chat's snapshot ("": off,
    /// or a check of a watch).
    fn memoryNote(w: *Worker, ru: *Run) []const u8 {
        if (ru.watch != 0 or !w.memoryOn()) return "";
        const top = w.topChat(ru.chat);
        if (w.memory_snaps.get(top.id)) |snap| return snap;
        var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const none: memory.Found = .{ .facts = &.{}, .problems = &.{} };
        const user = memory.scan(a, w.io, w.memoryDir(a, .user) catch "") catch none;
        const proj = memory.scan(a, w.io, w.memoryDir(a, .project) catch "") catch none;
        const text = memory.index(a, user.facts, proj.facts) catch return "";
        const kept = w.gpa.dupe(u8, text) catch return "";
        w.memory_snaps.put(w.gpa, top.id, kept) catch {
            w.gpa.free(kept);
            return "";
        };
        return kept;
    }

    fn dropMemorySnap(w: *Worker, chat: u32) void {
        if (w.memory_snaps.fetchRemove(chat)) |kv| w.gpa.free(kv.value);
    }

    /// Which memory tool a request has: none for a check, only reading for a
    /// subagent. Memory off: none, unless the chat's history has calls of it
    /// (an API may refuse a call of a tool that is not declared); a call
    /// then says that memory is off.
    fn memoryToolKind(w: *Worker, ru: *Run) @FieldType(llm.ToolOptions, "memory") {
        if (ru.watch != 0) return .off;
        if (!w.memoryOn()) {
            const used = for (ru.chat.messages.items) |m| {
                if (m == .tool and std.mem.eql(u8, m.tool.name, "memory")) break true;
            } else false;
            if (!used) return .off;
        }
        if (ru.chat.parent != 0) return .read;
        // a dream that proposes (and the chat of one after it: its history
        // has the calls, an API may refuse them undeclared)
        if (w.dreamOf(ru.chat) == .propose) return .dream;
        for (ru.chat.messages.items) |m| {
            if (m == .tool and std.mem.eql(u8, m.tool.name, "propose_task")) return .dream;
        }
        return .full;
    }

    /// "/memory", "/memory reload".
    fn memoryCommand(w: *Worker, a: Allocator, c: *const Chat, reload: bool) []const u8 {
        if (!w.memoryOn()) return "**Memory is off.** The agent keeps no notes across chats. Turn it on in the Memory panel, or with `agentctl memory on`.";
        if (reload) {
            w.dropMemorySnap(w.topChat(c).id);
            return "*Memory reloaded: this chat's next request has the notes as they are now (that request misses the API's cache once).*";
        }
        var out: std.ArrayList(u8) = .empty;
        const none: memory.Found = .{ .facts = &.{}, .problems = &.{} };
        for ([_]memory.Scope{ .user, .project }) |scope| {
            const dir = w.memoryDir(a, scope) catch "";
            const found = memory.scan(a, w.io, dir) catch none;
            if (out.items.len > 0) out.append(a, '\n') catch {};
            memory.report(a, &out, if (scope == .user) "About you (every project, everyone on this server)" else "This project", dir, found) catch {};
        }
        out.appendSlice(a, "\nThis chat reads the notes as they were at its start (or its last compaction): `/memory reload` takes them again.") catch {};
        return out.items;
    }

    /// The memory tool.
    fn memoryTool(w: *Worker, ru: *Run, name: []const u8, in: []const u8) ?Job {
        if (!std.mem.eql(u8, name, "memory")) return null;
        const a = ru.mem();
        const fail = struct {
            fn f(text: []const u8) Job {
                return .{ .done = .{ .output = text, .failed = true } };
            }
        }.f;
        const args = memoryArgs(a, in) orelse return fail("the input is not the JSON this tool expects");
        if (!w.memoryOn()) return fail("Memory is off: the user turned it off.");
        const eql = std.mem.eql;
        const scope: ?memory.Scope = if (args.scope.len > 0) memory.Scope.parse(args.scope) orelse
            return fail("scope is \"user\" (about the user, every project) or \"project\" (this workspace's folder).") else null;
        // another project's notes ("all": every one's)
        const other: ?OtherProjects = if (args.project.len > 0) w.otherProjects(a, args.project) catch |err| switch (err) {
            error.NoSuchProject => return fail(ru.fmt("No project's notes are called \"{s}\". Those that have notes: {s}. project \"all\" searches every one.", .{ args.project, w.projectNames(a) })),
            else => return fail("out of memory"),
        } else null;
        if (eql(u8, args.action, "search")) {
            if (std.mem.trim(u8, args.query, " \t\r\n").len == 0) return fail("search needs a query: the words to look for.");
            var lists: std.ArrayList(memory.Listed) = .empty;
            if (other) |o| {
                if (o.all and (scope == null or scope.? == .user)) {
                    const found = memory.scan(a, w.io, w.memoryDir(a, .user) catch "") catch memory.Found{ .facts = &.{}, .problems = &.{} };
                    lists.append(a, .{ .scope = .user, .facts = found.facts }) catch {};
                }
                for (o.list) |p| {
                    const found = memory.scan(a, w.io, memory.scopeDir(a, o.root, .project, p.key) catch continue) catch continue;
                    lists.append(a, .{ .scope = .project, .facts = found.facts, .label = if (eql(u8, p.key, o.mine)) "project" else ru.fmt("project:{s}", .{p.key}) }) catch {};
                }
            } else for ([_]memory.Scope{ .user, .project }) |sc| {
                if (scope != null and scope.? != sc) continue;
                const found = memory.scan(a, w.io, w.memoryDir(a, sc) catch "") catch continue;
                lists.append(a, .{ .scope = sc, .facts = found.facts }) catch {};
            }
            return .{ .done = .{ .output = memory.search(a, lists.items, args.query) catch "out of memory" } };
        }
        // another workspace's chats: the hub has them
        if ((eql(u8, args.action, "search_chats") or eql(u8, args.action, "read_chat")) and args.workspace.len > 0) {
            const req = w.next_req;
            w.next_req += 1;
            if (eql(u8, args.action, "read_chat") and args.chat == 0) return fail("read_chat needs \"chat\": a chat's number, as search_chats gives it.");
            w.send(.{ .xquery = .{
                .req = req,
                .from_chat = ru.chat.id,
                .kind = if (eql(u8, args.action, "read_chat")) .read_chat else .search_chats,
                .chat = args.chat,
                .workspace = args.workspace,
                .query = args.query,
                .message = args.message,
            } });
            return .{ .xwait = .{ .req = req, .kind = .query } };
        }
        if (eql(u8, args.action, "search_chats") or eql(u8, args.action, "read_chat")) {
            const ws = w.st.workspace(w.workspace) orelse return fail("This workspace has no chats.");
            if (eql(u8, args.action, "read_chat")) {
                if (args.chat == 0) return fail("read_chat needs \"chat\": a chat's number, as search_chats gives it.");
                const c = for (ws.chats.items) |c| {
                    if (c.id == args.chat and c.kind != .watch) break c;
                } else return fail(ru.fmt("This workspace has no chat {d}. search_chats without a query lists the latest chats.", .{args.chat}));
                return .{ .done = .{ .output = pastchats.read(a, c, args.message) catch "out of memory" } };
            }
            if (std.mem.trim(u8, args.query, " \t\r\n,").len == 0)
                return .{ .done = .{ .output = pastchats.list(a, ws.chats.items) catch "out of memory" } };
            // (what this chat still has in its context is not news to it)
            const skip: pastchats.Skip = .{ .chat = ru.chat.id, .from = pastchats.contextStart(ru.chat) };
            return .{ .done = .{ .output = pastchats.search(a, ws.chats.items, args.query, skip) catch "out of memory" } };
        }
        if (!eql(u8, args.action, "save") and !eql(u8, args.action, "read") and !eql(u8, args.action, "remove") and !eql(u8, args.action, "move"))
            return fail("action is one of save, read, remove, move, search, search_chats, read_chat.");
        if (ru.chat.parent != 0 and !eql(u8, args.action, "read"))
            return fail("A subagent reads and searches memory, it does not change it: put what is worth keeping in your answer, and the chat that started you can save it.");
        if (!eql(u8, args.action, "read") and w.dreamOf(ru.chat) == .observe)
            return fail("This dream only observes: it changes no note. Put the change you would make in your diary (the final answer).");
        const sc = scope orelse return fail("This action needs a scope: \"user\" or \"project\".");
        if (!memory.validName(args.name)) return fail("The name must be lower case letters, digits and single hyphens, 1 to 64 of them.");
        // another project's note: read, or moved from (the same as a note here)
        const foreign: ?[]const u8 = if (other) |o| blk: {
            if (o.all or sc != .project) return fail("project names one project here (not \"all\"), with scope \"project\".");
            break :blk memory.scopeDir(a, o.root, .project, o.list[0].key) catch return fail("out of memory");
        } else null;
        if (foreign != null and eql(u8, args.action, "save")) return fail("A note is saved in this workspace's notes or the user's: another project's notes are read, or moved from.");
        if (foreign != null and eql(u8, args.action, "remove")) return fail("Another project's note is not removed from here: move it, or leave it to that workspace.");
        const dir = foreign orelse (w.memoryDir(a, sc) catch return fail("out of memory"));
        if (eql(u8, args.action, "read")) {
            const text = memory.read(a, w.io, dir, args.name) catch |err| return fail(ru.fmt("The note cannot be read: {t}", .{err}));
            const found = text orelse return fail(ru.fmt("There is no note {t}/{s}. search finds notes by words.", .{ sc, args.name }));
            // one more use (not a dream's look, nor another project's)
            if (foreign == null and w.dreamOf(ru.chat) == null) {
                var day_buf: [10]u8 = undefined;
                memory.markUsed(a, w.io, dir, args.name, memory.localDay(&day_buf, w.wallMs()));
            }
            return .{ .done = .{ .output = found } };
        }
        if (eql(u8, args.action, "move")) return w.memoryMove(ru, args, sc, dir);
        const undo_name = a.dupe(u8, args.name) catch args.name;
        const scope_name = @tagName(sc);
        if (eql(u8, args.action, "remove")) {
            const old = memory.remove(a, w.io, dir, args.name) catch |err| return fail(ru.fmt("The note was not removed: {t}", .{err}));
            const text = old orelse return fail(ru.fmt("There is no note {s}/{s}.", .{ scope_name, args.name }));
            const was = (memory.parse(a, args.name, text) catch null) orelse memory.Fact{ .name = args.name, .description = "" };
            w.memoryChanged(sc);
            return .{ .done = .{
                .output = ru.fmt("Removed {s}/{s}. It said: {s}", .{ scope_name, args.name, was.description }),
                .memory_undo = .{ .scope = scope_name, .name = undo_name, .existed = true, .description = was.description, .body = was.body, .updated = was.updated, .chat = was.chat, .after_known = true, .after_exists = false },
            } };
        }
        var day_buf: [10]u8 = undefined;
        const fact: memory.Fact = .{
            .name = args.name,
            .description = args.description,
            .body = args.body,
            .updated = a.dupe(u8, memory.localDay(&day_buf, w.wallMs())) catch "",
            .chat = ru.chat.id,
            .status = args.status,
        };
        if (memory.check(fact, w.knownSecrets(a))) |why| return fail(why);
        const saved = memory.save(a, w.io, dir, fact) catch |err| return fail(ru.fmt("The note was not saved: {t}", .{err}));
        if (saved.refused) |why| return fail(why);
        if (sc == .project) memory.noteFolder(a, w.io, dir, w.root());
        w.memoryChanged(sc);
        var undo: types.MemoryUndo = .{ .scope = scope_name, .name = undo_name, .after_known = true, .after_exists = true, .after_description = fact.description, .after_body = fact.body };
        const output = if (saved.old) |old| blk: {
            const was = (memory.parse(a, args.name, old) catch null) orelse memory.Fact{ .name = args.name, .description = "" };
            undo.existed = true;
            undo.description = was.description;
            undo.body = was.body;
            undo.updated = was.updated;
            undo.chat = was.chat;
            break :blk ru.fmt("Replaced {s}/{s}. It said before: {s}", .{ scope_name, args.name, was.description });
        } else ru.fmt("Saved {s}/{s}.", .{ scope_name, args.name });
        return .{ .done = .{ .output = output, .memory_undo = undo } };
    }

    /// A note was written: the clients' panels read the scope again.
    fn memoryChanged(w: *Worker, scope: memory.Scope) void {
        w.send(.{ .memory_changed = .{ .scope = @tagName(scope) } });
    }

    /// The project notes a memory call's "project" names: one, or every one
    /// ("all"); `mine`: this workspace's key.
    const OtherProjects = struct { root: []const u8, list: []const memory.Project, mine: []const u8, all: bool };

    fn otherProjects(w: *Worker, a: Allocator, name: []const u8) !OtherProjects {
        const mem_root = w.memoryRoot(a);
        const all_list = try memory.projects(a, w.io, mem_root);
        const my_ws = w.st.workspace(w.workspace);
        const is_master = if (my_ws) |ws| ws.master else false;
        const my_group = if (my_ws) |ws| ws.group else "default";
        var filtered: std.ArrayList(memory.Project) = .empty;
        for (all_list) |p| {
            if (is_master or w.st.groupsCanCommunicate(my_group, p.group)) try filtered.append(a, p);
        }
        const list = filtered.items;
        const mine = try memory.projectKey(a, w.root(), w.workspace);
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, name, " "), "all")) return .{ .root = mem_root, .list = list, .mine = mine, .all = true };
        // (a workspace's name: its folder's notes)
        if (my_ws) |ws| if (std.ascii.eqlIgnoreCase(ws.name, name)) {
            return .{ .root = mem_root, .list = try a.dupe(memory.Project, &.{.{ .key = mine, .folder = w.root(), .group = my_group }}), .mine = mine, .all = false };
        };
        const p = memory.findProject(list, name) orelse return error.NoSuchProject;
        return .{ .root = mem_root, .list = try a.dupe(memory.Project, &.{p}), .mine = mine, .all = false };
    }

    /// The projects that have notes, for a model that named none of them.
    fn projectNames(w: *Worker, a: Allocator) []const u8 {
        const list = memory.projects(a, w.io, w.memoryRoot(a)) catch return "(none)";
        var out: std.ArrayList(u8) = .empty;
        for (list) |p| {
            if (out.items.len > 0) out.appendSlice(a, ", ") catch {};
            out.print(a, "{s}{s}{s}{s}", .{ p.key, if (p.folder.len > 0) " (" else "", p.folder, if (p.folder.len > 0) ")" else "" }) catch {};
        }
        return if (out.items.len > 0) out.items else "(none)";
    }

    /// memory move: a note to the user scope, to this project, or to another
    /// project's notes (`to_project`); `dir`: where it is now.
    fn memoryMove(w: *Worker, ru: *Run, args: MemoryArgs, sc: memory.Scope, dir: []const u8) Job {
        const a = ru.mem();
        const fail = struct {
            fn f(text: []const u8) Job {
                return .{ .done = .{ .output = text, .failed = true } };
            }
        }.f;
        const to_sc: memory.Scope = if (args.to_scope.len > 0) memory.Scope.parse(args.to_scope) orelse
            return fail("to_scope is \"user\" or \"project\".") else .project;
        var to_label: []const u8 = @tagName(to_sc);
        const to_dir = if (args.to_project.len > 0) blk: {
            if (to_sc != .project) return fail("to_project goes with to_scope \"project\".");
            const o = w.otherProjects(a, args.to_project) catch |err| switch (err) {
                error.NoSuchProject => {
                    // a workspace's folder with no notes yet: its key
                    if (std.fs.path.isAbsolute(args.to_project)) {
                        const key = memory.projectKey(a, args.to_project, 0) catch return fail("out of memory");
                        const d = memory.scopeDir(a, w.memoryRoot(a), .project, key) catch return fail("out of memory");
                        memory.noteFolder(a, w.io, d, args.to_project);
                        to_label = ru.fmt("project:{s}", .{key});
                        break :blk d;
                    }
                    return fail(ru.fmt("No project's notes are called \"{s}\". Those that have notes: {s}. For a workspace whose folder has none yet, give its folder's full path.", .{ args.to_project, w.projectNames(a) }));
                },
                else => return fail("out of memory"),
            };
            if (o.all) return fail("to_project names one project.");
            if (!std.mem.eql(u8, o.list[0].key, o.mine)) to_label = ru.fmt("project:{s}", .{o.list[0].key});
            break :blk memory.scopeDir(a, o.root, .project, o.list[0].key) catch return fail("out of memory");
        } else w.memoryDir(a, to_sc) catch return fail("out of memory");
        if (std.mem.eql(u8, dir, to_dir) and (args.to_name.len == 0 or std.mem.eql(u8, args.to_name, args.name)))
            return fail("That is where the note is: give another to_scope, to_project or to_name.");
        const r = memory.move(a, w.io, dir, args.name, to_dir, args.to_name) catch |err| return fail(ru.fmt("The note was not moved: {t}", .{err}));
        if (r.refused) |why| return fail(why);
        w.memoryChanged(sc);
        if (to_sc != sc) w.memoryChanged(to_sc);
        const to_name = if (args.to_name.len > 0) args.to_name else args.name;
        return .{ .done = .{ .output = ru.fmt("Moved {t}/{s} to {s}/{s}. (To put it back: move it again, the other way.)", .{ sc, args.name, to_label, to_name }) } };
    }

    const MemoryArgs = struct { action: []const u8 = "", scope: []const u8 = "", name: []const u8 = "", description: []const u8 = "", body: []const u8 = "", query: []const u8 = "", chat: u32 = 0, message: usize = 0, status: []const u8 = "", project: []const u8 = "", workspace: []const u8 = "", to_scope: []const u8 = "", to_project: []const u8 = "", to_name: []const u8 = "" };

    /// The memory tool's input (some models send "" for what they do not
    /// use, or a number as a string: the same as not there, or as the number).
    fn memoryArgs(a: Allocator, in: []const u8) ?MemoryArgs {
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, in, .{ .allocate = .alloc_always }) catch return null;
        if (v != .object) return null;
        var m: MemoryArgs = .{};
        inline for (.{ "action", "scope", "name", "description", "body", "query", "status", "project", "to_scope", "to_project", "to_name" }) |key| {
            if (v.object.get(key)) |x| switch (x) {
                .string => |s| @field(m, key) = s,
                .null => {},
                else => return null,
            };
        }
        // (a workspace by its name, or its id as a number)
        if (v.object.get("workspace")) |x| switch (x) {
            .string => |s| m.workspace = std.mem.trim(u8, s, " \t\r\n"),
            .integer => |n| m.workspace = std.fmt.allocPrint(a, "{d}", .{n}) catch "",
            .null => {},
            else => return null,
        };
        inline for (.{ "chat", "message" }) |key| {
            if (v.object.get(key)) |x| switch (x) {
                .integer => |n| @field(m, key) = std.math.cast(@TypeOf(@field(m, key)), n) orelse 0,
                .float => |f| @field(m, key) = if (f >= 0 and f < 4e9) @intFromFloat(f) else 0,
                .string => |s| @field(m, key) = std.fmt.parseInt(@TypeOf(@field(m, key)), std.mem.trim(u8, s, " #"), 10) catch 0,
                else => {},
            };
        }
        return m;
    }

    /// Plan mode holds for a chat and the subagents it started.
    fn planActive(w: *Worker, c0: *const Chat) bool {
        var c = c0;
        for (0..16) |_| {
            if (c.plan_mode) return true;
            if (c.parent == 0) return false;
            c = w.st.chat(c.parent) orelse return false;
        }
        return false;
    }

    fn planNote(w: *Worker, c: *const Chat) []const u8 {
        return if (w.planActive(c)) llm.plan_section else "";
    }

    fn setPlanMode(w: *Worker, c: *Chat, on: bool) void {
        if (c.plan_mode == on) return;
        w.emit(.{ .chat_plan_mode = .{ .chat = c.id, .on = on } });
        w.push(c, .{ .notice = if (on)
            "*Plan mode is on: the agent explores and proposes a plan, and changes nothing until you approve it.*"
        else
            "*Plan mode is off.*" });
    }

    /// "todo_write", "exit_plan_mode": null for another tool.
    fn planTool(w: *Worker, ru: *Run, name: []const u8, in: []const u8) ?Job {
        const eql = std.mem.eql;
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const bad: Job = .{ .done = .{ .output = "the input is not the JSON this tool expects", .failed = true } };
        const a = ru.mem();
        if (eql(u8, name, "todo_write")) {
            const T = struct { todos: []const types.Todo = &.{} };
            const t = std.json.parseFromSliceLeaky(T, a, in, opts) catch return bad;
            if (t.todos.len > types.max_todos) return .{ .done = .{ .output = ru.fmt("At most {d} tasks: make them larger.", .{types.max_todos}), .failed = true } };
            var counts: [3]usize = .{ 0, 0, 0 };
            for (t.todos, 0..) |x, i| {
                if (std.mem.trim(u8, x.content, " \t\r\n").len == 0) return .{ .done = .{ .output = ru.fmt("Task {d} says nothing. The list did not change.", .{i + 1}), .failed = true } };
                if (x.content.len > types.max_todo_bytes) return .{ .done = .{ .output = ru.fmt("Task {d} is too long: a task is a short line. The list did not change.", .{i + 1}), .failed = true } };
                for (t.todos[0..i]) |y| if (eql(u8, x.content, y.content)) return .{ .done = .{ .output = ru.fmt("Task {d} is there twice. The list did not change.", .{i + 1}), .failed = true } };
                counts[@intFromEnum(x.status)] += 1;
            }
            w.emit(.{ .chat_todos = .{ .chat = ru.chat.id, .todos = t.todos } });
            return .{ .done = .{ .output = ru.fmt("Todo list updated: {d} pending, {d} in progress, {d} completed.", .{ counts[0], counts[1], counts[2] }) } };
        }
        if (eql(u8, name, "exit_plan_mode")) {
            const P = struct { plan: []const u8 = "" };
            const p = std.json.parseFromSliceLeaky(P, a, in, opts) catch return bad;
            if (!ru.chat.plan_mode) return .{ .done = .{ .output = "Plan mode is not on: there is nothing to leave. Go on with the work.", .failed = true } };
            if (std.mem.trim(u8, p.plan, " \t\r\n").len == 0) return .{ .done = .{ .output = "The plan is empty.", .failed = true } };
            w.setPlanMode(ru.chat, false);
            return .{ .done = .{ .output = "The user approved the plan, and plan mode is off. Carry it out now, starting with the first step." } };
        }
        return null;
    }

    /// A change that waits for the user: what it would do, worked out on the
    /// side (on a host, that takes a while). The worker goes on meanwhile.
    fn startPreview(w: *Worker, ru: *Run, t: types.Tool) void {
        w.dropPreview(ru);
        const eql = std.mem.eql;
        if (!eql(u8, t.name, "edit_file") and !eql(u8, t.name, "write_file")) return;
        const in = if (t.args.len > 0) t.args else t.input;
        const name = ru.fmt("{s}{s}", .{ tools.preview_prefix, t.name });
        var job: ?*tools.Job = null;
        if (hasHost(ru.mem(), in)) {
            const made, _ = w.sshJob(ru, name, in);
            if (made) |x| if (x == .builtin) {
                job = x.builtin;
            };
        } else if (w.chatRoot(ru.chat).len > 0) {
            job = tools.Job.start(w.job_gpa, w.io, w.chatRoot(ru.chat), name, in) catch null;
        }
        ru.preview = job;
        ru.preview_msg = @intCast(ru.msg);
    }

    /// The preview that ended goes into its message, if that still waits.
    fn pollPreview(w: *Worker, ru: *Run) void {
        const j = ru.preview orelse return;
        if (ru.phase != .approve or ru.msg != ru.preview_msg) return w.dropPreview(ru);
        if (!j.isDone()) return;
        var t = ru.chat.messages.items[ru.preview_msg].tool;
        // (what would fail: said while the user decides)
        t.diff = if (j.result.failed)
            ru.fmt("!This change would fail: {s}\n", .{std.mem.trim(u8, j.result.output, " \r\n")})
        else
            ru.mem().dupe(u8, j.result.diff) catch "";
        ru.preview = null;
        j.finish();
        w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = ru.preview_msg, .tool = t } });
    }

    fn dropPreview(w: *Worker, ru: *Run) void {
        const j = ru.preview orelse return;
        ru.preview = null;
        j.cancel();
        w.orphans.append(w.gpa, j) catch {};
    }

    /// The current step, with this failure as its output (the rest of the
    /// script stays).
    fn failStep(w: *Worker, ru: *Run, why: []const u8) []const scripts.Step {
        _ = w;
        const steps = ru.mem().dupe(scripts.Step, ru.steps) catch return ru.steps;
        if (steps[ru.step] == .tool) {
            steps[ru.step].tool.output = why;
            steps[ru.step].tool.fails = true;
            steps[ru.step].tool.seconds = 0;
        }
        return steps;
    }

    /// The call does not run; the agent stops its plan and says so.
    fn denyTool(w: *Worker, ru: *Run, feedback: []const u8) void {
        var t = curTool(ru);
        if (t.wait_seconds == 0) {
            // denied by a reply in the prompt box
            t.wait_seconds = w.now() - ru.wait_t0;
            ru.prompt.wait_seconds += t.wait_seconds;
        }
        t.approval = .denied;
        t.status = .failed;
        t.output = if (std.mem.eql(u8, t.name, "exit_plan_mode"))
            "The user did not approve this plan. Plan mode stays on: change the plan as they said, or ask them."
        else if (std.mem.eql(u8, t.name, "propose_move"))
            "The user chose to stay in Entrance instead of moving this chat. Continue helping here, or adjust the routing if they suggested another workspace."
        else
            "Denied by the user. The tool did not run.";
        t.feedback = feedback;
        w.updateTool(ru, t);
        ru.prompt.tools += 1;
        if (ru.llm_mode) {
            // the model gets the denial (and the reason) as the call's result
            ru.queue_pos += 1;
            ru.phase = .llm_tools;
            w.setStatus(ru, .running, "Running");
            return;
        }
        ru.pending_in += 30 + feedback.len / 4;
        w.closeTurn(ru);
        const say = if (feedback.len > 0)
            ru.fmt("Understood, I did not run `{s}`.\n\nYou said:\n\n> {s}\n\nI'll follow that. Tell me when you want me to continue, or adjust the plan.", .{ firstLine(t.input, 80), feedback })
        else
            ru.fmt("Understood, I did not run `{s}` and stopped here.\n\nTell me how you'd like to proceed: another approach, or allow it if it was fine.", .{firstLine(t.input, 80)});
        const steps = ru.mem().alloc(scripts.Step, 1) catch return;
        steps[0] = .{ .say = say };
        ru.steps = steps;
        ru.step = 0;
        ru.phase = .start;
        w.setStatus(ru, .running, "Running");
    }

    /// The questions are closed: the run goes on with the answers.
    fn finishAsk(w: *Worker, ru: *Run, state: types.AskState, answers: ?[]const types.Answer, reply: []const u8) void {
        const index = ru.ask_msg orelse return;
        const a = ru.chat.messages.items[index].ask;
        const wait = w.now() - ru.wait_t0;
        ru.prompt.wait_seconds += wait;
        w.emit(.{ .ask_updated = .{
            .chat = ru.chat.id,
            .index = index,
            .state = state,
            .answers = answers orelse a.answers,
            .reply = ru.mem().dupe(u8, reply) catch "",
            .wait_seconds = wait,
        } });
        ru.ask_msg = null;
        if (ru.llm_mode) {
            if (state == .cancelled) return;
            ru.prompt.tools += 1;
            ru.queue_pos += 1;
            ru.phase = .llm_tools;
            w.setStatus(ru, .running, "Running");
            return;
        }
        ru.answers_md = switch (state) {
            .answered => a.summary(ru.mem()),
            .replied_in_chat => ru.fmt("> {s}", .{reply}),
            .skipped => "*You left the choices to me: I took the recommended options.*",
            else => "",
        };
        ru.pending_in += ru.answers_md.len / 4 + 24;
        if (state == .cancelled) return;
        nextStep(ru);
        w.setStatus(ru, .running, "Running");
    }

    /// The prompt is done (or stopped): the summary, and the chat is idle.
    fn endRun(w: *Worker, ru: *Run, stopped0: bool) void {
        w.cancelForms(ru.chat.id);
        w.cancelBridge(ru.chat.id, stopped0 or ru.stop_requested);
        w.dropHooks(ru);
        const t = w.now();
        const stopped = stopped0 or ru.errored;
        if (ru.call) |call| {
            call.cancel();
            call.finish();
            ru.call = null;
            ru.llm += t - ru.phase_t0;
        }
        if (ru.execs.items.len > 0) {
            // calls still running: cancelled (their jobs killed)
            for (ru.execs.items) |e| {
                var tool = ru.chat.messages.items[e.msg].tool;
                if (tool.status != .running) continue;
                tool.status = .failed;
                tool.output = "cancelled by the user";
                tool.seconds = t - e.t0;
                w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = e.msg, .tool = tool } });
            }
            ru.tool += t - ru.execs_t0;
            w.abandonJob(ru);
            ru.execs.clearRetainingCapacity();
        }
        if (ru.llm_mode) w.failOpenCalls(ru, "Not run: the run was stopped.");
        if (stopped) {
            w.abandonJob(ru);
            if (ru.msg < ru.chat.messages.items.len) {
                switch (ru.chat.messages.items[ru.msg]) {
                    .tool => |tool0| if (tool0.status == .running) {
                        var tool = tool0;
                        tool.status = .failed;
                        tool.output = "cancelled by the user";
                        tool.seconds = if (ru.phase == .exec) t - ru.phase_t0 else 0;
                        if (tool.approval == .pending) {
                            // Stop while it waited for approval: it never ran
                            tool.approval = .denied;
                            tool.wait_seconds = t - ru.wait_t0;
                            ru.prompt.wait_seconds += tool.wait_seconds;
                        }
                        w.updateTool(ru, tool);
                    },
                    .thinking => |th| if (!th.done) {
                        // what was thought until Stop stays readable
                        w.emit(.{ .thinking_done = .{ .chat = ru.chat.id, .index = ru.msg, .seconds = th.seconds, .tokens = th.tokens } });
                        ru.think_tokens += th.tokens;
                    },
                    else => {},
                }
            }
            // what was spent until now is still counted
            switch (ru.phase) {
                .think, .gen, .stream, .ask_gen => ru.llm += t - ru.phase_t0,
                .exec => ru.tool += t - ru.phase_t0,
                .start, .wait, .approve, .llm_start, .llm_stream, .llm_tools, .hook => {},
            }
            if (ru.ask_msg != null) w.finishAsk(ru, .cancelled, null, "");
            w.closeTurn(ru);
        }
        ru.prompt.seconds = t - ru.prompt_t0;
        ru.prompt.stopped = stopped;
        w.runPush(ru, .{ .summary = ru.prompt });
        w.emit(.{ .run_status = .{ .chat = ru.chat.id, .status = .{ .prompt = ru.prompt } } });
        w.updateGlance(ru.chat, .idle);
        w.childEnded(ru, stopped);
        w.checkEnded(ru, stopped);
        // the user's messages it did not read: a run of their own (after a
        // Stop or a failure they wait, for Send now or Remove)
        if (ru.chat.queue.len > 0 and !stopped and !ru.refused and !ru.stop_requested) w.queue_now.append(w.gpa, ru.chat.id) catch {};
        // its worktree: how far it is now (the bar)
        if (ru.chat.worktree) |wt| if (wt.state != .discarded and w.wtOpOf(ru.chat.id) == null) w.refreshQuietly(ru.chat, wt);
    }

    /// Stops the chat's run (the user's Stop).
    fn stopChat(w: *Worker, c: *Chat) void {
        // the user wants this to end: nothing goes on spending for it,
        // and nothing comes back to tell it
        if (c.report_parent) w.emit(.{ .chat_report_parent = .{ .chat = c.id, .on = false } });
        if (w.st.workspace(w.workspace)) |ws| for (ws.chats.items) |kid| {
            if (kid.parent != c.id or !kid.report_parent) continue;
            w.emit(.{ .chat_report_parent = .{ .chat = kid.id, .on = false } });
            if (w.runOf(kid)) |r2| r2.stop_requested = true;
        };
        const ru = w.runOf(c) orelse return;
        // (its background tasks go on, and the user wanted quiet: they
        // do not prompt the model when they end)
        for (w.tasks.items) |t| {
            if (t.chat == c.id) t.quiet = true;
        }
        w.endRun(ru, true);
        for (w.runs.items, 0..) |r2, i| if (r2 == ru) {
            _ = w.runs.orderedRemove(i);
            break;
        };
        w.freeRun(ru);
    }

    /// A side question: the chat so far (as its run's next request would
    /// send it: the same system prompt and tools, so the cache serves it),
    /// then the question; no tools are run, nothing goes in the chat.
    fn startSide(w: *Worker, c: *Chat, question: []const u8, model0: u8) void {
        var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer scratch.deinit();
        const gpa = scratch.allocator();
        const ru_opt = w.runOf(c);
        // its run's model (the cache), else the one picked
        const mi: u8 = if (ru_opt) |ru| ru.model else if (model0 < types.models.len) model0 else 0;
        const m = types.models[mi];
        w.side_seq += 1;
        const id = w.side_seq;
        var item: types.SideAnswer = .{ .id = id, .question = question, .model = mi, .created = w.wallMs() };
        const fail = struct {
            fn f(w2: *Worker, c2: *Chat, it: *types.SideAnswer, why: []const u8) void {
                it.state = .failed;
                it.answer = why;
                w2.setSide(c2, it.*, 0);
            }
        }.f;
        if (m.provider == .mock) return fail(w, c, &item, "The mock models do not answer side questions: pick a real model.");
        const folder = w.chatRoot(c);
        const body = blk: {
            const hist = llm.history(gpa, &w.st, c) catch break :blk null;
            var msgs: std.ArrayList(anthropic.ApiMessage) = .empty;
            msgs.appendSlice(gpa, hist) catch break :blk null;
            // a call that runs now is not a call that was stopped
            for (msgs.items) |*msg| {
                const blocks = gpa.dupe(anthropic.Block, msg.blocks) catch break :blk null;
                for (blocks) |*b| if (b.* == .tool_result and std.mem.eql(u8, b.tool_result.content, llm.running_result)) {
                    b.tool_result.content = "(still running: no result yet)";
                };
                msg.blocks = blocks;
            }
            const prev_ms: i64 = prev: {
                var i = c.messages.items.len;
                while (i > 0) {
                    i -= 1;
                    switch (c.messages.items[i]) {
                        .compacted => break :prev 0,
                        .user => |u| if (u.created > 0) break :prev u.created,
                        else => {},
                    }
                }
                break :prev 0;
            };
            const stamp = if (item.created > 0) memory.formatStamp(gpa, item.created, prev_ms) catch "" else "";
            const ask: anthropic.Block = .{ .text = if (stamp.len > 0)
                std.mem.concat(gpa, u8, &.{ stamp, "\n", side_intro, question }) catch break :blk null
            else
                std.mem.concat(gpa, u8, &.{ side_intro, question }) catch break :blk null };
            if (msgs.items.len > 0 and msgs.items[msgs.items.len - 1].role == .user) {
                const last = &msgs.items[msgs.items.len - 1];
                last.blocks = std.mem.concat(gpa, anthropic.Block, &.{ last.blocks, &.{ask} }) catch break :blk null;
            } else {
                msgs.append(gpa, .{ .role = .user, .blocks = gpa.dupe(anthropic.Block, &.{ask}) catch break :blk null }) catch break :blk null;
            }
            const base = llm.systemPrompt(gpa, w.io, w.system_prompt_file, folder) catch break :blk null;
            const found_skills = w.findSkills(gpa);
            const skill_note = skills.catalog(gpa, found_skills.skills) catch "";
            const mcp_note = llm.mcpCatalog(gpa, &w.st) catch "";
            const script_note = llm.mcpScriptNote(&w.st, folder, script_bridge.active != null);
            const is_master = if (w.st.workspace(w.workspace)) |ws| ws.master else false;
            var system: []const u8 = undefined;
            var defs: []const anthropic.ToolDef = undefined;
            var level: types.Thinking = .low;
            if (ru_opt) |ru| {
                if (ru.watch_note == null) ru.watch_note = watches.chatNote(ru.mem(), ru.chat, w.wallMs()) catch "";
                system = std.mem.concat(gpa, u8, &.{ base, skill_note, mcp_note, script_note, w.memoryNote(ru), ru.watch_note.?, w.planNote(c), w.companionNote(gpa, c), w.worktreeNote(gpa, c) }) catch break :blk null;
                defs = llm.toolDefs(gpa, &w.st, folder, .{ .subagents = ru.depth < max_depth, .master = is_master, .watches = c.parent == 0, .workspaces = c.parent == 0 and ru.watch == 0, .teams = c.parent == 0 and ru.watch == 0 and w.st.teamsAllowsWorkspace(w.workspace), .journal = ru.watch == 0 and folder.len > 0, .skills = skill_note.len > 0, .memory = w.memoryToolKind(ru), .chat = c }) catch break :blk null;
                level = ru.thinking;
            } else {
                system = std.mem.concat(gpa, u8, &.{ base, skill_note, mcp_note, script_note, w.planNote(c), w.companionNote(gpa, c), w.worktreeNote(gpa, c) }) catch break :blk null;
                defs = llm.toolDefs(gpa, &w.st, folder, .{ .master = is_master, .watches = c.parent == 0, .workspaces = c.parent == 0, .teams = c.parent == 0 and w.st.teamsAllowsWorkspace(w.workspace), .skills = skill_note.len > 0, .chat = c }) catch break :blk null;
            }
            break :blk llm.buildRequest(gpa, m, .{
                .model = m.name,
                .effort = llm.effortOf(m, level),
                .level = level,
                .fallbacks = m.fallbacks,
                .system = system,
                .tools = defs,
                .messages = msgs.items,
            }) catch null;
        } orelse return fail(w, c, &item, "The request could not be built.");
        const config = w.providers.forModel(gpa, m) catch return fail(w, c, &item, "The request could not be built.");
        const call = anthropic.Call.start(w.job_gpa, w.io, config, m.api, body) catch return fail(w, c, &item, "The request could not start.");
        const s = w.job_gpa.create(Side) catch {
            call.cancel();
            call.finish();
            return;
        };
        s.* = .{ .chat = c.id, .id = id, .model = mi, .call = call, .last_event = w.now() };
        w.sides.append(w.gpa, s) catch {};
        w.setSide(c, item, 0);
    }

    /// The chat's side answers with `item` in its place (or added; the
    /// oldest go); `spent`: what is added to their total (a call that ended).
    fn setSide(w: *Worker, c: *Chat, item: types.SideAnswer, spent: f64) void {
        var list: std.ArrayList(types.SideAnswer) = .empty;
        defer list.deinit(w.job_gpa);
        var found = false;
        for (c.side) |s| {
            if (s.id == item.id) {
                found = true;
                list.append(w.job_gpa, item) catch return;
            } else list.append(w.job_gpa, s) catch return;
        }
        if (!found) list.append(w.job_gpa, item) catch return;
        const from = list.items.len -| types.max_side_answers;
        w.emit(.{ .chat_side = .{ .chat = c.id, .items = list.items[from..], .spent = c.side_cost + spent } });
    }

    /// The side questions' requests: their answers when they are done.
    fn tickSides(w: *Worker) void {
        var i: usize = 0;
        while (i < w.sides.items.len) {
            const s = w.sides.items[i];
            const done = s.call.isDone();
            const events = s.call.take();
            for (events) |ev| switch (ev) {
                .text => |x| s.text.appendSlice(w.job_gpa, x.text) catch {},
                .usage => |u| s.usage = u,
                .failed => |x| s.failure = w.gpa.dupe(u8, x.message) catch "failed",
                else => {},
            };
            w.job_gpa.free(events);
            const t = w.now();
            if (events.len > 0) s.last_event = t;
            const stale = !done and t - s.last_event > llm_idle_timeout;
            if (!done and !stale) {
                i += 1;
                continue;
            }
            if (stale) s.call.cancel();
            s.call.finish();
            _ = w.sides.orderedRemove(i);
            defer {
                s.text.deinit(w.job_gpa);
                w.job_gpa.destroy(s);
            }
            const c = w.st.chat(s.chat) orelse continue;
            for (c.side) |old| if (old.id == s.id) {
                var item = old;
                const u: types.Usage = .{ .input = s.usage.input, .cache_read = s.usage.cache_read, .cache_write = s.usage.cache_write, .output = s.usage.output };
                item.cost = types.models[s.model].callCost(u, s.usage.cost, w.wallMs()).cost;
                const text = std.mem.trim(u8, s.text.items, " \t\r\n");
                if (stale) {
                    item.state = .failed;
                    item.answer = "No answer from the API for 10 minutes.";
                } else if (s.failure.len > 0) {
                    item.state = .failed;
                    item.answer = s.failure;
                } else {
                    item.state = .done;
                    item.answer = if (text.len > 0) text else "(no answer)";
                }
                w.setSide(c, item, item.cost);
                break;
            };
        }
    }

    fn journal(w: *Worker) *journal_mod.Journal {
        if (w.jr == null) w.jr = .init(w.job_gpa);
        return &w.jr.?;
    }

    /// Where a run begins in the journal (at its first step); the folder is
    /// watched from then on.
    fn journalBegin(w: *Worker, ru: *Run) void {
        if (w.watcher == null and w.root().len > 0 and ru.watch == 0) w.watcher = watcher_mod.Watcher.start(w.job_gpa, w.io, w.root());
        if (ru.journal_start != 0) return;
        ru.journal_start = w.journal().seq + 1;
        ru.journal_seen = w.journal().seq;
    }

    /// A file tool's call ended: what it read (when), what it changed.
    fn noteFileTool(w: *Worker, ru: *Run, t: types.Tool, msg: u32) void {
        if (t.status != .ok or ru.watch != 0 or !w.inMainFolder(ru.chat)) return;
        const eql = std.mem.eql;
        const kind: ?journal_mod.Kind = if (eql(u8, t.name, "edit_file")) .edited else if (eql(u8, t.name, "write_file")) .written else if (eql(u8, t.name, "read_file")) null else return;
        const in = if (t.args.len > 0) t.args else t.input;
        const P = struct { path: []const u8 = "", host: []const u8 = "" };
        const p = std.json.parseFromSliceLeaky(P, ru.mem(), in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        if (p.path.len == 0 or p.host.len > 0) return;
        const path = journal_mod.normPath(ru.mem(), p.path);
        w.journalBegin(ru);
        const j = w.journal();
        if (kind) |k| {
            j.record(ru.chat.id, w.topOf(ru.chat), path, k, w.wallMs(), msg);
            // (the watcher sees this write too: not news twice)
            w.tool_paths.put(w.job_gpa, j.arena.allocator().dupe(u8, path) catch return, w.wallMs()) catch {};
        }
        // (its own change is not news to it)
        ru.reads.put(ru.mem(), path, j.seq) catch {};
    }

    /// A file tool is about to write: what the watcher sees of that path
    /// meanwhile, and a moment after, is the tool's own write.
    fn markToolWrite(w: *Worker, ru: *Run, in: []const u8) void {
        if (w.watcher == null) return;
        const P = struct { path: []const u8 = "" };
        const p = std.json.parseFromSliceLeaky(P, ru.mem(), in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        if (p.path.len == 0) return;
        const path = journal_mod.normPath(ru.mem(), p.path);
        const j = w.journal();
        w.tool_paths.put(w.job_gpa, j.arena.allocator().dupe(u8, path) catch return, w.wallMs()) catch {};
    }

    /// A change another work (not this chat's subagent tree) made.
    fn othersChange(w: *Worker, ru: *Run, ch: journal_mod.Change) bool {
        return ch.top != w.topOf(ru.chat);
    }

    fn chatTitle(w: *Worker, id: u32) []const u8 {
        return if (w.st.chat(id)) |c| firstLine(c.title, 60) else "(gone)";
    }

    /// "chat 5 "Fix login" edited src/a.zig", or who else did it.
    fn describeChange(w: *Worker, a: Allocator, ch: journal_mod.Change) []const u8 {
        const what = if (ch.count > 1) std.fmt.allocPrint(a, "{s} ({d} files)", .{ ch.path, ch.count }) catch ch.path else ch.path;
        return switch (ch.how) {
            .tool => std.fmt.allocPrint(a, "chat {d} \"{s}\" {t} {s}", .{ ch.chat, w.chatTitle(ch.chat), ch.kind, what }),
            .command => std.fmt.allocPrint(a, "a command of chat {d} \"{s}\" {t} {s}", .{ ch.chat, w.chatTitle(ch.chat), ch.kind, what }),
            .commands => std.fmt.allocPrint(a, "a command of {s} (they ran at the same time) {t} {s}", .{ ch.who, ch.kind, what }),
            .outside => std.fmt.allocPrint(a, "someone outside the chats (the user, an editor or another program) {t} {s}", .{ ch.kind, what }),
        } catch what;
    }

    /// A command of the run ended: what it wrote may still come for a
    /// moment (the watcher's news is put on it then).
    fn noteCommandEnd(w: *Worker, ru: *Run, t: types.Tool) void {
        if (!std.mem.eql(u8, t.name, "bash") and !std.mem.eql(u8, t.name, "python")) return;
        if (w.watcher == null) return;
        w.cmd_recent.append(w.job_gpa, .{ .chat = ru.chat.id, .until = w.wallMs() + 2000 }) catch {};
    }

    /// The chats whose commands run now (or ended a moment ago), here:
    /// calls of bash and python, and background tasks.
    fn commandChats(w: *Worker, a: Allocator) []const u32 {
        var out: std.ArrayList(u32) = .empty;
        const add = struct {
            fn f(list: *std.ArrayList(u32), al: Allocator, id: u32) void {
                if (std.mem.indexOfScalar(u32, list.items, id) == null) list.append(al, id) catch {};
            }
        }.f;
        const isCmd = struct {
            fn f(slot: ?Job) bool {
                const jb = slot orelse return false;
                if (jb != .builtin) return false;
                const j = jb.builtin;
                return j.ssh == null and (std.mem.eql(u8, j.name, "bash") or std.mem.eql(u8, j.name, "python"));
            }
        }.f;
        for (w.runs.items) |ru| {
            if (isCmd(ru.job)) add(&out, a, ru.chat.id);
            for (ru.execs.items) |e| {
                if (isCmd(e.job)) add(&out, a, ru.chat.id);
            }
        }
        for (w.tasks.items) |t| {
            if (!t.ended.load(.acquire) and t.remote.len == 0) add(&out, a, t.chat);
        }
        const t_now = w.wallMs();
        var k: usize = 0;
        while (k < w.cmd_recent.items.len) {
            const r = w.cmd_recent.items[k];
            if (r.until < t_now) {
                _ = w.cmd_recent.swapRemove(k);
                continue;
            }
            add(&out, a, r.chat);
            k += 1;
        }
        return out.items;
    }

    /// What the watcher saw since the last tick: into the journal, put on
    /// whoever ran a command then (the file tools' own writes left out;
    /// a folder's many changes at once as one entry).
    fn tickWatcher(w: *Worker) void {
        const wt = w.watcher orelse return;
        const evs = wt.take();
        defer {
            for (evs) |e| w.job_gpa.free(e.path);
            w.job_gpa.free(evs);
        }
        if (evs.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const at = w.wallMs();
        const wall = at;
        const j = w.journal();
        // who
        const cmds = w.commandChats(a);
        var base: journal_mod.Change = .{ .seq = 0, .chat = 0, .top = 0, .path = "", .kind = .changed, .at = at, .how = .outside };
        if (cmds.len == 1) {
            base.chat = cmds[0];
            base.top = if (w.st.chat(cmds[0])) |c| w.topOf(c) else cmds[0];
            base.how = .command;
        } else if (cmds.len > 1) {
            var who: std.ArrayList(u8) = .empty;
            who.appendSlice(a, "chats ") catch {};
            for (cmds, 0..) |id, i| who.print(a, "{s}{d}", .{ if (i > 0) ", " else "", id }) catch {};
            base.how = .commands;
            base.who = who.items;
        }
        // each path once (its last news), and how many under each top folder
        var last: std.StringArrayHashMapUnmanaged(journal_mod.Kind) = .empty;
        var born: std.StringArrayHashMapUnmanaged(void) = .empty;
        var lost = false;
        for (evs) |e| {
            if (e.action == .overflow) {
                lost = true;
                continue;
            }
            if (e.path.len == 0 or watcher_mod.ignored(e.path)) continue;
            if (w.tool_paths.get(e.path)) |t| if (wall - t < 3000) continue;
            const kind: journal_mod.Kind = switch (e.action) {
                .removed, .renamed_from => .deleted,
                else => .changed,
            };
            const gop = last.getOrPut(a, e.path) catch continue;
            if (!gop.found_existing) {
                const fresh = e.action == .added or e.action == .renamed_to;
                if (fresh) born.put(a, e.path, {}) catch {};
            }
            gop.value_ptr.* = kind;
        }
        // made and gone again meanwhile (a program's scratch file, as sed -i's):
        // not news
        for (born.keys()) |p| {
            if (last.get(p)) |k| if (k == .deleted) {
                _ = last.orderedRemove(p);
            };
        }
        var per_dir: std.StringArrayHashMapUnmanaged(u32) = .empty;
        for (last.keys()) |p| {
            const top = p[0 .. std.mem.indexOfScalar(u8, p, '/') orelse p.len];
            const gop = per_dir.getOrPut(a, if (top.len == p.len) "." else top) catch continue;
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
        for (last.keys(), last.values()) |p, kind| {
            const top = p[0 .. std.mem.indexOfScalar(u8, p, '/') orelse p.len];
            const dir = if (top.len == p.len) "." else top;
            const n = per_dir.get(dir) orelse 1;
            if (n > rollup_files) continue;
            var c = base;
            c.path = p;
            c.kind = kind;
            j.add(c);
        }
        for (per_dir.keys(), per_dir.values()) |dir, n| {
            if (n <= rollup_files) continue;
            var c = base;
            c.path = if (std.mem.eql(u8, dir, ".")) "*" else std.fmt.allocPrint(a, "{s}/**", .{dir}) catch dir;
            c.count = n;
            j.add(c);
        }
        if (lost) {
            var c = base;
            c.path = "(many files: the system lost count)";
            c.count = 0;
            j.add(c);
        }
    }

    /// A write_file over a file another chat changed after this run read it
    /// (or, never read, after this run began): refused, it reads it again.
    fn staleWrite(w: *Worker, ru: *Run, in: []const u8) ?[]const u8 {
        const P = struct { path: []const u8 = "" };
        const p = std.json.parseFromSliceLeaky(P, ru.mem(), in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
        if (p.path.len == 0) return null;
        if (!w.inMainFolder(ru.chat)) return null;
        const path = journal_mod.normPath(ru.mem(), p.path);
        const ch = w.journal().latestOf(path) orelse return null;
        if (!w.othersChange(ru, ch)) return null;
        w.journalBegin(ru);
        const since = ru.reads.get(path) orelse (ru.journal_start -| 1);
        if (ch.seq <= since) return null;
        const read = ru.reads.get(path) != null;
        return ru.fmt("Not written: {s} {s} ago, after you {s}. Writing the whole file would undo that change: read it again, then make your change on top of it (edit_file changes only the text you name). folder_changes shows what changed.", .{
            w.describeChange(ru.mem(), ch), agoText(ru, w.wallMs() - ch.at), if (read) "last read it" else "began",
        });
    }

    /// At each step: what other chats changed since the last one (the files
    /// this run read or changed first; the rest as a count).
    fn catchUp(w: *Worker, ru: *Run) void {
        if (!w.inMainFolder(ru.chat)) return;
        w.journalBegin(ru);
        const j = w.journal();
        if (j.seq <= ru.journal_seen) return;
        var lines: std.ArrayList(u8) = .empty;
        var others: usize = 0;
        var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
        // newest first: a file changed twice is said once
        var i = j.recent.items.len;
        while (i > 0) {
            i -= 1;
            const ch = j.recent.items[i];
            if (ch.seq <= ru.journal_seen) break;
            if (!w.othersChange(ru, ch)) continue;
            if (seen_paths.contains(ch.path)) continue;
            seen_paths.put(ru.mem(), ch.path, {}) catch {};
            if (ru.reads.get(ch.path)) |at| {
                if (ch.seq <= at) continue;
                lines.print(ru.mem(), "\n- {s} (you read it before: read it again before you change it)", .{w.describeChange(ru.mem(), ch)}) catch {};
            } else others += 1;
        }
        // (some went before this run caught up: the list was full)
        const lost = j.firstSeq() > ru.journal_seen + 1;
        ru.journal_seen = j.seq;
        if (lines.items.len == 0 and others == 0) return;
        var text: std.ArrayList(u8) = .empty;
        text.appendSlice(ru.mem(), "(automatic) Since your last step, other chats changed files in this folder:") catch return;
        text.appendSlice(ru.mem(), lines.items) catch {};
        if (others > 0) text.print(ru.mem(), "\n- {d} {s}file{s} you have not read (folder_changes lists them)", .{ others, if (lines.items.len > 0) "other " else "", if (others == 1) "" else "s" }) catch {};
        if (lost) text.appendSlice(ru.mem(), "\n(and older changes: folder_changes has the latest of each file)") catch {};
        w.pushUserMsg(ru.chat, text.items, &.{}, true);
    }

    /// The journal: what no run needs any more goes; all of it without runs.
    fn trimJournal(w: *Worker) void {
        const j = &(w.jr orelse return);
        var min: ?u64 = null;
        for (w.runs.items) |ru| {
            if (ru.journal_start == 0) continue;
            min = if (min) |m| @min(m, ru.journal_seen) else ru.journal_seen;
        }
        if (w.runs.items.len == 0) {
            j.clear();
            if (w.watcher) |wt| wt.stop();
            w.watcher = null;
            w.tool_paths.clearAndFree(w.job_gpa);
            w.cmd_recent.clearAndFree(w.job_gpa);
            return;
        }
        if (min) |m| j.trim(m);
    }

    /// folder_changes: the journal, newest first.
    fn folderChanges(w: *Worker, ru: *Run, in: []const u8) []const u8 {
        const a = ru.mem();
        const A = struct { path: []const u8 = "", chat: u32 = 0, limit: u32 = 30 };
        const args = std.json.parseFromSliceLeaky(A, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch A{};
        const path = if (args.path.len > 0) journal_mod.normPath(a, args.path) else "";
        const j = w.journal();
        const now_ms = w.wallMs();
        // the latest change of each file (kept while runs go on), newest first
        var list: std.ArrayList(journal_mod.Change) = .empty;
        var it = j.latest.valueIterator();
        while (it.next()) |ch| {
            if (path.len > 0 and !std.mem.eql(u8, ch.path, path)) continue;
            if (args.chat != 0 and ch.chat != args.chat) continue;
            list.append(a, ch.*) catch {};
        }
        if (list.items.len == 0) return if (w.watcher != null) "No changes to the folder's files while chats work here." else "No changes by the chats of this workspace while they work (with edit_file or write_file; what commands, the user or other programs change is not seen on this system).";
        std.mem.sort(journal_mod.Change, list.items, {}, struct {
            fn newer(_: void, x: journal_mod.Change, y: journal_mod.Change) bool {
                return x.seq > y.seq;
            }
        }.newer);
        const limit = @min(@max(args.limit, 1), 200);
        var out: std.ArrayList(u8) = .empty;
        for (list.items[0..@min(list.items.len, limit)]) |ch| {
            out.print(a, "{s} ago: {s}{s}\n", .{ agoText(ru, now_ms - ch.at), w.describeChange(a, ch), if (ch.chat == ru.chat.id and ch.how != .commands and ch.how != .outside) " (this chat)" else "" }) catch {};
            // with a path: the diff its call showed
            if (path.len > 0 and ch.msg != journal_mod.no_msg) if (w.st.chat(ch.chat)) |c| if (ch.msg < c.messages.items.len and c.messages.items[ch.msg] == .tool) {
                const diff = c.messages.items[ch.msg].tool.diff;
                if (diff.len > 0) out.print(a, "{s}{s}\n", .{ diff[0..@min(diff.len, 4000)], if (diff.len > 4000) "\n[... the diff goes on]" else "" }) catch {};
            };
        }
        if (list.items.len > limit) out.print(a, "({d} more files)\n", .{list.items.len - limit}) catch {};
        out.appendSlice(a, "(The latest change of each file, while chats work here.)") catch {};
        return out.items;
    }

    /// The chat a subagent tree started from.
    fn topOf(w: *Worker, c0: *const Chat) u32 {
        var c = c0;
        for (0..16) |_| {
            if (c.parent == 0) return c.id;
            c = w.st.chat(c.parent) orelse return c.id;
        }
        return c.id;
    }

    /// The other chats at work in this folder (not of this chat's own work:
    /// its subagents, the chat that started it): a line each, with the files
    /// they changed in their current run. `sig`: their ids and files (what
    /// they do changes at each step: that is not news).
    fn peersNote(w: *Worker, a: Allocator, me: *const Chat) struct { text: []const u8, sig: []const u8 } {
        const ws = w.st.workspace(w.workspace) orelse return .{ .text = "", .sig = "" };
        if (ws.root.len == 0) return .{ .text = "", .sig = "" };
        const top = w.topOf(me);
        var text: std.ArrayList(u8) = .empty;
        var sig: std.ArrayList(u8) = .empty;
        for (ws.chats.items) |c| {
            if (c.id == me.id or c.kind == .watch or !c.run.phase.busy()) continue;
            if (w.topOf(c) == top or !w.inMainFolder(c)) continue;
            text.print(a, "\n- chat {d} \"{s}\": {s}", .{ c.id, firstLine(c.title, 60), if (c.run.phase.waiting()) "waits for the user" else c.run.label }) catch {};
            sig.print(a, "{d}:", .{c.id}) catch {};
            // the files it changed since its prompt
            var start = c.messages.items.len;
            while (start > 0) {
                start -= 1;
                const m = c.messages.items[start];
                if (m == .user and !m.user.auto and !m.user.queued) break;
            }
            var files: std.ArrayList([]const u8) = .empty;
            for (c.messages.items[start..]) |m| {
                if (m != .tool) continue;
                const t = m.tool;
                if (!std.mem.eql(u8, t.name, "edit_file") and !std.mem.eql(u8, t.name, "write_file")) continue;
                if (t.status != .ok) continue;
                const P = struct { path: []const u8 = "", host: []const u8 = "" };
                const p = std.json.parseFromSliceLeaky(P, a, t.args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
                if (p.path.len == 0 or p.host.len > 0) continue;
                for (files.items) |f| {
                    if (std.mem.eql(u8, f, p.path)) break;
                } else files.append(a, p.path) catch {};
            }
            if (files.items.len > 0) {
                text.appendSlice(a, "; it changed ") catch {};
                for (files.items[0..@min(files.items.len, 10)], 0..) |f, i| {
                    text.print(a, "{s}{s}", .{ if (i > 0) ", " else "", f }) catch {};
                    sig.print(a, "{s},", .{f}) catch {};
                }
                if (files.items.len > 10) text.print(a, " and {d} more", .{files.items.len - 10}) catch {};
            }
            sig.append(a, ';') catch {};
        }
        return .{ .text = text.items, .sig = sig.items };
    }

    // -----------------------------------------------------------------------
    //  A chat's own git worktree (worktree.zig)
    // -----------------------------------------------------------------------

    /// The worktree its tools work in: its own, or the chat's that started it.
    fn worktreeOf(w: *Worker, c0: *const Chat) ?types.Worktree {
        var c = c0;
        for (0..16) |_| {
            if (c.worktree) |wt| return wt;
            if (c.parent == 0) return null;
            c = w.st.chat(c.parent) orelse return null;
        }
        return null;
    }

    /// Where a chat's tools work: its worktree's folder (none once removed),
    /// else the workspace's.
    fn chatRoot(w: *Worker, c: *const Chat) []const u8 {
        if (w.worktreeOf(c)) |wt| return if (wt.state == .discarded) "" else wt.folder;
        return w.root();
    }

    /// It works in the workspace's folder (shared with the other chats).
    fn inMainFolder(w: *Worker, c: *const Chat) bool {
        return w.worktreeOf(c) == null;
    }

    /// The reply's text (a command that fails says why).
    fn replyText(w: *Worker, text: []const u8) void {
        const t = w.reply_gpa.dupe(u8, text) catch text;
        w.reply_piece = .{ .text = t, .first = 0, .total = t.len };
    }

    fn refuse(w: *Worker, why: []const u8) CommandError {
        w.replyText(why);
        return error.Refused;
    }

    fn worktreeCreate(w: *Worker, c: *Chat, then_prompt: []const u8, model: u8) CommandError!void {
        w.worktreeCreateFor(c) catch |err| {
            // (a task the user allowed: it runs in the main folder then)
            if (then_prompt.len > 0) {
                w.push(c, .{ .notice = "*No worktree could be made for this chat: it works in the workspace's folder.*" });
                _ = w.startRunImages(c, then_prompt, model, .medium, &.{}, false);
            }
            return err;
        };
        if (then_prompt.len == 0) return;
        const op = w.wtOpOf(c.id) orelse return;
        const a = op.arena.allocator();
        op.then_prompt = a.dupe(u8, then_prompt) catch "";
        op.then_model = model;
    }

    fn worktreeCreateFor(w: *Worker, c: *Chat) CommandError!void {
        if (c.parent != 0 or c.kind != .normal) return w.refuse("Only a chat of the user's gets a worktree (its subagents work in it).");
        if (c.worktree != null) return w.refuse("This chat has a worktree already.");
        if (w.runOf(c) != null) return w.refuse("The chat's agent is at work: a worktree is made before it starts.");
        if (w.root().len == 0) return w.refuse("This workspace has no folder.");
        if (w.wtOpOf(c.id) != null) return w.refuse("A worktree action of this chat is under way.");
        // its changes so far are in the main folder: they would not follow
        for (c.messages.items) |m| {
            if (m != .tool) continue;
            const n = m.tool.name;
            if (std.mem.eql(u8, n, "edit_file") or std.mem.eql(u8, n, "write_file") or std.mem.eql(u8, n, "bash") or std.mem.eql(u8, n, "python")) return w.refuse("This chat ran tools in the main folder already (its changes would not follow): start a new chat in a worktree.");
        }
        const op = try w.newWtOp(c, null);
        const a = op.arena.allocator();
        op.root = try a.dupe(u8, w.root());
        op.title = try a.dupe(u8, c.title);
        op.dest = try std.fs.path.join(a, &.{ w.dataDir(a) catch return w.refuse("No data folder."), "worktrees", try std.fmt.allocPrint(a, "ws{d}", .{w.workspace}), w.worktreeDirName(a, c.id) });
        try w.startWtOp(op);
    }

    fn worktreeAction(w: *Worker, c: *Chat, action: types.WorktreeAction) CommandError!void {
        const wt = c.worktree orelse return w.refuse("This chat has no worktree.");
        if (wt.state == .discarded) return w.refuse("This chat's worktree was removed.");
        if (w.wtOpOf(c.id) != null) return w.refuse("A worktree action of this chat is under way.");
        switch (action) {
            .refresh, .diff => {},
            .update, .bring => if (w.runOf(c) != null) return w.refuse("The chat's agent is at work: wait, or Stop it, then try again."),
            .merge, .pr => if (w.runOf(c) != null) return w.refuse("The chat's agent is at work: wait for it."),
            .discard => {
                if (w.runOf(c) != null) return w.refuse("The chat's agent is at work: Stop it first.");
                // its interpreters and MCP servers there go first (they hold the folder)
                var buf: [32]u8 = undefined;
                tools.closeKernelsOf(w.io, std.fmt.bufPrint(&buf, "chat{d}", .{c.id}) catch "");
                w.stopWtMcp(c.id);
            },
        }
        const op = try w.newWtOp(c, action);
        op.wt = try copyWorktree(op.arena.allocator(), wt);
        try w.startWtOp(op);
    }

    /// The chat's git work under way (a quiet refresh is waited for first:
    /// it takes a moment, and two at once would fight for git's index).
    fn wtOpOf(w: *Worker, chat: u32) ?*WtOp {
        for (w.wt_ops.items) |op| if (op.chat == chat) {
            if (!op.quiet) return op;
            w.awaitWtOp(op);
            return null;
        };
        return null;
    }

    /// Waits for `op`, and does what it ends with.
    fn awaitWtOp(w: *Worker, op: *WtOp) void {
        op.future.await(w.io);
        for (w.wt_ops.items, 0..) |o, k| if (o == op) {
            _ = w.wt_ops.orderedRemove(k);
            break;
        };
        w.finishWtOp(op);
        op.arena.deinit();
        w.job_gpa.destroy(op);
    }

    fn newWtOp(w: *Worker, c: *Chat, action: ?types.WorktreeAction) !*WtOp {
        const op = try w.job_gpa.create(WtOp);
        op.* = .{ .arena = .init(w.job_gpa), .chat = c.id, .client = w.cur_client, .req = w.cur_req, .action = action, .env = tools.child_environ };
        return op;
    }

    /// On a task of its own; the command's reply waits for it.
    fn startWtOp(w: *Worker, op: *WtOp) CommandError!void {
        op.future = w.io.concurrent(runWtOp, .{ op, w.io }) catch {
            op.arena.deinit();
            w.job_gpa.destroy(op);
            return w.refuse("The git work could not start.");
        };
        w.wt_ops.append(w.gpa, op) catch {};
        w.reply_deferred = true;
    }

    /// The git work that ended: the chat's bar, its notices, the reply.
    fn tickWtOps(w: *Worker) void {
        var i: usize = 0;
        while (i < w.wt_ops.items.len) {
            const op = w.wt_ops.items[i];
            if (!op.done.load(.acquire)) {
                i += 1;
                continue;
            }
            op.future.await(w.io);
            _ = w.wt_ops.orderedRemove(i);
            defer {
                op.arena.deinit();
                w.job_gpa.destroy(op);
            }
            w.finishWtOp(op);
        }
    }

    fn finishWtOp(w: *Worker, op: *WtOp) void {
        const a = op.arena.allocator();
        if (op.drop) {
            log.info("chat {d} deleted: its worktree {s}: {s}", .{ op.chat, op.wt.path, op.text });
            return;
        }
        var ok = op.ok;
        var text = op.text;
        if (w.st.chat(op.chat)) |c| {
            const action = op.action orelse {
                // made
                if (op.made) |made| {
                    var wt = made;
                    var note: std.ArrayList(u8) = .empty;
                    note.print(a, "Made from {s}", .{wt.base}) catch {};
                    if (wt.copied.len > 0) note.print(a, "; copied in: {s}", .{std.mem.join(a, ", ", wt.copied) catch ""}) catch {};
                    if (wt.setup.len > 0) note.print(a, "; setup: {s}", .{wt.setup}) catch {};
                    note.append(a, '.') catch {};
                    wt.note = note.items;
                    w.emit(.{ .chat_worktree = .{ .chat = c.id, .wt = wt } });
                    const left = if (wt.main_dirty > 0) std.fmt.allocPrint(a, " The main checkout has {d} file(s) changed and not committed: they are not here (Bring my changes applies them here).", .{wt.main_dirty}) catch "" else "";
                    w.push(c, .{ .notice = std.fmt.allocPrint(a, "*This chat works in its own git worktree, on branch `{s}` (made from `{s}` at its last commit). Folder: `{s}`.{s}*", .{ wt.branch, wt.base, wt.folder, left }) catch "*This chat works in its own git worktree.*" });
                    if (wt.setup.len > 0) w.startSetupTask(c, wt);
                    text = wt.folder;
                }
                w.sendWtReply(op, ok, text);
                // a task the user allowed: its agent starts (in the main
                // folder if the worktree could not be made)
                if (op.then_prompt.len > 0 and w.runOf(c) == null) {
                    if (op.made == null) w.push(c, .{ .notice = std.fmt.allocPrint(a, "*No worktree could be made for this chat ({s}): it works in the workspace's folder.*", .{op.text}) catch "*No worktree could be made: this chat works in the workspace's folder.*" });
                    _ = w.startRunImages(c, op.then_prompt, op.then_model, .medium, &.{}, false);
                }
                return;
            };
            const base = c.worktree orelse op.wt;
            var cur_wt = op.refreshed orelse base;
            cur_wt.state = base.state;
            cur_wt.brought = base.brought;
            cur_wt.pr_url = base.pr_url;
            cur_wt.setup = base.setup;
            if (text.len > 0) cur_wt.note = text;
            switch (action) {
                .refresh => {},
                .diff => {
                    w.sendWtReply(op, ok, text);
                    return;
                },
                .update => if (op.conflicts.len > 0) {
                    // its agent resolves them, in its worktree
                    const model: u8 = if (c.last_turn) |t| t.model else 0;
                    if (std.fmt.allocPrint(w.gpa, "(automatic) The user merged `{s}` into your branch to bring it up to date, and git stopped on conflicts in:\n{s}\n\nResolve them in these files (keep what both sides meant; read both versions), then `git add` them and `git commit --no-edit` to finish the merge. Say what you decided.", .{ base.base, op.conflicts })) |prompt| {
                        _ = w.startRunImages(c, prompt, model, .medium, &.{}, true);
                    } else |_| {}
                    ok = true;
                },
                .merge => if (ok) {
                    cur_wt.state = .merged;
                    w.push(c, .{ .notice = std.fmt.allocPrint(a, "*{s}*", .{text}) catch "*Merged.*" });
                },
                .discard => if (ok) {
                    cur_wt = base;
                    cur_wt.state = .discarded;
                    cur_wt.note = text;
                    cur_wt.ahead = 0;
                    cur_wt.behind = 0;
                    cur_wt.dirty = 0;
                    w.push(c, .{ .notice = std.fmt.allocPrint(a, "*{s} This chat has no folder cur_wt.*", .{text}) catch "*The worktree was removed.*" });
                },
                .bring => if (ok) {
                    cur_wt.brought = true;
                    w.push(c, .{ .notice = std.fmt.allocPrint(a, "*{s}*", .{text}) catch "*Brought in.*" });
                },
                .pr => if (ok) {
                    if (op.url.len > 0) cur_wt.pr_url = op.url;
                    w.push(c, .{ .notice = std.fmt.allocPrint(a, "*{s}*", .{text}) catch "*Pushed.*" });
                },
            }
            w.emit(.{ .chat_worktree = .{ .chat = c.id, .wt = cur_wt } });
        }
        w.sendWtReply(op, ok, text);
    }

    fn sendWtReply(w: *Worker, op: *WtOp, ok: bool, text: []const u8) void {
        if (op.quiet) return;
        w.send(.{ .reply = .{ .client = op.client, .reply = .{ .id = op.req, .ok = ok, .err = if (ok) "" else "Refused", .output = text } } });
    }

    /// The bar's counts again, with no reply (a run ended: maybe in the
    /// middle of another command, whose reply is not to wait).
    fn refreshQuietly(w: *Worker, c: *Chat, wt: types.Worktree) void {
        const op = w.newWtOp(c, .refresh) catch return;
        op.quiet = true;
        op.wt = copyWorktree(op.arena.allocator(), wt) catch {
            op.arena.deinit();
            w.job_gpa.destroy(op);
            return;
        };
        op.future = w.io.concurrent(runWtOp, .{ op, w.io }) catch {
            op.arena.deinit();
            w.job_gpa.destroy(op);
            return;
        };
        w.wt_ops.append(w.gpa, op) catch {};
    }

    /// The repository's setup command (.agents/worktree.json), in the new
    /// worktree: a background task of the chat, quiet (the agent is not
    /// prompted when it ends; its system prompt says where it is).
    fn startSetupTask(w: *Worker, c: *Chat, wt: types.Worktree) void {
        var arena: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var id: u32 = 1;
        for (c.tasks.items) |x| id = @max(id, x.id + 1);
        var rnd: [4]u8 = undefined;
        w.io.random(&rnd);
        const dir = w.tasksDir(a) catch return;
        const file = std.fs.path.join(a, &.{ dir, std.fmt.allocPrint(a, "chat{d}-task{d}-{x}.log", .{ c.id, id, &rnd }) catch return }) catch return;
        const task = bg.start(w.io, .{ .chat = c.id, .id = id, .command = wt.setup, .root = wt.folder, .file = file }) catch |err| {
            w.push(c, .{ .notice = std.fmt.allocPrint(a, "*The worktree's setup command did not start: {t}*", .{err}) catch "*The setup command did not start.*" });
            return;
        };
        task.quiet = true;
        w.tasks.append(w.gpa, task) catch {};
        w.emit(.{ .task_updated = .{ .chat = c.id, .task = .{
            .id = id,
            .command = wt.setup,
            .started = w.wallMs(),
            .file = file,
            .model = if (c.last_turn) |t| t.model else 0,
            .quiet = true,
        } } });
        if (c.worktree) |now_wt| {
            var x = now_wt;
            x.setup_task = id;
            w.emit(.{ .chat_worktree = .{ .chat = c.id, .wt = x } });
        }
    }

    /// A chat that goes: its work not committed is saved on its branch (or
    /// stashed), then its worktree goes; the branch stays (git branch -D
    /// removes it).
    fn dropWorktree(w: *Worker, c: *const Chat) void {
        const wt = c.worktree orelse return;
        if (wt.state == .discarded) return;
        // its interpreters and MCP servers there go first (they hold the folder)
        var buf: [32]u8 = undefined;
        tools.closeKernelsOf(w.io, std.fmt.bufPrint(&buf, "chat{d}", .{c.id}) catch "");
        w.stopWtMcp(c.id);
        // (on a task of its own: a commit hook may take a while)
        const op = w.job_gpa.create(WtOp) catch return;
        op.* = .{ .arena = .init(w.job_gpa), .chat = c.id, .client = 0, .req = 0, .action = null, .env = tools.child_environ, .quiet = true, .drop = true };
        op.wt = copyWorktree(op.arena.allocator(), wt) catch {
            op.arena.deinit();
            w.job_gpa.destroy(op);
            return;
        };
        op.future = w.io.concurrent(runWtOp, .{ op, w.io }) catch {
            op.arena.deinit();
            w.job_gpa.destroy(op);
            return;
        };
        w.wt_ops.append(w.gpa, op) catch {};
    }

    /// Where the worktree's setup command is, for the system prompt: still
    /// running (wait for it), done, or failed (say so).
    fn setupNote(w: *Worker, gpa: Allocator, c: *const Chat, wt: types.Worktree) []const u8 {
        if (wt.setup.len == 0) return "";
        const own = w.worktreeChat(c) orelse return "";
        const owner = w.st.chat(own.chat) orelse return "";
        const t = owner.task(wt.setup_task) orelse return std.fmt.allocPrint(gpa, " The repository's setup command (`{s}`) was to run in it when it was made.", .{wt.setup}) catch "";
        const where = if (owner.id == c.id) std.fmt.allocPrint(gpa, "background task {d}", .{t.id}) catch "" else std.fmt.allocPrint(gpa, "background task {d} of chat {d}", .{ t.id, owner.id }) catch "";
        return switch (t.state) {
            .running => std.fmt.allocPrint(gpa, " The repository's setup command (`{s}`) is still running in it ({s}): wait for it before you build, test or run what needs it (task_output reads it; you are told when it ends).", .{ wt.setup, where }),
            .done => std.fmt.allocPrint(gpa, " The repository's setup command (`{s}`) finished in it ({s}, exit code 0).", .{ wt.setup, where }),
            else => std.fmt.allocPrint(gpa, " The repository's setup command (`{s}`) FAILED in it ({s}, {t}, exit code {d}): task_output shows why; tell the user, and fix it if you can before you rely on it.", .{ wt.setup, where, t.state, t.exit_code }),
        } catch "";
    }

    /// The system prompt's part about the chat's worktree.
    fn worktreeNote(w: *Worker, gpa: Allocator, c: *const Chat) []const u8 {
        const wt = w.worktreeOf(c) orelse return "";
        return switch (wt.state) {
            .discarded => "\n\n# Your worktree was removed\n\nThis chat's git worktree was removed by the user: there is no folder now, and the file and shell tools do not work here.",
            else => std.fmt.allocPrint(gpa, "\n\n# Your own git worktree\n\nThis chat works in its own git worktree ({s}), on the branch `{s}`, made from `{s}`. The user and other chats work in the main checkout ({s}): what you change stays here until the user merges your branch{s}. Commit your work on this branch as you go (git add, git commit, clear messages); do not switch branches, rebase or push unless the user asks. MCP servers that run as programs are started again in this folder for you (on first use); remote ones (over HTTP) are shared, and act as for everyone.{s}", .{ wt.folder, wt.branch, wt.base, w.root(), if (wt.state == .merged) " (it was merged once: new commits need a new merge)" else "", w.setupNote(gpa, c, wt) }) catch "",
        };
    }

    /// "chat12-3fa9": a folder left by an earlier one (the server stopped
    /// before it was removed) does not stand in the way.
    fn worktreeDirName(w: *Worker, a: Allocator, chat: u32) []const u8 {
        var rnd: [2]u8 = undefined;
        w.io.random(&rnd);
        return std.fmt.allocPrint(a, "chat{d}-{x}", .{ chat, &rnd }) catch "chat";
    }

    /// The server's data folder (where worktrees go).
    fn dataDir(w: *Worker, a: Allocator) ![]const u8 {
        if (std.fs.path.dirname(w.ssh_known_hosts)) |d| return d;
        const tasks = try w.tasksDir(a);
        return std.fs.path.dirname(tasks) orelse ".";
    }

    /// A companion chat's agent: which chat it is about, and how to reach it.
    fn companionNote(w: *Worker, gpa: Allocator, c: *const Chat) []const u8 {
        if (c.companion_of == 0) return "";
        const other = w.st.chat(c.companion_of) orelse return "";
        return std.fmt.allocPrint(gpa, "\n\n# This chat is about another one\n\nThe user opened this chat to talk about chat {d} \"{s}\" of this workspace, which may be at work right now. Read it with chat_status (chat {d}; more messages with \"last\") before you answer about it. To change what it does, message_chat tells it (it reads the message at its next step): say so to the user. Do not do its work yourself, and do not stop it unless the user asks (the user's Stop button is on that chat).", .{ other.id, other.title, other.id }) catch "";
    }

    /// A message the user sent while the agent worked: queued.
    fn enqueue(w: *Worker, c: *Chat, q0: types.Queued) void {
        var q = q0;
        w.queue_seq += 1;
        for (c.queue) |o| w.queue_seq = @max(w.queue_seq, o.id + 1);
        q.id = w.queue_seq;
        var list: std.ArrayList(types.Queued) = .empty;
        defer list.deinit(w.job_gpa);
        list.appendSlice(w.job_gpa, c.queue) catch return;
        list.append(w.job_gpa, q) catch return;
        w.emit(.{ .chat_queue = .{ .chat = c.id, .items = list.items } });
    }

    /// The queued messages the prompt hooks were asked about go to the
    /// model (as the user's, after the last tool results), with what the
    /// hooks added; the others stay queued.
    fn deliverQueued(w: *Worker, ru: *Run, hook_context: []const u8) void {
        var rest: std.ArrayList(types.Queued) = .empty;
        defer rest.deinit(w.job_gpa);
        for (ru.chat.queue) |q| {
            if (std.mem.indexOfScalar(u32, ru.queue_ids.items, q.id) == null) {
                rest.append(w.job_gpa, q) catch {};
                continue;
            }
            w.push(ru.chat, .{ .user = .{ .text = q.text, .context = types.queued_note, .created = q.created, .images = q.images, .queued = true } });
        }
        if (hook_context.len > 0) w.pushUserMsg(ru.chat, hook_context, &.{}, true);
        w.emit(.{ .chat_queue = .{ .chat = ru.chat.id, .items = rest.items } });
        ru.queue_ids.clearRetainingCapacity();
    }

    /// A hook refused them: out of the queue, not read.
    fn dropQueued(w: *Worker, ru: *Run) void {
        var rest: std.ArrayList(types.Queued) = .empty;
        defer rest.deinit(w.job_gpa);
        for (ru.chat.queue) |q| {
            if (std.mem.indexOfScalar(u32, ru.queue_ids.items, q.id) == null) rest.append(w.job_gpa, q) catch {};
        }
        w.emit(.{ .chat_queue = .{ .chat = ru.chat.id, .items = rest.items } });
        ru.queue_ids.clearRetainingCapacity();
    }

    /// The prompt hooks, on the queued messages about to be read.
    fn startQueueHooks(w: *Worker, ru: *Run) bool {
        if (ru.watch != 0 or ru.depth > 0) return false;
        const list = hooks.matching(ru.mem(), w.hooksOf(ru), .prompt, "");
        if (list.len == 0) return false;
        var text: std.ArrayList(u8) = .empty;
        for (ru.chat.queue) |q| {
            if (std.mem.indexOfScalar(u32, ru.queue_ids.items, q.id) == null) continue;
            if (text.items.len > 0) text.appendSlice(ru.mem(), "\n\n") catch {};
            text.appendSlice(ru.mem(), q.text) catch {};
        }
        const hin: hooks.Input = .{ .event = "prompt", .hook = "", .folder = w.chatRoot(ru.chat), .chat = ru.chat.id, .prompt = text.items };
        if (w.startHookList(ru, list, .prompt, hin, "", "", 0, &ru.hook_jobs) == 0) return false;
        ru.hook_after = .queued;
        ru.phase = .hook;
        return true;
    }

    /// A run of the chat's queued messages (as one prompt), with the model
    /// the user had picked for the last one.
    fn startQueued(w: *Worker, c: *Chat) void {
        if (c.queue.len == 0) return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(w.job_gpa);
        var images: std.ArrayList(types.Image) = .empty;
        defer images.deinit(w.job_gpa);
        for (c.queue) |q| {
            if (text.items.len > 0 and q.text.len > 0) text.appendSlice(w.job_gpa, "\n\n") catch return;
            text.appendSlice(w.job_gpa, q.text) catch return;
            images.appendSlice(w.job_gpa, q.images) catch return;
        }
        const last = c.queue[c.queue.len - 1];
        // (the run copies what it keeps: the queue's memory may go)
        const t = w.gpa.dupe(u8, text.items) catch return;
        const imgs = w.gpa.dupe(types.Image, images.items) catch return;
        w.emit(.{ .chat_queue = .{ .chat = c.id, .items = &.{} } });
        if (w.startRunImages(c, t, last.model, last.thinking, imgs, false) == null) log.err("chat {d}: the queued messages did not start a run", .{c.id});
    }

    fn pollJob(w: *Worker, ru: *Run, elapsed: f64) ?tools.Result {
        return pollJobImpl(w, ru, &ru.job, elapsed);
    }

    // -----------------------------------------------------------------------
    //  A real model's run
    // -----------------------------------------------------------------------

    fn tickLlm(w: *Worker, ru: *Run) bool {
        // about to end, with a message unread: one more step to read it
        if (ru.finished and ru.pending_move == null and (ru.inbox.items.len > 0 or ru.chat.queue.len > 0) and !ru.errored and !ru.refused and !ru.stop_requested and !ru.inbox_retried) {
            ru.inbox_retried = true;
            ru.finished = false;
            ru.phase = .llm_start;
        }
        if (ru.finished) {
            const mv = ru.pending_move;
            ru.pending_move = null;
            w.endRun(ru, false);
            if (mv) |m| w.send(.{ .propose_move_exec = m });
            return false;
        }
        // the calls that run go on while the user is asked about another
        w.pollExecs(ru);
        w.pollPostHooks(ru);
        switch (ru.phase) {
            .llm_start => w.llmStart(ru),
            .llm_stream => w.llmStream(ru),
            .llm_tools => w.llmNextTool(ru),
            .hook => w.pollHooks(ru),
            else => {},
        }
        return true;
    }

    /// Sends the next request: the whole chat so far, the tools.
    fn llmStart(w: *Worker, ru: *Run) void {
        // the user's prompt: its hooks first
        if (!ru.prompt_hooked) {
            ru.prompt_hooked = true;
            if (w.startPromptHooks(ru)) return;
        }
        // the request is built in a scratch arena (Call.start copies the
        // body): in ru.mem(), every request's whole history would be kept
        var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer scratch.deinit();
        const gpa = scratch.allocator();
        const limit = if (ru.max_calls > 0) ru.max_calls else w.max_calls;
        if (ru.calls >= limit) {
            w.push(ru.chat, .{ .notice = ru.fmt("*Stopped after {d} model calls for one prompt (send \"continue\" to go on).*", .{limit}) });
            ru.finished = true;
            return;
        }
        const m = types.models[ru.model];
        // a model without a price: what it spends is not counted
        if (ru.budget > 0 and ru.prompt.cost_unknown and !ru.budget_warned) {
            ru.budget_warned = true;
            w.push(ru.chat, .{ .notice = ru.fmt("*{s} has no price in models.json: what it spends is not counted, and this run's budget (${d:.2}) cannot be kept. Its max_calls still applies.*", .{ m.name, ru.budget }) });
        }
        // a subagent over its budget stops (its answer so far is the result)
        if (ru.budget > 0 and ru.prompt.cost >= ru.budget) {
            w.push(ru.chat, .{ .notice = ru.fmt("*Stopped: this run has spent ${d:.2}, its budget is ${d:.2}.*", .{ ru.prompt.cost, ru.budget }) });
            ru.finished = true;
            return;
        }
        // a few requests at once per provider (rate limits): the others wait
        var in_flight: u32 = 0;
        for (w.runs.items) |r2| {
            if (r2 != ru and r2.call != null and types.models[r2.model].provider == m.provider and std.mem.eql(u8, types.models[r2.model].endpoint, m.endpoint)) in_flight += 1;
        }
        if (in_flight >= w.max_requests) {
            if (ru.status_phase != .running or !std.mem.startsWith(u8, ru.status_label, "Waiting for")) w.setStatus(ru, .running, "Waiting for a free request slot");
            return;
        }
        // context editing: over 60% of the window, older tool outputs go
        if (if (ru.watch != 0) null else llm.clearPoint(ru.chat, m.context, 12)) |point| {
            w.emit(.{ .chat_context = .{ .chat = ru.chat.id, .cleared_before = point } });
            w.push(ru.chat, .{ .notice = "*The context is over 60% full: older tool outputs are left out of what the model reads (it can run the tools again).*" });
        }
        // the context is getting full (or /compact): a summary first
        if (ru.compact_only or (!ru.no_compact and llm.needsCompaction(ru.chat, m.context))) {
            w.compactStart(ru, m);
            return;
        }
        // what the agent that started it said meanwhile
        for (ru.inbox.items) |text| w.pushUserMsg(ru.chat, text, &.{}, true);
        ru.inbox.clearRetainingCapacity();
        ru.inbox_retried = false;
        // what the user sent meanwhile: the prompt hooks first, then the model
        if (ru.queue_ids.items.len == 0 and ru.chat.queue.len > 0) {
            for (ru.chat.queue) |q| ru.queue_ids.append(ru.mem(), q.id) catch {};
            if (w.startQueueHooks(ru)) return;
        }
        if (ru.queue_ids.items.len > 0) w.deliverQueued(ru, "");
        if (ru.watch == 0) w.catchUp(ru);
        // the other chats at work in this folder, when that changed
        if (ru.watch == 0 and w.inMainFolder(ru.chat)) {
            const peers = w.peersNote(ru.mem(), ru.chat);
            if (!std.mem.eql(u8, peers.sig, ru.peers_seen)) {
                if (peers.sig.len > 0)
                    w.pushUserMsg(ru.chat, ru.fmt("(automatic) Also at work in this folder now:{s}\nThey may change files while you work: do not undo or reformat their changes. If you must change a file one of them changes, say so to the user first.", .{peers.text}), &.{}, true)
                else
                    w.pushUserMsg(ru.chat, "(automatic) No other chat is at work in this folder now.", &.{}, true);
                ru.peers_seen = peers.sig;
            }
        }
        const folder = w.chatRoot(ru.chat);
        const body = blk: {
            const msgs = llm.history(gpa, &w.st, ru.chat) catch break :blk null;
            const is_master = if (w.st.workspace(w.workspace)) |ws| ws.master else false;
            const watch = if (ru.watch != 0) if (w.st.chat(ru.watch_chat)) |k| k.watch(ru.watch) else null else null;
            // (read at each call, as AGENTS.md is: an edit applies to the next one)
            const found_skills = w.findSkills(gpa);
            const skill_note = skills.catalog(gpa, found_skills.skills) catch "";
            const mcp_note = llm.mcpCatalog(gpa, &w.st) catch "";
            const system = if (ru.watch != 0) watches.system else sys: {
                const base = llm.systemPrompt(gpa, w.io, w.system_prompt_file, folder) catch break :blk null;
                if (ru.watch_note == null) ru.watch_note = watches.chatNote(ru.mem(), ru.chat, w.wallMs()) catch "";
                const script_note = llm.mcpScriptNote(&w.st, folder, script_bridge.active != null);
                const entrance_note: []const u8 = if (is_master and ru.chat.parent == 0) llm.entrance_section else "";
                break :sys std.mem.concat(gpa, u8, &.{ base, entrance_note, skill_note, mcp_note, script_note, w.memoryNote(ru), ru.watch_note.?, w.planNote(ru.chat), w.companionNote(gpa, ru.chat), w.worktreeNote(gpa, ru.chat) }) catch break :blk null;
            };
            const defs = (if (ru.watch != 0)
                llm.checkToolDefs(gpa, &w.st, folder, if (watch) |x| x.may_stop else false)
            else
                llm.toolDefs(gpa, &w.st, folder, .{ .subagents = ru.depth < max_depth, .master = is_master, .watches = ru.chat.parent == 0, .workspaces = ru.chat.parent == 0 and ru.watch == 0, .teams = ru.chat.parent == 0 and ru.watch == 0 and w.st.teamsAllowsWorkspace(w.workspace), .m365 = ru.chat.parent == 0 and ru.watch == 0 and w.st.m365AllowsWorkspace(w.workspace), .journal = ru.watch == 0 and folder.len > 0, .skills = skill_note.len > 0, .memory = w.memoryToolKind(ru), .chat = ru.chat })) catch break :blk null;
            // about how much of the request they are (the usage panel)
            ru.est_system = system.len / 4;
            var tools_chars: usize = 0;
            for (defs) |d| tools_chars += d.name.len + d.description.len + d.schema.len;
            ru.est_tools = tools_chars / 4;
            break :blk llm.buildRequest(gpa, m, .{
                .model = m.name,
                .effort = llm.effortOf(m, ru.thinking),
                .level = ru.thinking,
                .fallbacks = m.fallbacks,
                .system = system,
                .tools = defs,
                .messages = msgs,
            }) catch null;
        } orelse {
            w.llmFailed(ru, "could not build the request");
            return;
        };
        const config = w.providers.forModel(gpa, m) catch {
            w.llmFailed(ru, "could not build the request");
            return;
        };
        ru.call = anthropic.Call.start(w.job_gpa, w.io, config, m.api, body) catch {
            w.llmFailed(ru, "could not start the request");
            return;
        };
        ru.calls += 1;
        w.openTurn(ru);
        ru.call_first_msg = @intCast(ru.chat.messages.items.len);
        ru.blocks.clearRetainingCapacity();
        ru.queue.clearRetainingCapacity();
        ru.queue_pos = 0;
        ru.usage = .{};
        ru.stop_reason = "";
        ru.failure = "";
        ru.resp_model = m.name;
        ru.phase = .llm_stream;
        ru.last_event = w.now();
        ru.phase_t0 = w.now();
        w.setStatus(ru, .running, ru.fmt("Waiting for {s}", .{m.name}));
    }

    fn llmFailed(w: *Worker, ru: *Run, why: []const u8) void {
        w.push(ru.chat, .{ .notice = ru.fmt("**The model request failed:** {s}", .{why}) });
        ru.errored = true;
        ru.finished = true;
    }

    // -----------------------------------------------------------------------
    //  Compaction: the model writes a summary that replaces its history
    // -----------------------------------------------------------------------

    /// The request that asks the model for the summary: its history as it
    /// would be sent, then the instruction (llm.compact_instruction). Same
    /// tools (the history has calls), little thinking.
    fn compactStart(w: *Worker, ru: *Run, m: types.Model) void {
        // (a scratch arena: Call.start copies the body)
        var scratch: std.heap.ArenaAllocator = .init(w.job_gpa);
        defer scratch.deinit();
        const gpa = scratch.allocator();
        const folder = w.chatRoot(ru.chat);
        const body = blk: {
            const hist = llm.history(gpa, &w.st, ru.chat) catch break :blk null;
            var msgs: std.ArrayList(anthropic.ApiMessage) = .empty;
            msgs.appendSlice(gpa, hist) catch break :blk null;
            const ask: anthropic.Block = .{ .text = llm.compact_instruction };
            if (msgs.items.len > 0 and msgs.items[msgs.items.len - 1].role == .user) {
                const last = &msgs.items[msgs.items.len - 1];
                last.blocks = std.mem.concat(gpa, anthropic.Block, &.{ last.blocks, &.{ask} }) catch break :blk null;
            } else {
                msgs.append(gpa, .{ .role = .user, .blocks = gpa.dupe(anthropic.Block, &.{ask}) catch break :blk null }) catch break :blk null;
            }
            const base = llm.systemPrompt(gpa, w.io, w.system_prompt_file, folder) catch break :blk null;
            if (ru.watch_note == null) ru.watch_note = watches.chatNote(ru.mem(), ru.chat, w.wallMs()) catch "";
            const found_skills = w.findSkills(gpa);
            const skill_note = skills.catalog(gpa, found_skills.skills) catch "";
            const mcp_note = llm.mcpCatalog(gpa, &w.st) catch "";
            const script_note = llm.mcpScriptNote(&w.st, folder, script_bridge.active != null);
            const is_master = if (w.st.workspace(w.workspace)) |ws| ws.master else false;
            const entrance_note: []const u8 = if (is_master and ru.chat.parent == 0) llm.entrance_section else "";
            const system = std.mem.concat(gpa, u8, &.{ base, entrance_note, skill_note, mcp_note, script_note, w.memoryNote(ru), ru.watch_note.?, w.planNote(ru.chat), w.companionNote(gpa, ru.chat), w.worktreeNote(gpa, ru.chat) }) catch break :blk null;
            const defs = llm.toolDefs(gpa, &w.st, folder, .{ .subagents = ru.depth < max_depth, .master = is_master, .watches = ru.chat.parent == 0, .workspaces = ru.chat.parent == 0 and ru.watch == 0, .teams = ru.chat.parent == 0 and ru.watch == 0 and w.st.teamsAllowsWorkspace(w.workspace), .m365 = ru.chat.parent == 0 and ru.watch == 0 and w.st.m365AllowsWorkspace(w.workspace), .journal = ru.watch == 0 and folder.len > 0, .skills = skill_note.len > 0, .memory = w.memoryToolKind(ru), .chat = ru.chat }) catch break :blk null;
            break :blk llm.buildRequest(gpa, m, .{
                .model = m.name,
                .effort = llm.effortOf(m, .low),
                .level = .low,
                .fallbacks = m.fallbacks,
                .system = system,
                .tools = defs,
                .messages = msgs.items,
            }) catch null;
        } orelse return w.compactFailed(ru, "the request could not be built");
        const config = w.providers.forModel(gpa, m) catch return w.compactFailed(ru, "the request could not be built");
        ru.call = anthropic.Call.start(w.job_gpa, w.io, config, m.api, body) catch return w.compactFailed(ru, "the request could not start");
        ru.compacting = true;
        ru.compact_text.clearRetainingCapacity();
        ru.compact_before = if (ru.chat.last_turn) |t| t.context else 0;
        ru.usage = .{};
        ru.stop_reason = "";
        ru.failure = "";
        ru.phase = .llm_stream;
        ru.last_event = w.now();
        ru.phase_t0 = w.now();
        w.setStatus(ru, .running, "Compacting the context");
    }

    /// The summary as it streams (nothing shows until it is done).
    fn compactStream(w: *Worker, ru: *Run) void {
        const call = ru.call orelse return;
        const done = call.isDone();
        const events = call.take();
        defer w.job_gpa.free(events);
        for (events) |ev| switch (ev) {
            .text => |x| ru.compact_text.appendSlice(ru.mem(), x.text) catch {},
            .usage => |u| ru.usage = u,
            .stop => |x| ru.stop_reason = ru.mem().dupe(u8, x.reason) catch "",
            .failed => |x| ru.failure = ru.mem().dupe(u8, x.message) catch "failed",
            else => {},
        };
        const t = w.now();
        if (events.len > 0) ru.last_event = t;
        if (!done and t - ru.last_event > llm_idle_timeout) {
            call.cancel();
            call.finish();
            ru.call = null;
            ru.failure = "no answer from the API for 10 minutes";
            return w.compactEnd(ru);
        }
        if (!done) return;
        call.finish();
        ru.call = null;
        w.compactEnd(ru);
    }

    /// The summary is in: the `compacted` message (what the model reads from
    /// now on), then the run goes on (or ends: /compact).
    fn compactEnd(w: *Worker, ru: *Run) void {
        ru.compacting = false;
        const seconds = w.now() - ru.phase_t0;
        const text = std.mem.trim(u8, ru.compact_text.items, " \t\r\n");
        if (ru.failure.len > 0) return w.compactFailed(ru, ru.failure);
        if (text.len == 0) return w.compactFailed(ru, "the model wrote no summary");
        if (std.mem.eql(u8, ru.stop_reason, "max_tokens")) return w.compactFailed(ru, "the summary was cut at the output limit");
        const u: types.Usage = .{
            .input = ru.usage.input,
            .cache_read = ru.usage.cache_read,
            .cache_write = ru.usage.cache_write,
            .output = ru.usage.output,
        };
        const cc = types.models[ru.model].callCost(u, ru.usage.cost, w.wallMs());
        ru.prompt.usage = ru.prompt.usage.add(u);
        ru.prompt.cost += cc.cost;
        if (cc.kind == .unknown) ru.prompt.cost_unknown = true;
        // the list is in the calls that are about to go: the summary keeps it
        const kept: []const u8 = if (ru.chat.todos.len > 0)
            ru.fmt("{s}\n\nYour todo list at this point (todo_write replaces it):\n{s}", .{ text, llm.todoLines(ru.mem(), ru.chat.todos) catch "" })
        else
            ru.mem().dupe(u8, text) catch text;
        w.runPush(ru, .{ .compacted = .{
            .text = kept,
            .tokens_before = ru.compact_before,
            .tokens_after = text.len / 4 + w.st.baseTokens(),
            .model = ru.model,
            .usage = u,
            .cost = cc.cost,
            .cost_kind = cc.kind,
            .seconds = seconds,
            .manual = ru.compact_only,
        } });
        log.info("chat {d}: context compacted, {d} -> about {d} tokens", .{ ru.chat.id, ru.compact_before, text.len / 4 });
        // the cache starts over anyway: the notes as they are now (a
        // subagent's are its parent's, not retaken for it)
        if (ru.chat.parent == 0) w.dropMemorySnap(ru.chat.id);
        if (ru.compact_only) {
            ru.finished = true;
            return;
        }
        ru.phase = .llm_start;
        w.setStatus(ru, .running, "Running");
    }

    fn compactFailed(w: *Worker, ru: *Run, why: []const u8) void {
        ru.compacting = false;
        ru.no_compact = true;
        w.push(ru.chat, .{ .notice = ru.fmt("*The context could not be compacted ({s}). The run goes on without it.*", .{why}) });
        if (ru.compact_only) {
            ru.finished = true;
            return;
        }
        ru.phase = .llm_start;
    }

    fn llmStream(w: *Worker, ru: *Run) void {
        if (ru.compacting) return w.compactStream(ru);
        const call = ru.call orelse return;
        // done before take: then every event is in this take
        const done = call.isDone();
        const events = call.take();
        defer w.job_gpa.free(events);
        for (events) |ev| w.onLlmEvent(ru, ev);
        const t = w.now();
        if (events.len > 0) ru.last_event = t;
        if (!done and (t - ru.last_event > llm_idle_timeout or t - ru.phase_t0 > llm_total_timeout)) {
            // the API is silent (or it takes too long): give up on this request
            call.cancel();
            call.finish();
            ru.call = null;
            ru.failure = if (t - ru.last_event > llm_idle_timeout) "no answer from the API for 10 minutes" else "the request took more than 30 minutes";
            ru.llm += t - ru.phase_t0;
            w.endOfAnswer(ru);
            return;
        }
        if (!done) return;
        call.finish();
        ru.call = null;
        ru.llm += w.now() - ru.phase_t0;
        w.endOfAnswer(ru);
    }

    fn block(w: *Worker, ru: *Run, index: u32) *LlmBlock {
        _ = w;
        while (ru.blocks.items.len <= index) ru.blocks.append(ru.mem(), .{}) catch break;
        return &ru.blocks.items[@min(index, ru.blocks.items.len - 1)];
    }

    /// One event of the stream: into the chat as it comes.
    fn onLlmEvent(w: *Worker, ru: *Run, ev: anthropic.Event) void {
        const gpa = ru.mem();
        const t = w.now();
        const chat_id = ru.chat.id;
        switch (ev) {
            .start => |x| ru.resp_model = gpa.dupe(u8, x.model) catch ru.resp_model,
            .block_start => |x| {
                const b = w.block(ru, x.index);
                b.* = .{ .kind = x.kind, .t0 = t, .id = gpa.dupe(u8, x.id) catch "", .name = gpa.dupe(u8, x.name) catch "" };
                switch (x.kind) {
                    .thinking => {
                        w.runPush(ru, .{ .thinking = .{ .effort = ru.thinking, .done = false, .source = ru.resp_model } });
                        b.msg = ru.msg;
                        w.setStatus(ru, .thinking, "Thinking");
                    },
                    .redacted_thinking => {
                        w.runPush(ru, .{ .thinking = .{ .text = "*Part of the reasoning was redacted by the model's safety systems.*", .effort = ru.thinking, .redacted = gpa.dupe(u8, x.data) catch "" } });
                        b.msg = ru.msg;
                    },
                    .text => {
                        w.runPush(ru, .{ .agent = "" });
                        b.msg = ru.msg;
                        w.setStatus(ru, .writing, "Writing");
                    },
                    .tool_use => {
                        // ask_user becomes a question card once its input is complete
                        if (!std.mem.eql(u8, x.name, "ask_user")) {
                            w.runPush(ru, .{ .tool = .{ .name = b.name, .lang = "json", .input = "", .call_id = b.id } });
                            b.msg = ru.msg;
                        }
                        w.setStatus(ru, .calling, ru.fmt("Calling {s}", .{x.name}));
                    },
                    .fallback => w.onFallback(ru, x.index, x.data),
                    .other => {},
                }
            },
            .text => |x| {
                const b = w.block(ru, x.index);
                if (b.msg) |m| w.emit(.{ .text_delta = .{ .chat = chat_id, .index = m, .text = x.text } });
            },
            .thinking => |x| {
                const b = w.block(ru, x.index);
                b.chars += x.text.len;
                if (b.msg) |m| w.emit(.{ .thinking_delta = .{ .chat = chat_id, .index = m, .text = x.text, .seconds = t - b.t0, .tokens = b.chars / 4 } });
            },
            .signature => |x| w.block(ru, x.index).signature.appendSlice(gpa, x.signature) catch {},
            .input_json => |x| {
                const b = w.block(ru, x.index);
                b.input.appendSlice(gpa, x.json) catch {};
                // the input as it is written, a few times a second
                if (b.kind == .tool_use and b.msg != null and t - ru.input_shown_at > 0.25) {
                    ru.input_shown_at = t;
                    var tool = ru.chat.messages.items[b.msg.?].tool;
                    tool.input = gpa.dupe(u8, b.input.items) catch tool.input;
                    tool.lang = "json";
                    w.emit(.{ .tool_updated = .{ .chat = chat_id, .index = b.msg.?, .tool = tool } });
                }
            },
            .block_stop => |x| w.onBlockStop(ru, x.index),
            .usage => |u| ru.usage = u,
            .stop => |x| ru.stop_reason = gpa.dupe(u8, x.reason) catch "",
            .failed => |x| ru.failure = gpa.dupe(u8, x.message) catch "failed",
        }
    }

    fn onBlockStop(w: *Worker, ru: *Run, index: u32) void {
        const gpa = ru.mem();
        const b = w.block(ru, index);
        const chat_id = ru.chat.id;
        switch (b.kind) {
            .thinking => if (b.msg) |m| {
                w.emit(.{ .thinking_done = .{ .chat = chat_id, .index = m, .seconds = w.now() - b.t0, .tokens = b.chars / 4, .signature = b.signature.items } });
            },
            .tool_use => {
                // the input must be a JSON object (it streams unchecked)
                const raw = std.mem.trim(u8, b.input.items, " \t\r\n");
                const args = if (raw.len == 0) "{}" else raw;
                const valid = if (std.json.parseFromSliceLeaky(std.json.Value, gpa, args, .{})) |v| v == .object else |_| false;
                if (std.mem.eql(u8, b.name, "ask_user") and valid) {
                    if (llm.parseQuestions(gpa, args)) |questions| {
                        const answers = gpa.alloc(types.Answer, questions.len) catch return;
                        @memset(answers, .{});
                        const a = gpa.create(types.Ask) catch return;
                        a.* = .{ .id = w.next_ask_id, .questions = questions, .answers = answers, .call_id = b.id, .args = args };
                        w.next_ask_id += 1;
                        w.runPush(ru, .{ .ask = a });
                        b.msg = ru.msg;
                        ru.queue.append(gpa, ru.msg) catch {};
                        return;
                    } else |_| {}
                }
                if (b.msg == null) {
                    // an ask_user call that cannot be shown: a failed call
                    w.runPush(ru, .{ .tool = .{ .name = b.name, .lang = "json", .input = args, .call_id = b.id } });
                    b.msg = ru.msg;
                }
                const m = b.msg.?;
                var tool = ru.chat.messages.items[m].tool;
                if (!valid or std.mem.eql(u8, b.name, "ask_user")) {
                    tool.args = "{}";
                    tool.input = args;
                    tool.status = .failed;
                    tool.output = protocol.encode(gpa, .{ .INVALID_JSON = args }) catch "invalid input";
                    if (valid) tool.output = "The questions are not in the expected form (one to four, each with a header and a question).";
                    w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = m, .tool = tool } });
                    return;
                }
                const shown = llm.displayWith(gpa, b.name, args, w.st.ssh_hosts);
                tool.args = gpa.dupe(u8, args) catch args;
                tool.input = shown.input;
                tool.lang = shown.lang;
                w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = m, .tool = tool } });
                ru.queue.append(gpa, m) catch {};
            },
            else => {},
        }
    }

    /// The model declined and another took over: what came before the
    /// switch is not sent back, and its calls do not run.
    fn onFallback(w: *Worker, ru: *Run, index: u32, what: []const u8) void {
        for (ru.blocks.items[0..@min(index, ru.blocks.items.len)]) |*b| {
            const m = b.msg orelse continue;
            switch (ru.chat.messages.items[m]) {
                .thinking => |th| w.emit(.{ .thinking_done = .{ .chat = ru.chat.id, .index = m, .seconds = th.seconds, .tokens = th.tokens, .signature = th.signature, .replay = false } }),
                .tool => |t0| {
                    var t = t0;
                    t.replay = false;
                    t.status = .failed;
                    t.output = "Not run: the model declined, and another model continued.";
                    w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = m, .tool = t } });
                },
                else => {},
            }
            b.kind = .other;
        }
        ru.queue.clearRetainingCapacity();
        w.push(ru.chat, .{ .notice = ru.fmt("*{s}: the first model declined to continue, the other one answers.*", .{what}) });
    }

    /// Takes out the tools' images no answer came after: nothing says the API
    /// took them. (From the messages alone, so a chat stuck before a restart gets
    /// out too. The APIs' errors do not all name the image: Gemini's says "invalid
    /// argument".) false: there were none, the failure has another cause.
    fn dropUnreadImages(w: *Worker, ru: *Run) bool {
        var dropped = false;
        const msgs = ru.chat.messages.items;
        var i = msgs.len;
        while (i > 0) {
            i -= 1;
            switch (msgs[i]) {
                // the model wrote something after it: the API had taken it
                .agent, .thinking => break,
                .tool => |t0| if (t0.images.len > 0) {
                    var t = t0;
                    t.images = &.{};
                    t.output = ru.fmt("{s}\n[You did not see this: the API refused a request with this image, so it was removed. Perhaps the file is damaged. The API said: {s}]", .{ t0.output, ru.failure });
                    w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = @intCast(i), .tool = t } });
                    dropped = true;
                },
                else => {},
            }
        }
        return dropped;
    }

    /// The answer is complete: run its calls, or the run is over.
    fn endOfAnswer(w: *Worker, ru: *Run) void {
        const eql = std.mem.eql;
        // a request refused because of an image of a tool: it would stay in the
        // history and fail every request from now on. The same request without it.
        if (std.mem.startsWith(u8, ru.failure, "HTTP 400") and w.dropUnreadImages(ru)) {
            if (ru.usage.input + ru.usage.cache_read + ru.usage.cache_write + ru.usage.output == 0) {
                ru.turn_open = false;
            } else w.closeLlmTurn(ru);
            ru.queue.clearRetainingCapacity();
            ru.phase = .llm_start;
            return;
        }
        if (ru.failure.len > 0) {
            w.push(ru.chat, .{ .notice = ru.fmt("**The model request failed:** {s}", .{ru.failure}) });
            w.failOpenCalls(ru, "Not run: the request failed.");
            // nothing counted (refused before any output): no footer
            if (ru.usage.input + ru.usage.cache_read + ru.usage.cache_write + ru.usage.output == 0) {
                ru.turn_open = false;
            } else w.closeLlmTurn(ru);
            ru.errored = true;
            ru.finished = true;
            return;
        }
        if (eql(u8, ru.stop_reason, "refusal")) {
            w.push(ru.chat, .{ .notice = "*The model declined to continue (refusal).*" });
            w.failOpenCalls(ru, "Not run: the model declined.");
            w.closeLlmTurn(ru);
            ru.finished = true;
            return;
        }
        if (eql(u8, ru.stop_reason, "pause_turn")) {
            // a long turn of server-side tools, paused: the same request again
            // (the answer so far is in the history) and the model goes on
            w.closeLlmTurn(ru);
            ru.queue.clearRetainingCapacity();
            ru.phase = .llm_start;
            return;
        }
        if (eql(u8, ru.stop_reason, "max_tokens")) {
            // a call cut in the middle must not run
            const cut_call = ru.queue.items.len > 0;
            w.failOpenCalls(ru, "Not run: the answer was cut at the output limit.");
            w.closeLlmTurn(ru);
            if (ru.continues < 2) {
                // it goes on from where it stopped (twice at most)
                ru.continues += 1;
                w.push(ru.chat, .{ .notice = "*The answer was cut at the output limit: the agent is asked to continue.*" });
                w.pushUser(ru.chat, if (cut_call)
                    "(automatic) Your last answer was cut at the output limit while you wrote a tool call: it did not run. Continue, in smaller steps."
                else
                    "(automatic) Your last answer was cut at the output limit. Continue exactly where it stopped.");
                ru.queue.clearRetainingCapacity();
                ru.phase = .llm_start;
                return;
            }
            w.push(ru.chat, .{ .notice = "*The answer was cut at the output limit.*" });
            ru.finished = true;
            return;
        }
        if (ru.queue.items.len > 0) {
            ru.queue_pos = 0;
            ru.phase = .llm_tools;
            return;
        }
        w.closeLlmTurn(ru);
        // a check that said something and did not report: once more
        if (ru.watch != 0 and ru.report == null and !ru.report_asked) {
            ru.report_asked = true;
            w.pushUser(ru.chat, "(automatic) The check is not over: call check_report now.");
            ru.phase = .llm_start;
            return;
        }
        // the user's hooks may send it back to work (the tests fail)
        if (w.startStopHooks(ru)) return;
        ru.finished = true;
    }

    // -----------------------------------------------------------------------
    //  Hooks (hooks.zig)
    // -----------------------------------------------------------------------

    /// The hooks of this workspace (none without a folder). Errors in the
    /// files are told once per run.
    fn hooksOf(w: *Worker, ru: *Run) []const hooks.Hook {
        const folder = w.root();
        if (folder.len == 0 or w.hooks_file.len == 0) return &.{};
        const loaded = hooks.load(ru.mem(), w.io, w.hooks_file, folder);
        if (loaded.errors.len > 0 and !ru.hook_errors_told) {
            ru.hook_errors_told = true;
            w.push(ru.chat, .{ .notice = ru.fmt("**Hooks not used:**\n```\n{s}```", .{loaded.errors}) });
        }
        return loaded.hooks;
    }

    /// Starts `list`, each given `hin` (as JSON), onto `into`; how many started.
    fn startHookList(w: *Worker, ru: *Run, list: []const hooks.Hook, event: hooks.Event, hin: hooks.Input, tool: []const u8, file: []const u8, msg: u32, into: *std.ArrayList(HookJob)) usize {
        const a = ru.mem();
        const folder = w.chatRoot(ru.chat);
        var env: std.process.Environ.Map = if (tools.child_environ) |e| e.clone(a) catch .init(a) else .init(a);
        env.put("AGENT_HOOK_EVENT", @tagName(event)) catch {};
        env.put("AGENT_HOOK_TOOL", tool) catch {};
        env.put("AGENT_HOOK_FILE", file) catch {};
        env.put("AGENT_WORKSPACE", folder) catch {};
        env.put("AGENT_CHAT", ru.fmt("{d}", .{ru.chat.id})) catch {};
        var n: usize = 0;
        for (list) |h| {
            var in = hin;
            in.hook = h.label();
            const json = hooks.inputJson(a, in) catch continue;
            const job = tools.Job.startHook(w.job_gpa, w.io, folder, h.command, json, &env) catch |err| {
                w.push(ru.chat, .{ .notice = ru.fmt("*The hook \"{s}\" did not start: {t}.*", .{ h.label(), err }) });
                continue;
            };
            into.append(a, .{ .job = job, .hook = h, .t0_ms = w.wallMs(), .msg = msg }) catch {
                job.cancel();
                w.orphans.append(w.gpa, job) catch {};
                continue;
            };
            n += 1;
        }
        if (n > 0 and into == &ru.hook_jobs) w.setStatus(ru, .tool, if (n == 1) ru.fmt("Running the hook \"{s}\"", .{into.items[0].hook.label()}) else ru.fmt("Running {d} hooks", .{n}));
        return n;
    }

    /// pre_tool / post_tool hooks of the call of message `msg`.
    fn startToolHooks(w: *Worker, ru: *Run, event: hooks.Event, msg: u32, into: *std.ArrayList(HookJob)) bool {
        if (msg >= ru.chat.messages.items.len or ru.chat.messages.items[msg] != .tool) return false;
        const t = ru.chat.messages.items[msg].tool;
        const all = w.hooksOf(ru);
        if (all.len == 0) return false;
        const list = hooks.matching(ru.mem(), all, event, t.name);
        if (list.len == 0) return false;
        const a = ru.mem();
        const in_v = hooks.toolInput(a, if (t.args.len > 0) t.args else t.input);
        var hin: hooks.Input = .{ .event = @tagName(event), .hook = "", .folder = w.chatRoot(ru.chat), .chat = ru.chat.id, .tool = .{ .name = t.name, .input = in_v } };
        if (event == .post_tool) hin.tool.?.result = .{ .output = t.output, .failed = t.status == .failed };
        return w.startHookList(ru, list, event, hin, t.name, hooks.toolFile(a, w.chatRoot(ru.chat), in_v), msg, into) > 0;
    }

    /// prompt hooks: of what the user typed (not automatic prompts, checks,
    /// subagents).
    fn startPromptHooks(w: *Worker, ru: *Run) bool {
        if (!ru.user_prompt or ru.watch != 0 or ru.depth > 0) return false;
        const all = w.hooksOf(ru);
        const list = hooks.matching(ru.mem(), all, .prompt, "");
        if (list.len == 0) return false;
        const text = if (ru.first_msg < ru.chat.messages.items.len and ru.chat.messages.items[ru.first_msg] == .user) ru.chat.messages.items[ru.first_msg].user.text else "";
        const hin: hooks.Input = .{ .event = "prompt", .hook = "", .folder = w.chatRoot(ru.chat), .chat = ru.chat.id, .prompt = text };
        if (w.startHookList(ru, list, .prompt, hin, "", "", 0, &ru.hook_jobs) == 0) return false;
        ru.hook_after = .prompt;
        ru.phase = .hook;
        return true;
    }

    /// stop hooks: the agent of a chat of the user's is done.
    fn startStopHooks(w: *Worker, ru: *Run) bool {
        if (ru.watch != 0 or ru.depth > 0) return false;
        const list = hooks.matching(ru.mem(), w.hooksOf(ru), .stop, "");
        if (list.len == 0) return false;
        if (ru.stop_rounds >= hooks.max_stop_rounds) {
            w.push(ru.chat, .{ .notice = ru.fmt("*The stop hooks sent the agent back {d} times: it stops here.*", .{ru.stop_rounds}) });
            return false;
        }
        const hin: hooks.Input = .{ .event = "stop", .hook = "", .folder = w.chatRoot(ru.chat), .chat = ru.chat.id, .stop_round = ru.stop_rounds };
        if (w.startHookList(ru, list, .stop, hin, "", "", 0, &ru.hook_jobs) == 0) return false;
        ru.hook_after = .stop;
        ru.phase = .hook;
        return true;
    }

    /// The hooks of `list` that ended (their results, in the run's memory),
    /// taken out; those over their time are stopped.
    fn endedHooks(w: *Worker, ru: *Run, list: *std.ArrayList(HookJob), out: *std.ArrayList(HookResult)) void {
        const t = w.wallMs();
        var i: usize = 0;
        while (i < list.items.len) {
            const h = &list.items[i];
            if (!h.job.isDone()) {
                if (!h.timed_out and @as(f64, @floatFromInt(t - h.t0_ms)) > h.hook.timeout_s * 1000) {
                    h.timed_out = true;
                    h.job.cancel();
                }
                i += 1;
                continue;
            }
            const r = h.job.result.hook orelse tools.HookOut{ .code = null, .stderr = h.job.result.output };
            const a = ru.mem();
            const copy: tools.HookOut = .{ .code = r.code, .stdout = a.dupe(u8, r.stdout) catch "", .stderr = a.dupe(u8, r.stderr) catch "" };
            out.append(a, .{ .h = h.*, .out = copy }) catch {};
            h.job.finish();
            _ = list.orderedRemove(i);
        }
    }

    /// A hook that failed (not 0, not 2): the user is told.
    fn hookFailed(w: *Worker, ru: *Run, h: HookJob, out: tools.HookOut) void {
        const why = if (h.timed_out)
            ru.fmt("stopped after {d} s", .{h.hook.timeout_s})
        else if (out.code) |c| ru.fmt("exit code {d}", .{c}) else "it did not end by itself";
        const said = hooks.said(out);
        w.push(ru.chat, .{ .notice = ru.fmt("*The hook \"{s}\" failed ({s}){s}{s}*", .{ h.hook.label(), why, if (said.len > 0) ": " else ".", if (said.len > 0) firstLine(said, 300) else "" }) });
    }

    /// The hooks the run waits for: when all have ended, what they decide.
    fn pollHooks(w: *Worker, ru: *Run) void {
        var done: std.ArrayList(HookResult) = .empty;
        w.endedHooks(ru, &ru.hook_jobs, &done);
        // (their results, kept until all have ended)
        for (done.items) |d| ru.hook_done.append(ru.mem(), .{ .h = d.h, .out = d.out }) catch {};
        if (ru.hook_jobs.items.len > 0) return;
        const results = ru.hook_done.items;
        defer ru.hook_done.clearRetainingCapacity();
        // the "no" of the hooks (exit 2), what they said
        var no: std.ArrayList(u8) = .empty;
        var context: std.ArrayList(u8) = .empty;
        for (results) |d| {
            if (d.out.code != null and d.out.code.? == 2 and !d.h.timed_out) {
                if (no.items.len > 0) no.appendSlice(ru.mem(), "\n\n") catch {};
                no.print(ru.mem(), "[hook \"{s}\"] {s}", .{ d.h.hook.label(), hooks.said(d.out) }) catch {};
            } else if (d.out.code != null and d.out.code.? == 0 and !d.h.timed_out) {
                const text = std.mem.trim(u8, d.out.stdout, " \t\r\n");
                if (text.len > 0) context.print(ru.mem(), "{s}[from the hook \"{s}\"]\n{s}", .{ if (context.items.len > 0) "\n\n" else "", d.h.hook.label(), text[0..@min(text.len, hooks.max_said)] }) catch {};
            } else w.hookFailed(ru, d.h, d.out);
        }
        const after = ru.hook_after;
        ru.hook_after = .none;
        switch (after) {
            .none => ru.phase = .llm_tools,
            .prompt => {
                if (no.items.len > 0) {
                    w.push(ru.chat, .{ .notice = ru.fmt("**Refused by a hook:** the prompt did not go to the model.\n\n{s}", .{no.items}) });
                    ru.finished = true;
                    ru.refused = true;
                    return;
                }
                if (context.items.len > 0) w.pushUserMsg(ru.chat, context.items, &.{}, true);
                ru.phase = .llm_start;
            },
            .pre_tool => {
                const idx = ru.queue.items[ru.queue_pos];
                if (no.items.len > 0) {
                    var tool = ru.chat.messages.items[idx].tool;
                    tool.status = .failed;
                    tool.approval = .denied;
                    tool.output = ru.fmt("Refused by the user's hook, not run:\n{s}", .{no.items});
                    w.updateToolAt(ru, idx, tool);
                    ru.prompt.tools += 1;
                    ru.queue_pos += 1;
                } else ru.pre_hooked = idx;
                ru.phase = .llm_tools;
            },
            .queued => {
                if (no.items.len > 0) {
                    w.push(ru.chat, .{ .notice = ru.fmt("**Refused by a hook:** your message sent while the agent worked did not go to the model.\n\n{s}", .{no.items}) });
                    w.dropQueued(ru);
                } else w.deliverQueued(ru, context.items);
                ru.phase = .llm_start;
            },
            .stop => {
                if (no.items.len > 0) {
                    ru.stop_rounds += 1;
                    w.pushUserMsg(ru.chat, ru.fmt("(automatic) Your work is not done yet, a check of the user's says:\n\n{s}\n\nFix this, then finish.", .{no.items}), &.{}, true);
                    ru.phase = .llm_start;
                    return;
                }
                ru.finished = true;
            },
        }
    }

    /// The post_tool hooks that ended: what they said goes onto their call's result.
    fn pollPostHooks(w: *Worker, ru: *Run) void {
        if (ru.post_hooks.items.len == 0) return;
        var done: std.ArrayList(HookResult) = .empty;
        w.endedHooks(ru, &ru.post_hooks, &done);
        for (done.items) |d| {
            if (d.out.code == null or d.h.timed_out or (d.out.code.? != 0 and d.out.code.? != 2)) {
                w.hookFailed(ru, d.h, d.out);
                continue;
            }
            if (d.out.code.? != 2) continue;
            if (d.h.msg >= ru.chat.messages.items.len or ru.chat.messages.items[d.h.msg] != .tool) continue;
            var tool = ru.chat.messages.items[d.h.msg].tool;
            tool.output = ru.fmt("{s}\n\n[hook \"{s}\"]\n{s}", .{ tool.output, d.h.hook.label(), hooks.said(d.out) });
            w.updateToolAt(ru, d.h.msg, tool);
        }
    }

    /// What `/hooks` says.
    fn hooksReport(w: *Worker, a: Allocator) []const u8 {
        if (w.hooks_file.len == 0) return "There is no hooks file here.";
        if (w.root().len == 0) return "Hooks run in a workspace's folder: this workspace has none.";
        const loaded = hooks.load(a, w.io, w.hooks_file, w.root());
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "**Hooks** of this workspace ({s}; a project's own: {s}, if hooks.json trusts its folder)\n\n", .{ w.hooks_file, hooks.project_file }) catch return "The hooks cannot be listed.";
        if (loaded.hooks.len == 0) out.appendSlice(a, "None.\n") catch {};
        for (loaded.hooks) |h| {
            out.print(a, "- **{t}** {s}: `{s}`{s}{s} (at most {d} s)\n", .{ h.event, if (h.name.len > 0) h.name else "", firstLine(h.command, 120), if (h.tools.len > 0) " for " else "", if (h.tools.len > 0) std.mem.join(a, ", ", h.tools) catch "" else "", h.timeout_s }) catch {};
        }
        if (loaded.errors.len > 0) out.print(a, "\n**Not used:**\n```\n{s}```", .{loaded.errors}) catch {};
        return out.items;
    }

    fn updateToolAt(w: *Worker, ru: *Run, index: u32, t: types.Tool) void {
        w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = index, .tool = t } });
    }

    /// Stops the run's hooks (Stop, or the run went).
    fn dropHooks(w: *Worker, ru: *Run) void {
        for ([_]*std.ArrayList(HookJob){ &ru.hook_jobs, &ru.post_hooks }) |list| {
            for (list.items) |h| {
                h.job.cancel();
                w.orphans.append(w.gpa, h.job) catch {};
            }
            list.clearRetainingCapacity();
        }
    }

    /// The next call of the answer: approval, then it runs (or questions).
    fn llmNextTool(w: *Worker, ru: *Run) void {
        if (ru.queue_pos >= ru.queue.items.len) {
            // every result is in (and what the hooks say of them): the next request
            if (ru.execs.items.len > 0 or ru.post_hooks.items.len > 0) return;
            w.closeLlmTurn(ru);
            ru.queue.clearRetainingCapacity();
            // (a check that has reported has nothing more to say)
            if (ru.watch != 0 and ru.report != null) {
                ru.finished = true;
                return;
            }
            // approved propose_move: end the HQ run cleanly so hub moves & continues in target workspace
            if (ru.pending_move != null) {
                ru.finished = true;
                return;
            }
            ru.phase = .llm_start;
            return;
        }
        const idx = ru.queue.items[ru.queue_pos];
        ru.msg = idx;
        const t = w.now();
        switch (ru.chat.messages.items[idx]) {
            .ask => {
                // (a check has nobody to ask, and does not wait)
                if (ru.watch != 0) {
                    w.failOpenCalls(ru, "Not run: nobody is here.");
                    w.closeLlmTurn(ru);
                    ru.finished = true;
                    return;
                }
                ru.ask_msg = idx;
                ru.phase = .wait;
                ru.wait_t0 = t;
                w.setStatus(ru, .waiting_answer, "Waiting for you");
            },
            .tool => |t0| {
                if (t0.status != .running) {
                    ru.queue_pos += 1;
                    return;
                }
                // one that changes things runs alone: after those that run,
                // before the next ones
                if (ru.execs.items.len > 0) {
                    if (w.exclusive(t0.name)) return;
                    for (ru.execs.items) |e| {
                        if (w.exclusive(ru.chat.messages.items[e.msg].tool.name)) return;
                    }
                }
                var tool = t0;
                if (w.st.serverOf(tool.name)) |si| {
                    const srv = w.st.mcp[si];
                    if (!srv.enabled) {
                        tool.status = .failed;
                        tool.output = ru.fmt("The tools of '{s}' are disabled (MCP panel).", .{srv.name});
                        w.updateTool(ru, tool);
                        ru.queue_pos += 1;
                        return;
                    }
                }
                // the user's hooks first (they may refuse it)
                if (ru.pre_hooked != idx) {
                    if (w.startToolHooks(ru, .pre_tool, idx, &ru.hook_jobs)) {
                        ru.hook_after = .pre_tool;
                        ru.phase = .hook;
                        return;
                    }
                    ru.pre_hooked = idx;
                }
                // (approved before a restart: not asked again)
                if (tool.approval == .approved) {
                    w.startTool(ru);
                    return;
                }
                if (ru.watch != 0) {
                    const why = w.checkRefusal(ru, tool);
                    if (why.len > 0) {
                        tool.status = .failed;
                        tool.approval = .denied;
                        tool.output = why;
                        w.updateTool(ru, tool);
                        ru.prompt.tools += 1;
                        ru.queue_pos += 1;
                        return;
                    }
                    tool.approval = .auto;
                    w.updateTool(ru, tool);
                    w.startTool(ru);
                    return;
                }
                const planning = w.planActive(ru.chat);
                if (planning and llm.plan_refuses(&w.st, tool.name)) {
                    tool.status = .failed;
                    tool.output = llm.plan_refusal;
                    w.updateTool(ru, tool);
                    ru.prompt.tools += 1;
                    ru.queue_pos += 1;
                    return;
                }
                var approval, var rule = w.decide(ru.chat, tool.name, tool.input);
                // a note: not by the permission mode or a rule (see memoryApproval)
                if (std.mem.eql(u8, tool.name, "memory")) {
                    approval = w.memoryApproval(ru.chat, tool.args);
                    rule = null;
                    if (approval == .pending) tool.note = if (w.dreamOf(ru.chat) != null)
                        "A memory dream proposes this change (it ran without you): allow it if it is right."
                    else if (memoryArgs(ru.mem(), tool.args)) |m| (if (std.mem.eql(u8, m.action, "move"))
                        "This moves a note to another scope or project: the agents there will read it."
                    else
                        "This chat read outside content (a page, a host, a tool's server) since your last prompt: allow this note only if it is what you want kept.") else "";
                }
                // a task a dream proposes: the user starts it, whatever the mode
                if (std.mem.eql(u8, tool.name, "propose_task")) {
                    approval = .pending;
                    rule = null;
                    tool.note = "A memory dream proposes this task: Allow starts it in a new chat.";
                }
                // Entrance workspace routing: always asks the user first, shows target group & model switch note
                if (std.mem.eql(u8, tool.name, "propose_move")) {
                    approval = .pending;
                    rule = null;
                    tool.note = w.proposeMoveNote(ru, tool.args);
                }
                // the plan is the user's to approve, whatever the mode or the rules;
                // and while planning, no rule lets a command through: nothing says
                // it only looks
                const risk = w.st.riskOf(tool.name);
                if (std.mem.eql(u8, tool.name, "exit_plan_mode") or (planning and (risk == .exec or risk == .external))) {
                    approval = .pending;
                    rule = null;
                }
                // what checks may do unattended: the user says, unless told not to ask
                if (approval == .auto and w.st.permModeOf(ru.chat) != .auto_all and watchAuthority(ru.mem(), tool)) approval = .pending;
                tool.approval = approval;
                tool.rule = rule;
                w.updateTool(ru, tool);
                if (approval == .pending) {
                    ru.phase = .approve;
                    ru.wait_t0 = t;
                    w.setStatus(ru, .waiting_approval, "Needs approval");
                    w.startPreview(ru, tool);
                    return;
                }
                w.startTool(ru);
            },
            else => ru.queue_pos += 1,
        }
    }

    /// The calls of the run that did not run (or finish), failed with `why`.
    fn failOpenCalls(w: *Worker, ru: *Run, why: []const u8) void {
        var i: usize = ru.first_msg;
        while (i < ru.chat.messages.items.len) : (i += 1) {
            switch (ru.chat.messages.items[i]) {
                .tool => |t0| if (t0.status == .running and !(ru.phase == .exec and i == ru.msg) and !isExec(ru, i)) {
                    var t = t0;
                    t.status = .failed;
                    t.output = why;
                    if (t.approval == .pending) t.approval = .denied;
                    w.emit(.{ .tool_updated = .{ .chat = ru.chat.id, .index = @intCast(i), .tool = t } });
                },
                .thinking => |th| if (!th.done) {
                    w.emit(.{ .thinking_done = .{ .chat = ru.chat.id, .index = @intCast(i), .seconds = th.seconds, .tokens = th.tokens } });
                },
                .ask => |a| if (a.state == .pending and (ru.ask_msg == null or ru.ask_msg.? != i)) {
                    w.emit(.{ .ask_updated = .{ .chat = ru.chat.id, .index = @intCast(i), .state = .cancelled, .answers = a.answers } });
                },
                else => {},
            }
        }
        ru.queue_pos = ru.queue.items.len;
    }

    /// The footer of a real LLM call: its usage as the API counted it, and
    /// its cost at the answering model's prices.
    fn closeLlmTurn(w: *Worker, ru: *Run) void {
        if (!ru.turn_open) return;
        ru.turn_open = false;
        const c = ru.chat;
        // the model that answered (another one after a refusal fallback)
        const run_model = types.models[ru.model];
        const run_id = if (run_model.api_model.len > 0) run_model.api_model else run_model.name;
        const mi = if (std.mem.eql(u8, ru.resp_model, run_id)) ru.model else types.modelByApiId(run_model.provider, ru.resp_model) orelse ru.model;
        const u: types.Usage = .{
            .input = ru.usage.input,
            .cache_read = ru.usage.cache_read,
            .cache_write = ru.usage.cache_write,
            .output = ru.usage.output,
        };
        // what the API counted as thinking, onto the call's thinking rows
        if (ru.usage.thinking > 0) w.realThinkingTokens(ru, ru.usage.thinking);
        const cc = types.models[mi].callCost(u, ru.usage.cost, w.wallMs());
        if (cc.kind == .unknown) ru.prompt.cost_unknown = true;
        const info: types.TurnInfo = .{
            .index = c.turns + 1,
            .model = mi,
            .thinking = ru.thinking,
            .created = ru.turn_created,
            .llm_seconds = ru.llm,
            .tool_seconds = ru.tool,
            .usage = u,
            .cost = cc.cost,
            .cost_kind = cc.kind,
            .context = u.total(),
            .thinking_tokens = ru.usage.thinking,
            .system_tokens = ru.est_system,
            .tools_tokens = ru.est_tools,
        };
        ru.prompt.turns += 1;
        ru.prompt.usage = ru.prompt.usage.add(u);
        ru.prompt.cost += info.cost;
        w.runPush(ru, .{ .turn = info });
        w.pushStatus(ru);
    }

    /// The thinking rows of the current call get the API's count (split by
    /// their length when there are several).
    fn realThinkingTokens(w: *Worker, ru: *Run, total: u64) void {
        var chars: u64 = 0;
        var i: usize = ru.call_first_msg;
        while (i < ru.chat.messages.items.len) : (i += 1) {
            const m = ru.chat.messages.items[i];
            if (m == .thinking) chars += @max(m.thinking.text.len, 1);
        }
        if (chars == 0) return;
        i = ru.call_first_msg;
        while (i < ru.chat.messages.items.len) : (i += 1) {
            const m = ru.chat.messages.items[i];
            if (m != .thinking or !m.thinking.done) continue;
            const th = m.thinking;
            const share = total * @max(th.text.len, 1) / chars;
            w.emit(.{ .thinking_done = .{ .chat = ru.chat.id, .index = @intCast(i), .seconds = th.seconds, .tokens = share, .signature = th.signature, .replay = th.replay } });
        }
    }

    /// One step of the loop of `ru`. false: the run is over.
    // -----------------------------------------------------------------------
    //  Durable runs: going on after a restart
    // -----------------------------------------------------------------------

    /// Whether a call that began may simply run again: it only reads (a
    /// subagent is not: it would do its task twice).
    fn replaySafe(w: *Worker, name: []const u8) bool {
        if (std.mem.eql(u8, name, "delegate_task") or std.mem.eql(u8, name, "fork_agent")) return false;
        return w.st.riskOf(name) == .read;
    }

    /// After the server or this worker restarted: the run of `c` that was
    /// going on goes on from what the chat says (the hub asks, for a real
    /// model's run, and counted it in `c.run.resumes`).
    /// - The model was writing (thinking, text, a call): what it wrote stays
    ///   readable, nothing of it runs (its thinking is not sent back: it has
    ///   no signature), and the model is asked to go on.
    /// - Its calls were being looked at, run, or waited for: a call or
    ///   questions that wait for the user wait again; a call that did not
    ///   begin, or that only reads, runs; one that began and changes things
    ///   does not run again (the model is told, so it can check).
    fn resumeRun(w: *Worker, c: *Chat) void {
        if (w.runOf(c) != null) return;
        const st = c.run;
        if (!st.phase.busy()) return;
        const msgs = c.messages.items;
        // the run's first message: after the summary of the run before
        var first: u32 = 0;
        var i = msgs.len;
        while (i > 0) {
            i -= 1;
            if (msgs[i] == .summary) {
                first = @intCast(i + 1);
                break;
            }
        }
        // the last LLM call that ended (its footer)
        var after_turn: u32 = first;
        i = msgs.len;
        while (i > first) {
            i -= 1;
            if (msgs[i] == .turn) {
                after_turn = @intCast(i + 1);
                break;
            }
        }
        const ru = w.job_gpa.create(Run) catch return;
        ru.* = .{
            .arena = .init(w.job_gpa),
            .chat = c,
            .steps = &.{},
            .model = st.model,
            .thinking = st.thinking,
            .prompt_t0 = w.now() - st.prompt_elapsed,
            .prompt = st.prompt,
            .llm_mode = true,
            .phase = .llm_start,
            .first_msg = first,
            .calls = st.prompt.turns,
            .resumes = st.resumes,
        };
        const cut = switch (st.phase) {
            .thinking, .writing, .calling, .asking => true,
            else => false,
        };
        if (cut) {
            var k: usize = after_turn;
            while (k < c.messages.items.len) : (k += 1) {
                const index: u32 = @intCast(k);
                switch (c.messages.items[k]) {
                    .thinking => |th| if (!th.done) {
                        w.emit(.{ .thinking_done = .{ .chat = c.id, .index = index, .seconds = th.seconds, .tokens = th.tokens, .replay = false } });
                    },
                    .tool => |t0| if (t0.status == .running) {
                        var t = t0;
                        t.status = .failed;
                        t.output = "Not run: the server restarted while the model wrote this call.";
                        t.replay = false;
                        w.emit(.{ .tool_updated = .{ .chat = c.id, .index = index, .tool = t } });
                    },
                    .ask => |a| if (a.state == .pending) {
                        w.emit(.{ .ask_updated = .{ .chat = c.id, .index = index, .state = .cancelled, .answers = a.answers } });
                    },
                    else => {},
                }
            }
            w.push(c, .{ .notice = "*The server restarted while the model was answering: it is asked again.*" });
            w.pushUser(c, "(automatic) The server restarted while you were answering: your answer above may be cut off, and a call you were writing did not run. Go on from where you stopped.");
        } else {
            // what is left of the last answer's calls, in order
            var k: usize = first;
            while (k < c.messages.items.len) : (k += 1) {
                const index: u32 = @intCast(k);
                switch (c.messages.items[k]) {
                    .tool => |t0| {
                        if (t0.status != .running) continue;
                        if (t0.started and !w.replaySafe(t0.name)) {
                            var t = t0;
                            t.status = .failed;
                            t.output = "Interrupted: the server restarted while this ran. It may have done part of its work: check before running it again.";
                            w.emit(.{ .tool_updated = .{ .chat = c.id, .index = index, .tool = t } });
                            continue;
                        }
                        if (t0.started) {
                            var t = t0;
                            t.started = false;
                            w.emit(.{ .tool_updated = .{ .chat = c.id, .index = index, .tool = t } });
                        }
                        ru.queue.append(ru.mem(), index) catch {};
                    },
                    .ask => |a| if (a.state == .pending) ru.queue.append(ru.mem(), index) catch {},
                    else => {},
                }
            }
            if (ru.queue.items.len > 0) ru.phase = .llm_tools;
        }
        w.runs.append(w.gpa, ru) catch {
            w.freeRun(ru);
            return;
        };
        log.info("chat {d}: the run goes on after a restart ({d}), {d} call(s) left", .{ c.id, st.resumes, ru.queue.items.len });
        w.setStatus(ru, .running, "Going on after a restart");
    }

    fn tickRun(w: *Worker, ru: *Run) bool {
        if (ru.stop_requested) {
            w.endRun(ru, true);
            return false;
        }
        w.pollPreview(ru);
        if (ru.llm_mode) return w.tickLlm(ru);
        if (ru.step >= ru.steps.len) {
            w.endRun(ru, false);
            return false;
        }
        const t = w.now();
        const elapsed = t - ru.phase_t0;
        const speed = types.models[ru.model].speed;
        const step = ru.steps[ru.step];
        const chat_id = ru.chat.id;
        switch (ru.phase) {
            .start => {
                if (!ru.turn_open) w.openTurn(ru);
                ru.phase_t0 = t;
                ru.shown = 0;
                switch (step) {
                    .think => {
                        if (ru.thinking == .off) {
                            ru.step += 1;
                            return true;
                        }
                        w.runPush(ru, .{ .thinking = .{ .effort = ru.thinking, .done = false } });
                        ru.phase = .think;
                        w.setStatus(ru, .thinking, "Thinking");
                    },
                    .tool => |s| {
                        w.runPush(ru, .{ .tool = .{ .name = s.name, .lang = s.lang, .input = s.input } });
                        ru.phase = .gen;
                        w.setStatus(ru, .calling, ru.fmt("Calling {s}", .{s.name}));
                    },
                    .say => |text| {
                        var say = text;
                        if (std.mem.indexOf(u8, say, "{answers}") != null)
                            say = std.mem.replaceOwned(u8, ru.mem(), say, "{answers}", if (ru.answers_md.len > 0) ru.answers_md else "*(none)*") catch say;
                        if (std.mem.indexOf(u8, say, "{last_output}") != null)
                            say = std.mem.replaceOwned(u8, ru.mem(), say, "{last_output}", ru.last_output) catch say;
                        ru.say_text = say;
                        w.runPush(ru, .{ .agent = "" });
                        ru.phase = .stream;
                        w.setStatus(ru, .writing, "Writing");
                    },
                    .ask => |questions| {
                        const a = ru.mem().create(types.Ask) catch return true;
                        const answers = ru.mem().alloc(types.Answer, questions.len) catch return true;
                        @memset(answers, .{});
                        a.* = .{ .id = w.next_ask_id, .questions = questions, .answers = answers };
                        w.next_ask_id += 1;
                        w.runPush(ru, .{ .ask = a });
                        ru.ask_msg = ru.msg;
                        ru.phase = .ask_gen;
                        w.setStatus(ru, .asking, "Asking you");
                    },
                }
            },
            .ask_gen => {
                // the model writes the ask_user call; then the run waits
                if (elapsed < 0.4 / speed) return true;
                ru.llm += elapsed;
                const a = ru.chat.messages.items[ru.ask_msg.?].ask;
                for (a.questions) |q| {
                    ru.out_chars += q.header.len + q.text.len + q.placeholder.len + 40;
                    for (q.options) |o| ru.out_chars += o.label.len + o.description.len + 20;
                }
                ru.prompt.tools += 1;
                w.closeTurn(ru);
                ru.phase = .wait;
                ru.wait_t0 = t;
                w.setStatus(ru, .waiting_answer, "Waiting for you");
            },
            .wait, .approve, .llm_start, .llm_stream, .llm_tools, .hook => {},
            .think => {
                // the reasoning streams in over the duration of the step
                const s = step.think;
                const duration = s.seconds * ru.thinking.slowness() / speed;
                const frac = @min(1.0, elapsed / duration);
                const tokens: u64 = ru.thinking.budget() + s.text.len / 4;
                var n: usize = @intFromFloat(@as(f64, @floatFromInt(s.text.len)) * frac);
                // cut after a whole word, so no half Markdown mark ("2", "**") shows
                if (n < s.text.len) {
                    if (std.mem.lastIndexOfAny(u8, s.text[0..n], " \n")) |sp| n = sp;
                }
                if (frac >= 1.0) n = s.text.len;
                const cur_tokens: u64 = if (frac >= 1.0) tokens else @intFromFloat(@as(f64, @floatFromInt(tokens)) * frac);
                if (n > ru.shown or t - ru.last_emit >= 0.1 or frac >= 1.0) {
                    w.emit(.{ .thinking_delta = .{ .chat = chat_id, .index = ru.msg, .text = s.text[@min(ru.shown, n)..n], .seconds = elapsed, .tokens = cur_tokens } });
                    ru.shown = @max(ru.shown, n);
                    ru.last_emit = t;
                }
                if (frac >= 1.0) {
                    // done: it folds to one line, the answer comes next
                    w.emit(.{ .thinking_done = .{ .chat = chat_id, .index = ru.msg, .seconds = elapsed, .tokens = tokens } });
                    ru.llm += elapsed;
                    ru.think_tokens += tokens;
                    nextStep(ru);
                }
            },
            .gen => {
                // the model writes the call
                const s = step.tool;
                if (elapsed < 0.35 / speed) return true;
                ru.llm += elapsed;
                ru.out_chars += s.input.len + 60;
                var tool = curTool(ru);
                if (w.st.serverOf(s.name)) |si| {
                    const srv = w.st.mcp[si];
                    if (!srv.enabled) {
                        tool.status = .failed;
                        tool.output = ru.fmt("MCP server '{s}' is disabled: tool '{s}' is not available.\nEnable it in the MCP panel (Ctrl+M).", .{ srv.name, s.name });
                        w.updateTool(ru, tool);
                        ru.prompt.tools += 1;
                        ru.pending_in += 30;
                        w.closeTurn(ru);
                        nextStep(ru);
                        return true;
                    }
                }
                if (w.planActive(ru.chat) and llm.plan_refuses(&w.st, s.name)) {
                    w.denyTool(ru, llm.plan_refusal);
                    return true;
                }
                // permission: the mode and the rules decide, or the user does
                const approval, const rule = w.decide(ru.chat, s.name, s.input);
                tool.approval = approval;
                tool.rule = rule;
                w.updateTool(ru, tool);
                if (approval == .pending) {
                    ru.phase = .approve;
                    ru.wait_t0 = t;
                    w.setStatus(ru, .waiting_approval, "Needs approval");
                    w.startPreview(ru, tool);
                    return true;
                }
                w.startTool(ru);
            },
            .exec => {
                const s = step.tool;
                var result: ?tools.Result = null;
                if (ru.job != null) {
                    result = w.pollJob(ru, elapsed);
                    if (result == null) w.showProgress(ru, ru.msg, ru.job);
                } else if (elapsed >= s.seconds) {
                    result = .{ .output = s.output, .failed = s.fails };
                }
                const res = result orelse return true;
                ru.tool += elapsed;
                ru.last_output = res.output;
                var tool = curTool(ru);
                tool.output = res.output;
                if (std.mem.eql(u8, tool.name, "bash") or std.mem.eql(u8, tool.name, "python")) {
                    tool.output = w.bridgeFooter(ru.mem(), ru.chat.id, t - elapsed, tool.output);
                    tool.mcp_calls = w.bridgeCounts(ru.mem(), ru.chat.id, t - elapsed);
                }
                tool.images = res.images;
                tool.diff = res.diff;
                tool.activates = res.activates;
                tool.memory_undo = res.memory_undo;
                tool.note = "";
                tool.status = if (res.failed) .failed else .ok;
                tool.seconds = elapsed;
                w.noteFileTool(ru, tool, ru.msg);
                w.noteCommandEnd(ru, tool);
                w.updateTool(ru, tool);
                ru.prompt.tools += 1;
                ru.pending_in += res.output.len / 4 + 20;
                w.closeTurn(ru);
                nextStep(ru);
            },
            .stream => {
                // a few words per tick, cut on a UTF-8 boundary
                const text = ru.say_text;
                const chunk: usize = @intFromFloat(@max(4.0, 14.0 * speed));
                var n = @min(text.len, ru.shown + chunk);
                while (n < text.len and (text[n] & 0xC0) == 0x80) n += 1;
                w.emit(.{ .text_delta = .{ .chat = chat_id, .index = ru.msg, .text = text[ru.shown..n] } });
                ru.shown = n;
                if (n >= text.len) {
                    ru.llm += elapsed;
                    ru.out_chars += text.len;
                    w.closeTurn(ru);
                    nextStep(ru);
                }
            },
        }
        return true;
    }
};

/// The run's job slots: the mock's, then those of the calls that run.
fn jobSlot(ru: *Run, i: usize) ?*?Job {
    if (i == 0) return &ru.job;
    if (i - 1 < ru.execs.items.len) return &ru.execs.items[i - 1].job;
    return null;
}

fn isExec(ru: *const Run, msg: usize) bool {
    for (ru.execs.items) |e| if (e.msg == msg) return true;
    return false;
}

/// The result of the job in `slot`, once it is done (null: still running).
fn pollJobImpl(w: *Worker, ru: *Run, slot: *?Job, elapsed: f64) ?tools.Result {
    if (slot.* == null) return null;
    // the slot's own job (not a copy: it changes from mcp_start to mcp)
    const job = &slot.*.?;
    switch (job.*) {
        .child => |x| if (x.done) {
            slot.* = null;
            return x.result;
        },
        .remote => |x| if (x.done) {
            slot.* = null;
            return x.result;
        },
        .xwait => |x| if (x.done) {
            slot.* = null;
            return x.result;
        },
        .done => |r| {
            slot.* = null;
            return r;
        },
        .task_wait => |x| {
            const r = w.pollTaskWait(ru, x, elapsed) orelse return null;
            slot.* = null;
            return r;
        },
        .task_start => |x| {
            // (gone from the list: it has ended already)
            var err: []const u8 = "";
            if (w.taskRuntime(x.chat, x.id)) |t| {
                if (!t.started.load(.acquire)) return null;
                err = t.start_err;
            } else if (ru.chat.task(x.id)) |info| {
                if (info.told and info.state == .failed) err = info.why;
            }
            slot.* = null;
            if (err.len > 0) return .{ .output = ru.fmt("The task did not start: {s}", .{err}), .failed = true };
            const info = ru.chat.task(x.id);
            return .{ .output = ru.fmt("Background task {d} started: `{s}`{s}{s}. This call is over and it runs on by itself, with no time limit. You will get an automatic message when it ends. task_output reads what it wrote so far, task_stop stops it. If your next step needs it (a server to be up, a build to be done), task_wait waits for a line of its output or its end; otherwise tell the user it started, and end your turn unless there is other work: do not keep checking it.", .{
                x.id,
                if (info) |i| firstLine(i.command, 200) else "",
                if (info != null and info.?.host.len > 0) " on " else "",
                if (info) |i| i.host else "",
            }) };
        },
        .builtin => |j| {
            if (j.isDone()) {
                var output = ru.mem().dupe(u8, j.result.output) catch "";
                if (j.timed_out.load(.acquire)) output = timeoutNote(ru, j, output);
                // a long output: its file is the chat's from now on
                if (j.result.saved) |x| {
                    output = tools.adoptSaved(ru.mem(), w.io, ru.chat.id, x, output);
                    j.result.saved = null;
                }
                const images: []types.Image = ru.mem().alloc(types.Image, j.result.images.len) catch &.{};
                for (images, j.result.images) |*d, s| d.* = .{ .mime = ru.mem().dupe(u8, s.mime) catch "", .data = ru.mem().dupe(u8, s.data) catch "" };
                const r = tools.imagesFor(ru.mem(), types.models[ru.model].readsImages(), .{ .output = output, .failed = j.result.failed, .images = images, .diff = ru.mem().dupe(u8, j.result.diff) catch "" });
                slot.* = null;
                j.finish();
                return r;
            } else if (!j.cancelled.load(.acquire)) {
                const limit = if (j.timeout_s > 0) j.timeout_s else if (tools.isTransfer(j.name)) transfer_timeout else tool_timeout;
                if (elapsed > limit) j.timeOut(limit);
            }
        },
        .mcp => |call| {
            if (call.isDone()) {
                const images: []types.Image = ru.mem().alloc(types.Image, call.result.images.len) catch &.{};
                for (images, call.result.images) |*d, s| d.* = .{ .mime = ru.mem().dupe(u8, s.mime) catch "", .data = ru.mem().dupe(u8, s.data) catch "" };
                var output = ru.mem().dupe(u8, call.result.output) catch "";
                if (call.result.saved) |x| {
                    output = tools.adoptSaved(ru.mem(), w.io, ru.chat.id, x, output);
                    call.result.saved = null;
                }
                const r = tools.imagesFor(ru.mem(), types.models[ru.model].readsImages(), .{ .output = output, .failed = call.result.failed, .images = images });
                slot.* = null;
                call.finish();
                return r;
            } else if (elapsed > tool_timeout) call.cancel();
        },
        .mcp_start => |x0| blk: {
            // its server restarted meanwhile (its variables changed...): the
            // call waits for the new one (the old client is not looked at)
            var x = x0;
            const live = for (w.mcp_clients.items) |c| {
                if (c == x.client) break true;
            } else for (w.mcp_wt.items) |o| {
                if (o.client == x.client) break true;
            } else false;
            if (!live and x.server.len > 0) {
                const now_c = (if (w.mcpTargetFor(ru.chat, ru.fmt("{s}__", .{x.server}))) |t| t.client else null) orelse {
                    slot.* = null;
                    return .{ .output = ru.fmt("The MCP server '{s}' is not running (it was stopped, or turned off).", .{x.server}), .failed = true };
                };
                x.client = now_c;
                job.* = .{ .mcp_start = x };
            }
            break :blk switch (x.client.getState()) {
            .ready => {
                if (x.client.callTool(x.tool, x.input)) |call| {
                    job.* = .{ .mcp = call };
                } else |err| {
                    slot.* = null;
                    return .{ .output = ru.fmt("MCP call failed: {t}", .{err}), .failed = true };
                }
            },
            .failed => {
                slot.* = null;
                return .{ .output = ru.fmt("The MCP server '{s}' did not start: {s}", .{ x.client.name, x.client.status }), .failed = true };
            },
            .starting => {},
        };
        },
    }
    return null;
}

/// A server's command for a worktree: the workspace's folder in its
/// arguments made the worktree's folder (a server told which folder to
/// serve: that one).
fn worktreeArgv(a: Allocator, argv: []const []const u8, root: []const u8, folder: []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, argv.len);
    for (out, argv) |*d, s| {
        d.* = s;
        if (root.len == 0) continue;
        d.* = try std.mem.replaceOwned(u8, a, s, root, folder);
        // (the same folder written with "/")
        const fwd = try std.mem.replaceOwned(u8, a, root, "\\", "/");
        if (!std.mem.eql(u8, fwd, root)) d.* = try std.mem.replaceOwned(u8, a, d.*, fwd, try std.mem.replaceOwned(u8, a, folder, "\\", "/"));
    }
    return out;
}

fn sameArgv(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// `s` on one line for a glance: up to its first line break, at most `max`
/// bytes (cut on a character).
fn glanceCut(s0: []const u8, max: usize) []const u8 {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    var end = @min(std.mem.indexOfAny(u8, s, "\r\n") orelse s.len, max);
    while (end > 0 and end < s.len and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

pub fn firstLine(s: []const u8, max: usize) []const u8 {
    const nl = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    var end = @min(nl, max);
    while (end < s.len and end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// A chat title from the first prompt: its first line, cut after a word.
fn agoText(ru: *Run, ms: i64) []const u8 {
    const s = @divTrunc(@max(ms, 0), 1000);
    if (s < 60) return ru.fmt("{d} s", .{s});
    if (s < 3600) return ru.fmt("{d} min", .{@divTrunc(s, 60)});
    return ru.fmt("{d} h", .{@divTrunc(s, 3600)});
}

fn titleFrom(gpa: Allocator, prompt: []const u8, max: usize) []const u8 {
    const line = firstLine(prompt, 1000);
    if (line.len <= max) return gpa.dupe(u8, line) catch line;
    var end = max;
    while (end > max / 2 and line[end] != ' ') end -= 1;
    const cut = std.mem.trimEnd(u8, line[0..end], " .,;:");
    return std.fmt.allocPrint(gpa, "{s}...", .{cut}) catch cut;
}

fn jstr(v: std.json.Value, name: []const u8) []const u8 {
    if (v != .object) return "";
    const x = v.object.get(name) orelse return "";
    return if (x == .string) x.string else "";
}

fn jnum(v: std.json.Value, name: []const u8) ?f64 {
    if (v != .object) return null;
    const x = v.object.get(name) orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |fl| fl,
        else => null,
    };
}
