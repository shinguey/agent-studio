//! Google's Gemini API (generateContent), over raw HTTP and Server-Sent Events:
//!
//!   POST {base}/models/{model}:streamGenerateContent?alt=sse
//!   header x-goog-api-key
//!
//! Built from the same neutral history as the other adapters, and its stream
//! becomes the same `Event`s.
//!
//! Thought signatures (found by probing the live API, 2026-11):
//! - a response's reasoning comes back as an opaque `thoughtSignature` on a
//!   part: on the first `functionCall` of a step, or on an empty text part at
//!   the end of an answer;
//! - the signature of a function call MUST go back on that call ("400:
//!   Function call is missing a thought_signature"); for history written by
//!   another model, the documented dummy value is accepted;
//! - the summaries come as parts with `"thought": true` (not sent back).
//!
//! In our history a signature is a thinking block with source "gemini-..."
//! (its summary, or empty), before the call it belongs to. The signature of a
//! plain answer (on its last, empty text part) is kept in an empty thinking
//! block after the text, and goes back as it came: an empty text part with
//! the signature, at the end of the message. (The UI hides empty thinking.)

const std = @import("std");
const anthropic = @import("anthropic.zig");

const Allocator = std.mem.Allocator;
const Event = anthropic.Event;
const Usage = anthropic.Usage;
const RequestArgs = anthropic.RequestArgs;

/// Accepted in place of a signature (for calls Gemini did not write).
pub const dummy_signature = "skip_thought_signature_validator";

pub const max_output_tokens = 65536;

// ---------------------------------------------------------------------------
//  Request
// ---------------------------------------------------------------------------

