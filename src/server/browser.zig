//! Pages built by JavaScript, for web_fetch: a headless browser driven over
//! the Chrome DevTools Protocol (CDP), one per page (a fresh profile each
//! time: no cookies, nothing kept).
//!
//! Two kinds:
//! - Edge, Chrome or Chromium: `--headless=new --remote-debugging-port=0`
//!   with a temporary profile; its DevToolsActivePort file gives the address.
//! - Lightpanda (a headless browser for agents, written in Zig): `lightpanda
//!   serve` on a free port; with `--block-private-networks` when local
//!   addresses are not allowed (checked after DNS, where it connects).
//!
//! Every request the page makes (the page, its scripts, XHR / fetch, frames,
//! workers) is paused by the Fetch domain and let through only if its host is
//! not a local or LAN address (`Check`), unless the user allowed local ones.
//! The page is done at its load event plus a quiet network (no new request
//! for `quiet_ms`), or at the time limit; its HTML is then read.
//!
//! Chosen by AGENT_BROWSER (a program's path; "off" for none), else the
//! first found: Edge or Chrome on Windows; chromium, google-chrome,
//! microsoft-edge or lightpanda on PATH elsewhere.

const std = @import("std");
const heap = @import("heap");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ws = @import("ws");
const tools = @import("tools.zig");

pub const Kind = enum { chromium, lightpanda };

pub const Browser = struct {
    path: []const u8,
    kind: Kind,

    /// Its name for the agent ("msedge", "lightpanda").
    pub fn name(b: Browser) []const u8 {
        const base = std.fs.path.basename(b.path);
        return if (std.mem.endsWith(u8, base, ".exe")) base[0 .. base.len - 4] else base;
    }
};

/// Tests: Lightpanda without its own block of private networks (a test's
/// "public" page is on 127.0.0.1 too): the interception alone is tested.
pub var test_no_private_block = false;

/// The browser web_fetch uses (null: none; the worker sets it at start).
pub var configured: ?Browser = null;

/// The browser of AGENT_BROWSER, else the first one found.
pub fn fromEnv(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) void {
    configured = find(gpa, io, environ) catch null;
}

