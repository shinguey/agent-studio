//! std.log for agent_studio. A GUI app has no console, so every message
//! also goes to a log file:
//!
//!   AGENT_LOG                                  when set (a file path)
//!   %LOCALAPPDATA%\AgentStudio\agent_studio.log otherwise
//!   agent_studio.log (current folder)          when there is no LOCALAPPDATA
//!
//! Each run starts a new file; the one of the run before is kept as
//! agent_studio.old.log. With a console (zig build -Dconsole=true) the
//! messages show there too, as before.

const std = @import("std");
const Io = std.Io;

var io: Io = undefined;
var file: ?Io.File = null;
/// Where the log is ("" until `open`).
pub var path: []const u8 = "";

const SYSTEMTIME = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    ms: u16,
};
extern "kernel32" fn GetLocalTime(t: *SYSTEMTIME) callconv(.winapi) void;

/// Opens the log file. Never fails: without a file, the messages only go to
/// stderr (as std's own log does).
pub fn open(gpa: std.mem.Allocator, io_: Io, environ: *const std.process.Environ.Map) void {
    io = io_;
    const full: []const u8 = if (environ.get("AGENT_LOG")) |p|
        p
    else if (environ.get("LOCALAPPDATA")) |base|
        std.fs.path.join(gpa, &.{ base, "AgentStudio", "agent_studio.log" }) catch return
    else
        "agent_studio.log";
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(full)) |dir| cwd.createDirPath(io, dir) catch {};
    // the run before: kept once
    const old = std.fmt.allocPrint(gpa, "{s}.old.log", .{full[0 .. full.len - std.fs.path.extension(full).len]}) catch return;
    cwd.rename(full, cwd, old, io) catch {};
    file = cwd.createFile(io, full, .{}) catch return;
    path = full;
}

pub fn close() void {
    lock();
    defer unlock();
    if (file) |f| f.close(io);
    file = null;
}

fn lock() void {
    // the stderr lock is std's own lock for log output: one message at a
    // time, from any thread (the in-process server logs from its tasks)
    var none: [0]u8 = .{};
    _ = std.debug.lockStderr(&none);
}

fn unlock() void {
    std.debug.unlockStderr();
}

/// std_options.logFn
pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    // the console, as std does it (nothing shows when there is none)
    std.log.defaultLog(level, scope, format, args);

    if (file == null) return;
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var t: SYSTEMTIME = undefined;
    GetLocalTime(&t);
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {s} " ++ prefix, .{
        t.year, t.month, t.day, t.hour, t.minute, t.second, t.ms, level.asText(),
    }) catch {};
    w.print(format, args) catch {
        // too long for the buffer: what fits, marked as cut
        w.end = buf.len - 4;
        w.writeAll("...") catch {};
    };
    w.writeAll("\n") catch {};

    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    lock();
    defer unlock();
    if (file) |f| f.writeStreamingAll(io, w.buffered()) catch {};
}
