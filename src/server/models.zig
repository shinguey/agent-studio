//! models.json: the models the user adds, and the endpoints (gateways,
//! servers of their own) they go through. In the server's data folder (or
//! AGENT_MODELS_FILE); read once, when the server starts.
//!
//!   {
//!     "endpoints": {
//!       "corp": { "base_url": "https://gw.example/v1",
//!                 "headers": { "X-Access-Key": "${CORP_KEY}", "X-User": "me" } },
//!       "openrouter": { "base_url": "https://openrouter.ai/api/v1", "key_env": "OPENROUTER_API_KEY" }
//!     },
//!     "models": [
//!       { "name": "qwen-corp", "endpoint": "corp", "api": "chat", "id": "Qwen/Qwen3.8-Flash",
//!         "context": 262144, "price": { "input": 0.15, "output": 0.47 }, "images": false,
//!         "effort": { "off": { "chat_template_kwargs": { "enable_thinking": false } },
//!                     "*":   { "chat_template_kwargs": { "enable_thinking": true } } },
//!         "variants": [ { "name": "qwen-corp-hot", "body": { "temperature": 1.0 } } ] }
//!     ]
//!   }
//!
//! An endpoint: `base_url` (the API's paths go after it) or `url` (the whole
//! address; "{model}" is replaced by the model id); `headers`, sent as they
//! are; `key_env`, a variable holding a key sent the API's usual way (`auth`:
//! "bearer" sends it as "Authorization: Bearer" whatever the API); `body`,
//! merged into each request. "${NAME}" in an address or a header is the
//! server's environment variable NAME, read at each request: keys stay out
//! of the file (and out of what the agent's commands get).
//!
//! A model: `name` (unique; the name of a built-in model changes that one),
//! `endpoint`, `api` (chat, responses, anthropic, gemini), `id` (sent to the
//! API; default: the name), `provider` (a built-in provider whose habits it
//! has: anthropic, openai, deepseek, gemini; default none), `context`,
//! `price` (dollars per million tokens: input, output, cache_read,
//! cache_write), `images` (it reads them; default true), `effort` (per
//! effort level, or "*" for the others: JSON merged into the request;
//! "$effort" in it is the level's name), `body` (merged into each request),
//! `cost` ("reported": what the API says a call cost, e.g. OpenRouter's;
//! "prices": from `price`; default: its endpoint's `cost`, else prices; a
//! model of its own without `price` has no known cost: its calls count 0,
//! said as such), `reasoning_back` (how its reasoning goes back to it after a tool call:
//! "reasoning_content", "reasoning", or "none"), `variants` (models made of
//! this one: their keys replace its keys).
//!
//! A model with `effort`, or without a provider, gets none of the effort
//! fields the API's request would have otherwise (reasoning_effort;
//! reasoning.effort; thinking and output_config; thinkingLevel): its own
//! only. In what is merged, null removes a field.
//!
//! The custom models' indexes (turns store them) are kept by name in
//! model_ids.txt beside the file: they do not move when the file changes. A
//! model removed from the file keeps its place, hidden.

const std = @import("std");
const protocol = @import("protocol");
const types = protocol.types;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Header = std.http.Header;

pub const Auth = enum { default, bearer, none };

pub const Endpoint = struct {
    name: []const u8,
    base_url: []const u8 = "",
    url: []const u8 = "",
    headers: []const Header = &.{},
    key_env: []const u8 = "",
    auth: Auth = .default,
    body: ?Value = null,
    /// "cost": "reported" (true) or "prices" (false); null: not said.
    cost_reported: ?bool = null,
};

/// "reported" / "prices", for a "cost" key (null: neither).
fn costMode(v: Value) ?bool {
    if (v != .string) return null;
    if (std.mem.eql(u8, v.string, "reported")) return true;
    if (std.mem.eql(u8, v.string, "prices")) return false;
    return null;
}

pub const ReasoningBack = enum { auto, none, reasoning_content, reasoning };

/// What a model of models.json has beyond types.Model (the server only).
pub const Extra = struct {
    endpoint: ?*const Endpoint = null,
    /// Per effort level (types.Thinking): what is merged (null: nothing).
    /// null: the model has no effort map.
    effort: ?[levels]?Value = null,
    body: ?Value = null,
    reasoning_back: ReasoningBack = .auto,
};

const levels = @as(usize, @intFromEnum(types.Thinking.max)) + 1;

pub const Registry = struct {
    /// By index (types.models).
    models: []const types.Model,
    /// By index too (an empty one for a built-in model as it is).
    extras: []const Extra = &.{},
    endpoints: []const *const Endpoint = &.{},
    /// What could not be read: one line each ("": nothing).
    errors: []const u8 = "",
    /// The names of the custom models, from types.first_custom on.
    ids: []const []const u8 = &.{},
    /// The environment variables it reads: kept from what tools start.
    secret_vars: []const []const u8 = &.{},
    /// The file, and how many models it gave.
    file: []const u8 = "",
    count: usize = 0,

    pub fn extra(r: *const Registry, index: usize) ?*const Extra {
        return if (index < r.extras.len) &r.extras[index] else null;
    }

    pub fn extraOf(r: *const Registry, m: types.Model) ?*const Extra {
        for (r.models, 0..) |x, i| if (!x.hidden and std.mem.eql(u8, x.name, m.name)) return r.extra(i);
        return null;
    }
};

