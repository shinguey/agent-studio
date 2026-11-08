//! A host's files for the app's Files page: fts's routes (src/fts) under
//! "/fs/@host/<name>/", answered by the agent server, which keeps the
//! hosts' secrets (the app never gets them). The tree starts in the host's
//! folder (else: the user's home, or what fts.exe serves).
//!
//! - fts.exe: the request goes on to it, its token added, its paths moved
//!   into the host's folder.
//! - ssh: what is small is a command in the host's session (list, stat,
//!   mkdir, delete, move, hash, archives: about 3 ms each); a file's bytes
//!   go through an ssh process of their own (its stdin or stdout as they
//!   are): downloads, the ranges of an upload, an editor's save. Paths are
//!   single-quoted for sh, and "./" in front, so no name is an option.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fts = @import("fts");
const tools = @import("tools.zig");
const archive = fts.archive;

pub const prefix = "/fs/@host/";

/// How the server finds a host by its name.
pub const Lookup = struct {
    ctx: *anyopaque,
    /// The host, ready to use (copied into `gpa`); null: there is none.
    target: *const fn (ctx: *anyopaque, gpa: Allocator, io: Io, name: []const u8) ?tools.SshTarget,

    pub fn remote(l: *Lookup) fts.Remote {
        return .{ .prefix = prefix, .ctx = l, .handle = handle };
    }
};

fn handle(ctx: *anyopaque, conn: *fts.Conn, req: *const fts.Request) anyerror!void {
    const lookup: *Lookup = @ptrCast(@alignCast(ctx));
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rest = req.path[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return fts.sendSimple(conn, 404, "no such route");
    var nbuf: [256]u8 = undefined;
    const name = fts.percentDecode(rest[0..slash], &nbuf) catch return fts.sendSimple(conn, 404, "no such host");
    const t = lookup.target(lookup.ctx, a, conn.io, name) orelse return fts.sendSimple(conn, 404, "no such host");
    const raw = rest[slash..];
    if (t.host.kind == .fts) return proxy(a, conn, req, t, raw);
    return sshRoute(a, conn, req, t, raw);
}

/// A request's route ("files") and its path, decoded ("docs/a b.txt").
const Route = struct { name: []const u8, path: []const u8 };

fn split(a: Allocator, raw: []const u8) !?Route {
    const r = std.mem.trimStart(u8, raw, "/");
    const slash = std.mem.indexOfScalar(u8, r, '/') orelse r.len;
    const buf = try a.alloc(u8, r.len + 1);
    const decoded = fts.percentDecode(if (slash < r.len) r[slash + 1 ..] else "", buf) catch return null;
    return .{ .name = r[0..slash], .path = decoded };
}

/// A path relative to the tree's root: no "..", no leading "/", no NUL.
fn clean(p0: []const u8) ?[]const u8 {
    const p = std.mem.trim(u8, p0, "/");
    if (std.mem.indexOfScalar(u8, p, 0) != null) return null;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return null;
    return p;
}

/// Percent-encoded ('/' kept).
fn encode(a: Allocator, s: []const u8, keep_slash: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        const plain = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~' or (keep_slash and ch == '/');
        if (plain) try out.append(a, ch) else try out.print(a, "%{X:0>2}", .{ch});
    }
    return out.items;
}

// ---------------------------------------------------------------------------
//  fts.exe: the request goes on
// ---------------------------------------------------------------------------

/// The host's folder, '/' separated ("": what fts.exe serves).
fn ftsFolder(a: Allocator, t: tools.SshTarget) ![]const u8 {
    return std.mem.replaceOwned(u8, a, std.mem.trim(u8, t.host.folder, " \t/\\"), "\\", "/");
}

fn inFolder(a: Allocator, folder: []const u8, p: []const u8) ![]const u8 {
    if (folder.len == 0) return p;
    if (p.len == 0) return folder;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ folder, p });
}

