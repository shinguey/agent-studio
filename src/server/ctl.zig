//! agentctl: the agent server from the command line (admin, scripts).
//!
//!   agentctl [--server ws://127.0.0.1:8787] [--token T] COMMAND
//!
//! Server and token default to AGENT_SERVER and AGENT_TOKEN.

const std = @import("std");
const Io = std.Io;
const ws = @import("ws");
const protocol = @import("protocol");
const script_bridge = @import("script_bridge.zig");
const master = @import("master.zig");

/// What `wait` waits for: settled (idle or waiting for the user), idle,
/// waiting (for an approval or answers), working.
const Until = enum {
    settled,
    idle,
    waiting,
    working,

    fn reached(u: Until, c: *const protocol.Chat) bool {
        const ph = c.run.phase;
        return switch (u) {
            .settled => ph == .idle or ph.waiting(),
            .idle => ph == .idle,
            .waiting => ph.waiting(),
            .working => ph.busy() and !ph.waiting(),
        };
    }
};

/// "idle", "done" (idle, a run finished that nobody has looked at),
/// "waiting_approval", "waiting_answer", or "working".
fn stateName(c: *const protocol.Chat) []const u8 {
    return switch (c.run.phase) {
        .idle => if (c.unread) "done" else "idle",
        .waiting_approval => "waiting_approval",
        .waiting_answer => "waiting_answer",
        else => "working",
    };
}

/// The text of the chat's last answer (its last agent message).
fn lastAnswer(c: *const protocol.Chat) []const u8 {
    var k = c.messages.items.len;
    while (k > 0) {
        k -= 1;
        switch (c.messages.items[k]) {
            .agent => |t| if (t.len > 0) return t,
            .user => return "",
            else => {},
        }
    }
    return "";
}

/// A chat's state, as a line or as JSON (with its last answer when loaded).
fn printStatus(gpa: std.mem.Allocator, c: *const protocol.Chat) void {
    _ = gpa;
    if (json_mode) {
        print("{f}\n", .{std.json.fmt(.{
            .chat = c.id,
            .name = c.name,
            .title = c.title,
            .state = stateName(c),
            .label = c.run.label,
            .cost = c.totalCost(),
            .answer = if (c.loaded) lastAnswer(c) else "",
        }, .{})});
    } else {
        print("chat {d}{s}{s}: {s}{s}{s}\n", .{ c.id, if (c.name.len > 0) " @" else "", c.name, stateName(c), if (c.run.label.len > 0 and c.run.phase != .idle) " - " else "", if (c.run.phase != .idle) c.run.label else "" });
    }
}

fn printListJson(s: *Session, gpa: std.mem.Allocator) !void {
    const C = struct { id: u32, name: []const u8, title: []const u8, parent: u32, kind: []const u8, state: []const u8, label: []const u8, cost: f64, turns: u32, tasks_running: usize };
    const W = struct { id: u32, name: []const u8, folder: []const u8, master: bool, chats: []const C };
    var wss: std.ArrayList(W) = .empty;
    for (s.st.workspaces.items) |w| {
        var cs: std.ArrayList(C) = .empty;
        for (w.chats.items) |c| try cs.append(gpa, .{ .id = c.id, .name = c.name, .title = c.title, .parent = c.parent, .kind = @tagName(c.kind), .state = stateName(c), .label = if (c.run.phase != .idle) c.run.label else "", .cost = c.totalCost(), .turns = c.turns, .tasks_running = c.runningTasks() });
        try wss.append(gpa, .{ .id = w.id, .name = w.name, .folder = w.root, .master = w.master, .chats = cs.items });
    }
    print("{f}\n", .{std.json.fmt(.{ .workspaces = wss.items }, .{})});
}

/// --timeout: the process ends with exit code 2 after `seconds`.
fn exitAfter(io: Io, seconds: u32) void {
    io.sleep(.fromSeconds(seconds), .awake) catch {};
    print("{s}\n", .{if (json_mode) "{\"timeout\":true}" else "(timed out)"});
    std.process.exit(2);
}