/// This process's (set once, at the start).
pub var active: Registry = .{ .models = &types.builtin_models };

/// Makes `r` the models of this process.
pub fn use(r: Registry) void {
    active = r;
    types.models = r.models;
}

// ---------------------------------------------------------------------------
//  Reading
// ---------------------------------------------------------------------------

const Loader = struct {
    a: Allocator,
    file: []const u8,
    errors: std.ArrayList(u8) = .empty,
    endpoints: std.ArrayList(*const Endpoint) = .empty,
    models: std.ArrayList(types.Model) = .empty,
    extras: std.ArrayList(Extra) = .empty,
    /// Which slots models.json filled (to catch a name given twice).
    filled: std.ArrayList(bool) = .empty,
    ids: std.ArrayList([]const u8) = .empty,
    secrets: std.ArrayList([]const u8) = .empty,
    count: usize = 0,

    fn err(l: *Loader, comptime f: []const u8, args: anytype) void {
        l.errors.print(l.a, "{s}: ", .{l.file}) catch return;
        l.errors.print(l.a, f, args) catch return;
        l.errors.append(l.a, '\n') catch return;
    }

    fn secret(l: *Loader, name: []const u8) !void {
        for (l.secrets.items) |s| if (std.mem.eql(u8, s, name)) return;
        try l.secrets.append(l.a, name);
    }

    /// The ${NAME}s of a text.
    fn varsOf(l: *Loader, text: []const u8) !void {
        var rest = text;
        while (std.mem.indexOf(u8, rest, "${")) |at| {
            const end = std.mem.indexOfScalarPos(u8, rest, at, '}') orelse return;
            try l.secret(rest[at + 2 .. end]);
            rest = rest[end + 1 ..];
        }
    }
};

fn isComment(key: []const u8) bool {
    return std.mem.startsWith(u8, key, "_") or std.mem.startsWith(u8, key, "//");
}

fn number(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// The registry of a models.json (`text`; "": none). `prior_ids`: the names
/// that have custom indexes already (model_ids.txt); the result's `ids` has
/// them and the new ones. What is wrong is in `errors` (the rest is used).
pub fn parse(a: Allocator, text: []const u8, file: []const u8, prior_ids: []const []const u8) !Registry {
    var l: Loader = .{ .a = a, .file = file };
    try l.ids.appendSlice(a, prior_ids);
    try l.models.appendSlice(a, &types.builtin_models);
    while (l.models.items.len < types.first_custom) try l.models.append(a, .{ .name = "", .hidden = true, .context = 0, .price_input = 0, .price_output = 0, .price_cache_read = 0, .price_cache_write = 0 });
    try l.extras.appendNTimes(a, .{}, l.models.items.len);
    try l.filled.appendNTimes(a, false, l.models.items.len);
    // a slot for each known name (hidden until the file gives it)
    for (prior_ids) |id| try addSlot(&l, id);

    if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
        var scanner = std.json.Scanner.initCompleteInput(a, text);
        var diag: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&diag);
        const root = std.json.parseFromTokenSourceLeaky(Value, a, &scanner, .{}) catch |e| blk: {
            l.err("line {d}, column {d}: {t} (not valid JSON: nothing in it is used)", .{ diag.getLine(), diag.getColumn(), e });
            break :blk null;
        };
        if (root) |r| try top(&l, r);
    }
    return .{
        .models = l.models.items,
        .extras = l.extras.items,
        .endpoints = l.endpoints.items,
        .errors = l.errors.items,
        .ids = l.ids.items,
        .secret_vars = l.secrets.items,
        .file = file,
        .count = l.count,
    };
}

fn addSlot(l: *Loader, name: []const u8) !void {
    try l.models.append(l.a, .{ .name = name, .provider = .custom, .hidden = true, .context = 0, .price_input = 0, .price_output = 0, .price_cache_read = 0, .price_cache_write = 0 });
    try l.extras.append(l.a, .{});
    try l.filled.append(l.a, false);
}

