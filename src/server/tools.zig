//! The built-in tools, run for real in the workspace's folder:
//!
//!   read_file  {"path": "src/a.zig", "lines": "10-20"}
//!   list_dir   {"path": "src"}
//!   grep       {"pattern": "fn main", "path": "src"}
//!   glob       {"pattern": "src/**/*.zig", "path": "."}: the files whose
//!              path matches (a pattern without "/" matches names at any depth)
//!   web_fetch  {"url": "https://...", "start": 0}: a page as text (HTML
//!              made readable), 16 KB at a time; needs no folder
//!   web_search {"query": "...", "max_results": 5, ...}: Tavily's results
//!              (needs TAVILY_API_KEY, or TAVILY_API); needs no folder
//!   ssh        {"host": "web1", "command": "..."}: a command on a host the
//!              user set up (Job.startSsh: the host, its secret), through the
//!              system's OpenSSH client
//!   ssh_upload   {"host", "local_path", "remote_path"}: a file or folder of
//!   ssh_download {"host", "remote_path", "local_path"}: the workspace to the
//!              host, or back (scp; its local side stays in the folder)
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
    const names = [_][]const u8{ "read_file", "list_dir", "grep", "glob", "edit_file", "bash", "web_fetch", "web_search" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// ssh and its file transfers (they run on a host the user set up).
pub fn isRemote(name: []const u8) bool {
    return std.mem.eql(u8, name, "ssh") or isTransfer(name);
}

pub fn isTransfer(name: []const u8) bool {
    return std.mem.eql(u8, name, "ssh_upload") or std.mem.eql(u8, name, "ssh_download");
}

/// A built-in tool that works in the workspace's folder (all but the web's).
pub fn needsFolder(name: []const u8) bool {
    return isBuiltin(name) and !std.mem.eql(u8, name, "web_fetch") and !std.mem.eql(u8, name, "web_search");
}

/// web_search: Tavily's key (none: the tool is not offered) and address.
/// The worker sets them from its environment (TAVILY_API_KEY, or
/// TAVILY_API; TAVILY_BASE_URL for tests and proxies).
pub var search_key: []const u8 = "";
pub var search_url: []const u8 = "https://api.tavily.com";

pub fn searchFromEnv(environ: *const std.process.Environ.Map) void {
    search_key = environ.get("TAVILY_API_KEY") orelse environ.get("TAVILY_API") orelse "";
    if (environ.get("TAVILY_BASE_URL")) |u| search_url = u;
}

/// The environment of what the worker starts (commands, MCP servers): the
/// worker's own, without its secrets (the providers' keys, the server's
/// token): a command or a third-party MCP server must not read them. null:
/// inherited (tests).
pub var child_environ: ?*const std.process.Environ.Map = null;

/// What `child_environ` leaves out.
pub const secret_vars = [_][]const u8{
    "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY", "DEEPSEEK_API_KEY",
    "GEMINI_API_KEY",    "GOOGLE_API_KEY",       "AGENT_TOKEN",          "TAVILY_API_KEY",
    "TAVILY_API",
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
    /// ssh: the host to run on, with its secret.
    ssh: ?SshTarget = null,
    /// The command's process tree (bash), while it runs.
    lock: Io.Mutex = .init,
    kill_handle: ?KillHandle = null,
    future: Io.Future(void) = undefined,

    /// `backing` must be thread-safe: the job allocates on its own task.
    pub fn start(backing: Allocator, io: Io, root: []const u8, name: []const u8, input: []const u8) !*Job {
        return startWith(backing, io, root, name, input, null);
    }

    /// The `ssh` tool on `target` (`input`: {"command": ...}, or {"host",
    /// "command"}).
    pub fn startSsh(backing: Allocator, io: Io, target: SshTarget, input: []const u8) !*Job {
        return startWith(backing, io, "", "ssh", input, target);
    }

    /// ssh, ssh_upload or ssh_download (`root`: the workspace folder, the
    /// local side of a transfer).
    pub fn startRemote(backing: Allocator, io: Io, name: []const u8, root: []const u8, target: SshTarget, input: []const u8) !*Job {
        return startWith(backing, io, root, name, input, target);
    }

    fn startWith(backing: Allocator, io: Io, root: []const u8, name: []const u8, input: []const u8, ssh: ?SshTarget) !*Job {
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
        if (ssh) |t| j.ssh = try t.dupe(j.gpa);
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
    if (std.mem.eql(u8, j.name, "web_fetch")) return webFetch(j);
    if (std.mem.eql(u8, j.name, "web_search")) return webSearch(j);
    if (std.mem.eql(u8, j.name, "ssh")) return runSsh(j);
    if (std.mem.eql(u8, j.name, "ssh_upload") or std.mem.eql(u8, j.name, "ssh_download")) return runScp(j);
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
    if (eq(u8, j.name, "glob")) return glob(j.gpa, io, root, path, args.pattern);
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

// ---------------------------------------------------------------------------
//  glob
// ---------------------------------------------------------------------------

/// The most paths glob returns.
const max_glob = 500;

fn glob(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8, pattern0: []const u8) !Result {
    const pattern = std.mem.trim(u8, pattern0, " ");
    if (pattern.len == 0) return .{ .output = "no pattern", .failed = true };
    if (safePath(pattern) == null) return .{ .output = "the pattern must be relative to the folder (no \"..\", no drive)", .failed = true };
    var patterns: std.ArrayList([]const u8) = .empty;
    try expandBraces(gpa, pattern, &patterns);
    var dir = root.openDir(io, path, .{ .iterate = true }) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot open {s}: {t}", .{ path, err }),
        .failed = true,
    };
    defer dir.close(io);
    var found: std.ArrayList([]const u8) = .empty;
    var more = false;
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (!skipDir(entry.basename)) try walker.enter(io, entry),
            .file, .sym_link => {
                const rel = try gpa.dupe(u8, entry.path);
                std.mem.replaceScalar(u8, rel, '\\', '/');
                for (patterns.items) |p| {
                    // no "/": a name, in any folder (as in .gitignore)
                    const subject = if (std.mem.indexOfScalar(u8, p, '/') == null) std.fs.path.basenamePosix(rel) else rel;
                    if (!globMatch(p, subject)) continue;
                    if (found.items.len >= max_glob) {
                        more = true;
                    } else {
                        const shown = if (std.mem.eql(u8, path, ".")) rel else try std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/\\"), rel });
                        try found.append(gpa, shown);
                    }
                    break;
                }
            },
            else => {},
        }
        if (more) break;
    }
    if (found.items.len == 0) return .{ .output = "no file matches" };
    std.mem.sort([]const u8, found.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (found.items) |f| try out.print(gpa, "{s}\n", .{f});
    if (more) try out.print(gpa, "... (the first {d} files: give a narrower pattern or path)\n", .{max_glob});
    return .{ .output = capped(gpa, out.items) };
}

/// "src/{a,b}/*.{c,h}": one pattern per choice.
fn expandBraces(gpa: Allocator, pattern: []const u8, out: *std.ArrayList([]const u8)) !void {
    const open = std.mem.indexOfScalar(u8, pattern, '{') orelse return out.append(gpa, pattern);
    const close = std.mem.indexOfScalarPos(u8, pattern, open, '}') orelse return out.append(gpa, pattern);
    var it = std.mem.splitScalar(u8, pattern[open + 1 .. close], ',');
    while (it.next()) |choice| {
        if (out.items.len >= 64) return;
        try expandBraces(gpa, try std.mem.concat(gpa, u8, &.{ pattern[0..open], choice, pattern[close + 1 ..] }), out);
    }
}

/// `*`: any characters but "/"; `?`: one; `**`: any folders (none too).
/// Not case-sensitive on Windows (neither are its file names).
pub fn globMatch(p: []const u8, s: []const u8) bool {
    if (p.len == 0) return s.len == 0;
    if (std.mem.startsWith(u8, p, "**")) {
        var rest = p[2..];
        if (rest.len == 0) return true;
        if (rest[0] == '/') rest = rest[1..];
        if (globMatch(rest, s)) return true;
        for (s, 0..) |c, i| {
            if (c == '/' and globMatch(rest, s[i + 1 ..])) return true;
        }
        return false;
    }
    switch (p[0]) {
        '*' => {
            var i: usize = 0;
            while (true) : (i += 1) {
                if (globMatch(p[1..], s[i..])) return true;
                if (i >= s.len or s[i] == '/') return false;
            }
        },
        '?' => return s.len > 0 and s[0] != '/' and globMatch(p[1..], s[1..]),
        else => {
            if (s.len == 0) return false;
            const same = if (builtin.os.tag == .windows) std.ascii.toLower(p[0]) == std.ascii.toLower(s[0]) else p[0] == s[0];
            return same and globMatch(p[1..], s[1..]);
        },
    }
}

// ---------------------------------------------------------------------------
//  web_fetch
// ---------------------------------------------------------------------------

/// The most a page may weigh (as sent, before it is made text).
const max_page = 5 << 20;
/// A fetch that takes longer stops.
const fetch_seconds = 30;

const Page = struct {
    status: u16 = 0,
    content_type: []const u8 = "",
    /// The address it came from in the end (after redirects).
    url: []const u8 = "",
    body: []const u8 = "",
};

fn webFetch(j: *Job) !Result {
    const gpa = j.gpa;
    const Args = struct { url: []const u8 = "", start: usize = 0 };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"url\": \"https://...\"}", .failed = true };
    const url = std.mem.trim(u8, args.url, " \t\r\n");
    if (!std.ascii.startsWithIgnoreCase(url, "http://") and !std.ascii.startsWithIgnoreCase(url, "https://"))
        return .{ .output = "only http:// and https:// addresses", .failed = true };
    // on its own task: a stop, or the time limit, cancels it
    var done: std.atomic.Value(bool) = .init(false);
    var future = try j.io.concurrent(fetchPage, .{ gpa, j.io, url, &done });
    const late = waitDone(j, &done);
    const page = future.cancel(j.io) catch |err| {
        if (late) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: no answer within {d} s", .{ url, fetch_seconds }), .failed = true };
        if (err == error.Canceled) return .{ .output = "stopped", .failed = true };
        if (err == error.StreamTooLong) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: larger than {d} MB", .{ url, max_page >> 20 }), .failed = true };
        return .{ .output = try std.fmt.allocPrint(gpa, "{s}: {t}", .{ url, err }), .failed = true };
    };
    if (page.status >= 400) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: HTTP {d}\n{s}", .{ page.url, page.status, pageText(gpa, page)[0..@min(pageText(gpa, page).len, 2000)] }), .failed = true };
    const ct = page.content_type;
    const texty = ct.len == 0 or std.ascii.startsWithIgnoreCase(ct, "text/") or std.ascii.findIgnoreCase(ct, "json") != null or
        std.ascii.findIgnoreCase(ct, "xml") != null or std.ascii.findIgnoreCase(ct, "javascript") != null;
    if (!texty) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: {s} ({d} bytes) is not text", .{ page.url, ct, page.body.len }), .failed = true };
    const text = pageText(gpa, page);
    return .{ .output = try pageSlice(gpa, page, text, args.start) };
}

