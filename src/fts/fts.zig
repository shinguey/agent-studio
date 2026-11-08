//! fts - a small HTTP/1.1 file transfer server, as a library.
//!
//! Serves a root folder over plain HTTP so a client (tools/fts/fts_client.py,
//! the app's Files panel) can copy files in and out quickly on a trusted LAN.
//! main.zig is the stand-alone fts.exe; the agent server serves its
//! workspaces' folders with it on its own port (Server.resolver: the folder
//! of each request, "/ws/<id>/files/...").
//!
//! The HTTP handling is hand written on top of std.Io networking, so it does not
//! depend on std.http, which changes between Zig releases.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const net = Io.net;
const windows = std.os.windows;
const Sha256 = std.crypto.hash.sha2.Sha256;
/// Vendored regex engine (MIT, https://github.com/mnemnion/mvzr), patched for Zig 0.17.
const mvzr = @import("vendor/mvzr.zig");
/// mvzr's default budget (64 ops, 8 sets) is small for real patterns.
const Regex = mvzr.SizedRegex(256, 32);

const is_windows = builtin.os.tag == .windows;

/// Size of the per-connection I/O buffers. Large buffers keep syscall count
/// low and let a single connection saturate a gigabit link.
const io_buf_size = 256 * 1024;
const socket_write_buf_size = 128 * 1024;
const socket_read_buf_size = 64 * 1024;
const max_path_len = 4096;
const max_headers = 64;
/// Bodies of unhandled requests up to this size are drained so the connection
/// can be reused; larger ones cause the connection to be closed instead.
const max_drain_body = 1024 * 1024;
const part_suffix = ".part";

pub const Config = struct {
    root_path: []const u8 = "",
    port: u16 = 0,
    token: []const u8,
    read_only: bool = false,
    allow_exec: bool = false,
    idle_timeout_s: i64 = 0,
    /// POST /shutdown ends the process (fts.exe; not the agent server).
    allow_shutdown: bool = true,
};

/// A request's folder and its path in it ("/files/a.txt").
pub const Resolved = struct { root: Dir, path: []const u8 };

/// Maps a request's path to the folder it is about (null: 404). The root is
/// closed after the request.
pub const Resolver = struct {
    ctx: *anyopaque,
    resolve: *const fn (ctx: *anyopaque, io: Io, path: []const u8) ?Resolved,
};

/// Requests under `prefix` answered by someone else, once the token is
/// right (the agent server: a host's files, through ssh or its fts.exe).
pub const Remote = struct {
    prefix: []const u8,
    ctx: *anyopaque,
    handle: *const fn (ctx: *anyopaque, conn: *Conn, req: *const Request) anyerror!void,
};

pub const Server = struct {
    io: Io,
    gpa: std.mem.Allocator,
    config: Config,
    /// Requests answered elsewhere (by their path's start).
    remote: ?Remote = null,
    /// The folder served (without a resolver).
    root: Dir,
    /// Each request's folder, from its path (the agent server's workspaces).
    resolver: ?Resolver = null,
    /// Parent environment, used as the base for child processes of /exec.
    environ: *std.process.Environ.Map,
    /// Serializes process creation: on Windows a child inherits every handle
    /// that is inheritable at that instant, so two concurrent spawns could
    /// leak each other's pipe ends and keep them open too long.
    spawn_mutex: Io.Mutex = .init,
    /// Monotonic seconds of the last request activity, used by the idle watchdog.
    last_activity: std.atomic.Value(i64),

    pub fn touch(s: *Server) void {
        s.last_activity.store(Io.Clock.awake.now(s.io).toSeconds(), .monotonic);
    }
};

// ---------------------------------------------------------------------------
// Connection handling
// ---------------------------------------------------------------------------

pub const Request = struct {
    method: []const u8,
    /// Path part of the target, percent-decoded is done later per route.
    path: []const u8,
    query: []const u8,
    http11: bool,
    keep_alive: bool,
    authorized: bool,
    content_length: ?u64 = null,
    range: ?[]const u8 = null,
    content_range: ?[]const u8 = null,
    x_mtime: ?[]const u8 = null,
    /// PUT: written only if the file still has this mtime ("none": only if
    /// it does not exist), else 412 (an editor's save over a change).
    if_mtime: ?[]const u8 = null,
    /// PUT: written only if the file's content still has this SHA-256 (hex;
    /// "none": only if it does not exist), else 412. Exact where an mtime
    /// is not (two writes in one tick of a coarse clock share it).
    if_sha256: ?[]const u8 = null,
    expect_continue: bool = false,
};

pub const Conn = struct {
    server: *Server,
    io: Io,
    in: *Io.Reader,
    out: *Io.Writer,
    /// Scratch buffer for file I/O, io_buf_size bytes.
    buf: []u8,
    /// Set when the request body has been fully consumed (or there was none).
    body_consumed: bool = false,
    /// A HEAD request: answers have their headers, no body (one would be
    /// read as the start of the next answer on the connection).
    head: bool = false,
    /// Set when the connection must be closed after the current response.
    close_after: bool = false,
};

/// One connection: its requests until it closes (a thread of its own).
pub fn connectionThread(server: *Server, stream: net.Stream) void {
    const io = server.io;
    defer stream.close(io);
    setNoDelay(stream.socket.handle);

    const gpa = server.gpa;
    const mem = gpa.alloc(u8, socket_write_buf_size + socket_read_buf_size) catch return;
    defer gpa.free(mem);
    const write_buf = mem[0..socket_write_buf_size];
    const read_buf = mem[socket_write_buf_size..][0..socket_read_buf_size];

    var reader = stream.reader(io, read_buf);
    var writer = stream.writer(io, write_buf);
    serveConn(server, &reader.interface, &writer.interface);
}

/// The requests of a connection whose reader and writer are given (the agent
/// server: after it saw the first request is not a WebSocket's).
pub fn serveConn(server: *Server, in: *Io.Reader, out: *Io.Writer) void {
    const io = server.io;
    const file_buf = server.gpa.alloc(u8, io_buf_size) catch return;
    defer server.gpa.free(file_buf);

    var conn: Conn = .{
        .server = server,
        .io = io,
        .in = in,
        .out = out,
        .buf = file_buf,
    };

    while (true) {
        conn.body_consumed = false;
        conn.close_after = false;
        conn.server = server;
        var header_storage: [max_headers][]const u8 = undefined;
        var req = readRequest(&conn, &header_storage) catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => return,
            error.BadRequest, error.StreamTooLong => {
                sendSimple(&conn, 400, "bad request") catch {};
                return;
            },
        };
        server.touch();
        if (!req.keep_alive) conn.close_after = true;

        // a request answered elsewhere (a host's files)
        if (server.remote) |rm| if (req.authorized and std.mem.startsWith(u8, req.path, rm.prefix)) {
            conn.head = isMethod(&req, "HEAD");
            rm.handle(rm.ctx, &conn, &req) catch |err| switch (err) {
                error.WriteFailed, error.ReadFailed, error.EndOfStream => return,
                else => {
                    std.debug.print("request {s} {s} failed: {t}\n", .{ req.method, req.path, err });
                    sendSimple(&conn, 500, "internal error") catch {};
                    return;
                },
            };
            server.touch();
            conn.out.flush() catch return;
            if (!conn.body_consumed) {
                const len = req.content_length orelse 0;
                if (len > max_drain_body) return;
                conn.in.discardAll64(len) catch return;
            }
            if (conn.close_after) return;
            continue;
        };

        // the request's folder (a workspace's), once the token is right
        var scoped: Server = undefined;
        var scoped_root: ?Dir = null;
        defer if (scoped_root) |d| d.close(io);
        if (server.resolver) |rs| if (req.authorized) {
            const r = rs.resolve(rs.ctx, io, req.path) orelse {
                sendSimple(&conn, 404, "no such workspace, or it has no folder") catch return;
                conn.out.flush() catch return;
                if (!conn.body_consumed) {
                    const len = req.content_length orelse 0;
                    if (len > max_drain_body) return;
                    conn.in.discardAll64(len) catch return;
                }
                if (conn.close_after) return;
                continue;
            };
            scoped = server.*;
            scoped.root = r.root;
            scoped_root = r.root;
            req.path = r.path;
            conn.server = &scoped;
        };

        handle(&conn, &req) catch |err| switch (err) {
            error.WriteFailed, error.ReadFailed, error.EndOfStream => return,
            else => {
                std.debug.print("request {s} {s} failed: {t}\n", .{ req.method, req.path, err });
                sendSimple(&conn, 500, "internal error") catch {};
                return;
            },
        };
        server.touch();
        conn.out.flush() catch return;

        // Drain an unread body so the next request on this connection parses correctly.
        if (!conn.body_consumed) {
            const len = req.content_length orelse 0;
            if (len > max_drain_body) return;
            conn.in.discardAll64(len) catch return;
        }
        if (conn.close_after) return;
    }
}

const ReadRequestError = error{ EndOfStream, ReadFailed, BadRequest, StreamTooLong };

fn readRequest(conn: *Conn, header_storage: *[max_headers][]const u8) ReadRequestError!Request {
    const in = conn.in;
    const line = try in.takeDelimiterInclusive('\n');
    const request_line = std.mem.trimEnd(u8, line, "\r\n");

    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method = parts.next() orelse return error.BadRequest;
    const target = parts.next() orelse return error.BadRequest;
    const version = parts.next() orelse return error.BadRequest;
    if (method.len == 0 or target.len == 0 or target[0] != '/') return error.BadRequest;
    const http11 = std.mem.eql(u8, version, "HTTP/1.1");
    if (!http11 and !std.mem.eql(u8, version, "HTTP/1.0")) return error.BadRequest;

    var req: Request = .{
        .method = method,
        .path = target,
        .query = "",
        .http11 = http11,
        .keep_alive = http11,
        // (no token set: the agent server on a loopback address)
        .authorized = conn.server.config.token.len == 0,
    };
    if (std.mem.indexOfScalar(u8, target, '?')) |q| {
        req.path = target[0..q];
        req.query = target[q + 1 ..];
    }

    var n: usize = 0;
    while (true) {
        const raw = try in.takeDelimiterInclusive('\n');
        const hl = std.mem.trimEnd(u8, raw, "\r\n");
        if (hl.len == 0) break;
        if (n >= max_headers) return error.BadRequest;
        header_storage[n] = hl;
        n += 1;

        const colon = std.mem.indexOfScalar(u8, hl, ':') orelse return error.BadRequest;
        const name = hl[0..colon];
        const value = std.mem.trim(u8, hl[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "authorization")) {
            req.authorized = checkToken(conn.server.config.token, value);
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            req.content_length = std.fmt.parseInt(u64, value, 10) catch return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (std.ascii.eqlIgnoreCase(value, "close")) req.keep_alive = false;
            if (std.ascii.eqlIgnoreCase(value, "keep-alive")) req.keep_alive = true;
        } else if (std.ascii.eqlIgnoreCase(name, "range")) {
            req.range = value;
        } else if (std.ascii.eqlIgnoreCase(name, "content-range")) {
            req.content_range = value;
        } else if (std.ascii.eqlIgnoreCase(name, "x-if-sha256")) {
            req.if_sha256 = value;
        } else if (std.ascii.eqlIgnoreCase(name, "x-if-mtime")) {
            req.if_mtime = value;
        } else if (std.ascii.eqlIgnoreCase(name, "x-mtime")) {
            req.x_mtime = value;
        } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
            if (std.ascii.eqlIgnoreCase(value, "100-continue")) req.expect_continue = true;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            // Chunked request bodies are not supported; clients always know the size.
            return error.BadRequest;
        }
    }
    return req;
}

fn checkToken(expected: []const u8, header_value: []const u8) bool {
    const prefix = "Bearer ";
    if (header_value.len < prefix.len) return false;
    if (!std.ascii.eqlIgnoreCase(header_value[0..prefix.len], prefix)) return false;
    const got = std.mem.trim(u8, header_value[prefix.len..], " \t");
    if (got.len != expected.len) return false;
    // Constant-time compare so the token cannot be guessed byte by byte.
    var diff: u8 = 0;
    for (got, expected) |a, b| diff |= a ^ b;
    return diff == 0;
}

// ---------------------------------------------------------------------------
// Routing
// ---------------------------------------------------------------------------

fn handle(conn: *Conn, req: *const Request) !void {
    conn.head = isMethod(req, "HEAD");
    if (!req.authorized) {
        conn.close_after = true;
        return sendSimple(conn, 401, "bad token");
    }

    const path = req.path;
    if (std.mem.eql(u8, path, "/ping")) {
        if (!isMethod(req, "GET") and !isMethod(req, "HEAD")) return sendSimple(conn, 405, "method not allowed");
        return sendJson(conn, 200, "{\"ok\":true}");
    }
    if (std.mem.eql(u8, path, "/shutdown") and conn.server.config.allow_shutdown) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        conn.close_after = true;
        try sendJson(conn, 200, "{\"ok\":true,\"shutdown\":true}");
        try conn.out.flush();
        std.process.exit(0);
    }
    if (std.mem.startsWith(u8, path, "/files/")) {
        if (isMethod(req, "GET")) return getFile(conn, req, path["/files".len..], false);
        if (isMethod(req, "HEAD")) return getFile(conn, req, path["/files".len..], true);
        if (isMethod(req, "PUT")) return putFile(conn, req, path["/files".len..]);
        if (isMethod(req, "DELETE")) return deletePath(conn, req, path["/files".len..]);
        return sendSimple(conn, 405, "method not allowed");
    }
    if (std.mem.eql(u8, path, "/list") or std.mem.startsWith(u8, path, "/list/")) {
        if (!isMethod(req, "GET")) return sendSimple(conn, 405, "method not allowed");
        return listDir(conn, req, path["/list".len..]);
    }
    if (std.mem.eql(u8, path, "/mkdir") or std.mem.startsWith(u8, path, "/mkdir/")) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        return mkdir(conn, req, path["/mkdir".len..]);
    }
    if (std.mem.startsWith(u8, path, "/hash/")) {
        if (!isMethod(req, "GET")) return sendSimple(conn, 405, "method not allowed");
        return hashFile(conn, req, path["/hash".len..]);
    }
    if (std.mem.eql(u8, path, "/grep") or std.mem.startsWith(u8, path, "/grep/")) {
        if (!isMethod(req, "GET")) return sendSimple(conn, 405, "method not allowed");
        return grepDir(conn, req, path["/grep".len..]);
    }
    if (std.mem.eql(u8, path, "/exec")) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        return execCommand(conn, req);
    }
    if (std.mem.eql(u8, path, "/proc") or std.mem.startsWith(u8, path, "/proc/")) return procRoute(conn, req, path["/proc".len..]);
    if (std.mem.eql(u8, path, "/archive")) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        return archiveCreate(conn, req);
    }
    if (std.mem.eql(u8, path, "/extract")) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        return archiveExtract(conn, req);
    }
    if (std.mem.eql(u8, path, "/move")) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        return movePath(conn, req);
    }
    if (std.mem.startsWith(u8, path, "/commit/")) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        return commitFile(conn, req, path["/commit".len..]);
    }
    return sendSimple(conn, 404, "no such route");
}