fn kindOf(path: []const u8) Kind {
    return if (std.ascii.findIgnoreCase(std.fs.path.basename(path), "lightpanda") != null) .lightpanda else .chromium;
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn find(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) !?Browser {
    if (environ.get("AGENT_BROWSER")) |v0| {
        const v = std.mem.trim(u8, v0, " \t\"");
        if (v.len == 0 or std.ascii.eqlIgnoreCase(v, "off") or std.ascii.eqlIgnoreCase(v, "none")) return null;
        if (std.mem.indexOfAny(u8, v, "/\\") != null) return .{ .path = try gpa.dupe(u8, v), .kind = kindOf(v) };
        if (try onPath(gpa, io, environ, v)) |p| return .{ .path = p, .kind = kindOf(p) };
        return null;
    }
    if (builtin.os.tag == .windows) {
        const roots = [_][]const u8{ "ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA" };
        const rels = [_][]const u8{ "Microsoft\\Edge\\Application\\msedge.exe", "Google\\Chrome\\Application\\chrome.exe", "Chromium\\Application\\chrome.exe" };
        for (rels) |rel| for (roots) |r| {
            const root = environ.get(r) orelse continue;
            const p = try std.fmt.allocPrint(gpa, "{s}\\{s}", .{ root, rel });
            if (exists(io, p)) return .{ .path = p, .kind = .chromium };
        };
        return null;
    }
    for ([_][]const u8{ "chromium", "chromium-browser", "google-chrome", "google-chrome-stable", "microsoft-edge", "lightpanda" }) |n| {
        if (try onPath(gpa, io, environ, n)) |p| return .{ .path = p, .kind = kindOf(p) };
    }
    return null;
}

fn onPath(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map, prog: []const u8) !?[]const u8 {
    const path = environ.get("PATH") orelse environ.get("Path") orelse return null;
    var it = std.mem.tokenizeScalar(u8, path, if (builtin.os.tag == .windows) ';' else ':');
    while (it.next()) |dir| {
        const p = try std.fs.path.join(gpa, &.{ dir, prog });
        if (exists(io, p)) return p;
        if (builtin.os.tag == .windows) {
            const e = try std.fmt.allocPrint(gpa, "{s}.exe", .{p});
            if (exists(io, e)) return e;
        }
    }
    return null;
}

/// Whether a request may go out: false for a local or LAN address the user
/// did not allow (web_fetch's rules).
pub const Check = struct {
    ctx: *anyopaque,
    allowed: *const fn (ctx: *anyopaque, gpa: Allocator, io: Io, url: []const u8) bool,
};

pub const Options = struct {
    /// The user allowed local and LAN addresses for this call.
    allow_local: bool,
    check: Check,
    /// The whole render (start, load, quiet), in milliseconds.
    budget_ms: i64 = 20_000,
    /// Quiet network after the load event.
    quiet_ms: i64 = 700,
    /// The most HTML read back.
    max_html: usize = 5 << 20,
    /// The environment of the browser (without the server's secrets).
    environ: ?*const std.process.Environ.Map = null,
};

pub const Rendered = struct {
    /// Where the page ended up (after redirects).
    url: []const u8,
    html: []const u8,
    /// Requests refused (local or LAN addresses).
    blocked: u32 = 0,
    /// The time limit came before the network was quiet.
    partial: bool = false,
};

pub const Error = error{
    BrowserDidNotStart,
    BrowserFailed,
    NavigationFailed,
    Canceled,
} || Allocator.Error;

/// `url` loaded in `b`, its scripts run; its HTML. `why` says what failed.
pub fn render(gpa: Allocator, io: Io, b: Browser, url: []const u8, opts: Options, why: *[]const u8) Error!Rendered {
    var proc = Proc.start(gpa, io, b, opts) catch |err| {
        why.* = std.fmt.allocPrint(gpa, "{s} did not start ({t})", .{ b.name(), err }) catch "the browser did not start";
        return error.BrowserDidNotStart;
    };
    defer proc.stop();
    const t0 = nowMs(io);
    var cdp = proc.connect(t0 + 10_000) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        why.* = std.fmt.allocPrint(gpa, "{s} did not open its DevTools port ({t})", .{ b.name(), err }) catch "the browser did not answer";
        return error.BrowserDidNotStart;
    };
    defer cdp.deinit();
    var page: PageState = .{ .gpa = gpa, .io = io, .cdp = cdp, .opts = opts, .kind = b.kind };
    return page.run(url, t0 + opts.budget_ms, why) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.NavigationFailed => error.NavigationFailed,
        else => {
            if (why.len == 0) why.* = std.fmt.allocPrint(gpa, "{s}: {t}", .{ b.name(), err }) catch "the browser failed";
            return error.BrowserFailed;
        },
    };
}

fn nowMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

// ---------------------------------------------------------------------------
//  The browser's process
// ---------------------------------------------------------------------------

