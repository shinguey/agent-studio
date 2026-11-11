//! The UI's connection to the agent server.
//!
//! - remote (default, ws://127.0.0.1:8787): a WebSocket. A background task
//!   connects, reads the server's messages into an inbox, and reconnects
//!   (every 2 s) when the connection drops. The UI thread sends, and takes
//!   the inbox in `poll`.
//! - "inproc": the hub and its workers inside this process, with the same
//!   JSON messages (no server process needed).
//!
//! The UI only sees `Incoming` items: the connection's status, and decoded
//! server messages. The first message after each (re)connection is `hello`.

const std = @import("std");
const heap = @import("heap");
const Io = std.Io;
const protocol = @import("protocol");
const inproc = @import("inproc");
const ws = @import("ws");

pub const Status = enum { connecting, connected, offline };

pub const Incoming = union(enum) {
    status: Status,
    msg: protocol.ServerMsg,
};

pub const Link = struct {
    /// UI thread only.
    gpa: std.mem.Allocator,
    backend: union(enum) {
        inproc: struct { p: *inproc.InProc, sink: *inproc.Sink },
        remote: *Remote,
    },
    /// What to show: the URL, or "in-process mock".
    where: []const u8,
    next_id: u32 = 1,
    started: bool = false,

    /// `server`: "inproc", or a ws:// URL.
    /// `environ`: the provider keys for the in-process workers (a remote
    /// server has its own).
    pub fn open(gpa: std.mem.Allocator, io: Io, server: []const u8, token: []const u8, environ: *const std.process.Environ.Map) !Link {
        if (std.mem.eql(u8, server, "inproc")) {
            // AGENT_DEMO_LONG=n: first a chat with n prompts of history (measuring)
            const long: u32 = if (environ.get("AGENT_DEMO_LONG")) |v| std.fmt.parseInt(u32, v, 10) catch 0 else 0;
            // models.json beside the UI's settings (or AGENT_MODELS_FILE)
            if (environ.get("LOCALAPPDATA")) |base| {
                const dir = try std.fs.path.join(gpa, &.{ base, "AgentStudio" });
                std.Io.Dir.cwd().createDirPath(io, dir) catch {};
                const reg = try inproc.llm.models.loadServer(gpa, io, dir, environ);
                inproc.llm.models.use(reg);
                // (the keys models.json reads: kept from what the agent runs)
                inproc.tools.more_secrets = reg.secret_vars;
                if (reg.errors.len > 0) std.log.warn("models.json, not used:\n{s}", .{reg.errors});
            }
            // what the agents run gets no keys (nor the MCP servers' own variables)
            try inproc.tools.setEnviron(gpa, environ);
            inproc.memory.loadZone(gpa, io);
            // scripts call the MCP tools (script_bridge.zig)
            const no_bridge = if (environ.get("AGENT_MCP_BRIDGE")) |v| std.mem.eql(u8, v, "off") else false;
            if (!no_bridge) {
                const tmp = environ.get("TEMP") orelse environ.get("TMP") orelse environ.get("TMPDIR") orelse "/tmp";
                if (inproc.script_bridge.Bridge.start(std.heap.smp_allocator, io, tmp)) |b| {
                    inproc.script_bridge.active = b;
                } else |err| std.log.warn("the MCP bridge for scripts does not listen: {t}", .{err});
            }
            const p = try inproc.InProc.create(gpa, io, .{ .seed_long = long });
            p.providers = inproc.llm.Configs.fromEnv(environ);
            // the system prompt: AGENT_SYSTEM_PROMPT_FILE, else beside the UI's settings
            p.system_prompt_file = environ.get("AGENT_SYSTEM_PROMPT_FILE") orelse if (environ.get("LOCALAPPDATA")) |base|
                try std.fs.path.join(gpa, &.{ base, "AgentStudio", "system_prompt.md" })
            else
                "";
            // hooks: AGENT_HOOKS_FILE, else beside the UI's settings
            p.hooks_file = environ.get("AGENT_HOOKS_FILE") orelse if (environ.get("LOCALAPPDATA")) |base|
                try std.fs.path.join(gpa, &.{ base, "AgentStudio", "hooks.json" })
            else
                "";
            // the agents' notes across chats: beside the UI's settings
            if (environ.get("LOCALAPPDATA")) |base| p.setMemoryDir(try std.fs.path.join(gpa, &.{ base, "AgentStudio", "memory" }));
            return .{ .gpa = gpa, .backend = .{ .inproc = .{ .p = p, .sink = try p.hub.attach() } }, .where = "in-process" };
        }
        const url = try ws.Url.parse(server);
        const rm = try heap.gpa.create(Remote);
        rm.* = .{ .io = io, .url = url, .token = token };
        rm.task = try io.concurrent(Remote.run, .{rm});
        return .{ .gpa = gpa, .backend = .{ .remote = rm }, .where = server };
    }

    /// Sends a command; returns its request id (the Reply carries it), or 0
    /// when it could not be sent (not connected).
    pub fn send(l: *Link, cmd: protocol.Command) u32 {
        const id = l.next_id;
        const line = protocol.encode(l.gpa, protocol.Request{ .id = id, .cmd = cmd }) catch return 0;
        // (sent, or decoded by the hub, before this returns: a prompt's
        // images are not kept)
        defer l.gpa.free(line);
        switch (l.backend) {
            .inproc => |b| b.p.hub.handle(b.sink, line),
            .remote => |rm| if (!rm.send(line)) return 0,
        }
        l.next_id += 1;
        return id;
    }

    /// What arrived since the last call. The list, and the events the state
    /// does not keep (text and thinking deltas: the state copies their text),
    /// are in `scratch`; every other message is in `l.gpa`, for good (the
    /// state keeps pointers into it).
    pub fn poll(l: *Link, scratch: std.mem.Allocator) []const Incoming {
        var out: std.ArrayList(Incoming) = .empty;
        switch (l.backend) {
            .inproc => |b| {
                if (!l.started) out.append(scratch, .{ .status = .connected }) catch {};
                b.p.tick();
                for (b.p.hub.drain(b.sink)) |line| l.decodeInto(scratch, &out, line);
            },
            .remote => |rm| {
                const items = rm.take();
                defer heap.gpa.free(items);
                for (items) |item| switch (item) {
                    .status => |s| out.append(scratch, .{ .status = s }) catch {},
                    .line => |line| {
                        l.decodeInto(scratch, &out, line);
                        heap.gpa.free(line);
                    },
                };
            },
        }
        l.started = true;
        return out.items;
    }

    fn decodeInto(l: *Link, scratch: std.mem.Allocator, out: *std.ArrayList(Incoming), line: []const u8) void {
        var m = protocol.decode(protocol.ServerMsg, scratch, line) catch |err| {
            std.log.warn("bad message from the server ({t}): {s}", .{ err, line[0..@min(line.len, 200)] });
            return;
        };
        // what the state copies or does not keep; the messages of a chat (a
        // `chat`, the events about its messages) are copied by main.zig into
        // the chat's own memory (freed when it is unloaded)
        const transient = switch (m) {
            .event => |e| e.ev.isContent(),
            .reply, .chat, .memory_changed => true,
            // (applyModels copies them)
            .models => true,
            // (live events are text and thinking deltas)
            .live => true,
            .hello, .structure => false,
        };
        if (!transient) m = protocol.decode(protocol.ServerMsg, l.gpa, line) catch return;
        out.append(scratch, .{ .msg = m }) catch {};
    }
};