pub fn isMethod(req: *const Request, m: []const u8) bool {
    return std.mem.eql(u8, req.method, m);
}

// ---------------------------------------------------------------------------
// Path safety
// ---------------------------------------------------------------------------

const PathError = error{ Forbidden, TooLong };

/// Percent-decodes `raw` and normalizes it into a relative path with `/`
/// separators, rejecting anything that could escape the root: `..`, absolute
/// paths, drive letters, backslashes, and characters Windows forbids in names.
/// Returns an empty slice for the root itself.
fn cleanPath(raw: []const u8, out: *[max_path_len]u8) PathError![]const u8 {
    var decoded_buf: [max_path_len]u8 = undefined;
    const decoded = percentDecode(raw, &decoded_buf) catch return error.TooLong;

    var len: usize = 0;
    var it = std.mem.splitScalar(u8, decoded, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return error.Forbidden;
        for (seg) |c| {
            switch (c) {
                0...31, '\\', ':', '*', '?', '"', '<', '>', '|', 127 => return error.Forbidden,
                else => {},
            }
        }
        // A segment made only of dots/spaces is not a valid Windows name.
        if (std.mem.trim(u8, seg, ". ").len == 0) return error.Forbidden;
        if (len + seg.len + 1 > out.len) return error.TooLong;
        if (len > 0) {
            out[len] = '/';
            len += 1;
        }
        @memcpy(out[len..][0..seg.len], seg);
        len += seg.len;
    }
    return out[0..len];
}

pub fn percentDecode(raw: []const u8, out: []u8) error{TooLong}![]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (n >= out.len) return error.TooLong;
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = hexVal(raw[i + 1]);
            const lo = hexVal(raw[i + 2]);
            if (hi != null and lo != null) {
                out[n] = (hi.? << 4) | lo.?;
                n += 1;
                i += 2;
                continue;
            }
        }
        out[n] = raw[i];
        n += 1;
    }
    return out[0..n];
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
            if (std.mem.eql(u8, kv[0..eq], key)) return kv[eq + 1 ..];
        } else if (std.mem.eql(u8, kv, key)) return "";
    }
    return null;
}

pub fn queryFlag(query: []const u8, key: []const u8) bool {
    const v = queryParam(query, key) orelse return false;
    return v.len == 0 or std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
}

/// Resolves the request path or sends the matching error response.
/// Returns null when a response was already sent.
fn resolvePath(conn: *Conn, raw: []const u8, out: *[max_path_len]u8) !?[]const u8 {
    return cleanPath(raw, out) catch |err| switch (err) {
        error.Forbidden => {
            try sendSimple(conn, 403, "path not allowed");
            return null;
        },
        error.TooLong => {
            try sendSimple(conn, 400, "path too long");
            return null;
        },
    };
}

fn dirOrDot(rel: []const u8) []const u8 {
    return if (rel.len == 0) "." else rel;
}

// ---------------------------------------------------------------------------
// Time helpers
// ---------------------------------------------------------------------------

/// Writes nanoseconds since the epoch as decimal seconds with 6 fraction digits.
fn writeMtime(w: *Io.Writer, ns: i96) !void {
    const secs = @divFloor(ns, std.time.ns_per_s);
    const micros: u32 = @intCast(@divFloor(@mod(ns, std.time.ns_per_s), std.time.ns_per_us));
    try w.print("{d}.{d:0>6}", .{ secs, micros });
}

/// Parses "seconds[.fraction]" into nanoseconds since the epoch.
fn parseMtime(s: []const u8) ?i96 {
    const dot = std.mem.indexOfScalar(u8, s, '.');
    const int_part = if (dot) |d| s[0..d] else s;
    const secs = std.fmt.parseInt(i64, int_part, 10) catch return null;
    var frac_ns: i64 = 0;
    if (dot) |d| {
        const frac = s[d + 1 ..];
        var scale: i64 = std.time.ns_per_s;
        for (frac, 0..) |c, i| {
            if (i >= 9) break;
            if (c < '0' or c > '9') return null;
            scale = @divExact(scale, 10);
            frac_ns += @as(i64, c - '0') * scale;
        }
    }
    return @as(i96, secs) * std.time.ns_per_s + frac_ns;
}

fn setFileMtime(server: *Server, rel: []const u8, ns: i96) !void {
    const io = server.io;
    const f = try server.root.openFile(io, rel, .{ .mode = .write_only, .allow_directory = false });
    defer f.close(io);
    try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = ns } } });
}

// ---------------------------------------------------------------------------
// Responses
// ---------------------------------------------------------------------------

fn statusText(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        206 => "Partial Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        411 => "Length Required",
        412 => "Precondition Failed",
        416 => "Range Not Satisfiable",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        else => "Unknown",
    };
}

pub fn writeStatusLine(conn: *Conn, code: u16) !void {
    try conn.out.print("HTTP/1.1 {d} {s}\r\n", .{ code, statusText(code) });
    if (conn.close_after) try conn.out.writeAll("Connection: close\r\n");
}

