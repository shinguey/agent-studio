//! Background tasks: long commands the model starts ("bash" or "ssh" with
//! "background") that run on while the chat goes on. The worker keeps them;
//! a thread of its own follows each one.
//!
//! A task's output is always a file on the server's machine, not memory: a
//! job may print gigabytes. It is cut into segments: when one is full it
//! becomes "<file>.old" (the one before goes), and the first bytes are kept in
//! "<file>.head": what is kept is the start and the latest output.
//!
//! - Here: a shell, its output pumped into the file. It dies with the worker.
//! - On an ssh host: detached there, in ~/.agent-tasks/<name> (cmd, out, pid,
//!   code), so it survives a lost connection and a restart of the server. The
//!   thread looks every few seconds, through the host's session, and copies
//!   what is new into the file.

const std = @import("std");
const heap = @import("heap");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const tools = @import("tools.zig");
const types = @import("protocol").types;

/// A segment of the output, and what is kept of its start.
pub const segment_bytes: u64 = 64 << 20;
const head_bytes: usize = 64 * 1024;

/// What is copied from a host at each look, and how far behind the copy may
/// be before what is in between is skipped.
const pull_bytes: u64 = 512 * 1024;
const max_behind: u64 = 16 << 20;

const remote_root = ".agent-tasks";

pub const Task = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    chat: u32,
    id: u32,
    command: []const u8,
    /// Where it runs (here).
    root: []const u8 = "",
    file: []const u8,
    /// On a host: its login, and its folder's name there.
    target: ?tools.SshTarget = null,
    remote: []const u8 = "",
    /// It runs already on the host (the server restarted): only followed.
    follow: bool = false,
    /// Its input is a pipe (`send`), not empty (here only).
    input: bool = false,
    /// That pipe: its writer's (`writeInput`), which closes it.
    stdin: ?Io.File = null,
    /// What `send` queued for the writer, and whether the input ends after
    /// it (under `lock`; heap.gpa). The worker never waits for a program
    /// that does not read: the writer does.
    in_queue: std.ArrayList(u8) = .empty,
    in_close: bool = false,
    /// The writer has closed the input (or never had one).
    in_done: std.atomic.Value(bool) = .init(false),
    /// The writer is in a write (the program may not be reading).
    in_writing: std.atomic.Value(bool) = .init(false),
    /// The bytes of that write (they count against the 1 MB).
    in_flight: std.atomic.Value(usize) = .init(0),
    /// The process has ended: the writer stops.
    proc_done: std.atomic.Value(bool) = .init(false),
    writer: ?std.Thread = null,
    /// It began, or could not: read `start_err` then.
    started: std.atomic.Value(bool) = .init(false),
    start_err: []const u8 = "",
    /// It is over: `state`, `exit_code`, `why` are set.
    ended: std.atomic.Value(bool) = .init(false),
    state: types.TaskState = .running,
    exit_code: i32 = 0,
    why: []const u8 = "",
    stop_asked: std.atomic.Value(bool) = .init(false),
    /// The worker exits: a host's task goes on there, unfollowed.
    leave: std.atomic.Value(bool) = .init(false),
    /// Bytes written so far.
    size: std.atomic.Value(u64) = .init(0),
    /// Told without an automatic prompt (the worker's thread only).
    quiet: bool = false,
    lock: Io.Mutex = .init,
    kill: ?tools.KillHandle = null,
    thread: ?std.Thread = null,

    /// Asks it to stop (at once here; a host's at the thread's next look).
    pub fn stop(t: *Task) void {
        t.stop_asked.store(true, .release);
        t.lock.lockUncancelable(t.io);
        defer t.lock.unlock(t.io);
        if (t.kill) |h| h.kill();
    }

    /// Text to its input (a task started with `input`, running here): queued
    /// for its writer, at once. WriteFailed: more than 1 MB waits already
    /// (it does not read its input).
    pub fn send(t: *Task, data: []const u8, close_after: bool) error{ NoInput, WriteFailed }!void {
        t.lock.lockUncancelable(t.io);
        defer t.lock.unlock(t.io);
        if (t.writer == null or t.in_done.load(.acquire) or t.in_close or t.proc_done.load(.acquire)) return error.NoInput;
        if (t.in_queue.items.len + t.in_flight.load(.acquire) + data.len > 1 << 20) return error.WriteFailed;
        t.in_queue.appendSlice(heap.gpa, data) catch return error.WriteFailed;
        if (close_after) t.in_close = true;
    }

    /// The worker exits. Here: killed. On a host: left running.
    pub fn abandon(t: *Task) void {
        t.leave.store(true, .release);
        t.lock.lockUncancelable(t.io);
        defer t.lock.unlock(t.io);
        if (t.kill) |h| h.kill();
    }

    /// Waits for its threads, frees it.
    pub fn destroy(t: *Task) void {
        if (t.thread) |th| th.join();
        if (t.writer) |th| th.join();
        t.in_queue.deinit(heap.gpa);
        var a = t.arena;
        heap.gpa.destroy(t);
        a.deinit();
    }

    fn finish(t: *Task, state: types.TaskState, code: i32, why: []const u8) void {
        t.state = state;
        t.exit_code = code;
        t.why = why;
        t.ended.store(true, .release);
    }

    fn begun(t: *Task) void {
        t.started.store(true, .release);
    }
};