/// Until a request on its own task is done, the job is stopped, or the time
/// limit is past (true: late). The caller then cancels the task.
fn waitDone(j: *Job, done: *std.atomic.Value(bool)) bool {
    const t0 = Io.Clock.awake.now(j.io);
    while (!done.load(.acquire)) {
        if (j.cancelled.load(.acquire)) return false;
        if (t0.durationTo(Io.Clock.awake.now(j.io)).nanoseconds > fetch_seconds * std.time.ns_per_s) return true;
        j.io.sleep(.fromMilliseconds(20), .awake) catch return false;
    }
    return false;
}

fn fetchPage(gpa: Allocator, io: Io, url: []const u8, done: *std.atomic.Value(bool)) anyerror!Page {
    defer done.store(true, .release);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .redirect_behavior = .init(5),
        .keep_alive = false,
        .headers = .{ .user_agent = .{ .override = "AgentStudio/1.0 (web_fetch)" } },
        .extra_headers = &.{.{ .name = "accept", .value = "text/html,text/plain,application/json,application/xml;q=0.9,*/*;q=0.5" }},
    });
    defer req.deinit();
    try req.sendBodiless();
    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    // (the head's bytes are not valid once the body is read)
    var page: Page = .{
        .status = @intFromEnum(response.head.status),
        .content_type = try gpa.dupe(u8, response.head.content_type orelse ""),
        .url = try std.fmt.allocPrint(gpa, "{f}", .{req.uri.fmt(.{ .scheme = true, .authority = true, .path = true, .query = true })}),
    };
    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
    page.body = r.allocRemaining(gpa, .limited(max_page)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse err,
        else => |e| return e,
    };
    return page;
}

fn isHtml(page: Page) bool {
    if (std.ascii.findIgnoreCase(page.content_type, "html") != null) return true;
    if (page.content_type.len > 0) return false;
    const head = std.mem.trimStart(u8, page.body[0..@min(page.body.len, 512)], " \t\r\n");
    return std.ascii.startsWithIgnoreCase(head, "<!doctype html") or std.ascii.startsWithIgnoreCase(head, "<html");
}

/// What the model reads of a page: HTML made readable, other text as it is.
fn pageText(gpa: Allocator, page: Page) []const u8 {
    if (!isHtml(page)) return page.body;
    return htmlToText(gpa, page.body, page.url) catch page.body;
}

/// `max_output` bytes of `text` from `start`, under a line that says where
/// they are (and how to read on).
fn pageSlice(gpa: Allocator, page: Page, text: []const u8, start0: usize) ![]const u8 {
    var start = @min(start0, text.len);
    while (start > 0 and start < text.len and (text[start] & 0xC0) == 0x80) start -= 1;
    var end = @min(text.len, start + max_output);
    while (end < text.len and end > start and (text[end] & 0xC0) == 0x80) end -= 1;
    var out: std.ArrayList(u8) = .empty;
    try out.print(gpa, "{s} · {s} · {d} characters", .{ page.url, if (page.content_type.len > 0) page.content_type else "?", text.len });
    if (start > 0 or end < text.len) try out.print(gpa, " · characters {d}-{d}", .{ start, end });
    try out.appendSlice(gpa, "\n\n");
    try out.appendSlice(gpa, text[start..end]);
    if (end < text.len) try out.print(gpa, "\n\n... more: call web_fetch again with \"start\": {d}", .{end});
    return out.items;
}

// ---------------------------------------------------------------------------
//  web_search (Tavily)
// ---------------------------------------------------------------------------

const SearchArgs = struct {
    query: []const u8 = "",
    max_results: u32 = 5,
    /// "general" or "news"
    topic: []const u8 = "general",
    /// "", "day", "week", "month", "year"
    time_range: []const u8 = "",
    /// "basic" (1 credit) or "advanced" (2: better snippets)
    depth: []const u8 = "basic",
    include_domains: []const []const u8 = &.{},
    exclude_domains: []const []const u8 = &.{},
};

/// What is sent to Tavily (its field names).
const TavilyRequest = struct {
    query: []const u8,
    max_results: u32,
    topic: []const u8,
    search_depth: []const u8,
    include_answer: bool = true,
    time_range: ?[]const u8 = null,
    include_domains: []const []const u8 = &.{},
    exclude_domains: []const []const u8 = &.{},
};

const TavilyResponse = struct {
    answer: ?[]const u8 = null,
    results: []const struct {
        title: []const u8 = "",
        url: []const u8 = "",
        content: []const u8 = "",
        published_date: ?[]const u8 = null,
    } = &.{},
};

