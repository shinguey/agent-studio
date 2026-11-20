//! agent_server: the agent server.
//!
//! Clients (Agent Studio, agentctl) connect with a WebSocket to /ws and
//! speak protocol.zig. The hub (hub.zig) keeps the state and the event log
//! (in the data folder, so the chats survive a restart). Each workspace's
//! agent loops and tools run in a worker process: this same program, started
//! by the hub with `--worker` (worker_main.zig), when a chat needs it.
//!
//!   agent_server [--listen 127.0.0.1:8787] [--data agent-data] [--token T] [--no-seed]
//!
//! The token can also come from AGENT_TOKEN. Without TLS: to reach the
//! server from another machine, use an SSH tunnel or a TLS proxy, and a token.
//!
//! Concurrency: one task per client reads its messages, one per worker reads
//! the worker's output. The hub, and every write to clients and workers, is
//! under one lock (single user: a slow client may slow the others down).

const std = @import("std");
const heap = @import("heap");
const builtin = @import("builtin");
const Io = std.Io;
const ws = @import("ws");
const protocol = @import("protocol");
const hostfiles = @import("hostfiles.zig");
const hub_mod = @import("hub.zig");
const worker_main = @import("worker_main.zig");
const tools = @import("tools.zig");
const llm = @import("llm.zig");
const models = @import("models.zig");
const fts = @import("fts");

const log = std.log.scoped(.agent_server);

const Server = struct {
    hub_arena: *std.heap.ArenaAllocator = undefined,
    io: Io,
    lock: Io.Mutex = .init,
    hub: *hub_mod.Hub = undefined,
    clients: std.ArrayList(*Client) = .empty,
    /// For the lists (under the lock).
    gpa: std.mem.Allocator,
    token: []const u8,
    self_exe: []const u8,
    /// The system prompt's file, for the workers (absolute; it may not exist).
    system_prompt_file: []const u8 = "",
    /// What the workers read of models.json (models.loadServer).
    models_snapshot: []const u8 = "",
    /// hooks.json, for the workers (absolute; it may not exist).
    hooks_file: []const u8 = "",
    group: Io.Group = .init,
    /// The workspaces' folders over HTTP, on this port ("/fs/<workspace>/files/...":
    /// the app's Files panel). No commands, no shutdown.
    files: fts.Server = undefined,
    /// The hosts' files (/fs/@host/<name>/...): found in the hub.
    host_files: hostfiles.Lookup = undefined,

    /// Sends what the hub has for every client. Under the lock.
    fn flushAll(srv: *Server) void {
        for (srv.clients.items) |c| flush(srv, c);
    }
};

const Client = struct {
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    conn: ws.Conn,
    sink: *hub_mod.Sink = undefined,
    dead: bool = false,
    rbuf: [64 * 1024]u8,
    wbuf: [64 * 1024]u8,
    /// Lines for it, written by its own task (`writeLoop`): a slow client
    /// does not hold the hub's lock. Under `qlock`.
    queue: std.ArrayList([]u8) = .empty,
    queued_bytes: usize = 0,
    qlock: Io.Mutex = .init,
    qcond: Io.Condition = .init,
    closing: bool = false,
};

/// A client that lets this much wait unsent is cut off (it reconnects and
/// catches up from the log).
const max_queued_bytes = 64 << 20;

/// A worker process.
const Proc = struct {
    srv: *Server,
    workspace: u32,
    child: std.process.Child,
    writer: Io.File.Writer = undefined,
    wbuf: [64 * 1024]u8 = undefined,
    /// Stopped: nothing more goes in `queue` (under the hub's lock).
    closed: bool = false,
    /// The lines on their way to its stdin. The hub never writes to the pipe
    /// itself: the worker may be writing to the hub with the pipe full, and
    /// reads its stdin only after that, while the hub reads the worker only
    /// under the lock. Holding the lock through a write stopped both for good.
    qlock: Io.Mutex = .init,
    qcond: Io.Condition = .init,
    queue: std.ArrayList([]const u8) = .empty,
    queued_bytes: usize = 0,
    warned: bool = false,
    /// Stopped for not reading (sendToWorker).
    killed: bool = false,
    closing: bool = false,
    writer_task: Io.Future(Io.Cancelable!void) = undefined,
};

