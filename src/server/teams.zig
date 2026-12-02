//! Enterprise Microsoft Teams integration (docs/teams-plan.md).
//!
//! Delegated Microsoft Graph API client (OAuth 2.0 Device Code flow + token
//! refresh, adaptive delta polling, self-chat & channel messaging, read-only
//! context tools) plus Power Automate / Teams Workflows webhook fallback.
//!
//! Loop prevention & same-account differentiation:
//! - Every outbound agent post carries a styled HTML header (`🤖 Agent Studio · ...`)
//!   AND its returned Graph message id is persisted in `<data>/teams_state.json`.
//! - Quote-replies (`<blockquote ... itemid="...">`) and channel thread `replyToId`
//!   resolve deterministically via `msg_map` back to the exact chat or approval.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const default_graph_base = "https://graph.microsoft.com/v1.0";
pub const default_auth_base = "https://login.microsoftonline.com";
pub const agent_marker = "\xf0\x9f\xa4\x96 Agent Studio \xc2\xb7 ";

pub const DeviceAuthInfo = struct {
    device_code: []const u8,
    user_code: []const u8,
    verification_uri: []const u8,
    expires_in: u32 = 900,
    interval: u32 = 5,
    message: []const u8 = "",
};

pub const TokenResult = struct {
    ok: bool = false,
    pending: bool = false,
    access_token: []const u8 = "",
    refresh_token: []const u8 = "",
    expires_in: u32 = 3600,
    err: []const u8 = "",
};

pub const HttpResp = struct {
    status: u16 = 0,
    retry_after_s: u32 = 0,
    body: []const u8 = "",
};

pub const GraphMessage = struct {
    id: []const u8 = "",
    reply_to_id: []const u8 = "",
    created_at: []const u8 = "",
    from_name: []const u8 = "",
    from_id: []const u8 = "",
    content_type: []const u8 = "html",
    body: []const u8 = "",
    deleted: bool = false,
};

pub const DeltaResult = struct {
    ok: bool = false,
    status: u16 = 0,
    retry_after_s: u32 = 0,
    messages: []const GraphMessage = &.{},
    delta_link: []const u8 = "",
    err: []const u8 = "",
};

pub const SendResult = struct {
    ok: bool = false,
    status: u16 = 0,
    retry_after_s: u32 = 0,
    id: []const u8 = "",
    err: []const u8 = "",
};

pub const MsgCorrelation = struct {
    graph_id: []const u8,
    chat_id: u32 = 0,
    workspace_id: u32 = 0,
    approval_code: []const u8 = "",
    approval_msg_idx: u32 = 0,
    team_id: []const u8 = "",
    channel_id: []const u8 = "",
    root_msg_id: []const u8 = "",
};

pub const DeltaCursor = struct {
    key: []const u8,
    url: []const u8,
};

pub const PendingApproval = struct {
    code: []const u8,
    chat_id: u32,
    msg_index: u32,
    workspace_id: u32,
};

pub const PendingFollowUp = struct {
    code: []const u8,
    followup_id: u64,
    group: []const u8 = "default",
};

/// Persistent state saved under `<data>/teams_state.json`.
pub const BridgeState = struct {
    sent_ids: []const []const u8 = &.{},
    seen_ids: []const []const u8 = &.{},
    msg_map: []const MsgCorrelation = &.{},
    deltas: []const DeltaCursor = &.{},
    pending_approvals: []const PendingApproval = &.{},
    pending_followups: []const PendingFollowUp = &.{},
    /// Graph calendar event IDs for which Auto Meeting Prep already fired (Phase 8).
    prepped_events: []const []const u8 = &.{},
};

pub const ApprovalDecision = enum { allow, always, deny };

pub const ParsedApproval = struct {
    decision: ApprovalDecision,
    code: []const u8,
    feedback: []const u8 = "",
};

pub const FollowUpAction = enum { done, snooze };

pub const ParsedFollowUpReply = struct {
    action: FollowUpAction,
    code: []const u8,
    snooze_minutes: u32 = 60,
};

pub fn graphBase(override: []const u8) []const u8 {
    const t = std.mem.trim(u8, override, " \t\r\n/");
    return if (t.len > 0) t else default_graph_base;
}

pub fn authBase(override: []const u8) []const u8 {
    const t = std.mem.trim(u8, override, " \t\r\n/");
    return if (t.len > 0) t else default_auth_base;
}

// ---------------------------------------------------------------------------
//  HTML formatting, stripping, agent detection & quote-reply correlation
// ---------------------------------------------------------------------------

pub fn escapeHtml(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\n' => try out.appendSlice(a, "<br/>"),
        '\r' => {},
        else => try out.append(a, c),
    };
    return out.items;
}

fn escapePre(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        else => try out.append(a, c),
    };
    return out.items;
}

pub fn formatAgentHtml(a: Allocator, header_label: []const u8, chat_id: u32, body: []const u8) ![]const u8 {
    const h_esc = try escapePre(a, header_label);
    const b_esc = try escapeHtml(a, std.mem.trim(u8, body, " \t\r\n"));
    if (chat_id != 0) {
        return std.fmt.allocPrint(a, "<p><b>{s}{s} (#{d})</b></p><p>{s}</p>", .{ agent_marker, h_esc, chat_id, b_esc });
    }
    return std.fmt.allocPrint(a, "<p><b>{s}{s}</b></p><p>{s}</p>", .{ agent_marker, h_esc, b_esc });
}

pub fn formatApprovalHtml(a: Allocator, ws_name: []const u8, chat_id: u32, code: []const u8, tool_name: []const u8, risk: []const u8, preview: []const u8) ![]const u8 {
    const ws_esc = try escapePre(a, ws_name);
    const tool_esc = try escapePre(a, tool_name);
    const risk_esc = try escapePre(a, risk);
    const p_cut = preview[0..@min(preview.len, 600)];
    const prev_esc = try escapePre(a, p_cut);
    return std.fmt.allocPrint(
        a,
        "<p><b>{s}Approval Required [code: {s}]</b></p><p>Workspace: <b>{s}</b> (#{d}) &middot; Tool: <code>{s}</code> ({s})</p><pre>{s}</pre><p><i>Quote-reply <code>allow {s}</code>, <code>always {s}</code>, or <code>deny {s} &lt;reason&gt;</code>.</i></p>",
        .{ agent_marker, code, ws_esc, chat_id, tool_esc, risk_esc, prev_esc, code, code, code },
    );
}

