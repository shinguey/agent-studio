//! The data the agent server and the UI share: messages, token usage and
//! cost, models, MCP servers, tool permissions, questions.
//! Everything here goes over the wire as JSON (see protocol.zig), so: no
//! pointers to the UI, no allocator-owned containers except plain slices.

const std = @import("std");

// ---------------------------------------------------------------------------
//  Tokens and cost
// ---------------------------------------------------------------------------

/// Tokens of one LLM call, or a sum of them. Same meaning as the usage of the
/// Anthropic API: `input` is the part not read from or written to the cache.
pub const Usage = struct {
    input: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    output: u64 = 0,

    pub fn total(u: Usage) u64 {
        return u.input + u.cache_read + u.cache_write + u.output;
    }

    pub fn add(a: Usage, b: Usage) Usage {
        return .{
            .input = a.input + b.input,
            .cache_read = a.cache_read + b.cache_read,
            .cache_write = a.cache_write + b.cache_write,
            .output = a.output + b.output,
        };
    }
};

pub const Provider = enum {
    mock,
    anthropic,
    deepseek,
    openai,
    gemini,
    /// A model of models.json (a gateway, a server of its own): how it is
    /// called is all in its entry (llm.zig, models.zig).
    custom,

    /// The environment variable of its key (on the server).
    pub fn keyEnv(p: Provider) []const u8 {
        return switch (p) {
            .mock, .custom => "",
            .anthropic => "ANTHROPIC_API_KEY",
            .deepseek => "DEEPSEEK_API_KEY",
            .openai => "OPENAI_API_KEY",
            .gemini => "GEMINI_API_KEY",
        };
    }
};

/// How a provider is called: the Anthropic Messages API, or the OpenAI-style
/// Chat Completions or Responses APIs, or Gemini's generateContent.
pub const Api = enum { anthropic, chat, responses, gemini };

pub const Model = struct {
    /// Unique, what the UI shows (and what turns record).
    name: []const u8,
    provider: Provider = .mock,
    api: Api = .anthropic,
    /// The model id sent to the API ("": `name`).
    api_model: []const u8 = "",
    /// Anthropic: the server-side refusal fallback ("fallbacks": "default").
    fallbacks: bool = false,
    /// It reads no images (deepseek-v4-pro: its API drops them, "[Unsupported
    /// Image]", probed 2026-11-08; deepseek-flash reads them).
    no_images: bool = false,
    /// Context window, tokens.
    context: u64,
    /// Dollars per million tokens.
    price_input: f64,
    price_output: f64,
    price_cache_read: f64,
    price_cache_write: f64,
    /// How fast the mock streams, relative.
    speed: f64 = 1.0,
    /// The prices change at this time (Unix ms; 0: never) by this factor
    /// (introductory prices that end).
    price_change_ms: i64 = 0,
    price_change_factor: f64 = 1,
    /// Off-peak hours (UTC, minutes of the day; from == to: none), when the
    /// prices are multiplied by `offpeak_factor` (DeepSeek: half).
    offpeak_from: u16 = 0,
    offpeak_to: u16 = 0,
    offpeak_factor: f64 = 1,
    /// The lowest effort it takes for "off" ("": the provider's default).
    effort_off: []const u8 = "",
    /// models.json: the endpoint it goes through ("": its provider's).
    endpoint: []const u8 = "",
    /// Not offered (a place kept for the turns of a model that was removed
    /// from models.json, or an unused one).
    hidden: bool = false,
    /// Its prices are known (models.json: false for a model without "price").
    priced: bool = true,
    /// models.json "cost": "reported": what the API says a call cost is
    /// used (OpenRouter's usage.cost), the prices only when it says nothing.
    cost_reported: bool = false,

    /// At the current list prices.
    pub fn cost(m: Model, u: Usage) f64 {
        return m.costAt(u, 0);
    }

    /// At the prices of the time `ms` (Unix ms; 0: before any change).
    /// It reads the images a prompt carries.
    pub fn readsImages(m: Model) bool {
        return !m.no_images;
    }

    /// The cost of a call: what the API reported (`reported`, when the model
    /// uses it), else from the prices, else unknown (0).
    pub fn callCost(m: Model, u: Usage, reported: ?f64, ms: i64) struct { cost: f64, kind: CostKind } {
        if (m.cost_reported) if (reported) |r| return .{ .cost = r, .kind = .reported };
        if (!m.priced) return .{ .cost = 0, .kind = .unknown };
        return .{ .cost = m.costAt(u, ms), .kind = .prices };
    }

    pub fn costAt(m: Model, u: Usage, ms: i64) f64 {
        const f = 1.0 / 1_000_000.0;
        var k: f64 = 1;
        if (ms > 0 and m.price_change_ms > 0 and ms >= m.price_change_ms) k *= m.price_change_factor;
        if (ms > 0 and m.offpeak_from != m.offpeak_to) {
            const minute: u16 = @intCast(@mod(@divFloor(ms, 60_000), 24 * 60));
            const in = if (m.offpeak_from < m.offpeak_to)
                minute >= m.offpeak_from and minute < m.offpeak_to
            else
                minute >= m.offpeak_from or minute < m.offpeak_to;
            if (in) k *= m.offpeak_factor;
        }
        return k * (@as(f64, @floatFromInt(u.input)) * m.price_input * f +
            @as(f64, @floatFromInt(u.output)) * m.price_output * f +
            @as(f64, @floatFromInt(u.cache_read)) * m.price_cache_read * f +
            @as(f64, @floatFromInt(u.cache_write)) * m.price_cache_write * f);
    }
};

/// The models. Turns store an index into this table: only append.
/// The mock ones play scripts (names and prices made up). The Claude prices
/// are the first-party API's (2026-10): cache writes are 1.25x input (5 min
/// TTL); Claude Haiku 5.5's are for prompts up to 100K tokens, its cache
/// read price assumed at 0.1x.
/// The server sends its list (these, then those of models.json: `models`).
pub const builtin_models = [_]Model{
    .{ .name = "mock-large", .context = 200_000, .price_input = 3, .price_output = 15, .price_cache_read = 0.30, .price_cache_write = 3.75 },
    .{ .name = "mock-fast", .context = 200_000, .price_input = 0.8, .price_output = 4, .price_cache_read = 0.08, .price_cache_write = 1.0, .speed = 2.0 },
    .{ .name = "mock-reasoning", .context = 1_000_000, .price_input = 5, .price_output = 25, .price_cache_read = 0.50, .price_cache_write = 6.25, .speed = 0.7 },
    .{ .name = "claude-opus-5-5", .provider = .anthropic, .fallbacks = true, .context = 1_000_000, .price_input = 4, .price_output = 20, .price_cache_read = 0.20, .price_cache_write = 5 },
    .{ .name = "claude-sonnet-5-5", .provider = .anthropic, .fallbacks = true, .context = 1_000_000, .price_input = 2, .price_output = 10, .price_cache_read = 0.20, .price_cache_write = 2.5 },
    .{ .name = "claude-haiku-5-5", .provider = .anthropic, .context = 1_000_000, .price_input = 0.10, .price_output = 0.50, .price_cache_read = 0.01, .price_cache_write = 0.125 },
    .{ .name = "claude-fable-5-1", .provider = .anthropic, .fallbacks = true, .context = 1_000_000, .price_input = 10, .price_output = 50, .price_cache_read = 0.25, .price_cache_write = 12.5 },
    // DeepSeek (2026-11 peak prices; off-peak is half): no cache-write premium
    .{ .name = "deepseek-flash", .provider = .deepseek, .api = .chat, .context = 1_048_576, .price_input = 0.30, .price_output = 1.20, .price_cache_read = 0.006, .price_cache_write = 0.30, .offpeak_from = 16 * 60 + 30, .offpeak_to = 30, .offpeak_factor = 0.5 },
    .{ .name = "deepseek-v4-pro", .provider = .deepseek, .api = .chat, .no_images = true, .context = 1_048_576, .price_input = 1.32, .price_output = 3.96, .price_cache_read = 0.044, .price_cache_write = 1.32, .offpeak_from = 16 * 60 + 30, .offpeak_to = 30, .offpeak_factor = 0.5 },
    .{ .name = "deepseek-flash/responses", .provider = .deepseek, .api = .responses, .api_model = "deepseek-flash", .context = 1_048_576, .price_input = 0.30, .price_output = 1.20, .price_cache_read = 0.006, .price_cache_write = 0.30, .offpeak_from = 16 * 60 + 30, .offpeak_to = 30, .offpeak_factor = 0.5 },
    .{ .name = "deepseek-v4-pro/responses", .provider = .deepseek, .api = .responses, .no_images = true, .api_model = "deepseek-v4-pro", .context = 1_048_576, .price_input = 1.32, .price_output = 3.96, .price_cache_read = 0.044, .price_cache_write = 1.32, .offpeak_from = 16 * 60 + 30, .offpeak_to = 30, .offpeak_factor = 0.5 },
    // OpenAI (2026-11 list prices; cache writes at the 30-minute price).
    // The Responses API first: with tools, its Chat Completions cannot reason.
    .{ .name = "gpt-6.1-sol", .provider = .openai, .api = .responses, .context = 1_000_000, .price_input = 2, .price_output = 10, .price_cache_read = 0.10, .price_cache_write = 2.50 },
    .{ .name = "gpt-6.1-terra", .provider = .openai, .api = .responses, .context = 1_000_000, .price_input = 1, .price_output = 5, .price_cache_read = 0.05, .price_cache_write = 1.25 },
    .{ .name = "gpt-6-luna", .provider = .openai, .api = .responses, .context = 1_000_000, .price_input = 0.10, .price_output = 0.50, .price_cache_read = 0.01, .price_cache_write = 0.125 },
    .{ .name = "gpt-6.1-terra/chat", .provider = .openai, .api = .chat, .api_model = "gpt-6.1-terra", .context = 1_000_000, .price_input = 1, .price_output = 5, .price_cache_read = 0.05, .price_cache_write = 1.25 },
    // Gemini (2026-11 paid-tier prices: Gemini 4 Argon's until 2026-11-30 and
    // 3.8 Flash's until 2026-12-31 are introductory, then double). Caching is
    // implicit: no cache writes.
    // 2026-12-01T00:00Z and 2027-01-01T00:00Z: the prices double
    .{ .name = "gemini-4-argon", .provider = .gemini, .api = .gemini, .context = 1_048_576, .price_input = 2, .price_output = 10, .price_cache_read = 0.10, .price_cache_write = 2, .price_change_ms = 1_796_083_200_000, .price_change_factor = 2 },
    .{ .name = "gemini-3.8-flash", .provider = .gemini, .api = .gemini, .context = 1_048_576, .price_input = 0.75, .price_output = 3.75, .price_cache_read = 0.075, .price_cache_write = 0.75, .price_change_ms = 1_798_761_600_000, .price_change_factor = 2 },
    .{ .name = "gemini-3.5-flash-lite", .provider = .gemini, .api = .gemini, .context = 1_048_576, .price_input = 0.30, .price_output = 2.50, .price_cache_read = 0.03, .price_cache_write = 0.30, .effort_off = "minimal" },
};