fn top(l: *Loader, root: Value) !void {
    if (root != .object) return l.err("the file must hold an object, with \"endpoints\" and \"models\"", .{});
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (isComment(k) or std.mem.eql(u8, k, "endpoints") or std.mem.eql(u8, k, "models") or std.mem.eql(u8, k, "$schema")) continue;
        l.err("unknown key \"{s}\" (the file has \"endpoints\" and \"models\")", .{k});
    }
    if (root.object.get("endpoints")) |eps| {
        if (eps != .object) {
            l.err("\"endpoints\" must be an object (name: endpoint)", .{});
        } else {
            var ei = eps.object.iterator();
            while (ei.next()) |kv| {
                if (isComment(kv.key_ptr.*)) continue;
                try endpoint(l, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
    }
    if (root.object.get("models")) |ms| {
        if (ms != .array) return l.err("\"models\" must be an array", .{});
        for (ms.array.items, 0..) |m, i| try model(l, m, i + 1);
    }
}

fn endpoint(l: *Loader, name: []const u8, v: Value) !void {
    if (v != .object) return l.err("endpoint \"{s}\": must be an object", .{name});
    var ep: Endpoint = .{ .name = name };
    var headers: std.ArrayList(Header) = .empty;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const x = kv.value_ptr.*;
        if (isComment(k)) continue;
        if (std.mem.eql(u8, k, "base_url") or std.mem.eql(u8, k, "url") or std.mem.eql(u8, k, "key_env")) {
            if (x != .string) return l.err("endpoint \"{s}\": \"{s}\" must be a string", .{ name, k });
            if (k[0] == 'b') ep.base_url = x.string else if (k[0] == 'u') ep.url = x.string else ep.key_env = x.string;
        } else if (std.mem.eql(u8, k, "auth")) {
            ep.auth = (if (x == .string) std.meta.stringToEnum(Auth, x.string) else null) orelse
                return l.err("endpoint \"{s}\": \"auth\" is \"default\", \"bearer\" or \"none\"", .{name});
        } else if (std.mem.eql(u8, k, "headers")) {
            if (x != .object) return l.err("endpoint \"{s}\": \"headers\" must be an object (name: value)", .{name});
            var hi = x.object.iterator();
            while (hi.next()) |h| {
                if (h.value_ptr.* != .string) return l.err("endpoint \"{s}\": header \"{s}\" must be a string", .{ name, h.key_ptr.* });
                const hn = h.key_ptr.*;
                const bad = hn.len == 0 or for (hn) |c| {
                    if (c <= ' ' or c == ':' or c >= 127) break true;
                } else false;
                if (bad) return l.err("endpoint \"{s}\": \"{s}\" is not a header name", .{ name, hn });
                if (std.mem.indexOfAny(u8, h.value_ptr.string, "\r\n") != null) return l.err("endpoint \"{s}\": header \"{s}\" has a line break", .{ name, hn });
                try headers.append(l.a, .{ .name = hn, .value = h.value_ptr.string });
                try l.varsOf(h.value_ptr.string);
            }
        } else if (std.mem.eql(u8, k, "body")) {
            if (x != .object) return l.err("endpoint \"{s}\": \"body\" must be an object", .{name});
            ep.body = x;
        } else if (std.mem.eql(u8, k, "cost")) {
            ep.cost_reported = costMode(x) orelse return l.err("endpoint \"{s}\": \"cost\" is \"reported\" or \"prices\"", .{name});
        } else return l.err("endpoint \"{s}\": unknown key \"{s}\" (base_url, url, headers, key_env, auth, body, cost)", .{ name, k });
    }
    if (ep.base_url.len == 0 and ep.url.len == 0) return l.err("endpoint \"{s}\": needs \"base_url\" or \"url\"", .{name});
    const addr = if (ep.url.len > 0) ep.url else ep.base_url;
    if (!std.mem.startsWith(u8, addr, "https://") and !std.mem.startsWith(u8, addr, "http://") and !std.mem.startsWith(u8, addr, "${"))
        return l.err("endpoint \"{s}\": the address must start with https:// or http://", .{name});
    try l.varsOf(ep.base_url);
    try l.varsOf(ep.url);
    if (ep.key_env.len > 0) try l.secret(ep.key_env);
    ep.headers = headers.items;
    const p = try l.a.create(Endpoint);
    p.* = ep;
    try l.endpoints.append(l.a, p);
}

fn findEndpoint(l: *Loader, name: []const u8) ?*const Endpoint {
    for (l.endpoints.items) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// The `n`th model of the array (and its variants).
fn model(l: *Loader, v: Value, n: usize) !void {
    if (v != .object) return l.err("model {d}: must be an object", .{n});
    const name_v = v.object.get("name") orelse return l.err("model {d}: has no \"name\"", .{n});
    if (name_v != .string or name_v.string.len == 0 or name_v.string.len > 80) return l.err("model {d}: \"name\" must be a text of 1 to 80 characters", .{n});
    const name = name_v.string;
    for (name) |c| if (c < ' ') return l.err("model \"{s}\": the name has a control character", .{name});
    try one(l, v, name);
    // its variants: it, with their keys instead
    if (v.object.get("variants")) |vs| {
        if (vs != .array) return l.err("model \"{s}\": \"variants\" must be an array", .{name});
        for (vs.array.items, 0..) |x, i| {
            if (x != .object) {
                l.err("model \"{s}\": variant {d} must be an object", .{ name, i + 1 });
                continue;
            }
            var merged: std.json.ObjectMap = .empty;
            var it = v.object.iterator();
            while (it.next()) |kv| if (!std.mem.eql(u8, kv.key_ptr.*, "variants")) try merged.put(l.a, kv.key_ptr.*, kv.value_ptr.*);
            var xi = x.object.iterator();
            while (xi.next()) |kv| try merged.put(l.a, kv.key_ptr.*, kv.value_ptr.*);
            const vn = merged.get("name").?;
            if (merged.get("variants") != null or vn != .string or std.mem.eql(u8, vn.string, name)) {
                l.err("model \"{s}\": variant {d} needs a name of its own (and no variants)", .{ name, i + 1 });
                continue;
            }
            try model(l, .{ .object = merged }, n);
        }
    }
}

fn one(l: *Loader, v: Value, name: []const u8) !void {
    const builtin_index: ?usize = for (types.builtin_models, 0..) |b, i| {
        if (std.mem.eql(u8, b.name, name)) break i;
    } else null;
    var m: types.Model = if (builtin_index) |i| types.builtin_models[i] else .{ .name = name, .provider = .custom, .api = .chat, .context = 128_000, .price_input = 0, .price_output = 0, .price_cache_read = 0, .price_cache_write = 0 };
    var x: Extra = .{};
    var price_given = false;
    var cost_given: ?bool = null;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const val = kv.value_ptr.*;
        const eq = std.mem.eql;
        if (isComment(k) or eq(u8, k, "name") or eq(u8, k, "variants")) continue;
        if (eq(u8, k, "endpoint")) {
            if (val != .string) return l.err("model \"{s}\": \"endpoint\" must be a name", .{name});
            x.endpoint = findEndpoint(l, val.string) orelse return l.err("model \"{s}\": no endpoint \"{s}\" (in \"endpoints\")", .{ name, val.string });
            m.endpoint = val.string;
        } else if (eq(u8, k, "api")) {
            m.api = (if (val == .string) std.meta.stringToEnum(types.Api, val.string) else null) orelse
                return l.err("model \"{s}\": \"api\" is chat, responses, anthropic or gemini", .{name});
        } else if (eq(u8, k, "id")) {
            if (val != .string or val.string.len == 0) return l.err("model \"{s}\": \"id\" must be a text", .{name});
            m.api_model = val.string;
        } else if (eq(u8, k, "provider")) {
            const p = (if (val == .string) std.meta.stringToEnum(types.Provider, val.string) else null) orelse .mock;
            if (p == .mock) return l.err("model \"{s}\": \"provider\" is anthropic, openai, deepseek, gemini or custom", .{name});
            m.provider = p;
        } else if (eq(u8, k, "context")) {
            const c = number(val) orelse 0;
            if (c < 1000 or c > 1e9) return l.err("model \"{s}\": \"context\" must be a number of tokens", .{name});
            m.context = @intFromFloat(c);
        } else if (eq(u8, k, "price")) {
            if (val != .object) return l.err("model \"{s}\": \"price\" must be an object (input, output, cache_read, cache_write)", .{name});
            price_given = true;
            var pi = val.object.iterator();
            while (pi.next()) |p| {
                const d = number(p.value_ptr.*) orelse -1;
                if (d < 0) return l.err("model \"{s}\": price \"{s}\" must be a number (dollars per million tokens)", .{ name, p.key_ptr.* });
                const pk = p.key_ptr.*;
                if (eq(u8, pk, "input")) m.price_input = d else if (eq(u8, pk, "output")) m.price_output = d else if (eq(u8, pk, "cache_read")) m.price_cache_read = d else if (eq(u8, pk, "cache_write")) m.price_cache_write = d else return l.err("model \"{s}\": unknown price \"{s}\" (input, output, cache_read, cache_write)", .{ name, pk });
            }
        } else if (eq(u8, k, "cost")) {
            cost_given = costMode(val) orelse return l.err("model \"{s}\": \"cost\" is \"reported\" or \"prices\"", .{name});
        } else if (eq(u8, k, "images")) {
            if (val != .bool) return l.err("model \"{s}\": \"images\" is true or false", .{name});
            m.no_images = !val.bool;
        } else if (eq(u8, k, "body")) {
            if (val != .object) return l.err("model \"{s}\": \"body\" must be an object", .{name});
            x.body = val;
        } else if (eq(u8, k, "reasoning_back")) {
            const r = (if (val == .string) std.meta.stringToEnum(ReasoningBack, val.string) else null) orelse .auto;
            if (r == .auto) return l.err("model \"{s}\": \"reasoning_back\" is reasoning_content, reasoning or none", .{name});
            x.reasoning_back = r;
        } else if (eq(u8, k, "effort")) {
            if (val != .object) return l.err("model \"{s}\": \"effort\" must be an object (level: what to send)", .{name});
            var map: [levels]?Value = @splat(null);
            var given: [levels]bool = @splat(false);
            var star: ?Value = null;
            var ei = val.object.iterator();
            while (ei.next()) |e| {
                const ek = e.key_ptr.*;
                if (isComment(ek)) continue;
                const ev = e.value_ptr.*;
                if (ev != .object and ev != .null) return l.err("model \"{s}\": effort \"{s}\" must be an object (or null: nothing)", .{ name, ek });
                const piece: ?Value = if (ev == .null) null else ev;
                if (eq(u8, ek, "*")) {
                    star = piece;
                    continue;
                }
                const t = std.meta.stringToEnum(types.Thinking, ek) orelse return l.err("model \"{s}\": unknown effort \"{s}\" (off, low, medium, high, xhigh, max, or *)", .{ name, ek });
                map[@intFromEnum(t)] = piece;
                given[@intFromEnum(t)] = true;
            }
            for (&map, given) |*slot, g| if (!g) {
                slot.* = star;
            };
            x.effort = map;
        } else return l.err("model \"{s}\": unknown key \"{s}\"", .{ name, k });
    }
    if (m.provider == .custom and x.endpoint == null) return l.err("model \"{s}\": needs an \"endpoint\" (or a built-in \"provider\")", .{name});
    // the cost: what the API reports (the model's say, else its endpoint's), and
    // the prices; a new model without prices costs what is not known
    m.cost_reported = cost_given orelse if (x.endpoint) |e| e.cost_reported orelse false else false;
    if (builtin_index == null and !price_given) m.priced = false;
    if (m.api == .gemini and x.endpoint != null and x.endpoint.?.url.len > 0 and std.mem.indexOf(u8, x.endpoint.?.url, "{model}") == null)
        return l.err("model \"{s}\": a gemini endpoint's \"url\" needs {{model}} in it", .{name});
    l.count += 1;
    if (builtin_index) |i| {
        if (l.filled.items[i]) return l.err("model \"{s}\": given twice", .{name});
        l.models.items[i] = m;
        l.extras.items[i] = x;
        l.filled.items[i] = true;
        return;
    }
    const slot = for (l.ids.items, 0..) |id, i| {
        if (std.mem.eql(u8, id, name)) break types.first_custom + i;
    } else blk: {
        if (types.first_custom + l.ids.items.len > std.math.maxInt(u8)) return l.err("model \"{s}\": too many models (at most {d}, with those removed)", .{ name, 256 - types.first_custom });
        try l.ids.append(l.a, name);
        try addSlot(l, name);
        break :blk l.models.items.len - 1;
    };
    if (l.filled.items[slot]) return l.err("model \"{s}\": given twice", .{name});
    l.models.items[slot] = m;
    l.extras.items[slot] = x;
    l.filled.items[slot] = true;
}

/// The names of model_ids.txt.
pub fn parseIds(a: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0) try out.append(a, t);
    }
    return out.items;
}

