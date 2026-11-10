//! The Anthropic Messages API, over raw HTTP (Zig has no official SDK):
//! POST /v1/messages with `stream: true`, read as Server-Sent Events.
//!
//! - `buildRequest`: the JSON body, from a chat's messages (history.zig
//!   turns them into API messages), the system prompt and the tools.
//!   Adaptive thinking with summarized display (the reasoning is shown),
//!   effort from the UI, automatic prompt caching (top-level cache_control),
//!   server-side refusal fallbacks where the model has them, and
//!   eager_input_streaming on every tool.
//! - `Call`: one request, on a task of its own. It turns the stream into
//!   `Event`s the worker takes with `take`; retries 429 / 5xx / 529 a few
//!   times; `cancel` stops it (Stop).
//!
//! Configuration: ANTHROPIC_API_KEY, and ANTHROPIC_BASE_URL (tests, proxies).

const std = @import("std");
const protocol = @import("protocol");
const openai = @import("openai.zig");
const gemini = @import("gemini.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.anthropic);

pub const api_version = "2026-10-21";
pub const default_base_url = "https://api.anthropic.com";
/// The "default" form of server-side fallbacks needs this beta.
pub const fallback_beta = "server-side-fallback-2026-07-01";
pub const max_tokens = 64000;

pub const Api = protocol.types.Api;

pub const Config = struct {
    api_key: []const u8 = "",
    base_url: []const u8 = default_base_url,
    /// For the error when the key is missing.
    key_env: []const u8 = "ANTHROPIC_API_KEY",
    /// Gemini: the model goes in the URL (set per call).
    model: []const u8 = "",
    /// Anthropic: `api_key` is an OAuth / auth token (Authorization: Bearer).
    bearer: bool = false,
    /// models.json: the whole address ("": base_url and the API's path).
    url: []const u8 = "",
    /// models.json: sent with each request (after the API's own).
    headers: []const std.http.Header = &.{},
    /// models.json: no key of ours (the headers have what is needed).
    no_auth: bool = false,
    /// models.json: a ${NAME} that is not set (the call fails, saying so).
    missing: []const u8 = "",
};

/// Header names that carry a key: one of these in `Config.headers` replaces ours.
const auth_headers = [_][]const u8{ "authorization", "x-api-key", "api-key", "x-goog-api-key" };

// ---------------------------------------------------------------------------
//  Request
// ---------------------------------------------------------------------------

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema (raw JSON).
    schema: []const u8,
};

pub const Block = union(enum) {
    text: []const u8,
    /// An image the user attached (base64).
    image: protocol.types.Image,
    /// `source`: the model that wrote it.
    thinking: struct { text: []const u8, signature: []const u8, source: []const u8 = "" },
    redacted_thinking: []const u8,
    /// `input`: raw JSON (an object).
    tool_use: struct { id: []const u8, name: []const u8, input: []const u8 },
    tool_result: struct { id: []const u8, content: []const u8, is_error: bool = false, images: []const protocol.types.Image = &.{} },
};

pub const Role = enum { user, assistant };

pub const ApiMessage = struct {
    role: Role,
    blocks: []const Block,
};

pub const RequestArgs = struct {
    model: []const u8,
    /// "low" | "medium" | "high" | "xhigh" | "max".
    effort: []const u8 = "medium",
    fallbacks: bool = false,
    system: []const u8,
    tools: []const ToolDef = &.{},
    messages: []const ApiMessage,
    /// The OpenAI-style APIs differ by provider (how reasoning goes back).
    provider: protocol.types.Provider = .anthropic,
    /// Chat Completions: the field that takes the model's reasoning back in
    /// an assistant message ("": none; null: the provider's way).
    reasoning_field: ?[]const u8 = null,
    /// Responses, not OpenAI: the reasoning goes back as items.
    reasoning_items: bool = true,
    /// The effort level (models.json's effort maps).
    level: protocol.types.Thinking = .medium,
};

