//! The MCP bridge for scripts: what a command or a Python cell the agent runs
//! uses to call the workspace's MCP tools itself, so that a large result is
//! filtered by the script and only what it prints reaches the model.
//!
//! The worker listens on 127.0.0.1 (a port of its own). A local command or
//! interpreter of a chat gets in its environment:
//!
//!   AGENT_MCP_URL    http://127.0.0.1:PORT
//!   AGENT_MCP_TOKEN  the chat's token: "<chat>.<hex>", an HMAC of the chat
//!                    id with the worker's secret (nothing stored)
//!   AGENT_CTL        agentctl (agentctl mcp-call, mcp-tools)
//!   PYTHONPATH       + the folder of agent_mcp.py (from agent_mcp import call)
//!
//! Requests (Authorization: Bearer TOKEN, JSON in and out):
//!
//!   POST /call   {"tool": "server__tool", "arguments": {...}}
//!                -> {"ok": true, "result": <the MCP result, whole>} or
//!                   {"ok": false, "error": "..."}
//!   POST /tools  {"query": "words"}   (optional)
//!                -> {"ok": true, "tools": [{"name", "description", "read_only", "input_schema"}]}
//!
//! The connection's task only queues the request; the worker takes it at its
//! tick (agent.zig, tickBridge) and answers it there, so the worker's state is
//! only ever touched by the worker. A call is allowed as the chat's permission
//! mode and rules would allow it without asking: what would need an approval
//! is refused (the script cannot show a question).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const log = std.log.scoped(.bridge);

/// A request body at most this long.
const max_body = 4 << 20;

/// The bridge of this process (the worker's), when it listens.
pub var active: ?*Bridge = null;

pub const Kind = enum { call, tools };

/// One request, from its connection's task to the worker and back.
pub const Req = struct {
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    chat: u32,
    /// call: the tool ("<server>__<tool>") and its arguments (a JSON object).
    tool: []const u8 = "",
    args: []const u8 = "{}",
    /// tools: words to look for ("": all).
    query: []const u8 = "",
    /// Set by the worker, then `done`.
    status: u16 = 200,
    body: []const u8 = "",
    done: std.atomic.Value(bool) = .init(false),
    /// Worker side: when it was taken (seconds of the worker's clock).
    t0: f64 = 0,

    /// The answer (in the request's arena); the connection's task sends it.
    pub fn answer(r: *Req, status: u16, body: []const u8) void {
        r.status = status;
        r.body = r.arena.allocator().dupe(u8, body) catch "{\"ok\":false,\"error\":\"out of memory\"}";
        r.done.store(true, .release);
    }

    /// {"ok": false, "error": text}.
    pub fn fail(r: *Req, status: u16, text: []const u8) void {
        const a = r.arena.allocator();
        r.status = status;
        r.body = std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":{f}}}", .{std.json.fmt(text, .{})}) catch "{\"ok\":false,\"error\":\"out of memory\"}";
        r.done.store(true, .release);
    }
};