pub const Start = struct {
    chat: u32,
    id: u32,
    command: []const u8,
    root: []const u8 = "",
    file: []const u8,
    target: ?tools.SshTarget = null,
    remote: []const u8 = "",
    follow: bool = false,
    input: bool = false,
};

/// Starts following a task (its strings are copied).
pub fn start(io: Io, s: Start) !*Task {
    const t = try heap.gpa.create(Task);
    errdefer heap.gpa.destroy(t);
    t.* = .{ .arena = .init(heap.gpa), .io = io, .chat = s.chat, .id = s.id, .command = "", .file = "" };
    errdefer t.arena.deinit();
    const a = t.arena.allocator();
    t.command = try a.dupe(u8, s.command);
    t.root = try a.dupe(u8, s.root);
    t.file = try a.dupe(u8, s.file);
    t.remote = try a.dupe(u8, s.remote);
    t.follow = s.follow;
    t.input = s.input and s.target == null;
    if (s.target) |x| t.target = try tools.readyTarget(a, io, x);
    t.thread = try std.Thread.spawn(.{}, run, .{t});
    return t;
}

fn run(t: *Task) void {
    if (t.target != null) runSsh(t) else runLocal(t);
}

// ---------------------------------------------------------------------------
//  The output file
// ---------------------------------------------------------------------------

const Out = struct {
    t: *Task,
    file: ?Io.File = null,
    len: u64 = 0,

    fn open(o: *Out, keep: bool) !void {
        const io = o.t.io;
        if (std.fs.path.dirname(o.t.file)) |d| Io.Dir.cwd().createDirPath(io, d) catch {};
        const f = try Io.Dir.cwd().createFile(io, o.t.file, .{ .truncate = !keep, .read = true });
        o.file = f;
        o.len = if (keep) (try f.stat(io)).size else 0;
    }

    fn close(o: *Out) void {
        if (o.file) |f| f.close(o.t.io);
        o.file = null;
    }

    fn write(o: *Out, data: []const u8) void {
        if (data.len == 0) return;
        const io = o.t.io;
        var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        if (o.len + data.len > segment_bytes) {
            // full: the first bytes aside (once), it becomes the old one
            o.close();
            const dir = Io.Dir.cwd();
            const head = std.fmt.bufPrint(&buf, "{s}.head", .{o.t.file}) catch return;
            if (dir.statFile(io, head, .{})) |_| {} else |_| {
                var small: [head_bytes]u8 = undefined;
                if (dir.openFile(io, o.t.file, .{})) |f| {
                    defer f.close(io);
                    const n = f.readPositional(io, &.{&small}, 0) catch 0;
                    dir.writeFile(io, .{ .sub_path = head, .data = small[0..n] }) catch {};
                } else |_| {}
            }
            const old = std.fmt.bufPrint(&buf, "{s}.old", .{o.t.file}) catch return;
            dir.deleteFile(io, old) catch {};
            Io.Dir.rename(dir, o.t.file, dir, old, io) catch {};
            o.open(false) catch return;
        }
        const f = o.file orelse return;
        f.writePositionalAll(io, data, o.len) catch return;
        o.len += data.len;
        _ = o.t.size.fetchAdd(data.len, .acq_rel);
    }
};