/// The JSON body of the request.
pub fn buildRequest(gpa: Allocator, args: RequestArgs) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    try s.objectField("model");
    try s.write(args.model);
    try s.objectField("max_tokens");
    try s.write(max_tokens);
    try s.objectField("stream");
    try s.write(true);
    // the reasoning is shown in the thinking blocks
    try s.objectField("thinking");
    try s.beginObject();
    try s.objectField("type");
    try s.write("adaptive");
    try s.objectField("display");
    try s.write("summarized");
    try s.endObject();
    try s.objectField("output_config");
    try s.beginObject();
    try s.objectField("effort");
    try s.write(args.effort);
    try s.endObject();
    // automatic prompt caching: the breakpoint goes on the last cacheable block
    try s.objectField("cache_control");
    try s.beginObject();
    try s.objectField("type");
    try s.write("ephemeral");
    try s.endObject();
    if (args.fallbacks) {
        try s.objectField("fallbacks");
        try s.write("default");
    }
    try s.objectField("system");
    try s.beginArray();
    try s.beginObject();
    try s.objectField("type");
    try s.write("text");
    try s.objectField("text");
    try s.write(args.system);
    try s.endObject();
    try s.endArray();
    if (args.tools.len > 0) {
        try s.objectField("tools");
        try s.beginArray();
        for (args.tools) |t| {
            try s.beginObject();
            try s.objectField("name");
            try s.write(t.name);
            try s.objectField("description");
            try s.write(t.description);
            try s.objectField("input_schema");
            try s.print("{s}", .{t.schema});
            // tool inputs stream as they are written (we validate them)
            try s.objectField("eager_input_streaming");
            try s.write(true);
            try s.endObject();
        }
        try s.endArray();
    }
    try s.objectField("messages");
    try s.beginArray();
    for (args.messages) |m| {
        try s.beginObject();
        try s.objectField("role");
        try s.write(@tagName(m.role));
        try s.objectField("content");
        try s.beginArray();
        for (m.blocks) |b| {
            // only Claude's own (signed) thinking goes back to Claude (or, through
            // a gateway, to the model that wrote it)
            if (b == .thinking and (b.thinking.signature.len == 0 or !ownThinking(b.thinking.source, args.model, "claude"))) continue;
            try writeBlock(&s, b);
        }
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    return out.toOwnedSlice();
}

/// Thinking written by this model (`id`), or by one of the `family`
/// ("claude-...", or "anthropic/claude-..." through a gateway).
pub fn ownThinking(source: []const u8, id: []const u8, family: []const u8) bool {
    if (source.len == 0) return false;
    if (std.mem.eql(u8, source, id)) return true;
    if (std.mem.startsWith(u8, source, family)) return true;
    const slash = std.mem.lastIndexOfScalar(u8, source, '/') orelse return false;
    return std.mem.startsWith(u8, source[slash + 1 ..], family);
}

/// The fields of an image block (in an open object).
fn writeImage(s: *std.json.Stringify, img: protocol.types.Image) !void {
    try s.objectField("type");
    try s.write("image");
    try s.objectField("source");
    try s.beginObject();
    try s.objectField("type");
    try s.write("base64");
    try s.objectField("media_type");
    try s.write(img.mime);
    try s.objectField("data");
    try s.write(img.data);
    try s.endObject();
}