/// What waits for a worker before the log says so (it keeps being queued).
const worker_queue_warn_bytes = 256 << 20;
/// Past this the worker is stopped (killed): it does not read, and the hub
/// would grow without end. Its runs go on in the next one, as after a crash.
pub var worker_queue_kill_bytes: usize = 512 << 20;

const usage =
    \\usage: agent_server [options]
    \\  --listen HOST:PORT   address to listen on (default 127.0.0.1:8787)
    \\  --data DIR           folder of the event log (default agent-data)
    \\  --token TOKEN        clients must send it (default: AGENT_TOKEN, or none)
    \\  --no-seed            a new log starts empty (no sample workspaces)
    \\  --fsync              each event goes to the disk before the server goes on
    \\                       (nothing lost on a power cut; slower)
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // started by ssh to give it a password or passphrase (tools.zig, ssh)
    if (tools.askpassMain(io, init.environ_map, args)) return;
    heap.start(io, init.environ_map);
    // the ssh tool: the client, and this program as its askpass helper
    tools.askpass_exe = std.process.executablePathAlloc(io, init.arena.allocator()) catch "";
    tools.sshFromEnv(init.arena.allocator(), io, init.environ_map);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--worker")) {
        const prompt_file = if (args.len >= 5 and std.mem.eql(u8, args[3], "--system-prompt")) args[4] else "";
        // the models the server read (its snapshot: the same list, whatever the file is now)
        if (args.len >= 7 and std.mem.eql(u8, args[5], "--models")) {
            const reg = try models.loadSnapshot(init.arena.allocator(), io, args[6]);
            models.use(reg);
            tools.more_secrets = reg.secret_vars;
            models.snapshot_path = args[6];
        }
        const hooks_file = if (args.len >= 9 and std.mem.eql(u8, args[7], "--hooks")) args[8] else "";
        return worker_main.run(io, init.environ_map, prompt_file, hooks_file);
    }

    var listen: []const u8 = "127.0.0.1:8787";
    var data: []const u8 = "agent-data";
    var token: []const u8 = init.environ_map.get("AGENT_TOKEN") orelse "";
    // (tests: a small limit for a worker that does not read)
    if (init.environ_map.get("AGENT_WORKER_QUEUE_LIMIT")) |v| worker_queue_kill_bytes = std.fmt.parseInt(usize, v, 10) catch worker_queue_kill_bytes;
    var seed = true;
    var fsync = false;
    // (measuring: a new log starts with a chat of this many prompts)
    var seed_long: u32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, a, "--listen")) {
            listen = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--data")) {
            data = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--token")) {
            token = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--no-seed")) {
            seed = false;
        } else if (std.mem.eql(u8, a, "--fsync")) {
            fsync = true;
        } else if (std.mem.eql(u8, a, "--seed-long")) {
            seed_long = std.fmt.parseInt(u32, value, 10) catch 0;
            i += 1;
        } else {
            std.debug.print("{s}", .{usage});
            return if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {} else error.BadArguments;
        }
    }

    const colon = std.mem.lastIndexOfScalar(u8, listen, ':') orelse return error.BadListenAddress;
    const port = try std.fmt.parseInt(u16, listen[colon + 1 ..], 10);
    const host = listen[0..colon];
    const addr = try Io.net.IpAddress.parse(host, port);
    const loopback = std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "::1");
    if (!loopback and token.len == 0) log.warn("listening on {s} without a token: anyone who can reach it controls the agent", .{listen});

    // One server to a data folder: two would write over each other's log. (Listening
    // does not catch it: another port, and on Windows even the same one.) The system
    // drops the lock when the process ends, however it ends.
    const data_cwd = Io.Dir.cwd();
    try data_cwd.createDirPath(io, data);
    const lock_path = try std.fs.path.join(init.arena.allocator(), &.{ data, "lock" });
    const data_lock = data_cwd.createFile(io, lock_path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
        if (err == error.WouldBlock) log.err("another agent_server is using the data folder {s}", .{data});
        return err;
    };
    defer data_lock.close(io);

    // the models: the built-in ones and those of models.json (before the log
    // is read: turns refer to them)
    const reg = try models.loadServer(init.arena.allocator(), io, data, init.environ_map);
    models.use(reg);
    tools.more_secrets = reg.secret_vars;
    if (reg.count > 0) log.info("models: {d} from {s}", .{ reg.count, reg.file });
    if (reg.errors.len > 0) log.warn("models.json, not used:\n{s}", .{reg.errors});

    var srv: Server = .{
        .io = io,
        .gpa = heap.gpa,
        .token = token,
        .self_exe = try std.process.executablePathAlloc(io, init.arena.allocator()),
        .models_snapshot = try std.fs.path.join(init.arena.allocator(), &.{ data, "models.active.json" }),
    };
    // the hub allocates only under the lock, and never frees
    var hub_arena: std.heap.ArenaAllocator = .init(heap.page);
    srv.hub_arena = &hub_arena;
    // (the hub's own ssh calls, "Test" in the SSH panel: without the keys)
    tools.child_environ = try tools.withoutSecrets(init.arena.allocator(), init.environ_map);
    @import("memory.zig").loadZone(init.arena.allocator(), io);
    srv.hub = try hub_mod.Hub.create(hub_arena.allocator(), io, .{ .ctx = &srv, .spawn = spawnWorker }, .{ .data_dir = data, .seed = seed, .fsync = fsync, .seed_long = seed_long });
    // (model_test: the hub calls a model itself)
    const providers = try init.arena.allocator().create(llm.Configs);
    providers.* = llm.Configs.fromEnv(init.environ_map);
    srv.hub.providers = providers;
    // models_reload: models.json again (the same steps as at the start)
    reload_data = data;
    reload_environ = init.environ_map;
    srv.hub.reload_models = reloadModels;
    srv.system_prompt_file = try systemPromptFile(init.arena.allocator(), io, data, init.environ_map);
    srv.hooks_file = try hooksFile(init.arena.allocator(), io, data, init.environ_map);
    srv.files = .{
        .io = io,
        .gpa = heap.gpa,
        .config = .{ .token = token, .allow_shutdown = false },
        .root = Io.Dir.cwd(),
        .resolver = .{ .ctx = &srv, .resolve = resolveFiles },
        .environ = init.environ_map,
        .last_activity = .init(0),
    };
    srv.host_files = .{ .ctx = &srv, .target = hostTarget };
    srv.files.remote = srv.host_files.remote();

    // another program on the port: on Windows the bind would share it (clients
    // would reach either), so a connection that works means it is taken
    {
        const probe_host = if (std.mem.eql(u8, host, "0.0.0.0")) "127.0.0.1" else if (std.mem.eql(u8, host, "::")) "::1" else host;
        if (Io.net.IpAddress.parse(probe_host, port)) |probe| {
            if (probe.connect(io, .{ .mode = .stream })) |s| {
                s.close(io);
                log.err("{s} is taken: another program (another agent_server?) listens there", .{listen});
                return error.AddressInUse;
            } else |_| {}
        } else |_| {}
    }
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    log.info("listening on ws://{s}/ws  (log {s}, {d} events, data '{s}'{s})", .{
        listen, srv.hub.log_id, srv.hub.log.items.len, data, if (token.len > 0) ", token required" else "",
    });

    defer srv.group.cancel(io);
    // the hub's clock: the master agent's triggers
    try srv.group.concurrent(io, ticker, .{&srv});
    while (true) {
        const stream = server.accept(io) catch |err| {
            log.warn("accept: {t}", .{err});
            continue;
        };
        srv.group.concurrent(io, serveClient, .{ &srv, stream }) catch |err| {
            log.warn("no task for the client: {t}", .{err});
            stream.close(io);
        };
    }
}