pub const Bridge = struct {
    /// Thread-safe.
    gpa: Allocator,
    io: Io,
    server: Io.net.Server,
    port: u16,
    secret: [32]u8,
    /// agentctl beside the server ("" when it is not there).
    ctl_path: []const u8 = "",
    /// The folder of agent_mcp.py ("" when it could not be written).
    py_dir: []const u8 = "",
    lock: Io.Mutex = .init,
    queue: std.ArrayList(*Req) = .empty,
    group: Io.Group = .init,
    /// The paths above.
    arena: std.heap.ArenaAllocator,

    /// Listens on 127.0.0.1 (a free port). `tmp`: where agent_mcp.py goes
    /// ("": not written).
    pub fn start(gpa: Allocator, io: Io, tmp: []const u8) !*Bridge {
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try addr.listen(io, .{});
        errdefer server.deinit(io);
        const b = try gpa.create(Bridge);
        b.* = .{ .gpa = gpa, .io = io, .server = server, .port = server.socket.address.getPort(), .secret = undefined, .arena = .init(gpa) };
        io.random(&b.secret);
        b.ctl_path = findCtl(b.arena.allocator(), io) catch "";
        if (tmp.len > 0) b.py_dir = writeHelper(b.arena.allocator(), io, tmp, b.port) catch |err| blk: {
            log.warn("agent_mcp.py not written: {t}", .{err});
            break :blk "";
        };
        try b.group.concurrent(io, acceptLoop, .{b});
        return b;
    }

    /// Stops listening; the connections' tasks end.
    pub fn stop(b: *Bridge) void {
        // (the accept is cancelled first: a socket closed under it is not allowed)
        b.group.cancel(b.io);
        b.server.deinit(b.io);
    }

    /// `stop`, and frees it (requests the worker still holds are not freed).
    pub fn deinit(b: *Bridge) void {
        b.stop();
        b.queue.deinit(b.gpa);
        b.arena.deinit();
        b.gpa.destroy(b);
    }

    /// The chat's token ("<chat>.<32 hex>").
    pub fn tokenFor(b: *const Bridge, buf: *[48]u8, chat: u32) []const u8 {
        var mac: [HmacSha256.mac_length]u8 = undefined;
        var id: [4]u8 = undefined;
        std.mem.writeInt(u32, &id, chat, .little);
        HmacSha256.create(&mac, &id, &b.secret);
        return std.fmt.bufPrint(buf, "{d}.{x}", .{ chat, mac[0..16] }) catch unreachable;
    }

    /// The chat a token is for (null: not one of ours).
    pub fn chatOf(b: *const Bridge, token: []const u8) ?u32 {
        const dot = std.mem.indexOfScalar(u8, token, '.') orelse return null;
        const chat = std.fmt.parseInt(u32, token[0..dot], 10) catch return null;
        if (chat == 0) return null;
        var buf: [48]u8 = undefined;
        const want = b.tokenFor(&buf, chat);
        if (want.len != token.len) return null;
        var diff: u8 = 0;
        for (want, token) |x, y| diff |= x ^ y;
        return if (diff == 0) chat else null;
    }

    /// The requests that came since the last time (the worker's tick).
    pub fn take(b: *Bridge, gpa: Allocator) []*Req {
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        if (b.queue.items.len == 0) return &.{};
        const out = gpa.dupe(*Req, b.queue.items) catch return &.{};
        b.queue.clearRetainingCapacity();
        return out;
    }

    /// What a chat's local command gets in its environment, added to `env`.
    pub fn addEnv(b: *const Bridge, gpa: Allocator, env: *std.process.Environ.Map, chat: u32) !void {
        var buf: [48]u8 = undefined;
        try env.put("AGENT_MCP_URL", try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{b.port}));
        try env.put("AGENT_MCP_TOKEN", b.tokenFor(&buf, chat));
        if (b.ctl_path.len > 0) try env.put("AGENT_CTL", b.ctl_path);
        if (b.py_dir.len > 0) {
            const sep = if (@import("builtin").os.tag == .windows) ";" else ":";
            const old = env.get("PYTHONPATH") orelse "";
            try env.put("PYTHONPATH", if (old.len > 0) try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ b.py_dir, sep, old }) else b.py_dir);
        }
    }

    fn acceptLoop(b: *Bridge) Io.Cancelable!void {
        while (true) {
            const stream = b.server.accept(b.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.SocketNotListening => return,
                else => {
                    log.warn("accept: {t}", .{err});
                    try b.io.sleep(.fromMilliseconds(50), .awake);
                    continue;
                },
            };
            b.group.concurrent(b.io, serve, .{ b, stream }) catch stream.close(b.io);
        }
    }

    fn serve(b: *Bridge, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(b.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var reader = stream.reader(b.io, &rbuf);
        var writer = stream.writer(b.io, &wbuf);
        const r = &reader.interface;
        const w = &writer.interface;
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const parsed = readRequest(a, r) catch |err| {
            const text = switch (err) {
                error.TooLarge => "the request is too large",
                else => "not an HTTP request",
            };
            return respond(w, 400, std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"{s}\"}}", .{text}) catch return);
        };
        const chat = b.chatOf(parsed.token) orelse return respond(w, 401, "{\"ok\":false,\"error\":\"no valid AGENT_MCP_TOKEN\"}");
        const kind: Kind = if (std.mem.eql(u8, parsed.path, "/call")) .call else if (std.mem.eql(u8, parsed.path, "/tools")) .tools else return respond(w, 404, "{\"ok\":false,\"error\":\"POST /call or /tools\"}");
        if (!std.mem.eql(u8, parsed.method, "POST")) return respond(w, 405, "{\"ok\":false,\"error\":\"POST\"}");

        const req = b.gpa.create(Req) catch return respond(w, 500, "{\"ok\":false,\"error\":\"out of memory\"}");
        req.* = .{ .arena = .init(b.gpa), .kind = kind, .chat = chat };
        // (freed here once answered; the worker answers every request it takes)
        var queued = false;
        defer if (!queued or req.done.load(.acquire)) {
            req.arena.deinit();
            b.gpa.destroy(req);
        };
        const ra = req.arena.allocator();
        const Body = struct { tool: []const u8 = "", arguments: ?std.json.Value = null, query: []const u8 = "" };
        const body_text = std.mem.trim(u8, parsed.body, " \t\r\n");
        const body = std.json.parseFromSliceLeaky(Body, ra, if (body_text.len == 0) "{}" else body_text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return respond(w, 400, "{\"ok\":false,\"error\":\"the body is not the JSON expected: {\\\"tool\\\": \\\"server__tool\\\", \\\"arguments\\\": {...}}\"}");
        req.tool = body.tool;
        req.query = body.query;
        if (body.arguments) |v| {
            if (v != .object) return respond(w, 400, "{\"ok\":false,\"error\":\"arguments must be a JSON object\"}");
            req.args = std.json.Stringify.valueAlloc(ra, v, .{}) catch return;
        }
        if (kind == .call and req.tool.len == 0) return respond(w, 400, "{\"ok\":false,\"error\":\"no tool\"}");

        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            b.queue.append(b.gpa, req) catch return respond(w, 500, "{\"ok\":false,\"error\":\"out of memory\"}");
            queued = true;
        }
        // the worker answers (its calls end within their time limit)
        while (!req.done.load(.acquire)) b.io.sleep(.fromMilliseconds(5), .awake) catch |err| {
            // shutting down: the request stays the worker's (the process ends)
            queued = true;
            return err;
        };
        respond(w, req.status, req.body);
    }
};

