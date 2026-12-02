//! The built-in tools, run for real in the workspace's folder:
//!
//!   read_file  {"path": "src/a.zig", "lines": "10-20"}; an image (PNG, JPEG,
//!              GIF, WebP) goes to the model as an image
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
//!   write_file {"path", "content"}: a new file, or all of an existing one
//!   bash       {"command": "..."}, or the command line itself (bash -c, or
//!              cmd.exe /c without bash)
//!   read_output {"id": "12-3fa91c2a", "start": 0, "pattern": "..."}: a part of
//!              a long output that was saved (Sink), or a search in it
//!
//! A command's output can be of any size. What the model reads of it is at
//! most `max_output`: its start and its end, where the errors are. The whole
//! of it goes to a file on the server's machine (Sink), which read_output
//! reads; the file goes with its chat.
//!
//! Paths are relative to the folder and cannot leave it ("..", absolute
//! paths and drive letters are refused). A call runs on its own task, so
//! the agent loop goes on; `cancel` kills a command and what it started
//! (a Windows job object, a process group elsewhere).

const std = @import("std");
const heap = @import("heap");
const protocol = @import("protocol");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bg = @import("bgtasks.zig");
const script_bridge = @import("script_bridge.zig");
const docs = @import("docs.zig");

/// The most output a tool returns to the model.
pub const max_output = 16 * 1024;

/// What is shown of a longer output: its start, and its end (the larger part:
/// that is where a failed build says why).
pub const head_shown = 4 * 1024;
pub const tail_shown = max_output - head_shown;

/// What is saved of one output (the end is still shown when it goes past
/// this), and of them all (the oldest go first).
pub var max_saved: u64 = 64 << 20;
pub var max_saved_total: u64 = 1 << 30;

/// The folder of the saved outputs ("": they are not saved). The worker sets it.
var output_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
var output_dir_len: usize = 0;

pub fn setOutputDir(path: []const u8) void {
    const n = @min(path.len, output_dir_buf.len);
    @memcpy(output_dir_buf[0..n], path[0..n]);
    output_dir_len = n;
}

pub fn outputDir() []const u8 {
    return output_dir_buf[0..output_dir_len];
}

pub fn isBuiltin(name: []const u8) bool {
    const names = [_][]const u8{ "read_file", "list_dir", "grep", "glob", "edit_file", "write_file", "bash", "web_fetch", "web_search" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// ssh and its file transfers (they run on a host the user set up).
pub fn isRemote(name: []const u8) bool {
    return std.mem.eql(u8, name, "ssh") or std.mem.eql(u8, name, "ssh_run_script") or isTransfer(name);
}

/// The file tools that take a "host" (they then work on it).
pub fn isFileTool(name: []const u8) bool {
    const names = [_][]const u8{ "read_file", "list_dir", "grep", "glob", "edit_file", "write_file" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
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

/// The worker's own environment, whole (with its secrets): where an MCP
/// server's variables come from (`mcpEnviron`). null: tests, inherited.
pub var server_environ: ?*const std.process.Environ.Map = null;
/// `server_environ` without the providers' keys: what every MCP server gets.
var mcp_base_environ: ?*const std.process.Environ.Map = null;
/// The names MCP servers get for themselves (types.McpServer.env): out of
/// `child_environ`. In the worker's memory, sorted.
var mcp_only: []const []const u8 = &.{};

/// Sets the worker's environment: `child_environ` (no keys, none of the MCP
/// servers' variables) and the base of the MCP servers'.
pub fn setEnviron(gpa: Allocator, environ: *const std.process.Environ.Map) !void {
    server_environ = environ;
    mcp_base_environ = try withoutSecrets(gpa, environ);
    child_environ = mcp_base_environ;
}

/// Tests: back to no environment of the worker's (inherited).
pub fn clearEnviron() void {
    server_environ = null;
    mcp_base_environ = null;
    child_environ = null;
    mcp_only = &.{};
    @atomicStore(?*const StoredVars, &stored_vars, null, .release);
}

/// The MCP variables' values from the server's secret store (the hub's
/// "mcp:NAME" secrets). Replaced whole, never freed: a client's task may
/// still read the one before.
const StoredVars = struct { names: []const []const u8, values: []const []const u8 };
var stored_vars: ?*const StoredVars = null;

/// The stored values, from the secrets the hub sends (only "mcp:" ones are
/// taken). `prefix`: "mcp:".
pub fn setStoredVars(gpa: Allocator, secrets: anytype, prefix: []const u8) void {
    var names: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    for (secrets) |e| {
        if (!std.mem.startsWith(u8, e.name, prefix) or e.secret.len == 0) continue;
        names.append(gpa, gpa.dupe(u8, e.name[prefix.len..]) catch return) catch return;
        values.append(gpa, gpa.dupe(u8, e.secret) catch return) catch return;
    }
    const v = gpa.create(StoredVars) catch return;
    v.* = .{ .names = names.items, .values = values.items };
    @atomicStore(?*const StoredVars, &stored_vars, v, .release);
}

/// The value of an MCP variable: the stored one, else the worker's
/// environment's (null: neither).
pub fn varValue(name: []const u8) ?[]const u8 {
    if (@atomicLoad(?*const StoredVars, &stored_vars, .acquire)) |v| {
        for (v.names, v.values) |n, x| if (std.mem.eql(u8, n, name)) return x;
    }
    const full = server_environ orelse return null;
    return full.get(name);
}

/// A hash of the values a server with `env` gets now (not the values): it
/// is started again when this changes.
pub fn envSignature(env: []const []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    for (env) |e| {
        const x = protocol.types.envEntry(e);
        h.update(x.name);
        if (varValue(x.from)) |v| {
            h.update("=");
            h.update(v);
        }
        h.update("\x00");
    }
    return h.final();
}

/// The variables the MCP servers get for themselves (each "NAME" or
/// "NAME=FROM" of their `env`): from now on no command, hook or interpreter
/// started gets NAME or FROM. (A map that was given out stays: it is never
/// freed. Python interpreters already running keep theirs until reset.)
pub fn setMcpOnly(gpa: Allocator, servers: []const protocol.types.McpServer) void {
    const base = mcp_base_environ orelse return;
    var names: std.ArrayList([]const u8) = .empty;
    for (servers) |srv| for (srv.env) |e| {
        const x = protocol.types.envEntry(e);
        for ([_][]const u8{ x.name, x.from }) |n| {
            for (names.items) |have| {
                if (std.mem.eql(u8, have, n)) break;
            } else names.append(gpa, gpa.dupe(u8, n) catch return) catch return;
        }
    };
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    const same = names.items.len == mcp_only.len and for (names.items, mcp_only) |a, b| {
        if (!std.mem.eql(u8, a, b)) break false;
    } else true;
    if (same) {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
        return;
    }
    const m = gpa.create(std.process.Environ.Map) catch return;
    m.* = base.clone(gpa) catch return;
    for (names.items) |n| removeVar(m, n);
    mcp_only = names.toOwnedSlice(gpa) catch return;
    child_environ = m;
    // a local interpreter started before has what is now an MCP server's alone
    _ = env_generation.fetchAdd(1, .acq_rel);
}

/// Goes up when what the agent's commands get changes (setMcpOnly).
var env_generation: std.atomic.Value(u32) = .init(0);

/// The idle local interpreter of `key` started with an older environment:
/// closed (true), so the next cell starts a new one.
fn closeStaleKernel(io: Io, key: []const u8) bool {
    var found: ?*Session = null;
    {
        py_pool.lock.lockUncancelable(io);
        defer py_pool.lock.unlock(io);
        const now = env_generation.load(.acquire);
        for (py_pool.list.items, 0..) |x, i| {
            if (!std.mem.eql(u8, x.key, key) or x.busy or x.kind != .python_local or x.env_gen == now) continue;
            found = x;
            _ = py_pool.list.swapRemove(i);
            break;
        }
    }
    const x = found orelse return false;
    x.close();
    return true;
}

/// Removes `name` (on Windows, in any case: the names are not case-sensitive there).
fn removeVar(m: *std.process.Environ.Map, name: []const u8) void {
    _ = m.orderedRemove(name);
    if (builtin.os.tag != .windows) return;
    var i: usize = 0;
    while (i < m.keys().len) {
        if (std.ascii.eqlIgnoreCase(m.keys()[i], name)) _ = m.orderedRemove(m.keys()[i]) else i += 1;
    }
}

/// The environment of an MCP server that gets `env` (types.McpServer.env):
/// the base, and its variables (tools.varValue: stored, else the environment). `missing`:
/// the first variable that is not set ("" when all are).
pub fn mcpEnviron(gpa: Allocator, env: []const []const u8, missing: *[]const u8) !?*const std.process.Environ.Map {
    missing.* = "";
    const base = mcp_base_environ orelse return child_environ;
    if (env.len == 0) return base;
    const m = try gpa.create(std.process.Environ.Map);
    m.* = try base.clone(gpa);
    for (env) |e| {
        const x = protocol.types.envEntry(e);
        const value = varValue(x.from) orelse {
            if (missing.len == 0) missing.* = x.from;
            continue;
        };
        try m.put(x.name, value);
    }
    return m;
}

/// `text` with the folder `from` made `to` (written with "\" or "/").
pub fn rewritePath(a: Allocator, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (from.len == 0) return text;
    var out = try std.mem.replaceOwned(u8, a, text, from, to);
    const fwd = try std.mem.replaceOwned(u8, a, from, "\\", "/");
    if (!std.mem.eql(u8, fwd, from)) out = try std.mem.replaceOwned(u8, a, out, fwd, try std.mem.replaceOwned(u8, a, to, "\\", "/"));
    return out;
}

/// `text` with each `${NAME}` replaced by the value of NAME, a variable of
/// `env` (others stay as they are). `missing`: a NAME of `env` not set.
pub fn expandEnv(gpa: Allocator, text: []const u8, env: []const []const u8, missing: *[]const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, "${") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "${")) {
            if (std.mem.indexOfScalarPos(u8, text, i + 2, '}')) |end| {
                const name = text[i + 2 .. end];
                for (env) |e| {
                    const x = protocol.types.envEntry(e);
                    if (!std.mem.eql(u8, x.name, name)) continue;
                    if (varValue(x.from)) |v| {
                        try out.appendSlice(gpa, v);
                    } else if (missing.len == 0) missing.* = x.from;
                    i = end + 1;
                    break;
                } else {
                    try out.appendSlice(gpa, text[i .. end + 1]);
                    i = end + 1;
                }
                continue;
            }
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.items;
}

/// The environment of a chat's local command or interpreter: `child_environ`
/// and the MCP bridge's variables (script_bridge.zig), when it listens.
pub fn chatEnviron(gpa: Allocator, chat: u32) !?*const std.process.Environ.Map {
    const base = child_environ orelse return null;
    const b = script_bridge.active orelse return base;
    if (chat == 0) return base;
    const m = try gpa.create(std.process.Environ.Map);
    m.* = try base.clone(gpa);
    try b.addEnv(gpa, m, chat);
    return m;
}

/// The chat of a python scope ("chat12": 12; 0: none).
fn chatOfScope(scope: []const u8) u32 {
    if (!std.mem.startsWith(u8, scope, "chat")) return 0;
    return std.fmt.parseInt(u32, scope[4..], 10) catch 0;
}

/// What `child_environ` leaves out.
pub const secret_vars = [_][]const u8{
    "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY", "DEEPSEEK_API_KEY",
    "GEMINI_API_KEY",    "GOOGLE_API_KEY",       "AGENT_TOKEN",          "TAVILY_API_KEY",
    "TAVILY_API",
};

/// More variables that hold keys: those models.json reads (set before
/// `withoutSecrets`).
pub var more_secrets: []const []const u8 = &.{};

/// `environ` without the secrets: those above, and any *_API_KEY.
pub fn withoutSecrets(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !*std.process.Environ.Map {
    const m = try gpa.create(std.process.Environ.Map);
    m.* = try environ.clone(gpa);
    for (secret_vars) |name| _ = m.orderedRemove(name);
    for (more_secrets) |name| _ = m.orderedRemove(name);
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(gpa);
    for (m.keys()) |k| if (k.len > 8 and std.ascii.eqlIgnoreCase(k[k.len - 8 ..], "_API_KEY")) try keys.append(gpa, k);
    for (keys.items) |k| _ = m.orderedRemove(k);
    return m;
}

pub const Result = struct {
    output: []const u8,
    failed: bool = false,
    /// Images it returned (MCP tools).
    images: []const protocol.types.Image = &.{},
    /// All of a long output, in a file (`adoptSaved` gives it to a chat).
    saved: ?Saved = null,
    /// A change to a file, for the user (types.Tool.diff).
    diff: []const u8 = "",
    /// tool_search: the tools it found (types.Tool.activates).
    activates: []const []const u8 = &.{},
    /// The memory tool: what Undo puts back (types.Tool.memory_undo).
    memory_undo: ?protocol.types.MemoryUndo = null,
    /// A hook's command: its exit code and outputs, apart.
    hook: ?HookOut = null,
};

/// What a hook's command did (hooks.zig).
pub const HookOut = struct {
    /// null: it did not end by itself (stopped, or it did not start).
    code: ?u32,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

/// A job of this name + "edit_file" or "write_file" writes nothing: what it
/// would change is in its result's `diff` (what it refuses, in its output).
pub const preview_prefix = "preview:";

/// A long output in its file, not yet anyone's.
pub const Saved = struct {
    file: []const u8,
    /// All the bytes the command wrote, those in the file.
    total: u64,
    kept: u64,
    /// The bytes the model did not see.
    hidden_from: u64,
    hidden_to: u64,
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
    /// Stopped by the worker at its time limit (not by the user).
    timed_out: std.atomic.Value(bool) = .init(false),
    /// That limit, in seconds (for the label).
    limit_s: u32 = 0,
    result: Result = .{ .output = "" },
    /// ssh: the host to run on, with its secret.
    ssh: ?SshTarget = null,
    /// The ssh session the call runs in, while it runs (Stop reaches it).
    remote: ?*Session = null,
    /// The python kernel on an fts host the call runs in (Stop reaches it).
    fts_kernel: ?*FtsKernel = null,
    /// Stop of a call in a session: on its own task (it logs in to kill).
    stop_task: ?Io.Future(void) = null,
    /// Seconds before the worker stops it (0: the tool's usual limit).
    timeout_s: f64 = 0,
    /// python: whose interpreters (a chat's: "chat12").
    scope: []const u8 = "",
    /// The chat it runs for (0: none): its command gets the MCP bridge.
    chat: u32 = 0,
    /// Where a long output goes.
    output_dir: []const u8 = "",
    /// "preview:edit_file": does all but write, and gives what it would change.
    dry: bool = false,
    /// A hook: its standard input, and its environment.
    stdin_data: []const u8 = "",
    hook_env: ?*const std.process.Environ.Map = null,
    /// The command's process tree (bash), while it runs.
    lock: Io.Mutex = .init,
    kill_handle: ?KillHandle = null,
    future: Io.Future(void) = undefined,

    /// `backing` must be thread-safe: the job allocates on its own task.
    pub fn start(backing: Allocator, io: Io, root: []const u8, name: []const u8, input: []const u8) !*Job {
        return startWith(backing, io, root, name, input, null, "", 0);
    }

    /// A tool of `chat` (a local command gets the chat's MCP bridge).
    pub fn startInChat(backing: Allocator, io: Io, root: []const u8, name: []const u8, input: []const u8, chat: u32) !*Job {
        return startWith(backing, io, root, name, input, null, "", chat);
    }

    /// The python tool: on `target` (a host), or here in `root` (null);
    /// `scope`: whose interpreters (a chat's).
    pub fn startPython(backing: Allocator, io: Io, root: []const u8, target: ?SshTarget, scope: []const u8, input: []const u8) !*Job {
        return startWith(backing, io, root, "python", input, target, scope, chatOfScope(scope));
    }

    /// A hook's command, in `root`, given `stdin_data` and the environment
    /// `env` (copied); the result's `hook` says how it ended.
    pub fn startHook(backing: Allocator, io: Io, root: []const u8, command: []const u8, stdin_data: []const u8, env: *const std.process.Environ.Map) !*Job {
        const j = try backing.create(Job);
        j.* = .{ .backing = backing, .arena = .init(backing), .gpa = undefined, .io = io, .root = "", .name = "hook", .input = "" };
        errdefer j.arena.deinit();
        j.gpa = j.arena.allocator();
        j.root = try j.gpa.dupe(u8, root);
        j.input = try j.gpa.dupe(u8, command);
        j.stdin_data = try j.gpa.dupe(u8, stdin_data);
        const e = try j.gpa.create(std.process.Environ.Map);
        e.* = try env.clone(j.gpa);
        j.hook_env = e;
        j.future = try io.concurrent(run, .{j});
        return j;
    }

    /// The `ssh` tool on `target` (`input`: {"command": ...}, or {"host",
    /// "command"}).
    pub fn startSsh(backing: Allocator, io: Io, target: SshTarget, input: []const u8) !*Job {
        return startWith(backing, io, "", "ssh", input, target, "", 0);
    }

    /// ssh, ssh_upload or ssh_download (`root`: the workspace folder, the
    /// local side of a transfer).
    pub fn startRemote(backing: Allocator, io: Io, name: []const u8, root: []const u8, target: SshTarget, input: []const u8) !*Job {
        return startWith(backing, io, root, name, input, target, "", 0);
    }

    fn startWith(backing: Allocator, io: Io, root: []const u8, name: []const u8, input: []const u8, ssh: ?SshTarget, scope: []const u8, chat: u32) !*Job {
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
        j.dry = std.mem.startsWith(u8, name, preview_prefix);
        j.name = try j.gpa.dupe(u8, if (j.dry) name[preview_prefix.len..] else name);
        j.input = try j.gpa.dupe(u8, input);
        if (ssh) |t| {
            j.ssh = try t.dupe(j.gpa);
            // the hosts on the way: their ssh config
            if (t.hops.len > 0) j.ssh.?.config = try writeHopConfig(j.gpa, io, j.ssh.?);
        }
        j.scope = try j.gpa.dupe(u8, scope);
        j.chat = chat;
        j.output_dir = try j.gpa.dupe(u8, outputDir());
        j.future = try io.concurrent(run, .{j});
        return j;
    }

    /// Waits for the end (immediate when `isDone`), and frees the job.
    pub fn finish(j: *Job) void {
        j.future.await(j.io);
        if (j.stop_task) |*t| t.await(j.io);
        // (a saved output nobody took: the call was dropped)
        if (j.result.saved) |x| Io.Dir.cwd().deleteFile(j.io, x.file) catch {};
        j.arena.deinit();
        j.backing.destroy(j);
    }

    pub fn isDone(j: *Job) bool {
        return j.done.load(.acquire);
    }

    /// The time limit passed: stopped, and its result says so.
    pub fn timeOut(j: *Job, limit_s: f64) void {
        j.limit_s = @intFromFloat(limit_s);
        j.timed_out.store(true, .release);
        j.cancel();
    }

    /// Kills the command (if any). The job still finishes (soon), marked failed.
    pub fn cancel(j: *Job) void {
        j.cancelled.store(true, .release);
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        if (j.kill_handle) |h| h.kill();
        // a command in an ssh session: killed on the host (a task logs in)
        if (j.remote != null and j.stop_task == null) j.stop_task = j.io.concurrent(stopRemote, .{j}) catch null;
        if (j.fts_kernel != null and j.stop_task == null) j.stop_task = j.io.concurrent(stopFtsKernel, .{j}) catch null;
    }

    fn run(j: *Job) void {
        j.result = execute(j) catch |err| .{ .output = std.fmt.allocPrint(j.gpa, "{s} failed: {t}", .{ j.name, err }) catch "failed", .failed = true };
        if (j.cancelled.load(.acquire)) j.result.failed = true;
        j.done.store(true, .release);
    }
};

fn execute(j: *Job) !Result {
    const io = j.io;
    // a host that runs fts.exe (not ssh): every host tool through it
    if (j.ssh) |t| if (t.host.kind == .fts) return runFts(j);
    if (std.mem.eql(u8, j.name, "read_output")) return readOutput(j);
    if (std.mem.eql(u8, j.name, "hook")) return runHook(j);
    if (std.mem.eql(u8, j.name, "web_fetch")) return webFetch(j);
    if (std.mem.eql(u8, j.name, "python")) return runPython(j);
    if (std.mem.eql(u8, j.name, "web_search")) return webSearch(j);
    if (std.mem.eql(u8, j.name, "ssh")) return runSsh(j);
    if (std.mem.eql(u8, j.name, "ssh_test")) return runSshOnce(j);
    if (std.mem.eql(u8, j.name, "ssh_run_script")) return runRemoteScript(j);
    // a file tool with "host": on that host, through its session
    if (j.ssh != null and isFileTool(j.name)) return runRemoteFile(j);
    if (std.mem.eql(u8, j.name, "ssh_upload") or std.mem.eql(u8, j.name, "ssh_download")) return runScp(j);
    var root = try Io.Dir.cwd().openDir(io, j.root, .{ .iterate = true });
    defer root.close(io);
    const eq = std.mem.eql;
    if (eq(u8, j.name, "bash")) return runCommand(j);
    if (eq(u8, j.name, "write_file")) return writeLocal(j.gpa, io, root, j.input, j.dry);
    if (eq(u8, j.name, "edit_file")) {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, j.input, " \t\r\n"), "{")) return editJson(j.gpa, io, root, j.input, j.dry);
        return editFile(j.gpa, io, root, j.input, j.dry);
    }
    const Args = struct { path: []const u8 = ".", lines: ?[]const u8 = null, pattern: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, j.gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    const path = safePath(args.path) orelse return refusedPath(j.gpa, args.path);
    if (eq(u8, j.name, "read_file")) return readFile(j.gpa, io, root, j.root, path, args.lines);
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

// ---------------------------------------------------------------------------
//  Long outputs: the start and the end in memory, all of it in a file
// ---------------------------------------------------------------------------

/// Takes a command's output as it comes, of any size, in bounded memory. Up to
/// `max_output` it stays in memory and no file is made. Past that it goes to a
/// file ("tmp-<hex>.log", until a chat takes it: `adoptSaved`).
pub const Sink = struct {
    io: Io,
    dir: []const u8,
    gpa: Allocator,
    /// The first bytes, and the last ones (a ring, at total % its size).
    first: [max_output]u8 = undefined,
    last: [tail_shown]u8 = undefined,
    total: u64 = 0,
    file: ?Io.File = null,
    path: []const u8 = "",
    kept: u64 = 0,
    opened: bool = false,
    /// Rendered: its file is the caller's now.
    given: bool = false,

    pub const Rendered = struct { text: []const u8, saved: ?Saved = null };

    pub fn create(gpa: Allocator, io: Io, dir: []const u8) !*Sink {
        const s = try gpa.create(Sink);
        s.* = .{ .io = io, .dir = dir, .gpa = gpa };
        return s;
    }

    /// Closes it; a file nobody received goes.
    pub fn deinit(s: *Sink) void {
        s.closeFile();
        if (!s.given and s.path.len > 0) Io.Dir.cwd().deleteFile(s.io, s.path) catch {};
    }

    fn closeFile(s: *Sink) void {
        if (s.file) |f| f.close(s.io);
        s.file = null;
    }

    pub fn write(s: *Sink, data: []const u8) void {
        if (data.len == 0) return;
        const before = s.total;
        s.total += data.len;
        // the ring: only what can stay
        const r = data[data.len -| tail_shown..];
        var at: usize = @intCast((s.total - r.len) % tail_shown);
        var left = r;
        while (left.len > 0) {
            const n = @min(left.len, tail_shown - at);
            @memcpy(s.last[at..][0..n], left[0..n]);
            left = left[n..];
            at = 0;
        }
        const room: usize = @intCast(max_output -| before);
        const into = @min(room, data.len);
        if (into > 0) @memcpy(s.first[@intCast(before)..][0..into], data[0..into]);
        if (s.total <= max_output) return;
        if (!s.opened) {
            s.opened = true;
            s.open();
            s.save(&s.first);
        }
        s.save(data[into..]);
    }

    fn open(s: *Sink) void {
        if (s.dir.len == 0) return;
        const dir = Io.Dir.cwd();
        dir.createDirPath(s.io, s.dir) catch return;
        var rnd: [4]u8 = undefined;
        s.io.random(&rnd);
        const path = std.fmt.allocPrint(s.gpa, "{s}{c}tmp-{x}.log", .{ s.dir, std.fs.path.sep, &rnd }) catch return;
        // (it holds whatever the command printed: its owner's only)
        const private: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
        s.file = dir.createFile(s.io, path, .{ .permissions = private }) catch return;
        s.path = path;
    }

    fn save(s: *Sink, data: []const u8) void {
        const f = s.file orelse return;
        const n = @min(data.len, max_saved -| s.kept);
        if (n == 0) {
            if (data.len > 0) s.closeFile();
            return;
        }
        f.writePositionalAll(s.io, data[0..n], s.kept) catch return s.closeFile();
        s.kept += n;
    }

    /// What the model reads, and the file with the whole of it.
    pub fn render(s: *Sink, gpa: Allocator) !Rendered {
        s.closeFile();
        if (s.total <= max_output) return .{ .text = std.mem.trimEnd(u8, s.first[0..@intCast(s.total)], " \r\n") };
        const head = cutHead(s.first[0..head_shown]);
        // the ring in order
        const ordered = try gpa.alloc(u8, tail_shown);
        const at: usize = @intCast(s.total % tail_shown);
        @memcpy(ordered[0 .. tail_shown - at], s.last[at..]);
        @memcpy(ordered[tail_shown - at..], s.last[0..at]);
        const tail = cutTail(ordered);
        const hidden = s.total - head.len - tail.len;
        const kept_any = s.kept > 0;
        const text = try std.fmt.allocPrint(gpa, "{s}\n... ({d} bytes not shown{s}) ...\n{s}", .{
            std.mem.trimEnd(u8, head, "\r\n"),
            hidden,
            if (kept_any) "" else ": they could not be saved",
            std.mem.trimEnd(u8, tail, " \r\n"),
        });
        if (!kept_any) return .{ .text = text };
        s.given = true;
        pruneOutputs(gpa, s.io, s.dir);
        return .{ .text = text, .saved = .{ .file = s.path, .total = s.total, .kept = s.kept, .hidden_from = head.len, .hidden_to = s.total - tail.len } };
    }

    /// For the fts client.
    fn output(s: *Sink) fts_client.Client.Output {
        return .{ .ctx = s, .write = writeOpaque };
    }

    fn writeOpaque(ctx: *anyopaque, data: []const u8) void {
        const s: *Sink = @ptrCast(@alignCast(ctx));
        s.write(data);
    }
};

/// The start of an output, ending at a line's end when one is near, and never
/// inside a character.
fn cutHead(text: []const u8) []const u8 {
    const near = text.len -| 1024;
    if (std.mem.lastIndexOfScalar(u8, text[near..], '\n')) |i| return text[0 .. near + i + 1];
    // back to the start of the last character: it stays only if it is whole
    var start = text.len;
    while (start > 0 and text.len - start < 3 and (text[start - 1] & 0xC0) == 0x80) start -= 1;
    if (start == 0) return text;
    const lead = text[start - 1];
    if (lead < 0xC0) return text;
    const need = std.unicode.utf8ByteSequenceLength(lead) catch return text;
    return if (start - 1 + need > text.len) text[0 .. start - 1] else text;
}

/// The end of an output, from a line's start when one is near.
fn cutTail(text: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, text[0..@min(text.len, 1024)], '\n')) |i| return text[i + 1 ..];
    var start: usize = 0;
    while (start < text.len and start < 3 and (text[start] & 0xC0) == 0x80) start += 1;
    return text[start..];
}

/// A long text a tool already has (an MCP server's answer), as a command's.
pub fn offloadText(gpa: Allocator, io: Io, dir: []const u8, text: []const u8) !Sink.Rendered {
    if (text.len <= max_output) return .{ .text = text };
    const s = try Sink.create(gpa, io, dir);
    defer s.deinit();
    s.write(text);
    return s.render(gpa);
}

/// The output goes to `chat`: its file gets the chat's name (it goes with the
/// chat) and the text says how to read it. `id` of read_output: "12-3fa91c2a".
pub fn adoptSaved(gpa: Allocator, io: Io, chat: u32, saved: Saved, text: []const u8) []const u8 {
    const dir = Io.Dir.cwd();
    const base = std.fs.path.basename(saved.file);
    const hex = base["tmp-".len .. base.len - ".log".len];
    const folder = std.fs.path.dirname(saved.file) orelse ".";
    const hidden = saved.hidden_to - saved.hidden_from;
    const failed = std.fmt.allocPrint(gpa, "{s}\n[{d} bytes of output: {d} are not shown, and could not be saved.]", .{ text, saved.total, hidden }) catch text;
    const path = std.fmt.allocPrint(gpa, "{s}{c}chat{d}-{s}.log", .{ folder, std.fs.path.sep, chat, hex }) catch return failed;
    Io.Dir.rename(dir, saved.file, dir, path, io) catch {
        dir.deleteFile(io, saved.file) catch {};
        return failed;
    };
    if (saved.kept < saved.total) return std.fmt.allocPrint(gpa, "{s}\n[{d} bytes of output: bytes {d}-{d} are not shown. The first {d} bytes are kept as output \"{d}-{s}\": read_output reads any part of them or searches them. The rest is gone but for the end shown here.]", .{ text, saved.total, saved.hidden_from, saved.hidden_to, saved.kept, chat, hex }) catch failed;
    return std.fmt.allocPrint(gpa, "{s}\n[{d} bytes of output: bytes {d}-{d} are not shown. All of it is kept as output \"{d}-{s}\": read_output reads any part of it or searches it.]", .{ text, saved.total, saved.hidden_from, saved.hidden_to, chat, hex }) catch failed;
}

/// A chat goes away: its saved outputs too.
pub fn removeSavedOf(gpa: Allocator, io: Io, chat: u32) void {
    const folder = outputDir();
    if (folder.len == 0) return;
    var d = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
    defer d.close(io);
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "chat{d}-", .{chat}) catch return;
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, prefix)) continue;
        names.append(gpa, gpa.dupe(u8, e.name) catch continue) catch {};
    }
    for (names.items) |n| d.deleteFile(io, n) catch {};
}

/// The folder stays under `max_saved_total`: the oldest go. A "tmp-" file is a
/// command's that still runs, or one lost in a crash when a day old.
fn pruneOutputs(gpa: Allocator, io: Io, folder: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
    defer d.close(io);
    const Entry = struct { name: []const u8, size: u64, mtime: i96 };
    var kept: std.ArrayList(Entry) = .empty;
    var total: u64 = 0;
    const day_ago: i96 = std.Io.Clock.real.now(io).nanoseconds - 24 * std.time.ns_per_hour;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        const st = d.statFile(io, e.name, .{}) catch continue;
        total += st.size;
        if (std.mem.startsWith(u8, e.name, "tmp-")) {
            if (st.mtime.nanoseconds < day_ago) d.deleteFile(io, e.name) catch {};
            continue;
        }
        const name = a.dupe(u8, e.name) catch continue;
        kept.append(a, .{ .name = name, .size = st.size, .mtime = st.mtime.nanoseconds }) catch {};
    }
    if (total <= max_saved_total) return;
    std.mem.sort(Entry, kept.items, {}, struct {
        fn older(_: void, x: Entry, y: Entry) bool {
            return x.mtime < y.mtime;
        }
    }.older);
    for (kept.items) |e| {
        if (total <= max_saved_total) break;
        d.deleteFile(io, e.name) catch continue;
        total -|= e.size;
    }
}

/// What read_output's id names.
pub const OutputId = union(enum) {
    /// A saved output: "12-3fa91c2a".
    file: struct { chat: u32, hex: []const u8 },
    /// A tool message of a chat, whose output left the context: "12-m34".
    message: struct { chat: u32, index: u32 },

    /// null: not an id. (Nothing else gets into a file's name.)
    pub fn parse(id: []const u8) ?OutputId {
        const dash = std.mem.indexOfScalar(u8, id, '-') orelse return null;
        const chat = std.fmt.parseInt(u32, id[0..dash], 10) catch return null;
        const rest = id[dash + 1 ..];
        if (rest.len == 0) return null;
        if (rest[0] == 'm') {
            const index = std.fmt.parseInt(u32, rest[1..], 10) catch return null;
            return .{ .message = .{ .chat = chat, .index = index } };
        }
        if (rest.len != 8) return null;
        for (rest) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
        return .{ .file = .{ .chat = chat, .hex = rest } };
    }
};

pub const ReadOutputArgs = struct { id: []const u8 = "", start: ?u64 = null, bytes: usize = 8 * 1024, pattern: []const u8 = "" };

fn readBytes(args: ReadOutputArgs) usize {
    return @min(if (args.bytes > 0) args.bytes else 8 * 1024, max_output);
}

/// The lines that hold a text, fed in pieces of any size.
const LineSearch = struct {
    gpa: Allocator,
    pattern: []const u8,
    out: std.ArrayList(u8) = .empty,
    line: std.ArrayList(u8) = .empty,
    line_at: u64 = 0,
    pos: u64 = 0,
    matches: usize = 0,
    full: bool = false,

    const max_line = 64 * 1024;
    const shown_line = 400;
    const max_matches = 100;

    fn feed(s: *LineSearch, data: []const u8) !void {
        var rest = data;
        while (rest.len > 0 and !s.full) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const piece = if (nl) |i| rest[0..i] else rest;
            // (a line too long: searched as far as it was kept)
            try s.line.appendSlice(s.gpa, piece[0..@min(piece.len, max_line -| s.line.items.len)]);
            s.pos += piece.len;
            rest = rest[piece.len..];
            if (nl != null) {
                try s.endLine();
                s.pos += 1;
                s.line_at = s.pos;
                rest = rest[1..];
            }
        }
    }

    fn endLine(s: *LineSearch) !void {
        defer s.line.clearRetainingCapacity();
        const l = std.mem.trimEnd(u8, s.line.items, "\r");
        if (l.len == 0 or std.mem.indexOf(u8, l, s.pattern) == null) return;
        s.matches += 1;
        if (s.matches > max_matches or s.out.items.len > max_output) {
            s.full = true;
            return;
        }
        var shown = l[0..@min(l.len, shown_line)];
        while (shown.len > 0 and shown.len < l.len and (l[shown.len] & 0xC0) == 0x80) shown = shown[0 .. shown.len - 1];
        try s.out.print(s.gpa, "@{d}: {s}{s}\n", .{ s.line_at, shown, if (shown.len < l.len) " ..." else "" });
    }

    fn result(s: *LineSearch, a: Allocator, id: []const u8) ![]const u8 {
        if (!s.full and s.line.items.len > 0) try s.endLine();
        if (s.matches == 0) return std.fmt.allocPrint(a, "Output {s}: no line holds that text.", .{id});
        if (s.full) return std.fmt.allocPrint(a, "Output {s}, the first lines that hold it (@ their position in bytes; there are more: narrow the text, or read from a position):\n{s}", .{ id, s.out.items });
        return std.fmt.allocPrint(a, "Output {s}, {d} lines hold it (@ their position in bytes):\n{s}", .{ id, s.matches, s.out.items });
    }
};