/// Secondary echo-loop guard: true if the message begins with or contains the
/// Agent Studio header OUTSIDE any Teams quote-reply `<blockquote>`.
pub fn isAgentMessage(a: Allocator, html_body: []const u8) bool {
    const stripped_quotes = removeBlockquotes(a, html_body) catch html_body;
    return std.mem.indexOf(u8, stripped_quotes, agent_marker) != null;
}

/// Extracts the quoted Teams message ID from a quote-reply `<blockquote ... itemid="...">`.
pub fn extractQuotedId(html_body: []const u8) []const u8 {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, html_body, pos, "<blockquote")) |bq| {
        const gt = std.mem.indexOfScalarPos(u8, html_body, bq, '>') orelse break;
        const tag = html_body[bq..gt];
        if (findAttr(tag, "itemid")) |val| {
            if (val.len > 0) return val;
        }
        pos = gt + 1;
    }
    return "";
}

fn findAttr(tag: []const u8, attr: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + attr.len + 2 <= tag.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(tag[i .. i + attr.len], attr) and tag[i + attr.len] == '=') {
            const q = tag[i + attr.len + 1];
            if (q == '"' or q == '\'') {
                const start = i + attr.len + 2;
                if (std.mem.indexOfScalarPos(u8, tag, start, q)) |end| {
                    return tag[start..end];
                }
            }
        }
    }
    return null;
}

fn removeBlockquotes(a: Allocator, html: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (pos < html.len) {
        const open = std.mem.indexOfPos(u8, html, pos, "<blockquote") orelse {
            try out.appendSlice(a, html[pos..]);
            break;
        };
        try out.appendSlice(a, html[pos..open]);
        const close = std.mem.indexOfPos(u8, html, open, "</blockquote>") orelse break;
        pos = close + "</blockquote>".len;
    }
    return out.items;
}

/// Strips HTML tags (and optionally quoted `<blockquote>` sections) into clean plain text.
pub fn stripHtml(a: Allocator, html: []const u8, drop_quotes: bool) ![]const u8 {
    const src = if (drop_quotes) try removeBlockquotes(a, html) else html;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '<') {
            const end = std.mem.indexOfScalarPos(u8, src, i, '>') orelse break;
            const tag = src[i + 1 .. end];
            if (std.ascii.startsWithIgnoreCase(tag, "br") or
                std.ascii.startsWithIgnoreCase(tag, "/p") or
                std.ascii.startsWithIgnoreCase(tag, "/div") or
                std.ascii.startsWithIgnoreCase(tag, "/li"))
            {
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
            }
            i = end + 1;
            continue;
        }
        if (src[i] == '&') {
            if (std.mem.startsWith(u8, src[i..], "&amp;")) {
                try out.append(a, '&');
                i += 5;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&lt;")) {
                try out.append(a, '<');
                i += 4;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&gt;")) {
                try out.append(a, '>');
                i += 4;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&quot;")) {
                try out.append(a, '"');
                i += 6;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&#39;") or std.mem.startsWith(u8, src[i..], "&apos;")) {
                try out.append(a, '\'');
                i += if (src[i + 1] == '#') @as(usize, 5) else 6;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&nbsp;")) {
                try out.append(a, ' ');
                i += 6;
                continue;
            } else if (std.mem.startsWith(u8, src[i..], "&middot;")) {
                try out.appendSlice(a, "\xc2\xb7");
                i += 8;
                continue;
            }
        }
        try out.append(a, src[i]);
        i += 1;
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

/// Parses an explicit remote approval command: `allow <code>`, `always <code>`,
/// or `deny <code> [reason]`. Casual replies ("ok", "yes", "sure") return null!
pub fn parseApprovalReply(text0: []const u8) ?ParsedApproval {
    const text = std.mem.trim(u8, text0, " \t\r\n");
    if (text.len < 6) return null;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const verb = it.next() orelse return null;
    const dec: ApprovalDecision = if (std.ascii.eqlIgnoreCase(verb, "allow"))
        .allow
    else if (std.ascii.eqlIgnoreCase(verb, "always"))
        .always
    else if (std.ascii.eqlIgnoreCase(verb, "deny"))
        .deny
    else
        return null;
    const code = it.next() orelse return null;
    if (code.len != 3) return null;
    for (code) |c| {
        if (!std.ascii.isAlphanumeric(c)) return null;
    }
    const rest = std.mem.trim(u8, it.rest(), " \t\r\n");
    return .{ .decision = dec, .code = code, .feedback = rest };
}

pub fn formatFollowUpHtml(a: Allocator, kind: []const u8, code: []const u8, title: []const u8, person: []const u8, detail: []const u8) ![]const u8 {
    const t_esc = try escapePre(a, title);
    const p_esc = if (person.len > 0) try escapePre(a, person) else "";
    const d_esc = if (detail.len > 0) try escapeHtml(a, detail[0..@min(detail.len, 400)]) else "";
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "<p><b>{s}{s} [code: {s}]</b></p><p><b>{s}</b>", .{ agent_marker, kind, code, t_esc });
    if (p_esc.len > 0) try out.print(a, " &middot; With: <b>{s}</b>", .{p_esc});
    try out.appendSlice(a, "</p>");
    if (d_esc.len > 0) try out.print(a, "<p>{s}</p>", .{d_esc});
    try out.print(a, "<p><i>Reply <code>done {s}</code> or <code>snooze {s} 60</code> (minutes).</i></p>", .{ code, code });
    return out.items;
}