/// The JSON body (the model goes in the URL).
pub fn build(gpa: Allocator, args: RequestArgs) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    try s.objectField("systemInstruction");
    try s.beginObject();
    try s.objectField("parts");
    try s.beginArray();
    try s.beginObject();
    try s.objectField("text");
    try s.write(args.system);
    try s.endObject();
    try s.endArray();
    try s.endObject();
    try s.objectField("generationConfig");
    try s.beginObject();
    try s.objectField("maxOutputTokens");
    try s.write(max_output_tokens);
    try s.objectField("thinkingConfig");
    try s.beginObject();
    try s.objectField("thinkingLevel");
    try s.write(args.effort);
    try s.objectField("includeThoughts");
    try s.write(true);
    try s.endObject();
    try s.endObject();
    if (args.tools.len > 0) {
        try s.objectField("tools");
        try s.beginArray();
        try s.beginObject();
        try s.objectField("functionDeclarations");
        try s.beginArray();
        for (args.tools) |t| {
            try s.beginObject();
            try s.objectField("name");
            try s.write(t.name);
            try s.objectField("description");
            try s.write(t.description);
            // full JSON Schema (`parameters` is an OpenAPI subset)
            try s.objectField("parametersJsonSchema");
            try s.print("{s}", .{t.schema});
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
        try s.endArray();
    }
    try s.objectField("contents");
    try s.beginArray();
    // a function response names its function: from the calls before it
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer names.deinit(gpa);
    for (args.messages) |m| {
        for (m.blocks) |b| if (b == .tool_use) try names.put(gpa, b.tool_use.id, b.tool_use.name);
        if (!hasParts(m)) continue;
        try s.beginObject();
        try s.objectField("role");
        try s.write(if (m.role == .user) "user" else "model");
        try s.objectField("parts");
        try s.beginArray();
        // Gemini's signatures, in order, for the calls after them
        var sigs: std.ArrayList([]const u8) = .empty;
        defer sigs.deinit(gpa);
        for (m.blocks) |b| if (b == .thinking and isOwn(b.thinking)) try sigs.append(gpa, b.thinking.signature);
        var next_sig: usize = 0;
        var first_call = true;
        for (m.blocks) |b| switch (b) {
            .text => |t| if (t.len > 0) {
                try s.beginObject();
                try s.objectField("text");
                try s.write(t);
                try s.endObject();
            },
            .image => |img| {
                try s.beginObject();
                try s.objectField("inlineData");
                try s.beginObject();
                try s.objectField("mimeType");
                try s.write(img.mime);
                try s.objectField("data");
                try s.write(img.data);
                try s.endObject();
                try s.endObject();
            },
            .tool_use => |t| {
                try s.beginObject();
                try s.objectField("functionCall");
                try s.beginObject();
                try s.objectField("id");
                try s.write(t.id);
                try s.objectField("name");
                try s.write(t.name);
                try s.objectField("args");
                try s.print("{s}", .{if (std.mem.trim(u8, t.input, " \t\r\n").len == 0) "{}" else t.input});
                try s.endObject();
                // the first call of a step must have one
                const sig: ?[]const u8 = if (next_sig < sigs.items.len) blk: {
                    next_sig += 1;
                    break :blk sigs.items[next_sig - 1];
                } else if (first_call) dummy_signature else null;
                first_call = false;
                if (sig) |x| {
                    try s.objectField("thoughtSignature");
                    try s.write(x);
                }
                try s.endObject();
            },
            .tool_result => |r| {
                try s.beginObject();
                try s.objectField("functionResponse");
                try s.beginObject();
                try s.objectField("id");
                try s.write(r.id);
                try s.objectField("name");
                try s.write(names.get(r.id) orelse "unknown");
                try s.objectField("response");
                try s.beginObject();
                try s.objectField(if (r.is_error) "error" else "output");
                try s.write(r.content);
                try s.endObject();
                // images (probed live 2026-11-04)
                if (r.images.len > 0) {
                    try s.objectField("parts");
                    try s.beginArray();
                    for (r.images) |img| {
                        try s.beginObject();
                        try s.objectField("inlineData");
                        try s.beginObject();
                        try s.objectField("mimeType");
                        try s.write(img.mime);
                        try s.objectField("data");
                        try s.write(img.data);
                        try s.endObject();
                        try s.endObject();
                    }
                    try s.endArray();
                }
                try s.endObject();
                try s.endObject();
            },
            // the summaries are not sent back; other models' reasoning neither
            .thinking, .redacted_thinking => {},
        };
        // signatures no call took (an answer's): an empty text part each
        while (next_sig < sigs.items.len) : (next_sig += 1) {
            try s.beginObject();
            try s.objectField("text");
            try s.write("");
            try s.objectField("thoughtSignature");
            try s.write(sigs.items[next_sig]);
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    return out.toOwnedSlice();
}

/// Gemini's own thinking, with its signature.
fn isOwn(t: @FieldType(anthropic.Block, "thinking")) bool {
    return t.signature.len > 0 and anthropic.ownThinking(t.source, "", "gemini");
}

/// A message with something to send (thinking alone is not).
fn hasParts(m: anthropic.ApiMessage) bool {
    for (m.blocks) |b| switch (b) {
        .text => |t| if (t.len > 0) return true,
        .image, .tool_use, .tool_result => return true,
        .thinking, .redacted_thinking => {},
    };
    return false;
}

// ---------------------------------------------------------------------------
//  Stream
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

/// Each chunk is a whole GenerateContentResponse: parts (thought summaries,
/// text, complete function calls), the usage so far, and on the last one a
/// finishReason.
pub const Parser = struct {
    arena: Allocator,
    usage: Usage = .{},
    started: bool = false,
    stopped: bool = false,
    calls: u32 = 0,
    next_block: u32 = 0,
    /// The open thinking / text block.
    open: ?struct { kind: anthropic.BlockKind, index: u32 } = null,

    pub fn data(p: *Parser, json: []const u8, out: *std.ArrayList(Event), gpa: Allocator) !void {
        const v = std.json.parseFromSliceLeaky(std.json.Value, p.arena, json, .{ .allocate = .alloc_always }) catch return;
        if (v != .object) return;
        if (field(v, "error")) |e| {
            try out.append(gpa, .{ .failed = .{ .message = str(field(e, "message")) } });
            return;
        }
        if (p.stopped) return;
        if (!p.started) {
            p.started = true;
            try out.append(gpa, .{ .start = .{ .model = str(field(v, "modelVersion")) } });
        }
        if (field(v, "usageMetadata")) |u| if (u == .object) {
            const prompt = num(field(u, "promptTokenCount")) + num(field(u, "toolUsePromptTokenCount"));
            const cached = num(field(u, "cachedContentTokenCount"));
            p.usage = .{
                .input = prompt -| cached,
                .cache_read = cached,
                .output = num(field(u, "candidatesTokenCount")) + num(field(u, "thoughtsTokenCount")),
                .thinking = num(field(u, "thoughtsTokenCount")),
            };
        };
        // the prompt itself was blocked
        const blocked = str(field(field(v, "promptFeedback"), "blockReason"));
        if (blocked.len > 0) {
            try p.finish(out, gpa, "refusal");
            return;
        }
        const cands = field(v, "candidates") orelse return;
        if (cands != .array or cands.array.items.len == 0) return;
        const c = cands.array.items[0];
        if (field(field(c, "content"), "parts")) |parts| if (parts == .array) {
            for (parts.array.items) |part| try p.onPart(part, out, gpa);
        };
        const reason = str(field(c, "finishReason"));
        if (reason.len > 0) try p.finish(out, gpa, mapFinish(reason, p.calls > 0));
    }

    fn onPart(p: *Parser, part: std.json.Value, out: *std.ArrayList(Event), gpa: Allocator) !void {
        const sig = str(field(part, "thoughtSignature"));
        if (field(part, "functionCall")) |fc| {
            // the signature first, in a thinking block (the summary if open)
            if (sig.len > 0) {
                const i = try p.ensure(.thinking, out, gpa);
                try out.append(gpa, .{ .signature = .{ .index = i, .signature = sig } });
            }
            try p.closeOpen(out, gpa);
            const i = p.next_block;
            p.next_block += 1;
            p.calls += 1;
            var id = str(field(fc, "id"));
            if (id.len == 0) id = try std.fmt.allocPrint(p.arena, "gemini_call_{d}", .{i});
            try out.append(gpa, .{ .block_start = .{ .index = i, .kind = .tool_use, .id = id, .name = str(field(fc, "name")) } });
            const args = if (field(fc, "args")) |a| try std.json.Stringify.valueAlloc(p.arena, a, .{}) else "{}";
            try out.append(gpa, .{ .input_json = .{ .index = i, .json = args } });
            try out.append(gpa, .{ .block_stop = .{ .index = i } });
            return;
        }
        const text = str(field(part, "text"));
        const thought = if (field(part, "thought")) |t| t == .bool and t.bool else false;
        if (thought) {
            const i = try p.ensure(.thinking, out, gpa);
            if (text.len > 0) try out.append(gpa, .{ .thinking = .{ .index = i, .text = text } });
            if (sig.len > 0) try out.append(gpa, .{ .signature = .{ .index = i, .signature = sig } });
            return;
        }
        if (text.len > 0) {
            const i = try p.ensure(.text, out, gpa);
            try out.append(gpa, .{ .text = .{ .index = i, .text = text } });
        }
        if (sig.len > 0) {
            // the answer's signature: in a thinking block of its own (or the
            // one still open)
            const i = try p.ensure(.thinking, out, gpa);
            try out.append(gpa, .{ .signature = .{ .index = i, .signature = sig } });
            try p.closeOpen(out, gpa);
        }
    }

    fn finish(p: *Parser, out: *std.ArrayList(Event), gpa: Allocator, reason: []const u8) !void {
        try p.closeOpen(out, gpa);
        try out.append(gpa, .{ .usage = p.usage });
        try out.append(gpa, .{ .stop = .{ .reason = reason } });
        p.stopped = true;
    }

    fn ensure(p: *Parser, kind: anthropic.BlockKind, out: *std.ArrayList(Event), gpa: Allocator) !u32 {
        if (p.open) |o| if (o.kind == kind) return o.index;
        try p.closeOpen(out, gpa);
        const i = p.next_block;
        p.next_block += 1;
        p.open = .{ .kind = kind, .index = i };
        try out.append(gpa, .{ .block_start = .{ .index = i, .kind = kind } });
        return i;
    }

    fn closeOpen(p: *Parser, out: *std.ArrayList(Event), gpa: Allocator) !void {
        const o = p.open orelse return;
        p.open = null;
        try out.append(gpa, .{ .block_stop = .{ .index = o.index } });
    }
};

fn mapFinish(f: []const u8, calls: bool) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, f, "STOP")) return if (calls) "tool_use" else "end_turn";
    if (eql(u8, f, "MAX_TOKENS")) return "max_tokens";
    if (eql(u8, f, "SAFETY") or eql(u8, f, "RECITATION") or eql(u8, f, "PROHIBITED_CONTENT") or
        eql(u8, f, "BLOCKLIST") or eql(u8, f, "SPII") or eql(u8, f, "IMAGE_SAFETY")) return "refusal";
    // MALFORMED_FUNCTION_CALL, OTHER...: as it is (the run ends with it)
    return f;
}

