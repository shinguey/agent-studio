//! What changes in a workspace's folder while its chats work, whoever does
//! it (a command, the user's editor, another program): the journal records
//! it (journal.zig).
//!
//! - Windows: ReadDirectoryChangesW on the whole tree, on a thread of its own
//!   (one handle, however big the folder: the system keeps the list).
//! - Linux: inotify, a watch per folder (the ignored ones left out: .git,
//!   node_modules, build folders...), new folders added as they come; at
//!   most `max_dirs` (inotify's limit is the system's, often 8192 or more):
//!   past that, the deeper folders are not watched (`partial`).
//! - Elsewhere: `start` gives null.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const Action = enum { added, removed, modified, renamed_from, renamed_to, overflow };

/// A change the system reported: its path relative to the folder, with "/".
pub const Event = struct { action: Action, path: []const u8 };

pub const supported = builtin.os.tag == .windows or builtin.os.tag == .linux;

/// Folders watched at most (Linux).
pub const max_dirs = 20_000;

pub const Watcher = struct {
    gpa: Allocator,
    io: std.Io,
    root: []const u8,
    /// Windows: the folder's handle.
    handle: ?*anyopaque = null,
    /// Linux: inotify's fd, and each watch's folder (relative, "" the root).
    fd: i32 = -1,
    dirs: std.AutoHashMapUnmanaged(i32, []const u8) = .empty,
    /// Not every folder is watched (too many).
    partial: bool = false,
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    lock: std.atomic.Mutex = .unlocked,
    /// What came since the last `take` (paths in `gpa`).
    events: std.ArrayList(Event) = .empty,

    /// Watches `root` (absolute), or null (not here, or it cannot).
    pub fn start(gpa: Allocator, io: std.Io, root: []const u8) ?*Watcher {
        if (!supported) return null;
        const w = gpa.create(Watcher) catch return null;
        w.* = .{ .gpa = gpa, .io = io, .root = gpa.dupe(u8, root) catch {
            gpa.destroy(w);
            return null;
        } };
        const ok = switch (builtin.os.tag) {
            .windows => w.openWindows(),
            .linux => w.openLinux(),
            else => false,
        };
        if (!ok) {
            w.free();
            return null;
        }
        w.thread = std.Thread.spawn(.{}, run, .{w}) catch {
            w.closeHandles();
            w.free();
            return null;
        };
        return w;
    }

    pub fn stop(w: *Watcher) void {
        w.stopping.store(true, .release);
        // Windows: the thread waits in ReadDirectoryChangesW: woken (Linux:
        // it polls, and sees `stopping` within a quarter of a second)
        if (builtin.os.tag == .windows) {
            _ = CancelSynchronousIo(w.thread.getHandle());
            if (w.handle) |h| _ = CancelIoEx(h, null);
        }
        w.thread.join();
        w.closeHandles();
        w.free();
    }

    fn closeHandles(w: *Watcher) void {
        switch (builtin.os.tag) {
            .windows => if (w.handle) |h| {
                _ = CloseHandle(h);
            },
            .linux => if (w.fd >= 0) {
                _ = linux.close(w.fd);
            },
            else => {},
        }
    }

    fn free(w: *Watcher) void {
        for (w.events.items) |e| w.gpa.free(e.path);
        w.events.deinit(w.gpa);
        var it = w.dirs.valueIterator();
        while (it.next()) |d| w.gpa.free(d.*);
        w.dirs.deinit(w.gpa);
        w.gpa.free(w.root);
        w.gpa.destroy(w);
    }

    /// What came since the last call (the caller frees each path with
    /// `gpa`, then the slice).
    pub fn take(w: *Watcher) []Event {
        w.acquire();
        defer w.lock.unlock();
        return w.events.toOwnedSlice(w.gpa) catch &.{};
    }

    fn acquire(w: *Watcher) void {
        while (!w.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn push(w: *Watcher, action: Action, path: []const u8) void {
        w.acquire();
        defer w.lock.unlock();
        // a burst nobody reads: bounded (one "overflow" says so)
        if (w.events.items.len >= max_queued) {
            w.gpa.free(path);
            if (w.events.items[w.events.items.len - 1].action != .overflow) {
                w.events.append(w.gpa, .{ .action = .overflow, .path = w.gpa.dupe(u8, "") catch return }) catch {};
            }
            return;
        }
        w.events.append(w.gpa, .{ .action = action, .path = path }) catch w.gpa.free(path);
    }

    fn run(w: *Watcher) void {
        switch (builtin.os.tag) {
            .windows => w.runWindows(),
            .linux => w.runLinux(),
            else => {},
        }
    }

    // ---------------------------------------------------------------- Windows

    fn openWindows(w: *Watcher) bool {
        const wide = std.unicode.utf8ToUtf16LeAllocZ(w.gpa, w.root) catch return false;
        defer w.gpa.free(wide);
        const h = CreateFileW(wide.ptr, FILE_LIST_DIRECTORY, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
        if (h == null or @intFromPtr(h) == std.math.maxInt(usize)) return false;
        w.handle = h;
        return true;
    }

    fn runWindows(w: *Watcher) void {
        var buf: [64 * 1024]u8 align(4) = undefined;
        while (!w.stopping.load(.acquire)) {
            var got: u32 = 0;
            const ok = ReadDirectoryChangesW(w.handle.?, &buf, buf.len, 1, notify_filter, &got, null, null);
            if (ok == 0 or w.stopping.load(.acquire)) return;
            // more changes than the buffer holds: the system dropped them
            if (got == 0) {
                w.push(.overflow, w.gpa.dupe(u8, "") catch continue);
                continue;
            }
            var off: usize = 0;
            while (off + 12 <= got) {
                const next = std.mem.readInt(u32, buf[off..][0..4], .little);
                const action = std.mem.readInt(u32, buf[off + 4 ..][0..4], .little);
                const len = std.mem.readInt(u32, buf[off + 8 ..][0..4], .little);
                const name_bytes = buf[off + 12 ..][0..@min(len, got - off - 12)];
                // (the name is not 2-aligned in the buffer)
                var units: [16 * 1024]u16 = undefined;
                const n16 = @min(name_bytes.len / 2, units.len);
                @memcpy(std.mem.sliceAsBytes(units[0..n16]), name_bytes[0 .. n16 * 2]);
                const name8 = std.unicode.utf16LeToUtf8Alloc(w.gpa, units[0..n16]) catch {
                    if (next == 0) break;
                    off += next;
                    continue;
                };
                for (name8) |*ch| {
                    if (ch.* == '\\') ch.* = '/';
                }
                const a: Action = switch (action) {
                    1 => .added,
                    2 => .removed,
                    4 => .renamed_from,
                    5 => .renamed_to,
                    else => .modified,
                };
                w.push(a, name8);
                if (next == 0) break;
                off += next;
            }
        }
    }

    // ---------------------------------------------------------------- Linux

    const in_mask: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MODIFY | linux.IN.CLOSE_WRITE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.ONLYDIR;

    fn openLinux(w: *Watcher) bool {
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return false;
        w.fd = @intCast(rc);
        w.addTree("");
        if (w.dirs.count() == 0) {
            _ = linux.close(w.fd);
            w.fd = -1;
            return false;
        }
        return true;
    }

    /// A watch on the folder `rel` (relative; "" the root) and its folders.
    fn addTree(w: *Watcher, rel: []const u8) void {
        if (w.dirs.count() >= max_dirs) {
            w.partial = true;
            return;
        }
        const abs = (if (rel.len == 0) std.fmt.allocPrintSentinel(w.gpa, "{s}", .{w.root}, 0) else std.fmt.allocPrintSentinel(w.gpa, "{s}/{s}", .{ w.root, rel }, 0)) catch return;
        defer w.gpa.free(abs);
        const rc = linux.inotify_add_watch(w.fd, abs.ptr, in_mask);
        if (linux.errno(rc) != .SUCCESS) {
            // (ENOSPC: the system's limit of watches)
            w.partial = true;
            return;
        }
        const wd: i32 = @intCast(rc);
        const owned = w.gpa.dupe(u8, rel) catch return;
        if (w.dirs.fetchPut(w.gpa, wd, owned) catch null) |old| w.gpa.free(old.value);
        var dir = std.Io.Dir.cwd().openDir(w.io, abs, .{ .iterate = true }) catch return;
        defer dir.close(w.io);
        var it = dir.iterate();
        while (it.next(w.io) catch null) |e| {
            if (e.kind != .directory) continue;
            const sub = (if (rel.len == 0) w.gpa.dupe(u8, e.name) else std.fmt.allocPrint(w.gpa, "{s}/{s}", .{ rel, e.name })) catch continue;
            defer w.gpa.free(sub);
            if (ignored(sub)) continue;
            w.addTree(sub);
        }
    }

    fn runLinux(w: *Watcher) void {
        var buf: [64 * 1024]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (!w.stopping.load(.acquire)) {
            var fds = [_]linux.pollfd{.{ .fd = w.fd, .events = linux.POLL.IN }};
            const pr = linux.poll(&fds, 1, 250);
            if (w.stopping.load(.acquire)) return;
            if (linux.errno(pr) != .SUCCESS or pr == 0) continue;
            const rc = linux.read(w.fd, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) continue;
            var off: usize = 0;
            while (off + @sizeOf(linux.inotify_event) <= rc) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[off]));
                off += @sizeOf(linux.inotify_event) + ev.len;
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) {
                    w.push(.overflow, w.gpa.dupe(u8, "") catch continue);
                    continue;
                }
                if (ev.mask & linux.IN.IGNORED != 0) {
                    if (w.dirs.fetchRemove(ev.wd)) |old| w.gpa.free(old.value);
                    continue;
                }
                const dir = w.dirs.get(ev.wd) orelse continue;
                const name = ev.getName() orelse continue;
                const path = (if (dir.len == 0) w.gpa.dupe(u8, name) else std.fmt.allocPrint(w.gpa, "{s}/{s}", .{ dir, name })) catch continue;
                if (ignored(path)) {
                    w.gpa.free(path);
                    continue;
                }
                if (ev.mask & linux.IN.ISDIR != 0) {
                    // a new folder: watched too (what it already holds is not news)
                    if (ev.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0) w.addTree(path);
                    w.gpa.free(path);
                    continue;
                }
                const a: Action = if (ev.mask & linux.IN.CREATE != 0)
                    .added
                else if (ev.mask & linux.IN.DELETE != 0)
                    .removed
                else if (ev.mask & linux.IN.MOVED_FROM != 0)
                    .renamed_from
                else if (ev.mask & linux.IN.MOVED_TO != 0)
                    .renamed_to
                else
                    .modified;
                w.push(a, path);
            }
        }
    }
};

