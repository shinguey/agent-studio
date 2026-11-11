//! What was said in a workspace's chats, for the memory tool: `search_chats`
//! (words, or the latest chats) and `read_chat` (a stretch of one chat). A
//! note is short; the chat it came from has the evidence.
//!
//! Searched: what the user typed, what the agent answered, a compaction's
//! summary and the tools' inputs (the command that was run); not their
//! outputs. `read_chat` shows outputs too, cut short.
//!
//! Messages are numbered as they are in the chat (from 0): a hit's number is
//! what `read_chat` takes.

const std = @import("std");
const protocol = @import("protocol");
const memory = @import("memory.zig");
const Allocator = std.mem.Allocator;
const Chat = protocol.Chat;
const Message = protocol.types.Message;

pub const max_hits = 20;
/// Of one chat, so that one long chat does not take the whole answer.
pub const max_hits_per_chat = 4;
pub const max_listed = 30;
/// One `read_chat` answer.
pub const max_read = 8 * 1024;
const snippet_len = 200;

/// Messages of `chat` from `from` on are not searched: the chat that asks has
/// them in its context (what came before its last compaction is searched).
pub const Skip = struct { chat: u32 = 0, from: usize = 0 };

/// Where `chat`'s context starts: after its last compaction.
pub fn contextStart(c: *const Chat) usize {
    var i = c.messages.items.len;
    while (i > 0) {
        i -= 1;
        if (c.messages.items[i] == .compacted) return i + 1;
    }
    return 0;
}

fn lower(c: u8) u8 {
    return std.ascii.toLower(c);
}

fn indexOfIgnoreCase(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        for (needle, 0..) |n, k| {
            if (lower(hay[i + k]) != lower(n)) break;
        } else return i;
    }
    return null;
}

/// The text of a message that is searched, and who said it ("": none).
fn spoken(m: Message) struct { who: []const u8, text: []const u8 } {
    return switch (m) {
        .user => |u| .{ .who = if (u.auto) "server" else "user", .text = u.text },
        .agent => |t| .{ .who = "agent", .text = t },
        .tool => |t| .{ .who = t.name, .text = t.input },
        .compacted => |x| .{ .who = "summary", .text = x.text },
        else => .{ .who = "", .text = "" },
    };
}

fn created(m: Message) i64 {
    return switch (m) {
        .user => |u| u.created,
        .turn => |t| t.created,
        else => 0,
    };
}

/// The day of the message at `at`: of the nearest dated one before it, else after.
fn dayOf(buf: *[10]u8, c: *const Chat, at: usize) []const u8 {
    const items = c.messages.items;
    var i = @min(at + 1, items.len);
    while (i > 0) {
        i -= 1;
        if (created(items[i]) > 0) return memory.localDay(buf, created(items[i]));
    }
    for (items) |m| if (created(m) > 0) return memory.localDay(buf, created(m));
    return "";
}

fn clipAt(text: []const u8, start: usize, max: usize) []const u8 {
    var s = @min(start, text.len);
    while (s > 0 and s < text.len and (text[s] & 0xC0) == 0x80) s -= 1;
    var e = @min(s + max, text.len);
    while (e > s and e < text.len and (text[e] & 0xC0) == 0x80) e -= 1;
    return text[s..e];
}

/// `text` on one line (runs of white space are one space), `max` bytes of it.
fn appendLine(a: Allocator, out: *std.ArrayList(u8), text: []const u8, max: usize) !void {
    const part = clipAt(text, 0, max);
    var space = false;
    var any = false;
    for (part) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            space = any;
            continue;
        }
        if (space) try out.append(a, ' ');
        space = false;
        any = true;
        try out.append(a, ch);
    }
    if (part.len < text.len) try out.appendSlice(a, " ...");
}

fn header(a: Allocator, out: *std.ArrayList(u8), c: *const Chat, at: usize) !void {
    var buf: [10]u8 = undefined;
    const d = dayOf(&buf, c, at);
    try out.print(a, "chat {d} \"", .{c.id});
    try appendLine(a, out, c.title, 80);
    try out.appendSlice(a, "\"");
    if (c.parent != 0) try out.print(a, ", a subagent of chat {d}", .{c.parent});
    if (d.len > 0) try out.print(a, " ({s})", .{d});
}

fn newestFirst(_: void, x: *Chat, y: *Chat) bool {
    return x.id > y.id;
}

fn sorted(a: Allocator, chats: []const *Chat) ![]*Chat {
    var kept: std.ArrayList(*Chat) = .empty;
    for (chats) |c| {
        // (a watch's checks are not conversations)
        if (c.kind == .watch) continue;
        try kept.append(a, c);
    }
    std.mem.sort(*Chat, kept.items, {}, newestFirst);
    return kept.items;
}

