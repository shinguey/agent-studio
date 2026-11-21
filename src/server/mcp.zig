//! An MCP client (Model Context Protocol), JSON-RPC 2.0 over:
//!
//! - stdio: a process the client starts, one message per line;
//! - Streamable HTTP: argv[0] is the server's URL (http:// or https://),
//!   the other arguments "Header: value" (e.g. an Authorization header).
//!   Each message is a POST; the answer comes as JSON or as an SSE stream
//!   (with the server's notifications and requests before it); the session
//!   id the server gives at `initialize` goes with every later request. The
//!   server's own messages between requests come on a GET stream, when it
//!   offers one.
//!
//! A `Client` does the handshake (initialize, then notifications/initialized),
//! lists the tools (all pages), and then serves tool calls. All of that runs
//! on a task of its own: the worker only looks at `state` and the calls'
//! results, so the agent loop never waits on a server.
//!
//! From the server: `ping` and `roots/list` (the workspace folder) are
//! answered; `notifications/tools/list_changed` lists the tools again (the
//! worker reports them anew); `elicitation/create` (a form for the user) is
//! held until the worker shows it and the user answers (`takeForm`,
//! `answerForm`); `notifications/progress` goes onto its call; sampling is
//! refused (method not found). A tool that must run as a task (MCP tasks,
//! taskSupport "required") is called with `task`, then its result is asked
//! with tasks/result (the server answers it when the task ends; its forms
//! and progress come meanwhile); Stop sends tasks/cancel. A server with
//! resources gets two more tools for the model:
//! list_resources and read_resource. Prompts are not used.
//!
//! A stdio server and what it starts are killed with the client (a job object
//! on Windows: `npx` starts `node`, which must go too).

const std = @import("std");
const heap = @import("heap");
const builtin = @import("builtin");
const Io = std.Io;
const protocol = @import("protocol");
const tools = @import("tools.zig");

const types = protocol.types;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.mcp);

pub const protocol_version = "2025-06-18";

pub const State = enum(u8) { starting, ready, failed };

/// A URL: the Streamable HTTP transport.
pub fn isUrl(s: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(s, "http://") or std.ascii.startsWithIgnoreCase(s, "https://");
}

