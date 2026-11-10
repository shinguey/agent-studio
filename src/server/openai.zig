//! The OpenAI-style APIs, over raw HTTP and Server-Sent Events, for any
//! provider that speaks them (DeepSeek, OpenAI, local servers...):
//!
//! - Chat Completions: POST {base}/chat/completions
//! - Responses:        POST {base}/responses
//!
//! Both are built from the same neutral history as the Anthropic adapter
//! (anthropic.ApiMessage), and both streams become the same `Event`s, so the
//! worker's loop does not care which API answers.
//!
//! Reasoning goes back differently by provider (both refuse the other way):
//! - DeepSeek: as text (Chat: `reasoning_content` on the assistant message;
//!   Responses: a `reasoning` item with `reasoning_text` content); it refuses
//!   a request after a tool call without it;
//! - OpenAI: Responses only, as the `encrypted_content` of a `reasoning`
//!   item (asked for with `include`, as nothing is stored on its side), no
//!   content. Its Chat Completions refuse reasoning with tools: there the
//!   effort is "none".

const std = @import("std");
const anthropic = @import("anthropic.zig");

const Allocator = std.mem.Allocator;
const Event = anthropic.Event;
const Usage = anthropic.Usage;
const RequestArgs = anthropic.RequestArgs;

// ---------------------------------------------------------------------------
//  Requests
// ---------------------------------------------------------------------------

/// The JSON body of a Chat Completions request.
pub fn buildChat(gpa: Allocator, args: RequestArgs) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    try s.objectField("model");
    try s.write(args.model);
    try s.objectField("stream");
    try s.write(true);
    try s.objectField("stream_options");
    try s.beginObject();
    try s.objectField("include_usage");
    try s.write(true);
    try s.endObject();
    try s.objectField("reasoning_effort");
    // OpenAI: no reasoning with function tools in Chat Completions
    try s.write(if (args.provider == .openai and args.tools.len > 0) "none" else args.effort);
    if (args.tools.len > 0) {
        try s.objectField("tools");
        try s.beginArray();
        for (args.tools) |t| {
            try s.beginObject();
            try s.objectField("type");
            try s.write("function");
            try s.objectField("function");
            try s.beginObject();
            try s.objectField("name");
            try s.write(t.name);
            try s.objectField("description");
            try s.write(t.description);
            try s.objectField("parameters");
            try s.print("{s}", .{t.schema});
            try s.endObject();
            try s.endObject();
        }
        try s.endArray();
    }
    try s.objectField("messages");
    try s.beginArray();
    try s.beginObject();
    try s.objectField("role");
    try s.write("system");
    try s.objectField("content");
    try s.write(args.system);
    try s.endObject();
    for (args.messages) |m| switch (m.role) {
        .user => {
            // the tool results first (one message each), then the text
            var text: std.ArrayList(u8) = .empty;
            var images: std.ArrayList(@import("protocol").types.Image) = .empty;
            for (m.blocks) |b| switch (b) {
                .image => |img| try images.append(gpa, img),
                .tool_result => |r| {
                    try s.beginObject();
                    try s.objectField("role");
                    try s.write("tool");
                    try s.objectField("tool_call_id");
                    try s.write(r.id);
                    try s.objectField("content");
                    try s.write(try resultText(gpa, r));
                    try s.endObject();
                    // a tool message holds text only: its images come after
                    // all of them, in a user message
                    try images.appendSlice(gpa, r.images);
                    if (r.images.len > 0 and text.items.len == 0) try text.appendSlice(gpa, images_follow);
                },
                .text => |t| {
                    if (text.items.len > 0) try text.appendSlice(gpa, "\n\n");
                    try text.appendSlice(gpa, t);
                },
                else => {},
            };
            if (images.items.len > 0) {
                // the images, then the text (parts)
                try s.beginObject();
                try s.objectField("role");
                try s.write("user");
                try s.objectField("content");
                try s.beginArray();
                for (images.items) |img| {
                    try s.beginObject();
                    try s.objectField("type");
                    try s.write("image_url");
                    try s.objectField("image_url");
                    try s.beginObject();
                    try s.objectField("url");
                    try s.write(try std.fmt.allocPrint(gpa, "data:{s};base64,{s}", .{ img.mime, img.data }));
                    try s.endObject();
                    try s.endObject();
                }
                if (text.items.len > 0) {
                    try s.beginObject();
                    try s.objectField("type");
                    try s.write("text");
                    try s.objectField("text");
                    try s.write(text.items);
                    try s.endObject();
                }
                try s.endArray();
                try s.endObject();
            } else if (text.items.len > 0) {
                try s.beginObject();
                try s.objectField("role");
                try s.write("user");
                try s.objectField("content");
                try s.write(text.items);
                try s.endObject();
            }
        },
        .assistant => {
            var text: std.ArrayList(u8) = .empty;
            var reasoning: std.ArrayList(u8) = .empty;
            var calls: usize = 0;
            for (m.blocks) |b| switch (b) {
                .text => |t| try text.appendSlice(gpa, t),
                .thinking => |t| try reasoning.appendSlice(gpa, t.text),
                .tool_use => calls += 1,
                else => {},
            };
            try s.beginObject();
            try s.objectField("role");
            try s.write("assistant");
            try s.objectField("content");
            try s.write(text.items);
            // DeepSeek needs it back after a tool call (and others, models.json)
            const back = args.reasoning_field orelse if (args.provider == .deepseek) "reasoning_content" else "";
            if (reasoning.items.len > 0 and back.len > 0) {
                try s.objectField(back);
                try s.write(reasoning.items);
            }
            if (calls > 0) {
                try s.objectField("tool_calls");
                try s.beginArray();
                for (m.blocks) |b| if (b == .tool_use) {
                    try s.beginObject();
                    try s.objectField("id");
                    try s.write(b.tool_use.id);
                    try s.objectField("type");
                    try s.write("function");
                    try s.objectField("function");
                    try s.beginObject();
                    try s.objectField("name");
                    try s.write(b.tool_use.name);
                    // the arguments are a JSON string here
                    try s.objectField("arguments");
                    try s.write(b.tool_use.input);
                    try s.endObject();
                    try s.endObject();
                };
                try s.endArray();
            }
            try s.endObject();
        },
    };
    try s.endArray();
    try s.endObject();
    return out.toOwnedSlice();
}