pub const Piece = struct {
    /// Valid UTF-8 (other bytes become '?').
    text: []const u8,
    /// Where it starts in all that the task wrote, and all it wrote.
    first: u64,
    total: u64,
    /// Bytes between the kept start and the latest that are gone.
    gone: u64 = 0,
};

fn fileLen(io: Io, path: []const u8) u64 {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return st.size;
}

/// A piece of the output in `file`: from `start`, or the last `max` bytes
/// (null). `total`: all the task wrote, when known (0: from the files).
pub fn read(gpa: Allocator, io: Io, file: []const u8, total0: u64, start0: ?u64, max: usize) !Piece {
    const old_path = try std.fmt.allocPrint(gpa, "{s}.old", .{file});
    const head_path = try std.fmt.allocPrint(gpa, "{s}.head", .{file});
    const cur_len = fileLen(io, file);
    const old_len = fileLen(io, old_path);
    const head_len = fileLen(io, head_path);
    const total = @max(total0, cur_len + old_len);
    const cur_at = total - cur_len;
    const old_at = cur_at - old_len;
    var at = start0 orelse (total -| max);
    if (at > total) at = total;
    // (in what is gone: the head when it holds it, else the first kept)
    var gone: u64 = 0;
    if (at >= head_len and at < old_at) {
        gone = old_at - at;
        at = old_at;
    }
    const out = try gpa.alloc(u8, @intCast(@min(max, total - at)));
    var got: usize = 0;
    const parts = [_]struct { path: []const u8, at: u64, len: u64 }{
        .{ .path = head_path, .at = 0, .len = if (old_at > 0) head_len else 0 },
        .{ .path = old_path, .at = old_at, .len = old_len },
        .{ .path = file, .at = cur_at, .len = cur_len },
    };
    for (parts) |p| {
        if (got >= out.len) break;
        const pos = at + got;
        if (pos < p.at or pos >= p.at + p.len) continue;
        const f = Io.Dir.cwd().openFile(io, p.path, .{}) catch continue;
        defer f.close(io);
        const want = @min(out.len - got, p.at + p.len - pos);
        const n = f.readPositional(io, &.{out[got..][0..@intCast(want)]}, pos - p.at) catch 0;
        got += n;
    }
    return .{ .text = cleanUtf8(out[0..got]), .first = at, .total = total, .gone = gone };
}

/// `b` as valid UTF-8, in place: what is not becomes '?'; a character cut at
/// either end of the piece goes.
fn cleanUtf8(b0: []u8) []const u8 {
    var b = b0;
    // (cut at the start: continuation bytes)
    var s: usize = 0;
    while (s < b.len and s < 3 and (b[s] & 0xC0) == 0x80) s += 1;
    b = b[s..];
    var i: usize = 0;
    while (i < b.len) {
        const n = std.unicode.utf8ByteSequenceLength(b[i]) catch {
            b[i] = '?';
            i += 1;
            continue;
        };
        if (i + n > b.len) return b[0..i]; // cut at the end
        if (std.unicode.utf8ValidateSlice(b[i..][0..n])) {
            i += n;
        } else {
            b[i] = '?';
            i += 1;
        }
    }
    return b;
}

/// Removes a task's files.
pub fn removeFiles(gpa: Allocator, io: Io, file: []const u8) void {
    const dir = Io.Dir.cwd();
    dir.deleteFile(io, file) catch {};
    for ([_][]const u8{ ".old", ".head" }) |ext| {
        const p = std.fmt.allocPrint(gpa, "{s}{s}", .{ file, ext }) catch continue;
        defer gpa.free(p);
        dir.deleteFile(io, p) catch {};
    }
}

// ---------------------------------------------------------------------------
//  Here
// ---------------------------------------------------------------------------