fn proxy(a: Allocator, conn: *fts.Conn, req: *const fts.Request, t: tools.SshTarget, raw: []const u8) !void {
    const route = (try split(a, raw)) orelse return fts.sendSimple(conn, 400, "bad path");
    const folder = try ftsFolder(a, t);
    const eq = std.mem.eql;
    var path: []const u8 = undefined;
    var query = req.query;
    var body: ?[]const u8 = null;
    if (eq(u8, route.name, "files") or eq(u8, route.name, "list") or eq(u8, route.name, "mkdir") or eq(u8, route.name, "hash") or eq(u8, route.name, "commit") or eq(u8, route.name, "grep")) {
        const p = clean(route.path) orelse return fts.sendSimple(conn, 403, "path not allowed");
        path = try std.fmt.allocPrint(a, "/{s}/{s}", .{ route.name, try encode(a, try inFolder(a, folder, p), true) });
    } else if (eq(u8, route.name, "move")) {
        // from= and to=: in the folder
        var q: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, req.query, '&');
        while (it.next()) |kv| {
            const e = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
            const key = kv[0..e];
            if (q.items.len > 0) try q.append(a, '&');
            if ((eq(u8, key, "from") or eq(u8, key, "to")) and e < kv.len) {
                const buf = try a.alloc(u8, kv.len);
                const v = clean(fts.percentDecode(kv[e + 1 ..], buf) catch return fts.sendSimple(conn, 400, "bad query")) orelse return fts.sendSimple(conn, 403, "path not allowed");
                try q.print(a, "{s}={s}", .{ key, try encode(a, try inFolder(a, folder, v), false) });
            } else try q.appendSlice(a, kv);
        }
        path = "/move";
        query = q.items;
    } else if (eq(u8, route.name, "archive") or eq(u8, route.name, "extract")) {
        const in = try readBody(a, conn, req, 256 * 1024) orelse return;
        path = try std.fmt.allocPrint(a, "/{s}", .{route.name});
        if (eq(u8, route.name, "archive")) {
            const B = struct { paths: []const []const u8 = &.{}, dest: []const u8 = "", format: []const u8 = "" };
            const b = std.json.parseFromSliceLeaky(B, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return fts.sendSimple(conn, 400, "the body is not the JSON expected");
            const paths = try a.alloc([]const u8, b.paths.len);
            for (b.paths, paths) |p, *o| o.* = try inFolder(a, folder, clean(p) orelse return fts.sendSimple(conn, 403, "path not allowed"));
            body = try std.json.Stringify.valueAlloc(a, .{ .paths = paths, .dest = try inFolder(a, folder, clean(b.dest) orelse return fts.sendSimple(conn, 403, "path not allowed")), .format = b.format }, .{});
        } else {
            const B = struct { path: []const u8 = "", into: []const u8 = "" };
            const b = std.json.parseFromSliceLeaky(B, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return fts.sendSimple(conn, 400, "the body is not the JSON expected");
            const into = if (b.into.len == 0) "" else try inFolder(a, folder, clean(b.into) orelse return fts.sendSimple(conn, 403, "path not allowed"));
            body = try std.json.Stringify.valueAlloc(a, .{ .path = try inFolder(a, folder, clean(b.path) orelse return fts.sendSimple(conn, 403, "path not allowed")), .into = into }, .{});
        }
    } else return fts.sendSimple(conn, 404, "no such route");

    const url = try std.fmt.allocPrint(a, "http://{s}:{d}{s}{s}{s}", .{ t.host.host, t.host.port, path, if (query.len > 0) "?" else "", query });
    var client: std.http.Client = .{ .allocator = a, .io = conn.io };
    defer client.deinit();
    var hs: std.ArrayList(std.http.Header) = .empty;
    try hs.append(a, .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{t.secret}) });
    if (req.range) |v| try hs.append(a, .{ .name = "range", .value = v });
    if (req.content_range) |v| try hs.append(a, .{ .name = "content-range", .value = v });
    if (req.if_sha256) |v| try hs.append(a, .{ .name = "x-if-sha256", .value = v });
    if (req.if_mtime) |v| try hs.append(a, .{ .name = "x-if-mtime", .value = v });
    if (req.x_mtime) |v| try hs.append(a, .{ .name = "x-mtime", .value = v });
    const method = std.meta.stringToEnum(std.http.Method, req.method) orelse return fts.sendSimple(conn, 405, "method not allowed");
    const uri = try std.Uri.parse(url);
    var up = client.request(method, uri, .{ .extra_headers = hs.items, .redirect_behavior = .unhandled, .keep_alive = false }) catch
        return upstreamDown(a, conn, t);
    defer up.deinit();
    // the body: as it comes (an upload's range), or rewritten
    if (body) |b| {
        up.transfer_encoding = .{ .content_length = b.len };
        var send_buf: [16 * 1024]u8 = undefined;
        var bw = up.sendBodyUnflushed(&send_buf) catch return upstreamDown(a, conn, t);
        bw.writer.writeAll(b) catch return upstreamDown(a, conn, t);
        bw.end() catch return upstreamDown(a, conn, t);
        up.connection.?.flush() catch return upstreamDown(a, conn, t);
    } else if (req.content_length) |len| if (len > 0 and !conn.body_consumed) {
        up.transfer_encoding = .{ .content_length = len };
        var send_buf: [64 * 1024]u8 = undefined;
        var bw = up.sendBodyUnflushed(&send_buf) catch return upstreamDown(a, conn, t);
        try copyIn(conn, &bw.writer, len);
        bw.end() catch return upstreamDown(a, conn, t);
        up.connection.?.flush() catch return upstreamDown(a, conn, t);
    } else {
        up.sendBodiless() catch return upstreamDown(a, conn, t);
    } else up.sendBodiless() catch return upstreamDown(a, conn, t);

    var head_buf: [8 * 1024]u8 = undefined;
    var resp = up.receiveHead(&head_buf) catch return upstreamDown(a, conn, t);
    const status: u16 = @intFromEnum(resp.head.status);
    try fts.writeStatusLine(conn, status);
    var it = resp.head.iterateHeaders();
    const pass = [_][]const u8{ "content-type", "x-mtime", "x-size", "content-range", "accept-ranges" };
    var length: ?u64 = null;
    while (it.next()) |h| {
        for (pass) |n| if (std.ascii.eqlIgnoreCase(h.name, n)) try conn.out.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    length = resp.head.content_length;
    if (conn.head) {
        if (length) |l| try conn.out.print("Content-Length: {d}\r\n", .{l});
        try conn.out.writeAll("\r\n");
        return;
    }
    var tbuf: [64 * 1024]u8 = undefined;
    const r = resp.reader(&tbuf);
    var chunk: [64 * 1024]u8 = undefined;
    if (length) |l| {
        try conn.out.print("Content-Length: {d}\r\n\r\n", .{l});
        var left = l;
        while (left > 0) {
            const n = r.readSliceShort(chunk[0..@intCast(@min(chunk.len, left))]) catch {
                conn.close_after = true;
                return;
            };
            if (n == 0) {
                conn.close_after = true;
                return;
            }
            try conn.out.writeAll(chunk[0..n]);
            left -= n;
        }
    } else {
        // (a stream: lists, searches) as chunks
        try conn.out.writeAll("Transfer-Encoding: chunked\r\n\r\n");
        while (true) {
            const n = r.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try fts.writeChunk(conn.out, chunk[0..n]);
            try conn.out.flush();
        }
        try conn.out.writeAll("0\r\n\r\n");
    }
}

fn upstreamDown(a: Allocator, conn: *fts.Conn, t: tools.SshTarget) !void {
    conn.close_after = true;
    return fts.sendSimple(conn, 502, try std.fmt.allocPrint(a, "fts.exe does not answer at {s}:{d}", .{ t.host.host, t.host.port }));
}

/// The request's body, whole (at most `max`); null: answered (too big).
fn readBody(a: Allocator, conn: *fts.Conn, req: *const fts.Request, max: u64) !?[]u8 {
    const len = req.content_length orelse 0;
    if (len > max) {
        try fts.sendSimple(conn, 400, "request body too large");
        return null;
    }
    const body = try a.alloc(u8, @intCast(len));
    try conn.in.readSliceAll(body);
    conn.body_consumed = true;
    return body;
}

/// `len` bytes of the request's body into `w`.
fn copyIn(conn: *fts.Conn, w: *Io.Writer, len: u64) !void {
    var left = len;
    var buf: [64 * 1024]u8 = undefined;
    while (left > 0) {
        const n = try conn.in.readSliceShort(buf[0..@intCast(@min(buf.len, left))]);
        if (n == 0) return error.EndOfStream;
        try w.writeAll(buf[0..n]);
        left -= n;
    }
    conn.body_consumed = true;
}

// ---------------------------------------------------------------------------
//  ssh: the routes as commands on the host
// ---------------------------------------------------------------------------

// The commands' exit codes for what is not a failure of theirs.
const not_found = 44;
const exists = 45;
const changed = 46;
const not_empty = 47;
const no_tool = 50;

