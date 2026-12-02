//! The hub: what the clients talk to. It owns the state and the event log,
//! the workspaces and chats (admin commands), the MCP servers and the
//! permission rules. The agent loops and the tools run in workers, one per
//! workspace (agent.zig), that the hub starts when a chat of the workspace
//! needs one and supervises (see protocol/worker.zig for what they say).
//!
//! Every change goes through `emit`: the event is applied to the state,
//! logged (in memory, and in a file when the hub has a data folder), sent to
//! the subscribed clients, and to the workers it concerns (except the one it
//! came from).
//!
//! Memory: the state and the log live in `data`, an arena that `compact`
//! replaces (the log is rewritten as the events that make the state as it
//! is, under a new log id: the clients start over from it). A request or a
//! worker's line is decoded in `scratch`, reset when the next one comes.
//! What a client is sent is copied in its Sink's own arena, reset once it
//! was sent. Admin data (names, MCP reports) stays in `gpa` for good.
//!
//! Not thread-safe: the host (server main.zig, or inproc.zig) calls it from
//! one task at a time. Each client is a `Sink`. How a worker is started is
//! the host's business (`Spawner`): a process, or an object in this process.

const models_mod = @import("models.zig");
const std = @import("std");
const heap = @import("heap");
const builtin = @import("builtin");
const protocol = @import("protocol");
const scripts = @import("scripts.zig");
const tools = @import("tools.zig");
const secret_store = @import("secret_store.zig");
const memory = @import("memory.zig");
const pastchats = @import("pastchats.zig");
const llm = @import("llm.zig");
const master = @import("master.zig");
const modeltest = @import("modeltest.zig");
const toolbox = @import("toolbox.zig");
const teams = @import("teams.zig");
const templates = @import("templates.zig");
const docs = @import("docs.zig");
const stt = @import("stt.zig");

const types = protocol.types;
const wire = protocol.worker;
const Event = protocol.Event;
const Chat = protocol.Chat;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.hub);

/// The tools a new log starts with: the agent's own (built-in, real when
/// the workspace has a folder), and simulated ones. Real MCP servers are
/// added with `mcp_add`.
const default_mcp = [_]types.McpServer{
    .{ .name = "filesystem", .transport = "builtin", .description = "Read, search and edit files of the workspace", .tools = &.{ "read_file", "edit_file", "write_file", "list_dir", "grep", "glob" }, .schema_tokens = 2700 },
    .{ .name = "shell", .transport = "builtin", .description = "Run commands in a terminal", .tools = &.{"bash"}, .schema_tokens = 920 },
    .{ .name = "python", .transport = "builtin", .description = "A Python interpreter that keeps its variables between calls, here or on an SSH host", .tools = &.{"python"}, .schema_tokens = 520 },
    .{ .name = "ssh", .transport = "builtin", .description = "Run commands on the hosts set up in the SSH panel, and copy files to and from them", .tools = &.{ "ssh", "ssh_upload", "ssh_download", "ssh_run_script" }, .schema_tokens = 1300 },
    .{ .name = "web", .transport = "builtin", .description = "Fetch web pages as text (asks before each new site); search the web (Tavily: needs TAVILY_API_KEY where the server runs)", .tools = &.{ "web_fetch", "web_search" }, .schema_tokens = 720 },
    .{ .name = "github", .transport = "mock", .description = "Issues, pull requests, reviews (simulated)", .tools = &.{ "list_issues", "create_pr", "get_pr_diff", "comment" }, .schema_tokens = 3400 },
    .{ .name = "web-search", .transport = "mock", .description = "Search the web and fetch pages (simulated)", .tools = &.{ "search", "fetch" }, .schema_tokens = 1100, .enabled = false },
    .{ .name = "postgres", .transport = "mock", .description = "Query the dev database, read only (simulated)", .tools = &.{ "query", "list_tables" }, .schema_tokens = 760, .enabled = false },
};

/// One connected client: what to send it.
pub const Sink = struct {
    id: u32,
    outbox: std.ArrayList([]const u8) = .empty,
    /// Receives the events (after `subscribe`).
    subscribed: bool = false,
    /// Gets the events about every chat's messages; false (the app): only
    /// about the chats in `open` (Command.subscribe `all`, chat_open).
    all: bool = true,
    open: std.ArrayList(u32) = .empty,
    /// The outbox and its lines; reset after a drain was sent.
    mem: std.heap.ArenaAllocator = .init(heap.gpa),
    drained: bool = false,
};

/// The log is compacted when it has this many events, and twice as many as
/// after the last compaction.
pub const compact_min_events = 20_000;

/// A running worker, as the host gives it to the hub.
pub const WorkerPort = struct {
    ctx: *anyopaque,
    /// One line (without '\n').
    send: *const fn (ctx: *anyopaque, line: []const u8) void,
    /// Asks it to exit (after a `shutdown` line was sent).
    stop: *const fn (ctx: *anyopaque) void,
    pid: u32 = 0,
};

pub const Spawner = struct {
    ctx: *anyopaque,
    spawn: *const fn (ctx: *anyopaque, workspace: u32) anyerror!WorkerPort,
};

const Slot = struct {
    workspace: u32,
    port: WorkerPort,
    /// Its workspace's interrupted runs were sent on to it: once per worker
    /// (a client that started it before the first tick, then the tick, would
    /// count a resume twice).
    resumed: bool = false,
};

pub const Options = struct {
    /// Folder of the event log ("events.jsonl", "log_id"). null: in memory only.
    data_dir: ?[]const u8 = null,
    /// A new log starts with the sample workspaces.
    seed: bool = true,
    /// And, first, a chat with this many prompts of history (AGENT_DEMO_LONG:
    /// measuring the UI with hours of history). 0: none.
    seed_long: u32 = 0,
    /// Every line written to the log is flushed to the disk (fsync) before
    /// the server goes on: nothing is lost on a power cut, at the cost of a
    /// disk write per event (streamed text is saved about once a second).
    fsync: bool = false,
};

/// The client ids of the master agent's commands carry this bit.
const master_client: u32 = 0x8000_0000;
/// The client ids of another workspace's agent's messages (message_chat)
/// carry this bit (the rest: a key of Hub.xreqs).
const xws_client: u32 = 0x4000_0000;
/// How many requests between workspaces may lead to a chat (A asks B, B asks
/// C: no further).
const max_hops = 2;

/// A message_chat waiting for its reply: whose call it is.
const XReq = struct { key: u32, workspace: u32, req: u32 };

/// Which workers an event concerns.
const Scope = union(enum) { all, none, workspace: u32 };

const SshTest = struct { sink: u32, id: u32, job: *tools.Job };
const ModelTest = struct { sink: u32, id: u32, t: *modeltest.Test };
const no_providers: llm.Configs = .{};

const McpReport = struct {
    server: []const u8,
    workspace: u32,
    defs: []const types.McpTool,
    status: []const u8,
    ready: bool,
    seq: u64,
};