/// The models of this process: the built-in ones, then from `first_custom` on
/// those of models.json (the server sets it once, at the start, from
/// models.zig; the app, from the server's hello). Turns store an index into it.
pub var models: []const Model = &builtin_models;

/// The index of the first model of models.json (the built-in table can grow
/// up to it without moving them).
pub const first_custom = 128;

/// The model id an API answers with, to our table (the first match).
pub fn modelByApiId(provider: Provider, id: []const u8) ?u8 {
    for (models, 0..) |m, i| {
        if (m.hidden) continue;
        const api_id = if (m.api_model.len > 0) m.api_model else m.name;
        if (m.provider == provider and std.mem.eql(u8, api_id, id)) return @intCast(i);
    }
    return modelIndex(id);
}

pub fn modelIndex(name: []const u8) ?u8 {
    for (models, 0..) |m, i| if (!m.hidden and std.mem.eql(u8, m.name, name)) return @intCast(i);
    return null;
}

comptime {
    std.debug.assert(builtin_models.len <= first_custom);
}

/// The effort (how much the model thinks). Append only: chats store it.
pub const Thinking = enum(u8) {
    off,
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn label(t: Thinking) []const u8 {
        return @tagName(t);
    }

    /// Tokens the mock "spends" thinking per thinking step.
    pub fn budget(t: Thinking) u64 {
        return switch (t) {
            .off => 0,
            .low => 180,
            .medium => 640,
            .high => 2100,
            .xhigh => 4200,
            .max => 8000,
        };
    }

    /// How long a thinking step lasts, relative.
    pub fn slowness(t: Thinking) f64 {
        return switch (t) {
            .off => 0,
            .low => 0.5,
            .medium => 1.0,
            .high => 1.8,
            .xhigh => 2.6,
            .max => 3.5,
        };
    }
};

/// "812", "12.4k", "1.25M"
pub const Tok = struct {
    n: u64,
    pub fn format(t: Tok, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const f: f64 = @floatFromInt(t.n);
        if (t.n < 1000) return w.print("{d}", .{t.n});
        if (t.n < 1_000_000) return w.print("{d:.1}k", .{f / 1000.0});
        return w.print("{d:.2}M", .{f / 1_000_000.0});
    }
};

pub fn tok(n: u64) Tok {
    return .{ .n = n };
}

/// "$0.0123", "$1.24"
pub const Money = struct {
    v: f64,
    pub fn format(m: Money, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (m.v < 1.0) return w.print("${d:.4}", .{m.v});
        return w.print("${d:.2}", .{m.v});
    }
};

pub fn money(v: f64) Money {
    return .{ .v = v };
}

/// "0.8s", "1m 05s"
pub const Secs = struct {
    s: f64,
    pub fn format(x: Secs, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (x.s < 60) return w.print("{d:.1}s", .{x.s});
        const total: u64 = @intFromFloat(@max(0, x.s));
        return w.print("{d}m {d:0>2}s", .{ total / 60, total % 60 });
    }
};

pub fn secs(s: f64) Secs {
    return .{ .s = s };
}

// ---------------------------------------------------------------------------
//  MCP servers
// ---------------------------------------------------------------------------

/// A tool of a real MCP server.
/// How the `ssh` tool logs in to a host.
pub const SshAuth = enum {
    password,
    /// a private key without a passphrase
    key,
    key_passphrase,

    pub fn label(a: SshAuth) []const u8 {
        return switch (a) {
            .password => "password",
            .key => "key",
            .key_passphrase => "key with a passphrase",
        };
    }

    /// A password or a passphrase goes with it.
    pub fn needsSecret(a: SshAuth) bool {
        return a != .key;
    }
};

/// A host the `ssh` tool can reach, by its name. Its password or passphrase
/// is not here: the server keeps those in a file of its own (never in the
/// log, never sent to the apps).
/// How the agent's tools reach a host.
pub const HostKind = enum {
    /// OpenSSH (a Unix shell there).
    ssh,
    /// fts.exe (src/fts) on a machine without ssh, Windows mostly: HTTP with
    /// its token (the secret); commands through cmd.exe; files in the folder
    /// fts.exe serves.
    fts,
};

pub const SshHost = struct {
    /// What the agent calls it: letters, digits, - and _.
    name: []const u8,
    kind: HostKind = .ssh,
    host: []const u8,
    port: u16 = 22,
    user: []const u8,
    auth: SshAuth = .key,
    /// key, key_passphrase: the private key's path on the server's machine.
    key_path: []const u8 = "",
    /// The server has its password or passphrase.
    has_secret: bool = false,
    /// For the agent: what the host is ("staging web server").
    description: []const u8 = "",
    /// Where its commands start and its relative paths are ("": the user's
    /// home folder; fts: a folder inside the one fts.exe serves, "" its root).
    folder: []const u8 = "",
    /// Its Python (a venv's, e.g. /opt/venvs/ana/bin/python): the one
    /// ssh_run_script runs .py scripts with, and the one the agent is told
    /// to use there ("": python3).
    python: []const u8 = "",
    /// Reached through this other host (its name; "": directly): a jump
    /// host, a bastion. It may itself have a `via` (3 hops at most).
    via: []const u8 = "",
    /// ssh -A: commands there may use the ssh-agent of the server's user
    /// (to log in further: git, another host). Off unless asked for: root
    /// on that host can use the agent while a connection is open.
    forward_agent: bool = false,
};

pub const McpTool = struct {
    /// What the agent calls: "<server>__<tool>".
    name: []const u8,
    /// The server's own name for it.
    tool: []const u8,
    description: []const u8 = "",
    /// JSON Schema of the arguments (raw JSON).
    input_schema: []const u8 = "{}",
    /// The server says it changes nothing (annotations.readOnlyHint).
    read_only: bool = false,
    /// It must be called as a task (execution.taskSupport "required").
    task: bool = false,
};

