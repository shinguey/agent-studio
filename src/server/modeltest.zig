//! `agentctl models test NAME`: whether a model works as the agent needs it,
//! with two small requests. First it must call a tool; then the call goes
//! back with its result (and the model's reasoning, as its history would)
//! and it must answer with what it got. What happened is said step by step:
//! a gateway's headers, a model's effort settings and how its reasoning goes
//! back are all checked by it.

const std = @import("std");
const protocol = @import("protocol");
const anthropic = @import("anthropic.zig");
const llm = @import("llm.zig");

const types = protocol.types;
const Allocator = std.mem.Allocator;

const system = "You are being tested by the program that will run you as a coding agent. Use the tools when asked to.";
const question = "Think briefly about how to do this first. Then use the add tool to compute 17 + 25, and answer with the result only.";
const add_tool: anthropic.ToolDef = .{
    .name = "add",
    .description = "Add two numbers.",
    .schema =
    \\{"type":"object","properties":{"a":{"type":"number"},"b":{"type":"number"}},"required":["a","b"],"additionalProperties":false}
    ,
};
/// The longest a test takes.
const max_ms = 240_000;

pub const Test = struct {
    backing: Allocator,
    arena_state: std.heap.ArenaAllocator,
    io: std.Io,
    providers: llm.Configs,
    m: types.Model,
    level: types.Thinking,
    step: u8 = 1,
    call: ?*anthropic.Call = null,
    started_ms: i64,
    step_ms: i64,
    out: std.ArrayList(u8) = .empty,
    ok: bool = false,
    /// The answer of step 1, as it goes back in step 2.
    first: []const anthropic.Block = &.{},

    pub fn start(backing: Allocator, io: std.Io, providers: llm.Configs, m: types.Model, level: types.Thinking) !*Test {
        const t = try backing.create(Test);
        const now = nowMs(io);
        t.* = .{ .backing = backing, .arena_state = .init(backing), .io = io, .providers = providers, .m = m, .level = level, .started_ms = now, .step_ms = now };
        const a = t.arena_state.allocator();
        try t.out.print(a, "{s}: {t} API, {s}, model id {s}, effort {t}\n", .{ m.name, m.api, if (m.endpoint.len > 0) m.endpoint else @tagName(m.provider), if (m.api_model.len > 0) m.api_model else m.name, level });
        try t.send(&.{.{ .role = .user, .blocks = &.{.{ .text = question }} }});
        return t;
    }

    pub fn deinit(t: *Test) void {
        if (t.call) |c| {
            c.cancel();
            c.finish();
        }
        t.arena_state.deinit();
        t.backing.destroy(t);
    }

    pub fn output(t: *const Test) []const u8 {
        return t.out.items;
    }

    fn send(t: *Test, msgs: []const anthropic.ApiMessage) !void {
        const a = t.arena_state.allocator();
        const body = try llm.buildRequest(a, t.m, .{
            .model = t.m.name,
            .effort = llm.effortOf(t.m, t.level),
            .level = t.level,
            .system = system,
            .tools = &.{add_tool},
            .messages = msgs,
        });
        const config = try t.providers.forModel(a, t.m);
        const c = try anthropic.Call.start(t.backing, t.io, config, t.m.api, body);
        c.retries = 1;
        t.call = c;
        t.step_ms = nowMs(t.io);
    }

    /// Goes on; true when it is over (`ok`, `output`).
    pub fn poll(t: *Test) bool {
        const c = t.call orelse return true;
        if (!c.isDone()) {
            if (nowMs(t.io) - t.started_ms < max_ms) return false;
            t.say("step {d}: no answer after {d} s: stopped", .{ t.step, @divTrunc(max_ms, 1000) });
            c.cancel();
            c.finish();
            t.call = null;
            return true;
        }
        const events = c.take();
        defer c.backing.free(events);
        const got = t.collect(events) catch {
            c.finish();
            t.call = null;
            t.say("out of memory", .{});
            return true;
        };
        c.finish();
        t.call = null;
        const secs = @as(f64, @floatFromInt(nowMs(t.io) - t.step_ms)) / 1000.0;
        if (got.failed.len > 0) {
            t.say("step {d}: the request failed after {d:.1} s: {s}", .{ t.step, secs, got.failed });
            if (t.step == 2) t.say("(step 1 worked: what goes back after a tool call is what this endpoint refuses; see \"reasoning_back\" in models.json)", .{});
            return true;
        }
        t.say("step {d}: {s} answered in {d:.1} s · reasoning: {s} · tokens: {d} in ({d} read from the cache), {d} out{s}", .{
            t.step,                                                          if (got.model.len > 0) got.model else "the model", secs,
            if (got.thinking_chars > 0) t.fmt("{d} characters", .{got.thinking_chars}) else if (got.thinking_tokens > 0) t.fmt("{d} tokens, not shown", .{got.thinking_tokens}) else "none",
            got.usage.input + got.usage.cache_read + got.usage.cache_write, got.usage.cache_read,
            got.usage.output,                                                if (got.thinking_tokens > 0) t.fmt(" ({d} reasoning)", .{got.thinking_tokens}) else "",
        });
        if (got.usage.cost) |charged| t.say("   the API says it cost ${d:.6}{s}", .{ charged, if (t.m.priced) t.fmt(" (by the prices of models.json: ${d:.6})", .{t.m.costAt(.{ .input = got.usage.input, .cache_read = got.usage.cache_read, .cache_write = got.usage.cache_write, .output = got.usage.output }, 0)}) else "" });
        if (got.text.len > 0) t.say("   text: {s}", .{clip(got.text, 200)});
        if (t.step == 1) {
            const call = got.tool orelse {
                t.say("step 1: it did not call the tool (stop: {s}): tool calls do not work with this model or endpoint", .{got.stop});
                return true;
            };
            t.say("   tool call: {s} {s}", .{ call.name, clip(call.input, 200) });
            if (!std.mem.eql(u8, call.name, "add")) {
                t.say("step 1: it called a tool that does not exist", .{});
                return true;
            }
            // its answer back, with the result
            const a = t.arena_state.allocator();
            const result = std.fmt.allocPrint(a, "42", .{}) catch "42";
            const msgs = a.dupe(anthropic.ApiMessage, &.{
                .{ .role = .user, .blocks = &.{.{ .text = question }} },
                .{ .role = .assistant, .blocks = t.first },
                .{ .role = .user, .blocks = a.dupe(anthropic.Block, &.{.{ .tool_result = .{ .id = call.id, .content = result } }}) catch return true },
            }) catch return true;
            t.step = 2;
            t.send(msgs) catch |e| {
                t.say("step 2: the request could not start: {t}", .{e});
                return true;
            };
            return false;
        }
        if (std.mem.indexOf(u8, got.text, "42") == null) {
            t.say("step 2: the answer does not have the tool's result (42)", .{});
            return true;
        }
        t.ok = true;
        t.say("OK: it calls tools, takes their results back{s}, and answers.", .{if (got.thinking_chars > 0 or t.hadThinking()) " with its reasoning" else ""});
        return true;
    }

    fn hadThinking(t: *const Test) bool {
        for (t.first) |b| if (b == .thinking and b.thinking.text.len > 0) return true;
        return false;
    }

    const Got = struct {
        model: []const u8 = "",
        text: []const u8 = "",
        thinking_chars: usize = 0,
        thinking_tokens: u64 = 0,
        tool: ?struct { id: []const u8, name: []const u8, input: []const u8 } = null,
        usage: anthropic.Usage = .{},
        stop: []const u8 = "",
        failed: []const u8 = "",
    };

    /// The events of a call, read (copied: the call's memory goes).
    fn collect(t: *Test, events: []const anthropic.Event) !Got {
        const a = t.arena_state.allocator();
        var g: Got = .{};
        const Building = struct { kind: anthropic.BlockKind, text: std.ArrayList(u8) = .empty, sig: []const u8 = "", id: []const u8 = "", name: []const u8 = "", json: std.ArrayList(u8) = .empty };
        var blocks: std.ArrayList(Building) = .empty;
        var index_of: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        var text: std.ArrayList(u8) = .empty;
        for (events) |ev| switch (ev) {
            .start => |s| g.model = try a.dupe(u8, s.model),
            .block_start => |b| {
                try index_of.put(a, b.index, blocks.items.len);
                try blocks.append(a, .{ .kind = b.kind, .id = try a.dupe(u8, b.id), .name = try a.dupe(u8, b.name) });
            },
            .text => |x| if (index_of.get(x.index)) |i| {
                try blocks.items[i].text.appendSlice(a, x.text);
                try text.appendSlice(a, x.text);
            },
            .thinking => |x| if (index_of.get(x.index)) |i| {
                try blocks.items[i].text.appendSlice(a, x.text);
                g.thinking_chars += x.text.len;
            },
            .signature => |x| if (index_of.get(x.index)) |i| {
                blocks.items[i].sig = try a.dupe(u8, x.signature);
            },
            .input_json => |x| if (index_of.get(x.index)) |i| try blocks.items[i].json.appendSlice(a, x.json),
            .block_stop => {},
            .usage => |u| g.usage = u,
            .stop => |s| g.stop = try a.dupe(u8, s.reason),
            .failed => |f| g.failed = try a.dupe(u8, f.message),
        };
        g.text = std.mem.trim(u8, text.items, " \t\r\n");
        g.thinking_tokens = g.usage.thinking;
        var out: std.ArrayList(anthropic.Block) = .empty;
        const source = if (g.model.len > 0) g.model else if (t.m.api_model.len > 0) t.m.api_model else t.m.name;
        for (blocks.items) |b| switch (b.kind) {
            .text => if (b.text.items.len > 0) try out.append(a, .{ .text = b.text.items }),
            .thinking => try out.append(a, .{ .thinking = .{ .text = b.text.items, .signature = b.sig, .source = source } }),
            .tool_use => {
                const input = if (b.json.items.len > 0) b.json.items else "{}";
                try out.append(a, .{ .tool_use = .{ .id = b.id, .name = b.name, .input = input } });
                if (g.tool == null) g.tool = .{ .id = b.id, .name = b.name, .input = input };
            },
            else => {},
        };
        if (t.step == 1) t.first = out.items;
        return g;
    }

    fn say(t: *Test, comptime f: []const u8, args: anytype) void {
        const a = t.arena_state.allocator();
        t.out.print(a, f, args) catch return;
        t.out.append(a, '\n') catch return;
    }

    fn fmt(t: *Test, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(t.arena_state.allocator(), f, args) catch "";
    }
};

fn clip(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}
