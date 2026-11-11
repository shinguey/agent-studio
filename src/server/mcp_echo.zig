//! mcp_echo: a small MCP server for the tests and demos.
//!
//!   mcp_echo           stdio, one JSON-RPC message per line
//!   mcp_echo --http    Streamable HTTP on 127.0.0.1 (a free port, printed
//!                      first as "PORT <n>"); a session id; GET: 405
//!
//! Tools: echo {text}, add {a, b}, cwd {} (read-only), slow {seconds},
//! fail {}, grow {} (adds the tool "extra" and says so:
//! notifications/tools/list_changed), roots {} (stdio: asks the client for
//! its roots, returns them), env {name} (a variable of its environment, or
//! with --http the Authorization header it got: "(unset)" when none). tools/list comes in two pages (to test the
//! cursor). One resource: mem://greeting. After `initialized` (stdio) it
//! sends a ping and a log notification to the client.

const std = @import("std");
const Io = std.Io;

const State = struct {
    grown: bool = false,
    /// stdio: the id of a `roots` call waiting for the client's roots.
    roots_call: ?[]const u8 = null,
    http: bool = false,
    environ: ?*const std.process.Environ.Map = null,
    /// --http: the Authorization header of the last request.
    auth: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    var out_buf: [64 * 1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &out.interface;
    var st: State = .{ .environ = init.environ_map };

    if (args.len > 1 and std.mem.eql(u8, args[1], "--http")) {
        st.http = true;
        return serveHttp(io, gpa, w, &st);
    }

    var in_buf: [64 * 1024]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &in_buf);
    while (true) {
        const line = in.interface.takeDelimiterInclusive('\n') catch return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var replies: std.ArrayList([]const u8) = .empty;
        try handle(io, a, &st, line, &replies);
        for (replies.items) |r| {
            try w.writeAll(r);
            try w.writeByte('\n');
        }
        try w.flush();
    }
}