/// The server's: models.json (AGENT_MODELS_FILE, else in `data`), with the
/// indexes of model_ids.txt (new names added to it). An example is written
/// beside it (models.example.json). The snapshot (what the workers read:
/// the same, even if the file changes meanwhile) goes to models.active.json.
pub fn loadServer(a: Allocator, io: std.Io, data: []const u8, environ: *const std.process.Environ.Map) !Registry {
    const cwd = std.Io.Dir.cwd();
    const file = if (environ.get("AGENT_MODELS_FILE")) |p| p else try std.fs.path.join(a, &.{ data, "models.json" });
    const ids_path = try std.fs.path.join(a, &.{ data, "model_ids.txt" });
    cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ data, "models.example.json" }), .data = example }) catch {};
    const text = cwd.readFileAlloc(io, file, a, .limited(4 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return .{ .models = &types.builtin_models, .errors = try std.fmt.allocPrint(a, "{s}: cannot be read: {t}\n", .{ file, e }) },
    };
    const prior = parseIds(a, cwd.readFileAlloc(io, ids_path, a, .limited(1 << 20)) catch "") catch &.{};
    const r = try parse(a, text, file, prior);
    if (r.ids.len > prior.len) {
        var buf: std.ArrayList(u8) = .empty;
        for (r.ids) |id| try buf.print(a, "{s}\n", .{id});
        cwd.writeFile(io, .{ .sub_path = ids_path, .data = buf.items }) catch |e| return .{ .models = &types.builtin_models, .errors = try std.fmt.allocPrint(a, "{s}: cannot be written ({t}): models.json is not used\n", .{ ids_path, e }) };
    }
    const snap = try std.json.Stringify.valueAlloc(a, Snapshot{ .file = file, .ids = r.ids, .text = text }, .{});
    cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ data, "models.active.json" }), .data = snap }) catch {};
    return r;
}