fn writeBlock(s: *std.json.Stringify, b: Block) !void {
    try s.beginObject();
    switch (b) {
        .text => |t| {
            try s.objectField("type");
            try s.write("text");
            try s.objectField("text");
            try s.write(t);
        },
        .image => |img| try writeImage(s, img),
        .thinking => |t| {
            try s.objectField("type");
            try s.write("thinking");
            try s.objectField("thinking");
            try s.write(t.text);
            try s.objectField("signature");
            try s.write(t.signature);
        },
        .redacted_thinking => |d| {
            try s.objectField("type");
            try s.write("redacted_thinking");
            try s.objectField("data");
            try s.write(d);
        },
        .tool_use => |t| {
            try s.objectField("type");
            try s.write("tool_use");
            try s.objectField("id");
            try s.write(t.id);
            try s.objectField("name");
            try s.write(t.name);
            try s.objectField("input");
            try s.print("{s}", .{t.input});
        },
        .tool_result => |t| {
            try s.objectField("type");
            try s.write("tool_result");
            try s.objectField("tool_use_id");
            try s.write(t.id);
            try s.objectField("content");
            if (t.images.len == 0) {
                try s.write(t.content);
            } else {
                // the text, then the images
                try s.beginArray();
                try s.beginObject();
                try s.objectField("type");
                try s.write("text");
                try s.objectField("text");
                try s.write(t.content);
                try s.endObject();
                for (t.images) |img| {
                    try s.beginObject();
                    try writeImage(s, img);
                    try s.endObject();
                }
                try s.endArray();
            }
            if (t.is_error) {
                try s.objectField("is_error");
                try s.write(true);
            }
        },
    }
    try s.endObject();
}

// ---------------------------------------------------------------------------
//  Stream events
// ---------------------------------------------------------------------------

pub const BlockKind = enum { text, thinking, redacted_thinking, tool_use, fallback, other };

pub const Usage = struct {
    input: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    output: u64 = 0,
    /// Part of `output` spent reasoning, when the API says (0: unknown).
    thinking: u64 = 0,
    /// What the call cost, in dollars, when the API says (a gateway's:
    /// OpenRouter's usage.cost).
    cost: ?f64 = null,
};

/// A cost in dollars, from JSON (null: none, or not a number).
pub fn dollars(v: ?std.json.Value) ?f64 {
    const x = v orelse return null;
    const d: f64 = switch (x) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (d >= 0 and std.math.isFinite(d)) d else null;
}

/// What the worker gets from a call, in order.
pub const Event = union(enum) {
    /// `model`: the model that answers (a fallback model after a refusal).
    start: struct { model: []const u8 },
    block_start: struct {
        index: u32,
        kind: BlockKind,
        /// tool_use: id and name; redacted_thinking: its data;
        /// fallback: "from -> to".
        id: []const u8 = "",
        name: []const u8 = "",
        data: []const u8 = "",
    },
    text: struct { index: u32, text: []const u8 },
    thinking: struct { index: u32, text: []const u8 },
    signature: struct { index: u32, signature: []const u8 },
    input_json: struct { index: u32, json: []const u8 },
    block_stop: struct { index: u32 },
    /// The totals so far.
    usage: Usage,
    stop: struct { reason: []const u8 },
    failed: struct { message: []const u8 },
};

