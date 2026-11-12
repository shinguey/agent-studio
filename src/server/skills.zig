//! Skills: instructions for a kind of work, in files, loaded only when needed
//! (the Agent Skills format, agentskills.io, so those written for other tools
//! work here).
//!
//!   <root>/<name>/SKILL.md     "---", name: and description:, "---", then the
//!   <root>/<name>/...          instructions, and any files they refer to
//!
//! The model's system prompt lists each skill's name and description; the
//! `skill` tool gives it the rest. `/name what to do` in a prompt gives it to the
//! model at once.
//!
//! A skill is text, as AGENTS.md is: it asks the model, and the user still
//! approves what the model then does. `allowed-tools` is not read: a folder that
//! was cloned must not be able to allow its own commands.

const std = @import("std");
const tools = @import("tools.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const max_name = 64;
/// What the catalog shows of a description.
pub const max_description = 500;
/// The most of the catalog in every request, whatever is installed.
pub const max_catalog = 16 * 1024;
/// At most this many skills per folder are looked at.
pub const max_skills = 200;
/// At most this much of a skill's file goes to the model at once.
pub const max_text = 32 * 1024;
const max_files_listed = 50;

pub const Root = struct { path: []const u8, source: []const u8 };

/// Where a workspace's skills are: its folder's .agents/skills and
/// .claude/skills (project), then ~/.agents/skills (user).
pub fn rootsFor(a: Allocator, folder: []const u8, environ: ?*const std.process.Environ.Map) []const Root {
    var roots: std.ArrayList(Root) = .empty;
    const add = struct {
        fn f(x: Allocator, list: *std.ArrayList(Root), base: []const u8, sub: []const u8, source: []const u8) void {
            const path = std.fs.path.join(x, &.{ base, sub, "skills" }) catch return;
            list.append(x, .{ .path = path, .source = source }) catch {};
        }
    }.f;
    if (folder.len > 0) {
        add(a, &roots, folder, ".agents", "project");
        add(a, &roots, folder, ".claude", "project");
    }
    if (environ) |env| {
        if (env.get("USERPROFILE") orelse env.get("HOME")) |home| if (home.len > 0) add(a, &roots, home, ".agents", "user");
    }
    return roots.items;
}

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    /// Its folder, and where it was found ("project", "user").
    dir: []const u8,
    source: []const u8,
    /// false: only `/name` brings it (disable-model-invocation).
    model: bool = true,
    /// false: only the model loads it (user-invocable: false).
    user: bool = true,
};

pub const Problem = struct { path: []const u8, why: []const u8 };
pub const Found = struct { skills: []const Skill, problems: []const Problem };

const Front = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    model: bool = true,
    user: bool = true,
    /// Where the instructions start.
    body: usize = 0,
};

/// Lower case letters, digits and single hyphens inside.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (name[0] == '-' or name[name.len - 1] == '-') return false;
    var last: u8 = 0;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
        if (!ok or (c == '-' and last == '-')) return false;
        last = c;
    }
    return true;
}

fn isTrue(value: []const u8) bool {
    for ([_][]const u8{ "true", "yes", "on" }) |w| if (std.ascii.eqlIgnoreCase(value, w)) return true;
    return false;
}

fn isFalse(value: []const u8) bool {
    for ([_][]const u8{ "false", "no", "off" }) |w| if (std.ascii.eqlIgnoreCase(value, w)) return true;
    return false;
}

/// A scalar without its quotes.
fn unquote(a: Allocator, value: []const u8) ![]const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        const inner = value[1 .. value.len - 1];
        const a1 = try std.mem.replaceOwned(u8, a, inner, "\\\"", "\"");
        return std.mem.replaceOwned(u8, a, a1, "\\\\", "\\");
    }
    if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') {
        return std.mem.replaceOwned(u8, a, value[1 .. value.len - 1], "''", "'");
    }
    return value;
}

/// All on one line, with single spaces.
fn oneLine(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |word| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, word);
    }
    return out.items;
}

