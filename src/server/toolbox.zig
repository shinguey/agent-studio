//! Personal Toolbox: managed scripts & personal tools with typed manifests.
//!
//!   <data>/toolbox/<name>/tool.json        global personal tools
//!   <workspace>/.agents/tools/<name>/...   workspace-local tools
//!
//! Tools can be run directly by the user (zero LLM tokens) or discovered and
//! invoked by agents on demand via the `toolbox` tool. Secrets named in
//! `manifest.secrets` are injected from the server's secret store (never from
//! provider keys).

const std = @import("std");
const builtin = @import("builtin");
const skills = @import("skills.zig");
const types = @import("protocol").types;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const max_tools = 200;
pub const max_output = 64 * 1024;
pub const max_script = 256 * 1024;

pub const Runtime = enum {
    python,
    bash,
    node,
    exe,

    pub fn parse(s: []const u8) ?Runtime {
        return std.meta.stringToEnum(Runtime, std.mem.trim(u8, s, " \t\r\n"));
    }
};

pub const Provenance = struct {
    workspace: []const u8 = "",
    chat: u32 = 0,
    created_at: i64 = 0,
    version: u32 = 1,
};

pub const Manifest = struct {
    name: []const u8,
    description: []const u8,
    runtime: []const u8 = "python",
    entry: []const u8 = "run.py",
    /// JSON Schema string describing tool parameters.
    parameters: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
    /// Secret names resolved from secret_store (prefix "toolbox:<name>" or "mcp:<name>").
    secrets: []const []const u8 = &.{},
    /// read | write | exec | network (defaults to exec for safety).
    risk: []const u8 = "exec",
    provenance: Provenance = .{},

    pub fn riskLevel(m: Manifest) types.Risk {
        if (std.ascii.eqlIgnoreCase(m.risk, "read")) return .read;
        if (std.ascii.eqlIgnoreCase(m.risk, "write")) return .write;
        if (std.ascii.eqlIgnoreCase(m.risk, "network")) return .network;
        return .exec;
    }
};

pub const Entry = struct {
    manifest: Manifest,
    /// "local" or "global".
    scope: []const u8,
    /// Full path to `<root>/<name>`.
    dir: []const u8,
};

pub const SecretPair = struct { name: []const u8, value: []const u8 };

pub const RunResult = struct {
    ok: bool,
    exit_code: i32 = 0,
    output: []const u8 = "",
};

pub fn validName(name: []const u8) bool {
    return skills.validName(name);
}

pub fn validEntry(entry: []const u8) bool {
    if (entry.len == 0 or entry.len > 128) return false;
    if (std.mem.indexOf(u8, entry, "..") != null) return false;
    if (entry[0] == '/' or entry[0] == '\\') return false;
    for (entry) |c| {
        if (c == ':' or c < 0x20) return false;
    }
    return true;
}

/// Global toolbox folder under `<data>/toolbox`.
pub fn globalDir(a: Allocator, data_dir: ?[]const u8, fallback_mem_root: []const u8) ![]const u8 {
    if (data_dir) |d| return std.fs.path.join(a, &.{ d, "toolbox" });
    const parent = std.fs.path.dirname(fallback_mem_root) orelse fallback_mem_root;
    return std.fs.path.join(a, &.{ parent, "toolbox" });
}

/// Workspace-local toolbox folder `<ws_root>/.agents/tools`.
pub fn localDir(a: Allocator, ws_root: []const u8) ![]const u8 {
    if (ws_root.len == 0) return "";
    return std.fs.path.join(a, &.{ ws_root, ".agents", "tools" });
}

