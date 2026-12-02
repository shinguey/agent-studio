//! Reusable Prompt / Workflow Templates stored as Markdown with YAML frontmatter.
//!
//!   <data>/templates/<slug>.md               global templates
//!   <workspace>/.agents/templates/<slug>.md  workspace-local templates
//!
//! Frontmatter fields:
//!   title: 1:1 Prep
//!   description: Prepare talking points and open follow-ups for a 1:1
//!   pinned: true
//!   group: work
//!
//! Placeholders inside the body use `{{variable_name}}` syntax and are
//! automatically extracted into `types.TemplateInfo.variables`.

const std = @import("std");
const protocol = @import("protocol");
const types = protocol.types;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const max_templates = 200;
pub const max_file_bytes = 64 * 1024;

pub const Starter = struct {
    slug: []const u8,
    title: []const u8,
    description: []const u8,
    group: []const u8,
    pinned: bool,
    body: []const u8,
};

pub const starters = [_]Starter{
    .{
        .slug = "one-on-one-prep",
        .title = "1:1 Prep",
        .description = "Prepare talking points, open follow-ups, and blockers for a 1:1",
        .group = "work",
        .pinned = true,
        .body =
        \\Help me prepare for my upcoming 1:1 with {{person}}.
        \\
        \\Check relevant workspaces, active Goals, Inbox items, and memory notes (plus Teams chats if available) and give me:
        \\1. Wins & progress since our last sync
        \\2. Open blockers or decisions needed from {{person}}
        \\3. Items I am waiting on from {{person}} or promised to deliver
        \\4. Suggested agenda (3-5 crisp bullets)
        \\
        \\Extra context: {{context}}
        ,
    },
    .{
        .slug = "weekly-status",
        .title = "Weekly Status",
        .description = "Draft a concise weekly status update across active workspaces and Goals",
        .group = "work",
        .pinned = true,
        .body =
        \\Draft a concise weekly status report for {{audience}} covering the past {{period}}.
        \\
        \\Summarize across my active workspaces, completed/in-progress Goal tasks, and Inbox roll-ups:
        \\- **Highlights / Shipped**
        \\- **In Progress**
        \\- **Risks / Blockers**
        \\- **Next Week Focus**
        \\
        \\Keep it scannable and crisp.
        ,
    },
    .{
        .slug = "meeting-followup",
        .title = "Meeting Follow-Up",
        .description = "Turn rough meeting notes into Goals, workspace tasks, and a follow-up summary",
        .group = "work",
        .pinned = true,
        .body =
        \\Process these notes from **{{meeting_title}}**:
        \\
        \\{{notes}}
        \\
        \\Please:
        \\1. Summarize key decisions in 3-5 bullets.
        \\2. Extract concrete action items (owner, due date, target workspace).
        \\3. Propose which Goals or Workspace Inboxes should receive tasks (or move this chat if it all belongs to one workspace).
        \\4. Draft a short follow-up message I can share with attendees.
        ,
    },
    .{
        .slug = "incident-postmortem",
        .title = "Postmortem",
        .description = "Structure an incident timeline, root cause, and corrective actions",
        .group = "work",
        .pinned = true,
        .body =
        \\Help me write a blameless postmortem for **{{incident_name}}**.
        \\
        \\Known details / logs:
        \\{{details}}
        \\
        \\Produce:
        \\1. Executive summary & user impact
        \\2. Chronological timeline (with timestamps)
        \\3. Root cause & contributing factors
        \\4. Action items (immediate fixes vs. long-term prevention) with suggested target workspaces.
        ,
    },
};

pub fn validSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 64) return false;
    if (!std.ascii.isAlphanumeric(slug[0])) return false;
    for (slug) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

/// Sanitize arbitrary text into a valid lowercase slug.
pub fn slugify(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var last_dash = true;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try out.append(a, std.ascii.toLower(c));
            last_dash = false;
        } else if ((c == '-' or c == '_' or c == ' ' or c == ':' or c == '/') and !last_dash and out.items.len > 0) {
            try out.append(a, '-');
            last_dash = true;
        }
        if (out.items.len >= 48) break;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    if (out.items.len == 0) return try a.dupe(u8, "template");
    return out.items;
}

/// Seed the 4 starter templates into `global_dir` if the directory does not yet
/// exist or contains no `.md` files.
pub fn ensureStarters(a: Allocator, io: Io, global_dir: []const u8) void {
    if (global_dir.len == 0) return;
    Dir.cwd().createDirPath(io, global_dir) catch return;
    var has_any = false;
    if (Dir.cwd().openDir(io, global_dir, .{ .iterate = true })) |dir0| {
        var dir = dir0;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind == .file and std.mem.endsWith(u8, ent.name, ".md")) {
                has_any = true;
                break;
            }
        }
    } else |_| {}
    if (has_any) return;
    for (starters) |st| {
        _ = save(a, io, global_dir, .{
            .slug = st.slug,
            .title = st.title,
            .description = st.description,
            .scope = "global",
            .group = st.group,
            .pinned = st.pinned,
            .body = st.body,
        }) catch {};
    }
}