const Snapshot = struct { file: []const u8, ids: []const []const u8, text: []const u8 };

/// A worker's snapshot file (models_reload reads it again).
pub var snapshot_path: []const u8 = "";

/// A worker's: the server's snapshot (models.active.json).
pub fn loadSnapshot(a: Allocator, io: std.Io, path: []const u8) !Registry {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)) catch return .{ .models = &types.builtin_models };
    const s = std.json.parseFromSliceLeaky(Snapshot, a, raw, .{ .allocate = .alloc_always }) catch return .{ .models = &types.builtin_models };
    return parse(a, s.text, s.file, s.ids);
}

/// What the server writes beside models.json, to start from.
pub const example =
    \\{
    \\  "_about": "Copy to models.json (beside this file) and restart the server. Keys stay in the server's environment: ${NAME} is the variable NAME.",
    \\  "endpoints": {
    \\    "openrouter": { "base_url": "https://openrouter.ai/api/v1", "key_env": "OPENROUTER_API_KEY", "cost": "reported" },
    \\    "corp": {
    \\      "base_url": "https://llm-gateway.example.com/v1",
    \\      "headers": { "X-Access-Key": "${CORP_GATEWAY_KEY}", "X-User": "me" }
    \\    },
    \\    "vllm": { "base_url": "http://127.0.0.1:8000/v1" }
    \\  },
    \\  "models": [
    \\    { "name": "glm-5.3-flash", "endpoint": "openrouter", "api": "chat", "id": "z-ai/glm-5.3-flash",
    \\      "context": 1048576, "price": { "input": 0.04, "output": 0.08 }, "reasoning_back": "reasoning",
    \\      "effort": { "off": { "reasoning": { "enabled": false } }, "*": { "reasoning": { "effort": "$effort" } },
    \\                  "xhigh": { "reasoning": { "effort": "high" } }, "max": { "reasoning": { "effort": "high" } } } },
    \\    { "name": "qwen3.8-flash", "endpoint": "openrouter", "api": "chat", "id": "qwen/qwen3.8-flash",
    \\      "context": 1000000, "price": { "input": 0.15, "output": 0.47 }, "reasoning_back": "reasoning",
    \\      "effort": { "off": { "reasoning": { "enabled": false } }, "*": { "reasoning": { "enabled": true } } } },
    \\    { "name": "kimi-k3.1-pro", "endpoint": "openrouter", "api": "responses", "id": "moonshotai/kimi-k3.1-pro",
    \\      "context": 1048576, "price": { "input": 2, "output": 10 },
    \\      "effort": { "*": { "reasoning": { "effort": "$effort" } }, "off": { "reasoning": { "effort": "low" } },
    \\                  "xhigh": { "reasoning": { "effort": "high" } }, "max": { "reasoning": { "effort": "high" } } } },
    \\    { "name": "haiku@openrouter", "endpoint": "openrouter", "api": "anthropic", "id": "anthropic/claude-haiku-5.5",
    \\      "provider": "anthropic", "context": 1000000, "price": { "input": 0.10, "output": 0.50, "cache_read": 0.01, "cache_write": 0.125 } },
    \\    { "name": "qwen-local", "endpoint": "vllm", "api": "chat", "id": "Qwen/Qwen3.8-Flash", "images": false,
    \\      "effort": { "off": { "chat_template_kwargs": { "enable_thinking": false } }, "*": { "chat_template_kwargs": { "enable_thinking": true } } },
    \\      "variants": [ { "name": "qwen-local-creative", "body": { "temperature": 1.0, "top_p": 0.95 } } ] }
    \\  ]
    \\}
    \\