pub fn sendJson(conn: *Conn, code: u16, body: []const u8) !void {
    try writeStatusLine(conn, code);
    try conn.out.print("Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len});
    if (!conn.head) try conn.out.writeAll(body);
}

pub fn sendSimple(conn: *Conn, code: u16, message: []const u8) !void {
    if (code >= 400) conn.close_after = conn.close_after or !conn.body_consumed and code != 404 and code != 405 and code != 416 and code != 409;
    try writeStatusLine(conn, code);
    try conn.out.writeAll("Content-Type: application/json\r\n");
    // Body: {"error":"<message>"} with message escaped.
    var tmp: [512]u8 = undefined;
    var fw: Io.Writer = .fixed(&tmp);
    try fw.writeAll("{\"error\":");
    try writeJsonString(&fw, message);
    try fw.writeAll("}");
    const body = fw.buffered();
    try conn.out.print("Content-Length: {d}\r\n\r\n", .{body.len});
    if (!conn.head) try conn.out.writeAll(body);
}

pub fn writeJsonString(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...31 => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

// ---------------------------------------------------------------------------
// GET / HEAD /files/<path>
// ---------------------------------------------------------------------------

const ByteRange = struct { start: u64, end: u64 };

/// Parses a single `bytes=a-b`, `bytes=a-` or `bytes=-n` range against `size`.
/// Returns null if the header is malformed or unsatisfiable.
fn parseRange(header: []const u8, size: u64) ?ByteRange {
    if (!std.mem.startsWith(u8, header, "bytes=")) return null;
    const spec = header["bytes=".len..];
    if (std.mem.indexOfScalar(u8, spec, ',') != null) return null;
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return null;
    const a = std.mem.trim(u8, spec[0..dash], " ");
    const b = std.mem.trim(u8, spec[dash + 1 ..], " ");
    if (a.len == 0) {
        const suffix = std.fmt.parseInt(u64, b, 10) catch return null;
        if (suffix == 0 or size == 0) return null;
        const n = @min(suffix, size);
        return .{ .start = size - n, .end = size - 1 };
    }
    const start = std.fmt.parseInt(u64, a, 10) catch return null;
    if (start >= size) return null;
    const end = if (b.len == 0) size - 1 else @min(std.fmt.parseInt(u64, b, 10) catch return null, size - 1);
    if (end < start) return null;
    return .{ .start = start, .end = end };
}

fn getFile(conn: *Conn, req: *const Request, raw: []const u8, head_only: bool) !void {
    conn.body_consumed = true;
    const io = conn.io;
    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;
    if (rel.len == 0) return sendSimple(conn, 404, "not found");

    const file = conn.server.root.openFile(io, rel, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.BadPathName, error.NameTooLong => return sendSimple(conn, 404, "not found"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind == .directory) return sendSimple(conn, 404, "is a directory");

    var start: u64 = 0;
    var end: u64 = if (st.size == 0) 0 else st.size - 1;
    var partial = false;
    if (req.range) |range_header| {
        const r = parseRange(range_header, st.size) orelse {
            conn.body_consumed = true;
            try writeStatusLine(conn, 416);
            try conn.out.print("Content-Range: bytes */{d}\r\nContent-Length: 0\r\n\r\n", .{st.size});
            return;
        };
        start = r.start;
        end = r.end;
        partial = true;
    }
    const len: u64 = if (st.size == 0) 0 else end - start + 1;

    try writeStatusLine(conn, if (partial) 206 else 200);
    try conn.out.writeAll("Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\n");
    try conn.out.print("Content-Length: {d}\r\nX-Size: {d}\r\nX-Mtime: ", .{ len, st.size });
    try writeMtime(conn.out, st.mtime.nanoseconds);
    if (partial) try conn.out.print("\r\nContent-Range: bytes {d}-{d}/{d}", .{ start, end, st.size });
    try conn.out.writeAll("\r\n\r\n");
    if (head_only) return;

    var offset = start;
    var remaining = len;
    while (remaining > 0) {
        const want: usize = @intCast(@min(remaining, conn.buf.len));
        const n = try file.readPositional(io, &.{conn.buf[0..want]}, offset);
        if (n == 0) return error.EndOfStream; // file shrank under us
        try conn.out.writeAll(conn.buf[0..n]);
        offset += n;
        remaining -= n;
        conn.server.touch();
    }
}

// ---------------------------------------------------------------------------
// PUT /files/<path>
// ---------------------------------------------------------------------------

const ContentRange = struct { start: u64, end: u64, total: ?u64 };

/// Parses `bytes a-b/total` or `bytes a-b/*`.
fn parseContentRange(header: []const u8) ?ContentRange {
    if (!std.mem.startsWith(u8, header, "bytes ")) return null;
    const spec = std.mem.trim(u8, header["bytes ".len..], " ");
    const slash = std.mem.indexOfScalar(u8, spec, '/') orelse return null;
    const range = spec[0..slash];
    const total_s = spec[slash + 1 ..];
    const dash = std.mem.indexOfScalar(u8, range, '-') orelse return null;
    const start = std.fmt.parseInt(u64, range[0..dash], 10) catch return null;
    const end = std.fmt.parseInt(u64, range[dash + 1 ..], 10) catch return null;
    if (end < start) return null;
    const total: ?u64 = if (std.mem.eql(u8, total_s, "*")) null else std.fmt.parseInt(u64, total_s, 10) catch return null;
    if (total) |t| if (end >= t) return null;
    return .{ .start = start, .end = end, .total = total };
}

fn partName(rel: []const u8, buf: *[max_path_len + part_suffix.len]u8) []const u8 {
    @memcpy(buf[0..rel.len], rel);
    @memcpy(buf[rel.len..][0..part_suffix.len], part_suffix);
    return buf[0 .. rel.len + part_suffix.len];
}

fn ensureParentDirs(server: *Server, rel: []const u8) !void {
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/') orelse return;
    try server.root.createDirPath(server.io, rel[0..slash]);
}

fn putFile(conn: *Conn, req: *const Request, raw: []const u8) !void {
    const io = conn.io;
    const server = conn.server;
    if (server.config.read_only) return sendSimple(conn, 403, "server is read-only");

    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;
    if (rel.len == 0) return sendSimple(conn, 400, "missing file name");
    if (std.mem.endsWith(u8, rel, part_suffix)) return sendSimple(conn, 400, "reserved file name");

    const length = req.content_length orelse return sendSimple(conn, 400, "Content-Length required");
    var start: u64 = 0;
    var chunked_upload = false;
    if (req.content_range) |cr_header| {
        const cr = parseContentRange(cr_header) orelse return sendSimple(conn, 400, "bad Content-Range");
        if (cr.end - cr.start + 1 != length) return sendSimple(conn, 400, "Content-Range does not match Content-Length");
        start = cr.start;
        chunked_upload = true;
    }

    const cond_fail: ?[]const u8 = if (chunked_upload) null else if (req.if_sha256) |want|
        try ifShaFails(conn, rel, want)
    else if (req.if_mtime) |want|
        try ifMtimeFails(conn, rel, want)
    else
        null;
    if (cond_fail) |why| {
        // (the body is read and dropped: the connection goes on)
        if (length <= 64 << 20) {
            conn.in.discardAll64(length) catch return error.EndOfStream;
            conn.body_consumed = true;
        }
        return sendSimple(conn, 412, why);
    }

    ensureParentDirs(server, rel) catch |err| switch (err) {
        error.NotDir, error.PathAlreadyExists => return sendSimple(conn, 409, "parent is not a folder"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };

    var part_buf: [max_path_len + part_suffix.len]u8 = undefined;
    const part = partName(rel, &part_buf);
    const file = server.root.createFile(io, part, .{ .truncate = !chunked_upload }) catch |err| switch (err) {
        error.IsDir, error.NotDir => return sendSimple(conn, 409, "path is a folder"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };
    var file_open = true;
    defer if (file_open) file.close(io);

    if (req.expect_continue) {
        try conn.out.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
        try conn.out.flush();
    }

    // Stream the body straight into the .part file at the requested offset.
    var offset = start;
    var remaining = length;
    while (remaining > 0) {
        const want: usize = @intCast(@min(remaining, conn.buf.len));
        const n = try conn.in.readSliceShort(conn.buf[0..want]);
        if (n == 0) return error.EndOfStream;
        try file.writePositionalAll(io, conn.buf[0..n], offset);
        offset += n;
        remaining -= n;
        server.touch();
    }
    conn.body_consumed = true;
    file.close(io);
    file_open = false;

    if (chunked_upload) {
        // Caller finishes with POST /commit/<path> once all ranges are in.
        try writeStatusLine(conn, 200);
        try conn.out.print("Content-Type: application/json\r\nContent-Length: 0\r\nX-Received: {d}-{d}\r\n\r\n", .{ start, offset - 1 });
        return;
    }

    try finalizePart(server, rel, part);
    if (req.x_mtime) |m| {
        if (parseMtime(m)) |ns| setFileMtime(server, rel, ns) catch {};
    }
    try sendWritten(conn, rel);
}

/// Why a write conditioned on `want` (the SHA-256 of the content, hex, or
/// "none") must not happen (null: it may).
fn ifShaFails(conn: *Conn, rel: []const u8, want: []const u8) !?[]const u8 {
    const io = conn.io;
    const file = conn.server.root.openFile(io, rel, .{}) catch |err| switch (err) {
        error.FileNotFound => return if (std.mem.eql(u8, want, "none")) null else "the file is gone from the server",
        else => return err,
    };
    defer file.close(io);
    if (std.mem.eql(u8, want, "none")) return "the file exists";
    var h = Sha256.init(.{});
    var off: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{conn.buf}, off);
        if (n == 0) break;
        h.update(conn.buf[0..n]);
        off += n;
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    h.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.ascii.eqlIgnoreCase(&hex, want)) return "the file changed on the server";
    return null;
}

/// Why a write conditioned on `want` (an mtime, or "none") must not happen
/// (null: it may).
fn ifMtimeFails(conn: *Conn, rel: []const u8, want: []const u8) !?[]const u8 {
    const st = conn.server.root.statFile(conn.io, rel, .{}) catch |err| switch (err) {
        error.FileNotFound => return if (std.mem.eql(u8, want, "none")) null else "the file is gone from the server",
        else => return err,
    };
    if (std.mem.eql(u8, want, "none")) return "the file exists";
    const ns = parseMtime(want) orelse return "bad X-If-Mtime";
    // (compared to the microsecond: what writeMtime gives)
    if (@divFloor(st.mtime.nanoseconds, 1000) != @divFloor(ns, 1000)) return "the file changed on the server";
    return null;
}

/// 201 with the file's mtime now: {"ok":true,"mtime":...}.
fn sendWritten(conn: *Conn, rel: []const u8) !void {
    const st = conn.server.root.statFile(conn.io, rel, .{}) catch return sendJson(conn, 201, "{\"ok\":true}");
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try w.writeAll("{\"ok\":true,\"mtime\":");
    try writeMtime(&w, st.mtime.nanoseconds);
    try w.writeAll("}");
    try sendJson(conn, 201, w.buffered());
}

fn finalizePart(server: *Server, rel: []const u8, part: []const u8) !void {
    const io = server.io;
    Dir.rename(server.root, part, server.root, rel, io) catch |err| switch (err) {
        // Windows refuses to replace a file that another process has open; retry once
        // after deleting the target explicitly.
        error.AccessDenied, error.PermissionDenied, error.FileBusy => {
            server.root.deleteFile(io, rel) catch {};
            try Dir.rename(server.root, part, server.root, rel, io);
        },
        else => return err,
    };
}

// ---------------------------------------------------------------------------
// POST /commit/<path>?size=<n>
// ---------------------------------------------------------------------------

fn commitFile(conn: *Conn, req: *const Request, raw: []const u8) !void {
    const io = conn.io;
    const server = conn.server;
    if (server.config.read_only) return sendSimple(conn, 403, "server is read-only");

    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;
    if (rel.len == 0) return sendSimple(conn, 400, "missing file name");

    var part_buf: [max_path_len + part_suffix.len]u8 = undefined;
    const part = partName(rel, &part_buf);

    const st = server.root.statFile(io, part, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return sendSimple(conn, 404, "no partial upload"),
        else => return err,
    };
    if (queryParam(req.query, "size")) |size_s| {
        const expected = std.fmt.parseInt(u64, size_s, 10) catch return sendSimple(conn, 400, "bad size");
        if (expected != st.size) {
            var tmp: [128]u8 = undefined;
            const body = try std.fmt.bufPrint(&tmp, "{{\"error\":\"size mismatch\",\"expected\":{d},\"actual\":{d}}}", .{ expected, st.size });
            return sendJson(conn, 409, body);
        }
    }
    try finalizePart(server, rel, part);
    if (req.x_mtime) |m| {
        if (parseMtime(m)) |ns| setFileMtime(server, rel, ns) catch {};
    }
    try sendWritten(conn, rel);
}

// ---------------------------------------------------------------------------
// DELETE /files/<path>[?recursive=1]
// ---------------------------------------------------------------------------

fn deletePath(conn: *Conn, req: *const Request, raw: []const u8) !void {
    conn.body_consumed = req.content_length == null or req.content_length.? == 0;
    const io = conn.io;
    const server = conn.server;
    if (server.config.read_only) return sendSimple(conn, 403, "server is read-only");

    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;
    if (rel.len == 0) return sendSimple(conn, 403, "refusing to delete root");

    server.root.deleteFile(io, rel) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return sendSimple(conn, 404, "not found"),
        error.IsDir, error.AccessDenied, error.PermissionDenied => {
            // Directories on Windows report AccessDenied from unlink; try as a folder.
            if (queryFlag(req.query, "recursive")) {
                server.root.deleteTree(io, rel) catch |e| switch (e) {
                    error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
                    else => return e,
                };
            } else {
                server.root.deleteDir(io, rel) catch |e| switch (e) {
                    error.DirNotEmpty => return sendSimple(conn, 409, "folder not empty (use ?recursive=1)"),
                    error.FileNotFound => return sendSimple(conn, 404, "not found"),
                    error.NotDir, error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
                    else => return e,
                };
            }
        },
        else => return err,
    };
    try writeStatusLine(conn, 204);
    try conn.out.writeAll("Content-Length: 0\r\n\r\n");
}

// ---------------------------------------------------------------------------
// GET /list/<folder>[?recursive=1]
// ---------------------------------------------------------------------------

fn listDir(conn: *Conn, req: *const Request, raw: []const u8) !void {
    conn.body_consumed = true;
    const io = conn.io;
    const server = conn.server;

    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;
    const recursive = queryFlag(req.query, "recursive");

    const dir = server.root.openDir(io, dirOrDot(rel), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return sendSimple(conn, 404, "folder not found"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };
    defer dir.close(io);

    try writeStatusLine(conn, 200);
    try conn.out.writeAll("Content-Type: application/x-ndjson\r\nTransfer-Encoding: chunked\r\n\r\n");

    var prefix: [max_path_len]u8 = undefined;
    try listEntries(conn, dir, &prefix, 0, recursive);
    try conn.out.writeAll("0\r\n\r\n");
}

/// Streams one JSON line per entry as its own HTTP chunk, recursing into
/// sub folders when asked. Nothing is accumulated, so huge trees stay cheap.
fn listEntries(conn: *Conn, dir: Dir, prefix: *[max_path_len]u8, prefix_len: usize, recursive: bool) !void {
    const io = conn.io;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, part_suffix)) continue;
        if (entry.kind != .file and entry.kind != .directory) continue;
        if (prefix_len + entry.name.len > prefix.len) continue;

        const st = dir.statFile(io, entry.name, .{}) catch continue;

        @memcpy(prefix[prefix_len..][0..entry.name.len], entry.name);
        const full = prefix[0 .. prefix_len + entry.name.len];

        var line_buf: [max_path_len + 128]u8 = undefined;
        var lw: Io.Writer = .fixed(&line_buf);
        try lw.writeAll("{\"path\":");
        try writeJsonString(&lw, full);
        try lw.print(",\"type\":\"{s}\",\"size\":{d},\"mtime\":", .{
            if (entry.kind == .directory) "dir" else "file",
            if (entry.kind == .directory) 0 else st.size,
        });
        try writeMtime(&lw, st.mtime.nanoseconds);
        try lw.writeAll("}\n");
        const line = lw.buffered();
        try conn.out.print("{x}\r\n", .{line.len});
        try conn.out.writeAll(line);
        try conn.out.writeAll("\r\n");
        conn.server.touch();

        if (recursive and entry.kind == .directory) {
            const sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            if (full.len + 1 <= prefix.len) {
                prefix[full.len] = '/';
                try listEntries(conn, sub, prefix, full.len + 1, true);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// GET /grep/<folder>?q=<text>[&regex=1][&glob=*.py&glob=*.md][&ignore_case=1]
//                   [&recursive=0][&max=10000][&max_size=10485760]
//
// Text search over files under <folder>. `q` is a literal substring, or with
// `regex=1` an mvzr regex (see docs/ZIG_0.17_NOTES.md for the syntax subset;
// a pattern it cannot compile gets 400 "bad regex"). Streams one JSON
// line per matching line: {"path","line","text"} with path relative to
// <folder>, then a final {"done":true,"files":n,"matches":m,"truncated":b}.
// Files containing a NUL byte or larger than max_size are skipped.
// ---------------------------------------------------------------------------

const max_globs = 8;
const grep_max_text = 4096;

const GrepOptions = struct {
    needle: []const u8,
    /// Compiled pattern when `regex=1`; null means literal substring search.
    regex: ?Regex,
    globs: [max_globs][]const u8,
    glob_count: usize,
    ignore_case: bool,
    recursive: bool,
    max_matches: u64,
    max_size: u64,
};

/// Files are opened by several threads at once: on Windows the first open of a
/// freshly written file is slow (antivirus scan, ~5 ms), and that latency
/// dominates a cold search unless it is overlapped.
const grep_workers = 8;

const GrepJob = struct {
    conn: *Conn,
    dir: Dir,
    opts: *const GrepOptions,
    /// Relative paths of candidate files (owned by the job, freed after).
    paths: [][]const u8,
    next: std.atomic.Value(usize) = .init(0),
    files: std.atomic.Value(u64) = .init(0),
    matches: std.atomic.Value(u64) = .init(0),
    truncated: std.atomic.Value(bool) = .init(false),
    /// Set when writing to the client failed; workers stop.
    failed: std.atomic.Value(bool) = .init(false),
    out_mutex: Io.Mutex = .init,
};

fn grepDir(conn: *Conn, req: *const Request, raw: []const u8) !void {
    conn.body_consumed = true;
    const io = conn.io;
    const server = conn.server;

    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;

    var qbuf: [4096]u8 = undefined;
    const q_raw = queryParam(req.query, "q") orelse return sendSimple(conn, 400, "missing q parameter");
    const needle = percentDecode(q_raw, &qbuf) catch return sendSimple(conn, 400, "q too long");
    if (needle.len == 0) return sendSimple(conn, 400, "empty q parameter");

    const use_regex = queryFlag(req.query, "regex");
    var ignore_case = queryFlag(req.query, "ignore_case");
    var norm_buf: [8192]u8 = undefined;
    var lowered_needle: [8192]u8 = undefined;
    var pattern = needle;
    if (use_regex) {
        const norm = normalizePattern(needle, &norm_buf) catch |err| switch (err) {
            error.Unsupported => return sendSimple(conn, 400, "bad regex: unsupported syntax"),
            error.TooLong => return sendSimple(conn, 400, "bad regex: too long"),
        };
        pattern = norm.pattern;
        ignore_case = ignore_case or norm.ignore_case;
    }
    var opts: GrepOptions = .{
        .needle = if (ignore_case and use_regex) lowerPattern(pattern, &lowered_needle) else pattern,
        .regex = null,
        .globs = undefined,
        .glob_count = 0,
        .ignore_case = ignore_case,
        .recursive = !(queryParam(req.query, "recursive") != null and !queryFlag(req.query, "recursive")),
        .max_matches = 10_000,
        .max_size = 10 * 1024 * 1024,
    };
    if (use_regex) {
        opts.regex = Regex.compile(opts.needle) orelse return sendSimple(conn, 400, "bad regex");
    }
    if (queryParam(req.query, "max")) |v| opts.max_matches = std.fmt.parseInt(u64, v, 10) catch return sendSimple(conn, 400, "bad max");
    if (queryParam(req.query, "max_size")) |v| opts.max_size = std.fmt.parseInt(u64, v, 10) catch return sendSimple(conn, 400, "bad max_size");

    var glob_storage: [max_globs][256]u8 = undefined;
    var it = std.mem.splitScalar(u8, req.query, '&');
    while (it.next()) |kv| {
        if (!std.mem.startsWith(u8, kv, "glob=")) continue;
        if (opts.glob_count >= max_globs) return sendSimple(conn, 400, "too many glob parameters");
        const g = percentDecode(kv["glob=".len..], &glob_storage[opts.glob_count]) catch return sendSimple(conn, 400, "glob too long");
        if (g.len == 0) continue;
        opts.globs[opts.glob_count] = g;
        opts.glob_count += 1;
    }

    const dir = server.root.openDir(io, dirOrDot(rel), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return sendSimple(conn, 404, "folder not found"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };
    defer dir.close(io);

    try writeStatusLine(conn, 200);
    try conn.out.writeAll("Content-Type: application/x-ndjson\r\nTransfer-Encoding: chunked\r\n\r\n");

    // Phase 1: walk the tree and collect candidate file paths.
    const gpa = server.gpa;
    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    var prefix: [max_path_len]u8 = undefined;
    try collectGrepPaths(conn, dir, &prefix, 0, &opts, &paths);

    // Phase 2: search the files on a small pool of threads.
    var job: GrepJob = .{ .conn = conn, .dir = dir, .opts = &opts, .paths = paths.items };
    const n_workers = @min(grep_workers, paths.items.len);
    var threads: [grep_workers]?std.Thread = @splat(null);
    for (threads[0..n_workers]) |*slot| {
        slot.* = std.Thread.spawn(.{}, grepWorker, .{&job}) catch null;
    }
    // The request thread works too, so a failed spawn just means less parallelism.
    grepWorker(&job);
    for (threads[0..n_workers]) |slot| if (slot) |t| t.join();
    if (job.failed.load(.monotonic)) return error.WriteFailed;

    var tmp: [160]u8 = undefined;
    const summary = try std.fmt.bufPrint(&tmp, "{{\"done\":true,\"files\":{d},\"matches\":{d},\"truncated\":{}}}\n", .{
        job.files.load(.monotonic),
        job.matches.load(.monotonic),
        job.truncated.load(.monotonic),
    });
    try writeChunk(conn.out, summary);
    try conn.out.writeAll("0\r\n\r\n");
}

fn collectGrepPaths(conn: *Conn, dir: Dir, prefix: *[max_path_len]u8, prefix_len: usize, opts: *const GrepOptions, paths: *std.ArrayList([]const u8)) !void {
    const io = conn.io;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, part_suffix)) continue;
        if (prefix_len + entry.name.len > prefix.len) continue;
        @memcpy(prefix[prefix_len..][0..entry.name.len], entry.name);
        const full = prefix[0 .. prefix_len + entry.name.len];

        if (entry.kind == .directory) {
            if (!opts.recursive) continue;
            const sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            if (full.len + 1 <= prefix.len) {
                prefix[full.len] = '/';
                try collectGrepPaths(conn, sub, prefix, full.len + 1, opts, paths);
            }
            continue;
        }
        if (entry.kind != .file) continue;
        if (opts.glob_count > 0 and !globMatchesAny(opts, full, entry.name)) continue;
        try paths.append(conn.server.gpa, try conn.server.gpa.dupe(u8, full));
    }
}

fn grepWorker(job: *GrepJob) void {
    const io = job.conn.io;
    const gpa = job.conn.server.gpa;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    while (true) {
        if (job.truncated.load(.monotonic) or job.failed.load(.monotonic)) return;
        const idx = job.next.fetchAdd(1, .monotonic);
        if (idx >= job.paths.len) return;
        out.clearRetainingCapacity();
        grepOneFile(job, job.paths[idx], &out, &scratch) catch continue;
        if (out.items.len == 0) continue;

        job.out_mutex.lockUncancelable(io);
        defer job.out_mutex.unlock(io);
        job.conn.out.writeAll(out.items) catch {
            job.failed.store(true, .monotonic);
            return;
        };
        job.conn.server.touch();
    }
}

/// Reads one file and appends its match lines (already chunk-framed) to `out`.
fn grepOneFile(job: *GrepJob, rel_path: []const u8, out: *std.ArrayList(u8), scratch: *std.ArrayList(u8)) !void {
    const io = job.conn.io;
    const gpa = job.conn.server.gpa;
    const opts = job.opts;

    const file = try job.dir.openFile(io, rel_path, .{ .allow_directory = false });
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file or st.size > opts.max_size) return;
    const data_buf = try gpa.alloc(u8, @intCast(st.size));
    defer gpa.free(data_buf);
    const got = try file.readPositionalAll(io, data_buf, 0);
    const data = data_buf[0..got];
    if (std.mem.findScalar(u8, data, 0) != null) return; // binary
    _ = job.files.fetchAdd(1, .monotonic);

    var line_no: u64 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const hit = if (opts.regex) |*re| blk: {
            if (!opts.ignore_case) break :blk re.isMatch(line);
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(gpa, line.len);
            for (line) |c| scratch.appendAssumeCapacity(std.ascii.toLower(c));
            break :blk re.isMatch(scratch.items);
        } else if (opts.ignore_case)
            std.ascii.findIgnoreCase(line, opts.needle) != null
        else
            std.mem.find(u8, line, opts.needle) != null;
        if (!hit) continue;
        if (job.matches.fetchAdd(1, .monotonic) >= opts.max_matches) {
            job.truncated.store(true, .monotonic);
            return;
        }
        const text = line[0..@min(line.len, grep_max_text)];
        var line_buf: [max_path_len + grep_max_text * 6 + 64]u8 = undefined;
        var lw: Io.Writer = .fixed(&line_buf);
        try lw.writeAll("{\"path\":");
        try writeJsonString(&lw, rel_path);
        try lw.print(",\"line\":{d},\"text\":", .{line_no});
        try writeJsonString(&lw, text);
        try lw.writeAll("}\n");
        var head: [24]u8 = undefined;
        try out.appendSlice(gpa, try std.fmt.bufPrint(&head, "{x}\r\n", .{lw.buffered().len}));
        try out.appendSlice(gpa, lw.buffered());
        try out.appendSlice(gpa, "\r\n");
    }
}