const Ssh = struct {
    a: Allocator,
    io: Io,
    conn: *fts.Conn,
    t: tools.SshTarget,
    /// "cd" to the tree's root (the host's folder, or home).
    cd: []const u8,

    /// "./<p>" for sh (quoted; "." for the root).
    fn q(s: *Ssh, p: []const u8) ![]const u8 {
        if (p.len == 0) return ".";
        return tools.shQuote(s.a, try std.fmt.allocPrint(s.a, "./{s}", .{p}), false);
    }

    /// `body` (sh) in the tree's root, in the host's session.
    fn run(s: *Ssh, body: []const u8, cap: usize) !tools.HostReply {
        return tools.hostScript(s.a, s.io, s.t, try std.fmt.allocPrint(s.a, "{s} {s}", .{ s.cd, body }), cap);
    }

    /// An answer for a command that did not succeed (its code), or for one
    /// that did not run.
    fn fail(s: *Ssh, r: tools.HostReply, what: []const u8) !void {
        if (r.fail) |why| return fts.sendSimple(s.conn, 502, why);
        const text = std.mem.trim(u8, r.text, " \r\n");
        return switch (r.code) {
            not_found => fts.sendSimple(s.conn, 404, "not found"),
            exists => fts.sendSimple(s.conn, 409, "the target exists"),
            changed => fts.sendSimple(s.conn, 412, "the file changed on the server"),
            not_empty => fts.sendSimple(s.conn, 409, "the folder is not empty"),
            no_tool => fts.sendSimple(s.conn, 400, if (text.len > 0) text else "no tool on the host for this format"),
            97 => fts.sendSimple(s.conn, 404, if (text.len > 0) text else "the host's folder is not there"),
            else => fts.sendSimple(s.conn, 500, try std.fmt.allocPrint(s.a, "{s}: {s}", .{ what, if (text.len > 0) text[0..@min(text.len, 300)] else "failed" })),
        };
    }
};

fn sshRoute(a: Allocator, conn: *fts.Conn, req: *const fts.Request, t: tools.SshTarget, raw: []const u8) !void {
    const route = (try split(a, raw)) orelse return fts.sendSimple(conn, 400, "bad path");
    var s: Ssh = .{ .a = a, .io = conn.io, .conn = conn, .t = t, .cd = try tools.folderPart(a, t.host) };
    const eq = std.mem.eql;
    const m = req.method;
    if (eq(u8, route.name, "files")) {
        const p = clean(route.path) orelse return fts.sendSimple(conn, 403, "path not allowed");
        if (eq(u8, m, "GET") or eq(u8, m, "HEAD")) return getFile(&s, req, p);
        if (eq(u8, m, "PUT")) return putFile(&s, req, p);
        if (eq(u8, m, "DELETE")) return deletePath(&s, req, p);
        return fts.sendSimple(conn, 405, "method not allowed");
    }
    if (eq(u8, route.name, "list")) return list(&s, req, clean(route.path) orelse return fts.sendSimple(conn, 403, "path not allowed"));
    if (eq(u8, route.name, "mkdir")) {
        const p = clean(route.path) orelse return fts.sendSimple(conn, 403, "path not allowed");
        const r = try s.run(try std.fmt.allocPrint(a, "mkdir -p {s}", .{try s.q(p)}), 4096);
        if (r.fail != null or r.code != 0) return s.fail(r, "mkdir");
        return fts.sendJson(conn, 200, "{\"ok\":true}");
    }
    if (eq(u8, route.name, "hash")) return hash(&s, clean(route.path) orelse return fts.sendSimple(conn, 403, "path not allowed"));
    if (eq(u8, route.name, "commit")) return commit(&s, req, clean(route.path) orelse return fts.sendSimple(conn, 403, "path not allowed"));
    if (eq(u8, route.name, "move")) return move(&s, req);
    if (eq(u8, route.name, "archive")) return makeArchive(&s, req);
    if (eq(u8, route.name, "extract")) return extract(&s, req);
    return fts.sendSimple(conn, 404, "no such route");
}

/// A Range header's bytes ("bytes=S-E", "bytes=S-") of a file of `size`.
fn range(h: []const u8, size: u64) ?[2]u64 {
    const v = std.mem.trim(u8, h, " ");
    if (!std.mem.startsWith(u8, v, "bytes=")) return null;
    const r = v["bytes=".len..];
    const dash = std.mem.indexOfScalar(u8, r, '-') orelse return null;
    const start = std.fmt.parseInt(u64, r[0..dash], 10) catch return null;
    const end = if (dash + 1 < r.len) std.fmt.parseInt(u64, r[dash + 1 ..], 10) catch return null else size -| 1;
    if (start >= size or end < start) return null;
    return .{ start, @min(end, size -| 1) };
}

fn getFile(s: *Ssh, req: *const fts.Request, p: []const u8) !void {
    const a = s.a;
    const conn = s.conn;
    const st = try s.run(try std.fmt.allocPrint(a, "P={s}; [ -f \"$P\" ] || exit {d}; stat -L -c '%s %Y' -- \"$P\"", .{ try s.q(p), not_found }), 4096);
    if (st.fail != null or st.code != 0) return s.fail(st, "stat");
    var words = std.mem.tokenizeAny(u8, st.text, " \r\n");
    const size = std.fmt.parseInt(u64, words.next() orelse "0", 10) catch 0;
    const mtime = words.next() orelse "0";
    var start: u64 = 0;
    var len: u64 = size;
    var partial = false;
    if (req.range) |h| if (size > 0) {
        const rg = range(h, size) orelse {
            try fts.writeStatusLine(conn, 416);
            try conn.out.print("Content-Range: bytes */{d}\r\nContent-Length: 0\r\n\r\n", .{size});
            return;
        };
        start = rg[0];
        len = rg[1] - rg[0] + 1;
        partial = true;
    };
    try fts.writeStatusLine(conn, if (partial) 206 else 200);
    try conn.out.print("Content-Type: application/octet-stream\r\nX-Mtime: {s}\r\nX-Size: {d}\r\nAccept-Ranges: bytes\r\n", .{ mtime, size });
    if (partial) try conn.out.print("Content-Range: bytes {d}-{d}/{d}\r\n", .{ start, start + len - 1, size });
    try conn.out.print("Content-Length: {d}\r\n\r\n", .{len});
    if (conn.head or len == 0) return;
    // the bytes, through an ssh process of their own
    const cmd = if (partial)
        try std.fmt.allocPrint(a, "{s} tail -c +{d} {s} | head -c {d}", .{ s.cd, start + 1, try s.q(p), len })
    else
        try std.fmt.allocPrint(a, "{s} exec cat {s}", .{ s.cd, try s.q(p) });
    var why: []const u8 = "";
    const pipe = (try tools.hostPipe(a, s.io, s.t, cmd, &why)) orelse {
        // (the head is out: the client sees a short body)
        conn.close_after = true;
        return;
    };
    pipe.closeInput();
    var sent: u64 = 0;
    var rbuf: [64 * 1024]u8 = undefined;
    var reader = pipe.stdout().readerStreaming(s.io, &rbuf);
    var chunk: [64 * 1024]u8 = undefined;
    while (sent < len) {
        const n = reader.interface.readSliceShort(chunk[0..@intCast(@min(chunk.len, len - sent))]) catch break;
        if (n == 0) break;
        conn.out.writeAll(chunk[0..n]) catch {
            pipe.abort();
            _ = pipe.finish(a) catch {};
            return error.WriteFailed;
        };
        sent += n;
    }
    if (sent < len) {
        pipe.abort();
        conn.close_after = true;
    }
    _ = try pipe.finish(a);
}