// ---------------------------------------------------------------------------
//  Workers
// ---------------------------------------------------------------------------

/// Starts `agent_server --worker` for the workspace. Under the lock.
/// The system prompt: AGENT_SYSTEM_PROMPT_FILE, else system_prompt.md in the
/// data folder; when the file is missing (or empty) the built-in prompt is
/// used. The built-in one is written beside it, as system_prompt.example.md,
/// to start from. The workers read the file at each call: edits apply to the
/// next one, without a restart.
fn systemPromptFile(a: std.mem.Allocator, io: Io, data: []const u8, environ: *const std.process.Environ.Map) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const data_abs = cwd.realPathFileAlloc(io, data, a) catch data;
    const example = try std.fs.path.join(a, &.{ data_abs, "system_prompt.example.md" });
    cwd.writeFile(io, .{ .sub_path = example, .data = @import("llm.zig").default_system_prompt }) catch |err|
        log.warn("cannot write {s}: {t}", .{ example, err });
    const path = if (environ.get("AGENT_SYSTEM_PROMPT_FILE")) |p|
        (cwd.realPathFileAlloc(io, p, a) catch p)
    else
        try std.fs.path.join(a, &.{ data_abs, "system_prompt.md" });
    if (cwd.access(io, path, .{})) |_| {
        log.info("system prompt: {s} (AGENTS.md / CLAUDE.md of each workspace folder added)", .{path});
    } else |_| {
        log.info("system prompt: built-in (write {s} to replace it; {s} holds the built-in one)", .{ path, example });
    }
    return path;
}