const Parsed = struct { method: []const u8, path: []const u8, token: []const u8, body: []const u8 };

fn readRequest(a: Allocator, r: *Io.Reader) !Parsed {
    const first = try readLine(r);
    var parts = std.mem.tokenizeScalar(u8, first, ' ');
    const method = try a.dupe(u8, parts.next() orelse return error.BadRequest);
    const target = parts.next() orelse return error.BadRequest;
    const path = try a.dupe(u8, target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len]);
    var length: usize = 0;
    var token: []const u8 = "";
    while (true) {
        const line = try readLine(r);
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            length = std.fmt.parseInt(usize, value, 10) catch return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(name, "authorization") and std.ascii.startsWithIgnoreCase(value, "bearer ")) {
            token = try a.dupe(u8, std.mem.trim(u8, value[7..], " "));
        }
    }
    if (length > max_body) return error.TooLarge;
    const body = try a.alloc(u8, length);
    try r.readSliceAll(body);
    return .{ .method = method, .path = path, .token = token, .body = body };
}

fn readLine(r: *Io.Reader) ![]const u8 {
    const line = try r.takeDelimiterInclusive('\n');
    return std.mem.trimEnd(u8, line, "\r\n");
}

fn respond(w: *Io.Writer, status: u16, body: []const u8) void {
    const reason: []const u8 = switch (status) {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        else => "Error",
    };
    w.print("HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, reason, body.len }) catch return;
    w.writeAll(body) catch return;
    w.flush() catch {};
}

/// One POST to the bridge (http://127.0.0.1:PORT): the body of the answer.
pub fn post(gpa: Allocator, io: Io, url: []const u8, path: []const u8, token: []const u8, body: []const u8) ![]const u8 {
    const rest = if (std.mem.startsWith(u8, url, "http://")) url[7..] else return error.BadBridgeUrl;
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const hostport = rest[0..end];
    const colon = std.mem.lastIndexOfScalar(u8, hostport, ':') orelse return error.BadBridgeUrl;
    const port = std.fmt.parseInt(u16, hostport[colon + 1 ..], 10) catch return error.BadBridgeUrl;
    const addr = try Io.net.IpAddress.parse(hostport[0..colon], port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const w = &writer.interface;
    try w.print("POST {s} HTTP/1.1\r\nHost: {s}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ path, hostport, token, body.len });
    try w.writeAll(body);
    try w.flush();
    const r = &reader.interface;
    _ = try r.takeDelimiterInclusive('\n');
    var length: ?usize = null;
    while (true) {
        const line = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        const c = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..c], " "), "content-length"))
            length = std.fmt.parseInt(usize, std.mem.trim(u8, line[c + 1 ..], " \t"), 10) catch null;
    }
    if (length) |n| {
        const out_body = try gpa.alloc(u8, n);
        try r.readSliceAll(out_body);
        return out_body;
    }
    return r.allocRemaining(gpa, .limited(1 << 30));
}

/// agentctl beside this program (the server's folder), or "".
fn findCtl(gpa: Allocator, io: Io) ![]const u8 {
    const dir = try std.process.executableDirPathAlloc(io, gpa);
    const name = if (@import("builtin").os.tag == .windows) "agentctl.exe" else "agentctl";
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    Io.Dir.cwd().access(io, path, .{}) catch return "";
    return path;
}