/// The WebSocket side. Its own allocator (smp): it runs on another thread.
const Remote = struct {
    io: Io,
    url: ws.Url,
    token: []const u8,
    lock: Io.Mutex = .init,
    inbox: std.ArrayList(Item) = .empty,
    /// Set while connected (under the lock).
    client: ?*ws.Client = null,
    task: Io.Future(void) = undefined,

    const Item = union(enum) { status: Status, line: []u8 };
    const gpa = heap.gpa;

    fn push(rm: *Remote, item: Item) void {
        rm.lock.lockUncancelable(rm.io);
        defer rm.lock.unlock(rm.io);
        rm.inbox.append(gpa, item) catch {};
    }

    fn take(rm: *Remote) []Item {
        rm.lock.lockUncancelable(rm.io);
        defer rm.lock.unlock(rm.io);
        return rm.inbox.toOwnedSlice(gpa) catch &.{};
    }

    fn send(rm: *Remote, line: []const u8) bool {
        rm.lock.lockUncancelable(rm.io);
        defer rm.lock.unlock(rm.io);
        const c = rm.client orelse return false;
        c.conn.writeText(line) catch return false;
        return true;
    }

    fn run(rm: *Remote) void {
        const io = rm.io;
        var last: ?Status = null;
        while (true) {
            if (last != .offline) rm.push(.{ .status = .connecting });
            const c = ws.Client.connect(gpa, io, rm.url, rm.token) catch |err| {
                if (last != .offline) std.log.info("cannot connect to the server: {t}", .{err});
                if (last != .offline) rm.push(.{ .status = .offline });
                last = .offline;
                io.sleep(.fromSeconds(2), .awake) catch return;
                continue;
            };
            {
                rm.lock.lockUncancelable(io);
                defer rm.lock.unlock(io);
                rm.client = c;
                rm.inbox.append(gpa, .{ .status = .connected }) catch {};
            }
            last = .connected;
            while (true) {
                const msg = c.conn.readMessage(gpa) catch |err| {
                    if (err != error.Closed and err != error.EndOfStream) std.log.info("connection lost: {t}", .{err});
                    break;
                };
                rm.push(.{ .line = msg });
            }
            {
                rm.lock.lockUncancelable(io);
                defer rm.lock.unlock(io);
                rm.client = null;
            }
            c.close(gpa);
            rm.push(.{ .status = .offline });
            last = .offline;
            io.sleep(.fromSeconds(1), .awake) catch return;
        }
    }
};