/// hooks.json: AGENT_HOOKS_FILE, else in the data folder (read at each event).
fn hooksFile(a: std.mem.Allocator, io: Io, data: []const u8, environ: *const std.process.Environ.Map) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const path = if (environ.get("AGENT_HOOKS_FILE")) |p|
        (cwd.realPathFileAlloc(io, p, a) catch p)
    else
        try std.fs.path.join(a, &.{ cwd.realPathFileAlloc(io, data, a) catch data, "hooks.json" });
    const example = try std.fs.path.join(a, &.{ cwd.realPathFileAlloc(io, data, a) catch data, "hooks.example.json" });
    cwd.writeFile(io, .{ .sub_path = example, .data = @import("hooks.zig").example }) catch {};
    if (cwd.access(io, path, .{})) |_| log.info("hooks: {s}", .{path}) else |_| {}
    return path;
}

fn spawnWorker(ctx: *anyopaque, workspace: u32) anyerror!hub_mod.WorkerPort {
    const srv: *Server = @ptrCast(@alignCast(ctx));
    const io = srv.io;
    var id_buf: [16]u8 = undefined;
    const id_text = try std.fmt.bufPrint(&id_buf, "{d}", .{workspace});
    const p = try srv.gpa.create(Proc);
    errdefer srv.gpa.destroy(p);
    p.* = .{
        .srv = srv,
        .workspace = workspace,
        .child = try std.process.spawn(io, .{
            .argv = &.{ srv.self_exe, "--worker", id_text, "--system-prompt", srv.system_prompt_file, "--models", srv.models_snapshot, "--hooks", srv.hooks_file },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        }),
    };
    p.writer = p.child.stdin.?.writerStreaming(io, &p.wbuf);
    p.writer_task = try io.concurrent(writeWorker, .{p});
    try srv.group.concurrent(io, readWorker, .{p});
    return .{ .ctx = p, .send = sendToWorker, .stop = stopWorker, .pid = pidOf(&p.child) };
}

var reload_data: []const u8 = "";
var reload_environ: ?*const std.process.Environ.Map = null;

/// The hub's models_reload: models.json read again (indexes kept), the
/// snapshot for the workers written again. In the hub's memory (kept).
fn reloadModels(gpa: std.mem.Allocator, io: Io) models.Registry {
    const reg = models.loadServer(gpa, io, reload_data, reload_environ.?) catch |err| return .{ .models = types_models(), .errors = std.fmt.allocPrint(gpa, "models.json: {t}\n", .{err}) catch "" };
    // (a file that cannot be read gives the built-in models only: the custom
    // ones chats refer to by index would be gone; the list before stays)
    // (nor a file that gave nothing but errors: an edit half done)
    if (reg.models.len < models.active.models.len or (reg.count == 0 and reg.errors.len > 0 and models.active.count > 0)) {
        var kept = models.active;
        kept.errors = std.fmt.allocPrint(gpa, "{s}models.json was not used: it would leave out models the chats name. The list before stays.\n", .{reg.errors}) catch reg.errors;
        return kept;
    }
    models.use(reg);
    tools.more_secrets = reg.secret_vars;
    log.info("models: read again, {d} from {s}", .{ reg.count, reg.file });
    return reg;
}

fn types_models() []const @import("protocol").types.Model {
    return @import("protocol").types.models;
}

fn pidOf(child: *std.process.Child) u32 {
    if (builtin.os.tag == .windows) return GetProcessId(child.id.?);
    return @intCast(child.id.?);
}
extern "kernel32" fn GetProcessId(process: *anyopaque) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(process: *anyopaque, code: u32) callconv(.winapi) i32;

