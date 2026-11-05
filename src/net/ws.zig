//! A small WebSocket implementation (RFC 6455) over std.Io streams, for
//! the agent server and its clients: the opening handshake (server and
//! client side), and text messages (fragmented ones are joined, pings are
//! answered). No extensions, no TLS: put the server behind a TLS proxy or
//! an SSH tunnel to reach it from another machine.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const Allocator = std.mem.Allocator;

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,
};

pub const Error = error{
    Closed,
    BadFrame,
    MessageTooBig,
    BadHandshake,
    Unauthorized,
} || Io.Reader.Error || Io.Writer.Error || Allocator.Error;

/// One WebSocket connection, either side, once the handshake is done.
/// Reading is for one task; writing may come from several (it is locked).
pub const Conn = struct {
    r: *Io.Reader,
    w: *Io.Writer,
    io: Io,
    /// Clients mask what they send; servers do not.
    is_client: bool,
    write_lock: Io.Mutex = .init,
    max_message: usize = 64 << 20,

    /// The next text or binary message, in memory from `gpa`.
    /// error.Closed when the other side closed the connection.
    pub fn readMessage(c: *Conn, gpa: Allocator) Error![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(gpa);
        while (true) {
            const h = (try c.r.takeArray(2)).*;
            const fin = h[0] & 0x80 != 0;
            if (h[0] & 0x70 != 0) return error.BadFrame; // no extensions
            const op: Opcode = @enumFromInt(@as(u4, @truncate(h[0])));
            const masked = h[1] & 0x80 != 0;
            var len: u64 = h[1] & 0x7f;
            if (len == 126) {
                len = std.mem.readInt(u16, try c.r.takeArray(2), .big);
            } else if (len == 127) {
                len = std.mem.readInt(u64, try c.r.takeArray(8), .big);
            }
            var mask: [4]u8 = @splat(0);
            if (masked) mask = (try c.r.takeArray(4)).*;
            switch (op) {
                .ping, .pong, .close => {
                    if (len > 125 or !fin) return error.BadFrame;
                    var payload: [125]u8 = undefined;
                    const p = payload[0..@intCast(len)];
                    try c.r.readSliceAll(p);
                    if (masked) unmask(p, mask, 0);
                    switch (op) {
                        .ping => try c.writeFrame(.pong, p),
                        .close => {
                            c.writeFrame(.close, p[0..@min(p.len, 2)]) catch {};
                            return error.Closed;
                        },
                        else => {},
                    }
                },
                .text, .binary, .continuation => {
                    if (buf.items.len + len > c.max_message) return error.MessageTooBig;
                    const start = buf.items.len;
                    try buf.resize(gpa, start + @as(usize, @intCast(len)));
                    try c.r.readSliceAll(buf.items[start..]);
                    if (masked) unmask(buf.items[start..], mask, 0);
                    if (fin) return buf.toOwnedSlice(gpa);
                },
                else => return error.BadFrame,
            }
        }
    }

    pub fn writeText(c: *Conn, data: []const u8) Error!void {
        return c.writeFrame(.text, data);
    }

    pub fn close(c: *Conn) void {
        c.writeFrame(.close, &.{ 0x03, 0xE8 }) catch {}; // 1000: normal
    }

    pub fn writeFrame(c: *Conn, op: Opcode, payload: []const u8) Error!void {
        c.write_lock.lockUncancelable(c.io);
        defer c.write_lock.unlock(c.io);
        const w = c.w;
        try w.writeByte(0x80 | @as(u8, @intFromEnum(op)));
        const mask_bit: u8 = if (c.is_client) 0x80 else 0;
        if (payload.len < 126) {
            try w.writeByte(mask_bit | @as(u8, @intCast(payload.len)));
        } else if (payload.len <= 0xFFFF) {
            try w.writeByte(mask_bit | 126);
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, @intCast(payload.len), .big);
            try w.writeAll(&b);
        } else {
            try w.writeByte(mask_bit | 127);
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, payload.len, .big);
            try w.writeAll(&b);
        }
        if (c.is_client) {
            var mask: [4]u8 = undefined;
            c.io.random(&mask);
            try w.writeAll(&mask);
            var chunk: [4096]u8 = undefined;
            var off: usize = 0;
            while (off < payload.len) {
                const n = @min(chunk.len, payload.len - off);
                @memcpy(chunk[0..n], payload[off..][0..n]);
                unmask(chunk[0..n], mask, off);
                try w.writeAll(chunk[0..n]);
                off += n;
            }
        } else try w.writeAll(payload);
        try w.flush();
    }
};

