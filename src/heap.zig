//! The allocator of the server, fts and the app.
//!
//! Normally this is std.heap.smp_allocator and std.heap.page_allocator, with
//! nothing added. Built with -Dleak-check=true both become `Census` over a
//! std.heap.DebugAllocator:
//!
//! - DebugAllocator finds double frees and frees of the wrong size, and at the
//!   end says what was never freed. But a server is meant not to end, and most
//!   of its memory is in arenas, which free everything at once. So:
//! - Census counts what is alive per call stack, all the time. With
//!   AGENT_LEAK_DIR set, a thread writes the counts there (`start`). A leak is
//!   a call stack whose live bytes keep growing under a steady load, and the
//!   counts say which one while the process runs (tools/soak/leakdiff.py).
//!
//! Slow and wasteful, on purpose: not for real use.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const leak_check: bool = @import("heap_options").leak_check;

pub const gpa: Allocator = if (leak_check) .{ .ptr = undefined, .vtable = &Census.vtable } else std.heap.smp_allocator;
pub const page: Allocator = if (leak_check) gpa else std.heap.page_allocator;

const frames = 24;

pub const Totals = struct {
    live_bytes: u64 = 0,
    live_count: u64 = 0,
    /// Allocations since the start.
    total: u64 = 0,
    sites: u64 = 0,
};

const Census = struct {
    const Debug = std.heap.DebugAllocator(.{ .thread_safe = true, .stack_trace_frames = 8, .safety = true });
    var debug: Debug = .{};

    const Site = struct {
        hash: u64,
        addrs: [frames]usize,
        n: u32,
        live_bytes: u64 = 0,
        live_count: u64 = 0,
        total: u64 = 0,
    };
    const Live = struct { len: usize, site: u32 };

    // Its own books are outside of what it counts.
    const meta = std.heap.smp_allocator;
    var lock: Io.Mutex = .init;
    var sites: std.ArrayList(Site) = .empty;
    var site_index: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    var live: std.AutoHashMapUnmanaged(usize, Live) = .empty;
    var counts: Totals = .{};

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn locked() void {
        Io.Threaded.mutexLockUncancelable(&lock);
    }
    fn unlocked() void {
        Io.Threaded.mutexUnlock(&lock);
    }

    /// Where the caller is. Out of the lock (it may read debug information).
    fn capture(ra: usize, buf: *[frames]usize) u32 {
        const st = std.debug.captureCurrentStackTrace(.{ .first_address = ra }, buf);
        const n = @min(st.return_addresses.len, frames);
        if (n > 0) return @intCast(n);
        buf[0] = ra;
        return 1;
    }

    fn siteOf(addrs: *const [frames]usize, n: u32) ?u32 {
        const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(addrs[0..n]));
        const got = site_index.getOrPut(meta, hash) catch return null;
        if (got.found_existing) return got.value_ptr.*;
        const i: u32 = @intCast(sites.items.len);
        sites.append(meta, .{ .hash = hash, .addrs = addrs.*, .n = n }) catch {
            _ = site_index.remove(hash);
            return null;
        };
        got.value_ptr.* = i;
        counts.sites += 1;
        return i;
    }

    fn noteAlloc(ptr: [*]u8, len: usize, addrs: *const [frames]usize, n: u32) void {
        locked();
        defer unlocked();
        const site = siteOf(addrs, n) orelse return;
        live.put(meta, @intFromPtr(ptr), .{ .len = len, .site = site }) catch return;
        const s = &sites.items[site];
        s.live_bytes += len;
        s.live_count += 1;
        s.total += 1;
        counts.live_bytes += len;
        counts.live_count += 1;
        counts.total += 1;
    }

    fn noteFree(ptr: usize) void {
        locked();
        defer unlocked();
        const old = live.fetchRemove(ptr) orelse return;
        const s = &sites.items[old.value.site];
        s.live_bytes -|= old.value.len;
        s.live_count -|= 1;
        counts.live_bytes -|= old.value.len;
        counts.live_count -|= 1;
    }

    fn noteResize(old: usize, new: usize, len: usize) void {
        locked();
        defer unlocked();
        const was = live.fetchRemove(old) orelse return;
        live.put(meta, new, .{ .len = len, .site = was.value.site }) catch return;
        const s = &sites.items[was.value.site];
        s.live_bytes = s.live_bytes -| was.value.len + len;
        counts.live_bytes = counts.live_bytes -| was.value.len + len;
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const ptr = debug.allocator().rawAlloc(len, alignment, ra) orelse return null;
        var addrs: [frames]usize = @splat(0);
        const n = capture(ra, &addrs);
        noteAlloc(ptr, len, &addrs, n);
        return ptr;
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        if (!debug.allocator().rawResize(memory, alignment, new_len, ra)) return false;
        noteResize(@intFromPtr(memory.ptr), @intFromPtr(memory.ptr), new_len);
        return true;
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const ptr = debug.allocator().rawRemap(memory, alignment, new_len, ra) orelse return null;
        noteResize(@intFromPtr(memory.ptr), @intFromPtr(ptr), new_len);
        return ptr;
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        noteFree(@intFromPtr(memory.ptr));
        debug.allocator().rawFree(memory, alignment, ra);
    }

    /// The sites, copied (the caller frees it with `meta`).
    fn snapshot(t: *Totals) []Site {
        locked();
        defer unlocked();
        t.* = counts;
        return meta.dupe(Site, sites.items) catch &.{};
    }
};