const Proc = struct {
    gpa: Allocator,
    io: Io,
    kind: Kind,
    child: std.process.Child,
    kill: ?tools.KillHandle = null,
    /// Chromium: its temporary profile (removed at the end).
    profile: []const u8 = "",
    /// Lightpanda: the port it serves.
    port: u16 = 0,

    fn start(gpa: Allocator, io: Io, b: Browser, opts: Options) !Proc {
        var p: Proc = .{ .gpa = gpa, .io = io, .kind = b.kind, .child = undefined };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(gpa, b.path);
        switch (b.kind) {
            .chromium => {
                p.profile = try tempProfile(gpa, io, opts.environ);
                try argv.appendSlice(gpa, &.{
                    "--headless=new",
                    "--remote-debugging-port=0",
                    try std.fmt.allocPrint(gpa, "--user-data-dir={s}", .{p.profile}),
                    "--no-first-run",
                    "--no-default-browser-check",
                    "--disable-extensions",
                    "--disable-background-networking",
                    "--disable-component-update",
                    "--disable-sync",
                    "--disable-default-apps",
                    "--disable-gpu",
                    "--mute-audio",
                    "--no-pings",
                    "--hide-scrollbars",
                    // (no WebRTC to the LAN behind the requests' backs)
                    "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
                    "--disable-features=Translate,OptimizationHints,MediaRouter,AutofillServerCommunication",
                    "--window-size=1280,2000",
                });
                // (Chromium refuses to run as root without it)
                if (builtin.os.tag == .linux and std.os.linux.geteuid() == 0) try argv.append(gpa, "--no-sandbox");
                try argv.append(gpa, "about:blank");
            },
            .lightpanda => {
                p.port = try freePort(io);
                try argv.appendSlice(gpa, &.{ "serve", "--host", "127.0.0.1", "--port", try std.fmt.allocPrint(gpa, "{d}", .{p.port}), "--disable-metrics" });
                // checked where it connects (after DNS): no rebinding gap
                if (!opts.allow_local and !test_no_private_block) try argv.append(gpa, "--block-private-networks");
            },
        }
        p.child = try std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = opts.environ,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .start_suspended = builtin.os.tag == .windows,
            .create_no_window = true,
            .pgid = if (builtin.os.tag == .windows) null else 0,
        });
        p.kill = tools.KillHandle.init(&p.child);
        return p;
    }

    /// Kills it (and what it started), removes its profile.
    fn stop(p: *Proc) void {
        if (p.kill) |h| h.kill() else if (builtin.os.tag == .windows) {
            _ = TerminateProcess(p.child.id.?, 1);
        } else std.posix.kill(p.child.id.?, .KILL) catch {};
        _ = p.child.wait(p.io) catch {};
        if (p.kill) |h| h.deinit();
        if (p.profile.len > 0) {
            // (Windows: its files may stay locked a moment after it ends)
            for (0..20) |_| {
                Io.Dir.cwd().deleteTree(p.io, p.profile) catch {
                    p.io.sleep(.fromMilliseconds(100), .awake) catch {};
                    continue;
                };
                break;
            }
        }
    }

    /// The DevTools WebSocket, once the browser listens (by `deadline`).
    fn connect(p: *Proc, deadline: i64) !*Cdp {
        const io = p.io;
        // Edge's program starts the real browser and ends at once (code 0), so
        // an end says little until the port has had a moment to appear.
        var ended_at: ?i64 = null;
        while (true) {
            if (try p.endpoint()) |u| {
                if (ws.Client.connect(heap.gpa, io, u, "")) |client| {
                    return Cdp.init(io, client);
                } else |err| if (nowMs(io) > deadline) return err;
            }
            if (nowMs(io) > deadline) return error.Timeout;
            if (try p.exited()) {
                const now = nowMs(io);
                if (ended_at == null) ended_at = now;
                if (now - ended_at.? > 5000) return error.BrowserExited;
            }
            try io.sleep(.fromMilliseconds(50), .awake);
        }
    }

    /// Where its DevTools listen (null: not yet).
    fn endpoint(p: *Proc) !?ws.Url {
        switch (p.kind) {
            .lightpanda => return .{ .host = "127.0.0.1", .port = p.port, .path = "/" },
            .chromium => {
                // "<port>\n/devtools/browser/<id>"
                const file = try std.fs.path.join(p.gpa, &.{ p.profile, "DevToolsActivePort" });
                const text = Io.Dir.cwd().readFileAlloc(p.io, file, p.gpa, .limited(4096)) catch return null;
                var lines = std.mem.tokenizeAny(u8, text, "\r\n");
                const port_s = lines.next() orelse return null;
                const path = lines.next() orelse return null;
                const port = std.fmt.parseInt(u16, std.mem.trim(u8, port_s, " "), 10) catch return null;
                return .{ .host = "127.0.0.1", .port = port, .path = try p.gpa.dupe(u8, path) };
            },
        }
    }

    fn exited(p: *Proc) !bool {
        if (builtin.os.tag == .windows) {
            const WAIT_OBJECT_0 = 0;
            return WaitForSingleObject(p.child.id.?, 0) == WAIT_OBJECT_0;
        }
        // (elsewhere: not reaped here, the time limit ends the wait)
        return false;
    }
};