// ---------------------------------------------------------------------------
//  Tests (streams captured from gemini-3.5-flash-lite, 2026-11)
// ---------------------------------------------------------------------------

const testing = std.testing;

fn parseAll(a: Allocator, stream: []const u8) ![]const Event {
    var p: Parser = .{ .arena = a };
    var out: std.ArrayList(Event) = .empty;
    var it = std.mem.splitScalar(u8, stream, '\n');
    while (it.next()) |line0| {
        const line = std.mem.trimEnd(u8, line0, "\r");
        if (std.mem.startsWith(u8, line, "data:")) try p.data(std.mem.trimStart(u8, line[5..], " "), &out, a);
    }
    return out.items;
}

test "a step with two calls: the signature before the first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const evs = try parseAll(a, @embedFile("testdata/gemini_calls_stream.txt"));
    // thinking(sig) block, call, call, then usage and stop
    try testing.expectEqual(anthropic.BlockKind.thinking, evs[1].block_start.kind);
    try testing.expect(std.mem.startsWith(u8, evs[2].signature.signature, "Epc"));
    try testing.expectEqual(@as(u32, 0), evs[3].block_stop.index);
    try testing.expectEqual(anthropic.BlockKind.tool_use, evs[4].block_start.kind);
    try testing.expectEqualStrings("read_file", evs[4].block_start.name);
    try testing.expectEqualStrings("call_170746", evs[4].block_start.id);
    try testing.expectEqualStrings("{\"path\":\"build.zig\"}", evs[5].input_json.json);
    try testing.expectEqualStrings("list_dir", evs[7].block_start.name);
    const last = evs[evs.len - 1];
    try testing.expectEqualStrings("tool_use", last.stop.reason);
    const u = evs[evs.len - 2].usage;
    try testing.expectEqual(@as(u64, 118), u.input);
    try testing.expectEqual(@as(u64, 34 + 96), u.output);
}