/// The JSON body of a Responses request (not stored on the server: the
/// whole history goes each time).
pub fn buildResponses(gpa: Allocator, args: RequestArgs) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    try s.objectField("model");
    try s.write(args.model);
    try s.objectField("stream");
    try s.write(true);
    try s.objectField("store");
    try s.write(false);
    try s.objectField("reasoning");
    try s.beginObject();
    try s.objectField("effort");
    try s.write(args.effort);
    // "auto" gives none when the model reasons little (as before most tool
    // calls); "detailed" more often has one
    try s.objectField("summary");
    try s.write("detailed");
    try s.endObject();
    if (args.provider == .openai) {
        // the reasoning comes back encrypted, to be sent again
        try s.objectField("include");
        try s.beginArray();
        try s.write("reasoning.encrypted_content");
        try s.endArray();
    }
    try s.objectField("instructions");
    try s.write(args.system);
    if (args.tools.len > 0) {
        try s.objectField("tools");
        try s.beginArray();
        for (args.tools) |t| {
            try s.beginObject();
            try s.objectField("type");
            try s.write("function");
            try s.objectField("name");
            try s.write(t.name);
            try s.objectField("description");
            try s.write(t.description);
            try s.objectField("parameters");
            try s.print("{s}", .{t.schema});
            try s.endObject();
        }
        try s.endArray();
    }
    try s.objectField("input");
    try s.beginArray();
    for (args.messages) |m| {
        // the items keep their order: a function call must be followed by
        // its output, not by the text written before it
        var text: std.ArrayList(u8) = .empty;
        var images: std.ArrayList(@import("protocol").types.Image) = .empty;
        var late_images: std.ArrayList(@import("protocol").types.Image) = .empty;
        for (m.blocks) |b| {
            if (b == .text) {
                if (text.items.len > 0) try text.appendSlice(gpa, "\n\n");
                try text.appendSlice(gpa, b.text);
                continue;
            }
            if (b == .image) {
                try images.append(gpa, b.image);
                continue;
            }
            if (b == .thinking and args.provider != .openai and !args.reasoning_items) continue;
            try flushText(&s, gpa, m.role, &text, &images);
            try writeItem(&s, gpa, b, args.provider, args.model);
            // a function's output holds text only here: its images come after
            // all of them, in a user message
            if (b == .tool_result and args.provider != .openai) try late_images.appendSlice(gpa, b.tool_result.images);
        }
        if (late_images.items.len > 0) {
            try images.appendSlice(gpa, late_images.items);
            if (text.items.len == 0) try text.appendSlice(gpa, images_follow);
        }
        try flushText(&s, gpa, m.role, &text, &images);
    }
    try s.endArray();
    try s.endObject();
    return out.toOwnedSlice();
}

/// The message of the text (and images) gathered so far, if any.
fn flushText(s: *std.json.Stringify, gpa: Allocator, role: anthropic.Role, text: *std.ArrayList(u8), images: *std.ArrayList(@import("protocol").types.Image)) !void {
    if (text.items.len == 0 and images.items.len == 0) return;
    try s.beginObject();
    try s.objectField("role");
    try s.write(@tagName(role));
    try s.objectField("content");
    if (images.items.len == 0) {
        try s.write(text.items);
    } else {
        // the images, then the text
        try s.beginArray();
        for (images.items) |img| {
            try s.beginObject();
            try s.objectField("type");
            try s.write("input_image");
            try s.objectField("image_url");
            try s.write(try std.fmt.allocPrint(gpa, "data:{s};base64,{s}", .{ img.mime, img.data }));
            try s.endObject();
        }
        if (text.items.len > 0) {
            try s.beginObject();
            try s.objectField("type");
            try s.write("input_text");
            try s.objectField("text");
            try s.write(text.items);
            try s.endObject();
        }
        try s.endArray();
    }
    try s.endObject();
    text.clearRetainingCapacity();
    images.clearRetainingCapacity();
}