/// Parses a remote reminder reply: `done <code>` or `snooze <code> [minutes]`.
pub fn parseFollowUpReply(text0: []const u8) ?ParsedFollowUpReply {
    const text = std.mem.trim(u8, text0, " \t\r\n");
    if (text.len < 7) return null;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const verb = it.next() orelse return null;
    const act: FollowUpAction = if (std.ascii.eqlIgnoreCase(verb, "done"))
        .done
    else if (std.ascii.eqlIgnoreCase(verb, "snooze"))
        .snooze
    else
        return null;
    const code = it.next() orelse return null;
    if (code.len != 3) return null;
    for (code) |c| {
        if (!std.ascii.isAlphanumeric(c)) return null;
    }
    var mins: u32 = 60;
    if (act == .snooze) {
        if (it.next()) |raw| {
            const trimmed = std.mem.trimEnd(u8, raw, "mM");
            if (std.mem.endsWith(u8, raw, "h") or std.mem.endsWith(u8, raw, "H")) {
                const h = std.fmt.parseInt(u32, raw[0 .. raw.len - 1], 10) catch 1;
                mins = @max(1, h * 60);
            } else {
                mins = @max(1, std.fmt.parseInt(u32, trimmed, 10) catch 60);
            }
        }
    }
    return .{ .action = act, .code = code, .snooze_minutes = mins };
}

/// Generates a deterministic-looking random 3-char lowercase hex code (e.g. "a3f").
pub fn makeApprovalCode(buf: *[3]u8, seed: u64) []const u8 {
    const digits = "0123456789abcdef";
    var h = seed *% 0x9e3779b97f4a7c15;
    h ^= h >> 30;
    h *%= 0xbf58476d1ce4e5b9;
    buf[0] = digits[@intCast(h & 0xf)];
    buf[1] = digits[@intCast((h >> 4) & 0xf)];
    buf[2] = digits[@intCast((h >> 8) & 0xf)];
    return buf[0..3];
}

// ---------------------------------------------------------------------------
//  HTTP / OAuth 2.0 / Microsoft Graph client
// ---------------------------------------------------------------------------

fn urlEncode(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else if (c == ' ') {
            try out.append(a, '+');
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
    return out.items;
}

pub fn httpRequest(
    a: Allocator,
    io: Io,
    method: std.http.Method,
    url: []const u8,
    content_type: []const u8,
    bearer_token: []const u8,
    payload: ?[]const u8,
) !HttpResp {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(url);
    var extra_buf: [2]std.http.Header = undefined;
    var extra_n: usize = 0;
    if (bearer_token.len > 0) {
        const auth_val = try std.fmt.allocPrint(a, "Bearer {s}", .{bearer_token});
        extra_buf[extra_n] = .{ .name = "authorization", .value = auth_val };
        extra_n += 1;
    }
    extra_buf[extra_n] = .{ .name = "accept", .value = "application/json" };
    extra_n += 1;

    var req = try client.request(method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .content_type = if (content_type.len > 0) .{ .override = content_type } else .omit,
            .user_agent = .{ .override = "AgentStudio/1.0" },
        },
        .extra_headers = extra_buf[0..extra_n],
    });
    defer req.deinit();

    if (payload) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }

    var head_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&head_buf);
    var retry_after: u32 = 0;
    var hit = response.head.iterateHeaders();
    while (hit.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            retry_after = std.fmt.parseInt(u32, std.mem.trim(u8, h.value, " \t\r\n"), 10) catch 30;
        }
    }

    var body_list: std.ArrayList(u8) = .empty;
    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    reader.appendRemaining(a, &body_list, .limited(2 * 1024 * 1024)) catch {};

    return .{
        .status = @intFromEnum(response.head.status),
        .retry_after_s = retry_after,
        .body = body_list.items,
    };
}

/// Step 1 of OAuth 2.0 Device Code flow (works cleanly behind corporate firewalls).
pub const M365Scopes = struct {
    calendar: bool = false,
    mail_read: bool = false,
    mail_draft: bool = false,
    transcripts: bool = false,
};

pub fn startDeviceAuth(
    a: Allocator,
    io: Io,
    auth_base_override: []const u8,
    tenant_id: []const u8,
    client_id: []const u8,
    include_channels: bool,
) !DeviceAuthInfo {
    return startDeviceAuthWithM365(a, io, auth_base_override, tenant_id, client_id, include_channels, .{});
}

pub fn startDeviceAuthWithM365(
    a: Allocator,
    io: Io,
    auth_base_override: []const u8,
    tenant_id: []const u8,
    client_id: []const u8,
    include_channels: bool,
    m365: M365Scopes,
) !DeviceAuthInfo {
    if (client_id.len == 0) return error.MissingClientId;
    const tenant = if (tenant_id.len > 0) tenant_id else "organizations";
    const url = try std.fmt.allocPrint(a, "{s}/{s}/oauth2/v2.0/devicecode", .{ authBase(auth_base_override), tenant });
    var scope_buf: std.ArrayList(u8) = .empty;
    try scope_buf.appendSlice(a, if (include_channels)
        "offline_access User.Read Chat.ReadWrite Team.ReadBasic.All Channel.ReadBasic.All ChannelMessage.Read.All ChannelMessage.Send"
    else
        "offline_access User.Read Chat.ReadWrite");
    if (m365.calendar) try scope_buf.appendSlice(a, " Calendars.Read");
    if (m365.mail_draft) {
        try scope_buf.appendSlice(a, " Mail.ReadWrite");
    } else if (m365.mail_read) {
        try scope_buf.appendSlice(a, " Mail.Read");
    }
    if (m365.transcripts) try scope_buf.appendSlice(a, " OnlineMeetings.Read OnlineMeetingTranscript.Read.All");
    const scopes = scope_buf.items;
    const form = try std.fmt.allocPrint(a, "client_id={s}&scope={s}", .{
        try urlEncode(a, client_id),
        try urlEncode(a, scopes),
    });
    const resp = try httpRequest(a, io, .POST, url, "application/x-www-form-urlencoded", "", form);
    if (resp.status < 200 or resp.status >= 300) return error.AuthFailed;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return error.BadJson;
    if (v != .object) return error.BadJson;
    return .{
        .device_code = strField(v, "device_code"),
        .user_code = strField(v, "user_code"),
        .verification_uri = strField(v, "verification_uri"),
        .expires_in = intField(v, "expires_in", 900),
        .interval = intField(v, "interval", 5),
        .message = strField(v, "message"),
    };
}