const Reply = struct { status: u16 = 0, body: []const u8 = "" };

fn webSearch(j: *Job) !Result {
    const gpa = j.gpa;
    if (search_key.len == 0) return .{ .output = "web search is not set up: TAVILY_API_KEY is not set where the agent server runs", .failed = true };
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    const args = std.json.parseFromSliceLeaky(SearchArgs, gpa, j.input, opts) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"query\": \"...\"}", .failed = true };
    const query = std.mem.trim(u8, args.query, " \t\r\n");
    if (query.len == 0) return .{ .output = "no query", .failed = true };
    const known_range = for ([_][]const u8{ "day", "week", "month", "year" }) |r| {
        if (std.mem.eql(u8, r, args.time_range)) break true;
    } else false;
    const body = try std.json.Stringify.valueAlloc(gpa, TavilyRequest{
        .query = query,
        .max_results = std.math.clamp(args.max_results, 1, 10),
        .topic = if (std.mem.eql(u8, args.topic, "news")) "news" else "general",
        .search_depth = if (std.mem.eql(u8, args.depth, "advanced")) "advanced" else "basic",
        .time_range = if (known_range) args.time_range else null,
        .include_domains = args.include_domains,
        .exclude_domains = args.exclude_domains,
    }, .{ .emit_null_optional_fields = false });
    const url = try std.fmt.allocPrint(gpa, "{s}/search", .{std.mem.trimEnd(u8, search_url, "/")});
    var done: std.atomic.Value(bool) = .init(false);
    var future = try j.io.concurrent(postJson, .{ gpa, j.io, url, search_key, body, &done });
    const late = waitDone(j, &done);
    const reply = future.cancel(j.io) catch |err| {
        if (late) return .{ .output = try std.fmt.allocPrint(gpa, "web search: no answer within {d} s", .{fetch_seconds}), .failed = true };
        if (err == error.Canceled) return .{ .output = "stopped", .failed = true };
        return .{ .output = try std.fmt.allocPrint(gpa, "web search: {t}", .{err}), .failed = true };
    };
    if (reply.status != 200) {
        // {"detail": {"error": "..."}} or {"detail": "..."}
        const msg = std.mem.trim(u8, reply.body[0..@min(reply.body.len, 500)], " \r\n");
        return .{ .output = try std.fmt.allocPrint(gpa, "web search: HTTP {d} {s}", .{ reply.status, msg }), .failed = true };
    }
    const res = std.json.parseFromSliceLeaky(TavilyResponse, gpa, reply.body, opts) catch
        return .{ .output = "web search: the answer is not the JSON expected", .failed = true };
    return .{ .output = capped(gpa, try searchText(gpa, query, res)) };
}

/// The results as the model reads them: the summary, then each result.
fn searchText(gpa: Allocator, query: []const u8, res: TavilyResponse) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(gpa, "Search: {s}\n", .{query});
    if (res.answer) |a| if (a.len > 0) try out.print(gpa, "\nSummary (written by the search engine, check it against the results): {s}\n", .{a});
    if (res.results.len == 0) try out.appendSlice(gpa, "\nNo results.\n");
    for (res.results, 1..) |r, n| {
        try out.print(gpa, "\n{d}. {s}\n   {s}", .{ n, r.title, r.url });
        if (r.published_date) |d| if (d.len > 0) try out.print(gpa, "  ({s})", .{d});
        try out.print(gpa, "\n   {s}\n", .{std.mem.trim(u8, r.content, " \r\n")});
    }
    if (res.results.len > 0) try out.appendSlice(gpa, "\n(web_fetch reads a whole page)");
    return out.items;
}

fn postJson(gpa: Allocator, io: Io, url: []const u8, key: []const u8, body: []const u8, done: *std.atomic.Value(bool)) anyerror!Reply {
    defer done.store(true, .release);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    const auth = try std.fmt.allocPrint(gpa, "Bearer {s}", .{key});
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        // the key goes nowhere else
        .redirect_behavior = .unhandled,
        .headers = .{ .content_type = .{ .override = "application/json" }, .user_agent = .{ .override = "AgentStudio/1.0" } },
        .extra_headers = &.{.{ .name = "authorization", .value = auth }},
        .response_writer = &out.writer,
    });
    return .{ .status = @intFromEnum(res.status), .body = out.written() };
}

/// HTML to text the model reads well: the title, headings as "#", list
/// items as "-", links as [text](url), no scripts, styles or tags; the
/// entities decoded; blank lines at most two in a row.
pub fn htmlToText(gpa: Allocator, html: []const u8, base: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var href: ?[]const u8 = null;
    var i: usize = 0;
    // the title first
    if (findTagText(html, "title")) |t| {
        try out.appendSlice(gpa, "Title: ");
        try appendText(gpa, &out, t);
        try out.appendSlice(gpa, "\n\n");
    }
    // from the body when there is one
    if (std.ascii.findIgnoreCase(html, "<body")) |b| i = b;
    while (i < html.len) {
        const c = html[i];
        if (c != '<') {
            const next = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
            try appendText(gpa, &out, html[i..next]);
            i = next;
            continue;
        }
        if (std.mem.startsWith(u8, html[i..], "<!--")) {
            i = if (std.mem.indexOfPos(u8, html, i + 4, "-->")) |e| e + 3 else html.len;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, html, i, '>') orelse html.len;
        const tag = html[i + 1 .. close];
        i = @min(html.len, close + 1);
        const ending = tag.len > 0 and tag[0] == '/';
        const name_start: usize = if (ending) 1 else 0;
        var name_end = name_start;
        while (name_end < tag.len and (std.ascii.isAlphanumeric(tag[name_end]))) name_end += 1;
        var name_buf: [16]u8 = undefined;
        if (name_end - name_start > name_buf.len) continue;
        const name = std.ascii.lowerString(&name_buf, tag[name_start..name_end]);
        const eq = std.mem.eql;
        // their content is no text
        if (!ending and (eq(u8, name, "script") or eq(u8, name, "style") or eq(u8, name, "noscript") or eq(u8, name, "svg") or eq(u8, name, "template") or eq(u8, name, "head"))) {
            var end_tag_buf: [20]u8 = undefined;
            const end_tag = std.fmt.bufPrint(&end_tag_buf, "</{s}", .{name}) catch continue;
            i = if (std.ascii.findIgnoreCasePos(html, i, end_tag)) |e| (std.mem.indexOfScalarPos(u8, html, e, '>') orelse html.len - 1) + 1 else html.len;
            continue;
        }
        if (name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6') {
            try newlines(gpa, &out, 2);
            if (!ending) {
                for (0..name[1] - '0') |_| try out.append(gpa, '#');
                try out.append(gpa, ' ');
            }
        } else if (eq(u8, name, "li")) {
            if (!ending) {
                try newlines(gpa, &out, 1);
                try out.appendSlice(gpa, "- ");
            }
        } else if (eq(u8, name, "br")) {
            try out.append(gpa, '\n');
        } else if (eq(u8, name, "p") or eq(u8, name, "div") or eq(u8, name, "section") or eq(u8, name, "article") or eq(u8, name, "header") or
            eq(u8, name, "footer") or eq(u8, name, "ul") or eq(u8, name, "ol") or eq(u8, name, "table") or eq(u8, name, "blockquote") or
            eq(u8, name, "pre") or eq(u8, name, "nav") or eq(u8, name, "main") or eq(u8, name, "form") or eq(u8, name, "hr"))
        {
            try newlines(gpa, &out, 2);
        } else if (eq(u8, name, "tr") or eq(u8, name, "dt") or eq(u8, name, "dd")) {
            try newlines(gpa, &out, 1);
        } else if (eq(u8, name, "td") or eq(u8, name, "th")) {
            if (!ending) try out.appendSlice(gpa, " | ");
        } else if (eq(u8, name, "a")) {
            if (!ending) {
                href = linkOf(gpa, tag, base);
                if (href != null) try out.append(gpa, '[');
            } else if (href) |h| {
                // an empty link (an icon): nothing
                if (out.items.len > 0 and out.items[out.items.len - 1] == '[') {
                    out.items.len -= 1;
                } else try out.print(gpa, "]({s})", .{h});
                href = null;
            }
        }
    }
    // tidy: spaces at the ends of lines, three or more newlines
    var tidy: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    var blank: usize = 0;
    while (lines.next()) |line0| {
        const line = std.mem.trim(u8, line0, " \t");
        if (line.len == 0) {
            blank += 1;
            if (blank > 1 or tidy.items.len == 0) continue;
        } else blank = 0;
        try tidy.appendSlice(gpa, line);
        try tidy.append(gpa, '\n');
    }
    return std.mem.trim(u8, tidy.items, "\n");
}