pub fn writeChunk(out: *Io.Writer, data: []const u8) !void {
    try out.print("{x}\r\n", .{data.len});
    try out.writeAll(data);
    try out.writeAll("\r\n");
}

/// Lowercases the literal characters of a regex for case-insensitive matching
/// against a lowercased line. Characters following a backslash are kept, so
/// escapes such as `\\W` and `\\S` keep their meaning.
fn lowerPattern(pattern: []const u8, out: *[8192]u8) []const u8 {
    var escaped = false;
    for (pattern, 0..) |c, i| {
        out[i] = if (escaped) c else std.ascii.toLower(c);
        escaped = !escaped and c == '\\';
    }
    return out[0..pattern.len];
}

fn globMatchesAny(opts: *const GrepOptions, rel_path: []const u8, name: []const u8) bool {
    for (opts.globs[0..opts.glob_count]) |g| {
        if (globMatch(g, name) or globMatch(g, rel_path)) return true;
    }
    return false;
}

/// Minimal fnmatch: `*` matches any run of characters (including `/`), `?` one
/// character. No character classes. Case-insensitive to match Windows names.
fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t]))) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star_p = p;
            star_t = t;
            p += 1;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

// ---------------------------------------------------------------------------
// POST /exec   (only with --allow-exec)
//
// Body (JSON):
//   {"argv": ["git", "status"]}            program and arguments, or
//   {"shell": "dir /b *.txt"}              one command line for cmd.exe /c (sh -c elsewhere)
//   "cwd": "sub/folder"                    working directory, relative to --root (default: root)
//   "timeout": 30                          seconds; the whole process tree is killed when exceeded
//   "stdin": "text" | "stdin_b64": "..."   data for the child's stdin (default: no stdin)
//   "env": {"NAME": "value"}               added to / overriding the server's environment
//
// Response: chunked JSON lines, streamed while the command runs:
//   {"o":"<base64>"}   stdout bytes        {"e":"<base64>"}   stderr bytes
//   {"hb":1}           heartbeat every 10 s so idle connections are not dropped
//   {"exit":0,"term":"exited","timed_out":false,"ms":123}     always last
// A command that cannot be started gets 400 {"error":"spawn failed: <reason>"}.
// ---------------------------------------------------------------------------

const max_exec_body = 64 * 1024 * 1024;
const exec_read_chunk = 48 * 1024;

const win_job = struct {
    extern "kernel32" fn CreateJobObjectW(attrs: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, exit_code: c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetExitCodeProcess(process: windows.HANDLE, code: *u32) callconv(.winapi) c_int;

    const IO_COUNTERS = extern struct { v: [6]u64 };
    const BASIC_LIMIT = extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: u32 = 0,
        MinimumWorkingSetSize: usize = 0,
        MaximumWorkingSetSize: usize = 0,
        ActiveProcessLimit: u32 = 0,
        Affinity: usize = 0,
        PriorityClass: u32 = 0,
        SchedulingClass: u32 = 0,
    };
    const EXTENDED_LIMIT = extern struct {
        Basic: BASIC_LIMIT = .{},
        IoInfo: IO_COUNTERS = .{ .v = @splat(0) },
        ProcessMemoryLimit: usize = 0,
        JobMemoryLimit: usize = 0,
        PeakProcessMemoryUsed: usize = 0,
        PeakJobMemoryUsed: usize = 0,
    };
    const JobObjectExtendedLimitInformation = 9;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;
};

/// Handle on "the command and everything it started", so a timeout or a
/// dropped client kills grandchildren too (e.g. what `cmd /c` launched).
const ProcessTree = struct {
    job: if (is_windows) ?windows.HANDLE else void,
    pid: if (is_windows) void else std.posix.pid_t,

    fn init(id: std.process.Child.Id) ProcessTree {
        if (is_windows) {
            const job = win_job.CreateJobObjectW(null, null);
            if (job) |j| {
                // Children also die if the server itself exits.
                const info: win_job.EXTENDED_LIMIT = .{ .Basic = .{ .LimitFlags = win_job.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE } };
                _ = win_job.SetInformationJobObject(j, win_job.JobObjectExtendedLimitInformation, &info, @sizeOf(win_job.EXTENDED_LIMIT));
                _ = win_job.AssignProcessToJobObject(j, id);
            }
            return .{ .job = job, .pid = {} };
        }
        return .{ .job = {}, .pid = id };
    }

    fn kill(t: *const ProcessTree) void {
        if (is_windows) {
            if (t.job) |j| _ = win_job.TerminateJobObject(j, 1);
        } else {
            // The child was started as its own process group leader.
            std.posix.kill(-t.pid, .KILL) catch {};
        }
    }

    fn deinit(t: *const ProcessTree) void {
        if (is_windows) {
            if (t.job) |j| windows.CloseHandle(j);
        }
    }
};

const ExecJob = struct {
    conn: *Conn,
    tree: ProcessTree,
    timeout_ms: i64,
    start_ms: i64,
    out_mutex: Io.Mutex = .init,
    failed: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),

    /// Sends one JSON line as an HTTP chunk and flushes it. Safe from any thread.
    fn sendFrame(job: *ExecJob, line: []const u8) void {
        if (job.failed.load(.monotonic)) return;
        const io = job.conn.io;
        job.out_mutex.lockUncancelable(io);
        defer job.out_mutex.unlock(io);
        const out = job.conn.out;
        const ok = blk: {
            writeChunk(out, line) catch break :blk false;
            out.flush() catch break :blk false;
            break :blk true;
        };
        if (!ok) {
            // Client went away: stop the command instead of leaving it running.
            job.failed.store(true, .monotonic);
            job.tree.kill();
        }
    }
};

fn nowMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

/// Reads one of the child's pipes until EOF, forwarding data as base64 frames.
fn execPump(job: *ExecJob, file: File, key: u8) void {
    const io = job.conn.io;
    var raw: [exec_read_chunk]u8 = undefined;
    const enc = std.base64.standard.Encoder;
    var frame: [16 + ((exec_read_chunk + 2) / 3) * 4]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&raw}) catch return; // EndOfStream, BrokenPipe, ...
        if (n == 0) continue;
        const head = "{\"?\":\"";
        @memcpy(frame[0..head.len], head);
        frame[2] = key;
        const b64 = enc.encode(frame[head.len..], raw[0..n]);
        const tail = "\"}\n";
        @memcpy(frame[head.len + b64.len ..][0..tail.len], tail);
        job.sendFrame(frame[0 .. head.len + b64.len + tail.len]);
        job.conn.server.touch();
    }
}

/// Enforces the timeout, keeps the idle watchdog quiet and sends heartbeats.
fn execTimer(job: *ExecJob) void {
    const io = job.conn.io;
    var last_hb = job.start_ms;
    while (!job.done.load(.monotonic)) {
        io.sleep(.fromMilliseconds(50), .awake) catch {};
        job.conn.server.touch();
        const now = nowMs(io);
        if (job.timeout_ms > 0 and now - job.start_ms >= job.timeout_ms and !job.timed_out.load(.monotonic)) {
            job.timed_out.store(true, .monotonic);
            job.tree.kill();
        }
        if (now - last_hb >= 10_000) {
            last_hb = now;
            job.sendFrame("{\"hb\":1}\n");
        }
    }
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |str| str,
        else => null,
    };
}

