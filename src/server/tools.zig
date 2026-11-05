//! The built-in tools, run for real in the workspace's folder:
//!
//!   read_file  {"path": "src/a.zig", "lines": "10-20"}
//!   list_dir   {"path": "src"}
//!   grep       {"pattern": "fn main", "path": "src"}
//!   edit_file  {"path", "old_string", "new_string"} (one exact replacement;
//!              an empty old_string creates the file), or the mock's
//!              "// src/a.zig\n-old line\n+new line"
//!   bash       {"command": "..."}, or the command line itself (bash -c, or
//!              cmd.exe /c without bash)
//!
//! Paths are relative to the folder and cannot leave it ("..", absolute
//! paths and drive letters are refused). A call runs on its own task, so
//! the agent loop goes on; `cancel` kills a command and what it started
//! (a Windows job object, a process group elsewhere).

const std = @import("std");
const protocol = @import("protocol");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The most output a tool returns to the model.
pub const max_output = 16 * 1024;

pub fn isBuiltin(name: []const u8) bool {
    const names = [_][]const u8{ "read_file", "list_dir", "grep", "edit_file", "bash" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The environment of what the worker starts (commands, MCP servers): the
/// worker's own, without its secrets (the providers' keys, the server's
/// token): a command or a third-party MCP server must not read them. null:
/// inherited (tests).
pub var child_environ: ?*const std.process.Environ.Map = null;

/// What `child_environ` leaves out.
pub const secret_vars = [_][]const u8{
    "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY", "DEEPSEEK_API_KEY",
    "GEMINI_API_KEY",    "GOOGLE_API_KEY",       "AGENT_TOKEN",
};

/// `environ` without the secrets.
pub fn withoutSecrets(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !*std.process.Environ.Map {
    const m = try gpa.create(std.process.Environ.Map);
    m.* = try environ.clone(gpa);
    for (secret_vars) |name| _ = m.orderedRemove(name);
    return m;
}

pub const Result = struct {
    output: []const u8,
    failed: bool = false,
    /// Images it returned (MCP tools).
    images: []const protocol.types.Image = &.{},
};

/// One tool call running on its own task. Everything it allocates is in
/// its arena: copy the result before `finish`.
pub const Job = struct {
    backing: Allocator,
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,
    io: Io,
    root: []const u8,
    name: []const u8,
    input: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    result: Result = .{ .output = "" },
    /// The command's process tree (bash), while it runs.
    lock: Io.Mutex = .init,
    kill_handle: ?KillHandle = null,
    future: Io.Future(void) = undefined,

    /// `backing` must be thread-safe: the job allocates on its own task.
    pub fn start(backing: Allocator, io: Io, root: []const u8, name: []const u8, input: []const u8) !*Job {
        const j = try backing.create(Job);
        j.* = .{
            .backing = backing,
            .arena = .init(backing),
            .gpa = undefined,
            .io = io,
            .root = "",
            .name = "",
            .input = "",
        };
        errdefer j.arena.deinit();
        j.gpa = j.arena.allocator();
        j.root = try j.gpa.dupe(u8, root);
        j.name = try j.gpa.dupe(u8, name);
        j.input = try j.gpa.dupe(u8, input);
        j.future = try io.concurrent(run, .{j});
        return j;
    }

    /// Waits for the end (immediate when `isDone`), and frees the job.
    pub fn finish(j: *Job) void {
        j.future.await(j.io);
        j.arena.deinit();
        j.backing.destroy(j);
    }

    pub fn isDone(j: *Job) bool {
        return j.done.load(.acquire);
    }

    /// Kills the command (if any). The job still finishes (soon), marked failed.
    pub fn cancel(j: *Job) void {
        j.cancelled.store(true, .release);
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        if (j.kill_handle) |h| h.kill();
    }

    fn run(j: *Job) void {
        j.result = execute(j) catch |err| .{ .output = std.fmt.allocPrint(j.gpa, "{s} failed: {t}", .{ j.name, err }) catch "failed", .failed = true };
        if (j.cancelled.load(.acquire)) j.result.failed = true;
        j.done.store(true, .release);
    }
};

fn execute(j: *Job) !Result {
    const io = j.io;
    var root = try Io.Dir.cwd().openDir(io, j.root, .{ .iterate = true });
    defer root.close(io);
    const eq = std.mem.eql;
    if (eq(u8, j.name, "bash")) return runCommand(j);
    if (eq(u8, j.name, "edit_file")) {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, j.input, " \t\r\n"), "{")) return editJson(j.gpa, io, root, j.input);
        return editFile(j.gpa, io, root, j.input);
    }
    const Args = struct { path: []const u8 = ".", lines: ?[]const u8 = null, pattern: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, j.gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    const path = safePath(args.path) orelse return refusedPath(j.gpa, args.path);
    if (eq(u8, j.name, "read_file")) return readFile(j.gpa, io, root, path, args.lines);
    if (eq(u8, j.name, "list_dir")) return listDir(j.gpa, io, root, path);
    if (eq(u8, j.name, "grep")) return grep(j.gpa, io, root, path, args.pattern);
    return .{ .output = "unknown tool", .failed = true };
}

/// A path inside the folder, or null.
pub fn safePath(path: []const u8) ?[]const u8 {
    if (path.len == 0) return ".";
    if (std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, ':') != null) return null;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return null;
    }
    return path;
}