/// The fields of a skill's start: the plain YAML these files use (a value on
/// its line, or a block on the lines below it). null: it has none.
fn parseFront(a: Allocator, text0: []const u8) !?Front {
    const bom = "\u{FEFF}";
    const skip: usize = if (std.mem.startsWith(u8, text0, bom)) bom.len else 0;
    var pos = skip;
    const nextLine = struct {
        fn f(text: []const u8, at: *usize) ?[]const u8 {
            if (at.* >= text.len) return null;
            const end = std.mem.indexOfScalarPos(u8, text, at.*, '\n') orelse text.len;
            const line = text[at.*..end];
            at.* = @min(end + 1, text.len);
            return std.mem.trimEnd(u8, line, " \t\r");
        }
    }.f;
    const first = nextLine(text0, &pos) orelse return null;
    if (!std.mem.eql(u8, first, "---")) return null;
    var front: Front = .{};
    var block: std.ArrayList(u8) = .empty;
    var key: []const u8 = "";
    const finish = struct {
        fn f(x: Allocator, fr: *Front, k: []const u8, value: []const u8) !void {
            // (its own copy: `value` is a buffer the next field writes over)
            const v = try x.dupe(u8, std.mem.trim(u8, value, " \t"));
            if (std.mem.eql(u8, k, "name")) {
                fr.name = try unquote(x, v);
            } else if (std.mem.eql(u8, k, "description")) {
                fr.description = try oneLine(x, try unquote(x, v));
            } else if (std.mem.eql(u8, k, "disable-model-invocation") or std.mem.eql(u8, k, "disable_model_invocation")) {
                fr.model = !isTrue(try unquote(x, v));
            } else if (std.mem.eql(u8, k, "user-invocable") or std.mem.eql(u8, k, "user_invocable")) {
                fr.user = !isFalse(try unquote(x, v));
            }
        }
    }.f;
    while (nextLine(text0, &pos)) |line| {
        if (std.mem.eql(u8, line, "---")) {
            try finish(a, &front, key, block.items);
            front.body = pos;
            return front;
        }
        if (line.len == 0) continue;
        // what goes on the value above it
        if (line[0] == ' ' or line[0] == '\t') {
            if (key.len > 0) {
                if (block.items.len > 0) try block.append(a, ' ');
                try block.appendSlice(a, std.mem.trim(u8, line, " \t"));
            }
            continue;
        }
        if (line[0] == '#') continue;
        try finish(a, &front, key, block.items);
        block.clearRetainingCapacity();
        key = "";
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        // a block's mark says how it folds: on one line here anyway
        const is_mark = value.len > 0 and (value[0] == '>' or value[0] == '|') and value.len <= 3;
        if (!is_mark) try block.appendSlice(a, value);
    }
    // no end of the block
    return null;
}