/// What is alive now, of all call stacks (leak_check only).
pub fn totals() Totals {
    if (!leak_check) return .{};
    Census.locked();
    defer Census.unlocked();
    return Census.counts;
}

var dir_path: []const u8 = "";
var every_seconds: u32 = 60;
var started_ms: i64 = 0;
var canary = false;

/// With AGENT_LEAK_DIR set, in a leak-check build: every AGENT_LEAK_EVERY
/// seconds (60), census-<pid>.csv gets a line and sites-<pid>.txt is written
/// again. When the file `symbolize` in that folder holds a new number, also
/// sym-<pid>-<number>.txt: each site's call stack in words, as reading the
/// debug information takes a while and much memory (the "at the end" part).
pub fn start(io: Io, environ: *const std.process.Environ.Map) void {
    if (!leak_check) return;
    dir_path = environ.get("AGENT_LEAK_DIR") orelse return;
    if (environ.get("AGENT_LEAK_EVERY")) |v| every_seconds = std.fmt.parseInt(u32, v, 10) catch every_seconds;
    canary = environ.get("AGENT_LEAK_CANARY") != null;
    started_ms = Io.Clock.real.now(io).toMilliseconds();
    const t = std.Thread.spawn(.{}, dumpLoop, .{io}) catch return;
    t.detach();
}

fn pid() u32 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return @intCast(std.c.getpid());
}

fn dumpLoop(io: Io) void {
    var seen: u64 = 0;
    var elapsed: u32 = 0;
    while (true) {
        io.sleep(.fromSeconds(5), .awake) catch return;
        elapsed += 5;
        if (elapsed >= every_seconds) {
            elapsed = 0;
            if (canary) canaryLeak();
            dump(io) catch |err| std.log.warn("leak census: {t}", .{err});
        }
        const asked = askedSymbols(io) orelse continue;
        if (asked != seen) {
            seen = asked;
            symbolize(io, asked, "sym") catch |err| std.log.warn("leak census: {t}", .{err});
        }
    }
}

fn askedSymbols(io: Io) ?u64 {
    var path_buf: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/symbolize", .{dir_path}) catch return null;
    var buf: [32]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, path, &buf) catch return null;
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n\t"), 10) catch null;
}

fn dump(io: Io) !void {
    var t: Totals = .{};
    const list = Census.snapshot(&t);
    defer Census.meta.free(list);
    var path_buf: [1024]u8 = undefined;
    const now_s = @divTrunc(Io.Clock.real.now(io).toMilliseconds() - started_ms, 1000);
    var buf: [64 * 1024]u8 = undefined;

    const csv = try std.fmt.bufPrint(&path_buf, "{s}/census-{d}.csv", .{ dir_path, pid() });
    const cf = try Io.Dir.cwd().createFile(io, csv, .{ .truncate = false });
    defer cf.close(io);
    const size = try cf.length(io);
    var cw = cf.writer(io, &buf);
    try cw.seekTo(size);
    if (size == 0) try cw.interface.writeAll("t_s,live_bytes,live_count,total_allocs,sites\n");
    try cw.interface.print("{d},{d},{d},{d},{d}\n", .{ now_s, t.live_bytes, t.live_count, t.total, t.sites });
    try cw.interface.flush();

    // every site: tools/soak/leakdiff.py compares them over time
    const name = try std.fmt.bufPrint(&path_buf, "{s}/sites-{d}.txt", .{ dir_path, pid() });
    const sf = try Io.Dir.cwd().createFile(io, name, .{ .truncate = false });
    defer sf.close(io);
    const at = try sf.length(io);
    var sw = sf.writer(io, &buf);
    try sw.seekTo(at);
    try sw.interface.print("@ {d}\n", .{now_s});
    for (list) |s| {
        if (s.live_bytes == 0) continue;
        try sw.interface.print("{x} {d} {d} {d}\n", .{ s.hash, s.live_bytes, s.live_count, s.total });
    }
    try sw.interface.flush();
}