/// read_output on a text in memory (a tool message's output).
pub fn readOutputText(a: Allocator, text: []const u8, args: ReadOutputArgs) !Result {
    if (args.pattern.len > 0) {
        var search: LineSearch = .{ .gpa = a, .pattern = args.pattern };
        try search.feed(text);
        return .{ .output = try search.result(a, args.id) };
    }
    const max = readBytes(args);
    const from: usize = @intCast(@min(args.start orelse (text.len -| max), text.len));
    var end = @min(text.len, from + max);
    while (end > from and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return .{ .output = try std.fmt.allocPrint(a, "Output {s}: bytes {d}-{d} of {d}.\n\n{s}", .{ args.id, from, end, text.len, text[from..end] }) };
}

/// read_output on a saved output.
fn readOutput(j: *Job) !Result {
    const gpa = j.gpa;
    const io = j.io;
    const args = std.json.parseFromSliceLeaky(ReadOutputArgs, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    const id = OutputId.parse(args.id) orelse return .{ .output = "that is not the id of an output", .failed = true };
    if (id != .file) return .{ .output = "that is not the id of an output", .failed = true };
    const path = try std.fmt.allocPrint(gpa, "{s}{c}chat{d}-{s}.log", .{ j.output_dir, std.fs.path.sep, id.file.chat, id.file.hex });
    const gone: Result = .{ .output = try std.fmt.allocPrint(gpa, "Output {s} is no longer kept (only the latest are). Run the tool again if you need it.", .{args.id}), .failed = true };
    const dir = Io.Dir.cwd();
    _ = dir.statFile(io, path, .{}) catch return gone;
    if (args.pattern.len > 0) {
        const f = dir.openFile(io, path, .{}) catch return gone;
        defer f.close(io);
        var search: LineSearch = .{ .gpa = gpa, .pattern = args.pattern };
        const chunk = try gpa.alloc(u8, 64 * 1024);
        var at: u64 = 0;
        while (!search.full and !j.cancelled.load(.acquire)) {
            const n = f.readPositional(io, &.{chunk}, at) catch return gone;
            if (n == 0) break;
            at += n;
            try search.feed(chunk[0..n]);
        }
        return .{ .output = try search.result(gpa, args.id) };
    }
    const piece = bg.read(gpa, io, path, 0, args.start, readBytes(args)) catch return gone;
    return .{ .output = try std.fmt.allocPrint(gpa, "Output {s}: bytes {d}-{d} of {d}.\n\n{s}", .{ args.id, piece.first, piece.first + piece.text.len, piece.total, piece.text }) };
}

fn readFile(gpa: Allocator, io: Io, root: Io.Dir, root_path: []const u8, path: []const u8, lines: ?[]const u8) !Result {
    const data = root.readFileAlloc(io, path, gpa, .limited(read_limit)) catch |err| {
        if (err == error.StreamTooLong) {
            // its first bytes say what it is
            var head: [16]u8 = undefined;
            const f = try root.openFile(io, path, .{});
            defer f.close(io);
            const n = f.readPositional(io, &.{&head}, 0) catch 0;
            return tooLarge(gpa, path, head[0..n]);
        }
        return .{ .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}", .{ path, err }), .failed = true };
    };
    const disk_path = if (root_path.len > 0) std.fs.path.join(gpa, &.{ root_path, path }) catch null else null;
    return fileContentsExt(gpa, io, disk_path, path, data, lines);
}

/// The most read_file takes of a file.
const read_limit = 4 << 20;

fn tooLarge(gpa: Allocator, path: []const u8, head: []const u8) !Result {
    if (protocol.types.imageMime(head) != null) return imageTooLarge(gpa, path, "over 4 MB");
    return .{ .output = try std.fmt.allocPrint(gpa, "{s} is larger than 4 MB: read a part of it with grep or a command, or download it", .{path}), .failed = true };
}

fn imageTooLarge(gpa: Allocator, path: []const u8, how: []const u8) !Result {
    return .{ .output = try std.fmt.allocPrint(gpa, "{s} is an image too large to show ({s}; at most {d} MB and {d} pixels on a side). Make a smaller copy with a command (Python with Pillow, or ImageMagick) and read that.", .{ path, how, protocol.types.max_tool_image_bytes / 4 * 3 >> 20, protocol.types.max_image_side }), .failed = true };
}

/// What read_file gives for a file's contents, wherever it came from: an image
/// for the model, a refusal for what is not text, or numbered lines.
fn fileContents(gpa: Allocator, path: []const u8, data: []const u8, lines: ?[]const u8) !Result {
    return fileContentsExt(gpa, null, null, path, data, lines);
}

fn fileContentsExt(gpa: Allocator, io: ?Io, disk_path: ?[]const u8, path: []const u8, data: []const u8, lines: ?[]const u8) !Result {
    const types = protocol.types;
    if (types.imageMime(data)) |mime| {
        // (checked here: an image the API refuses stays in the chat's history,
        // and fails every later request)
        if (std.base64.standard.Encoder.calcSize(data.len) > types.max_tool_image_bytes) {
            return imageTooLarge(gpa, path, try std.fmt.allocPrint(gpa, "{d} KB", .{data.len / 1024}));
        }
        const size = types.imageSizeRaw(data);
        if (size == null or !types.imageComplete(mime, data) or size.?.w == 0 or size.?.h == 0) {
            return .{ .output = try std.fmt.allocPrint(gpa, "{s} looks like a damaged {s} file (cut short, or its header cannot be read): not shown", .{ path, mime }), .failed = true };
        }
        if (size.?.w > types.max_image_side or size.?.h > types.max_image_side) {
            return imageTooLarge(gpa, path, try std.fmt.allocPrint(gpa, "{d} x {d} pixels", .{ size.?.w, size.?.h }));
        }
        const images = try gpa.alloc(types.Image, 1);
        images[0] = .{ .mime = mime, .data = try base64(gpa, data) };
        return .{
            .output = try std.fmt.allocPrint(gpa, "[image {s}: {s}, {d} x {d}, {d} bytes, shown to the model]", .{ path, mime, size.?.w, size.?.h, data.len }),
            .images = images,
        };
    }
    if (docs.kindOf(path, data)) |kind| {
        const extracted = docs.extract(gpa, io, disk_path, path, data) catch |err|
            return .{ .output = try std.fmt.allocPrint(gpa, "cannot extract {s} ({t}): {t}", .{ path, kind, err }), .failed = true };
        if (extracted) |txt| {
            if (txt.len == 0) {
                return .{ .output = try std.fmt.allocPrint(gpa, "[{t} {s}: no extractable text (scanned image or empty)]", .{ kind, path }) };
            }
            const header = try std.fmt.allocPrint(gpa, "[extracted from {t}: {s}]\n{s}", .{ kind, path, txt });
            return numberLines(gpa, header, lines);
        }
    }
    if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) != null) {
        return .{ .output = try std.fmt.allocPrint(gpa, "{s} is not text ({d} bytes, binary or UTF-16): not shown. Images are shown when they are PNG, JPEG, GIF or WebP; for others, convert them or use a command.", .{ path, data.len }), .failed = true };
    }
    return numberLines(gpa, data, lines);
}

/// A tool's images, for a model that cannot read them: said, not sent.
pub fn imagesFor(gpa: Allocator, model_reads: bool, r: Result) Result {
    if (model_reads or r.images.len == 0) return r;
    var out = r;
    out.images = &.{};
    out.output = std.fmt.allocPrint(gpa, "{s}\nThis model reads no images, so it cannot see this one: delegate_task with a model that reads images can look at it, or ask the user.", .{r.output}) catch r.output;
    return out;
}

/// The lines of `data` (a range "10-40", or all), numbered.
fn numberLines(gpa: Allocator, data: []const u8, lines: ?[]const u8) !Result {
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
        const before = out.items.len;
        const clean = std.mem.trimEnd(u8, line, "\r");
        try out.print(gpa, "{d: <5} {s}\n", .{ n, clean });
        if (out.items.len <= max_output) continue;
        if (before == 0) {
            // one line longer than all that can be shown
            var end: usize = max_output;
            while (end > 0 and (out.items[end] & 0xC0) == 0x80) end -= 1;
            out.shrinkRetainingCapacity(end);
            try out.print(gpa, "\n... (line {d} is {d} bytes long: only its start is shown; grep or a command can read other parts of it)", .{ n, clean.len });
            return .{ .output = out.items };
        }
        // whole lines only, and how to read the others
        out.shrinkRetainingCapacity(before);
        const rest = it.rest();
        const open_end: usize = if (rest.len > 0 and rest[rest.len - 1] != '\n') 1 else 0;
        const lines_in_all = n + std.mem.count(u8, rest, "\n") + open_end;
        try out.print(gpa, "... (lines {d}-{d} are not shown, at most {d} KB at a time: \"lines\" reads them)", .{ n, @min(last, lines_in_all), max_output / 1024 });
        return .{ .output = out.items };
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "(no lines in that range)");
    return .{ .output = out.items };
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
/// The most a file that is not text may weigh (saved, not read).
const max_file = 50 << 20;
/// A fetch that takes longer stops.
const fetch_seconds = 30;
/// Redirects followed (each one checked like the first address).
const max_redirects = 5;

const Page = struct {
    status: u16 = 0,
    content_type: []const u8 = "",
    /// The address it came from in the end (after redirects).
    url: []const u8 = "",
    body: []const u8 = "",
    /// It came from a local or LAN address (one of the hops).
    local: bool = false,
    /// Rendered by this browser (its scripts run).
    rendered: []const u8 = "",
    /// The browser's requests refused (local or LAN addresses).
    blocked: u32 = 0,
};

/// Why a fetch did not go out: the address it would have reached.
const Refusal = struct { url: []const u8 = "", addr: []const u8 = "" };

fn webFetch(j: *Job) !Result {
    const gpa = j.gpa;
    const Args = struct { url: []const u8 = "", start: usize = 0, local: bool = false, render: bool = false };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"url\": \"https://...\"}", .failed = true };
    const url = std.mem.trim(u8, args.url, " \t\r\n");
    if (!std.ascii.startsWithIgnoreCase(url, "http://") and !std.ascii.startsWithIgnoreCase(url, "https://"))
        return .{ .output = "only http:// and https:// addresses", .failed = true };
    // a local address only when the user was asked: a local host (always
    // asked), or "local": true (asked too; see types.fetchNeedsApproval)
    const public_in_test = browser_public_port != 0 and if (std.Uri.parse(url)) |u| u.port == browser_public_port else |_| false;
    const allow_local = args.local or (protocol.types.isLocalHost(protocol.types.hostOf(url)) and !public_in_test);
    var refusal: Refusal = .{};
    var page = cacheGet(gpa, j.io, url) orelse blk: {
        // on its own task: a stop, or the time limit, cancels it
        var done: std.atomic.Value(bool) = .init(false);
        var future = try j.io.concurrent(fetchPage, .{ gpa, j.io, url, allow_local, &refusal, &done });
        const late = waitDone(j, &done);
        const p = future.cancel(j.io) catch |err| {
            if (late) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: no answer within {d} s", .{ url, fetch_seconds }), .failed = true };
            if (err == error.Canceled) return .{ .output = "stopped", .failed = true };
            if (err == error.LocalAddress) return localRefused(gpa, url, refusal);
            if (err == error.StreamTooLong) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: larger than {d} MB", .{ url, max_page >> 20 }), .failed = true };
            return .{ .output = try std.fmt.allocPrint(gpa, "{s}: {t}", .{ url, err }), .failed = true };
        };
        if (p.status < 400) cachePut(j.io, url, p);
        break :blk p;
    };
    // (from the cache: reached through a local address, and not asked for now)
    if (page.local and !allow_local) return localRefused(gpa, url, .{ .url = page.url, .addr = "a local address" });
    if (page.status >= 400) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: HTTP {d}\n{s}", .{ page.url, page.status, pageText(gpa, page)[0..@min(pageText(gpa, page).len, 2000)] }), .failed = true };
    if (!isText(page)) return saveDownload(j, page);
    // a page built by its scripts: rendered in a headless browser (when the
    // server has one), when it looks so or when asked
    var note: []const u8 = "";
    if (isHtml(page) and (args.render or looksScripted(gpa, page))) {
        if (browser.configured) |b| {
            if (try renderedPage(j, b, url, allow_local, &note)) |p| page = p;
        } else note = "This page seems to be built by its scripts, and the server has no headless browser to run them (AGENT_BROWSER: Edge, Chrome, Chromium or Lightpanda): what follows may be incomplete.";
    }
    const text = pageText(gpa, page);
    const out = try pageSlice(gpa, page, text, args.start);
    return .{ .output = if (note.len > 0) try std.fmt.allocPrint(gpa, "({s})\n{s}", .{ note, out }) else out };
}

const browser = @import("browser.zig");

/// How long a render may take in all (the browser's start included).
const render_seconds = 30;

/// Tests: requests to this port count as public (all is local in a test).
pub var browser_public_port: u16 = 0;

/// The browser's requests: refused for a local or LAN address.
fn browserAllowed(_: *anyopaque, gpa: Allocator, io: Io, url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (browser_public_port != 0 and uri.port == browser_public_port) return true;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const component = uri.host orelse return false;
    const raw = component.toRaw(&host_buf) catch return false;
    const host = if (raw.len > 1 and raw[0] == '[') std.mem.trim(u8, raw, "[]") else raw;
    var addr: []const u8 = "";
    // (a name that does not resolve: the browser fails it itself)
    const local = localAddressOf(gpa, io, host, &addr) catch return true;
    return !local;
}

/// The page rendered by `b` (from the cache when it was lately); null: it
/// failed (`note` says so: the page as served is used).
fn renderedPage(j: *Job, b: browser.Browser, url: []const u8, allow_local: bool, note: *[]const u8) !?Page {
    const gpa = j.gpa;
    const key = try std.fmt.allocPrint(gpa, "render {s}", .{url});
    if (cacheGet(gpa, j.io, key)) |p| {
        // (rendered with local addresses allowed: not for a call without)
        if (!p.local or allow_local) return p;
    }
    var done: std.atomic.Value(bool) = .init(false);
    var why: []const u8 = "";
    var out: Page = .{};
    var future = try j.io.concurrent(renderTask, .{ gpa, j.io, b, url, allow_local, &out, &why, &done });
    const late = waitDoneFor(j, &done, render_seconds);
    future.cancel(j.io) catch |err| {
        if (j.cancelled.load(.acquire)) return error.Canceled;
        const reason = if (late) try std.fmt.allocPrint(gpa, "over {d} s", .{render_seconds}) else if (why.len > 0) why else @errorName(err);
        note.* = try std.fmt.allocPrint(gpa, "rendering it with {s} failed ({s}): this is the page as served, without its scripts", .{ b.name(), reason });
        return null;
    };
    cachePut(j.io, key, out);
    return out;
}

fn renderTask(gpa: Allocator, io: Io, b: browser.Browser, url: []const u8, allow_local: bool, out: *Page, why: *[]const u8, done: *std.atomic.Value(bool)) anyerror!void {
    defer done.store(true, .release);
    var ctx: u8 = 0;
    const r = try browser.render(gpa, io, b, url, .{
        .allow_local = allow_local,
        .check = .{ .ctx = &ctx, .allowed = browserAllowed },
        .max_html = max_page,
        .environ = child_environ,
    }, why);
    out.* = .{
        .status = 200,
        .content_type = "text/html",
        .url = r.url,
        .body = r.html,
        .local = allow_local,
        .rendered = if (r.partial) try std.fmt.allocPrint(gpa, "{s}, cut at the time limit", .{b.name()}) else b.name(),
        .blocked = r.blocked,
    };
}

/// A page that its scripts are meant to fill: hardly any text but scripts,
/// or a "please enable JavaScript".
fn looksScripted(gpa: Allocator, page: Page) bool {
    if (std.ascii.findIgnoreCase(page.body, "<script") == null) return false;
    const text = std.mem.trim(u8, pageText(gpa, page), " \t\r\n");
    if (text.len < 300) return true;
    const asks = [_][]const u8{ "enable javascript", "javascript is required", "requires javascript", "javascript is disabled", "turn on javascript", "javascript to run this app", "activate javascript" };
    // (in the page as served: a <noscript> is not in its text)
    if (text.len < 3000) for (asks) |a| if (std.ascii.findIgnoreCase(page.body, a) != null) return true;
    return false;
}

fn localRefused(gpa: Allocator, url: []const u8, r: Refusal) !Result {
    const via = if (r.url.len > 0 and !std.mem.eql(u8, r.url, url)) try std.fmt.allocPrint(gpa, " (it leads to {s})", .{r.url}) else "";
    return .{ .output = try std.fmt.allocPrint(gpa, "{s}{s} is a local or LAN address ({s}): not fetched without the user's approval. If it is needed, call web_fetch again with \"local\": true to ask the user.", .{ url, via, r.addr }), .failed = true };
}

fn isText(page: Page) bool {
    const ct = page.content_type;
    if (ct.len == 0) return std.unicode.utf8ValidateSlice(page.body[0..@min(page.body.len, 4096)]) and std.mem.indexOfScalar(u8, page.body[0..@min(page.body.len, 4096)], 0) == null;
    return std.ascii.startsWithIgnoreCase(ct, "text/") or std.ascii.findIgnoreCase(ct, "json") != null or
        std.ascii.findIgnoreCase(ct, "xml") != null or std.ascii.findIgnoreCase(ct, "javascript") != null;
}

/// A file that is not text (a PDF, an image, an archive): saved in the
/// workspace's downloads/ folder, under the name in its address (a new
/// name when one is taken). What reads it is decided by the agent.
fn saveDownload(j: *Job, page: Page) !Result {
    const gpa = j.gpa;
    const ct = if (page.content_type.len > 0) page.content_type else "unknown type";
    if (j.root.len == 0) return .{ .output = try std.fmt.allocPrint(gpa, "{s}: {s} ({d} bytes) is not text, and this workspace has no folder to save it in", .{ page.url, ct, page.body.len }), .failed = true };
    var root = try Io.Dir.cwd().openDir(j.io, j.root, .{});
    defer root.close(j.io);
    try root.createDirPath(j.io, "downloads");
    const name = try downloadName(gpa, page.url, page.content_type);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    var n: u32 = 1;
    while (true) : (n += 1) {
        const path = if (n == 1) try std.fmt.allocPrint(gpa, "downloads/{s}", .{name}) else try std.fmt.allocPrint(gpa, "downloads/{s}-{d}{s}", .{ name[0..dot], n, name[dot..] });
        const f = root.createFile(j.io, path, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => if (n < 1000) continue else return err,
            else => return err,
        };
        defer f.close(j.io);
        try f.writePositionalAll(j.io, page.body, 0);
        return .{ .output = try std.fmt.allocPrint(gpa, "{s} is not text ({s}, {d} bytes): saved as {s} in the workspace. web_fetch does not read it.", .{ page.url, ct, page.body.len, path }) };
    }
}

/// The file name of an address ("report.pdf" of ".../report.pdf?x=1"): safe
/// characters only, an extension from the type when it has none.
fn downloadName(gpa: Allocator, url: []const u8, content_type: []const u8) ![]const u8 {
    // the path, after the host
    const after = (std.mem.indexOf(u8, url, "://") orelse 0) + 3;
    var path = url[@min(url.len, after)..];
    path = path[0 .. std.mem.indexOfAny(u8, path, "?#") orelse path.len];
    path = path[(std.mem.indexOfScalar(u8, path, '/') orelse path.len)..];
    const last = std.mem.trimEnd(u8, path, "/");
    var base = last[(std.mem.lastIndexOfScalar(u8, last, '/') orelse return gpa.dupe(u8, "download")) + 1 ..];
    if (base.len > 100) base = base[base.len - 100 ..];
    var out: std.ArrayList(u8) = .empty;
    for (base) |c| try out.append(gpa, if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') c else '_');
    const name = std.mem.trim(u8, out.items, "._");
    if (name.len == 0) return gpa.dupe(u8, "download");
    if (std.mem.indexOfScalar(u8, name, '.') != null) return name;
    const ext: []const u8 = for ([_][2][]const u8{
        .{ "pdf", ".pdf" },     .{ "png", ".png" },   .{ "jpeg", ".jpg" }, .{ "gif", ".gif" }, .{ "webp", ".webp" },
        .{ "zip", ".zip" },     .{ "gzip", ".gz" },   .{ "msword", ".doc" }, .{ "spreadsheetml", ".xlsx" },
        .{ "wordprocessingml", ".docx" }, .{ "presentationml", ".pptx" },
    }) |e| {
        if (std.ascii.findIgnoreCase(content_type, e[0]) != null) break e[1];
    } else "";
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ name, ext });
}

/// Until a request on its own task is done, the job is stopped, or the time
/// limit is past (true: late). The caller then cancels the task.
fn waitDone(j: *Job, done: *std.atomic.Value(bool)) bool {
    return waitDoneFor(j, done, fetch_seconds);
}

fn waitDoneFor(j: *Job, done: *std.atomic.Value(bool), seconds: i64) bool {
    const t0 = Io.Clock.awake.now(j.io);
    while (!done.load(.acquire)) {
        if (j.cancelled.load(.acquire)) return false;
        if (t0.durationTo(Io.Clock.awake.now(j.io)).nanoseconds > seconds * std.time.ns_per_s) return true;
        j.io.sleep(.fromMilliseconds(20), .awake) catch return false;
    }
    return false;
}

/// Whether `host` is, or leads to, a local or LAN address (the first one
/// found, written in `addr`). Every address of the name is looked at.
/// (Known gap: a name that answers differently by the time the request
/// connects, DNS rebinding.)
fn localAddressOf(gpa: Allocator, io: Io, host: []const u8, addr: *[]const u8) !bool {
    if (protocol.types.isLocalHost(host)) {
        addr.* = try gpa.dupe(u8, host);
        return true;
    }
    const name = std.Io.net.HostName.init(host) catch return false;
    var buf: [32]std.Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buf);
    try name.lookup(io, &queue, .{ .port = 0 });
    while (queue.getOne(io)) |r| switch (r) {
        .address => |a| if (protocol.types.isLocalIp(a)) {
            // (the address alone: "127.0.0.1", "::1")
            const full = try std.fmt.allocPrint(gpa, "{f}", .{a});
            const no_port = full[0 .. std.mem.lastIndexOfScalar(u8, full, ':') orelse full.len];
            addr.* = std.mem.trim(u8, no_port, "[]");
            return true;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => |e| return e,
    }
    return false;
}

/// GET `url`, following redirects; every hop's host is checked: a local or
/// LAN address only with `allow_local` (else error.LocalAddress, `refusal`
/// says which).
fn fetchPage(gpa: Allocator, io: Io, url0: []const u8, allow_local: bool, refusal: *Refusal, done: *std.atomic.Value(bool)) anyerror!Page {
    defer done.store(true, .release);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var url = url0;
    var local = false;
    var hops: usize = 0;
    while (true) : (hops += 1) {
        const uri = try std.Uri.parse(url);
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const component = uri.host orelse return error.UriMissingHost;
        const raw = component.toRaw(&host_buf) catch return error.NameTooLong;
        // ("[::1]": the address)
        const host = if (raw.len > 1 and raw[0] == '[') std.mem.trim(u8, raw, "[]") else raw;
        var addr: []const u8 = "";
        const public_in_test = browser_public_port != 0 and uri.port == browser_public_port;
        if (!public_in_test and try localAddressOf(gpa, io, host, &addr)) {
            if (!allow_local) {
                refusal.* = .{ .url = url, .addr = addr };
                return error.LocalAddress;
            }
            local = true;
        }
        var req = try client.request(.GET, uri, .{
            // (followed here: each address is checked first)
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{ .user_agent = .{ .override = "AgentStudio/1.0 (web_fetch)" } },
            .extra_headers = &.{.{ .name = "accept", .value = "text/html,text/plain,application/json,application/xml;q=0.9,*/*;q=0.5" }},
        });
        defer req.deinit();
        try req.sendBodiless();
        var head_buf: [8 * 1024]u8 = undefined;
        var response = try req.receiveHead(&head_buf);
        if (response.head.status.class() == .redirect) {
            if (hops >= max_redirects) return error.TooManyHttpRedirects;
            const location = response.head.location orelse return error.HttpRedirectLocationMissing;
            var buf: [8 * 1024]u8 = undefined;
            if (location.len > buf.len / 2) return error.HttpRedirectLocationOversize;
            @memcpy(buf[0..location.len], location);
            var aux: []u8 = buf[0..];
            const next = try uri.resolveInPlace(location.len, &aux);
            url = try std.fmt.allocPrint(gpa, "{f}", .{next.fmt(.{ .scheme = true, .authority = true, .path = true, .query = true })});
            continue;
        }
        // (the head's bytes are not valid once the body is read)
        var page: Page = .{
            .status = @intFromEnum(response.head.status),
            .content_type = try gpa.dupe(u8, response.head.content_type orelse ""),
            .url = url,
            .local = local,
        };
        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        // a file that is not text may be larger (it is saved, not read)
        const limit: usize = if (page.content_type.len == 0 or isText(.{ .content_type = page.content_type })) max_page else max_file;
        var transfer_buf: [16 * 1024]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        page.body = r.allocRemaining(gpa, .limited(limit)) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse err,
            else => |e| return e,
        };
        return page;
    }
}

// ---------------------------------------------------------------------------
//  The pages fetched lately (a long page is read in parts: one download)
// ---------------------------------------------------------------------------

/// How long a page is kept, and how much is kept in all.
const cache_seconds = 15 * 60;
const cache_max = 20 << 20;

const Cached = struct {
    key: []const u8,
    page: Page,
    at: Io.Timestamp,
    size: usize,
    /// (in smp_allocator, freed with the entry)
    mem: std.heap.ArenaAllocator,
};

var cache_lock: Io.Mutex = .init;
var cache: std.ArrayList(*Cached) = .empty;

/// A copy (in `gpa`) of the page fetched for `url` lately.
fn cacheGet(gpa: Allocator, io: Io, url: []const u8) ?Page {
    cache_lock.lockUncancelable(io);
    defer cache_lock.unlock(io);
    cacheExpire(io);
    for (cache.items) |e| if (std.mem.eql(u8, e.key, url)) {
        const p = e.page;
        return .{
            .status = p.status,
            .content_type = gpa.dupe(u8, p.content_type) catch return null,
            .url = gpa.dupe(u8, p.url) catch return null,
            .body = gpa.dupe(u8, p.body) catch return null,
            .local = p.local,
            .rendered = gpa.dupe(u8, p.rendered) catch return null,
            .blocked = p.blocked,
        };
    };
    return null;
}

fn cachePut(io: Io, url: []const u8, page: Page) void {
    const size = url.len + page.url.len + page.content_type.len + page.body.len;
    if (size > cache_max / 4) return;
    const e = heap.gpa.create(Cached) catch return;
    e.mem = .init(heap.gpa);
    const a = e.mem.allocator();
    e.key = a.dupe(u8, url) catch return cacheFree(e);
    e.page = .{
        .status = page.status,
        .content_type = a.dupe(u8, page.content_type) catch return cacheFree(e),
        .url = a.dupe(u8, page.url) catch return cacheFree(e),
        .body = a.dupe(u8, page.body) catch return cacheFree(e),
        .local = page.local,
        .rendered = a.dupe(u8, page.rendered) catch return cacheFree(e),
        .blocked = page.blocked,
    };
    e.at = Io.Clock.awake.now(io);
    e.size = size;
    cache_lock.lockUncancelable(io);
    defer cache_lock.unlock(io);
    // the same address again: the new page
    var i: usize = 0;
    while (i < cache.items.len) {
        if (std.mem.eql(u8, cache.items[i].key, url)) cacheFree(cache.orderedRemove(i)) else i += 1;
    }
    cache.append(heap.gpa, e) catch return cacheFree(e);
    // the oldest go first
    var total: usize = 0;
    for (cache.items) |c| total += c.size;
    while (total > cache_max and cache.items.len > 1) {
        const old = cache.orderedRemove(0);
        total -= old.size;
        cacheFree(old);
    }
}

/// (cache_lock held)
fn cacheExpire(io: Io) void {
    const now = Io.Clock.awake.now(io);
    var i: usize = 0;
    while (i < cache.items.len) {
        if (cache.items[i].at.durationTo(now).nanoseconds > cache_seconds * std.time.ns_per_s) cacheFree(cache.orderedRemove(i)) else i += 1;
    }
}

fn cacheFree(e: *Cached) void {
    e.mem.deinit();
    heap.gpa.destroy(e);
}

/// Tests: an empty cache.
pub fn cacheClear(io: Io) void {
    cache_lock.lockUncancelable(io);
    defer cache_lock.unlock(io);
    for (cache.items) |e| cacheFree(e);
    cache.clearRetainingCapacity();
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
    if (page.rendered.len > 0) try out.print(gpa, " · rendered by {s}", .{page.rendered});
    if (page.blocked > 0) try out.print(gpa, " · {d} of its requests to local or LAN addresses blocked", .{page.blocked});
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
/// What edit_file takes: one change, or several at once.
const EditArgs = struct {
    host: []const u8 = "",
    path: []const u8 = ".",
    lines: ?[]const u8 = null,
    pattern: []const u8 = "",
    old_string: []const u8 = "",
    new_string: ?[]const u8 = null,
    replace_all: bool = false,
    edits: []const Edit = &.{},
};

pub const Edit = struct { old_string: []const u8 = "", new_string: []const u8 = "", replace_all: bool = false };

/// What a call asks for: a new file, or changes to one that is there.
const EditPlan = union(enum) {
    create: []const u8,
    change: []const Edit,
    refused: []const u8,
};

fn editPlan(gpa: Allocator, args: EditArgs) !EditPlan {
    // (some models fill the fields they do not use with "": those are not there)
    var real: std.ArrayList(Edit) = .empty;
    for (args.edits) |e| {
        if (e.old_string.len > 0 or e.new_string.len > 0) try real.append(gpa, e);
    }
    if (real.items.len > 0) {
        const new_given = if (args.new_string) |n| n.len > 0 else false;
        if (args.old_string.len > 0 or new_given) return .{ .refused = "give either edits, or old_string and new_string: not both. Nothing changed." };
        for (real.items, 1..) |e, i| {
            if (e.old_string.len == 0) return .{ .refused = try std.fmt.allocPrint(gpa, "edit {d}: its old_string is empty (a new file is one edit_file call, without edits). Nothing changed.", .{i}) };
        }
        return .{ .change = real.items };
    }
    const new = args.new_string orelse return .{ .refused = "give old_string and new_string, or edits. Nothing changed." };
    if (args.old_string.len == 0) return .{ .create = new };
    const one = try gpa.alloc(Edit, 1);
    one[0] = .{ .old_string = args.old_string, .new_string = new, .replace_all = args.replace_all };
    return .{ .change = one };
}

/// Local edits take turns: another chat or subagent of this worker must not
/// read a file between this one's reading it and writing it, or one change is
/// lost. (Another process is not stopped by this.)
var local_edit_lock: Io.Mutex = .init;

fn editJson(gpa: Allocator, io: Io, root: Io.Dir, input: []const u8, dry: bool) !Result {
    const args = std.json.parseFromSliceLeaky(EditArgs, gpa, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    const path = safePath(args.path) orelse return refusedPath(gpa, args.path);
    switch (try editPlan(gpa, args)) {
        .refused => |why| return .{ .output = why, .failed = true },
        .create => |content| {
            local_edit_lock.lockUncancelable(io);
            defer local_edit_lock.unlock(io);
            // a new file (not over an existing one)
            if (root.statFile(io, path, .{})) |_| {
                return .{ .output = try std.fmt.allocPrint(gpa, "{s} exists: give the text to replace, or use write_file to replace all of it", .{path}), .failed = true };
            } else |_| {}
            const diff = try wholeDiff(gpa, "", content);
            if (dry) return .{ .output = "", .diff = diff };
            if (std.fs.path.dirname(path)) |dir| try root.createDirPath(io, dir);
            try writeWhole(gpa, io, root, path, content);
            return .{ .output = try std.fmt.allocPrint(gpa, "created {s} ({d} bytes)", .{ path, content.len }), .diff = diff };
        },
        .change => |edits| return editLocal(gpa, io, root, path, edits, dry),
    }
}

/// "// path[, anything]" then "-" lines (the old text) and "+" lines (the new).
fn editFile(gpa: Allocator, io: Io, root: Io.Dir, input: []const u8, dry: bool) !Result {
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
    const one = try gpa.alloc(Edit, 1);
    one[0] = .{ .old_string = old.items, .new_string = new.items };
    return editLocal(gpa, io, root, path, one, dry);
}

/// Tests: runs between an edit's read and its write (another program).
var test_before_write: ?*const fn (Io, Io.Dir, []const u8) void = null;

/// Another program (or another workspace's worker on the same folder) changed
/// the file since it was read as `before` (null: it was not there): the
/// write is refused, so its change is not lost. Read again just before the
/// write: what is left is the moment of the write itself.
fn changedSince(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8, before: ?[]const u8) !?Result {
    if (builtin.is_test) if (test_before_write) |f| f(io, root, path);
    const now: ?[]const u8 = root.readFileAlloc(io, path, gpa, .limited(8 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return null,
    };
    const same = if (before) |b| (if (now) |n| std.mem.eql(u8, b, n) else false) else now == null;
    if (same) return null;
    return .{ .output = try std.fmt.allocPrint(gpa, "{s} was changed by another program while this edit was made: nothing changed. Read it again, then make the edit on what it holds now.", .{path}), .failed = true };
}

fn editLocal(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8, edits: []const Edit, dry: bool) !Result {
    local_edit_lock.lockUncancelable(io);
    defer local_edit_lock.unlock(io);
    const data = root.readFileAlloc(io, path, gpa, .limited(8 << 20)) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}", .{ path, err }),
        .failed = true,
    };
    switch (try applyEdits(gpa, data, edits, path)) {
        .refused => |r| return r,
        .updated => |u| {
            if (dry) return .{ .output = u.summary, .diff = u.diff };
            if (try changedSince(gpa, io, root, path, data)) |no| return no;
            writeWhole(gpa, io, root, path, u.text) catch |err| return .{
                .output = try std.fmt.allocPrint(gpa, "cannot write {s}: {t}. Nothing changed.", .{ path, err }),
                .failed = true,
            };
            return .{ .output = u.summary, .diff = u.diff };
        },
    }
}

// ---------------------------------------------------------------------------
//  write_file: a new file, or all of one
// ---------------------------------------------------------------------------

const WriteArgs = struct { host: []const u8 = "", path: []const u8 = "", content: ?[]const u8 = null };

/// Why `content` must not replace the file holding `old` (null: it may).
fn writeRefusal(gpa: Allocator, where: []const u8, old: []const u8, content: []const u8) !?Result {
    if (std.mem.eql(u8, old, content)) return .{ .output = try std.fmt.allocPrint(gpa, "this changes nothing in {s}: it already holds that text", .{where}), .failed = true };
    // (text from a model cannot be what such a file should hold)
    if (protocol.types.imageMime(old) != null or std.mem.indexOfScalar(u8, old[0..@min(old.len, 8192)], 0) != null) {
        return .{ .output = try std.fmt.allocPrint(gpa, "{s} is not a text file ({d} bytes): write_file does not replace it. Nothing changed.", .{ where, old.len }), .failed = true };
    }
    return null;
}

/// What a write did. The lines and bytes it had: a model that replaced a large
/// file by a small one by mistake can see it here.
fn writeSummary(gpa: Allocator, where: []const u8, old: ?[]const u8, content: []const u8) ![]const u8 {
    const f = old orelse return std.fmt.allocPrint(gpa, "created {s} ({d} bytes)", .{ where, content.len });
    return std.fmt.allocPrint(gpa, "replaced all of {s}: {d} bytes, {d} lines (it had {d} bytes, {d} lines)", .{ where, content.len, countLines(content), f.len, countLines(f) });
}

fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    return std.mem.count(u8, text, "\n") + @intFromBool(text[text.len - 1] != '\n');
}