/// A Responses input item for a block (other than text).
fn writeItem(s: *std.json.Stringify, gpa: Allocator, b: anthropic.Block, provider: @import("protocol").types.Provider, model: []const u8) !void {
    {
        switch (b) {
            .text, .image => {},
            .thinking => |t| if (provider == .openai) {
                // OpenAI: only its own encrypted reasoning, no content
                if (t.signature.len == 0 or !anthropic.ownThinking(t.source, model, "gpt")) return;
                try s.beginObject();
                try s.objectField("type");
                try s.write("reasoning");
                try s.objectField("encrypted_content");
                try s.write(t.signature);
                try s.objectField("summary");
                try s.beginArray();
                try s.endArray();
                try s.endObject();
            } else {
                try s.beginObject();
                try s.objectField("type");
                try s.write("reasoning");
                try s.objectField("summary");
                try s.beginArray();
                try s.endArray();
                if (t.signature.len > 0 and anthropic.ownThinking(t.source, model, "deepseek")) {
                    try s.objectField("encrypted_content");
                    try s.write(t.signature);
                }
                try s.objectField("content");
                try s.beginArray();
                try s.beginObject();
                try s.objectField("type");
                try s.write("reasoning_text");
                try s.objectField("text");
                try s.write(t.text);
                try s.endObject();
                try s.endArray();
                try s.endObject();
            },
            .tool_use => |t| {
                try s.beginObject();
                try s.objectField("type");
                try s.write("function_call");
                try s.objectField("call_id");
                try s.write(t.id);
                try s.objectField("name");
                try s.write(t.name);
                try s.objectField("arguments");
                try s.write(t.input);
                try s.endObject();
            },
            .tool_result => |r| {
                try s.beginObject();
                try s.objectField("type");
                try s.write("function_call_output");
                try s.objectField("call_id");
                try s.write(r.id);
                try s.objectField("output");
                if (r.images.len > 0 and provider == .openai) {
                    // OpenAI: text and images (probed live 2026-11-04)
                    try s.beginArray();
                    try s.beginObject();
                    try s.objectField("type");
                    try s.write("input_text");
                    try s.objectField("text");
                    try s.write(if (r.is_error) try std.fmt.allocPrint(gpa, "Error: {s}", .{r.content}) else r.content);
                    try s.endObject();
                    for (r.images) |img| {
                        try s.beginObject();
                        try s.objectField("type");
                        try s.write("input_image");
                        try s.objectField("image_url");
                        try s.write(try std.fmt.allocPrint(gpa, "data:{s};base64,{s}", .{ img.mime, img.data }));
                        try s.endObject();
                    }
                    try s.endArray();
                } else try s.write(try resultText(gpa, r));
                try s.endObject();
            },
            .redacted_thinking => {},
        }
    }
}

/// With the images of tool results, in the user message that carries them.
const images_follow = "(The image(s) returned by the tool call(s) above.)";

/// A tool result as text (these APIs take text there; its images follow).
fn resultText(gpa: Allocator, r: @FieldType(anthropic.Block, "tool_result")) ![]const u8 {
    var text = if (r.is_error) try std.fmt.allocPrint(gpa, "Error: {s}", .{r.content}) else r.content;
    if (r.images.len > 0) text = try std.fmt.allocPrint(gpa, "{s}\n({d} image(s): in the next message)", .{ text, r.images.len });
    return text;
}

// ---------------------------------------------------------------------------
//  Streams
// ---------------------------------------------------------------------------

fn field(v: ?std.json.Value, name: []const u8) ?std.json.Value {
    const o = v orelse return null;
    if (o != .object) return null;
    return o.object.get(name);
}

fn str(v: ?std.json.Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

fn num(v: ?std.json.Value) u64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| if (i >= 0) @intCast(i) else 0,
        else => 0,
    };
}