fn newlines(gpa: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    var have: usize = 0;
    while (have < out.items.len and out.items[out.items.len - 1 - have] == '\n') have += 1;
    while (have < n) : (have += 1) try out.append(gpa, '\n');
}

/// Text between tags: the entities decoded, white space as one space.
fn appendText(gpa: Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ' and out.items[out.items.len - 1] != '\n') try out.append(gpa, ' ');
            i += 1;
            continue;
        }
        if (c == '&') {
            if (std.mem.indexOfScalarPos(u8, raw, i, ';')) |semi| if (semi - i <= 10) {
                if (entity(raw[i + 1 .. semi])) |cp| {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                    try out.appendSlice(gpa, if (cp == 0xA0) " " else buf[0..n]);
                    i = semi + 1;
                    continue;
                }
            };
        }
        try out.append(gpa, c);
        i += 1;
    }
}

fn entity(name: []const u8) ?u21 {
    if (name.len > 1 and name[0] == '#') {
        const v = if (name[1] == 'x' or name[1] == 'X') std.fmt.parseInt(u21, name[2..], 16) else std.fmt.parseInt(u21, name[1..], 10);
        return v catch null;
    }
    const table = [_]struct { []const u8, u21 }{
        .{ "amp", '&' },     .{ "lt", '<' },      .{ "gt", '>' },      .{ "quot", '"' },     .{ "apos", '\'' },
        .{ "nbsp", 0xA0 },   .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "hellip", 0x2026 }, .{ "copy", 0xA9 },
        .{ "rsquo", 0x2019 }, .{ "lsquo", 0x2018 }, .{ "rdquo", 0x201D }, .{ "ldquo", 0x201C }, .{ "middot", 0xB7 },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], name)) return e[1];
    return null;
}

/// The text of the first <name> element (not decoded).
fn findTagText(html: []const u8, comptime name: []const u8) ?[]const u8 {
    const open = std.ascii.findIgnoreCase(html, "<" ++ name) orelse return null;
    const start = (std.mem.indexOfScalarPos(u8, html, open, '>') orelse return null) + 1;
    const end = std.ascii.findIgnoreCasePos(html, start, "</" ++ name) orelse return null;
    return std.mem.trim(u8, html[start..end], " \t\r\n");
}

/// The address of a link (`tag`: what is inside <a ...>), made absolute;
/// null: none worth showing (an anchor in the page, javascript:).
fn linkOf(gpa: Allocator, tag: []const u8, base: []const u8) ?[]const u8 {
    const at = std.ascii.findIgnoreCase(tag, "href=") orelse return null;
    var v = tag[at + 5 ..];
    if (v.len == 0) return null;
    const value = if (v[0] == '"' or v[0] == '\'') blk: {
        const q = v[0];
        v = v[1..];
        break :blk v[0 .. std.mem.indexOfScalar(u8, v, q) orelse v.len];
    } else v[0 .. std.mem.indexOfAny(u8, v, " \t>") orelse v.len];
    if (value.len == 0 or value[0] == '#' or std.ascii.startsWithIgnoreCase(value, "javascript:") or std.ascii.startsWithIgnoreCase(value, "mailto:")) return null;
    if (std.ascii.startsWithIgnoreCase(value, "http://") or std.ascii.startsWithIgnoreCase(value, "https://")) return value;
    const base_uri = std.Uri.parse(base) catch return null;
    var buf: [2048]u8 = undefined;
    if (value.len > buf.len / 2) return null;
    @memcpy(buf[0..value.len], value);
    var aux: []u8 = buf[0..];
    const resolved = base_uri.resolveInPlace(value.len, &aux) catch return null;
    return std.fmt.allocPrint(gpa, "{f}", .{resolved.fmt(.{ .scheme = true, .authority = true, .path = true, .query = true })}) catch null;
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

// ---------------------------------------------------------------------------
//  ssh
// ---------------------------------------------------------------------------

/// A host of the ssh tool, as a call needs it.
pub const SshTarget = struct {
    host: protocol.types.SshHost,
    /// Its password or passphrase ("" with a key).
    secret: []const u8 = "",
    /// The keys of the hosts the server knows ("": none kept, every key is
    /// taken: tests).
    known_hosts: []const u8 = "",

    fn dupe(t: SshTarget, gpa: Allocator) !SshTarget {
        var h = t.host;
        h.name = try gpa.dupe(u8, h.name);
        h.host = try gpa.dupe(u8, h.host);
        h.user = try gpa.dupe(u8, h.user);
        h.key_path = try gpa.dupe(u8, h.key_path);
        h.description = "";
        return .{ .host = h, .secret = try gpa.dupe(u8, t.secret), .known_hosts = try gpa.dupe(u8, t.known_hosts) };
    }
};

/// The OpenSSH client the ssh tool runs (sshFromEnv), and the program ssh
/// asks for a password or passphrase (SSH_ASKPASS): this server itself,
/// which prints the secret it is given in its environment (askpassMain).
pub var ssh_exe: []const u8 = "ssh";
pub var askpass_exe: []const u8 = "";

/// The environment variable that gives the askpass helper its answer.
pub const askpass_var = "AGENT_SSH_ASKPASS_SECRET";

/// AGENT_SSH if set, else the ssh found on PATH (on Windows, the system's
/// OpenSSH first: Git's ssh is a POSIX program).
pub fn sshFromEnv(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) void {
    defer scpFromEnv(gpa, environ);
    if (environ.get("AGENT_SSH")) |p| {
        ssh_exe = p;
        return;
    }
    if (builtin.os.tag == .windows) {
        const root = environ.get("SystemRoot") orelse environ.get("SYSTEMROOT") orelse "C:\\Windows";
        const sys = std.fs.path.join(gpa, &.{ root, "System32", "OpenSSH", "ssh.exe" }) catch return;
        if (Io.Dir.cwd().statFile(io, sys, .{})) |_| {
            ssh_exe = sys;
            return;
        } else |_| {}
    }
}

/// The scp of the file transfers: AGENT_SCP, else the one beside ssh.
pub var scp_exe: []const u8 = "scp";

fn scpFromEnv(gpa: Allocator, environ: *const std.process.Environ.Map) void {
    if (environ.get("AGENT_SCP")) |p| {
        scp_exe = p;
        return;
    }
    const dir = std.fs.path.dirname(ssh_exe) orelse return;
    scp_exe = std.fs.path.join(gpa, &.{ dir, if (builtin.os.tag == .windows) "scp.exe" else "scp" }) catch return;
}

/// When this program is the askpass helper of an ssh it started: prints the
/// secret (ssh reads it) and true. A question that is not for a password or
/// passphrase (a new host's key: never asked, the server takes new keys
/// itself) gets "no".
pub fn askpassMain(io: Io, environ: *const std.process.Environ.Map, args: []const [:0]const u8) bool {
    const secret = environ.get(askpass_var) orelse return false;
    if (args.len != 2) return false;
    const prompt = args[1];
    const answer = if (std.ascii.findIgnoreCase(prompt, "yes/no") != null) "no" else secret;
    var buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    out.interface.print("{s}\n", .{answer}) catch {};
    out.interface.flush() catch {};
    return true;
}

/// The options of a login to `t` (ssh and scp take the same).
fn loginOptions(gpa: Allocator, argv: *std.ArrayList([]const u8), t: SshTarget) !void {
    // a host seen for the first time: its key is kept; a key that changed: refused
    const kh = if (t.known_hosts.len > 0) t.known_hosts else if (builtin.os.tag == .windows) "NUL" else "/dev/null";
    try argv.appendSlice(gpa, &.{
        "-o", try std.fmt.allocPrint(gpa, "User={s}", .{t.host.user}),
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", try std.fmt.allocPrint(gpa, "UserKnownHostsFile={s}", .{kh}),
        "-o", "GlobalKnownHostsFile=" ++ (if (builtin.os.tag == .windows) "NUL" else "/dev/null"),
        "-o", "ConnectTimeout=15",
        "-o", "ServerAliveInterval=15",
        "-o", "NumberOfPasswordPrompts=1",
        "-o", "LogLevel=ERROR",
        // the user's own ~/.ssh/config is not the host's setup here
        "-F", if (builtin.os.tag == .windows) "NUL" else "/dev/null",
    });
    switch (t.host.auth) {
        .password => try argv.appendSlice(gpa, &.{ "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive" }),
        .key, .key_passphrase => {
            try argv.appendSlice(gpa, &.{ "-i", t.host.key_path, "-o", "IdentitiesOnly=yes", "-o", "PreferredAuthentications=publickey" });
            // no passphrase: nothing to ask (a question would wait for nobody)
            if (t.host.auth == .key) try argv.appendSlice(gpa, &.{ "-o", "BatchMode=yes" });
        },
    }
}

/// The ssh command line for `command` on `t` (no shell in between: each
/// argument as it is).
pub fn sshArgv(gpa: Allocator, t: SshTarget, command: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ ssh_exe, "-T", "-p", try std.fmt.allocPrint(gpa, "{d}", .{t.host.port}) });
    try loginOptions(gpa, &argv, t);
    try argv.appendSlice(gpa, &.{ t.host.host, command });
    return argv.items;
}