/// A Content-Range header: start, end, total.
fn contentRange(h: []const u8) ?[3]u64 {
    const v = std.mem.trim(u8, h, " ");
    if (!std.mem.startsWith(u8, v, "bytes ")) return null;
    const r = v["bytes ".len..];
    const dash = std.mem.indexOfScalar(u8, r, '-') orelse return null;
    const sl = std.mem.indexOfScalar(u8, r, '/') orelse return null;
    if (sl < dash) return null;
    return .{
        std.fmt.parseInt(u64, r[0..dash], 10) catch return null,
        std.fmt.parseInt(u64, r[dash + 1 .. sl], 10) catch return null,
        std.fmt.parseInt(u64, r[sl + 1 ..], 10) catch return null,
    };
}

/// Blocks of a range's offset: dd's seek counts them.
const block = 64 * 1024;

fn putFile(s: *Ssh, req: *const fts.Request, p: []const u8) !void {
    const a = s.a;
    const conn = s.conn;
    if (p.len == 0) return fts.sendSimple(conn, 400, "a file, not the folder");
    const len = req.content_length orelse return fts.sendSimple(conn, 411, "Content-Length required");
    const qp = try s.q(p);
    var cmd: []const u8 = undefined;
    if (req.content_range) |h| {
        // a range of a large upload, into "<path>.part" (a commit renames it)
        const cr = contentRange(h) orelse return fts.sendSimple(conn, 400, "bad Content-Range");
        if (cr[0] % block != 0) return fts.sendSimple(conn, 400, "a range must start at a multiple of 64 KiB");
        if (cr[1] - cr[0] + 1 != len) return fts.sendSimple(conn, 400, "Content-Range and Content-Length differ");
        const part = try s.q(try std.fmt.allocPrint(a, "{s}.part", .{p}));
        cmd = try std.fmt.allocPrint(a, "{s} P={s}; mkdir -p \"$(dirname \"$P\")\" && {s}exec dd of=\"$P\" bs={d} seek={d} conv=notrunc 2>/dev/null", .{
            s.cd, part, if (cr[0] == 0) ": > \"$P\" && " else "", block, cr[0] / block,
        });
    } else {
        // the whole file: only over what the client read, when it says so
        if (req.if_sha256) |want0| {
            const want = std.mem.trim(u8, want0, " ");
            for (want) |c| if (!std.ascii.isHex(c) and !std.mem.eql(u8, want, "none")) return fts.sendSimple(conn, 400, "bad X-If-Sha256");
            const check = if (std.mem.eql(u8, want, "none"))
                try std.fmt.allocPrint(a, "[ -e {s} ] && exit {d}; true", .{ qp, changed })
            else
                try std.fmt.allocPrint(a, "P={s}; [ -f \"$P\" ] || exit {d}; S=$( (sha256sum < \"$P\" 2>/dev/null || shasum -a 256 < \"$P\") | cut -c1-64); [ \"$S\" = '{s}' ] || exit {d}", .{ qp, changed, want, changed });
            const r = try s.run(check, 4096);
            if (r.fail != null or r.code != 0) return s.fail(r, "check");
        }
        // a temporary file (its mode kept from the old one), then renamed
        cmd = try std.fmt.allocPrint(a, "{s} P={s}; T=\"$P.agent-tmp-$$\"; mkdir -p \"$(dirname \"$P\")\" && {{ cp -p \"$P\" \"$T\" 2>/dev/null; cat > \"$T\" && mv -f \"$T\" \"$P\" && stat -L -c %Y \"$P\"; }} || {{ rm -f \"$T\"; exit 1; }}", .{ s.cd, qp });
    }
    var why: []const u8 = "";
    const pipe = (try tools.hostPipe(a, s.io, s.t, cmd, &why)) orelse return fts.sendSimple(conn, 502, why);
    // the body into it; its answer (an mtime) read meanwhile
    var out: std.ArrayList(u8) = .empty;
    var reader_task = try s.io.concurrent(readAll, .{ std.heap.smp_allocator, s.io, pipe.stdout(), &out });
    var wbuf: [64 * 1024]u8 = undefined;
    var fw = pipe.stdin().writerStreaming(s.io, &wbuf);
    copyIn(conn, &fw.interface, len) catch |err| {
        pipe.abort();
        reader_task.await(s.io);
        out.deinit(std.heap.smp_allocator);
        _ = pipe.finish(a) catch {};
        return err;
    };
    fw.interface.flush() catch {};
    pipe.closeInput();
    reader_task.await(s.io);
    defer out.deinit(std.heap.smp_allocator);
    const end = try pipe.finish(a);
    if (end.code != 0) {
        const msg = if (end.err.len > 0) try tools.loginMessage(a, end.err) else "the write failed";
        return fts.sendSimple(conn, 500, msg[0..@min(msg.len, 400)]);
    }
    const mtime = std.mem.trim(u8, out.items, " \r\n");
    return fts.sendJson(conn, 200, try std.fmt.allocPrint(a, "{{\"ok\":true,\"mtime\":{s}}}", .{if (mtime.len > 0 and std.ascii.isDigit(mtime[0])) mtime else "0"}));
}

fn readAll(gpa: Allocator, io: Io, file: Io.File, out: *std.ArrayList(u8)) void {
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch return;
        if (n == 0) return;
        if (out.items.len < 64 * 1024) out.appendSlice(gpa, chunk[0..n]) catch return;
    }
}