fn scanDir(a: Allocator, io: Io, base: []const u8, scope: []const u8, out: *std.ArrayList(Entry)) !void {
    if (base.len == 0) return;
    var d = Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        if (!validName(e.name)) continue;
        const tdir = try std.fs.path.join(a, &.{ base, e.name });
        const mpath = try std.fs.path.join(a, &.{ tdir, "tool.json" });
        const raw = Dir.cwd().readFileAlloc(io, mpath, a, .limited(64 * 1024)) catch continue;
        const m = std.json.parseFromSliceLeaky(Manifest, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (!validName(m.name) or !validEntry(m.entry)) continue;
        // Local overrides global if same name already added
        var replaced = false;
        for (out.items) |*old| if (std.mem.eql(u8, old.manifest.name, m.name)) {
            if (std.mem.eql(u8, scope, "local")) {
                old.* = .{ .manifest = m, .scope = scope, .dir = tdir };
            }
            replaced = true;
            break;
        };
        if (!replaced and out.items.len < max_tools) {
            try out.append(a, .{ .manifest = m, .scope = scope, .dir = tdir });
        }
    }
}

/// Scan both global and workspace-local toolboxes (sorted by name; local overrides global).
pub fn scan(a: Allocator, io: Io, global_dir: []const u8, local_dir: []const u8) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    try scanDir(a, io, global_dir, "global", &out);
    try scanDir(a, io, local_dir, "local", &out);
    std.mem.sort(Entry, out.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.manifest.name, y.manifest.name);
        }
    }.less);
    return out.items;
}

pub fn find(entries: []const Entry, name: []const u8) ?Entry {
    for (entries) |e| if (std.ascii.eqlIgnoreCase(e.manifest.name, name)) return e;
    return null;
}

/// Register (or update) a tool in `base_dir/<name>/`. Either `script_body` or
/// `source_file` (copied from disk) supplies the entry script.
pub fn register(a: Allocator, io: Io, base_dir: []const u8, manifest: Manifest, script_body: []const u8, source_file: []const u8) ![]const u8 {
    if (!validName(manifest.name)) return error.InvalidName;
    if (!validEntry(manifest.entry)) return error.InvalidEntry;
    if (Runtime.parse(manifest.runtime) == null) return error.InvalidRuntime;
    const tdir = try std.fs.path.join(a, &.{ base_dir, manifest.name });
    try Dir.cwd().createDirPath(io, tdir);

    const entry_path = try std.fs.path.join(a, &.{ tdir, manifest.entry });
    if (std.fs.path.dirname(entry_path)) |ep| try Dir.cwd().createDirPath(io, ep);
    if (source_file.len > 0) {
        const bytes = try Dir.cwd().readFileAlloc(io, source_file, a, .limited(max_script));
        try Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = bytes });
    } else if (script_body.len > 0) {
        try Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = script_body });
    }

    const mpath = try std.fs.path.join(a, &.{ tdir, "tool.json" });
    const tmp = try std.fmt.allocPrint(a, "{s}.new", .{mpath});
    const encoded = try std.json.Stringify.valueAlloc(a, manifest, .{ .whitespace = .indent_2 });
    try Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = encoded });
    Dir.cwd().rename(tmp, Dir.cwd(), mpath, io) catch {
        try Dir.cwd().writeFile(io, .{ .sub_path = mpath, .data = encoded });
    };
    return tdir;
}

/// Promote a workspace-local tool into the global toolbox.
pub fn promote(a: Allocator, io: Io, entry: Entry, global_dir: []const u8) ![]const u8 {
    const src_script = try std.fs.path.join(a, &.{ entry.dir, entry.manifest.entry });
    var m = entry.manifest;
    m.provenance.version += 1;
    return register(a, io, global_dir, m, "", src_script);
}