/// Events kept for the worker at most (it takes them at each tick).
const max_queued = 20_000;

/// Paths that are not news: tools' and builds' own folders, editors'
/// scratch files. (Their changes are not recorded.)
pub fn ignored(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        for ([_][]const u8{ ".git", "node_modules", "zig-out", ".zig-cache", "zig-cache", "__pycache__", ".venv", "venv", ".mypy_cache", ".pytest_cache", ".idea", ".vs", ".vscode", "target", "dist", "build", ".next", ".cache" }) |skip| {
            if (std.mem.eql(u8, seg, skip)) return true;
        }
    }
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, "~") or std.mem.endsWith(u8, base, ".swp") or std.mem.endsWith(u8, base, ".swx") or std.ascii.endsWithIgnoreCase(base, ".tmp")) return true;
    // (Windows' ReplaceFile writes "~RF1a2b.TMP" next to the file)
    if (std.mem.startsWith(u8, base, ".#") or std.mem.startsWith(u8, base, "~$") or std.mem.startsWith(u8, base, "~RF")) return true;
    // the file tools' own scratch file (tools.zig: written, then renamed over)
    if (std.mem.indexOf(u8, base, ".agent-tmp-") != null) return true;
    return false;
}

const FILE_LIST_DIRECTORY: u32 = 0x0001;
const FILE_SHARE_READ: u32 = 0x1;
const FILE_SHARE_WRITE: u32 = 0x2;
const FILE_SHARE_DELETE: u32 = 0x4;
const OPEN_EXISTING: u32 = 3;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x02000000;
// file and folder names, size, last write
const notify_filter: u32 = 0x1 | 0x2 | 0x8 | 0x10;

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn ReadDirectoryChangesW(dir: *anyopaque, buf: *anyopaque, len: u32, subtree: i32, filter: u32, returned: *u32, overlapped: ?*anyopaque, routine: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CancelSynchronousIo(thread: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(handle: *anyopaque, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(handle: *anyopaque) callconv(.winapi) i32;

test "ignored paths" {
    try std.testing.expect(ignored("node_modules/x/y.js"));
    try std.testing.expect(ignored("a/.git/index"));
    try std.testing.expect(ignored("src/.main.zig.swp"));
    try std.testing.expect(!ignored("src/main.zig"));
    try std.testing.expect(!ignored("docs/building.md"));
    try std.testing.expect(ignored("src/.a.zig.agent-tmp-3f2a"));
}

test "the watcher sees a file written, renamed and removed, in a folder made after it started" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    try tmp.dir.createDirPath(io, "old");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const w = Watcher.start(gpa, io, root) orelse return error.NoWatcher;
    defer w.stop();
    try tmp.dir.writeFile(io, .{ .sub_path = "old/x.txt", .data = "x" });
    try tmp.dir.createDirPath(io, "sub");
    // (Linux: the new folder's watch comes with its news)
    try io.sleep(.fromMilliseconds(400), .awake);
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "one" });
    try tmp.dir.rename("sub/a.txt", tmp.dir, "sub/b.txt", io);
    try tmp.dir.deleteFile(io, "sub/b.txt");
    try tmp.dir.createDirPath(io, "node_modules");
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/skip.js", .data = "" });
    var seen_old = false;
    var seen_add = false;
    var seen_rename = false;
    var seen_remove = false;
    var seen_ignored = false;
    for (0..100) |_| {
        try io.sleep(.fromMilliseconds(30), .awake);
        const evs = w.take();
        defer {
            for (evs) |e| gpa.free(e.path);
            gpa.free(evs);
        }
        for (evs) |e| {
            if (std.mem.eql(u8, e.path, "old/x.txt")) seen_old = true;
            if (e.action == .added and std.mem.eql(u8, e.path, "sub/a.txt")) seen_add = true;
            if (e.action == .renamed_to and std.mem.eql(u8, e.path, "sub/b.txt")) seen_rename = true;
            if (e.action == .removed and std.mem.eql(u8, e.path, "sub/b.txt")) seen_remove = true;
            if (std.mem.startsWith(u8, e.path, "node_modules/")) seen_ignored = true;
        }
        if (seen_old and seen_add and seen_rename and seen_remove) break;
    }
    try std.testing.expect(seen_old);
    try std.testing.expect(seen_add);
    try std.testing.expect(seen_rename);
    try std.testing.expect(seen_remove);
    // (Windows reports ignored folders too: the worker drops them)
    if (builtin.os.tag == .linux) try std.testing.expect(!seen_ignored);
}