/// The scp command line: `local` (a path on this machine) to `remote` (on
/// the host), or back. -r: folders too. No -p: a Windows file has no modes
/// (it would land writable by everyone); the host's umask decides.
pub fn scpArgv(gpa: Allocator, t: SshTarget, upload: bool, local: []const u8, remote: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ scp_exe, "-r", "-q", "-P", try std.fmt.allocPrint(gpa, "{d}", .{t.host.port}) });
    try loginOptions(gpa, &argv, t);
    // ("[::1]:path": an address with colons in brackets)
    const at = if (std.mem.indexOfScalar(u8, t.host.host, ':') != null)
        try std.fmt.allocPrint(gpa, "[{s}]:{s}", .{ t.host.host, remote })
    else
        try std.fmt.allocPrint(gpa, "{s}:{s}", .{ t.host.host, remote });
    if (upload) try argv.appendSlice(gpa, &.{ local, at }) else try argv.appendSlice(gpa, &.{ at, local });
    return argv.items;
}

/// Why `t` cannot be logged in to now (no secret), or null.
fn loginProblem(gpa: Allocator, t: SshTarget) !?Result {
    if (!t.host.auth.needsSecret()) return null;
    if (t.secret.len == 0) return .{ .output = try std.fmt.allocPrint(gpa, "the server has no {s} for the host '{s}': set it in the SSH panel", .{ if (t.host.auth == .password) "password" else "passphrase", t.host.name }), .failed = true };
    if (askpass_exe.len == 0) return .{ .output = "a password or passphrase needs the agent server (not the app's built-in one)", .failed = true };
    return null;
}

/// The environment of ssh or scp: the server's (without its keys), and
/// the askpass helper with the secret when there is one.
fn loginEnv(gpa: Allocator, t: SshTarget) !?std.process.Environ.Map {
    const base = child_environ orelse return null;
    var env = try base.clone(gpa);
    if (t.host.auth.needsSecret()) {
        try env.put("SSH_ASKPASS", askpass_exe);
        try env.put("SSH_ASKPASS_REQUIRE", "force");
        try env.put(askpass_var, t.secret);
        // (older OpenSSH asks only with a display)
        if (env.get("DISPLAY") == null) try env.put("DISPLAY", ":0");
    } else {
        try env.put("SSH_ASKPASS_REQUIRE", "never");
    }
    return env;
}

/// A failed login or connection, in words (ssh's own message is there too).
fn explainLogin(gpa: Allocator, res: *Result) !void {
    if (!res.failed) return;
    const why: []const u8 = if (std.mem.indexOf(u8, res.output, "REMOTE HOST IDENTIFICATION HAS CHANGED") != null or std.mem.indexOf(u8, res.output, "Host key verification failed") != null)
        "The host's key is not the one the server knew: refused (the host was replaced, or someone is in between). If the change is expected, remove its line from the server's ssh_known_hosts."
    else if (std.mem.indexOf(u8, res.output, "Permission denied (") != null)
        "Login refused: check the user and the password, key or passphrase."
    else if (std.mem.indexOf(u8, res.output, "Connection refused") != null or std.mem.indexOf(u8, res.output, "timed out") != null or std.mem.indexOf(u8, res.output, "Could not resolve") != null)
        "The host cannot be reached: check its address and port."
    else
        "";
    if (why.len > 0) res.output = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ res.output, why });
}

fn runSsh(j: *Job) !Result {
    const gpa = j.gpa;
    const t = j.ssh orelse return .{ .output = "no host", .failed = true };
    const Args = struct { command: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"host\": \"...\", \"command\": \"...\"}", .failed = true };
    if (std.mem.trim(u8, args.command, " \t\r\n").len == 0) return .{ .output = "no command", .failed = true };
    if (try loginProblem(gpa, t)) |r| return r;
    var env = (try loginEnv(gpa, t)) orelse return .{ .output = "ssh needs the server's environment", .failed = true };
    var res = try runProcess(j, try sshArgv(gpa, t, args.command), &env, null);
    if (std.mem.indexOf(u8, res.output, "[exit code 255]") != null) try explainLogin(gpa, &res);
    return res;
}