/// Chat Completions chunks: `reasoning_content` and `content` deltas, and
/// `tool_calls` by index, become blocks; `[DONE]` closes them.
pub const ChatParser = struct {
    arena: Allocator,
    usage: Usage = .{},
    stop_reason: []const u8 = "",
    started: bool = false,
    next_block: u32 = 0,
    /// The open thinking / text block.
    open: ?struct { kind: anthropic.BlockKind, index: u32 } = null,
    /// tool call index -> block index, in order.
    tools: std.ArrayList(struct { call: u64, block: u32 }) = .empty,
    /// Reasoning in the text, as "<think>...</think>" at its start (some
    /// servers of open models): unknown until the text's first characters.
    think: enum { unknown, inside, no } = .unknown,
    /// Text held back: the start (is it "<think>"?), or the end of the
    /// reasoning (is it "</think>" cut in two?).
    held: std.ArrayList(u8) = .empty,

    pub fn data(p: *ChatParser, json: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        if (std.mem.eql(u8, std.mem.trim(u8, json, " "), "[DONE]")) {
            try p.flushHeld(out, gpa);
            try p.closeOpen(out, gpa);
            for (p.tools.items) |t| try out.append(gpa, .{ .block_stop = .{ .index = t.block } });
            try out.append(gpa, .{ .usage = p.usage });
            try out.append(gpa, .{ .stop = .{ .reason = if (p.stop_reason.len > 0) p.stop_reason else "end_turn" } });
            return;
        }
        const v = std.json.parseFromSliceLeaky(std.json.Value, p.arena, json, .{ .allocate = .alloc_always }) catch return;
        if (v != .object) return;
        if (field(v, "error")) |e| {
            try out.append(gpa, .{ .failed = .{ .message = str(field(e, "message")) } });
            return;
        }
        if (!p.started) {
            p.started = true;
            try out.append(gpa, .{ .start = .{ .model = str(field(v, "model")) } });
        }
        if (field(v, "choices")) |choices| if (choices == .array and choices.array.items.len > 0) {
            const c = choices.array.items[0];
            if (field(c, "delta")) |d| {
                // DeepSeek, vLLM: reasoning_content; OpenRouter: reasoning
                const rc = str(field(d, "reasoning_content"));
                const reasoning = if (rc.len > 0) rc else str(field(d, "reasoning"));
                if (reasoning.len > 0) {
                    p.think = .no;
                    try p.thinkingText(reasoning, out, gpa);
                }
                const text = str(field(d, "content"));
                if (text.len > 0) try p.content(text, out, gpa);
                if (field(d, "tool_calls")) |calls| if (calls == .array) {
                    for (calls.array.items) |tc| {
                        const call = num(field(tc, "index"));
                        const block = for (p.tools.items) |t| {
                            if (t.call == call) break t.block;
                        } else blk: {
                            try p.flushHeld(out, gpa);
                            try p.closeOpen(out, gpa);
                            const b = p.next_block;
                            p.next_block += 1;
                            try p.tools.append(p.arena, .{ .call = call, .block = b });
                            try out.append(gpa, .{ .block_start = .{ .index = b, .kind = .tool_use, .id = str(field(tc, "id")), .name = str(field(field(tc, "function"), "name")) } });
                            break :blk b;
                        };
                        const json_part = str(field(field(tc, "function"), "arguments"));
                        if (json_part.len > 0) try out.append(gpa, .{ .input_json = .{ .index = block, .json = json_part } });
                    }
                };
            }
            const finish = str(field(c, "finish_reason"));
            if (finish.len > 0) p.stop_reason = mapFinish(finish);
        };
        if (field(v, "usage")) |u| if (u == .object) {
            const prompt = num(field(u, "prompt_tokens"));
            // DeepSeek: hit / miss; OpenAI: prompt_tokens_details (cached, written)
            const details = field(u, "prompt_tokens_details");
            const hit = if (field(u, "prompt_cache_hit_tokens")) |x| num(x) else num(field(details, "cached_tokens"));
            const written = num(field(details, "cache_write_tokens"));
            p.usage = .{ .input = prompt -| hit -| written, .cache_read = hit, .cache_write = written, .output = num(field(u, "completion_tokens")), .thinking = num(field(field(u, "completion_tokens_details"), "reasoning_tokens")), .cost = anthropic.dollars(field(u, "cost")) };
        };
    }

    fn thinkingText(p: *ChatParser, t: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        if (t.len == 0) return;
        const i = try p.ensure(.thinking, out, gpa);
        try out.append(gpa, .{ .thinking = .{ .index = i, .text = t } });
    }

    fn plainText(p: *ChatParser, t: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        if (t.len == 0) return;
        const i = try p.ensure(.text, out, gpa);
        try out.append(gpa, .{ .text = .{ .index = i, .text = t } });
    }

    /// The text, with a "<think>...</think>" at its start as reasoning.
    fn content(p: *ChatParser, t: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        const open_tag = "<think>";
        const close_tag = "</think>";
        switch (p.think) {
            .no => try p.plainText(t, out, gpa),
            .unknown => {
                try p.held.appendSlice(p.arena, t);
                const start = std.mem.trimStart(u8, p.held.items, " \t\r\n");
                if (start.len < open_tag.len and std.mem.startsWith(u8, open_tag, start)) return;
                if (std.mem.startsWith(u8, start, open_tag)) {
                    p.think = .inside;
                    const rest = try p.arena.dupe(u8, start[open_tag.len..]);
                    p.held.clearRetainingCapacity();
                    return p.content(rest, out, gpa);
                }
                p.think = .no;
                const all = try p.arena.dupe(u8, p.held.items);
                p.held.clearRetainingCapacity();
                try p.plainText(all, out, gpa);
            },
            .inside => {
                try p.held.appendSlice(p.arena, t);
                const buf = p.held.items;
                if (std.mem.indexOf(u8, buf, close_tag)) |at| {
                    const before = try p.arena.dupe(u8, buf[0..at]);
                    const after = try p.arena.dupe(u8, std.mem.trimStart(u8, buf[at + close_tag.len ..], " \t\r\n"));
                    p.held.clearRetainingCapacity();
                    p.think = .no;
                    try p.thinkingText(before, out, gpa);
                    return p.plainText(after, out, gpa);
                }
                // all but what could be the start of "</think>"
                var keep = @min(buf.len, close_tag.len - 1);
                while (keep > 0 and !std.mem.startsWith(u8, close_tag, buf[buf.len - keep ..])) keep -= 1;
                const done_part = try p.arena.dupe(u8, buf[0 .. buf.len - keep]);
                const rest = try p.arena.dupe(u8, buf[buf.len - keep ..]);
                p.held.clearRetainingCapacity();
                try p.held.appendSlice(p.arena, rest);
                try p.thinkingText(done_part, out, gpa);
            },
        }
    }

    /// What was held back, at the end.
    fn flushHeld(p: *ChatParser, out: *std.ArrayList(Event), gpa: Allocator) !void {
        if (p.held.items.len == 0) return;
        const rest = try p.arena.dupe(u8, p.held.items);
        p.held.clearRetainingCapacity();
        if (p.think == .inside) try p.thinkingText(rest, out, gpa) else try p.plainText(rest, out, gpa);
        p.think = .no;
    }

    fn ensure(p: *ChatParser, kind: anthropic.BlockKind, out: *std.ArrayList(Event), gpa: Allocator) !u32 {
        if (p.open) |o| if (o.kind == kind) return o.index;
        try p.closeOpen(out, gpa);
        const i = p.next_block;
        p.next_block += 1;
        p.open = .{ .kind = kind, .index = i };
        try out.append(gpa, .{ .block_start = .{ .index = i, .kind = kind } });
        return i;
    }

    fn closeOpen(p: *ChatParser, out: *std.ArrayList(Event), gpa: Allocator) !void {
        const o = p.open orelse return;
        p.open = null;
        try out.append(gpa, .{ .block_stop = .{ .index = o.index } });
    }
};