/// Folds the SSE lines of a stream into Events.
pub const Parser = struct {
    arena: Allocator,
    usage: Usage = .{},
    stop_reason: []const u8 = "",

    /// One `data:` payload (JSON). Appends the events it means to `out`.
    pub fn data(p: *Parser, json: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        const a = p.arena;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .allocate = .alloc_always }) catch return;
        if (v != .object) return;
        const kind = str(v.object.get("type"));
        const eql = std.mem.eql;
        if (eql(u8, kind, "message_start")) {
            const msg = v.object.get("message") orelse return;
            try out.append(gpa, .{ .start = .{ .model = str(field(msg, "model")) } });
            p.addUsage(field(msg, "usage"));
            try out.append(gpa, .{ .usage = p.usage });
        } else if (eql(u8, kind, "content_block_start")) {
            const index = int(v.object.get("index"));
            const cb = v.object.get("content_block") orelse return;
            const t = str(field(cb, "type"));
            var ev: @FieldType(Event, "block_start") = .{ .index = index, .kind = .other };
            if (eql(u8, t, "text")) {
                ev.kind = .text;
            } else if (eql(u8, t, "thinking")) {
                ev.kind = .thinking;
            } else if (eql(u8, t, "redacted_thinking")) {
                ev.kind = .redacted_thinking;
                ev.data = str(field(cb, "data"));
            } else if (eql(u8, t, "tool_use")) {
                ev.kind = .tool_use;
                ev.id = str(field(cb, "id"));
                ev.name = str(field(cb, "name"));
            } else if (eql(u8, t, "fallback")) {
                ev.kind = .fallback;
                ev.data = try std.fmt.allocPrint(a, "{s} -> {s}", .{ str(field(field(cb, "from"), "model")), str(field(field(cb, "to"), "model")) });
            }
            try out.append(gpa, .{ .block_start = ev });
            // a block may come with text already
            if (ev.kind == .text) {
                const text = str(field(cb, "text"));
                if (text.len > 0) try out.append(gpa, .{ .text = .{ .index = index, .text = text } });
            }
        } else if (eql(u8, kind, "content_block_delta")) {
            const index = int(v.object.get("index"));
            const d = v.object.get("delta") orelse return;
            const t = str(field(d, "type"));
            if (eql(u8, t, "text_delta")) {
                try out.append(gpa, .{ .text = .{ .index = index, .text = str(field(d, "text")) } });
            } else if (eql(u8, t, "thinking_delta")) {
                try out.append(gpa, .{ .thinking = .{ .index = index, .text = str(field(d, "thinking")) } });
            } else if (eql(u8, t, "signature_delta")) {
                try out.append(gpa, .{ .signature = .{ .index = index, .signature = str(field(d, "signature")) } });
            } else if (eql(u8, t, "input_json_delta")) {
                try out.append(gpa, .{ .input_json = .{ .index = index, .json = str(field(d, "partial_json")) } });
            }
        } else if (eql(u8, kind, "content_block_stop")) {
            try out.append(gpa, .{ .block_stop = .{ .index = int(v.object.get("index")) } });
        } else if (eql(u8, kind, "message_delta")) {
            if (v.object.get("delta")) |d| {
                const reason = str(field(d, "stop_reason"));
                if (reason.len > 0) p.stop_reason = reason;
            }
            p.addUsage(v.object.get("usage"));
            try out.append(gpa, .{ .usage = p.usage });
        } else if (eql(u8, kind, "message_stop")) {
            try out.append(gpa, .{ .stop = .{ .reason = if (p.stop_reason.len > 0) p.stop_reason else "end_turn" } });
        } else if (eql(u8, kind, "error")) {
            const e = v.object.get("error");
            try out.append(gpa, .{ .failed = .{ .message = try std.fmt.allocPrint(a, "{s}: {s}", .{ str(field(e, "type")), str(field(e, "message")) }) } });
        }
    }

    /// The usage fields present (each is a running total).
    fn addUsage(p: *Parser, u: ?std.json.Value) void {
        const o = u orelse return;
        if (o != .object) return;
        if (o.object.get("input_tokens")) |x| p.usage.input = @intCast(int(x));
        if (o.object.get("cache_read_input_tokens")) |x| p.usage.cache_read = @intCast(int(x));
        if (o.object.get("cache_creation_input_tokens")) |x| p.usage.cache_write = @intCast(int(x));
        if (o.object.get("output_tokens")) |x| p.usage.output = @intCast(int(x));
        if (dollars(o.object.get("cost"))) |d| p.usage.cost = d;
    }
};

fn field(v: ?std.json.Value, name: []const u8) ?std.json.Value {
    const o = v orelse return null;
    if (o != .object) return null;
    return o.object.get(name);
}

fn str(v: ?std.json.Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

fn int(v: ?std.json.Value) u32 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => 0,
    };
}

// ---------------------------------------------------------------------------
//  The call
// ---------------------------------------------------------------------------