const usage =
    \\usage: agentctl [--server URL] [--token TOKEN] COMMAND
    \\
    \\  list                          workspaces and chats, with what runs
    \\  tail                          print the events as they happen
    \\  create-workspace NAME [FOLDER] (and its first chat; the tools work in FOLDER)
    \\  create-workspace --master NAME [FOLDER]  the master agent's workspace (sees every workspace)
    \\  set-folder ID FOLDER          the folder of a workspace ("" for none)
    \\  mcp-add NAME COMMAND...       a real MCP server (stdio), e.g. mcp-add everything npx -y @modelcontextprotocol/server-everything
    \\  mcp-add NAME URL [HEADER...]  one over Streamable HTTP, e.g. mcp-add docs https://example.com/mcp "Authorization: Bearer T"
    \\  mcp-add NAME --env VAR[=FROM]... COMMAND...|URL...  the server gets VAR (the value of FROM) from the agent server's
    \\                                environment, and no command, hook or Python the agent runs sees VAR or FROM; only the
    \\                                names are kept. In a header, ${VAR} is its value: mcp-add gh --env GH_PAT URL "Authorization: Bearer ${GH_PAT}"
    \\  mcp-secret NAME               keeps the value of an MCP variable in the server's secret store (encrypted), from
    \\                                AGENT_MCP_SECRET or read from the input; it wins over the server's environment
    \\  mcp-secret --remove NAME      forgets it
    \\  mcp-remove INDEX              (the index shown by list)
    \\  mcp-exposure INDEX auto|always|on_demand   when its tools reach the model
    \\  rename-workspace ID NAME
    \\  delete-workspace ID           with its chats
    \\  new-chat WORKSPACE_ID
    \\  rename-chat ID TITLE
    \\  delete-chat ID
    \\  prompt [--model M] [--image FILE]... CHAT_ID TEXT...  send a prompt (images: PNG, JPEG, GIF), print the answer as it streams
    \\                                (M: claude-opus-5-5 by default, or mock-large, claude-sonnet-5-5...)
    \\  master-triggers WS [--waiting] [--errors] [--cost DOLLARS] [--every MINUTES] [--stalled MINUTES]
    \\                                when the master agent (workspace WS) is prompted by itself (none: off)
    \\  ssh-add NAME USER@HOST[:PORT] --password | --key FILE [--passphrase] [--about TEXT] [--folder DIR] [--python PATH]
    \\        [--via HOST] [--forward-agent]  through another host (a bastion); the server's ssh-agent usable there
    \\  fts-add NAME HOST:PORT [--about TEXT] [--folder DIR] [--python PATH]  a Windows machine running fts.exe (its token: AGENT_SSH_SECRET, or asked)
    \\                                a host for the agents' ssh tool; the password or passphrase
    \\                                comes from AGENT_SSH_SECRET, or is read from the input
    \\  ssh-remove NAME
    \\  ssh-test NAME                 log in and run a harmless command
    \\  models                        the server's models (built-in and models.json), and what it could not use
    \\  models reload                 reads models.json again (no restart; a model keeps its place)
    \\  output CHAT_ID OUTPUT_ID [START]  a command's whole output as the server saved it (the id is in its note)
    \\  unattended MINUTES [deny|stop]  a chat that waits for the user that long with no app connected: its
    \\                                call is denied and questions skipped (deny, the agent goes on), or it stops
    \\  unattended off                it waits for the user (the default)
    \\  models test NAME [EFFORT]     two small requests: a tool call, its result back (spends a few tokens)
    \\  stop CHAT_ID
    \\  name CHAT_ID NAME|-          a short name for the chat (a-z 0-9 _ -, unique; -: none); any CHAT_ID may be a name
    \\  wait CHAT_ID [--until settled|idle|waiting|working] [--timeout SECONDS]
    \\                                until the chat is there (default settled: idle, or waiting for the user);
    \\                                prints its state (done: idle with a finished run nobody has looked at); exit 2 on timeout
    \\  read CHAT_ID [--last N] [--answer]  its last N messages (10), or only its last answer
    \\  run CHAT_ID COMMAND...        a background task of the chat, started by you (in its folder; the agent
    \\                                can read it, wait for it and type into it; its end prompts no one)
    \\  type CHAT_ID TASK [--eof] TEXT...  a line to the task's input (--eof: then close it)
    \\
    \\  --json before the command: list, wait, read, new-chat and prompt print JSON (prompt then prints
    \\  only its end: state, cost, answer). prompt also takes --no-wait (send, do not follow) and
    \\  --timeout SECONDS; new-chat takes --name NAME.
    \\  worktree CHAT_ID create|status|diff|update|merge|discard|bring|pr
    \\                                the chat's own git worktree (create: before it runs tools)
    \\  perm-mode ask_writes|ask_all|auto_all   the server's default: when tool calls need an approval
    \\  perm-mode --chat ID ask_writes|ask_all|auto_all|default   that chat's own (its subagents' too)
    \\  approve CHAT_ID [allow|always|deny] [TEXT...]  the tool call waiting in the chat
    \\  answer CHAT_ID skip|ANSWER...  the questions waiting in the chat: one answer per
    \\                                question (an option's number from 1, or text)
    \\  memory [list] [WORKSPACE_ID]  the agents' notes: about the user, and the workspace's project
    \\  memory show [--ws ID] user|project NAME          a note's file
    \\  memory add [--ws ID] user|project NAME "the fact" ["why"]   save one (as the user)
    \\  memory rm [--ws ID] user|project NAME
    \\  memory on|off                 notes across chats for every agent of the server
    \\  memory dream off|observe|propose [--hours H] [--chats N] [--cost DOLLARS]
    \\                                memory dreams: the server starts one in a workspace by itself, H hours (24)
    \\                                after the last and N (5) new chats later: it goes over the notes, the chats, the
    \\                                other workspaces' notes and the open items; observe: it only writes its diary
    \\                                (in the notes' dreams/ folder); propose: each change and each task it proposes
    \\                                waits for you (allowing a task starts a new chat on it)
    \\  memory dream now [--ws ID] [--observe|--propose]  one now, in a new chat
    \\  memory dream                  the setting, and each workspace's last dream
    \\  memory projects               the folders that have project notes, with their keys
    \\  memory rekey [--ws ID] OLD_FOLDER|KEY  the notes of a folder that moved go to the workspace's folder
    \\  memory review [--model M] [--ws ID] [WHAT...]  a new chat checks the notes against the chats and files
    \\                                (as /memory review); each change it makes waits: agentctl approve CHAT
    \\                                (--ws: the workspace of a project note; default: the first with a folder)
    \\  inbox [list] [WS|global|all] [--all] [--json]   workspace/global inbox items (read receipts, state)
    \\  inbox send [WS|global] SUBJECT [BODY...] [--priority low|normal|high] [--kind note|task] [--start] [--no-worktree]
    \\  inbox read ID                 read an inbox item (marks read if unread)
    \\  inbox start ID [--model M] [--no-worktree]   start a chat in the target workspace for this item
    \\  inbox done ID [OUTCOME...]    mark done (rolls up outcome if cross-workspace / goal-linked)
    \\  inbox move ID WS|global       reroute an inbox item to another workspace (marked unread there)
    \\  inbox dismiss ID [REASON...]  dismiss an inbox item
    \\  inbox mode WS off|observe|ask|auto [--cost DOLLARS]   per-workspace opt-in auto-pickup policy
    \\  goal [list] [--all] [--json]  long-term Goals / Visions above workspaces
    \\  goal create TITLE [--summary S] [--brief B] [--group G] [--auto-review]
    \\  goal show ID                  goal details, tasks, and Markdown brief
    \\  goal task-add GOAL_ID TITLE [--ws WS] [--detail D] [--dispatch] [--start] [--no-worktree]
    \\  goal task-dispatch GOAL_ID TASK_ID [--ws WS] [--start] [--no-worktree]
    \\  goal task-status GOAL_ID TASK_ID proposed|ready|in_progress|blocked|done|dropped [OUTCOME...]
    \\  goal status GOAL_ID active|paused|done|archived
    \\  capture [--title T] [--model M] [--group G] NOTES...   start a Meeting / Quick-Capture triage chat in HQ
    \\  workspace-meta WS [--group G] [--archive|--unarchive] [--exit-dream]   isolation group / archive
    \\  group-policy GROUP [--allow LIST] [--bridge LIST]      per-group provider allowlist & bridges (comma-separated)
    \\  move-chat CHAT TO_WS [--note NAME]... [--inbox ID]...  move an idle chat (+ notes/inbox) to another workspace
    \\  spinoff FROM_WS [--chat ID] [--to WS | --new NAME [--root DIR]] [--handoff TEXT] [--note NAME]... [--inbox ID]...
    \\  memory-move FROM_WS user|project TO_SCOPE [TO_WS] NAME...   batch move/promote/demote memory notes
    \\  toolbox list [WS] [--json]    personal & workspace managed scripts
    \\  toolbox register WS NAME RUNTIME ENTRY DESCRIPTION [--script FILE] [--risk read|write|exec|network] [--global]
    \\  toolbox run [WS] NAME [ARGS_JSON]   run a Toolbox tool directly (zero LLM tokens)
    \\  toolbox promote WS NAME       promote a workspace tool to the global Toolbox
    \\  toolbox export-skill [WS] NAME      export a Toolbox tool as an Agent Skill (SKILL.md + scripts/)
    \\  routine list [--json] | set NAME [--id ID] [--kind briefing|weekly_rollup|stale_check|custom] [--mode off|observe|active] [--hours H] [--hour 0-23] [--weekday 0-6] [--group G] [--cost D] [--prompt TEXT] | run ID | rm ID
    \\  alert show | set [--enable|--disable] [--webhook URL] [--telegram-chat ID] | secret KEY [VAL] | test [MSG]
    \\  teams show | set [--enable|--disable] [--tenant T] [--client-id ID] [--self-chat ID] [--groups CSV] [--remote-approve|--no-remote-approve] [--workflow URL] [--map TEAM:CH:WS] | auth [--channels] | poll | test [MSG]
    \\  entrance [--new] [--group G]        open or create an Entrance lobby chat in HQ
    \\  templates list [WS] | save SLUG TITLE BODY [--desc D] [--group G] [--pinned] [--workspace WS] | rm SLUG [--workspace WS]
    \\  search [QUERY...] [--limit N]       global search across workspaces, chats, Goals, Inbox, FollowUps, Toolbox, Templates, Memory
    \\  reminder list [--json] | add TITLE [--kind reminder|waiting_on|promised] [--person P] [--in MIN] [--group G] | done ID | snooze ID [MIN] | rm ID
    \\  budget show [--json] | set [--fast MODEL] [--strong MODEL] [--daily USD] [--monthly USD]
    \\
    \\In a command or Python cell the agent runs (AGENT_MCP_URL and AGENT_MCP_TOKEN set; no server connection):
    \\  mcp-tools [WORDS...]          the MCP tools a script can call (name, read-only, description)
    \\  mcp-tools --json [WORDS...]   the same, with their input schemas, as JSON
    \\  mcp-call [--json] TOOL [ARGS] call one (TOOL: server__tool; ARGS: a JSON object, "-": read from the input)
    \\                                prints its structured content as JSON, else its text (--json: the whole MCP result);
    \\                                exit code 1 when it fails (the error on stderr)
    \\
;

var out_buf: [8192]u8 = undefined;
var out: Io.File.Writer = undefined;

fn print(comptime f: []const u8, args: anytype) void {
    // the reader went away (e.g. `| head`): nothing more to say
    out.interface.print(f, args) catch std.process.exit(0);
    out.interface.flush() catch std.process.exit(0);
}

const Session = struct {
    gpa: std.mem.Allocator,
    client: *ws.Client,
    hello: protocol.Hello,
    st: protocol.State,
    next_id: u32 = 1,
    /// The state as the server has it, without the chats' messages (true
    /// once `structure` came); the chats opened since have theirs.
    have_structure: bool = false,

    fn next(s: *Session) !protocol.ServerMsg {
        const line = try s.client.conn.readMessage(s.gpa);
        return protocol.decode(protocol.ServerMsg, s.gpa, line);
    }

    fn send(s: *Session, cmd: protocol.Command) !u32 {
        const id = s.next_id;
        s.next_id += 1;
        try s.client.conn.writeText(try protocol.encode(s.gpa, protocol.Request{ .id = id, .cmd = cmd }));
        return id;
    }

    /// Sends and waits for the reply (what comes on the way is taken in).
    fn request(s: *Session, cmd: protocol.Command) !protocol.Reply {
        const id = try s.send(cmd);
        while (true) {
            const msg = try s.next();
            if (msg == .reply and msg.reply.id == id) return msg.reply;
            try s.take(msg);
        }
    }

    /// An event, the structure, or a chat's messages: into the state.
    fn take(s: *Session, msg: protocol.ServerMsg) !void {
        switch (msg) {
            .event => |x| try s.st.apply(x.seq, x.ev),
            .live => |ev| try s.st.applyLive(ev),
            .structure => |x| {
                for (x.events) |ev| try s.st.apply(x.seq, ev);
                s.st.seq = x.seq;
                s.have_structure = true;
            },
            .chat => |x| {
                // (decoded in the session's arena: a copy for the chat's own)
                const arena = try protocol.State.newChatArena();
                const own = try protocol.decode([]const protocol.types.Message, arena.allocator(), try protocol.encode(s.gpa, x.messages));
                try s.st.loadChat(x.chat, arena, own, x.cleared_before);
            },
            // (its own copy: the message's memory is the session's)
            .models => |x| protocol.types.models = x.models,
            .reply, .hello, .memory_changed => {},
        }
    }

    /// The state without the chats' messages, as the app loads it: the
    /// server's memory does not hold the whole log for us.
    fn load(s: *Session) !void {
        if (s.have_structure) return;
        _ = try s.request(.{ .subscribe = .{ .all = false } });
        while (!s.have_structure) try s.take(try s.next());
    }

    fn chatRef(s: *Session, text: []const u8) !u32 {
        return chatRefOf(s, text);
    }

    /// `load`, and the messages of `chat` (its events follow).
    fn loadChat(s: *Session, chat: u32) !void {
        try s.load();
        if (s.st.chat(chat) == null) return error.UnknownChat;
        _ = try s.request(.{ .chat_open = .{ .chat = chat } });
        while (!s.st.chat(chat).?.loaded) try s.take(try s.next());
    }
};

/// --json: what a command prints is JSON (list, wait, read, prompt, new-chat).
var json_mode = false;

/// A chat: its id, or its name ("reviewer", "@reviewer").
fn chatRefOf(s: *Session, text: []const u8) !u32 {
    if (std.fmt.parseInt(u32, text, 10)) |id| return id else |_| {}
    try s.load();
    if (s.st.chatByName(text)) |c| return c.id;
    print("no chat named {s}\n", .{text});
    return error.UnknownChat;
}

fn num(text: []const u8) !u32 {
    return std.fmt.parseInt(u32, text, 10) catch {
        print("not a number: {s}\n", .{text});
        return error.BadArguments;
    };
}

fn check(rep: protocol.Reply) !void {
    if (rep.ok) {
        if (!json_mode) {
            if (rep.chat) |c| print("ok (chat {d})\n", .{c}) else print("ok\n", .{});
        }
    } else {
        print("refused: {s}\n", .{rep.err});
        return error.Refused;
    }
}

/// The workspace of a project note: `--ws ID`, or the first with a folder
/// (else the first). `a` loses the option.
fn memoryWorkspace(s: *Session, a: *[]const []const u8) !u32 {
    if (a.len >= 2 and std.mem.eql(u8, a.*[0], "--ws")) {
        const id = try num(a.*[1]);
        a.* = a.*[2..];
        return id;
    }
    var pick: ?u32 = null;
    for (s.st.workspaces.items) |w| {
        if (w.master) continue;
        if (w.root.len > 0) return w.id;
        if (pick == null) pick = w.id;
    }
    return pick orelse {
        print("no workspace\n", .{});
        return error.BadArguments;
    };
}

fn memoryCommand(s: *Session, gpa: std.mem.Allocator, args: []const []const u8) !void {
    const eq = std.mem.eql;
    var a = args;
    // review: --model M first (the default: the prompt's)
    var model_name: []const u8 = "claude-opus-5-5";
    if (a.len >= 3 and eq(u8, a[0], "review") and eq(u8, a[1], "--model")) {
        model_name = a[2];
        a = try std.mem.concat(gpa, []const u8, &.{ a[0..1], a[3..] });
    }
    if (a.len == 1 and (eq(u8, a[0], "on") or eq(u8, a[0], "off"))) {
        return check(try s.request(.{ .memory_set = .{ .on = eq(u8, a[0], "on") } }));
    }
    if (a.len >= 1 and eq(u8, a[0], "dream")) return dreamCommand(s, gpa, a[1..]);
    if (a.len == 1 and eq(u8, a[0], "projects")) {
        const rep = try s.request(.{ .memory_projects = .{} });
        if (!rep.ok) return check(rep);
        print("{s}", .{rep.output});
        return;
    }
    // (the workspaces, and whether memory is on)
    try s.load();
    if (a.len == 0 or eq(u8, a[0], "list") or (a.len == 1 and a[0].len > 0 and std.ascii.isDigit(a[0][0]))) {
        if (a.len > 0 and eq(u8, a[0], "list")) a = a[1..];
        const wsid = if (a.len > 0) try num(a[0]) else try memoryWorkspace(s, &a);
        const rep = try s.request(.{ .memory_list = .{ .workspace = wsid } });
        if (!rep.ok) return check(rep);
        const list = rep.memory orelse return;
        print("memory: {s}\n", .{if (s.st.memory_on) "on" else "off"});
        for ([_][]const u8{ "user", "project" }) |scope| {
            print("\n{s} ({s}):\n", .{ if (eq(u8, scope, "user")) "about the user, every project" else "this project", if (eq(u8, scope, "user")) list.user_dir else list.project_dir });
            var n: usize = 0;
            for (list.notes) |x| {
                if (!eq(u8, x.scope, scope)) continue;
                n += 1;
                print("  {s}  [{s}{s}{s}]\n    {s}\n", .{ x.name, if (x.updated.len > 0) x.updated else "no date", if (x.chat == 0) ", by the user" else "", if (x.has_body) ", more in its body" else "", x.description });
            }
            if (n == 0) print("  (none)\n", .{});
        }
        for (list.problems) |p| print("\nnot a note: {s}\n", .{p});
        return;
    }
    const sub = a[0];
    a = a[1..];
    const wsid = try memoryWorkspace(s, &a);
    // a new chat goes over the notes; its changes wait for an approval each
    if (eq(u8, sub, "review")) {
        const rep = try s.request(.{ .chat_create = .{ .workspace = wsid } });
        if (!rep.ok) return check(rep);
        const chat = rep.chat orelse return error.NoChat;
        const what = try std.mem.join(gpa, " ", a);
        const text = if (what.len > 0) try std.fmt.allocPrint(gpa, "/memory review {s}", .{what}) else "/memory review";
        print("chat {d}: {s}\n", .{ chat, text });
        try s.loadChat(chat);
        const model = protocol.types.modelIndex(model_name) orelse return error.BadArguments;
        try check(try s.request(.{ .prompt = .{ .chat = chat, .text = text, .model = model } }));
        try followChat(s, chat);
        print("(each change waits: agentctl approve {d} allow|deny, then follow it with agentctl prompt or the app)\n", .{chat});
        return;
    }
    if (eq(u8, sub, "show") and a.len == 2) {
        const rep = try s.request(.{ .memory_get = .{ .workspace = wsid, .scope = a[0], .name = a[1] } });
        if (!rep.ok) return check(rep);
        print("{s}", .{rep.output});
        return;
    }
    if (eq(u8, sub, "add") and (a.len == 3 or a.len == 4)) {
        return check(try s.request(.{ .memory_put = .{ .workspace = wsid, .scope = a[0], .name = a[1], .description = a[2], .body = if (a.len == 4) a[3] else "" } }));
    }
    if (eq(u8, sub, "rm") and a.len == 2) {
        return check(try s.request(.{ .memory_delete = .{ .workspace = wsid, .scope = a[0], .name = a[1] } }));
    }
    if (eq(u8, sub, "rekey") and a.len == 1) {
        const rep = try s.request(.{ .memory_rekey = .{ .workspace = wsid, .from = a[0] } });
        if (!rep.ok) return check(rep);
        print("{s}\n", .{rep.output});
        return;
    }
    print("{s}", .{usage});
    return error.BadArguments;
}

/// agentctl memory dream ...
fn dreamCommand(s: *Session, gpa: std.mem.Allocator, args: []const []const u8) !void {
    _ = gpa;
    const eq = std.mem.eql;
    var a = args;
    try s.load();
    if (a.len == 0) {
        const d = s.st.dream;
        print("memory dreams: {t}", .{d.mode});
        if (d.mode != .off) print(" (after {d} h and {d} new chats; at most ${d:.2} each)", .{ d.hours, d.chats, d.max_cost });
        print("\nmemory: {s}\n", .{if (s.st.memory_on) "on" else "off"});
        const rep = try s.request(.{ .memory_projects = .{ .dreams = true } });
        if (rep.ok) print("{s}", .{rep.output});
        return;
    }
    if (eq(u8, a[0], "now")) {
        a = a[1..];
        var observe: ?bool = null;
        var wsid: ?u32 = null;
        while (a.len > 0) {
            if (eq(u8, a[0], "--observe")) {
                observe = true;
                a = a[1..];
            } else if (eq(u8, a[0], "--propose")) {
                observe = false;
                a = a[1..];
            } else if (eq(u8, a[0], "--ws") and a.len >= 2) {
                wsid = try num(a[1]);
                a = a[2..];
            } else return error.BadArguments;
        }
        var none: []const []const u8 = &.{};
        const ws_id = wsid orelse try memoryWorkspace(s, &none);
        const rep = try s.request(.{ .memory_dream = .{ .workspace = ws_id, .observe = observe } });
        if (!rep.ok) return check(rep);
        const chat = rep.chat orelse return error.NoChat;
        print("chat {d}: a memory dream (agentctl wait {d}; its changes and tasks wait: agentctl approve {d} allow|deny)\n", .{ chat, chat, chat });
        return;
    }
    var d = s.st.dream;
    d.mode = std.meta.stringToEnum(protocol.types.DreamMode, a[0]) orelse return error.BadArguments;
    a = a[1..];
    while (a.len >= 2) : (a = a[2..]) {
        if (eq(u8, a[0], "--hours")) {
            d.hours = std.fmt.parseInt(u16, a[1], 10) catch return error.BadArguments;
        } else if (eq(u8, a[0], "--chats")) {
            d.chats = std.fmt.parseInt(u16, a[1], 10) catch return error.BadArguments;
        } else if (eq(u8, a[0], "--cost")) {
            d.max_cost = std.fmt.parseFloat(f64, a[1]) catch return error.BadArguments;
        } else return error.BadArguments;
    }
    if (a.len != 0) return error.BadArguments;
    try check(try s.request(.{ .dream_set = d }));
}

fn eprint(io: Io, comptime f: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print(f, args) catch return;
    w.interface.flush() catch {};
}

/// mcp-call and mcp-tools (script_bridge.zig): the exit code.
fn bridgeCommand(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, cmd: []const u8, args: []const []const u8) !u8 {
    const url = env.get("AGENT_MCP_URL") orelse "";
    const token = env.get("AGENT_MCP_TOKEN") orelse "";
    if (url.len == 0 or token.len == 0) {
        eprint(io, "agentctl {s}: no MCP bridge here (AGENT_MCP_URL is not set): it works in the commands and Python cells the agent runs on this machine\n", .{cmd});
        return 2;
    }
    var a = args;
    var json_out = false;
    if (a.len > 0 and std.mem.eql(u8, a[0], "--json")) {
        json_out = true;
        a = a[1..];
    }
    const is_call = std.mem.eql(u8, cmd, "mcp-call");
    var body: std.ArrayList(u8) = .empty;
    if (is_call) {
        if (a.len < 1 or a.len > 2) {
            eprint(io, "usage: agentctl mcp-call [--json] TOOL ['{{\"arg\": 1}}' | -]\n", .{});
            return 2;
        }
        var arg_text: []const u8 = if (a.len == 2) a[1] else "{}";
        if (std.mem.eql(u8, arg_text, "-")) {
            var in_buf: [4096]u8 = undefined;
            var in = Io.File.stdin().readerStreaming(io, &in_buf);
            arg_text = try in.interface.allocRemaining(gpa, .limited(4 << 20));
        }
        const trimmed = std.mem.trim(u8, arg_text, " \t\r\n");
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, gpa, if (trimmed.len == 0) "{}" else trimmed, .{}) catch {
            eprint(io, "agentctl mcp-call: the arguments are not JSON: {s}\n", .{arg_text});
            return 2;
        };
        if (parsed != .object) {
            eprint(io, "agentctl mcp-call: the arguments must be a JSON object\n", .{});
            return 2;
        }
        try body.print(gpa, "{{\"tool\":{f},\"arguments\":{f}}}", .{ std.json.fmt(a[0], .{}), std.json.fmt(parsed, .{}) });
    } else {
        const query = try std.mem.join(gpa, " ", a);
        try body.print(gpa, "{{\"query\":{f}}}", .{std.json.fmt(query, .{})});
    }
    const reply = try script_bridge.post(gpa, io, url, if (is_call) "/call" else "/tools", token, body.items);
    const value = std.json.parseFromSliceLeaky(std.json.Value, gpa, reply, .{}) catch {
        eprint(io, "agentctl {s}: the bridge's answer is not JSON: {s}\n", .{ cmd, reply[0..@min(reply.len, 300)] });
        return 1;
    };
    if (value != .object) return 1;
    const ok = if (value.object.get("ok")) |v| v == .bool and v.bool else false;
    if (!ok) {
        const e = value.object.get("error") orelse std.json.Value{ .string = "failed" };
        eprint(io, "agentctl {s}: {s}\n", .{ cmd, if (e == .string) e.string else "failed" });
        return 1;
    }
    if (!is_call) {
        const list = value.object.get("tools") orelse return 1;
        if (json_out) {
            print("{f}\n", .{std.json.fmt(list, .{})});
            return 0;
        }
        if (list != .array) return 1;
        for (list.array.items) |t| {
            if (t != .object) continue;
            const name = t.object.get("name") orelse continue;
            const desc = t.object.get("description") orelse std.json.Value{ .string = "" };
            const ro = if (t.object.get("read_only")) |v| v == .bool and v.bool else false;
            const d = if (desc == .string) desc.string else "";
            const nl = std.mem.indexOfScalar(u8, d, '\n') orelse d.len;
            print("{s}{s}  {s}\n", .{ if (name == .string) name.string else "?", if (ro) " (read-only)" else "", d[0..@min(nl, 160)] });
        }
        if (list.array.items.len == 0) print("(no MCP tools {s})\n", .{if (a.len > 0) "match" else "run here"});
        return 0;
    }
    const result = value.object.get("result") orelse return 1;
    if (json_out) {
        print("{f}\n", .{std.json.fmt(result, .{})});
        return 0;
    }
    if (result != .object) return 1;
    const is_error = if (result.object.get("isError")) |v| v == .bool and v.bool else false;
    var text: std.ArrayList(u8) = .empty;
    if (result.object.get("content")) |content| if (content == .array) for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = part.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (text.items.len > 0) try text.append(gpa, '\n');
        if (std.mem.eql(u8, kind.string, "text")) {
            if (part.object.get("text")) |t| if (t == .string) try text.appendSlice(gpa, t.string);
        } else {
            try text.print(gpa, "[{s} content: use --json]", .{kind.string});
        }
    };
    if (is_error) {
        eprint(io, "agentctl mcp-call: the tool failed: {s}\n", .{text.items});
        return 1;
    }
    if (result.object.get("structuredContent")) |sc| if (sc != .null) {
        print("{f}\n", .{std.json.fmt(sc, .{})});
        return 0;
    };
    print("{s}\n", .{text.items});
    return 0;
}

