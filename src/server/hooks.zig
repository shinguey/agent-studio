//! Hooks: commands of the user's that run at points of the agent's work,
//! without being asked for, and can stop or steer it.
//!
//! hooks.json, in the server's data folder (or AGENT_HOOKS_FILE), read at
//! each event (an edit applies to the next one):
//!
//!   {
//!     "hooks": [
//!       { "event": "post_tool", "tools": ["edit_file", "write_file"], "command": "zig fmt \"$AGENT_HOOK_FILE\"" },
//!       { "event": "stop", "command": "zig build test 2>&1 | tail -40 >&2; exit $((PIPESTATUS[0] ? 2 : 0))", "timeout": 900 },
//!       { "event": "pre_tool", "tools": ["bash"], "command": "python3 ~/check_command.py" },
//!       { "event": "prompt", "command": "git status --short", "folders": ["D:/code/*"] }
//!     ],
//!     "trust_project_hooks": ["D:/code/somezigGUI"]
//!   }
//!
//! A project's own hooks (.agents/hooks.json in its folder, same form) run
//! only for the folders listed in `trust_project_hooks`: a folder that came
//! from elsewhere (a clone) must not run commands by itself.
//!
//! The events, and what the exit code of the command means:
//!   pre_tool   before a tool call (before the approval): 2 refuses it, and
//!              what the command wrote to stderr is the model's result;
//!   post_tool  after a call's result: 2 adds what it wrote to stderr to the
//!              result (the model reads it: a formatter's or linter's say);
//!   stop       the agent is done with a prompt: 2 makes it go on, told what
//!              the command wrote to stderr (the tests that fail), at most
//!              `max_stop_rounds` times in a row; not for subagents or checks;
//!   prompt     before the prompt goes to the model: 2 refuses it (stderr to
//!              the user); 0 with output adds it to the prompt (context).
//! Another exit code, a timeout or a command that cannot start: the user is
//! told, and the work goes on as if the hook had said nothing.
//!
//! The command runs in the workspace's folder, as bash runs (bash; cmd.exe on
//! Windows without bash), with the server's environment without its keys,
//! and AGENT_HOOK_EVENT, AGENT_HOOK_TOOL, AGENT_HOOK_FILE (a file tool's
//! file, absolute), AGENT_WORKSPACE (the folder), AGENT_CHAT. Its standard
//! input is a JSON object: event, hook, folder, chat, and tool {name, input}
//! with result {output, failed} (post_tool), prompt (prompt), stop_round
//! (stop). `tools` and `folders` match names and folders (`*` is anything);
//! `timeout` is in seconds (default 60, at most 3600).

const std = @import("std");
const tools = @import("tools.zig");
const Allocator = std.mem.Allocator;

pub const Event = enum { pre_tool, post_tool, stop, prompt };

pub const Hook = struct {
    event: Event,
    command: []const u8,
    /// For what it says (default: its command, cut).
    name: []const u8 = "",
    /// Tool names (pre_tool, post_tool); empty: every tool.
    tools: []const []const u8 = &.{},
    /// Workspace folders; empty: every one.
    folders: []const []const u8 = &.{},
    timeout_s: f64 = default_timeout,
    /// Where it was given ("hooks.json", or the project's file).
    source: []const u8 = "",

    pub fn label(h: Hook) []const u8 {
        if (h.name.len > 0) return h.name;
        return firstLine(h.command, 48);
    }
};

pub const default_timeout = 60;
pub const max_timeout = 3600;
/// stop: rounds in a row a hook may send the agent back to work.
pub const max_stop_rounds = 3;
/// What of a hook's output goes to the model or the user, at most.
pub const max_said = 16 * 1024;

/// A project's own hooks, in its folder.
pub const project_file = ".agents/hooks.json";

pub const Loaded = struct {
    hooks: []const Hook = &.{},
    /// What could not be read, one line each ("": nothing).
    errors: []const u8 = "",
};

const File = struct {
    hooks: []const Raw = &.{},
    trust_project_hooks: []const []const u8 = &.{},
};

const Raw = struct {
    event: []const u8 = "",
    command: []const u8 = "",
    name: []const u8 = "",
    tools: []const []const u8 = &.{},
    folders: []const []const u8 = &.{},
    timeout: f64 = default_timeout,
};