fn writeLocal(gpa: Allocator, io: Io, root: Io.Dir, input: []const u8, dry: bool) !Result {
    const args = std.json.parseFromSliceLeaky(WriteArgs, gpa, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    if (args.path.len == 0) return .{ .output = "no path", .failed = true };
    const content = args.content orelse return .{ .output = "no content", .failed = true };
    const path = safePath(args.path) orelse return refusedPath(gpa, args.path);
    local_edit_lock.lockUncancelable(io);
    defer local_edit_lock.unlock(io);
    const old: ?[]const u8 = root.readFileAlloc(io, path, gpa, .limited(8 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        error.StreamTooLong => return .{ .output = try std.fmt.allocPrint(gpa, "{s} is larger than 8 MB: write_file does not replace it. Nothing changed.", .{path}), .failed = true },
        else => return .{ .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}. Nothing changed.", .{ path, err }), .failed = true },
    };
    if (old) |o| if (try writeRefusal(gpa, path, o, content)) |no| return no;
    const diff = try wholeDiff(gpa, old orelse "", content);
    if (dry) return .{ .output = "", .diff = diff };
    if (std.fs.path.dirname(path)) |dir| root.createDirPath(io, dir) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot make the folder of {s}: {t}", .{ path, err }),
        .failed = true,
    };
    if (try changedSince(gpa, io, root, path, old)) |no| return no;
    writeWhole(gpa, io, root, path, content) catch |err| return .{
        .output = try std.fmt.allocPrint(gpa, "cannot write {s}: {t}. Nothing changed.", .{ path, err }),
        .failed = true,
    };
    return .{ .output = try writeSummary(gpa, path, old, content), .diff = diff };
}

// ---------------------------------------------------------------------------
//  Writing a file whole: a crash leaves the old one or the new one, not half
// ---------------------------------------------------------------------------

const ReplaceFileW_Flags = struct {
    const ignore_merge_errors: u32 = 0x2;
};
extern "kernel32" fn ReplaceFileW(replaced: [*:0]const u16, replacement: [*:0]const u16, backup: ?[*:0]const u16, flags: u32, exclude: ?*anyopaque, reserved: ?*anyopaque) callconv(.winapi) i32;

/// `data` becomes the contents of `path`, written beside it, then put in its
/// place. An existing file keeps its permissions (on Windows, ReplaceFileW keeps
/// its ACL and attributes: a rename would give it those of the folder). A link
/// stays a link: what it points to is replaced. When that cannot be done (a
/// folder we cannot create in, a file another program holds), it is written in
/// place as before, which is what those need.
fn writeWhole(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8, data: []const u8) !void {
    const windows = builtin.os.tag == .windows;
    const real: ?[]const u8 = root.realPathFileAlloc(io, path, gpa) catch null;
    const dir = if (real != null) Io.Dir.cwd() else root;
    const target = real orelse path;
    const stat: ?Io.File.Stat = dir.statFile(io, target, .{}) catch null;
    const replaced = replaceBeside(gpa, io, dir, target, data, stat, windows and real != null) catch false;
    if (!replaced) try dir.writeFile(io, .{ .sub_path = target, .data = data });
}

/// false: not done, and nothing left behind.
fn replaceBeside(gpa: Allocator, io: Io, dir: Io.Dir, target: []const u8, data: []const u8, stat: ?Io.File.Stat, native: bool) !bool {
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const base = std.fs.path.basename(target);
    const tmp_name = try std.fmt.allocPrint(gpa, ".{s}.agent-tmp-{x}", .{ base, &rnd });
    const tmp = if (std.fs.path.dirname(target)) |d| try std.fs.path.join(gpa, &.{ d, tmp_name }) else tmp_name;
    const permissions: Io.File.Permissions = if (stat) |st| st.permissions else .default_file;
    {
        const f = dir.createFile(io, tmp, .{ .permissions = permissions }) catch return false;
        defer f.close(io);
        f.writePositionalAll(io, data, 0) catch {
            dir.deleteFile(io, tmp) catch {};
            return false;
        };
        f.sync(io) catch {};
    }
    var done = false;
    defer if (!done) dir.deleteFile(io, tmp) catch {};
    if (builtin.os.tag == .windows and stat != null and native) {
        // (a target it has an absolute path for; a program may hold it for a moment)
        const wide_target = try std.unicode.utf8ToUtf16LeAllocZ(gpa, target);
        const wide_tmp = try std.unicode.utf8ToUtf16LeAllocZ(gpa, tmp);
        for (0..3) |try_n| {
            if (ReplaceFileW(wide_target, wide_tmp, null, ReplaceFileW_Flags.ignore_merge_errors, null, null) != 0) {
                done = true;
                return true;
            }
            if (try_n < 2) io.sleep(.fromMilliseconds(40), .awake) catch {};
        }
        return false;
    }
    Io.Dir.rename(dir, tmp, dir, target, io) catch return false;
    done = true;
    return true;
}

// ---------------------------------------------------------------------------
//  The edits themselves: the same for a local file and a host's
// ---------------------------------------------------------------------------

const EditOutcome = union(enum) {
    updated: struct { text: []const u8, summary: []const u8, diff: []const u8 = "" },
    refused: Result,
};

/// Where an old text is in the file (as offsets of the view with \n only).
const EditRange = struct { start: usize, end: usize, new: []const u8, edit: usize, fuzzy: bool };

/// `edits` applied to `data`, all or none. Each is matched against the file as
/// it is now, not after the others. Matching does not depend on line ends, and
/// the lines not touched keep theirs.
pub fn applyEdits(gpa: Allocator, data: []const u8, edits: []const Edit, path: []const u8) !EditOutcome {
    const refuse = struct {
        fn f(a: Allocator, comptime fmt: []const u8, args: anytype) !EditOutcome {
            return .{ .refused = .{ .output = try std.fmt.allocPrint(a, fmt, args), .failed = true } };
        }
    }.f;
    // the view with \n only, and where its \r\n were (their \n, in the view)
    var crlfs: std.ArrayList(usize) = .empty;
    const view: []const u8 = if (std.mem.indexOf(u8, data, "\r\n") == null) data else blk: {
        const out = try gpa.alloc(u8, data.len);
        var n: usize = 0;
        for (data, 0..) |c, i| {
            if (c == '\r' and i + 1 < data.len and data[i + 1] == '\n') {
                try crlfs.append(gpa, n);
                continue;
            }
            out[n] = c;
            n += 1;
        }
        break :blk out[0..n];
    };

    var ranges: std.ArrayList(EditRange) = .empty;
    var fuzzy: ?FuzzyView = null;
    for (edits, 0..) |e, i| {
        const label = if (edits.len > 1) try std.fmt.allocPrint(gpa, "edit {d} of {d}: ", .{ i + 1, edits.len }) else "";
        const old = try lfOnly(gpa, e.old_string);
        const count = std.mem.count(u8, view, old);
        if (count == 0) {
            if (!e.replace_all) {
                if (fuzzy == null) fuzzy = try FuzzyView.init(gpa, view);
                const fold = try foldText(gpa, old);
                const hits = if (fold.len > 0) std.mem.count(u8, fuzzy.?.text, fold) else 0;
                if (hits == 1) {
                    const at = std.mem.indexOf(u8, fuzzy.?.text, fold).?;
                    // (it ends at a line's end: the spaces left there go with it)
                    var end = fuzzy.?.ends[at + fold.len - 1];
                    var past = end;
                    while (past < view.len and (view[past] == ' ' or view[past] == '\t')) past += 1;
                    if (past == view.len or view[past] == '\n') end = past;
                    try ranges.append(gpa, .{ .start = fuzzy.?.starts[at], .end = end, .new = e.new_string, .edit = i, .fuzzy = true });
                    continue;
                }
                if (hits > 1) return refuse(gpa, "{s}the old text is not in {s} exactly, and {d} places are like it: add the lines around it. Nothing changed.", .{ label, path, hits });
            }
            return refuse(gpa, "{s}the old text is not in {s}{s}. Read the file again and copy the text exactly. Nothing changed.", .{ label, path, try notFoundHint(gpa, view, old) });
        }
        if (count > 1 and !e.replace_all) {
            return refuse(gpa, "{s}the old text is found {d} times in {s}{s}, and must be there once: add the lines around it, or use replace_all to change them all. Nothing changed.", .{ label, count, path, try linesOf(gpa, view, old) });
        }
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, view, from, old)) |at| : (from = at + old.len) {
            try ranges.append(gpa, .{ .start = at, .end = at + old.len, .new = e.new_string, .edit = i, .fuzzy = false });
        }
    }
    std.mem.sort(EditRange, ranges.items, {}, struct {
        fn before(_: void, x: EditRange, y: EditRange) bool {
            return x.start < y.start;
        }
    }.before);
    for (ranges.items[0..ranges.items.len -| 1], ranges.items[@min(1, ranges.items.len)..]) |x, y| {
        if (y.start < x.end) return refuse(gpa, "edits {d} and {d} overlap in {s}: make them one edit, or change places that do not touch. Nothing changed.", .{ x.edit + 1, y.edit + 1, path });
    }

    // spliced into the file as it is: what no edit touches stays to the byte
    var out: std.ArrayList(u8) = .empty;
    var lines: std.ArrayList(usize) = .empty;
    var line: usize = 1;
    var kept: usize = 0;
    var any_fuzzy = false;
    var changes: std.ArrayList(DiffChange) = .empty;
    for (ranges.items) |r| {
        const start = originalOffset(crlfs.items, r.start);
        const end = originalOffset(crlfs.items, r.end);
        const between = data[kept..start];
        try out.appendSlice(gpa, between);
        line += std.mem.count(u8, between, "\n");
        try lines.append(gpa, line);
        const ending = lineEndingAt(data, start);
        const new = try lfOnly(gpa, r.new);
        const new_start = out.items.len;
        if (std.mem.eql(u8, ending, "\n")) {
            try out.appendSlice(gpa, new);
        } else {
            try out.appendSlice(gpa, try std.mem.replaceOwned(u8, gpa, new, "\n", ending));
        }
        try changes.append(gpa, .{ .old_start = start, .old_end = end, .new_start = new_start, .new_end = out.items.len });
        line += std.mem.count(u8, new, "\n");
        kept = end;
        any_fuzzy = any_fuzzy or r.fuzzy;
    }
    try out.appendSlice(gpa, data[kept..]);
    if (std.mem.eql(u8, out.items, data)) return refuse(gpa, "this changes nothing in {s}: the new text is the same as the old. Nothing changed.", .{path});

    var summary: std.ArrayList(u8) = .empty;
    if (lines.items.len == 1) {
        try summary.print(gpa, "1 edit applied to {s} at line {d}", .{ path, lines.items[0] });
    } else {
        try summary.print(gpa, "{d} edits applied to {s}: lines ", .{ lines.items.len, path });
        for (lines.items[0..@min(lines.items.len, 10)], 0..) |l, i| try summary.print(gpa, "{s}{d}", .{ if (i > 0) ", " else "", l });
        if (lines.items.len > 10) try summary.print(gpa, " and {d} more", .{lines.items.len - 10});
    }
    if (any_fuzzy) try summary.appendSlice(gpa, " (matched although the file differs from old_string in trailing spaces, or in quotes, dashes or spaces of another kind: read those lines if that matters)");
    return .{ .updated = .{ .text = out.items, .summary = summary.items, .diff = try makeDiff(gpa, data, out.items, changes.items) } };
}

// ---------------------------------------------------------------------------
//  The diff the user sees (types.Tool.diff)
// ---------------------------------------------------------------------------

pub const max_diff_bytes = 16 * 1024;
const diff_context = 3;
const max_diff_line = 300;
/// A place larger than this (lines x lines) is shown as all old, all new.
const max_diff_table = 4_000_000;

/// A part of the file replaced: where in the old text, where in the new.
pub const DiffChange = struct { old_start: usize, old_end: usize, new_start: usize, new_end: usize };

/// All of `old` became `new` (write_file).
pub fn wholeDiff(gpa: Allocator, old: []const u8, new: []const u8) ![]const u8 {
    return makeDiff(gpa, old, new, &.{.{ .old_start = 0, .old_end = old.len, .new_start = 0, .new_end = new.len }});
}

/// The lines of a text, without their ends.
fn splitLines(gpa: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        // (after the last line end there is no line)
        if (it.peek() == null and l.len == 0) break;
        try out.append(gpa, std.mem.trimEnd(u8, l, "\r"));
    }
    return out.items;
}

/// A place that differs, in lines: [old_from, old_to) became [new_from, new_to).
const DiffPlace = struct { old_from: usize, old_to: usize, new_from: usize, new_to: usize };

/// `changes` (in order, not overlapping) as lines to show.
pub fn makeDiff(gpa: Allocator, old: []const u8, new: []const u8, changes: []const DiffChange) ![]const u8 {
    const old_lines = try splitLines(gpa, old);
    const new_lines = try splitLines(gpa, new);
    var places: std.ArrayList(DiffPlace) = .empty;
    var i: usize = 0;
    while (i < changes.len) : (i += 1) {
        var c = changes[i];
        // whole lines. What comes before and after the change on its lines is
        // the same in both texts, so one end gives the other.
        var old_from: usize = undefined;
        var new_from: usize = undefined;
        var old_to: usize = undefined;
        var new_to: usize = undefined;
        while (true) {
            old_from = if (std.mem.lastIndexOfScalar(u8, old[0..c.old_start], '\n')) |nl| nl + 1 else 0;
            new_from = c.new_start - (c.old_start - old_from);
            old_to = c.old_end;
            if (old_to == old_from or old[old_to - 1] != '\n') old_to = if (std.mem.indexOfScalarPos(u8, old, old_to, '\n')) |nl| nl + 1 else old.len;
            new_to = c.new_end + (old_to - c.old_end);
            // the new text does not end its line where the old one did
            while (new_to < new.len and new_to > 0 and new[new_to - 1] != '\n') {
                const end = if (std.mem.indexOfScalarPos(u8, new, new_to, '\n')) |nl| nl + 1 else new.len;
                old_to += end - new_to;
                new_to = end;
            }
            // the next change is on these lines: one place
            if (i + 1 < changes.len and changes[i + 1].old_start < old_to) {
                i += 1;
                c.old_end = changes[i].old_end;
                c.new_end = changes[i].new_end;
                continue;
            }
            break;
        }
        const of = std.mem.count(u8, old[0..old_from], "\n");
        const nf = std.mem.count(u8, new[0..new_from], "\n");
        try diffPlaces(gpa, &places, old_lines, new_lines, of, of + (try splitLines(gpa, old[old_from..old_to])).len, nf, nf + (try splitLines(gpa, new[new_from..new_to])).len);
    }

    var out: std.ArrayList(u8) = .empty;
    var shown_to: usize = 0;
    var delta: i64 = 0;
    for (places.items, 0..) |p, k| {
        const start = @max(p.old_from -| diff_context, shown_to);
        if (start > shown_to and shown_to > 0) try out.appendSlice(gpa, "~\n");
        for (start..p.old_from) |l| try diffLine(gpa, &out, ' ', newNumber(l, delta), old_lines[l]);
        for (p.old_from..p.old_to) |l| try diffLine(gpa, &out, '-', l + 1, old_lines[l]);
        for (p.new_from..p.new_to) |l| try diffLine(gpa, &out, '+', l + 1, new_lines[l]);
        delta = @as(i64, @intCast(p.new_to)) - @as(i64, @intCast(p.old_to));
        const next = if (k + 1 < places.items.len) places.items[k + 1].old_from else old_lines.len;
        const stop = @min(p.old_to + diff_context, next);
        for (p.old_to..stop) |l| try diffLine(gpa, &out, ' ', newNumber(l, delta), old_lines[l]);
        shown_to = @max(stop, p.old_to);
        if (out.items.len > max_diff_bytes) {
            try out.appendSlice(gpa, "!The rest of this change is not shown.\n");
            break;
        }
    }
    return out.items;
}

fn newNumber(old_line: usize, delta: i64) usize {
    return @intCast(@as(i64, @intCast(old_line)) + delta + 1);
}

fn diffLine(gpa: Allocator, out: *std.ArrayList(u8), kind: u8, number: usize, text: []const u8) !void {
    if (out.items.len > max_diff_bytes) return;
    var shown = text[0..@min(text.len, max_diff_line)];
    while (shown.len > 0 and shown.len < text.len and (text[shown.len] & 0xC0) == 0x80) shown = shown[0 .. shown.len - 1];
    try out.print(gpa, "{c}{d}\t{s}{s}\n", .{ kind, number, shown, if (shown.len < text.len) " ..." else "" });
}

/// The places that differ between two runs of lines. The lines they share at
/// either end go; what is left is matched line by line, when not too large: a
/// rewrite that keeps most of a file shows as the little it changes.
fn diffPlaces(gpa: Allocator, places: *std.ArrayList(DiffPlace), old_all: []const []const u8, new_all: []const []const u8, of0: usize, ot0: usize, nf0: usize, nt0: usize) !void {
    var of = of0;
    var ot = ot0;
    var nf = nf0;
    var nt = nt0;
    while (of < ot and nf < nt and std.mem.eql(u8, old_all[of], new_all[nf])) : ({
        of += 1;
        nf += 1;
    }) {}
    while (of < ot and nf < nt and std.mem.eql(u8, old_all[ot - 1], new_all[nt - 1])) : ({
        ot -= 1;
        nt -= 1;
    }) {}
    if (of == ot and nf == nt) return;
    const n = ot - of;
    const m = nt - nf;
    if (n == 0 or m == 0 or n * m > max_diff_table) {
        return places.append(gpa, .{ .old_from = of, .old_to = ot, .new_from = nf, .new_to = nt });
    }
    // how long a common run is from (a, b) on
    const w = m + 1;
    const table = try gpa.alloc(u16, (n + 1) * w);
    defer gpa.free(table);
    @memset(table, 0);
    var a = n;
    while (a > 0) {
        a -= 1;
        var b = m;
        while (b > 0) {
            b -= 1;
            table[a * w + b] = if (std.mem.eql(u8, old_all[of + a], new_all[nf + b]))
                table[(a + 1) * w + b + 1] + 1
            else
                @max(table[(a + 1) * w + b], table[a * w + b + 1]);
        }
    }
    // each run of lines that are not in both is a place of its own
    a = 0;
    var b: usize = 0;
    while (a < n or b < m) {
        if (a < n and b < m and std.mem.eql(u8, old_all[of + a], new_all[nf + b]) and table[a * w + b] == table[(a + 1) * w + b + 1] + 1) {
            a += 1;
            b += 1;
            continue;
        }
        const a0 = a;
        const b0 = b;
        while (a < n or b < m) {
            if (a < n and b < m and std.mem.eql(u8, old_all[of + a], new_all[nf + b]) and table[a * w + b] == table[(a + 1) * w + b + 1] + 1) break;
            if (a < n and (b == m or table[(a + 1) * w + b] >= table[a * w + b + 1])) {
                a += 1;
            } else {
                b += 1;
            }
        }
        try places.append(gpa, .{ .old_from = of + a0, .old_to = of + a, .new_from = nf + b0, .new_to = nf + b });
    }
}

fn lfOnly(gpa: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, "\r\n") == null) return text;
    return std.mem.replaceOwned(u8, gpa, text, "\r\n", "\n");
}

/// An offset of the \n-only view, in the file. A range that covers a \n covers
/// its \r too, as the \r comes before it.
fn originalOffset(crlfs: []const usize, offset: usize) usize {
    const before = std.sort.lowerBound(usize, crlfs, offset, struct {
        fn order(target: usize, item: usize) std.math.Order {
            return std.math.order(target, item);
        }
    }.order);
    return offset + before;
}

/// The line end of the line at `offset`: its own, or the one before it, or \n in
/// a file of one line.
fn lineEndingAt(data: []const u8, offset: usize) []const u8 {
    if (std.mem.indexOfScalarPos(u8, data, offset, '\n')) |nl| return if (nl > 0 and data[nl - 1] == '\r') "\r\n" else "\n";
    if (std.mem.lastIndexOfScalar(u8, data[0..offset], '\n')) |nl| return if (nl > 0 and data[nl - 1] == '\r') "\r\n" else "\n";
    return "\n";
}

/// ", at lines 3, 9 and 12": where a text is.
fn linesOf(gpa: Allocator, view: []const u8, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, ", at lines ");
    var from: usize = 0;
    var line: usize = 1;
    var scanned: usize = 0;
    var n: usize = 0;
    while (std.mem.indexOfPos(u8, view, from, text)) |at| : (from = at + text.len) {
        line += std.mem.count(u8, view[scanned..at], "\n");
        scanned = at;
        n += 1;
        if (n <= 8) try out.print(gpa, "{s}{d}", .{ if (n > 1) ", " else "", line });
    }
    if (n > 8) try out.print(gpa, " and {d} more", .{n - 8});
    return out.items;
}

/// What can be said of an old text that is not there: whether its first line is.
fn notFoundHint(gpa: Allocator, view: []const u8, old: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, old, '\n');
    const first = while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len > 0) break t;
    } else return "";
    const multi = std.mem.indexOfScalar(u8, std.mem.trim(u8, old, " \t\n"), '\n') != null;
    const at = std.mem.indexOf(u8, view, first) orelse return if (multi) ": not even its first line is there" else "";
    if (!multi) return "";
    const line = std.mem.count(u8, view[0..at], "\n") + 1;
    return std.fmt.allocPrint(gpa, ": its first line is there, at line {d}, but a line after it differs", .{line});
}

/// One character of the text, folded (0: stays as it is): typographic quotes,
/// dashes and spaces become the plain ones a model writes.
fn foldChar(cp: u21) u8 {
    return switch (cp) {
        0x2018...0x201B => '\'',
        0x201C...0x201F => '"',
        0x2010...0x2015, 0x2212 => '-',
        0xA0, 0x2002...0x200A, 0x202F, 0x205F, 0x3000 => ' ',
        else => 0,
    };
}

/// A text with typographic characters folded and spaces at line ends gone, and
/// where each of its bytes came from.
const FuzzyView = struct {
    text: []const u8,
    starts: []const usize,
    ends: []const usize,

    fn init(gpa: Allocator, view: []const u8) !FuzzyView {
        var text: std.ArrayList(u8) = .empty;
        var starts: std.ArrayList(usize) = .empty;
        var ends: std.ArrayList(usize) = .empty;
        var i: usize = 0;
        const put = struct {
            fn f(a: Allocator, t: *std.ArrayList(u8), s: *std.ArrayList(usize), e: *std.ArrayList(usize), c: u8, from: usize, to: usize) !void {
                try t.append(a, c);
                try s.append(a, from);
                try e.append(a, to);
            }
        }.f;
        while (i < view.len) {
            const c = view[i];
            if (c == '\n') {
                while (text.items.len > 0 and (text.items[text.items.len - 1] == ' ' or text.items[text.items.len - 1] == '\t')) {
                    text.items.len -= 1;
                    starts.items.len -= 1;
                    ends.items.len -= 1;
                }
                try put(gpa, &text, &starts, &ends, c, i, i + 1);
                i += 1;
                continue;
            }
            const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (n > 1 and i + n <= view.len) {
                if (std.unicode.utf8Decode(view[i..][0..n])) |cp| {
                    const f = foldChar(cp);
                    if (f != 0) {
                        try put(gpa, &text, &starts, &ends, f, i, i + n);
                        i += n;
                        continue;
                    }
                } else |_| {}
            }
            try put(gpa, &text, &starts, &ends, c, i, i + 1);
            i += 1;
        }
        // (the last line: the same, it has no line end)
        while (text.items.len > 0 and (text.items[text.items.len - 1] == ' ' or text.items[text.items.len - 1] == '\t')) {
            text.items.len -= 1;
            starts.items.len -= 1;
            ends.items.len -= 1;
        }
        return .{ .text = text.items, .starts = starts.items, .ends = ends.items };
    }
};

/// A model's old text, folded as FuzzyView folds the file.
fn foldText(gpa: Allocator, text: []const u8) ![]const u8 {
    return (try FuzzyView.init(gpa, text)).text;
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
    /// The hosts in between (its `via`, theirs...): the first is reached
    /// directly, the last leads to the host.
    hops: []const Hop = &.{},
    /// With hops: the ssh config file that describes them (hopConfig; a job
    /// writes it when it starts).
    config: []const u8 = "",

    fn dupe(t: SshTarget, gpa: Allocator) !SshTarget {
        const hops = try gpa.alloc(Hop, t.hops.len);
        for (t.hops, hops) |src, *d| d.* = .{ .host = try dupeHost(gpa, src.host), .secret = try gpa.dupe(u8, src.secret) };
        return .{ .host = try dupeHost(gpa, t.host), .secret = try gpa.dupe(u8, t.secret), .known_hosts = try gpa.dupe(u8, t.known_hosts), .hops = hops, .config = try gpa.dupe(u8, t.config) };
    }

    /// Whether a login asks for a password or passphrase (the host's, or one
    /// on the way).
    fn needsSecret(t: SshTarget) bool {
        if (t.host.auth.needsSecret()) return true;
        for (t.hops) |hp| if (hp.host.auth.needsSecret()) return true;
        return false;
    }
};

/// A host on the way to another, with its password or passphrase.
pub const Hop = struct { host: protocol.types.SshHost, secret: []const u8 = "" };

fn dupeHost(gpa: Allocator, h0: protocol.types.SshHost) !protocol.types.SshHost {
    var h = h0;
    h.name = try gpa.dupe(u8, h.name);
    h.host = try gpa.dupe(u8, h.host);
    h.user = try gpa.dupe(u8, h.user);
    h.key_path = try gpa.dupe(u8, h.key_path);
    h.folder = try gpa.dupe(u8, h.folder);
    h.python = try gpa.dupe(u8, h.python);
    h.via = try gpa.dupe(u8, h.via);
    h.description = "";
    return h;
}

/// The most hosts on the way to one.
pub const max_hops = 3;

/// Why `name` cannot go through `via` among `hosts` (not there, an fts
/// host, a loop, too many hops), or null. `name`'s own entry is taken as
/// going through `via`.
pub fn viaProblem(hosts: []const protocol.types.SshHost, name: []const u8, via0: []const u8) ?[]const u8 {
    var via = via0;
    var hops: usize = 0;
    while (via.len > 0) {
        if (std.mem.eql(u8, via, name)) return "it would go through itself";
        hops += 1;
        if (hops > max_hops) return "more than 3 hosts on the way";
        const next = for (hosts) |h| {
            if (std.mem.eql(u8, h.name, via)) break h;
        } else return "the host to go through is not set up";
        if (next.kind != .ssh) return "the host to go through must be an ssh host (not fts.exe)";
        via = next.via;
    }
    return null;
}

/// The hosts on the way to `host` (first: reached directly), with their
/// secrets (`secrets.get(name)`).
pub fn hopsOf(gpa: Allocator, hosts: []const protocol.types.SshHost, host: protocol.types.SshHost, secrets: anytype) ![]const Hop {
    if (host.via.len == 0) return &.{};
    if (viaProblem(hosts, host.name, host.via) != null) return error.BadVia;
    var chain: std.ArrayList(Hop) = .empty;
    var via = host.via;
    while (via.len > 0) {
        const h = for (hosts) |x| {
            if (std.mem.eql(u8, x.name, via)) break x;
        } else return error.BadVia;
        try chain.insert(gpa, 0, .{ .host = h, .secret = secrets.get(h.name) });
        via = h.via;
    }
    return chain.items;
}

/// The name a hop has in the config file.
fn hopAlias(gpa: Allocator, h: protocol.types.SshHost) ![]const u8 {
    return std.fmt.allocPrint(gpa, "agent-hop-{s}", .{h.name});
}

/// A path for ssh_config: '/' (Windows takes it), "%" doubled (ssh expands
/// %-tokens in these paths), quoted.
fn configPath(gpa: Allocator, p: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(gpa, '"');
    for (p) |c| switch (c) {
        '\\' => try out.append(gpa, '/'),
        '%' => try out.appendSlice(gpa, "%%"),
        else => try out.append(gpa, c),
    };
    try out.append(gpa, '"');
    return out.items;
}

/// The ssh config of `t`'s hops: a block per hop (address, port, user, key,
/// known hosts, the hop before it). No secrets in it.
pub fn hopConfig(gpa: Allocator, t: SshTarget) ![]const u8 {
    const null_file = if (builtin.os.tag == .windows) "NUL" else "/dev/null";
    const kh = if (t.known_hosts.len > 0) try configPath(gpa, t.known_hosts) else null_file;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "# The hosts on the way (via) of an agent server's ssh host. No secrets here.\n");
    for (t.hops, 0..) |hp, i| {
        const h = hp.host;
        try out.print(gpa, "\nHost {s}\n  HostName {s}\n  Port {d}\n  User {s}\n", .{ try hopAlias(gpa, h), h.host, h.port, h.user });
        try out.print(gpa, "  StrictHostKeyChecking accept-new\n  UserKnownHostsFile {s}\n  GlobalKnownHostsFile {s}\n", .{ kh, null_file });
        try out.appendSlice(gpa, "  ConnectTimeout 15\n  ServerAliveInterval 15\n  NumberOfPasswordPrompts 1\n  LogLevel ERROR\n  ForwardAgent no\n");
        switch (h.auth) {
            .password => try out.appendSlice(gpa, "  PubkeyAuthentication no\n  PreferredAuthentications password,keyboard-interactive\n"),
            .key, .key_passphrase => {
                try out.print(gpa, "  IdentityFile {s}\n  IdentitiesOnly yes\n  PreferredAuthentications publickey\n", .{try configPath(gpa, h.key_path)});
                if (h.auth == .key) try out.appendSlice(gpa, "  BatchMode yes\n");
            },
        }
        if (i > 0) try out.print(gpa, "  ProxyJump {s}\n", .{try hopAlias(gpa, t.hops[i - 1].host)});
    }
    return out.items;
}

/// Writes `t`'s hop config (beside the known hosts, else in the system's
/// temporary folder), named by its content; its path.
fn writeHopConfig(gpa: Allocator, io: Io, t: SshTarget) ![]const u8 {
    const text = try hopConfig(gpa, t);
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &d, .{});
    const dir = if (t.known_hosts.len > 0) std.fs.path.dirname(t.known_hosts) orelse "." else blk: {
        if (child_environ) |e| for ([_][]const u8{ "TEMP", "TMP", "TMPDIR" }) |n| if (e.get(n)) |v| if (v.len > 0) break :blk v;
        break :blk if (builtin.os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";
    };
    const path = try std.fmt.allocPrint(gpa, "{s}{c}ssh_hops_{x}.conf", .{ std.mem.trimEnd(u8, dir, "/\\"), std.fs.path.sep, d[0..8] });
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text }) catch |err| return err;
    return path;
}

/// The OpenSSH client the ssh tool runs (sshFromEnv), and the program ssh
/// asks for a password or passphrase (SSH_ASKPASS): this server itself,
/// which prints the secret it is given in its environment (askpassMain).
pub var ssh_exe: []const u8 = "ssh";
pub var askpass_exe: []const u8 = "";

/// The environment variable that gives the askpass helper its answer.
pub const askpass_var = "AGENT_SSH_ASKPASS_SECRET";
/// With hosts on the way: each one's secret and what its question names
/// ("<user>@<host>", the key's path): one line per secret, "match match
/// ...<TAB>secret", each part base64.
pub const askpass_hops_var = "AGENT_SSH_ASKPASS_HOPS";

/// The answer to ssh's question `prompt`: the secret whose host or key the
/// question names; the only secret when there is one; else nothing (never a
/// password sent to another host). A host key question gets "no".
fn askpassAnswer(gpa: Allocator, environ: *const std.process.Environ.Map, prompt: []const u8) []const u8 {
    if (std.ascii.findIgnoreCase(prompt, "yes/no") != null) return "no";
    const hops = environ.get(askpass_hops_var) orelse return environ.get(askpass_var) orelse "";
    const dec = std.base64.standard.Decoder;
    var secrets: usize = 0;
    var only: []const u8 = "";
    var lines = std.mem.tokenizeScalar(u8, hops, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const sec_b64 = line[tab + 1 ..];
        const secret = gpa.alloc(u8, dec.calcSizeForSlice(sec_b64) catch continue) catch continue;
        dec.decode(secret, sec_b64) catch continue;
        if (secret.len == 0) continue;
        secrets += 1;
        only = secret;
        var matches = std.mem.tokenizeScalar(u8, line[0..tab], ' ');
        while (matches.next()) |m_b64| {
            const m = gpa.alloc(u8, dec.calcSizeForSlice(m_b64) catch continue) catch continue;
            dec.decode(m, m_b64) catch continue;
            if (m.len == 0) continue;
            if (std.mem.startsWith(u8, m, "key:")) {
                // "Enter passphrase for key '<path>': ", the path cut when
                // long (Windows' ssh): a key whose path starts with it (a
                // passphrase opens a file here, it goes to no host)
                const shown = keyInPrompt(gpa, prompt) orelse continue;
                if (shown.len >= 3 and std.mem.startsWith(u8, m[4..], shown)) return secret;
            } else if (std.mem.indexOf(u8, prompt, m) != null) return secret;
        }
    }
    return if (secrets == 1) only else "";
}

/// The key's path in a passphrase question ('/' separated), if it is one.
fn keyInPrompt(gpa: Allocator, prompt: []const u8) ?[]const u8 {
    const lead = "passphrase for key '";
    const at = std.ascii.findIgnoreCase(prompt, lead) orelse return null;
    const rest = prompt[at + lead.len ..];
    const end = std.mem.lastIndexOfScalar(u8, rest, '\'') orelse rest.len;
    return std.mem.replaceOwned(u8, gpa, rest[0..end], "\\", "/") catch null;
}

/// What ssh's questions name for `h`: "<user>@<host>" (a password, and with
/// its hop name), or "key:<path>" ('/' separated: a passphrase).
fn askpassMatches(gpa: Allocator, h: protocol.types.SshHost) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (h.auth == .password) {
        try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}@{s}", .{ h.user, h.host }));
        try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}@{s}", .{ h.user, try hopAlias(gpa, h) }));
    } else {
        try out.append(gpa, try std.fmt.allocPrint(gpa, "key:{s}", .{try std.mem.replaceOwned(u8, gpa, h.key_path, "\\", "/")}));
    }
    return out.items;
}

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
    if (environ.get(askpass_var) == null and environ.get(askpass_hops_var) == null) return false;
    if (args.len != 2) return false;
    var arena: std.heap.ArenaAllocator = .init(heap.page);
    defer arena.deinit();
    const answer = askpassAnswer(arena.allocator(), environ, args[1]);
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
        // the user's own ~/.ssh/config is not the host's setup here (with
        // hosts on the way: ours, which describes only them)
        "-F", if (t.config.len > 0) t.config else if (builtin.os.tag == .windows) "NUL" else "/dev/null",
        // the agent of the server's user, there: only when asked for
        "-o", if (t.host.forward_agent) "ForwardAgent=yes" else "ForwardAgent=no",
    });
    if (t.hops.len > 0) try argv.appendSlice(gpa, &.{ "-o", try std.fmt.allocPrint(gpa, "ProxyJump={s}", .{try hopAlias(gpa, t.hops[t.hops.len - 1].host)}) });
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
    for (t.hops) |hp| if (hp.host.auth.needsSecret() and hp.secret.len == 0)
        return .{ .output = try std.fmt.allocPrint(gpa, "the server has no {s} for the host '{s}' (on the way to '{s}'): set it in the SSH panel", .{ if (hp.host.auth == .password) "password" else "passphrase", hp.host.name, t.host.name }), .failed = true };
    if (t.hops.len > 0 and t.config.len == 0) return .{ .output = "the hosts on the way have no ssh config (internal)", .failed = true };
    if (!t.needsSecret()) return null;
    if (t.host.auth.needsSecret() and t.secret.len == 0) return .{ .output = try std.fmt.allocPrint(gpa, "the server has no {s} for the host '{s}': set it in the SSH panel", .{ if (t.host.auth == .password) "password" else "passphrase", t.host.name }), .failed = true };
    if (askpass_exe.len == 0) return .{ .output = "a password or passphrase needs the agent server (not the app's built-in one)", .failed = true };
    return null;
}

/// The environment of ssh or scp: the server's (without its keys), and
/// the askpass helper with the secret when there is one.
fn loginEnv(gpa: Allocator, t: SshTarget) !?std.process.Environ.Map {
    const base = child_environ orelse return null;
    return try loginEnvWith(gpa, t, base);
}