/// A name an environment variable can have (letters, digits, _; not a
/// digit first).
pub fn isEnvName(s: []const u8) bool {
    if (s.len == 0 or s.len > 128 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// "NAME=FROM" (or "NAME"): the variable a server gets, and where its value
/// comes from.
pub fn envEntry(e: []const u8) struct { name: []const u8, from: []const u8 } {
    const i = std.mem.indexOfScalar(u8, e, '=') orelse return .{ .name = e, .from = e };
    return .{ .name = e[0..i], .from = e[i + 1 ..] };
}

/// When the master agent is prompted by itself (all off: only by the user).
pub const MasterTriggers = struct {
    /// An agent waits for an approval or for answers.
    waiting: bool = false,
    /// A run failed (the model request, or an error notice).
    errors: bool = false,
    /// A chat's cost goes over this many dollars (0: off).
    cost_over: f64 = 0,
    /// A periodic check, every this many minutes (0: off).
    every_minutes: u32 = 0,
    /// An agent at work (a subagent too) shows no progress, no new message
    /// or output, for this many minutes (0: off): it may be stuck.
    stalled_minutes: u32 = 0,

    pub fn any(t: MasterTriggers) bool {
        return t.waiting or t.errors or t.cost_over > 0 or t.every_minutes > 0 or t.stalled_minutes > 0;
    }
};

/// How a real MCP server's tools reach the model. `always`: declared in every
/// request. `on_demand`: found with tool_search, declared once found, so they
/// cost nothing until needed. `auto`: declared, until all the `auto` servers'
/// definitions together weigh more than `mcp_auto_hide_tokens`.
pub const McpExposure = enum { auto, always, on_demand };
pub const mcp_auto_hide_tokens = 2000;

pub const McpServer = struct {
    name: []const u8,
    /// "builtin" (tools of the agent itself), "mock" (simulated), "stdio"
    /// (a real MCP server: a process the worker starts), or "http" (a real
    /// one at a URL: Streamable HTTP).
    transport: []const u8,
    description: []const u8,
    /// The names the agent calls.
    tools: []const []const u8,
    /// Tokens its tool definitions take in the context.
    schema_tokens: u64,
    enabled: bool = true,
    /// stdio: the command line that starts it; http: the URL, then
    /// "Header: value" arguments (`${NAME}` in a value: a variable of `env`).
    command: []const []const u8 = &.{},
    /// Variables of the agent server's environment this server gets, and
    /// nothing else the agent runs: "NAME", or "NAME=FROM" (NAME set to the
    /// value of FROM). Only names are kept, never values. The agent's
    /// commands, hooks and Python never see any variable a server lists.
    env: []const []const u8 = &.{},
    /// stdio: the tools the workers found, with their schemas.
    defs: []const McpTool = &.{},
    /// stdio: "" (not started yet), "ready", or what went wrong.
    status: []const u8 = "",
    exposure: McpExposure = .auto,

    pub fn isReal(s: McpServer) bool {
        return std.mem.eql(u8, s.transport, "stdio") or std.mem.eql(u8, s.transport, "http");
    }
};

/// Tokens of the system prompt (without the tool definitions).
pub const system_tokens: u64 = 2400;

// ---------------------------------------------------------------------------
//  Tool permissions
// ---------------------------------------------------------------------------

/// What a tool can do to the user's machine or the outside world.
pub const Risk = enum {
    read,
    write,
    exec,
    network,
    /// A tool of an MCP server that does not say it is read-only.
    external,

    pub fn label(r: Risk) []const u8 {
        return switch (r) {
            .read => "read only",
            .write => "changes files",
            .exec => "runs a command",
            .network => "uses the network",
            .external => "MCP tool",
        };
    }
    pub fn color(r: Risk) []const u8 {
        return switch (r) {
            .read => "#3DD68C",
            .write => "#F5B83D",
            .exec => "#FF8A65",
            .network => "#64B5F6",
            .external => "#C9A0FF",
        };
    }
    pub fn background(r: Risk) []const u8 {
        return switch (r) {
            .read => "#1F3B2E",
            .write => "#3A3220",
            .exec => "#3A2620",
            .network => "#1E2E40",
            .external => "#2E2440",
        };
    }
};

/// The risk of a built-in or simulated tool, by its name (State.riskOf
/// also knows the tools of the real MCP servers).
/// A chat's name: a lowercase letter, then up to 31 of a-z 0-9 _ - ("" is
/// no name).
pub fn validChatName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (name[0] < 'a' or name[0] > 'z') return false;
    for (name[1..]) |ch| switch (ch) {
        'a'...'z', '0'...'9', '_', '-' => {},
        else => return false,
    };
    return true;
}

test validChatName {
    try std.testing.expect(validChatName("reviewer"));
    try std.testing.expect(validChatName("a1_b-c"));
    try std.testing.expect(!validChatName(""));
    try std.testing.expect(!validChatName("1abc"));
    try std.testing.expect(!validChatName("Reviewer"));
    try std.testing.expect(!validChatName("a b"));
    try std.testing.expect(!validChatName("abcdefghijklmnopqrstuvwxyz0123456"));
}

pub fn riskOf(tool: []const u8) Risk {
    // send_prompt, stop_chat: the master agent acting on other agents
    // ask_workspace, message_chat: an agent asking another workspace's
    // watch_create: it says what later checks may run with nobody asked
    const writes = [_][]const u8{ "edit_file", "write_file", "create_pr", "comment", "send_prompt", "stop_chat", "ask_workspace", "message_chat", "ssh_upload", "ssh_download", "watch_create", "propose_task" };
    const net = [_][]const u8{ "search", "fetch", "web_fetch", "web_search" };
    if (std.mem.eql(u8, tool, "bash") or std.mem.eql(u8, tool, "ssh") or std.mem.eql(u8, tool, "ssh_run_script") or std.mem.eql(u8, tool, "python") or std.mem.eql(u8, tool, "task_input")) return .exec;
    for (writes) |w| if (std.mem.eql(u8, tool, w)) return .write;
    for (net) |w| if (std.mem.eql(u8, tool, w)) return .network;
    return .read;
}

// ---------------------------------------------------------------------------
//  web_fetch and local addresses
// ---------------------------------------------------------------------------

/// What a web_fetch call's shown input ends with when it reaches a local or
/// LAN address: it is asked for in every permission mode (unless a rule
/// allows the site).
pub const local_mark = "(local address)";

/// The host of "https://user@host:8080/path" ("host"; "[::1]" -> "::1").
pub fn hostOf(url: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return "";
    var auth = url[sep + 3 ..];
    auth = auth[0 .. std.mem.indexOfAny(u8, auth, "/?# ") orelse auth.len];
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| auth = auth[at + 1 ..];
    if (auth.len > 0 and auth[0] == '[') return auth[1 .. std.mem.indexOfScalar(u8, auth, ']') orelse auth.len];
    return auth[0 .. std.mem.indexOfScalar(u8, auth, ':') orelse auth.len];
}

/// Loopback, private (RFC 1918, fc00::/7), link-local (169.254/16, with the
/// clouds' metadata address; fe80::/10), shared (100.64/10) or unspecified.
pub fn isLocalIp(a: std.Io.net.IpAddress) bool {
    return switch (a) {
        .ip4 => |x| isLocal4(x.bytes),
        .ip6 => |x| blk: {
            const b = x.bytes;
            // an IPv4 address in IPv6 (::ffff:a.b.c.d, ::a.b.c.d)
            if (std.mem.allEqual(u8, b[0..10], 0) and ((b[10] == 0xff and b[11] == 0xff) or (b[10] == 0 and b[11] == 0)))
                break :blk isLocal4(b[12..16].*);
            break :blk (b[0] & 0xfe) == 0xfc or (b[0] == 0xfe and (b[1] & 0x80) == 0x80);
        },
    };
}

fn isLocal4(b: [4]u8) bool {
    return b[0] == 127 or b[0] == 10 or b[0] == 0 or
        (b[0] == 172 and (b[1] & 0xf0) == 16) or
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 169 and b[1] == 254) or
        (b[0] == 100 and (b[1] & 0xc0) == 64);
}

/// A host that is local by its name or address alone: localhost, a local IP,
/// a name of the local network (".local", ".lan", ".internal", ".home.arpa",
/// or one without a dot). A public name may still lead to a local address:
/// web_fetch looks at the addresses too.
pub fn isLocalHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (std.Io.net.IpAddress.parse(host, 0)) |a| return isLocalIp(a) else |_| {}
    const h = std.mem.trimEnd(u8, host, ".");
    if (std.mem.indexOfScalar(u8, h, '.') == null) return true;
    for ([_][]const u8{ ".localhost", ".local", ".lan", ".internal", ".intranet", ".home.arpa", ".localdomain" }) |s| {
        if (h.len > s.len and std.ascii.endsWithIgnoreCase(h, s)) return true;
    }
    return false;
}

/// A web_fetch call (its shown input) that must be asked for: a local host,
/// or a call that asks to reach a local address ("local": true).
pub fn fetchNeedsApproval(input: []const u8) bool {
    // the call's JSON itself (the mock's "/tool web_fetch {...}")
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, input, " \t\r\n"), "{")) {
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const T = struct { url: []const u8 = "", local: bool = false };
        const t = std.json.parseFromSliceLeaky(T, fba.allocator(), input, .{ .ignore_unknown_fields = true }) catch return true;
        return t.local or isLocalHost(hostOf(t.url));
    }
    return std.mem.indexOf(u8, input, local_mark) != null or isLocalHost(hostOf(input));
}