/// ssh_upload, ssh_download: scp between the workspace folder and the host.
fn runScp(j: *Job) !Result {
    const gpa = j.gpa;
    const io = j.io;
    const t = j.ssh orelse return .{ .output = "no host", .failed = true };
    const upload = std.mem.eql(u8, j.name, "ssh_upload");
    const Args = struct { local_path: []const u8 = "", remote_path: []const u8 = "", verify: bool = true };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"host\", \"local_path\", \"remote_path\"}", .failed = true };
    if (j.root.len == 0) return .{ .output = "this workspace has no folder: file transfers go to and from it", .failed = true };
    const local_rel = std.mem.trim(u8, args.local_path, " \t\r\n");
    const remote = std.mem.trim(u8, args.remote_path, " \t\r\n");
    if (local_rel.len == 0 or remote.len == 0) return .{ .output = "local_path and remote_path, please", .failed = true };
    const rel = safePath(local_rel) orelse return refusedPath(gpa, local_rel);
    // (one argument of scp: not an option, one line)
    if (remote[0] == '-' or std.mem.indexOfAny(u8, remote, "\r\n") != null) return .{ .output = "the remote path cannot start with '-' or hold a line break", .failed = true };
    const local = try std.fs.path.join(gpa, &.{ j.root, rel });
    const cwd = Io.Dir.cwd();
    const pattern = std.mem.indexOfAny(u8, remote, "*?") != null;
    // a download into a folder (that was there, or that a pattern makes)
    // lands inside it, under the remote names
    const into_folder = !upload and (pattern or std.mem.endsWith(u8, local_rel, "/") or std.mem.endsWith(u8, local_rel, "\\") or
        if (cwd.statFile(io, local, .{})) |st| st.kind == .directory else |_| false);
    if (upload) {
        _ = cwd.statFile(io, local, .{}) catch |err| return .{ .output = try std.fmt.allocPrint(gpa, "{s}: {t}", .{ rel, err }), .failed = true };
    } else if (std.mem.indexOfAny(u8, remote, "*?") != null or std.mem.endsWith(u8, local_rel, "/") or std.mem.endsWith(u8, local_rel, "\\")) {
        // several files (a pattern), or "into this folder": the folder
        cwd.createDirPath(io, local) catch {};
    } else if (std.fs.path.dirname(local)) |dir| {
        cwd.createDirPath(io, dir) catch {};
    }
    if (try loginProblem(gpa, t)) |r| return r;
    var env = (try loginEnv(gpa, t)) orelse return .{ .output = "scp needs the server's environment", .failed = true };
    var res = try runProcess(j, try scpArgv(gpa, t, upload, local, remote), &env, null);
    if (res.failed) {
        try explainLogin(gpa, &res);
        return res;
    }
    // what is there now (on this side)
    const size = sizeOf(gpa, io, if (upload) local else downloadedPath(gpa, io, local, remote));
    const what = if (size.files == 1 and !size.folder)
        try std.fmt.allocPrint(gpa, "{f}", .{fmtBytes(size.bytes)})
    else
        try std.fmt.allocPrint(gpa, "{d} files, {f}", .{ size.files, fmtBytes(size.bytes) });
    res.output = if (upload)
        try std.fmt.allocPrint(gpa, "Uploaded {s} ({s}) to {s}:{s}", .{ rel, what, t.host.name, remote })
    else
        try std.fmt.allocPrint(gpa, "Downloaded {s}:{s} to {s} ({s})", .{ t.host.name, remote, rel, what });
    if (!args.verify) return res;
    // the same bytes on both sides? SHA-256 here and there
    const check = verifyTransfer(j, t, &env, upload, local, remote, into_folder) catch |err| VerifyResult{ .note = try std.fmt.allocPrint(gpa, "Not verified: {t}.", .{err}) };
    res.output = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ res.output, check.note });
    if (check.mismatch) res.failed = true;
    return res;
}

// ---------------------------------------------------------------------------
//  Transfers: the checksums of both sides
// ---------------------------------------------------------------------------

const VerifyResult = struct { note: []const u8, mismatch: bool = false };

/// The files of an item (a file: "."; a folder: its files, by their path
/// in it, with "/"), each with its SHA-256 (hex).
const Hashes = std.StringArrayHashMapUnmanaged([]const u8);

/// One item the host hashed: its path there, and its files.
const Section = struct { path: []const u8, files: Hashes = .empty };

fn verifyTransfer(j: *Job, t: SshTarget, env: *const std.process.Environ.Map, upload: bool, local: []const u8, remote: []const u8, into_folder: bool) !VerifyResult {
    const gpa = j.gpa;
    const io = j.io;
    const trimmed = std.mem.trimEnd(u8, remote, "/");
    // what the host hashes: the source of a download (a pattern: each match),
    // or where an upload landed (the path, or inside it when it was a folder)
    var paths: std.ArrayList([]const u8) = .empty;
    if (upload) {
        try paths.append(gpa, try shQuote(gpa, trimmed, false));
        const base = std.fs.path.basename(local);
        try paths.append(gpa, try shQuote(gpa, try std.fmt.allocPrint(gpa, "{s}/{s}", .{ if (trimmed.len > 0) trimmed else ".", base }), false));
    } else try paths.append(gpa, try shQuote(gpa, trimmed, true));
    const script = try hashScript(gpa, paths.items);
    var res = try runProcess(j, try sshArgv(gpa, t, script), env, null);
    if (res.failed) {
        try explainLogin(gpa, &res);
        return .{ .note = try std.fmt.allocPrint(gpa, "Not verified: the host's checksums could not be read ({s}).", .{firstLine(res.output)}) };
    }
    if (std.mem.indexOf(u8, res.output, "NOHASH") != null) return .{ .note = "Not verified: the host has no sha256sum or shasum." };
    const sections = try parseHashes(gpa, res.output);
    if (upload) {
        const mine = try hashItem(gpa, io, local);
        // the landing place whose files are ours (fewest differences)
        var best: ?[]const []const u8 = null;
        for (sections) |sec| {
            const diff = try differences(gpa, mine, sec.files);
            if (best == null or diff.len < best.?.len) best = diff;
        }
        return verdict(gpa, mine.count(), best orelse try allNames(gpa, mine));
    }
    // a download: each item the host hashed, against what landed here
    var total: usize = 0;
    var diffs: std.ArrayList([]const u8) = .empty;
    for (sections) |sec| {
        if (sec.files.count() == 0) continue;
        const here = if (into_folder) try std.fs.path.join(gpa, &.{ local, std.fs.path.basenamePosix(sec.path) }) else local;
        const mine = try hashItem(gpa, io, here);
        total += sec.files.count();
        for (try differences(gpa, sec.files, mine)) |d| try diffs.append(gpa, if (sections.len > 1) try std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.fs.path.basenamePosix(sec.path), d }) else d);
    }
    if (total == 0) return .{ .note = "Not verified: the host found nothing to hash at that path." };
    return verdict(gpa, total, diffs.items);
}

fn verdict(gpa: Allocator, files: usize, diffs: []const []const u8) !VerifyResult {
    if (diffs.len == 0) return .{ .note = try std.fmt.allocPrint(gpa, "Verified: SHA-256 matches on both sides ({d} file{s}).", .{ files, if (files == 1) "" else "s" }) };
    var list: std.ArrayList(u8) = .empty;
    for (diffs[0..@min(diffs.len, 20)], 0..) |d, i| try list.print(gpa, "{s}{s}", .{ if (i > 0) ", " else "", d });
    if (diffs.len > 20) try list.print(gpa, " and {d} more", .{diffs.len - 20});
    return .{ .mismatch = true, .note = try std.fmt.allocPrint(gpa, "CHECKSUM MISMATCH: {d} of {d} files differ or are missing on the other side: {s}. Transfer again.", .{ diffs.len, files, list.items }) };
}

/// The files of `want` that `have` lacks or has with another hash.
fn differences(gpa: Allocator, want: Hashes, have: Hashes) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = want.iterator();
    while (it.next()) |e| {
        const other = have.get(e.key_ptr.*) orelse {
            try out.append(gpa, e.key_ptr.*);
            continue;
        };
        if (!std.ascii.eqlIgnoreCase(other, e.value_ptr.*)) try out.append(gpa, e.key_ptr.*);
    }
    return out.items;
}

fn allNames(gpa: Allocator, h: Hashes) ![]const []const u8 {
    return gpa.dupe([]const u8, h.keys());
}

fn firstLine(text: []const u8) []const u8 {
    return std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \r");
}

/// `s` for sh: in single quotes ('\'' for a quote); with `glob`, * and ?
/// stay outside them (they expand, nothing else does).
pub fn shQuote(gpa: Allocator, s: []const u8, pattern: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var open = false;
    for (s) |c| {
        const bare = pattern and (c == '*' or c == '?');
        if (bare or c == '\'') {
            if (open) try out.append(gpa, '\'');
            open = false;
            try out.appendSlice(gpa, if (bare) &.{c} else "\\'");
            continue;
        }
        if (!open) try out.append(gpa, '\'');
        open = true;
        try out.append(gpa, c);
    }
    if (open) try out.append(gpa, '\'');
    if (out.items.len == 0) try out.appendSlice(gpa, "''");
    return out.items;
}