/// One message from the client: what to send back (requests, notifications
/// and responses of ours).
fn handle(io: Io, a: std.mem.Allocator, st: *State, line: []const u8, out: *std.ArrayList([]const u8)) !void {
    const msg = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch return;
    if (msg != .object) return;
    const id = msg.object.get("id");
    const id_json = if (id) |v| try std.json.Stringify.valueAlloc(a, v, .{}) else "null";
    const method = if (msg.object.get("method")) |m| m.string else {
        // a response: the client's roots, for the waiting `roots` call
        if (std.mem.eql(u8, id_json, "\"srv-roots\"")) if (st.roots_call) |call_id| {
            st.roots_call = null;
            const res = msg.object.get("result") orelse return;
            const text = try std.json.Stringify.valueAlloc(a, res, .{});
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}]}}}}", .{ call_id, std.json.fmt(text, .{}) }));
        };
        return;
    };
    const params = msg.object.get("params");

    if (std.mem.eql(u8, method, "initialize")) {
        try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{{\"tools\":{{\"listChanged\":true}},\"resources\":{{}}}},\"serverInfo\":{{\"name\":\"mcp_echo\",\"version\":\"1.0\"}}}}}}", .{id_json}));
    } else if (std.mem.eql(u8, method, "notifications/initialized")) {
        // the client must answer requests from the server too
        if (!st.http) {
            try out.append(a, "{\"jsonrpc\":\"2.0\",\"id\":\"srv-1\",\"method\":\"ping\"}");
            try out.append(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hello\"}}");
        }
    } else if (std.mem.eql(u8, method, "ping")) {
        try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_json}));
    } else if (std.mem.eql(u8, method, "tools/list")) {
        const cursor = if (params) |p| (if (p.object.get("cursor")) |c| c.string else "") else "";
        if (cursor.len == 0) {
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":[" ++
                "{{\"name\":\"echo\",\"description\":\"Returns the text\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"text\":{{\"type\":\"string\"}}}},\"required\":[\"text\"]}},\"annotations\":{{\"readOnlyHint\":true}}}}," ++
                "{{\"name\":\"add\",\"description\":\"Adds two numbers\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"a\":{{\"type\":\"number\"}},\"b\":{{\"type\":\"number\"}}}}}},\"annotations\":{{\"readOnlyHint\":true}}}}," ++
                "{{\"name\":\"cwd\",\"description\":\"The folder it runs in\",\"inputSchema\":{{\"type\":\"object\"}},\"annotations\":{{\"readOnlyHint\":true}}}}," ++
                "{{\"name\":\"env\",\"description\":\"A variable of its environment\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"name\":{{\"type\":\"string\"}}}}}},\"annotations\":{{\"readOnlyHint\":true}}}}" ++
                "],\"nextCursor\":\"p2\"}}}}", .{id_json}));
        } else {
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":[" ++
                "{{\"name\":\"slow\",\"description\":\"Waits, then answers\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"seconds\":{{\"type\":\"number\"}}}}}}}}," ++
                "{{\"name\":\"fail\",\"description\":\"Always fails\",\"inputSchema\":{{\"type\":\"object\"}}}}," ++
                "{{\"name\":\"grow\",\"description\":\"Adds a tool\",\"inputSchema\":{{\"type\":\"object\"}}}}," ++
                "{{\"name\":\"roots\",\"description\":\"The client's roots\",\"inputSchema\":{{\"type\":\"object\"}},\"annotations\":{{\"readOnlyHint\":true}}}}," ++
                "{{\"name\":\"form\",\"description\":\"Asks the user a form\",\"inputSchema\":{{\"type\":\"object\"}},\"annotations\":{{\"readOnlyHint\":true}}}}," ++
                "{{\"name\":\"job\",\"description\":\"Runs as a task\",\"inputSchema\":{{\"type\":\"object\"}},\"execution\":{{\"taskSupport\":\"required\"}},\"annotations\":{{\"readOnlyHint\":true}}}}" ++
                "{s}]}}}}", .{ id_json, if (st.grown) ",{\"name\":\"extra\",\"description\":\"Added by grow\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"readOnlyHint\":true}}" else "" }));
        }
    } else if (std.mem.eql(u8, method, "tasks/result")) {
        const task = if (params) |p| (if (p.object.get("taskId")) |t| t.string else "") else "";
        try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"task {s} done\"}}],\"isError\":false}}}}", .{ id_json, task }));
    } else if (std.mem.eql(u8, method, "resources/list")) {
        try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"resources\":[{{\"uri\":\"mem://greeting\",\"name\":\"greeting\",\"mimeType\":\"text/plain\",\"description\":\"A greeting\"}}]}}}}", .{id_json}));
    } else if (std.mem.eql(u8, method, "resources/read")) {
        const uri = if (params) |p| (if (p.object.get("uri")) |u| u.string else "") else "";
        if (std.mem.eql(u8, uri, "mem://greeting")) {
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"contents\":[{{\"uri\":\"mem://greeting\",\"mimeType\":\"text/plain\",\"text\":\"hello from a resource\"}}]}}}}", .{id_json}));
        } else {
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32002,\"message\":\"Resource not found\"}}}}", .{id_json}));
        }
    } else if (std.mem.eql(u8, method, "tools/call")) {
        const name = params.?.object.get("name").?.string;
        const args = params.?.object.get("arguments") orelse std.json.Value{ .object = .empty };
        var is_error = false;
        var text: []const u8 = "";
        if (std.mem.eql(u8, name, "echo")) {
            text = if (args.object.get("text")) |t| t.string else "";
        } else if (std.mem.eql(u8, name, "add")) {
            const x = number(args.object.get("a"));
            const y = number(args.object.get("b"));
            text = try std.fmt.allocPrint(a, "{d}", .{x + y});
        } else if (std.mem.eql(u8, name, "env")) {
            const n = if (args.object.get("name")) |t| t.string else "";
            text = if (st.http)
                (if (st.auth.len > 0) st.auth else "(unset)")
            else if (st.environ) |e| (e.get(n) orelse "(unset)") else "(unset)";
        } else if (std.mem.eql(u8, name, "cwd")) {
            text = try std.process.currentPathAlloc(io, a);
        } else if (std.mem.eql(u8, name, "slow")) {
            const s = number(args.object.get("seconds"));
            io.sleep(.fromMilliseconds(@intFromFloat(s * 1000)), .awake) catch {};
            text = "done";
        } else if (std.mem.eql(u8, name, "grow")) {
            st.grown = true;
            try out.append(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}");
            text = "grown";
        } else if (std.mem.eql(u8, name, "extra")) {
            text = "extra works";
        } else if (std.mem.eql(u8, name, "job")) {
            // a task: made, its result asked for later
            if (params.?.object.get("task") == null) {
                try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"job requires task augmentation\"}}}}", .{id_json}));
                return;
            }
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"task\":{{\"taskId\":\"t-1\",\"status\":\"working\",\"pollInterval\":100}}}}}}", .{id_json}));
            return;
        } else if (std.mem.eql(u8, name, "form") and !st.http) {
            // asks the user, answers with what came back
            st.roots_call = try std.heap.page_allocator.dupe(u8, id_json);
            try out.append(a, "{\"jsonrpc\":\"2.0\",\"id\":\"srv-roots\",\"method\":\"elicitation/create\",\"params\":{\"message\":\"Your preferences\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"title\":\"Name\"},\"color\":{\"type\":\"string\",\"enum\":[\"red\",\"green\"],\"enumNames\":[\"Red\",\"Green\"]},\"count\":{\"type\":\"integer\"},\"ok\":{\"type\":\"boolean\",\"description\":\"Agree?\"}},\"required\":[\"name\"]}}}");
            return;
        } else if (std.mem.eql(u8, name, "roots") and !st.http) {
            // answered when the client sends its roots
            st.roots_call = try std.heap.page_allocator.dupe(u8, id_json);
            try out.append(a, "{\"jsonrpc\":\"2.0\",\"id\":\"srv-roots\",\"method\":\"roots/list\"}");
            return;
        } else {
            is_error = true;
            text = "it failed";
        }
        const text_json = try std.json.Stringify.valueAlloc(a, text, .{});
        try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":{s}}}],\"isError\":{}}}}}", .{ id_json, text_json, is_error }));
    } else if (id != null) {
        try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id_json}));
    }
}