pub const Client = struct {
    /// Thread-safe (smp): used by the client's task and by the worker.
    gpa: Allocator,
    io: Io,
    name: []const u8,
    argv: []const []const u8,
    /// Where it runs ("": the worker's folder); its root for the server.
    cwd: []const u8,
    /// The variables it gets for itself (types.McpServer.env).
    env: []const []const u8 = &.{},
    /// Their values when it started (tools.envSignature): started again when
    /// a value changes (the secret store).
    env_sig: u64 = 0,
    /// A worktree's copy: in the values of its own variables (`env`), the
    /// workspace's folder (`path_from`) is made the worktree's (`path_to`).
    path_from: []const u8 = "",
    path_to: []const u8 = "",
    /// Streamable HTTP (argv[0] is the URL).
    http: bool = false,
    state: std.atomic.Value(State) = .init(.starting),
    /// Set before `state` leaves .starting: "ready", or what went wrong.
    status: []const u8 = "",
    /// Its tools (valid once ready; replaced when they change: `getDefs`).
    defs: []const types.McpTool = &.{},
    /// The tools changed since the worker reported them.
    changed: std.atomic.Value(bool) = .init(false),
    /// Worker side: the state was reported to the hub.
    reported: bool = false,
    started_at: Io.Timestamp,
    /// The server has resources (two tools are added for them).
    resources: bool = false,

    child: ?std.process.Child = null,
    kill_handle: ?tools.KillHandle = null,
    writer: Io.File.Writer = undefined,
    wbuf: [16 * 1024]u8 = undefined,
    /// Writing to the server, the pending calls, the process, the session,
    /// the tools.
    lock: Io.Mutex = .init,
    pending: std.ArrayList(*Call) = .empty,
    next_id: u64 = 100,
    stopped: bool = false,
    future: Io.Future(void) = undefined,
    /// HTTP: the session id the server gave.
    session: []const u8 = "",
    /// HTTP: the messages on their way, each POST on a task of its own.
    posts: std.ArrayList(*Post) = .empty,
    /// Listing the tools again (after list_changed): the request's id, the
    /// tools so far.
    relist_id: u64 = 0,
    relist: std.ArrayList(types.McpTool) = .empty,
    /// Forms the server asked for, not yet taken by the worker.
    forms: std.ArrayList(Form) = .empty,

    /// Starts the server (or connects to it) on a task of its own.
    pub fn start(gpa: Allocator, io: Io, name: []const u8, argv: []const []const u8, cwd: []const u8) !*Client {
        return startWith(gpa, io, name, argv, cwd, &.{});
    }

    /// `env`: the variables it gets for itself ("NAME" or "NAME=FROM", from
    /// the worker's environment: tools.mcpEnviron).
    pub fn startWith(gpa: Allocator, io: Io, name: []const u8, argv: []const []const u8, cwd: []const u8, env: []const []const u8) !*Client {
        return startIn(gpa, io, name, argv, cwd, env, "", "");
    }

    /// As startWith, for a worktree: `from` (the workspace's folder) in its
    /// own variables' values becomes `to` (the worktree's).
    pub fn startIn(gpa: Allocator, io: Io, name: []const u8, argv: []const []const u8, cwd: []const u8, env: []const []const u8, from: []const u8, to: []const u8) !*Client {
        const c = try gpa.create(Client);
        const owned = try dupeArgv(gpa, argv);
        const http = owned.len > 0 and isUrl(owned[0]);
        // a relative program path is relative to us, not to `cwd`
        if (!http and owned.len > 0 and std.mem.indexOfAny(u8, owned[0], "/\\") != null and !std.fs.path.isAbsolute(owned[0])) {
            if (Io.Dir.cwd().realPathFileAlloc(io, owned[0], gpa)) |abs| {
                @constCast(owned)[0] = abs;
            } else |_| {}
        }
        c.* = .{
            .gpa = gpa,
            .io = io,
            .name = try gpa.dupe(u8, name),
            .argv = owned,
            .cwd = try gpa.dupe(u8, cwd),
            .env = try dupeArgv(gpa, env),
            .env_sig = tools.envSignature(env),
            .path_from = try gpa.dupe(u8, from),
            .path_to = try gpa.dupe(u8, to),
            .http = http,
            .started_at = Io.Clock.awake.now(io),
        };
        c.future = try io.concurrent(run, .{c});
        return c;
    }

    pub fn getState(c: *Client) State {
        return c.state.load(.acquire);
    }

    /// Its tools now (they may change while it runs).
    pub fn getDefs(c: *Client) []const types.McpTool {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        return c.defs;
    }

    /// Seconds since `start`.
    pub fn age(c: *Client) f64 {
        const d = c.started_at.durationTo(Io.Clock.awake.now(c.io));
        return @as(f64, @floatFromInt(d.nanoseconds)) / 1e9;
    }

    /// Kills the server (stdio); pending calls fail. The task ends soon
    /// after (`join`).
    pub fn stop(c: *Client) void {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        c.stopped = true;
        if (c.kill_handle) |h| h.kill();
    }

    fn isStopped(c: *Client) bool {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        return c.stopped;
    }

    /// Waits for the task (after `stop`). HTTP: its requests are cancelled.
    pub fn join(c: *Client) void {
        if (c.http) c.future.cancel(c.io) else c.future.await(c.io);
    }

    /// Calls a tool (the server's own name for it; "resources/list" and
    /// "resources/read" for the resource tools). `args`: a JSON object.
    pub fn callTool(c: *Client, tool: []const u8, args: []const u8) !*Call {
        return c.callToolAs(tool, args, false);
    }

    /// `raw`: the result is the MCP result itself, as JSON, whole (for a
    /// script: script_bridge.zig), not text for the model.
    pub fn callToolAs(c: *Client, tool: []const u8, args: []const u8, raw: bool) !*Call {
        const call = try c.gpa.create(Call);
        call.* = .{ .client = c, .arena = .init(c.gpa), .raw = raw };
        const a = call.arena.allocator();
        const trimmed = std.mem.trim(u8, args, " \t\r\n");
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, if (trimmed.len == 0) "{}" else trimmed, .{}) catch {
            call.finishWith("the input is not JSON", true);
            return call;
        };
        if (parsed != .object) {
            call.finishWith("the input must be a JSON object", true);
            return call;
        }
        const args_json = try std.json.Stringify.valueAlloc(a, parsed, .{});

        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        if (c.getState() != .ready or c.stopped) {
            call.finishWith("the MCP server is not running", true);
            return call;
        }
        call.id = c.next_id;
        c.next_id += 1;
        try c.pending.append(c.gpa, call);
        const as_task = for (c.defs) |d| {
            if (std.mem.eql(u8, d.tool, tool)) break d.task;
        } else false;
        const task_param: []const u8 = if (as_task) ",\"task\":{\"ttl\":3600000}" else "";
        const msg = if (std.mem.startsWith(u8, tool, "resources/"))
            try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ call.id, std.json.fmt(tool, .{}), args_json })
        else
            try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":{f},\"arguments\":{s}{s},\"_meta\":{{\"progressToken\":{d}}}}}}}", .{ call.id, std.json.fmt(tool, .{}), args_json, task_param, call.id });
        c.sendLocked(msg) catch {
            c.removePendingLocked(call);
            call.finishWith("cannot write to the MCP server", true);
        };
        return call;
    }

    // -----------------------------------------------------------------------
    //  The client's task
    // -----------------------------------------------------------------------

    fn run(c: *Client) void {
        c.serve() catch |err| {
            if (err != error.Canceled) c.fail(std.fmt.allocPrint(c.gpa, "{t}", .{err}) catch "failed");
        };
        // the server is gone: no call will get an answer
        c.lock.lockUncancelable(c.io);
        const was_ready = c.getState() == .ready;
        for (c.pending.items) |call| call.finishWith("the MCP server exited", true);
        c.pending.clearRetainingCapacity();
        if (c.kill_handle) |h| {
            h.kill();
            h.deinit();
        }
        c.kill_handle = null;
        const was_stopped = c.stopped;
        c.stopped = true;
        const posts = c.posts.toOwnedSlice(c.gpa) catch &.{};
        c.lock.unlock(c.io);
        for (posts) |p| {
            p.future.cancel(c.io);
            c.gpa.free(p.body);
            c.gpa.destroy(p);
        }
        if (was_ready) c.fail(if (was_stopped) "stopped" else if (c.http) "disconnected" else "exited");
        if (c.child) |*ch| _ = ch.wait(c.io) catch {};
    }

    fn fail(c: *Client, why: []const u8) void {
        if (c.getState() == .failed) return;
        c.status = why;
        c.state.store(.failed, .release);
    }

    fn serve(c: *Client) !void {
        const io = c.io;
        var reader: Io.File.Reader = undefined;
        var r: ?*Io.Reader = null;
        var buf: []u8 = &.{};
        defer if (buf.len > 0) c.gpa.free(buf);
        // a header's "${NAME}" that is not set: said at once, not at each request
        if (c.http) {
            var scratch: std.heap.ArenaAllocator = .init(c.gpa);
            defer scratch.deinit();
            for (c.argv[1..]) |h| {
                var missing: []const u8 = "";
                _ = try tools.expandEnv(scratch.allocator(), h, c.env, &missing);
                if (missing.len > 0) {
                    c.fail(try std.fmt.allocPrint(c.gpa, "{s} is not set: store its value (MCP panel, or agentctl mcp-secret) or set it in the agent server's environment", .{missing}));
                    return;
                }
            }
        }
        if (!c.http) {
            var env_arena: std.heap.ArenaAllocator = .init(c.gpa);
            defer env_arena.deinit();
            var missing: []const u8 = "";
            const environ = try tools.mcpEnviron(env_arena.allocator(), c.env, &missing);
            if (missing.len > 0) {
                c.fail(try std.fmt.allocPrint(c.gpa, "{s} is not set: store its value (MCP panel, or agentctl mcp-secret) or set it in the agent server's environment", .{missing}));
                return;
            }
            // a worktree's copy: its own variables name the worktree's folder
            // (with variables of its own, the map is ours: a copy)
            if (c.path_from.len > 0 and c.env.len > 0) if (environ) |m0| {
                const m = @constCast(m0);
                const a = env_arena.allocator();
                for (c.env) |e| {
                    const name = protocol.types.envEntry(e).name;
                    const v = m.get(name) orelse continue;
                    m.put(name, try tools.rewritePath(a, v, c.path_from, c.path_to)) catch {};
                }
            };
            c.child = std.process.spawn(io, .{
                .environ_map = environ,
                .argv = c.argv,
                .cwd = if (c.cwd.len > 0) .{ .path = c.cwd } else .inherit,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
                .start_suspended = builtin.os.tag == .windows,
                .create_no_window = true,
                .pgid = if (builtin.os.tag == .windows) null else 0,
            }) catch |err| {
                c.fail(try std.fmt.allocPrint(c.gpa, "cannot start {s}: {t}", .{ c.argv[0], err }));
                return;
            };
            {
                c.lock.lockUncancelable(io);
                defer c.lock.unlock(io);
                c.kill_handle = tools.KillHandle.init(&c.child.?);
                c.writer = c.child.?.stdin.?.writerStreaming(io, &c.wbuf);
                if (c.stopped) if (c.kill_handle) |h| h.kill();
            }
            buf = try c.gpa.alloc(u8, 16 << 20);
            reader = c.child.?.stdout.?.readerStreaming(io, buf);
            r = &reader.interface;
        }

        // handshake
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const init_result = try c.rpc(r, a, 1, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"" ++ protocol_version ++
            "\",\"capabilities\":{\"roots\":{\"listChanged\":false},\"elicitation\":{}},\"clientInfo\":{\"name\":\"agent-studio\",\"version\":\"0.1\"}}}");
        if (init_result.object.get("protocolVersion")) |v| if (v == .string) log.info("{s}: protocol {s}", .{ c.name, v.string });
        if (init_result.object.get("capabilities")) |caps| if (caps == .object) {
            c.resources = caps.object.get("resources") != null;
        };
        try c.notify(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

        // the tools, page by page
        var defs: std.ArrayList(types.McpTool) = .empty;
        var cursor: ?[]const u8 = null;
        var id: u64 = 2;
        while (true) : (id += 1) {
            const msg = if (cursor) |cur|
                try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{\"cursor\":{f}}}}}", .{ id, std.json.fmt(cur, .{}) })
            else
                try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\"}}", .{id});
            const res = try c.rpc(r, a, id, msg);
            cursor = try c.addTools(res, &defs);
            if (cursor == null or id > 50) break;
        }
        if (c.resources) try c.addResourceTools(&defs);
        {
            c.lock.lockUncancelable(io);
            defer c.lock.unlock(io);
            // tools announced during the handshake (list_changed, e.g. those a
            // server adds once it knows our capabilities): a newer listing
            // that is done wins; one still coming replaces this one later
            if (!c.changed.load(.acquire)) c.defs = defs.items;
        }
        c.status = "ready";
        c.state.store(.ready, .release);
        log.info("{s}: ready, {d} tools", .{ c.name, c.defs.len });

        if (c.http) return c.httpListen();

        // then: answers to the calls, requests and notifications
        while (true) {
            _ = arena.reset(.retain_capacity);
            const line = r.?.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            const msg = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
            c.dispatch(msg, a);
        }
    }

    /// The tools of a tools/list result into `defs`; the next page's cursor.
    fn addTools(c: *Client, res: std.json.Value, defs: *std.ArrayList(types.McpTool)) !?[]const u8 {
        const list = res.object.get("tools") orelse return null;
        if (list != .array) return null;
        for (list.array.items) |t| {
            if (t != .object) continue;
            try defs.append(c.gpa, try c.toolDef(t, defs.items));
        }
        if (res.object.get("nextCursor")) |nc| {
            if (nc == .string and nc.string.len > 0) return try c.gpa.dupe(u8, nc.string);
        }
        return null;
    }

    fn addResourceTools(c: *Client, defs: *std.ArrayList(types.McpTool)) !void {
        try defs.append(c.gpa, .{
            .name = try apiName(c.gpa, c.name, "list_resources", defs.items),
            .tool = "resources/list",
            .description = try std.fmt.allocPrint(c.gpa, "Lists the resources the MCP server '{s}' offers (documents, files, data): their URI, name and type. Read one with read_resource.", .{c.name}),
            .input_schema = "{\"type\":\"object\",\"properties\":{}}",
            .read_only = true,
        });
        try defs.append(c.gpa, .{
            .name = try apiName(c.gpa, c.name, "read_resource", defs.items),
            .tool = "resources/read",
            .description = try std.fmt.allocPrint(c.gpa, "Reads a resource of the MCP server '{s}' by its URI (see list_resources).", .{c.name}),
            .input_schema = "{\"type\":\"object\",\"properties\":{\"uri\":{\"type\":\"string\",\"description\":\"The resource's URI\"}},\"required\":[\"uri\"]}",
            .read_only = true,
        });
    }

    /// A request of ours, during the handshake: its result.
    fn rpc(c: *Client, r: ?*Io.Reader, a: Allocator, id: u64, msg: []const u8) !std.json.Value {
        if (!c.http) {
            try c.write(msg);
            return c.waitResponse(r.?, a, id);
        }
        const msgs = try c.post(a, msg);
        var found: ?std.json.Value = null;
        for (msgs) |m| {
            if (m != .object) continue;
            if (m.object.get("method") == null and idOf(m) == id) found = m else c.dispatch(m, a);
        }
        return c.resultOf(found orelse return error.BadResponse);
    }

    fn resultOf(c: *Client, msg: std.json.Value) !std.json.Value {
        if (msg.object.get("error")) |e| {
            c.fail(try std.fmt.allocPrint(c.gpa, "error from the server: {s}", .{errorMessage(e)}));
            return error.ServerError;
        }
        const res = msg.object.get("result") orelse return error.BadResponse;
        if (res != .object) return error.BadResponse;
        return res;
    }

    fn notify(c: *Client, a: Allocator, msg: []const u8) !void {
        if (c.http) {
            for (try c.post(a, msg)) |m| c.dispatch(m, a);
        } else try c.write(msg);
    }

    /// Reads until the answer to request `id`; handles what comes before.
    fn waitResponse(c: *Client, r: *Io.Reader, a: Allocator, id: u64) !std.json.Value {
        while (true) {
            const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => return error.ServerExited,
                else => |e| return e,
            };
            const msg = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
            if (msg != .object) continue;
            if (msg.object.get("method") == null and idOf(msg) == id) return c.resultOf(msg);
            c.dispatch(msg, a);
        }
    }

    /// A message from the server: a request, a notification, or the answer
    /// to one of our calls (or to a new listing of the tools).
    fn dispatch(c: *Client, msg: std.json.Value, a: Allocator) void {
        if (msg != .object) return;
        const method = msg.object.get("method");
        const id_v = msg.object.get("id");
        if (method) |m| {
            const name = if (m == .string) m.string else "";
            const id = id_v orelse {
                // a notification
                if (std.mem.eql(u8, name, "notifications/tools/list_changed")) c.startRelist();
                if (std.mem.eql(u8, name, "notifications/progress")) c.onProgress(msg.object.get("params") orelse .null);
                return;
            };
            // a request from the server
            const id_json = std.json.Stringify.valueAlloc(a, id, .{}) catch return;
            const reply = if (std.mem.eql(u8, name, "ping"))
                std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_json}) catch return
            else if (std.mem.eql(u8, name, "elicitation/create")) {
                // held for the user: answered later (answerForm)
                const params = msg.object.get("params") orelse .null;
                const schema = if (params == .object) params.object.get("requestedSchema") orelse .null else .null;
                c.lock.lockUncancelable(c.io);
                defer c.lock.unlock(c.io);
                c.forms.append(c.gpa, .{
                    .id_json = c.gpa.dupe(u8, id_json) catch return,
                    .message = c.gpa.dupe(u8, jsonStr(params, "message")) catch "",
                    .schema = std.json.Stringify.valueAlloc(c.gpa, schema, .{}) catch "{}",
                }) catch {};
                return;
            } else if (std.mem.eql(u8, name, "roots/list"))
                std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"roots\":{s}}}}}", .{ id_json, c.rootsJson(a) }) catch return
            else
                std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id_json}) catch return;
            c.write(reply) catch {};
            return;
        }
        const id = idOf(msg) orelse return;
        c.lock.lockUncancelable(c.io);
        if (id == c.relist_id and c.relist_id != 0) {
            c.lock.unlock(c.io);
            c.onRelist(msg, a);
            return;
        }
        defer c.lock.unlock(c.io);
        // the answer to a call
        for (c.pending.items) |call| {
            if (call.id != id) continue;
            c.removePendingLocked(call);
            // a task was made: its result, when it ends (tasks/result waits)
            if (call.task_id.len == 0) if (taskId(msg)) |task_id| {
                call.task_id = call.arena.allocator().dupe(u8, task_id) catch "";
                call.id = c.next_id;
                c.next_id += 1;
                c.pending.append(c.gpa, call) catch {};
                const req = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tasks/result\",\"params\":{{\"taskId\":{f}}}}}", .{ call.id, std.json.fmt(call.task_id, .{}) }) catch return;
                c.sendLocked(req) catch {
                    c.removePendingLocked(call);
                    call.finishWith("cannot write to the MCP server", true);
                };
                return;
            };
            call.finishFrom(msg);
            return;
        }
    }

    /// A form the server asked for (the worker shows it once).
    pub fn takeForm(c: *Client) ?Form {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        if (c.forms.items.len == 0) return null;
        return c.forms.orderedRemove(0);
    }

    /// The user's answer to a form: "accept" with `content` (a JSON object),
    /// "decline", or "cancel".
    pub fn answerForm(c: *Client, id_json: []const u8, action: []const u8, content: []const u8) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(c.gpa);
        buf.print(c.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"action\":\"{s}\"", .{ id_json, action }) catch return;
        if (std.mem.eql(u8, action, "accept")) buf.print(c.gpa, ",\"content\":{s}", .{content}) catch return;
        buf.appendSlice(c.gpa, "}}") catch return;
        c.write(buf.items) catch {};
    }

    /// "2/3: Step 2 done": onto the call it is about (its token is its id).
    fn onProgress(c: *Client, params: std.json.Value) void {
        if (params != .object) return;
        const token = params.object.get("progressToken") orelse return;
        const id: u64 = switch (token) {
            .integer => |i| if (i >= 0) @intCast(i) else return,
            else => return,
        };
        const num = struct {
            fn get(v: ?std.json.Value) ?f64 {
                const x = v orelse return null;
                return switch (x) {
                    .integer => |i| @floatFromInt(i),
                    .float => |fl| fl,
                    else => null,
                };
            }
        }.get;
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        for (c.pending.items) |call| {
            if (call.id != id) continue;
            var w: std.Io.Writer = .fixed(&call.progress);
            if (num(params.object.get("progress"))) |p| {
                if (num(params.object.get("total"))) |t| w.print("{d}/{d}", .{ p, t }) catch {} else w.print("{d}", .{p}) catch {};
            }
            const text = jsonStr(params, "message");
            if (text.len > 0) w.print("{s}{s}", .{ if (w.end > 0) ": " else "", text }) catch {};
            call.progress_len = w.end;
            return;
        }
    }

    /// The workspace folder as the client's one root.
    fn rootsJson(c: *Client, a: Allocator) []const u8 {
        if (c.cwd.len == 0) return "[]";
        var uri: std.ArrayList(u8) = .empty;
        uri.appendSlice(a, "file://") catch return "[]";
        if (c.cwd[0] != '/') uri.append(a, '/') catch {};
        for (c.cwd) |ch| switch (ch) {
            '\\' => uri.append(a, '/') catch {},
            ' ' => uri.appendSlice(a, "%20") catch {},
            '%' => uri.appendSlice(a, "%25") catch {},
            '#' => uri.appendSlice(a, "%23") catch {},
            '?' => uri.appendSlice(a, "%3F") catch {},
            else => uri.append(a, ch) catch {},
        };
        const base = std.fs.path.basename(c.cwd);
        return std.fmt.allocPrint(a, "[{{\"uri\":{f},\"name\":{f}}}]", .{ std.json.fmt(uri.items, .{}), std.json.fmt(base, .{}) }) catch "[]";
    }

    /// The server's tools changed: list them again (all pages).
    fn startRelist(c: *Client) void {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        if (c.stopped) return;
        c.relist.clearRetainingCapacity();
        c.relist_id = c.next_id;
        c.next_id += 1;
        var buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\"}}", .{c.relist_id}) catch return;
        c.sendLocked(msg) catch {};
    }

    fn onRelist(c: *Client, msg: std.json.Value, a: Allocator) void {
        // a failed listing keeps the tools as they were (the server runs on)
        const res = msg.object.get("result") orelse .null;
        if (msg.object.get("error") != null or res != .object) {
            c.lock.lockUncancelable(c.io);
            c.relist_id = 0;
            c.lock.unlock(c.io);
            return;
        }
        const cursor = c.addTools(res, &c.relist) catch null;
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        if (cursor) |cur| {
            c.relist_id = c.next_id;
            c.next_id += 1;
            const next = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{\"cursor\":{f}}}}}", .{ c.relist_id, std.json.fmt(cur, .{}) }) catch return;
            c.sendLocked(next) catch {};
            return;
        }
        c.relist_id = 0;
        if (c.resources) c.addResourceTools(&c.relist) catch {};
        c.defs = c.relist.toOwnedSlice(c.gpa) catch return;
        c.changed.store(true, .release);
        log.info("{s}: tools changed, {d} now", .{ c.name, c.defs.len });
    }

    fn toolDef(c: *Client, t: std.json.Value, taken: []const types.McpTool) !types.McpTool {
        const tool = if (t.object.get("name")) |n| (if (n == .string) n.string else "tool") else "tool";
        var read_only = false;
        if (t.object.get("annotations")) |an| if (an == .object) {
            if (an.object.get("readOnlyHint")) |ro| read_only = ro == .bool and ro.bool;
        };
        const task = if (t.object.get("execution")) |ex| std.mem.eql(u8, jsonStr(ex, "taskSupport"), "required") else false;
        return .{
            .name = try apiName(c.gpa, c.name, tool, taken),
            .tool = try c.gpa.dupe(u8, tool),
            .description = if (t.object.get("description")) |d| (if (d == .string) try c.gpa.dupe(u8, d.string) else "") else "",
            .input_schema = if (t.object.get("inputSchema")) |s| try std.json.Stringify.valueAlloc(c.gpa, s, .{}) else "{}",
            .read_only = read_only,
            .task = task,
        };
    }

    fn write(c: *Client, line: []const u8) !void {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        try c.sendLocked(line);
    }

    /// A message to the server: a line on stdin, or a POST (on its own task).
    fn sendLocked(c: *Client, line: []const u8) !void {
        if (c.stopped) return error.Stopped;
        if (c.http) return c.postAsyncLocked(line);
        try c.writer.interface.writeAll(line);
        try c.writer.interface.writeByte('\n');
        try c.writer.interface.flush();
    }

    fn removePendingLocked(c: *Client, call: *Call) void {
        for (c.pending.items, 0..) |x, i| if (x == call) {
            _ = c.pending.swapRemove(i);
            return;
        };
    }

    // -----------------------------------------------------------------------
    //  Streamable HTTP
    // -----------------------------------------------------------------------

    /// POSTs `line` on a task of its own; what comes back is dispatched.
    fn postAsyncLocked(c: *Client, line: []const u8) !void {
        // the ones that ended are freed
        var i: usize = 0;
        while (i < c.posts.items.len) {
            const p = c.posts.items[i];
            if (p.done.load(.acquire)) {
                p.future.await(c.io);
                c.gpa.free(p.body);
                c.gpa.destroy(p);
                _ = c.posts.swapRemove(i);
            } else i += 1;
        }
        const p = try c.gpa.create(Post);
        p.* = .{ .client = c, .body = try c.gpa.dupe(u8, line) };
        try c.posts.append(c.gpa, p);
        p.future = c.io.concurrent(Post.run, .{p}) catch |err| {
            _ = c.posts.pop();
            c.gpa.free(p.body);
            c.gpa.destroy(p);
            return err;
        };
    }

    /// One HTTP exchange: the messages of the answer (none for 202).
    fn post(c: *Client, a: Allocator, body: []const u8) ![]std.json.Value {
        return c.exchange(a, .POST, body, null);
    }

    /// POST (a message) or GET (the server's stream). `each`: called for each
    /// message as it comes (GET), else they are returned.
    fn exchange(c: *Client, a: Allocator, method: std.http.Method, body: []const u8, each: ?*const fn (*Client, std.json.Value, Allocator) void) ![]std.json.Value {
        var client: std.http.Client = .{ .allocator = c.gpa, .io = c.io };
        defer client.deinit();
        const uri = try std.Uri.parse(c.argv[0]);
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(a, .{ .name = "accept", .value = if (method == .GET) "text/event-stream" else "application/json, text/event-stream" });
        try headers.append(a, .{ .name = "mcp-protocol-version", .value = protocol_version });
        {
            c.lock.lockUncancelable(c.io);
            defer c.lock.unlock(c.io);
            if (c.session.len > 0) try headers.append(a, .{ .name = "mcp-session-id", .value = try a.dupe(u8, c.session) });
        }
        for (c.argv[1..]) |h| {
            const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
            // "${NAME}": a variable of its `env` (the token is not in the config)
            var missing: []const u8 = "";
            const value = try tools.expandEnv(a, std.mem.trim(u8, h[colon + 1 ..], " "), c.env, &missing);
            if (missing.len > 0) return error.EnvNotSet;
            try headers.append(a, .{ .name = std.mem.trim(u8, h[0..colon], " "), .value = value });
        }
        var req = try client.request(method, uri, .{
            .keep_alive = false,
            // never follow a redirect: the headers (a token) must not go elsewhere
            .redirect_behavior = .unhandled,
            .headers = .{ .content_type = if (method == .POST) .{ .override = "application/json" } else .omit, .accept_encoding = .omit },
            .extra_headers = headers.items,
        });
        defer req.deinit();
        if (method == .POST) {
            req.transfer_encoding = .{ .content_length = body.len };
            try req.sendBodyComplete(@constCast(body));
        } else try req.sendBodiless();
        var redirect_buf: [1024]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);
        const status = @intFromEnum(response.head.status);
        // the head's bytes are not valid once the body is read
        var sse = false;
        {
            var it = std.http.HeaderIterator.init(response.head.bytes);
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                    const v = std.mem.trim(u8, h.value, " ");
                    c.lock.lockUncancelable(c.io);
                    defer c.lock.unlock(c.io);
                    if (!std.mem.eql(u8, c.session, v)) c.session = try c.gpa.dupe(u8, v);
                }
                if (std.ascii.eqlIgnoreCase(h.name, "content-type")) sse = std.mem.indexOf(u8, h.value, "text/event-stream") != null;
            }
        }
        var transfer_buf: [16 * 1024]u8 = undefined;
        const r = response.reader(&transfer_buf);
        if (status == 202 or status == 204) return &.{};
        if (status >= 300) {
            const text = r.allocRemaining(a, .limited(2048)) catch "";
            log.warn("{s}: HTTP {d}: {s}", .{ c.name, status, text });
            return if (status == 404) error.SessionExpired else if (status == 401 or status == 403) error.Unauthorized else if (status == 405) error.MethodNotAllowed else error.HttpError;
        }
        var msgs: std.ArrayList(std.json.Value) = .empty;
        if (!sse) {
            const text = try r.allocRemaining(a, .limited(16 << 20));
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.BadResponse;
            if (v == .array) try msgs.appendSlice(a, v.array.items) else try msgs.append(a, v);
            return msgs.items;
        }
        // SSE: each event's data is a message
        var data: std.ArrayList(u8) = .empty;
        while (true) {
            const raw = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            const line = std.mem.trimEnd(u8, raw, "\r\n");
            if (line.len == 0) {
                if (data.items.len > 0) {
                    if (std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, data.items), .{})) |v| {
                        if (each) |f| f(c, v, a) else try msgs.append(a, v);
                    } else |_| {}
                    data.clearRetainingCapacity();
                }
                continue;
            }
            if (std.mem.startsWith(u8, line, "data:")) {
                if (data.items.len > 0) try data.append(a, '\n');
                try data.appendSlice(a, std.mem.trimStart(u8, line[5..], " "));
            }
        }
        if (data.items.len > 0) {
            if (std.json.parseFromSliceLeaky(std.json.Value, a, data.items, .{})) |v| {
                if (each) |f| f(c, v, a) else try msgs.append(a, v);
            } else |_| {}
        }
        return msgs.items;
    }

    /// After the handshake: the server's own messages on a GET stream, if it
    /// has one; else nothing to do until the client stops.
    fn httpListen(c: *Client) !void {
        var tries: u32 = 0;
        while (!c.isStopped()) : (tries += 1) {
            var arena: std.heap.ArenaAllocator = .init(c.gpa);
            defer arena.deinit();
            const ok = if (c.exchange(arena.allocator(), .GET, "", dispatchFn)) |_| true else |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.MethodNotAllowed => false,
                else => blk: {
                    log.info("{s}: no GET stream ({t})", .{ c.name, err });
                    break :blk false;
                },
            };
            if (!ok or tries > 100) break;
            // the stream ended: open it again after a while
            try c.io.sleep(.fromSeconds(2), .awake);
        }
        while (!c.isStopped()) try c.io.sleep(.fromMilliseconds(250), .awake);
    }

    fn dispatchFn(c: *Client, msg: std.json.Value, a: Allocator) void {
        c.dispatch(msg, a);
    }
};