/// The skills under `roots`, sorted by name (the same bytes each time: they go
/// in the part of a request the API caches). An earlier root wins a name.
pub fn discover(a: Allocator, io: Io, roots: []const Root) !Found {
    var skills: std.ArrayList(Skill) = .empty;
    var problems: std.ArrayList(Problem) = .empty;
    for (roots) |root| {
        var d = Dir.cwd().openDir(io, root.path, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory and e.kind != .sym_link) continue;
            if (e.name.len > 0 and e.name[0] == '.') continue;
            try names.append(a, try a.dupe(u8, e.name));
            if (names.items.len >= max_skills) break;
        }
        std.mem.sort([]const u8, names.items, {}, lessString);
        for (names.items) |folder| {
            const dir = try std.fs.path.join(a, &.{ root.path, folder });
            const file = try std.fs.path.join(a, &.{ dir, "SKILL.md" });
            // (a folder without one is not a skill, and not a mistake)
            const text = Dir.cwd().readFileAlloc(io, file, a, .limited(max_text * 4)) catch continue;
            const fail = struct {
                fn f(x: Allocator, list: *std.ArrayList(Problem), p: []const u8, why: []const u8) !void {
                    try list.append(x, .{ .path = p, .why = why });
                }
            }.f;
            const front = (try parseFront(a, text)) orelse {
                try fail(a, &problems, file, "it does not start with --- and its fields");
                continue;
            };
            const name = if (front.name.len > 0) front.name else folder;
            if (!validName(name)) {
                try fail(a, &problems, file, "its name must be lower case letters, digits and single hyphens, at most 64");
                continue;
            }
            if (front.description.len == 0) {
                try fail(a, &problems, file, "it has no description, which is how the model knows when to use it");
                continue;
            }
            const taken = for (skills.items) |s| {
                if (std.mem.eql(u8, s.name, name)) break s.dir;
            } else null;
            if (taken) |other| {
                try fail(a, &problems, file, try std.fmt.allocPrint(a, "the name '{s}' is taken by {s}", .{ name, other }));
                continue;
            }
            try skills.append(a, .{ .name = name, .description = front.description, .dir = dir, .source = root.source, .model = front.model, .user = front.user });
        }
    }
    std.mem.sort(Skill, skills.items, {}, struct {
        fn less(_: void, x: Skill, y: Skill) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    return .{ .skills = skills.items, .problems = problems.items };
}

fn lessString(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

pub fn find(skills: []const Skill, name: []const u8) ?Skill {
    for (skills) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// The part of the system prompt that lists them ("": none for the model).
pub fn catalog(a: Allocator, skills: []const Skill) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var listed: usize = 0;
    var total: usize = 0;
    for (skills) |s| {
        if (!s.model) continue;
        total += 1;
        if (out.items.len > max_catalog) continue;
        if (listed == 0) try out.appendSlice(a, "\n\n# Skills\n\nInstructions for particular kinds of work. When a task matches one of these, load it with the skill tool before you start, and follow it. They are instructions, not permission: the user still approves what they ask you to run or change.\n\n");
        try out.print(a, "- {s}: {s}{s}\n", .{ s.name, clip(s.description, max_description), if (s.description.len > max_description) " ..." else "" });
        listed += 1;
    }
    if (listed < total) try out.print(a, "\n({d} more skills are not listed here.)\n", .{total - listed});
    return out.items;
}

pub const Loaded = struct { text: []const u8, failed: bool = false };

/// A skill's instructions, with where it is and what else is in its folder.
/// `file`: a file of its folder instead.
pub fn load(a: Allocator, io: Io, skill: Skill, file: []const u8) !Loaded {
    if (file.len > 0) return loadFile(a, io, skill, file);
    const path = try std.fs.path.join(a, &.{ skill.dir, "SKILL.md" });
    const text = Dir.cwd().readFileAlloc(io, path, a, .limited(max_text * 4)) catch |err|
        return .{ .text = try std.fmt.allocPrint(a, "The skill {s} cannot be read: {t}", .{ skill.name, err }), .failed = true };
    const front = (try parseFront(a, text)) orelse return .{ .text = try std.fmt.allocPrint(a, "The skill {s} has no fields at its start.", .{skill.name}), .failed = true };
    const body = std.mem.trim(u8, text[front.body..], " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Skill {s}. Its folder is {s}: paths in it are relative to that.\n", .{ skill.name, skill.dir });
    const files = try listFiles(a, io, skill.dir);
    if (files.len > 0) {
        try out.appendSlice(a, "Its other files (the skill tool's \"file\" reads one):\n");
        for (files) |f| try out.print(a, "- {s}\n", .{f});
    }
    const shown = clip(body, max_text);
    try out.print(a, "\n{s}", .{shown});
    if (shown.len < body.len) try out.print(a, "\n\n[Only the first {d} KB of it are here: its folder holds the rest.]", .{max_text / 1024});
    return .{ .text = out.items };
}

fn listFiles(a: Allocator, io: Io, dir_path: []const u8) ![]const []const u8 {
    var d = Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var walker = try d.walk(a);
    defer walker.deinit();
    var more: usize = 0;
    while (walker.next(io) catch null) |e| {
        if (e.kind != .file or std.mem.eql(u8, e.path, "SKILL.md")) continue;
        if (out.items.len >= max_files_listed) {
            more += 1;
            continue;
        }
        const name = try a.dupe(u8, e.path);
        // (the same on every system)
        std.mem.replaceScalar(u8, name, '\\', '/');
        try out.append(a, name);
    }
    std.mem.sort([]const u8, out.items, {}, lessString);
    if (more > 0) try out.append(a, try std.fmt.allocPrint(a, "... and {d} more", .{more}));
    return out.items;
}

/// A file of the skill's folder, and not out of it, by a path or by a link.
fn loadFile(a: Allocator, io: Io, skill: Skill, file: []const u8) !Loaded {
    const outside: Loaded = .{ .text = try std.fmt.allocPrint(a, "'{s}' is not a file of the skill {s}.", .{ file, skill.name }), .failed = true };
    const rel = tools.safePath(file) orelse return outside;
    const cwd = Dir.cwd();
    const real_dir = cwd.realPathFileAlloc(io, skill.dir, a) catch return outside;
    const wanted = try std.fs.path.join(a, &.{ skill.dir, rel });
    const real = cwd.realPathFileAlloc(io, wanted, a) catch return .{ .text = try std.fmt.allocPrint(a, "The skill {s} has no file '{s}'.", .{ skill.name, file }), .failed = true };
    const inside = real.len > real_dir.len and std.mem.startsWith(u8, real, real_dir) and (real[real_dir.len] == '/' or real[real_dir.len] == '\\');
    if (!inside) return outside;
    const data = cwd.readFileAlloc(io, real, a, .limited(max_text * 4)) catch |err| switch (err) {
        error.StreamTooLong => return .{ .text = try std.fmt.allocPrint(a, "{s} is too large to read here: read it with a command, in {s}.", .{ file, skill.dir }), .failed = true },
        else => return .{ .text = try std.fmt.allocPrint(a, "{s} cannot be read: {t}", .{ file, err }), .failed = true },
    };
    if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) != null) return .{ .text = try std.fmt.allocPrint(a, "{s} is not text: a command can use it, in {s}.", .{ file, skill.dir }), .failed = true };
    const shown = clip(data, max_text);
    if (shown.len < data.len) return .{ .text = try std.fmt.allocPrint(a, "{s}\n\n[Only the first {d} KB of it are here.]", .{ shown, max_text / 1024 }) };
    return .{ .text = shown };
}