/// Export a Toolbox tool into a portable Agent Skills package (`<skills_dir>/<name>/SKILL.md` + `scripts/<entry>`).
pub fn exportSkill(a: Allocator, io: Io, entry: Entry, skills_dir: []const u8) ![]const u8 {
    const sdir = try std.fs.path.join(a, &.{ skills_dir, entry.manifest.name });
    const scripts_dir = try std.fs.path.join(a, &.{ sdir, "scripts" });
    try Dir.cwd().createDirPath(io, scripts_dir);
    const src_script = try std.fs.path.join(a, &.{ entry.dir, entry.manifest.entry });
    const base_name = std.fs.path.basename(entry.manifest.entry);
    const dst_script = try std.fs.path.join(a, &.{ scripts_dir, base_name });
    if (Dir.cwd().readFileAlloc(io, src_script, a, .limited(max_script))) |bytes| {
        try Dir.cwd().writeFile(io, .{ .sub_path = dst_script, .data = bytes });
    } else |_| {}

    const md = try std.fmt.allocPrint(a,
        \\---
        \\name: {s}
        \\description: {s}
        \\---
        \\
        \\# {s}
        \\
        \\{s}
        \\
        \\## Usage
        \\
        \\Run `scripts/{s}` with runtime `{s}` and pass JSON arguments on stdin (or `AGENT_TOOL_ARGS`).
        \\
        \\### Parameters Schema
        \\
        \\```json
        \\{s}
        \\```
        \\
    , .{
        entry.manifest.name,
        entry.manifest.description,
        entry.manifest.name,
        entry.manifest.description,
        base_name,
        entry.manifest.runtime,
        entry.manifest.parameters,
    });
    const skill_file = try std.fs.path.join(a, &.{ sdir, "SKILL.md" });
    try Dir.cwd().writeFile(io, .{ .sub_path = skill_file, .data = md });
    return sdir;
}

/// Simple keyword search over toolbox entries (matches all words in name/description/schema).
pub fn search(a: Allocator, entries: []const Entry, query: []const u8) ![]const Entry {
    const q = std.mem.trim(u8, query, " \t\r\n");
    if (q.len == 0) return entries;
    const q_low = try std.ascii.allocLowerString(a, q);
    var out: std.ArrayList(Entry) = .empty;
    for (entries) |e| {
        const hay_raw = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ e.manifest.name, e.manifest.description, e.manifest.parameters });
        const hay = try std.ascii.allocLowerString(a, hay_raw);
        var it = std.mem.tokenizeAny(u8, q_low, " \t\r\n,");
        const matched = while (it.next()) |w| {
            if (std.mem.indexOf(u8, hay, w) == null) break false;
        } else true;
        if (matched) try out.append(a, e);
    }
    return out.items;
}