pub const Hub = struct {
    gpa: Allocator,
    io: std.Io,
    st: protocol.State,
    /// Every event, encoded (a ServerMsg line): what `subscribe` replays.
    log: std.ArrayList([]const u8) = .empty,
    /// The seq of each event of the log.
    log_seq: std.ArrayList(u64) = .empty,
    /// The scope of each event of the log (what a new worker gets).
    log_scope: std.ArrayList(Scope) = .empty,
    /// The chats waiting for the user, since when (checkUnattended).
    waiting_since: std.ArrayList(struct { chat: u32, ms: i64 }) = .empty,
    /// When a client was last seen connected (ms).
    last_client_ms: i64 = 0,
    /// models_reload (the server sets it; null: in-process, not offered).
    reload_models: ?*const fn (std.mem.Allocator, std.Io) models_mod.Registry = null,
    /// Bytes of the log that belong to chats removed since the last
    /// compaction: past a quarter of the log, it is compacted (`compact_due`).
    dead_bytes: usize = 0,
    compact_due: bool = false,
    /// The log was compacted at this seq: a client older than it starts over
    /// (protocol.Hello.base). Kept in "log_base" beside the log.
    base_seq: u64 = 0,
    /// What streamed (live) and is not in the log yet.
    pending: std.ArrayList(Pending) = .empty,
    /// Runs that were interrupted (restart, worker gone) go on at the next
    /// tick (startResumes).
    resume_due: bool = false,
    /// Each line of the log goes to the disk before the server goes on
    /// (Options.fsync).
    fsync: bool = false,
    log_id: []const u8 = "memory",
    log_file: ?std.Io.File = null,
    log_offset: u64 = 0,
    sinks: std.ArrayList(*Sink) = .empty,
    next_sink: u32 = 1,
    /// The "client" of the master agent's commands (never subscribed).
    master_sink: *Sink = undefined,
    /// message_chat calls waiting for the target's reply.
    xreqs: std.ArrayList(XReq) = .empty,
    next_xreq: u32 = 1,
    workers: std.ArrayList(*Slot) = .empty,
    /// What each workspace's worker found of each real MCP server (each
    /// runs its own copy, in its own folder).
    mcp_reports: std.ArrayList(McpReport) = .empty,
    spawner: Spawner,
    next_id: u32 = 1,
    next_inbox_id: u64 = 1,
    next_goal_id: u64 = 1,
    next_routine_id: u64 = 1,
    next_followup_id: u64 = 1,
    followup_next_check: i64 = 0,
    budget_daily_warned_day: i64 = 0,
    budget_monthly_warned_key: i64 = 0,
    /// Override for <data>/goals (tests).
    goals_dir: []const u8 = "",
    /// Override for <data>/workspaces (managed Topic folders; tests).
    workspaces_dir: []const u8 = "",
    /// Override for <data>/toolbox (tests).
    toolbox_dir: []const u8 = "",
    /// Override for <data>/templates (tests).
    templates_dir: []const u8 = "",
    /// The state and the log (see the top).
    data: *std.heap.ArenaAllocator,
    scratch: *std.heap.ArenaAllocator,
    /// The data folder (the log's files), if any.
    data_dir: ?[]const u8 = null,
    /// Events in the log after the last compaction (or the start).
    compacted_len: usize = 0,
    // the master agent's triggers
    /// What to tell it (sent as one prompt when its chat is idle).
    master_notes: std.ArrayList([]const u8) = .empty,
    /// Chats noted as waiting (until they wait no more).
    master_waiting: std.ArrayList(u32) = .empty,
    master_last_sent: i64 = std.math.minInt(i64) / 2,
    master_next_check: i64 = 0,
    /// When checkDreams looks again (once a minute).
    dream_next_check: i64 = 0,
    /// When checkInbox looks again (expiry + opt-in auto-pickup, once a minute).
    inbox_next_check: i64 = 0,
    /// When checkRoutines looks again (once a minute).
    routine_next_check: i64 = 0,
    /// Enterprise Microsoft Teams bridge state (adaptive polling, backoff, tokens, loop prevention).
    teams_next_poll: i64 = 0,
    m365_prep_next_check: i64 = 0,
    teams_backoff_until: i64 = 0,
    teams_access_token: []const u8 = "",
    teams_token_expires_ms: i64 = 0,
    teams_state_loaded: bool = false,
    teams_sent_ids: std.ArrayList([]const u8) = .empty,
    teams_seen_ids: std.ArrayList([]const u8) = .empty,
    teams_msg_map: std.ArrayList(teams.MsgCorrelation) = .empty,
    teams_deltas: std.ArrayList(teams.DeltaCursor) = .empty,
    teams_pending: std.ArrayList(teams.PendingApproval) = .empty,
    teams_pending_followups: std.ArrayList(teams.PendingFollowUp) = .empty,
    teams_prepped_events: std.ArrayList([]const u8) = .empty,
    teams_linked_chats: std.ArrayList(u32) = .empty,
    teams_code_seq: u64 = 1,
    /// The last event of each chat (its progress), and the chats the master
    /// was told are stalled (until they move again): checkStalled.
    progress: std.AutoHashMapUnmanaged(u32, i64) = .empty,
    stalled_said: std.AutoHashMapUnmanaged(u32, void) = .empty,
    stall_next_check: i64 = 0,
    /// The ssh hosts' passwords and passphrases, by name: the `secrets` file
    /// of the data folder (encrypted), sent to the workers, never logged.
    ssh_secrets: std.ArrayList(secret_store.Entry) = .empty,
    /// ssh_host_test calls going on (answered on a tick, when done).
    ssh_tests: std.ArrayList(SshTest) = .empty,
    /// model_test calls going on (answered on a tick, when done).
    model_tests: std.ArrayList(ModelTest) = .empty,
    /// The providers' keys and addresses (model_test; the host's).
    providers: *const llm.Configs = &no_providers,
    /// Tests: the time (ms), set by hand.
    fake_ms: ?i64 = null,
    /// The memory's folder ("": <data>/memory, or a temporary one).
    memory_dir: []const u8 = "",

    pub fn create(gpa: Allocator, io: std.Io, spawner: Spawner, options: Options) !*Hub {
        const h = try gpa.create(Hub);
        const data = try gpa.create(std.heap.ArenaAllocator);
        data.* = .init(heap.gpa);
        const scratch = try gpa.create(std.heap.ArenaAllocator);
        scratch.* = .init(heap.gpa);
        h.* = .{ .gpa = gpa, .io = io, .st = .init(data.allocator()), .spawner = spawner, .data = data, .scratch = scratch, .data_dir = options.data_dir, .fsync = options.fsync };
        h.master_sink = try gpa.create(Sink);
        h.master_sink.* = .{ .id = master_client };
        if (options.data_dir) |dir| try h.openLog(dir);
        if (options.data_dir) |dir| h.loadSecrets(dir);
        // (the names the log says against the secrets file: that one wins)
        if (h.log.items.len > 0) h.syncMcpSecretNames();
        // tokens written in an HTTP server's headers before ${NAME}: into the store
        if (h.log.items.len > 0) h.moveHeaderSecrets();
        if (h.log.items.len == 0) {
            h.emit(.{ .mcp_servers = .{ .servers = &default_mcp } }, null);
            h.emit(.{ .permissions = .{ .mode = .ask_writes, .rules = &.{} } }, null);
            if (options.seed_long > 0) h.seedLong(options.seed_long);
            if (options.seed) h.seed();
        } else {
            h.upgradeBuiltins();
            // the real MCP servers ran in those workers: not running now (their
            // tools stay known; the next worker starts them again)
            var stale = false;
            for (h.st.mcp) |srv| if (srv.isReal() and srv.status.len > 0) {
                stale = true;
            };
            if (stale) {
                const servers: []types.McpServer = h.gpa.dupe(types.McpServer, h.st.mcp) catch &.{};
                for (servers) |*srv| if (srv.isReal()) {
                    srv.status = "";
                };
                if (servers.len > 0) h.emit(.{ .mcp_servers = .{ .servers = servers } }, null);
            }
            // the workers of the last life are gone; their runs go on (a real
            // model's: their workers start at the first tick) or stop
            for (h.st.workspaces.items) |ws| {
                if (ws.worker != .stopped) h.emit(.{ .worker_status = .{ .workspace = ws.id, .state = .stopped } }, null);
                h.recoverOrResume(ws.id, "*The server restarted during this run: it was stopped.*");
            }
        }
        h.compacted_len = h.log.items.len;
        return h;
    }

    /// Where the state and the log allocate.
    fn mem(h: *Hub) Allocator {
        return h.data.allocator();
    }

    /// The start of a request or of a worker's line: the last one's scratch
    /// memory is freed; the log is compacted when it is due.
    fn beginCall(h: *Hub) void {
        _ = h.scratch.reset(.retain_capacity);
        if (h.compact_due or (h.log.items.len >= compact_min_events and h.log.items.len >= 2 * h.compacted_len)) {
            h.compact_due = false;
            h.compact() catch |err| log.warn("compaction failed: {t}", .{err});
        }
    }

    /// The first message to a client.
    pub fn hello(h: *Hub) protocol.Hello {
        return .{ .server = "agent-server", .version = protocol.version, .log_id = h.log_id, .seq = h.st.seq, .base = h.base_seq, .models = types.models, .model_errors = llm.models.active.errors };
    }

    /// A new client; its outbox starts with `hello`.
    pub fn attach(h: *Hub) !*Sink {
        const sink = try h.gpa.create(Sink);
        sink.* = .{ .id = h.next_sink };
        h.next_sink += 1;
        try h.sinks.append(h.gpa, sink);
        h.send(sink, h.encode(protocol.ServerMsg{ .hello = h.hello() }));
        return sink;
    }

    /// A log from an older server: its built-in groups as they are now (new
    /// tools, a new group), each keeping whether it is enabled.
    fn upgradeBuiltins(h: *Hub) void {
        var servers: std.ArrayList(types.McpServer) = .empty;
        var changed = false;
        for (h.st.mcp) |srv| {
            var s = srv;
            if (std.mem.eql(u8, srv.transport, "builtin")) for (default_mcp) |d| {
                if (!std.mem.eql(u8, d.name, srv.name)) continue;
                if (d.tools.len != srv.tools.len or d.schema_tokens != srv.schema_tokens or !std.mem.eql(u8, d.description, srv.description)) {
                    s = d;
                    s.enabled = srv.enabled;
                    changed = true;
                }
            };
            servers.append(h.gpa, s) catch return;
        }
        for (default_mcp) |d| {
            if (!std.mem.eql(u8, d.transport, "builtin")) continue;
            const have = for (h.st.mcp) |srv| {
                if (std.mem.eql(u8, srv.name, d.name)) break true;
            } else false;
            if (have) continue;
            // (after the other built-in groups, before the MCP servers)
            var at: usize = 0;
            for (servers.items, 0..) |srv, i| if (std.mem.eql(u8, srv.transport, "builtin")) {
                at = i + 1;
            };
            servers.insert(h.gpa, at, d) catch return;
            changed = true;
        }
        if (changed) {
            log.info("the built-in tools changed: the list of tool groups is updated", .{});
            h.emit(.{ .mcp_servers = .{ .servers = servers.items } }, null);
        }
    }

    pub fn detach(h: *Hub, sink: *Sink) void {
        for (h.sinks.items, 0..) |s, i| if (s == sink) {
            _ = h.sinks.orderedRemove(i);
            // its outbox (a whole snapshot of the state after subscribe)
            sink.outbox = .empty;
            sink.mem.deinit();
            sink.mem = .init(heap.gpa);
            return;
        };
    }

    /// A process that ends, in a leak check: all the hub owns but `h.gpa`'s.
    pub fn freeForLeakCheck(h: *Hub) void {
        for (h.sinks.items) |s| s.mem.deinit();
        h.master_sink.mem.deinit();
        h.data.deinit();
        h.scratch.deinit();
    }

    /// The lines to send to the client since the last call.
    /// (They are valid until the next drain or send to this sink.)
    pub fn drain(h: *Hub, sink: *Sink) []const []const u8 {
        _ = h;
        if (sink.drained) {
            sink.outbox = .empty;
            _ = sink.mem.reset(.retain_capacity);
            sink.drained = false;
        }
        const lines = sink.outbox.items;
        sink.outbox = .empty;
        sink.drained = true;
        return lines;
    }

    fn send(h: *Hub, sink: *Sink, line: []const u8) void {
        _ = h;
        if (line.len == 0) return;
        // the lines drained before were sent: their memory goes
        if (sink.drained) {
            sink.outbox = .empty;
            _ = sink.mem.reset(.retain_capacity);
            sink.drained = false;
        }
        const a = sink.mem.allocator();
        sink.outbox.append(a, a.dupe(u8, line) catch return) catch {};
    }

    /// In scratch memory (until the next request or worker line).
    fn encode(h: *Hub, v: anytype) []const u8 {
        return protocol.encode(h.scratch.allocator(), v) catch "";
    }

    /// The size of the log in memory: all that one client may be sent at once.
    pub fn logBytes(h: *const Hub) usize {
        var n: usize = 0;
        for (h.log.items) |line| n += line.len;
        return n;
    }

    /// A copy in `gpa` (kept for good) of what came in scratch memory.
    fn keep(h: *Hub, comptime T: type, v: T) T {
        const json = protocol.encode(h.scratch.allocator(), v) catch return v;
        return protocol.decode(T, h.gpa, json) catch v;
    }

    /// Applies the event, logs it, and sends it to the clients and workers.
    /// `origin`: the worker that made it (it has it already).
    /// Text and thinking deltas are live (emitLive); before any other event
    /// of a chat, what streamed in it goes in the log (the order holds).
    pub fn emit(h: *Hub, ev: Event, origin: ?*Slot) void {
        switch (ev) {
            .text_delta, .thinking_delta => return h.emitLive(ev),
            // (its chats go with it)
            .workspace_removed => h.flushAll(),
            else => if (ev.chatId()) |chat| h.flushChat(chat),
        }
        var ev2 = ev;
        var was_busy = false;
        var was_waiting_approval = false;
        if (ev == .run_status) if (h.st.chat(ev.run_status.chat)) |c| {
            was_busy = c.run.phase.busy();
            was_waiting_approval = c.run.phase == .waiting_approval;
            // the chat's total so far: a client that has not loaded it has none
            ev2.run_status.status.total = c.totalCost();
            ev2.run_status.status.total_unknown = c.cost_unknown;
        };
        h.emitSeq(ev2, origin);
        // when it came (the structure adds the time since to the run's times)
        if (ev == .run_status) if (h.st.chat(ev.run_status.chat)) |c| {
            c.run_at = @as(f64, @floatFromInt(h.clock())) / 1000;
            if (!was_waiting_approval and ev.run_status.status.phase == .waiting_approval) {
                h.teamsNotifyApproval(c);
            }
        };
        if (ev == .chat_removed) {
            _ = h.progress.remove(ev.chat_removed.chat);
            _ = h.stalled_said.remove(ev.chat_removed.chat);
        } else if (ev.chatId()) |id| h.noteProgress(id);
        if (was_busy and ev.run_status.status.phase == .idle) {
            h.markUnread(ev.run_status.chat);
            h.requestEnded(ev.run_status.chat);
            h.dreamEnded(ev.run_status.chat);
            h.inboxChatEnded(ev.run_status.chat);
            h.routineChatEnded(ev.run_status.chat);
            h.teamsChatEnded(ev.run_status.chat);
        }
        // a watch found something: the chat is marked, wherever the user is
        if (ev == .watch_record and ev.watch_record.record.notify) h.markUnread(ev.watch_record.chat);
    }

    /// A run of the user's chat ended: unread until someone looks at it
    /// (Command.chat_seen). Kept in the log: a client that comes back later,
    /// after a restart of the app or of the server, still sees it.
    fn markUnread(h: *Hub, chat: u32) void {
        const c = h.st.chat(chat) orelse return;
        if (c.parent != 0 or c.unread) return;
        h.emitSeq(.{ .chat_unread = .{ .chat = chat, .unread = true } }, null);
    }

    /// An event with a seq: applied, logged, sent.
    fn emitSeq(h: *Hub, ev: Event, origin: ?*Slot) void {
        const scope = h.scopeOf(ev);
        const seq = h.st.seq + 1;
        // the state keeps a copy of the event in its own memory (the event
        // may point into a request's scratch memory)
        const line = protocol.encode(h.mem(), protocol.ServerMsg{ .event = .{ .seq = seq, .ev = ev } }) catch return;
        const copy = protocol.decode(protocol.ServerMsg, h.mem(), line) catch return;
        h.st.apply(seq, copy.event.ev) catch |err| {
            log.warn("event {t} of chat {?d} (message {d}) not applied: {t}", .{ ev, ev.chatId(), if (ev == .message_added) ev.message_added.index else 0, err });
            return;
        };
        h.log.append(h.mem(), line) catch {};
        h.log_seq.append(h.mem(), seq) catch {};
        h.log_scope.append(h.mem(), scope) catch {};
        h.watchForMaster(copy.event.ev);
        if (h.log_file) |f| {
            if (f.writePositionalAll(h.io, line, h.log_offset)) {
                h.log_offset += line.len;
                if (f.writePositionalAll(h.io, "\n", h.log_offset)) {
                    h.log_offset += 1;
                    if (h.fsync) f.sync(h.io) catch |err| log.err("events.jsonl: fsync failed ({t})", .{err});
                } else |err| log.err("events.jsonl: write failed ({t})", .{err});
            } else |err| log.err("events.jsonl: write failed ({t})", .{err});
        }
        for (h.sinks.items) |sink| {
            if (sink.subscribed and wants(sink, ev)) h.send(sink, line);
        }
        // a ServerMsg event line is also a ToWorker event line
        for (h.workers.items) |slot| {
            if (slot == origin) continue;
            if (h.concerns(scope, slot.workspace)) slot.port.send(slot.port.ctx, line);
        }
    }

    // -----------------------------------------------------------------------
    //  Streaming: live deltas, saved in the log about once a second
    // -----------------------------------------------------------------------

    /// The text or thinking of a message, from `start` on, streamed and not
    /// in the log yet.
    const Pending = struct { chat: u32, index: u32, start: u32, since_ms: i64 };

    /// At most this long between a delta and the event that saves it.
    const save_after_ms = 1000;

    /// The text so far of a message that streams (an agent's text, thinking).
    fn streamText(h: *Hub, chat: u32, index: u32) ?[]const u8 {
        const c = h.st.chat(chat) orelse return null;
        if (index >= c.messages.items.len) return null;
        return switch (c.messages.items[index]) {
            .agent => |text| text,
            .thinking => |t| t.text,
            else => null,
        };
    }

    /// A text or thinking delta (from a worker): applied and sent to the
    /// clients at once, with its place in the text (`at`); not logged, not
    /// numbered. The log gets it with the others of its message (flushAt).
    /// The other workers (the master agent's) get the saved one.
    fn emitLive(h: *Hub, ev0: Event) void {
        var ev = ev0;
        const chat: u32, const index: u32 = switch (ev) {
            .text_delta => |x| .{ x.chat, x.index },
            .thinking_delta => |x| .{ x.chat, x.index },
            else => unreachable,
        };
        // another message of the chat streamed before this one: it is done
        var i: usize = 0;
        while (i < h.pending.items.len) {
            const p = h.pending.items[i];
            if (p.chat == chat and p.index != index) h.flushAt(i) else i += 1;
        }
        const len: u32 = @intCast((h.streamText(chat, index) orelse {
            log.warn("delta for a message that does not stream (chat {d}, message {d})", .{ chat, index });
            return;
        }).len);
        const at: u32 = switch (ev) {
            .text_delta => |*x| blk: {
                if (x.at == null) x.at = len;
                break :blk x.at.?;
            },
            .thinking_delta => |*x| blk: {
                if (x.at == null) x.at = len;
                break :blk x.at.?;
            },
            else => unreachable,
        };
        h.st.applyLive(ev) catch |err| {
            log.warn("live {t} not applied: {t}", .{ ev, err });
            return;
        };
        h.noteProgress(chat);
        const known = for (h.pending.items) |p| {
            if (p.chat == chat and p.index == index) break true;
        } else false;
        if (!known) h.pending.append(h.gpa, .{ .chat = chat, .index = index, .start = at, .since_ms = h.clock() }) catch {};
        const line = h.encode(protocol.ServerMsg{ .live = ev });
        for (h.sinks.items) |sink| {
            if (sink.subscribed and wants(sink, ev)) h.send(sink, line);
        }
        h.flushOlder(save_after_ms);
    }

    /// The live text of pending `i` goes in the log, as one delta.
    fn flushAt(h: *Hub, i: usize) void {
        const p = h.pending.orderedRemove(i);
        const c = h.st.chat(p.chat) orelse return;
        if (p.index >= c.messages.items.len) return;
        switch (c.messages.items[p.index]) {
            .agent => |text| if (p.start < text.len) h.emitSeq(.{ .text_delta = .{
                .chat = p.chat,
                .index = p.index,
                .text = text[p.start..],
                .at = p.start,
            } }, null),
            .thinking => |t| if (p.start < t.text.len) h.emitSeq(.{ .thinking_delta = .{
                .chat = p.chat,
                .index = p.index,
                .text = t.text[p.start..],
                .seconds = t.seconds,
                .tokens = t.tokens,
                .at = p.start,
            } }, null),
            else => {},
        }
    }

    fn flushChat(h: *Hub, chat: u32) void {
        var i: usize = 0;
        while (i < h.pending.items.len) {
            if (h.pending.items[i].chat == chat) h.flushAt(i) else i += 1;
        }
    }

    /// What streamed at least `ms` ago (the tick, and each delta).
    fn flushOlder(h: *Hub, ms: i64) void {
        const now = h.clock();
        var i: usize = 0;
        while (i < h.pending.items.len) {
            if (now - h.pending.items[i].since_ms >= ms) h.flushAt(i) else i += 1;
        }
    }

    fn flushAll(h: *Hub) void {
        while (h.pending.items.len > 0) h.flushAt(0);
    }

    /// Whether a log line (a ServerMsg event) is about a chat's messages,
    /// from its start: {"event":{"seq":N,"ev":{"<tag>":
    fn isContentLine(line: []const u8) bool {
        const key = "\"ev\":{\"";
        const at = std.mem.indexOf(u8, line, key) orelse return false;
        const rest = line[at + key.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse return false;
        const tag = std.meta.stringToEnum(std.meta.Tag(Event), rest[0..end]) orelse return false;
        return switch (tag) {
            .message_added, .text_delta, .thinking_delta, .thinking_done, .tool_updated, .ask_updated, .chat_context => true,
            else => false,
        };
    }

    /// Whether the client gets the event: every one, or (it loads chats on
    /// demand) the message events only of the chats it opened.
    fn wants(sink: *const Sink, ev: Event) bool {
        if (sink.all or !ev.isContent()) return true;
        const id = ev.chatId() orelse return true;
        return std.mem.indexOfScalar(u32, sink.open.items, id) != null;
    }

    /// A client that subscribed while messages stream: their text since the
    /// last saved part (the log it was sent stops there).
    fn sendStreaming(h: *Hub, sink: *Sink) void {
        for (h.pending.items) |p| {
            if (!sink.all and std.mem.indexOfScalar(u32, sink.open.items, p.chat) == null) continue;
            const text = h.streamText(p.chat, p.index) orelse continue;
            if (p.start >= text.len) continue;
            const c = h.st.chat(p.chat) orelse continue;
            const ev: Event = switch (c.messages.items[p.index]) {
                .agent => .{ .text_delta = .{ .chat = p.chat, .index = p.index, .text = text[p.start..], .at = p.start } },
                .thinking => |t| .{ .thinking_delta = .{ .chat = p.chat, .index = p.index, .text = text[p.start..], .seconds = t.seconds, .tokens = t.tokens, .at = p.start } },
                else => continue,
            };
            h.send(sink, h.encode(protocol.ServerMsg{ .live = ev }));
        }
    }

    /// Whether the worker of `workspace` gets the event (the master agent's
    /// gets them all).
    fn concerns(h: *Hub, scope: Scope, workspace: u32) bool {
        return switch (scope) {
            .all => true,
            .none => false,
            .workspace => |id| id == workspace or h.isMaster(workspace),
        };
    }

    fn isMaster(h: *Hub, workspace: u32) bool {
        return if (h.st.workspace(workspace)) |ws| ws.master else false;
    }

    // -----------------------------------------------------------------------
    //  Compaction
    // -----------------------------------------------------------------------

    /// The events that make `st` as it is, from nothing: the MCP servers and
    /// the permissions, then each workspace with its chats and their
    /// messages as they are now (not the deltas that wrote them).
    ///
    /// `now_s` (the structure for a client, Unix seconds): the times of a
    /// run that goes on are aged to now, and each chat carries its total
    /// cost. null (the log's compaction): as they were, no costs (its
    /// messages make them).
    pub fn snapshot(a: Allocator, st: *const protocol.State, with_messages: bool, now_s: ?f64) ![]const Event {
        var evs: std.ArrayList(Event) = .empty;
        try evs.append(a, .{ .mcp_servers = .{ .servers = st.mcp } });
        try evs.append(a, .{ .permissions = .{ .mode = st.perm_mode, .rules = st.rules } });
        if (!st.memory_on) try evs.append(a, .{ .memory_setting = .{ .on = false } });
        if (st.unattended.minutes > 0) try evs.append(a, .{ .unattended_setting = st.unattended });
        if (!std.meta.eql(st.dream, types.DreamSetting{})) try evs.append(a, .{ .dream_setting = st.dream });
        if (st.inbox_stats.accepted > 0 or st.inbox_stats.dismissed > 0) try evs.append(a, .{ .inbox_stats = st.inbox_stats });
        if (st.group_policies.len > 0) try evs.append(a, .{ .group_policies = .{ .policies = st.group_policies } });
        if (st.ssh_hosts.len > 0) try evs.append(a, .{ .ssh_hosts = .{ .hosts = st.ssh_hosts } });
        if (st.mcp_secrets.len > 0) try evs.append(a, .{ .mcp_secrets = .{ .names = st.mcp_secrets } });
        for (st.workspaces.items) |ws| {
            try evs.append(a, .{ .workspace_added = .{ .id = ws.id, .name = ws.name, .open = ws.open, .root = ws.root, .master = ws.master } });
            if (ws.triggers.any()) try evs.append(a, .{ .master_triggers = .{ .workspace = ws.id, .triggers = ws.triggers } });
            if (!std.meta.eql(ws.inbox, types.InboxSetting{})) try evs.append(a, .{ .workspace_inbox = .{ .workspace = ws.id, .setting = ws.inbox } });
            if (ws.archived or !std.ascii.eqlIgnoreCase(ws.group, "default")) try evs.append(a, .{ .workspace_meta = .{ .workspace = ws.id, .group = ws.group, .archived = ws.archived } });
            if (ws.worker != .stopped) try evs.append(a, .{ .worker_status = .{ .workspace = ws.id, .state = ws.worker, .pid = ws.worker_pid, .detail = ws.worker_detail } });
            for (ws.chats.items) |c| {
                try evs.append(a, .{ .chat_added = .{ .id = c.id, .workspace = ws.id, .title = c.title, .parent = c.parent, .kind = c.kind, .fork_at = c.fork_at, .from_chat = c.from_chat, .hops = c.hops, .companion_of = c.companion_of, .cost = if (now_s != null) c.totalCost() else null, .cost_unknown = now_s != null and c.cost_unknown } });
                if (c.name.len > 0) try evs.append(a, .{ .chat_named = .{ .chat = c.id, .name = c.name } });
                if (c.glance.len > 0) try evs.append(a, .{ .chat_glance = .{ .chat = c.id, .text = c.glance, .approve = c.glance_approve } });
                if (c.request_open) try evs.append(a, .{ .chat_request = .{ .chat = c.id, .open = true } });
                if (with_messages) for (c.messages.items, 0..) |m, i| {
                    try evs.append(a, .{ .message_added = .{ .chat = c.id, .index = @intCast(i), .msg = m } });
                };
                if (c.run.phase != .idle) {
                    var run = c.run;
                    // the times were those of its last event: since then
                    if (now_s) |now| if (c.run_at > 0) {
                        const age = @max(now - c.run_at, 0);
                        run.prompt_elapsed += age;
                        if (run.turn != 0) run.turn_elapsed += age;
                        if (run.phase.waiting()) run.wait_elapsed += age;
                    };
                    try evs.append(a, .{ .run_status = .{ .chat = c.id, .status = run } });
                }
                if (c.unread) try evs.append(a, .{ .chat_unread = .{ .chat = c.id, .unread = true } });
                for (c.tasks.items) |t| try evs.append(a, .{ .task_updated = .{ .chat = c.id, .task = t } });
                if (!c.tasks_auto) try evs.append(a, .{ .chat_tasks_auto = .{ .chat = c.id, .on = false } });
                if (c.plan_mode) try evs.append(a, .{ .chat_plan_mode = .{ .chat = c.id, .on = true } });
                if (c.perm_mode) |m| try evs.append(a, .{ .chat_perm_mode = .{ .chat = c.id, .mode = m } });
                if (c.report_parent) try evs.append(a, .{ .chat_report_parent = .{ .chat = c.id, .on = true } });
                if (c.todos.len > 0) try evs.append(a, .{ .chat_todos = .{ .chat = c.id, .todos = c.todos } });
                if (c.queue.len > 0) try evs.append(a, .{ .chat_queue = .{ .chat = c.id, .items = c.queue } });
                if (c.worktree) |wt| try evs.append(a, .{ .chat_worktree = .{ .chat = c.id, .wt = wt } });
                if (c.side.len > 0 or c.side_cost > 0) try evs.append(a, .{ .chat_side = .{ .chat = c.id, .items = c.side, .spent = c.side_cost } });
                for (c.watches.items) |x| try evs.append(a, .{ .watch_updated = .{ .chat = c.id, .watch = x } });
                for (c.watch_records.items) |x| try evs.append(a, .{ .watch_record = .{ .chat = c.id, .watch = x.watch, .record = x.record } });
                if (with_messages and c.cleared_before > 0) try evs.append(a, .{ .chat_context = .{ .chat = c.id, .cleared_before = c.cleared_before } });
            }
        }
        // Inbox items: keep all open items plus at most 200 most recent closed items.
        var closed_total: usize = 0;
        for (st.inbox.items) |it| if (!it.isOpen()) {
            closed_total += 1;
        };
        var closed_skip: usize = if (closed_total > 200) closed_total - 200 else 0;
        for (st.inbox.items) |it| {
            if (!it.isOpen()) {
                if (closed_skip > 0) {
                    closed_skip -= 1;
                    continue;
                }
            }
            try evs.append(a, .{ .inbox_item = it });
        }
        for (st.goals.items) |g| try evs.append(a, .{ .goal_updated = g });
        for (st.routines.items) |r| try evs.append(a, .{ .routine_updated = r });
        if (st.alerts.enabled or st.alerts.webhook_url.len > 0 or st.alerts.telegram_chat_id.len > 0) try evs.append(a, .{ .alert_setting = st.alerts });
        if (st.teams.enabled or st.teams.client_id.len > 0 or st.teams.self_chat_id.len > 0 or st.teams.workflow_webhook_url.len > 0) try evs.append(a, .{ .teams_setting = st.teams });
        for (st.followups.items) |f| try evs.append(a, .{ .followup_updated = f });
        if (st.model_policy.fast_model.len > 0 or st.model_policy.strong_model.len > 0 or st.model_policy.daily_budget_usd > 0 or st.model_policy.monthly_budget_usd > 0) {
            try evs.append(a, .{ .model_policy = st.model_policy });
        }
        if (st.stt.enabled or st.stt.whisper_bin.len > 0 or st.stt.whisper_model.len > 0 or st.stt.backend != .local_whisper) {
            try evs.append(a, .{ .stt_setting = st.stt });
        }
        return evs.items;
    }

    /// Rewrites the log as the snapshot of the state and frees the old state
    /// and log. The log keeps its id and its numbering: the snapshot's k
    /// events are numbered S-k+1..S (S: the seq now; k is at most S), the next
    /// event is S + 1, and `base_seq` becomes S (a client that catches up from
    /// 0 ends at S, as before). A client that is up to date (S, or
    /// anything from S on) goes on as if nothing happened; one older than S
    /// starts over (Hello.base, and `subscribe` refuses to replay for it).
    /// Should the snapshot need more numbers than S (never seen), the log gets
    /// a new id and every client starts over, as before. The workers keep
    /// their own state.
    pub fn compact(h: *Hub) !void {
        const io = h.io;
        // what streamed and is not in the log yet: in the snapshot's messages
        h.flushAll();
        const before = h.log.items.len;
        const seq_now = h.st.seq;
        var tmp: std.heap.ArenaAllocator = .init(heap.gpa);
        defer tmp.deinit();
        const evs = try snapshot(tmp.allocator(), &h.st, true, null);
        const same_log = evs.len <= seq_now;

        const data = try h.gpa.create(std.heap.ArenaAllocator);
        data.* = .init(heap.gpa);
        errdefer data.deinit();
        const a = data.allocator();
        var st: protocol.State = .init(a);
        var lines: std.ArrayList([]const u8) = .empty;
        var seqs: std.ArrayList(u64) = .empty;
        var scopes: std.ArrayList(Scope) = .empty;
        // (numbered up to S; or from 1 in a new log)
        const first: u64 = if (same_log) seq_now - evs.len + 1 else 1;
        for (evs, 0..) |ev, k| {
            const seq = first + k;
            const line = try protocol.encode(a, protocol.ServerMsg{ .event = .{ .seq = seq, .ev = ev } });
            const copy = try protocol.decode(protocol.ServerMsg, a, line);
            const scope = scopeIn(&st, copy.event.ev);
            try st.apply(seq, copy.event.ev);
            try lines.append(a, line);
            try seqs.append(a, seq);
            try scopes.append(a, scope);
        }
        const new_base: u64 = if (same_log) seq_now else 0;
        const new_id = if (same_log) h.log_id else blk: {
            var raw: [8]u8 = undefined;
            io.random(&raw);
            break :blk try std.fmt.allocPrint(h.gpa, "{x}", .{&raw});
        };

        // on disk: the base and the id first, then the events. A crash between
        // the two leaves the old events under the new base (clients older than
        // it start over: right), never new events under an old base.
        if (h.data_dir) |dir_path| {
            var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
            defer dir.close(io);
            {
                const f = try dir.createFile(io, "events.jsonl.new", .{});
                defer f.close(io);
                var off: u64 = 0;
                for (lines.items) |line| {
                    try f.writePositionalAll(io, line, off);
                    off += line.len;
                    try f.writePositionalAll(io, "\n", off);
                    off += 1;
                }
            }
            {
                const f = try dir.createFile(io, "log_id.new", .{});
                defer f.close(io);
                var buf: [64]u8 = undefined;
                try f.writePositionalAll(io, try std.fmt.bufPrint(&buf, "{d}", .{new_base}), 0);
                try dir.rename("log_id.new", dir, "log_base", io);
            }
            {
                const f = try dir.createFile(io, "log_id.new", .{});
                defer f.close(io);
                try f.writePositionalAll(io, new_id, 0);
            }
            if (h.log_file) |f| f.close(io);
            h.log_file = null;
            try dir.rename("log_id.new", dir, "log_id", io);
            try dir.rename("events.jsonl.new", dir, "events.jsonl", io);
            const f = try dir.openFile(io, "events.jsonl", .{ .mode = .read_write });
            h.log_file = f;
            h.log_offset = try f.length(io);
        }

        const old = h.data;
        h.data = data;
        h.st = st;
        h.log = lines;
        h.log_seq = seqs;
        h.log_scope = scopes;
        h.log_id = new_id;
        h.base_seq = new_base;
        h.compacted_len = lines.items.len;
        h.dead_bytes = 0;
        old.deinit();
        h.gpa.destroy(old);
        log.info("log compacted: {d} events -> {d} (log {s}, base {d})", .{ before, lines.items.len, new_id, new_base });

        // a new log: the clients start over from it
        if (!same_log) for (h.sinks.items) |sink| {
            sink.outbox = .empty;
            _ = sink.mem.reset(.retain_capacity);
            sink.drained = false;
            sink.subscribed = false;
            h.send(sink, h.encode(protocol.ServerMsg{ .hello = h.hello() }));
        };
    }

    /// Before the event is applied (a removed chat is still known).
    fn scopeOf(h: *Hub, ev: Event) Scope {
        return scopeIn(&h.st, ev);
    }

    fn scopeIn(st: *const protocol.State, ev: Event) Scope {
        const ws: u32 = switch (ev) {
            .mcp_servers, .permissions, .ssh_hosts, .memory_setting, .unattended_setting, .dream_setting, .inbox_item, .inbox_removed, .inbox_stats, .goal_updated, .goal_removed, .group_policies, .chat_moved, .routine_updated, .routine_removed, .alert_setting, .teams_setting, .followup_updated, .followup_removed, .followup_fired, .model_policy, .budget_alert, .stt_setting => return .all,
            .workspace_added => |x| x.id,
            .master_triggers => |x| x.workspace,
            .workspace_inbox => |x| x.workspace,
            .workspace_meta => |x| x.workspace,
            .workspace_renamed => |x| x.workspace,
            .workspace_configured => |x| x.workspace,
            .workspace_removed => |x| x.workspace,
            .worker_status => |x| x.workspace,
            .chat_added => |x| x.workspace,
            else => blk: {
                const chat_id = ev.chatId() orelse return .none;
                const c = st.chat(chat_id) orelse return .none;
                break :blk c.workspace;
            },
        };
        return .{ .workspace = ws };
    }

    // -----------------------------------------------------------------------
    //  Requests of the clients
    // -----------------------------------------------------------------------

    /// One request line from a client.
    pub fn handle(h: *Hub, sink: *Sink, line: []const u8) void {
        h.beginCall();
        const req = protocol.decode(protocol.Request, h.scratch.allocator(), line) catch |err| {
            log.warn("bad request ({t}): {s}", .{ err, line[0..@min(line.len, 200)] });
            return;
        };
        var rep: protocol.Reply = .{ .id = req.id };
        const deferred = h.command(sink, req.id, req.cmd, &rep) catch |err| blk: {
            rep.ok = false;
            rep.err = @errorName(err);
            break :blk false;
        };
        // a command for a worker is answered by the worker
        if (!deferred) h.send(sink, h.encode(protocol.ServerMsg{ .reply = rep }));
        h.deliverMasterNotes();
    }

    const CommandError = error{ NotFound, OutOfMemory, UnknownChat, UnknownWorkspace, BadIndex, EmptyName, NotAFolder, WorkerUnavailable, BadName, NameTaken, NoCommand, MasterExists, NotAllowed, UnknownHost, BadHost, BadUser, NoKeyFile, BadPython, BadImages, BadVia, HostInUse, UnknownModel, BadRequest, BadEnvName };

    // -----------------------------------------------------------------------
    //  ssh hosts and their secrets
    // -----------------------------------------------------------------------

    pub fn sshHost(h: *Hub, name: []const u8) ?types.SshHost {
        for (h.st.ssh_hosts) |s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    pub fn secretOf(h: *Hub, name: []const u8) []const u8 {
        for (h.ssh_secrets.items) |e| if (std.mem.eql(u8, e.name, name)) return e.secret;
        return "";
    }

    /// "": no secret any more.
    fn setSecret(h: *Hub, name: []const u8, secret: []const u8) void {
        for (h.ssh_secrets.items, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) {
            _ = h.ssh_secrets.orderedRemove(i);
            break;
        };
        if (secret.len == 0) return;
        const e: secret_store.Entry = .{ .name = h.gpa.dupe(u8, name) catch return, .secret = h.gpa.dupe(u8, secret) catch return };
        h.ssh_secrets.append(h.gpa, e) catch {};
    }

    /// In `a`: a caller for each request, so never `h.gpa`, which is kept for good.
    fn knownHosts(h: *Hub, a: Allocator) []const u8 {
        const dir = h.data_dir orelse return "";
        return std.fs.path.join(a, &.{ dir, "ssh_known_hosts" }) catch "";
    }

    /// `host` with its secret and the hosts on the way (in `gpa`).
    pub fn sshTarget(h: *Hub, gpa: std.mem.Allocator, host: types.SshHost) !tools.SshTarget {
        const Secrets = struct {
            hub: *Hub,
            pub fn get(x: @This(), name: []const u8) []const u8 {
                return x.hub.secretOf(name);
            }
        };
        const hops = try tools.hopsOf(gpa, h.st.ssh_hosts, host, Secrets{ .hub = h });
        return .{ .host = host, .secret = h.secretOf(host.name), .known_hosts = h.knownHosts(gpa), .hops = hops };
    }

    fn loadSecrets(h: *Hub, dir: []const u8) void {
        const entries = secret_store.load(h.gpa, h.io, dir) catch |err| {
            log.err("the secrets file of {s} cannot be read ({t}): the ssh hosts have no passwords or passphrases now", .{ dir, err });
            return;
        };
        h.ssh_secrets.appendSlice(h.gpa, entries) catch {};
    }

    /// The secret of an MCP variable: "mcp:NAME" (an ssh host's name has no ':').
    pub const mcp_secret_prefix = "mcp:";

    /// The names of the MCP variables with a stored value, into the state
    /// (when they changed).
    fn syncMcpSecretNames(h: *Hub) void {
        var names: std.ArrayList([]const u8) = .empty;
        for (h.ssh_secrets.items) |e| {
            if (std.mem.startsWith(u8, e.name, mcp_secret_prefix) and e.secret.len > 0)
                names.append(h.gpa, h.gpa.dupe(u8, e.name[mcp_secret_prefix.len..]) catch return) catch return;
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        const same = names.items.len == h.st.mcp_secrets.len and for (names.items, h.st.mcp_secrets) |a, b| {
            if (!std.mem.eql(u8, a, b)) break false;
        } else true;
        if (!same) h.emit(.{ .mcp_secrets = .{ .names = names.items } }, null);
    }

    /// A header whose value is a credential (its name says so).
    fn secretHeader(name: []const u8) bool {
        const exact = [_][]const u8{ "authorization", "proxy-authorization", "cookie", "api-key", "apikey", "x-api-key" };
        for (exact) |e| if (std.ascii.eqlIgnoreCase(name, e)) return true;
        const parts = [_][]const u8{ "token", "secret", "key", "auth", "password" };
        for (parts) |e| if (std.ascii.findIgnoreCase(name, e) != null) return true;
        return false;
    }

    /// `srv` with each credential written in a header moved into the secret
    /// store, as MCP_<SERVER>_<HEADER>: the header says ${that}, the server
    /// gets that variable (null: nothing to move). The caller saves the secrets.
    fn withHeaderSecrets(h: *Hub, srv: types.McpServer) ?types.McpServer {
        if (!std.mem.eql(u8, srv.transport, "http") or srv.command.len < 2) return null;
        var argv = h.gpa.dupe([]const u8, srv.command) catch return null;
        var env: std.ArrayList([]const u8) = .empty;
        env.appendSlice(h.gpa, srv.env) catch return null;
        var description = srv.description;
        var moved = false;
        for (argv[1..]) |*hdr| {
            const colon = std.mem.indexOfScalar(u8, hdr.*, ':') orelse continue;
            const name = std.mem.trim(u8, hdr.*[0..colon], " ");
            const value = std.mem.trim(u8, hdr.*[colon + 1 ..], " ");
            if (value.len == 0 or !secretHeader(name) or std.mem.indexOf(u8, value, "${") != null) continue;
            var var_name: std.ArrayList(u8) = .empty;
            var_name.appendSlice(h.gpa, "MCP_") catch return null;
            for ([_][]const u8{ srv.name, "_", name }) |part| for (part) |ch| {
                var_name.append(h.gpa, if (std.ascii.isAlphanumeric(ch)) std.ascii.toUpper(ch) else '_') catch return null;
            };
            const key = std.fmt.allocPrint(h.scratch.allocator(), "{s}{s}", .{ mcp_secret_prefix, var_name.items }) catch return null;
            h.setSecret(key, value);
            hdr.* = std.fmt.allocPrint(h.gpa, "{s}: ${{{s}}}", .{ name, var_name.items }) catch return null;
            // (a description made from the command line had it too)
            if (std.mem.indexOf(u8, description, value) != null) description = argv[0];
            const listed = for (env.items) |e| {
                if (std.mem.eql(u8, types.envEntry(e).name, var_name.items)) break true;
            } else false;
            if (!listed) env.append(h.gpa, var_name.items) catch return null;
            moved = true;
            log.info("MCP server {s}: the value of its {s} header is kept in the secret store now (as {s})", .{ srv.name, name, var_name.items });
        }
        if (!moved) return null;
        var out = srv;
        out.command = argv;
        out.env = env.items;
        out.description = description;
        return out;
    }

    /// At start: servers added before ${NAME} may hold a token in a header;
    /// it goes into the store, and the log is compacted (its old events held it).
    fn moveHeaderSecrets(h: *Hub) void {
        var any = false;
        const servers = h.gpa.dupe(types.McpServer, h.st.mcp) catch return;
        for (servers) |*srv| if (h.withHeaderSecrets(srv.*)) |moved| {
            srv.* = moved;
            any = true;
        };
        if (!any) return;
        h.secretsChanged();
        h.emit(.{ .mcp_servers = .{ .servers = servers } }, null);
        h.syncMcpSecretNames();
        h.compact_due = true;
    }

    /// Saved (encrypted), and the workers told.
    fn secretsChanged(h: *Hub) void {
        if (h.data_dir) |dir| secret_store.save(h.gpa, h.io, dir, h.ssh_secrets.items) catch |err|
            log.err("the secrets file of {s} cannot be written: {t}", .{ dir, err });
        for (h.workers.items) |s| h.sendSecrets(s.port);
    }

    fn sendSecrets(h: *Hub, port: WorkerPort) void {
        var list: std.ArrayList(wire.SshSecret) = .empty;
        for (h.ssh_secrets.items) |e| list.append(h.scratch.allocator(), .{ .name = e.name, .secret = e.secret }) catch return;
        port.send(port.ctx, h.encode(wire.ToWorker{ .ssh_secrets = .{ .secrets = list.items, .known_hosts = h.knownHosts(h.scratch.allocator()) } }));
    }

    fn setSshHost(h: *Hub, in: types.SshHost, secret: ?[]const u8) CommandError!void {
        const name = std.mem.trim(u8, in.name, " \t\r\n");
        if (name.len == 0 or name.len > 40) return error.BadName;
        for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return error.BadName;
        const addr = std.mem.trim(u8, in.host, " \t\r\n");
        // (not an option of ssh, no spaces: one argument of its command line)
        if (addr.len == 0 or addr[0] == '-' or std.mem.indexOfAny(u8, addr, " \t\r\n@") != null) return error.BadHost;
        const user = std.mem.trim(u8, in.user, " \t\r\n");
        // (fts.exe: no user, its token is the secret)
        if (in.kind == .ssh and (user.len == 0 or user[0] == '-' or std.mem.indexOfAny(u8, user, " \t\r\n@:") != null)) return error.BadUser;
        if (in.port == 0) return error.BadHost;
        const key_path = std.mem.trim(u8, in.key_path, " \t\r\n\"");
        const folder = std.mem.trim(u8, in.folder, " \t");
        if (std.mem.indexOfAny(u8, folder, "\r\n") != null) return error.BadHost;
        // a program and its options, nothing the shell would act on
        const python = std.mem.trim(u8, in.python, " \t");
        if (std.mem.indexOfAny(u8, python, "\r\n;&|<>`$()") != null) return error.BadPython;
        if (in.kind == .fts) {
            // a folder inside the one fts.exe serves: relative, no ".."
            if (folder.len > 0 and (folder[0] == '/' or folder[0] == '\\' or std.mem.indexOfScalar(u8, folder, ':') != null or std.mem.indexOf(u8, folder, "..") != null)) return error.BadHost;
        } else if (in.auth != .password and key_path.len == 0) return error.NoKeyFile;
        // the host it goes through: an ssh host that is set up, no loop
        const via = std.mem.trim(u8, in.via, " \t\r\n");
        if (via.len > 0 and (in.kind == .fts or tools.viaProblem(h.st.ssh_hosts, name, via) != null)) return error.BadVia;
        // (an fts host cannot be on the way to another)
        if (in.kind == .fts) for (h.st.ssh_hosts) |s| if (std.mem.eql(u8, s.via, name)) return error.HostInUse;
        const auth: types.SshAuth = if (in.kind == .fts) .password else in.auth;
        if (secret) |s| h.setSecret(name, if (auth.needsSecret()) s else "");
        if (!auth.needsSecret()) h.setSecret(name, "");
        const host: types.SshHost = .{
            .name = try h.gpa.dupe(u8, name),
            .kind = in.kind,
            .host = try h.gpa.dupe(u8, addr),
            .port = in.port,
            .user = if (in.kind == .fts) "" else try h.gpa.dupe(u8, user),
            .auth = auth,
            .key_path = if (auth == .password) "" else try h.gpa.dupe(u8, key_path),
            .has_secret = h.secretOf(name).len > 0,
            .description = try h.gpa.dupe(u8, std.mem.trim(u8, in.description, " \t\r\n")),
            .folder = try h.gpa.dupe(u8, folder),
            .python = try h.gpa.dupe(u8, python),
            .via = try h.gpa.dupe(u8, via),
            .forward_agent = in.kind == .ssh and in.forward_agent,
        };
        var hosts: std.ArrayList(types.SshHost) = .empty;
        var replaced = false;
        for (h.st.ssh_hosts) |s| {
            if (std.mem.eql(u8, s.name, name)) {
                try hosts.append(h.gpa, host);
                replaced = true;
            } else try hosts.append(h.gpa, s);
        }
        if (!replaced) try hosts.append(h.gpa, host);
        h.emit(.{ .ssh_hosts = .{ .hosts = hosts.items } }, null);
        h.secretsChanged();
    }

    /// The model_test calls that are done: answered.
    fn answerModelTests(h: *Hub) void {
        var i: usize = 0;
        while (i < h.model_tests.items.len) {
            const t = h.model_tests.items[i];
            if (!t.t.poll()) {
                i += 1;
                continue;
            }
            _ = h.model_tests.orderedRemove(i);
            const rep: protocol.Reply = .{
                .id = t.id,
                .ok = t.t.ok,
                .err = if (t.t.ok) "" else "ModelTestFailed",
                .output = h.scratch.allocator().dupe(u8, t.t.output()) catch "",
            };
            t.t.deinit();
            for (h.sinks.items) |sink| if (sink.id == t.sink) h.send(sink, h.encode(protocol.ServerMsg{ .reply = rep }));
        }
    }

    /// The ssh_host_test calls that are done: answered.
    fn answerSshTests(h: *Hub) void {
        var i: usize = 0;
        while (i < h.ssh_tests.items.len) {
            const t = h.ssh_tests.items[i];
            if (!t.job.isDone()) {
                i += 1;
                continue;
            }
            _ = h.ssh_tests.orderedRemove(i);
            const res = t.job.result;
            const rep: protocol.Reply = .{
                .id = t.id,
                .ok = !res.failed,
                .err = if (res.failed) "SshFailed" else "",
                .output = h.scratch.allocator().dupe(u8, res.output) catch "",
            };
            t.job.finish();
            for (h.sinks.items) |sink| if (sink.id == t.sink) h.send(sink, h.encode(protocol.ServerMsg{ .reply = rep }));
        }
    }

    fn removeChatTree(h: *Hub, ws_id: u32, chat_id: u32, depth: u32) void {
        if (depth < 8) if (h.st.workspace(ws_id)) |ws| {
            var kids: std.ArrayList(u32) = .empty;
            for (ws.chats.items) |k| if (k.parent == chat_id) kids.append(h.gpa, k.id) catch {};
            for (kids.items) |k| h.removeChatTree(ws_id, k, depth + 1);
        };
        h.emit(.{ .chat_removed = .{ .chat = chat_id } }, null);
        h.noteDeadChat(chat_id);
    }

    /// The log's lines of a removed chat are dead weight (in the file, and
    /// in memory) until a compaction: one is due when they are a quarter of
    /// a log of 1 MB or more.
    fn noteDeadChat(h: *Hub, chat_id: u32) void {
        var buf: [32]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "\"chat\":{d}", .{chat_id}) catch return;
        var total: usize = 0;
        for (h.log.items) |line| {
            total += line.len;
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, line, at, key)) |i| {
                const end = i + key.len;
                // (not chat 12 in "chat":123)
                if (end >= line.len or !std.ascii.isDigit(line[end])) {
                    h.dead_bytes += line.len;
                    break;
                }
                at = end;
            }
        }
        if (total >= 1 << 20 and h.dead_bytes * 4 >= total) h.compact_due = true;
    }

    // -----------------------------------------------------------------------
    //  The master agent's triggers
    // -----------------------------------------------------------------------

    /// Now, Unix ms (tests: their clock).
    fn clock(h: *Hub) i64 {
        return h.fake_ms orelse h.wallMs();
    }

    fn masterWorkspace(h: *Hub) ?*protocol.Workspace {
        for (h.st.workspaces.items) |ws| if (ws.master) return ws;
        return null;
    }

    /// Every few seconds (the host calls it): the periodic check, and the
    /// notes that waited for the master's chat to be idle.
    pub fn tick(h: *Hub) void {
        h.beginCall();
        h.answerSshTests();
        h.answerModelTests();
        // what streamed and stopped streaming: saved
        h.flushOlder(save_after_ms);
        // runs that a restart interrupted: their workers (they go on)
        h.startResumes();
        if (h.masterWorkspace()) |m| if (m.triggers.every_minutes > 0) {
            const now = h.clock();
            if (h.master_next_check == 0) {
                h.master_next_check = now + @as(i64, m.triggers.every_minutes) * 60_000;
            } else if (now >= h.master_next_check) {
                h.master_next_check = now + @as(i64, m.triggers.every_minutes) * 60_000;
                h.noteForMaster(std.fmt.allocPrint(h.gpa, "Periodic check (every {d} min): what is each agent doing, and does anything need the user?", .{m.triggers.every_minutes}) catch return);
            }
        };
        h.deliverMasterNotes();
        h.checkUnattended();
        h.checkDreams();
        h.checkInbox();
        h.checkRoutines();
        h.checkFollowUps();
        h.checkTeams();
        h.checkM365Prep();
        h.checkStalled();
    }

    /// A chat's event: it moves.
    fn noteProgress(h: *Hub, chat: u32) void {
        h.progress.put(h.gpa, chat, h.clock()) catch {};
        _ = h.stalled_said.remove(chat);
    }

    /// The master's "stalled" trigger: an agent at work (not waiting for the
    /// user) with no event for that long is noted once, until it moves.
    fn checkStalled(h: *Hub) void {
        const m = h.masterWorkspace() orelse return;
        const mins = m.triggers.stalled_minutes;
        if (mins == 0) return;
        const now = h.clock();
        if (now < h.stall_next_check) return;
        h.stall_next_check = now + 30_000;
        for (h.st.workspaces.items) |ws| {
            if (ws.id == m.id) continue;
            for (ws.chats.items) |c| {
                if (!c.run.phase.busy() or c.run.phase.waiting()) continue;
                const last = h.progress.get(c.id) orelse {
                    h.progress.put(h.gpa, c.id, now) catch {};
                    continue;
                };
                if (now - last < @as(i64, mins) * 60_000 or h.stalled_said.contains(c.id)) continue;
                h.stalled_said.put(h.gpa, c.id, {}) catch {};
                const what = if (c.parent != 0) std.fmt.allocPrint(h.scratch.allocator(), ", a subagent of chat {d}", .{c.parent}) catch "" else "";
                h.noteForMaster(std.fmt.allocPrint(h.gpa, "Chat {d} \"{s}\" (workspace {s}{s}) has shown no progress for {d} min ({s}): it may be stuck. Look at it (read_chat); tell the user, and stop it only if they said you may.", .{ c.id, c.title, ws.name, what, @divTrunc(now - last, 60_000), c.run.label }) catch return);
            }
        }
    }

    /// A chat that has waited for the user longer than the unattended setting
    /// says, with no app connected meanwhile: its call is denied and its
    /// questions skipped (the agent is told why and goes on), or it stops.
    fn checkUnattended(h: *Hub) void {
        const now = h.clock();
        const any_client = for (h.sinks.items) |s| {
            if (s.subscribed) break true;
        } else false;
        if (any_client) h.last_client_ms = now;
        var k: usize = 0;
        while (k < h.waiting_since.items.len) {
            const c = h.st.chat(h.waiting_since.items[k].chat);
            if (c == null or !c.?.run.phase.waiting()) _ = h.waiting_since.swapRemove(k) else k += 1;
        }
        const u = h.st.unattended;
        for (h.st.workspaces.items) |ws| for (ws.chats.items) |c| {
            if (!c.run.phase.waiting()) continue;
            const since = for (h.waiting_since.items) |x| {
                if (x.chat == c.id) break x.ms;
            } else blk: {
                h.waiting_since.append(h.gpa, .{ .chat = c.id, .ms = now }) catch {};
                break :blk now;
            };
            if (u.minutes == 0 or any_client) continue;
            const from = @max(since, h.last_client_ms);
            if (now - from < @as(i64, u.minutes) * 60_000) continue;
            const slot = h.slotOf(c.workspace) orelse continue;
            const note = std.fmt.allocPrint(h.scratch.allocator(), "No one answered within {d} minutes (no app was connected), so the server decided: not allowed. Go on without it, or stop and say what you needed.", .{u.minutes}) catch continue;
            const cmd: ?protocol.Command = if (u.action == .stop) .{ .stop = .{ .chat = c.id } } else blk: {
                var i = c.messages.items.len;
                while (i > 0) {
                    i -= 1;
                    switch (c.messages.items[i]) {
                        .tool => |t| if (t.approval == .pending) break :blk .{ .approve = .{ .chat = c.id, .index = @intCast(i), .decision = .deny, .feedback = note } },
                        .ask => |q| if (q.state == .pending) break :blk .{ .answer = .{ .chat = c.id, .index = @intCast(i), .state = .skipped } },
                        else => {},
                    }
                }
                break :blk null;
            };
            const what = cmd orelse continue;
            log.info("chat {d}: waited {d} min with no app connected: {t}", .{ c.id, @divTrunc(now - from, 60_000), what });
            slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .command = .{ .client = 0, .id = 0, .cmd = what } }));
            // (once: the next wait counts from now)
            for (h.waiting_since.items) |*x| if (x.chat == c.id) {
                x.ms = now;
            };
            h.last_client_ms = @max(h.last_client_ms, 0);
        };
    }

    /// An event the master agent's triggers look at (after it was applied).
    fn watchForMaster(h: *Hub, ev: Event) void {
        const m = h.masterWorkspace() orelse return;
        const t = m.triggers;
        if (!t.any()) return;
        const chat_id = ev.chatId() orelse return;
        const c = h.st.chat(chat_id) orelse return;
        if (c.workspace == m.id) return; // not about itself
        const ws_name = if (h.st.workspace(c.workspace)) |ws| ws.name else "?";
        switch (ev) {
            .run_status => |x| {
                const waiting = x.status.phase.waiting();
                const known = std.mem.indexOfScalar(u32, h.master_waiting.items, c.id);
                if (waiting and known == null) {
                    h.master_waiting.append(h.gpa, c.id) catch {};
                    if (t.waiting) h.noteForMaster(std.fmt.allocPrint(h.gpa, "Chat {d} \"{s}\" (workspace {s}) waits for the user: {s}.", .{ c.id, c.title, ws_name, if (x.status.phase == .waiting_approval) "an approval of a tool call" else "answers to its questions" }) catch return);
                } else if (!waiting and known != null) {
                    _ = h.master_waiting.swapRemove(known.?);
                }
            },
            .message_added => |x| switch (x.msg) {
                .notice => |text| if (t.errors and std.mem.indexOf(u8, text, "failed") != null) {
                    h.noteForMaster(std.fmt.allocPrint(h.gpa, "Chat {d} \"{s}\" (workspace {s}): {s}", .{ c.id, c.title, ws_name, firstLine(text, 200) }) catch return);
                },
                .turn => |turn| if (t.cost_over > 0) {
                    const before = c.cost - turn.cost;
                    if (before < t.cost_over and c.cost >= t.cost_over) {
                        h.noteForMaster(std.fmt.allocPrint(h.gpa, "Chat {d} \"{s}\" (workspace {s}) has cost ${d:.2}: over the threshold of ${d:.2}.", .{ c.id, c.title, ws_name, c.cost, t.cost_over }) catch return);
                    }
                },
                else => {},
            },
            else => {},
        }
    }

    fn noteForMaster(h: *Hub, text: []const u8) void {
        // a long queue while the master is busy: the oldest go
        if (h.master_notes.items.len >= 20) _ = h.master_notes.orderedRemove(0);
        h.master_notes.append(h.gpa, text) catch {};
    }

    /// The notes, as one prompt to the master's latest chat, when it is idle
    /// (and not more than every 30 s).
    fn deliverMasterNotes(h: *Hub) void {
        if (h.master_notes.items.len == 0) return;
        const m = h.masterWorkspace() orelse {
            h.master_notes.clearRetainingCapacity();
            return;
        };
        const now = h.clock();
        if (now - h.master_last_sent < 30_000) return;
        var chat: ?*Chat = null;
        for (m.chats.items) |c| if (c.parent == 0) {
            chat = c;
        };
        const c = chat orelse (h.st.chat(h.newChat(m.id)) orelse return);
        if (c.run.phase != .idle) return;
        var text: std.ArrayList(u8) = .empty;
        text.appendSlice(h.gpa, "Automatic check (the triggers of this master workspace):\n\n") catch return;
        for (h.master_notes.items) |n| text.print(h.gpa, "- {s}\n", .{n}) catch {};
        text.appendSlice(h.gpa, "\nLook into it (list_agents, read_chat), then tell the user in a few lines what needs their attention. Do not approve or answer for them.") catch {};
        const model = if (c.last_turn) |t| t.model else types.modelIndex("claude-opus-5-5") orelse 0;
        var rep: protocol.Reply = .{ .id = 0 };
        _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = c.id, .text = text.items, .model = model } }, &rep) catch |err| {
            log.warn("master trigger: the prompt was not sent ({t})", .{err});
            return;
        };
        h.master_notes.clearRetainingCapacity();
        h.master_last_sent = now;
    }

    // -----------------------------------------------------------------------
    //  Memory dreams (memory.zig): a pass over the notes and the chats, in a
    //  new chat, started by the hub when it is due (or by the user)
    // -----------------------------------------------------------------------

    /// `<memory>/projects/<key>/dreams`: the diaries, and `.last`.
    fn dreamDir(h: *Hub, a: Allocator, ws: *const protocol.Workspace) ![]const u8 {
        const dir = try memory.scopeDir(a, try h.memoryRoot(a), .project, try memory.projectKey(a, ws.root, ws.id));
        return std.fs.path.join(a, &.{ dir, "dreams" });
    }

    const DreamMark = struct { ms: i64 = 0, chat: u32 = 0 };

    /// When the workspace's last dream started, and its chat (`.last`: "ms chat").
    fn lastDream(h: *Hub, a: Allocator, ws: *const protocol.Workspace) DreamMark {
        const dir = h.dreamDir(a, ws) catch return .{};
        const path = std.fs.path.join(a, &.{ dir, ".last" }) catch return .{};
        const text = std.Io.Dir.cwd().readFileAlloc(h.io, path, a, .limited(256)) catch return .{};
        var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
        const ms = std.fmt.parseInt(i64, it.next() orelse return .{}, 10) catch return .{};
        const chat = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
        return .{ .ms = ms, .chat = chat };
    }

    fn markDream(h: *Hub, a: Allocator, ws: *const protocol.Workspace, chat: u32) void {
        const dir = h.dreamDir(a, ws) catch return;
        std.Io.Dir.cwd().createDirPath(h.io, dir) catch return;
        const path = std.fs.path.join(a, &.{ dir, ".last" }) catch return;
        const text = std.fmt.allocPrint(a, "{d} {d}\n", .{ h.clock(), chat }) catch return;
        std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = text }) catch |err| log.warn("dream: {s} not written ({t})", .{ path, err });
        // (the project's folder, for people reading the notes folder)
        if (std.fs.path.dirname(dir)) |notes| memory.noteFolder(a, h.io, notes, ws.root);
    }

    /// The chat is a dream's: its first prompt is one.
    fn isDreamChat(c: *const Chat) bool {
        for (c.messages.items) |m| if (m == .user) return memory.dreamKind(m.user.text) != null;
        return false;
    }

    /// Once a minute: each workspace whose dream is due gets one (the setting:
    /// hours since the last, new chats of the user's since then, nothing
    /// running there).
    fn checkDreams(h: *Hub) void {
        const set = h.st.dream;
        if (set.mode == .off or !h.st.memory_on) return;
        const now = h.clock();
        if (now < h.dream_next_check) return;
        h.dream_next_check = now + 60_000;
        const a = h.scratch.allocator();
        for (h.st.workspaces.items) |ws| {
            if (ws.master or ws.worker == .crashed) continue;
            const last = h.lastDream(a, ws);
            if (now - last.ms < @as(i64, set.hours) * 3_600_000) continue;
            var fresh: usize = 0;
            const busy = for (ws.chats.items) |c| {
                if (c.run.phase.busy()) break true;
                if (c.parent != 0 or c.kind != .normal or c.id <= last.chat or c.from_chat != 0) continue;
                if (c.promptCount() == 0 or isDreamChat(c)) continue;
                fresh += 1;
            } else false;
            if (busy or fresh < set.chats) continue;
            log.info("dream: workspace {d} ({d} new chats since the last)", .{ ws.id, fresh });
            _ = h.startDream(ws, set.mode != .propose) catch |err| log.warn("dream: workspace {d} not started ({t})", .{ ws.id, err });
        }
    }

    /// The model of a workspace's latest chat of the user's (the dream needs
    /// a good one: it judges what is true), else Opus.
    fn dreamModel(h: *Hub, ws: *const protocol.Workspace) u8 {
        if (h.st.model_policy.fast_model.len > 0) {
            if (types.modelIndex(h.st.model_policy.fast_model)) |mi| {
                if (mi < types.models.len and !types.models[mi].hidden and h.st.groupAllowsModel(ws.group, mi)) return mi;
            }
        }
        var i = ws.chats.items.len;
        while (i > 0) {
            i -= 1;
            const c = ws.chats.items[i];
            if (c.parent != 0 or c.kind != .normal) continue;
            if (c.last_turn) |t| if (types.models[t.model].provider != .mock and h.st.groupAllowsModel(ws.group, t.model)) return t.model;
        }
        return h.pickAllowedModel(ws, types.modelIndex("claude-opus-5-5") orelse 0);
    }

    /// A dream in a new chat of the workspace; its id.
    fn startDream(h: *Hub, ws: *protocol.Workspace, observe: bool) CommandError!u32 {
        const a = h.scratch.allocator();
        const id = h.newId();
        var day_buf: [10]u8 = undefined;
        const title = std.fmt.allocPrint(a, "Memory dream {s}", .{memory.localDay(&day_buf, h.clock())}) catch "Memory dream";
        h.emit(.{ .chat_added = .{ .id = id, .workspace = ws.id, .title = title } }, null);
        // whatever the server's mode: nothing is changed unasked
        h.emit(.{ .chat_perm_mode = .{ .chat = id, .mode = .ask_writes } }, null);
        // (first: a dream that fails is not started again at once)
        h.markDream(a, ws, id);
        var rep: protocol.Reply = .{ .id = 0 };
        _ = try h.command(h.master_sink, 0, .{ .prompt = .{
            .chat = id,
            .text = if (observe) "/memory dream observe" else "/memory dream",
            .model = h.dreamModel(ws),
            .max_cost = if (h.st.dream.max_cost > 0) h.st.dream.max_cost else 1.0,
        } }, &rep);
        return id;
    }

    /// A task a dream proposed and the user allowed: a new chat of the
    /// workspace starts on it (in a worktree of its own, when asked and the
    /// folder is a git repository).
    fn startTask(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "start_task")) void {
        const a = h.scratch.allocator();
        const from = h.st.chat(x.from_chat) orelse return;
        if (from.workspace != workspace) return;
        const ws = h.st.workspace(workspace) orelse return;
        const t = std.mem.trim(u8, x.title, " \t\r\n");
        const title = h.gpa.dupe(u8, if (t.len > 0) t[0..@min(t.len, 60)] else "A proposed task") catch "A proposed task";
        const id = h.newId();
        h.emit(.{ .chat_added = .{ .id = id, .workspace = workspace, .title = title } }, null);
        const in_wt = x.worktree and ws.root.len > 0 and gitRepo(h.io, ws.root);
        var rep: protocol.Reply = .{ .id = 0 };
        const cmd: protocol.Command = if (in_wt)
            .{ .worktree_create = .{ .chat = id, .then_prompt = x.text, .model = x.model } }
        else
            .{ .prompt = .{ .chat = id, .text = x.text, .model = x.model } };
        _ = h.command(h.master_sink, 0, cmd, &rep) catch |err|
            return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "The chat was made ({d}) but its agent did not start: {t}", .{ id, err }) catch "not started", id);
        h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Started: chat {d} \"{s}\"{s} works on it. The user follows it there.", .{ id, title, if (in_wt) ", in a worktree of its own," else "" }) catch "Started.", id);
    }

    fn gitRepo(io: std.Io, root: []const u8) bool {
        var buf: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{c}.git", .{ root, std.fs.path.sep }) catch return false;
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }

    /// A dream's run ended: its last answer is its diary, kept with the notes
    /// (`dreams/<day>-<chat>.md`).
    fn dreamEnded(h: *Hub, chat: u32) void {
        const c = h.st.chat(chat) orelse return;
        if (c.parent != 0) return;
        // (the run was the dream's: its latest prompt of the user's is the
        // dream's, not a question asked in its chat afterwards)
        const kind: memory.DreamKind = blk: {
            var k = c.messages.items.len;
            while (k > 0) {
                k -= 1;
                switch (c.messages.items[k]) {
                    .user => |u| if (!u.auto) break :blk memory.dreamKind(u.text) orelse return,
                    else => {},
                }
            }
            return;
        };
        const ws = h.st.workspace(c.workspace) orelse return;
        const a = h.scratch.allocator();
        var answer: []const u8 = "";
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.messages.items[i]) {
                .agent => |t| if (t.len > 0) {
                    answer = t;
                    break;
                },
                else => {},
            }
        }
        if (answer.len == 0) return;
        const dir = h.dreamDir(a, ws) catch return;
        std.Io.Dir.cwd().createDirPath(h.io, dir) catch return;
        var day_buf: [10]u8 = undefined;
        const day = memory.localDay(&day_buf, h.clock());
        const path = std.fmt.allocPrint(a, "{s}{c}{s}-{d}.md", .{ dir, std.fs.path.sep, day, c.id }) catch return;
        const text = std.fmt.allocPrint(a, "# Memory dream {s} ({t})\n\nWorkspace \"{s}\", chat {d}, ${d:.2}.\n\n{s}\n", .{ day, kind, ws.name, c.id, c.totalCost(), answer }) catch return;
        std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = text }) catch |err| log.warn("dream: {s} not written ({t})", .{ path, err });
    }

    // -----------------------------------------------------------------------
    //  Workspace & Global Inbox (with read receipts, expiry, opt-in pickup)
    // -----------------------------------------------------------------------

    const InboxCreate = struct {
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
    };

    const inbox_proposal_ttl_ms: i64 = 7 * 24 * 3_600_000;
    const max_inbox_subject = 200;
    const max_inbox_body = 16 * 1024;
    const max_inbox_outcome = 2 * 1024;

    fn createInboxItem(h: *Hub, x: InboxCreate) CommandError!types.InboxItem {
        const subj0 = std.mem.trim(u8, x.subject, " \t\r\n");
        if (subj0.len == 0) return error.BadRequest;
        if (x.target_workspace != 0 and h.st.workspace(x.target_workspace) == null) return error.UnknownWorkspace;
        const now = h.clock();
        const id = h.next_inbox_id;
        h.next_inbox_id += 1;
        const body0 = std.mem.trim(u8, x.body, " \t\r\n");
        var it: types.InboxItem = .{
            .id = id,
            .target_workspace = x.target_workspace,
            .from_kind = x.from_kind,
            .from_workspace = x.from_workspace,
            .from_chat = x.from_chat,
            .kind = x.kind,
            .priority = x.priority,
            .subject = subj0[0..@min(subj0.len, max_inbox_subject)],
            .body = body0[0..@min(body0.len, max_inbox_body)],
            .goal_id = x.goal_id,
            .created_at = now,
            .due_at = x.due_at,
            .expires_at = x.expires_at,
            .state = .unread,
            .worktree = x.worktree,
        };
        if (it.expires_at == 0 and it.isDreamProposal()) it.expires_at = now + inbox_proposal_ttl_ms;
        h.emit(.{ .inbox_item = it }, null);
        return h.st.inboxItemConst(id) orelse it;
    }

    fn updateInboxItem(h: *Hub, id: u64, next_state: types.InboxState, by_chat: u32, outcome0: []const u8, reroute_ws: u32) CommandError!void {
        const cur = h.st.inboxItemConst(id) orelse return error.BadRequest;
        var it = cur;
        const now = h.clock();
        const was_open = cur.isOpen();
        const out_trim = std.mem.trim(u8, outcome0, " \t\r\n");
        const out_cap = out_trim[0..@min(out_trim.len, max_inbox_outcome)];

        switch (next_state) {
            .unread => {
                it.state = .unread;
                it.read_at = 0;
                it.read_by_chat = 0;
            },
            .read => {
                if (it.state == .unread) {
                    it.state = .read;
                    it.read_at = now;
                    it.read_by_chat = by_chat;
                } else if (it.read_at == 0) {
                    it.read_at = now;
                    it.read_by_chat = by_chat;
                }
            },
            .in_progress => {
                it.state = .in_progress;
                if (it.read_at == 0) {
                    it.read_at = now;
                    it.read_by_chat = by_chat;
                }
                if (by_chat != 0) it.claimed_chat = by_chat;
            },
            .done => {
                it.state = .done;
                if (it.read_at == 0) {
                    it.read_at = now;
                    it.read_by_chat = by_chat;
                }
                it.done_at = now;
                if (out_cap.len > 0) it.outcome = out_cap;
                // Count as accepted only if not already counted when started (in_progress).
                if ((cur.state == .unread or cur.state == .read) and it.isDreamProposal()) {
                    var stats = h.st.inbox_stats;
                    stats.accepted += 1;
                    h.emit(.{ .inbox_stats = stats }, null);
                }
            },
            .dismissed => {
                it.state = .dismissed;
                it.done_at = now;
                if (out_cap.len > 0) it.outcome = out_cap;
                if (was_open and it.isDreamProposal()) {
                    var stats = h.st.inbox_stats;
                    stats.dismissed += 1;
                    h.emit(.{ .inbox_stats = stats }, null);
                }
            },
            .rerouted => {
                if (reroute_ws != 0 and h.st.workspace(reroute_ws) == null) return error.UnknownWorkspace;
                it.target_workspace = reroute_ws;
                it.rerouted_to = reroute_ws;
                it.state = .unread;
                it.read_at = 0;
                it.read_by_chat = 0;
                it.claimed_chat = 0;
            },
        }
        h.emit(.{ .inbox_item = it }, null);
        if (it.goal_id != 0) h.syncGoalFromInbox(it, was_open);

        // Zero-token roll-up back to originator workspace (or global HQ) when a
        // cross-workspace or goal-linked item finishes.
        if (next_state == .done and was_open and cur.kind != .rollup and
            ((cur.from_workspace != 0 and cur.from_workspace != cur.target_workspace) or cur.goal_id != 0))
        {
            const a = h.scratch.allocator();
            const dst: u32 = if (cur.goal_id != 0) 0 else cur.from_workspace;
            if (dst == 0 or h.st.workspace(dst) != null) {
                const ws_label = if (cur.target_workspace == 0) "Global" else if (h.st.workspace(cur.target_workspace)) |w| w.name else "workspace";
                const r_subj = std.fmt.allocPrint(a, "Done (#{d} in {s}): {s}", .{ cur.id, ws_label, cur.subject }) catch cur.subject;
                const r_body = if (it.outcome.len > 0)
                    std.fmt.allocPrint(a, "Inbox item #{d} completed in {s}{s}.\n\nOutcome:\n{s}", .{
                        cur.id,
                        ws_label,
                        if (it.claimed_chat != 0) std.fmt.allocPrint(a, " (chat {d})", .{it.claimed_chat}) catch "" else "",
                        it.outcome,
                    }) catch it.outcome
                else
                    std.fmt.allocPrint(a, "Inbox item #{d} completed in {s}.", .{ cur.id, ws_label }) catch "Completed.";
                _ = h.createInboxItem(.{
                    .target_workspace = dst,
                    .subject = r_subj,
                    .body = r_body,
                    .kind = .rollup,
                    .priority = cur.priority,
                    .from_kind = .agent,
                    .from_workspace = cur.target_workspace,
                    .from_chat = if (by_chat != 0) by_chat else it.claimed_chat,
                    .goal_id = cur.goal_id,
                    .worktree = false,
                }) catch {};
                if (h.st.alerts.enabled and h.st.alerts.on_rollup) {
                    _ = h.fireAlertSync(r_subj, r_body[0..@min(r_body.len, 600)]);
                }
                if (h.st.teams.enabled and h.st.teamsAllowsWorkspace(cur.target_workspace)) {
                    h.teamsPostNotice(r_subj, r_body[0..@min(r_body.len, 900)], cur.target_workspace, it.claimed_chat);
                }
            }
        }
    }

    fn startInboxItem(h: *Hub, id: u64, model_override: u8, worktree_override: ?bool, perm_override: ?types.PermMode, max_cost: f64) CommandError!u32 {
        const cur = h.st.inboxItemConst(id) orelse return error.BadRequest;
        const ws: *protocol.Workspace = if (cur.target_workspace != 0)
            h.st.workspace(cur.target_workspace) orelse return error.UnknownWorkspace
        else
            h.masterWorkspace() orelse if (h.st.workspaces.items.len > 0) h.st.workspaces.items[0] else return error.UnknownWorkspace;

        const a = h.scratch.allocator();
        const title = cur.subject[0..@min(cur.subject.len, 60)];
        const chat_id = h.newId();
        h.emit(.{ .chat_added = .{ .id = chat_id, .workspace = ws.id, .title = title } }, null);
        if (perm_override) |pm| h.emit(.{ .chat_perm_mode = .{ .chat = chat_id, .mode = pm } }, null);

        const now = h.clock();
        var updated = cur;
        const was_unread_or_read = cur.state == .unread or cur.state == .read;
        updated.state = .in_progress;
        updated.claimed_chat = chat_id;
        if (updated.read_at == 0) {
            updated.read_at = now;
            updated.read_by_chat = chat_id;
        }
        h.emit(.{ .inbox_item = updated }, null);
        if (updated.goal_id != 0) h.syncGoalFromInbox(updated, was_unread_or_read);
        if (was_unread_or_read and cur.isDreamProposal()) {
            var stats = h.st.inbox_stats;
            stats.accepted += 1;
            h.emit(.{ .inbox_stats = stats }, null);
        }

        const from_ws_name = if (cur.from_workspace == 0) "" else if (h.st.workspace(cur.from_workspace)) |fw| fw.name else "";
        const prompt = std.fmt.allocPrint(a, "Inbox item #{d} ({t}, from {t}{s}{s}): {s}\n\n{s}", .{
            cur.id,
            cur.kind,
            cur.from_kind,
            if (from_ws_name.len > 0) " in workspace \"" else "",
            if (from_ws_name.len > 0) std.fmt.allocPrint(a, "{s}\"", .{from_ws_name}) catch "" else "",
            cur.subject,
            if (cur.body.len > 0) cur.body else "(no additional details)",
        }) catch cur.subject;

        const model: u8 = if (model_override != 0 and model_override < types.models.len and !types.models[model_override].hidden)
            model_override
        else
            h.dreamModel(ws);
        const use_wt = (worktree_override orelse cur.worktree) and ws.root.len > 0 and gitRepo(h.io, ws.root);
        var rep: protocol.Reply = .{ .id = 0 };
        const cmd: protocol.Command = if (use_wt)
            .{ .worktree_create = .{ .chat = chat_id, .then_prompt = prompt, .model = model } }
        else
            .{ .prompt = .{ .chat = chat_id, .text = prompt, .model = model, .max_cost = max_cost } };
        _ = try h.command(h.master_sink, 0, cmd, &rep);
        return chat_id;
    }

    /// When a chat started from an inbox item finishes its run, mark the item
    /// done with a concise outcome snippet (and roll up if cross-workspace/goal).
    fn inboxChatEnded(h: *Hub, chat: u32) void {
        const c = h.st.chat(chat) orelse return;
        var match_id: u64 = 0;
        for (h.st.inbox.items) |it| {
            if (it.state == .in_progress and it.claimed_chat == chat) {
                match_id = it.id;
                break;
            }
        }
        if (match_id == 0) return;
        var answer: []const u8 = "";
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.messages.items[i]) {
                .agent => |t| if (t.len > 0) {
                    answer = t;
                    break;
                },
                else => {},
            }
        }
        const trimmed = std.mem.trim(u8, answer, " \t\r\n");
        const snippet = trimmed[0..@min(trimmed.len, 600)];
        h.updateInboxItem(match_id, .done, chat, snippet, 0) catch {};
    }

    /// Periodic inbox maintenance: expire old proposals and run opt-in
    /// per-workspace auto-pickup when idle.
    fn checkInbox(h: *Hub) void {
        const now = h.clock();
        if (now < h.inbox_next_check) return;
        h.inbox_next_check = now + 60_000;

        // 1. Expire unread/read items past expires_at
        var expire_ids: [32]u64 = undefined;
        var expire_n: usize = 0;
        for (h.st.inbox.items) |it| {
            if ((it.state == .unread or it.state == .read) and it.expires_at > 0 and now >= it.expires_at) {
                if (expire_n < expire_ids.len) {
                    expire_ids[expire_n] = it.id;
                    expire_n += 1;
                }
            }
        }
        for (expire_ids[0..expire_n]) |id| {
            h.updateInboxItem(id, .dismissed, 0, "expired", 0) catch {};
        }

        // 2. Opt-in per-workspace auto-pickup (off and observe never auto-start)
        for (h.st.workspaces.items) |ws| {
            if (ws.inbox.mode != .ask and ws.inbox.mode != .auto) continue;
            if (ws.worker == .crashed) continue;
            const busy = for (ws.chats.items) |c| {
                if (c.run.phase.busy() or c.run.phase.waiting()) break true;
            } else false;
            if (busy) continue;
            var pick: u64 = 0;
            for (h.st.inbox.items) |it| {
                if (it.target_workspace == ws.id and it.state == .unread and it.kind != .rollup) {
                    pick = it.id;
                    break;
                }
            }
            if (pick == 0) continue;
            const pm: types.PermMode = if (ws.inbox.mode == .auto) .auto_all else .ask_writes;
            const cap = if (ws.inbox.max_cost > 0) ws.inbox.max_cost else 1.0;
            _ = h.startInboxItem(pick, 0, null, pm, cap) catch |err|
                log.warn("inbox auto-pickup: workspace {d} item #{d} failed ({t})", .{ ws.id, pick, err });
        }
    }

    fn resolveInboxTarget(h: *Hub, default_ws: u32, raw: []const u8) ?u32 {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "here") or std.ascii.eqlIgnoreCase(t, "this")) return default_ws;
        if (std.ascii.eqlIgnoreCase(t, "global") or std.ascii.eqlIgnoreCase(t, "hq") or std.mem.eql(u8, t, "0")) return 0;
        const ws = h.findWorkspace(t) orelse return null;
        return ws.id;
    }

    fn xInbox(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "inbox_op")) void {
        const a = h.scratch.allocator();
        const from = h.st.chat(x.from_chat) orelse return;
        if (from.workspace != workspace) return;

        switch (x.action) {
            .send => {
                const dst = h.resolveInboxTarget(workspace, x.target_workspace) orelse
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no workspace \"{s}\" (use \"global\" for the global HQ inbox, or check workspaces).", .{x.target_workspace}) catch "unknown workspace", 0);
                if (dst != 0 and !h.workspacesCanBridge(workspace, dst))
                    return h.xanswer(workspace, x.req, false, "Refused: isolation group boundary between workspaces.", 0);
                const from_kind: types.InboxFrom = if (isDreamChat(from)) .dream else .agent;
                const it = h.createInboxItem(.{
                    .target_workspace = dst,
                    .subject = x.subject,
                    .body = x.body,
                    .kind = x.kind,
                    .priority = x.priority,
                    .from_kind = from_kind,
                    .from_workspace = workspace,
                    .from_chat = from.id,
                    .due_at = x.due_at,
                    .worktree = x.worktree,
                }) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not queue inbox item: {t}", .{err}) catch "failed", 0);
                const where = if (dst == 0) "Global HQ inbox" else if (h.st.workspace(dst)) |w| w.name else "workspace";
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Queued inbox item #{d} in \"{s}\" ({t}, unread). It will wait there without running until started or read.", .{ it.id, where, it.kind }) catch "Queued.", 0);
            },
            .list => {
                const scope = std.mem.trim(u8, x.scope, " \t\r\n");
                const show_all_states = std.ascii.eqlIgnoreCase(x.state, "all");
                const only_unread = std.ascii.eqlIgnoreCase(x.state, "unread");
                const filter_sent = std.ascii.eqlIgnoreCase(scope, "sent");
                const filter_global = std.ascii.eqlIgnoreCase(scope, "global") or std.ascii.eqlIgnoreCase(scope, "hq");
                const filter_all = std.ascii.eqlIgnoreCase(scope, "all");
                var out: std.ArrayList(u8) = .empty;
                var shown: usize = 0;
                var idx = h.st.inbox.items.len;
                while (idx > 0) {
                    idx -= 1;
                    const it = h.st.inbox.items[idx];
                    if (only_unread and it.state != .unread) continue;
                    if (!show_all_states and !only_unread and !it.isOpen()) continue;
                    if (filter_sent) {
                        if (it.from_workspace != workspace) continue;
                    } else if (filter_global) {
                        if (it.target_workspace != 0) continue;
                    } else if (!filter_all) {
                        if (it.target_workspace != workspace) continue;
                    }
                    shown += 1;
                    if (shown > 40) break;
                    const dst_name = if (it.target_workspace == 0) "Global" else if (h.st.workspace(it.target_workspace)) |w| w.name else "?";
                    const src_ws = if (it.from_workspace == 0) "" else if (h.st.workspace(it.from_workspace)) |w| w.name else "";
                    const stamp = if (it.created_at > 0) memory.formatStamp(a, it.created_at, 0) catch "" else "";
                    out.print(a, "#{d} [{t}] ({t}/{t}) -> {s} | From: {t}", .{ it.id, it.state, it.kind, it.priority, dst_name, it.from_kind }) catch {};
                    if (src_ws.len > 0) out.print(a, " ({s} chat {d})", .{ src_ws, it.from_chat }) catch {};
                    if (stamp.len > 0) out.print(a, " {s}", .{stamp}) catch {};
                    if (it.read_at > 0) {
                        if (it.read_by_chat != 0) out.print(a, " | read by chat {d}", .{it.read_by_chat}) catch {} else out.appendSlice(a, " | read by user") catch {};
                    }
                    if (it.claimed_chat != 0) out.print(a, " | chat {d}", .{it.claimed_chat}) catch {};
                    out.print(a, ": {s}\n", .{it.subject}) catch {};
                }
                if (shown == 0) out.appendSlice(a, "(no matching inbox items)\n") catch {};
                h.xanswer(workspace, x.req, true, out.items, 0);
            },
            .read => {
                if (x.id == 0) return h.xanswer(workspace, x.req, false, "an item id is needed", 0);
                const cur = h.st.inboxItemConst(x.id) orelse
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no inbox item #{d}.", .{x.id}) catch "no such item", 0);
                // Reading an unread item stamps the read receipt with this chat id.
                if (cur.state == .unread) {
                    h.updateInboxItem(cur.id, .read, from.id, "", 0) catch {};
                }
                const it = h.st.inboxItemConst(x.id) orelse cur;
                const dst_name = if (it.target_workspace == 0) "Global" else if (h.st.workspace(it.target_workspace)) |w| w.name else "?";
                const src_ws = if (it.from_workspace == 0) "" else if (h.st.workspace(it.from_workspace)) |w| w.name else "";
                const created_s = if (it.created_at > 0) memory.formatStamp(a, it.created_at, 0) catch "" else "";
                const read_s = if (it.read_at > 0) memory.formatStamp(a, it.read_at, 0) catch "" else "";
                var out: std.ArrayList(u8) = .empty;
                out.print(a, "Inbox item #{d}: {s}\nTarget: {s}\nKind: {t} | Priority: {t} | State: {t}\nFrom: {t}", .{
                    it.id, it.subject, dst_name, it.kind, it.priority, it.state, it.from_kind,
                }) catch {};
                if (src_ws.len > 0) out.print(a, " (workspace \"{s}\", chat {d})", .{ src_ws, it.from_chat }) catch {};
                if (created_s.len > 0) out.print(a, "\nCreated: {s}", .{created_s}) catch {};
                if (read_s.len > 0) {
                    if (it.read_by_chat != 0) out.print(a, "\nRead receipt: {s} by chat {d}", .{ read_s, it.read_by_chat }) catch {} else out.print(a, "\nRead receipt: {s} by user", .{read_s}) catch {};
                }
                if (it.claimed_chat != 0) out.print(a, "\nClaimed by: chat {d}", .{it.claimed_chat}) catch {};
                if (it.outcome.len > 0) out.print(a, "\nOutcome: {s}", .{it.outcome}) catch {};
                out.print(a, "\n\n{s}", .{if (it.body.len > 0) it.body else "(no body)"}) catch {};
                h.xanswer(workspace, x.req, true, out.items, 0);
            },
            .update => {
                if (x.id == 0) return h.xanswer(workspace, x.req, false, "an item id is needed", 0);
                const st = std.meta.stringToEnum(types.InboxState, std.mem.trim(u8, x.state, " \t\r\n")) orelse
                    return h.xanswer(workspace, x.req, false, "state must be read, in_progress, done, or dismissed", 0);
                if (st == .rerouted) return h.xanswer(workspace, x.req, false, "use action \"reroute\" with target workspace to move an item", 0);
                h.updateInboxItem(x.id, st, from.id, x.outcome, 0) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not update inbox item #{d}: {t}", .{ x.id, err }) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Inbox item #{d} marked {t}.", .{ x.id, st }) catch "Updated.", 0);
            },
            .reroute => {
                if (x.id == 0) return h.xanswer(workspace, x.req, false, "an item id is needed", 0);
                const dst = h.resolveInboxTarget(workspace, x.target_workspace) orelse
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no workspace \"{s}\".", .{x.target_workspace}) catch "unknown workspace", 0);
                if (dst != 0 and !h.workspacesCanBridge(workspace, dst))
                    return h.xanswer(workspace, x.req, false, "Refused: isolation group boundary between workspaces.", 0);
                h.updateInboxItem(x.id, .rerouted, from.id, "", dst) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not reroute inbox item #{d}: {t}", .{ x.id, err }) catch "failed", 0);
                const where = if (dst == 0) "Global HQ inbox" else if (h.st.workspace(dst)) |w| w.name else "workspace";
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Rerouted inbox item #{d} to \"{s}\" (marked unread there).", .{ x.id, where }) catch "Rerouted.", 0);
            },
        }
    }

    // -----------------------------------------------------------------------
    //  Long-Term Goals / Visions & Meeting Triage Loop
    // -----------------------------------------------------------------------

    fn goalsRoot(h: *Hub, a: Allocator) ![]const u8 {
        if (h.goals_dir.len > 0) return h.goals_dir;
        if (h.data_dir) |d| return std.fs.path.join(a, &.{ d, "goals" });
        const mroot = try h.memoryRoot(a);
        const parent = std.fs.path.dirname(mroot) orelse mroot;
        return std.fs.path.join(a, &.{ parent, "goals" });
    }

    fn slugify(a: Allocator, title: []const u8, id: u64) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var prev_dash = true;
        for (title) |c| {
            if (buf.items.len >= 44) break;
            if (std.ascii.isAlphanumeric(c)) {
                try buf.append(a, std.ascii.toLower(c));
                prev_dash = false;
            } else if (!prev_dash) {
                try buf.append(a, '-');
                prev_dash = true;
            }
        }
        while (buf.items.len > 0 and buf.items[buf.items.len - 1] == '-') _ = buf.pop();
        if (buf.items.len == 0) return std.fmt.allocPrint(a, "goal-{d}", .{id});
        return std.fmt.allocPrint(a, "{s}-{d}", .{ buf.items, id });
    }

    fn ensureHqWorkspace(h: *Hub) *protocol.Workspace {
        if (h.masterWorkspace()) |m| return m;
        const id = h.newId();
        h.emit(.{ .workspace_added = .{ .id = id, .name = "HQ", .open = true, .root = "", .master = true } }, null);
        return h.st.workspace(id).?;
    }

    fn writeGoalBrief(h: *Hub, a: Allocator, g: types.Goal, brief: []const u8) void {
        const dir = h.goalsRoot(a) catch return;
        std.Io.Dir.cwd().createDirPath(h.io, dir) catch return;
        const path = std.fmt.allocPrint(a, "{s}{c}{s}.md", .{ dir, std.fs.path.sep, g.slug }) catch return;
        const tmp = std.fmt.allocPrint(a, "{s}.new", .{path}) catch return;
        var day_buf: [10]u8 = undefined;
        const day = memory.localDay(&day_buf, if (g.updated_at > 0) g.updated_at else h.clock());
        const text = std.fmt.allocPrint(a, "---\nid: {d}\nslug: {s}\ntitle: {s}\ngroup: {s}\nstatus: {t}\nupdated: {s}\n---\n\n# {s}\n\n{s}{s}{s}\n", .{
            g.id,
            g.slug,
            g.title,
            g.group,
            g.status,
            day,
            g.title,
            if (g.summary.len > 0) g.summary else "",
            if (g.summary.len > 0 and brief.len > 0) "\n\n" else "",
            brief,
        }) catch return;
        std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = tmp, .data = text }) catch return;
        std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, h.io) catch {
            std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = text }) catch {};
        };
    }

    fn readGoalBrief(h: *Hub, a: Allocator, id: u64) CommandError![]const u8 {
        const g = h.st.goalConst(id) orelse return error.BadRequest;
        const dir = h.goalsRoot(a) catch return "";
        const path = std.fmt.allocPrint(a, "{s}{c}{s}.md", .{ dir, std.fs.path.sep, g.slug }) catch return "";
        return std.Io.Dir.cwd().readFileAlloc(h.io, path, a, .limited(64 * 1024)) catch "";
    }

    fn createGoal(h: *Hub, title0: []const u8, summary0: []const u8, brief0: []const u8, group0: []const u8, target_at: i64, auto_review: bool) CommandError!types.Goal {
        const a = h.scratch.allocator();
        const title = std.mem.trim(u8, title0, " \t\r\n");
        if (title.len == 0) return error.BadRequest;
        const summary = std.mem.trim(u8, summary0, " \t\r\n");
        const brief = std.mem.trim(u8, brief0, " \t\r\n");
        const grp0 = std.mem.trim(u8, group0, " \t\r\n");
        const grp = if (grp0.len > 0) grp0[0..@min(grp0.len, 32)] else "default";
        const id = h.next_goal_id;
        h.next_goal_id += 1;
        const slug = slugify(a, title, id) catch "goal";
        const hq = h.ensureHqWorkspace();
        const chat_id = h.newId();
        const chat_title = std.fmt.allocPrint(a, "Goal: {s}", .{title[0..@min(title.len, 52)]}) catch "Goal";
        h.emit(.{ .chat_added = .{ .id = chat_id, .workspace = hq.id, .title = chat_title } }, null);
        const now = h.clock();
        const g: types.Goal = .{
            .id = id,
            .slug = slug,
            .title = title[0..@min(title.len, 120)],
            .summary = summary[0..@min(summary.len, 400)],
            .group = grp,
            .status = .active,
            .hq_chat_id = chat_id,
            .created_at = now,
            .updated_at = now,
            .target_at = target_at,
            .auto_review = auto_review,
            .tasks = &.{},
        };
        h.emit(.{ .goal_updated = g }, null);
        h.writeGoalBrief(a, g, brief);
        return h.st.goalConst(id) orelse g;
    }

    fn updateGoal(h: *Hub, id: u64, title_opt: ?[]const u8, summary_opt: ?[]const u8, brief_opt: ?[]const u8, status_opt: ?types.GoalStatus, target_opt: ?i64, auto_opt: ?bool, group_opt: ?[]const u8) CommandError!void {
        const a = h.scratch.allocator();
        var g = h.st.goalConst(id) orelse return error.BadRequest;
        if (title_opt) |t0| {
            const t = std.mem.trim(u8, t0, " \t\r\n");
            if (t.len > 0) g.title = t[0..@min(t.len, 120)];
        }
        if (summary_opt) |s0| {
            const s = std.mem.trim(u8, s0, " \t\r\n");
            g.summary = s[0..@min(s.len, 400)];
        }
        if (status_opt) |st| g.status = st;
        if (target_opt) |ta| g.target_at = ta;
        if (auto_opt) |ar| g.auto_review = ar;
        if (group_opt) |gr0| {
            const gr = std.mem.trim(u8, gr0, " \t\r\n");
            if (gr.len > 0) g.group = gr[0..@min(gr.len, 32)];
        }
        g.updated_at = h.clock();
        h.emit(.{ .goal_updated = g }, null);
        if (brief_opt) |b0| h.writeGoalBrief(a, g, std.mem.trim(u8, b0, " \t\r\n"));
    }

    fn addGoalTask(h: *Hub, goal_id: u64, title0: []const u8, detail0: []const u8, ws_id: u32, status: types.GoalTaskStatus, due_at: i64, dispatch: bool, start_now: bool, worktree: bool) CommandError!struct { task_id: u32, chat_id: u32 } {
        const a = h.scratch.allocator();
        var g = h.st.goalConst(goal_id) orelse return error.BadRequest;
        const title = std.mem.trim(u8, title0, " \t\r\n");
        if (title.len == 0) return error.BadRequest;
        if (ws_id != 0 and h.st.workspace(ws_id) == null) return error.UnknownWorkspace;
        var next_tid: u32 = 1;
        for (g.tasks) |t| next_tid = @max(next_tid, t.id + 1);
        const detail = std.mem.trim(u8, detail0, " \t\r\n");
        var list = try a.alloc(types.GoalTask, g.tasks.len + 1);
        @memcpy(list[0..g.tasks.len], g.tasks);
        list[g.tasks.len] = .{
            .id = next_tid,
            .title = title[0..@min(title.len, 160)],
            .detail = detail[0..@min(detail.len, 4096)],
            .status = status,
            .workspace_id = ws_id,
            .due_at = due_at,
        };
        g.tasks = list;
        g.updated_at = h.clock();
        h.emit(.{ .goal_updated = g }, null);
        var chat_id: u32 = 0;
        if (dispatch or start_now) {
            chat_id = try h.dispatchGoalTask(goal_id, next_tid, ws_id, start_now, worktree);
        }
        return .{ .task_id = next_tid, .chat_id = chat_id };
    }

    fn updateGoalTask(h: *Hub, goal_id: u64, task_id: u32, title_opt: ?[]const u8, detail_opt: ?[]const u8, status_opt: ?types.GoalTaskStatus, ws_opt: ?u32, outcome_opt: ?[]const u8, dispatch: bool, start_now: bool, worktree: bool) CommandError!u32 {
        const a = h.scratch.allocator();
        var g = h.st.goalConst(goal_id) orelse return error.BadRequest;
        const list = try a.dupe(types.GoalTask, g.tasks);
        var found: ?usize = null;
        for (list, 0..) |t, i| if (t.id == task_id) {
            found = i;
            break;
        };
        const idx = found orelse return error.BadRequest;
        if (title_opt) |t0| {
            const t = std.mem.trim(u8, t0, " \t\r\n");
            if (t.len > 0) list[idx].title = t[0..@min(t.len, 160)];
        }
        if (detail_opt) |d0| {
            const d = std.mem.trim(u8, d0, " \t\r\n");
            list[idx].detail = d[0..@min(d.len, 4096)];
        }
        if (status_opt) |st| list[idx].status = st;
        if (ws_opt) |wid| {
            if (wid != 0 and h.st.workspace(wid) == null) return error.UnknownWorkspace;
            list[idx].workspace_id = wid;
        }
        if (outcome_opt) |o0| {
            const o = std.mem.trim(u8, o0, " \t\r\n");
            list[idx].outcome = o[0..@min(o.len, 2048)];
        }
        g.tasks = list;
        g.updated_at = h.clock();
        h.emit(.{ .goal_updated = g }, null);
        if (dispatch or start_now) {
            return try h.dispatchGoalTask(goal_id, task_id, list[idx].workspace_id, start_now, worktree);
        }
        return 0;
    }

    fn dispatchGoalTask(h: *Hub, goal_id: u64, task_id: u32, ws_id: u32, start_now: bool, worktree: bool) CommandError!u32 {
        const a = h.scratch.allocator();
        var g = h.st.goalConst(goal_id) orelse return error.BadRequest;
        const list = try a.dupe(types.GoalTask, g.tasks);
        var found: ?usize = null;
        for (list, 0..) |t, i| if (t.id == task_id) {
            found = i;
            break;
        };
        const idx = found orelse return error.BadRequest;
        const target = if (ws_id != 0) ws_id else list[idx].workspace_id;
        if (target != 0) {
            const tws = h.st.workspace(target) orelse return error.UnknownWorkspace;
            if (!h.st.groupsCanCommunicate(g.group, tws.group)) return error.NotAllowed;
        }
        const body = std.fmt.allocPrint(a, "Goal #{d}: {s}{s}{s}\n\nTask #{d}: {s}\n{s}", .{
            g.id,
            g.title,
            if (g.summary.len > 0) "\nVision: " else "",
            g.summary,
            list[idx].id,
            list[idx].title,
            if (list[idx].detail.len > 0) list[idx].detail else "(no extra detail)",
        }) catch list[idx].detail;
        const it = try h.createInboxItem(.{
            .target_workspace = target,
            .subject = list[idx].title,
            .body = body,
            .kind = .task,
            .priority = .normal,
            .from_kind = .goal,
            .from_workspace = if (h.masterWorkspace()) |m| m.id else 0,
            .from_chat = g.hq_chat_id,
            .goal_id = g.id,
            .due_at = list[idx].due_at,
            .worktree = worktree,
        });
        list[idx].workspace_id = target;
        list[idx].inbox_item_id = it.id;
        if (list[idx].status == .proposed) list[idx].status = .ready;
        g.tasks = list;
        g.updated_at = h.clock();
        h.emit(.{ .goal_updated = g }, null);
        if (start_now) {
            return try h.startInboxItem(it.id, 0, worktree, null, 0);
        }
        return 0;
    }

    /// Closed-loop roll-up: when a Goal-linked inbox item starts, completes, or
    /// is dismissed, sync the GoalTask state, mark the Goal's HQ chat unread,
    /// and optionally trigger auto-review if the Goal opted into it.
    fn syncGoalFromInbox(h: *Hub, it: types.InboxItem, was_open: bool) void {
        if (it.goal_id == 0 or it.kind == .rollup) return;
        const a = h.scratch.allocator();
        var g = h.st.goalConst(it.goal_id) orelse return;
        const list = a.dupe(types.GoalTask, g.tasks) catch return;
        var found: ?usize = null;
        for (list, 0..) |t, i| if (t.inbox_item_id == it.id) {
            found = i;
            break;
        };
        const idx = found orelse return;
        switch (it.state) {
            .in_progress => {
                list[idx].status = .in_progress;
                if (it.claimed_chat != 0) list[idx].chat_id = it.claimed_chat;
            },
            .done => {
                list[idx].status = .done;
                if (it.claimed_chat != 0) list[idx].chat_id = it.claimed_chat;
                if (it.outcome.len > 0) list[idx].outcome = it.outcome;
            },
            .dismissed => {
                if (list[idx].status != .done) list[idx].status = .blocked;
                if (it.outcome.len > 0) list[idx].outcome = it.outcome;
            },
            else => return,
        }
        g.tasks = list;
        g.updated_at = h.clock();
        h.emit(.{ .goal_updated = g }, null);

        if ((it.state == .done or it.state == .dismissed) and was_open and g.hq_chat_id != 0) {
            h.markUnread(g.hq_chat_id);
            if (g.auto_review) if (h.st.chat(g.hq_chat_id)) |hq_chat| if (hq_chat.run.phase == .idle) {
                const ws_name = if (it.target_workspace == 0) "Global" else if (h.st.workspace(it.target_workspace)) |w| w.name else "workspace";
                const note = std.fmt.allocPrint(a, "Goal #{d} (\"{s}\") roll-up: task #{d} \"{s}\" in {s} is now {t}.\nOutcome: {s}\n\nReview the remaining tasks of Goal #{d} and note whether any downstream task should be altered, re-prioritized, or dispatched next.", .{
                    g.id, g.title, list[idx].id, list[idx].title, ws_name, it.state, if (it.outcome.len > 0) it.outcome else "(none)", g.id,
                }) catch return;
                const model = if (hq_chat.last_turn) |lt| lt.model else h.dreamModel(h.ensureHqWorkspace());
                var rep: protocol.Reply = .{ .id = 0 };
                _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = g.hq_chat_id, .text = note, .model = model, .max_cost = 0.5 } }, &rep) catch {};
            };
        }
    }

    fn startMeetingCapture(h: *Hub, title0: []const u8, notes0: []const u8, model0: u8, group0: []const u8) CommandError!u32 {
        const a = h.scratch.allocator();
        const notes = std.mem.trim(u8, notes0, " \t\r\n");
        if (notes.len == 0) return error.BadRequest;
        const hq = h.ensureHqWorkspace();
        var day_buf: [10]u8 = undefined;
        const t = std.mem.trim(u8, title0, " \t\r\n");
        const chat_title = if (t.len > 0)
            std.fmt.allocPrint(a, "Meeting: {s}", .{t[0..@min(t.len, 50)]}) catch "Meeting triage"
        else
            std.fmt.allocPrint(a, "Meeting triage {s}", .{memory.localDay(&day_buf, h.clock())}) catch "Meeting triage";
        const chat_id = h.newId();
        h.emit(.{ .chat_added = .{ .id = chat_id, .workspace = hq.id, .title = chat_title } }, null);

        const ws_view = master.workspacesView(a, &h.st, hq.id) catch "";
        var goals_buf: std.ArrayList(u8) = .empty;
        for (h.st.goals.items) |g| {
            if (g.status != .active) continue;
            goals_buf.print(a, "- Goal #{d} \"{s}\" ({d}/{d} tasks done): {s}\n", .{ g.id, g.title, g.doneCount(), g.tasks.len, g.summary }) catch {};
        }
        const grp = std.mem.trim(u8, group0, " \t\r\n");
        const prompt = std.fmt.allocPrint(a,
            \\# Meeting / Quick-Capture Triage (group: {s})
            \\
            \\Review the notes below. For each concrete action item or decision:
            \\1. Decide whether it belongs to an existing workspace, needs a new workspace, or stays in Global HQ.
            \\2. Decide whether it belongs to an existing Goal or should start a new long-term Goal.
            \\3. Use the `goal` and `inbox` tools to passively record/queue items (do NOT start heavy runs unless asked), and present a clear routing summary for the user to confirm or adjust.
            \\
            \\## Active Goals
            \\{s}
            \\## Workspaces
            \\{s}
            \\## Captured Notes
            \\{s}
        , .{
            if (grp.len > 0) grp else "default",
            if (goals_buf.items.len > 0) goals_buf.items else "(none yet)\n",
            ws_view,
            notes,
        }) catch notes;

        const model: u8 = if (model0 != 0 and model0 < types.models.len and !types.models[model0].hidden)
            model0
        else
            h.dreamModel(hq);
        var rep: protocol.Reply = .{ .id = 0 };
        _ = try h.command(h.master_sink, 0, .{ .prompt = .{ .chat = chat_id, .text = prompt, .model = model } }, &rep);
        return chat_id;
    }

    fn xGoal(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "goal_op")) void {
        const a = h.scratch.allocator();
        const from = h.st.chat(x.from_chat) orelse return;
        if (from.workspace != workspace) return;

        switch (x.action) {
            .list => {
                const show_all = std.ascii.eqlIgnoreCase(x.status, "all");
                var out: std.ArrayList(u8) = .empty;
                var n: usize = 0;
                for (h.st.goals.items) |g| {
                    if (!show_all and g.status != .active) continue;
                    n += 1;
                    out.print(a, "Goal #{d} [{t}] (group {s}, {d}/{d} tasks done, HQ chat {d}): {s}", .{
                        g.id, g.status, g.group, g.doneCount(), g.tasks.len, g.hq_chat_id, g.title,
                    }) catch {};
                    if (g.summary.len > 0) out.print(a, " — {s}", .{g.summary}) catch {};
                    out.append(a, '\n') catch {};
                }
                if (n == 0) out.appendSlice(a, "(no goals)\n") catch {};
                h.xanswer(workspace, x.req, true, out.items, 0);
            },
            .read => {
                if (x.id == 0) return h.xanswer(workspace, x.req, false, "a goal id is needed", 0);
                const g = h.st.goalConst(x.id) orelse
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no Goal #{d}.", .{x.id}) catch "no such goal", 0);
                var out: std.ArrayList(u8) = .empty;
                out.print(a, "Goal #{d} ({s}): {s}\nStatus: {t} | Group: {s} | HQ chat: {d} | Auto-review: {}\n", .{
                    g.id, g.slug, g.title, g.status, g.group, g.hq_chat_id, g.auto_review,
                }) catch {};
                if (g.summary.len > 0) out.print(a, "Summary: {s}\n", .{g.summary}) catch {};
                out.appendSlice(a, "\nTasks:\n") catch {};
                if (g.tasks.len == 0) out.appendSlice(a, "  (no tasks yet)\n") catch {};
                for (g.tasks) |t| {
                    const ws_name = if (t.workspace_id == 0) "Global" else if (h.st.workspace(t.workspace_id)) |w| w.name else "?";
                    out.print(a, "  #{d} [{t}] -> {s}", .{ t.id, t.status, ws_name }) catch {};
                    if (t.inbox_item_id != 0) out.print(a, " (inbox #{d})", .{t.inbox_item_id}) catch {};
                    if (t.chat_id != 0) out.print(a, " (chat {d})", .{t.chat_id}) catch {};
                    out.print(a, ": {s}\n", .{t.title}) catch {};
                    if (t.outcome.len > 0) out.print(a, "      Outcome: {s}\n", .{t.outcome}) catch {};
                }
                const brief = h.readGoalBrief(a, g.id) catch "";
                if (brief.len > 0) out.print(a, "\nBrief file:\n{s}", .{brief}) catch {};
                h.xanswer(workspace, x.req, true, out.items, 0);
            },
            .create => {
                const g = h.createGoal(x.title, x.summary, x.brief, if (x.group.len > 0) x.group else "default", x.target_at, x.auto_review orelse false) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not create goal: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Created Goal #{d} \"{s}\" (slug {s}, HQ chat {d}).", .{ g.id, g.title, g.slug, g.hq_chat_id }) catch "Created.", g.hq_chat_id);
            },
            .update => {
                if (x.id == 0) return h.xanswer(workspace, x.req, false, "a goal id is needed", 0);
                const st_opt: ?types.GoalStatus = if (x.status.len > 0) std.meta.stringToEnum(types.GoalStatus, x.status) orelse
                    return h.xanswer(workspace, x.req, false, "status must be active, paused, done, or archived", 0) else null;
                h.updateGoal(
                    x.id,
                    if (x.title.len > 0) x.title else null,
                    if (x.summary.len > 0) x.summary else null,
                    if (x.brief.len > 0) x.brief else null,
                    st_opt,
                    if (x.target_at != 0) x.target_at else null,
                    x.auto_review,
                    if (x.group.len > 0) x.group else null,
                ) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not update goal: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Updated Goal #{d}.", .{x.id}) catch "Updated.", 0);
            },
            .add_task => {
                if (x.id == 0) return h.xanswer(workspace, x.req, false, "a goal id is needed", 0);
                const ws_id: u32 = if (x.workspace.len > 0)
                    (h.resolveInboxTarget(workspace, x.workspace) orelse
                        return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Unknown workspace \"{s}\".", .{x.workspace}) catch "unknown workspace", 0))
                else
                    0;
                const st: types.GoalTaskStatus = if (x.status.len > 0) std.meta.stringToEnum(types.GoalTaskStatus, x.status) orelse .ready else .ready;
                const res = h.addGoalTask(x.id, x.title, x.detail, ws_id, st, x.due_at, x.dispatch, x.start_now, x.worktree) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not add task: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Added task #{d} to Goal #{d}{s}.", .{
                    res.task_id, x.id, if (res.chat_id != 0) std.fmt.allocPrint(a, " (started chat {d})", .{res.chat_id}) catch "" else if (x.dispatch) " (queued in target inbox)" else "",
                }) catch "Added.", res.chat_id);
            },
            .update_task => {
                if (x.id == 0 or x.task_id == 0) return h.xanswer(workspace, x.req, false, "goal id and task_id are needed", 0);
                const ws_opt: ?u32 = if (x.workspace.len > 0)
                    (h.resolveInboxTarget(workspace, x.workspace) orelse
                        return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Unknown workspace \"{s}\".", .{x.workspace}) catch "unknown workspace", 0))
                else
                    null;
                const st_opt: ?types.GoalTaskStatus = if (x.status.len > 0) std.meta.stringToEnum(types.GoalTaskStatus, x.status) orelse
                    return h.xanswer(workspace, x.req, false, "invalid task status", 0) else null;
                const cid = h.updateGoalTask(
                    x.id,
                    x.task_id,
                    if (x.title.len > 0) x.title else null,
                    if (x.detail.len > 0) x.detail else null,
                    st_opt,
                    ws_opt,
                    if (x.outcome.len > 0) x.outcome else null,
                    x.dispatch,
                    x.start_now,
                    x.worktree,
                ) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not update task: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Updated task #{d} of Goal #{d}{s}.", .{
                    x.task_id, x.id, if (cid != 0) std.fmt.allocPrint(a, " (started chat {d})", .{cid}) catch "" else "",
                }) catch "Updated.", cid);
            },
            .dispatch_task => {
                if (x.id == 0 or x.task_id == 0) return h.xanswer(workspace, x.req, false, "goal id and task_id are needed", 0);
                const ws_id: u32 = if (x.workspace.len > 0)
                    (h.resolveInboxTarget(workspace, x.workspace) orelse
                        return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Unknown workspace \"{s}\".", .{x.workspace}) catch "unknown workspace", 0))
                else
                    0;
                const cid = h.dispatchGoalTask(x.id, x.task_id, ws_id, x.start_now, x.worktree) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not dispatch task: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Dispatched task #{d} of Goal #{d}{s}.", .{
                    x.task_id, x.id, if (cid != 0) std.fmt.allocPrint(a, " (started chat {d})", .{cid}) catch "" else " (queued in target inbox)",
                }) catch "Dispatched.", cid);
            },
        }
    }

    // -----------------------------------------------------------------------
    //  Workspace Context Lifecycle (Topic folders, Move, Spin-off, Batch Memory, Isolation)
    // -----------------------------------------------------------------------

    fn workspacesCanBridge(h: *Hub, a_ws: u32, b_ws: u32) bool {
        if (a_ws == b_ws) return true;
        const wa = h.st.workspace(a_ws) orelse return false;
        const wb = h.st.workspace(b_ws) orelse return false;
        if (wa.master or wb.master) return true;
        return h.st.groupsCanCommunicate(wa.group, wb.group);
    }

    fn workspacesRoot(h: *Hub, a: Allocator) ![]const u8 {
        if (h.workspaces_dir.len > 0) return h.workspaces_dir;
        if (h.data_dir) |d| return std.fs.path.join(a, &.{ d, "workspaces" });
        const mroot = try h.memoryRoot(a);
        const parent = std.fs.path.dirname(mroot) orelse mroot;
        return std.fs.path.join(a, &.{ parent, "workspaces" });
    }

    fn createTopicFolder(h: *Hub, name: []const u8, ws_id: u32) CommandError![]const u8 {
        const a = h.scratch.allocator();
        const base = h.workspacesRoot(a) catch return error.BadRequest;
        const slug = slugify(a, name, ws_id) catch return error.OutOfMemory;
        const dir = std.fs.path.join(a, &.{ base, slug }) catch return error.OutOfMemory;
        const docs_dir = std.fs.path.join(a, &.{ dir, "documents" }) catch return error.OutOfMemory;
        std.Io.Dir.cwd().createDirPath(h.io, docs_dir) catch return error.BadRequest;
        return h.gpa.dupe(u8, dir) catch return error.OutOfMemory;
    }

    fn stampMemoryGroup(h: *Hub, ws_id: u32, root: []const u8, group: []const u8) void {
        const a = h.scratch.allocator();
        const mroot = h.memoryRoot(a) catch return;
        const key = memory.projectKey(a, root, ws_id) catch return;
        const pdir = memory.scopeDir(a, mroot, .project, key) catch return;
        memory.writeGroup(a, h.io, pdir, group);
        if (root.len > 0) memory.noteFolder(a, h.io, pdir, root);
    }

    fn moveProjectNotes(h: *Hub, a: Allocator, from_ws: *const protocol.Workspace, to_ws: *const protocol.Workspace, names: []const []const u8) usize {
        if (names.len == 0) return 0;
        const mroot = h.memoryRoot(a) catch return 0;
        const from_key = memory.projectKey(a, from_ws.root, from_ws.id) catch return 0;
        const to_key = memory.projectKey(a, to_ws.root, to_ws.id) catch return 0;
        const src_dir = memory.scopeDir(a, mroot, .project, from_key) catch return 0;
        const dst_dir = memory.scopeDir(a, mroot, .project, to_key) catch return 0;
        if (std.mem.eql(u8, src_dir, dst_dir)) return 0;
        var moved: usize = 0;
        for (names) |name0| {
            const name = std.mem.trim(u8, name0, " \t\r\n");
            if (!memory.validName(name)) continue;
            const raw = (memory.read(a, h.io, src_dir, name) catch null) orelse continue;
            const fact = (memory.parse(a, name, raw) catch null) orelse continue;
            _ = memory.save(a, h.io, dst_dir, fact) catch continue;
            _ = memory.remove(a, h.io, src_dir, name) catch {};
            moved += 1;
        }
        if (moved > 0) {
            if (to_ws.root.len > 0) memory.noteFolder(a, h.io, dst_dir, to_ws.root);
            memory.writeGroup(a, h.io, dst_dir, to_ws.group);
            h.memoryChanged(from_ws.id, "project");
            h.memoryChanged(to_ws.id, "project");
        }
        return moved;
    }

    fn moveChat(h: *Hub, chat_id: u32, to_ws_id: u32, move_notes: []const []const u8, move_inbox: []const u64) CommandError!void {
        const c = h.st.chat(chat_id) orelse return error.UnknownChat;
        if (c.parent != 0 or c.kind != .normal) return error.NotAllowed;
        if (c.run.phase.busy() or c.run.phase.waiting()) return error.NotAllowed;
        const from_ws_id = c.workspace;
        if (from_ws_id == to_ws_id) return error.BadRequest;
        const from_ws = h.st.workspace(from_ws_id) orelse return error.UnknownWorkspace;
        const to_ws = h.st.workspace(to_ws_id) orelse return error.UnknownWorkspace;
        const a = h.scratch.allocator();

        // Stop workers if running so target worker replays the moved chat cleanly
        // with its full history on next prompt.
        if (h.slotOf(from_ws_id) != null) h.stopWorker(from_ws_id);
        if (h.slotOf(to_ws_id) != null) h.stopWorker(to_ws_id);

        h.emit(.{ .chat_moved = .{ .chat = chat_id, .from_workspace = from_ws_id, .to_workspace = to_ws_id } }, null);

        // Append an explicit context-shift user message so the model knows its
        // folder and project memory changed.
        var day_buf: [10]u8 = undefined;
        const day = memory.localDay(&day_buf, h.clock());
        const note = std.fmt.allocPrint(a, "[Context moved from workspace \"{s}\" to workspace \"{s}\" on {s}. Your working folder ({s}) and project memory now belong to \"{s}\".]", .{
            from_ws.name,
            to_ws.name,
            day,
            if (to_ws.root.len > 0) to_ws.root else "no folder",
            to_ws.name,
        }) catch "[Context moved to a new workspace.]";
        const idx: u32 = @intCast(c.messages.items.len);
        h.emit(.{ .message_added = .{ .chat = chat_id, .index = idx, .msg = .{ .user = .{ .text = note, .created = h.clock(), .auto = true } } } }, null);

        _ = h.moveProjectNotes(a, from_ws, to_ws, move_notes);
        for (move_inbox) |iid| {
            h.updateInboxItem(iid, .rerouted, 0, "", to_ws_id) catch {};
        }
    }

    fn spinoffWorkspace(h: *Hub, x: @FieldType(protocol.Command, "workspace_spinoff")) CommandError!struct { workspace: u32, chat: u32 } {
        const from_ws = h.st.workspace(x.from_workspace) orelse return error.UnknownWorkspace;
        const a = h.scratch.allocator();
        var target_ws_id: u32 = x.to_workspace;
        var chat_id: u32 = 0;

        if (target_ws_id == 0) {
            const name = std.mem.trim(u8, x.new_name, " \t\r\n");
            if (name.len == 0) return error.EmptyName;
            target_ws_id = h.newId();
            const root = if (x.topic and std.mem.trim(u8, x.new_root, " \t\r\n").len == 0)
                try h.createTopicFolder(name, target_ws_id)
            else
                try h.checkFolder(x.new_root);
            h.emit(.{ .workspace_added = .{ .id = target_ws_id, .name = try h.gpa.dupe(u8, name), .root = root, .master = false } }, null);
            const grp0 = std.mem.trim(u8, x.group, " \t\r\n");
            const grp = if (grp0.len > 0) grp0[0..@min(grp0.len, 32)] else from_ws.group;
            if (!std.ascii.eqlIgnoreCase(grp, "default")) {
                h.emit(.{ .workspace_meta = .{ .workspace = target_ws_id, .group = grp, .archived = false } }, null);
                h.stampMemoryGroup(target_ws_id, root, grp);
            }
            chat_id = h.newId();
            const title = std.fmt.allocPrint(a, "Spin-off: {s}", .{name[0..@min(name.len, 50)]}) catch "Spin-off";
            h.emit(.{ .chat_added = .{ .id = chat_id, .workspace = target_ws_id, .title = title } }, null);
        } else {
            if (h.st.workspace(target_ws_id) == null) return error.UnknownWorkspace;
            chat_id = h.newId();
            const title = std.fmt.allocPrint(a, "Handoff from {s}", .{from_ws.name[0..@min(from_ws.name.len, 45)]}) catch "Handoff";
            h.emit(.{ .chat_added = .{ .id = chat_id, .workspace = target_ws_id, .title = title } }, null);
        }

        const to_ws = h.st.workspace(target_ws_id).?;
        const moved_notes = h.moveProjectNotes(a, from_ws, to_ws, x.move_notes);
        var moved_inbox: usize = 0;
        for (x.move_inbox) |iid| {
            if (h.updateInboxItem(iid, .rerouted, 0, "", target_ws_id)) |_| {
                moved_inbox += 1;
            } else |_| {}
        }

        const handoff = std.mem.trim(u8, x.handoff, " \t\r\n");
        const seed_text = std.fmt.allocPrint(a, "[Spun off from workspace \"{s}\"{s}. Moved {d} memory note(s) and {d} inbox item(s).]\n\n{s}", .{
            from_ws.name,
            if (x.from_chat != 0) std.fmt.allocPrint(a, " (chat {d})", .{x.from_chat}) catch "" else "",
            moved_notes,
            moved_inbox,
            if (handoff.len > 0) handoff else "Continue the spun-off work in this workspace.",
        }) catch "Spun off context.";
        h.emit(.{ .message_added = .{ .chat = chat_id, .index = 0, .msg = .{ .user = .{ .text = seed_text, .created = h.clock(), .auto = true } } } }, null);
        return .{ .workspace = target_ws_id, .chat = chat_id };
    }

    fn batchMoveMemory(h: *Hub, x: @FieldType(protocol.Command, "memory_batch_move")) CommandError![]const u8 {
        const a = h.scratch.allocator();
        const from_ws = h.st.workspace(x.from_workspace) orelse return error.UnknownWorkspace;
        const from_sc = memory.Scope.parse(x.from_scope) orelse return error.BadRequest;
        const to_sc = memory.Scope.parse(x.to_scope) orelse return error.BadRequest;
        const to_ws = if (x.to_workspace != 0) (h.st.workspace(x.to_workspace) orelse return error.UnknownWorkspace) else from_ws;
        const mroot = h.memoryRoot(a) catch return error.BadRequest;
        const from_key = memory.projectKey(a, from_ws.root, from_ws.id) catch return error.OutOfMemory;
        const to_key = memory.projectKey(a, to_ws.root, to_ws.id) catch return error.OutOfMemory;
        const src_dir = memory.scopeDir(a, mroot, from_sc, from_key) catch return error.OutOfMemory;
        const dst_dir = memory.scopeDir(a, mroot, to_sc, to_key) catch return error.OutOfMemory;
        if (std.mem.eql(u8, src_dir, dst_dir)) return error.BadRequest;

        var moved: usize = 0;
        var skipped: usize = 0;
        for (x.names) |name0| {
            const name = std.mem.trim(u8, name0, " \t\r\n");
            if (!memory.validName(name)) {
                skipped += 1;
                continue;
            }
            const raw = (memory.read(a, h.io, src_dir, name) catch null) orelse {
                skipped += 1;
                continue;
            };
            const fact = (memory.parse(a, name, raw) catch null) orelse {
                skipped += 1;
                continue;
            };
            _ = memory.save(a, h.io, dst_dir, fact) catch {
                skipped += 1;
                continue;
            };
            _ = memory.remove(a, h.io, src_dir, name) catch {};
            moved += 1;
        }
        if (moved > 0) {
            if (to_sc == .project) {
                if (to_ws.root.len > 0) memory.noteFolder(a, h.io, dst_dir, to_ws.root);
                memory.writeGroup(a, h.io, dst_dir, to_ws.group);
            }
            h.memoryChanged(from_ws.id, x.from_scope);
            h.memoryChanged(to_ws.id, x.to_scope);
        }
        return std.fmt.allocPrint(a, "moved {d} note(s), skipped {d}", .{ moved, skipped }) catch "done";
    }

    // -----------------------------------------------------------------------
    //  Personal Toolbox, Scheduled Routines & Outbound Alerts (Phase 5)
    // -----------------------------------------------------------------------

    fn toolboxGlobalDir(h: *Hub, a: Allocator) ![]const u8 {
        if (h.toolbox_dir.len > 0) return h.toolbox_dir;
        return toolbox.globalDir(a, h.data_dir, try h.memoryRoot(a));
    }

    fn toolboxLocalDir(h: *Hub, a: Allocator, ws_id: u32) ![]const u8 {
        if (ws_id == 0) return "";
        const ws = h.st.workspace(ws_id) orelse return "";
        return toolbox.localDir(a, ws.root);
    }

    fn toolboxSecrets(h: *Hub, a: Allocator) ![]const toolbox.SecretPair {
        var list: std.ArrayList(toolbox.SecretPair) = .empty;
        for (h.ssh_secrets.items) |e| {
            if (std.mem.startsWith(u8, e.name, "toolbox:")) {
                try list.append(a, .{ .name = e.name["toolbox:".len..], .value = e.secret });
            } else if (std.mem.startsWith(u8, e.name, mcp_secret_prefix)) {
                try list.append(a, .{ .name = e.name[mcp_secret_prefix.len..], .value = e.secret });
            }
        }
        return list.items;
    }

    fn listToolboxJson(h: *Hub, a: Allocator, ws_id: u32) CommandError![]const u8 {
        const gdir = h.toolboxGlobalDir(a) catch return "[]";
        const ldir = h.toolboxLocalDir(a, ws_id) catch "";
        const entries = toolbox.scan(a, h.io, gdir, ldir) catch return "[]";
        return std.json.Stringify.valueAlloc(a, entries, .{}) catch return error.OutOfMemory;
    }

    fn registerToolboxItem(h: *Hub, x: @FieldType(protocol.Command, "toolbox_register")) CommandError![]const u8 {
        const a = h.scratch.allocator();
        const ws = if (x.workspace != 0) h.st.workspace(x.workspace) else null;
        const base_dir = if (x.global or ws == null or ws.?.root.len == 0)
            h.toolboxGlobalDir(a) catch return error.BadRequest
        else
            toolbox.localDir(a, ws.?.root) catch return error.BadRequest;

        var src_path: []const u8 = x.source_file;
        if (src_path.len > 0 and !std.fs.path.isAbsolute(src_path)) {
            if (ws) |w| if (w.root.len > 0) {
                src_path = std.fs.path.join(a, &.{ w.root, src_path }) catch src_path;
            };
        }
        const m: toolbox.Manifest = .{
            .name = x.name,
            .description = x.description,
            .runtime = x.runtime,
            .entry = x.entry,
            .parameters = if (x.parameters.len > 0) x.parameters else "{\"type\":\"object\",\"properties\":{}}",
            .secrets = x.secrets,
            .risk = if (x.risk.len > 0) x.risk else "exec",
            .provenance = .{
                .workspace = if (ws) |w| w.name else "global",
                .chat = x.from_chat,
                .created_at = h.clock(),
                .version = 1,
            },
        };
        const dir = toolbox.register(a, h.io, base_dir, m, x.script_body, src_path) catch return error.BadRequest;
        return std.fmt.allocPrint(a, "registered {s} in {s}", .{ x.name, dir }) catch "registered";
    }

    fn runToolboxItem(h: *Hub, a: Allocator, ws_id: u32, name: []const u8, args_json: []const u8) CommandError!toolbox.RunResult {
        const gdir = h.toolboxGlobalDir(a) catch return error.BadRequest;
        const ldir = h.toolboxLocalDir(a, ws_id) catch "";
        const entries = toolbox.scan(a, h.io, gdir, ldir) catch return error.BadRequest;
        const entry = toolbox.find(entries, name) orelse return error.BadRequest;
        const cwd = if (ws_id != 0) (if (h.st.workspace(ws_id)) |w| w.root else "") else "";
        const secs = h.toolboxSecrets(a) catch &.{};
        return toolbox.runTool(a, h.io, entry, args_json, cwd, secs) catch return error.BadRequest;
    }

    fn promoteToolboxItem(h: *Hub, ws_id: u32, name: []const u8) CommandError![]const u8 {
        const a = h.scratch.allocator();
        const gdir = h.toolboxGlobalDir(a) catch return error.BadRequest;
        const ldir = h.toolboxLocalDir(a, ws_id) catch return error.BadRequest;
        if (ldir.len == 0) return error.BadRequest;
        const entries = toolbox.scan(a, h.io, "", ldir) catch return error.BadRequest;
        const entry = toolbox.find(entries, name) orelse return error.BadRequest;
        const dst = toolbox.promote(a, h.io, entry, gdir) catch return error.BadRequest;
        return std.fmt.allocPrint(a, "promoted {s} to {s}", .{ name, dst }) catch "promoted";
    }

    fn exportToolboxSkill(h: *Hub, ws_id: u32, name: []const u8) CommandError![]const u8 {
        const a = h.scratch.allocator();
        const gdir = h.toolboxGlobalDir(a) catch return error.BadRequest;
        const ldir = h.toolboxLocalDir(a, ws_id) catch "";
        const entries = toolbox.scan(a, h.io, gdir, ldir) catch return error.BadRequest;
        const entry = toolbox.find(entries, name) orelse return error.BadRequest;
        const skills_dir = blk: {
            if (ws_id != 0) if (h.st.workspace(ws_id)) |w| if (w.root.len > 0) {
                break :blk std.fs.path.join(a, &.{ w.root, ".agents", "skills" }) catch return error.OutOfMemory;
            };
            const parent = std.fs.path.dirname(gdir) orelse gdir;
            break :blk std.fs.path.join(a, &.{ parent, "skills" }) catch return error.OutOfMemory;
        };
        const dst = toolbox.exportSkill(a, h.io, entry, skills_dir) catch return error.BadRequest;
        return std.fmt.allocPrint(a, "exported skill {s} to {s}", .{ name, dst }) catch "exported";
    }

    fn xToolbox(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "toolbox_op")) void {
        const a = h.scratch.allocator();
        const from = h.st.chat(x.from_chat) orelse return;
        if (from.workspace != workspace) return;
        const gdir = h.toolboxGlobalDir(a) catch return h.xanswer(workspace, x.req, false, "toolbox unavailable", 0);
        const ldir = h.toolboxLocalDir(a, workspace) catch "";

        switch (x.action) {
            .list, .search => {
                const all = toolbox.scan(a, h.io, gdir, ldir) catch return h.xanswer(workspace, x.req, false, "scan failed", 0);
                const entries = if (x.action == .search) (toolbox.searchBm25(a, all, x.query, 20) catch all) else all;
                var out: std.ArrayList(u8) = .empty;
                for (entries) |e| {
                    out.print(a, "- {s} ({s}, {s}, risk:{s}): {s}\n  params: {s}\n", .{
                        e.manifest.name, e.scope, e.manifest.runtime, e.manifest.risk, e.manifest.description, e.manifest.parameters,
                    }) catch {};
                }
                if (entries.len == 0) out.appendSlice(a, "(no matching toolbox tools)\n") catch {};
                h.xanswer(workspace, x.req, true, out.items, 0);
            },
            .run => {
                if (x.name.len == 0) return h.xanswer(workspace, x.req, false, "tool name is required", 0);
                const res = h.runToolboxItem(a, workspace, x.name, x.args_json) catch
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Toolbox tool \"{s}\" not found or failed to launch.", .{x.name}) catch "failed", 0);
                const msg = if (res.ok)
                    (if (res.output.len > 0) res.output else "(ok, no output)")
                else
                    std.fmt.allocPrint(a, "[exit code {d}]\n{s}", .{ res.exit_code, res.output }) catch "failed";
                h.xanswer(workspace, x.req, res.ok, msg, 0);
            },
            .register => {
                const out = h.registerToolboxItem(.{
                    .workspace = workspace,
                    .global = x.global,
                    .name = x.name,
                    .description = x.description,
                    .runtime = x.runtime,
                    .entry = x.entry,
                    .parameters = x.parameters,
                    .risk = x.risk,
                    .script_body = x.script_body,
                    .source_file = x.source_file,
                    .from_chat = from.id,
                }) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not register tool: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, out, 0);
            },
            .promote => {
                const out = h.promoteToolboxItem(workspace, x.name) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not promote tool: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, out, 0);
            },
            .export_skill => {
                const out = h.exportToolboxSkill(workspace, x.name) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not export skill: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, out, 0);
            },
        }
    }

    fn setRoutine(h: *Hub, x0: types.Routine) CommandError!types.Routine {
        const name = std.mem.trim(u8, x0.name, " \t\r\n");
        if (name.len == 0) return error.EmptyName;
        var r = x0;
        if (r.id == 0) {
            r.id = h.next_routine_id;
            h.next_routine_id += 1;
        } else {
            for (h.st.routines.items) |old| if (old.id == r.id) {
                if (r.last_run_at == 0) r.last_run_at = old.last_run_at;
                if (r.last_chat_id == 0) r.last_chat_id = old.last_chat_id;
                break;
            };
        }
        r.name = name[0..@min(name.len, 80)];
        r.every_hours = @max(r.every_hours, 1);
        r.max_cost = if (r.max_cost > 0) @min(r.max_cost, 10) else 0.5;
        if (r.group.len == 0) r.group = "default";
        h.emit(.{ .routine_updated = r }, null);
        h.routine_next_check = 0;
        return r;
    }

    fn runRoutine(h: *Hub, id: u64) CommandError!u32 {
        const a = h.scratch.allocator();
        var r: types.Routine = for (h.st.routines.items) |it| {
            if (it.id == id) break it;
        } else return error.BadRequest;

        const hq = h.ensureHqWorkspace();
        var day_buf: [10]u8 = undefined;
        const day = memory.localDay(&day_buf, h.clock());
        const chat_id = h.newId();
        const chat_title = std.fmt.allocPrint(a, "Routine: {s} ({s})", .{ r.name[0..@min(r.name.len, 36)], day }) catch "Routine";
        h.emit(.{ .chat_added = .{ .id = chat_id, .workspace = hq.id, .title = chat_title } }, null);
        if (r.mode == .observe) h.emit(.{ .chat_perm_mode = .{ .chat = chat_id, .mode = .ask_writes } }, null);

        r.last_run_at = h.clock();
        r.last_chat_id = chat_id;
        h.emit(.{ .routine_updated = r }, null);

        const ws_view = master.workspacesView(a, &h.st, hq.id) catch "";
        var goals_buf: std.ArrayList(u8) = .empty;
        for (h.st.goals.items) |g| {
            if (g.status != .active) continue;
            if (!h.st.groupsCanCommunicate(r.group, g.group)) continue;
            goals_buf.print(a, "- Goal #{d} \"{s}\" ({d}/{d} tasks done): {s}\n", .{ g.id, g.title, g.doneCount(), g.tasks.len, g.summary }) catch {};
        }
        const kind_guide: []const u8 = switch (r.kind) {
            .briefing => "Produce a concise Morning Briefing: highlight unread inbox items, stalled/waiting chats, active Goals due soon, and top 3 recommended priorities for today.",
            .weekly_rollup => "Produce a concise Weekly Roll-up: synthesize completed Goal tasks, key workspace progress, open blockers, and suggested focus for next week.",
            .stale_check => "Audit open inbox items and active Goal tasks for staleness (>3 days unread or stalled) and recommend follow-ups.",
            .custom => "Follow the custom routine instructions below.",
        };
        const mode_note: []const u8 = if (r.mode == .observe)
            "Mode is OBSERVE: read and summarize only; do not modify files or start workspace runs."
        else
            "Mode is ACTIVE: you may queue passive inbox reminders or update Goal notes as needed.";
        const prompt = std.fmt.allocPrint(a, "# Scheduled Routine: {s} ({t}, group: {s})\n\n{s}\n{s}\n{s}\n\n## Active Goals\n{s}\n## Workspaces\n{s}", .{
            r.name,
            r.kind,
            r.group,
            kind_guide,
            mode_note,
            if (r.prompt.len > 0) r.prompt else "",
            if (goals_buf.items.len > 0) goals_buf.items else "(none)\n",
            ws_view,
        }) catch kind_guide;

        const model: u8 = if (r.model != 0 and r.model < types.models.len and !types.models[r.model].hidden)
            r.model
        else
            h.dreamModel(hq);
        var rep: protocol.Reply = .{ .id = 0 };
        _ = try h.command(h.master_sink, 0, .{ .prompt = .{ .chat = chat_id, .text = prompt, .model = model, .max_cost = r.max_cost } }, &rep);
        return chat_id;
    }

    fn checkRoutines(h: *Hub) void {
        const now = h.clock();
        if (now < h.routine_next_check) return;
        h.routine_next_check = now + 60_000;
        const lt = memory.localTimeAt(now, memory.localOffset(now));
        var due_id: u64 = 0;
        for (h.st.routines.items) |r| {
            if (r.mode == .off) continue;
            if (r.last_run_at > 0 and now - r.last_run_at < @as(i64, r.every_hours) * 3_600_000) continue;
            if (r.hour_local) |hr| if (lt.hour != hr) continue;
            if (r.weekday) |wd| if (lt.weekday != wd) continue;
            due_id = r.id;
            break;
        }
        if (due_id == 0) return;
        if (h.masterWorkspace()) |hq| {
            for (hq.chats.items) |c| if (c.run.phase.busy() or c.run.phase.waiting()) return;
        }
        _ = h.runRoutine(due_id) catch |err| log.warn("routine #{d} failed ({t})", .{ due_id, err });
    }

    fn routineChatEnded(h: *Hub, chat: u32) void {
        const c = h.st.chat(chat) orelse return;
        var matched: ?types.Routine = null;
        for (h.st.routines.items) |r| if (r.last_chat_id == chat) {
            matched = r;
            break;
        };
        const r = matched orelse return;
        var answer: []const u8 = "";
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.messages.items[i]) {
                .agent => |t| if (t.len > 0) {
                    answer = t;
                    break;
                },
                else => {},
            }
        }
        const a = h.scratch.allocator();
        const subj = std.fmt.allocPrint(a, "Routine ready: {s}", .{r.name}) catch r.name;
        const trimmed = std.mem.trim(u8, answer, " \t\r\n");
        _ = h.createInboxItem(.{
            .target_workspace = 0,
            .subject = subj,
            .body = trimmed[0..@min(trimmed.len, 4096)],
            .kind = .note,
            .priority = .normal,
            .from_kind = .routine,
            .from_workspace = c.workspace,
            .from_chat = chat,
            .worktree = false,
        }) catch {};
        if (h.st.alerts.enabled and h.st.alerts.on_routine) {
            _ = h.fireAlertSync(subj, trimmed[0..@min(trimmed.len, 600)]);
        }
        if (h.st.teams.enabled and h.st.teamsAllowsGroup(r.group)) {
            h.teamsPostNotice(subj, trimmed[0..@min(trimmed.len, 900)], c.workspace, chat);
        }
    }

    fn findSecretValue(h: *Hub, key: []const u8) []const u8 {
        for (h.ssh_secrets.items) |e| if (std.mem.eql(u8, e.name, key)) return e.secret;
        return "";
    }

    fn fireAlertSync(h: *Hub, title: []const u8, body: []const u8) struct { ok: bool, detail: []const u8 } {
        const cfg = h.st.alerts;
        if (!cfg.enabled) return .{ .ok = false, .detail = "alerts are disabled" };
        const a = h.scratch.allocator();
        var any_sent = false;
        var last_err: []const u8 = "no webhook_url or telegram_chat_id configured";

        if (cfg.webhook_url.len > 0) {
            const payload = std.json.Stringify.valueAlloc(a, .{ .title = title, .body = body, .ts = h.clock() }, .{}) catch return .{ .ok = false, .detail = "oom" };
            const tok = h.findSecretValue("alert:WEBHOOK_TOKEN");
            var client: std.http.Client = .{ .allocator = a, .io = h.io };
            defer client.deinit();
            var resp_buf: std.Io.Writer.Allocating = .init(a);
            const auth_hdr = if (tok.len > 0) std.fmt.allocPrint(a, "Bearer {s}", .{tok}) catch "" else "";
            const extra: []const std.http.Header = if (auth_hdr.len > 0) &.{.{ .name = "authorization", .value = auth_hdr }} else &.{};
            const res = client.fetch(.{
                .location = .{ .url = cfg.webhook_url },
                .method = .POST,
                .payload = payload,
                .keep_alive = false,
                .redirect_behavior = .unhandled,
                .headers = .{ .content_type = .{ .override = "application/json" }, .user_agent = .{ .override = "AgentStudio/1.0" } },
                .extra_headers = extra,
                .response_writer = &resp_buf.writer,
            }) catch |err| {
                last_err = std.fmt.allocPrint(a, "webhook error: {t}", .{err}) catch "webhook error";
                return .{ .ok = false, .detail = last_err };
            };
            const code = @intFromEnum(res.status);
            if (code >= 200 and code < 300) {
                any_sent = true;
            } else {
                last_err = std.fmt.allocPrint(a, "webhook HTTP {d}", .{code}) catch "webhook failed";
            }
        }

        if (cfg.telegram_chat_id.len > 0) {
            const bot_tok = h.findSecretValue("alert:TELEGRAM_BOT_TOKEN");
            if (bot_tok.len == 0) {
                last_err = "missing secret alert:TELEGRAM_BOT_TOKEN";
            } else {
                const url = std.fmt.allocPrint(a, "https://api.telegram.org/bot{s}/sendMessage", .{bot_tok}) catch return .{ .ok = false, .detail = "oom" };
                const text = std.fmt.allocPrint(a, "{s}\n\n{s}", .{ title, body }) catch title;
                const payload = std.json.Stringify.valueAlloc(a, .{ .chat_id = cfg.telegram_chat_id, .text = text }, .{}) catch return .{ .ok = false, .detail = "oom" };
                var client: std.http.Client = .{ .allocator = a, .io = h.io };
                defer client.deinit();
                var resp_buf: std.Io.Writer.Allocating = .init(a);
                const res = client.fetch(.{
                    .location = .{ .url = url },
                    .method = .POST,
                    .payload = payload,
                    .keep_alive = false,
                    .redirect_behavior = .unhandled,
                    .headers = .{ .content_type = .{ .override = "application/json" }, .user_agent = .{ .override = "AgentStudio/1.0" } },
                    .response_writer = &resp_buf.writer,
                }) catch |err| {
                    last_err = std.fmt.allocPrint(a, "telegram error: {t}", .{err}) catch "telegram error";
                    return .{ .ok = any_sent, .detail = last_err };
                };
                const code = @intFromEnum(res.status);
                if (code >= 200 and code < 300) any_sent = true else last_err = std.fmt.allocPrint(a, "telegram HTTP {d}", .{code}) catch "telegram failed";
            }
        }
        return if (any_sent) .{ .ok = true, .detail = "alert delivered" } else .{ .ok = false, .detail = last_err };
    }

    // -----------------------------------------------------------------------
    //  Enterprise Microsoft Teams bridge & read-only context tool
    // -----------------------------------------------------------------------

    fn teamsEnsureStateLoaded(h: *Hub) void {
        if (h.teams_state_loaded) return;
        h.teams_state_loaded = true;
        const dir = h.data_dir orelse return;
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const st = teams.loadState(ta.allocator(), h.io, dir);
        for (st.sent_ids) |id| h.teams_sent_ids.append(h.gpa, h.gpa.dupe(u8, id) catch continue) catch {};
        for (st.seen_ids) |id| h.teams_seen_ids.append(h.gpa, h.gpa.dupe(u8, id) catch continue) catch {};
        for (st.msg_map) |m| h.teams_msg_map.append(h.gpa, .{
            .graph_id = h.gpa.dupe(u8, m.graph_id) catch continue,
            .chat_id = m.chat_id,
            .workspace_id = m.workspace_id,
            .approval_code = h.gpa.dupe(u8, m.approval_code) catch "",
            .approval_msg_idx = m.approval_msg_idx,
            .team_id = h.gpa.dupe(u8, m.team_id) catch "",
            .channel_id = h.gpa.dupe(u8, m.channel_id) catch "",
            .root_msg_id = h.gpa.dupe(u8, m.root_msg_id) catch "",
        }) catch {};
        for (st.deltas) |d| h.teams_deltas.append(h.gpa, .{
            .key = h.gpa.dupe(u8, d.key) catch continue,
            .url = h.gpa.dupe(u8, d.url) catch continue,
        }) catch {};
        for (st.pending_approvals) |p| h.teams_pending.append(h.gpa, .{
            .code = h.gpa.dupe(u8, p.code) catch continue,
            .chat_id = p.chat_id,
            .msg_index = p.msg_index,
            .workspace_id = p.workspace_id,
        }) catch {};
        for (st.pending_followups) |pf| h.teams_pending_followups.append(h.gpa, .{
            .code = h.gpa.dupe(u8, pf.code) catch continue,
            .followup_id = pf.followup_id,
            .group = h.gpa.dupe(u8, pf.group) catch "default",
        }) catch {};
        for (st.prepped_events) |ev_id| h.teams_prepped_events.append(h.gpa, h.gpa.dupe(u8, ev_id) catch continue) catch {};
    }

    fn teamsSaveState(h: *Hub) void {
        const dir = h.data_dir orelse return;
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        teams.saveState(ta.allocator(), h.io, dir, .{
            .sent_ids = h.teams_sent_ids.items,
            .seen_ids = h.teams_seen_ids.items,
            .msg_map = h.teams_msg_map.items,
            .deltas = h.teams_deltas.items,
            .pending_approvals = h.teams_pending.items,
            .pending_followups = h.teams_pending_followups.items,
            .prepped_events = h.teams_prepped_events.items,
        });
    }

    fn teamsRecordSentId(h: *Hub, id: []const u8) void {
        if (id.len == 0) return;
        for (h.teams_sent_ids.items) |x| if (std.mem.eql(u8, x, id)) return;
        if (h.teams_sent_ids.items.len >= 512) _ = h.teams_sent_ids.orderedRemove(0);
        h.teams_sent_ids.append(h.gpa, h.gpa.dupe(u8, id) catch return) catch {};
    }

    fn teamsIsSentOrSeen(h: *Hub, id: []const u8) bool {
        if (id.len == 0) return false;
        for (h.teams_sent_ids.items) |x| if (std.mem.eql(u8, x, id)) return true;
        for (h.teams_seen_ids.items) |x| if (std.mem.eql(u8, x, id)) return true;
        return false;
    }

    fn teamsRecordSeenId(h: *Hub, id: []const u8) void {
        if (id.len == 0) return;
        for (h.teams_seen_ids.items) |x| if (std.mem.eql(u8, x, id)) return;
        if (h.teams_seen_ids.items.len >= 512) _ = h.teams_seen_ids.orderedRemove(0);
        h.teams_seen_ids.append(h.gpa, h.gpa.dupe(u8, id) catch return) catch {};
    }

    fn teamsRecordMap(h: *Hub, entry: teams.MsgCorrelation) void {
        if (entry.graph_id.len == 0) return;
        if (h.teams_msg_map.items.len >= 512) _ = h.teams_msg_map.orderedRemove(0);
        h.teams_msg_map.append(h.gpa, .{
            .graph_id = h.gpa.dupe(u8, entry.graph_id) catch return,
            .chat_id = entry.chat_id,
            .workspace_id = entry.workspace_id,
            .approval_code = h.gpa.dupe(u8, entry.approval_code) catch "",
            .approval_msg_idx = entry.approval_msg_idx,
            .team_id = h.gpa.dupe(u8, entry.team_id) catch "",
            .channel_id = h.gpa.dupe(u8, entry.channel_id) catch "",
            .root_msg_id = h.gpa.dupe(u8, entry.root_msg_id) catch "",
        }) catch {};
    }

    fn teamsLinkChat(h: *Hub, chat_id: u32) void {
        if (chat_id == 0) return;
        for (h.teams_linked_chats.items) |id| if (id == chat_id) return;
        if (h.teams_linked_chats.items.len >= 128) _ = h.teams_linked_chats.orderedRemove(0);
        h.teams_linked_chats.append(h.gpa, chat_id) catch {};
    }

    fn teamsIsLinkedChat(h: *Hub, chat_id: u32) bool {
        for (h.teams_linked_chats.items) |id| if (id == chat_id) return true;
        return false;
    }

    fn teamsGetDelta(h: *Hub, key: []const u8) []const u8 {
        for (h.teams_deltas.items) |d| if (std.mem.eql(u8, d.key, key)) return d.url;
        return "";
    }

    fn teamsSetDelta(h: *Hub, key: []const u8, url: []const u8) void {
        if (url.len == 0) return;
        for (h.teams_deltas.items) |*d| if (std.mem.eql(u8, d.key, key)) {
            d.url = h.gpa.dupe(u8, url) catch return;
            return;
        };
        h.teams_deltas.append(h.gpa, .{
            .key = h.gpa.dupe(u8, key) catch return,
            .url = h.gpa.dupe(u8, url) catch return,
        }) catch {};
    }

    fn teamsValidToken(h: *Hub, a: Allocator) []const u8 {
        const now = h.clock();
        if (h.teams_access_token.len > 0 and now + 30_000 < h.teams_token_expires_ms) {
            return h.teams_access_token;
        }
        // Direct access token stored (e.g. for testing or manual token)
        const stored_acc = h.findSecretValue("teams:access_token");
        const ref_tok = h.findSecretValue("teams:refresh_token");
        if (ref_tok.len > 0 and h.st.teams.client_id.len > 0) {
            const tr = teams.refreshAccessToken(a, h.io, h.st.teams.auth_base_url, h.st.teams.tenant_id, h.st.teams.client_id, ref_tok) catch return stored_acc;
            if (tr.ok and tr.access_token.len > 0) {
                h.teams_access_token = h.gpa.dupe(u8, tr.access_token) catch "";
                h.teams_token_expires_ms = now + @as(i64, tr.expires_in) * 1000;
                if (tr.refresh_token.len > 0) {
                    h.setSecret("teams:refresh_token", tr.refresh_token);
                    h.secretsChanged();
                }
                return h.teams_access_token;
            }
        }
        if (stored_acc.len > 0) {
            h.teams_access_token = h.gpa.dupe(u8, stored_acc) catch "";
            h.teams_token_expires_ms = now + 3_600_000;
            return h.teams_access_token;
        }
        return "";
    }

    /// Finds an optional mapped Teams channel for `ws_id`.
    fn teamsChannelForWorkspace(h: *Hub, ws_id: u32) ?types.TeamsChannelMap {
        for (h.st.teams.channel_map) |m| if (m.workspace_id == ws_id) return m;
        return null;
    }

    /// Finds the channel root message ID previously associated with `chat_id` (if any).
    fn teamsThreadForChat(h: *Hub, chat_id: u32) ?struct { team_id: []const u8, channel_id: []const u8, root_msg_id: []const u8 } {
        var i = h.teams_msg_map.items.len;
        while (i > 0) {
            i -= 1;
            const m = h.teams_msg_map.items[i];
            if (m.chat_id == chat_id and m.team_id.len > 0 and m.channel_id.len > 0 and m.root_msg_id.len > 0) {
                return .{ .team_id = m.team_id, .channel_id = m.channel_id, .root_msg_id = m.root_msg_id };
            }
        }
        return null;
    }

    fn teamsSendHtml(h: *Hub, a: Allocator, ws_id: u32, chat_id: u32, html: []const u8, plain_title: []const u8, plain_body: []const u8, approval_code: []const u8, approval_idx: u32) teams.SendResult {
        h.teamsEnsureStateLoaded();
        const cfg = h.st.teams;
        const tok = h.teamsValidToken(a);
        if (tok.len > 0) {
            var res: teams.SendResult = .{};
            var used_team: []const u8 = "";
            var used_ch: []const u8 = "";
            var used_root: []const u8 = "";
            if (chat_id != 0) if (h.teamsThreadForChat(chat_id)) |th| {
                res = teams.sendChannelMessage(a, h.io, cfg.graph_base_url, tok, th.team_id, th.channel_id, th.root_msg_id, html) catch .{ .ok = false, .err = "channel send error" };
                used_team = th.team_id;
                used_ch = th.channel_id;
                used_root = th.root_msg_id;
            };
            if (!res.ok and res.status == 0 and ws_id != 0) if (h.teamsChannelForWorkspace(ws_id)) |cm| {
                res = teams.sendChannelMessage(a, h.io, cfg.graph_base_url, tok, cm.team_id, cm.channel_id, "", html) catch .{ .ok = false, .err = "channel send error" };
                used_team = cm.team_id;
                used_ch = cm.channel_id;
                used_root = res.id;
            };
            if (!res.ok and res.status == 0 and cfg.self_chat_id.len > 0) {
                res = teams.sendChatMessage(a, h.io, cfg.graph_base_url, tok, cfg.self_chat_id, html) catch .{ .ok = false, .err = "chat send error" };
            }
            if (res.status == 429) {
                h.teams_backoff_until = h.clock() + @as(i64, res.retry_after_s) * 1000;
            }
            if (res.ok and res.id.len > 0) {
                h.teamsRecordSentId(res.id);
                h.teamsRecordMap(.{
                    .graph_id = res.id,
                    .chat_id = chat_id,
                    .workspace_id = ws_id,
                    .approval_code = approval_code,
                    .approval_msg_idx = approval_idx,
                    .team_id = used_team,
                    .channel_id = used_ch,
                    .root_msg_id = used_root,
                });
                h.teamsSaveState();
            }
            if (res.ok or cfg.workflow_webhook_url.len == 0) return res;
        }
        // Fallback: Power Automate / Teams Workflows webhook (zero Entra ID app needed)
        if (cfg.workflow_webhook_url.len > 0) {
            const wtok = h.findSecretValue("teams:workflow_token");
            return teams.sendWorkflowFallback(a, h.io, cfg.workflow_webhook_url, wtok, plain_title, plain_body) catch .{ .ok = false, .err = "workflow webhook error" };
        }
        return .{ .ok = false, .err = "Teams is not authenticated and no workflow_webhook_url is configured" };
    }

    fn teamsPostNotice(h: *Hub, title: []const u8, body: []const u8, ws_id: u32, chat_id: u32) void {
        if (!h.st.teams.enabled) return;
        if (ws_id != 0 and !h.st.teamsAllowsWorkspace(ws_id)) return;
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();
        const html = teams.formatAgentHtml(a, title, chat_id, body) catch return;
        _ = h.teamsSendHtml(a, ws_id, chat_id, html, title, body, "", 0);
    }

    fn teamsNotifyApproval(h: *Hub, c: *const Chat) void {
        if (!h.st.teams.enabled) return;
        if (!h.st.teamsAllowsWorkspace(c.workspace)) return;
        // Find latest pending tool call
        var idx: usize = c.messages.items.len;
        var pending_tool: ?types.Tool = null;
        var pending_idx: u32 = 0;
        while (idx > 0) {
            idx -= 1;
            switch (c.messages.items[idx]) {
                .tool => |t| if (t.approval == .pending) {
                    pending_tool = t;
                    pending_idx = @intCast(idx);
                    break;
                },
                else => {},
            }
        }
        const tool = pending_tool orelse return;
        h.teamsEnsureStateLoaded();
        // Avoid duplicate notifications for the same chat + msg index
        for (h.teams_pending.items) |p| if (p.chat_id == c.id and p.msg_index == pending_idx) return;

        var code_buf: [3]u8 = undefined;
        h.teams_code_seq += 1;
        const code = teams.makeApprovalCode(&code_buf, @as(u64, @bitCast(h.clock())) ^ (h.teams_code_seq * 2654435761) ^ c.id);
        h.teams_pending.append(h.gpa, .{
            .code = h.gpa.dupe(u8, code) catch return,
            .chat_id = c.id,
            .msg_index = pending_idx,
            .workspace_id = c.workspace,
        }) catch return;

        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();
        const ws_name = if (h.st.workspace(c.workspace)) |w| w.name else "workspace";
        const risk = @tagName(h.st.riskOf(tool.name));
        const preview = if (tool.input.len > 0) tool.input else tool.args;
        const html = teams.formatApprovalHtml(a, ws_name, c.id, code, tool.name, risk, preview) catch return;
        const plain_title = std.fmt.allocPrint(a, "Approval Required [code: {s}] · {s}", .{ code, ws_name }) catch "Approval Required";
        const plain_body = std.fmt.allocPrint(a, "Tool: {s} ({s})\n{s}\nReply: allow {s} / deny {s}", .{ tool.name, risk, preview[0..@min(preview.len, 400)], code, code }) catch tool.name;
        _ = h.teamsSendHtml(a, c.workspace, c.id, html, plain_title, plain_body, code, pending_idx);
    }

    fn teamsChatEnded(h: *Hub, chat_id: u32) void {
        // Clear any pending approval tokens for this chat now that it ended
        var k: usize = 0;
        while (k < h.teams_pending.items.len) {
            if (h.teams_pending.items[k].chat_id == chat_id) _ = h.teams_pending.orderedRemove(k) else k += 1;
        }
        if (!h.st.teams.enabled or !h.teamsIsLinkedChat(chat_id)) return;
        const c = h.st.chat(chat_id) orelse return;
        if (!h.st.teamsAllowsWorkspace(c.workspace)) return;
        var answer: []const u8 = "";
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.messages.items[i]) {
                .agent => |t| if (t.len > 0) {
                    answer = t;
                    break;
                },
                else => {},
            }
        }
        if (answer.len == 0) return;
        const ws_name = if (h.st.workspace(c.workspace)) |w| w.name else "HQ";
        const trimmed = std.mem.trim(u8, answer, " \t\r\n");
        h.teamsPostNotice(ws_name, trimmed[0..@min(trimmed.len, 3000)], c.workspace, chat_id);
    }

    fn checkTeams(h: *Hub) void {
        if (!h.st.teams.enabled) return;
        const now = h.clock();
        if (now < h.teams_backoff_until or now < h.teams_next_poll) return;
        // Adaptive backoff: 3s while any allowed chat is busy/waiting, 15s when idle
        var active = h.teams_pending.items.len > 0;
        if (!active) {
            for (h.st.workspaces.items) |ws| {
                if (!h.st.teamsAllowsWorkspace(ws.id)) continue;
                for (ws.chats.items) |c| if (c.run.phase.busy() or c.run.phase.waiting()) {
                    active = true;
                    break;
                };
                if (active) break;
            }
        }
        h.teams_next_poll = now + if (active) @as(i64, 3_000) else @as(i64, 15_000);
        _ = h.pollTeamsNow();
    }

    fn pollTeamsNow(h: *Hub) struct { ok: bool, processed: usize, detail: []const u8 } {
        h.teamsEnsureStateLoaded();
        const cfg = h.st.teams;
        if (!cfg.enabled) return .{ .ok = false, .processed = 0, .detail = "Teams bridge is disabled" };
        const now = h.clock();
        if (now < h.teams_backoff_until) {
            const rem = @divTrunc(h.teams_backoff_until - now, 1000);
            return .{ .ok = false, .processed = 0, .detail = std.fmt.allocPrint(h.scratch.allocator(), "backed off for {d}s (HTTP 429)", .{rem}) catch "backed off" };
        }
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();
        const tok = h.teamsValidToken(a);
        if (tok.len == 0) return .{ .ok = false, .processed = 0, .detail = "no valid Graph access token" };

        var processed: usize = 0;
        const base = teams.graphBase(cfg.graph_base_url);

        // 1. Poll self-chat delta
        if (cfg.self_chat_id.len > 0) {
            const key = std.fmt.allocPrint(a, "chat:{s}", .{cfg.self_chat_id}) catch "chat";
            const saved = h.teamsGetDelta(key);
            const url = if (saved.len > 0) saved else std.fmt.allocPrint(a, "{s}/chats/{s}/messages/delta", .{ base, cfg.self_chat_id }) catch "";
            if (url.len > 0) {
                const dr = teams.pollDelta(a, h.io, url, tok) catch teams.DeltaResult{ .ok = false, .err = "poll error" };
                if (dr.status == 429) {
                    h.teams_backoff_until = now + @as(i64, dr.retry_after_s) * 1000;
                    return .{ .ok = false, .processed = processed, .detail = std.fmt.allocPrint(h.scratch.allocator(), "rate limited (Retry-After {d}s)", .{dr.retry_after_s}) catch "rate limited" };
                }
                if (dr.ok) {
                    if (dr.delta_link.len > 0) h.teamsSetDelta(key, dr.delta_link);
                    for (dr.messages) |m| {
                        if (h.handleTeamsInbound(a, m, null)) processed += 1;
                    }
                }
            }
        }

        // 2. Poll mapped channels (only for workspaces in allowed_groups)
        for (cfg.channel_map) |cm| {
            if (!h.st.teamsAllowsWorkspace(cm.workspace_id)) continue;
            const key = std.fmt.allocPrint(a, "ch:{s}/{s}", .{ cm.team_id, cm.channel_id }) catch continue;
            const saved = h.teamsGetDelta(key);
            const url = if (saved.len > 0) saved else std.fmt.allocPrint(a, "{s}/teams/{s}/channels/{s}/messages/delta", .{ base, cm.team_id, cm.channel_id }) catch continue;
            const dr = teams.pollDelta(a, h.io, url, tok) catch continue;
            if (dr.status == 429) {
                h.teams_backoff_until = now + @as(i64, dr.retry_after_s) * 1000;
                break;
            }
            if (dr.ok) {
                if (dr.delta_link.len > 0) h.teamsSetDelta(key, dr.delta_link);
                for (dr.messages) |m| {
                    if (h.handleTeamsInbound(a, m, cm)) processed += 1;
                }
            }
        }

        if (processed > 0 or h.teams_deltas.items.len > 0) h.teamsSaveState();
        return .{ .ok = true, .processed = processed, .detail = std.fmt.allocPrint(h.scratch.allocator(), "polled ({d} inbound message(s))", .{processed}) catch "polled" };
    }

    fn handleTeamsInbound(h: *Hub, a: Allocator, m: teams.GraphMessage, ch_map: ?types.TeamsChannelMap) bool {
        if (m.deleted or m.id.len == 0) return false;
        // Belt + suspenders echo-loop prevention: tracked sent/seen IDs + agent header check
        if (h.teamsIsSentOrSeen(m.id)) return false;
        h.teamsRecordSeenId(m.id);
        if (teams.isAgentMessage(a, m.body)) return false;

        const clean = teams.stripHtml(a, m.body, true) catch return false;
        if (clean.len == 0) return false;

        // 1. Check explicit 3-char remote approval token (`allow a3f` / `always a3f` / `deny a3f reason`)
        if (teams.parseApprovalReply(clean)) |pa| {
            for (h.teams_pending.items, 0..) |p, pi| {
                if (!std.ascii.eqlIgnoreCase(p.code, pa.code)) continue;
                if (!h.st.teamsAllowsWorkspace(p.workspace_id)) {
                    h.teamsPostNotice("Refused", "Approval target is outside Teams allowed groups.", 0, 0);
                    return true;
                }
                if (!h.st.teams.allow_remote_approve and pa.decision != .deny) {
                    h.teamsPostNotice("Refused", "Remote approvals are disabled in Teams settings (approve locally in Agent Studio UI).", 0, p.chat_id);
                    return true;
                }
                const dec: types.Decision = switch (pa.decision) {
                    .allow => .allow,
                    .always => .always,
                    .deny => .deny,
                };
                var rep: protocol.Reply = .{ .id = 0 };
                _ = h.command(h.master_sink, 0, .{ .approve = .{ .chat = p.chat_id, .index = p.msg_index, .decision = dec, .feedback = pa.feedback } }, &rep) catch {};
                _ = h.teams_pending.orderedRemove(pi);
                const msg = std.fmt.allocPrint(a, "Decision `{t}` applied to chat #{d} (code `{s}`).", .{ dec, p.chat_id, pa.code }) catch "Decision applied.";
                h.teamsPostNotice("Approval", msg, p.workspace_id, p.chat_id);
                return true;
            }
        }

        // 1b. Remote reminder reply: `done <code>` or `snooze <code> [minutes]`
        if (teams.parseFollowUpReply(clean)) |fr| {
            for (h.teams_pending_followups.items, 0..) |pf, fi| {
                if (!std.ascii.eqlIgnoreCase(pf.code, fr.code)) continue;
                if (!h.teamsAllowsGroup(pf.group)) {
                    h.teamsPostNotice("Refused", "Reminder is outside Teams allowed groups.", 0, 0);
                    return true;
                }
                if (fr.action == .done) {
                    h.updateFollowUp(pf.followup_id, .done, null, 0, null, null, null) catch {};
                    _ = h.teams_pending_followups.orderedRemove(fi);
                    h.teamsSaveState();
                    const msg = std.fmt.allocPrint(a, "Marked reminder #{d} done (code `{s}`).", .{ pf.followup_id, fr.code }) catch "Reminder done.";
                    h.teamsPostNotice("Reminder Done", msg, 0, 0);
                } else {
                    h.updateFollowUp(pf.followup_id, .snoozed, null, fr.snooze_minutes, null, null, null) catch {};
                    _ = h.teams_pending_followups.orderedRemove(fi);
                    h.teamsSaveState();
                    const msg = std.fmt.allocPrint(a, "Snoozed reminder #{d} for {d} min (code `{s}`).", .{ pf.followup_id, fr.snooze_minutes, fr.code }) catch "Reminder snoozed.";
                    h.teamsPostNotice("Reminder Snoozed", msg, 0, 0);
                }
                return true;
            }
        }

        // 2. Check quote-reply itemid or channel thread replyToId in correlation map
        const ref_id = if (m.reply_to_id.len > 0) m.reply_to_id else teams.extractQuotedId(m.body);
        if (ref_id.len > 0) {
            var mi = h.teams_msg_map.items.len;
            while (mi > 0) {
                mi -= 1;
                const corr = h.teams_msg_map.items[mi];
                if (std.mem.eql(u8, corr.graph_id, ref_id) or (corr.root_msg_id.len > 0 and std.mem.eql(u8, corr.root_msg_id, ref_id))) {
                    // If quoting an approval message that is still pending, do NOT approve or queue a prompt on casual text!
                    if (corr.approval_code.len > 0) {
                        for (h.teams_pending.items) |p| {
                            if (std.ascii.eqlIgnoreCase(p.code, corr.approval_code)) {
                                const remind = std.fmt.allocPrint(a, "Tool call is still waiting for approval. Reply explicitly with `allow {s}`, `always {s}`, or `deny {s} <reason>`.", .{ p.code, p.code, p.code }) catch "Reply with allow/deny + code.";
                                h.teamsPostNotice("Approval Pending", remind, p.workspace_id, p.chat_id);
                                return true;
                            }
                        }
                    }
                    if (corr.chat_id != 0 and h.st.chat(corr.chat_id) != null) {
                        const c = h.st.chat(corr.chat_id).?;
                        if (!h.st.teamsAllowsWorkspace(c.workspace)) {
                            h.teamsPostNotice("Refused", "Workspace not accessible from Teams.", 0, 0);
                            return true;
                        }
                        h.teamsLinkChat(c.id);
                        var rep: protocol.Reply = .{ .id = 0 };
                        const ws = h.st.workspace(c.workspace).?;
                        const model = if (c.last_turn) |lt| lt.model else h.dreamModel(ws);
                        _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = c.id, .text = clean, .model = model } }, &rep) catch {};
                        return true;
                    }
                    break;
                }
            }
        }

        // 3. Zero-token slash commands: /goals, /inbox, /status, /capture
        if (std.ascii.startsWithIgnoreCase(clean, "/capture")) {
            const notes = std.mem.trim(u8, clean["/capture".len..], " \t\r\n");
            if (notes.len == 0) {
                h.teamsPostNotice("HQ", "Usage: /capture <meeting notes or action items>", 0, 0);
                return true;
            }
            const grp = if (h.st.teams.allowed_groups.len > 0) h.st.teams.allowed_groups[0] else "work";
            const cid = h.startMeetingCapture("Teams Capture", notes, 0, grp) catch 0;
            if (cid != 0) {
                h.teamsLinkChat(cid);
                const msg = std.fmt.allocPrint(a, "Started Meeting Triage in HQ (chat #{d}).", .{cid}) catch "Started triage.";
                h.teamsPostNotice("HQ Triage", msg, 0, cid);
            }
            return true;
        }
        if (std.ascii.eqlIgnoreCase(clean, "/goals")) {
            var buf: std.ArrayList(u8) = .empty;
            for (h.st.goals.items) |g| {
                if (g.status != .active or !h.st.teamsAllowsGroup(g.group)) continue;
                buf.print(a, "- Goal #{d} \"{s}\" ({d}/{d} done)\n", .{ g.id, g.title, g.doneCount(), g.tasks.len }) catch {};
            }
            h.teamsPostNotice("Active Goals", if (buf.items.len > 0) buf.items else "(no active goals in allowed groups)", 0, 0);
            return true;
        }
        if (std.ascii.eqlIgnoreCase(clean, "/inbox")) {
            var buf: std.ArrayList(u8) = .empty;
            for (h.st.inbox.items) |it| {
                if (!it.isOpen()) continue;
                if (it.target_workspace != 0 and !h.st.teamsAllowsWorkspace(it.target_workspace)) continue;
                const dst = if (it.target_workspace == 0) "Global HQ" else if (h.st.workspace(it.target_workspace)) |w| w.name else "?";
                buf.print(a, "- #{d} [{t}] -> {s}: {s}\n", .{ it.id, it.state, dst, it.subject }) catch {};
            }
            h.teamsPostNotice("Open Inbox", if (buf.items.len > 0) buf.items else "(inbox empty)", 0, 0);
            return true;
        }
        if (std.ascii.eqlIgnoreCase(clean, "/status")) {
            var buf: std.ArrayList(u8) = .empty;
            for (h.st.workspaces.items) |ws| {
                if (ws.archived or !h.st.teamsAllowsWorkspace(ws.id)) continue;
                for (ws.chats.items) |c| {
                    if (c.run.phase.busy() or c.run.phase.waiting()) {
                        buf.print(a, "- #{d} {s} ({s}): {t}\n", .{ c.id, c.title, ws.name, c.run.phase }) catch {};
                    }
                }
            }
            h.teamsPostNotice("Status", if (buf.items.len > 0) buf.items else "All allowed chats are idle.", 0, 0);
            return true;
        }

        // 4. Prefix routing: `@workspace <text>` or `#workspace <text>`
        if (clean.len > 2 and (clean[0] == '@' or clean[0] == '#')) {
            const sp = std.mem.indexOfAny(u8, clean, " \t\r\n") orelse clean.len;
            const ws_ref = clean[1..sp];
            const rest = std.mem.trim(u8, clean[sp..], " \t\r\n");
            if (ws_ref.len > 0 and rest.len > 0) {
                const ws = h.findWorkspace(ws_ref) orelse {
                    h.teamsPostNotice("Refused", "Workspace not accessible from Teams.", 0, 0);
                    return true;
                };
                if (!h.st.teamsAllowsWorkspace(ws.id)) {
                    h.teamsPostNotice("Refused", "Workspace not accessible from Teams.", 0, 0);
                    return true;
                }
                const cid = if (ws.chats.items.len > 0) ws.chats.items[ws.chats.items.len - 1].id else h.newChat(ws.id);
                h.teamsLinkChat(cid);
                var rep: protocol.Reply = .{ .id = 0 };
                _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = cid, .text = rest, .model = h.dreamModel(ws) } }, &rep) catch {};
                return true;
            }
        }

        // 5. Mapped channel message -> new chat in that mapped workspace + thread correlation
        if (ch_map) |cm| {
            const ws = h.st.workspace(cm.workspace_id) orelse return true;
            if (!h.st.teamsAllowsWorkspace(ws.id)) return true;
            const cid = h.newChat(ws.id);
            h.teamsLinkChat(cid);
            h.teamsRecordMap(.{
                .graph_id = m.id,
                .chat_id = cid,
                .workspace_id = ws.id,
                .team_id = cm.team_id,
                .channel_id = cm.channel_id,
                .root_msg_id = m.id,
            });
            var rep: protocol.Reply = .{ .id = 0 };
            _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = cid, .text = clean, .model = h.dreamModel(ws) } }, &rep) catch {};
            return true;
        }

        // 6. Plain message in self-chat -> HQ chat
        const hq = h.ensureHqWorkspace();
        const cid = if (hq.chats.items.len > 0) hq.chats.items[hq.chats.items.len - 1].id else h.newChat(hq.id);
        h.teamsLinkChat(cid);
        var rep: protocol.Reply = .{ .id = 0 };
        _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = cid, .text = clean, .model = h.dreamModel(hq) } }, &rep) catch {};
        return true;
    }

    fn xTeams(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "teams_op")) void {
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();
        if (!h.st.teams.enabled or !h.st.teamsAllowsWorkspace(workspace)) {
            return h.xanswer(workspace, x.req, false, "Refused: Microsoft Teams is disabled or this workspace's isolation group is not allowed to access Enterprise Teams.", 0);
        }
        const tok = h.teamsValidToken(a);
        if (tok.len == 0) {
            return h.xanswer(workspace, x.req, false, "Microsoft Teams is not authenticated yet (run agentctl teams auth or configure a Graph token).", 0);
        }
        const base = h.st.teams.graph_base_url;
        const out_txt = switch (x.action) {
            .list_chats => teams.listChatsText(a, h.io, base, tok, x.limit) catch |err| std.fmt.allocPrint(a, "Teams error: {t}", .{err}) catch "Teams error",
            .list_channels => teams.listChannelsText(a, h.io, base, tok) catch |err| std.fmt.allocPrint(a, "Teams error: {t}", .{err}) catch "Teams error",
            .read_messages => teams.readMessagesText(a, h.io, base, tok, x.kind == .channel, x.team_id, x.target_id, x.limit) catch |err| std.fmt.allocPrint(a, "Teams error: {t}", .{err}) catch "Teams error",
        };
        h.xanswer(workspace, x.req, true, out_txt, 0);
    }

    fn teamsIsPreppedEvent(h: *const Hub, event_id: []const u8) bool {
        if (event_id.len == 0) return false;
        for (h.teams_prepped_events.items) |id| if (std.mem.eql(u8, id, event_id)) return true;
        return false;
    }

    fn teamsRecordPreppedEvent(h: *Hub, event_id: []const u8) void {
        if (event_id.len == 0 or h.teamsIsPreppedEvent(event_id)) return;
        if (h.teams_prepped_events.items.len >= 256) _ = h.teams_prepped_events.orderedRemove(0);
        h.teams_prepped_events.append(h.gpa, h.gpa.dupe(u8, event_id) catch return) catch {};
    }

    fn xM365(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "m365_op")) void {
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();
        if (!h.st.teams.enabled or !h.st.teamsAllowsWorkspace(workspace)) {
            return h.xanswer(workspace, x.req, false, "Refused: Microsoft 365 is disabled or this workspace's isolation group is not allowed to access Enterprise M365.", 0);
        }
        const cfg = h.st.teams;
        switch (x.action) {
            .calendar_today, .calendar_range => if (!cfg.m365_calendar) return h.xanswer(workspace, x.req, false, "Microsoft 365 Calendar access is disabled (enable Calendar read in Tools & Alerts -> Microsoft Teams).", 0),
            .mail_list, .mail_read => if (!cfg.m365_mail_read) return h.xanswer(workspace, x.req, false, "Microsoft 365 Email read access is disabled (enable Mail read in Tools & Alerts -> Microsoft Teams).", 0),
            .mail_draft => if (!cfg.m365_mail_draft) return h.xanswer(workspace, x.req, false, "Microsoft 365 Email draft access is disabled (enable Mail drafts only in Tools & Alerts -> Microsoft Teams).", 0),
            .transcripts_list, .transcript_read => if (!cfg.m365_transcripts) return h.xanswer(workspace, x.req, false, "Microsoft 365 Transcripts access is disabled (enable Transcripts read in Tools & Alerts -> Microsoft Teams).", 0),
        }
        const tok = h.teamsValidToken(a);
        if (tok.len == 0) {
            return h.xanswer(workspace, x.req, false, "Microsoft 365 / Teams is not authenticated yet (run agentctl teams auth or configure a Graph token).", 0);
        }
        const base = cfg.graph_base_url;
        const out_txt = switch (x.action) {
            .calendar_today => blk: {
                const now = h.clock();
                const day_ms: i64 = 24 * 3_600_000;
                const day_start = now - @mod(now, day_ms);
                var sbuf: [24]u8 = undefined;
                var ebuf: [24]u8 = undefined;
                const evs = teams.listCalendarEvents(a, h.io, base, tok, teams.formatIsoUtc(&sbuf, day_start), teams.formatIsoUtc(&ebuf, day_start + day_ms), x.limit) catch |err|
                    break :blk std.fmt.allocPrint(a, "M365 Calendar error: {t}", .{err}) catch "M365 Calendar error";
                break :blk teams.formatCalendarText(a, evs) catch "M365 Calendar error";
            },
            .calendar_range => blk: {
                if (x.start_iso.len == 0 or x.end_iso.len == 0) break :blk "start_iso and end_iso are required for calendar_range.";
                const evs = teams.listCalendarEvents(a, h.io, base, tok, x.start_iso, x.end_iso, x.limit) catch |err|
                    break :blk std.fmt.allocPrint(a, "M365 Calendar error: {t}", .{err}) catch "M365 Calendar error";
                break :blk teams.formatCalendarText(a, evs) catch "M365 Calendar error";
            },
            .mail_list => teams.listMailText(a, h.io, base, tok, x.query, x.limit) catch |err|
                std.fmt.allocPrint(a, "M365 Mail error: {t}", .{err}) catch "M365 Mail error",
            .mail_read => teams.readMailText(a, h.io, base, tok, x.message_id) catch |err|
                std.fmt.allocPrint(a, "M365 Mail error: {t}", .{err}) catch "M365 Mail error",
            .mail_draft => teams.createMailDraft(a, h.io, base, tok, x.to, x.subject, x.body) catch |err|
                std.fmt.allocPrint(a, "M365 Mail draft error: {t}", .{err}) catch "M365 Mail draft error",
            .transcripts_list => teams.listTranscriptsText(a, h.io, base, tok, x.meeting_id) catch |err|
                std.fmt.allocPrint(a, "M365 Transcripts error: {t}", .{err}) catch "M365 Transcripts error",
            .transcript_read => teams.readTranscriptText(a, h.io, base, tok, x.meeting_id, x.transcript_id) catch |err|
                std.fmt.allocPrint(a, "M365 Transcript error: {t}", .{err}) catch "M365 Transcript error",
        };
        h.xanswer(workspace, x.req, true, out_txt, 0);
    }

    fn checkM365Prep(h: *Hub) void {
        const cfg = h.st.teams;
        if (!cfg.enabled or !cfg.m365_calendar or cfg.m365_prep_minutes == 0) return;
        const now = h.clock();
        if (now < h.m365_prep_next_check or now < h.teams_backoff_until) return;
        h.m365_prep_next_check = now + 120_000;
        _ = h.runM365PrepNow();
    }

    /// Zero-token deterministic Meeting Prep Brief for upcoming Calendar events
    /// within `m365_prep_minutes` (or next 60 min when triggered manually via `m365_prep_now`).
    fn runM365PrepNow(h: *Hub) u64 {
        const cfg = h.st.teams;
        if (!cfg.enabled or !cfg.m365_calendar) return 0;
        h.teamsEnsureStateLoaded();
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();
        const tok = h.teamsValidToken(a);
        if (tok.len == 0) return 0;

        const now = h.clock();
        const lead_min: i64 = if (cfg.m365_prep_minutes > 0) @intCast(cfg.m365_prep_minutes) else 60;
        var sbuf: [24]u8 = undefined;
        var ebuf: [24]u8 = undefined;
        const evs = teams.listCalendarEvents(
            a,
            h.io,
            cfg.graph_base_url,
            tok,
            teams.formatIsoUtc(&sbuf, now),
            teams.formatIsoUtc(&ebuf, now + lead_min * 60_000),
            20,
        ) catch return 0;

        var prepped: u64 = 0;
        for (evs) |ev| {
            if (ev.is_cancelled or ev.id.len == 0) continue;
            if (h.teamsIsPreppedEvent(ev.id)) continue;

            var body: std.ArrayList(u8) = .empty;
            body.print(a, "Upcoming meeting: **{s}**\nTime: {s} .. {s}\n", .{ ev.subject, ev.start_iso, ev.end_iso }) catch continue;
            if (ev.organizer.len > 0) body.print(a, "Organizer: {s}\n", .{ev.organizer}) catch {};
            if (ev.attendees.len > 0) {
                body.appendSlice(a, "Attendees: ") catch {};
                for (ev.attendees, 0..) |att, i| body.print(a, "{s}{s}", .{ if (i > 0) ", " else "", att }) catch {};
                body.append(a, '\n') catch {};
            }

            // Cross-reference open FollowUps (respecting Teams/M365 group isolation!)
            var fu_hits: usize = 0;
            for (h.st.followups.items) |f| {
                if (f.state != .open) continue;
                if (!h.st.teamsAllowsGroup(f.group)) continue;
                var matched = false;
                if (f.person.len > 0) {
                    if (containsIgnoreCase(ev.organizer, f.person)) matched = true;
                    for (ev.attendees) |att| if (containsIgnoreCase(att, f.person)) {
                        matched = true;
                        break;
                    };
                    if (containsIgnoreCase(ev.subject, f.person)) matched = true;
                }
                if (!matched and ev.subject.len > 0) {
                    var words = std.mem.tokenizeAny(u8, ev.subject, " \t-_/,:;()");
                    while (words.next()) |w| {
                        if (w.len < 4) continue;
                        if (containsIgnoreCase(f.title, w) or containsIgnoreCase(f.detail, w)) {
                            matched = true;
                            break;
                        }
                    }
                }
                if (matched) {
                    if (fu_hits == 0) body.appendSlice(a, "\nOpen follow-ups / waiting on attendees:\n") catch {};
                    fu_hits += 1;
                    body.print(a, "- [{t}] #{d} {s}", .{ f.kind, f.id, f.title }) catch {};
                    if (f.person.len > 0) body.print(a, " (person: {s})", .{f.person}) catch {};
                    body.append(a, '\n') catch {};
                }
            }

            // Cross-reference active Goals (respecting group isolation!)
            var goal_hits: usize = 0;
            for (h.st.goals.items) |g| {
                if (g.status != .active) continue;
                if (!h.st.teamsAllowsGroup(g.group)) continue;
                var matched = false;
                var words = std.mem.tokenizeAny(u8, ev.subject, " \t-_/,:;()");
                while (words.next()) |w| {
                    if (w.len < 4) continue;
                    if (containsIgnoreCase(g.title, w) or containsIgnoreCase(g.summary, w)) {
                        matched = true;
                        break;
                    }
                }
                if (matched) {
                    if (goal_hits == 0) body.appendSlice(a, "\nRelated active Goals:\n") catch {};
                    goal_hits += 1;
                    body.print(a, "- Goal #{d}: {s}\n", .{ g.id, g.title }) catch {};
                }
            }

            // Cross-reference relevant Workspaces (respecting group isolation!)
            var ws_hits: usize = 0;
            for (h.st.workspaces.items) |ws| {
                if (ws.master or !h.st.teamsAllowsGroup(ws.group)) continue;
                if (ws.name.len >= 3 and containsIgnoreCase(ev.subject, ws.name)) {
                    if (ws_hits == 0) body.appendSlice(a, "\nRelevant Workspaces:\n") catch {};
                    ws_hits += 1;
                    body.print(a, "- {s} (group={s})\n", .{ ws.name, ws.group }) catch {};
                }
            }

            const subj = std.fmt.allocPrint(a, "Meeting Prep: {s}", .{ev.subject}) catch "Meeting Prep";
            _ = h.createInboxItem(.{
                .target_workspace = 0,
                .subject = subj,
                .body = body.items,
                .kind = .note,
                .priority = .high,
                .from_kind = .routine,
            }) catch {};

            const html = teams.formatAgentHtml(a, subj, 0, body.items) catch body.items;
            _ = h.teamsSendHtml(a, 0, 0, html, subj, body.items, "", 0);
            h.teamsRecordPreppedEvent(ev.id);
            prepped += 1;
        }
        if (prepped > 0) h.teamsSaveState();
        return prepped;
    }

    /// One-click triage of a Teams Meeting Transcript via HQ Meeting Capture.
    fn triageM365Transcript(h: *Hub, meeting_id: []const u8, transcript_id: []const u8, title0: []const u8) CommandError!u32 {
        const cfg = h.st.teams;
        if (!cfg.enabled or !cfg.m365_transcripts) return error.NotAllowed;
        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();
        const tok = h.teamsValidToken(a);
        if (tok.len == 0) return error.BadRequest;
        const txt = teams.readTranscriptText(a, h.io, cfg.graph_base_url, tok, meeting_id, transcript_id) catch return error.BadRequest;
        if (txt.len == 0) return error.BadRequest;
        const grp = if (cfg.allowed_groups.len > 0 and !std.mem.eql(u8, cfg.allowed_groups[0], "*")) cfg.allowed_groups[0] else "default";
        const title = if (title0.len > 0) title0 else "Teams Transcript Triage";
        return h.startMeetingCapture(title, txt, 0, grp);
    }

    fn forgetReports(h: *Hub, server: []const u8) void {
        var i: usize = 0;
        while (i < h.mcp_reports.items.len) {
            if (std.mem.eql(u8, h.mcp_reports.items[i].server, server)) _ = h.mcp_reports.swapRemove(i) else i += 1;
        }
    }

    /// A real MCP server to look at: the workers that run start it; if none
    // -----------------------------------------------------------------------
    //  Entrance Lobby, Smart Routing (`propose_move`), Templates & Global Search
    // -----------------------------------------------------------------------

    fn templatesRoot(h: *Hub, a: Allocator) ![]const u8 {
        if (h.templates_dir.len > 0) return h.templates_dir;
        if (h.data_dir) |d| return std.fs.path.join(a, &.{ d, "templates" });
        const mroot = try h.memoryRoot(a);
        const parent = std.fs.path.dirname(mroot) orelse mroot;
        return std.fs.path.join(a, &.{ parent, "templates" });
    }

    /// Choose a model allowed by `ws.group`: prefer `preferred`, else the
    /// workspace's latest allowed real model, else the first allowed non-hidden model.
    fn pickAllowedModel(h: *Hub, ws: *const protocol.Workspace, preferred: u8) u8 {
        if (preferred < types.models.len and h.st.groupAllowsModel(ws.group, preferred)) return preferred;
        var i = ws.chats.items.len;
        while (i > 0) {
            i -= 1;
            const c = ws.chats.items[i];
            if (c.parent != 0 or c.kind != .normal) continue;
            if (c.last_turn) |t| {
                if (t.model < types.models.len and types.models[t.model].provider != .mock and h.st.groupAllowsModel(ws.group, t.model)) {
                    return t.model;
                }
            }
        }
        for (types.models, 0..) |m, idx| {
            if (!m.hidden and m.provider != .mock and h.st.groupAllowsModel(ws.group, @intCast(idx))) return @intCast(idx);
        }
        for (types.models, 0..) |m, idx| {
            if (!m.hidden and h.st.groupAllowsModel(ws.group, @intCast(idx))) return @intCast(idx);
        }
        return preferred;
    }

    fn isGoalChat(h: *const Hub, chat_id: u32) bool {
        for (h.st.goals.items) |g| {
            if (g.hq_chat_id == chat_id) return true;
        }
        return false;
    }

    /// Ensure HQ workspace exists and return an Entrance lobby chat (reusing
    /// the latest idle non-Goal HQ chat unless `new_chat` is true).
    fn openEntrance(h: *Hub, new_chat: bool, group0: []const u8) CommandError!struct { workspace: u32, chat: u32 } {
        const hq = h.ensureHqWorkspace();
        if (!new_chat) {
            var i = hq.chats.items.len;
            while (i > 0) {
                i -= 1;
                const c = hq.chats.items[i];
                if (c.parent != 0 or c.kind != .normal) continue;
                if (c.run.phase.busy() or c.run.phase.waiting()) continue;
                if (h.isGoalChat(c.id)) continue;
                if (std.mem.startsWith(u8, c.title, "Memory dream")) continue;
                if (std.mem.startsWith(u8, c.title, "Routine:")) continue;
                return .{ .workspace = hq.id, .chat = c.id };
            }
        }
        const a = h.scratch.allocator();
        const grp = std.mem.trim(u8, group0, " \t\r\n");
        const title = if (grp.len > 0 and !std.ascii.eqlIgnoreCase(grp, "default"))
            std.fmt.allocPrint(a, "Entrance [{s}]", .{grp}) catch "Entrance"
        else
            "Entrance";
        const cid = h.newId();
        h.emit(.{ .chat_added = .{ .id = cid, .workspace = hq.id, .title = title } }, null);
        return .{ .workspace = hq.id, .chat = cid };
    }

    /// Execute an approved Entrance `propose_move` after the HQ chat has ended cleanly.
    fn execProposeMove(h: *Hub, x: @FieldType(wire.FromWorker, "propose_move_exec")) void {
        const c = h.st.chat(x.chat) orelse return;
        const a = h.scratch.allocator();
        var to_ws_id: u32 = 0;

        if (x.new_topic_name.len > 0) {
            const name = std.mem.trim(u8, x.new_topic_name, " \t\r\n");
            if (name.len == 0) return;
            const ws_id = h.newId();
            const root = h.createTopicFolder(name, ws_id) catch {
                h.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = .{ .notice = "Could not create Managed Topic folder for move." } } }, null);
                return;
            };
            defer h.gpa.free(root);
            h.emit(.{ .workspace_added = .{ .id = ws_id, .name = name, .open = true, .root = root, .master = false } }, null);
            const grp0 = std.mem.trim(u8, x.group, " \t\r\n");
            const grp = if (grp0.len > 0) grp0[0..@min(grp0.len, 32)] else "default";
            if (!std.ascii.eqlIgnoreCase(grp, "default")) {
                h.emit(.{ .workspace_meta = .{ .workspace = ws_id, .group = grp, .archived = false } }, null);
            }
            h.stampMemoryGroup(ws_id, root, grp);
            to_ws_id = ws_id;
        } else {
            const ref = std.mem.trim(u8, x.workspace, " \t\r\n");
            const parsed_id = std.fmt.parseInt(u32, ref, 10) catch 0;
            for (h.st.workspaces.items) |ws| {
                if (ws.archived or ws.master) continue;
                if ((parsed_id != 0 and ws.id == parsed_id) or std.ascii.eqlIgnoreCase(ws.name, ref)) {
                    to_ws_id = ws.id;
                    break;
                }
            }
            if (to_ws_id == 0) {
                const msg = std.fmt.allocPrint(a, "Could not move chat: workspace \"{s}\" was not found.", .{ref}) catch "Could not move chat: workspace not found.";
                h.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = .{ .notice = msg } } }, null);
                return;
            }
        }

        h.moveChat(x.chat, to_ws_id, &.{}, &.{}) catch |err| {
            const msg = std.fmt.allocPrint(a, "Could not move chat ({t}).", .{err}) catch "Could not move chat.";
            h.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = .{ .notice = msg } } }, null);
            return;
        };

        const to_ws = h.st.workspace(to_ws_id) orelse return;
        const picked = h.pickAllowedModel(to_ws, x.model);
        if (picked != x.model and picked < types.models.len and x.model < types.models.len) {
            const sw = std.fmt.allocPrint(a, "Model auto-switched from **{s}** to **{s}** to satisfy isolation group `{s}`.", .{
                types.models[x.model].name,
                types.models[picked].name,
                to_ws.group,
            }) catch "Model auto-switched to match workspace isolation group.";
            h.emit(.{ .message_added = .{ .chat = x.chat, .index = @intCast(c.messages.items.len), .msg = .{ .notice = sw } } }, null);
        }

        const next_step = std.mem.trim(u8, x.next_step, " \t\r\n");
        const cont = if (next_step.len > 0)
            std.fmt.allocPrint(a, "[Continuing after moving from Entrance to \"{s}\"]\n{s}", .{ to_ws.name, next_step }) catch next_step
        else
            std.fmt.allocPrint(a, "[Continuing after moving from Entrance to \"{s}\"]\nPlease proceed with the user's request above using this workspace's context.", .{to_ws.name}) catch "Continue working on the user's request above in this workspace.";

        var rep: protocol.Reply = .{ .id = 0 };
        _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = x.chat, .text = cont, .model = picked, .thinking = x.thinking } }, &rep) catch |err| {
            log.warn("propose_move continuation failed on chat {d}: {t}", .{ x.chat, err });
        };
    }

    fn listTemplatesJson(h: *Hub, a: Allocator, ws_id: u32) CommandError![]const u8 {
        const gdir = h.templatesRoot(a) catch return "[]";
        const ws_root: []const u8 = if (ws_id != 0) (if (h.st.workspace(ws_id)) |w| w.root else "") else "";
        const items = templates.listAll(a, h.io, gdir, ws_root) catch return "[]";
        return std.json.Stringify.valueAlloc(a, items, .{}) catch return error.OutOfMemory;
    }

    fn saveTemplate(h: *Hub, x: @FieldType(protocol.Command, "template_save")) CommandError![]const u8 {
        const a = h.scratch.allocator();
        const title = std.mem.trim(u8, x.title, " \t\r\n");
        if (title.len == 0) return error.EmptyName;
        const body = std.mem.trim(u8, x.body, "\r\n");
        if (body.len == 0) return error.BadRequest;
        const slug0 = std.mem.trim(u8, x.slug, " \t\r\n");
        const slug = if (slug0.len > 0) slug0 else (templates.slugify(a, title) catch return error.OutOfMemory);
        if (!templates.validSlug(slug)) return error.BadName;

        const ws = if (x.workspace != 0) h.st.workspace(x.workspace) else null;
        const dir = if (x.global or ws == null or ws.?.root.len == 0)
            h.templatesRoot(a) catch return error.BadRequest
        else
            std.fs.path.join(a, &.{ ws.?.root, ".agents", "templates" }) catch return error.OutOfMemory;

        const grp0 = std.mem.trim(u8, x.group, " \t\r\n");
        const saved = templates.save(a, h.io, dir, .{
            .slug = slug,
            .title = title,
            .description = std.mem.trim(u8, x.description, " \t\r\n"),
            .scope = if (x.global or ws == null or ws.?.root.len == 0) "global" else "workspace",
            .group = if (grp0.len > 0) grp0 else "default",
            .pinned = x.pinned,
            .body = body,
        }) catch return error.BadRequest;
        return saved;
    }

    fn deleteTemplate(h: *Hub, x: @FieldType(protocol.Command, "template_delete")) CommandError!void {
        const a = h.scratch.allocator();
        const slug = std.mem.trim(u8, x.slug, " \t\r\n");
        if (!templates.validSlug(slug)) return error.BadName;
        const ws = if (x.workspace != 0) h.st.workspace(x.workspace) else null;
        const dir = if (x.global or ws == null or ws.?.root.len == 0)
            h.templatesRoot(a) catch return error.BadRequest
        else
            std.fs.path.join(a, &.{ ws.?.root, ".agents", "templates" }) catch return error.OutOfMemory;
        templates.remove(a, h.io, dir, slug) catch return error.NotFound;
    }

    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    fn matchScore(query: []const u8, primary: []const u8, secondary: []const u8) i32 {
        if (query.len == 0) return 10;
        if (std.ascii.eqlIgnoreCase(primary, query)) return 100;
        if (std.ascii.startsWithIgnoreCase(primary, query)) return 80;
        if (containsIgnoreCase(primary, query)) return 60;
        if (secondary.len > 0 and containsIgnoreCase(secondary, query)) return 35;
        // Multi-word AND match across primary + secondary
        var words = std.mem.tokenizeAny(u8, query, " \t");
        var matched: i32 = 0;
        var count: i32 = 0;
        while (words.next()) |w| {
            count += 1;
            if (containsIgnoreCase(primary, w)) {
                matched += 20;
            } else if (secondary.len > 0 and containsIgnoreCase(secondary, w)) {
                matched += 10;
            } else {
                return 0;
            }
        }
        return if (count > 1) matched else 0;
    }

    fn globalSearchJson(h: *Hub, a: Allocator, query0: []const u8, ws_id: u32, limit0: u32) CommandError![]const u8 {
        const query = std.mem.trim(u8, query0, " \t\r\n");
        const limit: usize = @min(@max(limit0, 1), 100);
        var hits: std.ArrayList(types.SearchHit) = .empty;

        // 1. Workspaces & Chats
        for (h.st.workspaces.items) |ws| {
            if (ws.archived) continue;
            const ws_sub = if (ws.master)
                "HQ / Entrance"
            else if (ws.root.len > 0)
                std.fmt.allocPrint(a, "[{s}] {s}", .{ ws.group, ws.root }) catch ws.root
            else
                std.fmt.allocPrint(a, "[{s}] no folder", .{ws.group}) catch ws.group;
            const ws_score = matchScore(query, ws.name, ws_sub);
            if (ws_score > 0) {
                const first_chat: u32 = if (ws.chats.items.len > 0) ws.chats.items[ws.chats.items.len - 1].id else 0;
                hits.append(a, .{
                    .kind = "workspace",
                    .id = std.fmt.allocPrint(a, "{d}", .{ws.id}) catch "0",
                    .title = ws.name,
                    .subtitle = ws_sub,
                    .workspace_id = ws.id,
                    .chat_id = first_chat,
                    .score = ws_score + (if (ws.master) @as(i32, 15) else 8),
                }) catch {};
            }
            for (ws.chats.items) |c| {
                if (c.parent != 0 or c.kind == .watch) continue;
                const chat_label = if (c.name.len > 0) std.fmt.allocPrint(a, "@{s} {s}", .{ c.name, c.title }) catch c.title else c.title;
                const sub = std.fmt.allocPrint(a, "{s} · #{d}", .{ ws.name, c.id }) catch ws.name;
                const cs = matchScore(query, chat_label, sub);
                if (cs > 0) {
                    hits.append(a, .{
                        .kind = "chat",
                        .id = std.fmt.allocPrint(a, "{d}", .{c.id}) catch "0",
                        .title = chat_label,
                        .subtitle = sub,
                        .workspace_id = ws.id,
                        .chat_id = c.id,
                        .score = cs + (if (c.unread) @as(i32, 12) else 0) + (if (c.name.len > 0) @as(i32, 6) else 0),
                    }) catch {};
                }
            }
        }

        // 2. Goals
        for (h.st.goals.items) |g| {
            if (g.status == .archived) continue;
            const sub = std.fmt.allocPrint(a, "Goal #{d} [{s}] · {d}/{d} done · {s}", .{ g.id, g.group, g.doneCount(), g.tasks.len, g.summary }) catch g.summary;
            const gs = matchScore(query, g.title, sub);
            if (gs > 0) {
                hits.append(a, .{
                    .kind = "goal",
                    .id = std.fmt.allocPrint(a, "{d}", .{g.id}) catch "0",
                    .title = g.title,
                    .subtitle = sub,
                    .workspace_id = if (h.masterWorkspace()) |m| m.id else 0,
                    .chat_id = g.hq_chat_id,
                    .score = gs + 5,
                }) catch {};
            }
        }

        // 3. Open Inbox items
        for (h.st.inbox.items) |it| {
            if (!it.isOpen()) continue;
            const ws_name = if (it.target_workspace == 0) "Global HQ" else if (h.st.workspace(it.target_workspace)) |w| w.name else "Workspace";
            const sub = std.fmt.allocPrint(a, "Inbox #{d} -> {s} · {s}", .{ it.id, ws_name, it.body }) catch ws_name;
            const is = matchScore(query, it.subject, sub);
            if (is > 0) {
                hits.append(a, .{
                    .kind = "inbox",
                    .id = std.fmt.allocPrint(a, "{d}", .{it.id}) catch "0",
                    .title = it.subject,
                    .subtitle = sub,
                    .workspace_id = it.target_workspace,
                    .chat_id = it.claimed_chat,
                    .score = is + (if (it.state == .unread) @as(i32, 10) else 2),
                }) catch {};
            }
        }

        // 3b. Open Reminders & Commitments ("Waiting On Others")
        for (h.st.followups.items) |f| {
            if (!f.isOpen()) continue;
            const klabel: []const u8 = switch (f.kind) {
                .reminder => "Reminder",
                .waiting_on => "Waiting on",
                .promised => "Promised",
            };
            const sub = if (f.person.len > 0)
                std.fmt.allocPrint(a, "{s} {s} [{s}] · {s}", .{ klabel, f.person, f.group, f.detail }) catch klabel
            else
                std.fmt.allocPrint(a, "{s} [{s}] · {s}", .{ klabel, f.group, f.detail }) catch klabel;
            const fs = matchScore(query, f.title, sub);
            if (fs > 0) {
                hits.append(a, .{
                    .kind = "followup",
                    .id = std.fmt.allocPrint(a, "{d}", .{f.id}) catch "0",
                    .title = f.title,
                    .subtitle = sub,
                    .workspace_id = f.workspace_id,
                    .chat_id = f.chat_id,
                    .score = fs + 11,
                }) catch {};
            }
        }

        // 4. Templates
        const gdir = h.templatesRoot(a) catch "";
        const ws_root: []const u8 = if (ws_id != 0) (if (h.st.workspace(ws_id)) |w| w.root else "") else "";
        if (gdir.len > 0) {
            const tpls = templates.listAll(a, h.io, gdir, ws_root) catch &.{};
            for (tpls) |tp| {
                const sub = std.fmt.allocPrint(a, "{s} template · {s}", .{ tp.scope, tp.description }) catch tp.description;
                const ts = matchScore(query, tp.title, sub);
                if (ts > 0) {
                    hits.append(a, .{
                        .kind = "template",
                        .id = tp.slug,
                        .title = tp.title,
                        .subtitle = sub,
                        .workspace_id = ws_id,
                        .score = ts + (if (tp.pinned) @as(i32, 14) else 4),
                    }) catch {};
                }
            }
        }

        // 5. Personal Toolbox tools (zero-token run)
        const tb_gdir = h.toolboxGlobalDir(a) catch "";
        const tb_ldir = h.toolboxLocalDir(a, ws_id) catch "";
        if (tb_gdir.len > 0) {
            const tools_list = toolbox.scan(a, h.io, tb_gdir, tb_ldir) catch &.{};
            for (tools_list) |e| {
                const sub = std.fmt.allocPrint(a, "Toolbox ({s}, {s}) · {s}", .{ e.scope, e.manifest.runtime, e.manifest.description }) catch e.manifest.description;
                const tbs = matchScore(query, e.manifest.name, sub);
                if (tbs > 0) {
                    hits.append(a, .{
                        .kind = "toolbox",
                        .id = e.manifest.name,
                        .title = e.manifest.name,
                        .subtitle = sub,
                        .workspace_id = ws_id,
                        .score = tbs + 6,
                    }) catch {};
                }
            }
        }

        // 6. Memory notes (when query is non-empty, search user + workspace notes)
        if (query.len > 0) {
            if (h.memoryRoot(a)) |mroot| {
                const scan_ws_id: u32 = if (ws_id != 0) ws_id else if (h.st.workspaces.items.len > 0) h.st.workspaces.items[0].id else 0;
                const scan_root: []const u8 = if (h.st.workspace(scan_ws_id)) |w| w.root else "";
                if (memory.panelList(a, h.io, mroot, scan_root, scan_ws_id)) |ml| {
                    for (ml.notes) |n| {
                        const ms = matchScore(query, n.name, n.description);
                        if (ms > 0) {
                            hits.append(a, .{
                                .kind = "memory",
                                .id = std.fmt.allocPrint(a, "{s}:{s}", .{ n.scope, n.name }) catch n.name,
                                .title = n.name,
                                .subtitle = std.fmt.allocPrint(a, "Memory ({s}) · {s}", .{ n.scope, n.description }) catch n.description,
                                .workspace_id = scan_ws_id,
                                .score = ms,
                            }) catch {};
                        }
                    }
                } else |_| {}
            } else |_| {}
            // 7. Topic / workspace `documents/` BM25 full-text search (Office, PDF, Markdown)
            var ws_roots: std.ArrayList(docs.WorkspaceRoot) = .empty;
            for (h.st.workspaces.items) |ws| {
                if (ws.archived or ws.root.len == 0) continue;
                ws_roots.append(a, .{ .id = ws.id, .name = ws.name, .root = ws.root }) catch {};
            }
            if (ws_roots.items.len > 0) {
                if (docs.searchTopicDocs(a, h.io, ws_roots.items, query, 10)) |dhits| {
                    for (dhits) |dh| {
                        hits.append(a, .{
                            .kind = "doc",
                            .id = dh.rel_path,
                            .title = dh.rel_path,
                            .subtitle = std.fmt.allocPrint(a, "{s} · {s}", .{ dh.workspace_name, dh.snippet }) catch dh.workspace_name,
                            .workspace_id = dh.workspace_id,
                            .score = dh.score + 4,
                        }) catch {};
                    }
                } else |_| {}
            }
        }

        std.mem.sort(types.SearchHit, hits.items, {}, struct {
            fn lessThan(_: void, x: types.SearchHit, y: types.SearchHit) bool {
                if (x.score != y.score) return x.score > y.score;
                return std.ascii.lessThanIgnoreCase(x.title, y.title);
            }
        }.lessThan);
        const slice = hits.items[0..@min(hits.items.len, limit)];
        return std.json.Stringify.valueAlloc(a, slice, .{}) catch return error.OutOfMemory;
    }

    // -----------------------------------------------------------------------
    //  Phase 7: Unified Reminders, "Waiting On Others", Soft Spend Guardrails
    // -----------------------------------------------------------------------

    fn teamsAllowsGroup(h: *const Hub, group0: []const u8) bool {
        if (!h.st.teams.enabled) return false;
        const g = if (group0.len > 0) group0 else "default";
        for (h.st.teams.allowed_groups) |allow| {
            if (std.ascii.eqlIgnoreCase(allow, g)) return true;
        }
        return false;
    }

    fn addFollowUp(
        h: *Hub,
        kind: types.FollowUpKind,
        title0: []const u8,
        detail0: []const u8,
        person0: []const u8,
        due_at: i64,
        group0: []const u8,
        workspace_id: u32,
        goal_id: u64,
        chat_id: u32,
    ) CommandError!types.FollowUp {
        const title = std.mem.trim(u8, title0, " \t\r\n");
        if (title.len == 0) return error.BadRequest;
        const grp0 = std.mem.trim(u8, group0, " \t\r\n");
        const grp = if (grp0.len > 0) grp0[0..@min(grp0.len, 32)] else if (workspace_id != 0) (if (h.st.workspace(workspace_id)) |w| w.group else "default") else "default";
        const id = h.next_followup_id;
        h.next_followup_id += 1;
        const item: types.FollowUp = .{
            .id = id,
            .kind = kind,
            .title = title,
            .detail = std.mem.trim(u8, detail0, " \t\r\n"),
            .person = std.mem.trim(u8, person0, " \t\r\n"),
            .due_at = due_at,
            .state = .open,
            .group = grp,
            .workspace_id = workspace_id,
            .goal_id = goal_id,
            .chat_id = chat_id,
            .created_at = h.clock(),
        };
        h.emit(.{ .followup_updated = item }, null);
        h.followup_next_check = 0;
        return item;
    }

    fn updateFollowUp(
        h: *Hub,
        id: u64,
        state: ?types.FollowUpState,
        due_at: ?i64,
        snooze_minutes: u32,
        title: ?[]const u8,
        detail: ?[]const u8,
        person: ?[]const u8,
    ) CommandError!void {
        const cur = h.st.followupConst(id) orelse return error.NotFound;
        var next = cur;
        if (title) |t0| {
            const t = std.mem.trim(u8, t0, " \t\r\n");
            if (t.len > 0) next.title = t;
        }
        if (detail) |d| next.detail = std.mem.trim(u8, d, " \t\r\n");
        if (person) |p| next.person = std.mem.trim(u8, p, " \t\r\n");
        if (due_at) |d| {
            next.due_at = d;
            next.notified_at = 0;
        }
        if (snooze_minutes > 0) {
            next.state = .snoozed;
            next.snoozed_until = h.clock() + @as(i64, snooze_minutes) * 60_000;
            next.notified_at = 0;
        } else if (state) |st_val| {
            next.state = st_val;
            if (st_val == .done) next.done_at = h.clock();
            if (st_val == .open) next.snoozed_until = 0;
        }
        h.emit(.{ .followup_updated = next }, null);
        h.followup_next_check = 0;
    }

    /// Tick due reminders / commitments -> emit desktop toast event, outbound alert,
    /// and Teams Self-Chat ping (with 3-char remote done/snooze code, respecting allowed_groups).
    fn checkFollowUps(h: *Hub) void {
        const now = h.clock();
        if (h.followup_next_check != 0 and now < h.followup_next_check) return;
        h.followup_next_check = now + 15_000;

        var ta: std.heap.ArenaAllocator = .init(h.gpa);
        defer ta.deinit();
        const a = ta.allocator();

        // Snapshot IDs first because emitting modifies state.
        var due_ids: std.ArrayList(u64) = .empty;
        for (h.st.followups.items) |f| {
            if (!f.isOpen()) continue;
            const eff = f.effectiveDue();
            if (eff <= 0 or now < eff) continue;
            if (f.notified_at >= eff) continue;
            due_ids.append(a, f.id) catch continue;
        }

        for (due_ids.items) |fid| {
            const cur = h.st.followupConst(fid) orelse continue;
            var next = cur;
            next.state = .open;
            next.snoozed_until = 0;
            next.notified_at = now;
            h.emit(.{ .followup_updated = next }, null);
            h.emit(.{ .followup_fired = .{
                .id = next.id,
                .title = next.title,
                .kind = next.kind,
                .person = next.person,
                .group = next.group,
            } }, null);

            const kind_lbl: []const u8 = switch (next.kind) {
                .reminder => "Reminder",
                .waiting_on => "Waiting On",
                .promised => "Promised",
            };
            const plain = if (next.person.len > 0)
                std.fmt.allocPrint(a, "{s} ({s}): {s}", .{ kind_lbl, next.person, next.title }) catch next.title
            else
                std.fmt.allocPrint(a, "{s}: {s}", .{ kind_lbl, next.title }) catch next.title;
            if (h.st.alerts.enabled) _ = h.fireAlertSync(kind_lbl, plain);

            if (h.st.teams.enabled and h.teamsAllowsGroup(next.group)) {
                var code_buf: [3]u8 = undefined;
                h.teams_code_seq += 1;
                const code = teams.makeApprovalCode(&code_buf, @as(u64, @bitCast(now)) ^ (h.teams_code_seq * 2654435761) ^ next.id);
                // Replace any stale code for the same followup id
                var k: usize = 0;
                while (k < h.teams_pending_followups.items.len) {
                    if (h.teams_pending_followups.items[k].followup_id == next.id) {
                        _ = h.teams_pending_followups.orderedRemove(k);
                    } else k += 1;
                }
                h.teams_pending_followups.append(h.gpa, .{
                    .code = h.gpa.dupe(u8, code) catch continue,
                    .followup_id = next.id,
                    .group = h.gpa.dupe(u8, next.group) catch "default",
                }) catch continue;
                const html = teams.formatFollowUpHtml(a, kind_lbl, code, next.title, next.person, next.detail) catch continue;
                _ = h.teamsSendHtml(a, 0, 0, html, kind_lbl, plain, "", 0);
                h.teamsSaveState();
            }
        }
    }

    fn xFollowUp(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "followup_op")) void {
        const a = h.scratch.allocator();
        const from = h.st.chat(x.from_chat) orelse return;
        if (from.workspace != workspace) return;
        const ws = h.st.workspace(workspace);
        const ws_group: []const u8 = if (ws) |w| w.group else "default";
        const is_master = if (ws) |w| w.master else false;

        switch (x.action) {
            .list => {
                var out: std.ArrayList(u8) = .empty;
                var shown: usize = 0;
                const now = h.clock();
                for (h.st.followups.items) |f| {
                    if (!f.isOpen()) continue;
                    if (!is_master and !h.st.groupsCanCommunicate(ws_group, f.group)) continue;
                    shown += 1;
                    const eff = f.effectiveDue();
                    var due_str: []const u8 = "no due date";
                    if (eff > 0) {
                        var day_buf: [10]u8 = undefined;
                        const day = memory.localDay(&day_buf, eff);
                        const over = if (eff <= now) " (DUE/OVERDUE)" else "";
                        due_str = std.fmt.allocPrint(a, "due {s}{s}", .{ day, over }) catch day;
                    }
                    out.print(a, "- #{d} [{t}{s}{s}] \"{s}\" ({s}, group:{s}){s}{s}\n", .{
                        f.id,
                        f.kind,
                        if (f.person.len > 0) " · " else "",
                        f.person,
                        f.title,
                        due_str,
                        f.group,
                        if (f.detail.len > 0) " — " else "",
                        f.detail,
                    }) catch {};
                }
                if (shown == 0) out.appendSlice(a, "(no open reminders or follow-ups)\n") catch {};
                h.xanswer(workspace, x.req, true, out.items, 0);
            },
            .add => {
                const due: i64 = if (x.due_at > 0) x.due_at else if (x.due_in_minutes > 0) h.clock() + @as(i64, x.due_in_minutes) * 60_000 else 0;
                const grp = if (x.group.len > 0) x.group else ws_group;
                const item = h.addFollowUp(x.kind, x.title, x.detail, x.person, due, grp, workspace, x.goal_id, from.id) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not add reminder: {t}", .{err}) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Created {t} #{d}: \"{s}\"{s}{s}.", .{
                    item.kind,
                    item.id,
                    item.title,
                    if (item.person.len > 0) " with " else "",
                    item.person,
                }) catch "Created.", 0);
            },
            .done => {
                h.updateFollowUp(x.id, .done, null, 0, null, null, null) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not complete #{d}: {t}", .{ x.id, err }) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Marked follow-up #{d} done.", .{x.id}) catch "Done.", 0);
            },
            .snooze => {
                h.updateFollowUp(x.id, .snoozed, null, @max(x.snooze_minutes, 1), null, null, null) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not snooze #{d}: {t}", .{ x.id, err }) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Snoozed follow-up #{d} for {d} minutes.", .{ x.id, @max(x.snooze_minutes, 1) }) catch "Snoozed.", 0);
            },
            .cancel => {
                h.updateFollowUp(x.id, .cancelled, null, 0, null, null, null) catch |err|
                    return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Could not cancel #{d}: {t}", .{ x.id, err }) catch "failed", 0);
                h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "Cancelled follow-up #{d}.", .{x.id}) catch "Cancelled.", 0);
            },
        }
    }

    const SpendTotals = struct {
        daily_usd: f64 = 0,
        monthly_usd: f64 = 0,
        day_key: i64 = 0,
        month_key: i64 = 0,
    };

    fn computeSpend(h: *Hub) SpendTotals {
        const now = h.clock();
        const lt_now = memory.localTimeAt(now, memory.localOffset(now));
        const day_key: i64 = @as(i64, lt_now.year) * 10000 + @as(i64, lt_now.month) * 100 + @as(i64, lt_now.day);
        const month_key: i64 = @as(i64, lt_now.year) * 100 + @as(i64, lt_now.month);
        var out: SpendTotals = .{ .day_key = day_key, .month_key = month_key };
        for (h.st.workspaces.items) |ws| {
            for (ws.chats.items) |c| {
                for (c.messages.items) |m| {
                    if (m != .turn) continue;
                    const t = m.turn;
                    if (t.cost <= 0) continue;
                    const ts = if (t.created > 0) t.created else now;
                    const lt = memory.localTimeAt(ts, memory.localOffset(ts));
                    const mk: i64 = @as(i64, lt.year) * 100 + @as(i64, lt.month);
                    if (mk == month_key) {
                        out.monthly_usd += t.cost;
                        const dk: i64 = mk * 100 + @as(i64, lt.day);
                        if (dk == day_key) out.daily_usd += t.cost;
                    }
                }
            }
        }
        return out;
    }

    fn spendSummaryJson(h: *Hub, a: Allocator) CommandError![]const u8 {
        const sp = h.computeSpend();
        const pol = h.st.model_policy;
        return std.json.Stringify.valueAlloc(a, .{
            .daily_usd = sp.daily_usd,
            .monthly_usd = sp.monthly_usd,
            .daily_budget_usd = pol.daily_budget_usd,
            .monthly_budget_usd = pol.monthly_budget_usd,
            .daily_over = pol.daily_budget_usd > 0 and sp.daily_usd >= pol.daily_budget_usd,
            .monthly_over = pol.monthly_budget_usd > 0 and sp.monthly_usd >= pol.monthly_budget_usd,
            .fast_model = pol.fast_model,
            .strong_model = pol.strong_model,
        }, .{}) catch return error.OutOfMemory;
    }

    /// Soft spend guardrail: never kills an in-flight tool chain; warns once per
    /// local day/month via `Event.budget_alert`, chat notice, and alert/Teams hook.
    fn checkSpendGuardrail(h: *Hub, chat_id: u32, ws_id: u32) void {
        const pol = h.st.model_policy;
        if (pol.daily_budget_usd <= 0 and pol.monthly_budget_usd <= 0) return;
        const sp = h.computeSpend();
        const a = h.scratch.allocator();
        if (pol.daily_budget_usd > 0 and sp.daily_usd >= pol.daily_budget_usd and h.budget_daily_warned_day != sp.day_key) {
            h.budget_daily_warned_day = sp.day_key;
            h.emit(.{ .budget_alert = .{ .period = "daily", .spent = sp.daily_usd, .limit = pol.daily_budget_usd } }, null);
            const msg = std.fmt.allocPrint(a, "Soft daily spend guardrail reached: **${d:.2}** spent today (limit: **${d:.2}**).", .{ sp.daily_usd, pol.daily_budget_usd }) catch "Daily spend guardrail reached.";
            if (h.st.chat(chat_id)) |ch| {
                h.emit(.{ .message_added = .{ .chat = chat_id, .index = @intCast(ch.messages.items.len), .msg = .{ .notice = msg } } }, null);
            }
            if (pol.alert_on_cap) {
                if (h.st.alerts.enabled) _ = h.fireAlertSync("Daily Spend Guardrail", msg);
                if (h.st.teams.enabled and h.st.teamsAllowsWorkspace(ws_id)) h.teamsPostNotice("Spend Guardrail", msg, ws_id, chat_id);
            }
        }
        if (pol.monthly_budget_usd > 0 and sp.monthly_usd >= pol.monthly_budget_usd and h.budget_monthly_warned_key != sp.month_key) {
            h.budget_monthly_warned_key = sp.month_key;
            h.emit(.{ .budget_alert = .{ .period = "monthly", .spent = sp.monthly_usd, .limit = pol.monthly_budget_usd } }, null);
            const msg = std.fmt.allocPrint(a, "Soft monthly spend guardrail reached: **${d:.2}** spent this month (limit: **${d:.2}**).", .{ sp.monthly_usd, pol.monthly_budget_usd }) catch "Monthly spend guardrail reached.";
            if (h.st.chat(chat_id)) |ch| {
                h.emit(.{ .message_added = .{ .chat = chat_id, .index = @intCast(ch.messages.items.len), .msg = .{ .notice = msg } } }, null);
            }
            if (pol.alert_on_cap) {
                if (h.st.alerts.enabled) _ = h.fireAlertSync("Monthly Spend Guardrail", msg);
                if (h.st.teams.enabled and h.st.teamsAllowsWorkspace(ws_id)) h.teamsPostNotice("Spend Guardrail", msg, ws_id, chat_id);
            }
        }
    }

    /// An MCP server was added or turned on while no worker runs: start one
    /// runs, one is started (a workspace's, a folder's one first) so that
    /// its tools show up.
    fn lookAtMcp(h: *Hub) void {
        if (h.workers.items.len > 0) return;
        var pick: ?u32 = null;
        for (h.st.workspaces.items) |ws| {
            if (ws.master) continue;
            if (pick == null or ws.root.len > 0) pick = ws.id;
            if (ws.root.len > 0) break;
        }
        if (pick) |id| _ = h.ensureWorker(id);
    }

    /// true: the reply comes later (from the worker).
    fn command(h: *Hub, sink: *Sink, id: u32, cmd: protocol.Command, rep: *protocol.Reply) CommandError!bool {
        switch (cmd) {
            .subscribe => |x| {
                // older than the last compaction: the client starts over
                // (its hello says so; it subscribes again from 0)
                if (x.since != 0 and x.since < h.base_seq) {
                    h.send(sink, h.encode(protocol.ServerMsg{ .hello = h.hello() }));
                    return false;
                }
                sink.subscribed = true;
                sink.all = x.all;
                sink.open.clearRetainingCapacity();
                if (!x.all and x.since == 0) {
                    // from nothing, chats on demand: the state without the
                    // messages, in one message (not the log)
                    const evs = try snapshot(h.scratch.allocator(), &h.st, false, @as(f64, @floatFromInt(h.clock())) / 1000);
                    h.send(sink, h.encode(protocol.ServerMsg{ .structure = .{ .seq = h.st.seq, .events = evs } }));
                    return false;
                }
                for (h.log.items, h.log_seq.items, h.log_scope.items) |line, seq, _| {
                    if (seq <= x.since) continue;
                    // (on demand: the message events of no chat, none is open yet)
                    if (!x.all and isContentLine(line)) continue;
                    h.send(sink, line);
                }
                // what streams now, since its last saved part
                h.sendStreaming(sink);
            },
            .chat_open => |x| {
                const c = h.st.chat(x.chat) orelse return error.UnknownChat;
                // its messages as they are, then its events (sent after this)
                h.send(sink, h.encode(protocol.ServerMsg{ .chat = .{ .chat = c.id, .messages = c.messages.items, .cleared_before = c.cleared_before } }));
                if (std.mem.indexOfScalar(u32, sink.open.items, c.id) == null) try sink.open.append(h.gpa, c.id);
            },
            .chat_close => |x| {
                if (std.mem.indexOfScalar(u32, sink.open.items, x.chat)) |i| _ = sink.open.swapRemove(i);
            },
            .chat_seen => |x| {
                const c = h.st.chat(x.chat) orelse return error.UnknownChat;
                if (c.unread) h.emit(.{ .chat_unread = .{ .chat = c.id, .unread = false } }, null);
            },
            .workspace_create => |x| {
                const name = std.mem.trim(u8, x.name, " \t\r\n");
                if (name.len == 0) return error.EmptyName;
                if (x.master) for (h.st.workspaces.items) |w| {
                    if (w.master) return error.MasterExists;
                };
                const ws = h.newId();
                const root = if (x.topic and std.mem.trim(u8, x.root, " \t\r\n").len == 0)
                    try h.createTopicFolder(name, ws)
                else
                    try h.checkFolder(x.root);
                h.emit(.{ .workspace_added = .{ .id = ws, .name = try h.gpa.dupe(u8, name), .root = root, .master = x.master } }, null);
                const grp0 = std.mem.trim(u8, x.group, " \t\r\n");
                if (grp0.len > 0 and !std.ascii.eqlIgnoreCase(grp0, "default")) {
                    const grp = grp0[0..@min(grp0.len, 32)];
                    h.emit(.{ .workspace_meta = .{ .workspace = ws, .group = grp, .archived = false } }, null);
                    h.stampMemoryGroup(ws, root, grp);
                }
                rep.chat = h.newChat(ws);
            },
            .workspace_rename => |x| {
                if (h.st.workspace(x.workspace) == null) return error.UnknownWorkspace;
                const name = std.mem.trim(u8, x.name, " \t\r\n");
                if (name.len == 0) return error.EmptyName;
                h.emit(.{ .workspace_renamed = .{ .workspace = x.workspace, .name = try h.gpa.dupe(u8, name) } }, null);
            },
            .workspace_configure => |x| {
                if (h.st.workspace(x.workspace) == null) return error.UnknownWorkspace;
                const root = try h.checkFolder(x.root);
                h.emit(.{ .workspace_configured = .{ .workspace = x.workspace, .root = root } }, null);
            },
            .workspace_delete => |x| {
                if (h.st.workspace(x.workspace) == null) return error.UnknownWorkspace;
                h.stopWorker(x.workspace);
                h.emit(.{ .workspace_removed = .{ .workspace = x.workspace } }, null);
            },
            .chat_create => |x| {
                if (h.st.workspace(x.workspace) == null) return error.UnknownWorkspace;
                rep.chat = h.newChat(x.workspace);
            },
            .companion_create => |x| {
                const c = h.st.chat(x.chat) orelse return error.UnknownChat;
                const new_id = h.newId();
                const title = try std.fmt.allocPrint(h.gpa, "About: {s}", .{c.title[0..@min(c.title.len, 60)]});
                h.emit(.{ .chat_added = .{ .id = new_id, .workspace = c.workspace, .title = title, .companion_of = c.id } }, null);
                // as the chat it is about (on auto-approve, it does not start asking)
                h.inheritMode(new_id, c);
                rep.chat = new_id;
            },
            .chat_rename => |x| {
                if (h.st.chat(x.chat) == null) return error.UnknownChat;
                const title = std.mem.trim(u8, x.title, " \t\r\n");
                if (title.len == 0) return error.EmptyName;
                h.emit(.{ .chat_renamed = .{ .chat = x.chat, .title = try h.gpa.dupe(u8, title) } }, null);
            },
            .chat_name => |x| {
                const c = h.st.chat(x.chat) orelse return error.UnknownChat;
                var name = std.mem.trim(u8, x.name, " \t\r\n");
                if (std.mem.startsWith(u8, name, "@")) name = name[1..];
                if (name.len > 0 and !types.validChatName(name)) return error.BadName;
                if (h.st.chatByName(name)) |other| if (other.id != c.id) return error.NameTaken;
                if (std.mem.eql(u8, c.name, name)) return false;
                h.emit(.{ .chat_named = .{ .chat = x.chat, .name = try h.gpa.dupe(u8, name) } }, null);
            },
            .chat_delete => |x| {
                const c = h.st.chat(x.chat) orelse return error.UnknownChat;
                // its subagents go with it (theirs first); the worker drops
                // the runs when it sees the events
                h.removeChatTree(c.workspace, x.chat, 0);
            },
            .mcp_set => |x| {
                if (x.server >= h.st.mcp.len) return error.BadIndex;
                const servers = try h.gpa.dupe(types.McpServer, h.st.mcp);
                servers[x.server].enabled = x.enabled;
                h.emit(.{ .mcp_servers = .{ .servers = servers } }, null);
                if (x.enabled and servers[x.server].isReal()) h.lookAtMcp();
            },
            .skills_list => |x| {
                const ws = h.st.workspace(x.workspace) orelse return error.UnknownWorkspace;
                const a = h.scratch.allocator();
                const skills = @import("skills.zig");
                const found = skills.discover(a, h.io, skills.rootsFor(a, ws.root, tools.child_environ)) catch skills.Found{ .skills = &.{}, .problems = &.{} };
                var out: std.ArrayList(u8) = .empty;
                try out.append(a, '[');
                for (found.skills, 0..) |sk, i| {
                    if (i > 0) try out.append(a, ',');
                    try out.print(a, "{{\"name\":{f},\"description\":{f},\"source\":{f},\"user\":{}}}", .{ std.json.fmt(sk.name, .{}), std.json.fmt(sk.description, .{}), std.json.fmt(sk.source, .{}), sk.user });
                }
                try out.append(a, ']');
                rep.output = out.items;
            },
            .models_reload => {
                const reload = h.reload_models orelse {
                    rep.ok = false;
                    rep.err = "models.json is read again only by agent_server (restart the app)";
                    return false;
                };
                const reg = reload(h.gpa, h.io);
                const line = h.encode(protocol.ServerMsg{ .models = .{ .models = types.models, .errors = reg.errors } });
                for (h.sinks.items) |each| h.send(each, line);
                for (h.workers.items) |s| s.port.send(s.port.ctx, h.encode(wire.ToWorker{ .models_reload = {} }));
                var shown: usize = 0;
                for (types.models) |m| {
                    if (!m.hidden) shown += 1;
                }
                rep.output = try std.fmt.allocPrint(h.scratch.allocator(), "{d} models ({d} from {s}){s}{s}", .{ shown, reg.count, if (reg.file.len > 0) reg.file else "no models.json", if (reg.errors.len > 0) "\nnot used:\n" else "", reg.errors });
            },
            .mcp_secret_set => |x| {
                const name = std.mem.trim(u8, x.name, " \t\r\n");
                if (!types.isEnvName(name)) return error.BadEnvName;
                const key = try std.fmt.allocPrint(h.scratch.allocator(), "{s}{s}", .{ mcp_secret_prefix, name });
                h.setSecret(key, std.mem.trim(u8, x.value, "\r\n"));
                h.secretsChanged();
                h.syncMcpSecretNames();
            },
            .mcp_add => |x| {
                const name = std.mem.trim(u8, x.name, " \t\r\n");
                if (name.len == 0 or name.len > 40) return error.BadName;
                // it is part of the tools' names ("<server>__<tool>")
                for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return error.BadName;
                if (std.mem.indexOf(u8, name, "__") != null) return error.BadName;
                // tool names must start with a letter (Gemini)
                if (!std.ascii.isAlphabetic(name[0])) return error.BadName;
                for (h.st.mcp) |srv| if (std.mem.eql(u8, srv.name, name)) return error.NameTaken;
                if (x.command.len == 0 or x.command[0].len == 0) return error.NoCommand;
                const argv = try h.gpa.alloc([]const u8, x.command.len);
                for (x.command, argv) |s, *d| d.* = try h.gpa.dupe(u8, s);
                // (an HTTP server's: its URL, not its headers, which may hold a token)
                const is_url = std.ascii.startsWithIgnoreCase(argv[0], "http://") or std.ascii.startsWithIgnoreCase(argv[0], "https://");
                const description = if (x.description.len > 0) try h.gpa.dupe(u8, x.description) else if (is_url) argv[0] else try std.mem.join(h.gpa, " ", argv);
                // the variables it gets: names only ("NAME" or "NAME=FROM")
                const env = try h.gpa.alloc([]const u8, x.env.len);
                for (x.env, env) |e, *d| {
                    const t = std.mem.trim(u8, e, " \t");
                    const eq = std.mem.indexOfScalar(u8, t, '=');
                    if (!types.isEnvName(t[0 .. eq orelse t.len])) return error.BadEnvName;
                    if (eq) |i| if (!types.isEnvName(t[i + 1 ..])) return error.BadEnvName;
                    d.* = try h.gpa.dupe(u8, t);
                }
                const server: types.McpServer = .{
                    .name = try h.gpa.dupe(u8, name),
                    .transport = if (std.ascii.startsWithIgnoreCase(argv[0], "http://") or std.ascii.startsWithIgnoreCase(argv[0], "https://")) "http" else "stdio",
                    .description = description,
                    .tools = &.{},
                    .schema_tokens = 0,
                    .command = argv,
                    .env = env,
                };
                // a token written in a header: into the store, never in the log
                const kept = if (h.withHeaderSecrets(server)) |moved| blk: {
                    h.secretsChanged();
                    break :blk moved;
                } else server;
                const servers = try std.mem.concat(h.gpa, types.McpServer, &.{ h.st.mcp, &.{kept} });
                h.emit(.{ .mcp_servers = .{ .servers = servers } }, null);
                h.syncMcpSecretNames();
                h.forgetReports(server.name);
                h.lookAtMcp();
            },
            .ssh_host_set => |x| try h.setSshHost(x.host, x.secret),
            .rule_add => |x| {
                for (h.st.rules) |have| {
                    if (std.mem.eql(u8, have.tool, x.rule.tool) and std.mem.eql(u8, have.prefix, x.rule.prefix) and have.workspace == x.rule.workspace) return false;
                }
                const rl: types.Rule = .{ .tool = try h.gpa.dupe(u8, x.rule.tool), .prefix = try h.gpa.dupe(u8, x.rule.prefix), .workspace = x.rule.workspace };
                const rules = try std.mem.concat(h.gpa, types.Rule, &.{ h.st.rules, &.{rl} });
                h.emit(.{ .permissions = .{ .mode = h.st.perm_mode, .rules = rules } }, null);
            },
            .ssh_host_remove => |x| {
                var hosts: std.ArrayList(types.SshHost) = .empty;
                var found = false;
                for (h.st.ssh_hosts) |s| {
                    if (std.mem.eql(u8, s.name, x.name)) found = true else try hosts.append(h.gpa, s);
                }
                if (!found) return error.UnknownHost;
                // (another host goes through it: change that one first)
                for (h.st.ssh_hosts) |s| if (std.mem.eql(u8, s.via, x.name)) return error.HostInUse;
                h.setSecret(x.name, "");
                h.emit(.{ .ssh_hosts = .{ .hosts = hosts.items } }, null);
                h.secretsChanged();
            },
            .ssh_host_test => |x| {
                const host = h.sshHost(x.name) orelse return error.UnknownHost;
                // (a fresh login, not a session: the login is what is tested;
                // with forwarding, whether the agent reaches the host)
                var arena: std.heap.ArenaAllocator = .init(heap.gpa);
                defer arena.deinit();
                const target = h.sshTarget(arena.allocator(), host) catch return error.BadVia;
                const forward_check = "; ssh-add -l >/dev/null 2>&1; case $? in 0) echo \\\"Agent forwarding: $(ssh-add -l | wc -l) key(s) of the server's agent reach the host\\\";; 1) echo \\\"Agent forwarding: the server's agent has no keys\\\";; 2) echo \\\"Agent forwarding: no agent reached the host (is ssh-agent running for the server's user, with SSH_AUTH_SOCK set?)\\\";; *) echo \\\"Agent forwarding: on (no ssh-add on the host to check it)\\\";; esac";
                const job = tools.Job.startRemote(heap.gpa, h.io, "ssh_test", "", target, if (host.forward_agent)
                    "{\"command\": \"echo \\\"Logged in as $(whoami) on $(hostname)\\\"; uname -sr" ++ forward_check ++ "\"}"
                else
                    "{\"command\": \"echo \\\"Logged in as $(whoami) on $(hostname)\\\"; uname -sr\"}") catch return error.WorkerUnavailable;
                try h.ssh_tests.append(h.gpa, .{ .sink = sink.id, .id = id, .job = job });
                return true;
            },
            .model_test => |x| {
                const mi = types.modelIndex(x.name) orelse return error.UnknownModel;
                if (types.models[mi].provider == .mock) return error.UnknownModel;
                const t = modeltest.Test.start(heap.gpa, h.io, h.providers.*, types.models[mi], x.thinking) catch return error.BadRequest;
                try h.model_tests.append(h.gpa, .{ .sink = sink.id, .id = id, .t = t });
                return true;
            },
            .mcp_exposure => |x| {
                if (x.server >= h.st.mcp.len) return error.BadIndex;
                if (!h.st.mcp[x.server].isReal()) return error.BadIndex;
                const servers = try h.gpa.dupe(types.McpServer, h.st.mcp);
                servers[x.server].exposure = x.exposure;
                h.emit(.{ .mcp_servers = .{ .servers = servers } }, null);
            },
            .mcp_remove => |x| {
                if (x.server >= h.st.mcp.len) return error.BadIndex;
                h.forgetReports(h.st.mcp[x.server].name);
                var servers: std.ArrayList(types.McpServer) = .empty;
                for (h.st.mcp, 0..) |srv, i| if (i != x.server) try servers.append(h.gpa, srv);
                h.emit(.{ .mcp_servers = .{ .servers = servers.items } }, null);
            },
            .master_triggers => |x| {
                const ws = h.st.workspace(x.workspace) orelse return error.UnknownWorkspace;
                if (!ws.master) return error.NotAllowed;
                var t = x.triggers;
                t.cost_over = @max(t.cost_over, 0);
                h.emit(.{ .master_triggers = .{ .workspace = ws.id, .triggers = t } }, null);
                h.master_next_check = if (t.every_minutes > 0) h.clock() + @as(i64, t.every_minutes) * 60_000 else 0;
            },
            .perm_mode => |x| {
                if (x.chat) |chat_id| {
                    const c = h.st.chat(chat_id) orelse return error.UnknownChat;
                    if (!std.meta.eql(c.perm_mode, x.mode)) h.emit(.{ .chat_perm_mode = .{ .chat = chat_id, .mode = x.mode } }, null);
                    return false;
                }
                const mode = x.mode orelse return error.BadIndex;
                if (mode != h.st.perm_mode) h.emit(.{ .permissions = .{ .mode = mode, .rules = h.st.rules } }, null);
            },
            .memory_set => |x| {
                if (x.on != h.st.memory_on) h.emit(.{ .memory_setting = .{ .on = x.on } }, null);
            },
            .unattended_set => |x| h.emit(.{ .unattended_setting = .{ .minutes = @min(x.minutes, 7 * 24 * 60), .action = x.action } }, null),
            .dream_set => |x| {
                var d = x;
                d.hours = @max(d.hours, 1);
                d.max_cost = if (d.max_cost > 0) @min(d.max_cost, 100) else 1.0;
                if (!std.meta.eql(d, h.st.dream)) h.emit(.{ .dream_setting = d }, null);
                h.dream_next_check = 0;
            },
            .memory_dream => |x| {
                const ws = h.st.workspace(x.workspace) orelse return error.UnknownWorkspace;
                if (!h.st.memory_on) return error.NotAllowed;
                if (ws.master) return error.NotAllowed;
                const observe = x.observe orelse (h.st.dream.mode != .propose);
                rep.chat = try h.startDream(ws, observe);
            },
            .memory_projects => |x| {
                const a = h.scratch.allocator();
                const root = try h.memoryRoot(a);
                var out: std.ArrayList(u8) = .empty;
                if (x.dreams) {
                    for (h.st.workspaces.items) |ws| {
                        if (ws.master) continue;
                        const last = h.lastDream(a, ws);
                        out.print(a, "workspace {d} \"{s}\": ", .{ ws.id, ws.name }) catch {};
                        if (last.ms == 0) {
                            out.appendSlice(a, "no dream yet\n") catch {};
                            continue;
                        }
                        var day_buf: [10]u8 = undefined;
                        out.print(a, "last dream {s} (chat {d})", .{ memory.localDay(&day_buf, last.ms), last.chat }) catch {};
                        const diary = std.fmt.allocPrint(a, "{s}{c}{s}-{d}.md", .{ h.dreamDir(a, ws) catch "", std.fs.path.sep, memory.localDay(&day_buf, last.ms), last.chat }) catch "";
                        if (std.Io.Dir.cwd().access(h.io, diary, .{})) |_| out.print(a, ", diary {s}", .{diary}) catch {} else |_| {}
                        out.append(a, '\n') catch {};
                    }
                } else {
                    const list = memory.projects(a, h.io, root) catch &.{};
                    for (list) |p| {
                        const found = memory.scan(a, h.io, memory.scopeDir(a, root, .project, p.key) catch continue) catch continue;
                        const used_by = for (h.st.workspaces.items) |ws| {
                            const k = memory.projectKey(a, ws.root, ws.id) catch continue;
                            if (std.mem.eql(u8, k, p.key)) break ws.name;
                        } else "";
                        out.print(a, "{s}  {d} notes  {s}{s}{s}{s}\n", .{ p.key, found.facts.len, if (p.folder.len > 0) p.folder else "(folder not known)", if (used_by.len > 0) "  (workspace \"" else "  (no workspace)", used_by, if (used_by.len > 0) "\")" else "" }) catch {};
                    }
                    if (list.len == 0) out.appendSlice(a, "No project has notes.\n") catch {};
                }
                rep.output = out.items;
            },
            .memory_rekey => |x| {
                const ws = h.st.workspace(x.workspace) orelse return error.UnknownWorkspace;
                const a = h.scratch.allocator();
                const root = try h.memoryRoot(a);
                const to_key = memory.projectKey(a, ws.root, ws.id) catch return error.BadRequest;
                // the old folder, or the key of its notes, or a name of one
                const list = memory.projects(a, h.io, root) catch return error.BadRequest;
                const from_key = if (memory.findProject(list, x.from)) |p| p.key else blk: {
                    const k = memory.projectKey(a, x.from, ws.id) catch return error.BadRequest;
                    for (list) |p| if (std.mem.eql(u8, p.key, k)) break :blk k;
                    rep.ok = false;
                    rep.err = "No notes were kept for that folder (agentctl memory projects lists the folders that have some).";
                    return false;
                };
                if (std.mem.eql(u8, from_key, to_key)) {
                    rep.ok = false;
                    rep.err = "Those are already this workspace's notes.";
                    return false;
                }
                const r = memory.rekey(a, h.io, root, from_key, to_key, ws.root) catch return error.BadRequest;
                rep.output = if (r.kept.len == 0)
                    std.fmt.allocPrint(a, "{d} notes moved from {s} to {s}.", .{ r.moved, from_key, to_key }) catch ""
                else
                    std.fmt.allocPrint(a, "{d} notes moved from {s} to {s}; {d} stayed (the workspace has notes of those names): {s}", .{ r.moved, from_key, to_key, r.kept.len, std.mem.join(a, ", ", r.kept) catch "" }) catch "";
                h.memoryChanged(ws.id, "project");
            },
            .memory_list => |x| {
                const ws = h.st.workspace(x.workspace) orelse return error.UnknownWorkspace;
                const a = h.scratch.allocator();
                rep.memory = memory.panelList(a, h.io, try h.memoryRoot(a), ws.root, ws.id) catch return error.BadRequest;
            },
            .memory_get => |x| {
                const a = h.scratch.allocator();
                const dir = try h.memoryScopeDir(a, x.workspace, x.scope);
                if (!memory.validName(x.name)) return error.BadName;
                rep.output = (memory.read(a, h.io, dir, x.name) catch return error.BadRequest) orelse return error.NotFound;
            },
            .memory_put => |x| {
                const a = h.scratch.allocator();
                const dir = try h.memoryScopeDir(a, x.workspace, x.scope);
                if (h.memoryPut(a, dir, x.name, x.description, x.body)) |why| {
                    rep.ok = false;
                    rep.err = why;
                    return false;
                }
                if (std.mem.eql(u8, x.scope, "project")) memory.noteFolder(a, h.io, dir, h.st.workspace(x.workspace).?.root);
                h.memoryChanged(x.workspace, x.scope);
            },
            .memory_delete => |x| {
                const a = h.scratch.allocator();
                const dir = try h.memoryScopeDir(a, x.workspace, x.scope);
                if (!memory.validName(x.name)) return error.BadName;
                _ = (memory.remove(a, h.io, dir, x.name) catch return error.BadRequest) orelse return error.NotFound;
                h.memoryChanged(x.workspace, x.scope);
            },
            .memory_undo => |x| {
                const c = h.st.chat(x.chat) orelse return error.UnknownChat;
                if (x.index >= c.messages.items.len or c.messages.items[x.index] != .tool) return error.BadIndex;
                var t = c.messages.items[x.index].tool;
                const u = t.memory_undo orelse return error.BadIndex;
                if (u.undone) return error.BadIndex;
                const a = h.scratch.allocator();
                const dir = try h.memoryScopeDir(a, c.workspace, u.scope);
                // the note is still what the call left: else Undo would overwrite a later change
                if (u.after_known) {
                    const now_text = memory.read(a, h.io, dir, u.name) catch null;
                    const now = if (now_text) |tx| (memory.parse(a, u.name, tx) catch null) else null;
                    const same = if (u.after_exists)
                        (if (now) |f| std.mem.eql(u8, f.description, u.after_description) and std.mem.eql(u8, f.body, u.after_body) else false)
                    else
                        now_text == null;
                    if (!same) {
                        rep.ok = false;
                        rep.err = "The note changed since: Undo would overwrite that change. Edit it in the Memory panel instead.";
                        return false;
                    }
                }
                if (u.existed) {
                    if (h.memoryPutAs(a, dir, u.name, u.description, u.body, u.updated, u.chat)) |why| {
                        // (it is what was there: only "already says this" stops it)
                        if (!std.mem.startsWith(u8, why, "The note already says")) {
                            rep.ok = false;
                            rep.err = why;
                            return false;
                        }
                    }
                } else {
                    _ = memory.remove(a, h.io, dir, u.name) catch return error.BadRequest;
                }
                var done = u;
                done.undone = true;
                t.memory_undo = done;
                h.emit(.{ .tool_updated = .{ .chat = c.id, .index = x.index, .tool = t } }, null);
                h.memoryChanged(c.workspace, u.scope);
            },
            .rule_remove => |x| {
                if (x.index >= h.st.rules.len) return error.BadIndex;
                var rules: std.ArrayList(types.Rule) = .empty;
                for (h.st.rules, 0..) |rl, i| if (i != x.index) try rules.append(h.gpa, rl);
                h.emit(.{ .permissions = .{ .mode = h.st.perm_mode, .rules = rules.items } }, null);
            },
            .inbox_send => |x| {
                const it = try h.createInboxItem(.{
                    .target_workspace = x.target_workspace,
                    .subject = x.subject,
                    .body = x.body,
                    .kind = x.kind,
                    .priority = x.priority,
                    .from_kind = x.from_kind,
                    .from_workspace = x.from_workspace,
                    .from_chat = x.from_chat,
                    .goal_id = x.goal_id,
                    .due_at = x.due_at,
                    .expires_at = x.expires_at,
                    .worktree = x.worktree,
                });
                rep.total = it.id;
                if (x.start_now) {
                    rep.chat = try h.startInboxItem(it.id, 0, x.worktree, null, 0);
                }
            },
            .inbox_update => |x| {
                try h.updateInboxItem(x.id, x.state, x.by_chat, x.outcome, x.target_workspace);
            },
            .inbox_start => |x| {
                rep.chat = try h.startInboxItem(x.id, x.model, x.worktree, null, 0);
            },
            .inbox_remove => |x| {
                if (h.st.inboxItem(x.id) == null) return error.BadRequest;
                h.emit(.{ .inbox_removed = .{ .id = x.id } }, null);
            },
            .workspace_inbox_set => |x| {
                const ws = h.st.workspace(x.workspace) orelse return error.UnknownWorkspace;
                var s = x.setting;
                s.max_cost = if (s.max_cost > 0) @min(s.max_cost, 100) else 1.0;
                if (!std.meta.eql(s, ws.inbox)) h.emit(.{ .workspace_inbox = .{ .workspace = ws.id, .setting = s } }, null);
                h.inbox_next_check = 0;
            },
            .goal_create => |x| {
                const g = try h.createGoal(x.title, x.summary, x.brief, x.group, x.target_at, x.auto_review);
                rep.total = g.id;
                rep.chat = g.hq_chat_id;
            },
            .goal_update => |x| {
                try h.updateGoal(x.id, x.title, x.summary, x.brief, x.status, x.target_at, x.auto_review, x.group);
            },
            .goal_task_add => |x| {
                const res = try h.addGoalTask(x.goal_id, x.title, x.detail, x.workspace_id, x.status, x.due_at, x.dispatch, x.start_now, x.worktree);
                rep.total = res.task_id;
                if (res.chat_id != 0) rep.chat = res.chat_id;
            },
            .goal_task_update => |x| {
                const cid = try h.updateGoalTask(x.goal_id, x.task_id, x.title, x.detail, x.status, x.workspace_id, x.outcome, x.dispatch, x.start_now, x.worktree);
                if (cid != 0) rep.chat = cid;
            },
            .goal_read_brief => |x| {
                rep.output = try h.readGoalBrief(h.scratch.allocator(), x.id);
            },
            .goal_delete => |x| {
                if (h.st.goalConst(x.id) == null) return error.BadRequest;
                h.emit(.{ .goal_removed = .{ .id = x.id } }, null);
            },
            .meeting_capture => |x| {
                rep.chat = try h.startMeetingCapture(x.title, x.notes, x.model, x.group);
            },
            .workspace_set_meta => |x| {
                const ws = h.st.workspace(x.workspace) orelse return error.UnknownWorkspace;
                const next_grp = if (x.group) |g0| blk: {
                    const g = std.mem.trim(u8, g0, " \t\r\n");
                    break :blk if (g.len > 0) g[0..@min(g.len, 32)] else "default";
                } else ws.group;
                const next_arch = x.archived orelse ws.archived;
                if (x.exit_dream and next_arch and !ws.archived and !ws.master and h.st.memory_on) {
                    rep.chat = h.startDream(ws, false) catch null;
                }
                h.emit(.{ .workspace_meta = .{ .workspace = ws.id, .group = next_grp, .archived = next_arch } }, null);
                h.stampMemoryGroup(ws.id, ws.root, next_grp);
            },
            .group_policy_set => |x| {
                const grp0 = std.mem.trim(u8, x.group, " \t\r\n");
                if (grp0.len == 0) return error.BadRequest;
                const a = h.scratch.allocator();
                var list: std.ArrayList(types.GroupPolicy) = .empty;
                for (h.st.group_policies) |p| {
                    if (!std.ascii.eqlIgnoreCase(p.group, grp0)) try list.append(a, p);
                }
                if (x.allowed_providers.len > 0 or x.bridge_groups.len > 0) {
                    try list.append(a, .{
                        .group = grp0[0..@min(grp0.len, 32)],
                        .allowed_providers = x.allowed_providers,
                        .bridge_groups = x.bridge_groups,
                    });
                }
                h.emit(.{ .group_policies = .{ .policies = list.items } }, null);
            },
            .chat_move => |x| {
                try h.moveChat(x.chat, x.to_workspace, x.move_notes, x.move_inbox);
                const cont = std.mem.trim(u8, x.continue_prompt, " \t\r\n");
                if (cont.len > 0) {
                    if (h.st.workspace(x.to_workspace)) |to_ws| {
                        const pref: u8 = x.model orelse if (h.st.chat(x.chat)) |ch| (if (ch.last_turn) |lt| lt.model else 0) else 0;
                        const picked = h.pickAllowedModel(to_ws, pref);
                        var crep: protocol.Reply = .{ .id = 0 };
                        _ = h.command(h.master_sink, 0, .{ .prompt = .{ .chat = x.chat, .text = cont, .model = picked } }, &crep) catch {};
                    }
                }
            },
            .workspace_spinoff => |x| {
                const res = try h.spinoffWorkspace(x);
                rep.total = res.workspace;
                rep.chat = res.chat;
            },
            .memory_batch_move => |x| {
                rep.output = try h.batchMoveMemory(x);
            },
            .toolbox_list => |x| {
                rep.output = try h.listToolboxJson(h.scratch.allocator(), x.workspace);
            },
            .toolbox_register => |x| {
                rep.output = try h.registerToolboxItem(x);
            },
            .toolbox_run => |x| {
                const res = try h.runToolboxItem(h.scratch.allocator(), x.workspace, x.name, x.args_json);
                rep.ok = res.ok;
                rep.output = res.output;
                if (!res.ok) rep.err = "tool exited with non-zero status";
            },
            .toolbox_promote => |x| {
                rep.output = try h.promoteToolboxItem(x.workspace, x.name);
            },
            .toolbox_export_skill => |x| {
                rep.output = try h.exportToolboxSkill(x.workspace, x.name);
            },
            .routine_set => |x| {
                const r = try h.setRoutine(x);
                rep.total = r.id;
            },
            .routine_remove => |x| {
                h.emit(.{ .routine_removed = .{ .id = x.id } }, null);
            },
            .routine_run_now => |x| {
                rep.chat = try h.runRoutine(x.id);
            },
            .alert_set => |x| {
                h.emit(.{ .alert_setting = x }, null);
            },
            .alert_secret_set => |x| {
                const k = std.mem.trim(u8, x.key, " \t\r\n");
                if (k.len == 0 or (!std.mem.startsWith(u8, k, "alert:") and !std.mem.startsWith(u8, k, "toolbox:") and !std.mem.startsWith(u8, k, "teams:"))) return error.BadRequest;
                h.setSecret(k, std.mem.trim(u8, x.value, "\r\n"));
                h.secretsChanged();
                if (std.mem.eql(u8, k, "teams:access_token") or std.mem.eql(u8, k, "teams:refresh_token")) {
                    h.teams_access_token = "";
                    h.teams_token_expires_ms = 0;
                }
            },
            .alert_test => |x| {
                const res = h.fireAlertSync("Agent Studio Test", x.message);
                rep.ok = res.ok;
                rep.output = res.detail;
                if (!res.ok) rep.err = res.detail;
            },
            .teams_set => |x| {
                h.teams_backoff_until = 0;
                h.emit(.{ .teams_setting = x }, null);
            },
            .teams_auth_start => |x| {
                const cfg = h.st.teams;
                const info = teams.startDeviceAuthWithM365(
                    h.scratch.allocator(),
                    h.io,
                    cfg.auth_base_url,
                    cfg.tenant_id,
                    cfg.client_id,
                    x.include_channels,
                    .{
                        .calendar = cfg.m365_calendar,
                        .mail_read = cfg.m365_mail_read,
                        .mail_draft = cfg.m365_mail_draft,
                        .transcripts = cfg.m365_transcripts,
                    },
                ) catch |err| {
                    rep.ok = false;
                    rep.err = std.fmt.allocPrint(h.scratch.allocator(), "device auth failed: {t}", .{err}) catch "device auth failed";
                    return false;
                };
                rep.output = std.json.Stringify.valueAlloc(h.scratch.allocator(), info, .{}) catch return error.OutOfMemory;
            },
            .teams_auth_poll => |x| {
                const cfg = h.st.teams;
                const tr = teams.pollDeviceAuth(h.scratch.allocator(), h.io, cfg.auth_base_url, cfg.tenant_id, cfg.client_id, x.device_code) catch |err| {
                    rep.ok = false;
                    rep.err = std.fmt.allocPrint(h.scratch.allocator(), "token poll failed: {t}", .{err}) catch "token poll failed";
                    return false;
                };
                if (tr.pending) {
                    rep.ok = false;
                    rep.err = "authorization_pending";
                    return false;
                }
                if (!tr.ok) {
                    rep.ok = false;
                    rep.err = tr.err;
                    return false;
                }
                h.teams_access_token = h.gpa.dupe(u8, tr.access_token) catch "";
                h.teams_token_expires_ms = h.clock() + @as(i64, tr.expires_in) * 1000;
                if (tr.refresh_token.len > 0) {
                    h.setSecret("teams:refresh_token", tr.refresh_token);
                    h.secretsChanged();
                }
                var self_chat = cfg.self_chat_id;
                if (self_chat.len == 0) {
                    self_chat = teams.discoverSelfChat(h.scratch.allocator(), h.io, cfg.graph_base_url, tr.access_token) catch "";
                    if (self_chat.len > 0) {
                        var next_cfg = cfg;
                        next_cfg.self_chat_id = self_chat;
                        h.emit(.{ .teams_setting = next_cfg }, null);
                    }
                }
                rep.output = if (self_chat.len > 0)
                    std.fmt.allocPrint(h.scratch.allocator(), "authenticated (self_chat_id={s})", .{self_chat}) catch "authenticated"
                else
                    "authenticated";
            },
            .teams_poll_now => {
                const res = h.pollTeamsNow();
                rep.ok = res.ok;
                rep.total = res.processed;
                rep.output = res.detail;
                if (!res.ok) rep.err = res.detail;
            },
            .teams_test => |x| {
                var ta: std.heap.ArenaAllocator = .init(h.gpa);
                defer ta.deinit();
                const a = ta.allocator();
                const html = teams.formatAgentHtml(a, "Bridge Test", 0, x.message) catch x.message;
                const res = h.teamsSendHtml(a, 0, 0, html, "Agent Studio Teams Test", x.message, "", 0);
                rep.ok = res.ok;
                rep.output = if (res.ok)
                    std.fmt.allocPrint(h.scratch.allocator(), "Teams test delivered{s}{s}", .{ if (res.id.len > 0) " (id=" else "", if (res.id.len > 0) std.fmt.allocPrint(h.scratch.allocator(), "{s})", .{res.id}) catch "" else "" }) catch "delivered"
                else
                    h.scratch.allocator().dupe(u8, res.err) catch "failed";
                if (!res.ok) rep.err = rep.output;
            },
            .entrance_open => |x| {
                const res = try h.openEntrance(x.new_chat, x.group);
                rep.chat = res.chat;
                rep.total = res.workspace;
            },
            .templates_list => |x| {
                rep.output = try h.listTemplatesJson(h.scratch.allocator(), x.workspace);
            },
            .template_save => |x| {
                rep.output = try h.saveTemplate(x);
            },
            .template_delete => |x| {
                try h.deleteTemplate(x);
            },
            .global_search => |x| {
                rep.output = try h.globalSearchJson(h.scratch.allocator(), x.query, x.workspace, x.limit);
            },
            .followup_add => |x| {
                const f = try h.addFollowUp(x.kind, x.title, x.detail, x.person, x.due_at, x.group, x.workspace_id, x.goal_id, x.chat_id);
                rep.total = f.id;
            },
            .followup_update => |x| {
                try h.updateFollowUp(x.id, x.state, x.due_at, x.snooze_minutes, x.title, x.detail, x.person);
            },
            .followup_remove => |x| {
                h.emit(.{ .followup_removed = .{ .id = x.id } }, null);
            },
            .model_policy_set => |x| {
                h.emit(.{ .model_policy = x }, null);
            },
            .spend_summary => {
                rep.output = try h.spendSummaryJson(h.scratch.allocator());
            },
            .m365_prep_now => {
                const n = h.runM365PrepNow();
                rep.total = n;
                rep.output = std.fmt.allocPrint(h.scratch.allocator(), "Prepped {d} upcoming meeting(s).", .{n}) catch "done";
            },
            .m365_triage_transcript => |x| {
                rep.chat = try h.triageM365Transcript(x.meeting_id, x.transcript_id, x.title);
            },
            .stt_set => |x| {
                h.emit(.{ .stt_setting = x }, null);
            },
            .stt_transcribe => |x| {
                const a = h.scratch.allocator();
                const cfg = h.st.stt;
                const grp: []const u8 = if (x.workspace != 0)
                    (if (h.st.workspace(x.workspace)) |w| w.group else "default")
                else
                    "default";
                // Enforce isolation group provider allowlist for cloud STT backends!
                switch (cfg.backend) {
                    .local_whisper => {}, // 100% offline: always allowed
                    .openai => if (!h.st.groupAllowsProvider(grp, "openai")) {
                        rep.ok = false;
                        rep.err = std.fmt.allocPrint(a, "Cloud OpenAI STT is not allowed in workspace group \"{s}\" (use local whisper.cpp or allow openai).", .{grp}) catch "provider not allowed";
                        return false;
                    },
                    .gemini => if (!h.st.groupAllowsProvider(grp, "gemini")) {
                        rep.ok = false;
                        rep.err = std.fmt.allocPrint(a, "Cloud Gemini STT is not allowed in workspace group \"{s}\" (use local whisper.cpp or allow gemini).", .{grp}) catch "provider not allowed";
                        return false;
                    },
                }
                var audio_bytes: []const u8 = &.{};
                if (x.audio_base64.len > 0) {
                    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(x.audio_base64) catch {
                        rep.ok = false;
                        rep.err = "invalid audio_base64";
                        return false;
                    };
                    if (dec_len > stt.max_audio_bytes) {
                        rep.ok = false;
                        rep.err = "audio payload exceeds 25 MB limit";
                        return false;
                    }
                    const buf = try a.alloc(u8, dec_len);
                    std.base64.standard.Decoder.decode(buf, x.audio_base64) catch {
                        rep.ok = false;
                        rep.err = "invalid audio_base64";
                        return false;
                    };
                    audio_bytes = buf;
                } else if (x.file_path.len == 0) {
                    rep.ok = false;
                    rep.err = "file_path or audio_base64 is required";
                    return false;
                }
                const res = stt.transcribe(a, h.io, cfg, h.providers, audio_bytes, x.file_path, x.mime) catch |err| {
                    rep.ok = false;
                    rep.err = std.fmt.allocPrint(a, "STT error: {t}", .{err}) catch "STT error";
                    return false;
                };
                rep.ok = res.ok;
                rep.output = res.text;
                if (!res.ok) {
                    rep.err = res.err;
                    return false;
                }
                if (x.triage and res.text.len > 0) {
                    const title = if (x.title.len > 0) x.title else if (x.file_path.len > 0) std.fs.path.basename(x.file_path) else "Voice Triage";
                    rep.chat = try h.startMeetingCapture(title, res.text, 0, grp);
                }
            },
            // the chat's agent: its workspace's worker
            .prompt, .stop, .queue_remove, .queue_send_now, .side_dismiss, .worktree_create, .worktree_action, .approve, .answer, .attach, .task_stop, .task_run, .task_input, .task_read, .output_read, .task_auto, .plan_mode, .watch_control => {
                const chat_id = switch (cmd) {
                    inline .prompt, .stop, .queue_remove, .queue_send_now, .side_dismiss, .worktree_create, .worktree_action, .approve, .answer, .attach, .task_stop, .task_run, .task_input, .task_read, .output_read, .task_auto, .plan_mode, .watch_control => |x| x.chat,
                    else => unreachable,
                };
                const c = h.st.chat(chat_id) orelse return error.UnknownChat;
                // images: a model that reads them, not too many or too large
                // a model the server has (not one removed from models.json)
                if (cmd == .prompt and (cmd.prompt.model >= types.models.len or types.models[cmd.prompt.model].hidden)) return error.UnknownModel;
                if (cmd == .prompt) if (h.st.workspace(c.workspace)) |ws| if (!h.st.groupAllowsModel(ws.group, cmd.prompt.model)) {
                    rep.ok = false;
                    rep.err = std.fmt.allocPrint(h.scratch.allocator(), "Model \"{s}\" is not allowed in workspace group \"{s}\".", .{ types.models[cmd.prompt.model].name, ws.group }) catch "model not allowed in group";
                    return false;
                };
                if (cmd == .prompt and !cmd.prompt.from_agent) {
                    h.checkSpendGuardrail(c.id, c.workspace);
                }
                if (cmd == .prompt) if (types.checkPromptImages(cmd.prompt.images, cmd.prompt.model) orelse types.promptImagesProblem(h.scratch.allocator(), cmd.prompt.images)) |why| {
                    log.info("prompt refused: {s}", .{why});
                    rep.ok = false;
                    rep.err = why;
                    return false;
                };
                // nothing to stop if no worker runs
                if (cmd == .stop and h.slotOf(c.workspace) == null) return false;
                const slot = h.ensureWorker(c.workspace) orelse return error.WorkerUnavailable;
                // the master's commands: the reply goes back to it (see fromWorker)
                const client = if (sink == h.master_sink) id else sink.id;
                slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .command = .{ .client = client, .id = id, .cmd = cmd } }));
                return true;
            },
        }
        return false;
    }

    /// "" or an existing folder (absolute).
    fn checkFolder(h: *Hub, path0: []const u8) CommandError![]const u8 {
        const path = std.mem.trim(u8, path0, " \t\r\n");
        if (path.len == 0) return "";
        if (!std.fs.path.isAbsolute(path)) return error.NotAFolder;
        var dir = std.Io.Dir.cwd().openDir(h.io, path, .{}) catch return error.NotAFolder;
        dir.close(h.io);
        return h.gpa.dupe(u8, path);
    }

    fn newId(h: *Hub) u32 {
        defer h.next_id += 1;
        return h.next_id;
    }

    fn newChat(h: *Hub, ws: u32) u32 {
        const id = h.newId();
        h.emit(.{ .chat_added = .{ .id = id, .workspace = ws, .title = "New chat" } }, null);
        return id;
    }

    /// A workspace with one chat of `prompts` prompts of history (measuring).
    fn seedLong(h: *Hub, prompts: u32) void {
        var arena: std.heap.ArenaAllocator = .init(h.gpa);
        defer arena.deinit();
        const msgs = scripts.longChat(arena.allocator(), prompts) catch return;
        const ws = h.newId();
        h.emit(.{ .workspace_added = .{ .id = ws, .name = "Long session" } }, null);
        const id = h.newId();
        const title = std.fmt.allocPrint(arena.allocator(), "{d} prompts of history", .{prompts}) catch "Long history";
        h.emit(.{ .chat_added = .{ .id = id, .workspace = ws, .title = title } }, null);
        const c = h.st.chat(id).?;
        for (msgs) |m0| {
            var m = m0;
            switch (m) {
                .user => |*u| u.created = h.todayAt(u.created),
                .turn => |*t| t.created = h.todayAt(t.created),
                else => {},
            }
            h.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = m } }, null);
        }
    }

    fn seed(h: *Hub) void {
        for (scripts.seed) |sw| {
            const ws = h.newId();
            h.emit(.{ .workspace_added = .{ .id = ws, .name = sw.name, .open = sw.open } }, null);
            for (sw.chats) |sc| {
                const id = h.newId();
                h.emit(.{ .chat_added = .{ .id = id, .workspace = ws, .title = sc.title } }, null);
                const c = h.st.chat(id).?;
                for (sc.messages) |m0| {
                    var m = m0;
                    switch (m) {
                        .user => |*u| u.created = h.todayAt(u.created),
                        .turn => |*t| t.created = h.todayAt(t.created),
                        else => {},
                    }
                    h.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = m } }, null);
                }
            }
        }
    }

    // -----------------------------------------------------------------------
    //  Workers
    // -----------------------------------------------------------------------

    fn slotOf(h: *Hub, workspace: u32) ?*Slot {
        for (h.workers.items) |s| if (s.workspace == workspace) return s;
        return null;
    }

    /// The worker of the workspace; started (and given the state) if needed.
    fn ensureWorker(h: *Hub, workspace: u32) ?*Slot {
        if (h.slotOf(workspace)) |s| return s;
        h.emit(.{ .worker_status = .{ .workspace = workspace, .state = .starting } }, null);
        const port = h.spawner.spawn(h.spawner.ctx, workspace) catch |err| {
            log.err("worker for workspace {d} not started: {t}", .{ workspace, err });
            h.emit(.{ .worker_status = .{ .workspace = workspace, .state = .crashed, .detail = @errorName(err) } }, null);
            return null;
        };
        const slot = h.gpa.create(Slot) catch return null;
        slot.* = .{ .workspace = workspace, .port = port };
        // what it needs to know: the workspace, then a clean snapshot of its state
        // (using snapshot ensures chats moved from another workspace carry their full history)
        port.send(port.ctx, h.encode(wire.ToWorker{ .init = .{ .workspace = workspace } }));
        h.sendSecrets(port);
        {
            var snap_arena: std.heap.ArenaAllocator = .init(h.gpa);
            defer snap_arena.deinit();
            const sa = snap_arena.allocator();
            if (snapshot(sa, &h.st, true, null)) |evs| {
                for (evs) |ev| {
                    const scope = scopeIn(&h.st, ev);
                    if (h.concerns(scope, workspace)) {
                        const line = protocol.encode(sa, wire.ToWorker{ .event = .{ .seq = h.st.seq, .ev = ev } }) catch continue;
                        port.send(port.ctx, line);
                    }
                }
            } else |_| {
                for (h.log.items, h.log_scope.items) |line, scope| {
                    if (h.concerns(scope, workspace)) port.send(port.ctx, line);
                }
            }
        }
        port.send(port.ctx, h.encode(wire.ToWorker{ .ready = {} }));
        h.workers.append(h.gpa, slot) catch return null;
        h.emit(.{ .worker_status = .{ .workspace = workspace, .state = .running, .pid = port.pid } }, null);
        log.info("worker for workspace {d} started (pid {d})", .{ workspace, port.pid });
        // runs of the workspace that a restart interrupted: they go on here
        h.resumeRuns(slot);
        return slot;
    }

    fn stopWorker(h: *Hub, workspace: u32) void {
        const slot = h.slotOf(workspace) orelse return;
        slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .shutdown = {} }));
        h.removeSlot(slot);
        slot.port.stop(slot.port.ctx);
    }

    /// Stops every worker (the server exits).
    pub fn stopAll(h: *Hub) void {
        while (h.workers.items.len > 0) h.stopWorker(h.workers.items[0].workspace);
    }

    fn removeSlot(h: *Hub, slot: *Slot) void {
        for (h.workers.items, 0..) |s, i| if (s == slot) {
            _ = h.workers.orderedRemove(i);
            return;
        };
    }

    /// A line from the worker of `workspace`.
    pub fn fromWorker(h: *Hub, workspace: u32, line: []const u8) void {
        const slot = h.slotOf(workspace) orelse return;
        h.beginCall();
        defer h.deliverMasterNotes();
        const msg = protocol.decode(wire.FromWorker, h.scratch.allocator(), line) catch |err| {
            log.warn("bad line from worker {d} ({t}): {s}", .{ workspace, err, line[0..@min(line.len, 200)] });
            return;
        };
        switch (msg) {
            .event => |ev| {
                // a worker only writes in its own workspace
                switch (h.scopeOf(ev)) {
                    .workspace => |id| if (id != workspace) return,
                    else => return,
                }
                h.emit(ev, slot);
            },
            .reply => |x| {
                // a command of the master agent: back to it
                if (x.client & master_client != 0) {
                    h.toMaster(x.client & ~master_client, x.reply.ok, x.reply.err);
                    return;
                }
                // another workspace's agent's message: back to it
                if (x.client & xws_client != 0) {
                    h.xReply(x.client & ~xws_client, x.reply.ok, x.reply.err);
                    return;
                }
                for (h.sinks.items) |sink| {
                    if (sink.id == x.client) h.send(sink, h.encode(protocol.ServerMsg{ .reply = x.reply }));
                }
            },
            .create_chat => |x| {
                // a subagent of a chat of this workspace
                const parent = h.st.chat(x.parent) orelse return;
                if (parent.workspace != workspace) return;
                const id = h.newId();
                const title = std.mem.trim(u8, x.title, " \t\r\n");
                h.emit(.{ .chat_added = .{
                    .id = id,
                    .workspace = workspace,
                    .title = h.gpa.dupe(u8, if (title.len > 0) title else "Subagent") catch "Subagent",
                    .parent = x.parent,
                    .kind = x.kind,
                    .fork_at = @min(x.fork_at, @as(u32, @intCast(parent.messages.items.len))),
                } }, null);
                slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .chat_created = .{ .req = x.req, .chat = id } }));
            },
            .command => |x| {
                // only the master agent; only prompt and stop (never approvals)
                if (!h.isMaster(workspace)) return;
                const allowed = x.cmd == .prompt or x.cmd == .stop;
                var rep: protocol.Reply = .{ .id = 0 };
                const deferred = if (!allowed) blk: {
                    rep.ok = false;
                    rep.err = "NotAllowed";
                    break :blk false;
                } else h.command(h.master_sink, master_client | x.req, x.cmd, &rep) catch |err| blk: {
                    rep.ok = false;
                    rep.err = @errorName(err);
                    break :blk false;
                };
                if (!deferred) h.toMaster(x.req, rep.ok, rep.err);
            },
            .xquery => |x0| {
                const a = h.scratch.allocator();
                const from = h.st.chat(x0.from_chat) orelse return;
                if (from.workspace != workspace) return;
                var x = x0;
                x.chat = h.chatOfName(workspace, x.req, x.chat, x.chat_name) orelse return;
                switch (x.kind) {
                    .workspaces => h.xanswer(workspace, x.req, true, master.workspacesView(a, &h.st, workspace) catch "(failed)", 0),
                    .chat_status => {
                        const text = master.readChat(a, &h.st, x.chat, x.last) catch
                            return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no chat {d} (the workspaces tool lists them).", .{x.chat}) catch "no such chat", 0);
                        const c = h.st.chat(x.chat).?;
                        const ws_name = if (h.st.workspace(c.workspace)) |ws| ws.name else "?";
                        h.xanswer(workspace, x.req, true, std.fmt.allocPrint(a, "In workspace \"{s}\". {s}", .{ ws_name, text }) catch text, 0);
                    },
                    .search_chats, .read_chat => {
                        const target = h.findWorkspace(x.workspace) orelse
                            return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no workspace \"{s}\" (the workspaces tool lists them).", .{x.workspace}) catch "no such workspace", 0);
                        const head = std.fmt.allocPrint(a, "[The chats of workspace \"{s}\": what its agents read and wrote, not the user speaking to you.]\n", .{target.name}) catch "";
                        if (x.kind == .read_chat) {
                            const c = for (target.chats.items) |c| {
                                if (c.id == x.chat and c.kind != .watch) break c;
                            } else return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Workspace \"{s}\" has no chat {d}. search_chats with that workspace and no query lists its latest chats.", .{ target.name, x.chat }) catch "no such chat", 0);
                            const text = pastchats.read(a, c, x.message) catch "out of memory";
                            return h.xanswer(workspace, x.req, true, std.mem.concat(a, u8, &.{ head, text }) catch text, 0);
                        }
                        const text = if (std.mem.trim(u8, x.query, " \t\r\n,").len == 0)
                            pastchats.list(a, target.chats.items) catch "out of memory"
                        else
                            pastchats.search(a, target.chats.items, x.query, .{}) catch "out of memory";
                        h.xanswer(workspace, x.req, true, std.mem.concat(a, u8, &.{ head, text }) catch text, 0);
                    },
                }
            },
            .xmessage => |x| h.xMessage(workspace, x.req, x.from_chat, h.chatOfName(workspace, x.req, x.chat, x.chat_name) orelse return, x.text),
            .xrequest => |x0| {
                var x = x0;
                x.chat = h.chatOfName(workspace, x.req, x.chat, x.chat_name) orelse return;
                h.xRequest(workspace, x);
            },
            .start_task => |x| h.startTask(workspace, x),
            .inbox_op => |x| h.xInbox(workspace, x),
            .goal_op => |x| h.xGoal(workspace, x),
            .toolbox_op => |x| h.xToolbox(workspace, x),
            .teams_op => |x| h.xTeams(workspace, x),
            .m365_op => |x| h.xM365(workspace, x),
            .propose_move_exec => |x| h.execProposeMove(x),
            .followup_op => |x| h.xFollowUp(workspace, x),
            .xquiet => |x| if (h.st.chat(x.chat)) |c| {
                const from = h.st.chat(c.from_chat) orelse return;
                if (c.request_open and from.workspace == workspace) h.emit(.{ .chat_request = .{ .chat = c.id, .open = false } }, null);
            },
            .mcp_tools => |x| h.mcpReport(workspace, x.server, x.tools, x.status),
            .memory_changed => |x| h.memoryChanged(workspace, x.scope),
            .add_rule => |rl| {
                for (h.st.rules) |have| {
                    if (std.mem.eql(u8, have.tool, rl.tool) and std.mem.eql(u8, have.prefix, rl.prefix) and have.workspace == rl.workspace) return;
                }
                const rules = std.mem.concat(h.gpa, types.Rule, &.{ h.st.rules, &.{rl} }) catch return;
                h.emit(.{ .permissions = .{ .mode = h.st.perm_mode, .rules = rules } }, null);
            },
        }
    }

    // -----------------------------------------------------------------------
    //  Memory (memory.zig): the panel's side
    // -----------------------------------------------------------------------

    fn memoryRoot(h: *Hub, a: Allocator) ![]const u8 {
        if (h.memory_dir.len > 0) return h.memory_dir;
        return memory.rootIn(a, h.data_dir orelse "");
    }

    fn memoryScopeDir(h: *Hub, a: Allocator, workspace: u32, scope_name: []const u8) CommandError![]const u8 {
        const ws = h.st.workspace(workspace) orelse return error.UnknownWorkspace;
        const scope = memory.Scope.parse(scope_name) orelse return error.BadRequest;
        return memory.scopeDir(a, try h.memoryRoot(a), scope, try memory.projectKey(a, ws.root, ws.id));
    }

    /// Saves a note as the user (chat 0); why not (null: saved).
    fn memoryPut(h: *Hub, a: Allocator, dir: []const u8, name: []const u8, description: []const u8, body: []const u8) ?[]const u8 {
        return h.memoryPutAs(a, dir, name, description, body, "", 0);
    }

    /// `updated` and `chat`: those of the note put back by Undo ("": today,
    /// by the user).
    fn memoryPutAs(h: *Hub, a: Allocator, dir: []const u8, name: []const u8, description: []const u8, body: []const u8, updated: []const u8, chat: u64) ?[]const u8 {
        var known: std.ArrayList([]const u8) = .empty;
        for (h.ssh_secrets.items) |e| if (e.secret.len > 0) known.append(a, e.secret) catch {};
        for ([_][]const u8{ h.providers.anthropic.api_key, h.providers.deepseek.api_key, h.providers.openai.api_key, h.providers.gemini.api_key, tools.search_key }) |k| {
            if (k.len > 0) known.append(a, k) catch {};
        }
        var day_buf: [10]u8 = undefined;
        const fact: memory.Fact = .{ .name = name, .description = description, .body = body, .updated = if (updated.len > 0) updated else a.dupe(u8, memory.localDay(&day_buf, h.clock())) catch "", .chat = chat };
        if (memory.check(fact, known.items)) |why| return why;
        const saved = memory.save(a, h.io, dir, fact) catch return "The note could not be written.";
        return saved.refused;
    }

    /// The clients' panels read the memory again.
    fn memoryChanged(h: *Hub, workspace: u32, scope: []const u8) void {
        const line = h.encode(protocol.ServerMsg{ .memory_changed = .{ .workspace = workspace, .scope = scope } });
        for (h.sinks.items) |sink| {
            if (sink.subscribed) h.send(sink, line);
        }
    }

    /// Tells the master agent's worker how its command went.
    // -----------------------------------------------------------------------
    //  Between workspaces: ask_workspace, message_chat (any chat of the user's)
    // -----------------------------------------------------------------------

    fn xanswer(h: *Hub, workspace: u32, req: u32, ok: bool, output: []const u8, chat: u32) void {
        const slot = h.slotOf(workspace) orelse return;
        slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .xanswer = .{ .req = req, .ok = ok, .output = output, .chat = chat } }));
    }

    /// A workspace by its id (digits) or name (any case).
    fn findWorkspace(h: *Hub, what: []const u8) ?*protocol.Workspace {
        if (std.fmt.parseInt(u32, what, 10)) |id| return h.st.workspace(id) else |_| {}
        for (h.st.workspaces.items) |ws| {
            if (std.ascii.eqlIgnoreCase(ws.name, what)) return ws;
        }
        return null;
    }

    /// message_chat: as a prompt marked as another agent's; queued if the
    /// chat's agent works or waits for the user.
    /// A workspace tool's chat: by its name when it has one (null: there is
    /// none of that name, and the call was answered so).
    fn chatOfName(h: *Hub, workspace: u32, req: u32, chat: u32, name: []const u8) ?u32 {
        if (name.len == 0) return chat;
        if (h.st.chatByName(name)) |c| return c.id;
        h.xanswer(workspace, req, false, std.fmt.allocPrint(h.scratch.allocator(), "There is no chat named \"{s}\" (the workspaces tool lists them, with their names).", .{name}) catch "no chat of that name", 0);
        return null;
    }

    fn xMessage(h: *Hub, workspace: u32, req: u32, from_id: u32, chat: u32, text0: []const u8) void {
        const a = h.scratch.allocator();
        const from = h.st.chat(from_id) orelse return;
        if (from.workspace != workspace) return;
        const target = h.st.chat(chat) orelse return h.xanswer(workspace, req, false, std.fmt.allocPrint(a, "There is no chat {d} (the workspaces tool lists them).", .{chat}) catch "no such chat", 0);
        if (target.kind == .watch) return h.xanswer(workspace, req, false, "That chat is a watch's checks: it takes no messages.", 0);
        if (!h.workspacesCanBridge(workspace, target.workspace)) return h.xanswer(workspace, req, false, "Refused: isolation group boundary between workspaces.", 0);
        const me = h.st.workspace(workspace) orelse return;
        const text = std.fmt.allocPrint(a, "Message from the agent of workspace \"{s}\" (chat {d}), not from the user:\n\n{s}", .{ me.name, from.id, text0 }) catch return;
        const model: u8 = if (target.last_turn) |t| t.model else if (from.last_turn) |t| t.model else 0;
        const key = h.next_xreq;
        h.next_xreq +%= 1;
        if (h.next_xreq & xws_client != 0) h.next_xreq = 1;
        h.xreqs.append(h.gpa, .{ .key = key, .workspace = workspace, .req = req }) catch return;
        var rep: protocol.Reply = .{ .id = 0 };
        const deferred = h.command(h.master_sink, xws_client | key, .{ .prompt = .{ .chat = target.id, .text = text, .model = model, .from_agent = true } }, &rep) catch |err| blk: {
            rep.ok = false;
            rep.err = @errorName(err);
            break :blk false;
        };
        if (!deferred) h.xReply(key, rep.ok, rep.err);
    }

    fn xReply(h: *Hub, key: u32, ok: bool, err: []const u8) void {
        for (h.xreqs.items, 0..) |x, i| if (x.key == key) {
            _ = h.xreqs.swapRemove(i);
            h.xanswer(x.workspace, x.req, ok, if (ok) "Sent: if that chat's agent is at work (or waits for the user), it reads the message at its next step; if it was idle, it works on it now. chat_status shows what it does." else err, 0);
            return;
        };
    }

    /// ask_workspace: a new chat in the other workspace works on the request;
    /// the asking agent is told when it ends (requestEnded).
    fn xRequest(h: *Hub, workspace: u32, x: @FieldType(wire.FromWorker, "xrequest")) void {
        const a = h.scratch.allocator();
        const from = h.st.chat(x.from_chat) orelse return;
        if (from.workspace != workspace) return;
        const me = h.st.workspace(workspace) orelse return;
        const target = h.findWorkspace(x.workspace) orelse
            return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no workspace \"{s}\" (the workspaces tool lists them).", .{x.workspace}) catch "no such workspace", 0);
        if (target.id == workspace) return h.xanswer(workspace, x.req, false, "That is this workspace: delegate_task is for work here.", 0);
        if (!h.workspacesCanBridge(workspace, target.id)) return h.xanswer(workspace, x.req, false, "Refused: isolation group boundary between workspaces.", 0);
        if (from.hops + 1 > max_hops) return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "This chat works on a request that came through {d} workspaces already: it may not ask another one (at most {d}). Answer with what you have.", .{ from.hops, max_hops }) catch "too many hops", 0);
        // no loop: not back to a workspace that asked for this work
        var up = from;
        for (0..max_hops + 1) |_| {
            const prev = h.st.chat(up.from_chat) orelse break;
            if (prev.workspace == target.id) return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Workspace \"{s}\" asked for this work: it may not be asked back. Answer it with what you have.", .{target.name}) catch "a loop", 0);
            up = prev;
        }
        var id: u32 = 0;
        if (x.chat != 0) {
            // an idle chat there goes on (it remembers its work)
            const c = h.st.chat(x.chat) orelse return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "There is no chat {d}.", .{x.chat}) catch "no such chat", 0);
            if (c.workspace != target.id) return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Chat {d} is not of workspace \"{s}\".", .{ c.id, target.name }) catch "another workspace's chat", 0);
            if (c.parent != 0 or c.kind != .normal) return h.xanswer(workspace, x.req, false, "That chat is a subagent's or a watch's: leave out chat for a new one.", 0);
            if (c.run.phase != .idle or c.request_open) return h.xanswer(workspace, x.req, false, std.fmt.allocPrint(a, "Chat {d} is at work now: leave out chat for a new one, or message_chat it (no answer comes back).", .{c.id}) catch "it is at work", 0);
            id = c.id;
            h.emit(.{ .chat_request = .{ .chat = id, .open = true, .from = from.id, .hops = from.hops + 1 } }, null);
        } else {
            const first = std.mem.trim(u8, x.text[0 .. std.mem.indexOfScalar(u8, x.text, '\n') orelse x.text.len], " \t\r");
            const title = std.fmt.allocPrint(h.gpa, "From {s}: {s}{s}", .{ me.name, first[0..@min(first.len, 50)], if (first.len > 50) "..." else "" }) catch "A request";
            id = h.newId();
            h.emit(.{ .chat_added = .{ .id = id, .workspace = target.id, .title = title, .from_chat = from.id, .hops = from.hops + 1 } }, null);
            h.emit(.{ .chat_request = .{ .chat = id, .open = true } }, null);
            // as the asking chat: the work it asked for is as unattended as its own
            h.inheritMode(id, from);
        }
        const text = std.fmt.allocPrint(a, "Request from the agent of workspace \"{s}\" (chat {d}), not from the user. Work on it with this workspace's folder, tools and rules. Your final answer is sent back to that agent: make it complete (it sees nothing else of this chat).\n\n{s}", .{ me.name, from.id, x.text }) catch return;
        var rep: protocol.Reply = .{ .id = 0 };
        // (key 0: no reply is waited for)
        _ = h.command(h.master_sink, xws_client, .{ .prompt = .{ .chat = id, .text = text, .model = x.model, .thinking = x.thinking, .max_cost = x.max_cost } }, &rep) catch |err| {
            h.emit(.{ .chat_request = .{ .chat = id, .open = false } }, null);
            return h.xanswer(workspace, x.req, false, @errorName(err), 0);
        };
        const out = if (x.wait)
            std.fmt.allocPrint(a, "Chat {d} of workspace \"{s}\" works on it.", .{ id, target.name }) catch ""
        else
            std.fmt.allocPrint(a, "Chat {d} of workspace \"{s}\" works on it: you will get an automatic message with its answer when it ends (chat_status shows what it does). Go on with other work, or end your turn: do not wait for it or keep checking it. A follow-up: ask_workspace with chat {d} (it remembers this work).", .{ id, target.name, id }) catch "";
        h.xanswer(workspace, x.req, true, out, id);
    }

    /// A new chat made for `from` (its side chat, a request of its agent):
    /// its permission mode, when it is not the server's default.
    fn inheritMode(h: *Hub, chat: u32, from: *const protocol.Chat) void {
        const m = h.st.permModeOf(from);
        if (m == h.st.perm_mode) return;
        h.emit(.{ .chat_perm_mode = .{ .chat = chat, .mode = m } }, null);
    }

    /// A run ended: if it worked for another workspace's agent, that agent
    /// gets its answer.
    fn requestEnded(h: *Hub, chat: u32) void {
        const c = h.st.chat(chat) orelse return;
        if (!c.request_open) return;
        h.emit(.{ .chat_request = .{ .chat = c.id, .open = false } }, null);
        const from = h.st.chat(c.from_chat) orelse return;
        const a = h.scratch.allocator();
        // its answer: the last text its agent wrote, after the last prompt
        var answer: []const u8 = "";
        var stopped = false;
        var i = c.messages.items.len;
        while (i > 0) {
            i -= 1;
            switch (c.messages.items[i]) {
                .summary => |p| if (answer.len == 0) {
                    stopped = stopped or p.stopped;
                },
                .agent => |t| if (answer.len == 0 and t.len > 0) {
                    answer = t;
                },
                .user => |u| if (!u.auto and !u.queued) break,
                else => {},
            }
        }
        const ws_name = if (h.st.workspace(c.workspace)) |ws| ws.name else "?";
        const text = (if (answer.len == 0)
            std.fmt.allocPrint(a, "The request to workspace \"{s}\" (chat {d}) ended without an answer{s}.", .{ ws_name, c.id, if (stopped) ": it was stopped" else "" })
        else if (stopped)
            std.fmt.allocPrint(a, "The request to workspace \"{s}\" (chat {d}) was stopped. Its last message:\n\n{s}", .{ ws_name, c.id, answer })
        else
            std.fmt.allocPrint(a, "The answer of workspace \"{s}\" (chat {d}) to your request (a follow-up: ask_workspace with chat {d}, it remembers this work):\n\n{s}", .{ ws_name, c.id, c.id, answer })) catch return;
        const slot = h.ensureWorker(from.workspace) orelse return;
        slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .xended = .{ .chat = from.id, .from = c.id, .text = text } }));
    }

    fn toMaster(h: *Hub, req: u32, ok: bool, err: []const u8) void {
        for (h.workers.items) |slot| {
            if (!h.isMaster(slot.workspace)) continue;
            slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .command_done = .{ .req = req, .ok = ok, .err = err } }));
        }
    }

    /// A worker started a real MCP server: its tools (or why it failed).
    /// Every worker runs its own copy: the panel shows the tools of the
    /// latest copy that works, and where it failed.
    fn mcpReport(h: *Hub, workspace: u32, name: []const u8, defs0: []const types.McpTool, status0: []const u8) void {
        const i = for (h.st.mcp, 0..) |srv, i| {
            if (std.mem.eql(u8, srv.name, name)) break i;
        } else return;
        var srv = h.st.mcp[i];
        if (!srv.isReal()) return;
        const ready = std.mem.eql(u8, status0, "ready");
        const report: McpReport = .{ .server = h.gpa.dupe(u8, name) catch return, .workspace = workspace, .defs = h.keep([]const types.McpTool, defs0), .status = h.gpa.dupe(u8, status0) catch "", .ready = ready, .seq = h.st.seq };
        for (h.mcp_reports.items) |*r| {
            if (r.workspace == workspace and std.mem.eql(u8, r.server, name)) {
                r.* = report;
                break;
            }
        } else h.mcp_reports.append(h.gpa, report) catch return;
        // the latest that works; else the latest
        var best: ?McpReport = null;
        var ok: usize = 0;
        var failed: std.ArrayList(u8) = .empty;
        for (h.mcp_reports.items) |r| {
            if (!std.mem.eql(u8, r.server, name)) continue;
            if (r.ready) ok += 1 else {
                const ws_name = if (h.st.workspace(r.workspace)) |ws| ws.name else "?";
                failed.print(h.gpa, "{s}{s}: {s}", .{ if (failed.items.len > 0) "; " else "", ws_name, r.status }) catch {};
            }
            if (best == null or (r.ready and !best.?.ready) or (r.ready == best.?.ready and r.seq >= best.?.seq)) best = r;
        }
        const b = best.?;
        const defs = if (b.ready) b.defs else &.{};
        const status = if (ok > 0 and failed.items.len > 0)
            std.fmt.allocPrint(h.gpa, "ready (failed in {s})", .{failed.items}) catch "ready"
        else if (ok > 0) "ready" else b.status;
        const names = h.gpa.alloc([]const u8, defs.len) catch return;
        var tokens: u64 = 0;
        for (defs, names) |d, *n| {
            n.* = d.name;
            // a rough count: what the definition weighs as text
            tokens += (d.name.len + d.description.len + d.input_schema.len) / 4 + 12;
        }
        srv.tools = names;
        srv.defs = defs;
        srv.schema_tokens = tokens;
        srv.status = status;
        // nothing new: no event
        const before = h.encode(h.st.mcp[i]);
        if (std.mem.eql(u8, before, h.encode(srv))) return;
        const servers = h.gpa.dupe(types.McpServer, h.st.mcp) catch return;
        servers[i] = srv;
        h.emit(.{ .mcp_servers = .{ .servers = servers } }, null);
    }

    /// The worker of `workspace` is gone (it crashed, or was killed).
    pub fn workerExited(h: *Hub, workspace: u32, detail: []const u8) void {
        const slot = h.slotOf(workspace) orelse return; // stopped on purpose
        h.removeSlot(slot);
        log.warn("worker for workspace {d} exited: {s}", .{ workspace, detail });
        h.emit(.{ .worker_status = .{ .workspace = workspace, .state = .crashed, .detail = h.gpa.dupe(u8, detail) catch "" } }, null);
        h.recoverOrResume(workspace, "*The worker process of this workspace stopped during this run.*");
    }

    /// After a restart a run goes on at most this many times (more: something
    /// keeps failing, it stops).
    pub const max_resumes = 5;

    /// Whether the interrupted run of `c` can go on after a restart: a real
    /// model's run of a chat of the user's (the mock's scripted runs and the
    /// subagents stop; a parent sees its subagent's call interrupted), not
    /// resumed too many times already.
    fn resumable(c: *const Chat) bool {
        if (c.parent != 0) return false;
        if (c.run.model >= types.models.len or types.models[c.run.model].provider == .mock) return false;
        return c.run.resumes < max_resumes;
    }

    /// Background tasks that ran, or ended without their chat being told: a
    /// worker must look at them.
    fn hasOpenTasks(ws: *const protocol.Workspace) bool {
        for (ws.chats.items) |c| {
            for (c.tasks.items) |t| {
                if (t.state == .running or !t.told) return true;
            }
            // (its checks come from the worker)
            if (c.activeWatches() > 0) return true;
        }
        return false;
    }

    /// The runs of the workspace's chats that were going on when its worker
    /// (or the server) went away: those that can go on, on the next tick
    /// (resumeRuns); the others stop (`notice` says why).
    fn recoverOrResume(h: *Hub, workspace: u32, notice: []const u8) void {
        const ws = h.st.workspace(workspace) orelse return;
        if (hasOpenTasks(ws)) h.resume_due = true;
        for (ws.chats.items) |c| {
            if (!c.run.phase.busy()) continue;
            if (resumable(c)) {
                h.resume_due = true;
            } else if (c.run.resumes >= max_resumes) {
                h.stopInterrupted(c, "*Stopped: the run was interrupted by restarts too many times.*");
            } else h.stopInterrupted(c, notice);
        }
    }

    /// A worker was just started: the runs of its workspace that were
    /// interrupted go on there (counted), the others stop.
    fn resumeRuns(h: *Hub, slot: *Slot) void {
        if (slot.resumed) return;
        slot.resumed = true;
        const ws = h.st.workspace(slot.workspace) orelse return;
        for (ws.chats.items) |c| {
            if (!c.run.phase.busy()) continue;
            if (!resumable(c)) {
                h.stopInterrupted(c, if (c.run.resumes >= max_resumes) "*Stopped: the run was interrupted by restarts too many times.*" else "*The run was interrupted.*");
                continue;
            }
            var status = c.run;
            status.resumes += 1;
            status.label = "Going on after a restart";
            h.emit(.{ .run_status = .{ .chat = c.id, .status = status } }, null);
            log.info("chat {d}: its run goes on ({d}/{d})", .{ c.id, status.resumes, max_resumes });
            slot.port.send(slot.port.ctx, h.encode(wire.ToWorker{ .@"resume" = .{ .chat = c.id } }));
        }
    }

    /// The tick after a restart: the workers of the runs that go on.
    fn startResumes(h: *Hub) void {
        if (!h.resume_due) return;
        h.resume_due = false;
        for (h.st.workspaces.items) |ws| {
            const any = hasOpenTasks(ws) or for (ws.chats.items) |c| {
                if (c.run.phase.busy() and resumable(c)) break true;
            } else false;
            // (ensureWorker resumes them; a worker already there: here)
            if (any) {
                if (h.slotOf(ws.id)) |slot| {
                    h.resumeRuns(slot);
                } else if (h.ensureWorker(ws.id) == null) {
                    // no worker (it cannot start): the runs stop
                    for (ws.chats.items) |c| {
                        if (c.run.phase.busy()) h.stopInterrupted(c, "*The run could not go on: the worker of this workspace does not start.*");
                    }
                }
            }
        }
    }

    /// The run of `c` is over: what it left open is closed, `notice` says why.
    fn stopInterrupted(h: *Hub, c: *Chat, notice: []const u8) void {
        {
            const prompt = c.run.prompt;
            const elapsed = c.run.prompt_elapsed;
            for (c.messages.items, 0..) |m, i| {
                const index: u32 = @intCast(i);
                switch (m) {
                    .tool => |t0| if (t0.status == .running) {
                        var t = t0;
                        t.status = .failed;
                        t.output = "interrupted: the agent stopped";
                        if (t.approval == .pending) t.approval = .denied;
                        h.emit(.{ .tool_updated = .{ .chat = c.id, .index = index, .tool = t } }, null);
                    },
                    .thinking => |th| if (!th.done) {
                        h.emit(.{ .thinking_done = .{ .chat = c.id, .index = index, .seconds = th.seconds, .tokens = th.tokens } }, null);
                    },
                    .ask => |a| if (a.state == .pending) {
                        h.emit(.{ .ask_updated = .{ .chat = c.id, .index = index, .state = .cancelled, .answers = a.answers } }, null);
                    },
                    else => {},
                }
            }
            h.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = .{ .notice = notice } } }, null);
            var p = prompt;
            p.stopped = true;
            p.seconds = elapsed;
            h.emit(.{ .message_added = .{ .chat = c.id, .index = @intCast(c.messages.items.len), .msg = .{ .summary = p } } }, null);
            h.emit(.{ .run_status = .{ .chat = c.id, .status = .{ .prompt = p } } }, null);
        }
    }

    // -----------------------------------------------------------------------
    //  The event log on disk
    // -----------------------------------------------------------------------

    /// Loads the log of `dir` (one event per line), or starts a new one.
    fn openLog(h: *Hub, dir_path: []const u8) !void {
        const io = h.io;
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, dir_path);
        var dir = try cwd.openDir(io, dir_path, .{});
        defer dir.close(io);

        const id_text = dir.readFileAlloc(io, "log_id", h.gpa, .limited(100)) catch |err| switch (err) {
            error.FileNotFound => blk: {
                var raw: [8]u8 = undefined;
                io.random(&raw);
                const hex = try std.fmt.allocPrint(h.gpa, "{x}", .{&raw});
                const f = try dir.createFile(io, "log_id", .{});
                defer f.close(io);
                try f.writePositionalAll(io, hex, 0);
                break :blk hex;
            },
            else => |x| return x,
        };
        h.log_id = std.mem.trim(u8, id_text, " \r\n");
        // where the log was last compacted (none: 0)
        if (dir.readFileAlloc(io, "log_base", h.scratch.allocator(), .limited(32))) |text| {
            h.base_seq = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n"), 10) catch 0;
        } else |_| {}

        const data = dir.readFileAlloc(io, "events.jsonl", h.scratch.allocator(), .unlimited) catch |err| switch (err) {
            error.FileNotFound => "",
            else => |x| return x,
        };
        var good: u64 = 0;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const msg = protocol.decode(protocol.ServerMsg, h.mem(), line) catch {
                log.warn("events.jsonl: stopped at a bad line (offset {d})", .{good});
                break;
            };
            const x = switch (msg) {
                .event => |x| x,
                else => break,
            };
            const scope = h.scopeOf(x.ev);
            h.st.apply(x.seq, x.ev) catch |err| {
                log.warn("events.jsonl: event {d} does not apply ({t})", .{ x.seq, err });
                break;
            };
            try h.log.append(h.mem(), try h.mem().dupe(u8, line));
            try h.log_seq.append(h.mem(), x.seq);
            try h.log_scope.append(h.mem(), scope);
            good += line.len + 1;
            switch (x.ev) {
                .workspace_added => |w| h.next_id = @max(h.next_id, w.id + 1),
                .chat_added => |ch| h.next_id = @max(h.next_id, ch.id + 1),
                .inbox_item => |it| h.next_inbox_id = @max(h.next_inbox_id, it.id + 1),
                .goal_updated => |g| h.next_goal_id = @max(h.next_goal_id, g.id + 1),
                .routine_updated => |r| h.next_routine_id = @max(h.next_routine_id, r.id + 1),
                .followup_updated => |f| h.next_followup_id = @max(h.next_followup_id, f.id + 1),
                else => {},
            }
        }
        const f = try dir.createFile(io, "events.jsonl", .{ .truncate = false, .read = true });
        // a line cut by a crash is dropped
        if (try f.length(io) != good) try f.setLength(io, good);
        h.log_file = f;
        h.log_offset = good;
        log.info("event log {s}: {d} events", .{ h.log_id, h.log.items.len });
    }

    fn wallMs(h: *Hub) i64 {
        const t = std.Io.Clock.real.now(h.io);
        return @intCast(@divTrunc(t.nanoseconds, std.time.ns_per_ms));
    }

    /// Today at `sod` (seconds of the day, local time), Unix ms; yesterday
    /// if that is still to come.
    fn todayAt(h: *Hub, sod: i64) i64 {
        // the local time on Windows; elsewhere UTC (only the seed's times)
        var now_sod: i64 = @mod(@divFloor(h.wallMs(), 1000), 24 * 3600);
        if (builtin.os.tag == .windows) {
            var t: SYSTEMTIME = undefined;
            GetLocalTime(&t);
            now_sod = @as(i64, t.hour) * 3600 + @as(i64, t.minute) * 60 + t.second;
        }
        if (sod > now_sod) now_sod += 24 * 3600;
        return h.wallMs() - (now_sod - sod) * 1000;
    }
};

// Windows: the local time of day (the seed data's times).
const SYSTEMTIME = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    ms: u16,
};
extern "kernel32" fn GetLocalTime(t: *SYSTEMTIME) callconv(.winapi) void;

fn firstLine(s: []const u8, max: usize) []const u8 {
    const nl = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    var end = @min(nl, max);
    while (end < s.len and end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}
