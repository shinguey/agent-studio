//! The Files panel's work, away from the UI thread: a workspace's folder
//! through fts (the agent server's "/fs/<workspace>/...", or, in-process, a
//! server of our own on 127.0.0.1), or an ssh or fts host's files (the agent
//! server's "/fs/@host/<name>/...": it keeps their secrets). Jobs run on
//! threads of their own; the UI collects what ended with `poll` and reads
//! transfers' progress.

const std = @import("std");
const heap = @import("heap");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fts = @import("fts");
const Client = fts.client.Client;
pub const Entry = fts.client.Entry;
pub const Progress = fts.client.Progress;

var gpa: Allocator = heap.gpa;
var io: Io = undefined;
/// "http://host:port/fs" (a workspace's id follows), and the token.
var base: []const u8 = "";
var token: []const u8 = "";
var ready = false;
/// The hosts' files are there (an agent server; not in-process).
pub var hosts_available = false;

// A host's place: an id from host_bit up, one per name for the app's life
// (jobs, the tree and editor tabs keep ids, as for workspaces).
const host_bit: u32 = 0x8000_0000;
var hosts_lock: Io.Mutex = .init;
var host_names: std.ArrayList([]const u8) = .empty;

/// The place of a host's files (the same id each time for a name).
pub fn hostPlace(name: []const u8) u32 {
    hosts_lock.lockUncancelable(io);
    defer hosts_lock.unlock(io);
    for (host_names.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) return host_bit | @as(u32, @intCast(i));
    host_names.append(gpa, gpa.dupe(u8, name) catch return 0) catch return 0;
    return host_bit | @as(u32, @intCast(host_names.items.len - 1));
}

pub fn isHostPlace(place: u32) bool {
    return place & host_bit != 0;
}

/// A host place's name ("" for a workspace's).
pub fn hostOf(place: u32) []const u8 {
    if (!isHostPlace(place)) return "";
    hosts_lock.lockUncancelable(io);
    defer hosts_lock.unlock(io);
    const i = place & ~host_bit;
    return if (i < host_names.items.len) host_names.items[i] else "";
}

/// Where a place's routes start (after "/fs").
fn placeBase(a: Allocator, place: u32) ![]const u8 {
    if (!isHostPlace(place)) return std.fmt.allocPrint(a, "{s}/{d}", .{ base, place });
    var enc: std.ArrayList(u8) = .empty;
    for (hostOf(place)) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_') try enc.append(a, ch) else try enc.print(a, "%{X:0>2}", .{ch});
    }
    return std.fmt.allocPrint(a, "{s}/@host/{s}", .{ base, enc.items });
}

// in-process: our own server, the workspaces' folders (set by the UI)
var local_server: fts.Server = undefined;
var local_listener: Io.net.Server = undefined;
var roots_lock: Io.Mutex = .init;
var roots: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;

/// `server`: "inproc", or the agent server's ws:// URL.
pub fn init(io_: Io, server: []const u8, token_: []const u8, environ: *std.process.Environ.Map) void {
    io = io_;
    if (std.mem.eql(u8, server, "inproc")) {
        // a random token: only this app knows it
        var raw: [16]u8 = undefined;
        io.random(&raw);
        token = std.fmt.allocPrint(gpa, "{x}", .{&raw}) catch return;
        local_server = .{
            .io = io,
            .gpa = gpa,
            .config = .{ .token = token, .allow_shutdown = false },
            .root = Io.Dir.cwd(),
            .resolver = .{ .ctx = undefined, .resolve = resolveLocal },
            .environ = environ,
            .last_activity = .init(0),
        };
        const addr = Io.net.IpAddress.parse("127.0.0.1", 0) catch return;
        local_listener = addr.listen(io, .{ .reuse_address = true }) catch |err| {
            std.log.err("files: no local server: {t}", .{err});
            return;
        };
        const t = std.Thread.spawn(.{}, fts.acceptLoop, .{ &local_server, &local_listener }) catch return;
        t.detach();
        base = std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/fs", .{local_listener.socket.address.getPort()}) catch return;
    } else {
        // ws://host:port/ws -> http://host:port/fs
        const scheme_end = std.mem.indexOf(u8, server, "://") orelse return;
        const scheme = if (std.mem.startsWith(u8, server, "wss")) "https" else "http";
        const rest = server[scheme_end + 3 ..];
        const host = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
        base = std.fmt.allocPrint(gpa, "{s}://{s}/fs", .{ scheme, host }) catch return;
        token = gpa.dupe(u8, token_) catch return;
        hosts_available = true;
    }
    ready = true;
}