;

// ---------------------------------------------------------------------------
//  Requests
// ---------------------------------------------------------------------------

/// "${NAME}" in `text`, from `environ`. A variable that is not set: its
/// name in `missing` (and "" in its place).
pub fn expand(a: Allocator, text: []const u8, environ: ?*const std.process.Environ.Map, missing: *[]const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, "${") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "${")) |at| {
        const end = std.mem.indexOfScalarPos(u8, rest, at, '}') orelse break;
        try out.appendSlice(a, rest[0..at]);
        const name = rest[at + 2 .. end];
        if (if (environ) |e| e.get(name) else null) |val| try out.appendSlice(a, val) else if (missing.len == 0) {
            missing.* = name;
        }
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

/// The paths of the effort fields each API's request has.
fn effortPaths(api: types.Api) []const []const []const u8 {
    return switch (api) {
        .chat => &.{&.{"reasoning_effort"}},
        .responses => &.{&.{ "reasoning", "effort" }},
        .anthropic => &.{ &.{"thinking"}, &.{"output_config"} },
        .gemini => &.{&.{ "generationConfig", "thinkingConfig", "thinkingLevel" }},
    };
}

/// The request body of `m` as models.json says: without the API's own effort
/// fields (a model with an effort map, or no provider), then with what the
/// endpoint, the model and the effort level add. Unchanged when there is
/// nothing to do.
pub fn shape(a: Allocator, body: []u8, m: types.Model, x: ?*const Extra, level: types.Thinking) ![]u8 {
    const ex = x orelse return body;
    const strip = m.provider == .custom or ex.effort != null;
    const ep_body = if (ex.endpoint) |e| e.body else null;
    const piece: ?Value = if (ex.effort) |map| map[@intFromEnum(level)] else null;
    if (!strip and ep_body == null and ex.body == null and piece == null) return body;
    // (numbers as they are written: nothing in the history changes)
    var root = try std.json.parseFromSliceLeaky(Value, a, body, .{ .parse_numbers = false, .allocate = .alloc_if_needed });
    if (root != .object) return body;
    if (strip) for (effortPaths(m.api)) |path| removePath(&root.object, path);
    if (ep_body) |b| try merge(a, &root.object, b.object, level);
    if (ex.body) |b| try merge(a, &root.object, b.object, level);
    if (piece) |p| try merge(a, &root.object, p.object, level);
    return std.json.Stringify.valueAlloc(a, root, .{});
}

fn removePath(obj: *std.json.ObjectMap, path: []const []const u8) void {
    if (path.len == 1) {
        _ = obj.orderedRemove(path[0]);
        return;
    }
    const next = obj.getPtr(path[0]) orelse return;
    if (next.* != .object) return;
    removePath(&next.object, path[1..]);
}

/// `src` into `dst`: objects merge, null removes, the rest replaces.
fn merge(a: Allocator, dst: *std.json.ObjectMap, src: std.json.ObjectMap, level: types.Thinking) !void {
    var it = src.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (v == .null) {
            _ = dst.orderedRemove(k);
            continue;
        }
        if (v == .object) if (dst.getPtr(k)) |d| if (d.* == .object) {
            try merge(a, &d.object, v.object, level);
            continue;
        };
        try dst.put(a, k, try withLevel(a, v, level));
    }
}