fn deletePath(s: *Ssh, req: *const fts.Request, p: []const u8) !void {
    if (p.len == 0) return fts.sendSimple(s.conn, 403, "not the tree's root");
    const rec = fts.queryFlag(req.query, "recursive");
    const r = try s.run(try std.fmt.allocPrint(s.a, "P={s}; [ -e \"$P\" ] || [ -L \"$P\" ] || exit {d}; if [ -d \"$P\" ] && [ ! -L \"$P\" ]; then {s}; else rm -f -- \"$P\"; fi", .{
        try s.q(p),                                                                                                                                                            not_found,
        if (rec) "rm -rf -- \"$P\"" else try std.fmt.allocPrint(s.a, "rmdir -- \"$P\" 2>/dev/null || exit {d}", .{not_empty}),
    }), 4096);
    if (r.fail != null or r.code != 0) return s.fail(r, "delete");
    return fts.sendJson(s.conn, 200, "{\"ok\":true}");
}

fn list(s: *Ssh, req: *const fts.Request, p: []const u8) !void {
    const a = s.a;
    const rec = fts.queryFlag(req.query, "recursive");
    // each entry: type|size|mtime|./path (".part" files left out, as fts does)
    const r = try s.run(try std.fmt.allocPrint(a, "D={s}; [ -d \"$D\" ] || exit {d}; cd \"$D\" || exit {d}; find . -mindepth 1 {s} ! -name '*.part' -exec stat -L -c '%F|%s|%Y|%n' {{}} + 2>/dev/null; true", .{
        try s.q(p), not_found, not_found, if (rec) "" else "-maxdepth 1",
    }), 64 << 20);
    if (r.fail != null or r.code != 0) return s.fail(r, "list");
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, r.text, '\n');
    while (lines.next()) |line0| {
        const line = std.mem.trimEnd(u8, line0, "\r");
        var parts = std.mem.splitScalar(u8, line, '|');
        const kind = parts.next() orelse continue;
        const size = parts.next() orelse continue;
        const mtime = parts.next() orelse continue;
        const name0 = parts.rest();
        if (!std.mem.startsWith(u8, name0, "./")) continue;
        const name = name0[2..];
        try out.print(a, "{{\"path\":{s},\"type\":\"{s}\",\"size\":{s},\"mtime\":{s}}}\n", .{
            try std.json.Stringify.valueAlloc(a, name, .{}),
            if (std.mem.startsWith(u8, kind, "directory")) "dir" else "file",
            if (size.len > 0 and std.ascii.isDigit(size[0])) size else "0",
            if (mtime.len > 0 and std.ascii.isDigit(mtime[0])) mtime else "0",
        });
    }
    try fts.writeStatusLine(s.conn, 200);
    try s.conn.out.print("Content-Type: application/x-ndjson\r\nContent-Length: {d}\r\n\r\n", .{out.items.len});
    if (!s.conn.head) try s.conn.out.writeAll(out.items);
}

fn hash(s: *Ssh, p: []const u8) !void {
    const r = try s.run(try std.fmt.allocPrint(s.a, "P={s}; [ -f \"$P\" ] || exit {d}; (sha256sum < \"$P\" 2>/dev/null || shasum -a 256 < \"$P\") | cut -c1-64; stat -L -c %s -- \"$P\"", .{ try s.q(p), not_found }), 4096);
    if (r.fail != null or r.code != 0) return s.fail(r, "hash");
    var words = std.mem.tokenizeAny(u8, r.text, " \r\n");
    const sum = words.next() orelse "";
    const size = words.next() orelse "0";
    if (sum.len != 64) return fts.sendSimple(s.conn, 500, "no sha256sum or shasum on the host");
    return fts.sendJson(s.conn, 200, try std.fmt.allocPrint(s.a, "{{\"sha256\":\"{s}\",\"size\":{s},\"start\":0,\"length\":{s}}}", .{ sum, size, size }));
}

fn commit(s: *Ssh, req: *const fts.Request, p: []const u8) !void {
    const size = fts.queryParam(req.query, "size") orelse "";
    for (size) |c| if (!std.ascii.isDigit(c)) return fts.sendSimple(s.conn, 400, "bad size");
    const r = try s.run(try std.fmt.allocPrint(s.a, "P={s}; [ -f \"$P.part\" ] || exit {d}; {s} mv -f -- \"$P.part\" \"$P\"", .{
        try s.q(p), not_found,
        if (size.len > 0) try std.fmt.allocPrint(s.a, "[ \"$(stat -c %s -- \"$P.part\")\" = {s} ] || exit {d};", .{ size, changed }) else "",
    }), 4096);
    if (r.code == changed) return fts.sendSimple(s.conn, 409, "the size does not match");
    if (r.fail != null or r.code != 0) return s.fail(r, "commit");
    return fts.sendJson(s.conn, 200, "{\"ok\":true}");
}

fn move(s: *Ssh, req: *const fts.Request) !void {
    const a = s.a;
    const dec = struct {
        fn f(al: Allocator, v: ?[]const u8) ?[]const u8 {
            const raw = v orelse return null;
            const buf = al.alloc(u8, raw.len) catch return null;
            return clean(fts.percentDecode(raw, buf) catch return null);
        }
    }.f;
    const from = dec(a, fts.queryParam(req.query, "from")) orelse return fts.sendSimple(s.conn, 400, "from and to, please");
    const to = dec(a, fts.queryParam(req.query, "to")) orelse return fts.sendSimple(s.conn, 400, "from and to, please");
    if (from.len == 0 or to.len == 0) return fts.sendSimple(s.conn, 403, "not the tree's root");
    const over = fts.queryFlag(req.query, "overwrite");
    const r = try s.run(try std.fmt.allocPrint(a, "F={s}; T={s}; [ -e \"$F\" ] || [ -L \"$F\" ] || exit {d}; {s} mkdir -p \"$(dirname \"$T\")\" && mv -f -- \"$F\" \"$T\"", .{
        try s.q(from), try s.q(to), not_found,
        if (over) "" else try std.fmt.allocPrint(a, "[ -e \"$T\" ] && exit {d};", .{exists}),
    }), 4096);
    if (r.fail != null or r.code != 0) return s.fail(r, "move");
    return fts.sendJson(s.conn, 200, "{\"ok\":true}");
}

// ---------------------------------------------------------------------------
//  Archives, with the host's own tools
// ---------------------------------------------------------------------------

const Format = enum { tar_gz, tar, zip, seven_z };

fn formatOf(name: []const u8, asked: []const u8) ?Format {
    const f = if (asked.len > 0) asked else name;
    const ends = std.ascii.endsWithIgnoreCase;
    if (std.ascii.eqlIgnoreCase(f, "tar.gz") or ends(f, ".tar.gz") or ends(f, ".tgz")) return .tar_gz;
    if (std.ascii.eqlIgnoreCase(f, "tar") or ends(f, ".tar")) return .tar;
    if (std.ascii.eqlIgnoreCase(f, "zip") or ends(f, ".zip")) return .zip;
    if (std.ascii.eqlIgnoreCase(f, "7z") or ends(f, ".7z")) return .seven_z;
    return null;
}