/// In-process: the folders of the workspaces (the UI keeps them up to date).
pub fn setRoot(id: u32, root: []const u8) void {
    roots_lock.lockUncancelable(io);
    defer roots_lock.unlock(io);
    if (roots.get(id)) |old| {
        if (std.mem.eql(u8, old, root)) return;
        gpa.free(old);
    }
    roots.put(gpa, id, gpa.dupe(u8, root) catch return) catch {};
}

fn resolveLocal(_: *anyopaque, io_: Io, path: []const u8) ?fts.Resolved {
    const prefix = "/fs/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const id = std.fmt.parseInt(u32, rest[0..slash], 10) catch return null;
    var buf: [4096]u8 = undefined;
    const root = blk: {
        roots_lock.lockUncancelable(io_);
        defer roots_lock.unlock(io_);
        const r = roots.get(id) orelse return null;
        if (r.len == 0 or r.len > buf.len) return null;
        @memcpy(buf[0..r.len], r);
        break :blk buf[0..r.len];
    };
    const dir = Io.Dir.cwd().openDir(io_, root, .{ .iterate = true }) catch return null;
    return .{ .root = dir, .path = rest[slash..] };
}

// ---------------------------------------------------------------------------
//  Jobs
// ---------------------------------------------------------------------------

pub const Kind = enum { list, mkdir, delete, move, upload, download, read, write, stat, archive, extract };

pub const Job = struct {
    id: u32 = 0,
    kind: Kind,
    workspace: u32,
    /// The remote path (list: the folder; move: from).
    path: []const u8,
    /// move: to; upload: the local file; download: where it goes.
    other: []const u8 = "",
    /// delete: a folder and what it holds; list: the sub folders' entries too.
    recursive: bool = false,
    /// download: the UI opens the file once it is there.
    open_after: bool = false,
    /// read: what came (at most `max`); write: what goes.
    data: []const u8 = "",
    max: usize = 8 << 20,
    /// read, write, stat: the file's mtime now.
    mtime: []const u8 = "",
    /// write: written only if the server still has this content (what was
    /// read or saved last), unless `force`.
    base: []const u8 = "",
    force: bool = false,
    /// stat: its size; false: it is not there.
    size: u64 = 0,
    exists: bool = true,
    /// write refused because the file changed on the server (412).
    conflict: bool = false,
    /// The editor tab it is for (the UI's).
    tag: u32 = 0,
    /// Transfers: read by the UI while it runs.
    progress: Progress = .{},
    // the outcome (`done` set last)
    done: std.atomic.Value(bool) = .init(false),
    failed: bool = false,
    /// What went wrong ("not found", "the target exists").
    message: []const u8 = "",
    entries: []Entry = &.{},
    arena: std.heap.ArenaAllocator = undefined,
};

var jobs_lock: Io.Mutex = .init;
var jobs: std.ArrayList(*Job) = .empty;
var next_id: u32 = 1;