fn mapFinish(f: []const u8) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, f, "stop")) return "end_turn";
    if (eql(u8, f, "tool_calls")) return "tool_use";
    if (eql(u8, f, "length")) return "max_tokens";
    if (eql(u8, f, "content_filter")) return "refusal";
    return f;
}

/// Responses events: output items (reasoning, message, function_call) are
/// blocks, numbered by output_index.
pub const ResponsesParser = struct {
    arena: Allocator,
    usage: Usage = .{},
    calls: bool = false,

    pub fn data(p: *ResponsesParser, json: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        const v = std.json.parseFromSliceLeaky(std.json.Value, p.arena, json, .{ .allocate = .alloc_always }) catch return;
        if (v != .object) return;
        const kind = str(field(v, "type"));
        const eql = std.mem.eql;
        const index: u32 = @intCast(@min(num(field(v, "output_index")), std.math.maxInt(u32)));
        if (eql(u8, kind, "response.created")) {
            try out.append(gpa, .{ .start = .{ .model = str(field(field(v, "response"), "model")) } });
        } else if (eql(u8, kind, "response.output_item.added")) {
            const item = field(v, "item");
            const t = str(field(item, "type"));
            if (eql(u8, t, "reasoning")) {
                try out.append(gpa, .{ .block_start = .{ .index = index, .kind = .thinking } });
            } else if (eql(u8, t, "message")) {
                try out.append(gpa, .{ .block_start = .{ .index = index, .kind = .text } });
            } else if (eql(u8, t, "function_call")) {
                p.calls = true;
                try out.append(gpa, .{ .block_start = .{ .index = index, .kind = .tool_use, .id = str(field(item, "call_id")), .name = str(field(item, "name")) } });
            } else {
                try out.append(gpa, .{ .block_start = .{ .index = index, .kind = .other } });
            }
        } else if (eql(u8, kind, "response.reasoning_text.delta") or eql(u8, kind, "response.reasoning_summary_text.delta")) {
            try out.append(gpa, .{ .thinking = .{ .index = index, .text = str(field(v, "delta")) } });
        } else if (eql(u8, kind, "response.output_text.delta")) {
            try out.append(gpa, .{ .text = .{ .index = index, .text = str(field(v, "delta")) } });
        } else if (eql(u8, kind, "response.function_call_arguments.delta")) {
            try out.append(gpa, .{ .input_json = .{ .index = index, .json = str(field(v, "delta")) } });
        } else if (eql(u8, kind, "response.output_item.done")) {
            const item = field(v, "item");
            if (eql(u8, str(field(item, "type")), "reasoning")) {
                const enc = str(field(item, "encrypted_content"));
                if (enc.len > 0) try out.append(gpa, .{ .signature = .{ .index = index, .signature = enc } });
            }
            try out.append(gpa, .{ .block_stop = .{ .index = index } });
        } else if (eql(u8, kind, "response.completed") or eql(u8, kind, "response.incomplete")) {
            const r = field(v, "response");
            const u = field(r, "usage");
            const details = field(u, "input_tokens_details");
            const cached = num(field(details, "cached_tokens"));
            const written = num(field(details, "cache_write_tokens"));
            p.usage = .{ .input = num(field(u, "input_tokens")) -| cached -| written, .cache_read = cached, .cache_write = written, .output = num(field(u, "output_tokens")), .thinking = num(field(field(u, "output_tokens_details"), "reasoning_tokens")), .cost = anthropic.dollars(field(u, "cost")) };
            try out.append(gpa, .{ .usage = p.usage });
            const reason: []const u8 = if (eql(u8, kind, "response.incomplete"))
                (if (eql(u8, str(field(field(r, "incomplete_details"), "reason")), "content_filter")) "refusal" else "max_tokens")
            else if (p.calls) "tool_use" else "end_turn";
            try out.append(gpa, .{ .stop = .{ .reason = reason } });
        } else if (eql(u8, kind, "response.failed")) {
            try out.append(gpa, .{ .failed = .{ .message = str(field(field(field(v, "response"), "error"), "message")) } });
        } else if (eql(u8, kind, "error")) {
            try out.append(gpa, .{ .failed = .{ .message = str(field(v, "message")) } });
        }
    }
};