/// Extract unique `{{var_name}}` placeholders from `body` in order of appearance.
pub fn extractVariables(a: Allocator, body: []const u8) ![]const []const u8 {
    var vars: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i + 4 < body.len) {
        const start = std.mem.indexOfPos(u8, body, i, "{{") orelse break;
        const end = std.mem.indexOfPos(u8, body, start + 2, "}}") orelse break;
        const raw = std.mem.trim(u8, body[start + 2 .. end], " \t\r\n");
        if (raw.len > 0 and raw.len <= 48 and isVarName(raw)) {
            var dup = false;
            for (vars.items) |v| {
                if (std.mem.eql(u8, v, raw)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try vars.append(a, try a.dupe(u8, raw));
        }
        i = end + 2;
    }
    return vars.items;
}

fn isVarName(s: []const u8) bool {
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == ' ')) return false;
    }
    return true;
}

/// Render a template body by substituting `{{key}}` with matching values.
pub fn render(a: Allocator, body: []const u8, pairs: []const struct { key: []const u8, value: []const u8 }) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        const start = std.mem.indexOfPos(u8, body, i, "{{") orelse {
            try out.appendSlice(a, body[i..]);
            break;
        };
        const end = std.mem.indexOfPos(u8, body, start + 2, "}}") orelse {
            try out.appendSlice(a, body[i..]);
            break;
        };
        try out.appendSlice(a, body[i..start]);
        const raw = std.mem.trim(u8, body[start + 2 .. end], " \t\r\n");
        var replaced = false;
        for (pairs) |p| {
            if (std.mem.eql(u8, p.key, raw)) {
                try out.appendSlice(a, p.value);
                replaced = true;
                break;
            }
        }
        if (!replaced) try out.appendSlice(a, body[start .. end + 2]);
        i = end + 2;
    }
    return out.items;
}

/// Parse a Markdown template file (optional YAML `---` frontmatter + body).
pub fn parse(a: Allocator, slug: []const u8, scope: []const u8, raw: []const u8) !types.TemplateInfo {
    var title: []const u8 = slug;
    var description: []const u8 = "";
    var group: []const u8 = "default";
    var pinned = false;
    var body = raw;

    const trimmed = std.mem.trimStart(u8, raw, "\xef\xbb\xbf"); // strip UTF-8 BOM
    if (std.mem.startsWith(u8, trimmed, "---\n") or std.mem.startsWith(u8, trimmed, "---\r\n")) {
        const nl = std.mem.indexOfScalar(u8, trimmed, '\n').?;
        const rest = trimmed[nl + 1 ..];
        if (findFrontmatterEnd(rest)) |end| {
            const fm = rest[0..end.start];
            body = std.mem.trimStart(u8, rest[end.after..], "\r\n");
            var lines = std.mem.splitScalar(u8, fm, '\n');
            while (lines.next()) |line0| {
                const line = std.mem.trim(u8, line0, " \t\r");
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const k = std.mem.trim(u8, line[0..colon], " \t");
                const v = unquote(std.mem.trim(u8, line[colon + 1 ..], " \t"));
                if (std.ascii.eqlIgnoreCase(k, "title") and v.len > 0) {
                    title = v;
                } else if (std.ascii.eqlIgnoreCase(k, "description")) {
                    description = v;
                } else if (std.ascii.eqlIgnoreCase(k, "group") and v.len > 0) {
                    group = v;
                } else if (std.ascii.eqlIgnoreCase(k, "pinned")) {
                    pinned = std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "yes");
                }
            }
        }
    }

    const body_trimmed = std.mem.trim(u8, body, "\r\n");
    return .{
        .slug = try a.dupe(u8, slug),
        .title = try a.dupe(u8, title),
        .description = try a.dupe(u8, description),
        .scope = try a.dupe(u8, scope),
        .group = try a.dupe(u8, group),
        .pinned = pinned,
        .variables = try extractVariables(a, body_trimmed),
        .body = try a.dupe(u8, body_trimmed),
    };
}