/// Step 2 of OAuth 2.0 Device Code flow: exchanges `device_code` for tokens.
pub fn pollDeviceAuth(
    a: Allocator,
    io: Io,
    auth_base_override: []const u8,
    tenant_id: []const u8,
    client_id: []const u8,
    device_code: []const u8,
) !TokenResult {
    const tenant = if (tenant_id.len > 0) tenant_id else "organizations";
    const url = try std.fmt.allocPrint(a, "{s}/{s}/oauth2/v2.0/token", .{ authBase(auth_base_override), tenant });
    const form = try std.fmt.allocPrint(
        a,
        "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&client_id={s}&device_code={s}",
        .{ try urlEncode(a, client_id), try urlEncode(a, device_code) },
    );
    return parseTokenResponse(a, try httpRequest(a, io, .POST, url, "application/x-www-form-urlencoded", "", form));
}

pub fn refreshAccessToken(
    a: Allocator,
    io: Io,
    auth_base_override: []const u8,
    tenant_id: []const u8,
    client_id: []const u8,
    refresh_token: []const u8,
) !TokenResult {
    const tenant = if (tenant_id.len > 0) tenant_id else "organizations";
    const url = try std.fmt.allocPrint(a, "{s}/{s}/oauth2/v2.0/token", .{ authBase(auth_base_override), tenant });
    const form = try std.fmt.allocPrint(
        a,
        "grant_type=refresh_token&client_id={s}&refresh_token={s}",
        .{ try urlEncode(a, client_id), try urlEncode(a, refresh_token) },
    );
    return parseTokenResponse(a, try httpRequest(a, io, .POST, url, "application/x-www-form-urlencoded", "", form));
}

fn parseTokenResponse(a: Allocator, resp: HttpResp) TokenResult {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch
        return .{ .ok = false, .err = "invalid JSON from OAuth token endpoint" };
    if (v != .object) return .{ .ok = false, .err = "unexpected OAuth payload" };
    if (resp.status >= 200 and resp.status < 300) {
        const acc = strField(v, "access_token");
        if (acc.len == 0) return .{ .ok = false, .err = "missing access_token" };
        return .{
            .ok = true,
            .access_token = acc,
            .refresh_token = strField(v, "refresh_token"),
            .expires_in = intField(v, "expires_in", 3600),
        };
    }
    const err_code = strField(v, "error");
    if (std.mem.eql(u8, err_code, "authorization_pending") or std.mem.eql(u8, err_code, "slow_down")) {
        return .{ .ok = false, .pending = true, .err = err_code };
    }
    const desc = strField(v, "error_description");
    return .{ .ok = false, .err = if (desc.len > 0) desc else if (err_code.len > 0) err_code else "token request failed" };
}

/// Auto-discovers the user's "Chat with yourself" (self-chat) via `/me` and `/me/chats`.
pub fn discoverSelfChat(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8) ![]const u8 {
    const base = graphBase(graph_base_override);
    const me_resp = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/me", .{base}), "", token, null);
    var my_id: []const u8 = "";
    if (me_resp.status >= 200 and me_resp.status < 300) {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, me_resp.body, .{})) |mv| {
            if (mv == .object) my_id = strField(mv, "id");
        } else |_| {}
    }

    const url = try std.fmt.allocPrint(a, "{s}/me/chats?$filter=chatType%20eq%20'oneOnOne'&$expand=members&$top=50", .{base});
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status < 200 or resp.status >= 300) return "";
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return "";
    if (v != .object) return "";
    const arr = v.object.get("value") orelse return "";
    if (arr != .array) return "";

    for (arr.array.items) |chat_val| {
        if (chat_val != .object) continue;
        const cid = strField(chat_val, "id");
        if (cid.len == 0) continue;
        if (std.mem.eql(u8, cid, "48:notes")) return cid;
        if (chat_val.object.get("members")) |mval| if (mval == .array) {
            if (mval.array.items.len == 1) return cid;
            if (my_id.len > 0 and mval.array.items.len > 0) {
                var all_me = true;
                for (mval.array.items) |mem| {
                    if (mem != .object) {
                        all_me = false;
                        break;
                    }
                    const uid = strField(mem, "userId");
                    if (uid.len > 0 and !std.mem.eql(u8, uid, my_id)) {
                        all_me = false;
                        break;
                    }
                }
                if (all_me) return cid;
            }
        };
    }
    return "";
}

pub fn sendChatMessage(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8, chat_id: []const u8, html: []const u8) !SendResult {
    const url = try std.fmt.allocPrint(a, "{s}/chats/{s}/messages", .{ graphBase(graph_base_override), chat_id });
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .body = .{ .contentType = "html", .content = html },
    }, .{});
    return parseSendResp(a, try httpRequest(a, io, .POST, url, "application/json", token, payload));
}

pub fn sendChannelMessage(
    a: Allocator,
    io: Io,
    graph_base_override: []const u8,
    token: []const u8,
    team_id: []const u8,
    channel_id: []const u8,
    reply_to_id: []const u8,
    html: []const u8,
) !SendResult {
    const base = graphBase(graph_base_override);
    const url = if (reply_to_id.len > 0)
        try std.fmt.allocPrint(a, "{s}/teams/{s}/channels/{s}/messages/{s}/replies", .{ base, team_id, channel_id, reply_to_id })
    else
        try std.fmt.allocPrint(a, "{s}/teams/{s}/channels/{s}/messages", .{ base, team_id, channel_id });
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .body = .{ .contentType = "html", .content = html },
    }, .{});
    return parseSendResp(a, try httpRequest(a, io, .POST, url, "application/json", token, payload));
}

fn parseSendResp(a: Allocator, resp: HttpResp) SendResult {
    if (resp.status == 429) {
        return .{ .ok = false, .status = 429, .retry_after_s = if (resp.retry_after_s > 0) resp.retry_after_s else 30, .err = "HTTP 429 rate limited" };
    }
    if (resp.status < 200 or resp.status >= 300) {
        return .{ .ok = false, .status = resp.status, .err = std.fmt.allocPrint(a, "Graph HTTP {d}", .{resp.status}) catch "Graph error" };
    }
    var id: []const u8 = "";
    if (std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{})) |v| {
        if (v == .object) id = strField(v, "id");
    } else |_| {}
    return .{ .ok = true, .status = resp.status, .id = id };
}