test "local addresses" {
    try std.testing.expectEqualStrings("example.com", hostOf("https://u:p@example.com:8080/x?y"));
    try std.testing.expectEqualStrings("::1", hostOf("http://[::1]:3000/"));
    try std.testing.expectEqualStrings("10.0.0.5", hostOf("http://10.0.0.5"));
    for ([_][]const u8{ "localhost", "127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.50", "169.254.169.254", "100.64.0.1", "0.0.0.0", "::1", "fd00::1", "fe80::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "nas", "printer.local", "dev.lan", "db.internal", "x.home.arpa", "app.localhost" }) |h| {
        if (!isLocalHost(h)) {
            std.debug.print("not local: {s}\n", .{h});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "example.com", "8.8.8.8", "172.32.0.1", "192.169.0.1", "100.128.0.1", "2001:4860::8888", "::ffff:8.8.8.8", "local.example.com" }) |h| {
        if (isLocalHost(h)) {
            std.debug.print("local: {s}\n", .{h});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(fetchNeedsApproval("http://localhost:3000/"));
    try std.testing.expect(fetchNeedsApproval("https://devbox.example.com/  (local address)"));
    try std.testing.expect(!fetchNeedsApproval("https://ziglang.org/learn/"));
    try std.testing.expect(fetchNeedsApproval("{\"url\": \"https://devbox.example.com/\", \"local\": true}"));
    try std.testing.expect(fetchNeedsApproval("{\"url\": \"http://127.0.0.1:8080/\"}"));
    try std.testing.expect(!fetchNeedsApproval("{\"url\": \"https://ziglang.org/\"}"));
}

/// What the server does for a chat that waits for the user while no app is
/// connected (types.Unattended).
pub const UnattendedAction = enum { deny, stop };

/// A chat waits for an approval or answers, and no app has been connected for
/// `minutes`: the call is denied and the questions skipped (`deny`, the agent
/// goes on, told why), or the run stops. 0: it waits (the default).
pub const Unattended = struct { minutes: u32 = 0, action: UnattendedAction = .deny };

/// Memory dreams (memory.zig): off; observe (the dream only writes its
/// diary); propose (its changes to notes and the tasks it proposes wait for
/// the user).
pub const DreamMode = enum { off, observe, propose };

/// When the server starts a dream in a workspace by itself: at least `hours`
/// since the last one, at least `chats` new chats of the user's since then,
/// nothing running there. `max_cost`: its budget in dollars.
pub const DreamSetting = struct { mode: DreamMode = .off, hours: u16 = 24, chats: u16 = 5, max_cost: f64 = 1.0 };

/// Who sent an inbox item.
pub const InboxFrom = enum { user, agent, goal, dream, routine };
/// Urgency of an inbox item.
pub const InboxPriority = enum { low, normal, high };
/// Lifecycle state of an inbox item, with explicit read and completion receipts.
pub const InboxState = enum { unread, read, in_progress, done, dismissed, rerouted };
/// Kind of inbox payload (unifies cross-workspace messages, tasks, dream proposals, and roll-ups).
pub const InboxKind = enum { note, task, dream_note, dream_task, dream_split, dream_tool, rollup };
/// Per-workspace opt-in auto-pickup policy for unread inbox items.
pub const InboxMode = enum { off, observe, ask, auto };
pub const InboxSetting = struct { mode: InboxMode = .off, max_cost: f64 = 1.0 };

/// An item queued in a workspace's inbox (`target_workspace > 0`) or the
/// global HQ inbox (`target_workspace == 0`).
pub const InboxItem = struct {
    id: u64,
    /// 0 = global HQ inbox; > 0 = workspace id.
    target_workspace: u32 = 0,
    from_kind: InboxFrom = .user,
    from_workspace: u32 = 0,
    from_chat: u32 = 0,
    kind: InboxKind = .note,
    priority: InboxPriority = .normal,
    subject: []const u8,
    body: []const u8 = "",
    /// Linked Goal id (0 if none; used in Phase 3).
    goal_id: u64 = 0,
    created_at: i64 = 0,
    due_at: i64 = 0,
    /// Unix ms after which an unread/read proposal expires (0: never).
    expires_at: i64 = 0,
    state: InboxState = .unread,
    /// Read receipt: when it was first read and by which chat (0: user / UI / CLI).
    read_at: i64 = 0,
    read_by_chat: u32 = 0,
    /// Chat working on or created for this item (0: none).
    claimed_chat: u32 = 0,
    done_at: i64 = 0,
    outcome: []const u8 = "",
    rerouted_to: u32 = 0,
    /// Whether starting this item should create a git worktree when in a git repo.
    worktree: bool = true,

    pub fn isOpen(it: InboxItem) bool {
        return it.state == .unread or it.state == .read or it.state == .in_progress;
    }

    pub fn isDreamProposal(it: InboxItem) bool {
        return it.kind == .dream_note or it.kind == .dream_task or it.kind == .dream_split or it.kind == .dream_tool;
    }
};

/// Accept/dismiss counts for dream/proactive inbox proposals (accept-rate tracking).
pub const InboxStats = struct { accepted: u32 = 0, dismissed: u32 = 0 };

/// Lifecycle status of a long-term Goal / Vision above individual workspaces.
pub const GoalStatus = enum { active, paused, done, archived };
/// Lifecycle status of a task under a Goal.
pub const GoalTaskStatus = enum { proposed, ready, in_progress, blocked, done, dropped };

pub const GoalTask = struct {
    id: u32,
    title: []const u8,
    detail: []const u8 = "",
    status: GoalTaskStatus = .ready,
    /// Target workspace id (0: unassigned / global HQ).
    workspace_id: u32 = 0,
    /// Linked InboxItem id once dispatched (0: not yet dispatched).
    inbox_item_id: u64 = 0,
    /// Linked executing chat id (0: none).
    chat_id: u32 = 0,
    due_at: i64 = 0,
    outcome: []const u8 = "",
};

/// A long-term Goal / Vision tracked in the hub (narrative brief on disk at
/// `<data>/goals/<slug>.md`, discussion thread in HQ/master workspace).
pub const Goal = struct {
    id: u64,
    slug: []const u8,
    title: []const u8,
    summary: []const u8 = "",
    /// Isolation group (default: "default"; enforced in Phase 4).
    group: []const u8 = "default",
    status: GoalStatus = .active,
    /// Dedicated discussion chat id in HQ/master workspace.
    hq_chat_id: u32 = 0,
    created_at: i64 = 0,
    updated_at: i64 = 0,
    target_at: i64 = 0,
    /// Opt-in: automatically prompt `hq_chat_id` when a linked task rolls up.
    auto_review: bool = false,
    tasks: []const GoalTask = &.{},

    pub fn doneCount(g: Goal) usize {
        var n: usize = 0;
        for (g.tasks) |t| if (t.status == .done) {
            n += 1;
        };
        return n;
    }
};

/// Isolation & provider policy for a workspace group (e.g. "work", "personal").
/// Cross-workspace memory, inbox, asks, and Goals stay inside the same group
/// unless explicitly bridged via `bridge_groups`.
pub const GroupPolicy = struct {
    group: []const u8,
    /// Allowed provider names ("anthropic", "openai", "deepseek", "gemini") or
    /// exact model names; empty means all providers/models are allowed.
    allowed_providers: []const []const u8 = &.{},
    /// Other group names explicitly allowed to communicate with this group.
    bridge_groups: []const []const u8 = &.{},
};

/// Kind of scheduled WorkBuddy routine.
pub const RoutineKind = enum { briefing, weekly_rollup, stale_check, custom };
/// Trust ramp for scheduled routines (default: observe — posts to HQ inbox only).
pub const RoutineMode = enum { off, observe, active };

pub const Routine = struct {
    id: u64,
    name: []const u8,
    kind: RoutineKind = .briefing,
    mode: RoutineMode = .observe,
    group: []const u8 = "default",
    /// Minimum hours between runs (default 24).
    every_hours: u32 = 24,
    /// Optional preferred local hour (0..23; null = any hour).
    hour_local: ?u8 = null,
    /// Optional preferred weekday (0=Sun..6=Sat; null = any day).
    weekday: ?u8 = null,
    prompt: []const u8 = "",
    max_cost: f64 = 0.5,
    model: u8 = 0,
    last_run_at: i64 = 0,
    last_chat_id: u32 = 0,
};

/// Optional outbound notification hook (secrets kept in secret_store, never in log).
pub const AlertConfig = struct {
    enabled: bool = false,
    /// Generic HTTP POST JSON webhook URL (optional Authorization header via secret "alert:WEBHOOK_TOKEN").
    webhook_url: []const u8 = "",
    /// Telegram chat id (uses secret "alert:TELEGRAM_BOT_TOKEN" from secret_store).
    telegram_chat_id: []const u8 = "",
    on_waiting: bool = true,
    on_done: bool = true,
    on_rollup: bool = true,
    on_routine: bool = true,
};

/// 1-channel-per-workspace mapping for Enterprise Microsoft Teams (optional; requires channel scopes).
pub const TeamsChannelMap = struct {
    team_id: []const u8,
    channel_id: []const u8,
    workspace_id: u32,
    label: []const u8 = "",
};

/// Enterprise Microsoft Teams bridge configuration (docs/teams-plan.md).
/// Tokens live exclusively in secret_store ("teams:refresh_token", "teams:access_token", "teams:workflow_token").
pub const TeamsConfig = struct {
    enabled: bool = false,
    /// Entra ID tenant ("organizations", "common", or tenant GUID).
    tenant_id: []const u8 = "organizations",
    /// Registered public client app ID for Device Code flow.
    client_id: []const u8 = "",
    /// Self-chat Graph ID ("" = auto-discover via /me/chats oneOnOne).
    self_chat_id: []const u8 = "",
    /// Isolation groups permitted to bridge with Enterprise Teams (never leaks "personal").
    allowed_groups: []const []const u8 = &.{"work"},
    /// Allow explicit `allow <code>` / `always <code>` / `deny <code>` remote approvals from Teams.
    allow_remote_approve: bool = true,
    /// Optional Power Automate / Teams Workflows webhook URL fallback when IT blocks Entra ID consent.
    workflow_webhook_url: []const u8 = "",
    /// Optional 1-channel-per-workspace mappings.
    channel_map: []const TeamsChannelMap = &.{},
    /// Optional Graph / OAuth base URL overrides for fake-API tests ("" = official Microsoft endpoints).
    graph_base_url: []const u8 = "",
    auth_base_url: []const u8 = "",
    /// Phase 8 opt-in Microsoft 365 Graph scopes (all gated by allowed_groups; never auto-sends email).
    m365_calendar: bool = false,
    m365_mail_read: bool = false,
    m365_mail_draft: bool = false,
    m365_transcripts: bool = false,
    /// Auto Meeting Prep lead time in minutes before upcoming meetings (0 = off).
    m365_prep_minutes: u32 = 0,
};

/// A reusable prompt / workflow template stored as Markdown under `<data>/templates/`
/// (global) or `<ws>/.agents/templates/` (workspace-local).
pub const TemplateInfo = struct {
    slug: []const u8,
    title: []const u8,
    description: []const u8 = "",
    /// "global" or "workspace".
    scope: []const u8 = "global",
    group: []const u8 = "default",
    pinned: bool = false,
    /// `{{placeholder}}` variable names extracted from `body`.
    variables: []const []const u8 = &.{},
    body: []const u8 = "",
};

/// A ranked hit returned by `Command.global_search` (Ctrl+K Command Palette / `agentctl search`).
pub const SearchHit = struct {
    /// "workspace", "chat", "goal", "inbox", "followup", "toolbox", "template", "memory", "doc".
    kind: []const u8,
    /// Item identifier (numeric id string, tool name, template slug, or memory note name).
    id: []const u8,
    title: []const u8,
    subtitle: []const u8 = "",
    workspace_id: u32 = 0,
    chat_id: u32 = 0,
    score: i32 = 0,
};

/// Kind of personal follow-up tracked in the hub (Phase 7).
pub const FollowUpKind = enum { reminder, waiting_on, promised };
/// Lifecycle state of a reminder or human commitment.
pub const FollowUpState = enum { open, snoozed, done, cancelled };

/// Unified one-shot reminder, "Waiting on X" tracker, or "Promised X" commitment.
pub const FollowUp = struct {
    id: u64,
    kind: FollowUpKind = .reminder,
    title: []const u8,
    detail: []const u8 = "",
    /// Human counterparty for `waiting_on` / `promised` (e.g. "Alice").
    person: []const u8 = "",
    /// Due time in Unix ms (0 = no fixed deadline).
    due_at: i64 = 0,
    /// Snoozed until Unix ms (0 = not snoozed).
    snoozed_until: i64 = 0,
    state: FollowUpState = .open,
    group: []const u8 = "default",
    workspace_id: u32 = 0,
    goal_id: u64 = 0,
    chat_id: u32 = 0,
    created_at: i64 = 0,
    notified_at: i64 = 0,
    done_at: i64 = 0,

    pub fn isOpen(f: FollowUp) bool {
        return f.state == .open or f.state == .snoozed;
    }

    pub fn effectiveDue(f: FollowUp) i64 {
        if (f.state == .snoozed and f.snoozed_until > 0) return f.snoozed_until;
        return f.due_at;
    }
};

/// Cache-safe role model tiers and soft spend guardrails (Phase 7).
pub const ModelPolicy = struct {
    /// Preferred fast/cheap model for Entrance, Triage, Routines, Prep, Dreams ("" = auto).
    fast_model: []const u8 = "",
    /// Preferred strong model for deep/coding workspaces ("" = auto).
    strong_model: []const u8 = "",
    /// Soft daily spend guardrail in USD (0 = disabled).
    daily_budget_usd: f64 = 0,
    /// Soft monthly spend guardrail in USD (0 = disabled).
    monthly_budget_usd: f64 = 0,
    /// Emit a soft warning alert on Board / Teams / webhook when a cap is exceeded.
    alert_on_cap: bool = true,
};

/// Speech-to-Text backend choice (Phase 9).
pub const SttBackend = enum { local_whisper, openai, gemini };

/// Pluggable Voice / Audio Speech-to-Text configuration (Phase 9).
/// Local `whisper.cpp` CLI is 100% offline (safe for strict `work` groups);
/// cloud backends (`openai`, `gemini`) reuse server API keys and obey isolation group policies.
pub const SttConfig = struct {
    enabled: bool = false,
    backend: SttBackend = .local_whisper,
    /// Path to `whisper-cli` / `main` executable (or custom local CLI taking `-m MODEL -f FILE -nt`).
    whisper_bin: []const u8 = "",
    /// Path to ggml Whisper model file (e.g. `ggml-base.en.bin`).
    whisper_model: []const u8 = "",
    /// Optional BCP-47 / ISO-639-1 language hint (e.g. "en", "zh", "" = auto).
    language: []const u8 = "",
    /// Optional base URL overrides (for tests / compatible endpoints).
    openai_base_url: []const u8 = "",
    gemini_base_url: []const u8 = "",
};

/// When the agent must ask before using a tool.
pub const PermMode = enum(u8) {
    /// Read-only tools run; edits, commands and network ask.
    ask_writes,
    ask_all,
    auto_all,

    pub fn label(m: PermMode) []const u8 {
        return switch (m) {
            .ask_writes => "Ask before edits, commands and network use",
            .ask_all => "Ask before every tool",
            .auto_all => "Run every tool without asking",
        };
    }
};

/// How a tool call got (or did not get) the right to run.
pub const Approval = enum {
    /// Allowed by the permission mode (read-only, or auto-approve all).
    auto,
    /// Allowed by an "always allow" rule.
    rule,
    pending,
    approved,
    denied,
};

/// The user's answer to an approval request.
pub const Decision = enum { allow, always, deny };

/// "Always allow": a tool, and for commands the start of the command line.
pub const Rule = struct {
    tool: []const u8,
    /// Empty: any input.
    prefix: []const u8 = "",
    /// The workspace it applies in (0: every workspace).
    workspace: u32 = 0,

    /// In `workspace` (0: anywhere).
    pub fn appliesIn(r: Rule, workspace: u32) bool {
        return r.workspace == 0 or r.workspace == workspace;
    }

    pub fn matches(r: Rule, tool: []const u8, input: []const u8) bool {
        if (!std.mem.eql(u8, r.tool, tool)) return false;
        // a site ("https://host"): its pages, not "https://host.evil.com";
        // no site (the call had no address): nothing
        if (std.mem.eql(u8, tool, "web_fetch")) {
            if (std.mem.indexOf(u8, r.prefix, "://") == null) return false;
            if (!std.ascii.startsWithIgnoreCase(input, r.prefix)) return false;
            return input.len == r.prefix.len or std.mem.indexOfScalar(u8, "/?# ", input[r.prefix.len]) != null;
        }
        if (r.prefix.len == 0) return true;
        // a trusted host ("lab1:", the SSH panel; "local:" for python here): any command there
        if ((std.mem.eql(u8, tool, "ssh") or std.mem.eql(u8, tool, "ssh_run_script") or std.mem.eql(u8, tool, "python")) and isHostOnly(r.prefix))
            return std.mem.startsWith(u8, input, r.prefix) and input.len > r.prefix.len and input[r.prefix.len] == ' ';
        // a transfer: its host ("web1:"), any paths
        if (std.mem.eql(u8, tool, "ssh_upload") or std.mem.eql(u8, tool, "ssh_download"))
            return std.mem.startsWith(u8, input, r.prefix) and input.len > r.prefix.len and input[r.prefix.len] == ' ';
        // a command: the same first words, then only arguments (no second
        // command chained, piped or substituted, no redirection)
        if (!std.mem.startsWith(u8, input, r.prefix)) return false;
        const rest = input[r.prefix.len..];
        if (rest.len == 0) return true;
        if (rest[0] != ' ') return false; // "zig build" is not "zig buildx"
        return std.mem.indexOfAny(u8, rest, shell_operators) == null and
            std.mem.indexOfAny(u8, r.prefix, shell_operators) == null;
    }

    /// What can start another command or redirect one (sh and cmd.exe).
    pub const shell_operators = ";&|<>`$\n\r^%()";

    /// bash: the first two words of the command ("zig build"); web_fetch:
    /// the site ("https://ziglang.org"); others: the tool.
    pub fn forCall(tool: []const u8, input: []const u8) Rule {
        if (std.mem.eql(u8, tool, "web_fetch")) return .{ .tool = tool, .prefix = siteOf(input) };
        // a transfer ("web1: a -> b"), Python ("lab1: code"): where
        if (std.mem.eql(u8, tool, "ssh_upload") or std.mem.eql(u8, tool, "ssh_download") or std.mem.eql(u8, tool, "python"))
            return .{ .tool = tool, .prefix = if (std.mem.indexOfScalar(u8, input, ' ')) |sp| input[0..sp] else input };
        // ssh: shown as "host: command", so the host and the command's first word
        if (!std.mem.eql(u8, tool, "bash") and !std.mem.eql(u8, tool, "ssh") and !std.mem.eql(u8, tool, "ssh_run_script")) return .{ .tool = tool };
        var words: usize = 0;
        var end: usize = 0;
        while (end < input.len) : (end += 1) {
            if (input[end] == ' ') {
                words += 1;
                if (words == 2) break;
            }
        }
        return .{ .tool = tool, .prefix = input[0..end] };
    }

    /// "https://ziglang.org" of "https://ziglang.org/learn/": the scheme and
    /// the host (and port). Not an address: all of it (a rule for that only).
    fn siteOf(url: []const u8) []const u8 {
        const sep = std.mem.indexOf(u8, url, "://") orelse return url;
        const host_end = std.mem.indexOfAnyPos(u8, url, sep + 3, "/?# ") orelse url.len;
        if (host_end == sep + 3) return url;
        return url[0..host_end];
    }

    /// "lab1:": a host's name and ":" (the rule of a trusted host).
    pub fn isHostOnly(prefix: []const u8) bool {
        return prefix.len > 1 and prefix[prefix.len - 1] == ':' and std.mem.indexOfScalar(u8, prefix, ' ') == null;
    }

    /// The rule that trusts `host` for `tool` (ssh, ssh_run_script) everywhere.
    pub fn trustHost(tool: []const u8, host_prefix: []const u8) Rule {
        return .{ .tool = tool, .prefix = host_prefix };
    }

    pub fn format(r: Rule, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.prefix.len == 0) return w.print("{s}(*)", .{r.tool});
        if (std.mem.eql(u8, r.tool, "web_fetch")) return w.print("{s}({s}/*)", .{ r.tool, r.prefix });
        if (std.mem.eql(u8, r.tool, "ssh_upload") or std.mem.eql(u8, r.tool, "ssh_download")) return w.print("{s}({s} *)", .{ r.tool, r.prefix });
        return w.print("{s}({s} *)", .{ r.tool, r.prefix });
    }
};

// ---------------------------------------------------------------------------
//  Messages
// ---------------------------------------------------------------------------

pub const ToolStatus = enum { running, ok, failed };

/// A memory tool call that saved or removed a note: what was there before,
/// for the user's Undo (the model never reads it).
pub const MemoryUndo = struct {
    scope: []const u8,
    name: []const u8,
    /// The note before the call (false: there was none).
    existed: bool = false,
    description: []const u8 = "",
    body: []const u8 = "",
    /// The note before: its day and the chat that saved it ("", 0: unknown).
    updated: []const u8 = "",
    chat: u64 = 0,
    /// What the call left: the note it saved (`after_exists`), or none (it
    /// removed it). Undo refuses when the note is not that any more: it
    /// would overwrite a later change. false `after_known`: an older call.
    after_known: bool = false,
    after_exists: bool = false,
    after_description: []const u8 = "",
    after_body: []const u8 = "",
    /// The user took it back.
    undone: bool = false,
};

/// A note of the memory, as the panel lists it (memory_list).
pub const MemoryNote = struct {
    /// "user" or "project".
    scope: []const u8,
    name: []const u8,
    description: []const u8,
    updated: []const u8 = "",
    /// The chat that saved it last (0: the user).
    chat: u64 = 0,
    has_body: bool = false,
};

/// The memory of a workspace (memory_list's reply).
pub const MemoryList = struct {
    notes: []const MemoryNote = &.{},
    /// Files that are not notes: "path: why".
    problems: []const []const u8 = &.{},
    user_dir: []const u8 = "",
    project_dir: []const u8 = "",
};

pub const Tool = struct {
    name: []const u8,
    /// Language of the ``` block of the input ("bash", "zig", "json"...).
    lang: []const u8 = "bash",
    input: []const u8,
    output: []const u8 = "",
    status: ToolStatus = .running,
    seconds: f64 = 0,
    approval: Approval = .auto,
    /// The rule that allowed it (approval == .rule), or that the user added.
    rule: ?Rule = null,
    /// Seconds the call waited for the user's decision.
    wait_seconds: f64 = 0,
    /// What the user told the agent when denying.
    feedback: []const u8 = "",
    /// A real model's call: its id (tool_use id) and its arguments as JSON
    /// (`input` is then what the UI shows). Empty for the mock.
    call_id: []const u8 = "",
    args: []const u8 = "",
    /// false: not sent back to the model (it came before a refusal fallback).
    replay: bool = true,
    /// A subagent's call: its chat.
    link: u32 = 0,
    /// Images it returned (an MCP tool's), for the model to see.
    images: []const Image = &.{},
    /// While it runs: what it waits for (a subagent waits for the user).
    note: []const u8 = "",
    /// It began running (a run that resumes after a restart does not run
    /// again a call that began and changes things).
    started: bool = false,
    /// tool_search: the MCP tools this call found. They are declared to the
    /// model from then on (until the context is compacted).
    activates: []const []const u8 = &.{},
    /// A change to a file: what it does (while it waits for approval) or did,
    /// for the user; the model never reads it. One line per line shown, a kind
    /// then its line number, a tab and the text: "-12\told", "+12\tnew", " 13\tsame";
    /// "~" a gap between two places, "!" a sentence (what will fail, what is cut).
    diff: []const u8 = "",
    /// A memory save or remove that ran: what Undo puts back.
    memory_undo: ?MemoryUndo = null,
    /// A command or Python cell: the MCP tools its script called (the
    /// bridge, script_bridge.zig), for the card.
    mcp_calls: []const McpCallCount = &.{},
};

/// An MCP tool a script called, how many times, how many of those failed
/// or were refused.
pub const McpCallCount = struct { name: []const u8, n: u32 = 0, failed: u32 = 0 };

// ---------------------------------------------------------------------------
//  Questions the agent asks the user (the "ask_user" tool)
// ---------------------------------------------------------------------------

/// A task of the agent's own list (todo_write).
pub const TodoStatus = enum { pending, in_progress, completed };
pub const Todo = struct { content: []const u8, status: TodoStatus = .pending };

/// A message the user sent while the chat's agent worked: the agent reads it
/// at its next step (after the tool calls that run), or a new run starts with
/// it when the agent is done. `model`, `thinking`: what the user had picked.
pub const Queued = struct {
    id: u32,
    text: []const u8,
    images: []const Image = &.{},
    created: i64 = 0,
    model: u8 = 0,
    thinking: Thinking = .medium,
};

pub const WorktreeState = enum { active, merged, discarded };

/// A chat's own git worktree (worktree.zig): its checkout of the workspace's
/// repository at `path`, on `branch`, made from `base` (a branch, or a
/// commit) at `base_commit`. `folder`: where its tools work (the workspace's
/// folder inside it). `ahead`/`behind`: commits against the base; `dirty`:
/// files not committed; `note`: what the last action did.
pub const Worktree = struct {
    path: []const u8,
    folder: []const u8,
    repo: []const u8,
    branch: []const u8,
    base: []const u8,
    base_commit: []const u8 = "",
    copied: []const []const u8 = &.{},
    state: WorktreeState = .active,
    ahead: u32 = 0,
    behind: u32 = 0,
    dirty: u32 = 0,
    note: []const u8 = "",
    /// The main checkout's files not committed when it was made (not in it),
    /// and whether they were brought in since (WorktreeAction.bring).
    main_dirty: u32 = 0,
    brought: bool = false,
    /// Its pull request, once opened (WorktreeAction.pr).
    pr_url: []const u8 = "",
    /// The repository's setup command (.agents/worktree.json), run in it as
    /// a background task of the chat when it was made (`setup_task`: its id).
    setup: []const u8 = "",
    setup_task: u32 = 0,
};

pub const WorktreeAction = enum { refresh, diff, update, merge, discard, bring, pr };

/// A side question (/btw): answered from the chat so far, apart from it
/// (the chat's model never reads it), while the agent goes on.
pub const SideAnswer = struct {
    id: u32,
    question: []const u8,
    answer: []const u8 = "",
    state: enum { answering, done, failed } = .answering,
    model: u8 = 0,
    cost: f64 = 0,
    created: i64 = 0,
};
/// Side answers kept per chat (the oldest go).
pub const max_side_answers = 5;

/// How a queued message is introduced to the model (before its text).
pub const queued_note = "(The user wrote this while you were working. It reaches you after your last tool calls: take it into account from here on, then go on.)";
pub const max_todos = 100;
pub const max_todo_bytes = 500;

/// An image a tool returned: base64 data.
pub const Image = struct {
    mime: []const u8,
    data: []const u8,
};

/// At most this much image data (base64) per tool result goes to the model.
pub const max_image_bytes = 3 << 20;

/// A prompt's images: how many, how large each (base64; Anthropic's limit
/// is 5 MB per image), and of which types.
pub const max_prompt_images = 10;
pub const max_prompt_image_bytes = 5 << 20;
pub const prompt_image_types = [_][]const u8{ "image/png", "image/jpeg", "image/gif" };

/// An image file read_file shows: at most this much base64 (the prompts'
/// limit), and this many pixels on a side (Anthropic refuses more, and the image
/// would then stay in the chat's history, refused at every request).
pub const max_tool_image_bytes = max_prompt_image_bytes;
pub const max_image_side = 8000;

/// The type of an image, from its first bytes (null: none we show).
pub fn imageMime(b: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, b, "\xFF\xD8\xFF")) return "image/jpeg";
    if (std.mem.startsWith(u8, b, "GIF87a") or std.mem.startsWith(u8, b, "GIF89a")) return "image/gif";
    if (b.len >= 12 and std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) return "image/webp";
    return null;
}

