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
    \\  master-triggers WS [--waiting] [--errors] [--cost DOLLARS] [--every MINUTES]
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
    \\  memory review [--model M] [--ws ID] [WHAT...]  a new chat checks the notes against the chats and files
    \\                                (as /memory review); each change it makes waits: agentctl approve CHAT
    \\                                (--ws: the workspace of a project note; default: the first with a folder)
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
        _ = try s.request(.{ .subscribe = .{ .all = false } });
        while (!s.have_structure) try s.take(try s.next());
    }

    /// `load`, and the messages of `chat` (its events follow).
    fn loadChat(s: *Session, chat: u32) !void {
        try s.load();
        if (s.st.chat(chat) == null) return error.UnknownChat;
        _ = try s.request(.{ .chat_open = .{ .chat = chat } });
        while (!s.st.chat(chat).?.loaded) try s.take(try s.next());
    }
};

fn num(text: []const u8) !u32 {
    return std.fmt.parseInt(u32, text, 10) catch {
        print("not a number: {s}\n", .{text});
        return error.BadArguments;
    };
}

fn check(rep: protocol.Reply) !void {
    if (rep.ok) {
        if (rep.chat) |c| print("ok (chat {d})\n", .{c}) else print("ok\n", .{});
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
    print("{s}", .{usage});
    return error.BadArguments;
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
    while (i + 1 < args.len and std.mem.startsWith(u8, args[i], "--")) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--server")) server = args[i + 1] else if (std.mem.eql(u8, args[i], "--token")) token = args[i + 1] else break;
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
    if (eq(u8, cmd, "list")) {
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
                print("    {d: >4}  {s}  ({d} turns, ${d:.4}{s})  {s}\n", .{ c.id, c.title, c.turns, c.totalCost(), if (c.cost_unknown) " + unknown" else "", state });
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
        const rep = try s.request(.{ .output_read = .{ .chat = try num(a[0]), .id = a[1], .start = start } });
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
    } else if (eq(u8, cmd, "new-chat") and a.len == 1) {
        try check(try s.request(.{ .chat_create = .{ .workspace = try num(a[0]) } }));
    } else if (eq(u8, cmd, "rename-chat") and a.len == 2) {
        try check(try s.request(.{ .chat_rename = .{ .chat = try num(a[0]), .title = a[1] } }));
    } else if (eq(u8, cmd, "delete-chat") and a.len == 1) {
        try check(try s.request(.{ .chat_delete = .{ .chat = try num(a[0]) } }));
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
        const chat = try num(a[1]);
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
        const chat = try num(a[0]);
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
        const chat = try num(a[0]);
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
        try check(try s.request(.{ .plan_mode = .{ .chat = try num(a[0]), .on = !eq(u8, a[1], "off") } }));
    } else if (eq(u8, cmd, "worktree") and a.len == 2) {
        const chat = try num(a[0]);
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
    } else if (eq(u8, cmd, "stop") and a.len == 1) {
        try check(try s.request(.{ .stop = .{ .chat = try num(a[0]) } }));
    } else if (eq(u8, cmd, "prompt") and a.len >= 2) {
        var model_name: []const u8 = "claude-opus-5-5";
        var imgs: std.ArrayList(protocol.types.Image) = .empty;
        var pa = a;
        while (pa.len >= 3) {
            if (eq(u8, pa[0], "--model")) {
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
        const chat = try num(pa[0]);
        const text = try std.mem.join(gpa, " ", pa[1..]);
        try s.loadChat(chat);
        try check(try s.request(.{ .prompt = .{ .chat = chat, .text = text, .model = model, .images = imgs.items } }));
        try followChat(&s, chat);
    } else {
        print("{s}", .{usage});
        return error.BadArguments;
    }
}