/// The chat's environment, and Python's output unbuffered: its lines reach
/// the file as they are printed (task_wait, task_output), not when 8 KB fill.
fn taskEnviron(a: Allocator, chat: u32) ?*const std.process.Environ.Map {
    const base = (tools.chatEnviron(a, chat) catch tools.child_environ) orelse return null;
    const m = a.create(std.process.Environ.Map) catch return base;
    m.* = base.clone(a) catch return base;
    m.put("PYTHONUNBUFFERED", "1") catch return base;
    return m;
}

/// The input's writer: what `send` queued, in order; it closes the input
/// when asked, when a write fails, or when the process has ended.
fn writeInput(t: *Task) void {
    const io = t.io;
    var take: std.ArrayList(u8) = .empty;
    defer take.deinit(heap.gpa);
    while (true) {
        t.lock.lockUncancelable(io);
        std.mem.swap(std.ArrayList(u8), &take, &t.in_queue);
        t.in_flight.store(take.items.len, .release);
        const close_now = t.in_close and take.items.len == 0;
        t.lock.unlock(io);
        if (take.items.len > 0) {
            const f = t.stdin orelse break;
            t.in_writing.store(true, .release);
            const ok = if (f.writeStreamingAll(io, take.items)) true else |_| false;
            t.in_writing.store(false, .release);
            t.in_flight.store(0, .release);
            take.clearRetainingCapacity();
            if (!ok) break;
            continue;
        }
        if (close_now or t.proc_done.load(.acquire)) break;
        io.sleep(.fromMilliseconds(20), .awake) catch break;
    }
    if (t.stdin) |f| f.close(io);
    t.stdin = null;
    t.in_done.store(true, .release);
}

fn runLocal(t: *Task) void {
    const io = t.io;
    const a = t.arena.allocator();
    var out: Out = .{ .t = t };
    out.open(false) catch |err| {
        t.start_err = std.fmt.allocPrint(a, "its output file cannot be written ({t}): {s}", .{ err, t.file }) catch "its output file cannot be written";
        t.begun();
        return t.finish(.failed, -1, t.start_err);
    };
    defer out.close();
    const script = std.fmt.allocPrint(a, "exec 2>&1\n{s}", .{t.command}) catch return;
    const cmd_line = std.fmt.allocPrint(a, "({s}) 2>&1", .{t.command}) catch return;
    const shells = [_][]const []const u8{
        &.{ "bash", "-c", script },
        &.{ "cmd.exe", "/d", "/s", "/c", cmd_line },
    };
    var child: std.process.Child = undefined;
    var spawned = false;
    for (shells) |argv| {
        child = std.process.spawn(io, .{
            .environ_map = taskEnviron(a, t.chat),
            .argv = argv,
            .cwd = .{ .path = t.root },
            .stdin = if (t.input) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .start_suspended = builtin.os.tag == .windows,
            .create_no_window = true,
            .pgid = if (builtin.os.tag == .windows) null else 0,
        }) catch continue;
        spawned = true;
        break;
    }
    if (!spawned) {
        t.start_err = "no shell found (bash or cmd.exe)";
        t.begun();
        return t.finish(.failed, -1, t.start_err);
    }
    {
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        t.kill = tools.KillHandle.init(&child);
        // (its writer's: it closes it)
        t.stdin = child.stdin;
        child.stdin = null;
        if (t.stdin != null) {
            t.writer = std.Thread.spawn(.{}, writeInput, .{t}) catch null;
            if (t.writer == null) {
                t.stdin.?.close(io);
                t.stdin = null;
            }
        }
        // (it does not outlive this process, even if the worker is killed)
        if (t.kill) |h| h.killOnClose();
        if (t.stop_asked.load(.acquire) or t.leave.load(.acquire)) if (t.kill) |h| h.kill();
    }
    t.begun();
    // what the pipe has, as it comes (not a full buffer: a quiet task's
    // lines must reach the file at once, for task_output and task_wait)
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = child.stdout.?.readStreaming(io, &.{&chunk}) catch break;
        out.write(chunk[0..n]);
    }
    const term = child.wait(io) catch std.process.Child.Term{ .unknown = 0 };
    const code: i32 = switch (term) {
        .exited => |c| @intCast(c),
        else => -1,
    };
    {
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        // a write that waits for a reader that is gone: its process group
        // goes, so the write fails and the writer ends
        t.proc_done.store(true, .release);
        if (t.in_writing.load(.acquire)) if (t.kill) |h| h.kill();
        if (t.kill) |h| h.deinit();
        t.kill = null;
    }
    if (t.stop_asked.load(.acquire)) return t.finish(.stopped, code, "");
    t.finish(if (code == 0) .done else .failed, code, "");
}