/// Execute a Toolbox entry with JSON arguments on stdin and `AGENT_TOOL_ARGS`.
/// Only declared secrets are injected into the child environment (provider keys stripped).
pub fn runTool(
    a: Allocator,
    io: Io,
    entry: Entry,
    args_json: []const u8,
    cwd_path: []const u8,
    secrets: []const SecretPair,
) !RunResult {
    const rt = Runtime.parse(entry.manifest.runtime) orelse return .{ .ok = false, .exit_code = 1, .output = "unsupported runtime" };
    const script_path = try std.fs.path.join(a, &.{ entry.dir, entry.manifest.entry });

    var argv: std.ArrayList([]const u8) = .empty;
    switch (rt) {
        .python => {
            try argv.append(a, if (builtin.os.tag == .windows) "python" else "python3");
            try argv.append(a, script_path);
        },
        .bash => {
            try argv.append(a, "bash");
            try argv.append(a, script_path);
        },
        .node => {
            try argv.append(a, "node");
            try argv.append(a, script_path);
        },
        .exe => {
            try argv.append(a, script_path);
        },
    }

    // Build clean child env: inherit safe system PATH/TEMP/HOME, strip API keys, add declared secrets + AGENT_TOOL_ARGS.
    var env_map: std.process.Environ.Map = .init(a);
    const keep_keys = [_][:0]const u8{ "PATH", "Path", "HOME", "USERPROFILE", "TEMP", "TMP", "SystemRoot", "COMSPEC", "WINDIR", "LANG", "LC_ALL" };
    for (keep_keys) |k| {
        if (std.c.getenv(k.ptr)) |val| {
            try env_map.put(k, std.mem.span(val));
        }
    }
    const clean_args = if (std.mem.trim(u8, args_json, " \t\r\n").len > 0) args_json else "{}";
    try env_map.put("AGENT_TOOL_ARGS", clean_args);
    try env_map.put("PYTHONUNBUFFERED", "1");
    for (entry.manifest.secrets) |need| {
        for (secrets) |sec| {
            if (std.mem.eql(u8, sec.name, need)) {
                try env_map.put(need, sec.value);
                break;
            }
        }
    }

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (cwd_path.len > 0) .{ .path = cwd_path } else .inherit,
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        return .{ .ok = false, .exit_code = 1, .output = try std.fmt.allocPrint(a, "could not start tool: {t}", .{err}) };
    };

    if (child.stdin) |*sin| {
        sin.writeStreamingAll(io, clean_args) catch {};
        sin.close(io);
        child.stdin = null;
    }

    var out_buf: std.ArrayList(u8) = .empty;
    var rbuf: [4096]u8 = undefined;
    if (child.stdout) |*sout| {
        var r = sout.readerStreaming(io, &rbuf);
        r.interface.appendRemaining(a, &out_buf, .limited(max_output)) catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.interface.discardRemaining() catch 0;
            },
            else => {},
        };
    }
    if (child.stderr) |*serr| {
        var r = serr.readerStreaming(io, &rbuf);
        var err_buf: std.ArrayList(u8) = .empty;
        r.interface.appendRemaining(a, &err_buf, .limited(8192)) catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.interface.discardRemaining() catch 0;
            },
            else => {},
        };
        if (err_buf.items.len > 0) {
            if (out_buf.items.len > 0) try out_buf.appendSlice(a, "\n[stderr]\n");
            try out_buf.appendSlice(a, err_buf.items);
        }
    }

    const term = child.wait(io) catch |err| {
        return .{ .ok = false, .exit_code = 1, .output = try std.fmt.allocPrint(a, "wait failed: {t}", .{err}) };
    };
    const code: i32 = switch (term) {
        .exited => |c| @intCast(c),
        else => 1,
    };
    return .{ .ok = code == 0, .exit_code = code, .output = out_buf.items };
}

test "toolbox: register, scan, search, run python tool, promote, and export skill" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const gdir = try std.fs.path.join(a, &.{ root, "global" });
    const ldir = try std.fs.path.join(a, &.{ root, "local" });
    const sdir = try std.fs.path.join(a, &.{ root, "skills" });

    const script =
        \\import json, os, sys
        \\data = json.loads(sys.stdin.read() or "{}")
        \\print(f"sum={data.get('a',0)+data.get('b',0)} sec={os.environ.get('MY_SEC','')}")
        \\
    ;
    _ = try register(a, io, ldir, .{
        .name = "add-nums",
        .description = "Add two numbers cleanly",
        .runtime = "python",
        .entry = "run.py",
        .secrets = &.{"MY_SEC"},
        .risk = "read",
        .provenance = .{ .workspace = "Ops", .chat = 5 },
    }, script, "");

    const all = try scan(a, io, gdir, ldir);
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("local", all[0].scope);
    try std.testing.expectEqual(@as(usize, 1), (try search(a, all, "numbers")).len);
    try std.testing.expectEqual(@as(usize, 0), (try search(a, all, "unrelated")).len);

    // Run tool with args + secret
    const res = try runTool(a, io, all[0], "{\"a\":19,\"b\":23}", root, &.{.{ .name = "MY_SEC", .value = "ok42" }});
    try std.testing.expect(res.ok);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "sum=42 sec=ok42") != null);

    // Promote to global + export as Agent Skill
    _ = try promote(a, io, all[0], gdir);
    const g_only = try scan(a, io, gdir, "");
    try std.testing.expectEqual(@as(usize, 1), g_only.len);
    try std.testing.expectEqual(@as(u32, 2), g_only[0].manifest.provenance.version);

    const exported = try exportSkill(a, io, g_only[0], sdir);
    const skill_md = try std.fs.path.join(a, &.{ exported, "SKILL.md" });
    const md_text = try Dir.cwd().readFileAlloc(io, skill_md, a, .limited(16 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, md_text, "name: add-nums") != null);
}
