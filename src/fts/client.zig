//! A client of fts (fts.zig): the app's Files panel, and later the agent's
//! tools on a Windows host that runs fts.exe. Every call blocks (run it on a
//! task of its own); transfers report their progress and can be cancelled.
//!
//! `base` is where the routes start: "http://host:port/fs/<workspace>" for
//! the agent server, "http://host:port" for fts.exe.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    /// Relative to the folder listed, '/' separated.
    path: []const u8,
    is_dir: bool,
    size: u64,
    /// Unix seconds.
    mtime: f64,
};

/// A transfer's progress, read by another thread; `cancelled` stops it.
pub const Progress = struct {
    done: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Another flag that stops it too (an agent's job: its Stop).
    also: ?*const std.atomic.Value(bool) = null,

    pub fn isCancelled(p: *const Progress) bool {
        if (p.cancelled.load(.monotonic)) return true;
        return if (p.also) |a| a.load(.monotonic) else false;
    }
};

/// Uploads larger than this go in ranges of this size, then a commit.
pub const chunk_size: u64 = 32 << 20;

pub const Error = error{
    /// The server answered with an error: `status` and `message()`.
    Http,
    Cancelled,
};

pub const Client = struct {
    io: Io,
    gpa: Allocator,
    base: []const u8,
    auth: []const u8,
    http: std.http.Client,
    /// The last error the server answered.
    status: u16 = 0,
    msg_buf: [256]u8 = undefined,
    msg_len: usize = 0,

    pub fn init(gpa: Allocator, io: Io, base: []const u8, token: []const u8) !Client {
        return .{
            .io = io,
            .gpa = gpa,
            .base = try gpa.dupe(u8, std.mem.trimEnd(u8, base, "/")),
            .auth = try std.fmt.allocPrint(gpa, "Bearer {s}", .{token}),
            .http = .{ .allocator = gpa, .io = io },
        };
    }

    pub fn deinit(c: *Client) void {
        c.http.deinit();
        c.gpa.free(c.base);
        c.gpa.free(c.auth);
    }

    /// What the server said about the last failure ("not found").
    pub fn message(c: *const Client) []const u8 {
        return c.msg_buf[0..c.msg_len];
    }

    fn headers(c: *const Client) [1]std.http.Header {
        return .{.{ .name = "authorization", .value = c.auth }};
    }

    /// base + route + the path, percent-encoded, + "?query".
    fn url(c: *const Client, a: Allocator, route: []const u8, path: []const u8, query: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, c.base);
        try out.appendSlice(a, route);
        try out.append(a, '/');
        try encode(a, &out, std.mem.trimStart(u8, path, "/"), true);
        if (query.len > 0) {
            try out.append(a, '?');
            try out.appendSlice(a, query);
        }
        return out.items;
    }

    fn fail(c: *Client, status: u16, body: []const u8) Error {
        c.status = status;
        // {"error":"..."}
        var text: []const u8 = body;
        if (std.json.parseFromSlice(struct { @"error": []const u8 = "" }, c.gpa, body, .{ .ignore_unknown_fields = true })) |p| {
            defer p.deinit();
            if (p.value.@"error".len > 0) {
                c.setMessage(p.value.@"error");
                return error.Http;
            }
        } else |_| {}
        if (text.len == 0) text = "no answer";
        c.setMessage(text);
        return error.Http;
    }

    fn setMessage(c: *Client, text: []const u8) void {
        c.msg_len = @min(text.len, c.msg_buf.len);
        @memcpy(c.msg_buf[0..c.msg_len], text[0..c.msg_len]);
    }

    /// A request with a small body in and out (`out`: the answer's body).
    fn call(c: *Client, method: std.http.Method, u: []const u8, payload: ?[]const u8, extra: []const std.http.Header, out: ?*std.Io.Writer.Allocating) !u16 {
        var hs: std.ArrayList(std.http.Header) = .empty;
        defer hs.deinit(c.gpa);
        try hs.appendSlice(c.gpa, &c.headers());
        try hs.appendSlice(c.gpa, extra);
        var sink: std.Io.Writer.Allocating = .init(c.gpa);
        defer sink.deinit();
        const res = try c.http.fetch(.{
            .location = .{ .url = u },
            .method = method,
            .payload = payload,
            .extra_headers = hs.items,
            .redirect_behavior = .unhandled,
            .response_writer = if (out) |o| &o.writer else &sink.writer,
        });
        const status: u16 = @intFromEnum(res.status);
        if (status >= 300) return c.fail(status, if (out) |o| o.written() else sink.written());
        return status;
    }

    /// The entries of a folder ("" the root); with `recursive`, those of its
    /// sub folders too (their paths relative to `dir`).
    pub fn list(c: *Client, a: Allocator, dir: []const u8, recursive: bool) ![]Entry {
        var out: std.Io.Writer.Allocating = .init(a);
        _ = try c.call(.GET, try c.url(a, "/list", dir, if (recursive) "recursive=1" else ""), null, &.{}, &out);
        var entries: std.ArrayList(Entry) = .empty;
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, " \r").len == 0) continue;
            const L = struct { path: []const u8, type: []const u8, size: u64 = 0, mtime: f64 = 0 };
            const e = std.json.parseFromSliceLeaky(L, a, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            try entries.append(a, .{ .path = e.path, .is_dir = std.mem.eql(u8, e.type, "dir"), .size = e.size, .mtime = e.mtime });
        }
        return entries.items;
    }

    /// A small file, whole (at most `max` bytes).
    pub fn read(c: *Client, a: Allocator, path: []const u8, max: usize) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        _ = try c.call(.GET, try c.url(a, "/files", path, ""), null, &.{}, &out);
        if (out.written().len > max) return error.FileTooBig;
        return out.written();
    }

    pub const Read = struct {
        data: []u8,
        /// "1731000000.123456": what writeFile's `if_mtime` takes.
        mtime: []const u8,
    };

    /// A file whole (at most `max` bytes), with its mtime (an editor opens it).
    pub fn readFile(c: *Client, a: Allocator, path: []const u8, max: usize) !Read {
        const uri = try std.Uri.parse(try c.url(a, "/files", path, ""));
        var req = try c.http.request(.GET, uri, .{ .extra_headers = &c.headers(), .redirect_behavior = .unhandled });
        defer req.deinit();
        try req.sendBodiless();
        var head_buf: [8 * 1024]u8 = undefined;
        var resp = try req.receiveHead(&head_buf);
        const status: u16 = @intFromEnum(resp.head.status);
        var mtime: []const u8 = "";
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "x-mtime")) mtime = try a.dupe(u8, h.value);
        }
        if (resp.head.content_length) |len| if (len > max) return error.FileTooBig;
        var tbuf: [64 * 1024]u8 = undefined;
        const body = resp.reader(&tbuf).allocRemaining(a, .limited(max + 1)) catch |err| switch (err) {
            error.StreamTooLong => return error.FileTooBig,
            else => |e| return e,
        };
        if (status != 200) return c.fail(status, body);
        return .{ .data = body, .mtime = mtime };
    }

    pub const Stat = struct { size: u64, mtime: []const u8 };

    /// A file's size and mtime (null: it is not there).
    pub fn stat(c: *Client, a: Allocator, path: []const u8) !?Stat {
        const uri = try std.Uri.parse(try c.url(a, "/files", path, ""));
        var req = try c.http.request(.HEAD, uri, .{ .extra_headers = &c.headers(), .redirect_behavior = .unhandled });
        defer req.deinit();
        try req.sendBodiless();
        var head_buf: [8 * 1024]u8 = undefined;
        const resp = try req.receiveHead(&head_buf);
        const status: u16 = @intFromEnum(resp.head.status);
        if (status == 404) return null;
        if (status != 200) return c.fail(status, "");
        var st: Stat = .{ .size = 0, .mtime = "" };
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "x-mtime")) st.mtime = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "x-size")) st.size = std.fmt.parseInt(u64, h.value, 10) catch 0;
        }
        return st;
    }

    /// What a write expects to find: anything, nothing (a new file), or the
    /// content read (or written) last.
    pub const Expect = union(enum) { any, absent, content: []const u8 };

    /// A file written whole, only if the server has what `expect` says: else
    /// error.Http, status 412 (it changed on the server). Returns its mtime now.
    pub fn writeFile(c: *Client, a: Allocator, path: []const u8, data: []const u8, expect: Expect) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        var hex_buf: [64]u8 = undefined;
        const cond: ?[]const u8 = switch (expect) {
            .any => null,
            .absent => "none",
            .content => |old| blk: {
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(old, &digest, .{});
                hex_buf = std.fmt.bytesToHex(digest, .lower);
                break :blk &hex_buf;
            },
        };
        const extra: []const std.http.Header = if (cond) |v| &.{.{ .name = "x-if-sha256", .value = v }} else &.{};
        _ = try c.call(.PUT, try c.url(a, "/files", path, ""), data, extra, &out);
        // {"ok":true,"mtime":1731000000.123456}: the number as it is written
        const body = out.written();
        const key = "\"mtime\":";
        const at = std.mem.indexOf(u8, body, key) orelse return "";
        const rest = body[at + key.len ..];
        const end = std.mem.indexOfAny(u8, rest, ",}") orelse rest.len;
        return a.dupe(u8, std.mem.trim(u8, rest[0..end], " "));
    }

    /// A small file written whole (parent folders made).
    pub fn write(c: *Client, path: []const u8, data: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        _ = try c.call(.PUT, try c.url(arena.allocator(), "/files", path, ""), data, &.{}, null);
    }

    pub fn mkdir(c: *Client, path: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        _ = try c.call(.POST, try c.url(arena.allocator(), "/mkdir", path, ""), null, &.{}, null);
    }

    pub fn delete(c: *Client, path: []const u8, recursive: bool) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        _ = try c.call(.DELETE, try c.url(arena.allocator(), "/files", path, if (recursive) "recursive=1" else ""), null, &.{}, null);
    }

    /// Renames or moves `from` to `to` (an existing `to`: error, unless overwrite).
    pub fn move(c: *Client, from: []const u8, to: []const u8, overwrite: bool) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var q: std.ArrayList(u8) = .empty;
        try q.appendSlice(a, "from=");
        try encode(a, &q, from, false);
        try q.appendSlice(a, "&to=");
        try encode(a, &q, to, false);
        if (overwrite) try q.appendSlice(a, "&overwrite=1");
        const u = try std.fmt.allocPrint(a, "{s}/move?{s}", .{ c.base, q.items });
        _ = try c.call(.POST, u, null, &.{}, null);
    }

    /// An archive `dest` of `paths` (all in one folder); `format`: "tar.gz",
    /// "tar", "zip", "7z" ("": from dest's name). The server's tools make it.
    pub fn archive(c: *Client, paths: []const []const u8, dest: []const u8, format: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.json.Stringify.valueAlloc(a, .{ .paths = paths, .dest = dest, .format = format }, .{});
        _ = try c.call(.POST, try std.fmt.allocPrint(a, "{s}/archive", .{c.base}), body, &.{.{ .name = "content-type", .value = "application/json" }}, null);
    }

    /// Extracts the archive `path` into the new folder `into` ("": beside it,
    /// named after it).
    pub fn extract(c: *Client, path: []const u8, into: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.json.Stringify.valueAlloc(a, .{ .path = path, .into = into }, .{});
        _ = try c.call(.POST, try std.fmt.allocPrint(a, "{s}/extract", .{c.base}), body, &.{.{ .name = "content-type", .value = "application/json" }}, null);
    }

    /// Where a command's output goes as it comes, instead of being collected:
    /// it may be of any size.
    pub const Output = struct {
        ctx: *anyopaque,
        write: *const fn (ctx: *anyopaque, data: []const u8) void,
    };

    pub const ExecArgs = struct {
        /// A command line for the machine's shell (cmd.exe /c, sh -c)...
        shell: ?[]const u8 = null,
        /// ...or a program and its arguments.
        argv: ?[]const []const u8 = null,
        /// Relative to the served folder ("": it).
        cwd: []const u8 = "",
        /// Seconds (0: none).
        timeout: u32 = 0,
        stdin: ?[]const u8 = null,
        /// (not sent) All the output goes here; `max` does not count then.
        output: ?Output = null,
    };

    pub const ExecResult = struct {
        /// stdout and stderr as they came, at most `max` bytes.
        output: []const u8,
        /// Bytes left out past `max`.
        dropped: u64 = 0,
        exit: i64 = -1,
        timed_out: bool = false,
    };

    /// Runs a command on the machine (fts.exe --allow-exec). `cancelled`
    /// stops it: the connection closes and fts kills the command and what it
    /// started (noticed at its next output or heartbeat, within 10 s).
    pub fn exec(c: *Client, a: Allocator, args: ExecArgs, max: usize, cancelled: *const std.atomic.Value(bool)) !ExecResult {
        const body = try std.json.Stringify.valueAlloc(a, .{ .shell = args.shell, .argv = args.argv, .cwd = args.cwd, .timeout = if (args.timeout > 0) args.timeout else null, .stdin = args.stdin }, .{ .emit_null_optional_fields = false });
        const uri = try std.Uri.parse(try std.fmt.allocPrint(a, "{s}/exec", .{c.base}));
        var hs: [2]std.http.Header = .{ c.headers()[0], .{ .name = "content-type", .value = "application/json" } };
        var req = try c.http.request(.POST, uri, .{ .extra_headers = &hs, .redirect_behavior = .unhandled, .keep_alive = false });
        defer req.deinit();
        try req.sendBodyComplete(@constCast(body));
        var head_buf: [8 * 1024]u8 = undefined;
        var resp = try req.receiveHead(&head_buf);
        const status: u16 = @intFromEnum(resp.head.status);
        const tbuf = try a.alloc(u8, 256 * 1024);
        const r = resp.reader(tbuf);
        if (status != 200) {
            const err_body = r.allocRemaining(a, .limited(4096)) catch "";
            return c.fail(status, err_body);
        }
        var out: std.ArrayList(u8) = .empty;
        var res: ExecResult = .{ .output = "" };
        const dec = std.base64.standard.Decoder;
        const Frame = struct { o: ?[]const u8 = null, e: ?[]const u8 = null, exit: ?i64 = null, timed_out: bool = false };
        // (each frame's memory goes with it: the output may be of any size)
        var frames: std.heap.ArenaAllocator = .init(a);
        defer frames.deinit();
        while (true) {
            if (cancelled.load(.monotonic)) return error.Cancelled;
            const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            _ = frames.reset(.retain_capacity);
            const fa = frames.allocator();
            const f = std.json.parseFromSliceLeaky(Frame, fa, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            const chunk = f.o orelse f.e;
            if (chunk) |b64| {
                const n = dec.calcSizeForSlice(b64) catch continue;
                const raw = try fa.alloc(u8, n);
                dec.decode(raw, b64) catch continue;
                if (args.output) |o| {
                    o.write(o.ctx, raw);
                } else {
                    const room = max -| out.items.len;
                    try out.appendSlice(a, raw[0..@min(room, raw.len)]);
                    res.dropped += raw.len - @min(room, raw.len);
                }
            }
            if (f.exit) |code| {
                res.exit = code;
                res.timed_out = f.timed_out;
            }
        }
        res.output = out.items;
        return res;
    }

    /// Starts a process that keeps running (fts.exe --allow-exec): its id.
    /// `env`: name, value pairs added to the server's environment; `idle_s`:
    /// it is killed when unused that long.
    pub fn procStart(c: *Client, a: Allocator, argv: []const []const u8, cwd: []const u8, env: []const [2][]const u8, idle_s: u32) ![]const u8 {
        var env_obj: std.json.ArrayHashMap([]const u8) = .{};
        for (env) |kv| try env_obj.map.put(a, kv[0], kv[1]);
        const body = try std.json.Stringify.valueAlloc(a, .{ .argv = argv, .cwd = cwd, .env = env_obj, .idle = idle_s }, .{});
        var out: std.Io.Writer.Allocating = .init(a);
        _ = try c.call(.POST, try std.fmt.allocPrint(a, "{s}/proc", .{c.base}), body, &.{.{ .name = "content-type", .value = "application/json" }}, &out);
        const R = struct { id: []const u8 = "" };
        const r = std.json.parseFromSliceLeaky(R, a, out.written(), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return c.fail(500, "no id in the answer");
        if (r.id.len == 0) return c.fail(500, "no id in the answer");
        return r.id;
    }

    pub const ProcIo = struct {
        /// Its output (stdout and stderr), at most `max` bytes.
        output: []const u8,
        dropped: u64 = 0,
        /// The line that started with `until` (without its line break)...
        until: ?[]const u8 = null,
        /// ...or the process ended: its exit code (it is gone).
        exit: ?i64 = null,
    };

    /// Writes `input` to the process's stdin, then reads its output up to a
    /// line that starts with `until`, or its end. With `output`, the output goes
    /// there, whatever its size.
    pub fn procIo(c: *Client, a: Allocator, id: []const u8, input: []const u8, until: []const u8, max: usize, output: ?Output) !ProcIo {
        var q: std.ArrayList(u8) = .empty;
        try q.print(a, "{s}/proc/{s}/io?until=", .{ c.base, id });
        try encode(a, &q, until, false);
        const uri = try std.Uri.parse(q.items);
        var req = try c.http.request(.POST, uri, .{ .extra_headers = &c.headers(), .redirect_behavior = .unhandled, .keep_alive = false });
        defer req.deinit();
        try req.sendBodyComplete(@constCast(input));
        var head_buf: [8 * 1024]u8 = undefined;
        var resp = try req.receiveHead(&head_buf);
        const status: u16 = @intFromEnum(resp.head.status);
        const tbuf = try a.alloc(u8, 256 * 1024);
        const r = resp.reader(tbuf);
        if (status != 200) {
            const err_body = r.allocRemaining(a, .limited(4096)) catch "";
            return c.fail(status, err_body);
        }
        var out: std.ArrayList(u8) = .empty;
        var res: ProcIo = .{ .output = "" };
        const dec = std.base64.standard.Decoder;
        const Frame = struct { o: ?[]const u8 = null, until: ?[]const u8 = null, exit: ?i64 = null };
        var frames: std.heap.ArenaAllocator = .init(a);
        defer frames.deinit();
        while (true) {
            const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            _ = frames.reset(.retain_capacity);
            const fa = frames.allocator();
            const f = std.json.parseFromSliceLeaky(Frame, fa, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (f.o) |b64| {
                const n = dec.calcSizeForSlice(b64) catch continue;
                const raw = try fa.alloc(u8, n);
                dec.decode(raw, b64) catch continue;
                if (output) |o| {
                    o.write(o.ctx, raw);
                } else {
                    const room = max -| out.items.len;
                    try out.appendSlice(a, raw[0..@min(room, raw.len)]);
                    res.dropped += raw.len - @min(room, raw.len);
                }
            }
            if (f.until) |u| res.until = try a.dupe(u8, u);
            if (f.exit) |code| res.exit = code;
        }
        res.output = out.items;
        if (res.until == null and res.exit == null) return error.ConnectionResetByPeer;
        return res;
    }

    /// Bytes to the process's stdin (while an procIo waits, say).
    pub fn procWrite(c: *Client, id: []const u8, data: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        _ = try c.call(.POST, try std.fmt.allocPrint(arena.allocator(), "{s}/proc/{s}/write", .{ c.base, id }), data, &.{}, null);
    }

    /// Kills the process and what it started.
    pub fn procKill(c: *Client, id: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        _ = try c.call(.DELETE, try std.fmt.allocPrint(arena.allocator(), "{s}/proc/{s}", .{ c.base, id }), null, &.{}, null);
    }

    pub const Match = struct { path: []const u8, line: u64, text: []const u8 };

    /// The lines that contain `text` (literal) under `dir`, at most `max`.
    pub fn grep(c: *Client, a: Allocator, dir: []const u8, text: []const u8, max: usize) ![]Match {
        var q: std.ArrayList(u8) = .empty;
        try q.appendSlice(a, "q=");
        try encode(a, &q, text, false);
        try q.print(a, "&max={d}", .{max});
        var out: std.Io.Writer.Allocating = .init(a);
        _ = try c.call(.GET, try c.url(a, "/grep", dir, q.items), null, &.{}, &out);
        var matches: std.ArrayList(Match) = .empty;
        var it = std.mem.splitScalar(u8, out.written(), '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const m = std.json.parseFromSliceLeaky(Match, a, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (m.path.len > 0) try matches.append(a, m);
        }
        return matches.items;
    }

    /// The SHA-256 (hex) of a file on the server.
    pub fn hash(c: *Client, a: Allocator, path: []const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        _ = try c.call(.GET, try c.url(a, "/hash", path, ""), null, &.{}, &out);
        const H = struct { sha256: []const u8 = "" };
        const h = std.json.parseFromSliceLeaky(H, a, out.written(), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "";
        return h.sha256;
    }

    /// The remote file into `local_path` (written as "<local>.part", renamed
    /// when complete).
    pub fn download(c: *Client, path: []const u8, local_path: []const u8, prog: *Progress) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const io = c.io;
        const uri = try std.Uri.parse(try c.url(a, "/files", path, ""));
        var req = try c.http.request(.GET, uri, .{ .extra_headers = &c.headers(), .redirect_behavior = .unhandled });
        defer req.deinit();
        try req.sendBodiless();
        var head_buf: [8 * 1024]u8 = undefined;
        var resp = try req.receiveHead(&head_buf);
        const status: u16 = @intFromEnum(resp.head.status);
        var tbuf: [64 * 1024]u8 = undefined;
        const r = resp.reader(&tbuf);
        if (status != 200) {
            const body = r.allocRemaining(a, .limited(4096)) catch "";
            return c.fail(status, body);
        }
        prog.total.store(resp.head.content_length orelse 0, .monotonic);
        const part = try std.fmt.allocPrint(a, "{s}.part", .{local_path});
        if (std.fs.path.dirname(local_path)) |d| Io.Dir.cwd().createDirPath(io, d) catch {};
        const f = try Io.Dir.cwd().createFile(io, part, .{});
        var keep = false;
        defer if (!keep) Io.Dir.cwd().deleteFile(io, part) catch {};
        {
            defer f.close(io);
            const buf = try a.alloc(u8, 256 * 1024);
            var off: u64 = 0;
            while (true) {
                if (prog.isCancelled()) return error.Cancelled;
                const n = try r.readSliceShort(buf);
                if (n == 0) break;
                try f.writePositionalAll(io, buf[0..n], off);
                off += n;
                prog.done.store(off, .monotonic);
            }
        }
        try Io.Dir.rename(Io.Dir.cwd(), part, Io.Dir.cwd(), local_path, io);
        keep = true;
    }

    /// The local file to `path` on the server: whole when small, else in
    /// ranges then a commit (the server keeps "<path>.part" until then).
    pub fn upload(c: *Client, local_path: []const u8, path: []const u8, prog: *Progress) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const io = c.io;
        const f = try Io.Dir.cwd().openFile(io, local_path, .{});
        defer f.close(io);
        const size = (try f.stat(io)).size;
        prog.total.store(size, .monotonic);
        const u = try c.url(a, "/files", path, "");
        const buf = try a.alloc(u8, 256 * 1024);
        if (size <= chunk_size) return c.putRange(u, f, 0, size, size, false, buf, prog);
        var start: u64 = 0;
        while (start < size) : (start += chunk_size) {
            const len = @min(chunk_size, size - start);
            try c.putRange(u, f, start, len, size, true, buf, prog);
        }
        const cu = try std.fmt.allocPrint(a, "{s}?size={d}", .{ try c.url(a, "/commit", path, ""), size });
        _ = try c.call(.POST, cu, null, &.{}, null);
    }

    /// PUT of `len` bytes of `f` from `start` (a range of a larger upload with
    /// `ranged`).
    fn putRange(c: *Client, u: []const u8, f: Io.File, start: u64, len: u64, total: u64, ranged: bool, buf: []u8, prog: *Progress) !void {
        const io = c.io;
        var range_buf: [96]u8 = undefined;
        const range = std.fmt.bufPrint(&range_buf, "bytes {d}-{d}/{d}", .{ start, start + len -| 1, total }) catch unreachable;
        var hs: [2]std.http.Header = .{ c.headers()[0], .{ .name = "content-range", .value = range } };
        const uri = try std.Uri.parse(u);
        var req = try c.http.request(.PUT, uri, .{ .extra_headers = if (ranged) hs[0..2] else hs[0..1], .redirect_behavior = .unhandled });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = len };
        var send_buf: [64 * 1024]u8 = undefined;
        var bw = try req.sendBodyUnflushed(&send_buf);
        var off = start;
        const end = start + len;
        while (off < end) {
            if (prog.isCancelled()) return error.Cancelled;
            const want: usize = @intCast(@min(buf.len, end - off));
            const n = try f.readPositional(io, &.{buf[0..want]}, off);
            if (n == 0) return error.EndOfStream;
            try bw.writer.writeAll(buf[0..n]);
            off += n;
            prog.done.store(off, .monotonic);
        }
        try bw.end();
        try req.connection.?.flush();
        var head_buf: [8 * 1024]u8 = undefined;
        var resp = try req.receiveHead(&head_buf);
        const status: u16 = @intFromEnum(resp.head.status);
        if (status >= 300) {
            var tbuf: [4096]u8 = undefined;
            const body = resp.reader(&tbuf).allocRemaining(c.gpa, .limited(4096)) catch "";
            defer if (body.len > 0) c.gpa.free(body);
            return c.fail(status, body);
        }
    }
};