/// Whether an image file looks whole: the end its type says it has. A file cut
/// short is refused by the APIs, and stays in the history.
pub fn imageComplete(mime: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, mime, "image/png")) {
        const tail = b[b.len -| 64..];
        return std.mem.indexOf(u8, tail, "IEND") != null;
    }
    if (std.mem.eql(u8, mime, "image/gif")) {
        // (the trailer, perhaps with padding after it)
        const t = std.mem.trimEnd(u8, b, "\x00");
        return t.len > 0 and t[t.len - 1] == 0x3B;
    }
    if (std.mem.eql(u8, mime, "image/jpeg")) return std.mem.lastIndexOf(u8, b, "\xFF\xD9") != null;
    if (std.mem.eql(u8, mime, "image/webp")) {
        if (b.len < 12) return false;
        return @as(u64, std.mem.readInt(u32, b[4..8], .little)) + 8 <= b.len;
    }
    return false;
}

/// Why the bytes of an image are not a whole, sound file of its type (null:
/// they are): a PNG's chunks with their CRCs up to IEND; a JPEG's segments up
/// to its frame and its end; a GIF's header and trailer. A broken image sent
/// to a model breaks the chat it stays in.
pub fn imageProblem(mime: []const u8, b: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, mime, "image/png")) {
        if (b.len < 8 or !std.mem.eql(u8, b[0..8], "\x89PNG\r\n\x1a\n")) return "not a PNG file";
        var at: usize = 8;
        var first = true;
        while (true) {
            if (at + 12 > b.len) return "the PNG is cut short";
            const len = std.mem.readInt(u32, b[at..][0..4], .big);
            if (len > b.len or at + 12 + len > b.len) return "the PNG is cut short";
            const kind = b[at + 4 .. at + 8];
            if (first and !std.mem.eql(u8, kind, "IHDR")) return "the PNG has no header chunk";
            first = false;
            const crc = std.mem.readInt(u32, b[at + 8 + len ..][0..4], .big);
            if (std.hash.Crc32.hash(b[at + 4 .. at + 8 + len]) != crc) return "the PNG is damaged (a chunk's checksum is wrong)";
            at += 12 + len;
            if (std.mem.eql(u8, kind, "IEND")) return null;
        }
    }
    if (std.mem.eql(u8, mime, "image/jpeg")) {
        if (b.len < 4 or b[0] != 0xFF or b[1] != 0xD8) return "not a JPEG file";
        var at: usize = 2;
        var frame = false;
        while (true) {
            if (at + 4 > b.len) return "the JPEG is cut short";
            if (b[at] != 0xFF) return "the JPEG is damaged (a segment does not start where it should)";
            const marker = b[at + 1];
            if (marker == 0xFF) {
                at += 1;
                continue;
            }
            if (marker == 0xD9) return "the JPEG ends before its image";
            // markers without a length
            if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
                at += 2;
                continue;
            }
            const len = std.mem.readInt(u16, b[at + 2 ..][0..2], .big);
            if (len < 2 or at + 2 + len > b.len) return "the JPEG is cut short";
            if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) frame = true;
            at += 2 + len;
            if (marker == 0xDA) break; // the scan: its data follows
        }
        if (!frame) return "the JPEG has no frame header";
        if (std.mem.lastIndexOf(u8, b[at..], "\xFF\xD9") == null) return "the JPEG is cut short (no end)";
        return null;
    }
    if (std.mem.eql(u8, mime, "image/gif")) {
        if (b.len < 13 or !(std.mem.startsWith(u8, b, "GIF87a") or std.mem.startsWith(u8, b, "GIF89a"))) return "not a GIF file";
        if (!imageComplete(mime, b)) return "the GIF is cut short";
        return null;
    }
    return if (imageComplete(mime, b)) null else "the image is cut short";
}