/// Python's zipfile: `zip.py DEST NAMES...` (folders whole) and `zip.py -l
/// ARCHIVE` / `zip.py -x ARCHIVE INTO`.
const zip_py =
    \\import sys, os, zipfile
    \\a = sys.argv[1:]
    \\if a[0] == "-l":
    \\    print("\n".join(zipfile.ZipFile(a[1]).namelist()))
    \\elif a[0] == "-x":
    \\    zipfile.ZipFile(a[1]).extractall(a[2])
    \\else:
    \\    with zipfile.ZipFile(a[0], "w", zipfile.ZIP_DEFLATED) as z:
    \\        for n in a[1:]:
    \\            if os.path.isdir(n):
    \\                for d, _, fs in os.walk(n):
    \\                    z.write(d)
    \\                    for f in fs: z.write(os.path.join(d, f))
    \\            else:
    \\                z.write(n)
;

/// "the first python there" for sh (python3, else python).
const py = "$(command -v python3 || command -v python)";

fn makeArchive(s: *Ssh, req: *const fts.Request) !void {
    const a = s.a;
    const in = try readBody(a, s.conn, req, 256 * 1024) orelse return;
    const B = struct { paths: []const []const u8 = &.{}, dest: []const u8 = "", format: []const u8 = "" };
    const b = std.json.parseFromSliceLeaky(B, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return fts.sendSimple(s.conn, 400, "the body is not the JSON expected");
    if (b.paths.len == 0) return fts.sendSimple(s.conn, 400, "nothing to put in it");
    const dest = clean(b.dest) orelse return fts.sendSimple(s.conn, 403, "path not allowed");
    const fmt = formatOf(dest, b.format) orelse return fts.sendSimple(s.conn, 400, "the format: tar.gz, tar, zip or 7z");
    // all in one folder: its names, from there
    var names: std.ArrayList(u8) = .empty;
    var dir: ?[]const u8 = null;
    for (b.paths) |p0| {
        const p = clean(p0) orelse return fts.sendSimple(s.conn, 403, "path not allowed");
        if (p.len == 0) return fts.sendSimple(s.conn, 400, "not the tree's root");
        const d = std.fs.path.dirnamePosix(p) orelse "";
        if (dir) |x| {
            if (!std.mem.eql(u8, x, d)) return fts.sendSimple(s.conn, 400, "the items must be in one folder");
        } else dir = d;
        try names.print(a, " {s}", .{try tools.shQuote(a, try std.fmt.allocPrint(a, "./{s}", .{std.fs.path.basenamePosix(p)}), false)});
    }
    const make: []const u8 = switch (fmt) {
        .tar_gz => "tar czf \"$A\" -- \"$@\"",
        .tar => "tar cf \"$A\" -- \"$@\"",
        .zip => try std.fmt.allocPrint(a, "if command -v zip >/dev/null; then zip -qr \"$A\" \"$@\"; elif [ -n \"{s}\" ]; then {s} -c {s} \"$A\" \"$@\"; else echo 'no zip and no Python on the host: install zip'; exit {d}; fi", .{ py, py, try tools.shQuote(a, zip_py, false), no_tool }),
        .seven_z => try std.fmt.allocPrint(a, "Z=$(command -v 7z || command -v 7zz || command -v 7za) || {{ echo 'no 7-Zip on the host (7z, 7zz or 7za)'; exit {d}; }}; \"$Z\" a -bd -y \"$A\" -- \"$@\"", .{no_tool}),
    };
    // (the names in "$@": each branch takes them)
    const r = try s.run(try std.fmt.allocPrint(a, "R=$(pwd); A=\"$R\"/{s}; [ -e \"$A\" ] && exit {d}; mkdir -p \"$(dirname \"$A\")\"; cd {s} || exit {d}; set --{s}; {{ {s}; }} >/dev/null || {{ rm -f \"$A\"; exit 1; }}", .{
        try tools.shQuote(a, dest, false), exists, try s.q(dir orelse ""), not_found, names.items, make,
    }), 16 * 1024);
    if (r.fail != null or r.code != 0) return s.fail(r, "compress");
    return fts.sendJson(s.conn, 200, "{\"ok\":true}");
}

fn extract(s: *Ssh, req: *const fts.Request) !void {
    const a = s.a;
    const in = try readBody(a, s.conn, req, 256 * 1024) orelse return;
    const B = struct { path: []const u8 = "", into: []const u8 = "" };
    const b = std.json.parseFromSliceLeaky(B, a, in, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return fts.sendSimple(s.conn, 400, "the body is not the JSON expected");
    const p = clean(b.path) orelse return fts.sendSimple(s.conn, 403, "path not allowed");
    const fmt = formatOf(p, "") orelse return fts.sendSimple(s.conn, 400, "not an archive this knows (tar.gz, tar, zip, 7z)");
    var into = clean(b.into) orelse return fts.sendSimple(s.conn, 403, "path not allowed");
    if (into.len == 0) {
        // beside it, named after it
        const base = std.fs.path.basenamePosix(p);
        const stem = for ([_][]const u8{ ".tar.gz", ".tgz", ".tar", ".zip", ".7z" }) |ext| {
            if (std.ascii.endsWithIgnoreCase(base, ext)) break base[0 .. base.len - ext.len];
        } else base;
        const d = std.fs.path.dirnamePosix(p) orelse "";
        into = if (d.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ d, stem }) else stem;
    }
    // (an absolute path: tar's -C changes the folder first on some tars)
    const qa = try std.fmt.allocPrint(a, "\"$(pwd)\"/{s}", .{try tools.shQuote(a, p, false)});
    // first its entries: none may land outside the new folder
    const lister: []const u8 = switch (fmt) {
        .tar_gz => "tar tzf \"$A\"",
        .tar => "tar tf \"$A\"",
        .zip => try std.fmt.allocPrint(a, "if [ -n \"{s}\" ]; then {s} -c {s} -l \"$A\"; elif command -v unzip >/dev/null; then unzip -Z1 \"$A\"; else echo 'no unzip and no Python on the host: install unzip'; exit {d}; fi", .{ py, py, try tools.shQuote(a, zip_py, false), no_tool }),
        .seven_z => try std.fmt.allocPrint(a, "Z=$(command -v 7z || command -v 7zz || command -v 7za) || {{ echo 'no 7-Zip on the host (7z, 7zz or 7za)'; exit {d}; }}; \"$Z\" l -slt -ba \"$A\" | sed -n 's/^Path = //p'", .{no_tool}),
    };
    const listed = try s.run(try std.fmt.allocPrint(a, "A={s}; [ -f \"$A\" ] || exit {d}; {s}", .{ qa, not_found, lister }), 32 << 20);
    if (listed.fail != null or listed.code != 0) return s.fail(listed, "the archive's entries");
    var lines = std.mem.tokenizeAny(u8, listed.text, "\r\n");
    while (lines.next()) |e| if (!archive.safeEntry(e)) return fts.sendSimple(s.conn, 400, try std.fmt.allocPrint(a, "an entry would land outside the folder: {s}", .{e[0..@min(e.len, 200)]}));
    const unpack: []const u8 = switch (fmt) {
        .tar_gz => "tar xzf \"$A\" -C \"$I\"",
        .tar => "tar xf \"$A\" -C \"$I\"",
        .zip => try std.fmt.allocPrint(a, "if [ -n \"{s}\" ]; then {s} -c {s} -x \"$A\" \"$I\"; else unzip -q \"$A\" -d \"$I\"; fi", .{ py, py, try tools.shQuote(a, zip_py, false) }),
        .seven_z => "Z=$(command -v 7z || command -v 7zz || command -v 7za); \"$Z\" x -bd -y -o\"$I\" \"$A\" >/dev/null",
    };
    const r = try s.run(try std.fmt.allocPrint(a, "A={s}; I={s}; [ -e \"$I\" ] && exit {d}; mkdir -p \"$I\" && {{ {s} || {{ rm -rf \"$I\"; exit 1; }}; }}", .{ qa, try s.q(into), exists, unpack }), 16 * 1024);
    if (r.fail != null or r.code != 0) return s.fail(r, "extract");
    return fts.sendJson(s.conn, 200, "{\"ok\":true}");
}

// ---------------------------------------------------------------------------
//  Tests: the app's client against a front server with this hook; behind it
//  an fts.exe (always), or the WSL sshd (AGENT_TEST_SSH_KEY)
// ---------------------------------------------------------------------------

const Client = fts.client.Client;

const TestLookup = struct {
    t: tools.SshTarget,
    fn target(ctx: *anyopaque, gpa: Allocator, io: Io, name: []const u8) ?tools.SshTarget {
        const self: *TestLookup = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, name, self.t.host.name)) return null;
        return tools.readyTarget(gpa, io, self.t) catch null;
    }
};