/// Percent-encodes `s` (unreserved characters as they are; '/' too when
/// `keep_slash`).
fn encode(a: Allocator, out: *std.ArrayList(u8), s: []const u8, keep_slash: bool) !void {
    for (s) |ch| {
        const plain = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~' or (keep_slash and ch == '/');
        if (plain) try out.append(a, ch) else try out.print(a, "%{X:0>2}", .{ch});
    }
}

// ---------------------------------------------------------------------------
//  Tests: against fts on a free port, serving a temporary folder
// ---------------------------------------------------------------------------

const fts = @import("fts.zig");

test "the client: list, read, write, mkdir, move, delete, upload and download (ranges), errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // (the process's: the archive tools are found on its PATH)
    var environ = try std.testing.environ.createMap(gpa);
    defer environ.deinit();
    var server: fts.Server = .{
        .io = io,
        .gpa = std.heap.smp_allocator,
        .config = .{ .token = "t0k" },
        .root = tmp.dir,
        .environ = &environ,
        .last_activity = .init(0),
    };
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    // (cancelled before the listener closes: an accept cut off otherwise panics)
    var accept = try io.concurrent(fts.acceptLoop, .{ &server, &listener });
    defer accept.cancel(io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c: Client = try .init(gpa, io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port}), "t0k");
    defer c.deinit();

    try c.write("docs/a b.txt", "hello");
    try std.testing.expectEqualStrings("hello", try c.read(a, "docs/a b.txt", 100));
    try c.mkdir("empty/sub");
    const top = try c.list(a, "", false);
    var names: std.ArrayList(u8) = .empty;
    for (top) |e| try names.print(a, "{s}{s} ", .{ e.path, if (e.is_dir) "/" else "" });
    try std.testing.expect(std.mem.indexOf(u8, names.items, "docs/") != null and std.mem.indexOf(u8, names.items, "empty/") != null);
    const docs = try c.list(a, "docs", false);
    // recursive: docs, docs/a b.txt, empty, empty/sub
    try std.testing.expectEqual(@as(usize, 4), (try c.list(a, "", true)).len);
    try std.testing.expectEqual(@as(usize, 1), docs.len);
    try std.testing.expectEqualStrings("a b.txt", docs[0].path);
    try std.testing.expectEqual(@as(u64, 5), docs[0].size);

    // an editor's save: refused once the file changed on the server
    const opened = try c.readFile(a, "docs/a b.txt", 1000);
    try std.testing.expectEqualStrings("hello", opened.data);
    try std.testing.expect(opened.mtime.len > 0);
    const saved = try c.writeFile(a, "docs/a b.txt", "hello, edited", .{ .content = opened.data });
    try std.testing.expect(saved.len > 0);
    try std.testing.expectError(error.Http, c.writeFile(a, "docs/a b.txt", "stale", .{ .content = opened.data }));
    try std.testing.expectEqual(@as(u16, 412), c.status);
    try std.testing.expectEqualStrings("the file changed on the server", c.message());
    _ = try c.writeFile(a, "docs/a b.txt", "hello", .{ .content = "hello, edited" });
    try std.testing.expectError(error.Http, c.writeFile(a, "docs/a b.txt", "x", .absent));
    _ = try c.writeFile(a, "docs/new.txt", "fresh", .absent);
    try std.testing.expectEqual(@as(u64, 5), (try c.stat(a, "docs/new.txt")).?.size);
    try std.testing.expect(try c.stat(a, "docs/missing.txt") == null);
    try c.delete("docs/new.txt", false);

    // rename; the target exists: refused
    try c.move("docs/a b.txt", "docs/renamed.txt", false);
    try c.write("docs/other.txt", "x");
    try std.testing.expectError(error.Http, c.move("docs/renamed.txt", "docs/other.txt", false));
    try std.testing.expectEqual(@as(u16, 409), c.status);
    try std.testing.expectError(error.Http, c.read(a, "docs/missing.txt", 100));
    try std.testing.expectEqual(@as(u16, 404), c.status);
    try std.testing.expectEqualStrings("not found", c.message());

    // a file of 2.5 ranges: uploaded in ranges, then committed; back the same
    const big_len: usize = @intCast(chunk_size * 2 + chunk_size / 2);
    const big = try gpa.alloc(u8, big_len);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 13));
    try tmp.dir.writeFile(io, .{ .sub_path = "local_big.bin", .data = big });
    const local = try tmp.dir.realPathFileAlloc(io, "local_big.bin", a);
    var up: Progress = .{};
    try c.upload(local, "in/big.bin", &up);
    try std.testing.expectEqual(@as(u64, big_len), up.done.load(.monotonic));
    const back = try std.fs.path.join(a, &.{ std.fs.path.dirname(local).?, "back", "big.bin" });
    var down: Progress = .{};
    try c.download("in/big.bin", back, &down);
    const got = try tmp.dir.readFileAlloc(io, "back/big.bin", gpa, .limited(big_len + 1));
    defer gpa.free(got);
    try std.testing.expect(std.mem.eql(u8, big, got));
    try std.testing.expectEqual(@as(u64, big_len), down.total.load(.monotonic));

    // a cancelled download leaves nothing
    var stop: Progress = .{};
    stop.cancelled.store(true, .monotonic);
    try std.testing.expectError(error.Cancelled, c.download("in/big.bin", back, &stop));

    try c.delete("in", true);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "in/big.bin", .{}));

    // commands: only with allow_exec
    var never: std.atomic.Value(bool) = .init(false);
    try std.testing.expectError(error.Http, c.exec(a, .{ .shell = "echo hi" }, 1000, &never));
    try std.testing.expectEqual(@as(u16, 403), c.status);
    server.config.allow_exec = true;
    const echo = try c.exec(a, .{ .shell = "echo hello from fts", .cwd = "docs" }, 1000, &never);
    try std.testing.expectEqual(@as(i64, 0), echo.exit);
    try std.testing.expect(std.mem.indexOf(u8, echo.output, "hello from fts") != null);
    const failing = try c.exec(a, .{ .shell = "exit 3" }, 1000, &never);
    try std.testing.expectEqual(@as(i64, 3), failing.exit);
    // a big output: cut at max, the rest counted
    const cut = try c.exec(a, .{ .shell = "echo 0123456789012345678901234567890123456789" }, 10, &never);
    try std.testing.expectEqual(@as(usize, 10), cut.output.len);
    try std.testing.expect(cut.dropped > 0);
    // grep and hash
    const found = try c.grep(a, "", "hello", 10);
    try std.testing.expect(found.len >= 1);
    try std.testing.expectEqual(@as(usize, 64), (try c.hash(a, "docs/renamed.txt")).len);

    // a process that keeps running: a Python that counts the lines it got
    const counter =
        \\import sys, os
        \\n = 0
        \\print("ready in", os.path.basename(os.getcwd()), os.environ.get("FTS_TEST", "?"), flush=True)
        \\print("END 0", flush=True)
        \\for line in sys.stdin:
        \\    line = line.strip()
        \\    if line == "quit":
        \\        sys.exit(5)
        \\    n += 1
        \\    print("line %d: %s" % (n, line))
        \\    print("partial", end="", flush=True)
        \\    print(" and the rest\nEND %d" % n, flush=True)
    ;
    const py: []const u8 = if (@import("builtin").os.tag == .windows) "python" else "python3";
    if (c.procStart(a, &.{ py, "-u", "-c", counter }, "docs", &.{.{ "FTS_TEST", "yes" }}, 60)) |id| {
        const hello = try c.procIo(a, id, "", "END ", 1000, null);
        try std.testing.expectEqualStrings("END 0", hello.until.?);
        try std.testing.expect(std.mem.indexOf(u8, hello.output, "ready in docs yes") != null);
        const one = try c.procIo(a, id, "first\n", "END ", 1000, null);
        try std.testing.expectEqualStrings("END 1", one.until.?);
        try std.testing.expect(std.mem.indexOf(u8, one.output, "line 1: first") != null);
        try std.testing.expect(std.mem.indexOf(u8, one.output, "partial and the rest") != null);
        try std.testing.expect(std.mem.indexOf(u8, one.output, "END") == null);
        // kept: the count goes on; a write then an io with no input
        try c.procWrite(id, "second\n");
        const two = try c.procIo(a, id, "", "END ", 1000, null);
        try std.testing.expectEqualStrings("END 2", two.until.?);
        // its end: the exit code, then it is gone
        const end = try c.procIo(a, id, "quit\n", "END ", 1000, null);
        try std.testing.expectEqual(@as(?i64, 5), end.exit);
        try std.testing.expectError(error.Http, c.procIo(a, id, "", "END ", 1000, null));
        try std.testing.expectEqual(@as(u16, 404), c.status);
        // killed
        const id2 = try c.procStart(a, &.{ py, "-u", "-c", counter }, "", &.{}, 60);
        _ = try c.procIo(a, id2, "", "END ", 1000, null);
        try c.procKill(id2);
        try std.testing.expectError(error.Http, c.procWrite(id2, "x\n"));
        try std.testing.expectEqual(@as(u16, 404), c.status);
    } else |err| {
        // (no Python here)
        try std.testing.expectEqual(error.Http, err);
        try std.testing.expect(std.mem.indexOf(u8, c.message(), "spawn failed") != null);
    }
    server.config.allow_exec = false;
    try std.testing.expectError(error.Http, c.procStart(a, &.{"x"}, "", &.{}, 60));
    try std.testing.expectEqual(@as(u16, 403), c.status);

    // archives: tar.gz always (tar is everywhere); zip and 7z where a tool is
    try c.write("pkg/src/a.txt", "alpha");
    try c.write("pkg/src/sub/b.txt", "beta");
    try c.write("pkg/notes.md", "notes");
    for ([_][]const u8{ "tar.gz", "zip", "7z" }) |fmt| {
        const dest = try std.fmt.allocPrint(a, "out/pkg.{s}", .{fmt});
        c.archive(&.{ "pkg/src", "pkg/notes.md" }, dest, fmt) catch |err| {
            // (no tool for it on this machine: said so)
            if (err == error.Http and std.mem.indexOf(u8, c.message(), "no ") != null and !std.mem.eql(u8, fmt, "tar.gz")) continue;
            std.debug.print("{s}: {s}\n", .{ fmt, c.message() });
            return err;
        };
        const into = try std.fmt.allocPrint(a, "out/x_{s}", .{fmt});
        c.extract(dest, into) catch |err| {
            std.debug.print("{s} extract: {s}\n", .{ fmt, c.message() });
            return err;
        };
        const got_b = try c.read(a, try std.fmt.allocPrint(a, "{s}/src/sub/b.txt", .{into}), 100);
        try std.testing.expectEqualStrings("beta", got_b);
        try std.testing.expectEqualStrings("notes", try c.read(a, try std.fmt.allocPrint(a, "{s}/notes.md", .{into}), 100));
        // the folder exists now: refused
        try std.testing.expectError(error.Http, c.extract(dest, into));
        try std.testing.expectEqual(@as(u16, 409), c.status);
    }
    // items of two folders: refused
    try std.testing.expectError(error.Http, c.archive(&.{ "pkg/src", "docs/other.txt" }, "out/mixed.zip", ""));
    // an archive with an entry that climbs out: refused, nothing written
    {
        var tar: [3 * 512]u8 = @splat(0);
        const name = "../evil.txt";
        @memcpy(tar[0..name.len], name);
        @memcpy(tar[100..108], "0000644\x00");
        @memcpy(tar[108..116], "0000000\x00");
        @memcpy(tar[116..124], "0000000\x00");
        @memcpy(tar[124..136], "00000000004\x00");
        @memcpy(tar[136..148], "00000000000\x00");
        tar[156] = '0';
        @memcpy(tar[257..263], "ustar\x00");
        @memcpy(tar[263..265], "00");
        @memset(tar[148..156], ' ');
        var sum: u32 = 0;
        for (tar[0..512]) |b| sum += b;
        _ = std.fmt.bufPrint(tar[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
        @memcpy(tar[512..516], "evil");
        try c.write("bad.tar", &tar);
        if (c.extract("bad.tar", "bad")) {
            // (busybox's tar lists and extracts it as "evil.txt": inside)
            _ = try tmp.dir.statFile(io, "bad/evil.txt", .{});
        } else |err| {
            try std.testing.expectEqual(error.Http, err);
            try std.testing.expectEqual(@as(u16, 400), c.status);
            try std.testing.expect(std.mem.indexOf(u8, c.message(), "outside") != null);
            // (the folder made for it is gone)
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bad", .{}));
        }
        // either way: nothing outside the folder it was extracted into
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "evil.txt", .{}));
    }
}
