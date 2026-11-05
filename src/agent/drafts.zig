//! The unsent texts of the prompt box, by chat, kept on disk so they
//! survive a restart: %LOCALAPPDATA%\AgentStudio\drafts.json (beside the log).
//!
//! Chat ids are those of one server log, so the drafts are filed by the log
//! id of the server's hello: another server, or a server that started a new
//! log, never gets a draft of a chat that is not its own. The in-process
//! server (log id "memory") starts afresh at every run: its drafts stay in
//! memory.

const std = @import("std");
const Io = std.Io;

const Entry = struct { chat: u32, text: []const u8 };
const LogDrafts = struct { log: []const u8, drafts: []const Entry };
const FileData = struct { logs: []const LogDrafts = &.{} };

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// "" : nothing is saved.
    path: []const u8 = "",
    /// The drafts of the other logs, as read (written back unchanged).
    others: std.ArrayList(LogDrafts) = .empty,
    /// The server log the map is for ("": none yet).
    log: []const u8 = "",
    map: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    dirty: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) Store {
        var s: Store = .{ .gpa = gpa, .io = io };
        s.path = if (environ.get("LOCALAPPDATA")) |base|
            std.fs.path.join(gpa, &.{ base, "AgentStudio", "drafts.json" }) catch ""
        else
            "drafts.json";
        if (s.path.len == 0) return s;
        const text = Io.Dir.cwd().readFileAlloc(io, s.path, gpa, .limited(16 << 20)) catch |err| {
            if (err != error.FileNotFound) std.log.warn("drafts: cannot read {s}: {t}", .{ s.path, err });
            return s;
        };
        const data = std.json.parseFromSliceLeaky(FileData, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
            std.log.warn("drafts: {s} is not valid ({t}); starting without drafts", .{ s.path, err });
            return s;
        };
        s.others.appendSlice(gpa, data.logs) catch {};
        return s;
    }

    fn persistent(log: []const u8) bool {
        return log.len > 0 and !std.mem.eql(u8, log, "memory");
    }

    /// The server's log is `log_id` (from its hello): its drafts come in, the
    /// ones of the log before are filed away.
    pub fn useLog(s: *Store, log_id: []const u8) void {
        if (std.mem.eql(u8, s.log, log_id)) return;
        // the log before: back with the others
        if (persistent(s.log)) {
            if (s.collect()) |cur| s.others.append(s.gpa, cur) catch {};
        }
        s.map.clearRetainingCapacity();
        s.log = s.gpa.dupe(u8, log_id) catch "";
        if (!persistent(s.log)) return;
        var i: usize = 0;
        while (i < s.others.items.len) : (i += 1) {
            const l = s.others.items[i];
            if (!std.mem.eql(u8, l.log, log_id)) continue;
            for (l.drafts) |e| if (e.text.len > 0) s.map.put(s.gpa, e.chat, e.text) catch {};
            _ = s.others.orderedRemove(i);
            break;
        }
    }

    pub fn get(s: *const Store, chat: u32) ?[]const u8 {
        return s.map.get(chat);
    }

    /// The draft of `chat` ("": none).
    pub fn set(s: *Store, chat: u32, text: []const u8) void {
        if (text.len == 0) {
            if (s.map.remove(chat)) s.dirty = true;
            return;
        }
        if (s.map.get(chat)) |old| if (std.mem.eql(u8, old, text)) return;
        const copy = s.gpa.dupe(u8, text) catch return;
        s.map.put(s.gpa, chat, copy) catch return;
        s.dirty = true;
    }

    fn collect(s: *Store) ?LogDrafts {
        if (s.map.count() == 0) return null;
        const entries = s.gpa.alloc(Entry, s.map.count()) catch return null;
        var it = s.map.iterator();
        var n: usize = 0;
        while (it.next()) |kv| : (n += 1) entries[n] = .{ .chat = kv.key_ptr.*, .text = kv.value_ptr.* };
        std.mem.sort(Entry, entries, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.chat < b.chat;
            }
        }.lt);
        return .{ .log = s.log, .drafts = entries };
    }

    /// Writes the file when something changed (a new file, then renamed:
    /// never half written).
    pub fn save(s: *Store) void {
        if (!s.dirty or s.path.len == 0) return;
        s.dirty = false;
        if (!persistent(s.log)) return;
        var logs: std.ArrayList(LogDrafts) = .empty;
        logs.appendSlice(s.gpa, s.others.items) catch return;
        if (s.collect()) |cur| logs.append(s.gpa, cur) catch return;
        const json = std.json.Stringify.valueAlloc(s.gpa, FileData{ .logs = logs.items }, .{ .whitespace = .indent_1 }) catch return;
        const cwd = Io.Dir.cwd();
        if (std.fs.path.dirname(s.path)) |dir| cwd.createDirPath(s.io, dir) catch {};
        const tmp = std.fmt.allocPrint(s.gpa, "{s}.new", .{s.path}) catch return;
        const f = cwd.createFile(s.io, tmp, .{}) catch |err| {
            std.log.warn("drafts: cannot write {s}: {t}", .{ tmp, err });
            return;
        };
        f.writeStreamingAll(s.io, json) catch |err| {
            f.close(s.io);
            std.log.warn("drafts: cannot write {s}: {t}", .{ tmp, err });
            return;
        };
        f.close(s.io);
        cwd.rename(tmp, cwd, s.path, s.io) catch |err| std.log.warn("drafts: cannot replace {s}: {t}", .{ s.path, err });
    }
};