/// The messages that have every word of `query`, the newest chats first.
pub fn search(a: Allocator, chats: []const *Chat, query: []const u8, skip: Skip) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var hits: usize = 0;
    var more: usize = 0;
    for (try sorted(a, chats)) |c| {
        var in_chat: usize = 0;
        const end = if (c.id == skip.chat) @min(skip.from, c.messages.items.len) else c.messages.items.len;
        var i = end;
        while (i > 0) {
            i -= 1;
            const s = spoken(c.messages.items[i]);
            if (s.text.len == 0) continue;
            var first: ?usize = null;
            var words = std.mem.tokenizeAny(u8, query, " \t\r\n,");
            const all = while (words.next()) |w| {
                const at = indexOfIgnoreCase(s.text, w) orelse break false;
                if (first == null) first = at;
            } else true;
            if (!all or first == null) continue;
            if (hits >= max_hits or in_chat >= max_hits_per_chat) {
                more += 1;
                continue;
            }
            if (in_chat == 0) {
                try header(a, &out, c, i);
                try out.append(a, '\n');
            }
            in_chat += 1;
            hits += 1;
            try out.print(a, "  [{d}] {s}: ", .{ i, s.who });
            const from = first.? -| (snippet_len / 3);
            if (from > 0) try out.appendSlice(a, "... ");
            const before = out.items.len;
            try appendLine(a, &out, clipAt(s.text, from, snippet_len), snippet_len);
            if (from + snippet_len < s.text.len and !std.mem.endsWith(u8, out.items[before..], " ...")) try out.appendSlice(a, " ...");
            try out.append(a, '\n');
        }
    }
    if (hits == 0) return "Nothing in this workspace's chats has all these words. Fewer or other words may; search_chats without a query lists the latest chats.";
    if (more > 0) try out.print(a, "[{d} more messages match: add a word]\n", .{more});
    try out.appendSlice(a, "read_chat with a chat and a message number shows what was said around it.");
    return out.items;
}

/// The latest chats of the user's (not subagents): id, title, day, size.
pub fn list(a: Allocator, chats: []const *Chat) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var more: usize = 0;
    for (try sorted(a, chats)) |c| {
        if (c.parent != 0 or c.promptCount() == 0) continue;
        if (n >= max_listed) {
            more += 1;
            continue;
        }
        n += 1;
        try header(a, &out, c, c.messages.items.len);
        try out.print(a, ": {d} prompts, {d} messages\n", .{ c.promptCount(), c.messages.items.len });
    }
    if (n == 0) return "This workspace has no chats with a prompt yet.";
    if (more > 0) try out.print(a, "[{d} older chats are not listed: search_chats with words finds what they said]\n", .{more});
    try out.appendSlice(a, "The day is that of the chat's last prompt. read_chat reads one; search_chats with words finds what was said.");
    return out.items;
}

/// A stretch of one chat, from message `from`: what was said, the tools'
/// inputs and the start of their outputs.
pub fn read(a: Allocator, c: *const Chat, from: usize) ![]const u8 {
    const items = c.messages.items;
    var out: std.ArrayList(u8) = .empty;
    if (from >= items.len) {
        try out.print(a, "Chat {d} has {d} messages (0 to {d}).", .{ c.id, items.len, items.len -| 1 });
        return out.items;
    }
    try header(a, &out, c, from);
    const head = out.items.len;
    var i = from;
    var last_day: [10]u8 = @splat(0);
    while (i < items.len) : (i += 1) {
        if (out.items.len - head > max_read) break;
        const m = items[i];
        const s = spoken(m);
        if (s.who.len == 0) continue;
        try out.print(a, "\n[{d}] ", .{i});
        switch (m) {
            .user => |u| {
                var buf: [10]u8 = undefined;
                const d = if (u.created > 0) memory.localDay(&buf, u.created) else "";
                if (d.len > 0 and !std.mem.eql(u8, d, &last_day)) {
                    try out.print(a, "{s} ({s}): ", .{ s.who, d });
                    @memcpy(&last_day, d);
                } else try out.print(a, "{s}: ", .{s.who});
                try appendLine(a, &out, u.text, 2000);
            },
            .tool => |t| {
                try out.print(a, "tool {s} ({s}): ", .{ t.name, if (t.approval == .denied) "denied by the user" else @tagName(t.status) });
                try appendLine(a, &out, t.input, 300);
                if (t.output.len > 0) {
                    try out.appendSlice(a, " -> ");
                    try appendLine(a, &out, t.output, 400);
                }
            },
            else => {
                try out.print(a, "{s}: ", .{s.who});
                try appendLine(a, &out, s.text, 2000);
            },
        }
    }
    const tail = try std.fmt.allocPrint(a, ", messages {d} to {d} of {d}", .{ from, i - 1, items.len });
    try out.insertSlice(a, head, tail);
    if (i < items.len) try out.print(a, "\n[more: read_chat chat {d} message {d}]", .{ c.id, i });
    return out.items;
}