/// One request on a task of its own. Strings in the events live in the
/// call's arena: copy what you keep before `finish`.
pub const Call = struct {
    backing: Allocator,
    arena_state: std.heap.ArenaAllocator,
    io: Io,
    config: Config,
    api: Api = .anthropic,
    body: []const u8,
    lock: Io.Mutex = .init,
    events: std.ArrayList(Event) = .empty,
    done: std.atomic.Value(bool) = .init(false),
    future: Io.Future(void) = undefined,
    /// Retries left for 429 / 5xx / 529.
    retries: u8 = 5,

    /// `backing` must be thread-safe.
    pub fn start(backing: Allocator, io: Io, config: Config, api: Api, body: []const u8) !*Call {
        const c = try backing.create(Call);
        c.* = .{ .backing = backing, .arena_state = .init(backing), .io = io, .config = config, .api = api, .body = "" };
        c.body = try c.arena_state.allocator().dupe(u8, body);
        c.config.api_key = try c.arena_state.allocator().dupe(u8, config.api_key);
        c.config.base_url = try c.arena_state.allocator().dupe(u8, config.base_url);
        c.config.model = try c.arena_state.allocator().dupe(u8, config.model);
        c.config.url = try c.arena_state.allocator().dupe(u8, config.url);
        c.config.missing = try c.arena_state.allocator().dupe(u8, config.missing);
        const hs = try c.arena_state.allocator().alloc(std.http.Header, config.headers.len);
        for (hs, config.headers) |*d, h| d.* = .{ .name = try c.arena_state.allocator().dupe(u8, h.name), .value = try c.arena_state.allocator().dupe(u8, h.value) };
        c.config.headers = hs;
        c.future = try io.concurrent(run, .{c});
        return c;
    }

    /// The events since the last call (the slice is the caller's, in `backing`).
    pub fn take(c: *Call) []Event {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        return c.events.toOwnedSlice(c.backing) catch &.{};
    }

    /// Ended (and every event pushed).
    pub fn isDone(c: *Call) bool {
        return c.done.load(.acquire);
    }

    /// Stops the request (waits for the task).
    pub fn cancel(c: *Call) void {
        c.future.cancel(c.io);
    }

    /// Frees it (after `isDone` or `cancel`).
    pub fn finish(c: *Call) void {
        c.future.await(c.io);
        c.lock.lockUncancelable(c.io);
        c.events.deinit(c.backing);
        c.lock.unlock(c.io);
        c.arena_state.deinit();
        c.backing.destroy(c);
    }

    fn push(c: *Call, evs: []const Event) void {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        c.events.appendSlice(c.backing, evs) catch {};
    }

    fn fail(c: *Call, comptime f: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(c.arena_state.allocator(), f, args) catch "request failed";
        c.push(&.{.{ .failed = .{ .message = msg } }});
    }

    fn run(c: *Call) void {
        defer c.done.store(true, .release);
        if (c.config.missing.len > 0) {
            c.fail("{s} is not set where the agent server runs (models.json uses it).", .{c.config.missing});
            return;
        }
        if (c.config.api_key.len == 0 and !c.config.no_auth) {
            c.fail("{s} is not set where the agent server runs.", .{c.config.key_env});
            return;
        }
        var client: std.http.Client = .{ .allocator = c.backing, .io = c.io };
        defer client.deinit();
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            const retry_after = c.attempt(&client) catch |err| {
                if (err == error.Canceled) return;
                c.fail("{t}", .{err});
                return;
            } orelse return;
            if (tries >= c.retries) {
                c.fail("still failing after {d} attempts", .{tries + 1});
                return;
            }
            const wait_ms: i64 = if (retry_after > 0) retry_after * 1000 else @as(i64, 1000) << @intCast(tries);
            log.info("retrying in {d} ms", .{wait_ms});
            c.io.sleep(.fromMilliseconds(@min(wait_ms, 60_000)), .awake) catch return;
        }
    }

    /// One HTTP request. null: done (events pushed); a number: retry after
    /// that many seconds (0: the default backoff).
    fn attempt(c: *Call, client: *std.http.Client) !?i64 {
        const a = c.arena_state.allocator();
        const base = std.mem.trimEnd(u8, c.config.base_url, "/");
        const path: []const u8 = switch (c.api) {
            // (a base that has the version already: "https://gw/v1")
            .anthropic => if (std.mem.endsWith(u8, base, "/v1")) "/messages" else "/v1/messages",
            .chat => "/chat/completions",
            .responses => "/responses",
            .gemini => try std.fmt.allocPrint(a, "/models/{s}:streamGenerateContent?alt=sse", .{c.config.model}),
        };
        const url = if (c.config.url.len > 0)
            try std.mem.replaceOwned(u8, a, c.config.url, "{model}", c.config.model)
        else
            try std.fmt.allocPrint(a, "{s}{s}", .{ base, path });
        const uri = try std.Uri.parse(url);
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(a, .{ .name = "accept", .value = "text/event-stream" });
        // a key in the endpoint's headers replaces ours
        const own_auth = for (c.config.headers) |h| {
            if (for (auth_headers) |n| {
                if (std.ascii.eqlIgnoreCase(n, h.name)) break true;
            } else false) break true;
        } else false;
        const send_key = !c.config.no_auth and !own_auth;
        if (send_key and c.config.bearer and c.api != .anthropic) {
            try headers.append(a, .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{c.config.api_key}) });
        } else if (send_key) switch (c.api) {
            .anthropic => {
                if (c.config.bearer) {
                    try headers.append(a, .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{c.config.api_key}) });
                } else try headers.append(a, .{ .name = "x-api-key", .value = c.config.api_key });
                try headers.append(a, .{ .name = "anthropic-version", .value = api_version });
                if (std.mem.indexOf(u8, c.body, "\"fallbacks\":\"default\"") != null) {
                    try headers.append(a, .{ .name = "anthropic-beta", .value = fallback_beta });
                }
            },
            .chat, .responses => {
                try headers.append(a, .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{c.config.api_key}) });
            },
            .gemini => try headers.append(a, .{ .name = "x-goog-api-key", .value = c.config.api_key }),
        };
        if (c.api == .anthropic and !send_key) {
            try headers.append(a, .{ .name = "anthropic-version", .value = api_version });
            if (std.mem.indexOf(u8, c.body, "\"fallbacks\":\"default\"") != null) try headers.append(a, .{ .name = "anthropic-beta", .value = fallback_beta });
        }
        // the endpoint's own, in place of ours of the same name
        for (c.config.headers) |h| {
            var k: usize = 0;
            while (k < headers.items.len) {
                if (std.ascii.eqlIgnoreCase(headers.items[k].name, h.name)) _ = headers.orderedRemove(k) else k += 1;
            }
            try headers.append(a, h);
        }
        var req = try client.request(.POST, uri, .{
            .keep_alive = false,
            // never follow a redirect: the key must not go anywhere else
            .redirect_behavior = .unhandled,
            .headers = .{ .content_type = .{ .override = "application/json" }, .accept_encoding = .omit },
            .extra_headers = headers.items,
        });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = c.body.len };
        try req.sendBodyComplete(@constCast(c.body));
        var redirect_buf: [1024]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);
        const status = @intFromEnum(response.head.status);
        // the head's bytes are not valid once the body is read
        var retry_after: i64 = 0;
        if (status != 200) {
            var it = std.http.HeaderIterator.init(response.head.bytes);
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) retry_after = std.fmt.parseInt(i64, std.mem.trim(u8, h.value, " "), 10) catch 0;
            }
        }
        var transfer_buf: [16 * 1024]u8 = undefined;
        const r = response.reader(&transfer_buf);

        if (status != 200) {
            const body = r.allocRemaining(a, .limited(64 * 1024)) catch "";
            const retryable = status == 429 or status == 529 or status >= 500;
            const message = errorMessage(a, body);
            log.warn("HTTP {d}: {s}", .{ status, message });
            // Gemini says when in the body ("retryDelay": "54888s"): a quota
            // that resets tomorrow is not worth waiting for
            if (retry_after == 0) retry_after = retryDelay(body);
            if (retryable and retry_after <= 120) return retry_after;
            c.fail("HTTP {d}: {s}", .{ status, message });
            return null;
        }

        var parser: AnyParser = switch (c.api) {
            .anthropic => .{ .anthropic = .{ .arena = a } },
            .chat => .{ .chat = .{ .arena = a } },
            .responses => .{ .responses = .{ .arena = a } },
            .gemini => .{ .gemini = .{ .arena = a } },
        };
        var batch: std.ArrayList(Event) = .empty;
        var saw_stop = false;
        // A line of any size up to the limit, whatever the reader's buffer:
        // OpenAI's response.created and response.completed repeat the whole
        // request, every tool's description with it.
        var line_out: std.Io.Writer.Allocating = .init(a);
        while (true) {
            line_out.clearRetainingCapacity();
            _ = r.streamDelimiterLimit(&line_out.writer, '\n', .limited(max_event_bytes)) catch |err| switch (err) {
                error.StreamTooLong => return error.EventTooLong,
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => |e| return e,
            };
            // (no line break after it: the stream ended)
            _ = r.peek(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            r.toss(1);
            const line = std.mem.trimEnd(u8, line_out.written(), "\r\n");
            if (!std.mem.startsWith(u8, line, "data:")) continue;
            batch.clearRetainingCapacity();
            // the arena keeps the strings: they are copied out of the reader's buffer
            const payload = try a.dupe(u8, std.mem.trimStart(u8, line[5..], " "));
            try parser.data(payload, &batch, a);
            for (batch.items) |ev| {
                if (ev == .stop or ev == .failed) saw_stop = true;
            }
            c.push(batch.items);
        }
        if (!saw_stop) c.fail("the stream ended before the message did", .{});
        return null;
    }
};