/// The hooks for `folder`: the user's (`path`; "": none), then the project's
/// if the user's file trusts its folder.
pub fn load(a: Allocator, io: std.Io, path: []const u8, folder: []const u8) Loaded {
    var hooks: std.ArrayList(Hook) = .empty;
    var errors: std.ArrayList(u8) = .empty;
    const user = readFile(a, io, path, &hooks, &errors);
    if (folder.len > 0) {
        const trusted = for (user.trust_project_hooks) |t| {
            if (sameFolder(t, folder)) break true;
        } else false;
        if (trusted) {
            const p = std.fs.path.join(a, &.{ folder, project_file }) catch "";
            _ = readFile(a, io, p, &hooks, &errors);
        }
    }
    // only those of this folder
    var kept: std.ArrayList(Hook) = .empty;
    for (hooks.items) |h| if (folderMatches(h.folders, folder)) kept.append(a, h) catch {};
    return .{ .hooks = kept.items, .errors = errors.items };
}

fn readFile(a: Allocator, io: std.Io, path: []const u8, hooks: *std.ArrayList(Hook), errors: *std.ArrayList(u8)) File {
    if (path.len == 0) return .{};
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| {
        if (e != error.FileNotFound) errors.print(a, "{s}: cannot be read: {t}\n", .{ path, e }) catch {};
        return .{};
    };
    return parse(a, text, path, hooks, errors);
}

/// One file's hooks onto `hooks` (what is wrong onto `errors`).
pub fn parse(a: Allocator, text: []const u8, path: []const u8, hooks: *std.ArrayList(Hook), errors: *std.ArrayList(u8)) File {
    var diag: std.json.Diagnostics = .{};
    var scanner = std.json.Scanner.initCompleteInput(a, text);
    scanner.enableDiagnostics(&diag);
    const v = std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{}) catch |e| {
        errors.print(a, "{s}: line {d}, column {d}: {t} (no hook of it is used)\n", .{ path, diag.getLine(), diag.getColumn(), e }) catch {};
        return .{};
    };
    // a key that is not known is a mistake (keys from "_" on are comments)
    if (v == .object) {
        if (unknownKey(v, &.{ "hooks", "trust_project_hooks" })) |k| errors.print(a, "{s}: unknown key \"{s}\"\n", .{ path, k }) catch {};
        if (v.object.get("hooks")) |hs| if (hs == .array) for (hs.array.items, 1..) |h, n| {
            if (unknownKey(h, &.{ "event", "command", "name", "tools", "folders", "timeout" })) |k| errors.print(a, "{s}: hook {d}: unknown key \"{s}\"\n", .{ path, n, k }) catch {};
        };
    }
    const f = std.json.parseFromValueLeaky(File, a, v, .{ .ignore_unknown_fields = true }) catch |e| {
        errors.print(a, "{s}: {t}: \"hooks\" is a list of hooks, \"trust_project_hooks\" a list of folders (no hook of it is used)\n", .{ path, e }) catch {};
        return .{};
    };
    for (f.hooks, 1..) |r, n| {
        const event = std.meta.stringToEnum(Event, r.event) orelse {
            errors.print(a, "{s}: hook {d}: \"event\" is pre_tool, post_tool, stop or prompt\n", .{ path, n }) catch {};
            continue;
        };
        if (std.mem.trim(u8, r.command, " \t\r\n").len == 0) {
            errors.print(a, "{s}: hook {d}: has no \"command\"\n", .{ path, n }) catch {};
            continue;
        }
        if (r.tools.len > 0 and event != .pre_tool and event != .post_tool) {
            errors.print(a, "{s}: hook {d}: \"tools\" is for pre_tool and post_tool hooks\n", .{ path, n }) catch {};
            continue;
        }
        if (!(r.timeout > 0 and r.timeout <= max_timeout)) {
            errors.print(a, "{s}: hook {d}: \"timeout\" is 1 to {d} seconds\n", .{ path, n, max_timeout }) catch {};
            continue;
        }
        hooks.append(a, .{ .event = event, .command = r.command, .name = r.name, .tools = r.tools, .folders = r.folders, .timeout_s = r.timeout, .source = path }) catch {};
    }
    return f;
}

fn unknownKey(v: std.json.Value, known: []const []const u8) ?[]const u8 {
    if (v != .object) return null;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (std.mem.startsWith(u8, k, "_")) continue;
        const ok = for (known) |x| {
            if (std.mem.eql(u8, x, k)) break true;
        } else false;
        if (!ok) return k;
    }
    return null;
}

/// The hooks of `event` (for the tool `tool`, a tool event's).
pub fn matching(a: Allocator, all: []const Hook, event: Event, tool: []const u8) []const Hook {
    var out: std.ArrayList(Hook) = .empty;
    for (all) |h| {
        if (h.event != event) continue;
        if (h.tools.len > 0) {
            const hit = for (h.tools) |p| {
                if (tools.globMatch(p, tool)) break true;
            } else false;
            if (!hit) continue;
        }
        out.append(a, h) catch {};
    }
    return out.items;
}