fn execCommand(conn: *Conn, req: *const Request) !void {
    const io = conn.io;
    const server = conn.server;
    const gpa = server.gpa;
    if (!server.config.allow_exec) return sendSimple(conn, 403, "exec is disabled (start the server with --allow-exec)");

    // ---- read and parse the JSON request -----------------------------------
    const length = req.content_length orelse return sendSimple(conn, 400, "Content-Length required");
    if (length > max_exec_body) return sendSimple(conn, 400, "request body too large");
    const body = try gpa.alloc(u8, @intCast(length));
    defer gpa.free(body);
    try conn.in.readSliceAll(body);
    conn.body_consumed = true;

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch return sendSimple(conn, 400, "body is not valid JSON");
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return sendSimple(conn, 400, "body must be a JSON object"),
    };

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var shell_cmdline: ?[]const u8 = null;
    if (obj.get("argv")) |v| {
        const arr = switch (v) {
            .array => |a| a,
            else => return sendSimple(conn, 400, "argv must be an array of strings"),
        };
        for (arr.items) |item| switch (item) {
            .string => |str| try argv.append(gpa, str),
            else => return sendSimple(conn, 400, "argv must be an array of strings"),
        };
    } else if (jsonString(obj, "shell")) |cmdline| {
        if (cmdline.len == 0) return sendSimple(conn, 400, "shell command is empty");
        if (is_windows) {
            shell_cmdline = cmdline; // needs a verbatim command line, see spawnShellWindows
        } else {
            try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", cmdline });
        }
    }
    if (shell_cmdline == null and (argv.items.len == 0 or argv.items[0].len == 0))
        return sendSimple(conn, 400, "need \"argv\" (array) or \"shell\" (string)");

    var timeout_ms: i64 = 0;
    if (obj.get("timeout")) |v| switch (v) {
        .integer => |n| timeout_ms = std.math.cast(i64, n * 1000) orelse 0,
        .float => |f| timeout_ms = @intFromFloat(f * 1000.0),
        .null => {},
        else => return sendSimple(conn, 400, "timeout must be a number of seconds"),
    };
    if (timeout_ms < 0) timeout_ms = 0;

    // stdin: plain text or base64.
    var stdin_owned: ?[]u8 = null;
    defer if (stdin_owned) |b| gpa.free(b);
    var stdin_data: ?[]const u8 = jsonString(obj, "stdin");
    if (jsonString(obj, "stdin_b64")) |b64| {
        const dec = std.base64.standard.Decoder;
        const size = dec.calcSizeForSlice(b64) catch return sendSimple(conn, 400, "stdin_b64 is not valid base64");
        const buf = try gpa.alloc(u8, size);
        stdin_owned = buf;
        dec.decode(buf, b64) catch return sendSimple(conn, 400, "stdin_b64 is not valid base64");
        stdin_data = buf;
    }

    // Environment: server's own plus overrides.
    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (obj.get("env")) |v| switch (v) {
        .object => |env_obj| {
            env_map = try server.environ.clone(gpa);
            var it = env_obj.iterator();
            while (it.next()) |kv| switch (kv.value_ptr.*) {
                .string => |val| {
                    if (kv.key_ptr.len == 0 or std.mem.findScalar(u8, kv.key_ptr.*, '=') != null or std.mem.findScalar(u8, kv.key_ptr.*, 0) != null)
                        return sendSimple(conn, 400, "invalid env variable name");
                    try env_map.?.put(kv.key_ptr.*, val);
                },
                else => return sendSimple(conn, 400, "env values must be strings"),
            };
        },
        .null => {},
        else => return sendSimple(conn, 400, "env must be an object"),
    };

    // Working directory: inside --root, like every other path.
    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, jsonString(obj, "cwd") orelse "", &pbuf)) orelse return;
    const cwd_dir = server.root.openDir(io, dirOrDot(rel), .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return sendSimple(conn, 404, "cwd not found"),
        else => return err,
    };
    defer cwd_dir.close(io);

    // ---- start the process ---------------------------------------------------
    var child: ?std.process.Child = null;
    var raw: ?RawProc = null;
    {
        server.spawn_mutex.lockUncancelable(io);
        defer server.spawn_mutex.unlock(io);
        if (shell_cmdline) |cmdline| {
            raw = spawnShellWindows(server, cmdline, cwd_dir, if (env_map) |*m| m else null, stdin_data != null) catch |err| {
                var tmp: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&tmp, "spawn failed: {t}", .{err}) catch "spawn failed";
                return sendSimple(conn, 400, msg);
            };
        } else {
            child = std.process.spawn(io, .{
                .argv = argv.items,
                .cwd = .{ .dir = cwd_dir },
                .environ_map = if (env_map) |*m| m else null,
                .stdin = if (stdin_data != null) .pipe else .ignore,
                .stdout = .pipe,
                .stderr = .pipe,
                .create_no_window = true,
                .pgid = if (is_windows) null else 0,
            }) catch |err| {
                var tmp: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&tmp, "spawn failed: {t}", .{err}) catch "spawn failed";
                return sendSimple(conn, 400, msg);
            };
        }
    }
    const proc_id: std.process.Child.Id = if (raw) |r| r.process else child.?.id.?;
    const proc_stdout: File = if (raw) |r| r.stdout else child.?.stdout.?;
    const proc_stderr: File = if (raw) |r| r.stderr else child.?.stderr.?;
    const proc_stdin: ?File = if (raw) |r| r.stdin else child.?.stdin;

    var job: ExecJob = .{
        .conn = conn,
        .tree = .init(proc_id),
        .timeout_ms = timeout_ms,
        .start_ms = nowMs(io),
    };
    defer job.tree.deinit();

    // From here on the response is a stream; errors can no longer become a status code.
    const header_ok = blk: {
        writeStatusLine(conn, 200) catch break :blk false;
        conn.out.writeAll("Content-Type: application/x-ndjson\r\nTransfer-Encoding: chunked\r\n\r\n") catch break :blk false;
        conn.out.flush() catch break :blk false;
        break :blk true;
    };
    if (!header_ok) {
        job.failed.store(true, .monotonic);
        job.tree.kill();
    }

    const out_thread = std.Thread.spawn(.{}, execPump, .{ &job, proc_stdout, 'o' }) catch null;
    const err_thread = std.Thread.spawn(.{}, execPump, .{ &job, proc_stderr, 'e' }) catch null;
    const timer_thread = std.Thread.spawn(.{}, execTimer, .{&job}) catch null;
    if (out_thread == null or err_thread == null) job.tree.kill(); // cannot drain pipes: do not deadlock

    if (proc_stdin) |stdin| {
        stdin.writeStreamingAll(io, stdin_data.?) catch {}; // child may exit without reading
        stdin.close(io);
        if (child) |*c| c.stdin = null;
    }

    if (out_thread) |t| t.join();
    if (err_thread) |t| t.join();
    job.done.store(true, .monotonic);
    if (timer_thread) |t| t.join();

    var exit_code: ?u32 = null;
    var term_name: []const u8 = "exited";
    if (is_windows) {
        // Full 32-bit exit code (std truncates it to 8 bits).
        _ = windows.ntdll.NtWaitForSingleObject(proc_id, .FALSE, null);
        var code: u32 = 0;
        if (win_job.GetExitCodeProcess(proc_id, &code) != 0) exit_code = code else term_name = "unknown";
        if (child) |*c| {
            _ = c.wait(io) catch {};
        } else if (raw) |r| r.close();
    } else {
        const term = child.?.wait(io) catch std.process.Child.Term{ .unknown = 0 };
        switch (term) {
            .exited => |c| exit_code = c,
            .signal => term_name = "signal",
            .stopped => term_name = "stopped",
            .unknown => term_name = "unknown",
        }
    }

    if (job.failed.load(.monotonic)) return error.WriteFailed;
    var tmp: [160]u8 = undefined;
    var fw: Io.Writer = .fixed(&tmp);
    try fw.writeAll("{\"exit\":");
    if (exit_code) |c| try fw.print("{d}", .{c}) else try fw.writeAll("null");
    try fw.print(",\"term\":\"{s}\",\"timed_out\":{},\"ms\":{d}}}\n", .{ term_name, job.timed_out.load(.monotonic), nowMs(io) - job.start_ms });
    try writeChunk(conn.out, fw.buffered());
    try conn.out.writeAll("0\r\n\r\n");
}

/// A process started with CreateProcessW directly (Windows shell commands).
const RawProc = if (is_windows) struct {
    process: windows.HANDLE,
    thread: windows.HANDLE,
    stdin: ?File,
    stdout: File,
    stderr: File,

    fn close(r: RawProc) void {
        windows.CloseHandle(r.stdout.handle);
        windows.CloseHandle(r.stderr.handle);
        windows.CloseHandle(r.thread);
        windows.CloseHandle(r.process);
    }
} else struct {
    process: std.posix.pid_t,
    stdin: ?File,
    stdout: File,
    stderr: File,
};