fn loginEnvWith(gpa: Allocator, t: SshTarget, base: *const std.process.Environ.Map) !std.process.Environ.Map {
    var env = try base.clone(gpa);
    if (t.needsSecret()) {
        try env.put("SSH_ASKPASS", askpass_exe);
        try env.put("SSH_ASKPASS_REQUIRE", "force");
        try env.put(askpass_var, if (t.host.auth.needsSecret()) t.secret else "");
        if (t.hops.len > 0) {
            // which secret for which question (the host's and each hop's)
            var lines: std.ArrayList(u8) = .empty;
            const all = try gpa.alloc(Hop, t.hops.len + 1);
            @memcpy(all[0..t.hops.len], t.hops);
            all[t.hops.len] = .{ .host = t.host, .secret = t.secret };
            for (all) |hp| {
                if (!hp.host.auth.needsSecret()) continue;
                for (try askpassMatches(gpa, hp.host), 0..) |m, k| try lines.print(gpa, "{s}{s}", .{ if (k > 0) " " else "", try base64(gpa, m) });
                try lines.print(gpa, "\t{s}\n", .{try base64(gpa, hp.secret)});
            }
            try env.put(askpass_hops_var, lines.items);
        }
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
    const Args = struct { command: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"host\": \"...\", \"command\": \"...\"}", .failed = true };
    if (std.mem.trim(u8, args.command, " \t\r\n").len == 0) return .{ .output = "no command", .failed = true };
    return sessionCall(j, .{ .command = args.command }, max_output);
}

/// The one-connection ssh (no session): "Test" in the SSH panel.
pub fn runSshOnce(j: *Job) !Result {
    const gpa = j.gpa;
    const t = j.ssh orelse return .{ .output = "no host", .failed = true };
    const Args = struct { command: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "bad input", .failed = true };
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
    // a relative remote path is in the host's folder, as for the other ssh
    // tools (scp itself starts in the home folder)
    const remote_at = if (remote.len > 0 and remote[0] != '/' and remote[0] != '~' and t.host.folder.len > 0)
        try std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.mem.trimEnd(u8, t.host.folder, "/"), remote })
    else
        remote;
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
    var res = try runProcess(j, try scpArgv(gpa, t, upload, local, remote_at), &env, null);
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
    const check = verifyTransfer(j, t, &env, upload, local, remote_at, into_folder) catch |err| VerifyResult{ .note = try std.fmt.allocPrint(gpa, "Not verified: {t}.", .{err}) };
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

// ---------------------------------------------------------------------------
//  ssh sessions: one connection per host, kept open
// ---------------------------------------------------------------------------
//
// A session is `ssh host "exec sh"` with pipes: each call writes a few lines
// of shell to it and reads the output up to an end line that carries a
// random tag and the exit code. No login per call (milliseconds, not a
// third of a second), and it works with Windows' OpenSSH (no ControlMaster
// needed). Each call runs in a subshell, in the host's folder: nothing it
// does (cd, variables) leaks into the next. A command runs in a process
// group of its own (setsid), so Stop can kill it and what it started; a
// session that does not answer is closed. Idle sessions close after
// `session_idle_ms`; a host has at most `sessions_per_host` (calls in
// parallel).

const session_idle_ms: i64 = 10 * 60 * 1000;
const sessions_per_host = 3;

pub const Session = struct {
    /// A shell, or a Python kernel (on a host, or here).
    kind: enum { shell, python_remote, python_local } = .shell,
    /// The pool it is in.
    home: *Pool = &pool,
    /// Closed after this long unused.
    idle_ms: i64 = session_idle_ms,
    arena: std.heap.ArenaAllocator,
    io: Io,
    target: SshTarget,
    /// Which host and login it is (a changed host gets new sessions).
    key: []const u8,
    child: std.process.Child,
    kill_handle: ?KillHandle = null,
    rbuf: [64 * 1024]u8 = undefined,
    reader: Io.File.Reader = undefined,
    /// ssh's own messages (a failed login says why there).
    err_out: std.ArrayList(u8) = .empty,
    err_task: ?Io.Future(void) = null,
    tag: [16]u8 = undefined,
    /// The host has setsid (a command in its own process group).
    setsid: bool = false,
    busy: bool = true,
    /// A local interpreter: the environment generation it started with
    /// (env_generation; an older one is started again before its next cell).
    env_gen: u32 = 0,
    dead: bool = false,
    last_used: i64 = 0,
    /// The process group of the command running (0: none known).
    pid: std.atomic.Value(i64) = .init(0),

    const Output = struct { text: []const u8, code: u32, dropped: usize };

    /// Kills the connection (what runs on the host gets it closed).
    fn killLocal(s: *Session) void {
        s.dead = true;
        if (s.kill_handle) |h| h.kill();
    }

    fn close(s: *Session) void {
        const io = s.io;
        if (s.child.stdin) |f| {
            f.writeStreamingAll(io, "exit\n") catch {};
            f.close(io);
            s.child.stdin = null;
        }
        if (s.kill_handle) |h| {
            h.kill();
            h.deinit();
        }
        _ = s.child.wait(io) catch {};
        if (s.err_task) |*t| t.await(io);
        s.err_out.deinit(heap.gpa);
        s.arena.deinit();
        heap.gpa.destroy(s);
    }

    fn write(s: *Session, text: []const u8) !void {
        const f = s.child.stdin orelse return error.SessionClosed;
        try f.writeStreamingAll(s.io, text);
    }

    /// The output up to the end line: into `sink`, or at most `cap` bytes kept.
    fn readReply(s: *Session, gpa: Allocator, cap: usize, sink: ?*Sink) !Output {
        var end_tag: [18]u8 = undefined;
        @memcpy(end_tag[0..16], &s.tag);
        end_tag[16] = 'E';
        end_tag[17] = ' ';
        var pid_tag = end_tag;
        pid_tag[16] = 'P';
        var out: std.ArrayList(u8) = .empty;
        var dropped: usize = 0;
        var line: std.ArrayList(u8) = .empty;
        const r = &s.reader.interface;
        while (true) {
            const chunk = r.peekGreedy(1) catch return error.SessionLost;
            var used: usize = 0;
            while (used < chunk.len) {
                const c = chunk[used];
                used += 1;
                try line.append(gpa, c);
                if (c != '\n' and line.items.len < 64 * 1024) continue;
                const l = line.items;
                if (std.mem.startsWith(u8, l, &end_tag)) {
                    r.toss(used);
                    const code = std.fmt.parseInt(u32, std.mem.trim(u8, l[end_tag.len..], " \r\n"), 10) catch 255;
                    // (a shell's command is over; a kernel's process stays)
                    if (s.kind == .shell) s.pid.store(0, .release);
                    // (the line break written before the end line)
                    var text = out.items;
                    if (text.len > 0 and text[text.len - 1] == '\n') text = text[0 .. text.len - 1];
                    return .{ .text = text, .code = code, .dropped = dropped };
                }
                if (std.mem.startsWith(u8, l, &pid_tag)) {
                    s.pid.store(std.fmt.parseInt(i64, std.mem.trim(u8, l[pid_tag.len..], " \r\n"), 10) catch 0, .release);
                } else if (sink) |k| {
                    k.write(l);
                } else {
                    const take = @min(l.len, cap -| out.items.len);
                    try out.appendSlice(gpa, l[0..take]);
                    dropped += l.len - take;
                }
                line.clearRetainingCapacity();
            }
            r.toss(used);
        }
    }

    /// `script` (lines of sh) in a subshell, its output and exit code.
    fn runScript(s: *Session, gpa: Allocator, script: []const u8, cap: usize) !Output {
        try s.write(try std.fmt.allocPrint(gpa, "( {s}\n) </dev/null 2>&1; printf '\\n%s %d\\n' '{s}E' \"$?\"\n", .{ script, &s.tag }));
        return s.readReply(gpa, cap, null);
    }

    /// A command of the agent: in the host's folder, in a process group of
    /// its own (Stop kills it all), from a temporary file (any size, any
    /// quotes: it goes there as base64).
    fn runCommand(s: *Session, gpa: Allocator, command: []const u8, cap: usize, sink: ?*Sink) !Output {
        const b64 = try base64(gpa, command);
        const script = try std.fmt.allocPrint(gpa,
            \\T=$(mktemp 2>/dev/null || echo "/tmp/agent-cmd.$$"); printf %s '{s}' | base64 -d > "$T"
            \\( {s} exec {s} sh -c 'printf "%s %s\n" '"'{s}P'"' "$$"; exec sh "$0"' "$T" ) </dev/null 2>&1; r=$?; rm -f "$T"; printf '\n%s %d\n' '{s}E' "$r"
            \\
        , .{ b64, try folderPart(gpa, s.target.host), if (s.setsid) "setsid" else "", &s.tag, &s.tag });
        try s.write(script);
        return s.readReply(gpa, cap, sink);
    }
};

fn base64(gpa: Allocator, data: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const out = try gpa.alloc(u8, enc.calcSize(data.len));
    return enc.encode(out, data);
}

// ---------------------------------------------------------------------------
//  A host's files for the app's Files page (hostfiles.zig): commands in its
//  session, and ssh processes that carry a file's bytes
// ---------------------------------------------------------------------------

/// `t` copied into `gpa`, ready to use (its hops' ssh config written).
pub fn readyTarget(gpa: Allocator, io: Io, t: SshTarget) !SshTarget {
    var x = try t.dupe(gpa);
    if (x.hops.len > 0) x.config = try writeHopConfig(gpa, io, x);
    return x;
}

pub const HostReply = struct {
    /// stdout and stderr together.
    text: []const u8 = "",
    code: u32 = 0,
    /// It did not run (no login, the connection lost): why.
    fail: ?[]const u8 = null,
};

/// `script` (sh) on the host, in a session of it (cwd: the user's home).
pub fn hostScript(gpa: Allocator, io: Io, t: SshTarget, script: []const u8, cap: usize) !HostReply {
    var never: std.atomic.Value(bool) = .init(false);
    const s = switch (try acquireSession(gpa, io, t, &never)) {
        .ok => |x| x,
        .fail => |why| return .{ .code = 255, .fail = why },
    };
    defer releaseSession(io, s);
    const out = s.runScript(gpa, script, cap) catch |err| {
        s.dead = true;
        return .{ .code = 255, .fail = try std.fmt.allocPrint(gpa, "the connection to {s} was lost ({t})", .{ t.host.name, err }) };
    };
    return .{ .text = out.text, .code = out.code };
}

/// An ssh process running one command on the host, its stdin and stdout
/// open (a file's bytes, as they are).
pub const HostPipe = struct {
    io: Io,
    child: std.process.Child,
    kill: ?KillHandle = null,
    /// ssh's and the command's messages (smp_allocator).
    err_out: std.ArrayList(u8) = .empty,
    err_task: ?Io.Future(void) = null,

    pub fn stdin(p: *HostPipe) Io.File {
        return p.child.stdin.?;
    }

    pub fn stdout(p: *HostPipe) Io.File {
        return p.child.stdout.?;
    }

    /// Closes its input (the command reads to its end).
    pub fn closeInput(p: *HostPipe) void {
        if (p.child.stdin) |f| f.close(p.io);
        p.child.stdin = null;
    }

    /// Kills it (and what it started here).
    pub fn abort(p: *HostPipe) void {
        if (p.kill) |h| h.kill();
    }

    /// Waits for its end: its exit code, and its messages (in `gpa`).
    pub fn finish(p: *HostPipe, gpa: Allocator) !struct { code: u32, err: []const u8 } {
        p.closeInput();
        const term = p.child.wait(p.io) catch std.process.Child.Term{ .unknown = 0 };
        if (p.err_task) |*t| t.await(p.io);
        p.err_task = null;
        if (p.kill) |h| h.deinit();
        p.kill = null;
        const err = try gpa.dupe(u8, std.mem.trim(u8, p.err_out.items, " \r\n"));
        p.err_out.deinit(heap.gpa);
        return .{ .code = switch (term) {
            .exited => |c| c,
            else => 255,
        }, .err = err };
    }
};

/// What a HostPipe's ssh runs: one line that every login shell (sh, bash,
/// zsh, fish) reads the same way. It reads the script from the first line of
/// its input (base64) and runs it with sh; the input's rest is the script's
/// (sh's read takes one byte at a time from a pipe: none of it is lost).
const pipe_starter = "exec sh -c 'IFS= read -r L; eval \"$(printf %s \"$L\" | base64 -d)\"'";