test "a thought summary, then the answer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const evs = try parseAll(a, @embedFile("testdata/gemini_thoughts_stream.txt"));
    var thinking: std.ArrayList(u8) = .empty;
    var text: std.ArrayList(u8) = .empty;
    var sigs: usize = 0;
    var starts: usize = 0;
    var stops: usize = 0;
    for (evs) |ev| switch (ev) {
        .thinking => |x| try thinking.appendSlice(a, x.text),
        .text => |x| try text.appendSlice(a, x.text),
        .signature => sigs += 1,
        .block_start => starts += 1,
        .block_stop => stops += 1,
        else => {},
    };
    try testing.expect(std.mem.startsWith(u8, thinking.items, "**Examining the Puzzle**"));
    try testing.expectEqualStrings("There are 17 primes below 60.", text.items);
    try testing.expectEqual(@as(usize, 1), sigs); // the answer's signature, kept
    try testing.expectEqual(@as(usize, 3), starts); // thought, text, the signature's
    try testing.expectEqual(starts, stops);
    try testing.expectEqualStrings("end_turn", evs[evs.len - 1].stop.reason);
}

test "an error in the stream" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const evs = try parseAll(arena.allocator(), "data: {\"error\": {\"code\": 500, \"message\": \"internal\"}}\n");
    try testing.expectEqualStrings("internal", evs[0].failed.message);
}