/// Prints what the chat's agent does until it is idle, or waits for the user.
fn followChat(s: *Session, chat: u32) !void {
    while (true) {
        const msg = try s.next();
        const x = switch (msg) {
            .event => |x| x,
            else => {
                try s.take(msg);
                continue;
            },
        };
        try s.st.apply(x.seq, x.ev);
        if (x.ev.chatId() != chat) continue;
        if (json_mode) {
            if (x.ev == .run_status and (x.ev.run_status.status.phase == .idle or x.ev.run_status.status.phase.waiting())) return;
            continue;
        }
        switch (x.ev) {
            .text_delta => |d| print("{s}", .{d.text}),
            .message_added => |m| switch (m.msg) {
                .agent => print("\n", .{}),
                .notice => |n| print("\n  ! {s}\n", .{n}),
                .turn => |t| switch (t.cost_kind) {
                    .prices => print("\n  · turn {d}: {d} tokens, ${d:.4}\n", .{ t.index, t.usage.total(), t.cost }),
                    .reported => print("\n  · turn {d}: {d} tokens, ${d:.6} (reported)\n", .{ t.index, t.usage.total(), t.cost }),
                    .unknown => print("\n  · turn {d}: {d} tokens, cost unknown (no price)\n", .{ t.index, t.usage.total() }),
                },
                else => {},
            },
            .tool_updated => |t| if (t.tool.status != .running) {
                print("  [{s}] {s} {s}\n", .{ @tagName(t.tool.status), t.tool.name, t.tool.input });
                // the first lines of what it returned
                var lines = std.mem.splitScalar(u8, t.tool.output, '\n');
                var n: usize = 0;
                while (lines.next()) |l| : (n += 1) {
                    if (n == 8) {
                        print("      ...\n", .{});
                        break;
                    }
                    print("      {s}\n", .{l});
                }
            },
            .run_status => |r| switch (r.status.phase) {
                .idle => {
                    print("\n(done)\n", .{});
                    return;
                },
                .waiting_approval, .waiting_answer => {
                    print("\n({s}: answer it in Agent Studio)\n", .{r.status.label});
                    return;
                },
                else => {},
            },
            else => {},
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    out = Io.File.stdout().writerStreaming(io, &out_buf);
    const args = try init.minimal.args.toSlice(gpa);

    var server: []const u8 = init.environ_map.get("AGENT_SERVER") orelse "ws://127.0.0.1:8787";
    var token: []const u8 = init.environ_map.get("AGENT_TOKEN") orelse "";
    var i: usize = 1;
    while (i < args.len and std.mem.startsWith(u8, args[i], "--")) {
        if (std.mem.eql(u8, args[i], "--json")) {
            json_mode = true;
            i += 1;
            continue;
        }
        if (i + 1 >= args.len) break;
        if (std.mem.eql(u8, args[i], "--server")) server = args[i + 1] else if (std.mem.eql(u8, args[i], "--token")) token = args[i + 1] else break;
        i += 2;
    }
    const rest = args[i..];
    if (rest.len == 0 or std.mem.eql(u8, rest[0], "--help") or std.mem.eql(u8, rest[0], "help")) {
        print("{s}", .{usage});
        return;
    }
    const cmd = rest[0];
    const a = rest[1..];

    // a script's MCP calls: to the worker's bridge, not the server
    if (std.mem.eql(u8, cmd, "mcp-call") or std.mem.eql(u8, cmd, "mcp-tools")) {
        const code = bridgeCommand(gpa, io, init.environ_map, cmd, a) catch |err| blk: {
            eprint(io, "agentctl {s}: {t}\n", .{ cmd, err });
            break :blk 1;
        };
        out.interface.flush() catch {};
        std.process.exit(code);
    }

    const client = ws.Client.connect(gpa, io, try ws.Url.parse(server), token) catch |err| {
        print("cannot connect to {s}: {t}\n", .{ server, err });
        return err;
    };
    defer client.close(gpa);
    var s: Session = .{ .gpa = gpa, .client = client, .hello = undefined, .st = .init(gpa) };
    s.hello = switch (try s.next()) {
        .hello => |h| h,
        else => return error.NoHello,
    };
    // the server's models (names to indexes)
    if (s.hello.models.len > 0) protocol.types.models = s.hello.models;

    const eq = std.mem.eql;
    if (eq(u8, cmd, "list") and json_mode) {
        try s.load();
        try printListJson(&s, gpa);
    } else if (eq(u8, cmd, "list")) {
        try s.load();
        print("server {s} · log {s} · {d} events\n", .{ s.hello.server, s.hello.log_id, s.hello.seq });
        print("\nMCP servers:\n", .{});
        for (s.st.mcp, 0..) |m, k| {
            print("  {d}. {s} ({s}{s}) {d} tools{s}{s}\n", .{ k, m.name, m.transport, if (m.enabled) "" else ", disabled", m.tools.len, if (m.status.len > 0) " · " else "", m.status });
            if (m.env.len > 0) {
                print("      its own variables:", .{});
                for (m.env) |e| {
                    const from = protocol.types.envEntry(e).from;
                    const stored = for (s.st.mcp_secrets) |n| {
                        if (std.mem.eql(u8, n, from)) break true;
                    } else false;
                    print(" {s}{s}", .{ e, if (stored) " (stored)" else "" });
                }
                print("\n", .{});
            }
        }
        if (s.st.ssh_hosts.len > 0) print("\nSSH hosts:\n", .{});
        for (s.st.ssh_hosts) |h| {
            if (h.kind == .fts) {
                print("  {s}  fts {s}:{d}{s}{s}  token{s}{s}{s}\n", .{ h.name, h.host, h.port, if (h.folder.len > 0) " in " else "", h.folder, if (h.python.len > 0) "  python " else "", h.python, if (!h.has_secret) "  (no token stored)" else "" });
                continue;
            }
            print("  {s}  {s}@{s}:{d}{s}{s}  {s}{s}{s}{s}{s}{s}\n", .{ h.name, h.user, h.host, h.port, if (h.folder.len > 0) " in " else "", h.folder, h.auth.label(), if (h.key_path.len > 0) " " else "", h.key_path, if (h.python.len > 0) "  python " else "", h.python, if (h.auth.needsSecret() and !h.has_secret) "  (no secret stored)" else "" });
            if (h.via.len > 0 or h.forward_agent) print("      {s}{s}{s}\n", .{ if (h.via.len > 0) "via " else "", h.via, if (h.forward_agent) "  agent forwarded" else "" });
        }
        for (s.st.workspaces.items) |w| {
            const folder: []const u8 = if (w.root.len > 0) w.root else "(no folder)";
            print("\n[{d}] {s}  ·  {s}  ·  worker {t}{s}{s}\n", .{ w.id, w.name, folder, w.worker, if (w.worker_detail.len > 0) ": " else "", w.worker_detail });
            for (w.chats.items) |c| {
                const state: []const u8 = if (c.run.phase == .idle) "" else c.run.label;
                print("    {d: >4}  {s}{s}{s}{s}  ({d} turns, ${d:.4}{s})  {s}{s}\n", .{ c.id, if (c.name.len > 0) "@" else "", c.name, if (c.name.len > 0) "  " else "", c.title, c.turns, c.totalCost(), if (c.cost_unknown) " + unknown" else "", state, if (c.unread and c.run.phase == .idle) "(done, not seen)" else "" });
            }
        }
    } else if (eq(u8, cmd, "fts-add")) {
        if (a.len < 2) return error.BadArguments;
        var host: protocol.types.SshHost = .{ .name = a[0], .kind = .fts, .host = a[1], .port = 0, .user = "", .auth = .password };
        const c = std.mem.lastIndexOfScalar(u8, a[1], ':') orelse return error.BadArguments;
        host.port = std.fmt.parseInt(u16, a[1][c + 1 ..], 10) catch return error.BadArguments;
        host.host = a[1][0..c];
        var k: usize = 2;
        while (k + 1 < a.len) : (k += 2) {
            if (eq(u8, a[k], "--about")) {
                host.description = a[k + 1];
            } else if (eq(u8, a[k], "--folder")) {
                host.folder = a[k + 1];
            } else if (eq(u8, a[k], "--python")) {
                host.python = a[k + 1];
            } else return error.BadArguments;
        }
        if (k != a.len) return error.BadArguments;
        const secret = init.environ_map.get("AGENT_SSH_SECRET") orelse blk: {
            print("Token: ", .{});
            out.interface.flush() catch {};
            var in_buf: [1024]u8 = undefined;
            var in = Io.File.stdin().readerStreaming(io, &in_buf);
            const line = in.interface.takeDelimiterExclusive('\n') catch "";
            break :blk try gpa.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
        };
        try check(try s.request(.{ .ssh_host_set = .{ .host = host, .secret = secret } }));
    } else if (eq(u8, cmd, "ssh-add")) {
        if (a.len < 2) return error.BadArguments;
        var host: protocol.types.SshHost = .{ .name = a[0], .host = "", .user = "" };
        const at = std.mem.lastIndexOfScalar(u8, a[1], '@') orelse return error.BadArguments;
        host.user = a[1][0..at];
        host.host = a[1][at + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, host.host, ':')) |c| {
            host.port = std.fmt.parseInt(u16, host.host[c + 1 ..], 10) catch return error.BadArguments;
            host.host = host.host[0..c];
        }
        var k: usize = 2;
        var password = false;
        var passphrase = false;
        while (k < a.len) : (k += 1) {
            if (eq(u8, a[k], "--password")) {
                password = true;
            } else if (eq(u8, a[k], "--passphrase")) {
                passphrase = true;
            } else if (eq(u8, a[k], "--key") and k + 1 < a.len) {
                k += 1;
                host.key_path = a[k];
            } else if (eq(u8, a[k], "--about") and k + 1 < a.len) {
                k += 1;
                host.description = a[k];
            } else if (eq(u8, a[k], "--folder") and k + 1 < a.len) {
                k += 1;
                host.folder = a[k];
            } else if (eq(u8, a[k], "--python") and k + 1 < a.len) {
                k += 1;
                host.python = a[k];
            } else if (eq(u8, a[k], "--via") and k + 1 < a.len) {
                k += 1;
                host.via = a[k];
            } else if (eq(u8, a[k], "--forward-agent")) {
                host.forward_agent = true;
            } else return error.BadArguments;
        }
        host.auth = if (password) .password else if (passphrase) .key_passphrase else .key;
        if (host.auth != .password and host.key_path.len == 0) return error.BadArguments;
        var secret: ?[]const u8 = null;
        if (host.auth.needsSecret()) {
            secret = init.environ_map.get("AGENT_SSH_SECRET") orelse blk: {
                print("{s}: ", .{if (password) "Password" else "Passphrase"});
                out.interface.flush() catch {};
                var in_buf: [1024]u8 = undefined;
                var in = Io.File.stdin().readerStreaming(io, &in_buf);
                const line = in.interface.takeDelimiterExclusive('\n') catch "";
                break :blk try gpa.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
            };
        }
        try check(try s.request(.{ .ssh_host_set = .{ .host = host, .secret = secret } }));
    } else if (eq(u8, cmd, "ssh-remove")) {
        if (a.len != 1) return error.BadArguments;
        try check(try s.request(.{ .ssh_host_remove = .{ .name = a[0] } }));
    } else if (eq(u8, cmd, "output") and (a.len == 2 or a.len == 3)) {
        // a command's whole output, as the server saved it (its note names the id)
        const start: u64 = if (a.len == 3) std.fmt.parseInt(u64, a[2], 10) catch return error.BadArguments else 0;
        const rep = try s.request(.{ .output_read = .{ .chat = try s.chatRef(a[0]), .id = a[1], .start = start } });
        if (!rep.ok) return check(rep);
        print("{s}", .{rep.output});
        if (rep.total > rep.first + rep.output.len) print("\n[bytes {d}-{d} of {d}: agentctl output {s} {s} {d} for more]\n", .{ rep.first, rep.first + rep.output.len, rep.total, a[0], a[1], rep.first + rep.output.len });
    } else if (eq(u8, cmd, "unattended") and (a.len == 1 or a.len == 2)) {
        const minutes: u32 = if (eq(u8, a[0], "off")) 0 else try num(a[0]);
        const action: protocol.types.UnattendedAction = if (a.len == 2) std.meta.stringToEnum(protocol.types.UnattendedAction, a[1]) orelse return error.BadArguments else .deny;
        try check(try s.request(.{ .unattended_set = .{ .minutes = minutes, .action = action } }));
    } else if (eq(u8, cmd, "models") and a.len == 1 and eq(u8, a[0], "reload")) {
        const rep = try s.request(.{ .models_reload = .{} });
        if (rep.output.len > 0) print("{s}\n", .{rep.output});
        try check(rep);
    } else if (eq(u8, cmd, "models") and a.len == 0) {
        print("{s: <28} {s: <10} {s: <14} {s: <36} {s: >8}  {s}\n", .{ "NAME", "API", "THROUGH", "MODEL ID", "CONTEXT", "$ PER M: IN / OUT / CACHE READ / CACHE WRITE" });
        for (s.hello.models) |m| {
            if (m.hidden or m.provider == .mock) continue;
            const prices = if (m.priced) try std.fmt.allocPrint(gpa, "{d} / {d} / {d} / {d}", .{ m.price_input, m.price_output, m.price_cache_read, m.price_cache_write }) else "no price";
            const cost = if (m.cost_reported) try std.fmt.allocPrint(gpa, "as the API reports (else {s})", .{prices}) else if (m.priced) prices else "no price: not counted";
            print("{s: <28} {s: <10} {s: <14} {s: <36} {d: >7}k  {s}\n", .{ m.name, @tagName(m.api), if (m.endpoint.len > 0) m.endpoint else @tagName(m.provider), if (m.api_model.len > 0) m.api_model else m.name, m.context / 1000, cost });
        }
        if (s.hello.model_errors.len > 0) print("\nNot used (models.json):\n{s}", .{s.hello.model_errors});
    } else if (eq(u8, cmd, "models") and (a.len == 2 or a.len == 3) and eq(u8, a[0], "test")) {
        const thinking: protocol.types.Thinking = if (a.len == 3) std.meta.stringToEnum(protocol.types.Thinking, a[2]) orelse {
            print("effort: off, low, medium, high, xhigh or max\n", .{});
            return error.BadArguments;
        } else .low;
        if (protocol.types.modelIndex(a[1]) == null) {
            print("unknown model: {s} (agentctl models lists them)\n", .{a[1]});
            return error.BadArguments;
        }
        const rep = try s.request(.{ .model_test = .{ .name = a[1], .thinking = thinking } });
        if (rep.output.len > 0) print("{s}", .{rep.output});
        if (!rep.ok) {
            if (rep.output.len == 0) print("refused: {s}\n", .{rep.err});
            return error.Failed;
        }
    } else if (eq(u8, cmd, "ssh-test")) {
        if (a.len != 1) return error.BadArguments;
        const rep = try s.request(.{ .ssh_host_test = .{ .name = a[0] } });
        if (rep.output.len > 0) print("{s}\n", .{rep.output});
        try check(rep);
    } else if (eq(u8, cmd, "tail")) {
        _ = try s.request(.{ .subscribe = .{ .since = s.hello.seq } });
        print("following log {s} from event {d} (Ctrl+C to stop)\n", .{ s.hello.log_id, s.hello.seq });
        while (true) switch (try s.next()) {
            .event => |x| {
                const json = try protocol.encode(gpa, x.ev);
                print("{d: >6}  {s}\n", .{ x.seq, json[0..@min(json.len, 160)] });
            },
            else => {},
        };
    } else if (eq(u8, cmd, "create-workspace") and a.len >= 2 and eq(u8, a[0], "--master")) {
        try check(try s.request(.{ .workspace_create = .{ .name = a[1], .root = if (a.len >= 3) a[2] else "", .master = true } }));
    } else if (eq(u8, cmd, "create-workspace") and (a.len == 1 or a.len == 2)) {
        try check(try s.request(.{ .workspace_create = .{ .name = a[0], .root = if (a.len == 2) a[1] else "" } }));
    } else if (eq(u8, cmd, "mcp-secret") and (a.len == 1 or (a.len == 2 and eq(u8, a[0], "--remove")))) {
        if (a.len == 2) return check(try s.request(.{ .mcp_secret_set = .{ .name = a[1], .value = "" } }));
        const value = init.environ_map.get("AGENT_MCP_SECRET") orelse blk: {
            print("Value of {s}: ", .{a[0]});
            out.interface.flush() catch {};
            var in_buf: [4096]u8 = undefined;
            var in = Io.File.stdin().readerStreaming(io, &in_buf);
            const line = in.interface.takeDelimiterExclusive('\n') catch "";
            break :blk try gpa.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
        };
        if (value.len == 0) {
            print("no value (to forget one: mcp-secret --remove NAME)\n", .{});
            return error.BadArguments;
        }
        try check(try s.request(.{ .mcp_secret_set = .{ .name = a[0], .value = value } }));
    } else if (eq(u8, cmd, "mcp-add") and a.len >= 2) {
        // --env NAME[=FROM]: a variable of the server's environment for it alone
        var env: std.ArrayList([]const u8) = .empty;
        var k: usize = 1;
        while (k + 1 < a.len and eq(u8, a[k], "--env")) : (k += 2) try env.append(gpa, a[k + 1]);
        if (k >= a.len) {
            print("{s}", .{usage});
            return error.BadArguments;
        }
        try check(try s.request(.{ .mcp_add = .{ .name = a[0], .command = a[k..], .env = env.items } }));
    } else if (eq(u8, cmd, "mcp-exposure") and a.len == 2) {
        const exposure = std.meta.stringToEnum(protocol.types.McpExposure, a[1]) orelse {
            print("auto, always or on_demand\n", .{});
            return error.BadArguments;
        };
        try check(try s.request(.{ .mcp_exposure = .{ .server = try num(a[0]), .exposure = exposure } }));
    } else if (eq(u8, cmd, "mcp-remove") and a.len == 1) {
        try check(try s.request(.{ .mcp_remove = .{ .server = try num(a[0]) } }));
    } else if (eq(u8, cmd, "set-folder") and a.len == 2) {
        try check(try s.request(.{ .workspace_configure = .{ .workspace = try num(a[0]), .root = a[1] } }));
    } else if (eq(u8, cmd, "rename-workspace") and a.len == 2) {
        try check(try s.request(.{ .workspace_rename = .{ .workspace = try num(a[0]), .name = a[1] } }));
    } else if (eq(u8, cmd, "delete-workspace") and a.len == 1) {
        try check(try s.request(.{ .workspace_delete = .{ .workspace = try num(a[0]) } }));
    } else if (eq(u8, cmd, "new-chat") and (a.len == 1 or (a.len == 3 and eq(u8, a[1], "--name")))) {
        const rep = try s.request(.{ .chat_create = .{ .workspace = try num(a[0]) } });
        if (rep.ok and a.len == 3) if (rep.chat) |id| {
            const named = try s.request(.{ .chat_name = .{ .chat = id, .name = a[2] } });
            if (!named.ok) {
                print("made chat {d}, but the name was refused: {s}\n", .{ id, named.err });
                return error.Refused;
            }
        };
        if (json_mode and rep.ok) print("{f}\n", .{std.json.fmt(.{ .chat = rep.chat orelse 0 }, .{})}) else try check(rep);
    } else if (eq(u8, cmd, "rename-chat") and a.len == 2) {
        try check(try s.request(.{ .chat_rename = .{ .chat = try s.chatRef(a[0]), .title = a[1] } }));
    } else if (eq(u8, cmd, "delete-chat") and a.len == 1) {
        try check(try s.request(.{ .chat_delete = .{ .chat = try s.chatRef(a[0]) } }));
    } else if (eq(u8, cmd, "master-triggers") and a.len >= 1) {
        var t: protocol.types.MasterTriggers = .{};
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            if (eq(u8, a[k], "--waiting")) t.waiting = true else if (eq(u8, a[k], "--errors")) t.errors = true else if (eq(u8, a[k], "--cost") and k + 1 < a.len) {
                k += 1;
                t.cost_over = std.fmt.parseFloat(f64, a[k]) catch return error.BadArguments;
            } else if (eq(u8, a[k], "--every") and k + 1 < a.len) {
                k += 1;
                t.every_minutes = try num(a[k]);
            } else if (eq(u8, a[k], "--stalled") and k + 1 < a.len) {
                k += 1;
                t.stalled_minutes = try num(a[k]);
            } else {
                print("{s}", .{usage});
                return error.BadArguments;
            }
        }
        try check(try s.request(.{ .master_triggers = .{ .workspace = try num(a[0]), .triggers = t } }));
    } else if (eq(u8, cmd, "memory")) {
        try memoryCommand(&s, gpa, a);
    } else if (eq(u8, cmd, "perm-mode") and a.len == 1) {
        const mode = std.meta.stringToEnum(protocol.types.PermMode, a[0]) orelse {
            print("modes: ask_writes, ask_all, auto_all\n", .{});
            return error.BadArguments;
        };
        try check(try s.request(.{ .perm_mode = .{ .mode = mode } }));
    } else if (eq(u8, cmd, "perm-mode") and a.len == 3 and eq(u8, a[0], "--chat")) {
        const chat = try s.chatRef(a[1]);
        if (eq(u8, a[2], "default")) {
            try check(try s.request(.{ .perm_mode = .{ .chat = chat, .mode = null } }));
        } else {
            const mode = std.meta.stringToEnum(protocol.types.PermMode, a[2]) orelse {
                print("modes: ask_writes, ask_all, auto_all, or default (the server's)\n", .{});
                return error.BadArguments;
            };
            try check(try s.request(.{ .perm_mode = .{ .chat = chat, .mode = mode } }));
        }
    } else if (eq(u8, cmd, "approve") and a.len >= 1) {
        const chat = try s.chatRef(a[0]);
        try s.loadChat(chat);
        const c = s.st.chat(chat) orelse return error.UnknownChat;
        const index = for (c.messages.items, 0..) |m, mi| {
            if (m == .tool and m.tool.approval == .pending) break mi;
        } else {
            print("no tool call waits for approval in chat {d}\n", .{chat});
            return error.NotWaiting;
        };
        const decision: protocol.types.Decision = if (a.len >= 2) std.meta.stringToEnum(protocol.types.Decision, a[1]) orelse return error.BadArguments else .allow;
        const feedback = if (a.len >= 3) try std.mem.join(gpa, " ", a[2..]) else "";
        print("{t}: {s} {s}\n", .{ decision, c.messages.items[index].tool.name, c.messages.items[index].tool.input });
        try check(try s.request(.{ .approve = .{ .chat = chat, .index = @intCast(index), .decision = decision, .feedback = feedback } }));
    } else if (eq(u8, cmd, "answer") and a.len >= 2) {
        const chat = try s.chatRef(a[0]);
        try s.loadChat(chat);
        const c = s.st.chat(chat) orelse return error.UnknownChat;
        const index = for (c.messages.items, 0..) |m, mi| {
            if (m == .ask and m.ask.state == .pending) break mi;
        } else {
            print("no questions wait in chat {d}\n", .{chat});
            return error.NotWaiting;
        };
        const ask = c.messages.items[index].ask;
        for (ask.questions, 0..) |q, k| {
            print("  {d}. {s}\n", .{ k + 1, q.text });
            for (q.options, 0..) |o, j| print("     {d}) {s}\n", .{ j + 1, o.label });
        }
        if (eq(u8, a[1], "skip")) {
            try check(try s.request(.{ .answer = .{ .chat = chat, .index = @intCast(index), .state = .skipped } }));
        } else {
            if (a.len - 1 != ask.questions.len) {
                print("{d} answers needed\n", .{ask.questions.len});
                return error.BadArguments;
            }
            const answers = try gpa.alloc(protocol.types.Answer, ask.questions.len);
            for (answers, a[1..], ask.questions) |*ans, text, q| {
                ans.* = .{};
                const pick = std.fmt.parseInt(u32, text, 10) catch 0;
                if (q.options.len > 0 and pick >= 1 and pick <= q.options.len) {
                    ans.selected = @as(u32, 1) << @intCast(pick - 1);
                } else if (q.options.len > 0) {
                    ans.other_selected = true;
                    ans.text = text;
                } else ans.text = text;
            }
            try check(try s.request(.{ .answer = .{ .chat = chat, .index = @intCast(index), .state = .answered, .answers = answers } }));
        }
    } else if (eq(u8, cmd, "plan") and a.len == 2) {
        try check(try s.request(.{ .plan_mode = .{ .chat = try s.chatRef(a[0]), .on = !eq(u8, a[1], "off") } }));
    } else if (eq(u8, cmd, "worktree") and a.len == 2) {
        const chat = try s.chatRef(a[0]);
        const rep = if (eq(u8, a[1], "create"))
            try s.request(.{ .worktree_create = .{ .chat = chat } })
        else blk: {
            const action: protocol.types.WorktreeAction = if (eq(u8, a[1], "status")) .refresh else std.meta.stringToEnum(protocol.types.WorktreeAction, a[1]) orelse return error.BadArguments;
            break :blk try s.request(.{ .worktree_action = .{ .chat = chat, .action = action } });
        };
        if (rep.output.len > 0) print("{s}\n", .{rep.output});
        if (eq(u8, a[1], "status")) if (s.st.chat(chat)) |c| if (c.worktree) |wt| {
            print("{s} ({t}) in {s}: {d} ahead, {d} behind {s}, {d} not committed\n", .{ wt.branch, wt.state, wt.folder, wt.ahead, wt.behind, wt.base, wt.dirty });
        };
        if (!rep.ok) {
            print("refused: {s}\n", .{rep.err});
            return error.Refused;
        }
    } else if (eq(u8, cmd, "name") and a.len == 2) {
        const chat = try s.chatRef(a[0]);
        try check(try s.request(.{ .chat_name = .{ .chat = chat, .name = if (eq(u8, a[1], "-")) "" else a[1] } }));
    } else if (eq(u8, cmd, "wait") and a.len >= 1) {
        const chat = try s.chatRef(a[0]);
        var until: Until = .settled;
        var timeout_s: u32 = 0;
        var k: usize = 1;
        while (k + 1 < a.len) : (k += 2) {
            if (eq(u8, a[k], "--until")) {
                until = std.meta.stringToEnum(Until, a[k + 1]) orelse {
                    print("--until settled, idle, waiting or working\n", .{});
                    return error.BadArguments;
                };
            } else if (eq(u8, a[k], "--timeout")) {
                timeout_s = try num(a[k + 1]);
            } else return error.BadArguments;
        }
        if (k != a.len) return error.BadArguments;
        if (timeout_s > 0) _ = try std.Thread.spawn(.{}, exitAfter, .{ io, timeout_s });
        try s.load();
        while (true) {
            const c = s.st.chat(chat) orelse return error.UnknownChat;
            if (until.reached(c)) break;
            try s.take(try s.next());
        }
        printStatus(gpa, s.st.chat(chat).?);
    } else if (eq(u8, cmd, "read") and a.len >= 1) {
        const chat = try s.chatRef(a[0]);
        var last: u32 = 10;
        var answer = false;
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            if (eq(u8, a[k], "--last") and k + 1 < a.len) {
                k += 1;
                last = try num(a[k]);
            } else if (eq(u8, a[k], "--answer")) {
                answer = true;
            } else return error.BadArguments;
        }
        try s.loadChat(chat);
        const c = s.st.chat(chat).?;
        if (answer) {
            const text = lastAnswer(c);
            if (json_mode) print("{f}\n", .{std.json.fmt(.{ .chat = c.id, .name = c.name, .state = stateName(c), .answer = text }, .{})}) else print("{s}\n", .{text});
        } else if (json_mode) {
            const msgs = c.messages.items;
            const from = msgs.len -| @max(last, 1);
            print("{s}\n", .{try protocol.encode(gpa, msgs[from..])});
        } else print("{s}", .{try master.readChat(gpa, &s.st, chat, last)});
    } else if (eq(u8, cmd, "run") and a.len >= 2) {
        const chat = try s.chatRef(a[0]);
        const rep = try s.request(.{ .task_run = .{ .chat = chat, .command = try std.mem.join(gpa, " ", a[1..]) } });
        if (!rep.ok) return check(rep);
        if (json_mode) print("{f}\n", .{std.json.fmt(.{ .chat = chat, .task = rep.chat orelse 0 }, .{})}) else print("task {d} started in chat {d}\n", .{ rep.chat orelse 0, chat });
    } else if (eq(u8, cmd, "type") and a.len >= 2) {
        const chat = try s.chatRef(a[0]);
        const task = try num(a[1]);
        var words = a[2..];
        var eof = false;
        if (words.len > 0 and eq(u8, words[0], "--eof")) {
            eof = true;
            words = words[1..];
        }
        const text = if (words.len == 0) "" else try std.fmt.allocPrint(gpa, "{s}\n", .{try std.mem.join(gpa, " ", words)});
        try check(try s.request(.{ .task_input = .{ .chat = chat, .task = task, .text = text, .close = eof } }));
    } else if (eq(u8, cmd, "stop") and a.len == 1) {
        try check(try s.request(.{ .stop = .{ .chat = try s.chatRef(a[0]) } }));
    } else if (eq(u8, cmd, "prompt") and a.len >= 2) {
        var model_name: []const u8 = "claude-opus-5-5";
        var imgs: std.ArrayList(protocol.types.Image) = .empty;
        var pa = a;
        var no_wait = false;
        var timeout_s: u32 = 0;
        while (pa.len >= 3) {
            if (eq(u8, pa[0], "--no-wait")) {
                no_wait = true;
                pa = pa[1..];
                continue;
            }
            if (eq(u8, pa[0], "--timeout")) {
                timeout_s = try num(pa[1]);
            } else if (eq(u8, pa[0], "--model")) {
                model_name = pa[1];
            } else if (eq(u8, pa[0], "--image")) {
                // as it is (the app scales down; here it must fit)
                const raw = std.Io.Dir.cwd().readFileAlloc(io, pa[1], gpa, .limited(8 << 20)) catch |err| {
                    print("{s}: {t}\n", .{ pa[1], err });
                    return error.BadArguments;
                };
                const mime: []const u8 = if (std.mem.startsWith(u8, raw, "\x89PNG")) "image/png" else if (std.mem.startsWith(u8, raw, "\xFF\xD8")) "image/jpeg" else if (std.mem.startsWith(u8, raw, "GIF8")) "image/gif" else {
                    print("{s}: not a PNG, JPEG or GIF\n", .{pa[1]});
                    return error.BadArguments;
                };
                if (protocol.types.imageProblem(mime, raw)) |why| {
                    print("{s}: {s}\n", .{ pa[1], why });
                    return error.BadArguments;
                }
                const enc = std.base64.standard.Encoder;
                const data = try gpa.alloc(u8, enc.calcSize(raw.len));
                try imgs.append(gpa, .{ .mime = mime, .data = enc.encode(data, raw) });
            } else break;
            pa = pa[2..];
        }
        const model = protocol.types.modelIndex(model_name) orelse {
            print("unknown model: {s}\n", .{model_name});
            return error.BadArguments;
        };
        const chat = try s.chatRef(pa[0]);
        const text = try std.mem.join(gpa, " ", pa[1..]);
        try s.loadChat(chat);
        const sent = try s.request(.{ .prompt = .{ .chat = chat, .text = text, .model = model, .images = imgs.items } });
        if (json_mode) {
            if (!sent.ok) {
                print("{f}\n", .{std.json.fmt(.{ .chat = chat, .ok = false, .err = sent.err }, .{})});
                return error.Refused;
            }
        } else try check(sent);
        if (no_wait) return;
        if (timeout_s > 0) _ = try std.Thread.spawn(.{}, exitAfter, .{ io, timeout_s });
        try followChat(&s, chat);
        if (json_mode) printStatus(gpa, s.st.chat(chat).?);
    } else if (eq(u8, cmd, "inbox")) {
        try inboxCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "goal")) {
        try goalCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "capture")) {
        try captureCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "workspace-meta")) {
        try workspaceMetaCommand(&s, a);
    } else if (eq(u8, cmd, "group-policy")) {
        try groupPolicyCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "move-chat")) {
        try moveChatCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "spinoff")) {
        try spinoffCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "memory-move")) {
        try memoryMoveCommand(&s, a);
    } else if (eq(u8, cmd, "toolbox")) {
        try toolboxCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "routine")) {
        try routineCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "alert")) {
        try alertCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "teams")) {
        try teamsCommand(gpa, io, &s, a);
    } else if (eq(u8, cmd, "m365")) {
        try m365Command(gpa, &s, a);
    } else if (eq(u8, cmd, "entrance")) {
        try entranceCommand(&s, a);
    } else if (eq(u8, cmd, "templates")) {
        try templatesCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "search")) {
        try searchCommand(gpa, &s, a);
    } else if (eq(u8, cmd, "reminder")) {
        try reminderCommand(io, &s, a);
    } else if (eq(u8, cmd, "budget")) {
        try budgetCommand(&s, a);
    } else if (eq(u8, cmd, "stt")) {
        try sttCommand(gpa, &s, a);
    } else {
        print("{s}", .{usage});
        return error.BadArguments;
    }
}