/// A form a server asked the user to fill (elicitation/create).
pub const Form = struct {
    /// The request's id, as JSON (the answer refers to it).
    id_json: []const u8,
    message: []const u8,
    /// requestedSchema: a flat object of string / number / boolean / enum.
    schema: []const u8,
};

/// A message POSTed on a task of its own.
const Post = struct {
    client: *Client,
    body: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    future: Io.Future(void) = undefined,

    fn run(p: *Post) void {
        defer p.done.store(true, .release);
        const c = p.client;
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const msgs = c.post(a, p.body) catch |err| {
            if (err == error.Canceled) return;
            // a call that will get no answer fails now
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, p.body, .{}) catch return;
            if (v != .object or v.object.get("method") == null) return;
            const id = idOf(v) orelse return;
            c.lock.lockUncancelable(c.io);
            defer c.lock.unlock(c.io);
            for (c.pending.items) |call| {
                if (call.id != id) continue;
                c.removePendingLocked(call);
                call.finishWith(std.fmt.allocPrint(call.arena.allocator(), "the MCP server did not answer: {t}", .{err}) catch "the MCP server did not answer", true);
                return;
            }
            return;
        };
        for (msgs) |m| c.dispatch(m, a);
    }
};

/// A CreateTaskResult's task id (a call made a task, not yet a result).
fn taskId(msg: std.json.Value) ?[]const u8 {
    const res = msg.object.get("result") orelse return null;
    if (res != .object or res.object.get("content") != null) return null;
    const task = res.object.get("task") orelse return null;
    const id = jsonStr(task, "taskId");
    return if (id.len > 0) id else null;
}