/// XOR with the mask; `offset`: position of `data` in the payload.
fn unmask(data: []u8, mask: [4]u8, offset: usize) void {
    for (data, 0..) |*b, i| b.* ^= mask[(offset + i) % 4];
}

// ---------------------------------------------------------------------------
//  Handshake
// ---------------------------------------------------------------------------

const magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Sec-WebSocket-Accept for a Sec-WebSocket-Key.
pub fn acceptKey(key: []const u8) [28]u8 {
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(key);
    h.update(magic);
    var digest: [20]u8 = undefined;
    h.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// The next header line, without "\r\n"; empty at the end of the headers.
fn readLine(r: *Io.Reader) ![]const u8 {
    const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.BadHandshake,
        else => |e| return e,
    };
    return std.mem.trimEnd(u8, line, "\r\n");
}

fn headerIs(line: []const u8, name: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) return null;
    return std.mem.trim(u8, line[colon + 1 ..], " \t");
}

fn sameSecret(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

pub const Accepted = struct {
    /// The path of the request ("/ws"), without the query.
    path: []const u8,
};

/// Server side: reads the HTTP request and answers 101 Switching Protocols.
/// `token`: if not empty, the client must send it, as
/// "Authorization: Bearer <token>" or "?token=<token>".
/// A plain GET (no upgrade) gets a short text and error.NotWebSocket.
pub fn serverHandshake(r: *Io.Reader, w: *Io.Writer, gpa: Allocator, token: []const u8) (Error || error{NotWebSocket})!Accepted {
    const request = try readLine(r);
    var parts = std.mem.tokenizeScalar(u8, request, ' ');
    const method = parts.next() orelse return error.BadHandshake;
    const target = try gpa.dupe(u8, parts.next() orelse return error.BadHandshake);
    if (!std.mem.eql(u8, method, "GET")) return error.BadHandshake;

    var key: []const u8 = "";
    var upgrade = false;
    var auth: []const u8 = "";
    while (true) {
        const line = try readLine(r);
        if (line.len == 0) break;
        if (headerIs(line, "sec-websocket-key")) |v| key = try gpa.dupe(u8, v);
        if (headerIs(line, "upgrade")) |v| upgrade = std.ascii.eqlIgnoreCase(v, "websocket");
        if (headerIs(line, "authorization")) |v| {
            if (std.ascii.startsWithIgnoreCase(v, "bearer ")) auth = try gpa.dupe(u8, std.mem.trim(u8, v[7..], " "));
        }
    }
    const q = std.mem.indexOfScalar(u8, target, '?');
    const path = target[0 .. q orelse target.len];
    if (q) |i| {
        var params = std.mem.tokenizeScalar(u8, target[i + 1 ..], '&');
        while (params.next()) |p| {
            if (std.mem.startsWith(u8, p, "token=")) auth = p[6..];
        }
    }
    if (token.len > 0 and !sameSecret(auth, token)) {
        try w.writeAll("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        try w.flush();
        return error.Unauthorized;
    }
    if (!upgrade or key.len == 0) {
        const body = "Agent server. Connect with a WebSocket to /ws.\n";
        try w.print("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        try w.flush();
        return error.NotWebSocket;
    }
    try w.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{acceptKey(key)});
    try w.flush();
    return .{ .path = path };
}

/// Client side: sends the HTTP upgrade request and checks the answer.
pub fn clientHandshake(r: *Io.Reader, w: *Io.Writer, io: Io, host: []const u8, path: []const u8, token: []const u8) Error!void {
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &nonce);
    try w.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n", .{ path, host, key });
    if (token.len > 0) try w.print("Authorization: Bearer {s}\r\n", .{token});
    try w.writeAll("\r\n");
    try w.flush();

    const status = try readLine(r);
    if (std.mem.indexOf(u8, status, " 401") != null) return error.Unauthorized;
    if (std.mem.indexOf(u8, status, " 101") == null) return error.BadHandshake;
    const want = acceptKey(&key);
    var ok = false;
    while (true) {
        const line = try readLine(r);
        if (line.len == 0) break;
        if (headerIs(line, "sec-websocket-accept")) |v| ok = std.mem.eql(u8, v, &want);
    }
    if (!ok) return error.BadHandshake;
}

// ---------------------------------------------------------------------------
//  Client
// ---------------------------------------------------------------------------

pub const Url = struct {
    host: []const u8,
    port: u16,
    path: []const u8,

    /// "ws://host:port/path" (port 80 and path "/ws" by default).
    pub fn parse(url: []const u8) error{BadUrl}!Url {
        const rest = if (std.mem.startsWith(u8, url, "ws://")) url[5..] else if (std.mem.indexOf(u8, url, "://") != null) return error.BadUrl else url;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const hostport = rest[0..slash];
        const path = if (slash < rest.len) rest[slash..] else "/ws";
        if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| {
            const port = std.fmt.parseInt(u16, hostport[c + 1 ..], 10) catch return error.BadUrl;
            return .{ .host = hostport[0..c], .port = port, .path = path };
        }
        return .{ .host = hostport, .port = 80, .path = path };
    }
};

/// A connected client: the TCP stream and the WebSocket on it.
pub const Client = struct {
    io: Io,
    stream: net.Stream,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,
    conn: Conn,
    rbuf: [16 * 1024]u8,
    wbuf: [16 * 1024]u8,

    pub fn connect(gpa: Allocator, io: Io, url: Url, token: []const u8) !*Client {
        const addr = net.IpAddress.parse(url.host, url.port) catch
            try net.IpAddress.resolve(io, url.host, url.port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);
        const c = try gpa.create(Client);
        errdefer gpa.destroy(c);
        c.io = io;
        c.stream = stream;
        c.reader = stream.reader(io, &c.rbuf);
        c.writer = stream.writer(io, &c.wbuf);
        c.conn = .{ .r = &c.reader.interface, .w = &c.writer.interface, .io = io, .is_client = true };
        var host_buf: [300]u8 = undefined;
        const host = std.fmt.bufPrint(&host_buf, "{s}:{d}", .{ url.host, url.port }) catch url.host;
        try clientHandshake(c.conn.r, c.conn.w, io, host, url.path, token);
        return c;
    }

    /// Closes the connection; `c` is freed.
    pub fn close(c: *Client, gpa: Allocator) void {
        c.conn.close();
        c.stream.close(c.io);
        gpa.destroy(c);
    }
};

// ---------------------------------------------------------------------------
//  Tests
// ---------------------------------------------------------------------------

test "accept key (RFC 6455 example)" {
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "frames: a client's masked message is read back, big and small" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out: [200_000]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    var dummy_r: Io.Reader = .fixed("");
    var client: Conn = .{ .r = &dummy_r, .w = &w, .io = io, .is_client = true };
    const big = try gpa.alloc(u8, 70_000);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @intCast(i % 251);
    try client.writeText("hello");
    try client.writeFrame(.ping, "p");
    try client.writeText(big);
    const xs: [300]u8 = @splat('x');
    try client.writeText(&xs);

    var r: Io.Reader = .fixed(w.buffered());
    var reply: [64]u8 = undefined;
    var rw: Io.Writer = .fixed(&reply);
    var server: Conn = .{ .r = &r, .w = &rw, .io = io, .is_client = false };
    const m1 = try server.readMessage(gpa);
    defer gpa.free(m1);
    try std.testing.expectEqualStrings("hello", m1);
    const m2 = try server.readMessage(gpa); // the ping is answered on the way
    defer gpa.free(m2);
    try std.testing.expectEqualSlices(u8, big, m2);
    try std.testing.expectEqualSlices(u8, &.{ 0x8A, 0x01, 'p' }, rw.buffered());
    const m3 = try server.readMessage(gpa);
    defer gpa.free(m3);
    try std.testing.expectEqual(@as(usize, 300), m3.len);
    try std.testing.expectError(error.EndOfStream, server.readMessage(gpa));
}

test "handshake: token required" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: [512]u8 = undefined;

    var r1: Io.Reader = .fixed("GET /ws?token=s3cret HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n");
    var w1: Io.Writer = .fixed(&out);
    const ok = try serverHandshake(&r1, &w1, arena.allocator(), "s3cret");
    try std.testing.expectEqualStrings("/ws", ok.path);
    try std.testing.expect(std.mem.indexOf(u8, w1.buffered(), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);

    var r2: Io.Reader = .fixed("GET /ws HTTP/1.1\r\nUpgrade: websocket\r\nSec-WebSocket-Key: abc\r\nAuthorization: Bearer nope\r\n\r\n");
    var w2: Io.Writer = .fixed(&out);
    try std.testing.expectError(error.Unauthorized, serverHandshake(&r2, &w2, arena.allocator(), "s3cret"));
}

test "url" {
    const u = try Url.parse("ws://10.0.0.5:8787");
    try std.testing.expectEqualStrings("10.0.0.5", u.host);
    try std.testing.expectEqual(@as(u16, 8787), u.port);
    try std.testing.expectEqualStrings("/ws", u.path);
    try std.testing.expectError(error.BadUrl, Url.parse("wss://x"));
}