/// A front server (token "front") whose /fs/@host/ goes to `lookup`; its port.
fn startFront(io: Io, server: *fts.Server, listener: *Io.net.Server, environ: *std.process.Environ.Map, lookup: *Lookup) !u16 {
    server.* = .{
        .io = io,
        .gpa = std.heap.smp_allocator,
        .config = .{ .token = "front", .allow_shutdown = false },
        .root = Io.Dir.cwd(),
        .resolver = .{ .ctx = lookup, .resolve = noFolder },
        .environ = environ,
        .last_activity = .init(0),
    };
    server.remote = lookup.remote();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    listener.* = try addr.listen(io, .{ .reuse_address = true });
    return listener.socket.address.getPort();
}

fn noFolder(_: *anyopaque, _: Io, _: []const u8) ?fts.Resolved {
    return null;
}

/// What the Files page does, against `c` (a host's tree). `big`: an upload
/// in ranges (over 32 MB).
fn exercise(a: Allocator, io: Io, c: *Client, tmp: Io.Dir, big: bool) !void {
    const expect = std.testing.expect;
    // a name a shell would act on: kept as it is
    const nasty = "we'ird $(touch pwned) `id` a b.txt";
    try c.write(nasty, "hello");
    try std.testing.expectEqualStrings("hello", try c.read(a, nasty, 100));
    try c.mkdir("sub/deeper");
    try c.write("sub/deeper/x.txt", "x");
    var top: std.ArrayList(u8) = .empty;
    for (try c.list(a, "", false)) |e| try top.print(a, "{s}{s}|", .{ e.path, if (e.is_dir) "/" else "" });
    try expect(std.mem.indexOf(u8, top.items, nasty ++ "|") != null);
    try expect(std.mem.indexOf(u8, top.items, "sub/|") != null);
    // (no file named "pwned" from the name's $(...))
    try expect(std.mem.indexOf(u8, top.items, "|pwned|") == null and !std.mem.startsWith(u8, top.items, "pwned|"));
    var all: std.ArrayList(u8) = .empty;
    for (try c.list(a, "", true)) |e| try all.print(a, "{s}|", .{e.path});
    try expect(std.mem.indexOf(u8, all.items, "sub/deeper/x.txt|") != null);
    try std.testing.expectEqual(@as(u64, 5), (try c.stat(a, nasty)).?.size);
    try expect(try c.stat(a, "no-such-file") == null);
    // an editor's save: refused once the file changed
    const opened = try c.readFile(a, nasty, 1000);
    _ = try c.writeFile(a, nasty, "hello, edited", .{ .content = opened.data });
    try std.testing.expectError(error.Http, c.writeFile(a, nasty, "stale", .{ .content = opened.data }));
    try std.testing.expectEqual(@as(u16, 412), c.status);
    try std.testing.expectError(error.Http, c.writeFile(a, nasty, "x", .absent));
    try std.testing.expectEqualStrings("hello, edited", try c.read(a, nasty, 100));
    // rename; onto a file that is there: refused
    try c.move(nasty, "sub/moved.txt", false);
    try std.testing.expectError(error.Http, c.move("sub/moved.txt", "sub/deeper/x.txt", false));
    try std.testing.expectEqual(@as(u16, 409), c.status);
    try std.testing.expectEqual(@as(usize, 64), (try c.hash(a, "sub/moved.txt")).len);
    // outside the tree: refused
    try std.testing.expectError(error.Http, c.read(a, "../x", 100));
    // an upload (in ranges when big), and back
    const len: usize = if (big) @intCast(fts.client.chunk_size + 3 * 65536 + 17) else 70_000;
    const data = try a.alloc(u8, len);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 7 +% (i >> 11));
    try tmp.writeFile(io, .{ .sub_path = "up.bin", .data = data });
    const local = try tmp.realPathFileAlloc(io, "up.bin", a);
    var up: fts.client.Progress = .{};
    try c.upload(local, "in/up.bin", &up);
    try std.testing.expectEqual(@as(u64, len), (try c.stat(a, "in/up.bin")).?.size);
    const back = try std.fs.path.join(a, &.{ std.fs.path.dirname(local).?, "back.bin" });
    var down: fts.client.Progress = .{};
    try c.download("in/up.bin", back, &down);
    try expect(std.mem.eql(u8, data, try tmp.readFileAlloc(io, "back.bin", a, .unlimited)));
    // archives: tar.gz (tar is everywhere), then extracted
    try c.archive(&.{ "sub/deeper", "sub/moved.txt" }, "out/a.tar.gz", "tar.gz");
    try c.extract("out/a.tar.gz", "");
    try std.testing.expectEqualStrings("x", try c.read(a, "out/a/deeper/x.txt", 10));
    try std.testing.expectEqualStrings("hello, edited", try c.read(a, "out/a/moved.txt", 100));
    try std.testing.expectError(error.Http, c.extract("out/a.tar.gz", ""));
    try std.testing.expectEqual(@as(u16, 409), c.status);
    // zip where the host has a tool for it
    if (c.archive(&.{"sub/moved.txt"}, "out/z.zip", "zip")) {
        try c.extract("out/z.zip", "out/zz");
        try std.testing.expectEqualStrings("hello, edited", try c.read(a, "out/zz/moved.txt", 100));
    } else |_| std.debug.print("zip: {s}\n", .{c.message()});
    // a folder with things in it: only with recursive
    try std.testing.expectError(error.Http, c.delete("sub", false));
    try c.delete("sub", true);
    try expect(try c.stat(a, "sub/moved.txt") == null);
}