fn refusedPath(gpa: Allocator, path: []const u8) Result {
    return .{ .output = std.fmt.allocPrint(gpa, "'{s}' is outside the workspace folder", .{path}) catch "outside the workspace", .failed = true };
}

/// Output with a note when it was cut.
fn capped(gpa: Allocator, text: []const u8) []const u8 {
    if (text.len <= max_output) return text;
    var end: usize = max_output;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(gpa, "{s}\n... ({d} more bytes)", .{ text[0..end], text.len - end }) catch text[0..end];
}

fn readFile(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8, lines: ?[]const u8) !Result {
    const data = root.readFileAlloc(io, path, gpa, .limited(4 << 20)) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}", .{ path, err }),
        .failed = true,
    };
    var first: usize = 1;
    var last: usize = std.math.maxInt(usize);
    // "" (sent by some models for "no range"): the whole file
    if (lines) |l| if (std.mem.trim(u8, l, " ").len > 0) {
        var it = std.mem.splitScalar(u8, l, '-');
        first = std.fmt.parseInt(usize, std.mem.trim(u8, it.next() orelse "", " "), 10) catch 1;
        last = std.fmt.parseInt(usize, std.mem.trim(u8, it.next() orelse "", " "), 10) catch first;
    };
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    var n: usize = 1;
    while (it.next()) |line| : (n += 1) {
        if (n < first) continue;
        if (n > last) break;
        try out.print(gpa, "{d: <5} {s}\n", .{ n, std.mem.trimEnd(u8, line, "\r") });
        if (out.items.len > max_output) break;
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "(no lines in that range)");
    return .{ .output = capped(gpa, out.items) };
}

fn listDir(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8) !Result {
    var dir = root.openDir(io, path, .{ .iterate = true }) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot open {s}: {t}", .{ path, err }),
        .failed = true,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const name = if (entry.kind == .directory) try std.fmt.allocPrint(gpa, "{s}/", .{entry.name}) else try gpa.dupe(u8, entry.name);
        try names.append(gpa, name);
        if (names.items.len >= 1000) break;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    const out = try std.mem.join(gpa, "\n", names.items);
    return .{ .output = capped(gpa, if (out.len == 0) "(empty)" else out) };
}

fn skipDir(name: []const u8) bool {
    const skip = [_][]const u8{ ".git", ".zig-cache", "zig-out", "node_modules", ".vs", "build", "target" };
    for (skip) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn grep(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8, pattern: []const u8) !Result {
    if (pattern.len == 0) return .{ .output = "no pattern", .failed = true };
    var out: std.ArrayList(u8) = .empty;
    var matches: usize = 0;
    // a file
    const is_file = if (root.statFile(io, path, .{})) |st| st.kind != .directory else |_| false;
    if (is_file) {
        try grepFile(gpa, io, root, path, pattern, &out, &matches);
        return .{ .output = capped(gpa, if (out.items.len == 0) "no match" else out.items) };
    }
    var dir = root.openDir(io, path, .{ .iterate = true }) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot open {s}: {t}", .{ path, err }),
        .failed = true,
    };
    defer dir.close(io);
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (matches >= 100) break;
        switch (entry.kind) {
            .directory => if (!skipDir(entry.basename)) try walker.enter(io, entry),
            .file => {
                const rel = if (std.mem.eql(u8, path, ".")) try gpa.dupe(u8, entry.path) else try std.fs.path.join(gpa, &.{ path, entry.path });
                try grepFile(gpa, io, root, rel, pattern, &out, &matches);
            },
            else => {},
        }
    }
    if (matches >= 100) try out.appendSlice(gpa, "... (first 100 matches)\n");
    return .{ .output = capped(gpa, if (out.items.len == 0) "no match" else out.items) };
}