/// Starts `script` (sh) on the host in an ssh process of its own; null with
/// `why` when it cannot.
pub fn hostPipe(gpa: Allocator, io: Io, t: SshTarget, script: []const u8, why: *[]const u8) !?*HostPipe {
    if (try loginProblem(gpa, t)) |r| {
        why.* = r.output;
        return null;
    }
    var env = (try loginEnv(gpa, t)) orelse {
        why.* = "ssh needs the server's environment";
        return null;
    };
    const p = try gpa.create(HostPipe);
    p.* = .{ .io = io, .child = undefined };
    p.child = std.process.spawn(io, .{
        .environ_map = &env,
        .argv = try sshArgv(gpa, t, pipe_starter),
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .start_suspended = builtin.os.tag == .windows,
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| {
        why.* = try std.fmt.allocPrint(gpa, "{s} did not start: {t}", .{ ssh_exe, err });
        return null;
    };
    p.kill = KillHandle.init(&p.child);
    p.err_task = io.concurrent(drain, .{ heap.gpa, io, p.child.stderr.?, &p.err_out }) catch null;
    p.child.stdin.?.writeStreamingAll(io, try std.fmt.allocPrint(gpa, "{s}\n", .{try base64(gpa, script)})) catch {};
    return p;
}

/// ssh's message about a failed login, in words (for a HostPipe's end).
pub fn loginMessage(gpa: Allocator, text: []const u8) ![]const u8 {
    var res: Result = .{ .output = text, .failed = true };
    try explainLogin(gpa, &res);
    return res.output;
}

/// "cd" to the host's folder (or its home), or stop with why.
pub fn folderPart(gpa: Allocator, host: protocol.types.SshHost) ![]const u8 {
    if (host.folder.len == 0) return "cd;";
    const q = try shQuote(gpa, host.folder, false);
    return std.fmt.allocPrint(gpa, "cd {s} 2>/dev/null || {{ echo \"the host's folder {s} is not there\"; exit 97; }};", .{ q, host.folder });
}

fn sessionKey(gpa: Allocator, t: SshTarget) ![]const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(t.secret);
    // (the way there: each hop as it is set up, with its secret)
    for (t.hops) |hp| {
        h.update(try std.fmt.allocPrint(gpa, "|{s}|{s}|{s}|{d}|{t}|{s}|", .{ hp.host.name, hp.host.user, hp.host.host, hp.host.port, hp.host.auth, hp.host.key_path }));
        h.update(hp.secret);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    const h0 = t.host;
    return std.fmt.allocPrint(gpa, "{s}|{s}|{s}|{d}|{t}|{s}|{s}|{s}|{s}|{}|{x}", .{ h0.name, h0.user, h0.host, h0.port, h0.auth, h0.key_path, h0.folder, t.known_hosts, h0.via, h0.forward_agent, d[0..8] });
}

const Pool = struct {
    lock: Io.Mutex = .init,
    list: std.ArrayList(*Session) = .empty,
};
var pool: Pool = .{};

const Acquired = union(enum) { ok: *Session, fail: []const u8 };

/// An idle session of the host, or a new one (at most `sessions_per_host`;
/// more calls wait).
fn acquireSession(gpa: Allocator, io: Io, t: SshTarget, cancelled: *std.atomic.Value(bool)) !Acquired {
    const key = try sessionKey(gpa, t);
    const t0 = Io.Clock.awake.now(io);
    while (true) {
        var count: usize = 0;
        {
            pool.lock.lockUncancelable(io);
            defer pool.lock.unlock(io);
            for (pool.list.items) |s| {
                if (!std.mem.eql(u8, s.key, key) or s.dead) continue;
                count += 1;
                if (!s.busy) {
                    s.busy = true;
                    return .{ .ok = s };
                }
            }
        }
        if (count < sessions_per_host) break;
        if (cancelled.load(.acquire)) return .{ .fail = "stopped" };
        if (t0.durationTo(Io.Clock.awake.now(io)).nanoseconds > 120 * std.time.ns_per_s) return .{ .fail = "the host's sessions stayed busy for 2 minutes" };
        io.sleep(.fromMilliseconds(50), .awake) catch return .{ .fail = "stopped" };
    }
    const opened = try openSession(gpa, io, t, key);
    switch (opened) {
        .ok => |s| {
            pool.lock.lockUncancelable(io);
            defer pool.lock.unlock(io);
            try pool.list.append(heap.gpa, s);
        },
        .fail => {},
    }
    return opened;
}

fn releaseSession(io: Io, s: *Session) void {
    const p = s.home;
    var gone = false;
    {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        s.busy = false;
        s.last_used = nowMs(io);
        if (s.dead) {
            gone = true;
            for (p.list.items, 0..) |x, i| if (x == s) {
                _ = p.list.swapRemove(i);
                break;
            };
        }
    }
    if (gone) s.close();
}

/// Closes the sessions idle for too long (the worker calls it on its ticks).
pub fn reapSessions(io: Io) void {
    reapPool(io, &pool);
    reapPool(io, &py_pool);
    sweepFtsKernels(io, null, true, false);
}

fn reapPool(io: Io, p: *Pool) void {
    var old: std.ArrayList(*Session) = .empty;
    defer old.deinit(heap.gpa);
    {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        if (p.list.items.len == 0) return;
        const now = nowMs(io);
        var i: usize = 0;
        while (i < p.list.items.len) {
            const s = p.list.items[i];
            if (!s.busy and (s.dead or now - s.last_used > s.idle_ms)) {
                old.append(heap.gpa, s) catch break;
                _ = p.list.swapRemove(i);
            } else i += 1;
        }
    }
    for (old.items) |s| s.close();
}

/// Closes every session (the end of the worker, tests).
pub fn closeSessions(io: Io) void {
    closePool(io, &pool);
    closePool(io, &py_pool);
    sweepFtsKernels(io, null, false, true);
}

fn closePool(io: Io, p: *Pool) void {
    var all: std.ArrayList(*Session) = .empty;
    defer all.deinit(heap.gpa);
    {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        var i: usize = 0;
        while (i < p.list.items.len) {
            if (!p.list.items[i].busy) {
                all.append(heap.gpa, p.list.items[i]) catch break;
                _ = p.list.swapRemove(i);
            } else i += 1;
        }
    }
    for (all.items) |s| s.close();
}

/// How many shell sessions are open (tests).
pub fn sessionCount(io: Io) usize {
    pool.lock.lockUncancelable(io);
    defer pool.lock.unlock(io);
    return pool.list.items.len;
}

/// How many Python kernels are running (tests).
pub fn kernelCount(io: Io) usize {
    py_pool.lock.lockUncancelable(io);
    defer py_pool.lock.unlock(io);
    return py_pool.list.items.len;
}

fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn openSession(gpa: Allocator, io: Io, t: SshTarget, key: []const u8) !Acquired {
    if (try loginProblem(gpa, t)) |r| return .{ .fail = r.output };
    const s = try heap.gpa.create(Session);
    s.* = .{ .arena = .init(heap.gpa), .io = io, .target = undefined, .key = "", .child = undefined };
    const a = s.arena.allocator();
    s.target = try t.dupe(a);
    s.key = try a.dupe(u8, key);
    var raw: [8]u8 = undefined;
    io.random(&raw);
    _ = std.fmt.bufPrint(&s.tag, "{x}", .{&raw}) catch unreachable;
    var env = (try loginEnv(gpa, t)) orelse {
        s.arena.deinit();
        heap.gpa.destroy(s);
        return .{ .fail = "ssh needs the server's environment" };
    };
    const argv = try sshArgv(gpa, t, "exec sh");
    s.child = std.process.spawn(io, .{
        .environ_map = &env,
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .start_suspended = builtin.os.tag == .windows,
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| {
        s.arena.deinit();
        heap.gpa.destroy(s);
        return .{ .fail = try std.fmt.allocPrint(gpa, "{s} did not start: {t} (set AGENT_SSH to the ssh program)", .{ argv[0], err }) };
    };
    s.kill_handle = KillHandle.init(&s.child);
    s.reader = s.child.stdout.?.readerStreaming(io, &s.rbuf);
    s.err_task = io.concurrent(drain, .{ heap.gpa, io, s.child.stderr.?, &s.err_out }) catch null;
    // ready? (and what the host has: base64 is needed, setsid is welcome)
    const hello = try std.fmt.allocPrint(gpa, "printf '%s%s\n' \"$(command -v base64 >/dev/null 2>&1 && echo b)\" \"$(command -v setsid >/dev/null 2>&1 && echo s)\"; printf '\n%s %d\n' '{s}E' 0\n", .{&s.tag});
    var missing: []const u8 = "";
    const ok = blk: {
        s.write(hello) catch break :blk false;
        const reply = s.readReply(gpa, 4096, null) catch break :blk false;
        const flags = std.mem.trim(u8, reply.text, " \r\n");
        s.setsid = std.mem.indexOfScalar(u8, flags, 's') != null;
        if (std.mem.indexOfScalar(u8, flags, 'b') == null) missing = "the host has no base64 (coreutils or BusyBox): the ssh tools need it";
        break :blk true;
    };
    if (ok and missing.len > 0) {
        s.close();
        return .{ .fail = missing };
    }
    if (!ok) {
        s.killLocal();
        _ = s.child.wait(io) catch {};
        if (s.err_task) |*task| task.await(io);
        s.err_task = null;
        var res: Result = .{ .output = try gpa.dupe(u8, std.mem.trim(u8, s.err_out.items, " \r\n")), .failed = true };
        if (res.output.len == 0) res.output = "the connection closed at once";
        try explainLogin(gpa, &res);
        s.err_out.deinit(heap.gpa);
        if (s.kill_handle) |h| h.deinit();
        s.arena.deinit();
        heap.gpa.destroy(s);
        return .{ .fail = res.output };
    }
    return .{ .ok = s };
}

/// What a call does in its session.
const SessionWork = union(enum) {
    /// The agent's command (in a process group of its own).
    command: []const u8,
    /// A script of ours (file operations).
    script: []const u8,
};

/// Runs `work` on the job's host, in a session; the result as bash's.
fn sessionCall(j: *Job, work: SessionWork, cap: usize) !Result {
    const gpa = j.gpa;
    // a command's output is the model's: all of it kept. Our scripts': cut.
    const sink: ?*Sink = if (work == .command) try Sink.create(gpa, j.io, j.output_dir) else null;
    defer if (sink) |k| k.deinit();
    const reply = switch (try sessionRun(j, work, cap, sink)) {
        .ok => |r| r,
        .fail => |why| return .{ .output = why, .failed = true },
    };
    const rendered: Sink.Rendered = if (sink) |k| try k.render(gpa) else .{ .text = "" };
    var text: []const u8 = if (sink != null) rendered.text else std.mem.trimEnd(u8, reply.text, " \r\n");
    if (reply.dropped > 0) text = try std.fmt.allocPrint(gpa, "{s}\n... ({d} more bytes)", .{ text, reply.dropped });
    if (j.cancelled.load(.acquire)) text = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ text, try stopNote(gpa, j) });
    if (reply.code != 0) text = try std.fmt.allocPrint(gpa, "{s}\n[exit code {d}]", .{ text, reply.code });
    if (text.len == 0) text = "(no output)";
    return .{ .output = if (sink != null) text else capped(gpa, text), .failed = reply.code != 0 or j.cancelled.load(.acquire), .saved = rendered.saved };
}

const SessionResult = union(enum) { ok: Session.Output, fail: []const u8 };

fn sessionRun(j: *Job, work: SessionWork, cap: usize, sink: ?*Sink) !SessionResult {
    const gpa = j.gpa;
    const t = j.ssh orelse return .{ .fail = "no host" };
    const s = switch (try acquireSession(gpa, j.io, t, &j.cancelled)) {
        .ok => |x| x,
        .fail => |why| return .{ .fail = why },
    };
    {
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        j.remote = s;
    }
    defer {
        j.lock.lockUncancelable(j.io);
        j.remote = null;
        j.lock.unlock(j.io);
        releaseSession(j.io, s);
    }
    if (j.cancelled.load(.acquire)) return .{ .fail = "stopped" };
    const reply = (switch (work) {
        .command => |c| s.runCommand(gpa, c, cap, sink),
        .script => |sc| s.runScript(gpa, sc, cap),
    }) catch |err| {
        s.dead = true;
        if (j.cancelled.load(.acquire)) return .{ .fail = "stopped (the connection was closed)" };
        return .{ .fail = try std.fmt.allocPrint(gpa, "the connection to {s} was lost ({t}): the next call opens a new one", .{ t.host.name, err }) };
    };
    return .{ .ok = reply };
}

// ---------------------------------------------------------------------------
//  The file tools on a host (read_file, list_dir, grep, glob, edit_file with
//  "host"), through its session
// ---------------------------------------------------------------------------

/// The exit code of replaceOnHostScript when the file is not what was read.
pub const replace_changed_code = 4;

/// The shell that puts `new` in place of a host's file: written beside it, its
/// mode given, then renamed over it, a link staying a link; and only if the file
/// is still `old` (where the host has a tool to tell).
pub fn replaceOnHostScript(gpa: Allocator, cd: []const u8, q: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(old, &digest, .{});
    return std.fmt.allocPrint(gpa,
        \\{s} f={s}; r=$(readlink -f -- "$f" 2>/dev/null) && [ -n "$r" ] && f=$r; H=; if command -v sha256sum >/dev/null 2>&1; then H=sha256sum; elif command -v shasum >/dev/null 2>&1; then H='shasum -a 256'; fi; t="$f.agent-tmp.$$"; printf %s '{s}' | base64 -d > "$t" || {{ rm -f "$t"; exit 1; }}; m=$(stat -c %a -- "$f" 2>/dev/null) && chmod "$m" "$t"; if [ -n "$H" ]; then c=$($H -- "$f" | cut -d' ' -f1); if [ "$c" != "{x}" ]; then rm -f "$t"; exit {d}; fi; fi; mv -f -- "$t" "$f"
    , .{ cd, q, try base64(gpa, new), &digest, replace_changed_code });
}

fn runRemoteFile(j: *Job) !Result {
    const gpa = j.gpa;
    const host = j.ssh.?.host;
    const Args = struct { path: []const u8 = ".", lines: ?[]const u8 = null, pattern: []const u8 = "", old_string: []const u8 = "", new_string: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    const path = blk: {
        const p = std.mem.trim(u8, args.path, " \t\r\n");
        break :blk if (p.len == 0) "." else p;
    };
    if (std.mem.indexOfAny(u8, path, "\r\n\x00") != null) return .{ .output = "a path cannot hold a line break", .failed = true };
    const q = try shQuote(gpa, path, false);
    const cd = try folderPart(gpa, host);
    const where = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ host.name, path });
    const eq = std.mem.eql;

    if (eq(u8, j.name, "read_file")) {
        const r = switch (try sessionRun(j, .{ .script = try std.fmt.allocPrint(gpa, "{s} cat -- {s}", .{ cd, q }) }, 4 << 20, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        if (r.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ where, std.mem.trim(u8, r.text, " \r\n") }), .failed = true };
        if (r.dropped > 0) {
            if (protocol.types.imageMime(r.text) != null) return imageTooLarge(gpa, where, "over 4 MB");
            return .{ .output = try std.fmt.allocPrint(gpa, "{s} is larger than 4 MB: read a part (grep, or sed -n with the ssh tool), or download it", .{where}), .failed = true };
        }
        return fileContents(gpa, where, r.text, args.lines);
    }
    if (eq(u8, j.name, "list_dir")) {
        const r = switch (try sessionRun(j, .{ .script = try std.fmt.allocPrint(gpa, "{s} ls -1Ap -- {s}", .{ cd, q }) }, 1 << 20, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        if (r.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot list {s}: {s}", .{ where, std.mem.trim(u8, r.text, " \r\n") }), .failed = true };
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, r.text, '\n');
        while (it.next()) |n| {
            try names.append(gpa, std.mem.trimEnd(u8, n, "\r"));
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
    if (eq(u8, j.name, "grep")) {
        if (args.pattern.len == 0) return .{ .output = "no pattern", .failed = true };
        if (std.mem.indexOfAny(u8, args.pattern, "\r\n") != null) return .{ .output = "the pattern is one line", .failed = true };
        const pq = try shQuote(gpa, args.pattern, false);
        // GNU grep: binary files and the usual folders skipped; BusyBox's: plain
        const script = try std.fmt.allocPrint(gpa,
            \\{s} if grep --version 2>/dev/null | grep -q GNU; then
            \\  grep -rnHIF --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=.zig-cache --exclude-dir=zig-out --exclude-dir=.vs --exclude-dir=build --exclude-dir=target -e {s} -- {s} 2>/dev/null | head -n 101
            \\else
            \\  grep -rnHF -e {s} -- {s} 2>/dev/null | head -n 101
            \\fi
        , .{ cd, pq, q, pq, q });
        const r = switch (try sessionRun(j, .{ .script = script }, 1 << 20, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        var out: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, r.text, '\n');
        while (it.next()) |line0| {
            const line = std.mem.trimEnd(u8, line0, "\r");
            n += 1;
            if (n > 100) {
                try out.appendSlice(gpa, "... (first 100 matches)\n");
                break;
            }
            // "path:line:text" as the local grep shows it: "path:line: text"
            const c1 = std.mem.indexOfScalar(u8, line, ':') orelse {
                try out.print(gpa, "{s}\n", .{line});
                continue;
            };
            const c2 = std.mem.indexOfScalarPos(u8, line, c1 + 1, ':') orelse {
                try out.print(gpa, "{s}\n", .{line});
                continue;
            };
            const text = std.mem.trim(u8, line[c2 + 1 ..], " \t");
            try out.print(gpa, "{s}: {s}\n", .{ line[0..c2], text[0..@min(text.len, 200)] });
        }
        return .{ .output = capped(gpa, if (out.items.len == 0) "no match" else out.items) };
    }
    if (eq(u8, j.name, "glob")) {
        const pattern = std.mem.trim(u8, args.pattern, " ");
        if (pattern.len == 0) return .{ .output = "no pattern", .failed = true };
        const script = try std.fmt.allocPrint(gpa,
            \\{s} find {s} -type d \( -name .git -o -name node_modules -o -name .zig-cache -o -name zig-out -o -name .vs -o -name build -o -name target \) -prune -o \( -type f -o -type l \) -print 2>/dev/null | head -n 100000
        , .{ cd, q });
        const r = switch (try sessionRun(j, .{ .script = script }, 16 << 20, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        var patterns: std.ArrayList([]const u8) = .empty;
        try expandBraces(gpa, pattern, &patterns);
        const prefix = if (eq(u8, path, ".")) "./" else try std.fmt.allocPrint(gpa, "{s}/", .{std.mem.trimEnd(u8, path, "/")});
        var found: std.ArrayList([]const u8) = .empty;
        var more = false;
        var it = std.mem.tokenizeScalar(u8, r.text, '\n');
        while (it.next()) |line0| {
            const line = std.mem.trimEnd(u8, line0, "\r");
            const rel = if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else line;
            for (patterns.items) |p| {
                const subject = if (std.mem.indexOfScalar(u8, p, '/') == null) std.fs.path.basenamePosix(rel) else rel;
                if (!globMatch(p, subject)) continue;
                if (found.items.len >= max_glob) more = true else try found.append(gpa, if (eq(u8, path, ".")) rel else line);
                break;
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
    if (eq(u8, j.name, "write_file")) {
        const wa = std.json.parseFromSliceLeaky(WriteArgs, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .output = "the input is not the JSON this tool expects", .failed = true };
        if (wa.path.len == 0) return .{ .output = "no path", .failed = true };
        const content = wa.content orelse return .{ .output = "no content", .failed = true };
        const r = switch (try sessionRun(j, .{ .script = try std.fmt.allocPrint(gpa, "{s} if [ -e {s} ]; then cat -- {s}; else exit 3; fi", .{ cd, q, q }) }, 8 << 20, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        if (r.code == 3) {
            const diff = try wholeDiff(gpa, "", content);
            if (j.dry) return .{ .output = "", .diff = diff };
            // a new one (not over one made meanwhile)
            const script = try std.fmt.allocPrint(gpa,
                \\{s} if [ -e {s} ]; then echo "it exists"; exit 3; fi; mkdir -p -- "$(dirname -- {s})" && printf %s '{s}' | base64 -d > {s}
            , .{ cd, q, q, try base64(gpa, content), q });
            const c = switch (try sessionRun(j, .{ .script = script }, 4096, null)) {
                .ok => |x| x,
                .fail => |why| return .{ .output = why, .failed = true },
            };
            if (c.code == 3) return .{ .output = try std.fmt.allocPrint(gpa, "{s} was made while it was being written: read it. Nothing changed.", .{where}), .failed = true };
            if (c.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot create {s}: {s}", .{ where, std.mem.trim(u8, c.text, " \r\n") }), .failed = true };
            return .{ .output = try writeSummary(gpa, where, null, content), .diff = diff };
        }
        if (r.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}. Nothing changed.", .{ where, std.mem.trim(u8, r.text, " \r\n") }), .failed = true };
        if (r.dropped > 0) return .{ .output = try std.fmt.allocPrint(gpa, "{s} is larger than 8 MB: write_file does not replace it. Nothing changed.", .{where}), .failed = true };
        if (try writeRefusal(gpa, where, r.text, content)) |no| return no;
        const diff = try wholeDiff(gpa, r.text, content);
        if (j.dry) return .{ .output = "", .diff = diff };
        const w = switch (try sessionRun(j, .{ .script = try replaceOnHostScript(gpa, cd, q, r.text, content) }, 4096, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        if (w.code == replace_changed_code) return .{ .output = try std.fmt.allocPrint(gpa, "{s} changed while it was being written: read it again. Nothing changed.", .{where}), .failed = true };
        if (w.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ where, std.mem.trim(u8, w.text, " \r\n") }), .failed = true };
        return .{ .output = try writeSummary(gpa, where, r.text, content), .diff = diff };
    }
    if (eq(u8, j.name, "edit_file")) {
        const edit_args = std.json.parseFromSliceLeaky(EditArgs, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .output = "the input is not the JSON this tool expects", .failed = true };
        const edits = switch (try editPlan(gpa, edit_args)) {
            .refused => |why| return .{ .output = why, .failed = true },
            .create => |content| {
                const diff = try wholeDiff(gpa, "", content);
                if (j.dry) return .{ .output = "", .diff = diff };
                // a new file (not over one that is there)
                const script = try std.fmt.allocPrint(gpa,
                    \\{s} if [ -e {s} ]; then echo "it exists"; exit 3; fi; mkdir -p -- "$(dirname -- {s})" && printf %s '{s}' | base64 -d > {s}
                , .{ cd, q, q, try base64(gpa, content), q });
                const r = switch (try sessionRun(j, .{ .script = script }, 4096, null)) {
                    .ok => |x| x,
                    .fail => |why| return .{ .output = why, .failed = true },
                };
                if (r.code == 3) return .{ .output = try std.fmt.allocPrint(gpa, "{s} exists: give the text to replace, or use write_file to replace all of it", .{where}), .failed = true };
                if (r.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot create {s}: {s}", .{ where, std.mem.trim(u8, r.text, " \r\n") }), .failed = true };
                return .{ .output = try std.fmt.allocPrint(gpa, "created {s} ({d} bytes)", .{ where, content.len }), .diff = diff };
            },
            .change => |x| x,
        };
        const r = switch (try sessionRun(j, .{ .script = try std.fmt.allocPrint(gpa, "{s} cat -- {s}", .{ cd, q }) }, 8 << 20, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        if (r.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ where, std.mem.trim(u8, r.text, " \r\n") }), .failed = true };
        if (r.dropped > 0) return .{ .output = try std.fmt.allocPrint(gpa, "{s} is larger than 8 MB: edit it with the ssh tool (sed)", .{where}), .failed = true };
        const u = switch (try applyEdits(gpa, r.text, edits, where)) {
            .refused => |x| return x,
            .updated => |x| x,
        };
        if (j.dry) return .{ .output = u.summary, .diff = u.diff };
        const w = switch (try sessionRun(j, .{ .script = try replaceOnHostScript(gpa, cd, q, r.text, u.text) }, 4096, null)) {
            .ok => |x| x,
            .fail => |why| return .{ .output = why, .failed = true },
        };
        if (w.code == replace_changed_code) return .{ .output = try std.fmt.allocPrint(gpa, "{s} changed while it was edited: read it again. Nothing changed.", .{where}), .failed = true };
        if (w.code != 0) return .{ .output = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ where, std.mem.trim(u8, w.text, " \r\n") }), .failed = true };
        return .{ .output = u.summary, .diff = u.diff };
    }
    return .{ .output = "unknown tool", .failed = true };
}

// ---------------------------------------------------------------------------
//  ssh_run_script: a script of the workspace, run on a host
// ---------------------------------------------------------------------------

/// What runs a script on `host`: the one asked for, else the host's Python
/// for a .py, else by its extension.
pub fn scriptInterpreter(asked: []const u8, script: []const u8, host: protocol.types.SshHost) []const u8 {
    if (std.mem.trim(u8, asked, " \t").len > 0) return asked;
    if (std.mem.eql(u8, std.fs.path.extension(script), ".py") and host.python.len > 0) return host.python;
    return interpreterOf(script);
}

/// The interpreter of a script, by its extension ("": its #! line).
pub fn interpreterOf(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const table = [_]struct { []const u8, []const u8 }{
        .{ ".py", "python3" }, .{ ".sh", "sh" },   .{ ".bash", "bash" }, .{ ".pl", "perl" },
        .{ ".rb", "ruby" },    .{ ".js", "node" }, .{ ".r", "Rscript" }, .{ ".R", "Rscript" },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], ext)) return e[1];
    return "";
}

fn runRemoteScript(j: *Job) !Result {
    const gpa = j.gpa;
    const Args = struct { script: []const u8 = "", args: []const []const u8 = &.{}, interpreter: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"host\", \"script\", \"args\": [...]}", .failed = true };
    if (j.root.len == 0) return .{ .output = "this workspace has no folder: the script comes from it", .failed = true };
    const rel = safePath(std.mem.trim(u8, args.script, " \t\r\n")) orelse return refusedPath(gpa, args.script);
    const local = try std.fs.path.join(gpa, &.{ j.root, rel });
    const content = Io.Dir.cwd().readFileAlloc(j.io, local, gpa, .limited(8 << 20)) catch |err|
        return .{ .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}", .{ rel, err }), .failed = true };
    const interp = std.mem.trim(u8, scriptInterpreter(args.interpreter, rel, j.ssh.?.host), " \t");
    if (std.mem.indexOfAny(u8, interp, "\r\n;&|<>`$()") != null) return .{ .output = "the interpreter: a program and its options only", .failed = true };
    var line: std.ArrayList(u8) = .empty;
    for (args.args) |a| try line.print(gpa, " {s}", .{try shQuote(gpa, a, false)});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    const name = try shQuote(gpa, std.fs.path.basename(rel), false);
    // to a folder of its own on the host, checked, run, then removed
    const command = try std.fmt.allocPrint(gpa,
        \\D=$(mktemp -d 2>/dev/null) || {{ D="/tmp/agent-run.$$"; mkdir -p "$D"; }}
        \\trap 'rm -rf "$D"' EXIT; trap 'exit 143' TERM INT HUP
        \\printf %s '{s}' | base64 -d > "$D"/{s} && chmod +x "$D"/{s}
        \\S=$( (sha256sum "$D"/{s} 2>/dev/null || shasum -a 256 "$D"/{s} 2>/dev/null) | cut -d' ' -f1)
        \\if [ -n "$S" ] && [ "$S" != {x} ]; then echo "the script arrived damaged (SHA-256 differs)"; exit 98; fi
        \\{s}{s}"$D"/{s}{s}
    , .{ try base64(gpa, content), name, name, name, name, &digest, interp, if (interp.len > 0) " " else "", name, line.items });
    return sessionCall(j, .{ .command = command }, max_output);
}

/// Stop of a call in a session: its process group killed on the host
/// (through a connection of its own); a session that does not answer then
/// is closed.
fn stopRemote(j: *Job) void {
    const io = j.io;
    var pid: i64 = 0;
    var kind: @FieldType(Session, "kind") = .shell;
    {
        j.lock.lockUncancelable(io);
        defer j.lock.unlock(io);
        const s = j.remote orelse return;
        pid = s.pid.load(.acquire);
        kind = s.kind;
    }
    if (kind != .shell) {
        // a kernel: interrupted (KeyboardInterrupt in the cell), not killed.
        // Its "!INT" line works everywhere for Python code; a real SIGINT
        // also wakes a blocking call (sleep, I/O) where there is one.
        {
            j.lock.lockUncancelable(io);
            defer j.lock.unlock(io);
            if (j.remote) |s| s.write("!INT\n") catch {};
        }
        switch (kind) {
            .python_remote => if (pid > 0) if (j.ssh) |t| oneShot(io, t, "kill -INT {d} 2>/dev/null; true", pid),
            .python_local => if (builtin.os.tag != .windows and pid > 0) {
                std.posix.kill(@intCast(pid), .INT) catch {};
            },
            .shell => {},
        }
        // its answer within 10 s, or it goes (and its variables with it)
        for (0..200) |_| {
            if (j.isDone()) return;
            io.sleep(.fromMilliseconds(50), .awake) catch break;
            j.lock.lockUncancelable(io);
            const gone = j.remote == null;
            j.lock.unlock(io);
            if (gone) return;
        }
        j.lock.lockUncancelable(io);
        defer j.lock.unlock(io);
        if (j.remote) |s| s.killLocal();
        return;
    }
    if (pid > 0) if (j.ssh) |t| {
        var arena: std.heap.ArenaAllocator = .init(heap.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const cmd = std.fmt.allocPrint(a, "kill -TERM -- -{d} 2>/dev/null || kill -TERM {d} 2>/dev/null; sleep 2; kill -KILL -- -{d} 2>/dev/null || kill -KILL {d} 2>/dev/null; true", .{ pid, pid, pid, pid }) catch return;
        if (loginEnv(a, t) catch null) |env0| {
            var env = env0;
            const argv = sshArgv(a, t, cmd) catch return;
            if (std.process.spawn(io, .{ .environ_map = &env, .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true })) |child0| {
                var child = child0;
                _ = child.wait(io) catch {};
            } else |_| {}
        }
    };
    // its end line, or the session goes
    for (0..100) |_| {
        if (j.isDone()) return;
        io.sleep(.fromMilliseconds(50), .awake) catch break;
        j.lock.lockUncancelable(io);
        const gone = j.remote == null;
        j.lock.unlock(io);
        if (gone) return;
    }
    j.lock.lockUncancelable(io);
    defer j.lock.unlock(io);
    if (j.remote) |s| s.killLocal();
}

/// Runs `fmt` (with `pid`) on `t` through a connection of its own, and
/// waits for it.
fn oneShot(io: Io, t: SshTarget, comptime fmt: []const u8, pid: i64) void {
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = std.fmt.allocPrint(a, fmt, .{pid}) catch return;
    var env = (loginEnv(a, t) catch null) orelse return;
    const argv = sshArgv(a, t, cmd) catch return;
    var child = std.process.spawn(io, .{ .environ_map = &env, .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true }) catch return;
    _ = child.wait(io) catch {};
}

// ---------------------------------------------------------------------------
//  python: an interpreter that keeps its variables between calls
// ---------------------------------------------------------------------------
//
// A small kernel (stdlib only) runs in the chosen Python, here or on a host
// (through an ssh connection of its own): it reads cells (base64, one per
// line), runs them in one namespace, shows the value of a last expression
// as a notebook does, and ends each with the sessions' end line (0: done,
// 1: an exception, 2: interrupted). Stop sends it SIGINT: the cell stops,
// the variables stay. One kernel per chat, Python and name ("main" unless
// another is asked for); closed after an hour unused, or with reset.

const kernel_idle_ms: i64 = 60 * 60 * 1000;
var py_pool: Pool = .{};

const kernel_source =
    \\import sys, os, ast, base64, signal, traceback
    \\TAG = sys.argv[1]
    \\try:
    \\    sys.stdout.reconfigure(newline="\n", encoding="utf-8", errors="replace")
    \\except Exception:
    \\    pass
    \\out = sys.stdout
    \\sys.stderr = out
    \\g = {"__name__": "__main__", "__builtins__": __builtins__}
    \\def end(status):
    \\    try:
    \\        sys.stdout.flush()
    \\    except Exception:
    \\        pass
    \\    out.write("\n%sE %d\n" % (TAG, status))
    \\    out.flush()
    \\# the input on a thread of its own: "!INT" interrupts the running cell
    \\# (Stop; Windows has no Ctrl-C for a process without a console)
    \\import threading, queue, _thread
    \\cells = queue.Queue()
    \\busy = [False]
    \\def reader():
    \\    for raw in sys.stdin:
    \\        raw = raw.strip()
    \\        if raw == "!INT":
    \\            if busy[0]:
    \\                _thread.interrupt_main()
    \\            continue
    \\        cells.put(raw)
    \\    cells.put(None)
    \\threading.Thread(target=reader, daemon=True).start()
    \\# one interrupt per cell, while it runs: a second one (Stop sends the
    \\# line and a real SIGINT) or one between cells is ignored
    \\def on_int(sig, frame):
    \\    if busy[0]:
    \\        busy[0] = False
    \\        raise KeyboardInterrupt
    \\signal.signal(signal.SIGINT, on_int)
    \\out.write("%sP %d\n" % (TAG, os.getpid()))
    \\end(0)
    \\while True:
    \\    try:
    \\        line = cells.get()
    \\    except KeyboardInterrupt:
    \\        continue
    \\    if line is None:
    \\        break
    \\    try:
    \\        code = base64.b64decode(line).decode("utf-8")
    \\    except Exception:
    \\        continue
    \\    status = 0
    \\    busy[0] = True
    \\    try:
    \\        tree = ast.parse(code, "<cell>", "exec")
    \\        last = None
    \\        if tree.body and isinstance(tree.body[-1], ast.Expr):
    \\            last = ast.Expression(tree.body.pop().value)
    \\        exec(compile(tree, "<cell>", "exec"), g)
    \\        if last is not None:
    \\            value = eval(compile(last, "<cell>", "eval"), g)
    \\            if value is not None:
    \\                print(repr(value))
    \\    except KeyboardInterrupt:
    \\        status = 2
    \\        print("KeyboardInterrupt: stopped. The variables are kept.")
    \\    except SystemExit as e:
    \\        status = 1 if e.code else 0
    \\    except BaseException:
    \\        status = 1
    \\        et, ev, tb = sys.exc_info()
    \\        while tb is not None and tb.tb_frame.f_code.co_filename != "<cell>":
    \\            tb = tb.tb_next
    \\        traceback.print_exception(et, ev, tb)
    \\    busy[0] = False
    \\    sys.stdout = out
    \\    sys.stderr = out
    \\    end(status)
;

/// The Python of a workspace: its .venv (or venv) if there is one, else the
/// one on PATH.
pub fn localPython(io: Io, root: []const u8, buf: []u8) []const u8 {
    const tries = [_][]const u8{ ".venv/Scripts/python.exe", ".venv/bin/python", "venv/Scripts/python.exe", "venv/bin/python" };
    for (tries) |t| {
        const p = std.fmt.bufPrint(buf, "{s}/{s}", .{ root, t }) catch continue;
        if (Io.Dir.cwd().statFile(io, p, .{})) |_| return p else |_| {}
    }
    return if (builtin.os.tag == .windows) "python" else "python3";
}

/// A program and its options, nothing a shell would act on.
fn plainCommand(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n;&|<>`$()'\"") == null;
}

fn runPython(j: *Job) !Result {
    const gpa = j.gpa;
    const io = j.io;
    const Args = struct { code: []const u8 = "", session: []const u8 = "main", reset: bool = false, interpreter: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"code\": \"...\"}", .failed = true };
    var buf: [1024]u8 = undefined;
    const interp = std.mem.trim(u8, if (args.interpreter.len > 0)
        args.interpreter
    else if (j.ssh) |t| (if (t.host.python.len > 0) t.host.python else "python3") else localPython(io, j.root, &buf), " \t");
    if (interp.len == 0 or !plainCommand(interp)) return .{ .output = "the interpreter: a program (and its options) only", .failed = true };
    if (j.ssh == null and j.root.len == 0) return .{ .output = "this workspace has no folder: give \"host\" (Python on an SSH host)", .failed = true };
    const where = if (j.ssh) |t| try sessionKey(gpa, t) else "local";
    const key = try std.fmt.allocPrint(gpa, "{s}|{s}|{s}|{s}", .{ j.scope, args.session, where, interp });
    if (args.reset) closeKernel(io, key);
    const stale = j.ssh == null and !args.reset and closeStaleKernel(io, key);
    if (std.mem.trim(u8, args.code, " \t\r\n").len == 0) return .{ .output = if (args.reset) "The interpreter was reset: a new one starts with the next code." else "no code", .failed = !args.reset };

    var fresh = false;
    const s = switch (try acquireKernel(j, key, interp, &fresh)) {
        .ok => |x| x,
        .fail => |why| return .{ .output = why, .failed = true },
    };
    {
        j.lock.lockUncancelable(io);
        defer j.lock.unlock(io);
        j.remote = s;
    }
    defer {
        j.lock.lockUncancelable(io);
        j.remote = null;
        j.lock.unlock(io);
        releaseSession(io, s);
    }
    const sink = try Sink.create(gpa, io, j.output_dir);
    defer sink.deinit();
    const reply = blk: {
        s.write(try std.fmt.allocPrint(gpa, "{s}\n", .{try base64(gpa, args.code)})) catch |err| break :blk err;
        break :blk s.readReply(gpa, max_output, sink);
    } catch |err| {
        s.dead = true;
        const why = if (j.cancelled.load(.acquire)) "stopped: the interpreter did not answer and was closed (its variables are gone)" else try std.fmt.allocPrint(gpa, "the interpreter was lost ({t}): the next call starts a new one, without the variables", .{err});
        return .{ .output = why, .failed = true };
    };
    const rendered = try sink.render(gpa);
    var text = rendered.text;
    if (fresh) text = try std.fmt.allocPrint(gpa, "[a new interpreter: {s}{s}{s}{s}]\n{s}", .{ interp, if (j.ssh != null) " on " else "", if (j.ssh) |t| t.host.name else "", if (stale) "; the one before was closed: the environment changed (an MCP server's variables), its variables are gone" else "", text });
    return .{ .output = if (text.len == 0) "(no output)" else text, .failed = reply.code != 0, .saved = rendered.saved };
}

fn closeKernel(io: Io, key: []const u8) void {
    var found: ?*Session = null;
    {
        py_pool.lock.lockUncancelable(io);
        defer py_pool.lock.unlock(io);
        for (py_pool.list.items, 0..) |s, i| {
            if (!std.mem.eql(u8, s.key, key) or s.busy) continue;
            found = s;
            _ = py_pool.list.swapRemove(i);
            break;
        }
    }
    if (found) |s| s.close();
}

/// Closes the kernels of `scope` (a chat that was deleted): the idle ones at
/// once, a busy one when its cell ends.
pub fn closeKernelsOf(io: Io, scope: []const u8) void {
    sweepFtsKernels(io, scope, false, false);
    var gone: std.ArrayList(*Session) = .empty;
    defer gone.deinit(heap.gpa);
    {
        py_pool.lock.lockUncancelable(io);
        defer py_pool.lock.unlock(io);
        var i: usize = 0;
        while (i < py_pool.list.items.len) {
            const s = py_pool.list.items[i];
            const mine = std.mem.startsWith(u8, s.key, scope) and s.key.len > scope.len and s.key[scope.len] == '|';
            if (!mine) {
                i += 1;
                continue;
            }
            if (s.busy) {
                s.dead = true;
                i += 1;
                continue;
            }
            gone.append(heap.gpa, s) catch break;
            _ = py_pool.list.swapRemove(i);
        }
    }
    for (gone.items) |s| s.close();
}

/// The kernel of `key` (it waits while a cell of it runs), or a new one.
fn acquireKernel(j: *Job, key: []const u8, interp: []const u8, fresh: *bool) !Acquired {
    const io = j.io;
    while (true) {
        var busy = false;
        {
            py_pool.lock.lockUncancelable(io);
            defer py_pool.lock.unlock(io);
            for (py_pool.list.items) |s| {
                if (!std.mem.eql(u8, s.key, key) or s.dead) continue;
                if (s.busy) {
                    busy = true;
                    break;
                }
                s.busy = true;
                return .{ .ok = s };
            }
        }
        if (!busy) break;
        if (j.cancelled.load(.acquire)) return .{ .fail = "stopped" };
        io.sleep(.fromMilliseconds(50), .awake) catch return .{ .fail = "stopped" };
    }
    const opened = try openKernel(j, key, interp);
    if (opened == .ok) {
        fresh.* = true;
        py_pool.lock.lockUncancelable(io);
        defer py_pool.lock.unlock(io);
        try py_pool.list.append(heap.gpa, opened.ok);
    }
    return opened;
}

fn openKernel(j: *Job, key: []const u8, interp: []const u8) !Acquired {
    const gpa = j.gpa;
    const io = j.io;
    if (j.ssh) |t| if (try loginProblem(gpa, t)) |r| return .{ .fail = r.output };
    const s = try heap.gpa.create(Session);
    s.* = .{ .arena = .init(heap.gpa), .io = io, .target = undefined, .key = "", .child = undefined, .home = &py_pool, .idle_ms = kernel_idle_ms };
    const a = s.arena.allocator();
    s.key = try a.dupe(u8, key);
    var raw: [8]u8 = undefined;
    io.random(&raw);
    _ = std.fmt.bufPrint(&s.tag, "{x}", .{&raw}) catch unreachable;
    var env: std.process.Environ.Map = undefined;
    var argv: []const []const u8 = undefined;
    var cwd: ?[]const u8 = null;
    if (j.ssh) |t| {
        s.kind = .python_remote;
        s.target = try t.dupe(a);
        env = (try loginEnv(gpa, t)) orelse return failKernel(s, "ssh needs the server's environment");
        // the kernel's text goes as base64 (no quoting), the interpreter as given
        var words = std.mem.tokenizeAny(u8, interp, " \t");
        var line: std.ArrayList(u8) = .empty;
        while (words.next()) |w| try line.print(gpa, " {s}", .{try shQuote(gpa, w, false)});
        const cmd = try std.fmt.allocPrint(gpa, "{s} PYTHONIOENCODING=utf-8 exec{s} -u -c \"$(printf %s '{s}' | base64 -d)\" {s}", .{ try folderPart(gpa, t.host), line.items, try base64(gpa, kernel_source), &s.tag });
        argv = try sshArgv(gpa, t, cmd);
    } else {
        s.kind = .python_local;
        s.env_gen = env_generation.load(.acquire);
        s.target = .{ .host = .{ .name = "local", .host = "", .user = "" } };
        const base = (try chatEnviron(gpa, j.chat)) orelse return failKernel(s, "python needs the server's environment");
        env = try base.clone(gpa);
        try env.put("PYTHONIOENCODING", "utf-8");
        var list: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeAny(u8, interp, " \t");
        while (words.next()) |w| try list.append(gpa, w);
        try list.appendSlice(gpa, &.{ "-u", "-c", kernel_source, &s.tag });
        argv = list.items;
        cwd = j.root;
    }
    s.child = std.process.spawn(io, .{
        .environ_map = &env,
        .argv = argv,
        .cwd = if (cwd) |p| .{ .path = p } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .start_suspended = builtin.os.tag == .windows,
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| return failKernel(s, try std.fmt.allocPrint(gpa, "{s} did not start: {t}", .{ argv[0], err }));
    s.kill_handle = KillHandle.init(&s.child);
    s.reader = s.child.stdout.?.readerStreaming(io, &s.rbuf);
    s.err_task = io.concurrent(drain, .{ heap.gpa, io, s.child.stderr.?, &s.err_out }) catch null;
    // its hello: its process id, then the end line
    _ = s.readReply(gpa, 64 * 1024, null) catch {
        s.killLocal();
        _ = s.child.wait(io) catch {};
        if (s.err_task) |*task| task.await(io);
        s.err_task = null;
        var res: Result = .{ .output = try gpa.dupe(u8, std.mem.trim(u8, s.err_out.items, " \r\n")), .failed = true };
        if (res.output.len == 0) res.output = try std.fmt.allocPrint(gpa, "{s} did not start (is it there?)", .{interp});
        if (s.kind == .python_remote) try explainLogin(gpa, &res);
        s.err_out.deinit(heap.gpa);
        if (s.kill_handle) |h| h.deinit();
        s.arena.deinit();
        heap.gpa.destroy(s);
        return .{ .fail = res.output };
    };
    return .{ .ok = s };
}

fn failKernel(s: *Session, why: []const u8) Acquired {
    s.arena.deinit();
    heap.gpa.destroy(s);
    return .{ .fail = why };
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
    if (j.cancelled.load(.acquire)) text = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ text, try stopNote(gpa, j) });
    if (code != 0) text = try std.fmt.allocPrint(gpa, "{s}\n[exit code {d}]", .{ text, code });
    return .{ .output = capped(gpa, if (text.len == 0) "(no output)" else text), .failed = code != 0 or j.cancelled.load(.acquire) };
}

/// A hook's command (Job.startHook): bash, else cmd.exe, its input on stdin,
/// stdout and stderr apart.
fn runHook(j: *Job) !Result {
    const io = j.io;
    const gpa = j.gpa;
    const shells = [_][]const []const u8{
        &.{ "bash", "-c", j.input },
        &.{ "cmd.exe", "/d", "/s", "/c", j.input },
    };
    var child: std.process.Child = undefined;
    var started = false;
    for (shells) |argv| {
        child = std.process.spawn(io, .{
            .environ_map = j.hook_env orelse child_environ,
            .argv = argv,
            .cwd = .{ .path = j.root },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .start_suspended = builtin.os.tag == .windows,
            .create_no_window = true,
            .pgid = if (builtin.os.tag == .windows) null else 0,
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return .{ .output = try std.fmt.allocPrint(gpa, "the hook did not start: {t}", .{e}), .failed = true, .hook = .{ .code = null } },
        };
        started = true;
        break;
    }
    if (!started) return .{ .output = "no shell found (bash or cmd.exe)", .failed = true, .hook = .{ .code = null } };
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
    // its input, then the end of it (a hook that does not read it still ends)
    var in_task = try io.concurrent(feed, .{ io, child.stdin.?, j.stdin_data });
    child.stdin = null;
    var err_out: std.ArrayList(u8) = .empty;
    var err_task = try io.concurrent(drain, .{ gpa, io, child.stderr.?, &err_out });
    var out: std.ArrayList(u8) = .empty;
    drain(gpa, io, child.stdout.?, &out);
    err_task.await(io);
    in_task.await(io);
    const term = try child.wait(io);
    const code: ?u32 = if (j.cancelled.load(.acquire)) null else switch (term) {
        .exited => |c| c,
        else => null,
    };
    return .{ .output = "", .failed = code != 0, .hook = .{ .code = code, .stdout = out.items, .stderr = err_out.items } };
}

fn feed(io: Io, file: Io.File, data: []const u8) void {
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writerStreaming(io, &buf);
    w.interface.writeAll(data) catch return;
    w.interface.flush() catch return;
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
            .environ_map = try chatEnviron(gpa, j.chat),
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

    // all the output (read to the end, or the command would block on a full
    // pipe): its start and end for the model, the whole in a file
    const sink = try Sink.create(gpa, io, j.output_dir);
    defer sink.deinit();
    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        sink.write(chunk[0..n]);
    }
    const term = try child.wait(io);
    const code: u32 = switch (term) {
        .exited => |c| c,
        else => 255,
    };
    const rendered = try sink.render(gpa);
    var text = rendered.text;
    if (j.cancelled.load(.acquire)) text = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ text, try stopNote(gpa, j) });
    if (code != 0) text = try std.fmt.allocPrint(gpa, "{s}\n[exit code {d}]", .{ text, code });
    if (text.len == 0) text = "(no output)";
    return .{ .output = text, .failed = code != 0, .saved = rendered.saved };
}

/// The line a stopped command's output ends with: the user's Stop, or the
/// time limit (the model can tell them apart).
pub fn stopNote(gpa: Allocator, j: *Job) ![]const u8 {
    if (!j.timed_out.load(.acquire)) return "[stopped]";
    return std.fmt.allocPrint(gpa, "[timed out after {d} s: stopped]", .{j.limit_s});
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
    /// What it started dies when the last handle of the job closes: when this
    /// process ends, however it ends.
    pub fn killOnClose(h: KillHandle) void {
        const BasicLimit = extern struct { user1: i64 = 0, user2: i64 = 0, flags: u32 = 0, min_ws: usize = 0, max_ws: usize = 0, active: u32 = 0, affinity: usize = 0, priority: u32 = 0, scheduling: u32 = 0 };
        const Extended = extern struct { basic: BasicLimit = .{}, io: [6]u64 = @splat(0), process_mem: usize = 0, job_mem: usize = 0, peak_process: usize = 0, peak_job: usize = 0 };
        const JobObjectExtendedLimitInformation = 9;
        const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;
        const info: Extended = .{ .basic = .{ .flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE } };
        _ = SetInformationJobObject(h.job, JobObjectExtendedLimitInformation, &info, @sizeOf(Extended));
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
    /// (Elsewhere: killed when the worker exits normally; not if it is killed.)
    pub fn killOnClose(_: KillHandle) void {}
    pub fn kill(h: KillHandle) void {
        std.posix.kill(-h.pid, .KILL) catch {};
    }
    pub fn deinit(_: KillHandle) void {}
};

extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn AssignProcessToJobObject(job: *anyopaque, process: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn TerminateJobObject(job: *anyopaque, exit_code: u32) callconv(.winapi) i32;
extern "kernel32" fn SetInformationJobObject(job: *anyopaque, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) i32;
extern "kernel32" fn ResumeThread(thread: *anyopaque) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(handle: *anyopaque) callconv(.winapi) i32;

// ---------------------------------------------------------------------------
//  Tests
// ---------------------------------------------------------------------------

fn runTool(gpa: Allocator, root: []const u8, name: []const u8, input: []const u8) !Result {
    const io = std.testing.io;
    const j = try Job.start(std.testing.allocator, io, root, name, input);
    // a time limit, as the worker's: Git Bash's fork hangs at times (a
    // child that never starts its program), and the tests would wait for
    // ever; killed, it fails (bashSteady runs it once more)
    const limit_s = 60;
    const t0 = Io.Clock.awake.now(io);
    while (!j.isDone()) {
        if (t0.durationTo(Io.Clock.awake.now(io)).nanoseconds > limit_s * std.time.ns_per_s) {
            std.debug.print("{s} still running after {d} s: stopped\n", .{ name, limit_s });
            j.timeOut(limit_s);
            break;
        }
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    j.future.await(io);
    const images = try gpa.alloc(protocol.types.Image, j.result.images.len);
    for (images, j.result.images) |*d, s| d.* = .{ .mime = try gpa.dupe(u8, s.mime), .data = try gpa.dupe(u8, s.data) };
    const r: Result = .{ .output = try gpa.dupe(u8, j.result.output), .failed = j.result.failed, .images = images, .diff = try gpa.dupe(u8, j.result.diff) };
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
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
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
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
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

test "ssh through other hosts (via): the chain, its config, the command line, which secret for which question" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = protocol.types.SshHost;
    const hosts = [_]T{
        .{ .name = "edge", .host = "bastion.example.org", .user = "jump", .auth = .key, .key_path = "C:\\keys\\edge 100%" },
        .{ .name = "inner", .host = "10.1.0.2", .port = 2200, .user = "ops", .auth = .password, .via = "edge" },
        .{ .name = "db1", .host = "10.2.0.9", .user = "dba", .auth = .key_passphrase, .key_path = "/keys/db", .via = "inner", .forward_agent = true },
        .{ .name = "win", .kind = .fts, .host = "10.0.0.7", .port = 8000, .user = "" },
    };
    // what may be gone through
    try std.testing.expect(viaProblem(&hosts, "x", "edge") == null);
    try std.testing.expect(viaProblem(&hosts, "x", "db1") == null);
    try std.testing.expect(viaProblem(&hosts, "x", "nope") != null);
    try std.testing.expect(viaProblem(&hosts, "x", "win") != null);
    // (edge through db1: db1 -> inner -> edge -> itself)
    try std.testing.expect(viaProblem(&hosts, "edge", "db1") != null);
    try std.testing.expect(viaProblem(&hosts, "edge", "edge") != null);
    const four = [_]T{ .{ .name = "a", .host = "a", .user = "u" }, .{ .name = "b", .host = "b", .user = "u", .via = "a" }, .{ .name = "c", .host = "c", .user = "u", .via = "b" } };
    try std.testing.expect(viaProblem(&four, "d", "c") == null);
    var four_more = four;
    four_more[0].via = "zz";
    const five = [_]T{ four_more[0], four_more[1], four_more[2], .{ .name = "zz", .host = "z", .user = "u" } };
    try std.testing.expect(viaProblem(&five, "d", "c") != null);

    // db1: edge, then inner
    const Secrets = struct {
        pub fn get(_: @This(), name: []const u8) []const u8 {
            return if (std.mem.eql(u8, name, "inner")) "inner-pw" else if (std.mem.eql(u8, name, "db1")) "db-phrase" else "";
        }
    };
    const hops = try hopsOf(a, &hosts, hosts[2], Secrets{});
    try std.testing.expectEqual(@as(usize, 2), hops.len);
    try std.testing.expectEqualStrings("edge", hops[0].host.name);
    try std.testing.expectEqualStrings("inner-pw", hops[1].secret);
    var t: SshTarget = .{ .host = hosts[2], .secret = "db-phrase", .known_hosts = "C:\\data\\ssh_known_hosts", .hops = hops, .config = "C:\\data\\ssh_hops_1.conf" };
    const conf = try hopConfig(a, t);
    try std.testing.expect(std.mem.indexOf(u8, conf, "Host agent-hop-edge\n  HostName bastion.example.org\n  Port 22\n  User jump\n") != null);
    // (paths: '/', %% for %, quoted; the second hop goes through the first)
    try std.testing.expect(std.mem.indexOf(u8, conf, "IdentityFile \"C:/keys/edge 100%%\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, conf, "UserKnownHostsFile \"C:/data/ssh_known_hosts\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, conf, "Host agent-hop-inner\n  HostName 10.1.0.2\n  Port 2200\n  User ops\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, conf, "  ProxyJump agent-hop-edge\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, conf, "PubkeyAuthentication no") != null);
    try std.testing.expect(std.mem.indexOf(u8, conf, "inner-pw") == null and std.mem.indexOf(u8, conf, "db-phrase") == null);
    // the command line: our config, through the last hop, the agent forwarded
    const argv = try sshArgv(a, t, "hostname");
    const joined = try std.mem.join(a, " ", argv);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-F C:\\data\\ssh_hops_1.conf") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-o ProxyJump=agent-hop-inner") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-o ForwardAgent=yes") != null);
    t.host.forward_agent = false;
    try std.testing.expect(std.mem.indexOf(u8, try std.mem.join(a, " ", try sshArgv(a, t, "x")), "-o ForwardAgent=no") != null);
    // a direct host: none of it
    const direct = try std.mem.join(a, " ", try sshArgv(a, .{ .host = hosts[0] }, "x"));
    try std.testing.expect(std.mem.indexOf(u8, direct, "ProxyJump") == null);
    try std.testing.expect(std.mem.indexOf(u8, direct, "-F NUL") != null or std.mem.indexOf(u8, direct, "-F /dev/null") != null);

    // askpass: the secret of what is asked for, never another host's
    var env: std.process.Environ.Map = .init(a);
    const real_env = try loginEnvWith(a, t, &env);
    const hop_lines = real_env.get(askpass_hops_var).?;
    try std.testing.expect(std.mem.indexOf(u8, hop_lines, "inner-pw") == null);
    try std.testing.expectEqualStrings("inner-pw", askpassAnswer(a, &real_env, "ops@10.1.0.2's password: "));
    try std.testing.expectEqualStrings("inner-pw", askpassAnswer(a, &real_env, "(ops@agent-hop-inner) Password: "));
    try std.testing.expectEqualStrings("db-phrase", askpassAnswer(a, &real_env, "Enter passphrase for key '/keys/db': "));
    // (Windows' ssh cuts a long path in its question)
    try std.testing.expectEqualStrings("db-phrase", askpassAnswer(a, &real_env, "Enter passphrase for key '/ke': "));
    try std.testing.expectEqualStrings("", askpassAnswer(a, &real_env, "Enter passphrase for key '/other/key': "));
    try std.testing.expectEqualStrings("", askpassAnswer(a, &real_env, "root@evil.example's password: "));
    try std.testing.expectEqualStrings("no", askpassAnswer(a, &real_env, "Are you sure you want to continue connecting (yes/no)?"));
    // one host, no hops: its secret, as before
    var env1: std.process.Environ.Map = .init(a);
    try env1.put(askpass_var, "only");
    try std.testing.expectEqualStrings("only", askpassAnswer(a, &env1, "anything's password: "));
    // a missing secret on the way: said so, before ssh starts
    var no_pw = t;
    var hops2 = try a.dupe(Hop, hops);
    hops2[1].secret = "";
    no_pw.hops = hops2;
    const problem = (try loginProblem(a, no_pw)).?;
    try std.testing.expect(std.mem.indexOf(u8, problem.output, "'inner' (on the way to 'db1')") != null);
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

test "the interpreter of a script on a host" {
    const venv: protocol.types.SshHost = .{ .name = "lab1", .host = "h", .user = "u", .python = "/opt/venvs/ana/bin/python" };
    const plain: protocol.types.SshHost = .{ .name = "lab2", .host = "h", .user = "u" };
    try std.testing.expectEqualStrings("/opt/venvs/ana/bin/python", scriptInterpreter("", "scripts/a.py", venv));
    try std.testing.expectEqualStrings("python3", scriptInterpreter("", "scripts/a.py", plain));
    try std.testing.expectEqualStrings("sh", scriptInterpreter("", "run.sh", venv)); // not Python: by its extension
    try std.testing.expectEqualStrings("python3 -u", scriptInterpreter("python3 -u", "a.py", venv)); // asked: as asked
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
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    const r = try runTool(gpa, "", "web_fetch", "{\"url\": \"file:///etc/passwd\"}");
    try std.testing.expect(r.failed);
    try std.testing.expectEqualStrings("only http:// and https:// addresses", r.output);
}

test "web_fetch: a local or LAN address only when the user was asked" {
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;
    for ([_][2][]const u8{
        .{ "http://127.0.0.1:9/x", "127.0.0.1" },
        .{ "http://[::1]:9/", "::1" },
        .{ "http://169.254.169.254/latest/meta-data/", "169.254.169.254" },
        .{ "http://192.168.1.1/", "192.168.1.1" },
        .{ "http://localhost:3000/", "localhost" },
    }) |c| {
        var refusal: Refusal = .{};
        var done: std.atomic.Value(bool) = .init(false);
        try std.testing.expectError(error.LocalAddress, fetchPage(gpa, io, c[0], false, &refusal, &done));
        try std.testing.expectEqualStrings(c[1], refusal.addr);
    }
    const r = try localRefused(gpa, "http://10.0.0.5/", .{ .url = "http://10.0.0.5/", .addr = "10.0.0.5" });
    try std.testing.expect(r.failed);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"local\": true") != null);
    try std.testing.expectEqualStrings("report.pdf", try downloadName(gpa, "https://x.org/a/report.pdf?v=2", "application/pdf"));
    try std.testing.expectEqualStrings("file.pdf", try downloadName(gpa, "https://x.org/get/file", "application/pdf"));
    try std.testing.expectEqualStrings("download", try downloadName(gpa, "https://x.org/", ""));
    try std.testing.expectEqualStrings("a_20b.zip", try downloadName(gpa, "https://x.org/a%20b.zip", "application/zip"));
}

/// A small web server for the tests: `routes` (path, content type, body),
/// a thread per connection; `hits` counts the requests.
const TestSite = struct {
    io: Io,
    listener: Io.net.Server,
    routes: []const [3][]const u8,
    hits: std.atomic.Value(u32) = .init(0),
    accept: Io.Future(void) = undefined,

    fn start(s: *TestSite, io: Io, routes: []const [3][]const u8) !void {
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        s.* = .{ .io = io, .listener = try addr.listen(io, .{ .reuse_address = true }), .routes = routes };
        s.accept = try io.concurrent(acceptLoop, .{s});
    }

    fn port(s: *TestSite) u16 {
        return s.listener.socket.address.getPort();
    }

    fn stop(s: *TestSite) void {
        s.accept.cancel(s.io);
        s.listener.deinit(s.io);
    }

    fn acceptLoop(s: *TestSite) void {
        while (true) {
            const stream = s.listener.accept(s.io) catch return;
            const t = std.Thread.spawn(.{}, serve, .{ s, stream }) catch {
                stream.close(s.io);
                continue;
            };
            t.detach();
        }
    }

    fn serve(s: *TestSite, stream: Io.net.Stream) void {
        defer stream.close(s.io);
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var r = stream.reader(s.io, &rbuf);
        var w = stream.writer(s.io, &wbuf);
        const line = r.interface.takeDelimiterInclusive('\n') catch return;
        while (true) {
            const h = r.interface.takeDelimiterInclusive('\n') catch return;
            if (std.mem.trim(u8, h, "\r\n").len == 0) break;
        }
        _ = s.hits.fetchAdd(1, .acq_rel);
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        _ = parts.next();
        const target = parts.next() orelse return;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        for (s.routes) |rt| if (std.mem.eql(u8, rt[0], path)) {
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n{s}", .{ rt[1], rt[2].len, rt[2] }) catch return;
            w.interface.flush() catch {};
            return;
        };
        w.interface.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
        w.interface.flush() catch {};
    }
};

test "web_fetch: a page built by its scripts, rendered in a headless browser; its requests to the LAN refused" {
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(a);
    browser.fromEnv(a, io, &environ);
    defer browser.configured = null;
    // (Lightpanda: its own block would refuse the "public" page on 127.0.0.1
    // too; the interception is what is tested)
    browser.test_no_private_block = true;
    defer browser.test_no_private_block = false;
    // the LAN's: a secret, readable from any origin
    var lan: TestSite = undefined;
    try lan.start(io, &.{ .{ "/secret", "text/plain", "TOPSECRET" }, .{ "/pixel", "image/gif", "GIF89a" } });
    defer lan.stop();
    // the "public" site: a page its script writes, which also reaches for the LAN
    const app = try std.fmt.allocPrint(a,
        \\<!doctype html><html><head><title>Script app</title></head><body><div id="app"></div>
        \\<script>
        \\document.getElementById('app').innerHTML = '<h1>Rendered by script</h1><p>' + ['the', 'text', 'the', 'scripts', 'wrote'].join(' ') + '</p>';
        \\fetch('http://127.0.0.1:{d}/secret').then(r => r.text()).then(t => document.body.insertAdjacentHTML('beforeend', '<p>leaked ' + t + '</p>')).catch(e => document.body.insertAdjacentHTML('beforeend', '<p>fetch refused</p>'));
        \\var i = new Image(); i.src = 'http://127.0.0.1:{d}/pixel';
        \\</script></body></html>
    , .{ lan.port(), lan.port() });
    var site: TestSite = undefined;
    try site.start(io, &.{ .{ "/app", "text/html", app }, .{ "/plain", "text/html", "<html><body><h1>Plain</h1><p>Served as it is, with enough words in it to read without any script at all running on the page, which is the usual case for documentation and articles on the web, so no browser is needed here.</p><p>More of the same, to pass the threshold of what counts as a page with text: this sentence adds a few dozen characters more.</p></body></html>" } });
    defer site.stop();
    browser_public_port = site.port();
    defer browser_public_port = 0;
    cacheClear(io);
    defer cacheClear(io);

    // a page with text: not rendered
    const plain = try runTool(a, "", "web_fetch", try std.fmt.allocPrint(a, "{{\"url\": \"http://127.0.0.1:{d}/plain\"}}", .{site.port()}));
    try std.testing.expect(!plain.failed);
    try std.testing.expect(std.mem.indexOf(u8, plain.output, "rendered by") == null);

    const r = try runTool(a, "", "web_fetch", try std.fmt.allocPrint(a, "{{\"url\": \"http://127.0.0.1:{d}/app\"}}", .{site.port()}));
    const b = browser.configured orelse {
        // no browser here: said so, the page as served
        try std.testing.expect(std.mem.indexOf(u8, r.output, "no headless browser") != null);
        std.debug.print("no headless browser here: rendering not tested\n", .{});
        return;
    };
    std.debug.print("browser: {s}\n{s}\n", .{ b.path, r.output });
    try std.testing.expect(!r.failed);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Rendered by script") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "the text the scripts wrote") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "rendered by ") != null);
    // nothing reached the LAN
    try std.testing.expect(std.mem.indexOf(u8, r.output, "TOPSECRET") == null);
    try std.testing.expectEqual(@as(u32, 0), lan.hits.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, r.output, "requests to local or LAN addresses blocked") != null);
    // asked for: rendered too (from the cache the second time)
    const again = try runTool(a, "", "web_fetch", try std.fmt.allocPrint(a, "{{\"url\": \"http://127.0.0.1:{d}/plain\", \"render\": true}}", .{site.port()}));
    try std.testing.expect(std.mem.indexOf(u8, again.output, "rendered by ") != null);
    try std.testing.expect(std.mem.indexOf(u8, again.output, "Served as it is") != null);
    // no browser left running, no profile left
    try std.testing.expectEqual(@as(u32, 0), lan.hits.load(.acquire));
}

fn times(a: Allocator, text: []const u8, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(a, text);
    return out.items;
}

test "web_fetch: what looks built by scripts" {
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const page = struct {
        fn of(body: []const u8) Page {
            return .{ .status = 200, .content_type = "text/html", .url = "https://x.org/", .body = body };
        }
    }.of;
    try std.testing.expect(looksScripted(a, page("<html><body><div id=\"root\"></div><script src=\"/app.js\"></script></body></html>")));
    try std.testing.expect(looksScripted(a, page(try std.mem.concat(a, u8, &.{ "<html><body><noscript>You need to enable JavaScript to run this app.</noscript><p>", try times(a, "Some words here. ", 30), "</p><script>x()</script></body></html>" }))));
    // text and no script, or plenty of text with scripts: as it is
    try std.testing.expect(!looksScripted(a, page("<html><body><p>short</p></body></html>")));
    try std.testing.expect(!looksScripted(a, page(try std.mem.concat(a, u8, &.{ "<html><body><p>", try times(a, "A real article sentence. ", 200), "</p><script>analytics()</script></body></html>" }))));
}

test "a command can be stopped" {
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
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
    // the user's Stop: "[stopped]", not a timeout
    try std.testing.expect(std.mem.endsWith(u8, j.result.output, "[stopped]") or std.mem.indexOf(u8, j.result.output, "[stopped]\n[exit code") != null);
    try std.testing.expect(std.mem.indexOf(u8, j.result.output, "timed out") == null);
    j.finish();

    // the time limit: the output so far, then the label
    const k = try Job.start(std.testing.allocator, io, root, "bash", "echo before; sleep 30");
    try io.sleep(.fromMilliseconds(1500), .awake);
    k.timeOut(300);
    k.future.await(io);
    try std.testing.expect(k.result.failed);
    try std.testing.expect(std.mem.startsWith(u8, k.result.output, "before\n"));
    try std.testing.expect(std.mem.indexOf(u8, k.result.output, "[timed out after 300 s: stopped]") != null);
    k.finish();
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

// ---------------------------------------------------------------------------
//  An fts host: fts.exe (src/fts) on a machine without ssh, Windows mostly.
//  The host tools (ssh, ssh_run_script, ssh_upload, ssh_download, python and
//  the file tools with "host") go through its HTTP API, with its token.
//  Commands run with cmd.exe /c; paths are in the folder fts.exe serves.
// ---------------------------------------------------------------------------

const fts_client = @import("fts").client;

fn ftsClient(j: *Job) !fts_client.Client {
    const t = j.ssh.?;
    const base = try std.fmt.allocPrint(j.gpa, "http://{s}:{d}", .{ t.host.host, t.host.port });
    return fts_client.Client.init(j.gpa, j.io, base, t.secret);
}

/// The host's folder ('/' separated, "" the served folder).
fn ftsFolder(gpa: Allocator, host: protocol.types.SshHost) ![]const u8 {
    const f = try std.mem.replaceOwned(u8, gpa, std.mem.trim(u8, host.folder, " \t/\\"), "\\", "/");
    return f;
}

/// A path the agent gave, in the host's folder; null: it would leave the
/// folder fts.exe serves (absolute, a drive, "..").
fn ftsPath(gpa: Allocator, host: protocol.types.SshHost, p0: []const u8) !?[]const u8 {
    const folder = try ftsFolder(gpa, host);
    const p1 = std.mem.trim(u8, p0, " \t\r\n");
    if (p1.len == 0 or std.mem.eql(u8, p1, ".") or std.mem.eql(u8, p1, "./")) return folder;
    if (p1[0] == '/' or p1[0] == '\\' or std.mem.indexOfScalar(u8, p1, ':') != null) return null;
    const p = try std.mem.replaceOwned(u8, gpa, p1, "\\", "/");
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return null;
    const clean = std.mem.trim(u8, p, "/");
    if (folder.len == 0) return clean;
    return try std.fmt.allocPrint(gpa, "{s}/{s}", .{ folder, clean });
}

fn ftsRefused(gpa: Allocator, host: protocol.types.SshHost, p: []const u8) Result {
    return .{ .output = std.fmt.allocPrint(gpa, "{s}: on {s}, paths are relative to its folder (no drive letter, no leading / or \\, no ..)", .{ p, host.name }) catch "a path outside the host's folder", .failed = true };
}

/// A failed call, in words.
fn ftsFail(j: *Job, c: *const fts_client.Client, err: anyerror, what: []const u8) Result {
    const gpa = j.gpa;
    const host = j.ssh.?.host;
    const why: []const u8 = switch (err) {
        error.Http => if (c.status == 401)
            "the token is refused: check the host's token (the --token of fts.exe)"
        else if (c.status == 403 and std.mem.indexOf(u8, c.message(), "exec") != null)
            "fts.exe runs no commands there: start it with --allow-exec"
        else
            c.message(),
        error.Cancelled => "stopped",
        error.ConnectionRefused, error.ConnectionTimedOut, error.NetworkUnreachable, error.HostUnreachable, error.UnknownHostName => std.fmt.allocPrint(gpa, "fts.exe does not answer at {s}:{d} (is it running? the firewall?)", .{ host.host, host.port }) catch "fts.exe does not answer",
        error.FileTooBig => "too large to read here (4 MB at most): read a part with grep, or download it",
        else => std.fmt.allocPrint(gpa, "{t}", .{err}) catch "failed",
    };
    return .{ .output = std.fmt.allocPrint(gpa, "{s}: {s}", .{ what, why }) catch why, .failed = true };
}

/// A command's outcome as the local tools show it.
fn ftsExecResult(gpa: Allocator, r: fts_client.Client.ExecResult, timeout_s: u32, sink: *Sink) !Result {
    const rendered = try sink.render(gpa);
    var text = rendered.text;
    if (r.timed_out) text = try std.fmt.allocPrint(gpa, "{s}\n[timed out after {d} s: stopped]", .{ text, timeout_s });
    if (r.exit != 0 and !r.timed_out) text = try std.fmt.allocPrint(gpa, "{s}\n[exit code {d}]", .{ text, r.exit });
    if (text.len == 0) text = "(no output)";
    return .{ .output = text, .failed = r.exit != 0 or r.timed_out, .saved = rendered.saved };
}

fn ftsTimeout(j: *Job) u32 {
    return if (j.timeout_s > 0) @intFromFloat(j.timeout_s) else @intFromFloat(5 * 60);
}

/// What runs a script on a Windows host, by its extension (or as asked).
fn ftsInterpreter(gpa: Allocator, asked: []const u8, script: []const u8, host: protocol.types.SshHost) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const a = std.mem.trim(u8, asked, " \t");
    if (a.len > 0) {
        var it = std.mem.tokenizeScalar(u8, a, ' ');
        while (it.next()) |w| try out.append(gpa, w);
        return out.items;
    }
    const ext = std.fs.path.extension(script);
    const eqi = std.ascii.eqlIgnoreCase;
    if (eqi(ext, ".py")) {
        try out.append(gpa, if (host.python.len > 0) host.python else "python");
    } else if (eqi(ext, ".ps1")) {
        try out.appendSlice(gpa, &.{ "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File" });
    } else if (eqi(ext, ".bat") or eqi(ext, ".cmd")) {
        try out.appendSlice(gpa, &.{ "cmd", "/c" });
    } else {
        const i = interpreterOf(script);
        if (i.len > 0) try out.append(gpa, i) else try out.appendSlice(gpa, &.{ "cmd", "/c" });
    }
    return out.items;
}

fn runFts(j: *Job) !Result {
    const gpa = j.gpa;
    const t = j.ssh.?;
    const host = t.host;
    const eq = std.mem.eql;
    var c = try ftsClient(j);
    defer c.deinit();
    const folder = try ftsFolder(gpa, host);

    // the SSH panel's Test: the connection, the token, commands allowed
    if (eq(u8, j.name, "ssh_test")) {
        const r = c.exec(gpa, .{ .shell = "ver", .cwd = folder, .timeout = 30 }, 4096, &j.cancelled) catch |err| return ftsFail(j, &c, err, host.name);
        return .{ .output = std.mem.trim(u8, r.output, " \r\n"), .failed = r.exit != 0 };
    }
    if (eq(u8, j.name, "ssh")) {
        const Args = struct { command: []const u8 = "" };
        const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .output = "the input is not the JSON this tool expects: {\"host\": \"...\", \"command\": \"...\"}", .failed = true };
        if (std.mem.trim(u8, args.command, " \t\r\n").len == 0) return .{ .output = "no command", .failed = true };
        const tmo = ftsTimeout(j);
        const sink = try Sink.create(gpa, j.io, j.output_dir);
        defer sink.deinit();
        const r = c.exec(gpa, .{ .shell = args.command, .cwd = folder, .timeout = tmo, .output = sink.output() }, max_output, &j.cancelled) catch |err| return ftsFail(j, &c, err, host.name);
        return ftsExecResult(gpa, r, tmo, sink);
    }
    if (eq(u8, j.name, "python")) return ftsPython(j, &c, folder);
    if (eq(u8, j.name, "ssh_run_script")) return ftsRunScript(j, &c, folder);
    if (eq(u8, j.name, "ssh_upload") or eq(u8, j.name, "ssh_download")) return ftsTransfer(j, &c);
    if (isFileTool(j.name)) return ftsFileTool(j, &c);
    return .{ .output = "this tool does not run on an fts host", .failed = true };
}

// python on an fts host: the kernel above (kernel_source), kept running by
// fts.exe between calls (its /proc routes), so the variables stay, as on an
// ssh host. One per chat, session name, host and Python; closed after an
// hour unused (fts.exe itself kills it a little later, should the server
// be gone), with reset, or when its chat is removed. Stop sends "!INT" (the
// cell stops, the variables stay); a cell that does not stop within 10 s
// (blocked in a system call) gets its interpreter killed.

const FtsKernel = struct {
    arena: std.heap.ArenaAllocator,
    key: []const u8,
    /// Where it runs, to close it from elsewhere.
    base: []const u8,
    token: []const u8,
    id: []const u8,
    tag: [16]u8,
    busy: bool = true,
    /// Gone on the host (it ended, or was killed).
    dead: bool = false,
    /// To be closed once its call is over.
    drop: bool = false,
    last_used: i64 = 0,

    fn destroy(k: *FtsKernel) void {
        k.arena.deinit();
        heap.gpa.destroy(k);
    }
};

const FtsPool = struct {
    lock: Io.Mutex = .init,
    list: std.ArrayList(*FtsKernel) = .empty,
};
var fts_pool: FtsPool = .{};

/// Kills it on its host (unless it is gone already), then frees it.
fn ftsKernelClose(io: Io, k: *FtsKernel) void {
    defer k.destroy();
    if (k.dead) return;
    var c = fts_client.Client.init(heap.gpa, io, k.base, k.token) catch return;
    defer c.deinit();
    c.procKill(k.id) catch {};
}

/// The same, on a thread of its own (a host that does not answer must not
/// hold up the worker).
fn ftsKernelCloseLater(io: Io, k: *FtsKernel) void {
    if (k.dead) return k.destroy();
    const t = std.Thread.spawn(.{}, ftsKernelClose, .{ io, k }) catch return ftsKernelClose(io, k);
    t.detach();
}

/// Which host, folder and login a kernel is on (a changed host gets new ones).
fn ftsKey(gpa: Allocator, t: SshTarget, folder: []const u8) ![]const u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(t.secret, &d, .{});
    return std.fmt.allocPrint(gpa, "fts|{s}|{s}|{d}|{s}|{x}", .{ t.host.name, t.host.host, t.host.port, folder, d[0..8] });
}

fn ftsPython(j: *Job, c: *fts_client.Client, folder: []const u8) !Result {
    const gpa = j.gpa;
    const io = j.io;
    const t = j.ssh.?;
    const Args = struct { code: []const u8 = "", session: []const u8 = "main", reset: bool = false, interpreter: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"code\": \"...\"}", .failed = true };
    const interp = std.mem.trim(u8, if (args.interpreter.len > 0) args.interpreter else if (t.host.python.len > 0) t.host.python else "python", " \t");
    if (interp.len == 0 or !plainCommand(interp)) return .{ .output = "the interpreter: a program (and its options) only", .failed = true };
    const key = try std.fmt.allocPrint(gpa, "{s}|{s}|{s}|{s}", .{ j.scope, args.session, try ftsKey(gpa, t, folder), interp });
    if (args.reset) closeFtsKernel(io, key);
    if (std.mem.trim(u8, args.code, " \t\r\n").len == 0) return .{ .output = if (args.reset) "The interpreter was reset: a new one starts with the next code." else "no code", .failed = !args.reset };

    var fresh = false;
    const k = switch (try acquireFtsKernel(j, c, key, interp, folder, &fresh)) {
        .ok => |x| x,
        .fail => |why| return .{ .output = why, .failed = true },
    };
    {
        j.lock.lockUncancelable(io);
        defer j.lock.unlock(io);
        j.fts_kernel = k;
    }
    // (a Stop that came before: it found no kernel to interrupt)
    if (j.cancelled.load(.acquire)) {
        j.lock.lockUncancelable(io);
        j.fts_kernel = null;
        j.lock.unlock(io);
        releaseFtsKernel(io, k);
        return .{ .output = "stopped", .failed = true };
    }
    defer {
        j.lock.lockUncancelable(io);
        j.fts_kernel = null;
        j.lock.unlock(io);
        releaseFtsKernel(io, k);
    }
    const until = try std.fmt.allocPrint(gpa, "{s}E ", .{&k.tag});
    const sink = try Sink.create(gpa, io, j.output_dir);
    defer sink.deinit();
    const r = c.procIo(gpa, k.id, try std.fmt.allocPrint(gpa, "{s}\n", .{try base64(gpa, args.code)}), until, max_output, sink.output()) catch |err| {
        k.drop = true;
        if (err == error.Http and c.status == 404) k.dead = true;
        const why = ftsFail(j, c, err, t.host.name).output;
        return .{ .output = try std.fmt.allocPrint(gpa, "the interpreter was lost ({s}): the next call starts a new one, without the variables", .{why}), .failed = true };
    };
    const rendered = try sink.render(gpa);
    var text = rendered.text;
    if (fresh) text = try std.fmt.allocPrint(gpa, "[a new interpreter: {s} on {s}]\n{s}", .{ interp, t.host.name, text });
    const line = r.until orelse {
        // it ended: killed by Stop, or the code ended it (exit(), a crash)
        k.dead = true;
        k.drop = true;
        const why = if (j.cancelled.load(.acquire))
            "stopped: the interpreter did not answer and was closed (its variables are gone)"
        else
            try std.fmt.allocPrint(gpa, "[the interpreter ended (exit code {d}): the next call starts a new one, without the variables]", .{r.exit orelse -1});
        return .{ .output = if (text.len == 0) why else try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ text, why }), .failed = true, .saved = rendered.saved };
    };
    const status = std.fmt.parseInt(u32, std.mem.trim(u8, line[@min(line.len, until.len)..], " \r\n"), 10) catch 1;
    return .{ .output = if (text.len == 0) "(no output)" else text, .failed = status != 0, .saved = rendered.saved };
}

/// The kernel of `key` (it waits while a cell of it runs), or a new one.
fn acquireFtsKernel(j: *Job, c: *fts_client.Client, key: []const u8, interp: []const u8, folder: []const u8, fresh: *bool) !Acquired2(FtsKernel) {
    const io = j.io;
    while (true) {
        var busy = false;
        {
            fts_pool.lock.lockUncancelable(io);
            defer fts_pool.lock.unlock(io);
            for (fts_pool.list.items) |k| {
                if (!std.mem.eql(u8, k.key, key) or k.drop) continue;
                if (k.busy) {
                    busy = true;
                    break;
                }
                k.busy = true;
                return .{ .ok = k };
            }
        }
        if (!busy) break;
        if (j.cancelled.load(.acquire)) return .{ .fail = "stopped" };
        io.sleep(.fromMilliseconds(50), .awake) catch return .{ .fail = "stopped" };
    }
    const gpa = j.gpa;
    const t = j.ssh.?;
    const k = try heap.gpa.create(FtsKernel);
    k.* = .{ .arena = .init(heap.gpa), .key = "", .base = "", .token = "", .id = "", .tag = undefined };
    var raw: [8]u8 = undefined;
    io.random(&raw);
    _ = std.fmt.bufPrint(&k.tag, "{x}", .{&raw}) catch unreachable;
    var argv: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, interp, " \t");
    while (words.next()) |w| try argv.append(gpa, w);
    try argv.appendSlice(gpa, &.{ "-u", "-c", kernel_source, &k.tag });
    const idle_s: u32 = @intCast(@divTrunc(kernel_idle_ms, 1000) + 300);
    const id = c.procStart(gpa, argv.items, folder, &.{.{ "PYTHONIOENCODING", "utf-8" }}, idle_s) catch |err| {
        k.destroy();
        return .{ .fail = ftsFail(j, c, err, try std.fmt.allocPrint(gpa, "{s} on {s}", .{ interp, t.host.name })).output };
    };
    const a = k.arena.allocator();
    k.id = try a.dupe(u8, id);
    k.key = try a.dupe(u8, key);
    k.base = try a.dupe(u8, c.base);
    k.token = try a.dupe(u8, t.secret);
    // its hello: its process id, then the end line
    const until = try std.fmt.allocPrint(gpa, "{s}E ", .{&k.tag});
    const hello = c.procIo(gpa, k.id, "", until, 64 * 1024, null) catch |err| {
        const why = ftsFail(j, c, err, t.host.name).output;
        ftsKernelClose(io, k);
        return .{ .fail = why };
    };
    if (hello.until == null) {
        k.dead = true;
        k.destroy();
        const out = std.mem.trim(u8, hello.output, " \r\n");
        return .{ .fail = if (out.len > 0) out else try std.fmt.allocPrint(gpa, "{s} did not start on {s} (is it there?)", .{ interp, t.host.name }) };
    }
    fresh.* = true;
    fts_pool.lock.lockUncancelable(io);
    defer fts_pool.lock.unlock(io);
    try fts_pool.list.append(heap.gpa, k);
    return .{ .ok = k };
}

fn Acquired2(comptime T: type) type {
    return union(enum) { ok: *T, fail: []const u8 };
}

fn releaseFtsKernel(io: Io, k: *FtsKernel) void {
    var gone = false;
    {
        fts_pool.lock.lockUncancelable(io);
        defer fts_pool.lock.unlock(io);
        k.busy = false;
        k.last_used = nowMs(io);
        if (k.drop) {
            gone = true;
            for (fts_pool.list.items, 0..) |x, i| if (x == k) {
                _ = fts_pool.list.swapRemove(i);
                break;
            };
        }
    }
    if (gone) ftsKernelCloseLater(io, k);
}

/// reset: the kernel of `key` closed (on its host too).
fn closeFtsKernel(io: Io, key: []const u8) void {
    var found: ?*FtsKernel = null;
    {
        fts_pool.lock.lockUncancelable(io);
        defer fts_pool.lock.unlock(io);
        for (fts_pool.list.items, 0..) |k, i| {
            if (!std.mem.eql(u8, k.key, key) or k.busy) continue;
            found = k;
            _ = fts_pool.list.swapRemove(i);
            break;
        }
    }
    if (found) |k| ftsKernelClose(io, k);
}

/// Closes kernels: those of `scope` (null: all) or, with `idle_only`, those
/// unused for an hour. A busy one is closed when its cell ends.
fn sweepFtsKernels(io: Io, scope: ?[]const u8, idle_only: bool, wait: bool) void {
    var gone: std.ArrayList(*FtsKernel) = .empty;
    defer gone.deinit(heap.gpa);
    {
        fts_pool.lock.lockUncancelable(io);
        defer fts_pool.lock.unlock(io);
        const now = nowMs(io);
        var i: usize = 0;
        while (i < fts_pool.list.items.len) {
            const k = fts_pool.list.items[i];
            const mine = if (scope) |s| std.mem.startsWith(u8, k.key, s) and k.key.len > s.len and k.key[s.len] == '|' else true;
            const take = mine and (!idle_only or k.drop or now - k.last_used > kernel_idle_ms);
            if (!take) {
                i += 1;
                continue;
            }
            if (k.busy) {
                k.drop = true;
                i += 1;
                continue;
            }
            gone.append(heap.gpa, k) catch break;
            _ = fts_pool.list.swapRemove(i);
        }
    }
    for (gone.items) |k| if (wait) ftsKernelClose(io, k) else ftsKernelCloseLater(io, k);
}

/// Stop of a cell on an fts host: "!INT" (KeyboardInterrupt in the cell);
/// its interpreter killed when the cell has not ended 10 s later.
fn stopFtsKernel(j: *Job) void {
    const io = j.io;
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var base: []const u8 = "";
    var token: []const u8 = "";
    var id: []const u8 = "";
    {
        j.lock.lockUncancelable(io);
        defer j.lock.unlock(io);
        const k = j.fts_kernel orelse return;
        base = a.dupe(u8, k.base) catch return;
        token = a.dupe(u8, k.token) catch return;
        id = a.dupe(u8, k.id) catch return;
    }
    var c = fts_client.Client.init(heap.gpa, io, base, token) catch return;
    defer c.deinit();
    c.procWrite(id, "!INT\n") catch {};
    for (0..200) |_| {
        if (j.isDone()) return;
        io.sleep(.fromMilliseconds(50), .awake) catch break;
        j.lock.lockUncancelable(io);
        const gone = j.fts_kernel == null;
        j.lock.unlock(io);
        if (gone) return;
    }
    c.procKill(id) catch {};
}

/// How many fts kernels are kept (tests).
pub fn ftsKernelCount(io: Io) usize {
    fts_pool.lock.lockUncancelable(io);
    defer fts_pool.lock.unlock(io);
    return fts_pool.list.items.len;
}

fn ftsRunScript(j: *Job, c: *fts_client.Client, folder: []const u8) !Result {
    const gpa = j.gpa;
    const host = j.ssh.?.host;
    const Args = struct { script: []const u8 = "", args: []const []const u8 = &.{}, interpreter: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"host\", \"script\", \"args\": [...]}", .failed = true };
    if (j.root.len == 0) return .{ .output = "this workspace has no folder: the script comes from it", .failed = true };
    const rel = safePath(std.mem.trim(u8, args.script, " \t\r\n")) orelse return refusedPath(gpa, args.script);
    const local = try std.fs.path.join(gpa, &.{ j.root, rel });
    const content = Io.Dir.cwd().readFileAlloc(j.io, local, gpa, .limited(8 << 20)) catch |err|
        return .{ .output = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}", .{ rel, err }), .failed = true };
    // to a folder of its own there, run, then removed
    var raw: [6]u8 = undefined;
    j.io.random(&raw);
    const tag = try std.fmt.allocPrint(gpa, "{x}", .{&raw});
    const name = std.fs.path.basename(rel);
    const run_dir = if (folder.len == 0) try std.fmt.allocPrint(gpa, ".agent-run/{s}", .{tag}) else try std.fmt.allocPrint(gpa, "{s}/.agent-run/{s}", .{ folder, tag });
    _ = c.writeFile(gpa, try std.fmt.allocPrint(gpa, "{s}/{s}", .{ run_dir, name }), content, .any) catch |err| return ftsFail(j, c, err, "the script did not reach the host");
    defer {
        c.delete(run_dir, true) catch {};
        // (.agent-run too, once empty: another script may still be in it)
        c.delete(std.fs.path.dirnamePosix(run_dir) orelse run_dir, false) catch {};
    }
    var argv: std.ArrayList([]const u8) = .empty;
    const interp = try ftsInterpreter(gpa, args.interpreter, name, host);
    try argv.appendSlice(gpa, interp);
    // '/' for every interpreter (Windows takes it too), but cmd.exe's
    const by_cmd = interp.len > 0 and std.ascii.eqlIgnoreCase(interp[0], "cmd");
    const sep: []const u8 = if (by_cmd) "\\" else "/";
    try argv.append(gpa, try std.fmt.allocPrint(gpa, ".agent-run{s}{s}{s}{s}", .{ sep, tag, sep, name }));
    try argv.appendSlice(gpa, args.args);
    const tmo = ftsTimeout(j);
    const sink = try Sink.create(gpa, j.io, j.output_dir);
    defer sink.deinit();
    const r = c.exec(gpa, .{ .argv = argv.items, .cwd = folder, .timeout = tmo, .output = sink.output() }, max_output, &j.cancelled) catch |err| return ftsFail(j, c, err, host.name);
    return ftsExecResult(gpa, r, tmo, sink);
}

fn ftsFileTool(j: *Job, c: *fts_client.Client) !Result {
    const gpa = j.gpa;
    const host = j.ssh.?.host;
    const eq = std.mem.eql;
    const Args = struct { path: []const u8 = ".", lines: ?[]const u8 = null, pattern: []const u8 = "", old_string: []const u8 = "", new_string: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects", .failed = true };
    const path = (try ftsPath(gpa, host, args.path)) orelse return ftsRefused(gpa, host, args.path);
    const shown = std.mem.trim(u8, args.path, " \t\r\n");
    const where = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ host.name, if (shown.len == 0) "." else shown });

    if (eq(u8, j.name, "read_file")) {
        const r = c.readFile(gpa, path, read_limit) catch |err| return ftsFail(j, c, err, where);
        return fileContents(gpa, where, r.data, args.lines);
    }
    if (eq(u8, j.name, "list_dir")) {
        const entries = c.list(gpa, path, false) catch |err| return ftsFail(j, c, err, where);
        var names: std.ArrayList([]const u8) = .empty;
        for (entries) |e| {
            try names.append(gpa, if (e.is_dir) try std.fmt.allocPrint(gpa, "{s}/", .{e.path}) else e.path);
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
    if (eq(u8, j.name, "grep")) {
        if (args.pattern.len == 0) return .{ .output = "no pattern", .failed = true };
        const found = c.grep(gpa, path, args.pattern, 101) catch |err| return ftsFail(j, c, err, where);
        var out: std.ArrayList(u8) = .empty;
        const prefix = if (shown.len == 0 or eq(u8, shown, ".")) "" else try std.fmt.allocPrint(gpa, "{s}/", .{std.mem.trimEnd(u8, shown, "/\\")});
        for (found, 0..) |m, k| {
            if (k == 100) {
                try out.appendSlice(gpa, "... (first 100 matches)\n");
                break;
            }
            const text = std.mem.trim(u8, m.text, " \t\r");
            try out.print(gpa, "{s}{s}:{d}: {s}\n", .{ prefix, m.path, m.line, text[0..@min(text.len, 200)] });
        }
        return .{ .output = capped(gpa, if (out.items.len == 0) "no match" else out.items) };
    }
    if (eq(u8, j.name, "glob")) {
        const pattern = std.mem.trim(u8, args.pattern, " ");
        if (pattern.len == 0) return .{ .output = "no pattern", .failed = true };
        const entries = c.list(gpa, path, true) catch |err| return ftsFail(j, c, err, where);
        var patterns: std.ArrayList([]const u8) = .empty;
        try expandBraces(gpa, pattern, &patterns);
        const prefix = if (shown.len == 0 or eq(u8, shown, ".")) "" else try std.fmt.allocPrint(gpa, "{s}/", .{std.mem.trimEnd(u8, shown, "/\\")});
        var found: std.ArrayList([]const u8) = .empty;
        var more = false;
        for (entries) |e| {
            if (e.is_dir) continue;
            for (patterns.items) |p| {
                const subject = if (std.mem.indexOfScalar(u8, p, '/') == null) std.fs.path.basenamePosix(e.path) else e.path;
                if (!globMatch(p, subject)) continue;
                if (found.items.len >= max_glob) more = true else try found.append(gpa, try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, e.path }));
                break;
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
    if (eq(u8, j.name, "write_file")) {
        const wa = std.json.parseFromSliceLeaky(WriteArgs, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .output = "the input is not the JSON this tool expects", .failed = true };
        if (wa.path.len == 0) return .{ .output = "no path", .failed = true };
        const content = wa.content orelse return .{ .output = "no content", .failed = true };
        const was: ?[]const u8 = blk: {
            const r = c.readFile(gpa, path, 8 << 20) catch |err| {
                if (err == error.Http and c.status == 404) break :blk null;
                return ftsFail(j, c, err, where);
            };
            break :blk r.data;
        };
        if (was) |o| if (try writeRefusal(gpa, where, o, content)) |no| return no;
        const diff = try wholeDiff(gpa, was orelse "", content);
        if (j.dry) return .{ .output = "", .diff = diff };
        // only over what was read (not over a change made meanwhile)
        _ = c.writeFile(gpa, path, content, if (was) |o| .{ .content = o } else .absent) catch |err| {
            if (err == error.Http and c.status == 412) return .{ .output = try std.fmt.allocPrint(gpa, "{s} changed while it was being written: read it again. Nothing changed.", .{where}), .failed = true };
            return ftsFail(j, c, err, where);
        };
        return .{ .output = try writeSummary(gpa, where, was, content), .diff = diff };
    }
    if (eq(u8, j.name, "edit_file")) {
        const edit_args = std.json.parseFromSliceLeaky(EditArgs, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return .{ .output = "the input is not the JSON this tool expects", .failed = true };
        const edits = switch (try editPlan(gpa, edit_args)) {
            .refused => |why| return .{ .output = why, .failed = true },
            .create => |content| {
                const diff = try wholeDiff(gpa, "", content);
                if (j.dry) return .{ .output = "", .diff = diff };
                _ = c.writeFile(gpa, path, content, .absent) catch |err| {
                    if (err == error.Http and c.status == 412) return .{ .output = try std.fmt.allocPrint(gpa, "{s} exists: give the text to replace, or use write_file to replace all of it", .{where}), .failed = true };
                    return ftsFail(j, c, err, where);
                };
                return .{ .output = try std.fmt.allocPrint(gpa, "created {s} ({d} bytes)", .{ where, content.len }), .diff = diff };
            },
            .change => |x| x,
        };
        const r = c.readFile(gpa, path, 8 << 20) catch |err| return ftsFail(j, c, err, where);
        const u = switch (try applyEdits(gpa, r.data, edits, where)) {
            .refused => |x| return x,
            .updated => |x| x,
        };
        if (j.dry) return .{ .output = u.summary, .diff = u.diff };
        // only over what was read (not over a change made meanwhile)
        _ = c.writeFile(gpa, path, u.text, .{ .content = r.data }) catch |err| {
            if (err == error.Http and c.status == 412) return .{ .output = try std.fmt.allocPrint(gpa, "{s} changed while it was edited: read it again", .{where}), .failed = true };
            return ftsFail(j, c, err, where);
        };
        return .{ .output = u.summary, .diff = u.diff };
    }
    return .{ .output = "unknown tool", .failed = true };
}

/// ssh_upload, ssh_download with an fts host: files and folders between the
/// workspace and the host's folder (a "*" in the remote name: those files).
fn ftsTransfer(j: *Job, c: *fts_client.Client) !Result {
    const gpa = j.gpa;
    const io = j.io;
    const host = j.ssh.?.host;
    const upload = std.mem.eql(u8, j.name, "ssh_upload");
    const Args = struct { local_path: []const u8 = "", remote_path: []const u8 = "", verify: bool = true };
    const args = std.json.parseFromSliceLeaky(Args, gpa, j.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .output = "the input is not the JSON this tool expects: {\"host\", \"local_path\", \"remote_path\"}", .failed = true };
    if (j.root.len == 0) return .{ .output = "this workspace has no folder: file transfers go to and from it", .failed = true };
    const local_rel = std.mem.trim(u8, args.local_path, " \t\r\n");
    const remote_shown = std.mem.trim(u8, args.remote_path, " \t\r\n");
    if (local_rel.len == 0 or remote_shown.len == 0) return .{ .output = "local_path and remote_path, please", .failed = true };
    const rel = safePath(local_rel) orelse return refusedPath(gpa, local_rel);
    const remote = (try ftsPath(gpa, host, remote_shown)) orelse return ftsRefused(gpa, host, remote_shown);
    const local = try std.fs.path.join(gpa, &.{ j.root, rel });
    const cwd = Io.Dir.cwd();
    const into_dir = std.mem.endsWith(u8, local_rel, "/") or std.mem.endsWith(u8, local_rel, "\\") or
        if (cwd.statFile(io, local, .{})) |st| st.kind == .directory else |_| false;
    var prog: fts_client.Progress = .{ .also = &j.cancelled };
    var files: usize = 0;
    var bytes: u64 = 0;
    var note: []const u8 = "";

    if (upload) {
        const st = cwd.statFile(io, local, .{}) catch |err| return .{ .output = try std.fmt.allocPrint(gpa, "{s}: {t}", .{ rel, err }), .failed = true };
        if (st.kind == .directory) {
            // the folder, as it is, under the remote path
            var stack: std.ArrayList([2][]const u8) = .empty;
            try stack.append(gpa, .{ local, remote });
            while (stack.pop()) |item| {
                var d = cwd.openDir(io, item[0], .{ .iterate = true }) catch continue;
                defer d.close(io);
                var it = d.iterate();
                while (try it.next(io)) |e| {
                    const lp = try std.fs.path.join(gpa, &.{ item[0], e.name });
                    const rp = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ item[1], e.name });
                    if (e.kind == .directory) {
                        try stack.append(gpa, .{ lp, rp });
                        continue;
                    }
                    c.upload(lp, rp, &prog) catch |err| return ftsFail(j, c, err, rp);
                    files += 1;
                    bytes += prog.total.load(.monotonic);
                }
            }
        } else {
            const dest = if (std.mem.endsWith(u8, remote_shown, "/") or std.mem.endsWith(u8, remote_shown, "\\")) try std.fmt.allocPrint(gpa, "{s}/{s}", .{ remote, std.fs.path.basename(local) }) else remote;
            c.upload(local, dest, &prog) catch |err| return ftsFail(j, c, err, remote_shown);
            files = 1;
            bytes = st.size;
            if (args.verify) note = try ftsVerify(j, c, local, dest);
        }
        const what = if (files == 1) try std.fmt.allocPrint(gpa, "{f}", .{fmtBytes(bytes)}) else try std.fmt.allocPrint(gpa, "{d} files, {f}", .{ files, fmtBytes(bytes) });
        return .{ .output = try std.fmt.allocPrint(gpa, "Uploaded {s} ({s}) to {s}:{s}{s}", .{ rel, what, host.name, remote_shown, note }), .failed = std.mem.startsWith(u8, note, "\nMISMATCH") };
    }

    // a pattern in the remote name: the files of that folder that match it
    const base_name = std.fs.path.basenamePosix(remote);
    if (std.mem.indexOfAny(u8, base_name, "*?") != null) {
        const dir = std.fs.path.dirnamePosix(remote) orelse "";
        const entries = c.list(gpa, dir, false) catch |err| return ftsFail(j, c, err, remote_shown);
        cwd.createDirPath(io, local) catch {};
        for (entries) |e| {
            if (e.is_dir or !globMatch(base_name, e.path)) continue;
            const rp = if (dir.len == 0) e.path else try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, e.path });
            c.download(rp, try std.fs.path.join(gpa, &.{ local, e.path }), &prog) catch |err| return ftsFail(j, c, err, rp);
            files += 1;
            bytes += e.size;
        }
        if (files == 0) return .{ .output = try std.fmt.allocPrint(gpa, "no file matches {s}:{s}", .{ host.name, remote_shown }), .failed = true };
    } else if (c.list(gpa, remote, true)) |entries| {
        // a folder: every file under it, into <local>/<its name> (or <local>)
        const into = if (into_dir) try std.fs.path.join(gpa, &.{ local, base_name }) else local;
        for (entries) |e| {
            if (e.is_dir) continue;
            const lp = try std.fs.path.join(gpa, &.{ into, e.path });
            c.download(try std.fmt.allocPrint(gpa, "{s}/{s}", .{ remote, e.path }), lp, &prog) catch |err| return ftsFail(j, c, err, e.path);
            files += 1;
            bytes += e.size;
        }
        cwd.createDirPath(io, into) catch {};
    } else |_| {
        // a file
        const dest = if (into_dir) try std.fs.path.join(gpa, &.{ local, base_name }) else local;
        c.download(remote, dest, &prog) catch |err| return ftsFail(j, c, err, remote_shown);
        files = 1;
        bytes = prog.total.load(.monotonic);
        if (args.verify) note = try ftsVerify(j, c, dest, remote);
    }
    const what = if (files == 1) try std.fmt.allocPrint(gpa, "{f}", .{fmtBytes(bytes)}) else try std.fmt.allocPrint(gpa, "{d} files, {f}", .{ files, fmtBytes(bytes) });
    return .{ .output = try std.fmt.allocPrint(gpa, "Downloaded {s}:{s} to {s} ({s}){s}", .{ host.name, remote_shown, rel, what, note }), .failed = std.mem.startsWith(u8, note, "\nMISMATCH") };
}

/// The SHA-256 of a file here and of its copy there.
fn ftsVerify(j: *Job, c: *fts_client.Client, local: []const u8, remote: []const u8) ![]const u8 {
    const gpa = j.gpa;
    const there = c.hash(gpa, remote) catch return "\nNot verified (the host gave no checksum).";
    const data = Io.Dir.cwd().readFileAlloc(j.io, local, gpa, .limited(1 << 30)) catch return "\nNot verified (too large to read here).";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const here = std.fmt.bytesToHex(digest, .lower);
    if (!std.ascii.eqlIgnoreCase(&here, there)) return try std.fmt.allocPrint(gpa, "\nMISMATCH: SHA-256 {s} here, {s} there", .{ &here, there });
    return try std.fmt.allocPrint(gpa, "\nVerified: SHA-256 {s} on both sides.", .{here[0..16]});
}

fn pyOnHost(gpa: Allocator, root: []const u8, target: SshTarget, scope: []const u8, input: []const u8) !Result {
    const j = try Job.startPython(std.testing.allocator, std.testing.io, root, target, scope, input);
    j.future.await(std.testing.io);
    const r: Result = .{ .output = try gpa.dupe(u8, j.result.output), .failed = j.result.failed };
    j.finish();
    return r;
}

fn runOnHost(gpa: Allocator, root: []const u8, name: []const u8, target: SshTarget, input: []const u8) !Result {
    const j = try Job.startRemote(std.testing.allocator, std.testing.io, name, root, target, input);
    j.future.await(std.testing.io);
    const images = try gpa.alloc(protocol.types.Image, j.result.images.len);
    for (images, j.result.images) |*d, s| d.* = .{ .mime = try gpa.dupe(u8, s.mime), .data = try gpa.dupe(u8, s.data) };
    const r: Result = .{ .output = try gpa.dupe(u8, j.result.output), .failed = j.result.failed, .images = images, .diff = try gpa.dupe(u8, j.result.diff) };
    j.finish();
    return r;
}

test "an fts host: commands, Python, scripts, the file tools, transfers, through fts.exe" {
    var arena: std.heap.ArenaAllocator = .init(heap.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const fts = @import("fts");
    const windows = builtin.os.tag == .windows;
    // the host's side: a folder fts serves, commands allowed
    var host_dir = std.testing.tmpDir(.{ .iterate = true });
    defer host_dir.cleanup();
    try host_dir.dir.createDirPath(io, "work/logs");
    try host_dir.dir.writeFile(io, .{ .sub_path = "work/notes.txt", .data = "alpha\nbeta needle\ngamma\n" });
    try host_dir.dir.writeFile(io, .{ .sub_path = "work/logs/a.log", .data = "log a" });
    try host_dir.dir.writeFile(io, .{ .sub_path = "work/logs/b.log", .data = "log b" });
    var environ = try std.testing.environ.createMap(a);
    var server: fts.Server = .{
        .io = io,
        .gpa = heap.gpa,
        .config = .{ .token = "host-token", .allow_exec = true },
        .root = host_dir.dir,
        .environ = &environ,
        .last_activity = .init(0),
    };
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var accept = try io.concurrent(fts.acceptLoop, .{ &server, &listener });
    defer accept.cancel(io);
    // the workspace's side
    var ws_dir = std.testing.tmpDir(.{ .iterate = true });
    defer ws_dir.cleanup();
    const ws = try ws_dir.dir.realPathFileAlloc(io, ".", a);
    try ws_dir.dir.createDirPath(io, "up/sub");
    try ws_dir.dir.writeFile(io, .{ .sub_path = "up/one.txt", .data = "one" });
    try ws_dir.dir.writeFile(io, .{ .sub_path = "up/sub/two.txt", .data = "two" });
    try ws_dir.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello host" });
    if (windows)
        try ws_dir.dir.writeFile(io, .{ .sub_path = "job.bat", .data = "@echo script says %1\r\n" })
    else
        try ws_dir.dir.writeFile(io, .{ .sub_path = "job.sh", .data = "echo script says $1\n" });

    const target: SshTarget = .{ .host = .{
        .name = "win1",
        .kind = .fts,
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
        .user = "",
        .auth = .password,
        .folder = "work",
        .python = if (windows) "python" else "python3",
    }, .secret = "host-token" };

    // commands: in the host's folder, the exit code shown
    const ls = try runOnHost(a, ws, "ssh", target, if (windows) "{\"command\": \"dir /b\"}" else "{\"command\": \"ls\"}");
    try std.testing.expect(!ls.failed);
    try std.testing.expect(std.mem.indexOf(u8, ls.output, "notes.txt") != null);
    const bad = try runOnHost(a, ws, "ssh", target, if (windows) "{\"command\": \"echo before & exit /b 3\"}" else "{\"command\": \"echo before; exit 3\"}");
    try std.testing.expect(bad.failed);
    try std.testing.expect(std.mem.indexOf(u8, bad.output, "[exit code 3]") != null);
    // an image on the host: its bytes reach the model intact
    {
        const dec = std.base64.standard.Decoder;
        const raw = try a.alloc(u8, try dec.calcSizeForSlice(test_png_b64));
        try dec.decode(raw, test_png_b64);
        try host_dir.dir.writeFile(io, .{ .sub_path = "work/shot.png", .data = raw });
        const shot = try runOnHost(a, ws, "read_file", target, "{\"path\": \"shot.png\"}");
        try std.testing.expect(!shot.failed);
        try std.testing.expectEqualStrings(test_png_b64, shot.images[0].data);
    }
    // a long output: its start and end, the whole here, read and searched
    {
        var outs = std.testing.tmpDir(.{});
        defer outs.cleanup();
        setOutputDir(try outs.dir.realPathFileAlloc(io, ".", a));
        defer setOutputDir("");
        const long_cmd = if (windows)
            "{\"command\": \"(for /L %i in (1,1,6000) do @echo row %i of the long output) & echo the reason & exit /b 3\"}"
        else
            "{\"command\": \"i=1; while [ $i -le 6000 ]; do echo row $i of the long output; i=$((i+1)); done; echo the reason; exit 3\"}";
        const lj = try Job.startRemote(std.testing.allocator, io, "ssh", ws, target, long_cmd);
        lj.future.await(io);
        const ls_saved = lj.result.saved.?;
        try std.testing.expect(lj.result.failed);
        const shown = adoptSaved(a, io, 77, ls_saved, try a.dupe(u8, lj.result.output));
        lj.result.saved = null;
        lj.finish();
        try std.testing.expect(std.mem.indexOf(u8, shown, "row 1 of the long output") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "the reason") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "[exit code 3]") != null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "row 3000 of") == null);
        const id_at = std.mem.indexOf(u8, shown, "kept as output \"").?;
        const id_rest = shown[id_at + "kept as output \"".len..];
        const id = id_rest[0..std.mem.indexOfScalar(u8, id_rest, '"').?];
        const found = try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\", \"pattern\": \"row 3000 of\"}}", .{id}));
        try std.testing.expect(std.mem.indexOf(u8, found.output, "row 3000 of the long output") != null);
    }
    // a script of the workspace, run there (and removed)
    const script = try runOnHost(a, ws, "ssh_run_script", target, if (windows) "{\"script\": \"job.bat\", \"args\": [\"hi\"]}" else "{\"script\": \"job.sh\", \"args\": [\"hi\"]}");
    try std.testing.expect(!script.failed);
    try std.testing.expect(std.mem.indexOf(u8, script.output, "script says hi") != null);
    try std.testing.expectError(error.FileNotFound, host_dir.dir.statFile(io, "work/.agent-run", .{}));
    // Python: kept by fts.exe between calls, one per chat and session
    const py = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"x = 6\\nx * 7\"}");
    try std.testing.expect(!py.failed);
    try std.testing.expect(std.mem.indexOf(u8, py.output, "42") != null);
    try std.testing.expect(std.mem.indexOf(u8, py.output, "[a new interpreter: ") != null);
    const kept = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"import os\\nx + 1, os.path.basename(os.getcwd())\"}");
    try std.testing.expect(std.mem.indexOf(u8, kept.output, "(7, 'work')") != null);
    try std.testing.expect(std.mem.indexOf(u8, kept.output, "new interpreter") == null);
    // another chat, another session: their own
    const other = try pyOnHost(a, ws, target, "chat42", "{\"code\": \"'x' in globals()\"}");
    try std.testing.expect(std.mem.indexOf(u8, other.output, "False") != null);
    const sess = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"'x' in globals()\", \"session\": \"b\"}");
    try std.testing.expect(std.mem.indexOf(u8, sess.output, "False") != null);
    try std.testing.expectEqual(@as(usize, 3), ftsKernelCount(io));
    // a long output of a cell: its start and end, the whole here
    {
        var outs = std.testing.tmpDir(.{});
        defer outs.cleanup();
        setOutputDir(try outs.dir.realPathFileAlloc(io, ".", a));
        defer setOutputDir("");
        const pj = try Job.startPython(std.testing.allocator, io, ws, target, "chat41", "{\"code\": \"for i in range(6000): print('cell row', i)\\nprint('cell end')\"}");
        pj.future.await(io);
        try std.testing.expect(pj.result.saved != null);
        try std.testing.expect(std.mem.indexOf(u8, pj.result.output, "cell row 0") != null);
        try std.testing.expect(std.mem.indexOf(u8, pj.result.output, "cell end") != null);
        try std.testing.expect(std.mem.indexOf(u8, pj.result.output, "bytes not shown") != null);
        pj.finish();
    }
    // an error: the traceback of the cell, the variables stay
    const err = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"1/0\"}");
    try std.testing.expect(err.failed);
    try std.testing.expect(std.mem.indexOf(u8, err.output, "ZeroDivisionError") != null);
    // Stop: the cell is interrupted, the variables stay
    {
        const j = try Job.startPython(std.testing.allocator, io, ws, target, "chat41", "{\"code\": \"y = 1\\nwhile True: y += 1\"}");
        io.sleep(.fromMilliseconds(800), .awake) catch {};
        j.cancel();
        j.future.await(io);
        try std.testing.expect(j.result.failed);
        try std.testing.expect(std.mem.indexOf(u8, j.result.output, "KeyboardInterrupt") != null);
        j.finish();
        const after = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"x, y > 1\"}");
        try std.testing.expect(std.mem.indexOf(u8, after.output, "(6, True)") != null);
    }
    // Stop of a cell blocked in a system call: its interpreter is closed
    // within the 10 s grace (or interrupted, where the sleep wakes)
    {
        const j = try Job.startPython(std.testing.allocator, io, ws, target, "chat41", "{\"code\": \"import time\\ntime.sleep(120)\"}");
        io.sleep(.fromMilliseconds(800), .awake) catch {};
        const t0 = Io.Clock.awake.now(io);
        j.cancel();
        j.future.await(io);
        const took = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
        try std.testing.expect(j.result.failed);
        try std.testing.expect(std.mem.indexOf(u8, j.result.output, "stopped") != null or std.mem.indexOf(u8, j.result.output, "KeyboardInterrupt") != null);
        try std.testing.expect(took < 15_000);
        j.finish();
    }
    // reset, then exit(): a new one each time
    const reset = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"'x' in globals()\", \"reset\": true}");
    try std.testing.expect(std.mem.indexOf(u8, reset.output, "new interpreter") != null);
    try std.testing.expect(std.mem.indexOf(u8, reset.output, "False") != null);
    const quit = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"import os\\nos._exit(4)\"}");
    try std.testing.expect(quit.failed);
    try std.testing.expect(std.mem.indexOf(u8, quit.output, "exit code 4") != null);
    const anew = try pyOnHost(a, ws, target, "chat41", "{\"code\": \"1 + 1\"}");
    try std.testing.expect(std.mem.indexOf(u8, anew.output, "new interpreter") != null);
    // a chat removed: its kernels go
    closeKernelsOf(io, "chat41");
    closeKernelsOf(io, "chat42");
    try std.testing.expectEqual(@as(usize, 0), ftsKernelCount(io));
    // the file tools, in the host's folder
    const read = try runOnHost(a, ws, "read_file", target, "{\"host\": \"win1\", \"path\": \"notes.txt\"}");
    try std.testing.expect(std.mem.indexOf(u8, read.output, "beta needle") != null);
    const list = try runOnHost(a, ws, "list_dir", target, "{\"host\": \"win1\", \"path\": \".\"}");
    try std.testing.expect(std.mem.indexOf(u8, list.output, "logs/") != null);
    const found = try runOnHost(a, ws, "grep", target, "{\"host\": \"win1\", \"pattern\": \"needle\", \"path\": \".\"}");
    try std.testing.expect(std.mem.indexOf(u8, found.output, "notes.txt:2: beta needle") != null);
    const globbed = try runOnHost(a, ws, "glob", target, "{\"host\": \"win1\", \"pattern\": \"*.log\"}");
    try std.testing.expect(std.mem.indexOf(u8, globbed.output, "logs/a.log") != null and std.mem.indexOf(u8, globbed.output, "logs/b.log") != null);
    const created = try runOnHost(a, ws, "edit_file", target, "{\"host\": \"win1\", \"path\": \"new/made.txt\", \"old_string\": \"\", \"new_string\": \"made\"}");
    try std.testing.expect(!created.failed);
    const again = try runOnHost(a, ws, "edit_file", target, "{\"host\": \"win1\", \"path\": \"new/made.txt\", \"old_string\": \"\", \"new_string\": \"x\"}");
    try std.testing.expect(again.failed);
    const edited = try runOnHost(a, ws, "edit_file", target, "{\"host\": \"win1\", \"path\": \"notes.txt\", \"old_string\": \"gamma\", \"new_string\": \"GAMMA\"}");
    try std.testing.expect(!edited.failed);
    const now = try host_dir.dir.readFileAlloc(io, "work/notes.txt", a, .limited(1000));
    try std.testing.expect(std.mem.indexOf(u8, now, "GAMMA") != null);
    const several = try runOnHost(a, ws, "edit_file", target, "{\"host\": \"win1\", \"path\": \"notes.txt\", \"edits\": [{\"old_string\": \"alpha\", \"new_string\": \"ALPHA\"}, {\"old_string\": \"GAMMA\", \"new_string\": \"gamma\"}]}");
    try std.testing.expect(std.mem.indexOf(u8, several.output, "2 edits applied") != null);
    try std.testing.expectEqualStrings("ALPHA\nbeta needle\ngamma\n", try host_dir.dir.readFileAlloc(io, "work/notes.txt", a, .limited(1000)));
    // write_file: new, then all of it, and not over what is not text
    const fresh = try runOnHost(a, ws, "write_file", target, "{\"host\": \"win1\", \"path\": \"deep/er/w.txt\", \"content\": \"one\\ntwo\\n\"}");
    try std.testing.expectEqualStrings("created win1:deep/er/w.txt (8 bytes)", fresh.output);
    const whole = try runOnHost(a, ws, "write_file", target, "{\"host\": \"win1\", \"path\": \"deep/er/w.txt\", \"content\": \"three\"}");
    try std.testing.expectEqualStrings("replaced all of win1:deep/er/w.txt: 5 bytes, 1 lines (it had 8 bytes, 2 lines)", whole.output);
    try std.testing.expectEqualStrings("three", try host_dir.dir.readFileAlloc(io, "work/deep/er/w.txt", a, .limited(100)));
    try host_dir.dir.writeFile(io, .{ .sub_path = "work/b.bin", .data = "a\x00b" });
    try std.testing.expect((try runOnHost(a, ws, "write_file", target, "{\"host\": \"win1\", \"path\": \"b.bin\", \"content\": \"text\"}")).failed);
    try std.testing.expectEqualStrings("a\x00b", try host_dir.dir.readFileAlloc(io, "work/b.bin", a, .limited(100)));
    // outside the folder: refused
    const escape = try runOnHost(a, ws, "read_file", target, "{\"host\": \"win1\", \"path\": \"../../secret\"}");
    try std.testing.expect(escape.failed);
    try std.testing.expect(std.mem.indexOf(u8, escape.output, "relative to its folder") != null);

    // transfers: a file (checked), a folder, a pattern back
    const up = try runOnHost(a, ws, "ssh_upload", target, "{\"host\": \"win1\", \"local_path\": \"hello.txt\", \"remote_path\": \"in/hello.txt\"}");
    try std.testing.expect(!up.failed);
    try std.testing.expect(std.mem.indexOf(u8, up.output, "Verified") != null);
    try std.testing.expectEqualStrings("hello host", try host_dir.dir.readFileAlloc(io, "work/in/hello.txt", a, .limited(100)));
    const up_dir = try runOnHost(a, ws, "ssh_upload", target, "{\"host\": \"win1\", \"local_path\": \"up\", \"remote_path\": \"tree\"}");
    try std.testing.expect(!up_dir.failed);
    try std.testing.expectEqualStrings("two", try host_dir.dir.readFileAlloc(io, "work/tree/sub/two.txt", a, .limited(100)));
    const down = try runOnHost(a, ws, "ssh_download", target, "{\"host\": \"win1\", \"remote_path\": \"logs\", \"local_path\": \"got/\"}");
    try std.testing.expect(!down.failed);
    try std.testing.expectEqualStrings("log b", try ws_dir.dir.readFileAlloc(io, "got/logs/b.log", a, .limited(100)));
    const pat = try runOnHost(a, ws, "ssh_download", target, "{\"host\": \"win1\", \"remote_path\": \"logs/*.log\", \"local_path\": \"pat\"}");
    try std.testing.expect(!pat.failed);
    try std.testing.expectEqualStrings("log a", try ws_dir.dir.readFileAlloc(io, "pat/a.log", a, .limited(100)));
    const one = try runOnHost(a, ws, "ssh_download", target, "{\"host\": \"win1\", \"remote_path\": \"notes.txt\", \"local_path\": \"notes_copy.txt\"}");
    try std.testing.expect(std.mem.indexOf(u8, one.output, "Verified") != null);

    // a wrong token: said so
    var wrong = target;
    wrong.secret = "nope";
    const refused = try runOnHost(a, ws, "ssh", wrong, "{\"command\": \"echo x\"}");
    try std.testing.expect(refused.failed);
    try std.testing.expect(std.mem.indexOf(u8, refused.output, "token is refused") != null);
}


// ---------------------------------------------------------------------------
//  Long outputs
// ---------------------------------------------------------------------------

/// A folder for the saved outputs, for one test.
fn testOutputs(a: Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    setOutputDir(dir);
    return dir;
}

test "long outputs: a short one makes no file, a long one shows its start and end and keeps the whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    const short = try Sink.create(a, io, dir);
    short.write("hello\n");
    const r0 = try short.render(a);
    short.deinit();
    try std.testing.expectEqualStrings("hello", r0.text);
    try std.testing.expect(r0.saved == null);
    var it = tmp.dir.iterate();
    try std.testing.expect((try it.next(io)) == null);

    // exactly the limit: all of it, no file; one more byte: a file
    const exact = try Sink.create(a, io, dir);
    const full = try a.alloc(u8, max_output);
    @memset(full, 'x');
    exact.write(full);
    const r1 = try exact.render(a);
    exact.deinit();
    try std.testing.expectEqual(@as(usize, max_output), r1.text.len);
    try std.testing.expect(r1.saved == null);

    // lines of many sizes, in pieces of many sizes, with a character of 2 bytes
    var whole: std.ArrayList(u8) = .empty;
    for (0..40_000) |i| try whole.print(a, "line {d} é{s}\n", .{ i, "abcdefghij"[0 .. i % 11] });
    const sink = try Sink.create(a, io, dir);
    var at: usize = 0;
    var piece: usize = 1;
    while (at < whole.items.len) : (piece = piece * 3 % 70_001 + 1) {
        const n = @min(piece, whole.items.len - at);
        sink.write(whole.items[at..][0..n]);
        at += n;
    }
    const r = try sink.render(a);
    sink.deinit();
    const saved = r.saved.?;
    try std.testing.expectEqual(@as(u64, whole.items.len), saved.total);
    try std.testing.expectEqual(saved.total, saved.kept);
    try std.testing.expect(r.text.len <= max_output + 64);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "line 0 é\n"));
    try std.testing.expect(std.mem.endsWith(u8, r.text, "line 39999 é" ++ "abcdefg"[0 .. 39999 % 11]));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "bytes not shown") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(r.text));
    // what is not shown is exactly what the note says
    try std.testing.expectEqualStrings(whole.items[0..saved.hidden_from], r.text[0..saved.hidden_from]);
    try std.testing.expect(std.mem.endsWith(u8, whole.items[saved.hidden_to..], "\n"));
    // only its owner reads it
    if (builtin.os.tag != .windows) {
        const st = try Io.Dir.cwd().statFile(io, saved.file, .{});
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st.permissions.toMode())) & 0o077);
    }
    // the file: every byte, in order
    const back = try Io.Dir.cwd().readFileAlloc(io, saved.file, a, .limited(1 << 24));
    try std.testing.expectEqualSlices(u8, whole.items, back);
}

test "long outputs: a character is never cut, however the output falls" {
    // no line breaks at all: the cuts come by size
    for (0..4) |shift| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try Sink.create(a, std.testing.io, "");
        defer s.deinit();
        var text: std.ArrayList(u8) = .empty;
        for (0..shift) |_| try text.append(a, 'x');
        for (0..30_000) |_| try text.appendSlice(a, "日本語✓");
        s.write(text.items);
        const r = try s.render(a);
        try std.testing.expect(std.unicode.utf8ValidateSlice(r.text));
        // (no folder: said, not hidden)
        try std.testing.expect(r.saved == null);
        try std.testing.expect(std.mem.indexOf(u8, r.text, "could not be saved") != null);
    }
}

test "long outputs: past what is saved the end is still shown, and the note says what is kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const was = max_saved;
    defer max_saved = was;
    max_saved = 100 * 1024;
    const s = try Sink.create(a, io, dir);
    defer s.deinit();
    const block = try a.alloc(u8, 64 * 1024);
    @memset(block, 'y');
    for (0..10) |_| s.write(block);
    s.write("\nTHE END");
    const r = try s.render(a);
    const saved = r.saved.?;
    try std.testing.expectEqual(@as(u64, 100 * 1024), saved.kept);
    try std.testing.expect(saved.total > saved.kept);
    try std.testing.expect(std.mem.endsWith(u8, r.text, "THE END"));
    try std.testing.expectEqual(@as(u64, 100 * 1024), (try Io.Dir.cwd().statFile(io, saved.file, .{})).size);
    const note = adoptSaved(a, io, 7, saved, r.text);
    try std.testing.expect(std.mem.indexOf(u8, note, "The first 102400 bytes are kept") != null);
}

test "long outputs: a failed command keeps its exit code, read_output reads and searches" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try testOutputs(a, &tmp);
    defer setOutputDir("");
    var work = std.testing.tmpDir(.{ .iterate = true });
    defer work.cleanup();
    const root = try work.dir.realPathFileAlloc(io, ".", a);

    const script = "i=0; while [ $i -lt 6000 ]; do echo row $i of the long output; i=$((i+1)); done; echo error: the reason it failed; exit 3";
    const j = try Job.start(std.testing.allocator, io, root, "bash", try std.fmt.allocPrint(a, "{{\"command\": \"{s}\"}}", .{script}));
    j.future.await(io);
    const saved = j.result.saved.?;
    try std.testing.expect(j.result.failed);
    const text = adoptSaved(a, io, 12, saved, try a.dupe(u8, j.result.output));
    j.result.saved = null;
    j.finish();
    // the start, the reason, the code, and the way to the rest
    try std.testing.expect(std.mem.startsWith(u8, text, "row 0 of the long output"));
    try std.testing.expect(std.mem.indexOf(u8, text, "error: the reason it failed\n[exit code 3]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "row 3000 of") == null);
    const at = std.mem.indexOf(u8, text, "kept as output \"12-").?;
    const id = text[at + "kept as output \"".len ..][0.."12-".len + 8];

    // a part of it, from the position the note gives
    const part = try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\", \"start\": 70000, \"bytes\": 200}}", .{id}));
    try std.testing.expect(!part.failed);
    try std.testing.expect(std.mem.indexOf(u8, part.output, "bytes 70000-70200 of ") != null);
    try std.testing.expect(std.mem.indexOf(u8, part.output, "of the long output") != null);
    // a search: the line, and where it is
    const found = try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\", \"pattern\": \"row 3000 of\"}}", .{id}));
    try std.testing.expect(std.mem.indexOf(u8, found.output, "1 lines hold it") != null);
    const pos_at = std.mem.indexOf(u8, found.output, "\n@").? + 1;
    const pos_end = std.mem.indexOfPos(u8, found.output, pos_at, ":").?;
    const pos = found.output[pos_at + 1 .. pos_end];
    // ...which reads back as that very line
    const there = try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\", \"start\": {s}, \"bytes\": 11}}", .{ id, pos }));
    try std.testing.expect(std.mem.endsWith(u8, there.output, "row 3000 of"));
    // too many matches: cut, and said
    const many = try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\", \"pattern\": \"row\"}}", .{id}));
    try std.testing.expect(std.mem.indexOf(u8, many.output, "there are more") != null);
    try std.testing.expect(many.output.len <= max_output + 1024);
    const none = try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\", \"pattern\": \"no such thing\"}}", .{id}));
    try std.testing.expect(std.mem.indexOf(u8, none.output, "no line holds") != null);

    // gone with its chat
    removeSavedOf(a, io, 1); // (another chat's: 12 starts with 1, stays)
    try std.testing.expect(!(try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\"}}", .{id}))).failed);
    removeSavedOf(a, io, 12);
    const gone = try runTool(a, "", "read_output", try std.fmt.allocPrint(a, "{{\"id\": \"{s}\"}}", .{id}));
    try std.testing.expect(gone.failed);
    try std.testing.expect(std.mem.indexOf(u8, gone.output, "no longer kept") != null);
}

test "long outputs: a call dropped before anyone took its output leaves no file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    _ = try testOutputs(a, &tmp);
    defer setOutputDir("");
    var work = std.testing.tmpDir(.{});
    defer work.cleanup();
    const root = try work.dir.realPathFileAlloc(io, ".", a);
    const j = try Job.start(std.testing.allocator, io, root, "bash", "{\"command\": \"i=0; while [ $i -lt 6000 ]; do echo row of the long output $i; i=$((i+1)); done\"}");
    j.future.await(io);
    try std.testing.expect(j.result.saved != null);
    j.finish();
    var it = tmp.dir.iterate();
    try std.testing.expect((try it.next(io)) == null);
}

test "read_output: an id cannot name anything but an output" {
    const bad = [_][]const u8{ "", "12", "12-", "x-3fa91c2a", "12-../../a", "12-3FA91C2A", "12-3fa91c2", "12-3fa91c2a0", "12-m", "12-mx", "-3fa91c2a", "12-3fa9/c2a", "12-3fa9\\c2a" };
    for (bad) |b| try std.testing.expect(OutputId.parse(b) == null);
    try std.testing.expectEqual(@as(u32, 12), OutputId.parse("12-3fa91c2a").?.file.chat);
    try std.testing.expectEqual(@as(u32, 34), OutputId.parse("12-m34").?.message.index);
}

test "long outputs: the folder stays under its limit, the oldest go, what a command writes stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const was = max_saved_total;
    defer max_saved_total = was;
    max_saved_total = 2500;
    const body = try a.alloc(u8, 1000);
    @memset(body, 'z');
    for ([_][]const u8{ "chat1-00000001.log", "chat1-00000002.log", "chat1-00000003.log", "tmp-00000004.log" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = body });
        // (the times differ, whatever the clock's grain)
        try io.sleep(.fromMilliseconds(30), .awake);
    }
    pruneOutputs(a, io, dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "chat1-00000001.log", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "chat1-00000002.log", .{}));
    _ = try tmp.dir.statFile(io, "chat1-00000003.log", .{});
    _ = try tmp.dir.statFile(io, "tmp-00000004.log", .{});
}

test "read_file: a long file says which lines are not shown" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var data: std.ArrayList(u8) = .empty;
    for (1..5001) |i| try data.print(a, "text of line {d}\n", .{i});
    const r = try numberLines(a, data.items, null);
    try std.testing.expect(r.output.len <= max_output + 128);
    const note_at = std.mem.lastIndexOf(u8, r.output, "... (lines ").?;
    try std.testing.expect(r.output[note_at - 1] == '\n');
    var it = std.mem.tokenizeAny(u8, r.output[note_at + "... (lines ".len..], "- ");
    const from = try std.fmt.parseInt(usize, it.next().?, 10);
    // the last line shown is whole, the note goes on from the next, to the end
    try std.testing.expect(std.mem.indexOf(u8, r.output, try std.fmt.allocPrint(a, "text of line {d}\n", .{from - 1})) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, try std.fmt.allocPrint(a, "text of line {d}\n", .{from})) == null);
    try std.testing.expectEqual(@as(usize, 5000), try std.fmt.parseInt(usize, it.next().?, 10));
    // a range: to its end
    const part = try numberLines(a, data.items, "1-4000");
    try std.testing.expect(std.mem.indexOf(u8, part.output, "-4000 are not shown") != null);
    // and what fits has no note
    const small = try numberLines(a, data.items, "10-12");
    try std.testing.expect(std.mem.indexOf(u8, small.output, "not shown") == null);
    // one line larger than the limit: its start, and that it is long
    const long = try a.alloc(u8, 100_000);
    @memset(long, 'q');
    const one = try numberLines(a, long, null);
    try std.testing.expect(one.output.len <= max_output + 128);
    try std.testing.expect(std.mem.indexOf(u8, one.output, "line 1 is 100000 bytes long") != null);
}

// ---------------------------------------------------------------------------
//  Images through read_file
// ---------------------------------------------------------------------------

/// A real PNG of 1 x 1 pixels.
pub const test_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAEBgIApD5fRAAAAABJRU5ErkJggg==";

fn testPng(a: Allocator) ![]u8 {
    const dec = std.base64.standard.Decoder;
    const raw = try a.alloc(u8, try dec.calcSizeForSlice(test_png_b64));
    try dec.decode(raw, test_png_b64);
    return raw;
}

test "read_file: an image goes to the model, by its bytes and not its name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const png = try testPng(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "no_extension", .data = png });

    const r = try runTool(a, root, "read_file", "{\"path\": \"shot.png\"}");
    try std.testing.expect(!r.failed);
    try std.testing.expectEqual(@as(usize, 1), r.images.len);
    try std.testing.expectEqualStrings("image/png", r.images[0].mime);
    try std.testing.expectEqualStrings(test_png_b64, r.images[0].data);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "[image shot.png: image/png, 1 x 1,") != null);
    // what names it does not matter
    try std.testing.expectEqual(@as(usize, 1), (try runTool(a, root, "read_file", "{\"path\": \"no_extension\"}")).images.len);
    // a text file named like an image stays text
    try tmp.dir.writeFile(io, .{ .sub_path = "fake.png", .data = "only some words\n" });
    const fake = try runTool(a, root, "read_file", "{\"path\": \"fake.png\"}");
    try std.testing.expectEqual(@as(usize, 0), fake.images.len);
    try std.testing.expect(std.mem.indexOf(u8, fake.output, "only some words") != null);
}

test "read_file: an image the API would refuse is refused here, with what to do" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const png = try testPng(a);

    // cut short
    try tmp.dir.writeFile(io, .{ .sub_path = "cut.png", .data = png[0 .. png.len - 20] });
    const cut = try runTool(a, root, "read_file", "{\"path\": \"cut.png\"}");
    try std.testing.expect(cut.failed);
    try std.testing.expectEqual(@as(usize, 0), cut.images.len);
    try std.testing.expect(std.mem.indexOf(u8, cut.output, "damaged") != null);

    // too many pixels: its header says 9000 wide
    const wide = try a.dupe(u8, png);
    std.mem.writeInt(u32, wide[16..20], 9000, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "wide.png", .data = wide });
    const w = try runTool(a, root, "read_file", "{\"path\": \"wide.png\"}");
    try std.testing.expect(w.failed);
    try std.testing.expect(std.mem.indexOf(u8, w.output, "9000 x 1 pixels") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.output, "smaller copy") != null);

    // too large to show, whole; and too large to read at all
    for ([_]struct { name: []const u8, size: usize }{ .{ .name = "big.png", .size = 3900 * 1024 }, .{ .name = "huge.png", .size = 5 << 20 } }) |c| {
        const big = try a.alloc(u8, c.size);
        @memset(big, 7);
        @memcpy(big[0..png.len], png);
        @memcpy(big[big.len - 12 ..], png[png.len - 12 ..]);
        try tmp.dir.writeFile(io, .{ .sub_path = c.name, .data = big });
        const r = try runTool(a, root, "read_file", try std.fmt.allocPrint(a, "{{\"path\": \"{s}\"}}", .{c.name}));
        try std.testing.expect(r.failed);
        try std.testing.expectEqual(@as(usize, 0), r.images.len);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "too large to show") != null);
    }

    // a large text file says so, not an error's name
    const text = try a.alloc(u8, 5 << 20);
    @memset(text, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = text });
    const t = try runTool(a, root, "read_file", "{\"path\": \"big.txt\"}");
    try std.testing.expect(t.failed);
    try std.testing.expect(std.mem.indexOf(u8, t.output, "larger than 4 MB") != null);

    // what is not text is not shown as text
    try tmp.dir.writeFile(io, .{ .sub_path = "a.bmp", .data = "BM\x00\x00\x00\x00binary" });
    const bin = try runTool(a, root, "read_file", "{\"path\": \"a.bmp\"}");
    try std.testing.expect(bin.failed);
    try std.testing.expect(std.mem.indexOf(u8, bin.output, "is not text") != null);
}

test "imageMime, imageSizeRaw, imageComplete: each type" {
    const types = protocol.types;
    var gif: [16]u8 = @splat(0);
    @memcpy(gif[0..6], "GIF89a");
    std.mem.writeInt(u16, gif[6..8], 320, .little);
    std.mem.writeInt(u16, gif[8..10], 200, .little);
    gif[15] = 0x3B;
    try std.testing.expectEqualStrings("image/gif", types.imageMime(&gif).?);
    try std.testing.expectEqual(types.ImageSize{ .w = 320, .h = 200 }, types.imageSizeRaw(&gif).?);
    try std.testing.expect(types.imageComplete("image/gif", &gif));
    try std.testing.expect(!types.imageComplete("image/gif", gif[0..14]));

    // a JPEG: start, a frame header of 640 x 480, end
    const jpeg = "\xFF\xD8\xFF\xC0\x00\x11\x08\x01\xE0\x02\x80\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01\xFF\xD9";
    try std.testing.expectEqualStrings("image/jpeg", types.imageMime(jpeg).?);
    try std.testing.expectEqual(types.ImageSize{ .w = 640, .h = 480 }, types.imageSizeRaw(jpeg).?);
    try std.testing.expect(types.imageComplete("image/jpeg", jpeg));
    try std.testing.expect(!types.imageComplete("image/jpeg", jpeg[0 .. jpeg.len - 2]));

    // WebP, its three forms
    var x: [30]u8 = @splat(0);
    @memcpy(x[0..4], "RIFF");
    std.mem.writeInt(u32, x[4..8], 22, .little);
    @memcpy(x[8..12], "WEBP");
    @memcpy(x[12..16], "VP8X");
    std.mem.writeInt(u24, x[24..27], 799, .little);
    std.mem.writeInt(u24, x[27..30], 599, .little);
    try std.testing.expectEqualStrings("image/webp", types.imageMime(&x).?);
    try std.testing.expectEqual(types.ImageSize{ .w = 800, .h = 600 }, types.imageSizeRaw(&x).?);
    try std.testing.expect(types.imageComplete("image/webp", &x));
    // (its RIFF size says more than there is: cut short)
    std.mem.writeInt(u32, x[4..8], 5000, .little);
    try std.testing.expect(!types.imageComplete("image/webp", &x));

    var lossy = x;
    @memcpy(lossy[12..16], "VP8 ");
    @memcpy(lossy[23..26], "\x9d\x01\x2a");
    std.mem.writeInt(u16, lossy[26..28], 1024, .little);
    std.mem.writeInt(u16, lossy[28..30], 768, .little);
    try std.testing.expectEqual(types.ImageSize{ .w = 1024, .h = 768 }, types.imageSizeRaw(&lossy).?);

    var lossless = x;
    @memcpy(lossless[12..16], "VP8L");
    lossless[20] = 0x2F;
    std.mem.writeInt(u32, lossless[21..25], (99) | (49 << 14), .little);
    try std.testing.expectEqual(types.ImageSize{ .w = 100, .h = 50 }, types.imageSizeRaw(&lossless).?);

    try std.testing.expect(types.imageMime("BM\x00\x00") == null);
    try std.testing.expect(types.imageMime("") == null);
}

test "a model that reads no images is told, and is not sent one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = [_]protocol.types.Image{.{ .mime = "image/png", .data = test_png_b64 }};
    const r: Result = .{ .output = "[image a.png]", .images = &img };
    try std.testing.expectEqual(@as(usize, 1), imagesFor(a, true, r).images.len);
    const no = imagesFor(a, false, r);
    try std.testing.expectEqual(@as(usize, 0), no.images.len);
    try std.testing.expect(std.mem.indexOf(u8, no.output, "reads no images") != null);
}

// ---------------------------------------------------------------------------
//  edit_file
// ---------------------------------------------------------------------------

fn oneEdit(a: Allocator, data: []const u8, old: []const u8, new: []const u8) !EditOutcome {
    const e = try a.alloc(Edit, 1);
    e[0] = .{ .old_string = old, .new_string = new };
    return applyEdits(a, data, e, "f.txt");
}

test "edits: several at once, against the file as it is, all or none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "one\ntwo\nthree\nfour\n";
    // the first makes the file longer: the others still match, and their lines
    // are those of the result
    const ok = try applyEdits(a, data, &.{ .{ .old_string = "three", .new_string = "3" }, .{ .old_string = "one", .new_string = "1\n1b" } }, "f.txt");
    try std.testing.expectEqualStrings("1\n1b\ntwo\n3\nfour\n", ok.updated.text);
    try std.testing.expectEqualStrings("2 edits applied to f.txt: lines 1, 4", ok.updated.summary);
    // one that fails: none, and it says which
    const bad = try applyEdits(a, data, &.{ .{ .old_string = "one", .new_string = "1" }, .{ .old_string = "nope", .new_string = "x" } }, "f.txt");
    try std.testing.expect(bad.refused.failed);
    try std.testing.expect(std.mem.indexOf(u8, bad.refused.output, "edit 2 of 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad.refused.output, "Nothing changed") != null);
    // a text made by an earlier edit is not there yet
    const chain = try applyEdits(a, data, &.{ .{ .old_string = "one", .new_string = "uno" }, .{ .old_string = "uno", .new_string = "x" } }, "f.txt");
    try std.testing.expect(chain.refused.failed);
    // overlapping
    const over = try applyEdits(a, data, &.{ .{ .old_string = "one\ntwo", .new_string = "x" }, .{ .old_string = "two\nthree", .new_string = "y" } }, "f.txt");
    try std.testing.expect(std.mem.indexOf(u8, over.refused.output, "overlap") != null);
    // side by side is not overlapping
    const near = try applyEdits(a, "abcd", &.{ .{ .old_string = "ab", .new_string = "1" }, .{ .old_string = "cd", .new_string = "2" } }, "f.txt");
    try std.testing.expectEqualStrings("12", near.updated.text);
}

test "edits: not found, found many times, replace_all, nothing changed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "foo\nbar\nfoo\nbaz\nfoo\n";
    const many = try oneEdit(a, data, "foo", "x");
    try std.testing.expect(std.mem.indexOf(u8, many.refused.output, "found 3 times in f.txt, at lines 1, 3, 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, many.refused.output, "replace_all") != null);
    const all = try applyEdits(a, data, &.{.{ .old_string = "foo", .new_string = "x", .replace_all = true }}, "f.txt");
    try std.testing.expectEqualStrings("x\nbar\nx\nbaz\nx\n", all.updated.text);
    try std.testing.expectEqualStrings("3 edits applied to f.txt: lines 1, 3, 5", all.updated.summary);
    // replace_all with none there is no success
    try std.testing.expect((try applyEdits(a, data, &.{.{ .old_string = "qqq", .new_string = "x", .replace_all = true }}, "f.txt")).refused.failed);
    // a text whose first line is there
    const later = try oneEdit(a, data, "bar\nnope", "x");
    try std.testing.expect(std.mem.indexOf(u8, later.refused.output, "its first line is there, at line 2") != null);
    const nothing = try oneEdit(a, data, "aaa\nbbb", "x");
    try std.testing.expect(std.mem.indexOf(u8, nothing.refused.output, "not even its first line") != null);
    // the same text: no write, and it says so
    const same = try oneEdit(a, data, "bar", "bar");
    try std.testing.expect(std.mem.indexOf(u8, same.refused.output, "changes nothing") != null);
    const line = try oneEdit(a, data, "baz", "BAZ");
    try std.testing.expectEqualStrings("1 edit applied to f.txt at line 4", line.updated.summary);
}

test "edits: small differences a model cannot see still match, once, and only what matched changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // typographic quotes in the file; the line around them and after stay
    const quotes = try oneEdit(a, "say \u{201C}hello\u{201D} now\nkeep \u{2018}this\u{2019}\n", "\"hello\"", "\"bye\"");
    try std.testing.expectEqualStrings("say \"bye\" now\nkeep \u{2018}this\u{2019}\n", quotes.updated.text);
    try std.testing.expect(std.mem.indexOf(u8, quotes.updated.summary, "matched although") != null);
    // an en dash, a no-break space
    try std.testing.expectEqualStrings("X\n", (try oneEdit(a, "a\u{2013}b\u{A0}c\n", "a-b c", "X")).updated.text);
    // spaces at line ends in the file, or in the old text
    try std.testing.expectEqualStrings("X\nc\n", (try oneEdit(a, "a  \nb\t\nc\n", "a\nb", "X")).updated.text);
    try std.testing.expectEqualStrings("X\nc\n", (try oneEdit(a, "a\nb\nc\n", "a   \nb", "X")).updated.text);
    // more than one place like it: nothing is guessed
    const two = try oneEdit(a, "a \nb\na\t\nb\n", "a\nb", "X");
    try std.testing.expect(std.mem.indexOf(u8, two.refused.output, "2 places are like it") != null);
    // an exact match wins, without a word about it
    const exact = try oneEdit(a, "\u{2018}q\u{2019} 'q'\n", "'q'", "Z");
    try std.testing.expectEqualStrings("\u{2018}q\u{2019} Z\n", exact.updated.text);
    try std.testing.expect(std.mem.indexOf(u8, exact.updated.summary, "matched although") == null);
    // only spaces: nothing to find
    try std.testing.expect((try oneEdit(a, "a\n", "   ", "X")).refused.failed);
    // replace_all does not guess
    try std.testing.expect((try applyEdits(a, "\u{2018}q\u{2019}\n", &.{.{ .old_string = "'q'", .new_string = "x", .replace_all = true }}, "f.txt")).refused.failed);
    // what is not UTF-8 is matched as bytes, and stays
    try std.testing.expectEqualStrings("\xFFX\xFE\n", (try oneEdit(a, "\xFFa \n\xFE\n", "a\n", "X")).updated.text);
}

test "edits: line ends: CRLF, mixed, a BOM, and what is not touched keeps its own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a CRLF file, the model writes \n
    try std.testing.expectEqualStrings("1\r\nX\r\nY\r\n4\r\n", (try oneEdit(a, "1\r\n2\r\n3\r\n4\r\n", "2\n3", "X\nY")).updated.text);
    // the model writes \r\n in a \n file
    try std.testing.expectEqualStrings("1\nX\nY\n4\n", (try oneEdit(a, "1\n2\n3\n4\n", "2\r\n3", "X\r\nY")).updated.text);
    // mixed: a text across \n lines is found, and they stay \n; the CRLF lines stay
    const mixed = "crlf\r\nlf1\nlf2\nlf3\ncrlf2\r\n";
    try std.testing.expectEqualStrings("crlf\r\nA\nB\nlf3\ncrlf2\r\n", (try oneEdit(a, mixed, "lf1\nlf2", "A\nB")).updated.text);
    // a text across both kinds
    try std.testing.expectEqualStrings("X\nlf3\ncrlf2\r\n", (try oneEdit(a, mixed, "crlf\nlf1\nlf2", "X")).updated.text);
    // new lines in a CRLF part get CRLF
    try std.testing.expectEqualStrings("A\r\nB\r\nlf1\nlf2\nlf3\ncrlf2\r\n", (try oneEdit(a, mixed, "crlf\n", "A\nB\n")).updated.text);
    // several, in both parts
    const both = try applyEdits(a, mixed, &.{ .{ .old_string = "crlf2", .new_string = "P\nQ" }, .{ .old_string = "lf1\nlf2\n", .new_string = "lf1\nR\nS\n" } }, "f.txt");
    try std.testing.expectEqualStrings("crlf\r\nlf1\nR\nS\nlf3\nP\r\nQ\r\n", both.updated.text);
    // a last line without an end: that of the line before
    try std.testing.expectEqualStrings("a\r\nX\r\nY", (try oneEdit(a, "a\r\nb", "b", "X\nY")).updated.text);
    // one line, no end at all
    try std.testing.expectEqualStrings("X\nY", (try oneEdit(a, "b", "b", "X\nY")).updated.text);
    // a BOM stays, at the start
    try std.testing.expectEqualStrings("\u{FEFF}X\r\nb\r\n", (try oneEdit(a, "\u{FEFF}a\r\nb\r\n", "a", "X")).updated.text);
    // a line count across CRLF
    try std.testing.expectEqualStrings("1 edit applied to f.txt at line 3", (try oneEdit(a, "1\r\n2\r\n3\r\n", "3", "X")).updated.summary);
    // a fuzzy match in a CRLF file
    try std.testing.expectEqualStrings("X\r\nc\r\n", (try oneEdit(a, "a  \r\nb\r\nc\r\n", "a\nb", "X")).updated.text);
}

test "edit_file: the forms it takes, and what it refuses" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "a\nb\nc\nb\n" });
    const read = struct {
        fn f(x: Allocator, d: Io.Dir) ![]u8 {
            return d.readFileAlloc(std.testing.io, "f.txt", x, .limited(1000));
        }
    }.f;
    const multi = try runTool(a, root, "edit_file", "{\"path\": \"f.txt\", \"edits\": [{\"old_string\": \"a\", \"new_string\": \"A\"}, {\"old_string\": \"c\", \"new_string\": \"C\"}]}");
    try std.testing.expect(!multi.failed);
    try std.testing.expectEqualStrings("A\nb\nC\nb\n", try read(a, tmp.dir));
    const all = try runTool(a, root, "edit_file", "{\"path\": \"f.txt\", \"old_string\": \"b\", \"new_string\": \"B\", \"replace_all\": true}");
    try std.testing.expect(!all.failed);
    try std.testing.expectEqualStrings("A\nB\nC\nB\n", try read(a, tmp.dir));
    // a model that fills what it does not use with empty values
    const filled = try runTool(a, root, "edit_file", "{\"path\": \"f.txt\", \"old_string\": \"\", \"new_string\": \"\", \"replace_all\": false, \"edits\": [{\"old_string\": \"A\", \"new_string\": \"Z\"}]}");
    try std.testing.expect(!filled.failed);
    try std.testing.expectEqualStrings("Z\nB\nC\nB\n", try read(a, tmp.dir));
    const filled2 = try runTool(a, root, "edit_file", "{\"path\": \"f.txt\", \"old_string\": \"Z\", \"new_string\": \"A\", \"edits\": [{\"old_string\": \"\", \"new_string\": \"\"}]}");
    try std.testing.expect(!filled2.failed);
    try std.testing.expectEqualStrings("A\nB\nC\nB\n", try read(a, tmp.dir));
    // a mistake changes nothing
    for ([_][]const u8{
        "{\"path\": \"f.txt\", \"old_string\": \"A\", \"new_string\": \"x\", \"edits\": [{\"old_string\": \"C\", \"new_string\": \"y\"}]}",
        "{\"path\": \"f.txt\", \"edits\": [{\"old_string\": \"\", \"new_string\": \"y\"}]}",
        "{\"path\": \"f.txt\", \"edits\": [{\"old_string\": \"A\", \"new_string\": \"y\"}, {\"old_string\": \"missing\", \"new_string\": \"z\"}]}",
        "{\"path\": \"none.txt\"}",
        "{\"path\": \"f.txt\", \"old_string\": \"A\"}",
    }) |input| {
        const r = try runTool(a, root, "edit_file", input);
        try std.testing.expect(r.failed);
        try std.testing.expectEqualStrings("A\nB\nC\nB\n", try read(a, tmp.dir));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "none.txt", .{}));
    // an empty file on purpose
    try std.testing.expect(!(try runTool(a, root, "edit_file", "{\"path\": \"empty.txt\", \"old_string\": \"\", \"new_string\": \"\"}")).failed);
    // nothing is left beside the file
    var it = tmp.dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(std.mem.indexOf(u8, e.name, "agent-tmp") == null);
}

/// bash, for a test that is about something else: bash on Windows fails now and
/// then under load, with no output (OPEN_ITEMS.md, "Long runs").
fn bashSteady(a: Allocator, root: []const u8, input: []const u8) !Result {
    var r = try runTool(a, root, "bash", input);
    for (0..3) |_| {
        if (!r.failed) return r;
        std.debug.print("bash failed, once more: {s}\n", .{r.output});
        r = try runTool(a, root, "bash", input);
    }
    return r;
}

test "edit_file: the file is replaced, not rewritten: permissions, links, and what a reader holds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    if (builtin.os.tag == .windows) {
        // the file's own ACL stays (a rename would give it the folder's)
        try tmp.dir.writeFile(io, .{ .sub_path = "acl.txt", .data = "one\n" });
        const grant = try bashSteady(a, root, "{\"command\": \"MSYS_NO_PATHCONV=1 icacls acl.txt /grant *S-1-5-32-545:R >/dev/null && MSYS_NO_PATHCONV=1 icacls acl.txt | sed 's/^acl.txt//'\"}");
        try std.testing.expect(!grant.failed);
        try std.testing.expect(std.mem.indexOf(u8, grant.output, "(R)") != null);
        try std.testing.expect(!(try runTool(a, root, "edit_file", "{\"path\": \"acl.txt\", \"old_string\": \"one\", \"new_string\": \"two\"}")).failed);
        const after = try bashSteady(a, root, "{\"command\": \"MSYS_NO_PATHCONV=1 icacls acl.txt | sed 's/^acl.txt//'\"}");
        try std.testing.expectEqualStrings(grant.output, after.output);
        try std.testing.expectEqualStrings("two\n", try tmp.dir.readFileAlloc(io, "acl.txt", a, .limited(100)));
        // a file another program holds open (no delete share): written in place
        const held = try tmp.dir.openFile(io, "acl.txt", .{ .mode = .read_only });
        defer held.close(io);
        try std.testing.expect(!(try runTool(a, root, "edit_file", "{\"path\": \"acl.txt\", \"old_string\": \"two\", \"new_string\": \"three\"}")).failed);
        try std.testing.expectEqualStrings("three\n", try tmp.dir.readFileAlloc(io, "acl.txt", a, .limited(100)));
    } else {
        // its mode stays
        try tmp.dir.writeFile(io, .{ .sub_path = "run.sh", .data = "one\n" });
        try std.testing.expect(!(try runTool(a, root, "bash", "{\"command\": \"chmod 750 run.sh\"}")).failed);
        const before = try tmp.dir.statFile(io, "run.sh", .{});
        try std.testing.expect(!(try runTool(a, root, "edit_file", "{\"path\": \"run.sh\", \"old_string\": \"one\", \"new_string\": \"two\"}")).failed);
        const now = try tmp.dir.statFile(io, "run.sh", .{});
        try std.testing.expectEqual(before.permissions, now.permissions);
        // a new file took its place: a crash can leave one or the other, not half
        try std.testing.expect(before.inode != now.inode);
        // a link stays a link, what it points to changes
        try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "one\n" });
        try tmp.dir.symLink(io, "real.txt", "link.txt", .{});
        try std.testing.expect(!(try runTool(a, root, "edit_file", "{\"path\": \"link.txt\", \"old_string\": \"one\", \"new_string\": \"two\"}")).failed);
        try std.testing.expectEqualStrings("two\n", try tmp.dir.readFileAlloc(io, "real.txt", a, .limited(100)));
        var buf: [64]u8 = undefined;
        const n = try tmp.dir.readLink(io, "link.txt", &buf);
        try std.testing.expectEqualStrings("real.txt", buf[0..n]);
    }
    var it = tmp.dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(std.mem.indexOf(u8, e.name, "agent-tmp") == null);
}

test "edit_file: calls at once on one file: none is lost" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const count = 24;
    var body: std.ArrayList(u8) = .empty;
    for (0..count) |i| try body.print(a, "line{d}-\n", .{i});
    // (a large file: the time between reading and writing is what matters)
    try body.appendNTimes(a, '#', 2 << 20);
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = body.items });
    var jobs: [count]*Job = undefined;
    for (&jobs, 0..) |*j, i| {
        j.* = try Job.start(std.testing.allocator, io, root, "edit_file", try std.fmt.allocPrint(a, "{{\"path\": \"f.txt\", \"old_string\": \"line{d}-\", \"new_string\": \"line{d}+\"}}", .{ i, i }));
    }
    for (jobs) |j| {
        j.future.await(io);
        try std.testing.expect(!j.result.failed);
        j.finish();
    }
    const after = try tmp.dir.readFileAlloc(io, "f.txt", a, .limited(4 << 20));
    for (0..count) |i| {
        try std.testing.expect(std.mem.indexOf(u8, after, try std.fmt.allocPrint(a, "line{d}+", .{i})) != null);
    }
}

test "edit_file and write_file: a change made by another program meanwhile is not lost" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "one\ntwo\n" });
    const Other = struct {
        fn write(io2: Io, dir: Io.Dir, path: []const u8) void {
            dir.writeFile(io2, .{ .sub_path = path, .data = "one\ntwo\nthree (by another program)\n" }) catch {};
        }
    };
    test_before_write = Other.write;
    defer test_before_write = null;
    for ([_][2][]const u8{
        .{ "edit_file", "{\"path\": \"f.txt\", \"old_string\": \"two\", \"new_string\": \"TWO\"}" },
        .{ "write_file", "{\"path\": \"f.txt\", \"content\": \"replaced\\n\"}" },
    }) |call| {
        try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "one\ntwo\n" });
        const j = try Job.start(std.testing.allocator, io, root, call[0], call[1]);
        j.future.await(io);
        try std.testing.expect(j.result.failed);
        try std.testing.expect(std.mem.indexOf(u8, j.result.output, "changed by another program") != null);
        j.finish();
        const after = try tmp.dir.readFileAlloc(io, "f.txt", a, .limited(1 << 20));
        try std.testing.expectEqualStrings("one\ntwo\nthree (by another program)\n", after);
    }
    // nothing else meanwhile: it is written
    test_before_write = null;
    const j = try Job.start(std.testing.allocator, io, root, "edit_file", "{\"path\": \"f.txt\", \"old_string\": \"two\", \"new_string\": \"TWO\"}");
    j.future.await(io);
    try std.testing.expect(!j.result.failed);
    j.finish();
}

test "write_file: a new file, all of one, and what it will not replace" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // a new one, its folders made
    const made = try runTool(a, root, "write_file", "{\"path\": \"a/b/c.txt\", \"content\": \"one\\ntwo\\n\"}");
    try std.testing.expectEqualStrings("created a/b/c.txt (8 bytes)", made.output);
    // all of it: what it had is said, so a slip shows
    const whole = try runTool(a, root, "write_file", "{\"path\": \"a/b/c.txt\", \"content\": \"three\"}");
    try std.testing.expectEqualStrings("replaced all of a/b/c.txt: 5 bytes, 1 lines (it had 8 bytes, 2 lines)", whole.output);
    try std.testing.expectEqualStrings("three", try tmp.dir.readFileAlloc(io, "a/b/c.txt", a, .limited(100)));
    // the same text: no write, and it says so
    const same = try runTool(a, root, "write_file", "{\"path\": \"a/b/c.txt\", \"content\": \"three\"}");
    try std.testing.expect(same.failed);
    try std.testing.expect(std.mem.indexOf(u8, same.output, "changes nothing") != null);
    // an empty file is a file
    try std.testing.expect(!(try runTool(a, root, "write_file", "{\"path\": \"empty.txt\", \"content\": \"\"}")).failed);
    // no content is not an empty file
    try std.testing.expect((try runTool(a, root, "write_file", "{\"path\": \"none.txt\"}")).failed);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "none.txt", .{}));
    try std.testing.expect((try runTool(a, root, "write_file", "{\"content\": \"x\"}")).failed);
    // not out of the folder
    const out = try runTool(a, root, "write_file", "{\"path\": \"../escape.txt\", \"content\": \"x\"}");
    try std.testing.expect(out.failed);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "outside the workspace") != null);
    // what is not text stays
    try tmp.dir.writeFile(io, .{ .sub_path = "b.bin", .data = "a\x00b" });
    const bin = try runTool(a, root, "write_file", "{\"path\": \"b.bin\", \"content\": \"text\"}");
    try std.testing.expect(std.mem.indexOf(u8, bin.output, "not a text file") != null);
    try std.testing.expectEqualStrings("a\x00b", try tmp.dir.readFileAlloc(io, "b.bin", a, .limited(100)));
    const png = try testPng(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "p.png", .data = png });
    try std.testing.expect((try runTool(a, root, "write_file", "{\"path\": \"p.png\", \"content\": \"text\"}")).failed);
    // a folder is not a file
    try std.testing.expect((try runTool(a, root, "write_file", "{\"path\": \"a/b\", \"content\": \"x\"}")).failed);
    // nothing left beside them
    var it = tmp.dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(std.mem.indexOf(u8, e.name, "agent-tmp") == null);
    // what it is to the rest: a change, on a host too, in the filesystem group
    try std.testing.expectEqual(protocol.types.Risk.write, protocol.types.riskOf("write_file"));
    try std.testing.expect(isFileTool("write_file") and isBuiltin("write_file") and needsFolder("write_file"));
}

// ---------------------------------------------------------------------------
//  The diff of a change
// ---------------------------------------------------------------------------

fn editDiff(a: Allocator, data: []const u8, edits: []const Edit) ![]const u8 {
    return (try applyEdits(a, data, edits, "f")).updated.diff;
}

test "diff: a change with the lines around it, numbered, in the place it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "1\n2\n3\n4\n5\n6\n7\n8\n9\n";
    try std.testing.expectEqualStrings(
        " 2\t2\n 3\t3\n 4\t4\n-5\t5\n+5\tfive\n 6\t6\n 7\t7\n 8\t8\n",
        try editDiff(a, data, &.{.{ .old_string = "5", .new_string = "five" }}),
    );
    // at the start and the end: no lines to invent
    try std.testing.expectEqualStrings("-1\t1\n+1\tone\n 2\t2\n 3\t3\n 4\t4\n", try editDiff(a, data, &.{.{ .old_string = "1\n", .new_string = "one\n" }}));
    try std.testing.expectEqualStrings(" 6\t6\n 7\t7\n 8\t8\n-9\t9\n+9\tnine\n", try editDiff(a, data, &.{.{ .old_string = "9", .new_string = "nine" }}));
    // part of a line: the whole line
    try std.testing.expectEqualStrings("-1\tfoo bar\n+1\tfoo BAZ\n", try editDiff(a, "foo bar\n", &.{.{ .old_string = "bar", .new_string = "BAZ" }}));
    // lines added: those after are numbered as they will be
    try std.testing.expectEqualStrings(" 1\ta\n+2\tnew1\n+3\tnew2\n 4\tb\n", try editDiff(a, "a\nb\n", &.{.{ .old_string = "a\n", .new_string = "a\nnew1\nnew2\n" }}));
    // lines removed
    try std.testing.expectEqualStrings(" 1\ta\n-2\tb\n 2\tc\n", try editDiff(a, "a\nb\nc\n", &.{.{ .old_string = "b\n", .new_string = "" }}));
    // what the old and the new text share is not a change
    try std.testing.expectEqualStrings(" 1\tkeep1\n-2\told\n+2\tnew\n 3\tkeep2\n", try editDiff(a, "keep1\nold\nkeep2\n", &.{.{ .old_string = "keep1\nold\nkeep2", .new_string = "keep1\nnew\nkeep2" }}));
    // an old text with its line end, a new one without: the next line joins it
    try std.testing.expectEqualStrings("-1\ta\n-2\tb\n+1\tXb\n", try editDiff(a, "a\nb\n", &.{.{ .old_string = "a\n", .new_string = "X" }}));
    // CRLF is not shown, and is not a difference
    try std.testing.expectEqualStrings(" 1\ta\n-2\tb\n+2\tB\n 3\tc\n", try editDiff(a, "a\r\nb\r\nc\r\n", &.{.{ .old_string = "b", .new_string = "B" }}));
    // no line end at the end of the file
    try std.testing.expectEqualStrings(" 1\ta\n-2\tb\n+2\tB\n", try editDiff(a, "a\nb", &.{.{ .old_string = "b", .new_string = "B" }}));
}

test "diff: several places: apart with a gap, near as one, on one line as one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body: std.ArrayList(u8) = .empty;
    for (1..31) |i| try body.print(a, "line {d}\n", .{i});
    // far apart; the second is numbered after the first added a line
    const far = try editDiff(a, body.items, &.{ .{ .old_string = "line 5\n", .new_string = "line 5\nextra\n" }, .{ .old_string = "line 20\n", .new_string = "LINE 20\n" } });
    try std.testing.expectEqualStrings(
        " 3\tline 3\n 4\tline 4\n 5\tline 5\n+6\textra\n 7\tline 6\n 8\tline 7\n 9\tline 8\n~\n 18\tline 17\n 19\tline 18\n 20\tline 19\n-20\tline 20\n+21\tLINE 20\n 22\tline 21\n 23\tline 22\n 24\tline 23\n",
        far,
    );
    // so near that their context touches: no gap, no line twice
    const near = try editDiff(a, body.items, &.{ .{ .old_string = "line 10\n", .new_string = "TEN\n" }, .{ .old_string = "line 13\n", .new_string = "THIRTEEN\n" } });
    try std.testing.expect(std.mem.indexOf(u8, near, "~") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, near, "line 11"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, near, "line 12"));
    // two changes on one line
    try std.testing.expectEqualStrings("-1\ta b c\n+1\tA b C\n", try editDiff(a, "a b c\n", &.{ .{ .old_string = "a", .new_string = "A" }, .{ .old_string = "c", .new_string = "C" } }));
    // every place, and each is shown
    const all = try editDiff(a, "x\ny\nx\n", &.{.{ .old_string = "x", .new_string = "z", .replace_all = true }});
    try std.testing.expectEqualStrings("-1\tx\n+1\tz\n 2\ty\n-3\tx\n+3\tz\n", all);
}

test "diff: all of a file: a new one, a rewrite that keeps most of it, and the limits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("+1\tone\n+2\ttwo\n", try wholeDiff(a, "", "one\ntwo\n"));
    try std.testing.expectEqualStrings("+1\tone\n", try wholeDiff(a, "", "one"));
    try std.testing.expectEqualStrings("-1\tone\n", try wholeDiff(a, "one\n", ""));
    try std.testing.expectEqualStrings("", try wholeDiff(a, "", ""));
    // nothing but its line ends differs: nothing to show
    try std.testing.expectEqualStrings("", try wholeDiff(a, "a\nb\n", "a\r\nb\r\n"));
    // two places changed in a rewrite: two small places, not all of it
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (1..41) |i| {
        try old.print(a, "line {d}\n", .{i});
        if (i == 5) {
            try new.appendSlice(a, "FIVE\n");
        } else if (i != 35) try new.print(a, "line {d}\n", .{i});
    }
    const small = try wholeDiff(a, old.items, new.items);
    try std.testing.expect(std.mem.indexOf(u8, small, "-5\tline 5\n+5\tFIVE\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, small, "-35\tline 35\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, small, "line 20") == null);
    // too large to compare line by line: all old, all new, and cut
    var huge_old: std.ArrayList(u8) = .empty;
    var huge_new: std.ArrayList(u8) = .empty;
    for (0..3000) |i| {
        try huge_old.print(a, "old {d}\n", .{i});
        try huge_new.print(a, "new {d}\n", .{i});
    }
    const cut = try wholeDiff(a, huge_old.items, huge_new.items);
    try std.testing.expect(cut.len < max_diff_bytes + 1024);
    try std.testing.expect(std.mem.indexOf(u8, cut, "!The rest of this change is not shown.") != null);
    // a line too long is cut, in one piece of text
    const long = try a.alloc(u8, 2000);
    @memset(long, 'x');
    const one = try wholeDiff(a, "", try std.mem.concat(a, u8, &.{ "é", long, "\n" }));
    try std.testing.expect(one.len < 400);
    try std.testing.expect(std.mem.endsWith(u8, one, " ...\n"));
}

test "a preview changes nothing, and says what would change, or fail" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "a\nb\n" });
    const stored = struct {
        fn f(x: Allocator, d: Io.Dir) ![]u8 {
            return d.readFileAlloc(std.testing.io, "f.txt", x, .limited(100));
        }
    }.f;
    const p = try runTool(a, root, "preview:edit_file", "{\"path\": \"f.txt\", \"old_string\": \"b\", \"new_string\": \"B\"}");
    try std.testing.expectEqualStrings(" 1\ta\n-2\tb\n+2\tB\n", p.diff);
    try std.testing.expectEqualStrings("a\nb\n", try stored(a, tmp.dir));
    // the real one gives the same
    const real = try runTool(a, root, "edit_file", "{\"path\": \"f.txt\", \"old_string\": \"b\", \"new_string\": \"B\"}");
    try std.testing.expectEqualStrings(p.diff, real.diff);
    try std.testing.expectEqualStrings("a\nB\n", try stored(a, tmp.dir));
    // what would fail says why
    const no = try runTool(a, root, "preview:edit_file", "{\"path\": \"f.txt\", \"old_string\": \"zz\", \"new_string\": \"y\"}");
    try std.testing.expect(no.failed and no.diff.len == 0);
    // write_file: over a file, and a new one that is not made
    const w = try runTool(a, root, "preview:write_file", "{\"path\": \"f.txt\", \"content\": \"a\\nC\\n\"}");
    try std.testing.expectEqualStrings(" 1\ta\n-2\tB\n+2\tC\n", w.diff);
    try std.testing.expectEqualStrings("a\nB\n", try stored(a, tmp.dir));
    const fresh = try runTool(a, root, "preview:write_file", "{\"path\": \"new/g.txt\", \"content\": \"x\\n\"}");
    try std.testing.expectEqualStrings("+1\tx\n", fresh.diff);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "new", .{}));
    // edit_file making a file
    const made = try runTool(a, root, "preview:edit_file", "{\"path\": \"h.txt\", \"old_string\": \"\", \"new_string\": \"y\\n\"}");
    try std.testing.expectEqualStrings("+1\ty\n", made.diff);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "h.txt", .{}));
}
