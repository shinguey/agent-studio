//! fts.exe: serves one folder over HTTP (fts.zig), for a machine that has
//! no agent server (a Windows PC without ssh: files, and commands with
//! --allow-exec). Prints "READY port=<n>" once it listens.

const std = @import("std");
const heap = @import("heap");
const fts = @import("fts.zig");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const net = Io.net;

const usage =
    \\usage: fts.exe --root <folder> --port <n> --token <string> [--read-only] [--allow-exec] [--idle-timeout <seconds>]
    \\
    \\  --root          folder to serve (required)
    \\  --port          port to listen on, 0 picks a free port (required)
    \\  --token         shared secret; also read from env FTS_TOKEN
    \\  --read-only     refuse uploads, deletes and mkdir
    \\  --allow-exec    enable POST /exec (run commands on this machine)
    \\  --idle-timeout  exit after this many idle seconds (default 300, 0 disables)
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    heap.start(io, init.environ_map);

    const config = parseArgs(args, init.environ_map) catch |err| {
        std.debug.print("{s}\nerror: {t}\n", .{ usage, err });
        std.process.exit(2);
    };

    const root = Dir.cwd().openDir(io, config.root_path, .{ .iterate = true }) catch |err| {
        std.debug.print("error: cannot open root folder '{s}': {t}\n", .{ config.root_path, err });
        std.process.exit(1);
    };

    var server: fts.Server = .{
        .io = io,
        .gpa = if (heap.leak_check) heap.gpa else init.gpa,
        .config = config,
        .root = root,
        .environ = init.environ_map,
        .last_activity = .init(0),
    };
    server.touch();

    const address: net.IpAddress = .{ .ip4 = .unspecified(config.port) };
    var listener = address.listen(io, .{ .reuse_address = true, .kernel_backlog = 256 }) catch |err| {
        std.debug.print("error: cannot listen on port {d}: {t}\n", .{ config.port, err });
        std.process.exit(1);
    };
    defer listener.deinit(io);

    {
        var stdout_buf: [256]u8 = undefined;
        var stdout_writer: File.Writer = .init(.stdout(), io, &stdout_buf);
        try stdout_writer.interface.print("READY port={d}\n", .{listener.socket.address.getPort()});
        try stdout_writer.interface.flush();
    }

    if (config.idle_timeout_s > 0) {
        const t = try std.Thread.spawn(.{}, idleWatchdog, .{&server});
        t.detach();
    }

    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.ProtocolFailure, error.BlockedByFirewall => continue,
            else => {
                std.debug.print("accept failed: {t}\n", .{err});
                return err;
            },
        };
        const t = std.Thread.spawn(.{}, fts.connectionThread, .{ &server, stream }) catch |err| {
            std.debug.print("cannot spawn connection thread: {t}\n", .{err});
            stream.close(io);
            continue;
        };
        t.detach();
    }
}

fn parseArgs(args: []const [:0]const u8, environ: *std.process.Environ.Map) !fts.Config {
    var root: ?[]const u8 = null;
    var port: ?u16 = null;
    var token: ?[]const u8 = environ.get("FTS_TOKEN");
    var read_only = false;
    var allow_exec = false;
    var idle_timeout_s: i64 = 300;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--root")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            root = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--token")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            token = args[i];
        } else if (std.mem.eql(u8, arg, "--read-only")) {
            read_only = true;
        } else if (std.mem.eql(u8, arg, "--allow-exec")) {
            allow_exec = true;
        } else if (std.mem.eql(u8, arg, "--idle-timeout")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            idle_timeout_s = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            std.process.exit(0);
        } else {
            return error.UnknownOption;
        }
    }
    const t = token orelse return error.MissingToken;
    if (t.len == 0) return error.MissingToken;
    return .{
        .root_path = root orelse return error.MissingRoot,
        .port = port orelse return error.MissingPort,
        .token = t,
        .read_only = read_only,
        .allow_exec = allow_exec,
        .idle_timeout_s = idle_timeout_s,
    };
}

fn idleWatchdog(server: *fts.Server) void {
    const io = server.io;
    while (true) {
        io.sleep(.fromSeconds(1), .awake) catch {};
        const now = Io.Clock.awake.now(io).toSeconds();
        if (now - server.last_activity.load(.monotonic) >= server.config.idle_timeout_s) {
            std.debug.print("idle for {d}s, exiting\n", .{server.config.idle_timeout_s});
            std.process.exit(0);
        }
    }
}