extern "kernel32" fn TerminateProcess(handle: *anyopaque, code: u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(handle: *anyopaque, ms: u32) callconv(.winapi) u32;

/// A free port of 127.0.0.1 (taken, then let go: the browser takes it).
fn freePort(io: Io) !u16 {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

/// A new empty folder in the system's temporary folder.
fn tempProfile(gpa: Allocator, io: Io, environ: ?*const std.process.Environ.Map) ![]const u8 {
    const base = blk: {
        if (environ) |e| {
            for ([_][]const u8{ "TEMP", "TMP", "TMPDIR" }) |n| if (e.get(n)) |v| if (v.len > 0) break :blk v;
        }
        break :blk if (builtin.os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";
    };
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const dir = try std.fmt.allocPrint(gpa, "{s}{c}agent-browser-{x}", .{ std.mem.trimEnd(u8, base, "/\\"), std.fs.path.sep, &raw });
    try Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

// ---------------------------------------------------------------------------
//  CDP: commands and their answers, events
// ---------------------------------------------------------------------------

const Cdp = struct {
    io: Io,
    client: *ws.Client,
    next_id: u32 = 1,
    reader: Io.Future(void) = undefined,
    lock: Io.Mutex = .init,
    /// Messages read, not handled yet (smp_allocator).
    inbox: std.ArrayList([]u8) = .empty,
    closed: std.atomic.Value(bool) = .init(false),

    fn init(io: Io, client: *ws.Client) !*Cdp {
        const c = try heap.gpa.create(Cdp);
        c.* = .{ .io = io, .client = client };
        // (big pages come as one message)
        c.client.conn.max_message = 64 << 20;
        c.reader = io.concurrent(readLoop, .{c}) catch |err| {
            client.close(heap.gpa);
            heap.gpa.destroy(c);
            return err;
        };
        return c;
    }

    fn deinit(c: *Cdp) void {
        const io = c.io;
        // (the browser is killed after: the read ends with the socket)
        c.client.stream.close(io);
        c.reader.cancel(io);
        for (c.inbox.items) |m| heap.gpa.free(m);
        c.inbox.deinit(heap.gpa);
        heap.gpa.destroy(c.client);
        heap.gpa.destroy(c);
    }

    fn readLoop(c: *Cdp) void {
        defer c.closed.store(true, .release);
        while (true) {
            const m = c.client.conn.readMessage(heap.gpa) catch return;
            c.lock.lockUncancelable(c.io);
            defer c.lock.unlock(c.io);
            c.inbox.append(heap.gpa, m) catch {
                heap.gpa.free(m);
                return;
            };
        }
    }

    /// The next message read (the caller frees it with smp_allocator).
    fn take(c: *Cdp) ?[]u8 {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        if (c.inbox.items.len == 0) return null;
        return c.inbox.orderedRemove(0);
    }

    /// Sends a command (`params`: a value for std.json); its id.
    fn send(c: *Cdp, gpa: Allocator, method: []const u8, params: anytype, session: ?[]const u8) !u32 {
        const id = c.next_id;
        c.next_id += 1;
        const P = @TypeOf(params);
        const msg = if (session) |s|
            try std.json.Stringify.valueAlloc(gpa, struct { id: u32, method: []const u8, params: P, sessionId: []const u8 }{ .id = id, .method = method, .params = params, .sessionId = s }, .{})
        else
            try std.json.Stringify.valueAlloc(gpa, struct { id: u32, method: []const u8, params: P }{ .id = id, .method = method, .params = params }, .{});
        c.client.conn.writeText(msg) catch return error.BrowserClosed;
        return id;
    }
};

/// A command without parameters ({}; an empty .{} would be written as []).
const no_params = struct {}{};

/// A message from the browser, parsed (in the page's arena).
const Msg = struct {
    id: ?u32 = null,
    method: ?[]const u8 = null,
    sessionId: ?[]const u8 = null,
    params: ?std.json.Value = null,
    result: ?std.json.Value = null,
    @"error": ?struct { code: i64 = 0, message: []const u8 = "" } = null,
};

fn str(v: ?std.json.Value, key: []const u8) ?[]const u8 {
    const o = switch (v orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return switch (o.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn obj(v: ?std.json.Value, key: []const u8) ?std.json.Value {
    const o = switch (v orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return o.get(key);
}

// ---------------------------------------------------------------------------
//  One page
// ---------------------------------------------------------------------------

const PageState = struct {
    gpa: Allocator,
    io: Io,
    cdp: *Cdp,
    opts: Options,
    kind: Kind,
    session: []const u8 = "",
    loaded: bool = false,
    load_ms: i64 = 0,
    last_request_ms: i64 = 0,
    blocked: u32 = 0,
    /// Interception works (Lightpanda: when it does not, its own block).
    intercepting: bool = true,
    crashed: bool = false,

    fn run(s: *PageState, url: []const u8, deadline: i64, why: *[]const u8) !Rendered {
        const gpa = s.gpa;
        // a tab, and a session of its own (flat)
        const created = try s.call("Target.createTarget", .{ .url = "about:blank" }, null, deadline, why);
        const target = str(created, "targetId") orelse return error.BadAnswer;
        const attached = try s.call("Target.attachToTarget", .{ .targetId = target, .flatten = true }, null, deadline, why);
        s.session = try gpa.dupe(u8, str(attached, "sessionId") orelse return error.BadAnswer);
        // every request paused, then checked (the page's and its frames' and workers')
        const all = [_]struct { urlPattern: []const u8 }{.{ .urlPattern = "*" }};
        if (s.call("Fetch.enable", .{ .patterns = all }, s.session, deadline, why)) |_| {} else |err| switch (err) {
            error.CommandFailed => {
                // (Lightpanda without it: its --block-private-networks does it)
                if (s.kind != .lightpanda or s.opts.allow_local) return err;
                s.intercepting = false;
                why.* = "";
            },
            else => return err,
        }
        _ = try s.call("Page.enable", no_params, s.session, deadline, why);
        if (s.call("Target.setAutoAttach", .{ .autoAttach = true, .waitForDebuggerOnStart = true, .flatten = true }, s.session, deadline, why)) |_| {} else |err| switch (err) {
            error.CommandFailed => why.* = "",
            else => return err,
        }
        // no downloads (Chromium; others ignore it)
        if (s.call("Browser.setDownloadBehavior", .{ .behavior = "deny" }, null, deadline, why)) |_| {} else |err| switch (err) {
            error.CommandFailed => why.* = "",
            else => return err,
        }
        const nav = try s.call("Page.navigate", .{ .url = url }, s.session, deadline, why);
        if (str(nav, "errorText")) |e| if (e.len > 0) {
            why.* = try std.fmt.allocPrint(gpa, "the browser could not load it: {s}", .{e});
            return error.NavigationFailed;
        };
        // loaded, then quiet (or the time limit: what is there)
        var partial = false;
        while (true) {
            try s.pump(why);
            if (s.crashed) {
                why.* = "the page crashed the browser's tab";
                return error.NavigationFailed;
            }
            const now = nowMs(s.io);
            if (s.loaded and now - @max(s.load_ms, s.last_request_ms) >= s.opts.quiet_ms) break;
            if (now > deadline) {
                partial = true;
                break;
            }
            if (s.cdp.closed.load(.acquire)) return error.BrowserClosed;
            try s.io.sleep(.fromMilliseconds(10), .awake);
        }
        // (a little more time to read it)
        const read_by = @max(deadline, nowMs(s.io)) + 5_000;
        const href = try s.call("Runtime.evaluate", .{ .expression = "location.href", .returnByValue = true }, s.session, read_by, why);
        const html_v = try s.call("Runtime.evaluate", .{ .expression = "document.documentElement ? document.documentElement.outerHTML : ''", .returnByValue = true }, s.session, read_by, why);
        var html = str(obj(html_v, "result"), "value") orelse "";
        if (html.len > s.opts.max_html) html = html[0..s.opts.max_html];
        return .{
            .url = str(obj(href, "result"), "value") orelse url,
            .html = html,
            .blocked = s.blocked,
            .partial = partial,
        };
    }

    /// Sends a command and waits for its answer (handling events meanwhile).
    fn call(s: *PageState, method: []const u8, params: anytype, session: ?[]const u8, deadline: i64, why: *[]const u8) !?std.json.Value {
        const id = try s.cdp.send(s.gpa, method, params, session);
        while (true) {
            while (s.cdp.take()) |raw| {
                defer heap.gpa.free(raw);
                const m = std.json.parseFromSliceLeaky(Msg, s.gpa, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
                if (m.id) |got| {
                    if (got != id) continue;
                    if (m.@"error") |e| {
                        why.* = try std.fmt.allocPrint(s.gpa, "{s}: {s}", .{ method, e.message });
                        return error.CommandFailed;
                    }
                    return m.result;
                }
                try s.event(m);
            }
            if (s.cdp.closed.load(.acquire)) return error.BrowserClosed;
            if (nowMs(s.io) > deadline) {
                why.* = try std.fmt.allocPrint(s.gpa, "{s}: no answer in time", .{method});
                return error.Timeout;
            }
            try s.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    /// The events read so far.
    fn pump(s: *PageState, why: *[]const u8) !void {
        _ = why;
        while (s.cdp.take()) |raw| {
            defer heap.gpa.free(raw);
            const m = std.json.parseFromSliceLeaky(Msg, s.gpa, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (m.id == null) try s.event(m);
        }
    }

    fn event(s: *PageState, m: Msg) !void {
        const method = m.method orelse return;
        const eq = std.mem.eql;
        if (eq(u8, method, "Fetch.requestPaused")) {
            s.last_request_ms = nowMs(s.io);
            const id = str(m.params, "requestId") orelse return;
            const url = str(obj(m.params, "request"), "url") orelse "";
            if (s.allowed(url)) {
                _ = try s.cdp.send(s.gpa, "Fetch.continueRequest", .{ .requestId = id }, m.sessionId);
            } else {
                s.blocked += 1;
                _ = try s.cdp.send(s.gpa, "Fetch.failRequest", .{ .requestId = id, .errorReason = "BlockedByClient" }, m.sessionId);
            }
        } else if (eq(u8, method, "Target.attachedToTarget")) {
            // a frame of another site, a worker: checked the same way,
            // before it runs
            const child = str(m.params, "sessionId") orelse return;
            const all = [_]struct { urlPattern: []const u8 }{.{ .urlPattern = "*" }};
            if (s.intercepting) _ = try s.cdp.send(s.gpa, "Fetch.enable", .{ .patterns = all }, child);
            _ = try s.cdp.send(s.gpa, "Target.setAutoAttach", .{ .autoAttach = true, .waitForDebuggerOnStart = true, .flatten = true }, child);
            _ = try s.cdp.send(s.gpa, "Runtime.runIfWaitingForDebugger", no_params, child);
        } else if (eq(u8, method, "Page.loadEventFired")) {
            if (m.sessionId != null and !eq(u8, m.sessionId.?, s.session)) return;
            s.loaded = true;
            s.load_ms = nowMs(s.io);
        } else if (eq(u8, method, "Inspector.targetCrashed") or eq(u8, method, "Target.targetCrashed")) {
            s.crashed = true;
        }
    }

    fn allowed(s: *PageState, url: []const u8) bool {
        const lower = std.ascii.startsWithIgnoreCase;
        // the page's own data
        if (lower(url, "data:") or lower(url, "blob:") or lower(url, "about:")) return true;
        if (!(lower(url, "http://") or lower(url, "https://") or lower(url, "ws://") or lower(url, "wss://"))) return false;
        if (s.opts.allow_local) return true;
        return s.opts.check.allowed(s.opts.check.ctx, s.gpa, s.io, url);
    }
};
