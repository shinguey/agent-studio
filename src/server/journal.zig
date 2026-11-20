//! The changes the chats of a workspace made to its folder's files with the
//! file tools (edit_file, write_file), while they work: each run is told,
//! at its next step, of what other chats changed (the files it read first),
//! folder_changes lists them, and a write_file over a file another chat
//! changed since this one read it is refused (the agent reads it again).
//!
//! In memory only (a worker's: one workspace). It stays small:
//! - the list keeps what some run has not caught up with, at most
//!   `max_recent` entries;
//! - per path, the latest change stays as long as runs go on (the write
//!   check needs it): its size is the number of files changed, not of changes;
//! - all of it goes when no run is left.
//!
//! Commands (bash), the user and other programs change files too: those are
//! not recorded (yet).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { edited, written };

pub const Change = struct {
    seq: u64,
    chat: u32,
    /// The chat its subagent tree started from (a tree is one work).
    top: u32,
    path: []const u8,
    kind: Kind,
    /// Wall clock, ms.
    at: i64,
    /// Its tool call's message in that chat (the diff is there).
    msg: u32,
};

/// Entries kept in the list at most (the oldest go).
pub const max_recent = 5000;

pub const Journal = struct {
    gpa: Allocator,
    /// The paths (freed by `clear`).
    arena: std.heap.ArenaAllocator,
    recent: std.ArrayList(Change) = .empty,
    latest: std.StringHashMapUnmanaged(Change) = .empty,
    /// The last change's number (never goes back, even after `clear`).
    seq: u64 = 0,

    pub fn init(gpa: Allocator) Journal {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(j: *Journal) void {
        j.recent.deinit(j.gpa);
        j.latest.deinit(j.gpa);
        j.arena.deinit();
    }

    pub fn record(j: *Journal, chat: u32, top: u32, path0: []const u8, kind: Kind, at: i64, msg: u32) void {
        const path = j.arena.allocator().dupe(u8, path0) catch return;
        j.seq += 1;
        const c: Change = .{ .seq = j.seq, .chat = chat, .top = top, .path = path, .kind = kind, .at = at, .msg = msg };
        j.latest.put(j.gpa, path, c) catch {};
        j.recent.append(j.gpa, c) catch return;
        if (j.recent.items.len > max_recent) {
            const extra = j.recent.items.len - max_recent;
            std.mem.copyForwards(Change, j.recent.items, j.recent.items[extra..]);
            j.recent.shrinkRetainingCapacity(max_recent);
        }
    }

    /// The entries every run has caught up with (`min_seen`) go.
    pub fn trim(j: *Journal, min_seen: u64) void {
        var k: usize = 0;
        while (k < j.recent.items.len and j.recent.items[k].seq <= min_seen) k += 1;
        if (k == 0) return;
        std.mem.copyForwards(Change, j.recent.items, j.recent.items[k..]);
        j.recent.shrinkRetainingCapacity(j.recent.items.len - k);
    }

    /// No run is left: nobody needs any of it.
    pub fn clear(j: *Journal) void {
        if (j.latest.count() == 0 and j.recent.items.len == 0) return;
        j.recent.clearAndFree(j.gpa);
        j.latest.clearAndFree(j.gpa);
        _ = j.arena.reset(.free_all);
    }

    pub fn latestOf(j: *const Journal, path: []const u8) ?Change {
        return j.latest.get(path);
    }

    /// The oldest seq the list still has (what is before it went).
    pub fn firstSeq(j: *const Journal) u64 {
        return if (j.recent.items.len > 0) j.recent.items[0].seq else j.seq + 1;
    }
};

/// A tool's path as the journal keys it: forward slashes, no "./" at the
/// start, no "/" at the end.
pub fn normPath(a: Allocator, p0: []const u8) []const u8 {
    var p = std.mem.trim(u8, p0, " \t\r\n");
    const out = a.dupe(u8, p) catch return p;
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    p = out;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    return std.mem.trimEnd(u8, p, "/");
}

test "the journal: latest per path, trimmed behind the runs, capped, cleared" {
    var j: Journal = .init(std.testing.allocator);
    defer j.deinit();
    j.record(1, 1, "src/a.zig", .edited, 10, 3);
    j.record(2, 2, "src/b.zig", .written, 20, 4);
    j.record(2, 2, "src/a.zig", .edited, 30, 6);
    try std.testing.expectEqual(@as(u64, 3), j.seq);
    try std.testing.expectEqual(@as(u32, 2), j.latestOf("src/a.zig").?.chat);
    try std.testing.expectEqual(@as(usize, 3), j.recent.items.len);
    // every run has seen the first two
    j.trim(2);
    try std.testing.expectEqual(@as(usize, 1), j.recent.items.len);
    try std.testing.expectEqual(@as(u64, 3), j.firstSeq());
    // the latest change of a path stays
    try std.testing.expectEqual(@as(u64, 2), j.latestOf("src/b.zig").?.seq);
    // a long run of changes: the list keeps the last max_recent
    for (0..max_recent + 10) |_| j.record(3, 3, "gen/x.txt", .written, 40, 7);
    try std.testing.expectEqual(@as(usize, max_recent), j.recent.items.len);
    try std.testing.expectEqual(j.seq, j.recent.items[j.recent.items.len - 1].seq);
    j.clear();
    try std.testing.expectEqual(@as(usize, 0), j.recent.items.len);
    try std.testing.expect(j.latestOf("src/a.zig") == null);
    // the numbers go on
    j.record(1, 1, "c", .edited, 50, 1);
    try std.testing.expectEqual(@as(u64, 3 + max_recent + 10 + 1), j.seq);
}

test "paths as the journal keys them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("src/a.zig", normPath(a, "./src\\a.zig"));
    try std.testing.expectEqualStrings("docs", normPath(a, " docs/ "));
}