/// Ends the process now (its reader then sees it gone: workerExited).
fn killProcess(child: *std.process.Child) void {
    if (builtin.os.tag == .windows) {
        _ = TerminateProcess(child.id.?, 137);
    } else {
        std.posix.kill(child.id.?, .KILL) catch {};
    }
}

/// Queues the line for writeWorker. Under the lock; it never waits for the worker.
fn sendToWorker(ctx: *anyopaque, line: []const u8) void {
    const p: *Proc = @ptrCast(@alignCast(ctx));
    if (p.closed) return;
    const io = p.srv.io;
    const copy = p.srv.gpa.dupe(u8, line) catch return;
    p.qlock.lockUncancelable(io);
    defer p.qlock.unlock(io);
    p.queue.append(p.srv.gpa, copy) catch {
        p.srv.gpa.free(copy);
        return;
    };
    p.queued_bytes += copy.len;
    if (p.queued_bytes > worker_queue_warn_bytes and !p.warned) {
        p.warned = true;
        log.warn("worker of workspace {d} is not reading ({d} bytes waiting)", .{ p.workspace, p.queued_bytes });
    }
    if (p.queued_bytes > worker_queue_kill_bytes and !p.killed) {
        p.killed = true;
        log.err("worker of workspace {d} has not read {d} bytes: stopped (its runs go on in a new one)", .{ p.workspace, p.queued_bytes });
        killProcess(&p.child);
        // what waits is for that worker only
        for (p.queue.items) |l| p.srv.gpa.free(l);
        p.queue.clearRetainingCapacity();
        p.queued_bytes = 0;
    }
    p.qcond.signal(io);
}

/// Its stdin closes once what is queued was written: the worker exits.
/// Under the lock.
fn stopWorker(ctx: *anyopaque) void {
    const p: *Proc = @ptrCast(@alignCast(ctx));
    if (p.closed) return;
    p.closed = true;
    const io = p.srv.io;
    p.qlock.lockUncancelable(io);
    defer p.qlock.unlock(io);
    p.closing = true;
    p.qcond.signal(io);
}

/// Writes what sendToWorker queued, outside the hub's lock, then closes stdin.
fn writeWorker(p: *Proc) Io.Cancelable!void {
    const srv = p.srv;
    const io = srv.io;
    var failed = false;
    while (true) {
        p.qlock.lockUncancelable(io);
        while (p.queue.items.len == 0 and !p.closing) p.qcond.waitUncancelable(io, &p.qlock);
        const lines = p.queue.toOwnedSlice(srv.gpa) catch &.{};
        p.queued_bytes = 0;
        const stop = p.closing and lines.len == 0;
        p.qlock.unlock(io);
        if (stop) break;
        defer {
            for (lines) |l| srv.gpa.free(l);
            srv.gpa.free(lines);
        }
        // (a worker that is gone: what is left has nowhere to go)
        if (failed) continue;
        const w = &p.writer.interface;
        for (lines) |line| {
            w.writeAll(line) catch {
                failed = true;
                break;
            };
            w.writeByte('\n') catch {
                failed = true;
                break;
            };
        }
        if (!failed) w.flush() catch {
            failed = true;
        };
    }
    if (p.child.stdin) |f| {
        f.close(io);
        p.child.stdin = null;
    }
}

/// Reads what the worker says until it exits.
fn readWorker(p: *Proc) Io.Cancelable!void {
    const srv = p.srv;
    const io = srv.io;
    const buf = heap.page.alloc(u8, 16 << 20) catch return;
    defer heap.page.free(buf);
    var reader = p.child.stdout.?.readerStreaming(io, buf);
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch break;
        try srv.lock.lock(io);
        defer srv.lock.unlock(io);
        srv.hub.fromWorker(p.workspace, std.mem.trimEnd(u8, line, "\r\n"));
        srv.flushAll();
    }
    // its output is closed: it is ending
    srv.lock.lockUncancelable(io);
    stopWorker(p);
    srv.lock.unlock(io);
    // (stdin is closed by then, and wait below closes what is left)
    p.writer_task.await(io) catch {};
    srv.lock.lockUncancelable(io);
    defer srv.lock.unlock(io);
    const term = p.child.wait(io) catch null;
    var detail_buf: [64]u8 = undefined;
    const detail = if (term) |t| (std.fmt.bufPrint(&detail_buf, "{f}", .{t}) catch "ended") else "ended";
    // nothing happens if the hub stopped it itself
    srv.hub.workerExited(p.workspace, detail);
    srv.flushAll();
}