/// A POSIX sh script that prints, for each path (quoted, perhaps a
/// pattern): "== path", then "hash  name" for each file ("." for the path
/// itself when it is a file). NOHASH: no tool to hash.
fn hashScript(gpa: Allocator, quoted: []const []const u8) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (quoted) |q| try list.print(gpa, " {s}", .{q});
    return std.fmt.allocPrint(gpa,
        \\if command -v sha256sum >/dev/null 2>&1; then H=sha256sum; elif command -v shasum >/dev/null 2>&1; then H='shasum -a 256'; else echo NOHASH; exit 0; fi
        \\for p in{s}; do
        \\  echo "== $p"
        \\  if [ -d "$p" ]; then
        \\    (cd "$p" && find . -type f -exec $H {{}} +) | while IFS= read -r line; do f=${{line#*  }}; echo "${{line%% *}}  ${{f#./}}"; done
        \\  elif [ -f "$p" ]; then
        \\    $H < "$p" | while read -r h rest; do echo "$h  ."; done
        \\  fi
        \\done
    , .{list.items});
}

fn parseHashes(gpa: Allocator, text: []const u8) ![]Section {
    var out: std.ArrayList(Section) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "== ")) {
            try out.append(gpa, .{ .path = line[3..] });
            continue;
        }
        if (out.items.len == 0) continue;
        const sep = std.mem.indexOf(u8, line, "  ") orelse continue;
        const hash = line[0..sep];
        if (hash.len != 64) continue;
        try out.items[out.items.len - 1].files.put(gpa, line[sep + 2 ..], hash);
    }
    return out.items;
}

/// The SHA-256 of a local file ("."), or of each file of a folder.
fn hashItem(gpa: Allocator, io: Io, path: []const u8) !Hashes {
    var out: Hashes = .empty;
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch return out;
    if (st.kind != .directory) {
        try out.put(gpa, ".", try hashFile(gpa, io, cwd, path));
        return out;
    }
    var dir = try cwd.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        if (e.kind != .file) continue;
        const rel = try gpa.dupe(u8, e.path);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        try out.put(gpa, rel, try hashFile(gpa, io, dir, e.path));
    }
    return out;
}

fn hashFile(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) ![]const u8 {
    const f = try dir.openFile(io, path, .{});
    defer f.close(io);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var reader = f.readerStreaming(io, &buf);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch return error.ReadFailed;
        if (n == 0) break;
        h.update(chunk[0..n]);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.allocPrint(gpa, "{x}", .{&digest});
}

/// Where a download landed: into `local` when it is a folder that was there.
fn downloadedPath(gpa: Allocator, io: Io, local: []const u8, remote: []const u8) []const u8 {
    const st = Io.Dir.cwd().statFile(io, local, .{}) catch return local;
    if (st.kind != .directory) return local;
    const base = std.fs.path.basenamePosix(std.mem.trimEnd(u8, remote, "/"));
    if (base.len == 0 or std.mem.indexOfAny(u8, base, "*?") != null) return local;
    const inside = std.fs.path.join(gpa, &.{ local, base }) catch return local;
    _ = Io.Dir.cwd().statFile(io, inside, .{}) catch return local;
    return inside;
}

const Size = struct { files: usize = 0, bytes: u64 = 0, folder: bool = false };

/// A file's size, or a folder's files and bytes (up to 100,000 files).
fn sizeOf(gpa: Allocator, io: Io, path: []const u8) Size {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch return .{};
    if (st.kind != .directory) return .{ .files = 1, .bytes = st.size };
    var out: Size = .{ .folder = true };
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch return out;
    defer dir.close(io);
    var walker = dir.walk(gpa) catch return out;
    defer walker.deinit();
    while (walker.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        out.files += 1;
        if (dir.statFile(io, e.path, .{})) |fst| out.bytes += fst.size else |_| {}
        if (out.files >= 100_000) break;
    }
    return out;
}

fn fmtBytes(n: u64) std.fmt.Alt(u64, writeBytes) {
    return .{ .data = n };
}

fn writeBytes(n: u64, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (n < 1024) return w.print("{d} bytes", .{n});
    if (n < 1024 * 1024) return w.print("{d:.1} KB", .{@as(f64, @floatFromInt(n)) / 1024});
    if (n < 1024 * 1024 * 1024) return w.print("{d:.1} MB", .{@as(f64, @floatFromInt(n)) / (1024 * 1024)});
    return w.print("{d:.2} GB", .{@as(f64, @floatFromInt(n)) / (1024 * 1024 * 1024)});
}

/// Runs `argv` (no shell) with `env`, stdin closed, stdout and stderr
/// together: its output and exit code, as bash's.
fn runProcess(j: *Job, argv: []const []const u8, env: *const std.process.Environ.Map, cwd: ?[]const u8) !Result {
    const io = j.io;
    const gpa = j.gpa;
    var child = std.process.spawn(io, .{
        .environ_map = env,
        .argv = argv,
        .cwd = if (cwd) |p| .{ .path = p } else .inherit,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .start_suspended = builtin.os.tag == .windows,
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| switch (err) {
        error.FileNotFound => return .{ .output = try std.fmt.allocPrint(gpa, "{s} not found (set AGENT_SSH to the ssh program)", .{argv[0]}), .failed = true },
        else => |e| return e,
    };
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
    // stderr on a task of its own (a full pipe would block the program)
    var err_out: std.ArrayList(u8) = .empty;
    var err_task = try io.concurrent(drain, .{ gpa, io, child.stderr.?, &err_out });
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
    err_task.await(io);
    const term = try child.wait(io);
    const code: u32 = switch (term) {
        .exited => |c| c,
        else => 255,
    };
    var text: []const u8 = std.mem.trimEnd(u8, out.items, " \r\n");
    const errs = std.mem.trim(u8, err_out.items, " \r\n");
    if (errs.len > 0) text = if (text.len > 0) try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ text, errs }) else errs;
    if (dropped > 0) text = try std.fmt.allocPrint(gpa, "{s}\n... ({d} more bytes)", .{ text, dropped });
    if (j.cancelled.load(.acquire)) text = try std.fmt.allocPrint(gpa, "{s}\n[stopped]", .{text});
    if (code != 0) text = try std.fmt.allocPrint(gpa, "{s}\n[exit code {d}]", .{ text, code });
    return .{ .output = capped(gpa, if (text.len == 0) "(no output)" else text), .failed = code != 0 or j.cancelled.load(.acquire) };
}

fn drain(gpa: Allocator, io: Io, file: Io.File, out: *std.ArrayList(u8)) void {
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch return;
        if (n == 0) return;
        if (out.items.len < max_output) out.appendSlice(gpa, chunk[0..n]) catch return;
    }
}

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