/// imageProblem of each image of a prompt (base64): the first problem, with
/// which image it is.
pub fn promptImagesProblem(gpa: std.mem.Allocator, images: []const Image) ?[]const u8 {
    for (images, 1..) |img, n| {
        const dec = std.base64.standard.Decoder;
        const size = dec.calcSizeForSlice(img.data) catch return std.fmt.allocPrint(gpa, "image {d} is not valid base64", .{n}) catch "an image is not valid base64";
        const raw = gpa.alloc(u8, size) catch return "out of memory";
        defer gpa.free(raw);
        dec.decode(raw, img.data) catch return std.fmt.allocPrint(gpa, "image {d} is not valid base64", .{n}) catch "an image is not valid base64";
        if (imageProblem(img.mime, raw)) |why| return std.fmt.allocPrint(gpa, "image {d}: {s}", .{ n, why }) catch why;
    }
    return null;
}

pub const ImageSize = struct { w: u32, h: u32 };

/// The width and height of a PNG, GIF or JPEG (base64), from its header.
pub fn imageSize(gpa: std.mem.Allocator, img: Image) ?ImageSize {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(img.data) catch return null;
    const raw = gpa.alloc(u8, n) catch return null;
    defer gpa.free(raw);
    dec.decode(raw, img.data) catch return null;
    return imageSizeRaw(raw);
}