// ---------------------------------------------------------------------------
//  Tests (with streams captured from DeepSeek)
// ---------------------------------------------------------------------------

fn parseAll(comptime P: type, a: Allocator, stream: []const u8) !struct { events: []const Event, parser: P } {
    var p: P = .{ .arena = a };
    var out: std.ArrayList(Event) = .empty;
    var it = std.mem.splitScalar(u8, stream, '\n');
    while (it.next()) |line0| {
        const line = std.mem.trimEnd(u8, line0, "\r");
        if (std.mem.startsWith(u8, line, "data:")) try p.data(std.mem.trimStart(u8, line[5..], " "), &out, a);
    }
    return .{ .events = out.items, .parser = p };
}

fn collect(a: Allocator, events: []const Event) !struct { thinking: []const u8, text: []const u8, args: []const u8, name: []const u8, id: []const u8, stop: []const u8, starts: usize, stops: usize } {
    var thinking: std.ArrayList(u8) = .empty;
    var text: std.ArrayList(u8) = .empty;
    var args: std.ArrayList(u8) = .empty;
    var name: []const u8 = "";
    var id: []const u8 = "";
    var stop: []const u8 = "";
    var starts: usize = 0;
    var stops: usize = 0;
    for (events) |ev| switch (ev) {
        .thinking => |x| try thinking.appendSlice(a, x.text),
        .text => |x| try text.appendSlice(a, x.text),
        .input_json => |x| try args.appendSlice(a, x.json),
        .block_start => |x| {
            starts += 1;
            if (x.kind == .tool_use) {
                name = x.name;
                id = x.id;
            }
        },
        .block_stop => stops += 1,
        .stop => |x| stop = x.reason,
        else => {},
    };
    return .{ .thinking = thinking.items, .text = text.items, .args = args.items, .name = name, .id = id, .stop = stop, .starts = starts, .stops = stops };
}

test "Chat Completions stream (DeepSeek): reasoning, a tool call, usage" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parseAll(ChatParser, a, @embedFile("testdata/deepseek_chat_stream.txt"));
    const c = try collect(a, r.events);
    try std.testing.expect(std.mem.startsWith(u8, c.thinking, "The user wants"));
    try std.testing.expectEqualStrings("get_time", c.name);
    try std.testing.expect(std.mem.startsWith(u8, c.id, "call_"));
    const args = try std.json.parseFromSliceLeaky(struct { city: []const u8 }, a, c.args, .{});
    try std.testing.expectEqualStrings("Paris", args.city);
    try std.testing.expectEqualStrings("tool_use", c.stop);
    try std.testing.expectEqual(c.starts, c.stops); // every block closed
    try std.testing.expectEqual(@as(u64, 298), r.parser.usage.input + r.parser.usage.cache_read);
    try std.testing.expectEqual(@as(u64, 55), r.parser.usage.output);
}