fn findFrontmatterEnd(rest: []const u8) ?struct { start: usize, after: usize } {
    var pos: usize = 0;
    while (pos < rest.len) {
        const nl = std.mem.indexOfScalarPos(u8, rest, pos, '\n') orelse rest.len;
        const line = std.mem.trimEnd(u8, rest[pos..nl], "\r");
        if (std.mem.eql(u8, line, "---")) {
            return .{ .start = pos, .after = if (nl < rest.len) nl + 1 else rest.len };
        }
        if (nl >= rest.len) break;
        pos = nl + 1;
    }
    return null;
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

pub fn formatMarkdown(a: Allocator, info: types.TemplateInfo) ![]const u8 {
    return std.fmt.allocPrint(
        a,
        "---\ntitle: {s}\ndescription: {s}\ngroup: {s}\npinned: {s}\n---\n\n{s}\n",
        .{
            info.title,
            info.description,
            if (info.group.len > 0) info.group else "default",
            if (info.pinned) "true" else "false",
            std.mem.trim(u8, info.body, "\r\n"),
        },
    );
}

pub fn save(a: Allocator, io: Io, dir_path: []const u8, info: types.TemplateInfo) ![]const u8 {
    if (!validSlug(info.slug)) return error.InvalidSlug;
    try Dir.cwd().createDirPath(io, dir_path);
    const filename = try std.fmt.allocPrint(a, "{s}.md", .{info.slug});
    const full = try std.fs.path.join(a, &.{ dir_path, filename });
    const content = try formatMarkdown(a, info);
    var f = try Dir.cwd().createFile(io, full, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, content);
    return info.slug;
}

pub fn remove(a: Allocator, io: Io, dir_path: []const u8, slug: []const u8) !void {
    if (!validSlug(slug)) return error.InvalidSlug;
    const filename = try std.fmt.allocPrint(a, "{s}.md", .{slug});
    const full = try std.fs.path.join(a, &.{ dir_path, filename });
    try Dir.cwd().deleteFile(io, full);
}

fn loadDir(a: Allocator, io: Io, dir_path: []const u8, scope: []const u8, out: *std.ArrayList(types.TemplateInfo)) void {
    if (dir_path.len == 0) return;
    var dir = Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (out.items.len >= max_templates) break;
        if (ent.kind != .file) continue;
        if (!std.mem.endsWith(u8, ent.name, ".md")) continue;
        const slug = ent.name[0 .. ent.name.len - 3];
        if (!validSlug(slug)) continue;
        const full = std.fs.path.join(a, &.{ dir_path, ent.name }) catch continue;
        const raw = Dir.cwd().readFileAlloc(io, full, a, .limited(max_file_bytes)) catch continue;
        const info = parse(a, slug, scope, raw) catch continue;
        // Workspace-local templates override global templates of the same slug.
        var replaced = false;
        for (out.items) |*existing| {
            if (std.mem.eql(u8, existing.slug, info.slug)) {
                existing.* = info;
                replaced = true;
                break;
            }
        }
        if (!replaced) out.append(a, info) catch {};
    }
}

/// Load global templates (seeding starters on first access) plus optional
/// workspace-local templates (`<ws_root>/.agents/templates`), sorted with
/// pinned templates first, then alphabetically by title.
pub fn listAll(a: Allocator, io: Io, global_dir: []const u8, ws_root: []const u8) ![]const types.TemplateInfo {
    ensureStarters(a, io, global_dir);
    var out: std.ArrayList(types.TemplateInfo) = .empty;
    loadDir(a, io, global_dir, "global", &out);
    if (ws_root.len > 0) {
        const ws_dir = try std.fs.path.join(a, &.{ ws_root, ".agents", "templates" });
        loadDir(a, io, ws_dir, "workspace", &out);
    }
    std.mem.sort(types.TemplateInfo, out.items, {}, struct {
        fn lessThan(_: void, x: types.TemplateInfo, y: types.TemplateInfo) bool {
            if (x.pinned != y.pinned) return x.pinned;
            return std.ascii.lessThanIgnoreCase(x.title, y.title);
        }
    }.lessThan);
    return out.items;
}

test "templates: parse, variables, render, starters and persistence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const global_dir = try std.fs.path.join(a, &.{ tmp_path, "templates" });

    // First list seeds all 4 starter templates
    const items = try listAll(a, io, global_dir, "");
    try std.testing.expectEqual(@as(usize, starters.len), items.len);
    try std.testing.expect(items[0].pinned);

    // Find 1:1 Prep and verify extracted placeholders + rendering
    var found_prep: ?types.TemplateInfo = null;
    for (items) |it| {
        if (std.mem.eql(u8, it.slug, "one-on-one-prep")) found_prep = it;
    }
    try std.testing.expect(found_prep != null);
    try std.testing.expectEqual(@as(usize, 2), found_prep.?.variables.len);
    try std.testing.expectEqualStrings("person", found_prep.?.variables[0]);
    try std.testing.expectEqualStrings("context", found_prep.?.variables[1]);

    const rendered = try render(a, found_prep.?.body, &.{
        .{ .key = "person", .value = "Alice" },
        .{ .key = "context", .value = "Q4 launch" },
    });
    try std.testing.expect(std.mem.indexOf(u8, rendered, "my upcoming 1:1 with Alice.") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Extra context: Q4 launch") != null);

    // Custom workspace override + delete
    const ws_dir = try std.fs.path.join(a, &.{ tmp_path, "ws" });
    const ws_tpl_dir = try std.fs.path.join(a, &.{ ws_dir, ".agents", "templates" });
    _ = try save(a, io, ws_tpl_dir, .{
        .slug = "pr-review",
        .title = "PR Review",
        .description = "Review PR changes",
        .scope = "workspace",
        .group = "work",
        .pinned = false,
        .body = "Review PR {{pr_url}} focusing on {{focus}}.",
    });
    const merged = try listAll(a, io, global_dir, ws_dir);
    try std.testing.expectEqual(@as(usize, starters.len + 1), merged.len);
    try remove(a, io, ws_tpl_dir, "pr-review");
    const after_del = try listAll(a, io, global_dir, ws_dir);
    try std.testing.expectEqual(@as(usize, starters.len), after_del.len);
}