const win_proc = struct {
    const HANDLE = windows.HANDLE;
    const SECURITY_ATTRIBUTES = extern struct {
        nLength: u32 = @sizeOf(SECURITY_ATTRIBUTES),
        lpSecurityDescriptor: ?*anyopaque = null,
        bInheritHandle: c_int = 1,
    };
    const STARTUPINFOW = extern struct {
        cb: u32 = @sizeOf(STARTUPINFOW),
        lpReserved: ?[*:0]u16 = null,
        lpDesktop: ?[*:0]u16 = null,
        lpTitle: ?[*:0]u16 = null,
        dwX: u32 = 0,
        dwY: u32 = 0,
        dwXSize: u32 = 0,
        dwYSize: u32 = 0,
        dwXCountChars: u32 = 0,
        dwYCountChars: u32 = 0,
        dwFillAttribute: u32 = 0,
        dwFlags: u32 = 0,
        wShowWindow: u16 = 0,
        cbReserved2: u16 = 0,
        lpReserved2: ?*u8 = null,
        hStdInput: ?HANDLE = null,
        hStdOutput: ?HANDLE = null,
        hStdError: ?HANDLE = null,
    };
    const PROCESS_INFORMATION = extern struct { hProcess: HANDLE, hThread: HANDLE, dwProcessId: u32, dwThreadId: u32 };

    const STARTF_USESTDHANDLES = 0x100;
    const CREATE_NO_WINDOW = 0x08000000;
    const CREATE_UNICODE_ENVIRONMENT = 0x400;
    const HANDLE_FLAG_INHERIT = 1;
    const GENERIC_READ = 0x80000000;
    const OPEN_EXISTING = 3;

    extern "kernel32" fn CreatePipe(read: *HANDLE, write: *HANDLE, sa: ?*const SECURITY_ATTRIBUTES, size: u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(h: HANDLE, mask: u32, flags: u32) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*const SECURITY_ATTRIBUTES, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn CreateProcessW(
        app: ?[*:0]const u16,
        cmdline: ?[*:0]u16,
        process_attrs: ?*anyopaque,
        thread_attrs: ?*anyopaque,
        inherit_handles: c_int,
        flags: u32,
        environment: ?*const anyopaque,
        cwd: ?[*:0]const u16,
        startup: *STARTUPINFOW,
        info: *PROCESS_INFORMATION,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    /// Creates a pipe whose `inherit_read` end (or write end) is inheritable.
    fn pipe(read: *HANDLE, write: *HANDLE, child_gets_read: bool) !void {
        const sa: SECURITY_ATTRIBUTES = .{};
        if (CreatePipe(read, write, &sa, 0) == 0) return error.SystemResources;
        // Keep our own end out of the child.
        _ = SetHandleInformation(if (child_gets_read) write.* else read.*, HANDLE_FLAG_INHERIT, 0);
    }
};

/// Runs `cmd.exe /d /s /c "<cmdline>"` with the command line passed verbatim,
/// exactly like Python's subprocess(shell=True). std.process.spawn cannot do
/// this: it quotes arguments with C-runtime rules (\"), which cmd.exe does not
/// understand, so any shell string containing quotes would break.
/// Caller must hold `server.spawn_mutex`.
fn spawnShellWindows(server: *Server, cmdline: []const u8, cwd_dir: Dir, env_map: ?*const std.process.Environ.Map, want_stdin: bool) !RawProc {
    if (!is_windows) unreachable;
    const io = server.io;
    const gpa = server.gpa;
    const wp = win_proc;

    const line8 = try std.fmt.allocPrint(gpa, "cmd.exe /d /s /c \"{s}\"", .{cmdline});
    defer gpa.free(line8);
    const line16 = std.unicode.wtf8ToWtf16LeAllocZ(gpa, line8) catch return error.InvalidWtf8;
    defer gpa.free(line16);

    var cwd_buf: [Dir.max_path_bytes]u8 = undefined;
    const cwd_len = cwd_dir.realPath(io, &cwd_buf) catch return error.FileNotFound;
    var cwd8: []const u8 = cwd_buf[0..cwd_len];
    // cmd.exe refuses \\?\ paths as current directory.
    if (std.mem.startsWith(u8, cwd8, "\\\\?\\")) cwd8 = cwd8[4..];
    const cwd16 = std.unicode.wtf8ToWtf16LeAllocZ(gpa, cwd8) catch return error.InvalidWtf8;
    defer gpa.free(cwd16);

    const app16: ?[:0]u16 = if (server.environ.get("ComSpec")) |cs|
        (std.unicode.wtf8ToWtf16LeAllocZ(gpa, cs) catch null)
    else
        null;
    defer if (app16) |a| gpa.free(a);

    const env_block: ?std.process.Environ.WindowsBlock = if (env_map) |m| try m.createWindowsBlock(gpa, .{}) else null;
    defer if (env_block) |b| b.deinit(gpa);

    var out_r: wp.HANDLE = undefined;
    var out_w: wp.HANDLE = undefined;
    var err_r: wp.HANDLE = undefined;
    var err_w: wp.HANDLE = undefined;
    var in_r: wp.HANDLE = undefined;
    var in_w: ?wp.HANDLE = null;

    try wp.pipe(&out_r, &out_w, false);
    errdefer windows.CloseHandle(out_r);
    defer windows.CloseHandle(out_w);
    try wp.pipe(&err_r, &err_w, false);
    errdefer windows.CloseHandle(err_r);
    defer windows.CloseHandle(err_w);
    if (want_stdin) {
        var w: wp.HANDLE = undefined;
        try wp.pipe(&in_r, &w, true);
        in_w = w;
    } else {
        const sa: wp.SECURITY_ATTRIBUTES = .{};
        in_r = wp.CreateFileW(std.unicode.wtf8ToWtf16LeStringLiteral("NUL"), wp.GENERIC_READ, 3, &sa, wp.OPEN_EXISTING, 0, null);
        if (in_r == windows.INVALID_HANDLE_VALUE) return error.SystemResources;
    }
    errdefer if (in_w) |w| windows.CloseHandle(w);
    defer windows.CloseHandle(in_r);

    var si: wp.STARTUPINFOW = .{
        .dwFlags = wp.STARTF_USESTDHANDLES,
        .hStdInput = in_r,
        .hStdOutput = out_w,
        .hStdError = err_w,
    };
    var pi: wp.PROCESS_INFORMATION = undefined;
    if (wp.CreateProcessW(
        if (app16) |a| a.ptr else null,
        line16.ptr,
        null,
        null,
        1,
        wp.CREATE_NO_WINDOW | wp.CREATE_UNICODE_ENVIRONMENT,
        if (env_block) |b| @ptrCast(b.slice.ptr) else null,
        cwd16.ptr,
        &si,
        &pi,
    ) == 0) {
        return switch (wp.GetLastError()) {
            2, 3 => error.FileNotFound,
            5 => error.AccessDenied,
            else => error.SpawnFailed,
        };
    }
    return .{
        .process = pi.hProcess,
        .thread = pi.hThread,
        .stdin = if (in_w) |w| .{ .handle = w, .flags = .{ .nonblocking = false } } else null,
        .stdout = .{ .handle = out_r, .flags = .{ .nonblocking = false } },
        .stderr = .{ .handle = err_r, .flags = .{ .nonblocking = false } },
    };
}

// ---------------------------------------------------------------------------
// Long-lived processes (only with --allow-exec): a program that keeps
// running between requests, such as an interpreter whose variables stay.
//
// POST   /proc                {"argv": [...], "cwd": "sub", "env": {...}, "idle": 3600}
//                             -> {"id": "<hex>"}
// POST   /proc/<id>/io?until=<text>    body: bytes for its stdin (may be empty)
//        -> chunked JSON lines: {"o":"<base64>"} its output (stdout and
//           stderr as they come), {"hb":1} every 10 s, and last either
//           {"until":"<line>"}: a line starting with <text> came (it is not
//           in the output), or {"exit":<code>}: the process ended (it is gone).
//           One at a time per process (409 otherwise). The client going away
//           leaves the process running.
// POST   /proc/<id>/write     body: bytes for its stdin -> {"ok":true}
//                             (while an /io waits: an interrupt, say)
// DELETE /proc/<id>           kills it and what it started -> {"ok":true}
//
// A process unused for "idle" seconds is killed; when fts ends, its
// processes end too (Windows: a job object; elsewhere their group is killed
// when fts kills them, not if fts dies).
// ---------------------------------------------------------------------------

const max_procs = 64;
/// Output kept while nobody reads it; the process then waits (its pipe fills).
const proc_buf_cap = 8 * 1024 * 1024;

const Proc = struct {
    id: [16]u8,
    io: Io,
    child: std.process.Child,
    tree: ProcessTree,
    /// Its output not read yet, and whether it starts a line.
    lock: Io.Mutex = .init,
    out: std.ArrayList(u8) = .empty,
    bol: bool = true,
    pumps_left: std.atomic.Value(u8) = .init(2),
    ended: std.atomic.Value(bool) = .init(false),
    exit_code: i64 = -1,
    stdin_lock: Io.Mutex = .init,
    last_used_ms: std.atomic.Value(i64),
    idle_ms: i64,
    // under procs_lock:
    busy: bool = false,
    refs: u32 = 0,
    removed: bool = false,
};

var procs_lock: Io.Mutex = .init;
var procs: std.ArrayList(*Proc) = .empty;

fn procGet(io: Io, id: []const u8) ?*Proc {
    procs_lock.lockUncancelable(io);
    defer procs_lock.unlock(io);
    for (procs.items) |p| if (!p.removed and std.mem.eql(u8, &p.id, id)) {
        p.refs += 1;
        return p;
    };
    return null;
}

fn procPut(io: Io, p: *Proc) void {
    procs_lock.lockUncancelable(io);
    defer procs_lock.unlock(io);
    p.refs -= 1;
}

/// Out of the table (the caller holds procs_lock); its watcher frees it.
fn procRemoveLocked(p: *Proc) void {
    if (p.removed) return;
    p.removed = true;
    for (procs.items, 0..) |x, i| if (x == p) {
        _ = procs.swapRemove(i);
        break;
    };
}

/// One of its pipes into `out`, until it closes.
fn procPump(p: *Proc, file: File) void {
    const io = p.io;
    var raw: [exec_read_chunk]u8 = undefined;
    defer _ = p.pumps_left.fetchSub(1, .acq_rel);
    while (true) {
        const n = file.readStreaming(io, &.{&raw}) catch return;
        if (n == 0) continue;
        while (true) {
            p.lock.lockUncancelable(io);
            if (p.out.items.len < proc_buf_cap) break;
            p.lock.unlock(io);
            io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        defer p.lock.unlock(io);
        p.out.appendSlice(std.heap.smp_allocator, raw[0..n]) catch return;
    }
}

/// Kills it when unused too long; when it has ended, waits for it, then
/// frees it once it is out of the table and nobody uses it.
fn procWatch(p: *Proc) void {
    const io = p.io;
    while (p.pumps_left.load(.acquire) > 0) {
        io.sleep(.fromMilliseconds(200), .awake) catch {};
        procs_lock.lockUncancelable(io);
        const idle = !p.busy and nowMs(io) - p.last_used_ms.load(.monotonic) > p.idle_ms;
        if (idle) procRemoveLocked(p);
        const kill = p.removed;
        procs_lock.unlock(io);
        if (kill) p.tree.kill();
    }
    {
        p.stdin_lock.lockUncancelable(io);
        defer p.stdin_lock.unlock(io);
        if (p.child.stdin) |f| f.close(io);
        p.child.stdin = null;
    }
    const term = p.child.wait(io) catch std.process.Child.Term{ .unknown = 0 };
    p.exit_code = switch (term) {
        .exited => |c| c,
        else => -1,
    };
    p.ended.store(true, .release);
    // gone: read to its end, killed, or nobody came for its output
    while (true) {
        io.sleep(.fromMilliseconds(200), .awake) catch {};
        procs_lock.lockUncancelable(io);
        defer procs_lock.unlock(io);
        if (!p.removed and !p.busy and nowMs(io) - p.last_used_ms.load(.monotonic) > p.idle_ms) procRemoveLocked(p);
        if (p.removed and p.refs == 0) break;
    }
    p.tree.deinit();
    p.out.deinit(std.heap.smp_allocator);
    std.heap.smp_allocator.destroy(p);
}

fn procRoute(conn: *Conn, req: *const Request, rest: []const u8) !void {
    if (!conn.server.config.allow_exec) return sendSimple(conn, 403, "exec is disabled (start the server with --allow-exec)");
    if (rest.len == 0 or std.mem.eql(u8, rest, "/")) {
        if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
        return procStart(conn, req);
    }
    const tail = rest[1..];
    const slash = std.mem.indexOfScalar(u8, tail, '/');
    const id = if (slash) |s| tail[0..s] else tail;
    const action = if (slash) |s| tail[s + 1 ..] else "";
    const p = procGet(conn.io, id) orelse return sendSimple(conn, 404, "no such process (it ended, or was killed)");
    defer procPut(conn.io, p);
    p.last_used_ms.store(nowMs(conn.io), .monotonic);
    if (action.len == 0) {
        if (!isMethod(req, "DELETE")) return sendSimple(conn, 405, "method not allowed");
        {
            procs_lock.lockUncancelable(conn.io);
            defer procs_lock.unlock(conn.io);
            procRemoveLocked(p);
        }
        p.tree.kill();
        return sendJson(conn, 200, "{\"ok\":true}");
    }
    if (!isMethod(req, "POST")) return sendSimple(conn, 405, "method not allowed");
    if (std.mem.eql(u8, action, "write")) {
        const body = try procBody(conn, req) orelse return;
        defer conn.server.gpa.free(body);
        if (!procWrite(p, body)) return sendSimple(conn, 409, "its input is closed");
        return sendJson(conn, 200, "{\"ok\":true}");
    }
    if (std.mem.eql(u8, action, "io")) return procIo(conn, req, p);
    return sendSimple(conn, 404, "no such route");
}

fn procBody(conn: *Conn, req: *const Request) !?[]u8 {
    const length = req.content_length orelse 0;
    if (length > max_exec_body) {
        try sendSimple(conn, 400, "request body too large");
        return null;
    }
    const body = try conn.server.gpa.alloc(u8, @intCast(length));
    errdefer conn.server.gpa.free(body);
    try conn.in.readSliceAll(body);
    conn.body_consumed = true;
    return body;
}

fn procWrite(p: *Proc, data: []const u8) bool {
    if (data.len == 0) return true;
    p.stdin_lock.lockUncancelable(p.io);
    defer p.stdin_lock.unlock(p.io);
    const f = p.child.stdin orelse return false;
    f.writeStreamingAll(p.io, data) catch return false;
    return true;
}

fn procStart(conn: *Conn, req: *const Request) !void {
    const io = conn.io;
    const server = conn.server;
    var arena: std.heap.ArenaAllocator = .init(server.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Body = struct {
        argv: []const []const u8 = &.{},
        cwd: []const u8 = "",
        env: ?std.json.ArrayHashMap([]const u8) = null,
        idle: u32 = 3600,
    };
    const body = (try readJsonBody(conn, req, a, Body)) orelse return;
    if (body.argv.len == 0 or body.argv[0].len == 0) return sendSimple(conn, 400, "need \"argv\" (an array)");
    {
        procs_lock.lockUncancelable(io);
        defer procs_lock.unlock(io);
        if (procs.items.len >= max_procs) return sendSimple(conn, 409, "too many processes running (64): end some first");
    }
    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (body.env) |env| {
        env_map = try server.environ.clone(server.gpa);
        var it = env.map.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            if (k.len == 0 or std.mem.findScalar(u8, k, '=') != null or std.mem.findScalar(u8, k, 0) != null)
                return sendSimple(conn, 400, "invalid env variable name");
            try env_map.?.put(k, kv.value_ptr.*);
        }
    }
    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, body.cwd, &pbuf)) orelse return;
    const cwd_dir = server.root.openDir(io, dirOrDot(rel), .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return sendSimple(conn, 404, "cwd not found"),
        else => return err,
    };
    defer cwd_dir.close(io);

    const p = try std.heap.smp_allocator.create(Proc);
    p.* = .{
        .id = undefined,
        .io = io,
        .child = undefined,
        .tree = undefined,
        .last_used_ms = .init(nowMs(io)),
        .idle_ms = @as(i64, @max(body.idle, 10)) * 1000,
    };
    var raw: [8]u8 = undefined;
    io.random(&raw);
    _ = std.fmt.bufPrint(&p.id, "{x}", .{&raw}) catch unreachable;
    {
        server.spawn_mutex.lockUncancelable(io);
        defer server.spawn_mutex.unlock(io);
        p.child = std.process.spawn(io, .{
            .argv = body.argv,
            .cwd = .{ .dir = cwd_dir },
            .environ_map = if (env_map) |*m| m else null,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
            .pgid = if (is_windows) null else 0,
        }) catch |err| {
            std.heap.smp_allocator.destroy(p);
            var tmp: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&tmp, "spawn failed: {t}", .{err}) catch "spawn failed";
            return sendSimple(conn, 400, msg);
        };
    }
    p.tree = .init(p.child.id.?);
    const started = blk: {
        const t1 = std.Thread.spawn(.{}, procPump, .{ p, p.child.stdout.? }) catch break :blk false;
        t1.detach();
        const t2 = std.Thread.spawn(.{}, procPump, .{ p, p.child.stderr.? }) catch {
            _ = p.pumps_left.fetchSub(1, .acq_rel);
            break :blk false;
        };
        t2.detach();
        break :blk true;
    };
    if (!started) p.tree.kill();
    {
        procs_lock.lockUncancelable(io);
        defer procs_lock.unlock(io);
        try procs.append(std.heap.smp_allocator, p);
    }
    const w = std.Thread.spawn(.{}, procWatch, .{p}) catch {
        // no watcher: nothing would free it; kill it and leave it in place
        // (a little memory) rather than free it under its pumps
        p.tree.kill();
        return sendSimple(conn, 500, "could not start its watcher");
    };
    w.detach();
    if (!started) return sendSimple(conn, 500, "could not read its output");
    var tmp: [64]u8 = undefined;
    return sendJson(conn, 200, std.fmt.bufPrint(&tmp, "{{\"id\":\"{s}\"}}", .{&p.id}) catch unreachable);
}

/// What `out` holds that can go: the output up to the `until` line (if
/// one has come), else all but a last partial line that may become one.
const ProcTake = struct { emit: usize, line: ?[2]usize = null };

fn procScan(b: []const u8, bol: bool, until: []const u8, flush: bool) ProcTake {
    var pos: usize = 0;
    while (pos < b.len) {
        const is_start = pos > 0 or bol;
        const nl = std.mem.indexOfScalarPos(u8, b, pos, '\n') orelse {
            const rest = b[pos..];
            const maybe = until.len > 0 and is_start and (std.mem.startsWith(u8, until, rest) or std.mem.startsWith(u8, rest, until));
            return .{ .emit = if (maybe and !flush) pos else b.len };
        };
        if (until.len > 0 and is_start and std.mem.startsWith(u8, b[pos..], until)) return .{ .emit = pos, .line = .{ pos, nl + 1 } };
        pos = nl + 1;
    }
    return .{ .emit = b.len };
}

fn procFrame(conn: *Conn, line: []const u8) !void {
    try writeChunk(conn.out, line);
    try conn.out.flush();
}