test "glob patterns" {
    try std.testing.expect(globMatch("*.zig", "a.zig"));
    try std.testing.expect(!globMatch("*.zig", "src/a.zig"));
    try std.testing.expect(globMatch("src/**/*.zig", "src/a.zig"));
    try std.testing.expect(globMatch("src/**/*.zig", "src/x/y/a.zig"));
    try std.testing.expect(!globMatch("src/**/*.zig", "lib/a.zig"));
    try std.testing.expect(globMatch("**/test_?.c", "a/b/test_1.c"));
    try std.testing.expect(globMatch("src/**", "src/x/y"));
    try std.testing.expect(!globMatch("a?c", "a/c"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    try expandBraces(arena.allocator(), "src/{a,b}/*.{c,h}", &out);
    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    try std.testing.expectEqualStrings("src/b/*.h", out.items[3]);
}

test "glob in a folder" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/deep");
    try tmp.dir.createDirPath(io, "node_modules/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/b.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/x/d.zig", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    try std.testing.expectEqualStrings("src/a.zig\nsrc/deep/b.zig\n", (try runTool(gpa, root, "glob", "{\"pattern\": \"**/*.zig\"}")).output);
    try std.testing.expectEqualStrings("src/deep/b.zig\n", (try runTool(gpa, root, "glob", "{\"pattern\": \"deep/*.zig\", \"path\": \"src\"}")).output);
    try std.testing.expectEqualStrings("src/a.zig\nsrc/c.txt\n", (try runTool(gpa, root, "glob", "{\"pattern\": \"src/*.{zig,txt}\"}")).output);
    try std.testing.expectEqualStrings("no file matches", (try runTool(gpa, root, "glob", "{\"pattern\": \"*.rs\"}")).output);
    try std.testing.expect((try runTool(gpa, root, "glob", "{\"pattern\": \"../*\"}")).failed);
}

test "a web page made text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try htmlToText(arena.allocator(),
        \\<html><head><title>T</title><script>x()</script></head><body>
        \\<h2>Sub</h2><p>a&nbsp;b &#233; &#x4e2d;</p><table><tr><td>1</td><td>2</td></tr></table>
        \\<a href="#top">top</a> <a href="rel/x.html"><img src=i.png></a> <a href="../up">up</a>
        \\<!-- a comment <p>no</p> --></body></html>
    , "https://example.com/docs/page.html");
    try std.testing.expect(std.mem.startsWith(u8, text, "Title: T\n\n## Sub\n\na b \u{e9} \u{4e2d}"));
    try std.testing.expect(std.mem.indexOf(u8, text, "| 1 | 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "top") != null); // an anchor: its text only
    try std.testing.expect(std.mem.indexOf(u8, text, "#top") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[up](https://example.com/up)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rel/x.html") == null); // an empty link: nothing
    try std.testing.expect(std.mem.indexOf(u8, text, "no") == null or std.mem.indexOf(u8, text, "<p>") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "x()") == null);
}

test "web search results as the model reads them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const res = try std.json.parseFromSliceLeaky(TavilyResponse, gpa,
        \\{"query":"q","answer":"It is 0.17.1.","results":[{"url":"https://a.org/x","title":"A","content":"first text","score":0.9,"raw_content":null,"published_date":"2026-11-02"},{"url":"https://b.org","title":"B","content":"second","score":0.5}],"response_time":1.2}
    , .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const text = try searchText(gpa, "q", res);
    try std.testing.expectEqualStrings(
        \\Search: q
        \\
        \\Summary (written by the search engine, check it against the results): It is 0.17.1.
        \\
        \\1. A
        \\   https://a.org/x  (2026-11-02)
        \\   first text
        \\
        \\2. B
        \\   https://b.org
        \\   second
        \\
        \\(web_fetch reads a whole page)
    , text);
}

test "the ssh command line for each way to log in" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const host: protocol.types.SshHost = .{ .name = "web1", .host = "10.0.0.5", .port = 2222, .user = "deploy" };
    const has = struct {
        fn f(argv: []const []const u8, want: []const u8) bool {
            for (argv) |a| if (std.mem.eql(u8, a, want)) return true;
            return false;
        }
    }.f;
    var h = host;
    h.auth = .password;
    const pw = try sshArgv(gpa, .{ .host = h, .secret = "x", .known_hosts = "kh" }, "uname -a");
    try std.testing.expect(has(pw, "PubkeyAuthentication=no"));
    try std.testing.expect(has(pw, "UserKnownHostsFile=kh"));
    try std.testing.expect(has(pw, "StrictHostKeyChecking=accept-new"));
    try std.testing.expect(!has(pw, "BatchMode=yes"));
    try std.testing.expectEqualStrings("10.0.0.5", pw[pw.len - 2]);
    try std.testing.expectEqualStrings("uname -a", pw[pw.len - 1]); // one argument, as it is
    try std.testing.expect(has(pw, "2222") and has(pw, "User=deploy"));
    h.auth = .key;
    h.key_path = "/keys/id";
    const key = try sshArgv(gpa, .{ .host = h }, "ls");
    try std.testing.expect(has(key, "/keys/id") and has(key, "IdentitiesOnly=yes") and has(key, "BatchMode=yes"));
    try std.testing.expect(!has(key, "PubkeyAuthentication=no"));
    h.auth = .key_passphrase;
    const kp = try sshArgv(gpa, .{ .host = h, .secret = "p" }, "ls");
    try std.testing.expect(has(kp, "/keys/id") and !has(kp, "BatchMode=yes"));
}

test "transfers: quoting for the host's shell, its checksums, the comparison" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try std.testing.expectEqualStrings("'a b'", try shQuote(gpa, "a b", false));
    try std.testing.expectEqualStrings("'it'\\''s; rm -rf ~'", try shQuote(gpa, "it's; rm -rf ~", false));
    try std.testing.expectEqualStrings("'logs/'*'.log'", try shQuote(gpa, "logs/*.log", true));
    try std.testing.expectEqualStrings("'x*'", try shQuote(gpa, "x*", false)); // no pattern: as it is
    try std.testing.expectEqualStrings("'$(id)'?", try shQuote(gpa, "$(id)?", true));
    const h1: [64]u8 = @splat('a');
    const h2: [64]u8 = @splat('b');
    const sections = try parseHashes(gpa, "== /srv/site\n" ++ h1 ++ "  index.html\n" ++ h2 ++ "  css/a b.css\n== /srv/site/site\nnoise\n");
    try std.testing.expectEqual(@as(usize, 2), sections.len);
    try std.testing.expectEqualStrings(&h2, sections[0].files.get("css/a b.css").?);
    try std.testing.expectEqual(@as(usize, 0), sections[1].files.count());
    var mine: Hashes = .empty;
    try mine.put(gpa, "index.html", &h1);
    try mine.put(gpa, "css/a b.css", &h2);
    try std.testing.expectEqual(@as(usize, 0), (try differences(gpa, mine, sections[0].files)).len);
    try mine.put(gpa, "css/a b.css", &h1);
    const d = try differences(gpa, mine, sections[0].files);
    try std.testing.expectEqualStrings("css/a b.css", d[0]);
    const v = try verdict(gpa, 2, d);
    try std.testing.expect(v.mismatch);
    try std.testing.expect(std.mem.indexOf(u8, v.note, "CHECKSUM MISMATCH: 1 of 2 files") != null);
}

test "the scp command line, both ways" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const t: SshTarget = .{ .host = .{ .name = "web1", .host = "10.0.0.5", .port = 2222, .user = "deploy", .auth = .key, .key_path = "/k" } };
    const up = try scpArgv(gpa, t, true, "/ws/dist", "/srv/app");
    try std.testing.expectEqualStrings("-P", up[3]);
    try std.testing.expectEqualStrings("2222", up[4]);
    for (up) |a| try std.testing.expect(!std.mem.eql(u8, a, "-p")); // no modes from Windows
    try std.testing.expectEqualStrings("/ws/dist", up[up.len - 2]);
    try std.testing.expectEqualStrings("10.0.0.5:/srv/app", up[up.len - 1]);
    const down = try scpArgv(gpa, t, false, "/ws/logs", "/var/log/app/*.log");
    try std.testing.expectEqualStrings("10.0.0.5:/var/log/app/*.log", down[down.len - 2]);
    try std.testing.expectEqualStrings("/ws/logs", down[down.len - 1]);
    var v6 = t;
    v6.host.host = "fe80::1";
    const six = try scpArgv(gpa, v6, true, "a", "b");
    try std.testing.expectEqualStrings("[fe80::1]:b", six[six.len - 1]);
    try std.testing.expectEqualStrings("12.3 KB", try std.fmt.allocPrint(gpa, "{f}", .{fmtBytes(12595)}));
}

test "web_fetch refuses what is not a web address" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const r = try runTool(gpa, "", "web_fetch", "{\"url\": \"file:///etc/passwd\"}");
    try std.testing.expect(r.failed);
    try std.testing.expectEqualStrings("only http:// and https:// addresses", r.output);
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