// ---------------------------------------------------------------------------
//  Clients
// ---------------------------------------------------------------------------

/// Every second: the hub's timed work (streamed text saved in the log, the
/// master agent's triggers).
fn ticker(srv: *Server) Io.Cancelable!void {
    const io = srv.io;
    while (true) {
        try io.sleep(.fromSeconds(1), .awake);
        try srv.lock.lock(io);
        defer srv.lock.unlock(io);
        srv.hub.tick();
        srv.flushAll();
        // (the hosts' files: their ssh sessions, closed when idle)
        tools.reapSessions(io);
        if (heap.quitAsked(io)) leakExit(srv);
    }
}

/// Leak check: frees what the hub owns, says what stays, ends. The workers see
/// their input close, and do the same. Under the lock, and so nothing else runs.
fn leakExit(srv: *Server) noreturn {
    srv.hub.freeForLeakCheck();
    srv.hub_arena.deinit();
    _ = heap.finish(srv.io);
    std.process.exit(0);
}

/// A host by its name, ready to use (copied: the hub's memory may change).
fn hostTarget(ctx: *anyopaque, gpa: std.mem.Allocator, io: Io, name: []const u8) ?tools.SshTarget {
    const srv: *Server = @ptrCast(@alignCast(ctx));
    srv.lock.lockUncancelable(io);
    defer srv.lock.unlock(io);
    const host = srv.hub.sshHost(name) orelse return null;
    const t = srv.hub.sshTarget(gpa, host) catch return null;
    return tools.readyTarget(gpa, io, t) catch null;
}

/// Queues the client's outbox for its writer task. Under the lock.
fn flush(srv: *Server, c: *Client) void {
    const io = srv.io;
    const lines = srv.hub.drain(c.sink);
    if (lines.len == 0) return;
    c.qlock.lockUncancelable(io);
    defer c.qlock.unlock(io);
    if (c.dead or c.closing) return;
    for (lines) |line| {
        const copy = srv.gpa.dupe(u8, line) catch return;
        c.queue.append(srv.gpa, copy) catch return;
        c.queued_bytes += copy.len;
    }
    // (a client catching up is sent the whole log at once: that is not being slow)
    if (c.queued_bytes > max_queued_bytes and c.queued_bytes > max_queued_bytes + srv.hub.logBytes()) {
        log.warn("client {d} is too slow ({d} bytes waiting): cut off", .{ c.sink.id, c.queued_bytes });
        c.dead = true;
        c.stream.shutdown(io, .both) catch {};
    }
    c.qcond.signal(io);
}

/// The client's writer: sends what `flush` queued, outside the hub's lock.
fn writeLoop(srv: *Server, c: *Client) Io.Cancelable!void {
    const io = srv.io;
    while (true) {
        c.qlock.lockUncancelable(io);
        while (c.queue.items.len == 0 and !c.closing and !c.dead) c.qcond.waitUncancelable(io, &c.qlock);
        const lines = c.queue.toOwnedSlice(srv.gpa) catch &.{};
        c.queued_bytes = 0;
        const stop = (c.closing or c.dead) and lines.len == 0;
        c.qlock.unlock(io);
        if (stop) return;
        defer {
            for (lines) |l| srv.gpa.free(l);
            srv.gpa.free(lines);
        }
        for (lines) |line| {
            c.conn.writeText(line) catch {
                c.qlock.lockUncancelable(io);
                c.dead = true;
                c.qlock.unlock(io);
                // wakes the reading task, which cleans up
                c.stream.shutdown(io, .both) catch {};
                return;
            };
        }
    }
}

/// "GET /fs/3/files/a.txt HTTP/1.1": a request line of the files API.
fn isFilesRequest(line: []const u8) bool {
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return false;
    return std.mem.startsWith(u8, line[sp + 1 ..], files_prefix);
}

const files_prefix = "/fs/";