/// Streamable HTTP, one request per connection: one reply as JSON, several
/// (a notification and the reply) as an SSE stream, none: 202.
fn serveHttp(io: Io, gpa: std.mem.Allocator, stdout: *Io.Writer, st: *State) !void {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    try stdout.print("PORT {d}\n", .{server.socket.address.getPort()});
    try stdout.flush();
    const session = "echo-session-1";
    while (true) {
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var rbuf: [64 * 1024]u8 = undefined;
        var wbuf: [64 * 1024]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        const r = &reader.interface;
        const w = &writer.interface;
        var length: usize = 0;
        var is_get = false;
        var has_session = false;
        var first = true;
        while (true) {
            const line = r.takeDelimiterInclusive('\n') catch break;
            const l = std.mem.trimEnd(u8, line, "\r\n");
            if (first) is_get = std.mem.startsWith(u8, l, "GET ");
            first = false;
            if (l.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(l, "content-length:")) length = std.fmt.parseInt(usize, std.mem.trim(u8, l[15..], " "), 10) catch 0;
            if (std.ascii.startsWithIgnoreCase(l, "mcp-session-id:")) has_session = std.mem.eql(u8, std.mem.trim(u8, l[15..], " "), session);
            if (std.ascii.startsWithIgnoreCase(l, "authorization:")) st.auth = try gpa.dupe(u8, std.mem.trim(u8, l[14..], " "));
        }
        if (is_get) {
            w.writeAll("HTTP/1.1 405 Method Not Allowed\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
            w.flush() catch {};
            continue;
        }
        const body = try a.alloc(u8, length);
        r.readSliceAll(body) catch continue;
        // after initialize, the session id is required
        const is_init = std.mem.indexOf(u8, body, "\"initialize\"") != null;
        if (!is_init and !has_session) {
            w.writeAll("HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
            w.flush() catch {};
            continue;
        }
        var replies: std.ArrayList([]const u8) = .empty;
        try handle(io, a, st, body, &replies);
        if (replies.items.len == 0) {
            try w.writeAll("HTTP/1.1 202 Accepted\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
        } else if (replies.items.len == 1) {
            try w.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\nmcp-session-id: {s}\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ session, replies.items[0].len, replies.items[0] });
        } else {
            try w.print("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nmcp-session-id: {s}\r\nconnection: close\r\n\r\n", .{session});
            for (replies.items) |m| try w.print("event: message\ndata: {s}\n\n", .{m});
        }
        try w.flush();
    }
}

fn number(v: ?std.json.Value) f64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}