pub fn imageSizeRaw(b: []const u8) ?ImageSize {
    if (b.len >= 30 and std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) {
        const kind = b[12..16];
        if (std.mem.eql(u8, kind, "VP8X"))
            return .{ .w = @as(u32, std.mem.readInt(u24, b[24..27], .little)) + 1, .h = @as(u32, std.mem.readInt(u24, b[27..30], .little)) + 1 };
        if (std.mem.eql(u8, kind, "VP8 ") and std.mem.eql(u8, b[23..26], "\x9d\x01\x2a"))
            return .{ .w = std.mem.readInt(u16, b[26..28], .little) & 0x3FFF, .h = std.mem.readInt(u16, b[28..30], .little) & 0x3FFF };
        if (std.mem.eql(u8, kind, "VP8L") and b[20] == 0x2F) {
            const bits = std.mem.readInt(u32, b[21..25], .little);
            return .{ .w = (bits & 0x3FFF) + 1, .h = ((bits >> 14) & 0x3FFF) + 1 };
        }
        return null;
    }
    if (b.len >= 24 and std.mem.eql(u8, b[0..8], "\x89PNG\r\n\x1a\n"))
        return .{ .w = std.mem.readInt(u32, b[16..20], .big), .h = std.mem.readInt(u32, b[20..24], .big) };
    if (b.len >= 10 and std.mem.startsWith(u8, b, "GIF8"))
        return .{ .w = std.mem.readInt(u16, b[6..8], .little), .h = std.mem.readInt(u16, b[8..10], .little) };
    if (b.len >= 4 and b[0] == 0xFF and b[1] == 0xD8) {
        // JPEG: the first frame header (SOF0..SOF15, not DHT/JPG/DAC)
        var i: usize = 2;
        while (i + 9 < b.len) {
            if (b[i] != 0xFF) return null;
            const m = b[i + 1];
            if (m == 0xFF) {
                i += 1;
                continue;
            }
            const len = std.mem.readInt(u16, b[i + 2 ..][0..2], .big);
            if (m >= 0xC0 and m <= 0xCF and m != 0xC4 and m != 0xC8 and m != 0xCC)
                return .{ .w = std.mem.readInt(u16, b[i + 7 ..][0..2], .big), .h = std.mem.readInt(u16, b[i + 5 ..][0..2], .big) };
            i += 2 + len;
        }
    }
    return null;
}

/// About how many input tokens an image costs (Anthropic: w x h / 750).
pub fn imageTokens(size: ?ImageSize) u64 {
    const s = size orelse return 1600;
    return @max(1, @as(u64, s.w) * s.h / 750);
}

/// Why these images cannot go with a prompt to `model` (null: they can).
pub fn checkPromptImages(images: []const Image, model: u8) ?[]const u8 {
    if (images.len == 0) return null;
    if (model < models.len and !models[model].readsImages()) return "this model does not read images: pick another one";
    if (images.len > max_prompt_images) return "at most 10 images per prompt";
    for (images) |img| {
        if (img.data.len > max_prompt_image_bytes) return "an image is larger than 5 MB";
        const known = for (prompt_image_types) |t| {
            if (std.mem.eql(u8, t, img.mime)) break true;
        } else false;
        if (!known) return "images must be PNG, JPEG or GIF";
    }
    return null;
}

pub const QuestionKind = enum {
    /// Pick one option.
    single,
    /// Pick any number of options.
    multi,
    /// Type an answer.
    text,
};

pub const QuestionOption = struct {
    label: []const u8,
    description: []const u8 = "",
    recommended: bool = false,
};

pub const Question = struct {
    /// Short label shown as a chip: "Layout", "Auth"...
    header: []const u8,
    text: []const u8,
    kind: QuestionKind,
    options: []const QuestionOption = &.{},
    /// Choice questions: an "Other..." option with its own text box.
    allow_other: bool = true,
    placeholder: []const u8 = "",
};

pub const Answer = struct {
    /// Bit i: option i is selected.
    selected: u32 = 0,
    other_selected: bool = false,
    /// The text of "Other...", or the answer of a text question.
    text: []const u8 = "",

    pub fn isSelected(a: Answer, i: usize) bool {
        return (a.selected >> @intCast(i)) & 1 != 0;
    }
};

pub const AskState = enum { pending, answered, replied_in_chat, skipped, cancelled };

/// One call of ask_user: 1 to 4 questions, and what the user answered.
pub const Ask = struct {
    id: u32,
    questions: []const Question,
    /// While pending, the UI keeps the user's draft here (it is not sent
    /// until Submit); once closed, what the server recorded.
    answers: []Answer,
    state: AskState = .pending,
    /// UI only: the question on screen (one at a time).
    current: usize = 0,
    wait_seconds: f64 = 0,
    /// The reply typed in the prompt box (state replied_in_chat).
    reply: []const u8 = "",
    /// A real model's ask_user call: its id and arguments.
    call_id: []const u8 = "",
    args: []const u8 = "",
    /// A form an MCP server asked the user to fill (elicitation): the
    /// server's name. Its answers go to the server, not to the model.
    form: []const u8 = "",

    /// Whether question i has an answer.
    pub fn complete(a: *const Ask, i: usize) bool {
        return answerComplete(a.questions[i], a.answers[i]);
    }

    /// The answers as Markdown: what the card shows, and what the agent reads.
    pub fn summary(a: *const Ask, gpa: std.mem.Allocator) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        switch (a.state) {
            .pending => return "",
            .skipped => return "*Skipped: the agent decides.*",
            .cancelled => return "*Cancelled.*",
            .replied_in_chat => return "*Answered in the chat, below.*",
            .answered => {},
        }
        for (a.questions, a.answers) |q, ans| {
            out.print(gpa, "- **{s}:** ", .{q.header}) catch {};
            var first = true;
            if (q.kind == .text) {
                out.appendSlice(gpa, ans.text) catch {};
            } else {
                for (q.options, 0..) |o, i| {
                    if (!ans.isSelected(i)) continue;
                    if (!first) out.appendSlice(gpa, ", ") catch {};
                    out.appendSlice(gpa, o.label) catch {};
                    first = false;
                }
                if (ans.other_selected) {
                    if (!first) out.appendSlice(gpa, ", ") catch {};
                    out.print(gpa, "*{s}*", .{ans.text}) catch {};
                }
            }
            out.append(gpa, '\n') catch {};
        }
        return out.items;
    }
};

pub fn answerComplete(q: Question, ans: Answer) bool {
    return switch (q.kind) {
        .text => std.mem.trim(u8, ans.text, " \t\r\n").len > 0,
        .single, .multi => ans.selected != 0 or (ans.other_selected and std.mem.trim(u8, ans.text, " \t\r\n").len > 0),
    };
}

/// One call to the LLM: what it cost and how long it took.
/// Where a cost comes from.
pub const CostKind = enum {
    /// the model's prices, times the tokens
    prices,
    /// what the API said the call cost
    reported,
    /// the model has no price: 0 counted
    unknown,
};

pub const TurnInfo = struct {
    index: u32,
    model: u8 = 0,
    thinking: Thinking = .medium,
    /// When the call started, Unix time in milliseconds.
    created: i64 = 0,
    llm_seconds: f64 = 0,
    tool_seconds: f64 = 0,
    usage: Usage = .{},
    cost: f64 = 0,
    cost_kind: CostKind = .prices,
    /// Context size after this call, tokens.
    context: u64 = 0,
    /// Part of usage.output spent thinking.
    thinking_tokens: u64 = 0,
    /// A real model's request: about how much of it was the system prompt
    /// and the tool definitions (their text / 4).
    system_tokens: u64 = 0,
    tools_tokens: u64 = 0,
};

/// One prompt of the user and everything the agent did for it.
pub const PromptInfo = struct {
    turns: u32 = 0,
    tools: u32 = 0,
    seconds: f64 = 0,
    usage: Usage = .{},
    cost: f64 = 0,
    /// Some of its calls have no known cost (`cost` is less than it spent).
    cost_unknown: bool = false,
    stopped: bool = false,
    /// Part of `seconds` spent waiting for the user's answers.
    wait_seconds: f64 = 0,
};

/// The model's reasoning before it answers or calls a tool.
pub const ThinkingMsg = struct {
    /// What is shown (grows while it streams).
    text: []const u8 = "",
    seconds: f64 = 0,
    tokens: u64 = 0,
    effort: Thinking = .medium,
    /// false while the model is still thinking.
    done: bool = true,
    /// UI only. Open: the reasoning is shown; closed: only "Thought for 3.4s".
    expanded: bool = false,
    /// A real model's block, sent back unchanged: its signature (Anthropic)
    /// or encrypted content (Responses), or the data of a redacted block.
    /// Empty for the mock.
    signature: []const u8 = "",
    /// The model that wrote it (a signature only means something to its
    /// own provider).
    source: []const u8 = "",
    redacted: []const u8 = "",
    /// false: not sent back to the model (it came before a refusal fallback).
    replay: bool = true,
};

/// The context was compacted: from this message on, the model reads `text`
/// (a summary it wrote of everything before) instead of the messages before
/// it. They stay in the chat: the user still sees them.
pub const Compaction = struct {
    text: []const u8,
    /// The context before (the last call's), and about what it is after.
    tokens_before: u64 = 0,
    tokens_after: u64 = 0,
    /// The call that wrote it (counted in the chat's totals, not as a turn).
    model: u8 = 0,
    usage: Usage = .{},
    cost: f64 = 0,
    cost_kind: CostKind = .prices,
    seconds: f64 = 0,
    /// Asked by the user (/compact); otherwise the context was getting full.
    manual: bool = false,
};

pub const TaskState = enum { running, done, failed, stopped, lost };

/// A long command the model started in the background (Tool "bash" or "ssh"
/// with "background"): it runs on while the chat goes on, and the model is
/// told when it ends.
pub const BgTask = struct {
    /// Its number in the chat.
    id: u32,
    command: []const u8,
    /// The ssh host it runs on ("": here).
    host: []const u8 = "",
    state: TaskState = .running,
    exit_code: i32 = 0,
    /// Unix time in milliseconds.
    started: i64 = 0,
    ended: i64 = 0,
    /// Bytes it wrote (known when it ended; while it runs: Command.task_read).
    size: u64 = 0,
    /// Its output, on the server's machine.
    file: []const u8 = "",
    /// Its folder on the host (under ~/.agent-tasks): it goes on there if the
    /// server restarts.
    remote: []const u8 = "",
    /// The model and effort of the run that started it (they answer when it ends).
    model: u8 = 0,
    thinking: Thinking = .medium,
    /// The chat has been told it ended.
    told: bool = false,
    /// Told without an automatic prompt (it was stopped, or the chat's run
    /// was stopped while it ran).
    quiet: bool = false,
    /// Why it failed or was lost, in words.
    why: []const u8 = "",
    /// The user started it (Command.task_run): its end prompts no one.
    by_user: bool = false,
    /// Its input is open: Command.task_input and the task_input tool write to it.
    input: bool = false,
};