/// The longest line of a stream.
const max_event_bytes = 64 << 20;

/// The stream parser of each API.
const AnyParser = union(enum) {
    anthropic: Parser,
    chat: openai.ChatParser,
    responses: openai.ResponsesParser,
    gemini: gemini.Parser,

    fn data(p: *AnyParser, json: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        switch (p.*) {
            inline else => |*x| try x.data(json, out, gpa),
        }
    }
};

/// Seconds, from Gemini's RetryInfo in an error body (0: none).
fn retryDelay(body: []const u8) i64 {
    const key = "\"retryDelay\":";
    const at = std.mem.indexOf(u8, body, key) orelse return 0;
    const rest = std.mem.trimStart(u8, body[at + key.len ..], " \"");
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    return std.fmt.parseInt(i64, rest[0..end], 10) catch 0;
}

test retryDelay {
    try std.testing.expectEqual(@as(i64, 54888), retryDelay("{\"@type\": \"x.RetryInfo\", \"retryDelay\": \"54888s\"}"));
    try std.testing.expectEqual(@as(i64, 0), retryDelay("{}"));
}

fn errorMessage(a: Allocator, body: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return body[0..@min(body.len, 300)];
    const e = field(v, "error");
    const msg = str(field(e, "message"));
    return if (msg.len > 0) msg else body[0..@min(body.len, 300)];
}