/// Starts a job (its strings are copied). null: not available (no server).
pub fn submit(j: Job) ?*Job {
    if (!ready) return null;
    const job = gpa.create(Job) catch return null;
    job.* = j;
    job.arena = .init(gpa);
    const a = job.arena.allocator();
    job.path = a.dupe(u8, j.path) catch return null;
    job.other = a.dupe(u8, j.other) catch return null;
    job.data = a.dupe(u8, j.data) catch return null;
    job.mtime = a.dupe(u8, j.mtime) catch return null;
    job.base = a.dupe(u8, j.base) catch return null;
    jobs_lock.lockUncancelable(io);
    job.id = next_id;
    next_id += 1;
    jobs.append(gpa, job) catch {
        jobs_lock.unlock(io);
        return null;
    };
    jobs_lock.unlock(io);
    const t = std.Thread.spawn(.{}, run, .{job}) catch {
        job.failed = true;
        job.message = "could not start";
        job.done.store(true, .release);
        return job;
    };
    t.detach();
    return job;
}

/// The jobs that ended since the last call (the caller frees them with `free`).
pub fn poll(out: *std.ArrayList(*Job), a: Allocator) void {
    jobs_lock.lockUncancelable(io);
    defer jobs_lock.unlock(io);
    var i: usize = 0;
    while (i < jobs.items.len) {
        const j = jobs.items[i];
        if (j.done.load(.acquire)) {
            out.append(a, j) catch return;
            _ = jobs.swapRemove(i);
        } else i += 1;
    }
}

/// The transfers still running (for their progress rows).
pub fn running(out: *std.ArrayList(*Job), a: Allocator) void {
    jobs_lock.lockUncancelable(io);
    defer jobs_lock.unlock(io);
    for (jobs.items) |j| {
        if ((j.kind == .upload or j.kind == .download) and !j.done.load(.acquire)) out.append(a, j) catch return;
    }
}

pub fn free(j: *Job) void {
    j.arena.deinit();
    gpa.destroy(j);
}

fn run(job: *Job) void {
    const a = job.arena.allocator();
    const ws_base = placeBase(a, job.workspace) catch return finish(job, "out of memory");
    var c = Client.init(gpa, io, ws_base, token) catch return finish(job, "out of memory");
    defer c.deinit();
    const result = switch (job.kind) {
        .list => if (c.list(a, job.path, job.recursive)) |e| blk: {
            job.entries = e;
            break :blk {};
        } else |err| err,
        .mkdir => c.mkdir(job.path),
        .delete => c.delete(job.path, job.recursive),
        .move => c.move(job.path, job.other, false),
        .upload => c.upload(job.other, job.path, &job.progress),
        .download => c.download(job.path, job.other, &job.progress),
        .read => if (c.readFile(a, job.path, job.max)) |rd| blk: {
            job.data = rd.data;
            job.mtime = rd.mtime;
            break :blk {};
        } else |err| err,
        .write => if (c.writeFile(a, job.path, job.data, if (job.force) .any else .{ .content = job.base })) |m| blk: {
            job.mtime = m;
            break :blk {};
        } else |err| blk: {
            if (err == error.Http and c.status == 412) job.conflict = true;
            break :blk err;
        },
        // path: the archive; other: its format; data: the items, one a line
        .archive => blk: {
            var items: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, job.data, '\n');
            while (it.next()) |p| if (p.len > 0) items.append(a, p) catch {};
            break :blk c.archive(items.items, job.path, job.other);
        },
        // path: the archive; other: the new folder
        .extract => c.extract(job.path, job.other),
        .stat => if (c.stat(a, job.path)) |st| blk: {
            if (st) |x| {
                job.size = x.size;
                job.mtime = x.mtime;
            } else job.exists = false;
            break :blk {};
        } else |err| err,
    };
    result catch |err| {
        const text = switch (err) {
            error.Http => a.dupe(u8, c.message()) catch "failed",
            error.Cancelled => "cancelled",
            error.ConnectionRefused => "the server does not answer",
            error.FileTooBig => "too large to open here",
            else => std.fmt.allocPrint(a, "{t}", .{err}) catch "failed",
        };
        return finish(job, text);
    };
    finish(job, "");
}

fn finish(job: *Job, message: []const u8) void {
    job.failed = message.len > 0;
    job.message = message;
    job.done.store(true, .release);
}