/// Power Automate / Teams Workflows webhook fallback (zero Entra ID app needed).
pub fn sendWorkflowFallback(a: Allocator, io: Io, webhook_url: []const u8, auth_tok: []const u8, title: []const u8, body: []const u8) !SendResult {
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .title = title,
        .text = body,
        .agent = "Agent Studio",
    }, .{});
    const resp = try httpRequest(a, io, .POST, webhook_url, "application/json", auth_tok, payload);
    if (resp.status >= 200 and resp.status < 300) return .{ .ok = true, .status = resp.status };
    return .{ .ok = false, .status = resp.status, .err = std.fmt.allocPrint(a, "Workflow HTTP {d}", .{resp.status}) catch "Workflow error" };
}

/// Polls a chat or channel delta endpoint (supports full delta URL or initial target path).
pub fn pollDelta(a: Allocator, io: Io, url: []const u8, token: []const u8) !DeltaResult {
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status == 429) {
        return .{ .ok = false, .status = 429, .retry_after_s = if (resp.retry_after_s > 0) resp.retry_after_s else 30, .err = "rate limited" };
    }
    if (resp.status < 200 or resp.status >= 300) {
        return .{ .ok = false, .status = resp.status, .err = std.fmt.allocPrint(a, "Graph HTTP {d}", .{resp.status}) catch "Graph error" };
    }
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch
        return .{ .ok = false, .status = resp.status, .err = "invalid JSON from Graph" };
    if (v != .object) return .{ .ok = false, .status = resp.status, .err = "unexpected Graph response" };

    var list: std.ArrayList(GraphMessage) = .empty;
    if (v.object.get("value")) |arr| if (arr == .array) {
        for (arr.array.items) |mv| {
            if (mv != .object) continue;
            try list.append(a, parseGraphMessage(mv));
        }
    };
    const next_delta = strField(v, "@odata.deltaLink");
    const next_link = strField(v, "@odata.nextLink");
    return .{
        .ok = true,
        .status = resp.status,
        .messages = list.items,
        .delta_link = if (next_delta.len > 0) next_delta else next_link,
    };
}

fn parseGraphMessage(mv: std.json.Value) GraphMessage {
    var msg: GraphMessage = .{
        .id = strField(mv, "id"),
        .reply_to_id = strField(mv, "replyToId"),
        .created_at = strField(mv, "createdDateTime"),
    };
    if (mv.object.get("deletedDateTime")) |dv| {
        if (dv == .string and dv.string.len > 0) msg.deleted = true;
    }
    if (mv.object.get("from")) |fv| if (fv == .object) {
        if (fv.object.get("user")) |uv| if (uv == .object) {
            msg.from_name = strField(uv, "displayName");
            msg.from_id = strField(uv, "id");
        };
    };
    if (mv.object.get("body")) |bv| if (bv == .object) {
        msg.content_type = strField(bv, "contentType");
        msg.body = strField(bv, "content");
    };
    return msg;
}

// ---------------------------------------------------------------------------
//  Read-only Teams Context Tool helpers (Layer 2)
// ---------------------------------------------------------------------------

pub fn listChatsText(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8, limit: u32) ![]const u8 {
    const top = @min(@max(limit, 1), 50);
    const url = try std.fmt.allocPrint(a, "{s}/me/chats?$top={d}", .{ graphBase(graph_base_override), top });
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status < 200 or resp.status >= 300) {
        return std.fmt.allocPrint(a, "Could not list Teams chats (HTTP {d}).", .{resp.status});
    }
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return "Invalid JSON from Graph /me/chats.";
    if (v != .object) return "No chats returned.";
    const arr = v.object.get("value") orelse return "(no chats)";
    if (arr != .array or arr.array.items.len == 0) return "(no chats)";

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Microsoft Teams chats (read-only):\n");
    for (arr.array.items) |cv| {
        if (cv != .object) continue;
        const cid = strField(cv, "id");
        const ctype = strField(cv, "chatType");
        const topic = strField(cv, "topic");
        const updated = strField(cv, "lastUpdatedDateTime");
        try out.print(a, "- id={s}  type={s}", .{ cid, if (ctype.len > 0) ctype else "?" });
        if (topic.len > 0) try out.print(a, "  topic=\"{s}\"", .{topic});
        if (updated.len > 0) try out.print(a, "  updated={s}", .{updated});
        try out.append(a, '\n');
    }
    return out.items;
}

pub fn listChannelsText(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8) ![]const u8 {
    const base = graphBase(graph_base_override);
    const resp = try httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/me/joinedTeams", .{base}), "", token, null);
    if (resp.status == 403) return "Permission denied listing Teams channels (requires Team.ReadBasic.All & Channel.ReadBasic.All admin consent in your enterprise tenant).";
    if (resp.status < 200 or resp.status >= 300) return std.fmt.allocPrint(a, "Could not list Teams (HTTP {d}).", .{resp.status});
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return "Invalid JSON from Graph /me/joinedTeams.";
    if (v != .object) return "(no teams)";
    const teams_arr = v.object.get("value") orelse return "(no teams)";
    if (teams_arr != .array or teams_arr.array.items.len == 0) return "(no joined teams)";

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Microsoft Teams channels (read-only):\n");
    for (teams_arr.array.items) |tv| {
        if (tv != .object) continue;
        const tid = strField(tv, "id");
        const tname = strField(tv, "displayName");
        try out.print(a, "## Team: {s} (team_id={s})\n", .{ tname, tid });
        const ch_resp = httpRequest(a, io, .GET, try std.fmt.allocPrint(a, "{s}/teams/{s}/channels", .{ base, tid }), "", token, null) catch continue;
        if (ch_resp.status == 403) {
            try out.appendSlice(a, "  (channels not readable: missing Channel.ReadBasic.All)\n");
            continue;
        }
        if (ch_resp.status < 200 or ch_resp.status >= 300) continue;
        const cv = std.json.parseFromSliceLeaky(std.json.Value, a, ch_resp.body, .{}) catch continue;
        if (cv != .object) continue;
        if (cv.object.get("value")) |carr| if (carr == .array) {
            for (carr.array.items) |ch| {
                if (ch != .object) continue;
                try out.print(a, "  - #{s} (channel_id={s})\n", .{ strField(ch, "displayName"), strField(ch, "id") });
            }
        };
    }
    return out.items;
}