// ---------------------------------------------------------------------------
//  Tests
// ---------------------------------------------------------------------------

test "the request body" {
    const gpa = std.testing.allocator;
    const body = try buildRequest(gpa, .{
        .model = "claude-opus-5-5",
        .effort = "high",
        .fallbacks = true,
        .system = "You are a test.",
        .tools = &.{.{ .name = "read_file", .description = "Reads", .schema = "{\"type\":\"object\"}" }},
        .messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = "hi \"there\"" }} },
            .{ .role = .assistant, .blocks = &.{
                .{ .thinking = .{ .text = "hmm", .signature = "sig==", .source = "claude-opus-5-5" } },
                .{ .thinking = .{ .text = "not Claude's", .signature = "x", .source = "deepseek-flash" } },
                .{ .tool_use = .{ .id = "toolu_1", .name = "read_file", .input = "{\"path\":\"a\"}" } },
            } },
            .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .id = "toolu_1", .content = "x", .is_error = true } }} },
        },
    });
    defer gpa.free(body);
    // it is JSON, and has what it must
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const o = v.value.object;
    try std.testing.expectEqualStrings("adaptive", o.get("thinking").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("summarized", o.get("thinking").?.object.get("display").?.string);
    try std.testing.expectEqualStrings("high", o.get("output_config").?.object.get("effort").?.string);
    try std.testing.expectEqualStrings("default", o.get("fallbacks").?.string);
    try std.testing.expect(o.get("tools").?.array.items[0].object.get("eager_input_streaming").?.bool);
    const msgs = o.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), msgs.len);
    try std.testing.expectEqualStrings("sig==", msgs[1].object.get("content").?.array.items[0].object.get("signature").?.string);
    try std.testing.expectEqualStrings("a", msgs[1].object.get("content").?.array.items[1].object.get("input").?.object.get("path").?.string);
    try std.testing.expect(msgs[2].object.get("content").?.array.items[0].object.get("is_error").?.bool);
    try std.testing.expect(o.get("temperature") == null); // rejected by this API version
}