// ---------------------------------------------------------------------------
//  On a host
// ---------------------------------------------------------------------------

/// `ms` milliseconds, or until it should stop or be left.
fn wait(t: *Task, ms: i64) void {
    var left = ms;
    while (left > 0) : (left -= 50) {
        if (t.stop_asked.load(.acquire) or t.leave.load(.acquire)) return;
        t.io.sleep(.fromMilliseconds(50), .awake) catch return;
    }
}

fn startScript(a: Allocator, t: *Task, target: tools.SshTarget) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(t.command.len));
    _ = enc.encode(b64, t.command);
    // detached: its own session (setsid: Stop kills its group), no terminal,
    // nothing tied to this connection; the exit code written last
    return std.fmt.allocPrint(a,
        \\D="$HOME/{s}/{s}"; mkdir -p "$D" || exit 96
        \\printf %s '{s}' | base64 -d > "$D/cmd" || exit 96
        \\{s}
        \\S=$(command -v setsid)
        \\export PYTHONUNBUFFERED=1
        \\$S nohup sh -c 'sh "$1/cmd" > "$1/out" 2>&1; echo $? > "$1/code.new"; mv "$1/code.new" "$1/code"' sh "$D" </dev/null >/dev/null 2>&1 &
        \\echo $! > "$D/pid"
        \\echo started
    , .{ remote_root, t.remote, b64, try tools.folderPart(a, target.host) });
}

const Look = struct { size: u64 = 0, code: ?i32 = null, alive: bool = false, data: []const u8 = "" };

fn parseLook(a: Allocator, text: []const u8) ?Look {
    var look: Look = .{};
    const sep = std.mem.indexOf(u8, text, "\n---\n") orelse return null;
    var lines = std.mem.tokenizeAny(u8, text[0..sep], "\r\n");
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "S ")) {
            look.size = std.fmt.parseInt(u64, std.mem.trim(u8, l[2..], " "), 10) catch 0;
        } else if (std.mem.startsWith(u8, l, "C ")) {
            look.code = std.fmt.parseInt(i32, std.mem.trim(u8, l[2..], " "), 10) catch -1;
        } else if (std.mem.eql(u8, l, "R")) look.alive = true;
    }
    // the bytes: base64 in lines
    var joined: std.ArrayList(u8) = .empty;
    for (text[sep + 5 ..]) |c| {
        if (c != '\n' and c != '\r' and c != ' ') joined.append(a, c) catch return null;
    }
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(joined.items) catch return null;
    const raw = a.alloc(u8, n) catch return null;
    dec.decode(raw, joined.items) catch return null;
    look.data = raw;
    return look;
}