fn resolveWorkspaceArg(st: *const protocol.State, raw: []const u8) !u32 {
    if (std.ascii.eqlIgnoreCase(raw, "global") or std.ascii.eqlIgnoreCase(raw, "hq") or std.mem.eql(u8, raw, "0")) return 0;
    if (std.fmt.parseInt(u32, raw, 10)) |id| {
        if (st.workspace(id) != null) return id;
    } else |_| {}
    for (st.workspaces.items) |w| {
        if (std.ascii.eqlIgnoreCase(w.name, raw)) return w.id;
    }
    print("unknown workspace: {s}\n", .{raw});
    return error.BadArguments;
}

fn inboxCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "list" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "list") or eq(u8, sub, "ls")) {
        var show_all = false;
        var filter_ws: ?u32 = null;
        var filter_all = true;
        for (rest) |arg| {
            if (eq(u8, arg, "--all")) {
                show_all = true;
            } else if (std.ascii.eqlIgnoreCase(arg, "all")) {
                filter_all = true;
                filter_ws = null;
            } else {
                filter_ws = try resolveWorkspaceArg(&s.st, arg);
                filter_all = false;
            }
        }
        var items: std.ArrayList(protocol.types.InboxItem) = .empty;
        for (s.st.inbox.items) |it| {
            if (!show_all and !it.isOpen()) continue;
            if (!filter_all) if (filter_ws) |wid| if (it.target_workspace != wid) continue;
            try items.append(gpa, it);
        }
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .items = items.items, .stats = s.st.inbox_stats }, .{})});
            return;
        }
        if (items.items.len == 0) {
            print("(no inbox items)\n", .{});
            return;
        }
        for (items.items) |it| {
            const dst = if (it.target_workspace == 0) "Global" else if (s.st.workspace(it.target_workspace)) |w| w.name else "?";
            print("#{d}  [{t}]  ({t}/{t})  -> {s}  from {t}", .{ it.id, it.state, it.kind, it.priority, dst, it.from_kind });
            if (it.read_at > 0) {
                if (it.read_by_chat != 0) print("  read:chat#{d}", .{it.read_by_chat}) else print("  read:user", .{});
            }
            if (it.claimed_chat != 0) print("  chat:{d}", .{it.claimed_chat});
            print("  {s}\n", .{it.subject});
        }
    } else if (eq(u8, sub, "send")) {
        var prio: protocol.types.InboxPriority = .normal;
        var kind: protocol.types.InboxKind = .note;
        var start_now = false;
        var worktree = true;
        var pos: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--start")) {
                start_now = true;
            } else if (eq(u8, rest[i], "--no-worktree")) {
                worktree = false;
            } else if (eq(u8, rest[i], "--priority") and i + 1 < rest.len) {
                i += 1;
                prio = std.meta.stringToEnum(protocol.types.InboxPriority, rest[i]) orelse return error.BadArguments;
            } else if (eq(u8, rest[i], "--kind") and i + 1 < rest.len) {
                i += 1;
                kind = std.meta.stringToEnum(protocol.types.InboxKind, rest[i]) orelse return error.BadArguments;
            } else try pos.append(gpa, rest[i]);
        }
        if (pos.items.len < 2) return error.BadArguments;
        const target = try resolveWorkspaceArg(&s.st, pos.items[0]);
        const subject = pos.items[1];
        const body = if (pos.items.len > 2) try std.mem.join(gpa, " ", pos.items[2..]) else "";
        const rep = try s.request(.{ .inbox_send = .{
            .target_workspace = target,
            .subject = subject,
            .body = body,
            .kind = kind,
            .priority = prio,
            .worktree = worktree,
            .start_now = start_now,
        } });
        try check(rep);
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .id = rep.total, .chat = rep.chat }, .{})});
        } else if (rep.chat) |cid| {
            print("inbox #{d} (started chat {d})\n", .{ rep.total, cid });
        } else {
            print("inbox #{d}\n", .{rep.total});
        }
    } else if (eq(u8, sub, "read")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const cur = s.st.inboxItemConst(id) orelse {
            print("no inbox item #{d}\n", .{id});
            return error.BadArguments;
        };
        if (cur.state == .unread) {
            try check(try s.request(.{ .inbox_update = .{ .id = id, .state = .read } }));
        }
        const it = s.st.inboxItemConst(id) orelse cur;
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(it, .{})});
            return;
        }
        const dst = if (it.target_workspace == 0) "Global" else if (s.st.workspace(it.target_workspace)) |w| w.name else "?";
        print("#{d}: {s}\nTarget: {s} | State: {t} | Kind: {t} | Priority: {t} | From: {t}\n", .{
            it.id, it.subject, dst, it.state, it.kind, it.priority, it.from_kind,
        });
        if (it.outcome.len > 0) print("Outcome: {s}\n", .{it.outcome});
        if (it.body.len > 0) print("\n{s}\n", .{it.body});
    } else if (eq(u8, sub, "start")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        var model: u8 = 0;
        var wt: ?bool = null;
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--no-worktree")) {
                wt = false;
            } else if (eq(u8, rest[i], "--model") and i + 1 < rest.len) {
                i += 1;
                model = protocol.types.modelIndex(rest[i]) orelse return error.BadArguments;
            } else return error.BadArguments;
        }
        const rep = try s.request(.{ .inbox_start = .{ .id = id, .model = model, .worktree = wt } });
        try check(rep);
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .id = id, .chat = rep.chat }, .{})});
        } else {
            print("started chat {d} for inbox #{d}\n", .{ rep.chat orelse 0, id });
        }
    } else if (eq(u8, sub, "done") or eq(u8, sub, "dismiss")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const out_text = if (rest.len > 1) try std.mem.join(gpa, " ", rest[1..]) else "";
        const st: protocol.types.InboxState = if (eq(u8, sub, "done")) .done else .dismissed;
        try check(try s.request(.{ .inbox_update = .{ .id = id, .state = st, .outcome = out_text } }));
        print("inbox #{d} marked {t}\n", .{ id, st });
    } else if (eq(u8, sub, "move")) {
        if (rest.len < 2) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const dst = try resolveWorkspaceArg(&s.st, rest[1]);
        try check(try s.request(.{ .inbox_update = .{ .id = id, .state = .rerouted, .target_workspace = dst } }));
        print("inbox #{d} moved to {s}\n", .{ id, rest[1] });
    } else if (eq(u8, sub, "mode")) {
        if (rest.len < 2) return error.BadArguments;
        const wid = try resolveWorkspaceArg(&s.st, rest[0]);
        if (wid == 0) return error.BadArguments;
        const mode = std.meta.stringToEnum(protocol.types.InboxMode, rest[1]) orelse return error.BadArguments;
        var cost: f64 = 1.0;
        var i: usize = 2;
        while (i + 1 < rest.len) : (i += 2) {
            if (eq(u8, rest[i], "--cost")) {
                cost = std.fmt.parseFloat(f64, rest[i + 1]) catch return error.BadArguments;
            } else return error.BadArguments;
        }
        try check(try s.request(.{ .workspace_inbox_set = .{ .workspace = wid, .setting = .{ .mode = mode, .max_cost = cost } } }));
        print("workspace {d} inbox mode: {t} (max_cost ${d:.2})\n", .{ wid, mode, cost });
    } else return error.BadArguments;
}