test "Responses stream (DeepSeek): reasoning, a function call, usage" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parseAll(ResponsesParser, a, @embedFile("testdata/deepseek_responses_stream.txt"));
    const c = try collect(a, r.events);
    try std.testing.expect(std.mem.startsWith(u8, c.thinking, "The user wants"));
    try std.testing.expectEqualStrings("get_time", c.name);
    try std.testing.expect(std.mem.startsWith(u8, c.id, "call_"));
    try std.testing.expect(std.mem.indexOf(u8, c.args, "Paris") != null);
    try std.testing.expectEqualStrings("tool_use", c.stop);
    try std.testing.expectEqual(c.starts, c.stops);
    try std.testing.expectEqual(@as(u64, 128), r.parser.usage.cache_read);
    try std.testing.expectEqual(@as(u64, 170), r.parser.usage.input);
    var sig = false;
    for (r.events) |ev| if (ev == .signature) {
        sig = true;
    };
    try std.testing.expect(sig); // the encrypted_content
}

test "OpenAI streams: encrypted reasoning, three calls; Chat with usage after the choices" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parseAll(ResponsesParser, a, @embedFile("testdata/openai_responses_stream.txt"));
    var calls: usize = 0;
    var sig: []const u8 = "";
    for (r.events) |ev| switch (ev) {
        .block_start => |x| if (x.kind == .tool_use) {
            calls += 1;
        },
        .signature => |x| sig = x.signature,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 3), calls);
    try std.testing.expect(std.mem.startsWith(u8, sig, "gAAAA"));
    try std.testing.expectEqual(@as(u64, 91), r.parser.usage.output);

    const c = try parseAll(ChatParser, a, @embedFile("testdata/openai_chat_stream.txt"));
    const got = try collect(a, c.events);
    try std.testing.expectEqualStrings("get_time", got.name);
    try std.testing.expectEqualStrings("tool_use", got.stop);
    try std.testing.expectEqual(@as(u64, 141), c.parser.usage.input);
    try std.testing.expectEqual(@as(u64, 17), c.parser.usage.output);
}

test "requests: OpenAI gets its encrypted reasoning only, and no reasoning in Chat with tools" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args: RequestArgs = .{
        .model = "gpt-6.1-terra",
        .effort = "medium",
        .provider = .openai,
        .system = "sys",
        .tools = &.{.{ .name = "get_time", .description = "d", .schema = "{\"type\":\"object\"}" }},
        .messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = "time?" }} },
            .{ .role = .assistant, .blocks = &.{
                .{ .thinking = .{ .text = "", .signature = "gAAAAenc", .source = "gpt-6.1-terra" } },
                .{ .thinking = .{ .text = "deepseek's", .signature = "x-0", .source = "deepseek-flash" } },
                .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{}" } },
            } },
            .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .id = "call_1", .content = "14:05" } }} },
        },
    };
    const resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildResponses(a, args), .{});
    const items = resp.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), items.len); // user, reasoning, call, output
    try std.testing.expectEqualStrings("gAAAAenc", items[1].object.get("encrypted_content").?.string);
    try std.testing.expect(items[1].object.get("content") == null);
    try std.testing.expectEqualStrings("reasoning.encrypted_content", resp.object.get("include").?.array.items[0].string);
    const chat = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildChat(a, args), .{});
    try std.testing.expectEqualStrings("none", chat.object.get("reasoning_effort").?.string);
    try std.testing.expect(chat.object.get("messages").?.array.items[2].object.get("reasoning_content") == null);
}