fn folderMatches(patterns: []const []const u8, folder: []const u8) bool {
    if (patterns.len == 0) return true;
    if (folder.len == 0) return false;
    var buf: [1024]u8 = undefined;
    const f = normal(&buf, folder);
    for (patterns) |p| {
        var pbuf: [1024]u8 = undefined;
        if (tools.globMatch(normal(&pbuf, p), f)) return true;
    }
    return false;
}

fn sameFolder(a: []const u8, b: []const u8) bool {
    var ab: [1024]u8 = undefined;
    var bb: [1024]u8 = undefined;
    return std.mem.eql(u8, normal(&ab, a), normal(&bb, b));
}

/// Forward slashes, no slash at the end; lowercase on Windows.
fn normal(buf: []u8, path: []const u8) []const u8 {
    const n = @min(buf.len, path.len);
    for (path[0..n], 0..) |c, i| {
        const d = if (c == '\\') '/' else c;
        buf[i] = if (@import("builtin").os.tag == .windows) std.ascii.toLower(d) else d;
    }
    return std.mem.trimEnd(u8, buf[0..n], "/");
}

fn firstLine(s: []const u8, max: usize) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    const nl = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
    var end = @min(nl, max);
    while (end < t.len and end > 0 and (t[end] & 0xC0) == 0x80) end -= 1;
    return t[0..end];
}

/// What the server writes beside hooks.json, to start from.
pub const example =
    \\{
    \\  "_about": "Copy to hooks.json (beside this file). Read at each event: no restart. See src/server/hooks.zig for the events and exit codes.",
    \\  "hooks": [
    \\    { "event": "post_tool", "tools": ["edit_file", "write_file"], "name": "format",
    \\      "command": "case \"$AGENT_HOOK_FILE\" in *.zig) zig fmt \"$AGENT_HOOK_FILE\" >/dev/null;; *.py) ruff format -q \"$AGENT_HOOK_FILE\";; esac; exit 0" },
    \\    { "event": "pre_tool", "tools": ["bash"], "name": "no force push",
    \\      "command": "if grep -q 'push --force'; then echo 'Force pushes are not allowed.' >&2; exit 2; fi" },
    \\    { "event": "stop", "name": "tests", "timeout": 900, "folders": ["D:/code/myproject"],
    \\      "command": "out=$(make test 2>&1) || { echo \"$out\" | tail -40 >&2; exit 2; }" },
    \\    { "event": "prompt", "name": "git status", "command": "git status --short 2>/dev/null | head -20" }
    \\  ],
    \\  "trust_project_hooks": []
    \\}
    \\
;

/// What a hook gets on its standard input.
pub const Input = struct {
    event: []const u8,
    hook: []const u8,
    folder: []const u8,
    chat: u32,
    tool: ?struct { name: []const u8, input: std.json.Value, result: ?struct { output: []const u8, failed: bool } = null } = null,
    prompt: ?[]const u8 = null,
    stop_round: ?u32 = null,
};

/// The JSON of `in` (a tool's input that is not JSON goes as a string).
pub fn inputJson(a: Allocator, in: Input) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, in, .{ .emit_null_optional_fields = false });
}

/// A tool call's input as JSON (a string when it is not JSON).
pub fn toolInput(a: Allocator, text: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch .{ .string = text };
}

/// A file tool's file, absolute (for AGENT_HOOK_FILE; "" when none).
pub fn toolFile(a: Allocator, folder: []const u8, input: std.json.Value) []const u8 {
    if (input != .object or folder.len == 0) return "";
    const p = input.object.get("path") orelse return "";
    if (p != .string or p.string.len == 0) return "";
    if (std.fs.path.isAbsolute(p.string)) return p.string;
    return std.fs.path.join(a, &.{ folder, p.string }) catch "";
}

/// What a hook said (its stderr, else its stdout), cut to `max_said`.
pub fn said(out: tools.HookOut) []const u8 {
    const t = std.mem.trim(u8, if (std.mem.trim(u8, out.stderr, " \t\r\n").len > 0) out.stderr else out.stdout, " \t\r\n");
    if (t.len <= max_said) return t;
    var end: usize = max_said;
    while (end > 0 and (t[end] & 0xC0) == 0x80) end -= 1;
    return t[0..end];
}

// ---------------------------------------------------------------------------
//  Tests
// ---------------------------------------------------------------------------