fn goalCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "list" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "list") or eq(u8, sub, "ls")) {
        var show_all = false;
        for (rest) |arg| if (eq(u8, arg, "--all")) {
            show_all = true;
        };
        var out_list: std.ArrayList(protocol.types.Goal) = .empty;
        for (s.st.goals.items) |g| {
            if (!show_all and g.status != .active) continue;
            try out_list.append(gpa, g);
        }
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .goals = out_list.items }, .{})});
            return;
        }
        if (out_list.items.len == 0) {
            print("(no goals)\n", .{});
            return;
        }
        for (out_list.items) |g| {
            print("Goal #{d} [{t}] ({d}/{d} done, HQ chat {d}, group {s})  {s}\n", .{
                g.id, g.status, g.doneCount(), g.tasks.len, g.hq_chat_id, g.group, g.title,
            });
            if (g.summary.len > 0) print("    {s}\n", .{g.summary});
        }
    } else if (eq(u8, sub, "create")) {
        var summary: []const u8 = "";
        var brief: []const u8 = "";
        var grp: []const u8 = "default";
        var auto_rev = false;
        var pos: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--auto-review")) {
                auto_rev = true;
            } else if (eq(u8, rest[i], "--summary") and i + 1 < rest.len) {
                i += 1;
                summary = rest[i];
            } else if (eq(u8, rest[i], "--brief") and i + 1 < rest.len) {
                i += 1;
                brief = rest[i];
            } else if (eq(u8, rest[i], "--group") and i + 1 < rest.len) {
                i += 1;
                grp = rest[i];
            } else try pos.append(gpa, rest[i]);
        }
        if (pos.items.len == 0) return error.BadArguments;
        const title = try std.mem.join(gpa, " ", pos.items);
        const rep = try s.request(.{ .goal_create = .{ .title = title, .summary = summary, .brief = brief, .group = grp, .auto_review = auto_rev } });
        try check(rep);
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .id = rep.total, .hq_chat = rep.chat }, .{})});
        } else {
            print("goal #{d} (HQ chat {d})\n", .{ rep.total, rep.chat orelse 0 });
        }
    } else if (eq(u8, sub, "show")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const g = s.st.goalConst(id) orelse {
            print("no goal #{d}\n", .{id});
            return error.BadArguments;
        };
        const rep = try s.request(.{ .goal_read_brief = .{ .id = id } });
        try check(rep);
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .goal = g, .brief = rep.output }, .{})});
            return;
        }
        print("Goal #{d} ({s}): {s}\nStatus: {t} | Group: {s} | HQ chat: {d} | Auto-review: {}\n", .{
            g.id, g.slug, g.title, g.status, g.group, g.hq_chat_id, g.auto_review,
        });
        if (g.summary.len > 0) print("Summary: {s}\n", .{g.summary});
        print("\nTasks:\n", .{});
        for (g.tasks) |t| {
            const ws_name = if (t.workspace_id == 0) "Global" else if (s.st.workspace(t.workspace_id)) |w| w.name else "?";
            print("  #{d} [{t}] -> {s}", .{ t.id, t.status, ws_name });
            if (t.inbox_item_id != 0) print(" (inbox #{d})", .{t.inbox_item_id});
            if (t.chat_id != 0) print(" (chat {d})", .{t.chat_id});
            print(": {s}\n", .{t.title});
            if (t.outcome.len > 0) print("      Outcome: {s}\n", .{t.outcome});
        }
        if (rep.output.len > 0) print("\n{s}", .{rep.output});
    } else if (eq(u8, sub, "task-add")) {
        if (rest.len < 2) return error.BadArguments;
        const gid = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        var ws_id: u32 = 0;
        var detail: []const u8 = "";
        var dispatch = false;
        var start_now = false;
        var worktree = true;
        var pos: std.ArrayList([]const u8) = .empty;
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--dispatch")) {
                dispatch = true;
            } else if (eq(u8, rest[i], "--start")) {
                start_now = true;
            } else if (eq(u8, rest[i], "--no-worktree")) {
                worktree = false;
            } else if (eq(u8, rest[i], "--ws") and i + 1 < rest.len) {
                i += 1;
                ws_id = try resolveWorkspaceArg(&s.st, rest[i]);
            } else if (eq(u8, rest[i], "--detail") and i + 1 < rest.len) {
                i += 1;
                detail = rest[i];
            } else try pos.append(gpa, rest[i]);
        }
        if (pos.items.len == 0) return error.BadArguments;
        const title = try std.mem.join(gpa, " ", pos.items);
        const rep = try s.request(.{ .goal_task_add = .{
            .goal_id = gid,
            .title = title,
            .detail = detail,
            .workspace_id = ws_id,
            .dispatch = dispatch,
            .start_now = start_now,
            .worktree = worktree,
        } });
        try check(rep);
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .goal_id = gid, .task_id = rep.total, .chat = rep.chat }, .{})});
        } else {
            print("goal #{d} task #{d}{s}\n", .{ gid, rep.total, if (rep.chat != null) " (started)" else "" });
        }
    } else if (eq(u8, sub, "task-dispatch")) {
        if (rest.len < 2) return error.BadArguments;
        const gid = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const tid = std.fmt.parseInt(u32, rest[1], 10) catch return error.BadArguments;
        var ws_opt: ?u32 = null;
        var start_now = false;
        var worktree = true;
        var i: usize = 2;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--start")) {
                start_now = true;
            } else if (eq(u8, rest[i], "--no-worktree")) {
                worktree = false;
            } else if (eq(u8, rest[i], "--ws") and i + 1 < rest.len) {
                i += 1;
                ws_opt = try resolveWorkspaceArg(&s.st, rest[i]);
            } else return error.BadArguments;
        }
        const rep = try s.request(.{ .goal_task_update = .{
            .goal_id = gid,
            .task_id = tid,
            .workspace_id = ws_opt,
            .dispatch = true,
            .start_now = start_now,
            .worktree = worktree,
        } });
        try check(rep);
        print("dispatched goal #{d} task #{d}\n", .{ gid, tid });
    } else if (eq(u8, sub, "task-status")) {
        if (rest.len < 3) return error.BadArguments;
        const gid = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const tid = std.fmt.parseInt(u32, rest[1], 10) catch return error.BadArguments;
        const st = std.meta.stringToEnum(protocol.types.GoalTaskStatus, rest[2]) orelse return error.BadArguments;
        const out_txt = if (rest.len > 3) try std.mem.join(gpa, " ", rest[3..]) else "";
        try check(try s.request(.{ .goal_task_update = .{ .goal_id = gid, .task_id = tid, .status = st, .outcome = if (out_txt.len > 0) out_txt else null } }));
        print("goal #{d} task #{d} -> {t}\n", .{ gid, tid, st });
    } else if (eq(u8, sub, "status")) {
        if (rest.len < 2) return error.BadArguments;
        const gid = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const st = std.meta.stringToEnum(protocol.types.GoalStatus, rest[1]) orelse return error.BadArguments;
        try check(try s.request(.{ .goal_update = .{ .id = gid, .status = st } }));
        print("goal #{d} -> {t}\n", .{ gid, st });
    } else return error.BadArguments;
}