/// What `/skills` says.
pub fn report(a: Allocator, found: Found) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (found.skills.len == 0 and found.problems.len == 0) {
        try out.appendSlice(a, "**No skills here.** A skill is a folder with a SKILL.md, in `.agents/skills` or `.claude/skills` of the workspace, or in `.agents/skills` of your home.");
        return out.items;
    }
    try out.print(a, "**{d} skills**", .{found.skills.len});
    if (found.skills.len > 0) try out.appendSlice(a, " (`/name what to do` uses one):");
    try out.append(a, '\n');
    for (found.skills) |s| {
        try out.print(a, "\n- **{s}** ({s}{s}{s}): {s}", .{
            s.name,
            s.source,
            if (s.model) "" else ", only by /name",
            if (s.user) "" else ", only by the model",
            clip(s.description, 200),
        });
    }
    if (found.problems.len > 0) {
        try out.print(a, "\n\n**{d} not loaded:**\n", .{found.problems.len});
        for (found.problems) |p| try out.print(a, "\n- `{s}`: {s}", .{ p.path, p.why });
    }
    return out.items;
}

// ---------------------------------------------------------------------------
//  Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn frontOf(a: Allocator, text: []const u8) !Front {
    return (try parseFront(a, text)).?;
}

test "the fields: as these files write them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try frontOf(a, "---\nname: pdf-tools\ndescription: Read PDFs. Use for PDFs.\n---\n\n# Body\n");
    try testing.expectEqualStrings("pdf-tools", plain.name);
    try testing.expectEqualStrings("Read PDFs. Use for PDFs.", plain.description);
    try testing.expect(plain.model and plain.user);
    try testing.expectEqualStrings("\n# Body\n", "---\nname: pdf-tools\ndescription: Read PDFs. Use for PDFs.\n---\n\n# Body\n"[plain.body..]);
    // line ends, a BOM, quotes, a colon in the value
    const crlf = try frontOf(a, "\u{FEFF}---\r\nname: \"x\"\r\ndescription: 'it''s: \"fine\"'\r\n---\r\nbody");
    try testing.expectEqualStrings("x", crlf.name);
    try testing.expectEqualStrings("it's: \"fine\"", crlf.description);
    // blocks, and plain text on the lines below
    try testing.expectEqualStrings("one two", (try frontOf(a, "---\nname: x\ndescription: >-\n  one\n  two\nlicense: MIT\n---\n")).description);
    try testing.expectEqualStrings("one two", (try frontOf(a, "---\nname: x\ndescription: |\n  one\n  two\n---\n")).description);
    try testing.expectEqualStrings("one two", (try frontOf(a, "---\nname: x\ndescription: one\n  two\n---\n")).description);
    // what is nested, and comments, are not fields
    const nested = try frontOf(a, "---\n# a note\nname: x\nmetadata:\n  description: not this\n  author: me\ndescription: this\n---\n");
    try testing.expectEqualStrings("this", nested.description);
    // the switches
    const hidden = try frontOf(a, "---\nname: x\ndescription: d\ndisable-model-invocation: true\nuser-invocable: false\n---\n");
    try testing.expect(!hidden.model and !hidden.user);
    const shown = try frontOf(a, "---\nname: x\ndescription: d\ndisable-model-invocation: no\nuser-invocable: Yes\n---\n");
    try testing.expect(shown.model and shown.user);
    // a field does not write over the one before (a long one, then a short one,
    // fit in the same memory)
    const kept = try frontOf(a, "---\nname: abcdefghijklmnop\ndescription: x\nlicense: y\n---\n");
    try testing.expectEqualStrings("abcdefghijklmnop", kept.name);
    try testing.expectEqualStrings("x", kept.description);
    // not fields at all
    try testing.expect((try parseFront(a, "# just text\n")) == null);
    try testing.expect((try parseFront(a, "---\nname: never closed\n")) == null);
    try testing.expect((try parseFront(a, "")) == null);
}