/// A copy of `v` with "$effort" as the level's name.
fn withLevel(a: Allocator, v: Value, level: types.Thinking) !Value {
    switch (v) {
        .string => |s| return if (std.mem.eql(u8, s, "$effort")) .{ .string = @tagName(level) } else v,
        .object => |o| {
            var out: std.json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |kv| try out.put(a, kv.key_ptr.*, try withLevel(a, kv.value_ptr.*, level));
            return .{ .object = out };
        },
        .array => |arr| {
            var out: std.json.Array = .init(a);
            for (arr.items) |item| try out.append(try withLevel(a, item, level));
            return .{ .array = out };
        },
        else => return v,
    }
}

/// How a model's cost is counted, in a few words.
pub fn priceText(a: Allocator, m: types.Model) ![]const u8 {
    const prices = if (m.priced) try std.fmt.allocPrint(a, "{d} / {d} / {d} / {d}", .{ m.price_input, m.price_output, m.price_cache_read, m.price_cache_write }) else "no price";
    if (m.cost_reported) return std.fmt.allocPrint(a, "as reported by the API (else {s})", .{prices});
    return if (m.priced) prices else "no price: not counted";
}

/// What `/models` says.
pub fn report(a: Allocator, r: *const Registry) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "**Models** ({d} from {s}; {s})\n\n", .{ r.count, if (r.file.len > 0) r.file else "no models.json", if (r.errors.len > 0) "with errors" else "read without errors" });
    try out.appendSlice(a, "| Name | API | Through | Model id | Context | Cost: $ per M in / out / cache read / cache write |\n|---|---|---|---|---|---|\n");
    for (r.models) |m| {
        if (m.hidden or m.provider == .mock) continue;
        try out.print(a, "| {s} | {t} | {s} | {s} | {d}k | {s} |\n", .{ m.name, m.api, if (m.endpoint.len > 0) m.endpoint else @tagName(m.provider), if (m.api_model.len > 0) m.api_model else m.name, m.context / 1000, try priceText(a, m) });
    }
    if (r.errors.len > 0) try out.print(a, "\n**Not used:**\n```\n{s}```\n", .{r.errors});
    try out.appendSlice(a, "\nChanges to models.json apply when the server restarts (`agentctl models test NAME` tries a model).");
    return out.items;
}

// ---------------------------------------------------------------------------
//  Tests
// ---------------------------------------------------------------------------

test "models.json: endpoints, models, variants, overrides, errors, kept indexes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{ "_c": "comment",
        \\  "endpoints": {
        \\    "corp": { "base_url": "https://gw.example/v1", "headers": { "X-Key": "${CORP_KEY}", "X-User": "sg" }, "body": { "user": "sg" } },
        \\    "bad": { "headers": { "X": "y" } }
        \\  },
        \\  "models": [
        \\    { "name": "q", "endpoint": "corp", "id": "Qwen/Q", "context": 262144, "price": { "input": 0.1, "output": 0.4 }, "images": false,
        \\      "effort": { "off": { "chat_template_kwargs": { "enable_thinking": false } }, "*": { "chat_template_kwargs": { "enable_thinking": true } } },
        \\      "variants": [ { "name": "q-hot", "body": { "temperature": 1 } } ] },
        \\    { "name": "claude-haiku-5-5", "endpoint": "corp", "id": "anthropic/claude-haiku-5.5" },
        \\    { "name": "nope", "endpoint": "missing" },
        \\    { "name": "typo", "endpoint": "corp", "contxt": 5 },
        \\    { "name": "q" , "endpoint": "corp" }
        \\  ]
        \\}
    ;
    const r = try parse(a, text, "models.json", &.{"old-one"});
    // the old name keeps its place (hidden), the new ones come after it
    try std.testing.expectEqualStrings("old-one", r.models[types.first_custom].name);
    try std.testing.expect(r.models[types.first_custom].hidden);
    try std.testing.expectEqualStrings("q", r.models[types.first_custom + 1].name);
    try std.testing.expectEqualStrings("q-hot", r.models[types.first_custom + 2].name);
    try std.testing.expectEqual(@as(usize, 3), r.ids.len);
    const q = r.models[types.first_custom + 1];
    try std.testing.expect(!q.hidden and q.provider == .custom and q.api == .chat and q.no_images and q.context == 262144);
    try std.testing.expectEqualStrings("Qwen/Q", q.api_model);
    try std.testing.expectEqualStrings("corp", q.endpoint);
    // the variant: its body, the parent's effort
    const hot = r.extras[types.first_custom + 2];
    try std.testing.expect(hot.body != null and hot.effort != null);
    // a built-in model through the endpoint: same index, its provider kept
    const hi = types.modelIndex("claude-haiku-5-5").?;
    try std.testing.expectEqualStrings("corp", r.models[hi].endpoint);
    try std.testing.expect(r.models[hi].provider == .anthropic);
    // the errors, each said
    try std.testing.expect(std.mem.indexOf(u8, r.errors, "endpoint \"bad\": needs \"base_url\" or \"url\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.errors, "no endpoint \"missing\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.errors, "unknown key \"contxt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.errors, "model \"q\": given twice") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.errors, "_c") == null);
    // the key's variable: kept from the tools
    try std.testing.expectEqualStrings("CORP_KEY", r.secret_vars[0]);
    // not JSON: where
    const broken = try parse(a, "{ \"models\": [ }", "m.json", &.{});
    try std.testing.expect(std.mem.indexOf(u8, broken.errors, "m.json: line 1, column") != null);
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "", "", &.{})).count);
}