fn grepFile(gpa: Allocator, io: Io, root: Io.Dir, rel: []const u8, pattern: []const u8, out: *std.ArrayList(u8), matches: *usize) !void {
    const data = root.readFileAlloc(io, rel, gpa, .limited(1 << 20)) catch return;
    defer gpa.free(data);
    if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 4096)], 0) != null) return; // binary
    var it = std.mem.splitScalar(u8, data, '\n');
    var n: usize = 1;
    while (it.next()) |line| : (n += 1) {
        if (std.mem.indexOf(u8, line, pattern) == null) continue;
        const text = std.mem.trim(u8, line, " \t\r");
        try out.print(gpa, "{s}:{d}: {s}\n", .{ rel, n, text[0..@min(text.len, 200)] });
        matches.* += 1;
        if (matches.* >= 100) return;
    }
}

/// {"path", "old_string", "new_string"}: a real model's edit.
fn editJson(gpa: Allocator, io: Io, root: Io.Dir, input: []const u8) !Result {
    const Args = struct { path: []const u8 = "", old_string: []const u8 = "", new_string: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    const path = safePath(args.path) orelse return refusedPath(gpa, args.path);
    if (args.old_string.len == 0) {
        // a new file (not over an existing one)
        if (root.statFile(io, path, .{})) |_| {
            return .{ .output = try std.fmt.allocPrint(gpa, "{s} exists: give the text to replace", .{path}), .failed = true };
        } else |_| {}
        if (std.fs.path.dirname(path)) |dir| try root.createDirPath(io, dir);
        try root.writeFile(io, .{ .sub_path = path, .data = args.new_string });
        return .{ .output = try std.fmt.allocPrint(gpa, "created {s} ({d} bytes)", .{ path, args.new_string.len }) };
    }
    return replaceOnce(gpa, io, root, path, args.old_string, args.new_string);
}

/// "// path[, anything]" then "-" lines (the old text) and "+" lines (the new).
fn editFile(gpa: Allocator, io: Io, root: Io.Dir, input: []const u8) !Result {
    var lines = std.mem.splitScalar(u8, input, '\n');
    const head = std.mem.trim(u8, lines.next() orelse "", " \r");
    if (!std.mem.startsWith(u8, head, "//")) return .{ .output = "the first line must be: // path", .failed = true };
    const rest = std.mem.trim(u8, head[2..], " ");
    const raw_path = std.mem.trim(u8, rest[0 .. std.mem.indexOfScalar(u8, rest, ',') orelse rest.len], " ");
    const path = safePath(raw_path) orelse return refusedPath(gpa, raw_path);
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    while (lines.next()) |l0| {
        const l = std.mem.trimEnd(u8, l0, "\r");
        if (l.len == 0) continue;
        const target = switch (l[0]) {
            '-' => &old,
            '+' => &new,
            else => continue,
        };
        if (target.items.len > 0) try target.append(gpa, '\n');
        try target.appendSlice(gpa, l[1..]);
    }
    if (old.items.len == 0) return .{ .output = "no '-' lines: nothing to replace", .failed = true };
    return replaceOnce(gpa, io, root, path, old.items, new.items);
}

fn replaceOnce(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8, old: []const u8, new: []const u8) !Result {
    const data = root.readFileAlloc(io, path, gpa, .limited(8 << 20)) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}", .{ path, err }),
        .failed = true,
    };
    // the file may use \r\n: compare with the same line ends
    const crlf = std.mem.indexOf(u8, data, "\r\n") != null;
    const old_text = if (crlf and std.mem.indexOf(u8, old, "\r\n") == null) try std.mem.replaceOwned(u8, gpa, old, "\n", "\r\n") else old;
    const new_text = if (crlf and std.mem.indexOf(u8, new, "\r\n") == null) try std.mem.replaceOwned(u8, gpa, new, "\n", "\r\n") else new;
    const count = std.mem.count(u8, data, old_text);
    if (count != 1) return .{
        .output = try std.fmt.allocPrint(gpa, "the old text is found {d} times in {s} (it must be exactly once): nothing changed", .{ count, path }),
        .failed = true,
    };
    const updated = try std.mem.replaceOwned(u8, gpa, data, old_text, new_text);
    try root.writeFile(io, .{ .sub_path = path, .data = updated });
    return .{ .output = try std.fmt.allocPrint(gpa, "1 edit applied to {s}", .{path}) };
}