fn runSsh(t: *Task) void {
    const io = t.io;
    const target = t.target.?;
    var out: Out = .{ .t = t };
    out.open(t.follow) catch |err| {
        const a = t.arena.allocator();
        t.start_err = std.fmt.allocPrint(a, "its output file cannot be written ({t}): {s}", .{ err, t.file }) catch "its output file cannot be written";
        t.begun();
        return t.finish(.failed, -1, t.start_err);
    };
    defer out.close();
    if (!t.follow) {
        var arena: std.heap.ArenaAllocator = .init(heap.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = blk: {
            const script = startScript(a, t, target) catch break :blk tools.HostReply{ .code = 255, .fail = "out of memory" };
            break :blk tools.hostScript(a, io, target, script, 16 * 1024) catch tools.HostReply{ .code = 255, .fail = "out of memory" };
        };
        if (r.fail != null or r.code != 0 or std.mem.indexOf(u8, r.text, "started") == null) {
            const why = r.fail orelse std.mem.trim(u8, r.text, " \r\n");
            t.start_err = t.arena.allocator().dupe(u8, if (why.len > 0) why else "it did not start on the host") catch "it did not start on the host";
            t.begun();
            return t.finish(.failed, -1, t.start_err);
        }
    } else {
        t.size.store(out.len + fileLen(io, std.fmt.allocPrint(t.arena.allocator(), "{s}.old", .{t.file}) catch ""), .release);
    }
    t.begun();

    // the bytes of its "out" on the host copied so far
    var offset: u64 = t.size.load(.acquire);
    var stop_sent = false;
    var failures: u32 = 0;
    const t0 = Io.Clock.awake.now(io);
    var drained_code: ?i32 = null;
    while (true) {
        if (t.leave.load(.acquire)) return; // it goes on there
        var arena: std.heap.ArenaAllocator = .init(heap.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Stop: its whole group, kindly then not
        var stop_part: []const u8 = "";
        if (t.stop_asked.load(.acquire) and !stop_sent) {
            stop_part = "if [ ! -f code ]; then P=$(cat pid); kill -TERM -\"$P\" 2>/dev/null || kill -TERM \"$P\" 2>/dev/null; sleep 2; kill -KILL -\"$P\" 2>/dev/null || kill -KILL \"$P\" 2>/dev/null; [ -f code ] || { echo 143 > code.new; mv code.new code; }; fi; ";
        }
        const script = std.fmt.allocPrint(a,
            \\cd "$HOME/{s}/{s}" 2>/dev/null || exit 44
            \\{s}S=$(wc -c < out 2>/dev/null || echo 0); echo "S $S"
            \\if [ -f code ]; then echo "C $(cat code)"; elif kill -0 "$(cat pid 2>/dev/null)" 2>/dev/null; then echo R; else echo L; fi
            \\echo ---
            \\tail -c +{d} out 2>/dev/null | head -c {d} | base64
        , .{ remote_root, t.remote, stop_part, offset + 1, pull_bytes }) catch return t.finish(.lost, -1, "out of memory");
        const r = tools.hostScript(a, io, target, script, 2 << 20) catch tools.HostReply{ .code = 255, .fail = "out of memory" };
        if (r.fail != null or (r.code != 0 and r.code != 44)) {
            // the host cannot be reached now: it may still run there
            failures += 1;
            if (t.stop_asked.load(.acquire) and failures >= 3) {
                const why = r.fail orelse "the host did not answer";
                return t.finish(.lost, -1, std.fmt.allocPrint(t.arena.allocator(), "stopping it failed, the host cannot be reached (it may still run there): {s}", .{why}) catch "the host cannot be reached");
            }
            wait(t, 15_000);
            continue;
        }
        failures = 0;
        if (r.code == 44) return t.finish(.lost, -1, "its folder on the host is gone");
        if (stop_part.len > 0) stop_sent = true;
        const look = parseLook(a, r.text) orelse {
            wait(t, 5_000);
            continue;
        };
        // (far behind: what is in between is skipped, the file keeps the latest)
        if (look.size > offset + max_behind) {
            offset = look.size - pull_bytes;
            t.size.store(offset, .release);
        } else {
            out.write(look.data);
            offset += look.data.len;
        }
        const drained = offset >= look.size;
        if (look.code) |c| drained_code = c;
        if (drained) {
            if (drained_code) |c| {
                _ = tools.hostScript(a, io, target, std.fmt.allocPrint(a, "rm -rf \"$HOME/{s}/{s}\"", .{ remote_root, t.remote }) catch "true", 4096) catch {};
                if (t.stop_asked.load(.acquire)) return t.finish(.stopped, c, "");
                return t.finish(if (c == 0) .done else .failed, c, "");
            }
            if (!look.alive) return t.finish(.lost, -1, "it ended on the host without an exit code (the host restarted, or it was killed)");
        }
        // more to copy: at once; else every few seconds (less often for long jobs)
        if (!drained) continue;
        const ran_ms = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
        wait(t, if (ran_ms < 60_000) 2_000 else 5_000);
    }
}