/// A stream as the API sends it: thinking, text, a tool call.
pub const sample_stream =
    \\event: message_start
    \\data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-5","content":[],"stop_reason":null,"usage":{"input_tokens":12,"cache_creation_input_tokens":2048,"cache_read_input_tokens":0,"output_tokens":1}}}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"I should list "}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"the folder."}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EqQBCkYI"}}
    \\
    \\event: content_block_stop
    \\data: {"type":"content_block_stop","index":0}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Let me look."}}
    \\
    \\event: content_block_stop
    \\data: {"type":"content_block_stop","index":1}
    \\
    \\event: ping
    \\data: {"type":"ping"}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_01A","name":"list_dir","input":{}}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"path\": "}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\".\"}"}}
    \\
    \\event: content_block_stop
    \\data: {"type":"content_block_stop","index":2}
    \\
    \\event: message_delta
    \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":87}}
    \\
    \\event: message_stop
    \\data: {"type":"message_stop"}
    \\
    \\
;

test "the stream: events, usage, stop reason" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Parser = .{ .arena = a };
    var out: std.ArrayList(Event) = .empty;
    var it = std.mem.splitScalar(u8, sample_stream, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "data: ")) try p.data(line[6..], &out, a);
    }
    var thinking: std.ArrayList(u8) = .empty;
    var input: std.ArrayList(u8) = .empty;
    var sig: []const u8 = "";
    var tool_name: []const u8 = "";
    for (out.items) |ev| switch (ev) {
        .thinking => |x| try thinking.appendSlice(a, x.text),
        .input_json => |x| try input.appendSlice(a, x.json),
        .signature => |x| sig = x.signature,
        .block_start => |x| if (x.kind == .tool_use) {
            tool_name = x.name;
        },
        else => {},
    };
    try std.testing.expectEqualStrings("I should list the folder.", thinking.items);
    try std.testing.expectEqualStrings("{\"path\": \".\"}", input.items);
    try std.testing.expectEqualStrings("EqQBCkYI", sig);
    try std.testing.expectEqualStrings("list_dir", tool_name);
    try std.testing.expectEqual(@as(u64, 87), p.usage.output);
    try std.testing.expectEqual(@as(u64, 2048), p.usage.cache_write);
    try std.testing.expectEqualStrings("tool_use", out.items[out.items.len - 1].stop.reason);
}