/// "/fs/<id>/rest": a workspace's folder, or a chat's own worktree (ids of
/// workspaces and chats do not overlap), opened, and "/rest".
fn resolveFiles(ctx: *anyopaque, io: Io, path: []const u8) ?fts.Resolved {
    const srv: *Server = @ptrCast(@alignCast(ctx));
    if (!std.mem.startsWith(u8, path, files_prefix)) return null;
    const rest = path[files_prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const id = std.fmt.parseInt(u32, rest[0..slash], 10) catch return null;
    var buf: [4096]u8 = undefined;
    const root = blk: {
        srv.lock.lockUncancelable(io);
        defer srv.lock.unlock(io);
        const folder: []const u8 = if (srv.hub.st.workspace(id)) |w| w.root else chatFolder(&srv.hub.st, id) orelse return null;
        if (folder.len == 0 or folder.len > buf.len) return null;
        @memcpy(buf[0..folder.len], folder);
        break :blk buf[0..folder.len];
    };
    const dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    return .{ .root = dir, .path = rest[slash..] };
}

/// A chat's worktree folder (its own, or the chat's that started it), while
/// it is there.
fn chatFolder(st: *const protocol.State, id: u32) ?[]const u8 {
    var c = st.chat(id) orelse return null;
    for (0..16) |_| {
        if (c.worktree) |wt| return if (wt.state == .discarded) null else wt.folder;
        if (c.parent == 0) return null;
        c = st.chat(c.parent) orelse return null;
    }
    return null;
}

fn serveClient(srv: *Server, stream: Io.net.Stream) Io.Cancelable!void {
    const io = srv.io;
    const gpa = heap.gpa;
    const c = gpa.create(Client) catch {
        stream.close(io);
        return;
    };
    defer gpa.destroy(c);
    defer stream.close(io);
    c.* = .{
        .stream = stream,
        .reader = undefined,
        .writer = undefined,
        .conn = undefined,
        .rbuf = undefined,
        .wbuf = undefined,
    };
    c.reader = stream.reader(io, &c.rbuf);
    c.writer = stream.writer(io, &c.wbuf);
    c.conn = .{ .r = &c.reader.interface, .w = &c.writer.interface, .io = io, .is_client = false };

    // a request for a workspace's files (not a WebSocket): fts serves it
    // and the requests after it on this connection
    if (c.conn.r.peekDelimiterInclusive('\n')) |first| {
        if (isFilesRequest(first)) return fts.serveConn(&srv.files, c.conn.r, c.conn.w);
    } else |_| return;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = ws.serverHandshake(c.conn.r, c.conn.w, arena.allocator(), srv.token) catch |err| {
        if (err != error.NotWebSocket) log.info("handshake refused: {t}", .{err});
        return;
    };

    var writer_task = io.concurrent(writeLoop, .{ srv, c }) catch return;
    defer {
        // the writer ends once its queue is empty
        c.qlock.lockUncancelable(io);
        c.closing = true;
        c.qcond.signal(io);
        c.qlock.unlock(io);
        writer_task.await(io) catch {};
        for (c.queue.items) |l| srv.gpa.free(l);
        c.queue.deinit(srv.gpa);
    }
    {
        try srv.lock.lock(io);
        defer srv.lock.unlock(io);
        c.sink = srv.hub.attach() catch return;
        srv.clients.append(srv.gpa, c) catch {
            srv.hub.detach(c.sink);
            return;
        };
        flush(srv, c); // hello
    }
    const id = c.sink.id;
    log.info("client {d} connected", .{id});
    defer {
        srv.lock.lockUncancelable(io);
        srv.hub.detach(c.sink);
        for (srv.clients.items, 0..) |x, k| if (x == c) {
            _ = srv.clients.orderedRemove(k);
            break;
        };
        srv.lock.unlock(io);
        log.info("client {d} disconnected", .{id});
    }

    while (!c.dead) {
        const msg = c.conn.readMessage(gpa) catch |err| {
            if (err != error.Closed and err != error.EndOfStream) log.info("client {d}: {t}", .{ id, err });
            return;
        };
        defer gpa.free(msg);
        try srv.lock.lock(io);
        defer srv.lock.unlock(io);
        srv.hub.handle(c.sink, msg);
        // a command may have started a worker, or a reply be waiting
        srv.flushAll();
    }
}