fn captureCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    var title: []const u8 = "";
    var model_name: []const u8 = "";
    var grp: []const u8 = "default";
    var pos: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < a.len) : (i += 1) {
        if (eq(u8, a[i], "--title") and i + 1 < a.len) {
            i += 1;
            title = a[i];
        } else if (eq(u8, a[i], "--model") and i + 1 < a.len) {
            i += 1;
            model_name = a[i];
        } else if (eq(u8, a[i], "--group") and i + 1 < a.len) {
            i += 1;
            grp = a[i];
        } else try pos.append(gpa, a[i]);
    }
    if (pos.items.len == 0) return error.BadArguments;
    const notes = try std.mem.join(gpa, " ", pos.items);
    const model: u8 = if (model_name.len > 0)
        protocol.types.modelIndex(model_name) orelse return error.BadArguments
    else
        0;
    const rep = try s.request(.{ .meeting_capture = .{ .title = title, .notes = notes, .model = model, .group = grp } });
    try check(rep);
    const cid = rep.chat orelse return error.BadReply;
    if (json_mode) {
        print("{f}\n", .{std.json.fmt(.{ .chat = cid }, .{})});
    } else {
        print("meeting triage chat {d}\n", .{cid});
    }
}

fn splitCsv(gpa: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, ',');
    while (it.next()) |tok| {
        const t = std.mem.trim(u8, tok, " \t\r\n");
        if (t.len > 0) try list.append(gpa, t);
    }
    return list.items;
}

fn workspaceMetaCommand(s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    if (a.len < 2) return error.BadArguments;
    const wid = try resolveWorkspaceArg(&s.st, a[0]);
    if (wid == 0) return error.BadArguments;
    var grp: ?[]const u8 = null;
    var arch: ?bool = null;
    var exit_dream = false;
    var i: usize = 1;
    while (i < a.len) : (i += 1) {
        if (eq(u8, a[i], "--archive")) {
            arch = true;
        } else if (eq(u8, a[i], "--unarchive")) {
            arch = false;
        } else if (eq(u8, a[i], "--exit-dream")) {
            exit_dream = true;
        } else if (eq(u8, a[i], "--group") and i + 1 < a.len) {
            i += 1;
            grp = a[i];
        } else return error.BadArguments;
    }
    const rep = try s.request(.{ .workspace_set_meta = .{ .workspace = wid, .group = grp, .archived = arch, .exit_dream = exit_dream } });
    try check(rep);
    if (rep.chat) |dc| print("workspace {d} updated (exit dream chat {d})\n", .{ wid, dc }) else print("workspace {d} updated\n", .{wid});
}

fn groupPolicyCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    if (a.len < 1) return error.BadArguments;
    const grp = a[0];
    var allow: []const []const u8 = &.{};
    var bridge: []const []const u8 = &.{};
    var i: usize = 1;
    while (i + 1 < a.len) : (i += 2) {
        if (eq(u8, a[i], "--allow")) {
            allow = try splitCsv(gpa, a[i + 1]);
        } else if (eq(u8, a[i], "--bridge")) {
            bridge = try splitCsv(gpa, a[i + 1]);
        } else return error.BadArguments;
    }
    try check(try s.request(.{ .group_policy_set = .{ .group = grp, .allowed_providers = allow, .bridge_groups = bridge } }));
    print("group policy updated: {s}\n", .{grp});
}

fn moveChatCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    if (a.len < 2) return error.BadArguments;
    const cid = try s.chatRef(a[0]);
    const dst = try resolveWorkspaceArg(&s.st, a[1]);
    if (dst == 0) return error.BadArguments;
    var notes: std.ArrayList([]const u8) = .empty;
    var inbox_ids: std.ArrayList(u64) = .empty;
    var i: usize = 2;
    while (i + 1 < a.len) : (i += 2) {
        if (eq(u8, a[i], "--note")) {
            try notes.append(gpa, a[i + 1]);
        } else if (eq(u8, a[i], "--inbox")) {
            try inbox_ids.append(gpa, std.fmt.parseInt(u64, a[i + 1], 10) catch return error.BadArguments);
        } else return error.BadArguments;
    }
    try check(try s.request(.{ .chat_move = .{ .chat = cid, .to_workspace = dst, .move_notes = notes.items, .move_inbox = inbox_ids.items } }));
    print("moved chat {d} to workspace {d}\n", .{ cid, dst });
}