fn idOf(msg: std.json.Value) ?u64 {
    const v = msg.object.get("id") orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}

fn errorMessage(e: std.json.Value) []const u8 {
    if (e == .object) if (e.object.get("message")) |m| if (m == .string) return m.string;
    return "unknown error";
}

fn dupeArgv(gpa: Allocator, argv: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, argv.len);
    for (argv, out) |s, *d| d.* = try gpa.dupe(u8, s);
    return out;
}

/// One call (tools/call, or resources/list / read): done once the server
/// answered (or it failed).
pub const Call = struct {
    client: *Client,
    id: u64 = 0,
    arena: std.heap.ArenaAllocator,
    done: std.atomic.Value(bool) = .init(false),
    result: tools.Result = .{ .output = "" },
    /// A tool run as a task: its id (then the call waits on tasks/result).
    task_id: []const u8 = "",
    /// The answer as the server gave it (`result` as JSON in `output`, not
    /// cut, no images apart): for a script.
    raw: bool = false,
    /// notifications/progress for it (under the client's lock).
    progress: [160]u8 = undefined,
    progress_len: usize = 0,

    pub fn isDone(call: *Call) bool {
        return call.done.load(.acquire);
    }

    /// Asks the server to give up (notifications/cancelled); fails at once.
    pub fn cancel(call: *Call) void {
        const c = call.client;
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        if (call.isDone()) return;
        c.removePendingLocked(call);
        const msg = if (call.task_id.len > 0) blk: {
            const id = c.next_id;
            c.next_id += 1;
            break :blk std.fmt.allocPrint(call.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tasks/cancel\",\"params\":{{\"taskId\":{f}}}}}", .{ id, std.json.fmt(call.task_id, .{}) }) catch "";
        } else std.fmt.allocPrint(call.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"stopped by the user\"}}}}", .{call.id}) catch "";
        if (msg.len > 0) c.sendLocked(msg) catch {};
        call.finishWith("cancelled", true);
    }

    /// Frees it (once done).
    pub fn finish(call: *Call) void {
        const gpa = call.client.gpa;
        // (a saved answer nobody took: the call was dropped)
        if (call.result.saved) |x| std.Io.Dir.cwd().deleteFile(call.client.io, x.file) catch {};
        call.arena.deinit();
        gpa.destroy(call);
    }

    fn finishWith(call: *Call, text: []const u8, failed: bool) void {
        call.result = .{ .output = call.arena.allocator().dupe(u8, text) catch "", .failed = failed };
        call.done.store(true, .release);
    }

    /// The text of the answer: the text parts of `content` (the others
    /// described: resource links with their URI, embedded resources, audio),
    /// its images apart (for the model), a list of resources, or the contents
    /// of one.
    fn finishFrom(call: *Call, msg: std.json.Value) void {
        const a = call.arena.allocator();
        if (msg.object.get("error")) |e| {
            call.finishWith(std.fmt.allocPrint(a, "MCP error: {s}", .{errorMessage(e)}) catch "MCP error", true);
            return;
        }
        const res = msg.object.get("result") orelse return call.finishWith("no result", true);
        if (res != .object) return call.finishWith("no result", true);
        if (call.raw) {
            const json = std.json.Stringify.valueAlloc(a, res, .{}) catch return call.finishWith("out of memory", true);
            call.result = .{ .output = json };
            call.done.store(true, .release);
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        // resources/list
        if (res.object.get("resources")) |list| if (list == .array) {
            for (list.array.items) |r| {
                if (r != .object) continue;
                out.print(a, "{s}  {s}", .{ jsonStr(r, "uri"), jsonStr(r, "name") }) catch {};
                if (jsonStr(r, "mimeType").len > 0) out.print(a, "  ({s})", .{jsonStr(r, "mimeType")}) catch {};
                if (jsonStr(r, "description").len > 0) out.print(a, "  {s}", .{jsonStr(r, "description")}) catch {};
                out.append(a, '\n') catch {};
            }
            if (list.array.items.len == 0) out.appendSlice(a, "(no resources)") catch {};
        };
        var images: std.ArrayList(types.Image) = .empty;
        var image_bytes: usize = 0;
        // resources/read
        if (res.object.get("contents")) |contents| if (contents == .array) {
            for (contents.array.items) |part| {
                if (part != .object) continue;
                if (out.items.len > 0) out.append(a, '\n') catch {};
                if (part.object.get("text")) |t| if (t == .string) {
                    out.appendSlice(a, t.string) catch {};
                    continue;
                };
                addBlob(a, &out, &images, &image_bytes, jsonStr(part, "uri"), jsonStr(part, "mimeType"), jsonStr(part, "blob"));
            }
        };
        if (res.object.get("content")) |content| if (content == .array) {
            for (content.array.items) |part| {
                if (part != .object) continue;
                const kind = jsonStr(part, "type");
                if (out.items.len > 0) out.append(a, '\n') catch {};
                if (std.mem.eql(u8, kind, "text")) {
                    out.appendSlice(a, jsonStr(part, "text")) catch {};
                } else if (std.mem.eql(u8, kind, "image")) {
                    addBlob(a, &out, &images, &image_bytes, "", jsonStr(part, "mimeType"), jsonStr(part, "data"));
                } else if (std.mem.eql(u8, kind, "audio")) {
                    out.print(a, "[audio: {s}, {d} bytes of base64, not shown]", .{ jsonStr(part, "mimeType"), jsonStr(part, "data").len }) catch {};
                } else if (std.mem.eql(u8, kind, "resource_link")) {
                    // where to read it (read_resource)
                    out.print(a, "[resource link: {s}", .{jsonStr(part, "uri")}) catch {};
                    if (jsonStr(part, "name").len > 0) out.print(a, " \"{s}\"", .{jsonStr(part, "name")}) catch {};
                    if (jsonStr(part, "mimeType").len > 0) out.print(a, " ({s})", .{jsonStr(part, "mimeType")}) catch {};
                    if (jsonStr(part, "description").len > 0) out.print(a, ": {s}", .{jsonStr(part, "description")}) catch {};
                    out.appendSlice(a, "]") catch {};
                } else if (std.mem.eql(u8, kind, "resource")) {
                    const r = part.object.get("resource") orelse .null;
                    if (r == .object and r.object.get("text") != null) {
                        out.print(a, "[resource {s}]\n{s}", .{ jsonStr(r, "uri"), jsonStr(r, "text") }) catch {};
                    } else addBlob(a, &out, &images, &image_bytes, jsonStr(r, "uri"), jsonStr(r, "mimeType"), jsonStr(r, "blob"));
                } else {
                    out.print(a, "[{s}]", .{kind}) catch {};
                }
            }
        };
        if (out.items.len == 0) {
            if (res.object.get("structuredContent")) |sc| {
                out.appendSlice(a, std.json.Stringify.valueAlloc(a, sc, .{}) catch "") catch {};
            }
        }
        const is_error = if (res.object.get("isError")) |e| e == .bool and e.bool else false;
        // a long answer: its start and end, the whole of it in a file
        const kept = tools.offloadText(a, call.client.io, tools.outputDir(), out.items) catch tools.Sink.Rendered{ .text = out.items[0..@min(out.items.len, tools.max_output)] };
        const text = kept.text;
        call.result = .{ .output = if (text.len == 0) "(no output)" else text, .failed = is_error, .images = images.items, .saved = kept.saved };
        call.done.store(true, .release);
    }

    /// The last progress the server reported ("" for none).
    pub fn progressText(call: *Call, buf: []u8) []const u8 {
        const c = call.client;
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        const n = @min(call.progress_len, buf.len);
        @memcpy(buf[0..n], call.progress[0..n]);
        return buf[0..n];
    }
};

/// Binary content: an image goes to the model (within the limit); anything
/// else is described.
fn addBlob(a: Allocator, out: *std.ArrayList(u8), images: *std.ArrayList(types.Image), image_bytes: *usize, uri: []const u8, mime: []const u8, data: []const u8) void {
    const is_image = std.mem.startsWith(u8, mime, "image/");
    if (is_image and image_bytes.* + data.len <= types.max_image_bytes and images.items.len < 8) {
        images.append(a, .{ .mime = mime, .data = data }) catch return;
        image_bytes.* += data.len;
        out.print(a, "[image{s}{s}: {s}, {d} bytes, shown to the model]", .{ if (uri.len > 0) " " else "", uri, mime, data.len * 3 / 4 }) catch {};
        return;
    }
    out.print(a, "[{s}{s}{s}: {s}, {d} bytes{s}]", .{
        if (is_image) "image" else "binary content",
        if (uri.len > 0) " " else "",
        uri,
        if (mime.len > 0) mime else "unknown type",
        data.len * 3 / 4,
        if (is_image) ", too large to show" else "",
    }) catch {};
}

fn jsonStr(v: std.json.Value, name: []const u8) []const u8 {
    if (v != .object) return "";
    const x = v.object.get(name) orelse return "";
    return if (x == .string) x.string else "";
}

/// The name the model calls: "<server>__<tool>", in what every API accepts
/// (letters, digits, _ and -, at most 64, starting with a letter or _):
/// other characters become _, a long name is cut, a name taken gets _2, _3...
/// The server's own name stays in McpTool.tool.
pub fn apiName(gpa: std.mem.Allocator, server: []const u8, tool: []const u8, taken: []const types.McpTool) ![]const u8 {
    const max = 64;
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(gpa, "{s}__", .{server});
    for (tool) |ch| try buf.append(gpa, if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') ch else '_');
    if (buf.items.len > max) buf.shrinkRetainingCapacity(max);
    const base = try buf.toOwnedSlice(gpa);
    var name = base;
    var n: usize = 2;
    while (for (taken) |d| {
        if (std.mem.eql(u8, d.name, name)) break true;
    } else false) : (n += 1) {
        var suffix: [12]u8 = undefined;
        const sfx = try std.fmt.bufPrint(&suffix, "_{d}", .{n});
        name = try std.fmt.allocPrint(gpa, "{s}{s}", .{ base[0..@min(base.len, max - sfx.len)], sfx });
    }
    return name;
}

test apiName {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("fs__read_file", try apiName(a, "fs", "read_file", &.{}));
    try std.testing.expectEqualStrings("fs__files_read_v2_0", try apiName(a, "fs", "files/read v2.0", &.{}));
    const long = try apiName(a, "server", &@as([100]u8, @splat('x')), &.{});
    try std.testing.expectEqual(@as(usize, 64), long.len);
    const taken = [_]types.McpTool{.{ .name = "fs__a_b", .tool = "a.b" }};
    try std.testing.expectEqualStrings("fs__a_b_2", try apiName(a, "fs", "a b", &taken));
}

// ---------------------------------------------------------------------------
//  Tests (with mcp_echo, built by build.zig)
// ---------------------------------------------------------------------------

const test_paths = @import("test_paths");

fn waitReady(c: *Client) !void {
    var i: usize = 0;
    while (c.getState() == .starting and i < 500) : (i += 1) try c.io.sleep(.fromMilliseconds(10), .awake);
    if (c.getState() != .ready) {
        std.debug.print("not ready: {s}\n", .{c.status});
        return error.NotReady;
    }
}

fn waitCall(call: *Call) !void {
    var i: usize = 0;
    while (!call.isDone() and i < 500) : (i += 1) try call.client.io.sleep(.fromMilliseconds(10), .awake);
    if (!call.isDone()) return error.Timeout;
}

test "an MCP server over stdio: handshake, pages of tools, calls, cancel" {
    const io = std.testing.io;
    const gpa = heap.gpa;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const c = try Client.start(gpa, io, "echo", &.{test_paths.mcp_echo}, root);
    try waitReady(c);
    // two pages (10 tools), and the two resource tools
    try std.testing.expectEqual(@as(usize, 12), c.defs.len);
    try std.testing.expectEqualStrings("echo__read_resource", c.defs[11].name);
    try std.testing.expectEqualStrings("echo__echo", c.defs[0].name);
    try std.testing.expect(c.defs[0].read_only);
    try std.testing.expect(!c.defs[4].read_only); // slow
    try std.testing.expect(std.mem.indexOf(u8, c.defs[0].input_schema, "\"text\"") != null);

    const e = try c.callTool("echo", "{\"text\": \"héllo\"}");
    try waitCall(e);
    try std.testing.expectEqualStrings("héllo", e.result.output);
    try std.testing.expect(!e.result.failed);
    e.finish();

    // a long answer: its start and end, the whole of it in a file
    {
        var outs = std.testing.tmpDir(.{ .iterate = true });
        defer outs.cleanup();
        tools.setOutputDir(try outs.dir.realPathFileAlloc(io, ".", gpa));
        defer tools.setOutputDir("");
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        try body.appendSlice(gpa, "{\"text\": \"START");
        try body.appendNTimes(gpa, 'x', 40_000);
        try body.appendSlice(gpa, "END\"}");
        const long = try c.callTool("echo", body.items);
        try waitCall(long);
        try std.testing.expect(long.result.output.len < tools.max_output + 128);
        try std.testing.expect(std.mem.startsWith(u8, long.result.output, "START"));
        try std.testing.expect(std.mem.endsWith(u8, long.result.output, "END"));
        const saved = long.result.saved.?;
        try std.testing.expectEqual(@as(u64, 40_008), saved.total);
        // nobody took it (the call was dropped): it goes
        long.finish();
        var it = outs.dir.iterate();
        try std.testing.expect((try it.next(io)) == null);
    }

    const sum = try c.callTool("add", "{\"a\": 2, \"b\": 40}");
    try waitCall(sum);
    try std.testing.expectEqualStrings("42", sum.result.output);
    sum.finish();

    const cwd = try c.callTool("cwd", "");
    try waitCall(cwd);
    try std.testing.expectEqualStrings(root, cwd.result.output);
    cwd.finish();

    const f = try c.callTool("fail", "{}");
    try waitCall(f);
    try std.testing.expect(f.result.failed);
    f.finish();

    // the server asks for the client's roots: the workspace folder
    const roots = try c.callTool("roots", "{}");
    try waitCall(roots);
    try std.testing.expect(std.mem.indexOf(u8, roots.result.output, "file:///") != null);
    try std.testing.expect(std.mem.indexOf(u8, roots.result.output, std.fs.path.basename(root)) != null);
    roots.finish();

    // resources
    const list = try c.callTool("resources/list", "{}");
    try waitCall(list);
    try std.testing.expect(std.mem.indexOf(u8, list.result.output, "mem://greeting") != null);
    list.finish();
    const read = try c.callTool("resources/read", "{\"uri\": \"mem://greeting\"}");
    try waitCall(read);
    try std.testing.expectEqualStrings("hello from a resource", read.result.output);
    read.finish();

    // a tool added while it runs: listed again
    try growAndCallExtra(c);

    // a tool that runs as a task: made, then its result
    const job = try c.callTool("job", "{}");
    try waitCall(job);
    try std.testing.expectEqualStrings("task t-1 done", job.result.output);
    job.finish();

    // the server asks the user a form: held, then answered
    const form_call = try c.callTool("form", "{}");
    var k: usize = 0;
    const form = while (k < 500) : (k += 1) {
        if (c.takeForm()) |got| break got;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NoForm;
    try std.testing.expectEqualStrings("Your preferences", form.message);
    try std.testing.expect(std.mem.indexOf(u8, form.schema, "\"enumNames\"") != null);
    c.answerForm(form.id_json, "accept", "{\"name\":\"Ada\",\"color\":\"green\"}");
    try waitCall(form_call);
    try std.testing.expect(std.mem.indexOf(u8, form_call.result.output, "\"action\":\"accept\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, form_call.result.output, "Ada") != null);
    form_call.finish();

    const bad = try c.callTool("echo", "[1, 2]");
    try std.testing.expect(bad.isDone() and bad.result.failed);
    bad.finish();

    const slow = try c.callTool("slow", "{\"seconds\": 30}");
    try io.sleep(.fromMilliseconds(100), .awake);
    slow.cancel();
    try std.testing.expect(slow.isDone() and slow.result.failed);
    slow.finish();

    c.stop();
    c.join();
    try std.testing.expectEqual(State.failed, c.getState());
}

/// `grow` adds a tool and says so: the client lists the tools again.
fn growAndCallExtra(c: *Client) !void {
    const g = try c.callTool("grow", "{}");
    try waitCall(g);
    try std.testing.expectEqualStrings("grown", g.result.output);
    g.finish();
    var i: usize = 0;
    while (!c.changed.load(.acquire) and i < 500) : (i += 1) try c.io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expect(c.changed.load(.acquire));
    const defs = c.getDefs();
    try std.testing.expectEqual(@as(usize, 13), defs.len);
    const has_extra = for (defs) |d| {
        if (std.mem.eql(u8, d.tool, "extra")) break true;
    } else false;
    try std.testing.expect(has_extra);
    const x = try c.callTool("extra", "{}");
    try waitCall(x);
    try std.testing.expectEqualStrings("extra works", x.result.output);
    x.finish();
}

test "an MCP server over Streamable HTTP: session, JSON and SSE answers, tools changed" {
    const io = std.testing.io;
    const gpa = heap.gpa;
    var child = try std.process.spawn(io, .{
        .argv = &.{ test_paths.mcp_echo, "--http" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer {
        child.kill(io);
    }
    var buf: [256]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const line = try reader.interface.takeDelimiterInclusive('\n');
    const port = std.mem.trim(u8, line["PORT ".len..], " \r\n");
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{s}/mcp", .{port});

    const c = try Client.start(gpa, io, "web", &.{ url, "X-Test: yes" }, "");
    try waitReady(c);
    try std.testing.expect(c.http);
    try std.testing.expectEqual(@as(usize, 12), c.getDefs().len);
    try std.testing.expectEqualStrings("echo-session-1", c.session);

    const e = try c.callTool("echo", "{\"text\": \"over http\"}");
    try waitCall(e);
    try std.testing.expectEqualStrings("over http", e.result.output);
    e.finish();

    const read = try c.callTool("resources/read", "{\"uri\": \"mem://greeting\"}");
    try waitCall(read);
    try std.testing.expectEqualStrings("hello from a resource", read.result.output);
    read.finish();

    // the answer comes as an SSE stream, the notification first
    try growAndCallExtra(c);

    c.stop();
    c.join();
    try std.testing.expectEqual(State.failed, c.getState());
}

test "a server that cannot start" {
    const io = std.testing.io;
    const c = try Client.start(heap.gpa, io, "nope", &.{"this-program-does-not-exist-123"}, "");
    c.join();
    try std.testing.expectEqual(State.failed, c.getState());
    try std.testing.expect(std.mem.indexOf(u8, c.status, "cannot start") != null);
}