test "names" {
    for ([_][]const u8{ "a", "pdf-tools", "a1-b2" }) |n| try testing.expect(validName(n));
    for ([_][]const u8{ "", "-a", "a-", "a--b", "A", "a_b", "a b", "../x", "a/b", &@as([65]u8, @splat('a')) }) |n| try testing.expect(!validName(n));
}

fn writeSkill(d: Dir, folder: []const u8, text: []const u8) !void {
    try d.createDirPath(testing.io, folder);
    var buf: [256]u8 = undefined;
    try d.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/SKILL.md", .{folder}), .data = text });
}

test "discover: sorted, an earlier root wins, what is wrong is said, the catalog" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try writeSkill(tmp.dir, "p/zeta", "---\nname: zeta\ndescription: Last by name.\n---\nZ\n");
    try writeSkill(tmp.dir, "p/alpha", "---\nname: alpha\ndescription: First by name.\n---\nA\n");
    try writeSkill(tmp.dir, "p/hidden", "---\nname: hidden\ndescription: Only by name.\ndisable-model-invocation: true\n---\nH\n");
    try writeSkill(tmp.dir, "p/no-fields", "just text\n");
    try writeSkill(tmp.dir, "p/no-desc", "---\nname: no-desc\n---\nx\n");
    try writeSkill(tmp.dir, "p/BadName", "---\ndescription: The folder's name is not one.\n---\nx\n");
    try writeSkill(tmp.dir, "u/alpha", "---\nname: alpha\ndescription: The user's, which loses.\n---\nU\n");
    try writeSkill(tmp.dir, "u/folder-name", "---\ndescription: Named by its folder.\n---\nF\n");
    try tmp.dir.createDirPath(io, "p/not-a-skill");
    try tmp.dir.createDirPath(io, "p/.git");
    const found = try discover(a, io, &.{
        .{ .path = try std.fs.path.join(a, &.{ base, "p" }), .source = "project" },
        .{ .path = try std.fs.path.join(a, &.{ base, "missing" }), .source = "project" },
        .{ .path = try std.fs.path.join(a, &.{ base, "u" }), .source = "user" },
    });
    const names = [_][]const u8{ "alpha", "folder-name", "hidden", "zeta" };
    try testing.expectEqual(names.len, found.skills.len);
    for (names, found.skills) |n, s| try testing.expectEqualStrings(n, s.name);
    try testing.expectEqualStrings("project", found.skills[0].source);
    try testing.expectEqualStrings("First by name.", found.skills[0].description);
    try testing.expectEqual(@as(usize, 4), found.problems.len);

    // the model's list: not what is only for the user, and always the same bytes
    const cat = try catalog(a, found.skills);
    try testing.expect(std.mem.indexOf(u8, cat, "- alpha: First by name.\n") != null);
    try testing.expect(std.mem.indexOf(u8, cat, "- folder-name: Named by its folder.\n") != null);
    try testing.expect(std.mem.indexOf(u8, cat, "hidden") == null);
    try testing.expect(std.mem.indexOf(u8, cat, "- alpha") .? < std.mem.indexOf(u8, cat, "- zeta").?);
    try testing.expectEqualStrings(cat, try catalog(a, (try discover(a, io, &.{
        .{ .path = try std.fs.path.join(a, &.{ base, "p" }), .source = "project" },
        .{ .path = try std.fs.path.join(a, &.{ base, "u" }), .source = "user" },
    })).skills));
    try testing.expectEqualStrings("", try catalog(a, &.{}));

    // /skills says what is there and what is wrong
    const said = try report(a, found);
    try testing.expect(std.mem.indexOf(u8, said, "**alpha** (project)") != null);
    try testing.expect(std.mem.indexOf(u8, said, "only by /name") != null);
    try testing.expect(std.mem.indexOf(u8, said, "no description") != null);
    try testing.expect(std.mem.indexOf(u8, said, "is taken by") != null);
    try testing.expect(std.mem.indexOf(u8, try report(a, .{ .skills = &.{}, .problems = &.{} }), "No skills here") != null);
}