test "a host's files: fts.exe behind the agent server (the host's folder as the root)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var environ = try std.testing.environ.createMap(a);
    // the host: fts.exe serving a folder, the host's folder in it
    var host_dir = std.testing.tmpDir(.{ .iterate = true });
    defer host_dir.cleanup();
    try host_dir.dir.createDirPath(io, "work");
    var host: fts.Server = .{ .io = io, .gpa = std.heap.smp_allocator, .config = .{ .token = "host-token" }, .root = host_dir.dir, .environ = &environ, .last_activity = .init(0) };
    const haddr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var hl = try haddr.listen(io, .{ .reuse_address = true });
    defer hl.deinit(io);
    var haccept = try io.concurrent(fts.acceptLoop, .{ &host, &hl });
    defer haccept.cancel(io);
    // the agent server's side
    var tl: TestLookup = .{ .t = .{ .host = .{ .name = "win1", .kind = .fts, .host = "127.0.0.1", .port = hl.socket.address.getPort(), .user = "", .folder = "work" }, .secret = "host-token" } };
    var lookup: Lookup = .{ .ctx = &tl, .target = TestLookup.target };
    var front: fts.Server = undefined;
    var fl: Io.net.Server = undefined;
    const port = try startFront(io, &front, &fl, &environ, &lookup);
    defer fl.deinit(io);
    var faccept = try io.concurrent(fts.acceptLoop, .{ &front, &fl });
    defer faccept.cancel(io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c: Client = try .init(gpa, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/fs/@host/win1", .{port}), "front");
    defer c.deinit();
    try exercise(a, io, &c, tmp.dir, true);
    // all of it in the host's folder
    _ = try host_dir.dir.statFile(io, "work/in/up.bin", .{});
    try std.testing.expectError(error.FileNotFound, host_dir.dir.statFile(io, "in/up.bin", .{}));
    // a wrong host, a wrong token
    var c2: Client = try .init(gpa, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/fs/@host/nope", .{port}), "front");
    defer c2.deinit();
    try std.testing.expectError(error.Http, c2.list(a, "", false));
    try std.testing.expectEqual(@as(u16, 404), c2.status);
    var c3: Client = try .init(gpa, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/fs/@host/win1", .{port}), "wrong");
    defer c3.deinit();
    try std.testing.expectError(error.Http, c3.list(a, "", false));
    try std.testing.expectEqual(@as(u16, 401), c3.status);
}

test "a host's files: an ssh host, directly and through a bastion (AGENT_TEST_SSH_KEY; the WSL sshd)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var environ = try std.testing.environ.createMap(a);
    const key = environ.get("AGENT_TEST_SSH_KEY") orelse return error.SkipZigTest;
    tools.child_environ = &environ;
    defer tools.child_environ = null;
    tools.sshFromEnv(a, io, &environ);
    defer tools.ssh_exe = "ssh";
    defer tools.closeSessions(io);
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const folder = try std.fmt.allocPrint(a, "agent-files-{x}", .{&rnd});
    const direct: tools.SshTarget = .{ .host = .{ .name = "wsl", .host = "127.0.0.1", .port = 2222, .user = "agenttest", .auth = .key, .key_path = key, .folder = folder } };
    _ = try tools.hostScript(a, io, direct, try std.fmt.allocPrint(a, "mkdir -p {s}/v", .{folder}), 4096);
    defer _ = tools.hostScript(a, io, direct, std.fmt.allocPrint(a, "rm -rf {s}", .{folder}) catch "true", 4096) catch {};

    var tl: TestLookup = .{ .t = direct };
    var lookup: Lookup = .{ .ctx = &tl, .target = TestLookup.target };
    var front: fts.Server = undefined;
    var fl: Io.net.Server = undefined;
    const port = try startFront(io, &front, &fl, &environ, &lookup);
    defer fl.deinit(io);
    var faccept = try io.concurrent(fts.acceptLoop, .{ &front, &fl });
    defer faccept.cancel(io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c: Client = try .init(gpa, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/fs/@host/wsl", .{port}), "front");
    defer c.deinit();
    try exercise(a, io, &c, tmp.dir, true);
    // no file came from the name's $(...) or `...`
    const pwned = try tools.hostScript(a, io, direct, "find ~ -maxdepth 3 -name pwned | wc -l", 4096);
    try std.testing.expectEqualStrings("0", std.mem.trim(u8, pwned.text, " \r\n"));

    // through a bastion: 127.0.0.2, which only the bastion reaches
    const hosts = [_]@import("protocol").types.SshHost{
        .{ .name = "bastion", .host = "127.0.0.1", .port = 2222, .user = "agenttest", .auth = .key, .key_path = key },
        .{ .name = "wsl", .host = "127.0.0.2", .port = 2222, .user = "agenttest", .auth = .key, .key_path = key, .folder = try std.fmt.allocPrint(a, "{s}/v", .{folder}), .via = "bastion" },
    };
    const None = struct {
        pub fn get(_: @This(), _: []const u8) []const u8 {
            return "";
        }
    };
    tl.t = .{ .host = hosts[1], .hops = try tools.hopsOf(a, &hosts, hosts[1], None{}) };
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    try exercise(a, io, &c, tmp2.dir, false);
}