/// The soak's positive control (AGENT_LEAK_CANARY=1): a leak on purpose, at each
/// dump. If the report does not name this function, its "no leak" means nothing.
noinline fn canaryLeak() void {
    const m = gpa.alloc(u8, 1024) catch return;
    @memset(m, 0xCA);
}

/// Each site's stack in words.
fn symbolize(io: Io, number: u64, kind: []const u8) !void {
    var t: Totals = .{};
    const list = Census.snapshot(&t);
    defer Census.meta.free(list);
    var path_buf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}-{d}-{d}.txt", .{ dir_path, kind, pid(), number });
    const f = try Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var w = f.writer(io, &buf);
    try w.interface.print("live {d} bytes in {d} allocations, {d} sites\n", .{ t.live_bytes, t.live_count, t.sites });
    std.mem.sort(Census.Site, list, {}, struct {
        fn more(_: void, a: Census.Site, b: Census.Site) bool {
            return a.live_bytes > b.live_bytes;
        }
    }.more);
    const term: Io.Terminal = .{ .writer = &w.interface, .mode = .no_color };
    for (list) |*s| {
        try w.interface.print("=== {x} {d} {d} {d}\n", .{ s.hash, s.live_bytes, s.live_count, s.total });
        const st: std.debug.StackTrace = .{ .return_addresses = s.addrs[0..s.n], .skipped = .none };
        std.debug.writeStackTrace(&st, term) catch {};
    }
    try w.interface.flush();
}

/// The file `quit` is in AGENT_LEAK_DIR: end in order, with a report (`finish`).
pub fn quitAsked(io: Io) bool {
    if (!leak_check or dir_path.len == 0) return false;
    var path_buf: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/quit", .{dir_path}) catch return false;
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A process that ends in order, after it freed what it owns: what is still
/// alive was never freed. Written to exit-<pid>-0.txt (with AGENT_LEAK_DIR)
/// and, when short enough to read, said by DebugAllocator itself on stderr.
/// Returns the allocations still alive.
pub fn finish(io: Io) u64 {
    if (!leak_check) return 0;
    if (dir_path.len > 0) symbolize(io, 0, "exit") catch |err| std.log.warn("leak census: {t}", .{err});
    const t = totals();
    std.log.info("leak check: {d} allocations ({d} bytes) still alive at exit", .{ t.live_count, t.live_bytes });
    if (t.live_count <= 200) _ = Census.debug.detectLeaks();
    return t.live_count;
}

test "the census follows allocations, resizes and frees" {
    if (!leak_check) return error.SkipZigTest;
    const before = totals();
    const a = try gpa.alloc(u8, 1000);
    var after = totals();
    try std.testing.expectEqual(before.live_bytes + 1000, after.live_bytes);
    try std.testing.expectEqual(before.live_count + 1, after.live_count);
    const b = try gpa.realloc(a, 5000);
    after = totals();
    try std.testing.expectEqual(before.live_bytes + 5000, after.live_bytes);
    try std.testing.expectEqual(before.live_count + 1, after.live_count);
    gpa.free(b);
    after = totals();
    try std.testing.expectEqual(before.live_bytes, after.live_bytes);
    try std.testing.expectEqual(before.live_count, after.live_count);
}

test "an arena freed gives back all it held" {
    if (!leak_check) return error.SkipZigTest;
    const before = totals();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    for (0..1000) |_| _ = try arena.allocator().alloc(u8, 500);
    try std.testing.expect(totals().live_bytes > before.live_bytes + 400_000);
    arena.deinit();
    try std.testing.expectEqual(before.live_bytes, totals().live_bytes);
}