fn spinoffCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    if (a.len < 2) return error.BadArguments;
    const src = try resolveWorkspaceArg(&s.st, a[0]);
    if (src == 0) return error.BadArguments;
    var from_chat: u32 = 0;
    var to_ws: u32 = 0;
    var new_name: []const u8 = "";
    var new_root: []const u8 = "";
    var grp: []const u8 = "";
    var handoff: []const u8 = "";
    var notes: std.ArrayList([]const u8) = .empty;
    var inbox_ids: std.ArrayList(u64) = .empty;
    var i: usize = 1;
    while (i + 1 < a.len) : (i += 2) {
        if (eq(u8, a[i], "--chat")) {
            from_chat = try s.chatRef(a[i + 1]);
        } else if (eq(u8, a[i], "--to")) {
            to_ws = try resolveWorkspaceArg(&s.st, a[i + 1]);
        } else if (eq(u8, a[i], "--new")) {
            new_name = a[i + 1];
        } else if (eq(u8, a[i], "--root")) {
            new_root = a[i + 1];
        } else if (eq(u8, a[i], "--group")) {
            grp = a[i + 1];
        } else if (eq(u8, a[i], "--handoff")) {
            handoff = a[i + 1];
        } else if (eq(u8, a[i], "--note")) {
            try notes.append(gpa, a[i + 1]);
        } else if (eq(u8, a[i], "--inbox")) {
            try inbox_ids.append(gpa, std.fmt.parseInt(u64, a[i + 1], 10) catch return error.BadArguments);
        } else return error.BadArguments;
    }
    const rep = try s.request(.{ .workspace_spinoff = .{
        .from_workspace = src,
        .from_chat = from_chat,
        .to_workspace = to_ws,
        .new_name = new_name,
        .new_root = new_root,
        .group = grp,
        .handoff = handoff,
        .move_notes = notes.items,
        .move_inbox = inbox_ids.items,
    } });
    try check(rep);
    if (json_mode) {
        print("{f}\n", .{std.json.fmt(.{ .workspace = rep.total, .chat = rep.chat }, .{})});
    } else {
        print("spun off to workspace {d} (chat {d})\n", .{ rep.total, rep.chat orelse 0 });
    }
}

fn memoryMoveCommand(s: *Session, a: []const []const u8) !void {
    try s.load();
    if (a.len < 4) return error.BadArguments;
    const from_ws = try resolveWorkspaceArg(&s.st, a[0]);
    const from_sc = a[1];
    const to_sc = a[2];
    var to_ws: u32 = from_ws;
    var names_start: usize = 3;
    if (std.mem.eql(u8, to_sc, "project") and a.len >= 5) {
        if (resolveWorkspaceArg(&s.st, a[3])) |wid| {
            if (wid != 0) {
                to_ws = wid;
                names_start = 4;
            }
        } else |_| {}
    }
    const rep = try s.request(.{ .memory_batch_move = .{
        .from_workspace = from_ws,
        .from_scope = from_sc,
        .to_workspace = to_ws,
        .to_scope = to_sc,
        .names = a[names_start..],
    } });
    try check(rep);
    print("{s}\n", .{rep.output});
}

fn toolboxCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "list" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "list") or eq(u8, sub, "ls")) {
        const wid: u32 = if (rest.len > 0) try resolveWorkspaceArg(&s.st, rest[0]) else 0;
        const rep = try s.request(.{ .toolbox_list = .{ .workspace = wid } });
        try check(rep);
        print("{s}\n", .{rep.output});
    } else if (eq(u8, sub, "register")) {
        if (rest.len < 5) return error.BadArguments;
        const wid = try resolveWorkspaceArg(&s.st, rest[0]);
        const name = rest[1];
        const runtime = rest[2];
        const entry = rest[3];
        const desc = rest[4];
        var src: []const u8 = "";
        var risk: []const u8 = "exec";
        var global = false;
        var i: usize = 5;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--global")) {
                global = true;
            } else if (eq(u8, rest[i], "--script") and i + 1 < rest.len) {
                i += 1;
                src = rest[i];
            } else if (eq(u8, rest[i], "--risk") and i + 1 < rest.len) {
                i += 1;
                risk = rest[i];
            } else return error.BadArguments;
        }
        const rep = try s.request(.{ .toolbox_register = .{
            .workspace = wid,
            .global = global,
            .name = name,
            .description = desc,
            .runtime = runtime,
            .entry = entry,
            .risk = risk,
            .source_file = src,
        } });
        try check(rep);
        print("{s}\n", .{rep.output});
    } else if (eq(u8, sub, "run")) {
        if (rest.len < 1) return error.BadArguments;
        var wid: u32 = 0;
        var idx: usize = 0;
        if (rest.len >= 2) {
            if (resolveWorkspaceArg(&s.st, rest[0])) |w| {
                wid = w;
                idx = 1;
            } else |_| {}
        }
        const name = rest[idx];
        const args_json = if (idx + 1 < rest.len) try std.mem.join(gpa, " ", rest[idx + 1 ..]) else "{}";
        const rep = try s.request(.{ .toolbox_run = .{ .workspace = wid, .name = name, .args_json = args_json } });
        if (rep.output.len > 0) print("{s}\n", .{rep.output});
        try check(rep);
    } else if (eq(u8, sub, "promote")) {
        if (rest.len < 2) return error.BadArguments;
        const wid = try resolveWorkspaceArg(&s.st, rest[0]);
        const rep = try s.request(.{ .toolbox_promote = .{ .workspace = wid, .name = rest[1] } });
        try check(rep);
        print("{s}\n", .{rep.output});
    } else if (eq(u8, sub, "export-skill")) {
        if (rest.len < 1) return error.BadArguments;
        var wid: u32 = 0;
        var name = rest[0];
        if (rest.len >= 2) {
            wid = try resolveWorkspaceArg(&s.st, rest[0]);
            name = rest[1];
        }
        const rep = try s.request(.{ .toolbox_export_skill = .{ .workspace = wid, .name = name } });
        try check(rep);
        print("{s}\n", .{rep.output});
    } else return error.BadArguments;
}

fn routineCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "list" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "list") or eq(u8, sub, "ls")) {
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .routines = s.st.routines.items }, .{})});
            return;
        }
        if (s.st.routines.items.len == 0) {
            print("(no routines)\n", .{});
            return;
        }
        for (s.st.routines.items) |r| {
            print("Routine #{d} [{t}/{t}] every {d}h (group {s}, max ${d:.2})  {s}\n", .{
                r.id, r.mode, r.kind, r.every_hours, r.group, r.max_cost, r.name,
            });
        }
    } else if (eq(u8, sub, "set")) {
        if (rest.len < 1) return error.BadArguments;
        var r: protocol.types.Routine = .{ .id = 0, .name = rest[0] };
        var i: usize = 1;
        while (i + 1 < rest.len) : (i += 2) {
            if (eq(u8, rest[i], "--id")) {
                r.id = std.fmt.parseInt(u64, rest[i + 1], 10) catch return error.BadArguments;
            } else if (eq(u8, rest[i], "--kind")) {
                r.kind = std.meta.stringToEnum(protocol.types.RoutineKind, rest[i + 1]) orelse return error.BadArguments;
            } else if (eq(u8, rest[i], "--mode")) {
                r.mode = std.meta.stringToEnum(protocol.types.RoutineMode, rest[i + 1]) orelse return error.BadArguments;
            } else if (eq(u8, rest[i], "--hours")) {
                r.every_hours = try num(rest[i + 1]);
            } else if (eq(u8, rest[i], "--hour")) {
                r.hour_local = std.fmt.parseInt(u8, rest[i + 1], 10) catch return error.BadArguments;
            } else if (eq(u8, rest[i], "--weekday")) {
                r.weekday = std.fmt.parseInt(u8, rest[i + 1], 10) catch return error.BadArguments;
            } else if (eq(u8, rest[i], "--group")) {
                r.group = rest[i + 1];
            } else if (eq(u8, rest[i], "--cost")) {
                r.max_cost = std.fmt.parseFloat(f64, rest[i + 1]) catch return error.BadArguments;
            } else if (eq(u8, rest[i], "--model")) {
                r.model = protocol.types.modelIndex(rest[i + 1]) orelse return error.BadArguments;
            } else if (eq(u8, rest[i], "--prompt")) {
                r.prompt = rest[i + 1];
            } else return error.BadArguments;
        }
        _ = gpa;
        const rep = try s.request(.{ .routine_set = r });
        try check(rep);
        print("routine #{d}\n", .{rep.total});
    } else if (eq(u8, sub, "run")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const rep = try s.request(.{ .routine_run_now = .{ .id = id } });
        try check(rep);
        print("routine #{d} started chat {d}\n", .{ id, rep.chat orelse 0 });
    } else if (eq(u8, sub, "rm")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        try check(try s.request(.{ .routine_remove = .{ .id = id } }));
        print("removed routine #{d}\n", .{id});
    } else return error.BadArguments;
}

fn alertCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "show" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "show")) {
        print("{f}\n", .{std.json.fmt(s.st.alerts, .{})});
    } else if (eq(u8, sub, "set")) {
        var cfg = s.st.alerts;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--enable")) {
                cfg.enabled = true;
            } else if (eq(u8, rest[i], "--disable")) {
                cfg.enabled = false;
            } else if (eq(u8, rest[i], "--webhook") and i + 1 < rest.len) {
                i += 1;
                cfg.webhook_url = rest[i];
            } else if (eq(u8, rest[i], "--telegram-chat") and i + 1 < rest.len) {
                i += 1;
                cfg.telegram_chat_id = rest[i];
            } else return error.BadArguments;
        }
        try check(try s.request(.{ .alert_set = cfg }));
        print("alerts updated (enabled={})\n", .{cfg.enabled});
    } else if (eq(u8, sub, "secret")) {
        if (rest.len < 1) return error.BadArguments;
        const val = if (rest.len > 1) rest[1] else "";
        try check(try s.request(.{ .alert_secret_set = .{ .key = rest[0], .value = val } }));
        print("secret updated: {s}\n", .{rest[0]});
    } else if (eq(u8, sub, "test")) {
        const msg = if (rest.len > 0) try std.mem.join(gpa, " ", rest) else "Agent Studio test alert";
        const rep = try s.request(.{ .alert_test = .{ .message = msg } });
        print("{s}\n", .{rep.output});
        try check(rep);
    } else return error.BadArguments;
}

fn teamsCommand(gpa: std.mem.Allocator, io: Io, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "show" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "show")) {
        print("{f}\n", .{std.json.fmt(s.st.teams, .{})});
    } else if (eq(u8, sub, "set")) {
        var cfg = s.st.teams;
        var maps: std.ArrayList(protocol.types.TeamsChannelMap) = .empty;
        for (cfg.channel_map) |m| try maps.append(gpa, m);
        var clear_maps = false;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--enable")) {
                cfg.enabled = true;
            } else if (eq(u8, rest[i], "--disable")) {
                cfg.enabled = false;
            } else if (eq(u8, rest[i], "--remote-approve")) {
                cfg.allow_remote_approve = true;
            } else if (eq(u8, rest[i], "--no-remote-approve")) {
                cfg.allow_remote_approve = false;
            } else if (eq(u8, rest[i], "--calendar")) {
                cfg.m365_calendar = true;
            } else if (eq(u8, rest[i], "--no-calendar")) {
                cfg.m365_calendar = false;
            } else if (eq(u8, rest[i], "--mail-read")) {
                cfg.m365_mail_read = true;
            } else if (eq(u8, rest[i], "--no-mail-read")) {
                cfg.m365_mail_read = false;
            } else if (eq(u8, rest[i], "--mail-draft")) {
                cfg.m365_mail_draft = true;
            } else if (eq(u8, rest[i], "--no-mail-draft")) {
                cfg.m365_mail_draft = false;
            } else if (eq(u8, rest[i], "--transcripts")) {
                cfg.m365_transcripts = true;
            } else if (eq(u8, rest[i], "--no-transcripts")) {
                cfg.m365_transcripts = false;
            } else if (eq(u8, rest[i], "--prep-min") and i + 1 < rest.len) {
                i += 1;
                cfg.m365_prep_minutes = std.fmt.parseInt(u32, rest[i], 10) catch return error.BadArguments;
            } else if (eq(u8, rest[i], "--clear-maps")) {
                clear_maps = true;
                maps.clearRetainingCapacity();
            } else if (eq(u8, rest[i], "--tenant") and i + 1 < rest.len) {
                i += 1;
                cfg.tenant_id = rest[i];
            } else if (eq(u8, rest[i], "--client-id") and i + 1 < rest.len) {
                i += 1;
                cfg.client_id = rest[i];
            } else if (eq(u8, rest[i], "--self-chat") and i + 1 < rest.len) {
                i += 1;
                cfg.self_chat_id = rest[i];
            } else if (eq(u8, rest[i], "--groups") and i + 1 < rest.len) {
                i += 1;
                cfg.allowed_groups = try splitCsv(gpa, rest[i]);
            } else if (eq(u8, rest[i], "--workflow") and i + 1 < rest.len) {
                i += 1;
                cfg.workflow_webhook_url = rest[i];
            } else if (eq(u8, rest[i], "--map") and i + 1 < rest.len) {
                i += 1;
                var parts = std.mem.splitScalar(u8, rest[i], ':');
                const tid = parts.next() orelse return error.BadArguments;
                const cid = parts.next() orelse return error.BadArguments;
                const ws_raw = parts.next() orelse return error.BadArguments;
                const wid = try resolveWorkspaceArg(&s.st, ws_raw);
                if (wid == 0) return error.BadArguments;
                try maps.append(gpa, .{ .team_id = tid, .channel_id = cid, .workspace_id = wid });
            } else return error.BadArguments;
        }
        if (clear_maps or maps.items.len != cfg.channel_map.len) cfg.channel_map = maps.items;
        try check(try s.request(.{ .teams_set = cfg }));
        if (!json_mode) print("teams updated (enabled={})\n", .{cfg.enabled});
    } else if (eq(u8, sub, "auth")) {
        var include_ch = false;
        for (rest) |arg| if (eq(u8, arg, "--channels")) {
            include_ch = true;
        };
        const rep = try s.request(.{ .teams_auth_start = .{ .include_channels = include_ch } });
        if (!rep.ok) return check(rep);
        const Info = struct { device_code: []const u8 = "", user_code: []const u8 = "", verification_uri: []const u8 = "", message: []const u8 = "", interval: u32 = 5 };
        const info = std.json.parseFromSliceLeaky(Info, gpa, rep.output, .{ .ignore_unknown_fields = true }) catch return error.BadReply;
        if (info.message.len > 0) {
            print("{s}\n", .{info.message});
        } else {
            print("Open {s} and enter code: {s}\n", .{ info.verification_uri, info.user_code });
        }
        const wait_s = @max(info.interval, 2);
        var attempt: usize = 0;
        while (attempt < 120) : (attempt += 1) {
            io.sleep(.fromSeconds(wait_s), .awake) catch {};
            const pr = try s.request(.{ .teams_auth_poll = .{ .device_code = info.device_code } });
            if (pr.ok) {
                print("{s}\n", .{pr.output});
                return;
            }
            if (!eq(u8, pr.err, "authorization_pending")) {
                return check(pr);
            }
        }
        print("timed out waiting for Teams sign-in\n", .{});
        return error.Failed;
    } else if (eq(u8, sub, "poll")) {
        const rep = try s.request(.{ .teams_poll_now = .{} });
        if (rep.output.len > 0) print("{s}\n", .{rep.output});
        try check(rep);
    } else if (eq(u8, sub, "test")) {
        const msg = if (rest.len > 0) try std.mem.join(gpa, " ", rest) else "Agent Studio Teams bridge test";
        const rep = try s.request(.{ .teams_test = .{ .message = msg } });
        if (rep.output.len > 0) print("{s}\n", .{rep.output});
        try check(rep);
    } else return error.BadArguments;
}