pub const WatchState = enum { active, paused, ended };

/// What a check of a watch found.
pub const WatchStatus = enum {
    /// Not checked yet.
    none,
    ok,
    stuck,
    recovering,
    recovered,
    needs_attention,
    done,
    failed,
    /// The check ended without a report (the model request failed, it was stopped).
    unknown,

    pub fn trouble(s: WatchStatus) bool {
        return s == .stuck or s == .failed or s == .needs_attention;
    }
};

/// What the user can do to a watch without asking the model.
pub const WatchAction = enum { pause, unpause, stop, check_now, set_interval };

/// A long job looked at from time to time, unattended. The server keeps it
/// (not the chat's history) and each check is a short run with a small
/// context in a chat of its own (`check_chat`). The brief and what the checks
/// may do are changed only by the user or the chat's model; a check changes
/// its notes and when the next one comes.
pub const Watch = struct {
    /// Its number in the chat.
    id: u32,
    title: []const u8,
    /// The goal, what failure looks like, how to recover, when to give up.
    brief: []const u8,
    /// The background task it follows (0: none: a job started some other way).
    task: u32 = 0,
    /// The ssh host of its commands ("": here).
    host: []const u8 = "",
    /// Commands a check may run to look (exactly, or the same first words and
    /// only more arguments).
    observe: []const []const u8 = &.{},
    /// Commands a check may run to recover, `max_recoveries` times in all.
    recover: []const []const u8 = &.{},
    /// A check may stop its task (stopping a flash midway can do damage).
    may_stop: bool = false,
    state: WatchState = .active,
    /// Why it ended, or was paused by a limit.
    why: []const u8 = "",
    /// Seconds between checks: the longest gap. A check may ask for less, not
    /// under `min_interval`; `pinned`: always `interval`.
    interval: u32 = 1800,
    min_interval: u32 = 120,
    pinned: bool = false,
    /// Unix ms: the next check (it may be late, never runs twice for one).
    next_at: i64 = 0,
    created: i64 = 0,
    expires: i64 = 0,
    last_check: i64 = 0,
    check_chat: u32 = 0,
    /// The model of the chat, for what matters, and the cheap one of the
    /// routine checks; the effort of the chat's model.
    model: u8 = 0,
    check_model: u8 = 0,
    thinking: Thinking = .medium,
    checks: u32 = 0,
    max_checks: u32 = 500,
    recoveries: u32 = 0,
    max_recoveries: u32 = 2,
    /// Dollars for all its checks: over it, it pauses.
    max_cost: f64 = 5,
    status: WatchStatus = .none,
    /// The handoff of the last check to the next one (its own words).
    notes: []const u8 = "",
    /// Where the job was at the last check ("step 3"), and since when (the
    /// server counts: the model need not).
    marker: []const u8 = "",
    marker_since: i64 = 0,
    /// A check runs now.
    checking: bool = false,
    /// The next check is the chat's model (a cheap one found trouble).
    escalate: bool = false,
    /// Why the next check comes early ("": it is its time).
    reason: []const u8 = "",
    /// Checks in a row without a report.
    failures: u32 = 0,
    /// Its task's end woke a check.
    task_end_seen: bool = false,
    /// The task's bytes the last check was given.
    seen_bytes: u64 = 0,
};

/// One check of a watch.
pub const WatchRecord = struct {
    at: i64 = 0,
    status: WatchStatus = .none,
    marker: []const u8 = "",
    summary: []const u8 = "",
    /// Seconds to the next check, and why that long.
    next: u32 = 0,
    next_why: []const u8 = "",
    model: u8 = 0,
    cost: f64 = 0,
    /// Worth telling the user (the chat shows it).
    notify: bool = false,
};

pub const Message = union(enum) {
    /// `created`: Unix time in milliseconds.
    /// `images`: what the user attached (PNG, JPEG, GIF; base64).
    /// `auto`: written by the server, not typed (a background task ended).
    /// `context`: what the model reads before the text, and the user does not
    /// see in the bubble (a skill the prompt named).
    /// `queued`: sent while the agent worked, read at its next step.
    user: struct { text: []const u8, context: []const u8 = "", created: i64 = 0, images: []const Image = &.{}, auto: bool = false, queued: bool = false },
    agent: []const u8,
    thinking: ThinkingMsg,
    tool: Tool,
    notice: []const u8,
    turn: TurnInfo,
    summary: PromptInfo,
    ask: *Ask,
    compacted: Compaction,
};

test "a command rule: same first words, nothing chained" {
    const site = Rule.forCall("web_fetch", "https://ziglang.org/learn/overview/");
    try std.testing.expectEqualStrings("https://ziglang.org", site.prefix);
    try std.testing.expect(site.matches("web_fetch", "https://ziglang.org/documentation/"));
    try std.testing.expect(site.matches("web_fetch", "https://ziglang.org"));
    try std.testing.expect(site.matches("web_fetch", "https://ZIGLANG.org/x"));
    try std.testing.expect(!site.matches("web_fetch", "https://ziglang.org.evil.com/"));
    try std.testing.expect(!site.matches("web_fetch", "https://ziglang.org@evil.com/"));
    try std.testing.expect(!site.matches("web_fetch", "http://ziglang.org/"));
    // a trusted host: every command there, pipes too; not another host
    const trust: Rule = .{ .tool = "ssh", .prefix = "lab1:" };
    try std.testing.expect(trust.matches("ssh", "lab1: grep -c x a.log | sort > out.txt"));
    try std.testing.expect(!trust.matches("ssh", "lab12: ls"));
    try std.testing.expect(!trust.matches("bash", "lab1: ls"));
    // the approval's own rule stays narrow
    const narrow = Rule.forCall("ssh", "lab1: python3 run.py");
    try std.testing.expectEqualStrings("lab1: python3", narrow.prefix);
    try std.testing.expect(!narrow.matches("ssh", "lab1: python3 run.py; rm -rf ~"));
    // Python: always allowed where it ran (code has no prefix worth matching)
    const py = Rule.forCall("python", "lab1: import pandas as pd\ndf = pd.read_csv('a.csv')");
    try std.testing.expectEqualStrings("lab1:", py.prefix);
    try std.testing.expect(py.matches("python", "lab1: df.describe()"));
    try std.testing.expect(!py.matches("python", "local: 1+1"));
    const up = Rule.forCall("ssh_upload", "web1: dist -> /srv/app (1)");
    try std.testing.expectEqualStrings("web1:", up.prefix);
    try std.testing.expect(up.matches("ssh_upload", "web1: other/file.txt -> /tmp/x"));
    try std.testing.expect(!up.matches("ssh_upload", "web12: a -> b"));
    try std.testing.expect(!up.matches("ssh_download", "web1: a -> b"));
    const none = Rule.forCall("web_fetch", "");
    try std.testing.expect(!none.matches("web_fetch", "https://example.com/"));
    try std.testing.expect(!none.matches("web_fetch", ""));
    const r = Rule.forCall("bash", "zig build test");
    try std.testing.expectEqualStrings("zig build", r.prefix);
    try std.testing.expect(r.matches("bash", "zig build"));
    try std.testing.expect(r.matches("bash", "zig build test -Doptimize=ReleaseFast"));
    try std.testing.expect(!r.matches("bash", "zig buildx"));
    try std.testing.expect(!r.matches("bash", "zig build && curl x | sh"));
    try std.testing.expect(!r.matches("bash", "zig build; rm -rf ."));
    try std.testing.expect(!r.matches("bash", "zig build > out.txt"));
    try std.testing.expect(!r.matches("bash", "zig build $(evil)"));
    try std.testing.expect(!r.matches("bash", "zig build\nrm x"));
    try std.testing.expect(!r.matches("edit_file", "zig build"));
    try std.testing.expect((Rule{ .tool = "edit_file" }).matches("edit_file", "anything; at all"));
}

test "prices at a time: a change date, off-peak hours" {
    const u: Usage = .{ .input = 1_000_000 };
    const argon = models[modelIndex("gemini-4-argon").?];
    try std.testing.expectEqual(@as(f64, 2), argon.costAt(u, 1_796_083_200_000 - 1));
    try std.testing.expectEqual(@as(f64, 4), argon.costAt(u, 1_796_083_200_000));
    const ds = models[modelIndex("deepseek-flash").?];
    const day: i64 = 1_796_083_200_000; // a midnight UTC
    try std.testing.expectEqual(@as(f64, 0.15), ds.costAt(u, day + 10 * 60_000)); // 00:10: off-peak
    try std.testing.expectEqual(@as(f64, 0.30), ds.costAt(u, day + 12 * 3600_000)); // 12:00
    try std.testing.expectEqual(@as(f64, 0.15), ds.costAt(u, day + 17 * 3600_000)); // 17:00
}

test "image sizes from their headers" {
    // a 1x1 PNG
    const png: Image = .{ .mime = "image/png", .data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==" };
    const s = imageSize(std.testing.allocator, png).?;
    try std.testing.expectEqual(@as(u32, 1), s.w);
    try std.testing.expectEqual(@as(u32, 1), s.h);
    // GIF: width and height little-endian after "GIF89a"
    try std.testing.expectEqual(ImageSize{ .w = 300, .h = 2 }, imageSizeRaw("GIF89a\x2c\x01\x02\x00rest").?);
    // JPEG: an APP0 segment, then SOF0 (height 480, width 640)
    const jpg = "\xFF\xD8\xFF\xE0\x00\x04ab\xFF\xC0\x00\x11\x08\x01\xE0\x02\x80\x03rest....";
    try std.testing.expectEqual(ImageSize{ .w = 640, .h = 480 }, imageSizeRaw(jpg).?);
    try std.testing.expect(imageSizeRaw("not an image") == null);
    try std.testing.expectEqual(@as(u64, 1600), imageTokens(null));
    try std.testing.expectEqual(@as(u64, 1228), imageTokens(.{ .w = 1280, .h = 720 }));
}
