//! `agent_server --worker`: the process that runs the agent loops and tools
//! of one workspace. The hub starts it; it reads the hub's lines on stdin
//! and writes its own on stdout (protocol/worker.zig). Logs go to stderr.
//! It exits when stdin closes (the hub stopped it, or died), after killing
//! the commands it started.

const std = @import("std");
const heap = @import("heap");
const Io = std.Io;
const agent = @import("agent.zig");

const log = std.log.scoped(.worker);

const Host = struct {
    io: Io,
    lock: Io.Mutex = .init,
    worker: *agent.Worker,
    out: *Io.Writer,
    broken: bool = false,

    /// Sends what the worker produced. Under the lock.
    fn flush(h: *Host) void {
        if (h.broken) return;
        const lines = h.worker.drain();
        defer h.worker.freeDrained(lines);
        for (lines) |line| {
            h.out.writeAll(line) catch return h.fail();
            h.out.writeByte('\n') catch return h.fail();
        }
        h.out.flush() catch h.fail();
    }

    fn fail(h: *Host) void {
        h.broken = true;
    }
};

/// `system_prompt_file`: the server's (agent_server --worker ID --system-prompt PATH).
pub fn run(io: Io, environ: *const std.process.Environ.Map, system_prompt_file: []const u8, hooks_file: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(heap.page);
    const gpa = arena.allocator();
    const worker = try agent.Worker.create(gpa, io);
    worker.system_prompt_file = system_prompt_file;
    worker.hooks_file = hooks_file;
    // the real models: keys and addresses come from the server's environment
    worker.providers = @import("llm.zig").Configs.fromEnv(environ);
    if (environ.get("AGENT_MAX_CALLS")) |v| worker.max_calls = std.fmt.parseInt(u32, v, 10) catch worker.max_calls;
    // what it starts does not get the keys
    try @import("tools.zig").setEnviron(gpa, environ);
    // the local day of notes and chats (Linux: /etc/localtime)
    @import("memory.zig").loadZone(gpa, io);
    // web_search: Tavily's key (the worker's, not what it starts)
    @import("tools.zig").searchFromEnv(environ);
    // web_fetch: a headless browser for pages built by scripts (AGENT_BROWSER)
    @import("browser.zig").fromEnv(gpa, io, environ);
    // the MCP bridge: scripts call the MCP tools (script_bridge.zig)
    const bridge = @import("script_bridge.zig");
    const no_bridge = if (environ.get("AGENT_MCP_BRIDGE")) |v| std.mem.eql(u8, v, "off") else false;
    if (!no_bridge) {
        const tmp = environ.get("TEMP") orelse environ.get("TMP") orelse environ.get("TMPDIR") orelse "/tmp";
        if (bridge.Bridge.start(heap.gpa, io, tmp)) |b| {
            bridge.active = b;
        } else |err| log.warn("the MCP bridge for scripts does not listen: {t}", .{err});
    }

    var out_buf: [64 * 1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    var host: Host = .{ .io = io, .worker = worker, .out = &out.interface };

    const in_buf = try heap.page.alloc(u8, 16 << 20);
    var in = Io.File.stdin().readerStreaming(io, in_buf);

    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, tickLoop, .{&host});

    while (true) {
        const line = in.interface.takeDelimiterInclusive('\n') catch |err| {
            if (err != error.EndOfStream) log.err("reading the hub: {t}", .{err});
            break;
        };
        host.lock.lockUncancelable(io);
        defer host.lock.unlock(io);
        worker.input(std.mem.trimEnd(u8, line, "\r\n"));
        host.flush();
        if (worker.exiting) break;
    }

    // stop what runs, give the commands a moment to die, and go
    defer @import("tools.zig").closeSessions(io);
    host.lock.lockUncancelable(io);
    worker.input("{\"shutdown\":{}}");
    host.lock.unlock(io);
    for (0..100) |_| {
        host.lock.lockUncancelable(io);
        worker.tick();
        const done = worker.idle();
        host.lock.unlock(io);
        if (done) break;
        io.sleep(.fromMilliseconds(30), .awake) catch break;
    }
    // (leak check: what it owns goes, the rest was never freed)
    if (heap.leak_check) {
        group.cancel(io);
        if (bridge.active) |b| {
            bridge.active = null;
            b.deinit();
        }
        @import("tools.zig").closeSessions(io);
        worker.st.freeChatArenas();
        heap.page.free(in_buf);
        arena.deinit();
        _ = heap.finish(io);
    }
    std.process.exit(0);
}

fn tickLoop(host: *Host) Io.Cancelable!void {
    const io = host.io;
    while (true) {
        try io.sleep(.fromMilliseconds(30), .awake);
        try host.lock.lock(io);
        defer host.lock.unlock(io);
        host.worker.tick();
        host.flush();
    }
}