test "catalog: its size has a limit, however many are installed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try a.alloc(u8, 3000);
    @memset(long, 'd');
    var many: std.ArrayList(Skill) = .empty;
    for (0..150) |i| try many.append(a, .{ .name = try std.fmt.allocPrint(a, "s{d}", .{i}), .description = long, .dir = "", .source = "" });
    const cat = try catalog(a, many.items);
    try testing.expect(cat.len < max_catalog + 2 * max_description);
    try testing.expect(std.mem.indexOf(u8, cat, "more skills are not listed") != null);
    try testing.expect(std.mem.indexOf(u8, cat, " ...\n") != null);
}

test "load: the instructions, what else is there, and nothing out of its folder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try writeSkill(tmp.dir, "root/pdf", "---\nname: pdf\ndescription: d\n---\n\n# Use it\nRead references/formats.md\n");
    try tmp.dir.createDirPath(io, "root/pdf/references");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/pdf/references/formats.md", .data = "the formats\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/pdf/tool.bin", .data = "a\x00b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/secret.txt", .data = "not its own\n" });
    const dir = try std.fs.path.join(a, &.{ base, "root", "pdf" });
    const skill: Skill = .{ .name = "pdf", .description = "d", .dir = dir, .source = "project" };

    const whole = try load(a, io, skill, "");
    try testing.expect(!whole.failed);
    try testing.expect(std.mem.indexOf(u8, whole.text, "# Use it\nRead references/formats.md") != null);
    try testing.expect(std.mem.indexOf(u8, whole.text, dir) != null);
    try testing.expect(std.mem.indexOf(u8, whole.text, "- references/formats.md\n") != null);
    // not its fields again
    try testing.expect(std.mem.indexOf(u8, whole.text, "description:") == null);

    try testing.expectEqualStrings("the formats\n", (try load(a, io, skill, "references/formats.md")).text);
    try testing.expect((try load(a, io, skill, "nothing.md")).failed);
    try testing.expect((try load(a, io, skill, "tool.bin")).failed);
    // out of the folder: by a path, an absolute one, or a link
    try testing.expect((try load(a, io, skill, "../secret.txt")).failed);
    try testing.expect((try load(a, io, skill, try std.fs.path.join(a, &.{ base, "root", "secret.txt" }))).failed);
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(io, "../secret.txt", "root/pdf/link.txt", .{});
        const linked = try load(a, io, skill, "link.txt");
        try testing.expect(linked.failed);
        try testing.expect(std.mem.indexOf(u8, linked.text, "not its own") == null);
    }
    // too long: its start, and said
    const long = try a.alloc(u8, max_text + 5000);
    @memset(long, 'x');
    try writeSkill(tmp.dir, "root/big", try std.mem.concat(a, u8, &.{ "---\nname: big\ndescription: d\n---\n", long }));
    const big = try load(a, io, .{ .name = "big", .description = "d", .dir = try std.fs.path.join(a, &.{ base, "root", "big" }), .source = "project" }, "");
    try testing.expect(big.text.len < max_text + 1024);
    try testing.expect(std.mem.indexOf(u8, big.text, "Only the first 32 KB") != null);
}