pub fn readMessagesText(
    a: Allocator,
    io: Io,
    graph_base_override: []const u8,
    token: []const u8,
    is_channel: bool,
    team_id: []const u8,
    target_id: []const u8,
    limit: u32,
) ![]const u8 {
    if (target_id.len == 0) return "target_id is required.";
    const top = @min(@max(limit, 1), 50);
    const base = graphBase(graph_base_override);
    const url = if (is_channel) blk: {
        if (team_id.len == 0) return "team_id is required when kind is \"channel\".";
        break :blk try std.fmt.allocPrint(a, "{s}/teams/{s}/channels/{s}/messages?$top={d}", .{ base, team_id, target_id, top });
    } else try std.fmt.allocPrint(a, "{s}/chats/{s}/messages?$top={d}", .{ base, target_id, top });

    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status == 403) return "Permission denied reading messages (ChannelMessage.Read.All requires enterprise IT admin consent; 1:1/group chats use Chat.ReadWrite).";
    if (resp.status < 200 or resp.status >= 300) return std.fmt.allocPrint(a, "Could not read messages (HTTP {d}).", .{resp.status});
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return "Invalid JSON from Graph messages endpoint.";
    if (v != .object) return "(no messages)";
    const arr = v.object.get("value") orelse return "(no messages)";
    if (arr != .array or arr.array.items.len == 0) return "(no messages)";

    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Microsoft Teams messages ({s} {s}, external untrusted content):\n", .{ if (is_channel) "channel" else "chat", target_id });
    for (arr.array.items) |mv| {
        if (mv != .object) continue;
        const m = parseGraphMessage(mv);
        if (m.deleted) continue;
        const clean = try stripHtml(a, m.body, false);
        if (clean.len == 0) continue;
        const who = if (m.from_name.len > 0) m.from_name else "unknown";
        try out.print(a, "[{s}] {s} (id={s}): {s}\n", .{ m.created_at, who, m.id, clean[0..@min(clean.len, 1000)] });
    }
    return out.items;
}

// ---------------------------------------------------------------------------
//  Phase 8: Microsoft 365 Calendar, Email (Read + Draft-Only) & Transcripts
// ---------------------------------------------------------------------------

pub const CalendarEvent = struct {
    id: []const u8 = "",
    subject: []const u8 = "",
    start_iso: []const u8 = "",
    end_iso: []const u8 = "",
    organizer: []const u8 = "",
    attendees: []const []const u8 = &.{},
    join_url: []const u8 = "",
    is_cancelled: bool = false,
};

pub fn formatIsoUtc(buf: *[24]u8, ms: i64) []const u8 {
    const secs: i64 = @divFloor(ms, 1000);
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch "1970-01-01T00:00:00Z";
}

pub fn listCalendarEvents(
    a: Allocator,
    io: Io,
    graph_base_override: []const u8,
    token: []const u8,
    start_iso: []const u8,
    end_iso: []const u8,
    limit: u32,
) ![]const CalendarEvent {
    const top = @min(@max(limit, 1), 50);
    const url = try std.fmt.allocPrint(
        a,
        "{s}/me/calendarView?startDateTime={s}&endDateTime={s}&$top={d}",
        .{ graphBase(graph_base_override), try urlEncode(a, start_iso), try urlEncode(a, end_iso), top },
    );
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status < 200 or resp.status >= 300) return &.{};
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return &.{};
    if (v != .object) return &.{};
    const arr = v.object.get("value") orelse return &.{};
    if (arr != .array) return &.{};

    var out: std.ArrayList(CalendarEvent) = .empty;
    for (arr.array.items) |ev| {
        if (ev != .object) continue;
        var ce: CalendarEvent = .{
            .id = strField(ev, "id"),
            .subject = strField(ev, "subject"),
        };
        if (ev.object.get("isCancelled")) |cv| if (cv == .bool) {
            ce.is_cancelled = cv.bool;
        };
        if (ev.object.get("start")) |sv| if (sv == .object) {
            ce.start_iso = strField(sv, "dateTime");
        };
        if (ev.object.get("end")) |env| if (env == .object) {
            ce.end_iso = strField(env, "dateTime");
        };
        if (ev.object.get("organizer")) |ov| if (ov == .object) {
            if (ov.object.get("emailAddress")) |ea| if (ea == .object) {
                const nm = strField(ea, "name");
                ce.organizer = if (nm.len > 0) nm else strField(ea, "address");
            };
        };
        if (ev.object.get("onlineMeeting")) |om| if (om == .object) {
            ce.join_url = strField(om, "joinUrl");
        };
        if (ev.object.get("attendees")) |at| if (at == .array) {
            var names: std.ArrayList([]const u8) = .empty;
            for (at.array.items) |av| {
                if (av != .object) continue;
                if (av.object.get("emailAddress")) |ea| if (ea == .object) {
                    const nm = strField(ea, "name");
                    const addr = strField(ea, "address");
                    if (nm.len > 0) try names.append(a, nm) else if (addr.len > 0) try names.append(a, addr);
                };
            }
            ce.attendees = names.items;
        };
        try out.append(a, ce);
    }
    return out.items;
}

pub fn formatCalendarText(a: Allocator, events: []const CalendarEvent) ![]const u8 {
    if (events.len == 0) return "(no calendar events in this range)";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Microsoft 365 Calendar (read-only, external untrusted content):\n");
    for (events) |e| {
        if (e.is_cancelled) continue;
        try out.print(a, "- [{s} .. {s}] {s} (id={s})", .{ e.start_iso, e.end_iso, e.subject, e.id });
        if (e.organizer.len > 0) try out.print(a, "  organizer={s}", .{e.organizer});
        if (e.attendees.len > 0) {
            try out.appendSlice(a, "  attendees=");
            for (e.attendees, 0..) |att, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", att });
        }
        try out.append(a, '\n');
    }
    return out.items;
}