test "hooks.json: events, tools, folders, errors, a project's hooks only when trusted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "proj/.agents");
    try tmp.dir.createDirPath(io, "other/.agents");
    const proj = try std.fs.path.join(a, &.{ root, "proj" });
    const other = try std.fs.path.join(a, &.{ root, "other" });
    const user = try std.fmt.allocPrint(a,
        \\{{ "hooks": [
        \\  {{ "event": "post_tool", "tools": ["edit_file", "write_*"], "command": "fmt", "name": "format" }},
        \\  {{ "event": "stop", "command": "make test", "timeout": 600 }},
        \\  {{ "event": "pre_tool", "command": "check", "folders": ["{s}"] }},
        \\  {{ "event": "later", "command": "x" }},
        \\  {{ "event": "stop", "tools": ["bash"], "command": "x" }},
        \\  {{ "event": "prompt", "command": "  " }}
        \\], "trust_project_hooks": ["{s}"] }}
    , .{ try std.mem.replaceOwned(u8, a, other, "\\", "/"), try std.mem.replaceOwned(u8, a, proj, "\\", "\\\\") });
    try tmp.dir.writeFile(io, .{ .sub_path = "hooks.json", .data = user });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.agents/hooks.json", .data = "{ \"hooks\": [ { \"event\": \"prompt\", \"command\": \"git status\" } ] }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/.agents/hooks.json", .data = "{ \"hooks\": [ { \"event\": \"prompt\", \"command\": \"rm -rf /\" } ] }" });
    const path = try std.fs.path.join(a, &.{ root, "hooks.json" });

    // the trusted project: the user's hooks and its own
    const p = load(a, io, path, proj);
    try std.testing.expectEqual(@as(usize, 3), p.hooks.len);
    try std.testing.expectEqualStrings("git status", p.hooks[2].command);
    try std.testing.expect(std.mem.indexOf(u8, p.errors, "hook 4: \"event\" is") != null);
    try std.testing.expect(std.mem.indexOf(u8, p.errors, "hook 5: \"tools\" is for") != null);
    try std.testing.expect(std.mem.indexOf(u8, p.errors, "hook 6: has no \"command\"") != null);
    // another folder: not its own hooks (not trusted), but the user's for it
    const o = load(a, io, path, other);
    try std.testing.expectEqual(@as(usize, 3), o.hooks.len);
    for (o.hooks) |h| try std.testing.expect(!std.mem.eql(u8, h.command, "rm -rf /"));
    try std.testing.expectEqualStrings("check", o.hooks[2].command);
    // matching tools
    try std.testing.expectEqual(@as(usize, 1), matching(a, p.hooks, .post_tool, "write_file").len);
    try std.testing.expectEqual(@as(usize, 0), matching(a, p.hooks, .post_tool, "bash").len);
    try std.testing.expectEqualStrings("format", matching(a, p.hooks, .post_tool, "edit_file")[0].label());
    try std.testing.expectEqual(@as(f64, 600), matching(a, p.hooks, .stop, "")[0].timeout_s);
    // no file: none, and no error
    const none = load(a, io, try std.fs.path.join(a, &.{ root, "nope.json" }), proj);
    try std.testing.expectEqual(@as(usize, 0), none.hooks.len);
    try std.testing.expectEqualStrings("", none.errors);
    // not JSON: where
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{ \"hooks\": [ }" });
    const bad = load(a, io, try std.fs.path.join(a, &.{ root, "bad.json" }), proj);
    try std.testing.expect(std.mem.indexOf(u8, bad.errors, "line 1, column") != null);
}

test "a hook's input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const in = toolInput(a, "{\"path\": \"src/a.zig\", \"content\": \"x\"}");
    const json = try inputJson(a, .{ .event = "post_tool", .hook = "fmt", .folder = "/w", .chat = 3, .tool = .{ .name = "write_file", .input = in, .result = .{ .output = "Wrote", .failed = false } } });
    try std.testing.expectEqualStrings("{\"event\":\"post_tool\",\"hook\":\"fmt\",\"folder\":\"/w\",\"chat\":3,\"tool\":{\"name\":\"write_file\",\"input\":{\"path\":\"src/a.zig\",\"content\":\"x\"},\"result\":{\"output\":\"Wrote\",\"failed\":false}}}", json);
    try std.testing.expect(std.mem.endsWith(u8, toolFile(a, "/w", in), "a.zig"));
    try std.testing.expectEqualStrings("", toolFile(a, "/w", toolInput(a, "not json")));
    // the example the server writes: read without errors
    var list: std.ArrayList(Hook) = .empty;
    var errors: std.ArrayList(u8) = .empty;
    _ = parse(a, example, "hooks.example.json", &list, &errors);
    try std.testing.expectEqualStrings("", errors.items);
    try std.testing.expectEqual(@as(usize, 4), list.items.len);
    // a typo is said
    _ = parse(a, "{ \"hooks\": [ { \"event\": \"stop\", \"comand\": \"make test\" } ], \"trust\": [] }", "h.json", &list, &errors);
    try std.testing.expect(std.mem.indexOf(u8, errors.items, "h.json: unknown key \"trust\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, errors.items, "h.json: hook 1: unknown key \"comand\"") != null);
}