test "requests: what goes back after a tool call" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args: RequestArgs = .{
        .model = "deepseek-flash",
        .effort = "low",
        .provider = .deepseek,
        .system = "sys",
        .tools = &.{.{ .name = "get_time", .description = "d", .schema = "{\"type\":\"object\"}" }},
        .messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = "time?" }} },
            .{ .role = .assistant, .blocks = &.{
                .{ .thinking = .{ .text = "call it", .signature = "" } },
                .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{\"city\":\"Paris\"}" } },
            } },
            .{ .role = .user, .blocks = &.{ .{ .tool_result = .{ .id = "call_1", .content = "14:05" } }, .{ .text = "thanks" } } },
        },
    };
    const chat = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildChat(a, args), .{});
    const msgs = chat.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("system", msgs[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("call it", msgs[2].object.get("reasoning_content").?.string);
    try std.testing.expectEqualStrings("{\"city\":\"Paris\"}", msgs[2].object.get("tool_calls").?.array.items[0].object.get("function").?.object.get("arguments").?.string);
    try std.testing.expectEqualStrings("tool", msgs[3].object.get("role").?.string);
    try std.testing.expectEqualStrings("thanks", msgs[4].object.get("content").?.string);

    // the order of the items: text, then the call, then its output
    var with_text = args;
    with_text.messages = &.{
        args.messages[0],
        .{ .role = .assistant, .blocks = &.{ .{ .text = "Let me check." }, .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{}" } } } },
        args.messages[2],
    };
    const ordered = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildResponses(a, with_text), .{});
    const oi = ordered.object.get("input").?.array.items;
    try std.testing.expectEqualStrings("assistant", oi[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("function_call", oi[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("function_call_output", oi[3].object.get("type").?.string);

    const resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildResponses(a, args), .{});
    const items = resp.object.get("input").?.array.items;
    try std.testing.expectEqualStrings("reasoning", items[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("call it", items[1].object.get("content").?.array.items[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("function_call", items[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("function_call_output", items[3].object.get("type").?.string);
    try std.testing.expectEqualStrings("sys", resp.object.get("instructions").?.string);
}

test "requests: a tool's images come after all the tool results, where a result holds text only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = [_]@import("protocol").types.Image{.{ .mime = "image/png", .data = "QUJD" }};
    const args: RequestArgs = .{
        .model = "deepseek-flash",
        .effort = "low",
        .provider = .deepseek,
        .system = "sys",
        .messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = "look" }} },
            .{ .role = .assistant, .blocks = &.{
                .{ .tool_use = .{ .id = "c1", .name = "read_file", .input = "{}" } },
                .{ .tool_use = .{ .id = "c2", .name = "read_file", .input = "{}" } },
            } },
            .{ .role = .user, .blocks = &.{
                .{ .tool_result = .{ .id = "c1", .content = "[image a.png]", .images = &img } },
                .{ .tool_result = .{ .id = "c2", .content = "some text" } },
            } },
        },
    };
    // Chat Completions: tool, tool, then the user message with the image
    const chat = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildChat(a, args), .{});
    const msgs = chat.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("tool", msgs[3].object.get("role").?.string);
    try std.testing.expect(std.mem.indexOf(u8, msgs[3].object.get("content").?.string, "in the next message") != null);
    try std.testing.expectEqualStrings("tool", msgs[4].object.get("role").?.string);
    try std.testing.expectEqualStrings("user", msgs[5].object.get("role").?.string);
    const parts = msgs[5].object.get("content").?.array.items;
    try std.testing.expectEqualStrings("data:image/png;base64,QUJD", parts[0].object.get("image_url").?.object.get("url").?.string);
    try std.testing.expectEqualStrings(images_follow, parts[1].object.get("text").?.string);
    try std.testing.expectEqual(@as(usize, 6), msgs.len);

    // Responses (DeepSeek): both outputs, then the user message
    const dsr = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildResponses(a, args), .{});
    const items = dsr.object.get("input").?.array.items;
    try std.testing.expectEqualStrings("function_call_output", items[3].object.get("type").?.string);
    try std.testing.expectEqualStrings("function_call_output", items[4].object.get("type").?.string);
    try std.testing.expectEqualStrings("user", items[5].object.get("role").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,QUJD", items[5].object.get("content").?.array.items[0].object.get("image_url").?.string);

    // Responses (OpenAI): in the output itself, and nothing after
    var oai = args;
    oai.provider = .openai;
    const r = try std.json.parseFromSliceLeaky(std.json.Value, a, try buildResponses(a, oai), .{});
    const ri = r.object.get("input").?.array.items;
    try std.testing.expectEqualStrings("input_image", ri[3].object.get("output").?.array.items[1].object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 5), ri.len);
}

test "Chat Completions stream: <think> at the start of the text is reasoning; other text is not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = struct {
        fn f(x: Allocator, pieces: []const []const u8) !struct { thinking: []const u8, text: []const u8 } {
            var p: ChatParser = .{ .arena = x };
            var out: std.ArrayList(Event) = .empty;
            for (pieces) |piece| {
                const json = try std.json.Stringify.valueAlloc(x, .{ .choices = .{.{ .delta = .{ .content = piece } }} }, .{});
                try p.data(json, &out, x);
            }
            try p.data("[DONE]", &out, x);
            const c = try collect(x, out.items);
            return .{ .thinking = c.thinking, .text = c.text };
        }
    }.f;
    // a tag, but not that one
    const b = try run(a, &.{ "<b", ">bold</b>" });
    try std.testing.expectEqualStrings("<b>bold</b>", b.text);
    try std.testing.expectEqualStrings("", b.thinking);
    // cut anywhere, "<" inside the reasoning too
    const t = try run(a, &.{ " <", "think>a < b", "</", "think", ">\n\nyes" });
    try std.testing.expectEqualStrings("a < b", t.thinking);
    try std.testing.expectEqualStrings("yes", t.text);
    // never closed (the answer was cut): all of it is reasoning
    const open = try run(a, &.{ "<think>hmm </thi" });
    try std.testing.expectEqualStrings("hmm </thi", open.thinking);
    try std.testing.expectEqualStrings("", open.text);
    // "<think>" later in the text: text
    const later = try run(a, &.{ "Use <think> tags" });
    try std.testing.expectEqualStrings("Use <think> tags", later.text);
}