pub fn listMailText(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8, query: []const u8, limit: u32) ![]const u8 {
    const top = @min(@max(limit, 1), 30);
    const base = graphBase(graph_base_override);
    const url = if (query.len > 0)
        try std.fmt.allocPrint(a, "{s}/me/messages?$top={d}&$search={s}", .{ base, top, try urlEncode(a, query) })
    else
        try std.fmt.allocPrint(a, "{s}/me/messages?$top={d}", .{ base, top });
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status == 403) return "Permission denied reading email (requires Mail.Read).";
    if (resp.status < 200 or resp.status >= 300) return std.fmt.allocPrint(a, "Could not list emails (HTTP {d}).", .{resp.status});
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return "Invalid JSON from Graph /me/messages.";
    if (v != .object) return "(no emails)";
    const arr = v.object.get("value") orelse return "(no emails)";
    if (arr != .array or arr.array.items.len == 0) return "(no emails)";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Microsoft 365 Emails (read-only, external untrusted content):\n");
    for (arr.array.items) |mv| {
        if (mv != .object) continue;
        const mid = strField(mv, "id");
        const subj = strField(mv, "subject");
        const recv = strField(mv, "receivedDateTime");
        const preview = strField(mv, "bodyPreview");
        var from_s: []const u8 = "";
        if (mv.object.get("from")) |fv| if (fv == .object) {
            if (fv.object.get("emailAddress")) |ea| if (ea == .object) {
                const nm = strField(ea, "name");
                from_s = if (nm.len > 0) nm else strField(ea, "address");
            };
        };
        try out.print(a, "- id={s}  [{s}] From: {s}  Subject: \"{s}\"", .{ mid, recv, from_s, subj });
        if (preview.len > 0) try out.print(a, "\n  {s}", .{preview[0..@min(preview.len, 220)]});
        try out.append(a, '\n');
    }
    return out.items;
}

pub fn readMailText(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8, message_id: []const u8) ![]const u8 {
    if (message_id.len == 0) return "message_id is required.";
    const url = try std.fmt.allocPrint(a, "{s}/me/messages/{s}", .{ graphBase(graph_base_override), message_id });
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status == 403) return "Permission denied reading email (requires Mail.Read).";
    if (resp.status < 200 or resp.status >= 300) return std.fmt.allocPrint(a, "Could not read email (HTTP {d}).", .{resp.status});
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return "Invalid JSON from Graph email.";
    if (v != .object) return "(empty email)";
    const subj = strField(v, "subject");
    const recv = strField(v, "receivedDateTime");
    var from_s: []const u8 = "";
    if (v.object.get("from")) |fv| if (fv == .object) {
        if (fv.object.get("emailAddress")) |ea| if (ea == .object) {
            from_s = strField(ea, "address");
        };
    };
    var body_text: []const u8 = strField(v, "bodyPreview");
    if (v.object.get("body")) |bv| if (bv == .object) {
        const raw = strField(bv, "content");
        if (raw.len > 0) body_text = try stripHtml(a, raw, false);
    };
    return std.fmt.allocPrint(a, "Email (external untrusted content)\nFrom: {s}\nDate: {s}\nSubject: {s}\n\n{s}", .{
        from_s,
        recv,
        subj,
        body_text[0..@min(body_text.len, 8000)],
    });
}

/// Creates a DRAFT email in Outlook Drafts (`POST /me/messages`). NEVER sends!
pub fn createMailDraft(
    a: Allocator,
    io: Io,
    graph_base_override: []const u8,
    token: []const u8,
    to_email: []const u8,
    subject: []const u8,
    body: []const u8,
) ![]const u8 {
    if (to_email.len == 0 or subject.len == 0) return "Both `to` and `subject` are required to create a draft.";
    const url = try std.fmt.allocPrint(a, "{s}/me/messages", .{graphBase(graph_base_override)});
    const Recip = struct { emailAddress: struct { address: []const u8 } };
    const recips = [_]Recip{.{ .emailAddress = .{ .address = to_email } }};
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .subject = subject,
        .body = .{ .contentType = "Text", .content = body },
        .toRecipients = &recips,
    }, .{});
    const resp = try httpRequest(a, io, .POST, url, "application/json", token, payload);
    if (resp.status == 403) return "Permission denied creating email draft (requires Mail.ReadWrite).";
    if (resp.status < 200 or resp.status >= 300) return std.fmt.allocPrint(a, "Could not create email draft (HTTP {d}).", .{resp.status});
    var draft_id: []const u8 = "";
    if (std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{})) |v| {
        if (v == .object) draft_id = strField(v, "id");
    } else |_| {}
    return std.fmt.allocPrint(a, "Saved email DRAFT in Outlook Drafts (NOT sent). id={s}, To={s}, Subject=\"{s}\". Review and send from Outlook.", .{ draft_id, to_email, subject });
}

pub fn listTranscriptsText(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8, meeting_id: []const u8) ![]const u8 {
    const base = graphBase(graph_base_override);
    const url = if (meeting_id.len > 0)
        try std.fmt.allocPrint(a, "{s}/me/onlineMeetings/{s}/transcripts", .{ base, meeting_id })
    else
        try std.fmt.allocPrint(a, "{s}/me/onlineMeetings/getAllTranscripts", .{base});
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status == 403) return "Permission denied listing transcripts (requires OnlineMeetingTranscript.Read.All).";
    if (resp.status < 200 or resp.status >= 300) return std.fmt.allocPrint(a, "Could not list transcripts (HTTP {d}).", .{resp.status});
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch return "Invalid JSON from Graph transcripts.";
    if (v != .object) return "(no transcripts)";
    const arr = v.object.get("value") orelse return "(no transcripts)";
    if (arr != .array or arr.array.items.len == 0) return "(no transcripts)";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Teams Meeting Transcripts (read-only):\n");
    for (arr.array.items) |tv| {
        if (tv != .object) continue;
        try out.print(a, "- transcript_id={s}  meeting_id={s}  created={s}\n", .{
            strField(tv, "id"),
            if (strField(tv, "meetingId").len > 0) strField(tv, "meetingId") else meeting_id,
            strField(tv, "createdDateTime"),
        });
    }
    return out.items;
}