fn procIo(conn: *Conn, req: *const Request, p: *Proc) !void {
    const io = conn.io;
    const gpa = conn.server.gpa;
    var ubuf: [256]u8 = undefined;
    const until = percentDecode(queryParam(req.query, "until") orelse "", &ubuf) catch return sendSimple(conn, 400, "until is too long");
    const input = try procBody(conn, req) orelse return;
    defer gpa.free(input);
    {
        procs_lock.lockUncancelable(io);
        defer procs_lock.unlock(io);
        if (p.busy) return sendSimple(conn, 409, "it is busy (another /io runs)");
        p.busy = true;
    }
    defer {
        procs_lock.lockUncancelable(io);
        p.busy = false;
        procs_lock.unlock(io);
        p.last_used_ms.store(nowMs(io), .monotonic);
    }
    if (!procWrite(p, input)) {
        // its input closed: it is ending; what it wrote, then its exit
    }
    try writeStatusLine(conn, 200);
    try conn.out.writeAll("Content-Type: application/x-ndjson\r\nTransfer-Encoding: chunked\r\n\r\n");
    try conn.out.flush();

    const enc = std.base64.standard.Encoder;
    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(gpa);
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);
    var last_hb = nowMs(io);
    while (true) {
        var line: ?[]u8 = null;
        defer if (line) |l| gpa.free(l);
        const done_reading = p.pumps_left.load(.acquire) == 0;
        {
            p.lock.lockUncancelable(io);
            defer p.lock.unlock(io);
            const b = p.out.items;
            const take = procScan(b, p.bol, until, done_reading);
            chunk.clearRetainingCapacity();
            try chunk.appendSlice(gpa, b[0..take.emit]);
            var used = take.emit;
            if (take.line) |l| {
                line = try gpa.dupe(u8, std.mem.trimEnd(u8, b[l[0]..l[1]], "\r\n"));
                used = l[1];
            }
            if (used > 0) {
                p.bol = b[used - 1] == '\n';
                p.out.replaceRangeAssumeCapacity(0, used, &.{});
            }
        }
        var off: usize = 0;
        while (off < chunk.items.len) {
            const n = @min(chunk.items.len - off, exec_read_chunk);
            frame.clearRetainingCapacity();
            try frame.appendSlice(gpa, "{\"o\":\"");
            const at = frame.items.len;
            try frame.resize(gpa, at + enc.calcSize(n));
            _ = enc.encode(frame.items[at..], chunk.items[off..][0..n]);
            try frame.appendSlice(gpa, "\"}\n");
            try procFrame(conn, frame.items);
            off += n;
        }
        if (line) |l| {
            var tmp: [1024]u8 = undefined;
            var fw: Io.Writer = .fixed(&tmp);
            try fw.writeAll("{\"until\":");
            try writeJsonString(&fw, l[0..@min(l.len, 400)]);
            try fw.writeAll("}\n");
            try procFrame(conn, fw.buffered());
            break;
        }
        if (done_reading and chunk.items.len == 0) {
            p.lock.lockUncancelable(io);
            const empty = p.out.items.len == 0;
            p.lock.unlock(io);
            if (empty) {
                while (!p.ended.load(.acquire)) io.sleep(.fromMilliseconds(10), .awake) catch {};
                {
                    procs_lock.lockUncancelable(io);
                    defer procs_lock.unlock(io);
                    procRemoveLocked(p);
                }
                var tmp: [64]u8 = undefined;
                try procFrame(conn, std.fmt.bufPrint(&tmp, "{{\"exit\":{d}}}\n", .{p.exit_code}) catch unreachable);
                break;
            }
            continue;
        }
        if (chunk.items.len == 0) {
            const now = nowMs(io);
            if (now - last_hb >= 10_000) {
                last_hb = now;
                try procFrame(conn, "{\"hb\":1}\n");
            }
            conn.server.touch();
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
    try conn.out.writeAll("0\r\n\r\n");
}

// ---------------------------------------------------------------------------
// POST /mkdir/<folder>
// ---------------------------------------------------------------------------

fn mkdir(conn: *Conn, req: *const Request, raw: []const u8) !void {
    conn.body_consumed = req.content_length == null or req.content_length.? == 0;
    const io = conn.io;
    const server = conn.server;
    if (server.config.read_only) return sendSimple(conn, 403, "server is read-only");

    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;
    if (rel.len == 0) return sendJson(conn, 200, "{\"ok\":true,\"created\":false}");

    const status = server.root.createDirPathStatus(io, rel, .default_dir) catch |err| switch (err) {
        error.NotDir, error.PathAlreadyExists => return sendSimple(conn, 409, "path exists and is not a folder"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };
    return switch (status) {
        .created => sendJson(conn, 201, "{\"ok\":true,\"created\":true}"),
        .existed => sendJson(conn, 200, "{\"ok\":true,\"created\":false}"),
    };
}

// ---------------------------------------------------------------------------
// POST /move?from=<path>&to=<path>[&overwrite=1]
// ---------------------------------------------------------------------------

/// Renames or moves a file or folder inside the root. The parent folders of
/// `to` are made. An existing `to`: 409, unless overwrite=1 (a file only).
fn movePath(conn: *Conn, req: *const Request) !void {
    conn.body_consumed = req.content_length == null or req.content_length.? == 0;
    const io = conn.io;
    const server = conn.server;
    if (server.config.read_only) return sendSimple(conn, 403, "server is read-only");
    const from_raw = queryParam(req.query, "from") orelse return sendSimple(conn, 400, "from= is required");
    const to_raw = queryParam(req.query, "to") orelse return sendSimple(conn, 400, "to= is required");
    var fbuf: [max_path_len]u8 = undefined;
    var tbuf: [max_path_len]u8 = undefined;
    const from = (try resolvePath(conn, from_raw, &fbuf)) orelse return;
    const to = (try resolvePath(conn, to_raw, &tbuf)) orelse return;
    if (from.len == 0 or to.len == 0) return sendSimple(conn, 403, "refusing to move the root");
    if (std.mem.eql(u8, from, to)) return sendJson(conn, 200, "{\"ok\":true}");
    // a folder into itself
    if (std.mem.startsWith(u8, to, from) and to.len > from.len and to[from.len] == '/') return sendSimple(conn, 409, "cannot move a folder into itself");
    const from_st = server.root.statFile(io, from, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return sendSimple(conn, 404, "not found"),
        else => return err,
    };
    if (server.root.statFile(io, to, .{})) |to_st| {
        if (!queryFlag(req.query, "overwrite") or to_st.kind == .directory or from_st.kind == .directory)
            return sendSimple(conn, 409, "the target exists");
        server.root.deleteFile(io, to) catch {};
    } else |_| {}
    ensureParentDirs(server, to) catch |err| switch (err) {
        error.NotDir, error.PathAlreadyExists => return sendSimple(conn, 409, "parent is not a folder"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };
    Dir.rename(server.root, from, server.root, to, io) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileBusy => return sendSimple(conn, 403, "access denied (in use?)"),
        else => return err,
    };
    try sendJson(conn, 200, "{\"ok\":true}");
}

// ---------------------------------------------------------------------------
// POST /archive {"paths": [...], "dest": "x.zip", "format": "zip"}
// POST /extract {"path": "x.zip", "into": "x"}
// ---------------------------------------------------------------------------

pub const archive = @import("archive.zig");

/// A small JSON body (the archive routes'), in `a`; null: answered.
fn readJsonBody(conn: *Conn, req: *const Request, a: std.mem.Allocator, comptime T: type) !?T {
    const length = req.content_length orelse {
        try sendSimple(conn, 400, "Content-Length required");
        return null;
    };
    if (length > 256 * 1024) {
        try sendSimple(conn, 400, "request body too large");
        return null;
    }
    const body = try a.alloc(u8, @intCast(length));
    try conn.in.readSliceAll(body);
    conn.body_consumed = true;
    return std.json.parseFromSliceLeaky(T, a, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
        try sendSimple(conn, 400, "the body is not the JSON expected");
        return null;
    };
}

fn archiveFail(conn: *Conn, err: archive.Error, why: []const u8) !void {
    return switch (err) {
        error.NoTool, error.UnsafeEntry => sendSimple(conn, 400, why),
        error.ToolFailed => sendSimple(conn, 500, why),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Makes an archive of files and folders of one folder.
fn archiveCreate(conn: *Conn, req: *const Request) !void {
    const io = conn.io;
    const server = conn.server;
    var arena: std.heap.ArenaAllocator = .init(server.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Body = struct { paths: []const []const u8 = &.{}, dest: []const u8 = "", format: []const u8 = "" };
    const body = (try readJsonBody(conn, req, a, Body)) orelse return;
    if (server.config.read_only) return sendSimple(conn, 403, "server is read-only");
    if (body.paths.len == 0) return sendSimple(conn, 400, "no paths");
    // the items: of one folder
    var parent: ?[]const u8 = null;
    var names: std.ArrayList([]const u8) = .empty;
    for (body.paths) |raw| {
        var buf: [max_path_len]u8 = undefined;
        const rel = (try resolvePath(conn, raw, &buf)) orelse return;
        if (rel.len == 0) return sendSimple(conn, 400, "the root itself cannot be archived: pick what is in it");
        _ = server.root.statFile(io, rel, .{}) catch return sendSimple(conn, 404, "not found");
        const dir = std.fs.path.dirnamePosix(rel) orelse "";
        if (parent) |p| {
            if (!std.mem.eql(u8, p, dir)) return sendSimple(conn, 400, "the items must be in one folder");
        } else parent = try a.dupe(u8, dir);
        try names.append(a, try a.dupe(u8, std.fs.path.basenamePosix(rel)));
    }
    var dbuf: [max_path_len]u8 = undefined;
    const dest = (try resolvePath(conn, body.dest, &dbuf)) orelse return;
    if (dest.len == 0) return sendSimple(conn, 400, "dest= is required");
    const format = archive.parseFormat(body.format) orelse archive.formatOf(dest) orelse return sendSimple(conn, 400, "unknown format (tar.gz, tar, zip, 7z)");
    if (server.root.statFile(io, dest, .{})) |_| return sendSimple(conn, 409, "the archive exists") else |_| {}
    ensureParentDirs(server, dest) catch return sendSimple(conn, 409, "parent is not a folder");
    const root_abs = try server.root.realPathFileAlloc(io, ".", a);
    const dir_abs = if (parent.?.len == 0) root_abs else try std.fs.path.join(a, &.{ root_abs, parent.? });
    const dest_abs = try std.fs.path.join(a, &.{ root_abs, dest });
    var ctx: archive.Ctx = .{ .gpa = a, .io = io, .environ = server.environ };
    archive.create(&ctx, format, dir_abs, names.items, dest_abs) catch |err| {
        server.root.deleteFile(io, dest) catch {};
        return archiveFail(conn, err, ctx.why);
    };
    const st = server.root.statFile(io, dest, .{}) catch return sendSimple(conn, 500, "the tool made no archive");
    try sendJson(conn, 201, try std.fmt.allocPrint(a, "{{\"ok\":true,\"size\":{d}}}", .{st.size}));
}

/// Extracts an archive into a new folder (by default beside it, named after it).
fn archiveExtract(conn: *Conn, req: *const Request) !void {
    const io = conn.io;
    const server = conn.server;
    var arena: std.heap.ArenaAllocator = .init(server.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Body = struct { path: []const u8 = "", into: []const u8 = "" };
    const body = (try readJsonBody(conn, req, a, Body)) orelse return;
    if (server.config.read_only) return sendSimple(conn, 403, "server is read-only");
    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, body.path, &pbuf)) orelse return;
    if (rel.len == 0) return sendSimple(conn, 400, "path= is required");
    const format = archive.formatOf(rel) orelse return sendSimple(conn, 400, "not an archive this knows (.tar.gz, .tgz, .tar, .zip, .7z)");
    _ = server.root.statFile(io, rel, .{}) catch return sendSimple(conn, 404, "not found");
    const into_raw = if (body.into.len > 0) body.into else archive.stem(rel);
    var ibuf: [max_path_len]u8 = undefined;
    const into = (try resolvePath(conn, into_raw, &ibuf)) orelse return;
    if (into.len == 0) return sendSimple(conn, 400, "into= is required");
    if (server.root.statFile(io, into, .{})) |_| return sendSimple(conn, 409, "the folder to extract into exists") else |_| {}
    server.root.createDirPath(io, into) catch return sendSimple(conn, 409, "the folder could not be made");
    const root_abs = try server.root.realPathFileAlloc(io, ".", a);
    var ctx: archive.Ctx = .{ .gpa = a, .io = io, .environ = server.environ };
    const n = archive.extract(&ctx, format, try std.fs.path.join(a, &.{ root_abs, rel }), try std.fs.path.join(a, &.{ root_abs, into })) catch |err| {
        server.root.deleteTree(io, into) catch {};
        return archiveFail(conn, err, ctx.why);
    };
    try sendJson(conn, 201, try std.fmt.allocPrint(a, "{{\"ok\":true,\"entries\":{d}}}", .{n}));
}

test {
    _ = archive;
}

// ---------------------------------------------------------------------------
// GET /hash/<path>
// ---------------------------------------------------------------------------

fn hashFile(conn: *Conn, req: *const Request, raw: []const u8) !void {
    conn.body_consumed = true;
    const io = conn.io;
    var pbuf: [max_path_len]u8 = undefined;
    const rel = (try resolvePath(conn, raw, &pbuf)) orelse return;
    if (rel.len == 0) return sendSimple(conn, 404, "not found");

    const file = conn.server.root.openFile(io, rel, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => return sendSimple(conn, 404, "not found"),
        error.AccessDenied, error.PermissionDenied => return sendSimple(conn, 403, "access denied"),
        else => return err,
    };
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind == .directory) return sendSimple(conn, 404, "is a directory");

    var start: u64 = 0;
    var end: u64 = if (st.size == 0) 0 else st.size - 1;
    if (req.range) |range_header| {
        const r = parseRange(range_header, st.size) orelse {
            try writeStatusLine(conn, 416);
            try conn.out.print("Content-Range: bytes */{d}\r\nContent-Length: 0\r\n\r\n", .{st.size});
            return;
        };
        start = r.start;
        end = r.end;
    }
    const len: u64 = if (st.size == 0) 0 else end - start + 1;

    var hasher = Sha256.init(.{});
    var offset = start;
    var remaining = len;
    while (remaining > 0) {
        const want: usize = @intCast(@min(remaining, conn.buf.len));
        const n = try file.readPositional(io, &.{conn.buf[0..want]}, offset);
        if (n == 0) break;
        hasher.update(conn.buf[0..n]);
        offset += n;
        remaining -= n;
        conn.server.touch();
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);

    var tmp: [160]u8 = undefined;
    var fw: Io.Writer = .fixed(&tmp);
    try fw.writeAll("{\"sha256\":\"");
    try fw.printHex(&digest, .lower);
    try fw.print("\",\"size\":{d},\"start\":{d},\"length\":{d}}}", .{ st.size, start, len });
    try sendJson(conn, 200, fw.buffered());
}

// ---------------------------------------------------------------------------
// Socket tuning
// ---------------------------------------------------------------------------

/// Disables Nagle's algorithm. Responses are written in large buffered chunks
/// anyway, but this removes the delayed-ACK stall on small keep-alive replies.
/// Failures are ignored: it is an optimization only.
fn setNoDelay(sock: net.Socket.Handle) void {
    if (is_windows) {
        // The socket handle comes straight from \Device\Afd, so it is not
        // registered with Winsock and setsockopt() cannot be used. Issue the
        // AFD ioctl directly instead, the same way std.Io.Threaded does.
        var value: u32 = 1;
        const info: windows.AFD.SOCKOPT_INFO = .{
            .mode = .set,
            .level = windows.ws2_32.IPPROTO.TCP,
            .optname = windows.ws2_32.TCP.NODELAY,
            .optval = &value,
            .optlen = @sizeOf(u32),
        };
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        const status = windows.ntdll.NtDeviceIoControlFile(
            sock,
            null,
            null,
            null,
            &iosb,
            windows.IOCTL.AFD.SOCKOPT,
            @ptrCast(&info),
            @sizeOf(windows.AFD.SOCKOPT_INFO),
            null,
            0,
        );
        if (status == .PENDING) {
            // The handle was opened asynchronously; it is signaled on completion.
            _ = windows.ntdll.NtWaitForSingleObject(sock, .FALSE, null);
        }
    } else {
        const fd: std.posix.fd_t = sock;
        const one: c_int = 1;
        std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "cleanPath rejects escapes" {
    var buf: [max_path_len]u8 = undefined;
    try std.testing.expectEqualStrings("a/b.txt", try cleanPath("/a/b.txt", &buf));
    try std.testing.expectEqualStrings("a/b.txt", try cleanPath("//a//./b.txt", &buf));
    try std.testing.expectEqualStrings("", try cleanPath("/", &buf));
    try std.testing.expectEqualStrings("sp ace/x", try cleanPath("/sp%20ace/x", &buf));
    try std.testing.expectError(error.Forbidden, cleanPath("/../x", &buf));
    try std.testing.expectError(error.Forbidden, cleanPath("/a/../../x", &buf));
    try std.testing.expectError(error.Forbidden, cleanPath("/%2e%2e/x", &buf));
    try std.testing.expectError(error.Forbidden, cleanPath("/C:/x", &buf));
    try std.testing.expectError(error.Forbidden, cleanPath("/a%5Cb", &buf));
    try std.testing.expectError(error.Forbidden, cleanPath("/a\\b", &buf));
}

test "parseRange" {
    try std.testing.expectEqual(ByteRange{ .start = 0, .end = 9 }, parseRange("bytes=0-9", 100).?);
    try std.testing.expectEqual(ByteRange{ .start = 90, .end = 99 }, parseRange("bytes=90-", 100).?);
    try std.testing.expectEqual(ByteRange{ .start = 90, .end = 99 }, parseRange("bytes=-10", 100).?);
    try std.testing.expectEqual(ByteRange{ .start = 50, .end = 99 }, parseRange("bytes=50-500", 100).?);
    try std.testing.expect(parseRange("bytes=100-", 100) == null);
    try std.testing.expect(parseRange("bytes=5-4", 100) == null);
    try std.testing.expect(parseRange("items=0-1", 100) == null);
}

test "mtime round trip" {
    const ns: i96 = 1_700_000_000_123_456_000;
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeMtime(&w, ns);
    try std.testing.expectEqualStrings("1700000000.123456", w.buffered());
    try std.testing.expectEqual(ns, parseMtime(w.buffered()).?);
    try std.testing.expectEqual(@as(i96, 5_000_000_000), parseMtime("5").?);
    try std.testing.expectEqual(@as(i96, 5_500_000_000), parseMtime("5.5").?);
}

test "globMatch" {
    try std.testing.expect(globMatch("*.py", "main.py"));
    try std.testing.expect(globMatch("*.py", "lib/util.py"));
    try std.testing.expect(!globMatch("*.py", "main.pyc"));
    try std.testing.expect(globMatch("*.PY", "main.py"));
    try std.testing.expect(globMatch("test_?.txt", "test_1.txt"));
    try std.testing.expect(!globMatch("test_?.txt", "test_12.txt"));
    try std.testing.expect(globMatch("src/*", "src/a/b.c"));
    try std.testing.expect(globMatch("*", "anything"));
    try std.testing.expect(!globMatch("a*b", "ac"));
}

const NormalizedPattern = struct { pattern: []const u8, ignore_case: bool };

const PosixClass = struct { name: []const u8, body: []const u8 };
const posix_classes = [_]PosixClass{
    .{ .name = "alpha", .body = "a-zA-Z" },
    .{ .name = "digit", .body = "0-9" },
    .{ .name = "alnum", .body = "a-zA-Z0-9" },
    .{ .name = "upper", .body = "A-Z" },
    .{ .name = "lower", .body = "a-z" },
    .{ .name = "word", .body = "a-zA-Z0-9_" },
    .{ .name = "xdigit", .body = "0-9a-fA-F" },
    .{ .name = "space", .body = " \\t\\n\\r" },
    .{ .name = "blank", .body = " \\t" },
    .{ .name = "punct", .body = "!-/:-@\\[-\\x60\\{-~" },
    .{ .name = "cntrl", .body = "\\x00-\\x1f\\x7f" },
    .{ .name = "print", .body = " -~" },
    .{ .name = "graph", .body = "!-~" },
};

/// Rewrites Python/PCRE syntax that mvzr lacks but that has an exact
/// equivalent when only match/no-match per line matters:
///   (?:...)  (?P<n>...)  (?<n>...)   -> (...)     (mvzr has no captures)
///   leading (?i) (?m) (?s) flags      -> ignore_case flag; m/s are no-ops per line
///   \A -> ^      \Z \z -> $
///   [[:alpha:]] etc.                   -> explicit ranges inside the set
/// Anything else starting with `(?` (lookaround, backreferences, comments,
/// verbose mode) is reported as Unsupported.
fn normalizePattern(in: []const u8, out: *[8192]u8) error{ Unsupported, TooLong }!NormalizedPattern {
    var n: usize = 0;
    var i: usize = 0;
    var ignore_case = false;
    var in_set = false;

    // Leading inline flags: (?i), (?is), (?m) ...
    while (std.mem.startsWith(u8, in[i..], "(?")) {
        var j = i + 2;
        var ok = false;
        while (j < in.len) : (j += 1) {
            switch (in[j]) {
                'i' => ignore_case = true,
                'm', 's' => {},
                ')' => {
                    ok = j > i + 2;
                    break;
                },
                else => break,
            }
        }
        if (!ok) break;
        i = j + 1;
    }

    while (i < in.len) {
        const c = in[i];
        if (n + 16 > out.len) return error.TooLong;
        if (c == '\\' and i + 1 < in.len) {
            const e = in[i + 1];
            if (!in_set and e == 'A') {
                out[n] = '^';
                n += 1;
            } else if (!in_set and (e == 'Z' or e == 'z')) {
                out[n] = '$';
                n += 1;
            } else if (e == 'p' or e == 'P' or e == 'G' or e == 'g' or e == 'N' or (e >= '1' and e <= '9')) {
                return error.Unsupported;
            } else {
                out[n] = c;
                out[n + 1] = e;
                n += 2;
            }
            i += 2;
            continue;
        }
        if (in_set) {
            if (c == '[' and i + 1 < in.len and in[i + 1] == ':') {
                const close = std.mem.find(u8, in[i + 2 ..], ":]") orelse return error.Unsupported;
                const name = in[i + 2 ..][0..close];
                const body = for (posix_classes) |pc| {
                    if (std.mem.eql(u8, pc.name, name)) break pc.body;
                } else return error.Unsupported;
                if (n + body.len > out.len) return error.TooLong;
                @memcpy(out[n..][0..body.len], body);
                n += body.len;
                i += 2 + close + 2;
                continue;
            }
            if (c == ']') in_set = false;
            out[n] = c;
            n += 1;
            i += 1;
            continue;
        }
        if (c == '[') {
            in_set = true;
            out[n] = c;
            n += 1;
            i += 1;
            // A leading ']' or '^]' is literal, copy it so it does not close the set.
            if (i < in.len and in[i] == '^') {
                out[n] = '^';
                n += 1;
                i += 1;
            }
            if (i < in.len and in[i] == ']') {
                out[n] = ']';
                n += 1;
                i += 1;
            }
            continue;
        }
        if (c == '(' and i + 1 < in.len and in[i + 1] == '?') {
            if (i + 2 < in.len and in[i + 2] == ':') {
                out[n] = '(';
                n += 1;
                i += 3;
                continue;
            }
            if (std.mem.startsWith(u8, in[i..], "(?P<")) {
                const close = std.mem.findScalar(u8, in[i + 4 ..], '>') orelse return error.Unsupported;
                out[n] = '(';
                n += 1;
                i += 4 + close + 1;
                continue;
            }
            if (std.mem.startsWith(u8, in[i..], "(?<") and i + 3 < in.len and in[i + 3] != '=' and in[i + 3] != '!') {
                const close = std.mem.findScalar(u8, in[i + 3 ..], '>') orelse return error.Unsupported;
                out[n] = '(';
                n += 1;
                i += 3 + close + 1;
                continue;
            }
            return error.Unsupported; // lookaround, (?P=name), (?#...), (?x) ...
        }
        out[n] = c;
        n += 1;
        i += 1;
    }
    return .{ .pattern = out[0..n], .ignore_case = ignore_case };
}

test "normalizePattern rewrites" {
    var buf: [8192]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "(?:ab)+c", "(ab)+c" },
        .{ "(?P<name>x)(?<other>y)", "(x)(y)" },
        .{ "\\Afoo\\Z", "^foo$" },
        .{ "[[:alpha:]_][[:alnum:]]*", "[a-zA-Z_][a-zA-Z0-9]*" },
        .{ "[^[:space:]]+", "[^ \\t\\n\\r]+" },
        .{ "a\\.b[\\]x]", "a\\.b[\\]x]" },
        .{ "[]a]", "[]a]" },
    };
    for (cases) |c| {
        const r = try normalizePattern(c[0], &buf);
        try std.testing.expectEqualStrings(c[1], r.pattern);
        try std.testing.expect(!r.ignore_case);
    }
    const f = try normalizePattern("(?is)Hello", &buf);
    try std.testing.expect(f.ignore_case);
    try std.testing.expectEqualStrings("Hello", f.pattern);
    for ([_][]const u8{ "(?<=x)y", "(?=x)", "(?!x)", "(a)\\1", "\\p{L}", "(?#c)", "(?P=n)", "[[:nope:]]" }) |bad| {
        try std.testing.expectError(error.Unsupported, normalizePattern(bad, &buf));
    }
}

test "normalized patterns compile and match in mvzr" {
    var buf: [8192]u8 = undefined;
    const Case = struct { pat: []const u8, hay: []const u8, want: bool };
    const cases = [_]Case{
        .{ .pat = "(?:ab)+c", .hay = "xxababc", .want = true },
        .{ .pat = "(?:ab)+c", .hay = "abd", .want = false },
        .{ .pat = "^[[:alpha:]_][[:alnum:]_]*\\Z", .hay = "my_var2", .want = true },
        .{ .pat = "^[[:alpha:]_][[:alnum:]_]*\\Z", .hay = "2bad", .want = false },
        .{ .pat = "[[:punct:]]", .hay = "hello!", .want = true },
        .{ .pat = "[[:punct:]]", .hay = "hello", .want = false },
        .{ .pat = "[[:punct:]]", .hay = "a_b", .want = true },
        .{ .pat = "[[:space:]]x", .hay = "a x", .want = true },
        .{ .pat = "(?P<w>\\w+)@(?P<d>\\w+)\\.com", .hay = "mail me@host.com", .want = true },
    };
    for (cases) |c| {
        const r = try normalizePattern(c.pat, &buf);
        const re = Regex.compile(r.pattern) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(c.want, re.isMatch(c.hay));
    }
}

test "lowerPattern keeps escapes" {
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings("abc\\Wd\\S", lowerPattern("AbC\\Wd\\S", &buf));
}

test "mvzr regex works on this Zig" {
    const re = mvzr.compile("^def \\w+\\(\\):").?;
    try std.testing.expect(re.isMatch("def foo():"));
    try std.testing.expect(!re.isMatch("x def foo():"));
    try std.testing.expect(mvzr.compile("[unclosed") == null);
}

test "checkToken" {
    try std.testing.expect(checkToken("secret", "Bearer secret"));
    try std.testing.expect(checkToken("secret", "bearer secret"));
    try std.testing.expect(!checkToken("secret", "Bearer secre"));
    try std.testing.expect(!checkToken("secret", "Bearer secrets"));
    try std.testing.expect(!checkToken("secret", "secret"));
}

/// Accepts connections until the listener fails (a thread per connection):
/// fts.exe's loop, and a server inside another program (the app's own,
/// without an agent server).
pub fn acceptLoop(server: *Server, listener: *net.Server) void {
    const io = server.io;
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.ProtocolFailure, error.BlockedByFirewall => continue,
            else => return,
        };
        const t = std.Thread.spawn(.{}, connectionThread, .{ server, stream }) catch {
            stream.close(io);
            continue;
        };
        t.detach();
    }
}

/// The client of this server (the app's Files panel).
pub const client = @import("client.zig");

test {
    _ = client;
}