// ---------------------------------------------------------------------------
//  Commands
// ---------------------------------------------------------------------------

fn runCommand(j: *Job) !Result {
    const io = j.io;
    const gpa = j.gpa;
    // a real model sends {"command": "..."}; the mock, the command itself
    var command: []const u8 = j.input;
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, j.input, " \t\r\n"), "{")) {
        const Args = struct { command: []const u8 = "" };
        const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .output = "the input is not the JSON this tool expects", .failed = true };
        if (args.command.len == 0) return .{ .output = "no command", .failed = true };
        command = args.command;
    }
    const script = try std.fmt.allocPrint(gpa, "exec 2>&1\n{s}", .{command});
    const cmd_line = try std.fmt.allocPrint(gpa, "({s}) 2>&1", .{command});
    const shells = [_][]const []const u8{
        &.{ "bash", "-c", script },
        &.{ "cmd.exe", "/d", "/s", "/c", cmd_line },
    };
    var child: std.process.Child = undefined;
    var started = false;
    for (shells) |argv| {
        child = std.process.spawn(io, .{
            .environ_map = child_environ,
            .argv = argv,
            .cwd = .{ .path = j.root },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .start_suspended = builtin.os.tag == .windows,
            .create_no_window = true,
            .pgid = if (builtin.os.tag == .windows) null else 0,
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        started = true;
        break;
    }
    if (!started) return .{ .output = "no shell found (bash or cmd.exe)", .failed = true };

    {
        j.lock.lockUncancelable(io);
        defer j.lock.unlock(io);
        j.kill_handle = KillHandle.init(&child);
        if (j.cancelled.load(.acquire)) if (j.kill_handle) |h| h.kill();
    }
    defer {
        j.lock.lockUncancelable(io);
        if (j.kill_handle) |h| h.deinit();
        j.kill_handle = null;
        j.lock.unlock(io);
    }

    // all the output, kept up to a limit (the rest is read and dropped, or
    // the command would block on a full pipe)
    var out: std.ArrayList(u8) = .empty;
    var dropped: usize = 0;
    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        if (out.items.len < max_output) {
            try out.appendSlice(gpa, chunk[0..n]);
        } else dropped += n;
    }
    const term = try child.wait(io);
    const code: u32 = switch (term) {
        .exited => |c| c,
        else => 255,
    };
    var text: []const u8 = std.mem.trimEnd(u8, out.items, " \r\n");
    if (dropped > 0) text = try std.fmt.allocPrint(gpa, "{s}\n... ({d} more bytes)", .{ text, dropped });
    if (j.cancelled.load(.acquire)) text = try std.fmt.allocPrint(gpa, "{s}\n[stopped]", .{text});
    if (code != 0) text = try std.fmt.allocPrint(gpa, "{s}\n[exit code {d}]", .{ text, code });
    if (text.len == 0) text = "(no output)";
    return .{ .output = capped(gpa, text), .failed = code != 0 };
}

/// Kills a process and the processes it started.
pub const KillHandle = if (builtin.os.tag == .windows) struct {
    job: *anyopaque,

    pub fn init(child: *std.process.Child) ?KillHandle {
        // started suspended: in the job before it can start anything
        defer _ = ResumeThread(child.thread_handle);
        const job = CreateJobObjectW(null, null) orelse return null;
        if (AssignProcessToJobObject(job, child.id.?) == 0) {
            _ = CloseHandle(job);
            return null;
        }
        return .{ .job = job };
    }
    pub fn kill(h: KillHandle) void {
        _ = TerminateJobObject(h.job, 1);
    }
    pub fn deinit(h: KillHandle) void {
        _ = CloseHandle(h.job);
    }
} else struct {
    pid: std.posix.pid_t,

    pub fn init(child: *std.process.Child) ?KillHandle {
        return .{ .pid = child.id.? };
    }
    pub fn kill(h: KillHandle) void {
        std.posix.kill(-h.pid, .KILL) catch {};
    }
    pub fn deinit(_: KillHandle) void {}
};

extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn AssignProcessToJobObject(job: *anyopaque, process: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn TerminateJobObject(job: *anyopaque, exit_code: u32) callconv(.winapi) i32;
extern "kernel32" fn ResumeThread(thread: *anyopaque) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(handle: *anyopaque) callconv(.winapi) i32;

// ---------------------------------------------------------------------------
//  Tests
// ---------------------------------------------------------------------------

fn runTool(gpa: Allocator, root: []const u8, name: []const u8, input: []const u8) !Result {
    const j = try Job.start(std.testing.allocator, std.testing.io, root, name, input);
    j.future.await(std.testing.io);
    const r: Result = .{ .output = try gpa.dupe(u8, j.result.output), .failed = j.result.failed };
    j.finish();
    return r;
}

test "paths stay in the folder" {
    try std.testing.expect(safePath("src/a.zig") != null);
    try std.testing.expect(safePath("../x") == null);
    try std.testing.expect(safePath("a/../../x") == null);
    try std.testing.expect(safePath("C:\\Windows") == null);
    try std.testing.expect(safePath("/etc/passwd") == null);
}

test "the tools, for real, in a temporary folder" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const a = 1;\nfn main() void {}\nconst b = 2;\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);

    const ls = try runTool(gpa, root, "list_dir", "{}");
    try std.testing.expectEqualStrings("src/", ls.output);
    const rd = try runTool(gpa, root, "read_file", "{\"path\": \"src/a.zig\", \"lines\": \"2-3\"}");
    try std.testing.expectEqualStrings("2     fn main() void {}\n3     const b = 2;\n", rd.output);
    const all = try runTool(gpa, root, "read_file", "{\"path\": \"src/a.zig\", \"lines\": \"\"}");
    try std.testing.expect(std.mem.indexOf(u8, all.output, "3     const b = 2;") != null); // "": every line
    const gr = try runTool(gpa, root, "grep", "{\"pattern\": \"fn main\"}");
    try std.testing.expect(std.mem.indexOf(u8, gr.output, "a.zig:2: fn main() void {}") != null);
    const out = try runTool(gpa, root, "read_file", "{\"path\": \"../secret\"}");
    try std.testing.expect(out.failed);

    const ed = try runTool(gpa, root, "edit_file", "// src/a.zig, line 3\n-const b = 2;\n+const b = 3;");
    try std.testing.expect(!ed.failed);
    const after = try tmp.dir.readFileAlloc(io, "src/a.zig", gpa, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, after, "const b = 3;") != null);
    const twice = try runTool(gpa, root, "edit_file", "// src/a.zig\n-const\n+var");
    try std.testing.expect(twice.failed); // "const" is there twice

    // a real model's forms
    const created = try runTool(gpa, root, "edit_file", "{\"path\": \"new/b.txt\", \"old_string\": \"\", \"new_string\": \"one\\ntwo\"}");
    try std.testing.expect(!created.failed);
    const ej = try runTool(gpa, root, "edit_file", "{\"path\": \"new/b.txt\", \"old_string\": \"two\", \"new_string\": \"2\"}");
    try std.testing.expect(!ej.failed);
    try std.testing.expectEqualStrings("one\n2", try tmp.dir.readFileAlloc(io, "new/b.txt", gpa, .unlimited));
    const again = try runTool(gpa, root, "edit_file", "{\"path\": \"new/b.txt\", \"old_string\": \"\", \"new_string\": \"x\"}");
    try std.testing.expect(again.failed); // no overwrite by "create"
    const shj = try runTool(gpa, root, "bash", "{\"command\": \"echo from json\"}");
    try std.testing.expectEqualStrings("from json", shj.output);

    const sh = try runTool(gpa, root, "bash", "echo hello && exit 3");
    try std.testing.expect(sh.failed);
    try std.testing.expect(std.mem.indexOf(u8, sh.output, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh.output, "[exit code 3]") != null);
}

test "a command can be stopped" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const t0 = Io.Clock.awake.now(io);
    const j = try Job.start(std.testing.allocator, io, root, "bash", "sleep 30");
    try io.sleep(.fromMilliseconds(500), .awake);
    j.cancel();
    j.future.await(io);
    const took = t0.durationTo(Io.Clock.awake.now(io));
    try std.testing.expect(took.nanoseconds < 10 * std.time.ns_per_s);
    try std.testing.expect(j.result.failed);
    j.finish();
}

test "what the worker starts does not get the keys" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/bin");
    try env.put("GEMINI_API_KEY", "secret");
    try env.put("ANTHROPIC_AUTH_TOKEN", "secret");
    const clean = try withoutSecrets(a, &env);
    try std.testing.expectEqualStrings("/bin", clean.get("PATH").?);
    try std.testing.expect(clean.get("GEMINI_API_KEY") == null);
    try std.testing.expect(clean.get("ANTHROPIC_AUTH_TOKEN") == null);
}