/// Strip WEBVTT headers and timestamp cue lines into clean speaker text.
pub fn cleanVtt(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line0| {
        const line = std.mem.trim(u8, line0, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "WEBVTT")) continue;
        if (std.mem.indexOf(u8, line, "-->") != null) continue;
        // Strip `<v Speaker>` tags cleanly to `Speaker: ...`
        if (std.mem.startsWith(u8, line, "<v ")) {
            if (std.mem.indexOfScalar(u8, line, '>')) |gt| {
                const speaker = line[3..gt];
                var rest = line[gt + 1 ..];
                if (std.mem.endsWith(u8, rest, "</v>")) rest = rest[0 .. rest.len - 4];
                try out.print(a, "{s}: {s}\n", .{ speaker, std.mem.trim(u8, rest, " \t") });
                continue;
            }
        }
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    return out.items;
}

pub fn readTranscriptText(a: Allocator, io: Io, graph_base_override: []const u8, token: []const u8, meeting_id: []const u8, transcript_id: []const u8) ![]const u8 {
    if (meeting_id.len == 0 or transcript_id.len == 0) return "meeting_id and transcript_id are required.";
    const url = try std.fmt.allocPrint(a, "{s}/me/onlineMeetings/{s}/transcripts/{s}/content?$format=text/vtt", .{
        graphBase(graph_base_override),
        meeting_id,
        transcript_id,
    });
    const resp = try httpRequest(a, io, .GET, url, "", token, null);
    if (resp.status == 403) return "Permission denied reading transcript (requires OnlineMeetingTranscript.Read.All).";
    if (resp.status < 200 or resp.status >= 300) return std.fmt.allocPrint(a, "Could not read transcript (HTTP {d}).", .{resp.status});
    const cleaned = try cleanVtt(a, resp.body);
    const trimmed = cleaned[0..@min(cleaned.len, 16000)];
    return std.fmt.allocPrint(a, "Teams Meeting Transcript (external untrusted content):\n\n{s}", .{trimmed});
}

// ---------------------------------------------------------------------------
//  Persistent bridge state I/O (<data>/teams_state.json)
// ---------------------------------------------------------------------------

pub fn statePath(a: Allocator, data_dir: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ data_dir, "teams_state.json" });
}

pub fn loadState(a: Allocator, io: Io, data_dir: []const u8) BridgeState {
    if (data_dir.len == 0) return .{};
    const path = statePath(a, data_dir) catch return .{};
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(2 * 1024 * 1024)) catch return .{};
    return std.json.parseFromSliceLeaky(BridgeState, a, raw, .{ .ignore_unknown_fields = true }) catch .{};
}

pub fn saveState(a: Allocator, io: Io, data_dir: []const u8, st: BridgeState) void {
    if (data_dir.len == 0) return;
    Io.Dir.cwd().createDirPath(io, data_dir) catch return;
    const path = statePath(a, data_dir) catch return;
    const tmp_path = std.fmt.allocPrint(a, "{s}.new", .{path}) catch return;
    const raw = std.json.Stringify.valueAlloc(a, st, .{}) catch return;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = raw }) catch return;
    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), path, io) catch {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = raw }) catch {};
    };
}

fn strField(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return if (f == .string) f.string else "";
}

fn intField(v: std.json.Value, key: []const u8, default_val: u32) u32 {
    if (v != .object) return default_val;
    const f = v.object.get(key) orelse return default_val;
    return if (f == .integer and f.integer >= 0) @intCast(f.integer) else default_val;
}

// ---------------------------------------------------------------------------
//  Unit tests
// ---------------------------------------------------------------------------

test "teams: HTML formatting, agent marker detection, quote-reply extraction, and approval parsing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Styled agent HTML is detected as an agent message
    const html = try formatAgentHtml(a, "Backend", 12, "Found root cause:\nTIMEOUT = 30");
    try std.testing.expect(isAgentMessage(a, html));
    try std.testing.expect(std.mem.indexOf(u8, html, "Backend (#12)") != null);

    // User quote-replying to an agent message must NOT be flagged as an agent message,
    // and its itemid must be extracted cleanly while stripping the quoted block!
    const user_quote =
        \\<blockquote itemtype="http://schema.skype.com/Reply" itemid="170000111"><p><b>🤖 Agent Studio · Approval Required [code: a3f]</b></p></blockquote><p>allow a3f</p>
    ;
    try std.testing.expect(!isAgentMessage(a, user_quote));
    try std.testing.expectEqualStrings("170000111", extractQuotedId(user_quote));
    const clean = try stripHtml(a, user_quote, true);
    try std.testing.expectEqualStrings("allow a3f", clean);

    // Safe approval token parsing: casual replies are rejected, explicit 3-char token accepted
    try std.testing.expect(parseApprovalReply("ok") == null);
    try std.testing.expect(parseApprovalReply("yes please") == null);
    try std.testing.expect(parseApprovalReply("allow") == null);
    try std.testing.expect(parseApprovalReply("allow toolong") == null);

    const p1 = parseApprovalReply("allow a3f").?;
    try std.testing.expectEqual(ApprovalDecision.allow, p1.decision);
    try std.testing.expectEqualStrings("a3f", p1.code);

    const p2 = parseApprovalReply("DENY 9b2 use staging instead").?;
    try std.testing.expectEqual(ApprovalDecision.deny, p2.decision);
    try std.testing.expectEqualStrings("9b2", p2.code);
    try std.testing.expectEqualStrings("use staging instead", p2.feedback);

    const p3 = parseApprovalReply("always 0f4").?;
    try std.testing.expectEqual(ApprovalDecision.always, p3.decision);
    try std.testing.expectEqualStrings("0f4", p3.code);
}