test "the request: signatures go back on the calls" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try build(a, .{
        .model = "gemini-3.5-flash-lite",
        .effort = "high",
        .system = "sys",
        .tools = &.{.{ .name = "read_file", .description = "Reads", .schema = "{\"type\":\"object\"}" }},
        .messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = "hi" }} },
            .{ .role = .assistant, .blocks = &.{
                .{ .thinking = .{ .text = "plan", .signature = "SIG1", .source = "gemini-3.5-flash-lite" } },
                .{ .text = "Reading." },
                .{ .tool_use = .{ .id = "c1", .name = "read_file", .input = "{\"path\":\"a\"}" } },
                .{ .tool_use = .{ .id = "c2", .name = "read_file", .input = "" } },
            } },
            .{ .role = .user, .blocks = &.{
                .{ .tool_result = .{ .id = "c1", .content = "A" } },
                .{ .tool_result = .{ .id = "c2", .content = "nope", .is_error = true } },
            } },
            // another model's step: Claude's thinking is not sent, the call gets the dummy
            .{ .role = .assistant, .blocks = &.{
                .{ .thinking = .{ .text = "x", .signature = "claude-sig", .source = "claude-opus-5-5" } },
                .{ .tool_use = .{ .id = "t1", .name = "read_file", .input = "{}" } },
            } },
            .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .id = "t1", .content = "B" } }} },
        },
    });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    try testing.expectEqualStrings("high", v.object.get("generationConfig").?.object.get("thinkingConfig").?.object.get("thinkingLevel").?.string);
    const contents = v.object.get("contents").?.array.items;
    try testing.expectEqual(@as(usize, 5), contents.len);
    try testing.expectEqualStrings("model", contents[1].object.get("role").?.string);
    const p1 = contents[1].object.get("parts").?.array.items;
    try testing.expectEqual(@as(usize, 3), p1.len); // text, call, call (no thought)
    try testing.expectEqualStrings("SIG1", p1[1].object.get("thoughtSignature").?.string);
    try testing.expect(p1[2].object.get("thoughtSignature") == null);
    try testing.expectEqual(@as(usize, 0), p1[2].object.get("functionCall").?.object.get("args").?.object.count());
    const p2 = contents[2].object.get("parts").?.array.items;
    try testing.expectEqualStrings("read_file", p2[1].object.get("functionResponse").?.object.get("name").?.string);
    try testing.expectEqualStrings("nope", p2[1].object.get("functionResponse").?.object.get("response").?.object.get("error").?.string);
    const p3 = contents[3].object.get("parts").?.array.items;
    try testing.expectEqual(@as(usize, 1), p3.len);
    try testing.expectEqualStrings(dummy_signature, p3[0].object.get("thoughtSignature").?.string);
}

test "the request: an answer's signature goes back at the end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try build(a, .{
        .model = "gemini-3.5-flash-lite",
        .system = "sys",
        .messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = "hi" }} },
            .{ .role = .assistant, .blocks = &.{
                .{ .text = "Hello." },
                .{ .thinking = .{ .text = "", .signature = "ANS", .source = "gemini-3.5-flash-lite" } },
            } },
            .{ .role = .user, .blocks = &.{.{ .text = "more" }} },
        },
    });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const parts = v.object.get("contents").?.array.items[1].object.get("parts").?.array.items;
    try testing.expectEqual(@as(usize, 2), parts.len);
    try testing.expectEqualStrings("Hello.", parts[0].object.get("text").?.string);
    try testing.expectEqualStrings("ANS", parts[1].object.get("thoughtSignature").?.string);
}