const testing = std.testing;

fn testChat(a: Allocator, id: u32, title: []const u8, msgs: []const Message) !*Chat {
    const c = try a.create(Chat);
    c.* = .{ .id = id, .workspace = 1, .title = title };
    try c.messages.appendSlice(a, msgs);
    return c;
}

test "past chats: search, the latest, a stretch of one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 2026-11-03 12:00 UTC
    const t0: i64 = 1793707200000;
    const old = try testChat(a, 3, "Deploy to staging", &.{
        .{ .user = .{ .text = "Deploy the shop to STAGING please", .created = t0 } },
        .{ .tool = .{ .name = "bash", .input = "make deploy ENV=staging", .output = "error: no VPN", .status = .failed } },
        .{ .tool = .{ .name = "bash", .input = "make deploy ENV=staging VPN=1", .output = "deployed to staging-7.internal", .status = .ok } },
        .{ .agent = "Deployed: the VPN flag was needed." },
    });
    const new = try testChat(a, 7, "Other\nthings", &.{
        .{ .user = .{ .text = "What is the weather", .created = t0 + 86400000 } },
        .{ .agent = "I cannot tell: staging has no weather." },
        .{ .compacted = .{ .text = "Earlier the user asked about weather." } },
        .{ .user = .{ .text = "and staging again", .created = t0 + 86400000 } },
    });
    const watch = try testChat(a, 8, "a check", &.{.{ .agent = "staging is up" }});
    watch.kind = .watch;
    const empty = try testChat(a, 9, "New chat", &.{});
    const chats = [_]*Chat{ old, new, watch, empty };

    const found = try search(a, &chats, "staging deploy", .{});
    try testing.expect(std.mem.indexOf(u8, found, "chat 3 \"Deploy to staging\" (2026-11-03)") != null);
    try testing.expect(std.mem.indexOf(u8, found, "[0] user: Deploy the shop to STAGING please") != null);
    try testing.expect(std.mem.indexOf(u8, found, "[2] bash: make deploy ENV=staging VPN=1") != null);
    // an output is not searched; a watch's chat is not
    try testing.expect(std.mem.indexOf(u8, found, "staging-7") == null);
    try testing.expect(std.mem.indexOf(u8, found, "chat 8") == null);
    // the newest chat first; the asking chat's own context is left out
    const both = try search(a, &chats, "staging", .{});
    try testing.expect(std.mem.indexOf(u8, both, "chat 7").? < std.mem.indexOf(u8, both, "chat 3").?);
    try testing.expect(std.mem.indexOf(u8, both, "and staging again") != null);
    try testing.expectEqual(@as(usize, 3), contextStart(new));
    const own = try search(a, &chats, "staging", .{ .chat = 7, .from = contextStart(new) });
    try testing.expect(std.mem.indexOf(u8, own, "and staging again") == null);
    try testing.expect(std.mem.indexOf(u8, own, "[1] agent: I cannot tell") != null);
    try testing.expect(std.mem.startsWith(u8, try search(a, &chats, "nowhere", .{}), "Nothing in this workspace's chats"));

    const latest = try list(a, &chats);
    try testing.expect(std.mem.startsWith(u8, latest, "chat 7 \"Other things\" (2026-11-04): 2 prompts, 4 messages\nchat 3 "));
    try testing.expect(std.mem.indexOf(u8, latest, "chat 9") == null);

    const text = try read(a, old, 1);
    try testing.expect(std.mem.startsWith(u8, text, "chat 3 \"Deploy to staging\" (2026-11-03), messages 1 to 3 of 4\n[1] tool bash (failed): make deploy ENV=staging -> error: no VPN\n"));
    try testing.expect(std.mem.endsWith(u8, text, "[3] agent: Deployed: the VPN flag was needed."));
    try testing.expect(std.mem.startsWith(u8, try read(a, old, 9), "Chat 3 has 4 messages"));
    // a long chat is cut, and says where to go on
    var many: std.ArrayList(Message) = .empty;
    const xs: [500]u8 = @splat('x');
    for (0..40) |_| try many.append(a, .{ .agent = &xs });
    const long = try read(a, try testChat(a, 4, "Long", many.items), 0);
    try testing.expect(long.len < max_read + 3000);
    try testing.expect(std.mem.indexOf(u8, long, "[more: read_chat chat 4 message ") != null);
}