test "the request of a model of models.json: effort fields, bodies, $effort, null" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parse(a,
        \\{ "endpoints": { "e": { "base_url": "http://x/v1", "body": { "user": "me" } } },
        \\  "models": [ { "name": "m", "endpoint": "e", "api": "responses",
        \\    "effort": { "*": { "reasoning": { "effort": "$effort" } }, "off": { "reasoning": null } },
        \\    "body": { "temperature": 0.7, "store": null } },
        \\  { "name": "plain", "endpoint": "e", "api": "chat" } ] }
    , "f", &.{});
    try std.testing.expectEqualStrings("", r.errors);
    const m = r.models[types.first_custom];
    const body = try a.dupe(u8, "{\"model\":\"m\",\"stream\":true,\"store\":false,\"reasoning\":{\"effort\":\"medium\",\"summary\":\"detailed\"},\"input\":[{\"n\":1.10}]}");
    const hi = try shape(a, body, m, r.extra(types.first_custom), .high);
    try std.testing.expectEqualStrings("{\"model\":\"m\",\"stream\":true,\"reasoning\":{\"summary\":\"detailed\",\"effort\":\"high\"},\"input\":[{\"n\":1.10}],\"user\":\"me\",\"temperature\":0.7}", hi);
    const off = try shape(a, body, m, r.extra(types.first_custom), .off);
    try std.testing.expect(std.mem.indexOf(u8, off, "reasoning") == null);
    // no provider, no map: the API's effort field goes
    const chat = try a.dupe(u8, "{\"model\":\"plain\",\"reasoning_effort\":\"high\",\"messages\":[]}");
    try std.testing.expectEqualStrings("{\"model\":\"plain\",\"messages\":[],\"user\":\"me\"}", try shape(a, chat, r.models[types.first_custom + 1], r.extra(types.first_custom + 1), .high));
    // a built-in model as it is: untouched
    try std.testing.expectEqual(chat.ptr, (try shape(a, chat, types.builtin_models[3], r.extra(3), .high)).ptr);
}

test "${NAME} from the environment" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("K", "secret");
    var missing: []const u8 = "";
    try std.testing.expectEqualStrings("Bearer secret!", try expand(a, "Bearer ${K}!", &env, &missing));
    try std.testing.expectEqualStrings("", missing);
    _ = try expand(a, "${NOPE}", &env, &missing);
    try std.testing.expectEqualStrings("NOPE", missing);
}

test "the cost of a model: its prices, what the API reports, or not known" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parse(a,
        \\{ "endpoints": { "or": { "base_url": "https://x/v1", "cost": "reported" }, "corp": { "base_url": "https://y/v1" } },
        \\  "models": [ { "name": "a", "endpoint": "or", "price": { "input": 1, "output": 2 } },
        \\    { "name": "b", "endpoint": "or" },
        \\    { "name": "c", "endpoint": "or", "cost": "prices", "price": { "input": 3, "output": 4, "cache_read": 0.3, "cache_write": 3.75 } },
        \\    { "name": "d", "endpoint": "corp" },
        \\    { "name": "claude-haiku-5-5", "endpoint": "corp", "price": { "input": 0.08, "output": 0.4 } },
        \\    { "name": "e", "endpoint": "corp", "cost": "maybe" } ] }
    , "f", &.{});
    const u: types.Usage = .{ .input = 1_000_000, .output = 1_000_000, .cache_read = 1_000_000, .cache_write = 1_000_000 };
    const m = struct {
        fn of(reg: Registry, name: []const u8) types.Model {
            for (reg.models) |x| if (std.mem.eql(u8, x.name, name)) return x;
            unreachable;
        }
    }.of;
    // reported when the API says it, else the prices
    try std.testing.expectEqual(types.CostKind.reported, m(r, "a").callCost(u, 0.5, 0).kind);
    try std.testing.expectEqual(@as(f64, 0.5), m(r, "a").callCost(u, 0.5, 0).cost);
    try std.testing.expectEqual(@as(f64, 3), m(r, "a").callCost(u, null, 0).cost);
    // reported, no price: unknown when the API says nothing
    try std.testing.expectEqual(types.CostKind.unknown, m(r, "b").callCost(u, null, 0).kind);
    // the model's "prices" over its endpoint's "reported"; all four prices
    try std.testing.expectEqual(types.CostKind.prices, m(r, "c").callCost(u, 0.5, 0).kind);
    try std.testing.expectEqual(@as(f64, 3 + 4 + 0.3 + 3.75), m(r, "c").callCost(u, 0.5, 0).cost);
    // no price, not reported: unknown
    try std.testing.expect(!m(r, "d").priced and m(r, "d").callCost(u, 0.9, 0).kind == .unknown);
    // a built-in model at a price of its own (cache prices as they were)
    const h = m(r, "claude-haiku-5-5");
    try std.testing.expect(h.priced and h.price_input == 0.08 and h.price_cache_read == types.builtin_models[types.modelIndex("claude-haiku-5-5").?].price_cache_read);
    try std.testing.expect(std.mem.indexOf(u8, r.errors, "model \"e\": \"cost\" is \"reported\" or \"prices\"") != null);
}