fn m365Command(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    if (a.len == 0) return error.BadArguments;
    const sub = a[0];
    const rest = a[1..];
    if (eq(u8, sub, "prep")) {
        const rep = try s.request(.{ .m365_prep_now = .{} });
        if (rep.output.len > 0) print("{s}\n", .{rep.output});
        try check(rep);
    } else if (eq(u8, sub, "triage")) {
        if (rest.len < 2) return error.BadArguments;
        const title = if (rest.len > 2) try std.mem.join(gpa, " ", rest[2..]) else "";
        const rep = try s.request(.{ .m365_triage_transcript = .{ .meeting_id = rest[0], .transcript_id = rest[1], .title = title } });
        try check(rep);
        if (!json_mode) print("triage chat {d} started\n", .{rep.chat orelse 0});
    } else return error.BadArguments;
}

fn entranceCommand(s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    var new_chat = false;
    var grp: []const u8 = "";
    var i: usize = 0;
    while (i < a.len) : (i += 1) {
        if (eq(u8, a[i], "--new")) {
            new_chat = true;
        } else if (eq(u8, a[i], "--group") and i + 1 < a.len) {
            i += 1;
            grp = a[i];
        } else return error.BadArguments;
    }
    const rep = try s.request(.{ .entrance_open = .{ .new_chat = new_chat, .group = grp } });
    try check(rep);
    if (json_mode) {
        print("{f}\n", .{std.json.fmt(.{ .workspace = rep.total, .chat = rep.chat }, .{})});
    } else {
        print("entrance chat {d} (workspace {d})\n", .{ rep.chat orelse 0, rep.total });
    }
}

fn templatesCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "list" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "list") or eq(u8, sub, "ls")) {
        const wid: u32 = if (rest.len > 0) try resolveWorkspaceArg(&s.st, rest[0]) else 0;
        const rep = try s.request(.{ .templates_list = .{ .workspace = wid } });
        try check(rep);
        if (json_mode) {
            print("{s}\n", .{rep.output});
            return;
        }
        const items = std.json.parseFromSliceLeaky([]protocol.types.TemplateInfo, gpa, rep.output, .{ .ignore_unknown_fields = true }) catch return error.BadReply;
        for (items) |it| {
            print("{s}{s}  {s}  ({s}, group:{s})  {s}\n", .{
                if (it.pinned) "* " else "  ",
                it.slug,
                it.title,
                it.scope,
                it.group,
                it.description,
            });
        }
        if (items.len == 0) print("(no templates)\n", .{});
    } else if (eq(u8, sub, "save")) {
        if (rest.len < 3) return error.BadArguments;
        const slug = rest[0];
        const title = rest[1];
        const body = rest[2];
        var desc: []const u8 = "";
        var grp: []const u8 = "default";
        var pinned = false;
        var wid: u32 = 0;
        var global = true;
        var i: usize = 3;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--desc") and i + 1 < rest.len) {
                i += 1;
                desc = rest[i];
            } else if (eq(u8, rest[i], "--group") and i + 1 < rest.len) {
                i += 1;
                grp = rest[i];
            } else if (eq(u8, rest[i], "--pinned")) {
                pinned = true;
            } else if (eq(u8, rest[i], "--workspace") and i + 1 < rest.len) {
                i += 1;
                wid = try resolveWorkspaceArg(&s.st, rest[i]);
                global = false;
            } else return error.BadArguments;
        }
        const rep = try s.request(.{ .template_save = .{
            .workspace = wid,
            .global = global,
            .slug = slug,
            .title = title,
            .description = desc,
            .group = grp,
            .pinned = pinned,
            .body = body,
        } });
        try check(rep);
        if (!json_mode) print("saved template {s}\n", .{rep.output});
    } else if (eq(u8, sub, "rm") or eq(u8, sub, "delete")) {
        if (rest.len < 1) return error.BadArguments;
        const slug = rest[0];
        var wid: u32 = 0;
        var global = true;
        if (rest.len >= 3 and eq(u8, rest[1], "--workspace")) {
            wid = try resolveWorkspaceArg(&s.st, rest[2]);
            global = false;
        }
        try check(try s.request(.{ .template_delete = .{ .workspace = wid, .global = global, .slug = slug } }));
        if (!json_mode) print("deleted template {s}\n", .{slug});
    } else return error.BadArguments;
}

fn searchCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    var limit: u32 = 25;
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < a.len) : (i += 1) {
        if (eq(u8, a[i], "--limit") and i + 1 < a.len) {
            i += 1;
            limit = std.fmt.parseInt(u32, a[i], 10) catch return error.BadArguments;
        } else {
            try words.append(gpa, a[i]);
        }
    }
    const q = try std.mem.join(gpa, " ", words.items);
    const rep = try s.request(.{ .global_search = .{ .query = q, .limit = limit } });
    try check(rep);
    if (json_mode) {
        print("{s}\n", .{rep.output});
        return;
    }
    const hits = std.json.parseFromSliceLeaky([]protocol.types.SearchHit, gpa, rep.output, .{ .ignore_unknown_fields = true }) catch return error.BadReply;
    for (hits) |h| {
        print("[{s}] {s}  ({s})\n", .{ h.kind, h.title, h.subtitle });
    }
    if (hits.len == 0) print("(no matches)\n", .{});
}

fn reminderCommand(io: Io, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "list" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "list") or eq(u8, sub, "ls")) {
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(s.st.followups.items, .{})});
            return;
        }
        var shown: usize = 0;
        for (s.st.followups.items) |f| {
            if (!f.isOpen()) continue;
            shown += 1;
            print("#{d} [{t}{s}{s}] {s}  (state:{t}, group:{s})\n", .{
                f.id,
                f.kind,
                if (f.person.len > 0) " · " else "",
                f.person,
                f.title,
                f.state,
                f.group,
            });
        }
        if (shown == 0) print("(no open reminders)\n", .{});
    } else if (eq(u8, sub, "add")) {
        if (rest.len < 1) return error.BadArguments;
        const title = rest[0];
        var kind: protocol.types.FollowUpKind = .reminder;
        var person: []const u8 = "";
        var detail: []const u8 = "";
        var grp: []const u8 = "default";
        var due_at: i64 = 0;
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--kind") and i + 1 < rest.len) {
                i += 1;
                kind = std.meta.stringToEnum(protocol.types.FollowUpKind, rest[i]) orelse return error.BadArguments;
            } else if (eq(u8, rest[i], "--person") and i + 1 < rest.len) {
                i += 1;
                person = rest[i];
            } else if (eq(u8, rest[i], "--detail") and i + 1 < rest.len) {
                i += 1;
                detail = rest[i];
            } else if (eq(u8, rest[i], "--group") and i + 1 < rest.len) {
                i += 1;
                grp = rest[i];
            } else if (eq(u8, rest[i], "--in") and i + 1 < rest.len) {
                i += 1;
                const mins = std.fmt.parseInt(i64, rest[i], 10) catch return error.BadArguments;
                const now_ms: i64 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());
                due_at = now_ms + mins * 60_000;
            } else return error.BadArguments;
        }
        const rep = try s.request(.{ .followup_add = .{ .kind = kind, .title = title, .detail = detail, .person = person, .due_at = due_at, .group = grp } });
        try check(rep);
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .id = rep.total }, .{})});
        } else {
            print("reminder #{d} created\n", .{rep.total});
        }
    } else if (eq(u8, sub, "done")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        try check(try s.request(.{ .followup_update = .{ .id = id, .state = .done } }));
        if (!json_mode) print("reminder #{d} done\n", .{id});
    } else if (eq(u8, sub, "snooze")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        const mins: u32 = if (rest.len >= 2) (std.fmt.parseInt(u32, rest[1], 10) catch return error.BadArguments) else 60;
        try check(try s.request(.{ .followup_update = .{ .id = id, .snooze_minutes = mins } }));
        if (!json_mode) print("reminder #{d} snoozed {d}m\n", .{ id, mins });
    } else if (eq(u8, sub, "rm") or eq(u8, sub, "delete")) {
        if (rest.len < 1) return error.BadArguments;
        const id = std.fmt.parseInt(u64, rest[0], 10) catch return error.BadArguments;
        try check(try s.request(.{ .followup_remove = .{ .id = id } }));
        if (!json_mode) print("reminder #{d} removed\n", .{id});
    } else return error.BadArguments;
}

fn budgetCommand(s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "show" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "show")) {
        const rep = try s.request(.{ .spend_summary = .{} });
        try check(rep);
        print("{s}\n", .{rep.output});
    } else if (eq(u8, sub, "set")) {
        var pol = s.st.model_policy;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--fast") and i + 1 < rest.len) {
                i += 1;
                pol.fast_model = rest[i];
            } else if (eq(u8, rest[i], "--strong") and i + 1 < rest.len) {
                i += 1;
                pol.strong_model = rest[i];
            } else if (eq(u8, rest[i], "--daily") and i + 1 < rest.len) {
                i += 1;
                pol.daily_budget_usd = std.fmt.parseFloat(f64, rest[i]) catch return error.BadArguments;
            } else if (eq(u8, rest[i], "--monthly") and i + 1 < rest.len) {
                i += 1;
                pol.monthly_budget_usd = std.fmt.parseFloat(f64, rest[i]) catch return error.BadArguments;
            } else return error.BadArguments;
        }
        try check(try s.request(.{ .model_policy_set = pol }));
        if (!json_mode) print("model policy & spend guardrails updated\n", .{});
    } else return error.BadArguments;
}

fn sttCommand(gpa: std.mem.Allocator, s: *Session, a: []const []const u8) !void {
    const eq = std.mem.eql;
    try s.load();
    const sub: []const u8 = if (a.len == 0) "show" else a[0];
    const rest: []const []const u8 = if (a.len == 0) &.{} else a[1..];
    if (eq(u8, sub, "show")) {
        print("{f}\n", .{std.json.fmt(s.st.stt, .{})});
    } else if (eq(u8, sub, "set")) {
        var cfg = s.st.stt;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--enable")) {
                cfg.enabled = true;
            } else if (eq(u8, rest[i], "--disable")) {
                cfg.enabled = false;
            } else if (eq(u8, rest[i], "--backend") and i + 1 < rest.len) {
                i += 1;
                cfg.backend = std.meta.stringToEnum(protocol.types.SttBackend, rest[i]) orelse return error.BadArguments;
            } else if (eq(u8, rest[i], "--bin") and i + 1 < rest.len) {
                i += 1;
                cfg.whisper_bin = rest[i];
            } else if (eq(u8, rest[i], "--model") and i + 1 < rest.len) {
                i += 1;
                cfg.whisper_model = rest[i];
            } else if (eq(u8, rest[i], "--lang") and i + 1 < rest.len) {
                i += 1;
                cfg.language = rest[i];
            } else return error.BadArguments;
        }
        try check(try s.request(.{ .stt_set = cfg }));
        if (!json_mode) print("stt updated (enabled={}, backend={t})\n", .{ cfg.enabled, cfg.backend });
    } else if (eq(u8, sub, "transcribe")) {
        if (rest.len < 1) return error.BadArguments;
        const file_path = rest[0];
        var triage = false;
        var ws_id: u32 = 0;
        var title: []const u8 = "";
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (eq(u8, rest[i], "--triage")) {
                triage = true;
            } else if (eq(u8, rest[i], "--workspace") and i + 1 < rest.len) {
                i += 1;
                ws_id = try resolveWorkspaceArg(&s.st, rest[i]);
            } else if (eq(u8, rest[i], "--title") and i + 1 < rest.len) {
                i += 1;
                title = rest[i];
            } else return error.BadArguments;
        }
        _ = gpa;
        const rep = try s.request(.{ .stt_transcribe = .{
            .workspace = ws_id,
            .file_path = file_path,
            .triage = triage,
            .title = title,
        } });
        try check(rep);
        if (json_mode) {
            print("{f}\n", .{std.json.fmt(.{ .text = rep.output, .chat = rep.chat }, .{})});
        } else {
            print("{s}\n", .{rep.output});
            if (rep.chat) |cid| print("(triage chat {d} started)\n", .{cid});
        }
    } else return error.BadArguments;
}