/// agent_mcp.py in `tmp`/agent-studio-mcp (the same for every worker:
/// written when it is not there as it should be); its folder.
fn writeHelper(gpa: Allocator, io: Io, tmp: []const u8, port: u16) ![]const u8 {
    _ = port;
    const dir = try std.fs.path.join(gpa, &.{ tmp, "agent-studio-mcp" });
    try Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "agent_mcp.py" });
    var buf: [helper_py.len + 1]u8 = undefined;
    const same = if (Io.Dir.cwd().readFile(io, path, &buf)) |had| std.mem.eql(u8, had, helper_py) else |_| false;
    if (!same) {
        // (another worker may write it at the same time: a file of our own, renamed)
        var raw: [8]u8 = undefined;
        io.random(&raw);
        const part = try std.fmt.allocPrint(gpa, "{s}.{x}", .{ path, &raw });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = part, .data = helper_py });
        Io.Dir.cwd().rename(part, Io.Dir.cwd(), path, io) catch |err| {
            Io.Dir.cwd().deleteFile(io, part) catch {};
            return err;
        };
    }
    return dir;
}

/// The Python side: `from agent_mcp import call, tools`.
pub const helper_py =
    \\"""Calls the workspace's MCP tools from a script (Agent Studio's bridge).
    \\
    \\    from agent_mcp import call, tools
    \\    rows = call("server__tool", {"arg": 1})   # parsed JSON when the tool gives JSON, else its text
    \\    raw = call("server__tool", {...}, raw=True)  # the MCP result, whole
    \\    for t in tools("issues"): print(t["name"], t["description"])
    \\
    \\Only what the script prints reaches the model.
    \\"""
    \\import json
    \\import os
    \\import urllib.request
    \\
    \\
    \\class MCPError(Exception):
    \\    pass
    \\
    \\
    \\def _post(path, body, timeout):
    \\    url = os.environ.get("AGENT_MCP_URL")
    \\    token = os.environ.get("AGENT_MCP_TOKEN")
    \\    if not url or not token:
    \\        raise MCPError("no MCP bridge here (AGENT_MCP_URL is not set: run this through the agent's bash or python tool)")
    \\    req = urllib.request.Request(url + path, data=json.dumps(body).encode("utf-8"), method="POST",
    \\                                 headers={"Content-Type": "application/json", "Authorization": "Bearer " + token})
    \\    try:
    \\        with urllib.request.urlopen(req, timeout=timeout) as resp:
    \\            data = json.loads(resp.read().decode("utf-8"))
    \\    except urllib.error.HTTPError as e:
    \\        try:
    \\            data = json.loads(e.read().decode("utf-8"))
    \\        except Exception:
    \\            raise MCPError("HTTP %d" % e.code)
    \\    if not data.get("ok"):
    \\        raise MCPError(data.get("error", "failed"))
    \\    return data
    \\
    \\
    \\def text_of(result):
    \\    """The text parts of an MCP result, joined."""
    \\    return "\n".join(p.get("text", "") for p in result.get("content", []) if p.get("type") == "text")
    \\
    \\
    \\def call(tool, arguments=None, raw=False, timeout=330):
    \\    """Calls an MCP tool ("server__tool"). Raises MCPError when the call or the tool fails."""
    \\    result = _post("/call", {"tool": tool, "arguments": arguments or {}}, timeout)["result"]
    \\    if raw:
    \\        return result
    \\    if result.get("isError"):
    \\        raise MCPError(text_of(result) or "the tool failed")
    \\    if result.get("structuredContent") is not None:
    \\        return result["structuredContent"]
    \\    text = text_of(result)
    \\    try:
    \\        return json.loads(text)
    \\    except ValueError:
    \\        return text
    \\
    \\
    \\def tools(query=""):
    \\    """The MCP tools a script can call: name, description, read_only, input_schema."""
    \\    return _post("/tools", {"query": query}, 60)["tools"]
    \\
;

test "tokens: one per chat, checked" {
    const io = std.testing.io;
    var b: Bridge = .{ .gpa = std.testing.allocator, .io = io, .server = undefined, .port = 1, .secret = undefined, .arena = .init(std.testing.allocator) };
    defer b.arena.deinit();
    io.random(&b.secret);
    var buf: [48]u8 = undefined;
    const t = b.tokenFor(&buf, 42);
    try std.testing.expectEqual(@as(?u32, 42), b.chatOf(t));
    var bad: [48]u8 = undefined;
    @memcpy(bad[0..t.len], t);
    bad[t.len - 1] = if (t[t.len - 1] == '0') '1' else '0';
    try std.testing.expectEqual(@as(?u32, null), b.chatOf(bad[0..t.len]));
    // another chat's token: not this chat's
    var buf2: [48]u8 = undefined;
    const t43 = b.tokenFor(&buf2, 43);
    try std.testing.expect(!std.mem.eql(u8, t[3..], t43[3..]));
    try std.testing.expectEqual(@as(?u32, null), b.chatOf("42.00"));
    try std.testing.expectEqual(@as(?u32, null), b.chatOf("0.abc"));
}
