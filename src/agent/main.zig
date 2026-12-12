//! Agent Studio: a GUI for an LLM agent, built on Raven.
//!
//! The UI is a client of an agent server (protocol.zig): it sends commands
//! (a prompt, Stop, an approval, answers...) and folds the events the
//! server sends into a mirror of the server's state (`mirror`), with the
//! same function as the server. Then it redraws what the event changed.
//! It never changes a chat by itself: even the user's own prompt shows up
//! when the server sends it back.
//!
//! The server: agent_server (src/server/main.zig) over a WebSocket, at
//! AGENT_SERVER (default ws://127.0.0.1:8787, token in AGENT_TOKEN), or
//! AGENT_SERVER=inproc for the mock inside this process; see link.zig.
//! When the connection drops, the UI keeps what it has and reconnects; on
//! `hello` it asks for the events it missed (or all of them if the server's
//! log is not the one it knew).
//!
//! - sidebar: workspaces, each with its chats
//! - conversation: user prompts, thinking, tool calls (with approval),
//!   questions of the agent, Markdown answers; under each LLM call its time,
//!   tokens and cost; after each prompt a summary
//! - prompt navigator on the right edge of the conversation (Alt+Up/Down)
//! - status bar: context used, current turn, current prompt, whole chat
//! - right panel: token usage, MCP servers, permissions
//!
//! AGENT_DEMO=1|ask|ask2|perm|perm2|perm3|mcp|idle|clicks|files|tasks: a scripted
//! start (for screenshots).

const std = @import("std");
const heap = @import("heap");
const r = @import("raven");
const md_langs = @import("md_langs");
const protocol = @import("protocol");
const link_mod = @import("link.zig");
const Link = link_mod.Link;
const logfile = @import("logfile.zig");
const audio = @import("audio.zig");
const drafts_mod = @import("drafts.zig");
const prefs = @import("prefs.zig");
const hotkey = @import("hotkey.zig");
const images = @import("images.zig");
const files = @import("files.zig");
const md_links = @import("md_links.zig");
const fts = @import("fts");

/// std.log also goes to a file (a GUI app has no console): see logfile.zig.
pub const std_options: std.Options = .{ .logFn = logfile.log };

const types = protocol.types;
const Message = types.Message;
const Chat = protocol.Chat;
const Tool = types.Tool;
const tok = types.tok;
const money = types.money;
const secs = types.secs;

const ui_xml = @embedFile("ui.xml");
const widgets_xml = @embedFile("widgets.xml");

/// For what the app keeps (the mirror, ids, settings): never freed.
var gpa: std.mem.Allocator = undefined;
/// For the file work done here (the Files panel's uploads).
var io_global: std.Io = undefined;
/// For the texts made to hand to Raven (labels, XML, toasts...), which copies
/// them: emptied at each tick of onPoll, so a long session does not keep them.
var tmp_arena: std.heap.ArenaAllocator = .init(heap.page);
const tmp = tmp_arena.allocator();
var link: Link = undefined;
/// The server's state, as the events tell it.
var mirror: protocol.State = undefined;
/// The chat on screen.
var cur: ?*Chat = null;
/// The log the mirror comes from (hello.log_id); "" before the first hello.
var known_log: []const u8 = "";
/// The chat to show again once the events are back (after a resync).
var want_chat: ?u32 = null;
var conn_status: link_mod.Status = .connecting;
/// When the link went offline (the clocks stop there).
var offline_at: f64 = 0;

// ---------------------------------------------------------------------------
//  Widgets
// ---------------------------------------------------------------------------

var window: r.Rid = r.R_INVALID_ID;
var w_sidebar: r.Rid = undefined;
var w_list: r.Rid = undefined;
var w_scroll: r.Rid = undefined;
var w_title: r.Rid = undefined;
var w_subtitle: r.Rid = undefined;
var w_status: r.Rid = undefined;
var w_status_pill: r.Rid = undefined;
var w_prompt: r.Rid = undefined;
var w_hint: r.Rid = undefined;
var w_hint_box: r.Rid = undefined;
var w_send: r.Rid = undefined;
var w_stop: r.Rid = undefined;
var w_model: r.Rid = undefined;
var w_thinking: r.Rid = undefined;
var w_perm_mode: r.Rid = undefined;
var w_nav: r.Rid = undefined;
var w_btn_mcp: r.Rid = undefined;
var w_panel: r.Rid = undefined;
var w_panel_sep: r.Rid = undefined;
var w_panel_pages: r.Rid = undefined;
var w_panel_title: r.Rid = undefined;

/// Prompt the navigator shows as current.
var nav_cur: usize = 0;
var panel_page: c_int = 0;

// ---------------------------------------------------------------------------
//  Small helpers
// ---------------------------------------------------------------------------

/// A copy with a 0 at the end, in `tmp` (until the next tick: for Raven's calls).
fn z(s: []const u8) [:0]const u8 {
    return tmp.dupeSentinel(u8, s, 0) catch @panic("out of memory");
}

/// Formatted, in `tmp` (until the next tick: for Raven's calls).
fn fmtZ(comptime f: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.allocPrintSentinel(tmp, f, args, 0) catch @panic("out of memory");
}

/// Text for an XML attribute value (in `tmp`).
fn esc(s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        const rep: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&apos;",
            '{' => "{{",
            '}' => "}}",
            '\n', '\r', '\t' => " ",
            else => &.{c},
        };
        out.appendSlice(tmp, rep) catch @panic("out of memory");
    }
    return out.items;
}

fn build(xml: [:0]const u8) r.Rid {
    const w = r.Rwidget_create_from_xml(xml.ptr, xml.len);
    if (w != r.R_INVALID_ID) hookMarkdownLinks(w);
    return w;
}

/// Every Markdown label of `w` (itself included) follows its links with
/// onMarkdownLink: Raven alone opens only web and mail addresses.
fn hookMarkdownLinks(w: r.Rid) void {
    if (r.Rwidget_get_type(w) == r.R_WIDGET_LABEL and r.Rlabel_get_markdown(w) != 0)
        r.Rlabel_set_link_callback(w, onMarkdownLink, null);
    var i: c_int = 0;
    while (i < r.Rwidget_get_child_count(w)) : (i += 1) hookMarkdownLinks(r.Rwidget_get_child(w, i));
}

fn find(name: [*:0]const u8) r.Rid {
    return r.Rwidget_find(window, name);
}

fn setLabel(scope: r.Rid, name: [*:0]const u8, text: []const u8) void {
    const w = r.Rwidget_find(scope, name);
    if (w != r.R_INVALID_ID) r.Rlabel_set_text(w, z(text));
}

fn firstLine(s: []const u8, max: usize) []const u8 {
    const nl = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    var end = @min(nl, max);
    while (end < s.len and end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// The server's models (from its hello; the built-in table until then).
var models: []const types.Model = &types.builtin_models;

fn modelIndex(name: []const u8) ?u8 {
    for (models, 0..) |m, i| if (!m.hidden and std.mem.eql(u8, m.name, name)) return @intCast(i);
    return null;
}

/// The model of each line of the picker (hidden ones are left out).
var picker_models: std.ArrayList(u8) = .empty;

/// The server's models.json errors, once told (a toast).
var model_errors_shown: []const u8 = "";

/// The model picker, with `keep` selected if the list has it.
fn fillModels(keep: []const u8) void {
    r.Rcombo_box_clear_items(w_model);
    picker_models.clearRetainingCapacity();
    for (models, 0..) |m, i| {
        if (m.hidden) continue;
        _ = r.Rcombo_box_add_item(w_model, z(m.name));
        picker_models.append(gpa, @intCast(i)) catch {};
    }
    selectModel(modelIndex(keep) orelse modelIndex("claude-opus-5-5") orelse 0);
}

/// Shows the model of this index in the picker (if it is there).
fn selectModel(index: u8) void {
    for (picker_models.items, 0..) |m, pos| if (m == index) {
        r.Rcombo_box_set_selected(w_model, @intCast(pos));
        return;
    };
}

fn selectedModel() u8 {
    const i = r.Rcombo_box_get_selected(w_model);
    return if (i >= 0 and i < picker_models.items.len) picker_models.items[@intCast(i)] else 0;
}

fn selectedThinking() types.Thinking {
    const i = r.Rcombo_box_get_selected(w_thinking);
    return if (i >= 0 and i <= @intFromEnum(types.Thinking.max)) @enumFromInt(@as(u8, @intCast(i))) else .medium;
}

/// A short message over the window (the toast of ui.xml).
fn toast(kind: r.RToastKind, text: []const u8) void {
    // the toast stacks (ui.xml: Queue="Stack"): each message keeps its own kind
    toastFor(kind, text, if (kind == r.R_TOAST_ERROR) 6.0 else 3.5);
}

fn toastFor(kind: r.RToastKind, text: []const u8, seconds: f32) void {
    // (in the log too: what a user was told, for later)
    std.log.info("toast: {s}", .{text});
    const t = find("toast");
    if (t == r.R_INVALID_ID) return;
    r.Rtoast_show_kind(t, z(text), kind, seconds);
}

fn later(cb: r.RTimerCallback) void {
    _ = r.Rtimer_create(0.0, r.R_FALSE, cb, null);
}

fn visible(chat_id: u32) bool {
    return if (cur) |c| c.id == chat_id else false;
}

fn parseIndex(s: []const u8) ?usize {
    return std.fmt.parseInt(usize, s, 10) catch null;
}

// ---------------------------------------------------------------------------
//  Local time (the server sends Unix times)
// ---------------------------------------------------------------------------

const Clock = struct {
    h: u16 = 0,
    m: u16 = 0,
    s: u16 = 0,

    pub fn format(c: Clock, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ c.h, c.m, c.s });
    }
};

const FILETIME = extern struct { lo: u32, hi: u32 };
const SYSTEMTIME = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    ms: u16,
};
extern "kernel32" fn FileTimeToLocalFileTime(utc: *const FILETIME, local: *FILETIME) callconv(.winapi) i32;
extern "kernel32" fn FileTimeToSystemTime(ft: *const FILETIME, st: *SYSTEMTIME) callconv(.winapi) i32;

/// Unix ms -> local time of day.
fn localClock(ms: i64) Clock {
    if (ms <= 0) return .{};
    const ft: u64 = @intCast((ms + 11_644_473_600_000) * 10_000);
    const utc: FILETIME = .{ .lo = @truncate(ft), .hi = @truncate(ft >> 32) };
    var local: FILETIME = undefined;
    var t: SYSTEMTIME = undefined;
    if (FileTimeToLocalFileTime(&utc, &local) == 0 or FileTimeToSystemTime(&local, &t) == 0) return .{};
    return .{ .h = t.hour, .m = t.minute, .s = t.second };
}

// ---------------------------------------------------------------------------
//  Conversation view
// ---------------------------------------------------------------------------

fn toolTitle(t: Tool) [:0]const u8 {
    const icon = switch (t.status) {
        .running => "...",
        .ok => "OK",
        .failed => "ERR",
    };
    const server = if (mirror.serverOf(t.name)) |i| mirror.mcp[i].name else "builtin";
    const summary = blk: {
        const first = firstLine(t.input, 60);
        const n = diffCounts(t.diff);
        break :blk if (n.added + n.removed > 0) fmtZ("{s}   +{d} -{d}", .{ first, n.added, n.removed }) else first;
    };
    // how it got the right to run
    const how: []const u8 = switch (t.approval) {
        // a real model's call is shown before its input is complete: no decision yet
        .auto => if (t.status == .running and t.input.len == 0 and t.args.len == 0)
            "being written"
        else if (mirror.riskOf(t.name) == .read) "auto: read only" else "auto-approved",
        .rule => if (t.rule) |rl| fmtZ("allowed by {f}", .{rl}) else "allowed by rule",
        .pending => "needs approval",
        .approved => fmtZ("approved by you after {f}", .{secs(t.wait_seconds)}),
        .denied => "denied by you",
    };
    if (t.approval == .pending) return fmtZ("[?]   {s}    {s}        {s} · {s}", .{ t.name, summary, server, how });
    if (t.status == .failed and std.mem.startsWith(u8, t.output, "Refused: plan mode"))
        return fmtZ("[--]   {s}    {s}        {s} · refused: plan mode", .{ t.name, summary, server });
    if (t.status == .running)
        return fmtZ("[{s}]   {s}    {s}        {s} · {s}", .{ icon, t.name, summary, server, how });
    return fmtZ("[{s}]   {s}    {s}        {f} · {s} · {s}", .{ icon, t.name, summary, secs(t.seconds), server, how });
}

const DiffCounts = struct { added: usize = 0, removed: usize = 0 };

/// How many lines a change adds and removes, from its diff (types.Tool.diff).
fn diffCounts(diff: []const u8) DiffCounts {
    var n: DiffCounts = .{};
    var it = std.mem.splitScalar(u8, diff, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '+') n.added += 1;
        if (line[0] == '-') n.removed += 1;
    }
    return n;
}

/// Whether a diff shows lines (or only says something, as what would fail).
fn diffHasLines(diff: []const u8) bool {
    return diff.len > 0 and diff[0] != '!';
}

/// The lines of a diff, as rows in `name`.
fn fillDiff(row: r.Rid, name: [*:0]const u8, diff: []const u8) void {
    const box = r.Rwidget_find(row, name);
    if (box == r.R_INVALID_ID) return;
    r.Rwidget_clear_children(box);
    r.Rwidget_set_visibility(box, if (diff.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
    var it = std.mem.splitScalar(u8, diff, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const rest = line[1..];
        const tab = std.mem.indexOfScalar(u8, rest, '\t');
        const num = if (tab) |i| rest[0..i] else "";
        const text = if (tab) |i| rest[i + 1 ..] else rest;
        const style: struct { bg: []const u8, fg: []const u8, sign: []const u8 } = switch (line[0]) {
            '-' => .{ .bg = "#3A1F24", .fg = "#F2B8BE", .sign = "- " },
            '+' => .{ .bg = "#1B3325", .fg = "#A6E6B6", .sign = "+ " },
            '~' => .{ .bg = "#00000000", .fg = "#6E7280", .sign = "..." },
            '!' => .{ .bg = "#00000000", .fg = "#F5B83D", .sign = "" },
            else => .{ .bg = "#00000000", .fg = "#B8BCC8", .sign = "  " },
        };
        const code = fmtZ("{s}{s}", .{ style.sign, text });
        _ = r.Rwidget_add_child(box, build(fmtZ("<DiffLine Bg=\"{s}\" Fg=\"{s}\" Num=\"{s}\" Code=\"{s}\"/>", .{ style.bg, style.fg, num, esc(code) })));
    }
}

fn setShown(row: r.Rid, name: [*:0]const u8, shown: bool) void {
    const w = r.Rwidget_find(row, name);
    if (w != r.R_INVALID_ID) r.Rwidget_set_visibility(w, if (shown) r.R_VISIBLE else r.R_COLLAPSED);
}

fn isPlanCall(t: Tool) bool {
    return std.mem.eql(u8, t.name, "exit_plan_mode");
}

fn isMoveCall(t: Tool) bool {
    return std.mem.eql(u8, t.name, "propose_move");
}

/// Plan mode and the task list of the chat on screen.
fn updatePlanBar() void {
    const c = cur;
    const btn = find("btn.plan");
    const on = if (c) |x| x.plan_mode else false;
    r.Rbutton_set_text(btn, if (on) "Plan mode: on" else "Plan");
    _ = r.Rwidget_set_attribute(btn, "Color.Text", if (on) "#F5B83D" else "#D7DAE3");
    const box = find("todo.box");
    const todos: []const types.Todo = if (c) |x| x.todos else &.{};
    var done: usize = 0;
    var current: []const u8 = "";
    for (todos) |t| {
        if (t.status == .completed) done += 1;
        if (t.status == .in_progress and current.len == 0) current = t.content;
    }
    // (a list all done has nothing more to say: its calls stay in the chat)
    if (done == todos.len) {
        r.Rwidget_set_visibility(box, r.R_COLLAPSED);
        return;
    }
    r.Rwidget_set_visibility(box, r.R_VISIBLE);
    r.Rexpander_set_title(find("todo.exp"), if (current.len > 0)
        fmtZ("Tasks  {d}/{d}   ·   {s}", .{ done, todos.len, current })
    else
        fmtZ("Tasks  {d}/{d}", .{ done, todos.len }));
    const list = find("todo.list");
    r.Rwidget_clear_children(list);
    for (todos) |t| {
        const style: struct { mark: []const u8, color: []const u8 } = switch (t.status) {
            .completed => .{ .mark = "[x]", .color = "#6E7280" },
            .in_progress => .{ .mark = "[>]", .color = "#F5B83D" },
            .pending => .{ .mark = "[ ]", .color = "#B8BCC8" },
        };
        _ = r.Rwidget_add_child(list, build(fmtZ("<Label Text=\"{s} {s}\" TextSize=\"12\" Color=\"{s}\" Wrap=\"true\"/>", .{ style.mark, esc(t.content), style.color })));
    }
}

/// The input and output of a tool call (filled only while it is open: they
/// can be long, and most calls are never opened).
fn fillToolBody(row: r.Rid, t: Tool) void {
    // a change: what it does, rather than what it was asked
    const lines = diffHasLines(t.diff);
    setLabel(row, "incap", if (lines) "CHANGES" else "INPUT");
    fillDiff(row, "diff", t.diff);
    setShown(row, "input", !lines);
    // (a plan or move proposal is Markdown to read, not code)
    setLabel(row, "input", if (isPlanCall(t) or isMoveCall(t)) z(t.input) else fmtZ("```{s}\n{s}\n```", .{ t.lang, t.input }));
    const out: []const u8 = switch (t.status) {
        .running => if (t.approval == .pending) "*waiting for your approval*" else if (t.note.len > 0) fmtZ("*{s}*", .{t.note}) else "*running...*",
        else => if (t.feedback.len > 0)
            fmtZ("```\n{s}\n```\n\n**You told the agent:** {s}", .{ t.output, t.feedback })
        else
            fmtZ("```\n{s}\n```", .{t.output}),
    };
    setLabel(row, "output", out);
}

fn fillTool(row: r.Rid, t: Tool, index: usize) void {
    const exp = r.Rwidget_find(row, "exp");
    if (exp != r.R_INVALID_ID) r.Rexpander_set_title(exp, toolTitle(t));
    if (vl.tool_open.contains(index)) fillToolBody(row, t);
    // the images it returned: shown, not only named in its output
    fillImages(row, index, t.images);
    // pop out diff into a full side-by-side DiffView tab
    setShown(row, "diffrow", diffHasLines(t.diff));
    // a long output, saved whole on the server: a way to all of it
    const saved = savedOutputId(t.output);
    setShown(row, "fullrow", saved != null);
    if (saved != null) setLabel(row, "fullnote", "Only its start and end are shown here.");
    // what its script reached through MCP
    setShown(row, "mcpcalls", t.mcp_calls.len > 0);
    if (t.mcp_calls.len > 0) {
        var line: std.ArrayList(u8) = .empty;
        line.appendSlice(tmp, "MCP from the script:") catch {};
        for (t.mcp_calls, 0..) |m, k| {
            line.print(tmp, "{s} {s} \u{00D7}{d}", .{ if (k > 0) "," else "", m.name, m.n }) catch {};
            if (m.failed > 0) line.print(tmp, " ({d} failed or refused)", .{m.failed}) catch {};
        }
        setLabel(row, "mcpcalls", line.items);
    }
    // a subagent's call: a way to its chat (and what it waits for)
    const linkrow = r.Rwidget_find(row, "linkrow");
    if (linkrow != r.R_INVALID_ID) r.Rwidget_set_visibility(linkrow, if (t.link != 0) r.R_VISIBLE else r.R_COLLAPSED);
    if (t.link != 0) setLabel(row, "note", if (t.status == .running and t.note.len > 0) t.note else "");
    fillMemoryCard(row, t);

    // the approval part: only while the user has to decide
    const pending = t.approval == .pending;
    const approve = r.Rwidget_find(row, "approve");
    if (approve != r.R_INVALID_ID) r.Rwidget_set_visibility(approve, if (pending) r.R_VISIBLE else r.R_COLLAPSED);
    const card = r.Rwidget_find(row, "card");
    if (card != r.R_INVALID_ID) {
        _ = r.Rwidget_set_attribute(card, "BorderColor", if (pending) "#F5B83D" else if (t.approval == .denied) "#5A3036" else "#2F323C");
        _ = r.Rwidget_set_attribute(card, "Background", if (pending) "#221F1A" else "#1C1E24");
    }
    if (!pending) return;
    const risk = mirror.riskOf(t.name);
    setLabel(row, "risk", risk.label());
    const risk_w = r.Rwidget_find(row, "risk");
    if (risk_w != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(risk_w, "Color", z(risk.color()));
    const chip = r.Rwidget_find(row, "risk.chip");
    if (chip != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(chip, "Background", z(risk.background()));
    const verb: []const u8 = switch (risk) {
        .exec => "run this command",
        .write => "make this change",
        .network => "use the network",
        .external => "use this MCP tool",
        .read => "use this tool",
    };
    setLabel(row, "ask", fmtZ("The agent wants to {s} with {s}:", .{ verb, t.name }));
    setLabel(row, "preview", if (isPlanCall(t) or isMoveCall(t)) z(t.input) else fmtZ("```{s}\n{s}\n```", .{ t.lang, t.input }));
    fillDiff(row, "previewdiff", t.diff);
    setShown(row, "preview", !diffHasLines(t.diff));
    // Entrance workspace routing: Move & Continue or Stay in Entrance
    if (isMoveCall(t)) {
        setLabel(row, "risk", "entrance");
        setLabel(row, "ask", if (t.note.len > 0) t.note else "Entrance suggests moving this chat to another workspace and continuing there:");
        const allow = r.Rwidget_find(row, "allow");
        if (allow != r.R_INVALID_ID) r.Rbutton_set_text(allow, "Move & Continue");
        const deny = r.Rwidget_find(row, "deny");
        if (deny != r.R_INVALID_ID) {
            r.Rbutton_set_text(deny, "Stay in Entrance");
            _ = r.Rwidget_set_attribute(deny, "Width", "130");
        }
        setShown(row, "always", false);
        const feedback = r.Rwidget_find(row, "feedback");
        if (feedback != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(feedback, "Placeholder", "Stay here, or name another workspace... (optional)");
        return;
    }
    // a plan: approved, or planned again (a rule for plans would mean nothing)
    if (isPlanCall(t)) {
        setLabel(row, "risk", "plan");
        setLabel(row, "ask", "The agent's plan. It stays in plan mode until you approve it:");
        const allow = r.Rwidget_find(row, "allow");
        if (allow != r.R_INVALID_ID) r.Rbutton_set_text(allow, "Approve plan");
        const deny = r.Rwidget_find(row, "deny");
        if (deny != r.R_INVALID_ID) {
            r.Rbutton_set_text(deny, "Keep planning");
            _ = r.Rwidget_set_attribute(deny, "Width", "120");
        }
        setShown(row, "always", false);
        const feedback = r.Rwidget_find(row, "feedback");
        if (feedback != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(feedback, "Placeholder", "What should change in the plan? (optional, with Keep planning)");
        return;
    }
    // a skill of the workspace's folder: trusted once, for this workspace
    if (std.mem.eql(u8, t.name, "skill")) {
        setLabel(row, "risk", "repository skill");
        setLabel(row, "ask", "The agent wants to load a skill from this workspace's folder. Its instructions come from whoever wrote that repository; Always allow trusts this workspace's skills.");
        setShown(row, "always", true);
        const always = r.Rwidget_find(row, "always");
        if (always != r.R_INVALID_ID) r.Rbutton_set_text(always, "Always allow this workspace's skills");
        return;
    }
    // a note: asked only after outside content, and never by a rule
    if (std.mem.eql(u8, t.name, "memory")) {
        setLabel(row, "risk", "memory");
        setLabel(row, "ask", if (t.note.len > 0) t.note else "The agent wants to change its notes:");
        setShown(row, "always", false);
        return;
    }
    setShown(row, "always", true);
    const always = r.Rwidget_find(row, "always");
    if (always != r.R_INVALID_ID) r.Rbutton_set_text(always, fmtZ("Always allow {f} here", .{types.Rule.forCall(t.name, t.input)}));
}

/// A cost, and whether part of it is not known (a model without a price).
fn costText(cost: f64, unknown: bool) [:0]const u8 {
    if (!unknown) return fmtZ("{f}", .{money(cost)});
    if (cost == 0) return "cost unknown";
    return fmtZ("{f} + unknown", .{money(cost)});
}

fn turnCostText(t: types.TurnInfo) [:0]const u8 {
    return switch (t.cost_kind) {
        .prices => fmtZ("{f}", .{money(t.cost)}),
        .reported => fmtZ("{f} (reported)", .{money(t.cost)}),
        .unknown => "cost unknown (no price)",
    };
}

fn turnText(t: types.TurnInfo) [:0]const u8 {
    const m = models[@min(t.model, models.len - 1)];
    const pct = @as(f64, @floatFromInt(t.context)) * 100.0 / @as(f64, @floatFromInt(m.context));
    const u = t.usage;
    const time = if (t.tool_seconds > 0)
        fmtZ("LLM {f} + tools {f}", .{ secs(t.llm_seconds), secs(t.tool_seconds) })
    else
        fmtZ("LLM {f}", .{secs(t.llm_seconds)});
    const out = if (t.thinking_tokens > 0)
        fmtZ("{f} (thinking {f})", .{ tok(u.output), tok(t.thinking_tokens) })
    else
        fmtZ("{f}", .{tok(u.output)});
    return fmtZ("Turn {d}  ·  {s}  ·  thinking {s}  ·  {f}  ·  {s}  ·  in {f} · cache read {f} · cache write {f} · out {s} · total {f}  ·  {s}  ·  context {d:.1}%", .{
        t.index,      m.name,            t.thinking.label(), localClock(t.created), time,
        tok(u.input), tok(u.cache_read), tok(u.cache_write), out,                   tok(u.total()),
        turnCostText(t), pct,
    });
}

fn summaryText(p: types.PromptInfo) [:0]const u8 {
    const waited = if (p.wait_seconds > 0) fmtZ(" ({f} waiting for you)", .{secs(p.wait_seconds)}) else "";
    const head = if (p.stopped) fmtZ("Stopped after {f}{s}", .{ secs(p.seconds), waited }) else fmtZ("Done in {f}{s}", .{ secs(p.seconds), waited });
    return fmtZ("{s}   ·   {d} LLM turns   ·   {d} tool calls   ·   {f} tokens (out {f})   ·   {s}", .{
        head, p.turns, p.tools, tok(p.usage.total()), tok(p.usage.output), costText(p.cost, p.cost_unknown),
    });
}

/// Header, body and text of a thinking block, from its message.
fn fillThinking(row: r.Rid, t: types.ThinkingMsg) void {
    // done with no text: only an opaque signature for the API (Gemini,
    // OpenAI without a summary), nothing to read
    const empty = t.done and std.mem.trim(u8, t.text, " \t\r\n").len == 0 and t.redacted.len == 0;
    r.Rwidget_set_visibility(row, if (empty) r.R_COLLAPSED else r.R_VISIBLE);
    if (empty) return;
    setLabel(row, "chev", if (t.expanded) "v" else ">");
    if (t.done) {
        setLabel(row, "title", fmtZ("Thought for {f}", .{secs(t.seconds)}));
        setLabel(row, "meta", fmtZ("{f} tokens  ·  {s} effort", .{ tok(t.tokens), t.effort.label() }));
    } else {
        // the dots move while it thinks
        const dots = [_][]const u8{ ".  ", ".. ", "..." };
        const phase: usize = @intFromFloat(@mod(t.seconds * 3.0, 3.0));
        setLabel(row, "title", fmtZ("Thinking{s}  {f}", .{ dots[phase], secs(t.seconds) }));
        setLabel(row, "meta", fmtZ("~{f} tokens  ·  {s} effort", .{ tok(t.tokens), t.effort.label() }));
    }
    const title = r.Rwidget_find(row, "title");
    if (title != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(title, "Color", if (t.done) "#B8BCC8" else "#C9BFFF");
    const bar = r.Rwidget_find(row, "bar");
    if (bar != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(bar, "Background", if (t.done) "#3A3E4A" else "#7C5CFF");
    const body = r.Rwidget_find(row, "body");
    if (body != r.R_INVALID_ID) r.Rwidget_set_visibility(body, if (t.expanded) r.R_VISIBLE else r.R_COLLAPSED);
    if (!t.expanded) return;
    setLabel(row, "text", t.text);
    const scroll = r.Rwidget_find(row, "scroll");
    if (scroll == r.R_INVALID_ID) return;
    if (t.done) {
        // read at leisure: the whole reasoning, no inner scrolling
        r.Rwidget_set_max_size(scroll, -1, -1);
    } else {
        r.Rwidget_set_max_size(scroll, -1, 200);
        r.Rscroll_box_scroll_to_end(scroll);
    }
}

fn makeRow(m: Message, index: usize) r.Rid {
    switch (m) {
        .user => |u| {
            // the server's words (a background task ended), not the user's
            if (u.auto) {
                const auto_row = build("<AutoMessage/>");
                setLabel(auto_row, "text", u.text);
                setLabel(auto_row, "time", fmtZ("{f}", .{localClock(u.created)}));
                return auto_row;
            }
            const row = build("<UserMessage/>");
            setLabel(row, "text", u.text);
            // images alone: no empty line under them
            if (u.text.len == 0) if (r.Rwidget_find(row, "text") != r.R_INVALID_ID) r.Rwidget_set_visibility(r.Rwidget_find(row, "text"), r.R_COLLAPSED);
            fillImages(row, index, u.images);
            setLabel(row, "time", if (u.queued) fmtZ("{f} · sent while the agent worked", .{localClock(u.created)}) else fmtZ("{f}", .{localClock(u.created)}));
            return row;
        },
        .agent => |text| {
            const row = build("<AgentMessage/>");
            setLabel(row, "text", text);
            return row;
        },
        .thinking => |t| {
            const row = build(fmtZ("<ThinkingBlock Action=\"think.toggle.{d}\"/>", .{index}));
            fillThinking(row, t);
            return row;
        },
        .tool => |t| {
            const row = build(fmtZ("<ToolCall Index=\"{d}\"/>", .{index}));
            fillTool(row, t, index);
            return row;
        },
        .notice => |text| {
            const row = build("<NoticeMessage/>");
            setLabel(row, "text", text);
            return row;
        },
        .turn => |t| {
            const row = build("<TurnFooter/>");
            setLabel(row, "text", turnText(t));
            return row;
        },
        .summary => |p| {
            const row = build(if (p.stopped) "<PromptSummary Stopped=\"true\"/>" else "<PromptSummary/>");
            setLabel(row, "text", summaryText(p));
            return row;
        },
        .ask => |a| return buildAskRow(a),
        .compacted => |k| {
            // folded: one line; open: the summary the model reads from here on
            const row = build("<CompactedMessage/>");
            const exp = r.Rwidget_find(row, "exp");
            if (exp != r.R_INVALID_ID) r.Rexpander_set_title(exp, fmtZ("Context compacted{s}: {f} -> about {f} tokens  ·  {f}  ·  the model reads this summary from here on", .{
                if (k.manual) " (/compact)" else "", tok(k.tokens_before), tok(k.tokens_after), money(k.cost),
            }));
            setLabel(row, "text", k.text);
            return row;
        },
    }
}

// ---------------------------------------------------------------------------
//  The conversation: a virtual list
// ---------------------------------------------------------------------------
//
// Only the messages around the visible part have widgets (rows); a spacer
// above and one below stand for the others, so the scroll bar is right and a
// chat of thousands of messages opens and scrolls like a short one.
//
// Each message has a pitch: its row's height + the list's spacing (0 when the
// row is collapsed). It is measured once the row was laid out, estimated
// before (from its kind and its text, scaled by what rows of that kind
// measured). The tick (onPoll -> vlUpdate) measures the rows, keeps the
// content on screen still when heights above it changed, follows the end
// while the user is there, and builds / drops rows as the view moves.

/// chat.list's Spacing and its padding above and below (ui.xml).
const list_spacing: f32 = 14;
const list_pad_top: f32 = 20;
const list_pad_bottom: f32 = 24;
/// Rows are built this many view heights above and below what is visible.
const overscan: f32 = 1.0;

const Slot = struct {
    /// Its widgets, when built.
    row: r.Rid = r.R_INVALID_ID,
    pitch: f32,
    measured: bool = false,
    /// The frame it was built at: measured once a later frame laid it out.
    built_frame: u64 = 0,
};

const kinds = std.meta.fieldNames(std.meta.Tag(Message)).len;

const Vlist = struct {
    /// One per message of the chat on screen.
    slots: std.ArrayList(Slot) = .empty,
    /// tops[i]: where message i starts (the sum of the pitches before it);
    /// tops[len]: the end. Recomputed by update().
    tops: std.ArrayList(f32) = .empty,
    /// The rows built: lo..hi.
    lo: usize = 0,
    hi: usize = 0,
    top_spacer: r.Rid = r.R_INVALID_ID,
    bottom_spacer: r.Rid = r.R_INVALID_ID,
    /// Their heights now (set again only when they change: a change lays out).
    top_h: f32 = -1,
    bottom_h: f32 = -1,
    /// The view stays at the end (new messages, streaming) until the user
    /// scrolls up; scrolling back to the end follows again.
    follow: bool = true,
    /// The offset the last update left, and the message at the top of the
    /// view then with where it started: if its start moved (heights above it
    /// were measured), the offset moves as much.
    last_oy: f32 = 0,
    anchor: usize = 0,
    anchor_top: f32 = 0,
    /// Measured / estimated pitch, per kind of message (estimates scale by it).
    ratio_sum: [kinds]f64 = @splat(0),
    ratio_n: [kinds]u32 = @splat(0),
    /// Tool calls the user opened (their input and output are only filled then).
    tool_open: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// What was typed in the deny box of a call that waits for approval,
    /// while its row is not built.
    feedback: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
};

var vl: Vlist = .{};
/// AGENT_DEBUG_VLIST: log the list's state when it changes.
var vl_debug = false;
var vl_debug_h: f32 = 0;

fn kindOf(m: Message) usize {
    return @intFromEnum(std.meta.activeTag(m));
}

/// About how many lines `text` takes at `cols` characters per line.
fn textLines(text: []const u8, cols: usize) f32 {
    var lines: usize = 1;
    var col: usize = 0;
    for (text) |ch| {
        if (ch == '\n') {
            lines += 1;
            col = 0;
        } else if ((ch & 0xC0) != 0x80) {
            col += 1;
            if (col >= cols) {
                lines += 1;
                col = 0;
            }
        }
    }
    return @floatFromInt(lines);
}

/// The pitch a message gets before its row is measured.
fn basePitch(m: Message) f32 {
    const h: f32 = switch (m) {
        .user => |u| 30 + 20 * textLines(u.text, 70) + @as(f32, if (u.images.len > 0) 170 else 0),
        .agent => |t| 21 * textLines(t, 110),
        .thinking => |t| if (t.done and std.mem.trim(u8, t.text, " \t\r\n").len == 0 and t.redacted.len == 0)
            return 0
        else if (t.expanded) 230 else 26,
        .tool => |t| if (t.approval == .pending) 200 else 40,
        .notice => |t| 20 * textLines(t, 110),
        .turn => 18,
        .summary => 20,
        .ask => 260,
        .compacted => 36,
    };
    return h + list_spacing;
}

fn estimate(m: Message) f32 {
    const base = basePitch(m);
    const k = kindOf(m);
    if (vl.ratio_n[k] == 0 or base == 0) return base;
    return base * @as(f32, @floatCast(vl.ratio_sum[k] / @as(f64, @floatFromInt(vl.ratio_n[k]))));
}

/// The row of message `index`, if it is built.
fn vlRow(index: usize) ?r.Rid {
    if (index >= vl.slots.items.len) return null;
    const row = vl.slots.items[index].row;
    return if (row == r.R_INVALID_ID) null else row;
}

/// Where message `index` starts in the scrolled content.
fn contentTop(index: usize) f32 {
    if (index >= vl.tops.items.len) return 0;
    return list_pad_top + vl.tops.items[index];
}

/// Where message `index` starts, relative to the top of the view.
fn vlTop(index: usize) f32 {
    var ox: f32 = 0;
    var oy: f32 = 0;
    r.Rscroll_box_get_offset(w_scroll, &ox, &oy);
    return contentTop(index) - oy;
}

/// No chat on screen: no rows, no spacers.
fn vlClear() void {
    r.Rwidget_clear_children(w_list);
    vl.slots.clearRetainingCapacity();
    vl.tops.clearRetainingCapacity();
    vl.lo = 0;
    vl.hi = 0;
    vl.top_spacer = r.R_INVALID_ID;
    vl.bottom_spacer = r.R_INVALID_ID;
    vl.top_h = -1;
    vl.bottom_h = -1;
    vl.tool_open.clearRetainingCapacity();
    vl.feedback.clearRetainingCapacity();
    vl.follow = true;
}

/// The chat on screen (`cur`), from its end.
fn vlReset() void {
    vlClear();
    const c = cur orelse return;
    vl.top_spacer = build("<Border Visibility=\"Collapsed\"/>");
    vl.bottom_spacer = build("<Border Visibility=\"Collapsed\"/>");
    _ = r.Rwidget_add_child(w_list, vl.top_spacer);
    _ = r.Rwidget_add_child(w_list, vl.bottom_spacer);
    const n = c.messages.items.len;
    vl.lo = n;
    vl.hi = n;
    vl.slots.ensureTotalCapacity(gpa, n) catch {};
    for (c.messages.items) |m| vl.slots.append(gpa, .{ .pitch = estimate(m) }) catch {};
    vlUpdate();
}

fn setSpacer(w: r.Rid, now: *f32, height0: f32) void {
    const height = if (height0 <= 0.5) 0 else @round(height0);
    if (height == now.*) return;
    now.* = height;
    if (height == 0) {
        r.Rwidget_set_visibility(w, r.R_COLLAPSED);
    } else {
        r.Rwidget_set_size(w, -1, height);
        r.Rwidget_set_visibility(w, r.R_VISIBLE);
    }
}

fn computeTops() void {
    const n = vl.slots.items.len;
    vl.tops.resize(gpa, n + 1) catch return;
    var y: f32 = 0;
    for (vl.slots.items, 0..) |s, i| {
        vl.tops.items[i] = y;
        y += s.pitch;
    }
    vl.tops.items[n] = y;
}

/// The first message whose end is below `y`.
fn indexAt(y: f32) usize {
    const t = vl.tops.items;
    const n = vl.slots.items.len;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (t[mid + 1] <= y) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The pitch of a built row as the last layout made it.
fn measured(row: r.Rid) f32 {
    if (r.Rwidget_get_visibility(row) == r.R_COLLAPSED) return 0;
    var h: f32 = 0;
    r.Rwidget_get_rect(row, null, null, null, &h);
    return h + list_spacing;
}

fn buildSlot(i: usize, child: usize, frame: u64) void {
    const c = cur orelse return;
    const m = c.messages.items[i];
    const row = makeRow(m, i);
    if (m == .tool) {
        const exp = r.Rwidget_find(row, "exp");
        if (exp != r.R_INVALID_ID) {
            if (demo_open_tools) vl.tool_open.put(gpa, i, {}) catch {};
            if (vl.tool_open.contains(i)) {
                r.Rexpander_set_expanded(exp, r.R_TRUE);
                fillToolBody(row, m.tool);
            }
            r.Rexpander_set_changed_callback(exp, onToolExpanded, @ptrFromInt(i + 1));
        }
        if (vl.feedback.get(i)) |text| {
            const input = r.Rwidget_find(row, "feedback");
            if (input != r.R_INVALID_ID) r.Rtext_input_set_text(input, z(text));
        }
    }
    _ = r.Rwidget_insert_child(w_list, row, @intCast(child));
    vl.slots.items[i].row = row;
    vl.slots.items[i].built_frame = frame;
}

/// Its widgets go; what the user was typing in them is kept.
fn dropSlot(i: usize) void {
    const s = &vl.slots.items[i];
    if (s.row == r.R_INVALID_ID) return;
    if (cur) |c| if (i < c.messages.items.len) switch (c.messages.items[i]) {
        .ask => |a| harvestAsk(a),
        .tool => |t| if (t.approval == .pending) {
            const input = r.Rwidget_find(s.row, "feedback");
            if (input != r.R_INVALID_ID) {
                const text = std.mem.span(r.Rtext_input_get_text(input) orelse "");
                if (text.len > 0) vl.feedback.put(gpa, i, gpa.dupe(u8, text) catch "") catch {};
            }
        },
        else => {},
    };
    r.Rwidget_destroy(s.row);
    s.row = r.R_INVALID_ID;
}

fn onToolExpanded(_: r.Rid, expanded: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const i = @intFromPtr(user_data) - 1;
    const c = cur orelse return;
    if (i >= c.messages.items.len or c.messages.items[i] != .tool) return;
    if (expanded != 0) {
        vl.tool_open.put(gpa, i, {}) catch {};
        if (vlRow(i)) |row| fillToolBody(row, c.messages.items[i].tool);
    } else {
        _ = vl.tool_open.remove(i);
    }
}

/// Measures, keeps the view still, follows the end, builds and drops rows.
/// Every tick, and when the chat or the view changed.
fn vlUpdate() void {
    const c = cur orelse return;
    if (vl.top_spacer == r.R_INVALID_ID) return;
    // the messages that came since
    while (vl.slots.items.len < c.messages.items.len) {
        vl.slots.append(gpa, .{ .pitch = estimate(c.messages.items[vl.slots.items.len]) }) catch return;
    }
    var ox: f32 = 0;
    var oy: f32 = 0;
    r.Rscroll_box_get_offset(w_scroll, &ox, &oy);
    var view_h: f32 = 0;
    r.Rwidget_get_rect(w_scroll, null, null, null, &view_h);
    var list_h: f32 = 0;
    r.Rwidget_get_rect(w_list, null, null, null, &list_h);
    var stats: r.RFrameStats = .{};
    r.Rwindow_get_frame_stats(window, &stats);

    // at the end (the user scrolled back there, or the content got shorter and
    // the offset with it): follow; scrolled up from where we left it: stop
    // (content that grows below a following view is not the user scrolling)
    const at_end = view_h > 0 and oy + view_h >= list_pad_top + list_h + list_pad_bottom - 8;
    if (at_end) vl.follow = true else if (oy < vl.last_oy - 1) vl.follow = false;

    // 1. the rows laid out since they were built: their real pitch
    for (vl.lo..vl.hi) |i| {
        const s = &vl.slots.items[i];
        if (s.row == r.R_INVALID_ID or stats.frame_index <= s.built_frame) continue;
        const p = measured(s.row);
        if (!s.measured and p > 0) {
            const base = basePitch(c.messages.items[i]);
            if (base > 0) {
                const k = kindOf(c.messages.items[i]);
                // (the first rows of a kind teach the most; then a slow average)
                if (vl.ratio_n[k] < 200) {
                    vl.ratio_sum[k] += p / base;
                    vl.ratio_n[k] += 1;
                }
            }
        }
        s.pitch = p;
        s.measured = true;
    }
    computeTops();

    // 2. the view stays still: the message at its top starts where it did
    if (!vl.follow and vl.anchor < vl.slots.items.len) {
        const moved = vl.tops.items[vl.anchor] - vl.anchor_top;
        if (@abs(moved) > 0.5) {
            oy += moved;
            r.Rscroll_box_set_offset(w_scroll, 0, @max(0, oy));
            r.Rscroll_box_get_offset(w_scroll, &ox, &oy);
        }
    }
    const total = vl.tops.items[vl.slots.items.len];
    if (vl.follow) oy = @max(0, list_pad_top + total - list_spacing + list_pad_bottom - view_h);

    // 3. the rows to build: the view and some more above and below
    // (in the list's own coordinates: below its padding)
    const n = vl.slots.items.len;
    const margin = @max(view_h, 400) * overscan;
    const y = oy - list_pad_top;
    const lo = if (n == 0) 0 else @min(indexAt(@max(0, y - margin)), n);
    var hi = if (n == 0) 0 else indexAt(y + view_h + margin) + 1;
    hi = @min(@max(hi, lo), n);
    // (a chat on screen that is shorter than the view: all of it)
    if (lo != vl.lo or hi != vl.hi) {
        // drop the rows that leave
        for (vl.lo..vl.hi) |i| if (i < lo or i >= hi) dropSlot(i);
        // build the ones that come, in order after the top spacer
        for (lo..hi) |i| {
            if (vl.slots.items[i].row == r.R_INVALID_ID) buildSlot(i, 1 + (i - lo), stats.frame_index);
        }
        vl.lo = lo;
        vl.hi = hi;
    }
    // the spacers stand for the others (a collapsed row takes no spacing)
    setSpacer(vl.top_spacer, &vl.top_h, if (lo > 0) vl.tops.items[lo] - list_spacing else 0);
    setSpacer(vl.bottom_spacer, &vl.bottom_h, if (hi < n) total - vl.tops.items[hi] - list_spacing else 0);

    if (vl.follow) r.Rscroll_box_scroll_to_end(w_scroll);
    r.Rscroll_box_get_offset(w_scroll, &ox, &oy);
    if (vl_debug and (oy != vl.last_oy or lo != vl.lo or hi != vl.hi or list_h != vl_debug_h)) {
        vl_debug_h = list_h;
        std.log.info("vlist: n {d} rows {d}..{d} spacers {d:.0}/{d:.0} model {d:.0} list {d:.0} view {d:.0} oy {d:.0} follow {}", .{
            n, lo, hi, vl.top_h, vl.bottom_h, total - list_spacing, list_h, view_h, oy, vl.follow,
        });
    }
    vl.last_oy = oy;
    vl.anchor = @min(indexAt(@max(0, oy - list_pad_top)), n -| 1);
    vl.anchor_top = if (n > 0) vl.tops.items[vl.anchor] else 0;
}

/// Shows message `index` of the chat on screen again, after it changed
/// (its height is measured at the next tick).
fn refreshRow(index: usize) void {
    const c = cur orelse return;
    if (index >= c.messages.items.len) return;
    const row = vlRow(index) orelse return;
    switch (c.messages.items[index]) {
        .agent => |text| setLabel(row, "text", text),
        .tool => |t| fillTool(row, t, index),
        .thinking => |t| fillThinking(row, t),
        .ask => |a| if (a.state != .pending) showAskDone(row, a),
        else => {},
    }
}

/// To the end, and following it (the next ticks keep it there).
fn scrollToEnd() void {
    vl.follow = true;
    r.Rscroll_box_scroll_to_end(w_scroll);
}

fn updateHeader() void {
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    r.Rlabel_set_text(w_title, if (c.name.len > 0) fmtZ("{s}   @{s}", .{ c.title, c.name }) else z(c.title));
    // where the tools work, and the process that runs the agent
    const folder: []const u8 = if (ws.root.len == 0)
        "no folder: simulated tools"
    else if (ws.root.len > 40) blk: {
        var start = ws.root.len - 37;
        while (start < ws.root.len and (ws.root[start] & 0xC0) == 0x80) start += 1;
        break :blk fmtZ("...{s}", .{ws.root[start..]});
    } else
        ws.root;
    const agent: []const u8 = switch (ws.worker) {
        .stopped => "agent idle",
        .starting => "agent starting",
        .running => if (ws.worker_pid != 0) fmtZ("agent pid {d}", .{ws.worker_pid}) else "agent running",
        .crashed => fmtZ("agent stopped ({s})", .{ws.worker_detail}),
    };
    // a subagent: whose; the master agent's workspace: said
    const role: []const u8 = if (c.parent != 0) blk: {
        const parent_title = if (mirror.chat(c.parent)) |pc| pc.title else "a removed chat";
        break :blk fmtZ("{s} of \"{s}\"  ·  ", .{ if (c.kind == .fork) "fork" else if (c.kind == .watch) "checks" else "subagent", firstLine(parent_title, 40) });
    } else if (ws.master) "master agent (sees every workspace)  ·  " else "";
    r.Rlabel_set_text(w_subtitle, fmtZ("{s}{s}  ·  {s}  ·  {s}  ·  {d} prompts  ·  {d} LLM turns  ·  {d} tool calls", .{
        role, ws.name, folder, agent, c.promptCount(), c.turns, c.toolCount(),
    }));
}

/// When the app started (Rget_time), and whether the catch-up was logged.
var started_at: f64 = 0;
var caught_up_logged = false;
/// A chat was just built at this time: the next tick logs how long it took
/// until then (its first layout and frame).
var built_at: f64 = 0;

/// The window's last frame: widgets and times (measuring long chats).
fn onLogStats(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    var st: r.RFrameStats = .{};
    r.Rwindow_get_frame_stats(window, &st);
    std.log.info("frame: {d} widgets, {d} instances, layout {d:.1} ms, paint {d:.1} ms, render {d:.1} ms", .{
        st.widget_count, st.instance_count, st.layout_ms, st.paint_ms, st.render_ms,
    });
}

fn rebuildChat() void {
    const t0 = r.Rget_time();
    defer if (cur) |c| {
        std.log.info("chat {d}: {d} messages, {d} rows built in {d:.1} ms", .{ c.id, c.messages.items.len, vl.hi - vl.lo, (r.Rget_time() - t0) * 1000 });
        _ = r.Rtimer_create(0.5, r.R_FALSE, onLogStats, null);
        built_at = t0;
    };
    const c = cur orelse {
        vlClear();
        return;
    };
    if (!c.loaded) {
        // asked for: rebuildChat again when they come
        vlClear();
        _ = r.Rwidget_add_child(w_list, build("<EmptyState Title=\"Loading the chat...\"/>"));
    } else if (c.messages.items.len == 0) {
        vlClear();
        const ws_name = if (mirror.workspace(c.workspace)) |ws| ws.name else "this workspace";
        _ = r.Rwidget_add_child(w_list, build(fmtZ("<EmptyState Title=\"What should we do in {s}?\"/>", .{esc(ws_name)})));
    } else vlReset();
    updateHeader();
    showRunStatus(c);
    nav_cur = c.promptCount() -| 1;
    rebuildNav();
    refreshStats();
    scrollToEnd();
}

/// The model and effort the chat last used (its running prompt, else its last
/// LLM call); a chat that never ran keeps what the pickers show.
fn restorePickers(c: *const Chat) void {
    const model: u8, const thinking: types.Thinking = if (c.run.phase.busy())
        .{ c.run.model, c.run.thinking }
    else if (c.last_turn) |t|
        .{ t.model, t.thinking }
    else
        return;
    if (model < models.len) selectModel(model);
    r.Rcombo_box_set_selected(w_thinking, @intFromEnum(thinking));
}

/// The unsent text of the prompt box of each chat, saved on disk (drafts.zig);
/// the box itself holds the one of `draft_owner`.
var drafts: drafts_mod.Store = undefined;
var draft_owner: ?u32 = null;

/// The box's text, into the draft of its chat.
fn keepDraft() void {
    const id = draft_owner orelse return;
    // (not for a chat that is gone)
    if (mirror.chat(id) == null) return;
    drafts.set(id, std.mem.span(r.Rtext_editor_get_text(w_prompt) orelse ""));
}

/// Writes the drafts down (only when one changed); the drafts of chats
/// that are gone go away first.
fn saveDrafts() void {
    keepDraft();
    // (only once caught up: before, chats may not have arrived yet)
    if (mirror.workspaces.items.len > 0 and known_log.len > 0 and mirror.seq >= live_seq) {
        var gone: std.ArrayList(u32) = .empty;
        var it = drafts.map.keyIterator();
        while (it.next()) |id| if (mirror.chat(id.*) == null) gone.append(gpa, id.*) catch {};
        for (gone.items) |id| drafts.set(id, "");
    }
    drafts.save();
}

/// Puts the prompt box's text aside for its chat, and the text of `next`
/// (or nothing) in the box.
fn swapDraft(next: ?u32) void {
    if (draft_owner == next) return;
    keepDraft();
    draft_owner = next;
    const text: []const u8 = if (next) |id| drafts.get(id) orelse "" else "";
    r.Rtext_editor_set_text(w_prompt, z(text));
    drafts.save();
}

/// Every few seconds: what is being typed is not lost if the app crashes.
fn onDraftTimer(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    saveDrafts();
}

fn openChat(c: *Chat) void {
    if (cur == c) return;
    harvestVisibleAsks(); // keep what was typed in a question card
    swapDraft(c.id);
    // the thumbnails of the chat before go (its rows are dropped)
    dropMessageTextures();
    cur = c;
    showAttachments();
    memoryWorkspaceShown(c.workspace);
    // the Files page follows the current workspace
    if (files_shown) filesForCurrent(false);
    // the Tasks panel, the chat's
    tasks_view = 0;
    rebuildTasks();
    if (mirror.workspace(c.workspace)) |ws| ws.open = true;
    restorePickers(c);
    // its messages: here, or asked for (rebuildChat shows them when they come)
    if (!c.loaded) requestChat(c) else if (std.mem.indexOfScalar(u32, loaded_chats.items, c.id)) |i| {
        // (shown last: the last one dropped)
        _ = loaded_chats.orderedRemove(i);
        loaded_chats.append(gpa, c.id) catch {};
    }
    rebuildChat();
    fillEditBar();
    updateEntranceBar();
    later(onRebuildSidebar);
    rememberChat(c.id);
}

/// The chat on screen, kept in ui.json: the next start opens it again (if
/// the server's log is the same one: its chat ids are other chats otherwise).
fn rememberChat(id: u32) void {
    if (known_log.len == 0) return;
    if (prefs.value.last_chat == id and std.mem.eql(u8, prefs.value.last_log, known_log)) return;
    prefs.value.last_chat = id;
    prefs.value.last_log = known_log;
    prefs.save();
}

// ---------------------------------------------------------------------------
//  Events from the server
// ---------------------------------------------------------------------------

/// Polls the server: applies its events and redraws what they changed.
fn onPoll(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    // the texts handed to Raven since the last tick were copied by it
    // (a big message, a whole chat: its memory is not kept for good)
    _ = tmp_arena.reset(.{ .retain_with_limit = 4 << 20 });
    filesTick();
    tasksTick();
    boardTick();
    editorTick();
    if (hotkey.poll()) {
        bringToFront();
        openEntrance(false);
    }
    var sidebar = false;
    const now = r.Rget_time();
    for (link.poll(tmp)) |in| switch (in) {
        .status => |s| setConnection(s),
        .msg => |msg| switch (msg) {
            .hello => |h| {
                onHello(h);
                sidebar = true;
            },
            .reply => |rep| onReply(rep),
            .event => |x| onServerEvent(x.seq, x.ev, now, &sidebar),
            .live => |ev| onLiveEvent(ev, now, &sidebar),
            .structure => |x| onStructure(x.seq, x.events, &sidebar),
            .chat => |x| onChatContent(x.chat, x.messages, x.cleared_before),
            .memory_changed => |x| onMemoryChanged(x.workspace),
            .models => |x| applyModels(x.models, x.errors),
        },
    };
    if (built_at > 0) {
        std.log.info("chat on screen {d:.0} ms after the build started", .{(now - built_at) * 1000});
        built_at = 0;
    }
    if (!caught_up_logged and live_seq > 0 and mirror.seq >= live_seq) {
        caught_up_logged = true;
        std.log.info("caught up: {d} events in {d:.0} ms since start", .{ mirror.seq, (now - started_at) * 1000 });
    }
    if (cur == null and mirror.workspaces.items.len > 0) {
        // first start, or after a resync: restored chat, else Entrance lobby in HQ, else first workspace chat
        var pick: ?*Chat = if (want_chat) |id| mirror.chat(id) else null;
        if (pick == null and prefs.value.entrance_default and demo_mode == null) {
            for (mirror.workspaces.items) |ws| {
                if (!ws.master) continue;
                var k = ws.chats.items.len;
                while (k > 0) {
                    k -= 1;
                    const ch = ws.chats.items[k];
                    if (ch.parent == 0 and ch.kind == .normal) {
                        pick = ch;
                        break;
                    }
                }
                break;
            }
        }
        if (pick == null) {
            for (mirror.workspaces.items) |ws| {
                if (ws.chats.items.len > 0) {
                    pick = ws.chats.items[0];
                    break;
                }
            }
        }
        if (pick) |c| {
            want_chat = null;
            openChat(c);
            startDemo();
            if (demo_jump != null) _ = r.Rtimer_create(1.0, r.R_FALSE, onDemoJump, null);
        }
    }
    // (sidebar: a chat started, stopped, began or ended waiting, came or went)
    if (sidebar) {
        rebuildSidebar();
        updateTaskbar();
    }
    // the clocks of the running turn and prompt
    if (cur) |c| {
        if (c.run.phase.busy()) refreshStats();
    }
    markSeen();
    fitKeyHints();
    if (remind_pending and mirror.seq >= live_seq) {
        remind_pending = false;
        remindAway();
    }
    // the rows of the conversation: measured, built and dropped as it scrolls
    vlUpdate();
}

/// (Re)connected: catch up from the last event we have, or start over if
/// the server's log is another one.
/// The server's models and prices (at hello, and after models_reload).
fn applyModels(list: []const types.Model, errors: []const u8) void {
    if (list.len == 0) return;
    const keep = models[selectedModel()].name;
    // a deep copy (the message's memory is not ours to keep)
    const json = protocol.encode(gpa, list) catch "";
    models = protocol.decode([]const types.Model, gpa, json) catch models;
    // (and for what the state code reads of them)
    types.models = models;
    fillModels(keep);
    if (errors.len > 0 and !std.mem.eql(u8, errors, model_errors_shown)) {
        model_errors_shown = gpa.dupe(u8, errors) catch "";
        toast(r.R_TOAST_WARNING, fmtZ("models.json: part of it is not used (/models in a chat says what).", .{}));
    }
}

fn onHello(h: protocol.Hello) void {
    applyModels(h.models, h.model_errors);
    // another log, an older one, or ours compacted after the point we have
    // (Hello.base): start over
    const too_old = mirror.seq > 0 and mirror.seq < h.base;
    if (!std.mem.eql(u8, h.log_id, known_log) or h.seq < mirror.seq or too_old) {
        if (known_log.len > 0) std.log.info("the server's log changed ({s} -> {s}): reloading everything", .{ known_log, h.log_id });
        if (cur) |c| want_chat = c.id;
        // a new log: its chat ids are other chats (the box keeps its text
        // for the same chat after a reconnection)
        if (known_log.len > 0) {
            keepDraft();
            draft_owner = null;
            r.Rtext_editor_set_text(w_prompt, "");
        }
        mirror = .init(gpa);
        mirror.lazy = true;
        loaded_chats.clearRetainingCapacity();
        cur = null;
        vlClear();
        r.Rwidget_clear_children(w_nav);
        known_log = gpa.dupe(u8, h.log_id) catch "";
        drafts.useLog(known_log);
    }
    live_seq = h.seq;
    // a new start: the chat that was open when the app closed
    if (cur == null and want_chat == null and prefs.value.last_chat != 0 and std.mem.eql(u8, prefs.value.last_log, h.log_id))
        want_chat = prefs.value.last_chat;
    // what waits or finished before this (re)connection is no news; what the
    // catch-up brings is (remindAway)
    noteKnown();
    remind_pending = true;
    seen_asked = 0;
    // the chats we had loaded missed their events while we were away: they
    // are loaded again when shown (the one on screen at once)
    for (loaded_chats.items) |id| mirror.unloadChat(id);
    loaded_chats.clearRetainingCapacity();
    _ = link.send(.{ .subscribe = .{ .since = mirror.seq, .all = false } });
    if (cur) |c| {
        rebuildChat();
        requestChat(c);
    }
}

// ---------------------------------------------------------------------------
//  Chats on demand: the app has the messages of the chats it shows only
// ---------------------------------------------------------------------------

/// The chats whose messages are here, the oldest shown first.
var loaded_chats: std.ArrayList(u32) = .empty;
/// At most this many (the one on screen is never the one dropped).
const max_loaded_chats = 4;

/// Asks the server for the messages of `c` (they come as a `chat`).
fn requestChat(c: *Chat) void {
    _ = link.send(.{ .chat_open = .{ .chat = c.id } });
}

/// From nothing: the state without the messages, as it is at `seq`.
fn onStructure(seq: u64, events: []const protocol.Event, sidebar: *bool) void {
    for (events) |ev| mirror.apply(seq, ev) catch |err| {
        std.log.err("structure: {t} does not apply: {t}", .{ ev, err });
    };
    mirror.seq = seq;
    sidebar.* = true;
    // what the events would have refreshed one by one: the panels, the
    // permission mode's picker (they stayed empty until a later change)
    rebuildMcp();
    rebuildPerm();
    if (panel_page == 3) rebuildSsh();
    filesPlaces();
    rebuildTasks();
    refreshStats();
    updateBoardBadge();
    if (board_on) rebuildBoard();
    std.log.info("structure: {d} events, at {d}", .{ events.len, seq });
}

/// The messages of a chat (we asked): into the chat's own memory.
fn onChatContent(chat_id: u32, messages: []const types.Message, cleared_before: u32) void {
    const c = mirror.chat(chat_id) orelse return;
    const arena = protocol.State.newChatArena() catch return;
    // (they are in this tick's memory: a copy in the chat's)
    const json = protocol.encode(tmp, messages) catch return;
    const own = protocol.decode([]const types.Message, arena.allocator(), json) catch return;
    mirror.loadChat(chat_id, arena, own, cleared_before) catch |err| {
        std.log.err("chat {d}: its messages do not load: {t}", .{ chat_id, err });
        return;
    };
    if (std.mem.indexOfScalar(u32, loaded_chats.items, chat_id)) |i| _ = loaded_chats.orderedRemove(i);
    loaded_chats.append(gpa, chat_id) catch {};
    // too many: the oldest shown goes (not the one on screen)
    while (loaded_chats.items.len > max_loaded_chats) {
        const k = for (loaded_chats.items, 0..) |id, k| {
            if (cur == null or id != cur.?.id) break k;
        } else break;
        const old = loaded_chats.orderedRemove(k);
        mirror.unloadChat(old);
        _ = link.send(.{ .chat_close = .{ .chat = old } });
    }
    if (cur == c) rebuildChat();
}

/// An event about the messages of a chat: applied only if they are here,
/// in the chat's own memory.
fn ownEvent(ev: protocol.Event) ?protocol.Event {
    const id = ev.chatId() orelse return ev;
    const c = mirror.chat(id) orelse return ev;
    if (!c.loaded) return null;
    const a = c.arena orelse return ev;
    const json = protocol.encode(tmp, ev) catch return null;
    return protocol.decode(protocol.Event, a.allocator(), json) catch null;
}

/// The connection was lost (or never made) since the last time it worked.
var was_offline = false;
var ever_connected = false;

fn setConnection(s: link_mod.Status) void {
    if (s == .offline and conn_status != .offline) {
        offline_at = r.Rget_time();
        toast(r.R_TOAST_WARNING, if (ever_connected)
            fmtZ("Lost the connection to {s}. Retrying...", .{link.where})
        else
            fmtZ("Cannot reach the server at {s}. Retrying...", .{link.where}));
        was_offline = true;
    }
    if (s == .connected) {
        if (was_offline) toast(r.R_TOAST_SUCCESS, "Connected to the server again");
        was_offline = false;
        ever_connected = true;
    }
    conn_status = s;
    const w = find("conn");
    const text: [:0]const u8, const color: [:0]const u8 = switch (s) {
        .connecting => .{ fmtZ("connecting to {s}...", .{link.where}), "#7D8190" },
        .connected => .{ z(link.where), "#3DD68C" },
        .offline => .{ fmtZ("offline, retrying: {s}", .{link.where}), "#F2A7AE" },
    };
    if (w != r.R_INVALID_ID) {
        r.Rlabel_set_text(w, text);
        _ = r.Rwidget_set_attribute(w, "Color", color);
    }
    if (s == .offline) {
        r.Rlabel_set_text(w_status, "Offline");
        _ = r.Rwidget_set_attribute(w_status_pill, "Background", "#3A2326");
        _ = r.Rwidget_set_attribute(w_status, "Color", "#F2A7AE");
        r.Rwidget_set_enabled(w_send, r.R_FALSE);
        r.Rwidget_set_enabled(w_stop, r.R_FALSE);
    } else if (cur) |c| showRunStatus(c);
}

fn onServerEvent(seq: u64, ev0: protocol.Event, now: f64, sidebar: *bool) void {
    // an event we already have (sent twice around a reconnection)
    if (seq <= mirror.seq) return;
    // the messages of a chat: only if we have them (in their memory)
    const ev = if (ev0.isContent()) ownEvent(ev0) orelse {
        mirror.seq = seq;
        return;
    } else ev0;
    // a chat that goes: its messages' memory with it
    if (ev == .chat_removed) {
        mirror.unloadChat(ev.chat_removed.chat);
        if (std.mem.indexOfScalar(u32, loaded_chats.items, ev.chat_removed.chat)) |i| _ = loaded_chats.orderedRemove(i);
    }
    // the run's phase before the event (to see when it changes)
    const before: protocol.RunPhase = if (ev == .run_status)
        (if (mirror.chat(ev.run_status.chat)) |c| c.run.phase else .idle)
    else
        .idle;
    mirror.apply(seq, ev) catch |err| {
        std.log.err("event {d} ({t}) does not apply: {t}", .{ seq, ev, err });
        return;
    };
    // (the events of the catch-up after a (re)connection are old news)
    if (ev == .run_status and seq > live_seq) {
        if (mirror.chat(ev.run_status.chat)) |c| notifyRun(c, before, ev.run_status.status.phase);
    }
    onEvent(ev, before, now, sidebar);
}

/// A text or thinking delta as it streams (no seq: the log saves it later,
/// and that saved one changes nothing here, the text has it already).
fn onLiveEvent(ev: protocol.Event, now: f64, sidebar: *bool) void {
    mirror.applyLive(ev) catch |err| {
        std.log.warn("live {t} does not apply: {t}", .{ ev, err });
        return;
    };
    onEvent(ev, .idle, now, sidebar);
}

var taskbar_waiting: usize = 0;
var taskbar_state: r.RTaskbarProgress = r.R_TASKBAR_PROGRESS_NONE;

/// The taskbar button: a badge with the number of chats waiting for the
/// user, and a bar while chats work (yellow when some wait for the user).
fn updateTaskbar() void {
    var waiting: usize = 0;
    var busy: usize = 0;
    for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
        if (c.run.phase.waiting()) waiting += 1 else if (c.run.phase.busy()) busy += 1;
    };
    if (waiting != taskbar_waiting) {
        taskbar_waiting = waiting;
        _ = r.Rtaskbar_set_badge(if (waiting == 0) "" else if (waiting > 99) "99+" else fmtZ("{d}", .{waiting}));
    }
    const state = if (waiting > 0)
        r.R_TASKBAR_PROGRESS_PAUSED
    else if (busy > 0)
        r.R_TASKBAR_PROGRESS_INDETERMINATE
    else
        r.R_TASKBAR_PROGRESS_NONE;
    if (state != taskbar_state) {
        taskbar_state = state;
        _ = r.Rwindow_set_taskbar_progress(window, state, 1.0);
    }
    refreshTray(waiting, busy);
}

// ---------------------------------------------------------------------------
//  Tray icon: the chats that wait for the user, the notifications switch
// ---------------------------------------------------------------------------

var tray: r.Rid = r.R_INVALID_ID;
var tray_menu: r.Rid = r.R_INVALID_ID;

/// What a tray menu item does (its user data): these, or a chat id + chat_base.
const TrayAction = enum(usize) { show = 1, entrance, guide, notifications, hotkey_toggle, spell_check, quit, _ };
const chat_base: usize = 16;

extern "user32" fn SetForegroundWindow(hwnd: usize) callconv(.winapi) c_int;
extern "user32" fn GetForegroundWindow() callconv(.winapi) usize;
extern "user32" fn BringWindowToTop(hwnd: usize) callconv(.winapi) c_int;
extern "user32" fn GetWindowThreadProcessId(hwnd: usize, pid: ?*u32) callconv(.winapi) u32;
extern "user32" fn AttachThreadInput(attach: u32, to: u32, on: c_int) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "user32" fn keybd_event(vk: u8, scan: u8, flags: u32, extra: usize) callconv(.winapi) void;

fn setupTray() void {
    if (r.Rtray_is_supported() == 0) return;
    tray = r.Rtray_create();
    if (tray == r.R_INVALID_ID) {
        std.log.warn("no tray icon: the system refused it", .{});
        return;
    }
    const pixels = @embedFile("tray_icon");
    r.Rtray_set_icon(tray, pixels.ptr, 32, 32);
    r.Rtray_set_clicked_callback(tray, onTrayClicked, null);
    tray_menu = r.Rwidget_create(r.R_WIDGET_MENU);
    r.Rtray_set_menu(tray, tray_menu);
    refreshTray(0, 0);
    std.log.info("tray icon ready", .{});
}

/// The window, in front (from the tray: a minimized or hidden window too).
fn bringToFront() void {
    if (r.Rwindow_is_minimized(window) != 0) r.Rwindow_restore(window);
    r.Rwindow_show(window);
    var native: r.RNativeWindow = .{};
    if (r.Rwindow_get_native_handle(window, &native) == 0 or native.window == 0) return;
    const hwnd = native.window;
    // Windows lets only the app in front give the focus away: for the
    // moment of the call, our input is joined to that app's (the user
    // asked for it: a click on the tray or on a notification)
    const front = GetForegroundWindow();
    const front_thread = if (front != 0) GetWindowThreadProcessId(front, null) else 0;
    const me = GetCurrentThreadId();
    const joined = front_thread != 0 and front_thread != me and AttachThreadInput(me, front_thread, 1) != 0;
    _ = BringWindowToTop(hwnd);
    _ = SetForegroundWindow(hwnd);
    if (joined) _ = AttachThreadInput(me, front_thread, 0);
    if (GetForegroundWindow() != hwnd) {
        // the shell in front (its notification) does not join: a key
        // press of ours (Alt, down and up) is the last input, which
        // Windows then lets give the focus
        const VK_MENU = 0x12;
        const KEYEVENTF_EXTENDEDKEY = 0x1;
        const KEYEVENTF_KEYUP = 0x2;
        keybd_event(VK_MENU, 0, KEYEVENTF_EXTENDEDKEY, 0);
        keybd_event(VK_MENU, 0, KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP, 0);
        _ = SetForegroundWindow(hwnd);
    }
}

fn onTrayClicked(_: r.Rid, button: r.RMouseButton, _: ?*anyopaque) callconv(.c) void {
    if (button == r.R_MOUSE_LEFT) bringToFront();
}

fn addTrayItem(text: []const u8, action: usize) r.Rid {
    const item = r.Rmenu_add_item(tray_menu, z(text));
    r.Rmenu_item_set_clicked_callback(item, onTrayItem, @ptrFromInt(action));
    return item;
}

/// The tooltip and the menu (what changes shows the next time it opens).
fn refreshTray(waiting: usize, busy: usize) void {
    if (tray == r.R_INVALID_ID) return;
    r.Rtray_set_tooltip(tray, if (waiting == 0 and busy == 0)
        "Agent Studio"
    else
        fmtZ("Agent Studio: {d} waiting for you, {d} running", .{ waiting, busy }));
    r.Rwidget_clear_children(tray_menu);
    // the chats that wait for the user, then the ones at work (to open them)
    var shown: usize = 0;
    for ([_]bool{ true, false }) |want_waiting| {
        for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
            if (!c.run.phase.busy() or c.run.phase.waiting() != want_waiting) continue;
            if (shown == 12) continue;
            shown += 1;
            const state: []const u8 = switch (c.run.phase) {
                .waiting_approval => "needs your approval",
                .waiting_answer => "has a question",
                else => "running",
            };
            _ = addTrayItem(fmtZ("{s}  ({s}, {s})", .{ firstLine(c.title, 40), ws.name, state }), chat_base + c.id);
        };
    }
    if (shown == 0) r.Rwidget_set_enabled(addTrayItem("No chat at work", @intFromEnum(TrayAction.show)), r.R_FALSE);
    _ = r.Rmenu_add_separator(tray_menu);
    const hk_lbl = hotkey.label();
    _ = addTrayItem(if (hk_lbl.len > 0) fmtZ("Open Entrance  ({s})", .{hk_lbl}) else "Open Entrance", @intFromEnum(TrayAction.entrance));
    const hk_item = addTrayItem("Global Hotkey", @intFromEnum(TrayAction.hotkey_toggle));
    r.Rmenu_item_set_checkable(hk_item, r.R_TRUE);
    r.Rmenu_item_set_checked(hk_item, @intFromBool(prefs.value.global_hotkey));
    const notif = addTrayItem("Notifications", @intFromEnum(TrayAction.notifications));
    r.Rmenu_item_set_checkable(notif, r.R_TRUE);
    r.Rmenu_item_set_checked(notif, @intFromBool(prefs.value.notifications));
    const spell = addTrayItem("Spell check", @intFromEnum(TrayAction.spell_check));
    r.Rmenu_item_set_checkable(spell, r.R_TRUE);
    r.Rmenu_item_set_checked(spell, @intFromBool(prefs.value.spell_check));
    _ = addTrayItem("User Guide", @intFromEnum(TrayAction.guide));
    _ = addTrayItem("Show Agent Studio", @intFromEnum(TrayAction.show));
    _ = addTrayItem("Quit", @intFromEnum(TrayAction.quit));
}

fn onTrayItem(_: r.Rid, user_data: ?*anyopaque) callconv(.c) void {
    const action = @intFromPtr(user_data);
    if (action >= chat_base) {
        bringToFront();
        if (mirror.chat(@intCast(action - chat_base))) |c| openChat(c);
        return;
    }
    switch (@as(TrayAction, @enumFromInt(action))) {
        .show => bringToFront(),
        .entrance => {
            bringToFront();
            openEntrance(false);
        },
        .guide => {
            bringToFront();
            openUserGuide();
        },
        .hotkey_toggle => {
            prefs.value.global_hotkey = !prefs.value.global_hotkey;
            prefs.save();
            if (prefs.value.global_hotkey) hotkey.start() else hotkey.stop();
            toast(r.R_TOAST_INFO, if (prefs.value.global_hotkey) "Global Entrance hotkey enabled" else "Global Entrance hotkey disabled");
            updateTaskbar();
        },
        .notifications => {
            prefs.value.notifications = !prefs.value.notifications;
            prefs.save();
            toast(r.R_TOAST_INFO, if (prefs.value.notifications) "Desktop notifications on" else "Desktop notifications off");
            updateTaskbar();
        },
        .spell_check => {
            prefs.value.spell_check = !prefs.value.spell_check;
            prefs.save();
            if (w_prompt != r.R_INVALID_ID) r.Rtext_editor_set_spell_check(w_prompt, @intFromBool(prefs.value.spell_check));
            toast(r.R_TOAST_INFO, if (prefs.value.spell_check) "Prompt spell check on" else "Prompt spell check off");
            updateTaskbar();
        },
        // as the close button: asks first when chats are at work
        .quit => {
            bringToFront();
            r.Rwindow_close(window);
        },
        _ => {},
    }
}

// ---------------------------------------------------------------------------
//  Closing the window while chats work
// ---------------------------------------------------------------------------

var close_confirmed = false;
var close_asking = false;

/// The window's close button (and Alt+F4): asks first when chats are not idle.
fn onCloseWindow(_: r.Rid, _: ?*anyopaque) callconv(.c) c_int {
    if (close_confirmed) return closeNow();
    for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
        if (c.run.phase.busy()) {
            // (the question waits for the next tick: not inside the close)
            if (!close_asking) {
                close_asking = true;
                later(onAskClose);
            }
            return r.R_FALSE;
        }
    };
    return closeNow();
}

/// The window closes: the app ends with it. (With a tray icon, Raven would
/// keep running without a window: the icon goes and the loop is told to end.)
fn closeNow() c_int {
    saveDrafts();
    hotkey.stop();
    if (tray != r.R_INVALID_ID) {
        r.Rtray_destroy(tray);
        tray = r.R_INVALID_ID;
    }
    r.Rquit(0);
    return r.R_TRUE;
}

fn onAskClose(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    defer close_asking = false;
    var list: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
        if (!c.run.phase.busy()) continue;
        count += 1;
        if (count > 6) continue;
        const state: []const u8 = if (c.run.phase.waiting()) "waiting for you" else "running";
        list.print(tmp, "\n  - {s} ({s}, {s})", .{ firstLine(c.title, 50), ws.name, state }) catch {};
    };
    if (count == 0) {
        // they ended while the question waited
        close_confirmed = true;
        r.Rwindow_close(window);
        return;
    }
    if (count > 6) list.print(tmp, "\n  and {d} more", .{count - 6}) catch {};
    std.log.info("close asked with {d} chat(s) at work: confirming", .{count});
    const what: []const u8 = if (link.backend == .inproc)
        "They run inside this app: closing stops them."
    else
        "They go on in the server; open Agent Studio again to see them.";
    const text = fmtZ("{d} chat{s} still at work:{s}\n\n{s}\n\nClose anyway?", .{ count, if (count == 1) " is" else "s are", list.items, what });
    if (r.Rmessage_box(window, "Close Agent Studio?", text, r.R_MESSAGE_YES_NO) != r.R_MESSAGE_RESULT_YES) return;
    close_confirmed = true;
    r.Rwindow_close(window);
}

/// The chat of the last desktop notification: fallback when no tag is given.
var notified_chat: ?u32 = null;

fn closeChatNotification(chat_id: u32) void {
    r.Rnotification_close(fmtZ("chat.{d}", .{chat_id}));
}

fn onNotificationEvent(tag_ptr: ?[*:0]const u8, event: r.RNotificationEvent, action_ptr: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const tag = if (tag_ptr) |p| std.mem.span(p) else "";
    const act = if (action_ptr) |p| std.mem.span(p) else "";
    std.log.info("notification event={d} tag={s} action={s}", .{ event, tag, act });
    if (event == r.R_NOTIFICATION_ACTION_INVOKED) {
        if (std.mem.startsWith(u8, act, "allow.") or std.mem.startsWith(u8, act, "deny.")) {
            const allow = std.mem.startsWith(u8, act, "allow.");
            const rest = act[if (allow) "allow.".len else "deny.".len ..];
            const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return;
            const chat_id: u32 = @intCast(parseIndex(rest[0..dot]) orelse return);
            const idx: u32 = @intCast(parseIndex(rest[dot + 1 ..]) orelse return);
            _ = link.send(.{ .approve = .{ .chat = chat_id, .index = idx, .decision = if (allow) .allow else .deny } });
            closeChatNotification(chat_id);
            toast(r.R_TOAST_INFO, if (allow) "Approved from notification" else "Denied from notification");
            return;
        }
        if (std.mem.startsWith(u8, act, "open.")) {
            if (parseIndex(act["open.".len..])) |id| {
                bringToFront();
                if (mirror.chat(@intCast(id))) |c| openChat(c);
                return;
            }
        }
    }
    if (event == r.R_NOTIFICATION_ACTIVATED) {
        bringToFront();
        if (std.mem.startsWith(u8, tag, "chat.")) {
            if (parseIndex(tag["chat.".len..])) |id| {
                if (mirror.chat(@intCast(id))) |c| {
                    openChat(c);
                    return;
                }
            }
        }
        if (notified_chat) |id| if (mirror.chat(id)) |c| openChat(c);
    }
}

/// Events after this one happened while we watched (set by the hello).
var live_seq: u64 = 0;

/// A desktop notification when a chat finishes or waits for the user, unless
/// the user is already looking at it; the taskbar button flashes too when
/// the window is in the background.
fn notifyRun(c: *const Chat, before: protocol.RunPhase, after: protocol.RunPhase) void {
    if (after == before) return;
    if (before == .waiting_approval and after != .waiting_approval) {
        closeChatNotification(c.id);
    }
    const what: []const u8, const urgency: r.RNotificationUrgency = switch (after) {
        .waiting_approval => .{ "Needs your approval", r.R_NOTIFICATION_NORMAL },
        .waiting_answer => .{ "Has a question for you", r.R_NOTIFICATION_NORMAL },
        // a subagent's end is its parent's business, not the user's
        .idle => if (c.parent != 0) return else .{
            if ((if (c.last_prompt) |p| p.stopped else false) or c.run.prompt.stopped) "Stopped" else "Finished",
            r.R_NOTIFICATION_NORMAL,
        },
        else => return,
    };
    const active = r.Rwindow_is_active(window) != 0 and r.Rwindow_is_minimized(window) == 0;
    if (active and visible(c.id)) return;
    const ws_name = if (mirror.workspace(c.workspace)) |ws| ws.name else "";
    notified_chat = c.id;
    std.log.info("notify: chat {d} {s}{s}", .{ c.id, what, if (prefs.value.notifications) "" else " (notifications off)" });
    if (prefs.value.notifications) {
        const tag = fmtZ("chat.{d}", .{c.id});
        const title = fmtZ("{s}", .{firstLine(c.title, 60)});
        const body = if (after == .waiting_approval and c.glance.len > 0)
            fmtZ("{s}{s}{s}\n{s}", .{ what, if (ws_name.len > 0) "  ·  " else "", ws_name, firstLine(c.glance, 120) })
        else
            fmtZ("{s}{s}{s}", .{ what, if (ws_name.len > 0) "  ·  " else "", ws_name });
        var acts: [3]r.RNotificationAction = undefined;
        var act_count: c_int = 0;
        if (after == .waiting_approval) {
            if (c.glance_approve) |idx| {
                acts[0] = .{ .id = fmtZ("allow.{d}.{d}", .{ c.id, idx }), .label = "Allow once" };
                acts[1] = .{ .id = fmtZ("deny.{d}.{d}", .{ c.id, idx }), .label = "Deny" };
                acts[2] = .{ .id = fmtZ("open.{d}", .{c.id}), .label = "Open" };
                act_count = 3;
            }
        }
        const desc: r.RNotificationDesc = .{
            .size = @sizeOf(r.RNotificationDesc),
            .tag = tag,
            .title = title,
            .body = body,
            .urgency = urgency,
            .actions = if (act_count > 0) &acts[0] else null,
            .action_count = act_count,
            .window = window,
        };
        _ = r.Rnotification_show_desc(&desc);
    }
    if (!active) _ = r.Rwindow_request_attention(window, 0);
}

// ---------------------------------------------------------------------------
//  Away: runs go on in the server while the app is closed
// ---------------------------------------------------------------------------

/// The chat we told the server we looked at (until its mark goes).
var seen_asked: u32 = 0;

/// The chat on screen, the window in front: seen. The server takes its
/// unread mark away (for every app connected to it).
fn markSeen() void {
    const c = cur orelse return;
    if (!c.unread) {
        if (seen_asked == c.id) seen_asked = 0;
        return;
    }
    if (seen_asked == c.id) return;
    if (r.Rwindow_is_active(window) == 0 or r.Rwindow_is_minimized(window) != 0) return;
    if (link.send(.{ .chat_seen = .{ .chat = c.id } }) != 0) {
        seen_asked = c.id;
        closeChatNotification(c.id);
    }
}

/// After a (re)connection, once caught up: what happened while the app was
/// away (the catch-up's events notify nothing one by one).
var remind_pending = false;
/// The chats that waited, and those unread, before the (re)connection.
var known_waiting: std.ArrayList(u32) = .empty;
var known_unread: std.ArrayList(u32) = .empty;

fn noteKnown() void {
    known_waiting.clearRetainingCapacity();
    known_unread.clearRetainingCapacity();
    for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
        if (c.run.phase.waiting()) known_waiting.append(gpa, c.id) catch {};
        if (c.unread) known_unread.append(gpa, c.id) catch {};
    };
}

fn remindAway() void {
    var waiting: usize = 0;
    var finished: usize = 0;
    var first: ?*const Chat = null;
    for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
        if (c.run.phase.waiting() and std.mem.indexOfScalar(u32, known_waiting.items, c.id) == null) {
            waiting += 1;
            if (first == null) first = c;
        }
        if (c.unread and std.mem.indexOfScalar(u32, known_unread.items, c.id) == null) finished += 1;
    };
    if (waiting == 0 and finished == 0) return;
    const s1: []const u8 = if (finished == 1) "" else "s";
    const s2: []const u8 = if (waiting == 1) "s" else "";
    const text = if (waiting == 0)
        fmtZ("While you were away: {d} chat{s} finished.", .{ finished, s1 })
    else if (finished == 0)
        fmtZ("While you were away: {d} chat{s} wait{s} for you.", .{ waiting, if (waiting == 1) "" else "s", s2 })
    else
        fmtZ("While you were away: {d} chat{s} finished, {d} wait{s} for you.", .{ finished, s1, waiting, s2 });
    std.log.info("away: {d} finished, {d} waiting", .{ finished, waiting });
    // (longer than the others: it may be the first thing the app shows)
    toastFor(if (waiting > 0) r.R_TOAST_WARNING else r.R_TOAST_INFO, text, 8.0);
    // (in front: the toast and the sidebar say it; behind: the desktop too)
    const c = first orelse return;
    if (r.Rwindow_is_active(window) != 0 and r.Rwindow_is_minimized(window) == 0) return;
    notified_chat = c.id;
    const more = if (waiting > 1) fmtZ("  ·  and {d} more", .{waiting - 1}) else "";
    if (prefs.value.notifications) _ = r.Rnotification_show(
        fmtZ("{s}", .{firstLine(c.title, 60)}),
        fmtZ("{s}{s}", .{ if (c.run.phase == .waiting_approval) "Needs your approval" else "Has a question for you", more }),
        r.R_NOTIFICATION_NORMAL,
    );
    _ = r.Rwindow_request_attention(window, 0);
}

fn onEvent(ev: protocol.Event, before: protocol.RunPhase, now: f64, sidebar: *bool) void {
    // the Running page, while it is on screen
    if (panel_page == 6 and r.Rwidget_get_visibility(w_panel) == r.R_VISIBLE) switch (ev) {
        .run_status, .task_updated, .watch_updated, .chat_added, .chat_removed, .chat_renamed, .workspace_removed => rebuildRunning(),
        else => {},
    };
    if (board_on) switch (ev) {
        .run_status, .chat_glance, .chat_unread, .chat_added, .chat_removed, .chat_renamed, .chat_named, .workspace_removed, .inbox_item, .inbox_removed, .inbox_stats, .workspace_inbox, .goal_updated, .goal_removed, .routine_updated, .routine_removed => board_dirty = true,
        else => {},
    };
    switch (ev) {
        .chat_glance => {},
        .workspace_added, .chat_added => sidebar.* = true,
        .task_updated => |x| if (cur) |c| if (c.id == x.chat) rebuildTasks(),
        .chat_tasks_auto => |x| if (cur) |c| if (c.id == x.chat) rebuildTasks(),
        .chat_plan_mode => |x| if (cur) |c| if (c.id == x.chat) updatePlanBar(),
        .chat_perm_mode => |x| if (cur) |c| if (c.id == x.chat) syncPermPicker(),
        .chat_todos => |x| if (cur) |c| if (c.id == x.chat) updatePlanBar(),
        .chat_queue => |x| if (cur) |c| if (c.id == x.chat) rebuildQueue(),
        .chat_request => {},
        .chat_worktree => |x| if (cur) |c| if (c.id == x.chat) {
            rebuildWorktree();
            // (made or removed: the Files panel shows the folder it is in now)
            filesForCurrent(false);
        },
        .chat_side => |x| if (cur) |c| if (c.id == x.chat) rebuildSide(),
        .watch_updated => |x| if (cur) |c| if (c.id == x.chat) rebuildTasks(),
        .watch_record => |x| if (cur) |c| if (c.id == x.chat) rebuildTasks(),
        .workspace_renamed => {
            sidebar.* = true;
            updateHeader();
        },
        .workspace_configured, .worker_status => updateHeader(),
        .master_triggers => fillEditBar(),
        .chat_context, .chat_report_parent => {},
        .memory_setting, .dream_setting => if (panel_page == 5) memorySyncSwitch(),
        .inbox_item, .inbox_removed, .inbox_stats => updateBoardBadge(),
        .workspace_inbox => {
            updateBoardBadge();
            if (edit_open) fillEditBar();
        },
        .goal_updated, .goal_removed, .routine_updated, .routine_removed => {},
        .group_policies => if (panel_page == 7) policyRebuild(),
        .alert_setting => if (panel_page == 7) alertSyncForm(),
        .teams_setting => if (panel_page == 7) teamsSyncForm(),
        .followup_updated, .followup_removed => {
            updateBoardBadge();
            if (board_on) rebuildBoardToday();
        },
        .followup_fired => |x| {
            const k: []const u8 = switch (x.kind) {
                .reminder => "Reminder",
                .waiting_on => "Waiting On",
                .promised => "Promised",
            };
            const body = if (x.person.len > 0) fmtZ("{s} ({s}): {s}", .{ k, x.person, x.title }) else fmtZ("{s}: {s}", .{ k, x.title });
            toast(r.R_TOAST_INFO, body);
            if (prefs.value.notifications) _ = r.Rnotification_show(z(k), body, r.R_NOTIFICATION_NORMAL);
            updateBoardBadge();
            if (board_on) rebuildBoardToday();
        },
        .model_policy => if (panel_page == 7) modelPolicySyncForm(),
        .stt_setting => if (panel_page == 7) sttSyncForm(),
        .budget_alert => |x| {
            const body = fmtZ("Soft {s} spend guardrail reached: ${d:.2} / ${d:.2}", .{ x.period, x.spent, x.limit });
            toast(r.R_TOAST_WARNING, body);
            if (prefs.value.notifications) _ = r.Rnotification_show("Spend Guardrail", body, r.R_NOTIFICATION_NORMAL);
            if (panel_page == 7) modelPolicySyncForm();
        },
        .workspace_meta, .chat_moved => {
            sidebar.* = true;
            updateHeader();
            updateEntranceBar();
            if (edit_open) fillEditBar();
        },
        // (agentctl unattended; no panel shows it yet)
        .unattended_setting => {},
        .chat_unread => sidebar.* = true,
        .workspace_removed, .chat_removed => {
            sidebar.* = true;
            // the chat on screen is gone: another one opens (onPoll)
            if (cur) |c| if (mirror.chat(c.id) == null) {
                cur = null;
                vlClear();
                r.Rwidget_clear_children(w_nav);
                r.Rlabel_set_text(w_title, "");
                r.Rlabel_set_text(w_subtitle, "");
                edit_open = false;
                r.Rwidget_set_visibility(w_edit, r.R_COLLAPSED);
            };
        },
        .chat_renamed => |x| {
            sidebar.* = true;
            if (visible(x.chat)) updateHeader();
        },
        .chat_named => |x| {
            sidebar.* = true;
            if (visible(x.chat)) updateHeader();
        },
        .message_added => |x| if (visible(x.chat)) {
            const c = cur.?;
            if (x.index == 0 or x.index != vl.slots.items.len) {
                // the first message replaces the empty state (or the list
                // is out of step: start it again)
                rebuildChat();
                return;
            }
            // (its row is built now if it is in view: the list follows the end)
            vlUpdate();
            updateHeader();
            if (x.msg == .user) {
                nav_cur = c.promptCount() - 1;
                rebuildNav();
                // the user's own prompt: back to the end
                scrollToEnd();
            }
        },
        // (the list stays at the end while it follows it: vlUpdate)
        .text_delta => |x| if (visible(x.chat)) refreshRow(x.index),
        .thinking_delta => |x| if (visible(x.chat)) refreshRow(x.index),
        .thinking_done => |x| if (visible(x.chat)) refreshRow(x.index),
        .tool_updated => |x| if (visible(x.chat)) refreshRow(x.index),
        .ask_updated => |x| if (visible(x.chat)) refreshRow(x.index),
        .run_status => |x| {
            const c = mirror.chat(x.chat) orelse return;
            c.run_at = now;
            const after = x.status.phase;
            if (before.busy() != after.busy() or before.waiting() != after.waiting()) sidebar.* = true;
            if (!visible(x.chat)) return;
            showRunStatus(c);
            refreshStats();
            if (after != before and after.waiting()) {
                // the card that waits for the user: into view
                scrollToEnd();
                if (demo_auto) {
                    if (after == .waiting_answer) _ = r.Rtimer_create(2.0, r.R_FALSE, onDemoAnswer, null);
                    if (after == .waiting_approval) _ = r.Rtimer_create(1.5, r.R_FALSE, onDemoApprove, null);
                }
            }
        },
        .mcp_secrets => rebuildMcp(),
        .mcp_servers => {
            rebuildMcp();
            refreshStats();
            if (panel_page == 2) rebuildPerm();
        },
        .permissions => {
            rebuildPerm();
            // (a trusted host is a rule)
            if (panel_page == 3) rebuildSsh();
        },
        .ssh_hosts => {
            if (panel_page == 3) rebuildSsh();
            filesPlaces();
        },
    }
}

/// The new chat of a chat_create / workspace_create of ours: open it.
var open_on_reply: u32 = 0;
/// The workspace being made gets its edit bar (a remote server: type its folder).
var open_edit_on_reply = false;

fn onReply(rep: protocol.Reply) void {
    if (sshReply(rep)) return;
    if (memoryReply(rep)) return;
    if (toolsReply(rep)) return;
    if (entranceAndPaletteReply(rep)) return;
    if (rep.id == edit_req and edit_req != 0) {
        edit_req = 0;
        if (rep.ok) {
            editHint("Saved.", false);
        } else {
            const why: []const u8 = if (std.mem.eql(u8, rep.err, "NotAFolder"))
                "That folder does not exist on the server's computer."
            else if (std.mem.eql(u8, rep.err, "EmptyName"))
                "The name cannot be empty."
            else if (std.mem.eql(u8, rep.err, "NameTaken"))
                "Another chat has that name."
            else if (std.mem.eql(u8, rep.err, "BadName"))
                "A name: a lowercase letter, then up to 31 of a-z, 0-9, _ and -."
            else
                rep.err;
            editHint(why, true);
        }
        return;
    }
    if (rep.id == skills_req and skills_req != 0) {
        skills_req = 0;
        onSkillsReply(rep);
        return;
    }
    if (rep.id == wt_req and wt_req != 0) {
        wt_req = 0;
        onWorktreeReply(rep);
        return;
    }
    if (rep.id == output_req and output_req != 0) {
        output_req = 0;
        onOutputReply(rep);
        return;
    }
    if (rep.id == mcp_secret_req and mcp_secret_req != 0) {
        mcp_secret_req = 0;
        const hint = find("mcp.secret.hint");
        if (rep.ok) {
            // (the value is not kept here)
            r.Rtext_input_set_text(find("mcp.secret.value"), "");
            r.Rtext_input_set_text(find("mcp.secret.name"), "");
            r.Rlabel_set_text(hint, "Done. A server that uses it starts again with it.");
            _ = r.Rwidget_set_attribute(hint, "Color", "#3DD68C");
        } else {
            r.Rlabel_set_text(hint, z(rep.err));
            _ = r.Rwidget_set_attribute(hint, "Color", "#F2A7AE");
        }
        return;
    }
    if (rep.id == mcp_add_req and mcp_add_req != 0) {
        mcp_add_req = 0;
        const hint = find("mcp.new.hint");
        if (rep.ok) {
            r.Rtext_input_set_text(find("mcp.new.name"), "");
            r.Rtext_input_set_text(find("mcp.new.cmd"), "");
            r.Rtext_input_set_text(find("mcp.new.env"), "");
            r.Rlabel_set_text(hint, "Added. It starts with the agent of a workspace.");
            _ = r.Rwidget_set_attribute(hint, "Color", "#3DD68C");
        } else {
            const why: []const u8 = if (std.mem.eql(u8, rep.err, "NameTaken")) "That name is taken." else if (std.mem.eql(u8, rep.err, "BadName")) "The name: letters, digits, - and _ only." else if (std.mem.eql(u8, rep.err, "BadEnvName")) "A variable: NAME or NAME=FROM (letters, digits and _)." else rep.err;
            r.Rlabel_set_text(hint, z(why));
            _ = r.Rwidget_set_attribute(hint, "Color", "#F2A7AE");
        }
        return;
    }
    if (!rep.ok) {
        std.log.warn("request {d} failed: {s}", .{ rep.id, rep.err });
        toast(r.R_TOAST_ERROR, fmtZ("The server refused: {s}", .{rep.err}));
        return;
    }
    if (rep.id == mem_review_req and mem_review_req != 0) {
        mem_review_req = 0;
        const c = mirror.chat(rep.chat orelse return) orelse return;
        openChat(c);
        if (!sendPrompt(c, "/memory review", &.{})) toast(r.R_TOAST_WARNING, "Not sent: the server is not connected.");
        return;
    }
    if (rep.id == open_on_reply) {
        open_on_reply = 0;
        const c = mirror.chat(rep.chat orelse return) orelse return;
        openChat(c);
        r.Rwidget_focus(w_prompt);
        if (open_edit_on_reply) {
            open_edit_on_reply = false;
            if (!edit_open) onEditToggle(0, null, null);
            r.Rwidget_focus(find("edit.ws.root"));
        }
        if (demo_prompt_pending) {
            demo_prompt_pending = false;
            _ = r.Rtimer_create(0.5, r.R_FALSE, onDemo, null);
        }
    }
}

// ---------------------------------------------------------------------------
//  Prompt navigator
// ---------------------------------------------------------------------------

/// The prompts of the chat on screen (their indices in the messages), all
/// of them: valid until the next call.
var prompt_list: std.ArrayList(usize) = .empty;

fn promptRows() []usize {
    prompt_list.clearRetainingCapacity();
    const c = cur orelse return prompt_list.items;
    for (c.messages.items, 0..) |m, i| {
        if (m == .user) prompt_list.append(gpa, i) catch break;
    }
    return prompt_list.items;
}

/// A dash per prompt; more than the rail has room for: the ones around the
/// current prompt (the window moves with it; each dash's tooltip has its number).
fn rebuildNav() void {
    r.Rwidget_clear_children(w_nav);
    const c = cur orelse return;
    const prompts = promptRows();
    var view_h: f32 = 0;
    r.Rwidget_get_rect(w_scroll, null, null, null, &view_h);
    // (12 per dash; the arrows and the margins take the rest)
    const room: usize = if (view_h > 140) @intFromFloat((view_h - 80) / 12) else 20;
    var first: usize = 0;
    var last: usize = prompts.len;
    if (prompts.len > room) {
        first = @min(nav_cur -| room / 2, prompts.len - room);
        last = first + room;
    }
    for (prompts[first..last], first..) |mi, k| {
        const text = c.messages.items[mi].user.text;
        _ = r.Rwidget_add_child(w_nav, build(fmtZ(
            "<NavDash Action=\"nav.go.{d}\" Tip=\"{d}. {s}\" Active=\"{}\"/>",
            .{ k, k + 1, esc(firstLine(text, 90)), k == nav_cur },
        )));
    }
}

fn onRebuildNav(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    rebuildNav();
}

fn jumpToPrompt(k: usize) void {
    const prompts = promptRows();
    if (k >= prompts.len or prompts[k] >= vl.slots.items.len) return;
    vl.follow = false;
    r.Rscroll_box_set_offset(w_scroll, 0, @max(0, contentTop(prompts[k]) - 12));
    // (its rows are built now; their heights are measured at the next ticks
    // and the view keeps the prompt where it is)
    vlUpdate();
    nav_cur = k;
    later(onRebuildNav);
}

/// The last prompt whose top is above the first lines of the view.
fn promptAtScroll() usize {
    const prompts = promptRows();
    var k_cur: usize = 0;
    for (prompts, 0..) |mi, k| {
        if (mi < vl.slots.items.len and vlTop(mi) <= 80) k_cur = k;
    }
    return k_cur;
}

fn onNavPrev(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const prompts = promptRows();
    var target: ?usize = null;
    for (prompts, 0..) |mi, k| {
        if (mi < vl.slots.items.len and vlTop(mi) < -4) target = k;
    }
    jumpToPrompt(target orelse 0);
}

/// F12: Raven's widget inspector, beside the window (shown / hidden).
fn onInspector(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const shown = r.Rwindow_is_inspector_shown(window) != 0;
    r.Rwindow_set_inspector(window, if (shown) r.R_FALSE else r.R_TRUE);
    // the inspector takes the keyboard when it opens: F12 there hides it too
    const inspector = r.Rwindow_get_inspector(window);
    if (inspector != r.R_INVALID_ID) r.Rwindow_register_shortcut(inspector, r.R_KEY_F12, 0, "debug.inspector");
    std.log.info("inspector {s}", .{if (shown) "hidden" else "shown"});
}

fn onNavNext(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const prompts = promptRows();
    for (prompts, 0..) |mi, k| {
        if (mi < vl.slots.items.len and vlTop(mi) > 20) {
            jumpToPrompt(k);
            return;
        }
    }
    r.Rscroll_box_scroll_to_end(w_scroll);
}

/// Follows the scrolling of the user: the dash of the prompt in view lights up.
fn onNavPoll(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    if (c.promptCount() == 0) return;
    const k = promptAtScroll();
    if (k != nav_cur) {
        nav_cur = k;
        rebuildNav();
    }
}

// ---------------------------------------------------------------------------
//  Sidebar
// ---------------------------------------------------------------------------

var show_archived_ws = false;

fn rebuildSidebar() void {
    r.Rwidget_clear_children(w_sidebar);
    r.Rbutton_set_text(find("ws.archived.btn"), if (show_archived_ws) "Hide" else "Arch");
    for (mirror.workspaces.items) |ws| {
        if (ws.archived and !show_archived_ws) continue;
        // (in-process: the Files panel's own server serves these folders)
        files.setRoot(ws.id, ws.root);
        const base_name = if (ws.master)
            fmtZ("{s}  (HQ)", .{ws.name})
        else if (!std.ascii.eqlIgnoreCase(ws.group, "default"))
            fmtZ("{s}  [{s}]", .{ ws.name, ws.group })
        else
            ws.name;
        const name = if (ws.archived) fmtZ("{s} (arch)", .{base_name}) else base_name;
        _ = r.Rwidget_add_child(w_sidebar, build(fmtZ(
            "<WorkspaceRow Title=\"{s}\" Action=\"ws.toggle.{d}\" Open=\"{}\" Count=\"{d}\"/>",
            .{ esc(name), ws.id, ws.open, ws.chats.items.len },
        )));
        if (!ws.open) continue;
        // the user's chats, each followed by its subagents (indented)
        for (ws.chats.items) |c| {
            if (c.parent == 0 or mirror.chat(c.parent) == null) addChatRow(ws, c, 0);
        }
    }
}

fn addChatRow(ws: *const protocol.Workspace, c: *const Chat, depth: usize) void {
    _ = r.Rwidget_add_child(w_sidebar, build(fmtZ(
        "<ChatRow Title=\"{s}\" Action=\"chat.open.{d}\" Active=\"{}\" Running=\"{}\" Waiting=\"{}\" Unread=\"{}\" Indent=\"{d}\"/>",
        .{ esc(if (c.name.len > 0) fmtZ("@{s}  {s}", .{ c.name, firstLine(c.title, 34 -| depth * 3 -| c.name.len -| 3) }) else firstLine(c.title, 34 -| depth * 3)), c.id, cur == c, c.run.phase.busy(), c.run.phase.waiting(), c.unread and cur != c, 16 + depth * 16 },
    )));
    if (depth >= 4) return;
    for (ws.chats.items) |k| {
        if (k.parent == c.id) addChatRow(ws, k, depth + 1);
    }
}

fn onRebuildSidebar(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    rebuildSidebar();
}

// ---------------------------------------------------------------------------
//  Status: header pill, buttons, status bar, usage panel
// ---------------------------------------------------------------------------

fn setStatus(text: []const u8, running: bool) void {
    r.Rlabel_set_text(w_status, z(text));
    _ = r.Rwidget_set_attribute(w_status_pill, "Background", if (running) "#1E3A2D" else "#22252C");
    _ = r.Rwidget_set_attribute(w_status, "Color", if (running) "#3DD68C" else "#9BA1B0");
    r.Rwidget_set_enabled(w_send, r.R_TRUE);
    r.Rwidget_set_enabled(w_stop, if (running) r.R_TRUE else r.R_FALSE);
    r.Rbutton_set_text(w_send, if (running) "Queue" else "Send");
    r.Rtext_editor_set_placeholder(w_prompt, if (running)
        (if (prefs.value.enter_sends) "Tell the agent more while it works: it reads this after its current step (Enter to queue)" else "Tell the agent more while it works: it reads this after its current step (Ctrl+Enter to queue)")
    else if (prefs.value.enter_sends)
        "Ask the agent... (Enter to send, Shift+Enter for a new line)"
    else
        "Ask the agent... (Ctrl+Enter to send)");
}

/// The messages sent while the agent works, not read yet, above the prompt box.
fn rebuildQueue() void {
    const box = find("queue.box");
    const list = find("queue.list");
    r.Rwidget_clear_children(list);
    const c = cur orelse {
        r.Rwidget_set_visibility(box, r.R_COLLAPSED);
        return;
    };
    if (c.queue.len == 0) {
        r.Rwidget_set_visibility(box, r.R_COLLAPSED);
        return;
    }
    r.Rwidget_set_visibility(box, r.R_VISIBLE);
    r.Rlabel_set_text(find("queue.title"), if (c.run.phase.busy())
        fmtZ("{d} queued: the agent reads {s} after its current step (a running command ends first)", .{ c.queue.len, if (c.queue.len == 1) "it" else "them" })
    else
        fmtZ("{d} queued, not sent: the run stopped. Send now, or Remove.", .{c.queue.len}));
    for (c.queue) |q| {
        const row = build(fmtZ("<QueuedRow Edit=\"queue.edit.{d}\" Remove=\"queue.rm.{d}\"/>", .{ q.id, q.id }));
        const first = q.text[0..@min(q.text.len, 300)];
        setLabel(row, "text", if (q.images.len > 0) fmtZ("{s}{s}  [{d} image(s)]", .{ first, if (first.len < q.text.len) "..." else "", q.images.len }) else fmtZ("{s}{s}", .{ first, if (first.len < q.text.len) "..." else "" }));
        _ = r.Rwidget_add_child(list, row);
    }
}

/// The last worktree request (its reply: a toast, or the diff opened).
var wt_req: u32 = 0;
var wt_req_action: ?types.WorktreeAction = null;
/// Discard was clicked once: a second click (within 5 s) does it.
var wt_discard_armed: f64 = -100;

/// The chat's worktree bar, and the header's Worktree button (a chat of
/// the user's that has not run tools yet).
fn rebuildWorktree() void {
    const box = find("wt.box");
    const btn = find("btn.worktree");
    const c = cur orelse {
        r.Rwidget_set_visibility(box, r.R_COLLAPSED);
        r.Rwidget_set_visibility(btn, r.R_COLLAPSED);
        return;
    };
    var ran_tools = false;
    for (c.messages.items) |m| {
        if (m == .tool) ran_tools = true;
    }
    const ws_root = if (mirror.workspace(c.workspace)) |ws| ws.root.len > 0 else false;
    r.Rwidget_set_visibility(btn, if (c.worktree == null and c.parent == 0 and c.kind == .normal and !ran_tools and ws_root) r.R_VISIBLE else r.R_COLLAPSED);
    const wt = c.worktree orelse {
        r.Rwidget_set_visibility(box, r.R_COLLAPSED);
        return;
    };
    r.Rwidget_set_visibility(box, r.R_VISIBLE);
    const gone = wt.state == .discarded;
    for ([_][:0]const u8{ "wt.diff", "wt.update", "wt.merge", "wt.pr", "wt.discard" }) |name| {
        r.Rwidget_set_visibility(find(name), if (gone) r.R_COLLAPSED else r.R_VISIBLE);
    }
    const left_behind = !gone and wt.main_dirty > 0 and !wt.brought;
    r.Rwidget_set_visibility(find("wt.bring"), if (left_behind) r.R_VISIBLE else r.R_COLLAPSED);
    r.Rbutton_set_text(find("wt.pr"), if (wt.pr_url.len > 0) "View PR" else "Open PR");
    r.Rbutton_set_text(find("wt.discard"), "Discard");
    r.Rlabel_set_text(find("wt.text"), if (gone)
        fmtZ("Worktree removed (branch {s}). {s}", .{ wt.branch, wt.note })
    else
        fmtZ("Worktree · {s} · {d} ahead, {d} behind {s} · {d} not committed{s}{s}{s}{s}", .{
            wt.branch,                                                                                                                      wt.ahead,
            wt.behind,                                                                                                                      wt.base,
            wt.dirty,                                                                                                                       if (wt.state == .merged) " · merged" else "",
            if (left_behind) fmtZ(" · the main checkout's {d} uncommitted file(s) are not here", .{wt.main_dirty}) else "", if (wt.note.len > 0) " · " else "",
            wt.note,
        }));
}

fn worktreeSend(action: types.WorktreeAction) void {
    const c = cur orelse return;
    wt_req_action = action;
    wt_req = link.send(.{ .worktree_action = .{ .chat = c.id, .action = action } });
    if (action == .diff) toast(r.R_TOAST_INFO, "Getting the diff from the server...");
}

fn onWorktreeReply(rep: protocol.Reply) void {
    const action = wt_req_action;
    wt_req_action = null;
    if (!rep.ok) {
        toast(r.R_TOAST_WARNING, z(if (rep.output.len > 0) rep.output else rep.err));
        return;
    }
    if (action) |a| if (a == .diff) {
        if (rep.output.len == 0) {
            toast(r.R_TOAST_INFO, "Worktree has no changes against its base.");
            return;
        }
        const wt_title = if (cur) |c|
            if (c.worktree) |wt| fmtZ("Worktree diff ({s})", .{wt.branch}) else "Worktree diff"
        else
            "Worktree diff";
        openDiffPatchTab(wt_title, rep.output);
        return;
    };
    if (rep.output.len > 0) toast(r.R_TOAST_INFO, z(rep.output));
}

/// `text` in a temporary file, opened with the system's program for it.
fn openTextFile(name: []const u8, text: []const u8) void {
    var tbuf: [260]u16 = undefined;
    const tlen = GetTempPathW(tbuf.len, &tbuf);
    if (tlen == 0 or tlen > tbuf.len) return;
    const dir = std.unicode.utf16LeToUtf8Alloc(tmp, tbuf[0..tlen]) catch return;
    const path = std.fmt.allocPrintSentinel(tmp, "{s}{s}", .{ dir, name }, 0) catch return;
    if (r.Rfile_write(path, text.ptr, text.len) == 0) {
        toast(r.R_TOAST_WARNING, "It could not be written to a temporary file.");
        return;
    }
    const wpath = std.unicode.utf8ToUtf16LeAllocZ(tmp, path) catch return;
    _ = ShellExecuteW(nativeWindow(), std.unicode.utf8ToUtf16LeStringLiteral("open"), wpath, null, null, 1);
}

fn onWtCreate(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    wt_req_action = null;
    wt_req = link.send(.{ .worktree_create = .{ .chat = c.id } });
    toast(r.R_TOAST_INFO, "Making the worktree...");
}
fn onWtDiff(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    worktreeSend(.diff);
}
fn onWtUpdate(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    worktreeSend(.update);
}
fn onWtMerge(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    worktreeSend(.merge);
}
fn onWtBring(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    worktreeSend(.bring);
}
fn onWtPr(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    // opened already: its page
    if (c.worktree) |wt| if (wt.pr_url.len > 0) {
        const wpath = std.unicode.utf8ToUtf16LeAllocZ(tmp, wt.pr_url) catch return;
        _ = ShellExecuteW(nativeWindow(), std.unicode.utf8ToUtf16LeStringLiteral("open"), wpath, null, null, 1);
        return;
    };
    worktreeSend(.pr);
    toast(r.R_TOAST_INFO, "Pushing the branch...");
}
fn onWtDiscard(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const now = r.Rget_time();
    if (now - wt_discard_armed > 5.0) {
        wt_discard_armed = now;
        r.Rbutton_set_text(find("wt.discard"), "Click again: remove it");
        return;
    }
    wt_discard_armed = -100;
    worktreeSend(.discard);
}

/// The side questions (/btw) of the chat and their answers.
fn rebuildSide() void {
    const box = find("side.box");
    r.Rwidget_clear_children(box);
    const c = cur orelse {
        r.Rwidget_set_visibility(box, r.R_COLLAPSED);
        return;
    };
    r.Rwidget_set_visibility(box, if (c.side.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
    for (c.side) |s| {
        const row = build(fmtZ("<SideAnswer Close=\"side.close.{d}\"/>", .{s.id}));
        const model = models[@min(s.model, models.len - 1)].name;
        setLabel(row, "q", if (s.state == .done)
            fmtZ("Side question ({s}, ${d:.4}, not part of the chat): {s}", .{ model, s.cost, s.question })
        else
            fmtZ("Side question ({s}): {s}", .{ model, s.question }));
        setLabel(row, "a", switch (s.state) {
            .answering => "Answering...",
            .done => s.answer,
            .failed => fmtZ("No answer: {s}", .{s.answer}),
        });
        _ = r.Rwidget_add_child(box, row);
    }
}

/// A queued message's images (base64), attached to the next prompt again.
fn queuedImagesBack(imgs: []const types.Image) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(images.Attached) = .empty;
    for (imgs) |img| {
        const raw = a.alloc(u8, std.base64.standard.Decoder.calcSizeForSlice(img.data) catch continue) catch continue;
        std.base64.standard.Decoder.decode(raw, img.data) catch continue;
        const att = images.fromBytes(a, raw) catch |err| {
            attachError(err, "A queued image");
            continue;
        };
        list.append(a, att) catch {};
    }
    addAttachments(list.items);
}

fn onCompanion(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    open_on_reply = link.send(.{ .companion_create = .{ .chat = c.id } });
}

fn onQueueNow(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    if (c.queue.len > 0) _ = link.send(.{ .queue_send_now = .{ .chat = c.id } });
}

/// The prompt box sees its keys here first: Enter sends (unless the setting
/// says Ctrl+Enter); Shift+Enter is a new line (the editor's own Enter).
/// Ctrl+Enter always sends (the window's shortcut). Keys that go to an input
/// method while it composes arrive as another key, not Enter.
fn onPromptKey(_: r.Rid, event: ?*const r.REvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    // "/" at the start: the commands and skills are proposed (once the editor has it)
    if (e.type_ == r.R_EVENT_TEXT and e.codepoint == '/') {
        const text = std.mem.span(r.Rtext_editor_get_text(w_prompt) orelse "");
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            requestSkills();
            _ = r.Rtimer_create(0.0, r.R_FALSE, onSlashTyped, null);
        }
        return r.R_FALSE;
    }
    if (e.type_ != r.R_EVENT_KEY_DOWN) return r.R_FALSE;
    // the list of proposals is open: Enter (and Tab) take one, they do not send
    if (r.Rtext_editor_is_completing(w_prompt) != 0) return r.R_FALSE;
    // Ctrl+V with an image (and no text) on the clipboard: attached
    if (e.key == r.R_KEY_V and (e.modifiers & (r.R_MOD_SHIFT | r.R_MOD_CTRL | r.R_MOD_ALT | r.R_MOD_SUPER)) == r.R_MOD_CTRL and images.clipboardHasImage()) {
        if (e.repeat == 0) pasteImages();
        return r.R_TRUE;
    }
    if (e.key != r.R_KEY_ENTER and e.key != r.R_KEY_KP_ENTER) return r.R_FALSE;
    if (!prefs.value.enter_sends) return r.R_FALSE;
    const mods = e.modifiers & (r.R_MOD_SHIFT | r.R_MOD_CTRL | r.R_MOD_ALT | r.R_MOD_SUPER);
    if (mods != 0) return r.R_FALSE;
    // (held down: one send, not one per repeat)
    if (e.repeat == 0) onSend(0, null, null);
    return r.R_TRUE;
}

// ---------------------------------------------------------------------------
//  "/" in the prompt: the slash commands and the workspace's skills
// ---------------------------------------------------------------------------

const SlashItem = struct { name: []const u8, detail: []const u8 };

/// The commands the server knows in a prompt.
const slash_commands = [_]SlashItem{
    .{ .name = "btw", .detail = "a side question, answered apart while the agent works" },
    .{ .name = "worktree", .detail = "work in a git worktree of its own (before the chat starts)" },
    .{ .name = "compact", .detail = "summarize the chat: a smaller context" },
    .{ .name = "plan", .detail = "plan mode: explore, propose, change nothing" },
    .{ .name = "plan off", .detail = "leave plan mode" },
    .{ .name = "memory", .detail = "the notes across chats" },
    .{ .name = "memory review", .detail = "check the notes against the chats and files" },
    .{ .name = "memory reload", .detail = "read the notes again" },
    .{ .name = "remember", .detail = "save a note: what to remember" },
    .{ .name = "skills", .detail = "the skills found, and why some are not used" },
    .{ .name = "models", .detail = "the models of the server" },
    .{ .name = "hooks", .detail = "the hooks that run" },
};

/// The skills of a workspace (skills_list), kept a while.
var slash_skills: []const SlashItem = &.{};
var slash_skills_ws: u32 = 0;
var slash_skills_at: f64 = -1000;
var skills_req: u32 = 0;

fn requestSkills() void {
    const c = cur orelse return;
    const now = r.Rget_time();
    if (c.workspace == slash_skills_ws and now - slash_skills_at < 30) return;
    slash_skills_at = now;
    skills_req = link.send(.{ .skills_list = .{ .workspace = c.workspace } });
}

fn onSkillsReply(rep: protocol.Reply) void {
    if (!rep.ok) return;
    const S = struct { name: []const u8 = "", description: []const u8 = "", source: []const u8 = "", user: bool = true };
    const list = std.json.parseFromSliceLeaky([]const S, gpa, rep.output, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
    var out: std.ArrayList(SlashItem) = .empty;
    for (list) |s| {
        if (!s.user) continue;
        // (short: the list is as wide as its longest line)
        var d = s.description[0..@min(s.description.len, 40)];
        while (d.len > 0 and d.len < s.description.len and (d[d.len - 1] & 0xC0) == 0x80) d = d[0 .. d.len - 1];
        out.append(gpa, .{ .name = s.name, .detail = std.fmt.allocPrint(gpa, "skill: {s}{s}", .{ std.mem.trimEnd(u8, d, " "), if (d.len < s.description.len) "..." else "" }) catch "" }) catch return;
    }
    slash_skills = out.items;
    if (cur) |c| slash_skills_ws = c.workspace;
    // the list is open: it has them now
    if (r.Rtext_editor_is_completing(w_prompt) != 0) r.Rtext_editor_show_completions(w_prompt);
}

fn onSlashTyped(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    r.Rtext_editor_show_completions(w_prompt);
}

/// The editor asks for proposals: `prefix` is the word before the caret (its
/// last part: a name with "-" or a space is several words to it). Each
/// proposal is what replaces that word.
fn onPromptComplete(editor: r.Rid, prefix_c: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const prefix = std.mem.span(prefix_c orelse "");
    const text = std.mem.span(r.Rtext_editor_get_text(editor) orelse "");
    if (text.len == 0 or text[0] != '/' or std.mem.indexOfAny(u8, text, "\r\n") != null) return;
    // what is typed of the name, up to the caret (at the end: a word is being typed)
    const typed = text[1..];
    if (typed.len < prefix.len or !std.mem.endsWith(u8, typed, prefix)) return;
    const head = typed.len - prefix.len;
    inline for (.{ &slash_commands, &slash_skills }) |list| {
        for (list.*) |it| {
            if (it.name.len <= typed.len or !std.ascii.startsWithIgnoreCase(it.name, typed)) continue;
            r.Rtext_editor_add_completion(editor, z(it.name[head..]), z(it.detail));
        }
    }
}

/// The key hints under the prompt box, after the setting.
fn showKeyHints() void {
    r.Rlabel_set_text(find("keys.hint"), if (prefs.value.enter_sends)
        "Enter send  ·  Shift+Enter new line  ·  Esc stop  ·  Alt+Up/Down prompts"
    else
        "Ctrl+Enter send  ·  Esc stop  ·  Alt+Up/Down prompts");
}

/// The key hints, only when they fit whole in the room the prompt bar's
/// buttons leave (a narrow window, the right panel open: hidden).
var key_hints_shown = true;
fn fitKeyHints() void {
    var room: f32 = 0;
    var need: f32 = 0;
    r.Rwidget_get_rect(w_hint_box, null, null, &room, null);
    r.Rwidget_get_desired_size(w_hint, &need, null);
    const show = need <= room;
    if (show == key_hints_shown) return;
    key_hints_shown = show;
    r.Rwidget_set_visibility(w_hint, if (show) r.R_VISIBLE else r.R_HIDDEN);
}

/// The agent waits for the user: the prompt box sends a reply.
fn setWaitingStatus(status: []const u8, placeholder: [:0]const u8) void {
    r.Rlabel_set_text(w_status, z(status));
    _ = r.Rwidget_set_attribute(w_status_pill, "Background", "#3A3220");
    _ = r.Rwidget_set_attribute(w_status, "Color", "#F5B83D");
    r.Rwidget_set_enabled(w_send, r.R_TRUE);
    r.Rwidget_set_enabled(w_stop, r.R_TRUE);
    r.Rbutton_set_text(w_send, "Reply");
    r.Rtext_editor_set_placeholder(w_prompt, placeholder);
}

fn showRunStatus(c: *const Chat) void {
    rebuildQueue();
    rebuildWorktree();
    rebuildSide();
    const s = c.run;
    switch (s.phase) {
        .idle => setStatus("Idle", false),
        .waiting_answer => setWaitingStatus(s.label, if (std.mem.indexOf(u8, s.label, "a form of") != null)
            "Fill the form above (or Decline it, or Stop the run)"
        else
            "Answer the questions above, or type a reply here (it answers all of them)"),
        .waiting_approval => setWaitingStatus(s.label, "Approve or deny above, or type what the agent should do instead (it denies the call)"),
        else => setStatus(s.label, true),
    }
}

const grid_rows = [_][]const u8{ "Input", "Cache read", "Cache write", "Output", "Total", "Cost", "Time" };
const grid_cols = [_][]const u8{ "Last turn", "Prompt", "Chat" };

fn buildUsageGrid() void {
    var x: std.ArrayList(u8) = .empty;
    x.appendSlice(tmp, "<Grid Columns=\"1,auto,auto,auto\" Spacing=\"10\">") catch return;
    for (grid_cols, 0..) |c, ci| {
        x.print(tmp, "<Label Text=\"{s}\" TextSize=\"11\" Color=\"#7D8190\" TextAlign=\"Right\" Slot.Row=\"0\" Slot.Column=\"{d}\"/>", .{ c, ci + 1 }) catch return;
    }
    for (grid_rows, 0..) |name, ri| {
        const strong = ri == 4 or ri == 5;
        x.print(tmp, "<Label Text=\"{s}\" TextSize=\"12\" Color=\"{s}\" Slot.Row=\"{d}\" Slot.Column=\"0\"/>", .{ name, if (strong) "#FFFFFF" else "#B8BCC8", ri + 1 }) catch return;
        for (0..grid_cols.len) |ci| {
            x.print(tmp, "<Label Name=\"g.{d}.{d}\" Text=\"-\" TextSize=\"12\" TextAlign=\"Right\" Color=\"{s}\" Slot.Row=\"{d}\" Slot.Column=\"{d}\"/>", .{ ri, ci, if (strong) "#FFFFFF" else "#B8BCC8", ri + 1, ci + 1 }) catch return;
        }
    }
    x.appendSlice(tmp, "</Grid>") catch return;
    _ = r.Rwidget_add_child(find("u.grid.host"), build(z(x.items)));
}

fn setGridColumn(col: usize, u: ?types.Usage, cost: f64, unknown: bool, seconds: f64) void {
    const vals = [_][:0]const u8{
        if (u) |v| fmtZ("{f}", .{tok(v.input)}) else "-",
        if (u) |v| fmtZ("{f}", .{tok(v.cache_read)}) else "-",
        if (u) |v| fmtZ("{f}", .{tok(v.cache_write)}) else "-",
        if (u) |v| fmtZ("{f}", .{tok(v.output)}) else "-",
        if (u) |v| fmtZ("{f}", .{tok(v.total())}) else "-",
        // (short: the columns are narrow)
        if (u == null) "-" else if (!unknown) fmtZ("{f}", .{money(cost)}) else if (cost == 0) "?" else fmtZ("{f}+?", .{money(cost)}),
        if (u != null) fmtZ("{f}", .{secs(seconds)}) else "-",
    };
    for (vals, 0..) |v, ri| {
        const w = find(fmtZ("g.{d}.{d}", .{ ri, col }));
        if (w != r.R_INVALID_ID) r.Rlabel_set_text(w, v);
    }
}

/// Everything that shows numbers: status bar, usage panel.
fn refreshStats() void {
    const c = cur orelse return;
    const s = c.run;
    const live = s.phase.busy();
    // the model that runs, or ran last (else the one picked for the next prompt)
    const mi: usize = if (live) s.model else if (c.last_turn) |t| t.model else selectedModel();
    const m = models[@min(mi, models.len - 1)];
    const ctx = mirror.contextTokens(c);
    const frac = @as(f64, @floatFromInt(ctx)) / @as(f64, @floatFromInt(m.context));

    // status bar
    r.Rprogress_bar_set_value(find("s.ctx.bar"), @floatCast(@min(frac, 1.0)));
    r.Rlabel_set_text(find("s.ctx"), fmtZ("{d:.1}%  ·  {f} / {f}", .{ frac * 100, tok(ctx), tok(m.context) }));

    // the server's times, plus the time since it sent them
    // offline: nothing new is known, the clocks stop where they were
    const now = if (conn_status == .offline) offline_at else r.Rget_time();
    const dt = @max(now - c.run_at, 0);
    const t_prompt = s.prompt_elapsed + dt;
    const t_turn = if (s.turn != 0) s.turn_elapsed + dt else 0;
    if (live) {
        switch (s.phase) {
            .waiting_answer => r.Rlabel_set_text(find("s.turn"), fmtZ("Waiting for your answers  ·  {f}", .{secs(s.wait_elapsed + dt)})),
            .waiting_approval => r.Rlabel_set_text(find("s.turn"), fmtZ("Waiting for your approval  ·  {f}", .{secs(s.wait_elapsed + dt)})),
            else => r.Rlabel_set_text(find("s.turn"), fmtZ("Turn {d}  ·  {f}  ·  running", .{ c.turns + 1, secs(t_turn) })),
        }
        r.Rlabel_set_text(find("s.prompt"), fmtZ("Prompt  ·  {f}  ·  {d} turns  ·  {s}", .{ secs(t_prompt), s.prompt.turns, costText(s.prompt.cost, s.prompt.cost_unknown) }));
    } else {
        if (c.last_turn) |t| {
            r.Rlabel_set_text(find("s.turn"), fmtZ("Last turn  ·  {f}  ·  {f} tok  ·  {s}", .{ secs(t.llm_seconds + t.tool_seconds), tok(t.usage.total()), turnCostText(t) }));
        } else r.Rlabel_set_text(find("s.turn"), "Last turn  ·  -");
        if (c.last_prompt) |p| {
            r.Rlabel_set_text(find("s.prompt"), fmtZ("Last prompt  ·  {f}  ·  {d} turns  ·  {s}", .{ secs(p.seconds), p.turns, costText(p.cost, p.cost_unknown) }));
        } else r.Rlabel_set_text(find("s.prompt"), "Last prompt  ·  -");
    }
    r.Rlabel_set_text(find("s.chat"), if (c.side_cost > 0)
        fmtZ("Chat  ·  {d} turns  ·  {f} tok  ·  {s} (side questions ${d:.4})", .{ c.turns, tok(c.usage.total()), costText(c.totalCost(), c.cost_unknown), c.side_cost })
    else
        fmtZ("Chat  ·  {d} turns  ·  {f} tok  ·  {s}", .{ c.turns, tok(c.usage.total()), costText(c.cost, c.cost_unknown) }));

    // usage panel
    const u_gauge = find("u.ctx.gauge");
    if (u_gauge != r.R_INVALID_ID) r.Rchart_set_value(u_gauge, @min(frac * 100.0, 100.0));
    updateUsageCharts(c);
    r.Rlabel_set_text(find("u.ctx"), fmtZ("{f} of {f} tokens  ({d:.1}%)", .{ tok(ctx), tok(m.context), frac * 100 }));
    // a real model's last call: its total from the API, the parts estimated
    const real_turn: ?types.TurnInfo = if (c.last_turn) |t| (if (t.system_tokens > 0 and t.model < models.len and models[t.model].provider != .mock) t else null) else null;
    if (real_turn) |t| {
        r.Rlabel_set_text(find("u.ctx.detail"), fmtZ("System prompt ~{f}  ·  tool definitions ~{f} ({d} MCP servers)  ·  conversation ~{f}  (the parts are estimates; the total is the API's)", .{
            tok(t.system_tokens), tok(t.tools_tokens), mirror.mcpEnabledCount(), tok(t.context -| t.system_tokens -| t.tools_tokens),
        }));
    } else r.Rlabel_set_text(find("u.ctx.detail"), fmtZ("System prompt {f}  ·  tool definitions {f} ({d} MCP servers)  ·  conversation {f}", .{
        tok(types.system_tokens), tok(mirror.baseTokens() - types.system_tokens), mirror.mcpEnabledCount(), tok(c.history),
    }));
    if (c.last_turn) |t| setGridColumn(0, t.usage, t.cost, t.cost_kind == .unknown, t.llm_seconds + t.tool_seconds) else setGridColumn(0, null, 0, false, 0);
    if (live) {
        setGridColumn(1, s.prompt.usage, s.prompt.cost, s.prompt.cost_unknown, t_prompt);
    } else if (c.last_prompt) |p| setGridColumn(1, p.usage, p.cost, p.cost_unknown, p.seconds) else setGridColumn(1, null, 0, false, 0);
    setGridColumn(2, c.usage, c.totalCost(), c.cost_unknown, c.seconds);
    if (live) {
        r.Rlabel_set_text(find("u.live"), fmtZ("Running: turn {d} for {f}, prompt for {f}. \"Last turn\" is the last finished LLM call.", .{
            c.turns + 1, secs(t_turn), secs(t_prompt),
        }));
    } else r.Rlabel_set_text(find("u.live"), "");
    const effort = if (live) s.thinking else selectedThinking();
    r.Rlabel_set_text(find("u.model"), fmtZ("{s}  ·  thinking {s}  ·  {f} context", .{ m.name, effort.label(), tok(m.context) }));
    if (!m.priced and !m.cost_reported) {
        r.Rlabel_set_text(find("u.price"), "No price (models.json has none for this model): its calls are not counted in the costs.");
    } else if (!m.priced) {
        r.Rlabel_set_text(find("u.price"), "Cost as the API reports it for each call (no price in models.json for calls it says nothing of).");
    } else r.Rlabel_set_text(find("u.price"), fmtZ("Per million tokens: input ${d:.2}  ·  output ${d:.2}  ·  cache read ${d:.2}  ·  cache write ${d:.2}  ({s})", .{
        m.price_input,                                                                                                                                  m.price_output, m.price_cache_read, m.price_cache_write,
        if (m.provider == .mock) "mock prices" else if (m.cost_reported) "the cost the API reports is used; these when it reports none" else if (m.endpoint.len > 0 or m.provider == .custom) "models.json" else "list prices",
    }));
}

var usage_donut_chat: u32 = 0;
var usage_donut_total: u64 = std.math.maxInt(u64);
var usage_spark_chat: u32 = 0;
var usage_spark_turns: u32 = 0;

fn updateUsageCharts(c: *const Chat) void {
    const donut = find("u.tok.donut");
    const total = c.usage.total();
    if (donut != r.R_INVALID_ID and (c.id != usage_donut_chat or total != usage_donut_total)) {
        usage_donut_chat = c.id;
        usage_donut_total = total;
        r.Rchart_clear(donut);
        if (c.usage.input > 0) {
            const si = r.Rchart_add_slice(donut, "Input", @floatFromInt(c.usage.input));
            if (si >= 0) r.Rchart_set_slice_color(donut, si, 0.49, 0.36, 1.0, 1.0);
        }
        if (c.usage.cache_read > 0) {
            const si = r.Rchart_add_slice(donut, "Cache read", @floatFromInt(c.usage.cache_read));
            if (si >= 0) r.Rchart_set_slice_color(donut, si, 0.24, 0.84, 0.55, 1.0);
        }
        if (c.usage.cache_write > 0) {
            const si = r.Rchart_add_slice(donut, "Cache write", @floatFromInt(c.usage.cache_write));
            if (si >= 0) r.Rchart_set_slice_color(donut, si, 0.96, 0.72, 0.24, 1.0);
        }
        if (c.usage.output > 0) {
            const si = r.Rchart_add_slice(donut, "Output", @floatFromInt(c.usage.output));
            if (si >= 0) r.Rchart_set_slice_color(donut, si, 0.30, 0.64, 1.0, 1.0);
        }
        r.Rchart_set_center_text(donut, fmtZ("{f}", .{tok(total)}), "tokens");
    }
    const spark = find("u.cost.spark");
    if (spark != r.R_INVALID_ID) {
        if (c.id != usage_spark_chat) {
            usage_spark_chat = c.id;
            usage_spark_turns = 0;
            r.Rchart_clear(spark);
        }
        if (c.turns != usage_spark_turns) {
            usage_spark_turns = c.turns;
            if (c.last_turn) |t| r.Rchart_push_value(spark, @floatCast(t.cost), 32);
        }
    }
}

// ---------------------------------------------------------------------------
//  Right panel: usage, MCP, permissions
// ---------------------------------------------------------------------------

fn showPanel(page: c_int) void {
    const shown = r.Rwidget_get_visibility(w_panel) == r.R_VISIBLE;
    if (shown and panel_page == page) {
        r.Rwidget_set_visibility(w_panel, r.R_COLLAPSED);
        r.Rwidget_set_visibility(w_panel_sep, r.R_COLLAPSED);
        return;
    }
    panel_page = page;
    r.Rwidget_set_visibility(w_panel, r.R_VISIBLE);
    r.Rwidget_set_visibility(w_panel_sep, r.R_VISIBLE);
    r.Rswitcher_set_index(w_panel_pages, page);
    r.Rlabel_set_text(w_panel_title, switch (page) {
        0 => "Usage",
        1 => "MCP servers",
        2 => "Permissions",
        3 => "SSH hosts",
        4 => "Tasks",
        5 => "Memory",
        6 => "Running",
        else => "Toolbox & Alerts",
    });
    if (page == 3) rebuildSsh();
    if (page == 4) rebuildTasks();
    if (page == 5) memoryRefresh();
    if (page == 6) rebuildRunning();
    if (page == 7) toolsPanelRefresh();
}

fn onPanelTools(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(7);
}

fn onPanelRunning(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(6);
}

const RunEntry = struct {
    kind: enum { chat, task, watch },
    chat_id: u32,
    task_id: u32 = 0,
};
var w_run_tree: r.Rid = r.R_INVALID_ID;
var run_nodes: std.AutoHashMapUnmanaged(c_int, RunEntry) = .empty;
var run_menu: r.Rid = r.R_INVALID_ID;
var run_menu_entry: ?RunEntry = null;

fn onRunActivated(_: r.Rid, row: c_int, _: ?*anyopaque) callconv(.c) void {
    if (w_run_tree == r.R_INVALID_ID) return;
    const node = r.Rtree_table_get_row_node(w_run_tree, row);
    const entry = run_nodes.get(node) orelse return;
    if (mirror.chat(entry.chat_id)) |c| {
        showChatTab();
        openChat(c);
    }
}

fn onRunMenuItem(_: r.Rid, user: ?*anyopaque) callconv(.c) void {
    const entry = run_menu_entry orelse return;
    const act = @intFromPtr(user);
    if (act == 1) {
        if (mirror.chat(entry.chat_id)) |c| {
            showChatTab();
            openChat(c);
        }
    } else if (act == 2) {
        switch (entry.kind) {
            .chat => _ = link.send(.{ .stop = .{ .chat = entry.chat_id } }),
            .task => _ = link.send(.{ .task_stop = .{ .chat = entry.chat_id, .task = entry.task_id } }),
            .watch => {},
        }
    }
}

fn onRunMouse(_: r.Rid, event: ?*const r.REvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    if (e.type_ != r.R_EVENT_MOUSE_DOWN or e.button != r.R_MOUSE_RIGHT) return r.R_FALSE;
    const node = r.Rtree_table_get_selected_node(w_run_tree);
    run_menu_entry = run_nodes.get(node);
    const entry = run_menu_entry orelse return r.R_FALSE;
    if (run_menu == r.R_INVALID_ID) run_menu = r.Rwidget_create(r.R_WIDGET_MENU);
    r.Rwidget_clear_children(run_menu);
    const open_it = r.Rmenu_add_item(run_menu, "Open chat");
    r.Rmenu_item_set_icon(open_it, r.Ricon_get("open"), 0, 0, 1, 1, r.R_TRUE);
    r.Rmenu_item_set_clicked_callback(open_it, onRunMenuItem, @ptrFromInt(1));
    if (entry.kind == .chat or entry.kind == .task) {
        const stop_it = r.Rmenu_add_item(run_menu, if (entry.kind == .task) "Stop task" else "Stop chat");
        r.Rmenu_item_set_icon(stop_it, r.Ricon_get("stop"), 0, 0, 1, 1, r.R_TRUE);
        r.Rmenu_item_set_clicked_callback(stop_it, onRunMenuItem, @ptrFromInt(2));
    }
    r.Rmenu_open(run_menu, window, e.x, e.y);
    return r.R_TRUE;
}

/// The Running page: TreeTable grouped by workspace -> waiting/busy chats,
/// background tasks, and watches.
fn rebuildRunning() void {
    if (w_run_tree == r.R_INVALID_ID) return;
    r.Rtable_clear_rows(w_run_tree);
    run_nodes.clearRetainingCapacity();
    const now_ms = wallNow();
    var waiting: usize = 0;
    var busy: usize = 0;
    var tasks_n: usize = 0;
    var watches_n: usize = 0;

    for (mirror.workspaces.items) |ws| {
        var ws_wait: usize = 0;
        var ws_act: usize = 0;
        for (ws.chats.items) |c| {
            if (c.run.phase.busy()) {
                if (c.run.phase.waiting()) ws_wait += 1 else ws_act += 1;
            }
            for (c.tasks.items) |t| if (t.state == .running) {
                ws_act += 1;
            };
            for (c.watches.items) |wt| if (wt.state != .ended) {
                ws_act += 1;
            };
        }
        if (ws_wait == 0 and ws_act == 0) continue;
        const ws_node = r.Rtree_table_add_node(w_run_tree, 0, z(ws.name));
        r.Rtree_table_set_node_icon(w_run_tree, ws_node, r.Ricon_get("folder"));
        const ws_stat = if (ws_wait > 0 and ws_act > 0)
            fmtZ("{d} wait · {d} active", .{ ws_wait, ws_act })
        else if (ws_wait > 0)
            fmtZ("{d} waiting", .{ws_wait})
        else
            fmtZ("{d} active", .{ws_act});
        r.Rtree_table_set_node_cell(w_run_tree, ws_node, 1, ws_stat);
        r.Rtree_table_set_expanded(w_run_tree, ws_node, r.R_TRUE);

        // Waiting chats first, then busy chats, then tasks, then watches
        for ([_]bool{ true, false }) |want_wait| {
            for (ws.chats.items) |c| {
                if (!c.run.phase.busy() or c.run.phase.waiting() != want_wait) continue;
                if (want_wait) waiting += 1 else busy += 1;
                const prefix: []const u8 = if (c.parent != 0) "[sub] " else "";
                const n = r.Rtree_table_add_node(w_run_tree, ws_node, fmtZ("{s}{s}", .{ prefix, firstLine(c.title, 44) }));
                r.Rtree_table_set_node_icon(w_run_tree, n, r.Ricon_get(if (want_wait) "warning" else "play"));
                r.Rtree_table_set_node_cell(w_run_tree, n, 1, z(if (c.run.label.len > 0) c.run.label else if (want_wait) "Waiting" else "Running"));
                run_nodes.put(gpa, n, .{ .kind = .chat, .chat_id = c.id }) catch {};
            }
        }
        for (ws.chats.items) |c| {
            for (c.tasks.items) |t| {
                if (t.state != .running) continue;
                tasks_n += 1;
                const minutes = if (t.started > 0) @divTrunc(now_ms - t.started, 60_000) else 0;
                const cmd = t.command[0..@min(t.command.len, 42)];
                const n = r.Rtree_table_add_node(w_run_tree, ws_node, fmtZ("Task: {s}", .{cmd}));
                r.Rtree_table_set_node_icon(w_run_tree, n, r.Ricon_get("clock"));
                r.Rtree_table_set_node_cell(w_run_tree, n, 1, if (t.host.len > 0) fmtZ("{d}m · {s}", .{ minutes, t.host }) else fmtZ("{d}m", .{minutes}));
                run_nodes.put(gpa, n, .{ .kind = .task, .chat_id = c.id, .task_id = t.id }) catch {};
            }
            for (c.watches.items) |wt| {
                if (wt.state == .ended) continue;
                watches_n += 1;
                const n = r.Rtree_table_add_node(w_run_tree, ws_node, fmtZ("Watch: {s}", .{firstLine(wt.title, 40)}));
                r.Rtree_table_set_node_icon(w_run_tree, n, r.Ricon_get("eye"));
                r.Rtree_table_set_node_cell(w_run_tree, n, 1, if (wt.state == .paused) "paused" else "watching");
                run_nodes.put(gpa, n, .{ .kind = .watch, .chat_id = c.id }) catch {};
            }
        }
    }
    r.Rlabel_set_text(find("run.summary"), if (waiting + busy + tasks_n + watches_n == 0)
        "Nothing goes on by itself."
    else
        fmtZ("{d} waiting for you · {d} at work · {d} background tasks · {d} watches", .{ waiting, busy, tasks_n, watches_n }));
}

fn onPanelMemory(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(5);
}

// ---------------------------------------------------------------------------
//  The Memory panel: the notes of the current workspace (memory_list), and
//  the memory tool's cards (Undo)
// ---------------------------------------------------------------------------

/// What the server last said, in its own arena (reset at each list).
var mem_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var mem_list: ?types.MemoryList = null;
/// The workspace listed, and the requests in flight.
var mem_ws: u32 = 0;
/// The chat_create of "Review": its chat gets the prompt.
var mem_review_req: u32 = 0;

/// "Review": in a chat of its own (the pass reads other chats, and its
/// changes wait there).
fn memoryReview() void {
    const c = cur orelse return;
    mem_review_req = link.send(.{ .chat_create = .{ .workspace = c.workspace } });
}
var mem_list_req: u32 = 0;
var mem_save_req: u32 = 0;
var mem_get_req: u32 = 0;
var mem_remove_req: u32 = 0;
var mem_undo_req: u32 = 0;
var mem_batch_req: u32 = 0;
/// Selected note indices in `mem_list.notes` for batch move/promote/demote.
var mem_selected: std.ArrayList(usize) = .empty;
/// Destination workspace IDs matching `mem.batch.dst` (0 = "user" scope).
var mem_batch_targets: std.ArrayList(u32) = .empty;
/// The note being edited ("scope/name"), or none: the form adds one.
var mem_editing: ?[]const u8 = null;

fn memoryPanelShown() bool {
    return panel_page == 5 and r.Rwidget_get_visibility(w_panel) == r.R_VISIBLE;
}

/// Asks for the notes of the current workspace.
fn memoryRefresh() void {
    memorySyncSwitch();
    const c = cur orelse return;
    mem_ws = c.workspace;
    mem_list_req = link.send(.{ .memory_list = .{ .workspace = c.workspace } });
}

fn memorySyncSwitch() void {
    r.Rcheckbox_set_checked(find("mem.on"), if (mirror.memory_on) r.R_TRUE else r.R_FALSE);
    r.Rcombo_box_set_selected(find("mem.dream"), @intFromEnum(mirror.dream.mode));
}

/// The Dreams setting: its mode (the hours, chats and budget stay; agentctl
/// sets them).
fn memoryDreamMode(sender: r.Rid) void {
    const i = r.Rcombo_box_get_selected(sender);
    if (i < 0 or i > 2) return;
    var d = mirror.dream;
    d.mode = @enumFromInt(i);
    if (d.mode == mirror.dream.mode) return;
    _ = link.send(.{ .dream_set = d });
}

/// "Dream now": the hub makes the chat; it opens when it is there.
fn memoryDreamNow() void {
    const c = cur orelse return;
    if (!mirror.memory_on) return toast(r.R_TOAST_WARNING, "Memory is off: turn it on to dream.");
    open_on_reply = link.send(.{ .memory_dream = .{ .workspace = c.workspace } });
}

fn onMemoryChanged(workspace: u32) void {
    _ = workspace;
    // (a user note is every workspace's; a project's may be shared by two)
    if (memoryPanelShown()) memoryRefresh();
}

/// The workspace changed (another chat was opened): its notes.
fn memoryWorkspaceShown(ws: u32) void {
    if (memoryPanelShown() and ws != mem_ws) memoryRefresh();
}

fn memoryIsSelected(idx: usize) bool {
    for (mem_selected.items) |k| if (k == idx) return true;
    return false;
}

fn memoryUpdateBatchBar() void {
    const box = find("mem.batch.box");
    if (mem_selected.items.len == 0) {
        r.Rwidget_set_visibility(box, r.R_COLLAPSED);
        return;
    }
    r.Rwidget_set_visibility(box, r.R_VISIBLE);
    r.Rlabel_set_text(find("mem.batch.count"), fmtZ("{d} note{s} selected", .{ mem_selected.items.len, if (mem_selected.items.len == 1) "" else "s" }));
    const dst = find("mem.batch.dst");
    const prev_sel = r.Rcombo_box_get_selected(dst);
    r.Rcombo_box_clear_items(dst);
    mem_batch_targets.clearRetainingCapacity();
    _ = r.Rcombo_box_add_item(dst, "About you (user)");
    mem_batch_targets.append(gpa, 0) catch {};
    for (mirror.workspaces.items) |ws| {
        if (ws.archived) continue;
        _ = r.Rcombo_box_add_item(dst, fmtZ("Project: {s}", .{ws.name}));
        mem_batch_targets.append(gpa, ws.id) catch {};
    }
    const sel: c_int = if (prev_sel >= 0 and @as(usize, @intCast(prev_sel)) < mem_batch_targets.items.len) prev_sel else 0;
    r.Rcombo_box_set_selected(dst, sel);
}

fn memoryToggleSelect(idx: usize, on: bool) void {
    for (mem_selected.items, 0..) |k, pos| {
        if (k == idx) {
            if (!on) _ = mem_selected.orderedRemove(pos);
            memoryUpdateBatchBar();
            return;
        }
    }
    if (on) mem_selected.append(gpa, idx) catch {};
    memoryUpdateBatchBar();
}

fn memoryClearSelect() void {
    mem_selected.clearRetainingCapacity();
    memoryRebuild();
}

fn memoryBatchMove() void {
    const list = mem_list orelse return;
    if (mem_selected.items.len == 0) return;
    const dst_idx = r.Rcombo_box_get_selected(find("mem.batch.dst"));
    if (dst_idx < 0 or @as(usize, @intCast(dst_idx)) >= mem_batch_targets.items.len) return;
    const to_ws = mem_batch_targets.items[@intCast(dst_idx)];
    const to_scope: []const u8 = if (to_ws == 0) "user" else "project";
    var user_names: std.ArrayList([]const u8) = .empty;
    var proj_names: std.ArrayList([]const u8) = .empty;
    for (mem_selected.items) |idx| {
        if (idx >= list.notes.len) continue;
        const n = list.notes[idx];
        const copy = gpa.dupe(u8, n.name) catch continue;
        if (std.mem.eql(u8, n.scope, "user")) user_names.append(gpa, copy) catch {} else proj_names.append(gpa, copy) catch {};
    }
    if (user_names.items.len > 0) {
        mem_batch_req = link.send(.{ .memory_batch_move = .{
            .from_workspace = mem_ws,
            .from_scope = "user",
            .to_workspace = if (to_ws == 0) mem_ws else to_ws,
            .to_scope = to_scope,
            .names = user_names.items,
        } });
    }
    if (proj_names.items.len > 0) {
        mem_batch_req = link.send(.{ .memory_batch_move = .{
            .from_workspace = mem_ws,
            .from_scope = "project",
            .to_workspace = if (to_ws == 0) mem_ws else to_ws,
            .to_scope = to_scope,
            .names = proj_names.items,
        } });
    }
    mem_selected.clearRetainingCapacity();
    memoryUpdateBatchBar();
}

fn memoryRebuild() void {
    const list = mem_list orelse return;
    const lists = [_]r.Rid{ find("mem.user"), find("mem.project") };
    for (lists) |l| r.Rwidget_clear_children(l);
    var counts = [_]usize{ 0, 0 };
    for (list.notes, 0..) |n, i| {
        const k: usize = if (std.mem.eql(u8, n.scope, "user")) 0 else 1;
        counts[k] += 1;
        const from: []const u8 = if (n.chat == 0) "  ·  by you" else if (mirror.chat(std.math.cast(u32, n.chat) orelse 0) != null) fmtZ("  ·  chat {d}", .{n.chat}) else "  ·  a chat since removed";
        const sub = fmtZ("{s}  ·  {s}{s}{s}", .{ n.name, if (n.updated.len > 0) n.updated else "no date", from, if (n.has_body) "  ·  more in its body" else "" });
        _ = r.Rwidget_add_child(lists[k], build(fmtZ(
            "<MemoryRow Title=\"{s}\" Sub=\"{s}\" Tip=\"{s}\" Selected=\"{}\" Toggle=\"mem.sel.{d}\" HasChat=\"{}\" Open=\"mem.open.{d}\" Edit=\"mem.edit.{d}\" Remove=\"mem.remove.{d}\"/>",
            .{ esc(n.description), esc(sub), esc(fmtZ("{s}/{s}: {s}", .{ n.scope, n.name, n.description })), memoryIsSelected(i), i, n.chat != 0 and mirror.chat(std.math.cast(u32, n.chat) orelse 0) != null, i, i, i },
        )));
    }
    memoryUpdateBatchBar();
    for (lists, counts) |l, n| {
        if (n == 0) _ = r.Rwidget_add_child(l, build("<Label Text=\"None yet.\" TextSize=\"11\" Color=\"#6B7080\"/>"));
    }
    r.Rlabel_set_text(find("mem.count"), if (!mirror.memory_on)
        "Off: the agents keep no notes and read none."
    else
        fmtZ("{d} about you, {d} about this project.", .{ counts[0], counts[1] }));
    const problems = find("mem.problems");
    if (list.problems.len > 0) {
        var text: std.ArrayList(u8) = .empty;
        text.appendSlice(tmp, "Files that are not notes (they are left out):") catch {};
        for (list.problems) |p| text.print(tmp, "\n{s}", .{p}) catch {};
        r.Rlabel_set_text(problems, z(text.items));
        r.Rwidget_set_visibility(problems, r.R_VISIBLE);
    } else r.Rwidget_set_visibility(problems, r.R_COLLAPSED);
    r.Rlabel_set_text(find("mem.where"), fmtZ("On the server: {s} and {s}", .{ list.user_dir, list.project_dir }));
}

fn memoryNote(i: usize) ?types.MemoryNote {
    const list = mem_list orelse return null;
    if (i >= list.notes.len) return null;
    return list.notes[i];
}

fn memoryHint(text: []const u8, bad: bool) void {
    const hint = find("mem.new.hint");
    r.Rlabel_set_text(hint, z(text));
    _ = r.Rwidget_set_attribute(hint, "Color", if (bad) "#F2A7AE" else "#6B7080");
}

fn memoryShowForm(show: bool) void {
    r.Rwidget_set_visibility(find("mem.form"), if (show) r.R_VISIBLE else r.R_COLLAPSED);
}

fn memoryClearForm() void {
    mem_editing = null;
    inline for (.{ "mem.new.name", "mem.new.desc", "mem.new.body" }) |n| r.Rtext_input_set_text(find(n), "");
    r.Rwidget_set_enabled(find("mem.new.name"), r.R_TRUE);
    r.Rwidget_set_enabled(find("mem.new.scope"), r.R_TRUE);
    r.Rlabel_set_text(find("mem.form.title"), "ADD A NOTE");
    r.Rbutton_set_text(find("mem.new.save"), "Add");
    memoryHint("The description states the fact; the body says why.", false);
}

fn memoryEdit(i: usize) void {
    const n = memoryNote(i) orelse return;
    memoryClearForm();
    mem_editing = std.fmt.allocPrint(gpa, "{s}/{s}", .{ n.scope, n.name }) catch return;
    r.Rcombo_box_set_selected(find("mem.new.scope"), if (std.mem.eql(u8, n.scope, "user")) 0 else 1);
    r.Rtext_input_set_text(find("mem.new.name"), z(n.name));
    r.Rtext_input_set_text(find("mem.new.desc"), z(n.description));
    r.Rwidget_set_enabled(find("mem.new.name"), r.R_FALSE);
    r.Rwidget_set_enabled(find("mem.new.scope"), r.R_FALSE);
    r.Rlabel_set_text(find("mem.form.title"), fmtZ("EDIT {s}", .{n.name}));
    r.Rbutton_set_text(find("mem.new.save"), "Save");
    memoryShowForm(true);
    // its body: from its file
    if (n.has_body) {
        memoryHint("Reading its body...", false);
        mem_get_req = link.send(.{ .memory_get = .{ .workspace = mem_ws, .scope = gpa.dupe(u8, n.scope) catch return, .name = gpa.dupe(u8, n.name) catch return } });
    }
}

fn memorySave() void {
    const text = struct {
        fn of(name: [*:0]const u8) []const u8 {
            return std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(find(name)) orelse ""), " \t");
        }
    }.of;
    const c = cur orelse return;
    const name = text("mem.new.name");
    const desc = text("mem.new.desc");
    if (name.len == 0) return memoryHint("A name, please: lower case letters, digits and -.", true);
    if (desc.len == 0) return memoryHint("The fact, please, in one line.", true);
    const scope: []const u8 = if (r.Rcombo_box_get_selected(find("mem.new.scope")) == 0) "user" else "project";
    mem_save_req = link.send(.{ .memory_put = .{
        .workspace = c.workspace,
        .scope = scope,
        .name = gpa.dupe(u8, name) catch return,
        .description = gpa.dupe(u8, desc) catch return,
        .body = gpa.dupe(u8, text("mem.new.body")) catch return,
    } });
    memoryHint("Saving...", false);
}

fn memoryRemove(i: usize) void {
    const n = memoryNote(i) orelse return;
    if (r.Rmessage_box(window, "Remove this note?", fmtZ("{s}/{s}: {s}\n\nThe agents will not know it any more.", .{ n.scope, n.name, n.description }), r.R_MESSAGE_YES_NO) != r.R_MESSAGE_RESULT_YES) return;
    mem_remove_req = link.send(.{ .memory_delete = .{ .workspace = mem_ws, .scope = gpa.dupe(u8, n.scope) catch return, .name = gpa.dupe(u8, n.name) catch return } });
}

/// The body of a note's file: what comes after its fields.
fn memoryBodyOf(file: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, file, "---") orelse return "";
    const end = std.mem.indexOfPos(u8, file, start + 3, "\n---") orelse return "";
    const after = std.mem.indexOfScalarPos(u8, file, end + 4, '\n') orelse return "";
    return std.mem.trim(u8, file[after..], " \t\r\n");
}

fn memoryReply(rep: protocol.Reply) bool {
    if (rep.id == mem_list_req and mem_list_req != 0) {
        mem_list_req = 0;
        if (rep.memory) |list| {
            _ = mem_arena.reset(.retain_capacity);
            mem_selected.clearRetainingCapacity();
            // (the reply is in a scratch arena: copied)
            const line = protocol.encode(mem_arena.allocator(), list) catch return true;
            mem_list = protocol.decode(types.MemoryList, mem_arena.allocator(), line) catch null;
            memoryRebuild();
        }
        return true;
    }
    if (rep.id == mem_save_req and mem_save_req != 0) {
        mem_save_req = 0;
        if (rep.ok) {
            memoryClearForm();
            memoryShowForm(false);
        } else memoryHint(if (std.mem.eql(u8, rep.err, "BadRequest")) "The server could not save it." else rep.err, true);
        return true;
    }
    if (rep.id == mem_get_req and mem_get_req != 0) {
        mem_get_req = 0;
        if (rep.ok) {
            r.Rtext_input_set_text(find("mem.new.body"), z(memoryBodyOf(rep.output)));
            memoryHint("Change what you need.", false);
        } else memoryHint("Its body could not be read.", true);
        return true;
    }
    if (rep.id == mem_remove_req and mem_remove_req != 0) {
        mem_remove_req = 0;
        if (!rep.ok) toast(r.R_TOAST_ERROR, fmtZ("The note was not removed: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == mem_undo_req and mem_undo_req != 0) {
        mem_undo_req = 0;
        if (!rep.ok) toast(r.R_TOAST_ERROR, fmtZ("Undo did not work: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == mem_batch_req and mem_batch_req != 0) {
        mem_batch_req = 0;
        if (rep.ok) {
            toast(r.R_TOAST_SUCCESS, if (rep.output.len > 0) rep.output else "Moved selected notes.");
            memoryRefresh();
        } else toast(r.R_TOAST_ERROR, fmtZ("Move failed: {s}", .{rep.err}));
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
//  Tools / WorkBuddy Panel: Personal Toolbox (zero-token runner), Alerts & Group Policies
// ---------------------------------------------------------------------------

const ToolUiItem = struct {
    scope: []const u8 = "global",
    name: []const u8 = "",
    description: []const u8 = "",
    runtime: []const u8 = "python",
    risk: []const u8 = "exec",
    parameters: []const u8 = "",
};

const ToolParamDef = struct {
    key: []const u8,
    kind: []const u8,
};

var tools_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var tools_items: std.ArrayList(ToolUiItem) = .empty;
var tools_param_defs: std.ArrayList(ToolParamDef) = .empty;
var tools_active_idx: ?usize = null;
var tools_list_req: u32 = 0;
var tools_run_req: u32 = 0;
var tools_op_req: u32 = 0;
var alert_test_req: u32 = 0;
var alert_sec_req: u32 = 0;
var teams_auth_start_req: u32 = 0;
var teams_auth_poll_req: u32 = 0;
var teams_poll_req: u32 = 0;
var teams_test_req: u32 = 0;
var m365_prep_req: u32 = 0;
var stt_req: u32 = 0;
var stt_triage_mode: bool = false;
var teams_device_code: []const u8 = "";

fn toolsPanelRefresh() void {
    const ws_id: u32 = if (cur) |c| c.workspace else 0;
    tools_list_req = link.send(.{ .toolbox_list = .{ .workspace = ws_id } });
    alertSyncForm();
    policyRebuild();
    teamsSyncForm();
    modelPolicySyncForm();
    sttSyncForm();
}

fn toolsRebuild() void {
    const list = find("tools.list");
    r.Rwidget_clear_children(list);
    for (tools_items.items, 0..) |it, i| {
        const local = !std.mem.eql(u8, it.scope, "global");
        const meta = fmtZ("{s} · {s} · {s}", .{ if (local) "local" else "global", it.runtime, it.risk });
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<ToolboxRow Title=\"{s}\" Meta=\"{s}\" Desc=\"{s}\" Local=\"{}\" Run=\"tools.open.{d}\" Promote=\"tools.promote.{d}\" Export=\"tools.export.{d}\"/>",
            .{ esc(it.name), esc(meta), esc(firstLine(it.description, 120)), local, i, i, i },
        )));
    }
    r.Rlabel_set_text(find("tools.count"), if (tools_items.items.len == 0)
        "No registered tools yet. Register one from a chat or via agentctl toolbox register."
    else
        fmtZ("{d} tool{s} available (zero-token execution).", .{ tools_items.items.len, if (tools_items.items.len == 1) "" else "s" }));
}

fn toolsOpenRunner(idx: usize) void {
    if (idx >= tools_items.items.len) return;
    tools_active_idx = idx;
    const it = tools_items.items[idx];
    r.Rwidget_set_visibility(find("tools.run.box"), r.R_VISIBLE);
    r.Rlabel_set_text(find("tools.run.title"), fmtZ("RUN: {s} ({s})", .{ it.name, it.runtime }));
    r.Rlabel_set_text(find("tools.run.status"), "");
    r.Rwidget_set_visibility(find("tools.run.out"), r.R_COLLAPSED);

    const fields = find("tools.run.fields");
    r.Rwidget_clear_children(fields);
    tools_param_defs.clearRetainingCapacity();

    // Parse JSON Schema `parameters.properties` into dynamic form inputs.
    var parsed_props = false;
    if (it.parameters.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, tmp, it.parameters, .{})) |p| {
            if (p.value == .object) {
                if (p.value.object.get("properties")) |props_val| {
                    if (props_val == .object and props_val.object.count() > 0) {
                        var pit = props_val.object.iterator();
                        var k: usize = 0;
                        while (pit.next()) |kv| : (k += 1) {
                            const key = tools_arena.allocator().dupe(u8, kv.key_ptr.*) catch continue;
                            var kind: []const u8 = "string";
                            var desc: []const u8 = "";
                            if (kv.value_ptr.* == .object) {
                                if (kv.value_ptr.object.get("type")) |tv| if (tv == .string) {
                                    kind = tools_arena.allocator().dupe(u8, tv.string) catch "string";
                                };
                                if (kv.value_ptr.object.get("description")) |dv| if (dv == .string) {
                                    desc = dv.string;
                                };
                            }
                            tools_param_defs.append(gpa, .{ .key = key, .kind = kind }) catch continue;
                            _ = r.Rwidget_add_child(fields, build(fmtZ(
                                "<ToolParamField InputName=\"tp.{d}\" Label=\"{s} ({s})\" Placeholder=\"{s}\"/>",
                                .{ k, esc(key), esc(kind), esc(if (desc.len > 0) desc else key) },
                            )));
                            parsed_props = true;
                        }
                    }
                }
            }
        } else |_| {}
    }
    const raw = find("tools.run.raw");
    r.Rwidget_set_visibility(raw, if (parsed_props) r.R_COLLAPSED else r.R_VISIBLE);
    if (!parsed_props) r.Rtext_input_set_text(raw, "{}");
}

fn toolsExec() void {
    const idx = tools_active_idx orelse return;
    if (idx >= tools_items.items.len) return;
    const it = tools_items.items[idx];
    const ws_id: u32 = if (cur) |c| c.workspace else 0;
    var args_json: []const u8 = "{}";
    if (tools_param_defs.items.len > 0) {
        var obj: std.ArrayList(u8) = .empty;
        obj.append(tmp, '{') catch {};
        var first = true;
        for (tools_param_defs.items, 0..) |pd, k| {
            const w = r.Rwidget_find(find("tools.run.fields"), fmtZ("tp.{d}", .{k}));
            const val = std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(w) orelse ""), " \t\r\n");
            if (val.len == 0) continue;
            if (!first) obj.append(tmp, ',') catch {};
            first = false;
            obj.print(tmp, "{f}:", .{std.json.fmt(pd.key, .{})}) catch {};
            if (std.mem.eql(u8, pd.kind, "boolean") and (std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "false"))) {
                obj.appendSlice(tmp, val) catch {};
            } else if ((std.mem.eql(u8, pd.kind, "integer") or std.mem.eql(u8, pd.kind, "number")) and (std.fmt.parseFloat(f64, val) catch null) != null) {
                obj.appendSlice(tmp, val) catch {};
            } else {
                obj.print(tmp, "{f}", .{std.json.fmt(val, .{})}) catch {};
            }
        }
        obj.append(tmp, '}') catch {};
        args_json = obj.items;
    } else {
        const raw = inputText("tools.run.raw");
        if (raw.len > 0) args_json = raw;
    }
    r.Rlabel_set_text(find("tools.run.status"), "Running...");
    tools_run_req = link.send(.{ .toolbox_run = .{
        .workspace = ws_id,
        .name = gpa.dupe(u8, it.name) catch return,
        .args_json = gpa.dupe(u8, args_json) catch "{}",
    } });
}

fn alertSyncForm() void {
    const cfg = mirror.alerts;
    r.Rcheckbox_set_checked(find("alert.enabled"), if (cfg.enabled) r.R_TRUE else r.R_FALSE);
    r.Rtext_input_set_text(find("alert.webhook"), z(cfg.webhook_url));
    r.Rtext_input_set_text(find("alert.tg.chat"), z(cfg.telegram_chat_id));
}

fn alertSave() void {
    var cfg = mirror.alerts;
    cfg.enabled = r.Rcheckbox_is_checked(find("alert.enabled")) != 0;
    cfg.webhook_url = inputText("alert.webhook");
    cfg.telegram_chat_id = inputText("alert.tg.chat");
    _ = link.send(.{ .alert_set = cfg });
    r.Rlabel_set_text(find("alert.hint"), "Alert settings saved.");
}

fn alertTest() void {
    r.Rlabel_set_text(find("alert.hint"), "Sending test alert...");
    alert_test_req = link.send(.{ .alert_test = .{ .message = "Test alert from Agent Studio UI" } });
}

fn alertSecretSave() void {
    const sel = r.Rcombo_box_get_selected(find("alert.sec.key"));
    const key: []const u8 = if (sel == 1) "alert:TELEGRAM_BOT_TOKEN" else "alert:WEBHOOK_TOKEN";
    const val = inputText("alert.sec.val");
    alert_sec_req = link.send(.{ .alert_secret_set = .{ .key = key, .value = val } });
}

fn policyRebuild() void {
    const list = find("policy.list");
    r.Rwidget_clear_children(list);
    if (mirror.group_policies.len == 0) {
        _ = r.Rwidget_add_child(list, build("<Label Text=\"No custom isolation group policies yet.\" TextSize=\"11\" Color=\"#6B7080\"/>"));
        return;
    }
    for (mirror.group_policies) |p| {
        const allow = if (p.allowed_providers.len > 0) std.mem.join(tmp, ", ", p.allowed_providers) catch "" else "all providers";
        const bridge = if (p.bridge_groups.len > 0) std.mem.join(tmp, ", ", p.bridge_groups) catch "" else "none";
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<GroupPolicyRow Title=\"Group: {s}\" Detail=\"Allow: {s}  ·  Bridge: {s}\"/>",
            .{ esc(p.group), esc(allow), esc(bridge) },
        )));
    }
}

fn splitCsvUi(raw: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, ',');
    while (it.next()) |piece| {
        const t = std.mem.trim(u8, piece, " \t\r\n");
        if (t.len > 0) out.append(tmp, t) catch {};
    }
    return out.items;
}

fn policySave() void {
    const grp = inputText("policy.group");
    if (grp.len == 0) return toast(r.R_TOAST_WARNING, "Enter a group name first.");
    const allow = splitCsvUi(inputText("policy.allow"));
    const bridge = splitCsvUi(inputText("policy.bridge"));
    _ = link.send(.{ .group_policy_set = .{ .group = grp, .allowed_providers = allow, .bridge_groups = bridge } });
    r.Rtext_input_set_text(find("policy.group"), "");
    r.Rtext_input_set_text(find("policy.allow"), "");
    r.Rtext_input_set_text(find("policy.bridge"), "");
    toast(r.R_TOAST_SUCCESS, fmtZ("Saved policy for group \"{s}\".", .{grp}));
}

fn toolsReply(rep: protocol.Reply) bool {
    if (rep.id == tools_list_req and tools_list_req != 0) {
        tools_list_req = 0;
        _ = tools_arena.reset(.retain_capacity);
        tools_items.clearRetainingCapacity();
        if (rep.ok and rep.output.len > 0) {
            const ta = tools_arena.allocator();
            if (std.json.parseFromSlice(std.json.Value, ta, rep.output, .{})) |p| {
                if (p.value == .array) {
                    for (p.value.array.items) |ev| {
                        if (ev != .object) continue;
                        var item: ToolUiItem = .{};
                        if (ev.object.get("scope")) |sv| if (sv == .string) {
                            item.scope = sv.string;
                        };
                        if (ev.object.get("manifest")) |mv| if (mv == .object) {
                            if (mv.object.get("name")) |v| if (v == .string) {
                                item.name = v.string;
                            };
                            if (mv.object.get("description")) |v| if (v == .string) {
                                item.description = v.string;
                            };
                            if (mv.object.get("runtime")) |v| if (v == .string) {
                                item.runtime = v.string;
                            };
                            if (mv.object.get("risk")) |v| if (v == .string) {
                                item.risk = v.string;
                            };
                            if (mv.object.get("parameters")) |v| if (v == .string) {
                                item.parameters = v.string;
                            };
                        };
                        if (item.name.len > 0) tools_items.append(gpa, item) catch {};
                    }
                }
            } else |_| {}
        }
        toolsRebuild();
        return true;
    }
    if (rep.id == tools_run_req and tools_run_req != 0) {
        tools_run_req = 0;
        r.Rlabel_set_text(find("tools.run.status"), if (rep.ok) "Completed (exit 0)." else fmtZ("Failed: {s}", .{rep.err}));
        const out_ed = find("tools.run.out");
        r.Rwidget_set_visibility(out_ed, r.R_VISIBLE);
        r.Rtext_editor_set_text(out_ed, z(if (rep.output.len > 0) rep.output else "(no output)"));
        return true;
    }
    if (rep.id == tools_op_req and tools_op_req != 0) {
        tools_op_req = 0;
        if (rep.ok) {
            toast(r.R_TOAST_SUCCESS, if (rep.output.len > 0) rep.output else "Done.");
            toolsPanelRefresh();
        } else toast(r.R_TOAST_ERROR, rep.err);
        return true;
    }
    if (rep.id == alert_test_req and alert_test_req != 0) {
        alert_test_req = 0;
        r.Rlabel_set_text(find("alert.hint"), if (rep.ok) fmtZ("Sent: {s}", .{rep.output}) else fmtZ("Alert failed: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == alert_sec_req and alert_sec_req != 0) {
        alert_sec_req = 0;
        if (rep.ok) {
            r.Rtext_input_set_text(find("alert.sec.val"), "");
            r.Rlabel_set_text(find("alert.hint"), "Alert secret stored (encrypted).");
        } else r.Rlabel_set_text(find("alert.hint"), z(rep.err));
        return true;
    }
    if (rep.id == teams_auth_start_req and teams_auth_start_req != 0) {
        teams_auth_start_req = 0;
        if (rep.ok) {
            const Info = struct { device_code: []const u8 = "", user_code: []const u8 = "", verification_uri: []const u8 = "", message: []const u8 = "" };
            if (std.json.parseFromSliceLeaky(Info, tmp, rep.output, .{ .ignore_unknown_fields = true })) |info| {
                teams_device_code = gpa.dupe(u8, info.device_code) catch "";
                r.Rwidget_set_visibility(find("teams.auth.poll"), if (teams_device_code.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
                r.Rlabel_set_text(find("teams.hint"), if (info.message.len > 0) z(info.message) else fmtZ("Open {s} and enter code {s}, then click Complete sign-in.", .{ info.verification_uri, info.user_code }));
            } else |_| r.Rlabel_set_text(find("teams.hint"), z(rep.output));
        } else r.Rlabel_set_text(find("teams.hint"), fmtZ("Sign-in error: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == teams_auth_poll_req and teams_auth_poll_req != 0) {
        teams_auth_poll_req = 0;
        if (rep.ok) {
            teams_device_code = "";
            r.Rwidget_set_visibility(find("teams.auth.poll"), r.R_COLLAPSED);
            r.Rlabel_set_text(find("teams.hint"), fmtZ("Signed in: {s}", .{rep.output}));
        } else r.Rlabel_set_text(find("teams.hint"), fmtZ("Sign-in status: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == teams_poll_req and teams_poll_req != 0) {
        teams_poll_req = 0;
        r.Rlabel_set_text(find("teams.hint"), if (rep.ok) z(rep.output) else fmtZ("Poll failed: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == teams_test_req and teams_test_req != 0) {
        teams_test_req = 0;
        r.Rlabel_set_text(find("teams.hint"), if (rep.ok) z(rep.output) else fmtZ("Test failed: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == m365_prep_req and m365_prep_req != 0) {
        m365_prep_req = 0;
        r.Rlabel_set_text(find("teams.hint"), if (rep.ok) z(rep.output) else fmtZ("Meeting prep failed: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == stt_req and stt_req != 0) {
        stt_req = 0;
        const was_triage = stt_triage_mode;
        stt_triage_mode = false;
        if (!rep.ok) {
            toast(r.R_TOAST_ERROR, fmtZ("STT failed: {s}", .{rep.err}));
            return true;
        }
        if (was_triage) {
            if (rep.chat) |cid| if (mirror.chat(cid)) |c| {
                showChatTab();
                openChat(c);
            };
            toast(r.R_TOAST_INFO, "Audio transcribed and sent to Meeting Triage.");
        } else if (rep.output.len > 0) {
            const existing = std.mem.trim(u8, std.mem.span(r.Rtext_editor_get_text(w_prompt) orelse ""), " \t\r\n");
            const next_txt = if (existing.len > 0)
                fmtZ("{s} {s}", .{ existing, rep.output })
            else
                z(rep.output);
            r.Rtext_editor_set_text(w_prompt, next_txt);
            r.Rwidget_focus(w_prompt);
            toast(r.R_TOAST_INFO, "Voice transcribed into prompt.");
        } else {
            toast(r.R_TOAST_INFO, "No speech detected in audio.");
        }
        return true;
    }
    if (rep.id == spend_req and spend_req != 0) {
        spend_req = 0;
        if (rep.ok) {
            const S = struct { daily_usd: f64 = 0, monthly_usd: f64 = 0, daily_budget_usd: f64 = 0, monthly_budget_usd: f64 = 0 };
            if (std.json.parseFromSliceLeaky(S, tmp, rep.output, .{ .ignore_unknown_fields = true })) |sp| {
                r.Rlabel_set_text(find("mp.spend"), fmtZ("Today: ${d:.2} (cap ${d:.2})  ·  Month: ${d:.2} (cap ${d:.2})", .{ sp.daily_usd, sp.daily_budget_usd, sp.monthly_usd, sp.monthly_budget_usd }));
                const g = find("mp.spend.gauge");
                if (g != r.R_INVALID_ID) {
                    const has_cap = sp.daily_budget_usd > 0 or sp.monthly_budget_usd > 0;
                    r.Rwidget_set_visibility(g, if (has_cap) r.R_VISIBLE else r.R_COLLAPSED);
                    if (has_cap) {
                        const d_pct: f64 = if (sp.daily_budget_usd > 0) (sp.daily_usd / sp.daily_budget_usd) * 100.0 else 0;
                        const m_pct: f64 = if (sp.monthly_budget_usd > 0) (sp.monthly_usd / sp.monthly_budget_usd) * 100.0 else 0;
                        const use_daily = sp.daily_budget_usd > 0 and (sp.monthly_budget_usd <= 0 or d_pct >= m_pct);
                        r.Rchart_set_title(g, if (use_daily) "Daily cap" else "Monthly cap");
                        r.Rchart_set_value(g, @min(if (use_daily) d_pct else m_pct, 100.0));
                    }
                }
            } else |_| {}
        }
        return true;
    }
    return false;
}

fn teamsSyncForm() void {
    const cfg = mirror.teams;
    r.Rcheckbox_set_checked(find("teams.enabled"), if (cfg.enabled) r.R_TRUE else r.R_FALSE);
    r.Rcheckbox_set_checked(find("teams.remote"), if (cfg.allow_remote_approve) r.R_TRUE else r.R_FALSE);
    r.Rtext_input_set_text(find("teams.tenant"), z(cfg.tenant_id));
    r.Rtext_input_set_text(find("teams.client"), z(cfg.client_id));
    const grps = std.mem.join(tmp, ",", cfg.allowed_groups) catch "work";
    r.Rtext_input_set_text(find("teams.groups"), z(grps));
    r.Rtext_input_set_text(find("teams.selfchat"), z(cfg.self_chat_id));
    r.Rtext_input_set_text(find("teams.workflow"), z(cfg.workflow_webhook_url));
    r.Rcheckbox_set_checked(find("m365.cal"), if (cfg.m365_calendar) r.R_TRUE else r.R_FALSE);
    r.Rcheckbox_set_checked(find("m365.mail.read"), if (cfg.m365_mail_read) r.R_TRUE else r.R_FALSE);
    r.Rcheckbox_set_checked(find("m365.mail.draft"), if (cfg.m365_mail_draft) r.R_TRUE else r.R_FALSE);
    r.Rcheckbox_set_checked(find("m365.transcripts"), if (cfg.m365_transcripts) r.R_TRUE else r.R_FALSE);
    r.Rtext_input_set_text(find("m365.prep.min"), if (cfg.m365_prep_minutes > 0) fmtZ("{d}", .{cfg.m365_prep_minutes}) else "");
}

fn teamsSave() void {
    var cfg = mirror.teams;
    cfg.enabled = r.Rcheckbox_is_checked(find("teams.enabled")) != 0;
    cfg.allow_remote_approve = r.Rcheckbox_is_checked(find("teams.remote")) != 0;
    const t = inputText("teams.tenant");
    cfg.tenant_id = if (t.len > 0) t else "organizations";
    cfg.client_id = inputText("teams.client");
    const grps = splitCsvUi(inputText("teams.groups"));
    cfg.allowed_groups = if (grps.len > 0) grps else &.{"work"};
    cfg.self_chat_id = inputText("teams.selfchat");
    cfg.workflow_webhook_url = inputText("teams.workflow");
    cfg.m365_calendar = r.Rcheckbox_is_checked(find("m365.cal")) != 0;
    cfg.m365_mail_read = r.Rcheckbox_is_checked(find("m365.mail.read")) != 0;
    cfg.m365_mail_draft = r.Rcheckbox_is_checked(find("m365.mail.draft")) != 0;
    cfg.m365_transcripts = r.Rcheckbox_is_checked(find("m365.transcripts")) != 0;
    cfg.m365_prep_minutes = std.fmt.parseInt(u32, inputText("m365.prep.min"), 10) catch 0;
    _ = link.send(.{ .teams_set = cfg });
    r.Rlabel_set_text(find("teams.hint"), "Teams / M365 settings saved.");
}

fn sttSyncForm() void {
    const cfg = mirror.stt;
    r.Rcheckbox_set_checked(find("stt.enabled"), if (cfg.enabled) r.R_TRUE else r.R_FALSE);
    const idx: c_int = switch (cfg.backend) {
        .local_whisper => 0,
        .openai => 1,
        .gemini => 2,
    };
    r.Rcombo_box_set_selected(find("stt.backend"), idx);
    r.Rtext_input_set_text(find("stt.bin"), z(cfg.whisper_bin));
    r.Rtext_input_set_text(find("stt.model"), z(cfg.whisper_model));
    r.Rtext_input_set_text(find("stt.lang"), z(cfg.language));
}

fn sttSave() void {
    var cfg = mirror.stt;
    cfg.enabled = r.Rcheckbox_is_checked(find("stt.enabled")) != 0;
    const sel = r.Rcombo_box_get_selected(find("stt.backend"));
    cfg.backend = if (sel == 1) .openai else if (sel == 2) .gemini else .local_whisper;
    cfg.whisper_bin = inputText("stt.bin");
    cfg.whisper_model = inputText("stt.model");
    cfg.language = inputText("stt.lang");
    _ = link.send(.{ .stt_set = cfg });
    r.Rlabel_set_text(find("stt.hint"), "Voice / Audio STT settings saved.");
}

fn isAudioFilePath(path: []const u8) bool {
    const exts = [_][]const u8{ ".wav", ".mp3", ".m4a", ".ogg", ".flac", ".webm", ".aac" };
    for (exts) |ext| {
        if (path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext)) return true;
    }
    return false;
}

fn micToggle() void {
    const btn = find("btn.mic");
    if (!audio.isRecording()) {
        if (!mirror.stt.enabled) {
            toast(r.R_TOAST_INFO, "Enable Voice / Audio STT in Tools & Alerts (Ctrl+Shift+O) first.");
            return;
        }
        audio.start(gpa) catch |err| {
            toast(r.R_TOAST_ERROR, fmtZ("Could not start microphone: {t}", .{err}));
            return;
        };
        r.Rbutton_set_text(btn, "Stop Mic");
        toast(r.R_TOAST_INFO, "Recording microphone... click Stop Mic when done.");
    } else {
        r.Rbutton_set_text(btn, "Mic");
        const wav = audio.stop(tmp) catch |err| {
            toast(r.R_TOAST_ERROR, fmtZ("Could not stop microphone: {t}", .{err}));
            return;
        };
        if (wav.len <= 44) {
            toast(r.R_TOAST_INFO, "No audio recorded.");
            return;
        }
        const b64_len = std.base64.standard.Encoder.calcSize(wav.len);
        const b64_buf = tmp.alloc(u8, b64_len) catch return;
        const b64 = std.base64.standard.Encoder.encode(b64_buf, wav);
        const ws_id: u32 = if (cur) |c| c.workspace else 0;
        stt_triage_mode = false;
        stt_req = link.send(.{ .stt_transcribe = .{
            .workspace = ws_id,
            .audio_base64 = b64,
            .mime = "audio/wav",
        } });
        toast(r.R_TOAST_INFO, "Transcribing voice...");
    }
}

// ---------------------------------------------------------------------------
//  Entrance Lobby, Templates & Ctrl+K Command Palette (Phase 6)
// ---------------------------------------------------------------------------

var entrance_req: u32 = 0;
var tpl_list_req: u32 = 0;
var tpl_items: []types.TemplateInfo = &.{};
var tpl_arena: ?*std.heap.ArenaAllocator = null;
var tpl_active_idx: ?usize = null;

var w_palette: r.Rid = r.R_INVALID_ID;
var palette_open = false;
var palette_req: u32 = 0;
var palette_hits: []types.SearchHit = &.{};
var palette_arena: ?*std.heap.ArenaAllocator = null;

fn openEntrance(new_chat: bool) void {
    paletteClose();
    showChatTab();
    const sc = r.Rcombo_box_get_selected(find("entrance.scope"));
    const grp: []const u8 = if (sc == 1) "work" else if (sc == 2) "personal" else "";
    entrance_req = link.send(.{ .entrance_open = .{ .new_chat = new_chat, .group = grp } });
}

fn updateEntranceBar() void {
    const box = find("entrance.box");
    if (box == r.R_INVALID_ID) return;
    const is_hq = if (cur) |c| (if (mirror.workspace(c.workspace)) |ws| ws.master else false) else false;
    r.Rwidget_set_visibility(box, if (is_hq) r.R_VISIBLE else r.R_COLLAPSED);
    if (!is_hq) {
        r.Rwidget_set_visibility(find("tpl.vars.box"), r.R_COLLAPSED);
        tpl_active_idx = null;
        return;
    }
    const ws_id: u32 = if (cur) |c| c.workspace else 0;
    tpl_list_req = link.send(.{ .templates_list = .{ .workspace = ws_id } });
}

fn rebuildTemplateChips() void {
    const host = find("entrance.templates");
    if (host == r.R_INVALID_ID) return;
    r.Rwidget_clear_children(host);
    var shown: usize = 0;
    for (tpl_items, 0..) |tp, i| {
        if (!tp.pinned) continue;
        if (shown >= 8) break;
        shown += 1;
        const btn = build(fmtZ(
            "<Button Text=\"{s}\" Style=\"Flat\" OnClicked=\"tpl.pick.{d}\" Cursor=\"Hand\" Tooltip=\"{s}\"/>",
            .{ esc(tp.title), i, esc(if (tp.description.len > 0) tp.description else tp.title) },
        ));
        _ = r.Rwidget_add_child(host, btn);
    }
}

fn activateTemplate(idx: usize) void {
    if (idx >= tpl_items.len) return;
    const tp = tpl_items[idx];
    if (tp.variables.len == 0) {
        r.Rtext_editor_set_text(w_prompt, z(tp.body));
        r.Rwidget_focus(w_prompt);
        r.Rwidget_set_visibility(find("tpl.vars.box"), r.R_COLLAPSED);
        tpl_active_idx = null;
        return;
    }
    tpl_active_idx = idx;
    r.Rwidget_set_visibility(find("entrance.box"), r.R_VISIBLE);
    r.Rwidget_set_visibility(find("tpl.vars.box"), r.R_VISIBLE);
    r.Rlabel_set_text(find("tpl.vars.title"), fmtZ("{s}:", .{tp.title}));
    const fields = find("tpl.vars.fields");
    r.Rwidget_clear_children(fields);
    for (tp.variables, 0..) |v, vi| {
        if (vi >= 6) break;
        const inp = build(fmtZ(
            "<TextInput Name=\"tpl.var.{d}\" Placeholder=\"{s}\" OnCommitted=\"tpl.vars.insert\" Width=\"140\"/>",
            .{ vi, esc(v) },
        ));
        _ = r.Rwidget_add_child(fields, inp);
    }
    if (tp.variables.len > 0) r.Rwidget_focus(find("tpl.var.0"));
}

fn renderTemplateBody(body: []const u8, vars: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        const start = std.mem.indexOfPos(u8, body, i, "{{") orelse {
            out.appendSlice(tmp, body[i..]) catch {};
            break;
        };
        const end = std.mem.indexOfPos(u8, body, start + 2, "}}") orelse {
            out.appendSlice(tmp, body[i..]) catch {};
            break;
        };
        out.appendSlice(tmp, body[i..start]) catch {};
        const key = std.mem.trim(u8, body[start + 2 .. end], " \t\r\n");
        var matched = false;
        for (vars, 0..) |v, vi| {
            if (vi >= 6) break;
            if (std.mem.eql(u8, v, key)) {
                const val = inputText(fmtZ("tpl.var.{d}", .{vi}));
                out.appendSlice(tmp, if (val.len > 0) val else body[start .. end + 2]) catch {};
                matched = true;
                break;
            }
        }
        if (!matched) out.appendSlice(tmp, body[start .. end + 2]) catch {};
        i = end + 2;
    }
    return out.items;
}

fn insertTemplateVars() void {
    const idx = tpl_active_idx orelse return;
    if (idx >= tpl_items.len) return;
    const tp = tpl_items[idx];
    const rendered = renderTemplateBody(tp.body, tp.variables);
    r.Rtext_editor_set_text(w_prompt, z(rendered));
    r.Rwidget_set_visibility(find("tpl.vars.box"), r.R_COLLAPSED);
    tpl_active_idx = null;
    updateEntranceBar();
    r.Rwidget_focus(w_prompt);
}

fn onPalettePopupClosed(_: r.Rid, _: c_int, _: ?*anyopaque) callconv(.c) void {
    palette_open = false;
}

fn paletteToggle() void {
    if (palette_open or (w_palette != r.R_INVALID_ID and r.Rpopup_is_open(w_palette) != 0)) return paletteClose();
    if (w_palette == r.R_INVALID_ID) return;
    palette_open = true;
    var ww: c_int = 1280;
    var wh: c_int = 800;
    r.Rwindow_get_size(window, &ww, &wh);
    const pw: f32 = 680;
    const px: f32 = @max(16.0, (@as(f32, @floatFromInt(ww)) - pw) * 0.5);
    const py: f32 = 56.0;
    const q = r.Rwidget_find(w_palette, "palette.query");
    if (q != r.R_INVALID_ID) r.Rtext_input_set_text(q, "");
    r.Rpopup_open(window, w_palette, px, py, onPalettePopupClosed, null);
    if (q != r.R_INVALID_ID) r.Rwidget_focus(q);
    paletteSearch("");
}

fn paletteClose() void {
    const was_open = palette_open or (w_palette != r.R_INVALID_ID and r.Rpopup_is_open(w_palette) != 0);
    palette_open = false;
    if (was_open and w_palette != r.R_INVALID_ID and r.Rpopup_is_open(w_palette) != 0) {
        r.Rpopup_close(w_palette, 0);
    }
}

fn paletteSearch(query: []const u8) void {
    const ws_id: u32 = if (cur) |c| c.workspace else 0;
    palette_req = link.send(.{ .global_search = .{ .query = query, .workspace = ws_id, .limit = 25 } });
}

fn onPaletteChanged(widget: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (!palette_open) return;
    const txt = std.mem.span(r.Rtext_input_get_text(widget) orelse "");
    paletteSearch(txt);
}

fn rebuildPaletteList() void {
    const list = if (w_palette != r.R_INVALID_ID) r.Rwidget_find(w_palette, "palette.list") else r.R_INVALID_ID;
    if (list == r.R_INVALID_ID) return;
    r.Rwidget_clear_children(list);
    const q_w = r.Rwidget_find(w_palette, "palette.query");
    const q_txt = if (q_w != r.R_INVALID_ID) std.mem.span(r.Rtext_input_get_text(q_w) orelse "") else "";
    const q_low = std.ascii.allocLowerString(tmp, q_txt) catch "";
    const show_guide = q_low.len == 0 or
        std.mem.indexOf(u8, "user guide help manual docs", q_low) != null;
    if (show_guide) {
        _ = r.Rwidget_add_child(list, build("<Button Text=\"[HELP]  Open User Guide   ·   docs/user-guide.html (in-app WebView2)\" Style=\"Flat\" OnClicked=\"guide.open\" Cursor=\"Hand\"/>"));
    }
    if (palette_hits.len == 0 and !show_guide) {
        _ = r.Rwidget_add_child(list, build("<Label Text=\"No matching workspaces, chats, Goals, Inbox items, tools, templates, or memory notes.\" TextSize=\"12\" Color=\"#7D8190\"/>"));
        return;
    }
    for (palette_hits, 0..) |h, i| {
        const tag: []const u8 = if (std.mem.eql(u8, h.kind, "workspace"))
            "WS"
        else if (std.mem.eql(u8, h.kind, "chat"))
            "CHAT"
        else if (std.mem.eql(u8, h.kind, "goal"))
            "GOAL"
        else if (std.mem.eql(u8, h.kind, "inbox"))
            "INBOX"
        else if (std.mem.eql(u8, h.kind, "followup"))
            "REM"
        else if (std.mem.eql(u8, h.kind, "toolbox"))
            "TOOL"
        else if (std.mem.eql(u8, h.kind, "template"))
            "TPL"
        else if (std.mem.eql(u8, h.kind, "doc"))
            "DOC"
        else
            "MEM";
        const label = if (h.subtitle.len > 0)
            fmtZ("[{s}]  {s}   ·   {s}", .{ tag, firstLine(h.title, 48), firstLine(h.subtitle, 64) })
        else
            fmtZ("[{s}]  {s}", .{ tag, firstLine(h.title, 64) });
        const row = build(fmtZ("<Button Text=\"{s}\" Style=\"Flat\" OnClicked=\"palette.pick.{d}\" Cursor=\"Hand\"/>", .{ esc(label), i }));
        _ = r.Rwidget_add_child(list, row);
    }
}

fn paletteActivate(idx: usize) void {
    if (idx >= palette_hits.len) return;
    const h = palette_hits[idx];
    paletteClose();
    if (std.mem.eql(u8, h.kind, "chat")) {
        if (mirror.chat(h.chat_id)) |c| {
            showChatTab();
            openChat(c);
            r.Rwidget_focus(w_prompt);
        }
    } else if (std.mem.eql(u8, h.kind, "workspace")) {
        if (h.chat_id != 0) {
            if (mirror.chat(h.chat_id)) |c| {
                showChatTab();
                openChat(c);
                r.Rwidget_focus(w_prompt);
                return;
            }
        }
        if (h.workspace_id != 0) {
            showChatTab();
            open_on_reply = link.send(.{ .chat_create = .{ .workspace = h.workspace_id } });
        }
    } else if (std.mem.eql(u8, h.kind, "goal")) {
        if (h.chat_id != 0) {
            if (mirror.chat(h.chat_id)) |c| {
                showChatTab();
                openChat(c);
                return;
            }
        }
        showBoard();
    } else if (std.mem.eql(u8, h.kind, "inbox") or std.mem.eql(u8, h.kind, "followup")) {
        if (h.chat_id != 0 and std.mem.eql(u8, h.kind, "inbox")) {
            if (mirror.chat(h.chat_id)) |c| {
                showChatTab();
                openChat(c);
                return;
            }
        }
        showBoard();
    } else if (std.mem.eql(u8, h.kind, "toolbox")) {
        showPanel(7);
        toast(r.R_TOAST_INFO, fmtZ("Opened Tools panel for {s}", .{h.title}));
    } else if (std.mem.eql(u8, h.kind, "memory")) {
        showPanel(5);
    } else if (std.mem.eql(u8, h.kind, "doc")) {
        showChatTab();
        if (h.workspace_id != 0) {
            if (mirror.workspace(h.workspace_id)) |ws| {
                if (ws.chats.items.len > 0) openChat(ws.chats.items[ws.chats.items.len - 1]);
            }
        }
        r.Rtext_editor_set_text(w_prompt, fmtZ("Read {s} and summarize the key points.", .{h.id}));
        r.Rwidget_focus(w_prompt);
    } else if (std.mem.eql(u8, h.kind, "template")) {
        showChatTab();
        for (tpl_items, 0..) |tp, ti| {
            if (std.mem.eql(u8, tp.slug, h.id)) {
                activateTemplate(ti);
                return;
            }
        }
        // Refresh templates if not loaded yet
        const ws_id: u32 = if (cur) |c| c.workspace else 0;
        tpl_list_req = link.send(.{ .templates_list = .{ .workspace = ws_id } });
    }
}

fn entranceAndPaletteReply(rep: protocol.Reply) bool {
    if (rep.id == entrance_req and entrance_req != 0) {
        entrance_req = 0;
        if (rep.ok) {
            if (rep.chat) |cid| {
                if (mirror.chat(cid)) |c| {
                    openChat(c);
                    r.Rwidget_focus(w_prompt);
                } else {
                    want_chat = cid;
                }
            }
        } else {
            toast(r.R_TOAST_ERROR, fmtZ("Entrance failed: {s}", .{rep.err}));
        }
        return true;
    }
    if (rep.id == tpl_list_req and tpl_list_req != 0) {
        tpl_list_req = 0;
        if (rep.ok) {
            if (tpl_arena) |old| {
                old.deinit();
                gpa.destroy(old);
            }
            const ar = gpa.create(std.heap.ArenaAllocator) catch return true;
            ar.* = .init(gpa);
            tpl_arena = ar;
            tpl_items = std.json.parseFromSliceLeaky([]types.TemplateInfo, ar.allocator(), rep.output, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch &.{};
            rebuildTemplateChips();
        }
        return true;
    }
    if (rep.id == palette_req and palette_req != 0) {
        palette_req = 0;
        if (rep.ok) {
            if (palette_arena) |old| {
                old.deinit();
                gpa.destroy(old);
            }
            const ar = gpa.create(std.heap.ArenaAllocator) catch return true;
            ar.* = .init(gpa);
            palette_arena = ar;
            palette_hits = std.json.parseFromSliceLeaky([]types.SearchHit, ar.allocator(), rep.output, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch &.{};
            rebuildPaletteList();
        }
        return true;
    }
    return false;
}

/// A memory call's card: what it did, and Undo while it can.
fn fillMemoryCard(row: r.Rid, t: Tool) void {
    const memrow = r.Rwidget_find(row, "memrow");
    if (memrow == r.R_INVALID_ID) return;
    const u = if (t.status == .ok) t.memory_undo else null;
    r.Rwidget_set_visibility(memrow, if (u != null) r.R_VISIBLE else r.R_COLLAPSED);
    const x = u orelse return;
    setLabel(row, "memnote", if (x.undone)
        "Undone: the note is as it was before."
    else if (x.existed)
        fmtZ("Before, it said: {s}", .{x.description})
    else
        "A new note.");
    setShown(row, "memundo", !x.undone);
}

fn onPanelSsh(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(3);
}

fn onPanelTasks(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(4);
}

// ---------------------------------------------------------------------------
//  The chat's background tasks: the Tasks panel
// ---------------------------------------------------------------------------

/// The task whose output is shown (0: none), and the read in progress.
var tasks_view: u32 = 0;
var tasks_req: u32 = 0;
/// The Run box's task_run, the input box's task_input.
var tasks_run_req: u32 = 0;
var tasks_input_req: u32 = 0;
/// All it wrote at the last read, and when the panel was last refreshed.
var tasks_total: u64 = 0;
var tasks_refreshed: i64 = 0;
/// The watch whose checks are shown (0: none), and how many of them are.
var watch_view: u32 = 0;
var watch_view_n: usize = 0;

fn wallNow() i64 {
    return std.Io.Clock.real.now(io_global).toMilliseconds();
}

fn taskSizeText(n: u64) []const u8 {
    if (n < 1024) return fmtZ("{d} bytes", .{n});
    if (n < 1024 * 1024) return fmtZ("{d} KB", .{n / 1024});
    return fmtZ("{d:.1} MB", .{@as(f64, @floatFromInt(n)) / (1024.0 * 1024.0)});
}

fn durationText(ms: i64) []const u8 {
    const s = @divTrunc(@max(ms, 0), 1000);
    if (s < 60) return fmtZ("{d} s", .{s});
    if (s < 3600) return fmtZ("{d} min", .{@divTrunc(s, 60)});
    return fmtZ("{d} h {d} min", .{ @divTrunc(s, 3600), @divTrunc(@mod(s, 3600), 60) });
}

/// The header's button, the list and what is shown.
fn rebuildTasks() void {
    updatePlanBar();
    syncPermPicker();
    const c = cur orelse return;
    const running = c.runningTasks() + c.activeWatches();
    r.Rwidget_set_visibility(find("btn.tasks"), if (c.tasks.items.len + c.watches.items.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
    r.Rbutton_set_text(find("btn.tasks"), if (running > 0) fmtZ("Tasks {d}", .{running}) else "Tasks");
    if (panel_page != 4 or r.Rwidget_get_visibility(w_panel) != r.R_VISIBLE) return;
    r.Rlabel_set_text(find("tasks.count"), if (c.tasks.items.len + c.watches.items.len == 0)
        "No background tasks or watches in this chat. Run a command here (the agent can read it), or ask the agent to run something long in the background, and to check on it every so often if you want that."
    else
        fmtZ("{d} tasks running, {d} watches at work. You can also ask the agent about them, to change one or to stop one.", .{ c.runningTasks(), c.activeWatches() }));
    rebuildWatches(c);
    r.Rcheckbox_set_checked(find("tasks.auto"), if (c.tasks_auto) r.R_TRUE else r.R_FALSE);
    const list = find("tasks.list");
    r.Rwidget_clear_children(list);
    var k = c.tasks.items.len;
    // (the latest first)
    while (k > 0) {
        k -= 1;
        const t = c.tasks.items[k];
        const end = if (t.ended > 0) t.ended else wallNow();
        const state = switch (t.state) {
            .running => fmtZ("running for {s}", .{durationText(end - t.started)}),
            .done => fmtZ("done in {s}", .{durationText(end - t.started)}),
            .failed => if (t.why.len > 0) fmtZ("failed: {s}", .{t.why}) else fmtZ("exit code {d}, after {s}", .{ t.exit_code, durationText(end - t.started) }),
            .stopped => fmtZ("stopped after {s}", .{durationText(end - t.started)}),
            .lost => fmtZ("lost: {s}", .{t.why}),
        };
        const size: []const u8 = if (t.state == .running) (if (tasks_view == t.id) taskSizeText(tasks_total) else "") else taskSizeText(t.size);
        const detail = fmtZ("{s}{s}{s}{s}{s}{s}", .{ if (t.by_user) "yours  ·  " else "", state, if (size.len > 0) "  ·  " else "", size, if (t.host.len > 0) "  ·  on " else "", t.host });
        const dot: []const u8 = switch (t.state) {
            .running => "#4F8CF7",
            .done => "#3DD68C",
            .stopped => "#8C91A0",
            .failed, .lost => "#F2A7AE",
        };
        const title = fmtZ("{d}: {s}", .{ t.id, firstLineOf(t.command) });
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<TaskRow Title=\"{s}\" Detail=\"{s}\" Dot=\"{s}\" Tip=\"{s}\" View=\"task.view.{d}\" Stop=\"task.stop.{d}\" Running=\"{}\"/>",
            .{ esc(title), esc(detail), dot, esc(t.command), t.id, t.id, t.state == .running },
        )));
    }
    const shown = watch_view != 0 or if (c.task(tasks_view)) |t| t.id != 0 else false;
    r.Rwidget_set_visibility(find("tasks.out.title"), if (shown) r.R_VISIBLE else r.R_COLLAPSED);
    r.Rwidget_set_visibility(find("tasks.output"), if (shown) r.R_VISIBLE else r.R_COLLAPSED);
    // its input, while it runs with its input open
    const typing = watch_view == 0 and if (c.task(tasks_view)) |t| t.state == .running and t.input else false;
    r.Rwidget_set_visibility(find("tasks.input"), if (typing) r.R_VISIBLE else r.R_COLLAPSED);
}

/// The chat's watches: at work first, the latest first.
fn rebuildWatches(c: *const protocol.Chat) void {
    const list = find("tasks.watches");
    r.Rwidget_clear_children(list);
    const now = wallNow();
    for ([_]bool{ true, false }) |live| {
        var k = c.watches.items.len;
        while (k > 0) {
            k -= 1;
            const x = c.watches.items[k];
            if ((x.state != .ended) != live) continue;
            const when = switch (x.state) {
                .ended => "ended",
                .paused => "paused",
                .active => if (x.checking) "a check runs now" else fmtZ("next check in {s}", .{durationText(x.next_at - now)}),
            };
            // (from its records: the app has not loaded the checks' chat)
            var spent: f64 = 0;
            for (c.watch_records.items) |w2| {
                if (w2.watch == x.id) spent += w2.record.cost;
            }
            const detail = fmtZ("{s}{s}{s}  ·  every {s} at most  ·  {d} checks  ·  ${d:.3}", .{ when, if (x.host.len > 0) "  ·  on " else "", x.host, durationText(@as(i64, x.interval) * 1000), x.checks, spent });
            var last: []const u8 = if (x.why.len > 0) x.why else "";
            var i = c.watch_records.items.len;
            while (last.len == 0 and i > 0) {
                i -= 1;
                if (c.watch_records.items[i].watch == x.id) last = c.watch_records.items[i].record.summary;
            }
            const line = fmtZ("{s}{s}{s}{s}", .{ if (x.status == .none) "not checked yet" else @tagName(x.status), if (x.marker.len > 0) " at " else "", x.marker, if (last.len > 0) ": " else "" });
            const dot: []const u8 = if (x.state == .ended) "#8C91A0" else if (x.state == .paused) "#F5B83D" else switch (x.status) {
                .stuck, .needs_attention, .failed, .unknown => "#F2A7AE",
                .recovering => "#F5B83D",
                else => "#3DD68C",
            };
            const tip = fmtZ("{s}", .{x.brief});
            const full = fmtZ("{s}{s}", .{ line, last });
            _ = r.Rwidget_add_child(list, build(fmtZ(
                "<WatchRow Title=\"Watch {d}: {s}\" Detail=\"{s}\" Last=\"{s}\" Dot=\"{s}\" Tip=\"{s}\" View=\"watch.view.{d}\" Now=\"watch.now.{d}\" Pause=\"watch.pause.{d}\" PauseText=\"{s}\" Stop=\"watch.stop.{d}\" Live=\"{}\"/>",
                .{ x.id, esc(x.title), esc(detail), esc(full), dot, esc(tip), x.id, x.id, x.id, if (x.state == .paused) "Go on" else "Pause", x.id, live },
            )));
        }
    }
    // the checks shown: when there are more
    if (watch_view == 0) return;
    var n: usize = 0;
    for (c.watch_records.items) |w2| {
        if (w2.watch == watch_view) n += 1;
    }
    if (n != watch_view_n) showWatchChecks(c);
}

/// What each check of the shown watch found, in the output box.
fn showWatchChecks(c: *const protocol.Chat) void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const now = wallNow();
    var n: usize = 0;
    for (c.watch_records.items) |w2| {
        if (w2.watch != watch_view) continue;
        const x = w2.record;
        n += 1;
        const model = if (x.model < models.len) models[x.model].name else "?";
        text.print(gpa, "{s} ago  {s}{s}{s}  ({s}, ${d:.3})\n  {s}\n", .{ durationText(now - x.at), @tagName(x.status), if (x.marker.len > 0) " at " else "", x.marker, model, x.cost, x.summary }) catch return;
        if (x.next > 0) text.print(gpa, "  next in {s}{s}{s}\n", .{ durationText(@as(i64, x.next) * 1000), if (x.next_why.len > 0) ": " else "", x.next_why }) catch return;
        text.appendSlice(gpa, "\n") catch return;
    }
    watch_view_n = n;
    const view = find("tasks.output");
    r.Rtext_editor_set_text(view, z(if (text.items.len > 0) text.items else "(no checks yet)"));
    const lines = r.Rtext_editor_get_line_count(view);
    if (lines > 0) r.Rtext_editor_scroll_to_line(view, lines - 1);
}

fn watchView(id: u32) void {
    const c = cur orelse return;
    watch_view = id;
    tasks_view = 0;
    tasks_total = 0;
    r.Rlabel_set_text(find("tasks.out.title"), fmtZ("Watch {d}: its checks, the latest last. Each one's whole run is in its chat, under this one in the list.", .{id}));
    showWatchChecks(c);
    rebuildTasks();
}

fn firstLineOf(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
}

fn taskView(id: u32) void {
    const c = cur orelse return;
    tasks_view = id;
    watch_view = 0;
    tasks_total = 0;
    r.Rtext_editor_set_text(find("tasks.output"), "");
    r.Rlabel_set_text(find("tasks.out.title"), fmtZ("Task {d}: the latest of what it wrote", .{id}));
    tasks_req = link.send(.{ .task_read = .{ .chat = c.id, .task = id } });
    rebuildTasks();
}

/// While the panel shows: the times, and the output of a task that runs.
fn tasksTick() void {
    if (panel_page != 4 or r.Rwidget_get_visibility(w_panel) != r.R_VISIBLE) return;
    const now = wallNow();
    if (now - tasks_refreshed < 2000) return;
    tasks_refreshed = now;
    const c = cur orelse return;
    if (c.runningTasks() + c.activeWatches() == 0) return;
    rebuildTasks();
    if (tasks_req != 0) return;
    if (c.task(tasks_view)) |t| {
        if (t.state == .running) tasks_req = link.send(.{ .task_read = .{ .chat = c.id, .task = t.id } });
    }
}

// ---------------------------------------------------------------------------
//  The board: every chat at work, waiting for the user, or finished and not
//  seen, as cards (center page 2)
// ---------------------------------------------------------------------------

var board_on = false;
var board_dirty = false;
var board_refreshed: i64 = 0;

fn showBoard() void {
    active_file = null;
    board_on = true;
    r.Rswitcher_set_index(w_center_pages, 2);
    refreshTabs();
    rebuildBoard();
}

/// Its times move: a rebuild every few seconds, and after events.
fn boardTick() void {
    if (!board_on) return;
    const now = wallNow();
    if (!board_dirty and now - board_refreshed < 5000) return;
    rebuildBoard();
}

fn onBoard(c: *const Chat, with_done: bool) bool {
    if (c.kind == .watch) return false;
    // a subagent: when it waits for the user (its parent's card says it works)
    if (c.parent != 0) return c.run.phase.waiting();
    return c.run.phase.busy() or (with_done and c.unread);
}

fn rebuildBoard() void {
    board_dirty = false;
    board_refreshed = wallNow();
    const list = find("board.list");
    r.Rwidget_clear_children(list);
    const with_done = r.Rcheckbox_is_checked(find("board.done")) != 0;
    var waiting: usize = 0;
    var busy: usize = 0;
    var done: usize = 0;
    // waiting first, then at work, then finished
    for ([_]u8{ 0, 1, 2 }) |group| {
        for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
            if (!onBoard(c, with_done)) continue;
            const g: u8 = if (c.run.phase.waiting()) 0 else if (c.run.phase.busy()) 1 else 2;
            if (g != group) continue;
            switch (g) {
                0 => waiting += 1,
                1 => busy += 1,
                else => done += 1,
            }
            const title = if (c.name.len > 0) fmtZ("@{s}  {s}", .{ c.name, firstLine(c.title, 40) }) else firstLine(c.title, 48);
            const parent_note: []const u8 = if (c.parent != 0)
                (if (mirror.chat(c.parent)) |p| fmtZ("  ·  subagent of {s}", .{firstLine(p.title, 30)}) else "  ·  subagent")
            else
                "";
            const branch: []const u8 = if (c.worktree) |wt| (if (wt.state != .discarded) fmtZ("  ·  {s}", .{wt.branch}) else "") else "";
            // (a chat not loaded has no totals here: the hub's, else the
            // run's prompt so far)
            const cost: []const u8 = if (c.loaded)
                fmtZ("  ·  ${d:.3}", .{c.totalCost()})
            else if (c.cost_hub) |t|
                (if (t > 0) fmtZ("  ·  ${d:.3}", .{t}) else "")
            else if (c.run.phase.busy() and c.run.prompt.cost > 0)
                fmtZ("  ·  ${d:.3} this prompt", .{c.run.prompt.cost})
            else
                "";
            const where = fmtZ("{s}{s}{s}{s}", .{ ws.name, parent_note, branch, cost });
            const state: []const u8 = switch (g) {
                0, 1 => fmtZ("{s}  ·  {s}", .{ c.run.label, durationText(@intFromFloat((c.run.prompt_elapsed + (r.Rget_time() - c.run_at)) * 1000)) }),
                else => "Finished, not seen",
            };
            const dot: []const u8 = switch (g) {
                0 => "#F5B83D",
                1 => "#3DD68C",
                else => "#7C9CFF",
            };
            const approve = if (c.run.phase == .waiting_approval) c.glance_approve else null;
            const glance: []const u8 = if (c.glance.len > 0) c.glance else "";
            _ = r.Rwidget_add_child(list, build(fmtZ(
                "<BoardCard Title=\"{s}\" Where=\"{s}\" State=\"{s}\" Dot=\"{s}\" Edge=\"{s}\" Glance=\"{s}\" Open=\"board.open.{d}\" Allow=\"board.allow.{d}.{d}\" Deny=\"board.deny.{d}.{d}\" Stop=\"board.stop.{d}\" Approving=\"{}\" Busy=\"{}\"/>",
                .{ esc(title), esc(where), esc(state), dot, if (g == 0) "#5C4A1E" else "#2F323C", esc(glance), c.id, c.id, approve orelse 0, c.id, approve orelse 0, c.id, approve != null, g != 2 },
            )));
        };
    }
    r.Rlabel_set_text(find("board.count"), if (waiting + busy + done == 0 and mirror.inboxOpenCount(null) == 0)
        "Nothing at work, nothing waits for you."
    else
        fmtZ("{d} waiting for you  ·  {d} at work{s}{s}", .{
            waiting,
            busy,
            if (with_done) fmtZ("  ·  {d} finished, not seen", .{done}) else "",
            if (mirror.inboxOpenCount(null) > 0) fmtZ("  ·  {d} inbox ({d} unread)", .{ mirror.inboxOpenCount(null), mirror.inboxUnreadCount(null) }) else "",
        }));
    rebuildBoardToday();
    rebuildBoardInbox();
    rebuildBoardGoals();
    rebuildBoardRoutines();
}

fn rebuildBoardRoutines() void {
    const box = find("board.routines.box");
    const list = find("board.routines.list");
    r.Rwidget_clear_children(list);
    for (mirror.routines.items) |rt| {
        const meta = fmtZ("{t}  ·  {t}  ·  every {d}h  ·  {s}", .{ rt.mode, rt.kind, rt.every_hours, rt.group });
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<RoutineCard Title=\"{s}\" Meta=\"{s}\" Run=\"routine.run.{d}\"/>",
            .{ esc(firstLine(rt.name, 48)), esc(meta), rt.id },
        )));
    }
    r.Rwidget_set_visibility(box, if (mirror.routines.items.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
    if (mirror.routines.items.len > 0) r.Rlabel_set_text(find("board.routines.title"), fmtZ("ROUTINES  ·  {d}", .{mirror.routines.items.len}));
}

fn rebuildBoardGoals() void {
    const box = find("board.goals.box");
    const list = find("board.goals.list");
    r.Rwidget_clear_children(list);
    var active_n: usize = 0;
    for (mirror.goals.items) |g| {
        if (g.status != .active and g.status != .paused) continue;
        active_n += 1;
        const meta = fmtZ("Goal #{d}  ·  {s}  ·  {t}", .{ g.id, g.group, g.status });
        const prog = fmtZ("{d} of {d} tasks done", .{ g.doneCount(), g.tasks.len });
        const dot: []const u8 = if (g.status == .active) "#7C5CFF" else "#8E93A4";
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<GoalCard Title=\"{s}\" Meta=\"{s}\" Progress=\"{s}\" Dot=\"{s}\" Summary=\"{s}\" Open=\"board.open.{d}\" Done=\"goal.done.{d}\" Archive=\"goal.archive.{d}\"/>",
            .{ esc(firstLine(g.title, 56)), esc(meta), esc(prog), dot, esc(firstLine(g.summary, 140)), g.hq_chat_id, g.id, g.id },
        )));
    }
    r.Rwidget_set_visibility(box, if (active_n > 0) r.R_VISIBLE else r.R_COLLAPSED);
    if (active_n > 0) r.Rlabel_set_text(find("board.goals.title"), fmtZ("GOALS  ·  {d} active", .{active_n}));
}

fn updateBoardBadge() void {
    const unread = mirror.inboxUnreadCount(null) + mirror.openFollowUpCount();
    r.Rbutton_set_text(find("btn.board"), if (unread > 0) fmtZ("Board ({d})", .{unread}) else "Board");
}

fn rebuildBoardToday() void {
    const box = find("board.today.box");
    const list = find("board.today.list");
    if (box == r.R_INVALID_ID or list == r.R_INVALID_ID) return;
    r.Rwidget_clear_children(list);
    var open_n: usize = 0;
    const now_ms: i64 = @intCast(std.Io.Clock.real.now(io_global).toMilliseconds());
    for (mirror.followups.items) |f| {
        if (!f.isOpen()) continue;
        open_n += 1;
        const kind_lbl: []const u8 = switch (f.kind) {
            .reminder => "REMINDER",
            .waiting_on => "WAITING ON",
            .promised => "PROMISED",
        };
        const eff = f.effectiveDue();
        const overdue = eff > 0 and eff <= now_ms;
        const color: []const u8 = if (overdue) "#F5B83D" else if (f.kind == .waiting_on) "#8FA3D9" else "#B8BCC8";
        const meta = if (f.person.len > 0)
            fmtZ("{s} · {s} · [{s}]{s}", .{ kind_lbl, f.person, f.group, if (overdue) " · DUE" else if (f.state == .snoozed) " · SNOOZED" else "" })
        else
            fmtZ("{s} · [{s}]{s}", .{ kind_lbl, f.group, if (overdue) " · DUE" else if (f.state == .snoozed) " · SNOOZED" else "" });
        const card = build(fmtZ(
            "<Border Background=\"#1C1E26\" BorderColor=\"{s}\" BorderWidth=\"1\" CornerRadius=\"8\" Padding=\"10,8\" Width=\"300\">" ++
                "<VBox Spacing=\"4\">" ++
                "<Label Text=\"{s}\" TextSize=\"10\" Color=\"{s}\"/>" ++
                "<Label Text=\"{s}\" TextSize=\"13\" Color=\"#E6E8EF\" Wrap=\"true\"/>" ++
                "<HBox Spacing=\"4\">" ++
                "<Button Text=\"Done\" Style=\"Primary\" OnClicked=\"rem.done.{d}\" Cursor=\"Hand\"/>" ++
                "<Button Text=\"+15m\" Style=\"Flat\" OnClicked=\"rem.snz15.{d}\" Cursor=\"Hand\"/>" ++
                "<Button Text=\"+1h\" Style=\"Flat\" OnClicked=\"rem.snz60.{d}\" Cursor=\"Hand\"/>" ++
                "<Button Text=\"Tomorrow\" Style=\"Flat\" OnClicked=\"rem.snz1440.{d}\" Cursor=\"Hand\"/>" ++
                "</HBox></VBox></Border>",
            .{ if (overdue) "#F5B83D" else "#2F323C", esc(meta), color, esc(firstLine(f.title, 80)), f.id, f.id, f.id, f.id },
        ));
        _ = r.Rwidget_add_child(list, card);
    }
    r.Rwidget_set_visibility(box, if (open_n > 0) r.R_VISIBLE else r.R_COLLAPSED);
    if (open_n > 0) r.Rlabel_set_text(find("board.today.title"), fmtZ("TODAY  ·  {d} open reminders & commitments", .{open_n}));
}

var spend_req: u32 = 0;

fn modelPolicySyncForm() void {
    const p = mirror.model_policy;
    r.Rtext_input_set_text(find("mp.fast"), z(p.fast_model));
    r.Rtext_input_set_text(find("mp.strong"), z(p.strong_model));
    r.Rtext_input_set_text(find("mp.daily"), if (p.daily_budget_usd > 0) fmtZ("{d:.2}", .{p.daily_budget_usd}) else "");
    r.Rtext_input_set_text(find("mp.monthly"), if (p.monthly_budget_usd > 0) fmtZ("{d:.2}", .{p.monthly_budget_usd}) else "");
    r.Rcheckbox_set_checked(find("mp.alert"), if (p.alert_on_cap) r.R_TRUE else r.R_FALSE);
    spend_req = link.send(.{ .spend_summary = .{} });
}

fn modelPolicySave() void {
    const daily = std.fmt.parseFloat(f64, inputText("mp.daily")) catch 0;
    const monthly = std.fmt.parseFloat(f64, inputText("mp.monthly")) catch 0;
    _ = link.send(.{ .model_policy_set = .{
        .fast_model = inputText("mp.fast"),
        .strong_model = inputText("mp.strong"),
        .daily_budget_usd = @max(0, daily),
        .monthly_budget_usd = @max(0, monthly),
        .alert_on_cap = r.Rcheckbox_is_checked(find("mp.alert")) != 0,
    } });
    toast(r.R_TOAST_INFO, "Model tiers & spend guardrails saved.");
}

var board_send_ws_ids: std.ArrayList(u32) = .empty;

fn refreshBoardSendTargets() void {
    const combo = find("board.send.ws");
    r.Rcombo_box_clear_items(combo);
    board_send_ws_ids.clearRetainingCapacity();
    _ = r.Rcombo_box_add_item(combo, "Global (HQ)");
    board_send_ws_ids.append(gpa, 0) catch {};
    for (mirror.workspaces.items) |ws| {
        if (ws.archived) continue;
        _ = r.Rcombo_box_add_item(combo, z(ws.name));
        board_send_ws_ids.append(gpa, ws.id) catch {};
    }
    r.Rcombo_box_set_selected(combo, 0);
}

fn rebuildBoardInbox() void {
    const box = find("board.inbox.box");
    const list = find("board.inbox.list");
    r.Rwidget_clear_children(list);
    var open_n: usize = 0;
    var unread_n: usize = 0;
    var idx = mirror.inbox.items.len;
    while (idx > 0) {
        idx -= 1;
        const it = mirror.inbox.items[idx];
        if (!it.isOpen()) continue;
        open_n += 1;
        if (it.state == .unread) unread_n += 1;
        const dst = if (it.target_workspace == 0) "Global HQ" else if (mirror.workspace(it.target_workspace)) |w| w.name else "Workspace";
        const from_ws = if (it.from_workspace == 0) "" else if (mirror.workspace(it.from_workspace)) |w| fmtZ(" ({s})", .{w.name}) else "";
        const meta = fmtZ("#{d}  ·  {s}  ·  {t}  ·  from {t}{s}", .{ it.id, dst, it.kind, it.from_kind, from_ws });
        const state_txt: []const u8 = switch (it.state) {
            .unread => "Unread",
            .read => if (it.read_by_chat != 0) fmtZ("Read by chat {d}", .{it.read_by_chat}) else "Read",
            .in_progress => if (it.claimed_chat != 0) fmtZ("In progress  ·  chat {d}", .{it.claimed_chat}) else "In progress",
            else => "",
        };
        const dot: []const u8 = switch (it.state) {
            .unread => if (it.priority == .high) "#F5B83D" else "#4DA3FF",
            .read => "#8E93A4",
            .in_progress => "#3DD68C",
            else => "#4A4F5C",
        };
        const edge: []const u8 = if (it.state == .unread) "#2D466B" else "#2F323C";
        const has_chat = it.claimed_chat != 0 and mirror.chat(it.claimed_chat) != null;
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<InboxCard Title=\"{s}\" Meta=\"{s}\" State=\"{s}\" Dot=\"{s}\" Edge=\"{s}\" Body=\"{s}\" Start=\"inbox.start.{d}\" Read=\"inbox.read.{d}\" Dismiss=\"inbox.dismiss.{d}\" Unread=\"{}\" HasChat=\"{}\" OpenChat=\"board.open.{d}\"/>",
            .{ esc(firstLine(it.subject, 56)), esc(meta), esc(state_txt), dot, edge, esc(firstLine(it.body, 140)), it.id, it.id, it.id, it.state == .unread, has_chat, it.claimed_chat },
        )));
    }
    r.Rwidget_set_visibility(box, if (open_n > 0) r.R_VISIBLE else r.R_COLLAPSED);
    if (open_n > 0) {
        r.Rlabel_set_text(find("board.inbox.title"), fmtZ("INBOX  ·  {d} open ({d} unread)", .{ open_n, unread_n }));
    }
}

/// The answer to a task_read, a task_run, a task_input.
fn tasksReply(rep: protocol.Reply) bool {
    if (rep.id == tasks_run_req and tasks_run_req != 0) {
        tasks_run_req = 0;
        if (!rep.ok) {
            toast(r.R_TOAST_ERROR, fmtZ("The command did not start: {s}", .{rep.err}));
            return true;
        }
        r.Rtext_input_set_text(find("tasks.run.cmd"), "");
        // its output, at once
        if (rep.chat) |id| taskView(id);
        return true;
    }
    if (rep.id == tasks_input_req and tasks_input_req != 0) {
        tasks_input_req = 0;
        if (!rep.ok) toast(r.R_TOAST_ERROR, if (std.mem.eql(u8, rep.err, "NoInput")) "Its input is closed." else if (std.mem.eql(u8, rep.err, "TaskNotRunning")) "It is not running." else if (std.mem.eql(u8, rep.err, "InputFull")) "1 MB of input waits already: it does not read its input." else rep.err);
        return true;
    }
    if (rep.id != tasks_req or tasks_req == 0) return false;
    tasks_req = 0;
    if (!rep.ok) {
        r.Rlabel_set_text(find("tasks.out.title"), fmtZ("Its output cannot be read: {s}", .{rep.err}));
        return true;
    }
    if (rep.total == tasks_total and rep.total != 0) return true;
    tasks_total = rep.total;
    const view = find("tasks.output");
    r.Rtext_editor_set_text(view, z(if (rep.output.len > 0) rep.output else "(nothing yet)"));
    const lines = r.Rtext_editor_get_line_count(view);
    if (lines > 0) r.Rtext_editor_scroll_to_line(view, lines - 1);
    r.Rlabel_set_text(find("tasks.out.title"), fmtZ("Task {d}: {s} shown of {s}", .{ tasks_view, taskSizeText(rep.output.len), taskSizeText(rep.total) }));
    return true;
}

// ---------------------------------------------------------------------------
//  SSH panel: the hosts of the agents' ssh tool
// ---------------------------------------------------------------------------

/// The last test of each host (by name): its dot, and its line under the
/// row for the one tested last.
const SshStatus = struct { ok: bool, text: []const u8 };
var ssh_status: std.StringHashMapUnmanaged(SshStatus) = .empty;
var ssh_last_tested: []const u8 = "";

/// `host` matches every word of the search (name, address, auth, description).
fn sshMatches(h: types.SshHost, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |w| {
        const hay = [_][]const u8{ h.name, h.host, h.user, h.description, h.auth.label(), h.folder, h.python };
        const found = for (hay) |text| {
            if (std.ascii.findIgnoreCase(text, w) != null) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

fn rebuildSsh() void {
    const list = find("ssh.list");
    r.Rwidget_clear_children(list);
    const query = std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(find("ssh.search")) orelse ""), " \t");
    var shown: usize = 0;
    for (mirror.ssh_hosts, 0..) |h, i| {
        if (!sshMatches(h, query)) continue;
        shown += 1;
        const addr0 = if (h.kind == .fts) fmtZ("fts {s}:{d}", .{ h.host, h.port }) else if (h.port == 22) fmtZ("{s}@{s}", .{ h.user, h.host }) else fmtZ("{s}@{s}:{d}", .{ h.user, h.host, h.port });
        const addr1 = if (h.via.len > 0) fmtZ("{s} via {s}", .{ addr0, h.via }) else addr0;
        const addr = if (h.folder.len > 0) fmtZ("{s}  {s}", .{ addr1, h.folder }) else addr1;
        const st = ssh_status.get(h.name);
        var tip: std.ArrayList(u8) = .empty;
        tip.print(tmp, "{s}  ·  {s}", .{ addr, if (h.kind == .fts) "fts.exe, with its token" else h.auth.label() }) catch {};
        if (h.key_path.len > 0) tip.print(tmp, "  ·  key: {s}", .{h.key_path}) catch {};
        if (h.folder.len > 0) tip.print(tmp, "  ·  folder: {s}", .{h.folder}) catch {};
        if (h.python.len > 0) tip.print(tmp, "  ·  Python: {s}", .{h.python}) catch {};
        if (h.via.len > 0) tip.print(tmp, "  ·  through {s}", .{h.via}) catch {};
        if (h.forward_agent) tip.appendSlice(tmp, "  ·  the server's ssh-agent is forwarded") catch {};
        if (h.description.len > 0) tip.print(tmp, "  ·  {s}", .{h.description}) catch {};
        if (h.auth.needsSecret() and !h.has_secret) tip.appendSlice(tmp, "  ·  the server has no password or passphrase for it: Edit to give it") catch {};
        if (st) |x| tip.print(tmp, "  ·  last test: {s}", .{x.text}) catch {};
        const status: []const u8 = if (st != null and std.mem.eql(u8, ssh_last_tested, h.name)) st.?.text else "";
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<SshRow Title=\"{s}\" Address=\"{s}\" Auth=\"{s}\" Tip=\"{s}\" Dot=\"{s}\" Warn=\"{}\" Status=\"{s}\" StatusColor=\"{s}\" Trusted=\"{}\" Trust=\"ssh.trust.{d}\" Test=\"ssh.test.{d}\" Edit=\"ssh.edit.{d}\" Remove=\"ssh.remove.{d}\"/>",
            .{
                esc(if (h.via.len > 0) fmtZ("{s}  · via {s}", .{ h.name, h.via }) else z(h.name)), esc(addr),
                esc(switch (h.auth) {
                    .password => "password",
                    .key => "key",
                    .key_passphrase => "key + passphrase",
                }),
                esc(tip.items),
                if (st) |x| (if (x.ok) "#3DD68C" else "#F2A7AE") else "#4A4F5C",
                h.auth.needsSecret() and !h.has_secret,
                esc(status),
                if (st) |x| (if (x.ok) "#3DD68C" else "#F2A7AE") else "#8C91A0",
                sshTrusted(h.name),
                i,
                i,
                i,
                i,
            },
        )));
    }
    const n = mirror.ssh_hosts.len;
    r.Rlabel_set_text(find("ssh.count"), if (n == 0)
        "No hosts yet: \"+ Add\" one, and the agents get the ssh tool."
    else if (query.len > 0)
        fmtZ("{d} of {d} hosts", .{ shown, n })
    else
        fmtZ("{d} host{s}", .{ n, if (n == 1) "" else "s" }));
}

/// A trusted host: rules for ssh and ssh_run_script with its name and ":"
/// (every workspace).
const trusted_tools = [_][]const u8{ "ssh", "ssh_run_script", "python" };

fn sshTrusted(name: []const u8) bool {
    for (mirror.rules) |rl| {
        if (rl.workspace != 0 or !std.mem.eql(u8, rl.tool, "ssh")) continue;
        if (rl.prefix.len == name.len + 1 and std.mem.startsWith(u8, rl.prefix, name) and rl.prefix[name.len] == ':') return true;
    }
    return false;
}

fn sshSetTrust(i: usize, on: bool) void {
    if (i >= mirror.ssh_hosts.len) return;
    const prefix = std.fmt.allocPrint(gpa, "{s}:", .{mirror.ssh_hosts[i].name}) catch return;
    if (on) {
        for (trusted_tools) |t| _ = link.send(.{ .rule_add = .{ .rule = .{ .tool = t, .prefix = prefix } } });
        return;
    }
    // its rules, the last first (each removal moves the ones after it)
    var k = mirror.rules.len;
    while (k > 0) {
        k -= 1;
        const rl = mirror.rules[k];
        if (rl.workspace != 0 or !std.mem.eql(u8, rl.prefix, prefix)) continue;
        for (trusted_tools) |t| if (std.mem.eql(u8, rl.tool, t)) {
            _ = link.send(.{ .rule_remove = .{ .index = @intCast(k) } });
            break;
        };
    }
}

/// The host being edited (its name), or none: the form adds one.
var ssh_editing: ?[]const u8 = null;
/// The request of the form's Save, and of a row's Test (with its row).
var ssh_save_req: u32 = 0;
var ssh_test_req: u32 = 0;
var ssh_remove_req: u32 = 0;
var ssh_test_name: []const u8 = "";

fn sshHint(text: []const u8, bad: bool) void {
    const hint = find("ssh.new.hint");
    r.Rlabel_set_text(hint, z(text));
    _ = r.Rwidget_set_attribute(hint, "Color", if (bad) "#F2A7AE" else "#3DD68C");
}

/// The form's hint when nothing is wrong: for the host being edited or added, and its login.
fn sshNeutralHint() void {
    const fts_host = r.Rcombo_box_get_selected(find("ssh.new.auth")) == 3;
    sshHint(if (ssh_editing != null)
        (if (fts_host) "Change what you need; the token stays if left empty." else "Change what you need; the password or passphrase stays if left empty.")
    else if (fts_host)
        "Start fts.exe there with --token and --allow-exec; plain HTTP: a trusted network or a tunnel."
    else
        "New hosts' keys are trusted the first time, then checked.", false);
}
/// The form's fields for the way to log in chosen.
fn sshAuthChanged() void {
    const auth = r.Rcombo_box_get_selected(find("ssh.new.auth"));
    // 3: fts.exe (a Windows machine without ssh): its address, its token
    const fts_host = auth == 3;
    _ = r.Rwidget_set_attribute(find("ssh.new.addr"), "Placeholder", if (fts_host) "host:port of fts.exe (it runs with --allow-exec)" else "user@host, or user@host:port");
    _ = r.Rwidget_set_attribute(find("ssh.new.folder"), "Placeholder", if (fts_host) "Its folder (optional): inside the one fts.exe serves, e.g. projects/run1" else "Its folder (optional): where commands start, e.g. /data/runs");
    _ = r.Rwidget_set_attribute(find("ssh.new.python"), "Placeholder", if (fts_host) "Its Python (optional): python, or C:\\Python312\\python.exe" else "Its Python (optional): a venv's, e.g. /opt/venvs/ana/bin/python");
    r.Rwidget_set_visibility(find("ssh.new.key"), if (auth == 0 or fts_host) r.R_COLLAPSED else r.R_VISIBLE);
    r.Rwidget_set_visibility(find("ssh.new.route"), if (fts_host) r.R_COLLAPSED else r.R_VISIBLE);
    r.Rwidget_set_visibility(find("ssh.new.agent"), if (fts_host) r.R_COLLAPSED else r.R_VISIBLE);
    const secret = find("ssh.new.secret");
    r.Rwidget_set_visibility(secret, if (auth == 1) r.R_COLLAPSED else r.R_VISIBLE);
    const kept = if (ssh_editing) |name| for (mirror.ssh_hosts) |h| {
        if (std.mem.eql(u8, h.name, name)) break h.has_secret;
    } else false else false;
    _ = r.Rwidget_set_attribute(secret, "Placeholder", if (fts_host)
        (if (kept) "Token (empty: keep the one the server has)" else "Token (the --token of fts.exe)")
    else if (auth == 0)
        (if (kept) "Password (empty: keep the one the server has)" else "Password")
    else
        (if (kept) "Passphrase (empty: keep the one the server has)" else "Passphrase of the key"));
    sshNeutralHint();
}

fn onSshSearch(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    rebuildSsh();
}

fn sshShowForm(show: bool) void {
    r.Rwidget_set_visibility(find("ssh.form"), if (show) r.R_VISIBLE else r.R_COLLAPSED);
}

/// The Via choices: "Directly", then the other ssh hosts; `via` chosen.
fn sshFillVia(via: []const u8, self: []const u8) void {
    const combo = find("ssh.new.via");
    r.Rcombo_box_clear_items(combo);
    _ = r.Rcombo_box_add_item(combo, "Directly");
    var chosen: c_int = 0;
    var n: c_int = 1;
    for (mirror.ssh_hosts) |h| {
        if (h.kind != .ssh or std.mem.eql(u8, h.name, self)) continue;
        _ = r.Rcombo_box_add_item(combo, z(h.name));
        if (std.mem.eql(u8, h.name, via)) chosen = n;
        n += 1;
    }
    r.Rcombo_box_set_selected(combo, chosen);
}

/// The host chosen in Via ("": directly).
fn sshVia() []const u8 {
    const combo = find("ssh.new.via");
    const i = r.Rcombo_box_get_selected(combo);
    if (i <= 0) return "";
    return std.mem.span(r.Rcombo_box_get_item_text(combo, i) orelse return "");
}

fn sshClearForm() void {
    ssh_editing = null;
    sshFillVia("", "");
    r.Rcheckbox_set_checked(find("ssh.new.agent"), r.R_FALSE);
    inline for (.{ "ssh.new.name", "ssh.new.addr", "ssh.new.key", "ssh.new.secret", "ssh.new.about", "ssh.new.folder", "ssh.new.python" }) |n| r.Rtext_input_set_text(find(n), "");
    r.Rlabel_set_text(find("ssh.form.title"), "ADD A HOST");
    r.Rbutton_set_text(find("ssh.new.save"), "Add");
    r.Rwidget_set_enabled(find("ssh.new.name"), r.R_TRUE);
    sshAuthChanged();
}

fn sshEdit(i: usize) void {
    if (i >= mirror.ssh_hosts.len) return;
    const h = mirror.ssh_hosts[i];
    ssh_editing = gpa.dupe(u8, h.name) catch return;
    r.Rtext_input_set_text(find("ssh.new.name"), z(h.name));
    r.Rwidget_set_enabled(find("ssh.new.name"), r.R_FALSE);
    r.Rtext_input_set_text(find("ssh.new.addr"), if (h.kind == .fts) fmtZ("{s}:{d}", .{ h.host, h.port }) else if (h.port == 22) fmtZ("{s}@{s}", .{ h.user, h.host }) else fmtZ("{s}@{s}:{d}", .{ h.user, h.host, h.port }));
    r.Rcombo_box_set_selected(find("ssh.new.auth"), if (h.kind == .fts) 3 else switch (h.auth) {
        .password => 0,
        .key => 1,
        .key_passphrase => 2,
    });
    r.Rtext_input_set_text(find("ssh.new.key"), z(h.key_path));
    r.Rtext_input_set_text(find("ssh.new.secret"), "");
    r.Rtext_input_set_text(find("ssh.new.about"), z(h.description));
    r.Rtext_input_set_text(find("ssh.new.folder"), z(h.folder));
    r.Rtext_input_set_text(find("ssh.new.python"), z(h.python));
    sshFillVia(h.via, h.name);
    r.Rcheckbox_set_checked(find("ssh.new.agent"), if (h.forward_agent) r.R_TRUE else r.R_FALSE);
    sshShowForm(true);
    r.Rlabel_set_text(find("ssh.form.title"), fmtZ("EDIT {s}", .{h.name}));
    r.Rbutton_set_text(find("ssh.new.save"), "Save");
    sshAuthChanged();
    sshNeutralHint();
}

fn sshSave() void {
    const text = struct {
        fn of(name: [*:0]const u8) []const u8 {
            return std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(find(name)) orelse ""), " \t");
        }
    }.of;
    const name = text("ssh.new.name");
    const addr = text("ssh.new.addr");
    if (r.Rcombo_box_get_selected(find("ssh.new.auth")) == 3) return ftsSave(name, addr, text("ssh.new.about"), text("ssh.new.folder"), text("ssh.new.python"));
    const auth: types.SshAuth = switch (r.Rcombo_box_get_selected(find("ssh.new.auth"))) {
        0 => .password,
        1 => .key,
        else => .key_passphrase,
    };
    const key = text("ssh.new.key");
    // (a password may start or end with a space: as typed)
    const secret = std.mem.span(r.Rtext_input_get_text(find("ssh.new.secret")) orelse "");
    if (name.len == 0) return sshHint("A name, please: the agent calls the host by it.", true);
    const at = std.mem.lastIndexOfScalar(u8, addr, '@') orelse return sshHint("The address: user@host, or user@host:port.", true);
    var host = addr[at + 1 ..];
    var port: u16 = 22;
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |c| {
        port = std.fmt.parseInt(u16, host[c + 1 ..], 10) catch return sshHint("The port after ':' must be a number.", true);
        host = host[0..c];
    }
    if (auth != .password and key.len == 0) return sshHint("The private key file, please (its path on the server's computer).", true);
    const kept = if (ssh_editing) |n| for (mirror.ssh_hosts) |h| {
        if (std.mem.eql(u8, h.name, n)) break h.has_secret and h.auth.needsSecret() == auth.needsSecret();
    } else false else false;
    if (auth.needsSecret() and secret.len == 0 and !kept) return sshHint(if (auth == .password) "The password, please." else "The key's passphrase, please.", true);
    const h: types.SshHost = .{
        .name = gpa.dupe(u8, name) catch return,
        .host = gpa.dupe(u8, host) catch return,
        .port = port,
        .user = gpa.dupe(u8, addr[0..at]) catch return,
        .auth = auth,
        .key_path = gpa.dupe(u8, key) catch return,
        .description = gpa.dupe(u8, text("ssh.new.about")) catch return,
        .folder = gpa.dupe(u8, text("ssh.new.folder")) catch return,
        .python = gpa.dupe(u8, text("ssh.new.python")) catch return,
        .via = gpa.dupe(u8, sshVia()) catch return,
        .forward_agent = r.Rcheckbox_is_checked(find("ssh.new.agent")) != 0,
    };
    const sec: ?[]const u8 = if (!auth.needsSecret()) "" else if (secret.len == 0) null else gpa.dupe(u8, secret) catch return;
    ssh_save_req = link.send(.{ .ssh_host_set = .{ .host = h, .secret = sec } });
    sshHint("Saving...", false);
}

/// An fts host: "host:port" and its token.
fn ftsSave(name: []const u8, addr: []const u8, about: []const u8, folder: []const u8, python: []const u8) void {
    const secret = std.mem.span(r.Rtext_input_get_text(find("ssh.new.secret")) orelse "");
    if (name.len == 0) return sshHint("A name, please: the agent calls the host by it.", true);
    const c = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return sshHint("The address of fts.exe: host:port (the --port it was started with).", true);
    const port = std.fmt.parseInt(u16, addr[c + 1 ..], 10) catch return sshHint("The port after ':' must be a number.", true);
    const host = std.mem.trim(u8, addr[0..c], " ");
    if (host.len == 0) return sshHint("The address of fts.exe: host:port.", true);
    const kept = if (ssh_editing) |n| for (mirror.ssh_hosts) |h| {
        if (std.mem.eql(u8, h.name, n)) break h.has_secret and h.kind == .fts;
    } else false else false;
    if (secret.len == 0 and !kept) return sshHint("The token, please (the --token fts.exe was started with).", true);
    const h: types.SshHost = .{
        .name = gpa.dupe(u8, name) catch return,
        .kind = .fts,
        .host = gpa.dupe(u8, host) catch return,
        .port = port,
        .user = "",
        .auth = .password,
        .description = gpa.dupe(u8, about) catch return,
        .folder = gpa.dupe(u8, folder) catch return,
        .python = gpa.dupe(u8, python) catch return,
    };
    const sec: ?[]const u8 = if (secret.len == 0) null else gpa.dupe(u8, secret) catch return;
    ssh_save_req = link.send(.{ .ssh_host_set = .{ .host = h, .secret = sec } });
    sshHint("Saving...", false);
}

fn sshTest(i: usize) void {
    if (i >= mirror.ssh_hosts.len) return;
    const name = gpa.dupe(u8, mirror.ssh_hosts[i].name) catch return;
    ssh_last_tested = name;
    ssh_status.put(gpa, name, .{ .ok = true, .text = "Connecting..." }) catch {};
    ssh_test_name = name;
    ssh_test_req = link.send(.{ .ssh_host_test = .{ .name = name } });
    rebuildSsh();
}

fn sshReply(rep: protocol.Reply) bool {
    if (tasksReply(rep)) return true;
    if (rep.id == ssh_save_req and ssh_save_req != 0) {
        ssh_save_req = 0;
        if (rep.ok) {
            sshClearForm();
            sshShowForm(false);
            sshNeutralHint();
        } else {
            const why: []const u8 = if (std.mem.eql(u8, rep.err, "BadName"))
                "The name: letters, digits, - and _ only."
            else if (std.mem.eql(u8, rep.err, "BadHost"))
                "The host: a name or an address, without spaces."
            else if (std.mem.eql(u8, rep.err, "BadUser"))
                "The user name: no spaces, @ or :."
            else if (std.mem.eql(u8, rep.err, "NoKeyFile"))
                "The private key file, please."
            else if (std.mem.eql(u8, rep.err, "BadPython"))
                "The Python: a path and options only (no ; | & $ or quotes)."
            else if (std.mem.eql(u8, rep.err, "BadVia"))
                "Via: an ssh host that is set up, no loop, 3 hosts on the way at most (an fts host has none)."
            else if (std.mem.eql(u8, rep.err, "HostInUse"))
                "Another host goes through this one (its Via): it stays an ssh host."
            else
                rep.err;
            sshHint(why, true);
        }
        return true;
    }
    if (rep.id == ssh_remove_req and ssh_remove_req != 0) {
        ssh_remove_req = 0;
        if (!rep.ok) toast(r.R_TOAST_ERROR, if (std.mem.eql(u8, rep.err, "HostInUse")) "Another host goes through it (its Via): change that one first." else fmtZ("The server refused: {s}", .{rep.err}));
        return true;
    }
    if (rep.id == ssh_test_req and ssh_test_req != 0) {
        ssh_test_req = 0;
        const text = if (rep.output.len > 0) rep.output else if (rep.ok) "Connected." else rep.err;
        ssh_status.put(gpa, ssh_test_name, .{ .ok = rep.ok, .text = gpa.dupe(u8, std.mem.trim(u8, text, " \r\n")) catch "" }) catch {};
        if (panel_page == 3) rebuildSsh();
        return true;
    }
    return false;
}

fn onPanelUsage(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(0);
}
fn onPanelMcp(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(1);
}
fn onPanelPerm(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showPanel(2);
}
// ---------------------------------------------------------------------------
//  The Files page of the sidebar (files.zig does the work): the folder of
//  the current workspace on the server, as a tree. Folders are read when
//  they are opened; a right click opens a menu; files dropped on the tree
//  are uploaded; transfers show their progress.
// ---------------------------------------------------------------------------

var w_side_pages: r.Rid = r.R_INVALID_ID;
var w_tab_chats: r.Rid = r.R_INVALID_ID;
var w_tab_files: r.Rid = r.R_INVALID_ID;
var w_files_tree: r.Rid = r.R_INVALID_ID;
var w_files_where: r.Rid = r.R_INVALID_ID;
var w_transfers: r.Rid = r.R_INVALID_ID;
var files_shown = false;

/// The workspace whose folder the tree shows (0: none yet).
var files_ws: u32 = 0;

const FileNode = struct {
    /// TreeTable node id (> 0; 0 is invisible root).
    item: c_int,
    /// Relative to the workspace's folder, '/' separated ("" the root).
    path: []const u8,
    is_dir: bool,
    size: u64 = 0,
    /// Its entries are in the tree (folders), or being read.
    loaded: bool = false,
    loading: bool = false,
};

var file_nodes: std.ArrayList(FileNode) = .empty;
/// TreeTable node id -> index in file_nodes.
var file_node_map: std.AutoHashMapUnmanaged(c_int, usize) = .empty;
/// A list job -> the folder it reads (index in file_nodes; null: the root).
var list_jobs: std.AutoHashMapUnmanaged(u32, ?usize) = .empty;
var files_drag_start: ?struct { x: f32, y: f32 } = null;

fn onSideChats(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showSidePage(false);
}

fn onSideFiles(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    showSidePage(true);
}

fn showSidePage(show_files: bool) void {
    files_shown = show_files;
    r.Rswitcher_set_index(w_side_pages, if (show_files) 1 else 0);
    const chats_bg = find("tab.chats.bg");
    const files_bg = find("tab.files.bg");
    if (chats_bg != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(chats_bg, "Background", if (show_files) "transparent" else "#2B303E");
    if (files_bg != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(files_bg, "Background", if (show_files) "#2B303E" else "transparent");
    _ = r.Rwidget_set_attribute(w_tab_chats, "Color.Text", if (show_files) "#8B90A0" else "#F2F4F8");
    _ = r.Rwidget_set_attribute(w_tab_files, "Color.Text", if (show_files) "#F2F4F8" else "#8B90A0");
    if (show_files) filesForCurrent(false);
}

/// The host whose files the tree shows ("": the workspace's folder).
var files_host: []const u8 = "";

/// The places of the Files page: the workspace's folder, then each host
/// (with an agent server: it keeps their secrets). A host that is gone:
/// back to the folder.
fn filesPlaces() void {
    const combo = find("files.place");
    r.Rcombo_box_clear_items(combo);
    _ = r.Rcombo_box_add_item(combo, "This workspace's folder");
    var chosen: c_int = 0;
    var n: c_int = 1;
    if (files.hosts_available) for (mirror.ssh_hosts) |h| {
        _ = r.Rcombo_box_add_item(combo, fmtZ("{s}: {s}", .{ if (h.kind == .fts) "fts" else "ssh", h.name }));
        if (std.mem.eql(u8, h.name, files_host)) chosen = n;
        n += 1;
    };
    r.Rcombo_box_set_selected(combo, chosen);
    r.Rwidget_set_visibility(combo, if (n > 1) r.R_VISIBLE else r.R_COLLAPSED);
    if (files_host.len > 0 and chosen == 0) {
        files_host = "";
        if (files_shown) filesForCurrent(true);
    }
}

fn onFilesPlace() void {
    const combo = find("files.place");
    const i = r.Rcombo_box_get_selected(combo);
    var name: []const u8 = "";
    if (i > 0) {
        const text = std.mem.span(r.Rcombo_box_get_item_text(combo, i) orelse return);
        const colon = std.mem.indexOf(u8, text, ": ") orelse return;
        name = gpa.dupe(u8, text[colon + 2 ..]) catch return;
    }
    if (std.mem.eql(u8, name, files_host)) return;
    files_host = name;
    filesForCurrent(true);
}

/// The tree shows the current chat's workspace, or the host chosen (read
/// again with `force`).
fn filesForCurrent(force: bool) void {
    if (files_host.len > 0) {
        const place = files.hostPlace(files_host);
        if (!force and files_ws == place) return;
        files_ws = place;
        resetFileTree();
        for (mirror.ssh_hosts) |h| if (std.mem.eql(u8, h.name, files_host)) {
            const where = if (h.kind == .fts) fmtZ("fts {s}:{d}", .{ h.host, h.port }) else fmtZ("{s}@{s}", .{ h.user, h.host });
            r.Rlabel_set_text(w_files_where, fmtZ("{s}  ·  {s}{s}{s}{s}", .{ h.name, where, if (h.via.len > 0) " via " else "", h.via, if (h.folder.len > 0) fmtZ("  ·  {s}", .{h.folder}) else if (h.kind == .fts) "" else "  ·  home" }));
        };
        listFolder(null);
        return;
    }
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    // a chat in its own worktree: that folder (the id of the chat that has it)
    if (chatWorktree(c)) |own| {
        const wt = own.wt;
        if (!force and files_ws == own.chat) return;
        files_ws = own.chat;
        files.setRoot(own.chat, wt.folder);
        resetFileTree();
        r.Rlabel_set_text(w_files_where, fmtZ("{s}  ·  worktree {s}  ·  {s}", .{ ws.name, wt.branch, shortPath(wt.folder) }));
        listFolder(null);
        return;
    }
    if (!force and files_ws == ws.id) return;
    files_ws = ws.id;
    resetFileTree();
    if (ws.root.len == 0) {
        r.Rlabel_set_text(w_files_where, fmtZ("{s}: this workspace has no folder.", .{ws.name}));
        return;
    }
    r.Rlabel_set_text(w_files_where, fmtZ("{s}  ·  {s}", .{ ws.name, shortPath(ws.root) }));
    listFolder(null);
}

/// The worktree a chat's tools work in (its own, or the chat's that started
/// it), while it is there, with that chat's id.
fn chatWorktree(c0: *const Chat) ?struct { chat: u32, wt: types.Worktree } {
    var c = c0;
    for (0..16) |_| {
        if (c.worktree) |wt| return if (wt.state == .discarded) null else .{ .chat = c.id, .wt = wt };
        if (c.parent == 0) return null;
        c = mirror.chat(c.parent) orelse return null;
    }
    return null;
}

/// The end of a long path: "...\scratchpad\ws".
fn shortPath(p: []const u8) []const u8 {
    if (p.len <= 36) return p;
    var seps: usize = 0;
    var i = p.len;
    while (i > 0) {
        i -= 1;
        if (p[i] == '\\' or p[i] == '/') {
            seps += 1;
            if (seps == 2) return fmtZ("...{s}", .{p[i..]});
        }
    }
    return p;
}

fn resetFileTree() void {
    r.Rtable_clear_rows(w_files_tree);
    for (file_nodes.items) |n| gpa.free(n.path);
    file_nodes.clearRetainingCapacity();
    file_node_map.clearRetainingCapacity();
    list_jobs.clearRetainingCapacity();
}

fn nodeOf(tt_node: c_int) ?usize {
    if (tt_node <= 0) return null;
    return file_node_map.get(tt_node);
}

fn onFilesExpanded(_: r.Rid, tt_node: c_int, expanded: c_int, _: ?*anyopaque) callconv(.c) void {
    if (expanded == 0) return;
    const i = nodeOf(tt_node) orelse return;
    const n = file_nodes.items[i];
    if (n.is_dir and !n.loaded and !n.loading) listFolder(i);
}

/// Reads a folder (null: the root) into the tree.
fn listFolder(node: ?usize) void {
    const path = if (node) |i| file_nodes.items[i].path else "";
    const job = files.submit(.{ .kind = .list, .workspace = files_ws, .path = path }) orelse {
        r.Rlabel_set_text(w_files_where, "The files are not available (no server).");
        return;
    };
    if (node) |i| file_nodes.items[i].loading = true;
    list_jobs.put(gpa, job.id, node) catch {};
}

fn lessEntry(_: void, a: files.Entry, b: files.Entry) bool {
    if (a.is_dir != b.is_dir) return a.is_dir;
    return std.ascii.lessThanIgnoreCase(a.path, b.path);
}

fn fileIcon(path: []const u8, is_dir: bool) r.Rid {
    if (is_dir) return r.Ricon_get("folder");
    if (isImageName(path)) return r.Ricon_get("image");
    return r.Ricon_get("file");
}

/// A folder's entries arrived: they replace what was under it.
fn fillFolder(node: ?usize, entries: []files.Entry) void {
    const parent_node: c_int = if (node) |i| file_nodes.items[i].item else 0;
    const parent_path: []const u8 = if (node) |i| file_nodes.items[i].path else "";
    if (node) |i| {
        if (r.Rtree_table_is_node_valid(w_files_tree, parent_node) == 0) return;
        while (r.Rtree_table_get_child_count(w_files_tree, parent_node) > 0) {
            const ch = r.Rtree_table_get_child(w_files_tree, parent_node, 0);
            _ = file_node_map.remove(ch);
            r.Rtree_table_remove_node(w_files_tree, ch);
        }
        file_nodes.items[i].loaded = true;
        file_nodes.items[i].loading = false;
    } else {
        r.Rtable_clear_rows(w_files_tree);
        file_node_map.clearRetainingCapacity();
    }
    std.mem.sort(files.Entry, entries, {}, lessEntry);
    for (entries) |e| {
        const path = if (parent_path.len == 0) gpa.dupe(u8, e.path) catch continue else std.fmt.allocPrint(gpa, "{s}/{s}", .{ parent_path, e.path }) catch continue;
        const tt_node = r.Rtree_table_add_node(w_files_tree, parent_node, null);
        if (tt_node <= 0) {
            gpa.free(path);
            continue;
        }
        r.Rtree_table_set_node_cell(w_files_tree, tt_node, 0, z(e.path));
        r.Rtree_table_set_node_cell(w_files_tree, tt_node, 1, if (e.is_dir) "" else z(sizeText(e.size)));
        r.Rtree_table_set_node_icon(w_files_tree, tt_node, fileIcon(e.path, e.is_dir));
        if (e.is_dir) r.Rtree_table_set_node_has_children(w_files_tree, tt_node, r.R_TRUE);
        const idx = file_nodes.items.len;
        file_nodes.append(gpa, .{ .item = tt_node, .path = path, .is_dir = e.is_dir, .size = e.size }) catch continue;
        file_node_map.put(gpa, tt_node, idx) catch {};
    }
    if (entries.len == 0 and node == null) r.Rlabel_set_text(w_files_where, fmtZ("{s}  (empty)", .{std.mem.span(r.Rlabel_get_text(w_files_where) orelse "")}));
}

/// Every tick: folders just opened are read; finished jobs are applied; the
/// transfers' rows follow their progress.
fn filesTick() void {
    if (files_shown) {
        for (file_nodes.items, 0..) |n, i| {
            if (n.is_dir and !n.loaded and !n.loading and r.Rtree_table_is_node_valid(w_files_tree, n.item) != 0 and r.Rtree_table_is_expanded(w_files_tree, n.item) != 0) listFolder(i);
        }
    }
    var done: std.ArrayList(*files.Job) = .empty;
    defer done.deinit(gpa);
    files.poll(&done, gpa);
    for (done.items) |j| {
        defer files.free(j);
        // an open file's (read, save, check)
        if (editorJobDone(j)) continue;
        switch (j.kind) {
            .list => {
                if (startFolderDownload(j)) continue;
                const node = list_jobs.fetchRemove(j.id) orelse continue;
                if (j.workspace != files_ws) continue;
                if (j.failed) {
                    toast(r.R_TOAST_WARNING, fmtZ("{s}: {s}", .{ if (j.path.len == 0) "The folder" else j.path, j.message }));
                    if (node.value) |i| file_nodes.items[i].loading = false;
                    continue;
                }
                fillFolder(node.value, j.entries);
            },
            .download => {
                if (j.failed) toast(r.R_TOAST_WARNING, fmtZ("Download of {s}: {s}", .{ j.path, j.message })) else if (j.open_after) {
                    // (an "Open": the downloaded copy opens)
                    shellOpen(j.other);
                } else toast(r.R_TOAST_SUCCESS, fmtZ("Downloaded to {s}", .{j.other}));
            },
            else => {
                if (j.failed) {
                    toast(r.R_TOAST_WARNING, fmtZ("{s}: {s}", .{ j.path, j.message }));
                } else if (j.kind == .upload) {
                    toast(r.R_TOAST_SUCCESS, fmtZ("Uploaded {s}", .{std.fs.path.basename(j.other)}));
                } else if (j.kind == .archive) {
                    toast(r.R_TOAST_SUCCESS, fmtZ("Made {s}", .{j.path}));
                } else if (j.kind == .extract) {
                    toast(r.R_TOAST_SUCCESS, fmtZ("Extracted into {s}", .{j.other}));
                }
                // the folder it changed is read again
                if (j.workspace == files_ws) refreshFolderOf(j.path);
                if ((j.kind == .move or j.kind == .extract) and j.workspace == files_ws) refreshFolderOf(j.other);
            },
        }
    }
    showTransfers();
}

/// Reads again the folder that holds `path` (the root for a top entry).
fn refreshFolderOf(path: []const u8) void {
    const parent = std.fs.path.dirnamePosix(path) orelse "";
    if (parent.len == 0) return listFolder(null);
    for (file_nodes.items, 0..) |n, i| {
        if (n.is_dir and std.mem.eql(u8, n.path, parent) and r.Rtree_table_is_node_valid(w_files_tree, n.item) != 0) return listFolder(i);
    }
    listFolder(null);
}

/// The rows of the transfers that run (made again each tick: a few).
fn showTransfers() void {
    var running: std.ArrayList(*files.Job) = .empty;
    defer running.deinit(gpa);
    files.running(&running, gpa);
    r.Rwidget_clear_children(w_transfers);
    r.Rwidget_set_visibility(w_transfers, if (running.items.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
    for (running.items) |j| {
        const row = build(fmtZ("<TransferRow Cancel=\"xfer.cancel.{d}\"/>", .{j.id}));
        const up = j.kind == .upload;
        setLabel(row, "name", fmtZ("{s} {s}", .{ if (up) "Up" else "Down", std.fs.path.basename(if (up) j.other else j.path) }));
        const done_b = j.progress.done.load(.monotonic);
        const total = j.progress.total.load(.monotonic);
        const frac: f32 = if (total > 0) @as(f32, @floatFromInt(done_b)) / @as(f32, @floatFromInt(total)) else 0;
        const bar = r.Rwidget_find(row, "bar");
        if (bar != r.R_INVALID_ID) r.Rprogress_bar_set_value(bar, frac);
        setLabel(row, "meta", fmtZ("{d:.0}%  ·  {s} of {s}", .{ frac * 100, sizeText(@intCast(done_b)), sizeText(@intCast(total)) }));
        _ = r.Rwidget_add_child(w_transfers, row);
    }
}

fn cancelTransfer(id: u32) void {
    var running: std.ArrayList(*files.Job) = .empty;
    defer running.deinit(gpa);
    files.running(&running, gpa);
    for (running.items) |j| if (j.id == id) j.progress.cancelled.store(true, .monotonic);
}

/// The folder an action applies to: the selected folder, a selected file's
/// folder, or the root.
fn targetFolder() []const u8 {
    const i = nodeOf(r.Rtree_table_get_selected_node(w_files_tree)) orelse return "";
    const n = file_nodes.items[i];
    return if (n.is_dir) n.path else std.fs.path.dirnamePosix(n.path) orelse "";
}

fn joinRemote(dir: []const u8, name: []const u8) []const u8 {
    return if (dir.len == 0) gpa.dupe(u8, name) catch name else std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name }) catch name;
}

/// Uploads local files (and folders, with what they hold) into `dir`.
fn uploadPaths(dir: []const u8, paths: []const []const u8) void {
    if (files_ws == 0) return;
    for (paths) |p| uploadOne(dir, p, 0);
}

fn uploadOne(dir: []const u8, local: []const u8, depth: u32) void {
    const name = std.fs.path.basename(local);
    const remote = joinRemote(dir, name);
    var d = std.Io.Dir.cwd().openDir(io_global, local, .{ .iterate = true }) catch {
        // a file
        _ = files.submit(.{ .kind = .upload, .workspace = files_ws, .path = remote, .other = local });
        return;
    };
    defer d.close(io_global);
    if (depth > 32) return;
    var it = d.iterate();
    while (it.next(io_global) catch null) |e| {
        const child = std.fs.path.join(gpa, &.{ local, e.name }) catch continue;
        uploadOne(remote, child, depth + 1);
    }
}

fn onFilesUpload(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (files_ws == 0) return;
    var desc: r.RFileDialogDesc = .{ .parent = window, .title = "Upload files", .flags = r.R_FILE_DIALOG_MULTIPLE };
    if (r.Rfile_dialog_open(&desc) == null) return;
    const dir = targetFolder();
    var i: c_int = 0;
    while (i < r.Rfile_dialog_get_result_count()) : (i += 1) {
        const p = gpa.dupe(u8, std.mem.span(r.Rfile_dialog_get_result(i) orelse continue)) catch continue;
        uploadOne(dir, p, 0);
    }
}

/// Files dropped on the tree: uploaded into the selected folder (or root).
fn onFilesDrop(_: r.Rid, event: ?*const r.RDropEvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    if (e.drag_type != null or files_ws == 0) return r.R_FALSE;
    const paths = e.paths orelse return r.R_FALSE;
    const n: usize = @intCast(@max(0, e.path_count));
    if (n == 0) return r.R_FALSE;
    switch (e.phase) {
        r.R_DROP_ENTER, r.R_DROP_MOVE, r.R_DROP_LEAVE => return r.R_TRUE,
        else => {},
    }
    const dir = targetFolder();
    for (paths[0..n]) |p| if (p) |path| {
        const local = gpa.dupe(u8, std.mem.span(path)) catch continue;
        uploadOne(dir, local, 0);
    };
    return r.R_TRUE;
}

fn localFilesRoot() ?[]const u8 {
    if (files_host.len > 0) return null;
    if (cur) |c| {
        if (chatWorktree(c)) |own| {
            if (files_ws == own.chat and own.wt.folder.len > 0) return own.wt.folder;
        }
    }
    if (mirror.workspace(files_ws)) |ws| {
        if (ws.root.len > 0) return ws.root;
    }
    return null;
}

fn appendFileUri(out: *std.ArrayList(u8), abs_path: []const u8) void {
    out.appendSlice(tmp, "file:///") catch return;
    for (abs_path) |ch| {
        if (ch == '\\') {
            out.append(tmp, '/') catch return;
        } else if (ch == ' ') {
            out.appendSlice(tmp, "%20") catch return;
        } else if (ch == '#') {
            out.appendSlice(tmp, "%23") catch return;
        } else if (ch == '%') {
            out.appendSlice(tmp, "%25") catch return;
        } else {
            out.append(tmp, ch) catch return;
        }
    }
    out.appendSlice(tmp, "\r\n") catch {};
}

fn startExternalFilesDrag() void {
    if (r.Rdrag_external_supported() == 0) return;
    const sel_count = r.Rtable_get_selection_count(w_files_tree);
    if (sel_count <= 0) return;
    const root = localFilesRoot() orelse {
        toast(r.R_TOAST_INFO, "Remote host files: right-click and choose Download to save locally.");
        return;
    };
    var uris: std.ArrayList(u8) = .empty;
    var i: c_int = 0;
    while (i < sel_count) : (i += 1) {
        const row = r.Rtable_get_selection(w_files_tree, i);
        const tt_node = r.Rtree_table_get_row_node(w_files_tree, row);
        const idx = nodeOf(tt_node) orelse continue;
        const rel = file_nodes.items[idx].path;
        const full = std.fs.path.join(tmp, &.{ root, rel }) catch continue;
        appendFileUri(&uris, full);
    }
    if (uris.items.len == 0) return;
    const item: r.RDataItem = .{
        .mime = "text/uri-list",
        .data = uris.items.ptr,
        .size = uris.items.len,
    };
    _ = r.Rdrag_begin_external(w_files_tree, &item, 1, r.R_DRAG_OPERATION_COPY, null, null);
}

fn onFilesMouseEvent(_: r.Rid, event: ?*const r.REvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    switch (e.type_) {
        r.R_EVENT_MOUSE_DOWN => {
            if (e.button == r.R_MOUSE_RIGHT) {
                const tt_node = r.Rtree_table_get_selected_node(w_files_tree);
                openFilesContextMenu(tt_node, e.x, e.y);
                return r.R_TRUE;
            }
            if (e.button == r.R_MOUSE_LEFT) {
                files_drag_start = .{ .x = e.local_x, .y = e.local_y };
            }
        },
        r.R_EVENT_MOUSE_MOVE => {
            if (files_drag_start) |s| {
                const dx = e.local_x - s.x;
                const dy = e.local_y - s.y;
                if (dx * dx + dy * dy >= 36.0) {
                    files_drag_start = null;
                    startExternalFilesDrag();
                }
            }
        },
        r.R_EVENT_MOUSE_UP => {
            files_drag_start = null;
        },
        else => {},
    }
    return r.R_FALSE;
}

// --- the dialog for a name (new folder, rename) or a confirmation (delete)

const DialogKind = enum { mkdir, rename, delete, close_tab, new_topic };
var dialog_kind: DialogKind = .mkdir;
/// The path it is about (mkdir: the folder it goes in).
var dialog_path: []const u8 = "";
var dialog_recursive = false;

fn openFileDialog(kind: DialogKind, path: []const u8, title: []const u8, text: []const u8, value: ?[]const u8, ok: []const u8) void {
    dialog_kind = kind;
    dialog_path = gpa.dupe(u8, path) catch return;
    const content = build("<FileDialog/>");
    setLabel(content, "title", title);
    setLabel(content, "text", text);
    const input = r.Rwidget_find(content, "input");
    if (value) |v| {
        r.Rtext_input_set_text(input, z(v));
    } else r.Rwidget_set_visibility(input, r.R_COLLAPSED);
    const okb = r.Rwidget_find(content, "ok");
    r.Rbutton_set_text(okb, z(ok));
    r.Rbutton_set_clicked_callback(okb, onDialogButton, @ptrFromInt(1));
    r.Rbutton_set_clicked_callback(r.Rwidget_find(content, "cancel"), onDialogButton, @ptrFromInt(0));
    r.Rdialog_open(window, content, onFileDialogClosed, null);
    if (value != null) {
        r.Rwidget_focus(input);
        r.Rtext_input_select_all(input);
        // Enter: as OK
        r.Rwidget_set_event_callback(input, onDialogKey, null);
    }
}

fn onDialogKey(w: r.Rid, event: ?*const r.REvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    if (e.type_ != r.R_EVENT_KEY_DOWN or (e.key != r.R_KEY_ENTER and e.key != r.R_KEY_KP_ENTER)) return r.R_FALSE;
    r.Rdialog_close(w, 1);
    return r.R_TRUE;
}

fn onDialogButton(button: r.Rid, user: ?*anyopaque) callconv(.c) void {
    r.Rdialog_close(button, @intCast(@intFromPtr(user)));
}

fn onFileDialogClosed(content: r.Rid, result: c_int, _: ?*anyopaque) callconv(.c) void {
    if (result != 1) return;
    if (dialog_kind == .close_tab) return closeFileTab(closing_tab, true);
    if (dialog_kind == .new_topic) {
        const input = r.Rwidget_find(content, "input");
        const name = std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(input) orelse ""), " \t\r\n");
        if (name.len > 0) {
            open_on_reply = link.send(.{ .workspace_create = .{ .name = gpa.dupe(u8, name) catch return, .topic = true } });
        }
        return;
    }
    if (files_ws == 0) return;
    const input = r.Rwidget_find(content, "input");
    const name = std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(input) orelse ""), " \t\r\n/\\");
    switch (dialog_kind) {
        .mkdir => if (name.len > 0) {
            _ = files.submit(.{ .kind = .mkdir, .workspace = files_ws, .path = joinRemote(dialog_path, name) });
        },
        .rename => if (name.len > 0) {
            const dir = std.fs.path.dirnamePosix(dialog_path) orelse "";
            _ = files.submit(.{ .kind = .move, .workspace = files_ws, .path = dialog_path, .other = joinRemote(dir, name) });
        },
        .delete => {
            _ = files.submit(.{ .kind = .delete, .workspace = files_ws, .path = dialog_path, .recursive = dialog_recursive });
        },
        // (handled above)
        .close_tab, .new_topic => {},
    }
}

fn onNewTopic(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    openFileDialog(.new_topic, "", "New Managed Topic workspace", "Creates an auto-managed folder under <data>/workspaces/ (with a documents/ folder) for non-coding topics.", "", "Create");
}

fn onArchivedToggle(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    show_archived_ws = !show_archived_ws;
    rebuildSidebar();
}

fn onFilesMkdir(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (files_ws == 0) return;
    const dir = targetFolder();
    openFileDialog(.mkdir, dir, "New folder", if (dir.len == 0) "In the workspace's folder." else fmtZ("In {s}.", .{dir}), "", "Create");
}

fn onFilesRefresh(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    filesForCurrent(true);
}

// --- the menu of an entry (right click), and double click

var file_menu: r.Rid = r.R_INVALID_ID;
/// The entry the menu is about (null: the root).
var menu_node: ?usize = null;

const MenuAction = enum(usize) { open = 1, download, upload_here, new_folder, rename, delete, copy_path, refresh, zip, tar_gz, seven_z, extract };

fn addMenuItem(text: []const u8, action: MenuAction) void {
    addMenuItemTo(file_menu, text, action);
}

fn addMenuItemTo(menu: r.Rid, text: []const u8, action: MenuAction) void {
    const item = r.Rmenu_add_item(menu, z(text));
    r.Rmenu_item_set_clicked_callback(item, onFileMenu, @ptrFromInt(@intFromEnum(action)));
    const icon_name: ?[*:0]const u8 = switch (action) {
        .open, .extract => "open",
        .download => "download",
        .upload_here => "upload",
        .new_folder => "folder",
        .rename => "edit",
        .delete => "delete",
        .copy_path => "copy",
        .refresh => "refresh",
        else => null,
    };
    if (icon_name) |nm| r.Rmenu_item_set_icon(item, r.Ricon_get(nm), 0, 0, 1, 1, r.R_TRUE);
}

fn openFilesContextMenu(tt_node: c_int, x: f32, y: f32) void {
    menu_node = nodeOf(tt_node);
    if (file_menu == r.R_INVALID_ID) file_menu = r.Rwidget_create(r.R_WIDGET_MENU);
    r.Rwidget_clear_children(file_menu);
    if (menu_node) |i| {
        const n = file_nodes.items[i];
        if (!n.is_dir) addMenuItem("Open", .open);
        addMenuItem(if (n.is_dir) "Download folder..." else "Download...", .download);
        if (n.is_dir) addMenuItem("Upload here...", .upload_here);
        if (n.is_dir) addMenuItem("New folder...", .new_folder);
        // archives: of what is selected (in this folder), or extracted
        const compress = r.Rmenu_add_menu(file_menu, z(fmtZ("Compress{s}", .{if (selectionInFolder(n).len > 1) " the selection" else ""})));
        addMenuItemTo(compress, "zip", .zip);
        addMenuItemTo(compress, "tar.gz", .tar_gz);
        addMenuItemTo(compress, "7z", .seven_z);
        if (!n.is_dir and fts.archive.formatOf(n.path) != null) addMenuItem("Extract here", .extract);
        _ = r.Rmenu_add_separator(file_menu);
        addMenuItem("Rename...", .rename);
        addMenuItem("Delete...", .delete);
        _ = r.Rmenu_add_separator(file_menu);
        addMenuItem("Copy path", .copy_path);
    } else {
        addMenuItem("Upload here...", .upload_here);
        addMenuItem("New folder...", .new_folder);
    }
    addMenuItem("Refresh", .refresh);
    r.Rmenu_open(file_menu, window, x, y);
}

fn onFileMenu(_: r.Rid, user: ?*anyopaque) callconv(.c) void {
    const action: MenuAction = @enumFromInt(@intFromPtr(user));
    const node: ?FileNode = if (menu_node) |i| (if (i < file_nodes.items.len) file_nodes.items[i] else null) else null;
    switch (action) {
        .open => if (node) |n| openFileTab(n),
        .download => if (node) |n| downloadNode(n),
        .upload_here => onFilesUpload(0, null, null),
        .new_folder => onFilesMkdir(0, null, null),
        .rename => if (node) |n| openFileDialog(.rename, n.path, "Rename", fmtZ("{s}", .{n.path}), std.fs.path.basenamePosix(n.path), "Rename"),
        .delete => if (node) |n| {
            dialog_recursive = n.is_dir;
            openFileDialog(.delete, n.path, if (n.is_dir) "Delete folder" else "Delete file", fmtZ("{s}{s}\n\nThis cannot be undone.", .{ n.path, if (n.is_dir) " and everything in it" else "" }), null, "Delete");
        },
        .copy_path => if (node) |n| r.Rclipboard_set_text(z(n.path)),
        .zip, .tar_gz, .seven_z => if (node) |n| compressNodes(n, switch (action) {
            .zip => "zip",
            .tar_gz => "tar.gz",
            else => "7z",
        }),
        .extract => if (node) |n| extractNode(n),
        .refresh => if (node) |n| {
            if (n.is_dir) refreshNode(n) else refreshFolderOf(n.path);
        } else filesForCurrent(true),
    }
}

/// The selected entries of `n`'s folder (n among them); just n when it is
/// not selected.
fn selectionInFolder(n: FileNode) []const []const u8 {
    const dir = std.fs.path.dirnamePosix(n.path) orelse "";
    var out: std.ArrayList([]const u8) = .empty;
    var n_in = false;
    var i: c_int = 0;
    while (i < r.Rtable_get_selection_count(w_files_tree)) : (i += 1) {
        const row = r.Rtable_get_selection(w_files_tree, i);
        const k = nodeOf(r.Rtree_table_get_row_node(w_files_tree, row)) orelse continue;
        const m = file_nodes.items[k];
        if (!std.mem.eql(u8, std.fs.path.dirnamePosix(m.path) orelse "", dir)) continue;
        if (std.mem.eql(u8, m.path, n.path)) n_in = true;
        out.append(tmp, m.path) catch {};
    }
    if (!n_in) return tmp.dupe([]const u8, &.{n.path}) catch &.{};
    return out.items;
}

/// A name in `dir` no entry of the tree has: "name.ext", "name-2.ext"...
fn freeName(dir: []const u8, name: []const u8, ext: []const u8) []const u8 {
    var k: usize = 1;
    while (k < 1000) : (k += 1) {
        const candidate = if (k == 1) std.fmt.allocPrint(gpa, "{s}{s}", .{ name, ext }) catch return name else std.fmt.allocPrint(gpa, "{s}-{d}{s}", .{ name, k, ext }) catch return name;
        const path = joinRemote(dir, candidate);
        const taken = for (file_nodes.items) |m| {
            if (std.mem.eql(u8, m.path, path)) break true;
        } else false;
        if (!taken) return path;
    }
    return joinRemote(dir, name);
}

/// An archive of the selection (or of `n`) beside it, by the server's tools.
fn compressNodes(n: FileNode, format: []const u8) void {
    const items = selectionInFolder(n);
    if (items.len == 0) return;
    const dir = std.fs.path.dirnamePosix(n.path) orelse "";
    // named after the item, or after the folder for several
    const base_name = if (items.len == 1) std.fs.path.basenamePosix(items[0]) else if (dir.len > 0) std.fs.path.basenamePosix(dir) else "archive";
    const dest = freeName(dir, base_name, fmtZ(".{s}", .{format}));
    var lines: std.ArrayList(u8) = .empty;
    for (items) |p| {
        lines.appendSlice(tmp, p) catch return;
        lines.append(tmp, '\n') catch return;
    }
    _ = files.submit(.{ .kind = .archive, .workspace = files_ws, .path = dest, .other = format, .data = lines.items }) orelse return;
    toast(r.R_TOAST_INFO, fmtZ("Compressing into {s}...", .{dest}));
}

/// Extracts an archive into a new folder beside it, named after it.
fn extractNode(n: FileNode) void {
    const dir = std.fs.path.dirnamePosix(n.path) orelse "";
    const into = freeName(dir, fts.archive.stem(std.fs.path.basenamePosix(n.path)), "");
    _ = files.submit(.{ .kind = .extract, .workspace = files_ws, .path = n.path, .other = into }) orelse return;
    toast(r.R_TOAST_INFO, fmtZ("Extracting into {s}...", .{into}));
}

fn refreshNode(n: FileNode) void {
    for (file_nodes.items, 0..) |m, i| if (m.item == n.item) return listFolder(i);
}

fn onFilesActivated(_: r.Rid, row: c_int, _: ?*anyopaque) callconv(.c) void {
    const tt_node = r.Rtree_table_get_row_node(w_files_tree, row);
    const i = nodeOf(tt_node) orelse return;
    const n = file_nodes.items[i];
    // (a folder: TreeTable toggles expansion on double-click)
    if (n.is_dir) return;
    openFileTab(n);
}

fn shellOpen(path: []const u8) void {
    const wpath = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return;
    defer gpa.free(wpath);
    _ = ShellExecuteW(nativeWindow(), std.unicode.utf8ToUtf16LeStringLiteral("open"), wpath, null, null, 1);
}

/// A link clicked in a Markdown label (chat, tool calls, memory...): web and
/// mail addresses and actions as Raven would; a file path (see md_links)
/// with its program, a folder in Explorer. An executable or a script is only
/// selected in Explorer, never run: the link was written by an LLM.
fn onMarkdownLink(label: r.Rid, url_c: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const url = std.mem.span(url_c orelse return);
    const root = if (cur) |c| if (mirror.workspace(c.workspace)) |ws| ws.root else "" else "";
    const target = md_links.resolve(tmp, url, root, pathExists) catch return;
    switch (target) {
        .web => _ = r.Ropen_url(z(url)),
        .action => |name| r.Raction_fire(z(name), label),
        .none => toast(r.R_TOAST_WARNING, fmtZ("This link cannot be opened: {s}", .{url})),
        .path => |path| {
            const attrs = fileAttributes(path) orelse
                return toast(r.R_TOAST_WARNING, fmtZ("Not found on this computer: {s}", .{path}));
            if (attrs & 0x10 == 0 and md_links.isRunnable(path)) return revealInExplorer(path);
            shellOpen(path);
        },
    }
}

fn pathExists(path: []const u8) bool {
    return fileAttributes(path) != null;
}

/// GetFileAttributesW of `path`; null: it does not exist (or cannot be seen).
fn fileAttributes(path: []const u8) ?u32 {
    const wpath = std.unicode.utf8ToUtf16LeAllocZ(tmp, path) catch return null;
    const a = GetFileAttributesW(wpath);
    return if (a == 0xFFFFFFFF) null else a;
}

/// Explorer with `path` selected (what it is stays the user's choice).
fn revealInExplorer(path: []const u8) void {
    const args = std.unicode.utf8ToUtf16LeAllocZ(tmp, fmtZ("/select,\"{s}\"", .{path})) catch return;
    _ = ShellExecuteW(nativeWindow(), std.unicode.utf8ToUtf16LeStringLiteral("open"), std.unicode.utf8ToUtf16LeStringLiteral("explorer.exe"), args, null, 1);
    toast(r.R_TOAST_INFO, "A program or script: shown in Explorer, not run.");
}

/// A file: where to save it (asked); a folder: into which local folder.
fn downloadNode(n: FileNode) void {
    if (!n.is_dir) {
        const name = gpa.dupeSentinel(u8, std.fs.path.basenamePosix(n.path), 0) catch return;
        var desc: r.RFileDialogDesc = .{ .parent = window, .title = "Download to", .file_name = name };
        const picked = r.Rfile_dialog_save(&desc) orelse return;
        _ = files.submit(.{ .kind = .download, .workspace = files_ws, .path = n.path, .other = std.mem.span(picked) });
        return;
    }
    var desc: r.RFileDialogDesc = .{ .parent = window, .title = "Download the folder into" };
    const picked = r.Rfile_dialog_select_folder(&desc) orelse return;
    const into = std.fs.path.join(gpa, &.{ std.mem.span(picked), std.fs.path.basenamePosix(n.path) }) catch return;
    downloadFolder(n.path, into);
}

/// Every file under a remote folder into `into` (read now; the transfers go on).
fn downloadFolder(remote: []const u8, into: []const u8) void {
    // (its listing is read in the job of the first transfer: here, simply
    // one level at a time through list jobs would be slow; a recursive
    // listing comes from the server at once)
    folder_downloads.append(gpa, .{ .remote = gpa.dupe(u8, remote) catch return, .into = into }) catch return;
    const job = files.submit(.{ .kind = .list, .workspace = files_ws, .path = remote, .recursive = true }) orelse return;
    folder_jobs.put(gpa, job.id, folder_downloads.items.len - 1) catch {};
}

const FolderDownload = struct { remote: []const u8, into: []const u8 };
var folder_downloads: std.ArrayList(FolderDownload) = .empty;
/// A recursive list job -> its folder download.
var folder_jobs: std.AutoHashMapUnmanaged(u32, usize) = .empty;

/// A recursive listing arrived: a download per file.
fn startFolderDownload(job: *files.Job) bool {
    const kv = folder_jobs.fetchRemove(job.id) orelse return false;
    const fd = folder_downloads.items[kv.value];
    if (job.failed) {
        toast(r.R_TOAST_WARNING, fmtZ("{s}: {s}", .{ fd.remote, job.message }));
        return true;
    }
    var n: usize = 0;
    for (job.entries) |e| {
        if (e.is_dir) continue;
        const remote = std.fmt.allocPrint(gpa, "{s}/{s}", .{ fd.remote, e.path }) catch continue;
        const local = std.fs.path.join(gpa, &.{ fd.into, e.path }) catch continue;
        for (local[fd.into.len..]) |*ch| if (ch.* == '/') {
            ch.* = '\\';
        };
        _ = files.submit(.{ .kind = .download, .workspace = job.workspace, .path = remote, .other = local });
        n += 1;
    }
    if (n == 0) toast(r.R_TOAST_INFO, fmtZ("{s} has no files.", .{fd.remote}));
    return true;
}

// ---------------------------------------------------------------------------
//  Files opened in tabs beside the chat: a text editor (Ctrl+S saves on the
//  server, only if the file did not change there meanwhile) or an image.
//  The shown file is checked every few seconds: changed on the server, it is
//  read again (or, with unsaved changes, the user chooses).
// ---------------------------------------------------------------------------

const TabKind = enum { text, image, diff, pdf, web };

const OpenFile = struct {
    /// Stable (jobs carry it as their tag).
    id: u32,
    ws: u32,
    path: []const u8,
    kind: TabKind = .text,
    /// Its primary view in ed.views (TextEditor, Image, DiffView, PdfView, or SystemWebView).
    view: r.Rid,
    /// Optional secondary view (e.g. SystemWebView for HTML preview alongside TextEditor).
    alt_view: r.Rid = r.R_INVALID_ID,
    showing_alt: bool = false,
    texture: r.Rid = r.R_INVALID_ID,
    /// For .diff tabs: true = Split, false = Unified.
    diff_split: bool = true,
    /// For conflict-compare diff tabs: local unsaved text waiting on server read.
    compare_local: []const u8 = "",
    /// For image tabs: raw image file bytes for dragging out to external apps.
    raw_bytes: []const u8 = "",
    /// What the server had when it was read or saved last (a save goes only
    /// if the server still has this content).
    mtime: []const u8 = "",
    base: []const u8 = "",
    dirty: bool = false,
    loading: bool = true,
    saving: bool = false,
    checking: bool = false,
    conflict: bool = false,
    last_check: f64 = 0,
};

var open_files: std.ArrayList(OpenFile) = .empty;
var next_file_id: u32 = 1;
/// The tab shown: null the chat.
var active_file: ?u32 = null;
/// While the text is set by us (not a change of the user's).
var setting_text = false;

var w_center_pages: r.Rid = r.R_INVALID_ID;
var w_center_tabs: r.Rid = r.R_INVALID_ID;
var w_center_tabs_box: r.Rid = r.R_INVALID_ID;
var w_ed_views: r.Rid = r.R_INVALID_ID;
var w_ed_conflict: r.Rid = r.R_INVALID_ID;

/// Text files up to this size open in the editor; larger ones are downloaded.
const max_edit_bytes = 4 << 20;
const max_image_bytes = 20 << 20;

fn fileById(id: u32) ?*OpenFile {
    for (open_files.items) |*f| if (f.id == id) return f;
    return null;
}

fn isImageName(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".tga" }) |e| {
        if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    }
    return false;
}

/// Not worth opening as text (archives, binaries, documents).
fn isBinaryName(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".zip", ".gz", ".tgz", ".7z", ".xz", ".bz2", ".tar", ".exe", ".dll", ".so", ".o", ".obj", ".lib", ".a", ".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".bin", ".iso", ".mp3", ".mp4", ".mov", ".avi", ".wav", ".ttf", ".otf", ".woff", ".woff2", ".pdb", ".pyc", ".class", ".jar", ".parquet", ".sqlite", ".db" }) |e| {
        if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    }
    return false;
}

fn isPdfName(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".pdf");
}

fn isHtmlName(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm");
}

/// A file of the Files page: in a tab (text, image, PDF when pdfium is
/// available), or with the system's program (what cannot be shown here).
fn openFileTab(n: FileNode) void {
    const is_pdf = isPdfName(n.path);
    const pdf_in_app = is_pdf and r.Rpdf_is_available() != 0 and n.size <= max_image_bytes;
    if (!pdf_in_app and (isBinaryName(n.path) or (!isImageName(n.path) and n.size > max_edit_bytes))) return openWithSystem(n);
    // already open: shown
    for (open_files.items) |f| if (f.ws == files_ws and std.mem.eql(u8, f.path, n.path)) return showFileTab(f.id);
    const image = isImageName(n.path);
    const kind: TabKind = if (pdf_in_app) .pdf else if (image) .image else .text;
    const view = switch (kind) {
        .pdf => blk: {
            const v = r.Rwidget_create(r.R_WIDGET_PDF_VIEW);
            r.Rslot_set_fill(v, 1);
            r.Rpdf_view_set_fit(v, r.R_PDF_FIT_WIDTH);
            break :blk v;
        },
        .image => build("<Image Name=\"img\" Stretch=\"Fit\" Slot.Fill=\"1\"/>"),
        else => build("<TextEditor LineNumbers=\"true\" Wrap=\"false\" AutoPairs=\"false\" Completion=\"false\" Slot.Fill=\"1\"/>"),
    };
    const id = next_file_id;
    next_file_id += 1;
    switch (kind) {
        .image => r.Rwidget_set_event_callback(view, onImageTabEvent, @ptrFromInt(id)),
        .text => {
            if (r.Rlanguage_for_file(z(n.path))) |lang| r.Rtext_editor_set_language(view, lang);
            r.Rtext_editor_set_read_only(view, r.R_TRUE);
            r.Rtext_editor_set_text(view, "Reading...");
            r.Rtext_editor_set_changed_callback(view, onEditorChanged, @ptrFromInt(id));
        },
        else => {},
    }
    _ = r.Rwidget_add_child(w_ed_views, view);
    open_files.append(gpa, .{ .id = id, .ws = files_ws, .path = gpa.dupe(u8, n.path) catch return, .kind = kind, .view = view }) catch return;
    readOpenFile(id);
    showFileTab(id);
}

fn toggleHtmlPreview() void {
    const id = active_file orelse return;
    const f = fileById(id) orelse return;
    if (f.kind != .text or !isHtmlName(f.path)) return;
    if (!f.showing_alt) {
        if (r.Rsystem_web_view_is_supported() == 0) {
            toast(r.R_TOAST_WARNING, "Edge WebView2 is not available on this system.");
            return;
        }
        if (f.alt_view == r.R_INVALID_ID) {
            f.alt_view = r.Rsystem_web_view_create();
            r.Rslot_set_fill(f.alt_view, 1);
            _ = r.Rwidget_add_child(w_ed_views, f.alt_view);
        }
        const html = r.Rtext_editor_get_text(f.view) orelse "";
        var base_url: ?[*:0]const u8 = null;
        if (mirror.workspace(f.ws)) |ws| {
            if (ws.root.len > 0) {
                const dir = std.fs.path.dirnamePosix(f.path) orelse "";
                const joined = if (dir.len > 0) std.fs.path.join(tmp, &.{ ws.root, dir }) catch ws.root else ws.root;
                var u: std.ArrayList(u8) = .empty;
                u.appendSlice(tmp, "file:///") catch {};
                for (joined) |ch| {
                    if (ch == '\\') u.append(tmp, '/') catch {} else if (ch == ' ') u.appendSlice(tmp, "%20") catch {} else u.append(tmp, ch) catch {};
                }
                u.append(tmp, '/') catch {};
                base_url = z(u.items);
            }
        }
        r.Rsystem_web_view_load_html(f.alt_view, html, base_url);
        f.showing_alt = true;
    } else {
        f.showing_alt = false;
    }
    showFileTab(f.id);
}

fn findUserGuidePath() ?[]const u8 {
    // Check cwd/docs/user-guide.html first, then relative to the executable.
    const candidates = [_][]const u8{
        "docs\\user-guide.html",
        "..\\..\\docs\\user-guide.html",
    };
    const cwd = std.Io.Dir.cwd();
    for (candidates) |rel| {
        if (cwd.statFile(io_global, rel, .{})) |_| {
            var buf: [4096]u8 = undefined;
            const n = cwd.realPathFile(io_global, rel, &buf) catch continue;
            return gpa.dupe(u8, buf[0..n]) catch null;
        } else |_| {}
    }
    return null;
}

fn openUserGuide() void {
    paletteClose();
    for (open_files.items) |f| {
        if (f.kind == .web and std.mem.eql(u8, f.path, "User Guide")) return showFileTab(f.id);
    }
    const guide_path = findUserGuidePath() orelse {
        toast(r.R_TOAST_WARNING, "Could not find docs/user-guide.html.");
        return;
    };
    defer gpa.free(guide_path);
    if (r.Rsystem_web_view_is_supported() == 0) {
        shellOpen(guide_path);
        return;
    }
    const view = r.Rsystem_web_view_create();
    r.Rslot_set_fill(view, 1);
    r.Rsystem_web_view_load_file(view, z(guide_path));
    const id = next_file_id;
    next_file_id += 1;
    _ = r.Rwidget_add_child(w_ed_views, view);
    open_files.append(gpa, .{
        .id = id,
        .ws = 0,
        .path = gpa.dupe(u8, "User Guide") catch return,
        .kind = .web,
        .view = view,
        .loading = false,
    }) catch return;
    showFileTab(id);
}

fn openDiffPatchTab(title: []const u8, patch: []const u8) void {
    const view = r.Rdiff_view_create();
    r.Rslot_set_fill(view, 1);
    r.Rdiff_view_set_mode(view, r.R_DIFF_VIEW_SPLIT);
    r.Rdiff_view_set_word_diff(view, r.R_TRUE);
    r.Rdiff_view_set_line_numbers(view, r.R_TRUE);
    if (r.Rdiff_view_set_patch(view, z(patch)) == 0) {
        r.Rdiff_view_set_names(view, "Base", "Worktree");
        r.Rdiff_view_set_texts(view, "", z(patch));
    }
    const id = next_file_id;
    next_file_id += 1;
    _ = r.Rwidget_add_child(w_ed_views, view);
    const ws_id: u32 = if (cur) |c| c.workspace else 0;
    open_files.append(gpa, .{
        .id = id,
        .ws = ws_id,
        .path = gpa.dupe(u8, title) catch return,
        .kind = .diff,
        .view = view,
        .diff_split = true,
        .loading = false,
    }) catch return;
    showFileTab(id);
}

fn openDiffTextsTab(title: []const u8, left_name: []const u8, right_name: []const u8, left: []const u8, right: []const u8, lang_hint: []const u8) void {
    const view = r.Rdiff_view_create();
    r.Rslot_set_fill(view, 1);
    r.Rdiff_view_set_mode(view, r.R_DIFF_VIEW_SPLIT);
    r.Rdiff_view_set_word_diff(view, r.R_TRUE);
    r.Rdiff_view_set_line_numbers(view, r.R_TRUE);
    r.Rdiff_view_set_names(view, z(left_name), z(right_name));
    if (lang_hint.len > 0) {
        if (r.Rlanguage_for_file(z(lang_hint))) |lang| r.Rdiff_view_set_language(view, lang);
    }
    r.Rdiff_view_set_texts(view, z(left), z(right));
    const id = next_file_id;
    next_file_id += 1;
    _ = r.Rwidget_add_child(w_ed_views, view);
    const ws_id: u32 = if (cur) |c| c.workspace else 0;
    open_files.append(gpa, .{
        .id = id,
        .ws = ws_id,
        .path = gpa.dupe(u8, title) catch return,
        .kind = .diff,
        .view = view,
        .diff_split = true,
        .loading = false,
    }) catch return;
    showFileTab(id);
}

fn extractToolFilePath(input: []const u8) []const u8 {
    // Look for `"path": "..."` or `"file_path": "..."` in tool JSON input.
    for ([_][]const u8{ "\"path\"", "\"file_path\"", "\"Path\"" }) |needle| {
        if (std.mem.indexOf(u8, input, needle)) |pos| {
            const after = input[pos + needle.len ..];
            if (std.mem.indexOfScalar(u8, after, ':')) |c| {
                const after_c = std.mem.trimStart(u8, after[c + 1 ..], " \t\r\n");
                if (after_c.len >= 2 and after_c[0] == '"') {
                    if (std.mem.indexOfScalarPos(u8, after_c, 1, '"')) |end| {
                        return after_c[1..end];
                    }
                }
            }
        }
    }
    return "";
}

fn openToolDiff(index: usize) void {
    const c = cur orelse return;
    if (index >= c.messages.items.len or c.messages.items[index] != .tool) return;
    const t = c.messages.items[index].tool;
    if (!diffHasLines(t.diff)) return;
    var left: std.ArrayList(u8) = .empty;
    var right: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, t.diff, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const rest = line[1..];
        const tab = std.mem.indexOfScalar(u8, rest, '\t');
        const text = if (tab) |i| rest[i + 1 ..] else rest;
        switch (line[0]) {
            '-' => {
                left.appendSlice(tmp, text) catch {};
                left.append(tmp, '\n') catch {};
            },
            '+' => {
                right.appendSlice(tmp, text) catch {};
                right.append(tmp, '\n') catch {};
            },
            '~' => {
                left.appendSlice(tmp, "...\n") catch {};
                right.appendSlice(tmp, "...\n") catch {};
            },
            '!' => {},
            else => {
                left.appendSlice(tmp, text) catch {};
                left.append(tmp, '\n') catch {};
                right.appendSlice(tmp, text) catch {};
                right.append(tmp, '\n') catch {};
            },
        }
    }
    const fp = extractToolFilePath(t.input);
    const title = if (fp.len > 0) fmtZ("Diff: {s}", .{std.fs.path.basenamePosix(fp)}) else fmtZ("Diff: {s}", .{t.name});
    const lname = if (fp.len > 0) fmtZ("Before ({s})", .{fp}) else "Before";
    const rname = if (fp.len > 0) fmtZ("After ({s})", .{fp}) else "After";
    openDiffTextsTab(title, lname, rname, left.items, right.items, fp);
}

fn openConflictDiff() void {
    const id = active_file orelse return;
    const f = fileById(id) orelse return;
    if (f.kind != .text) return;
    const local_now = std.mem.span(r.Rtext_editor_get_text(f.view) orelse "");
    const view = r.Rdiff_view_create();
    r.Rslot_set_fill(view, 1);
    r.Rdiff_view_set_mode(view, r.R_DIFF_VIEW_SPLIT);
    r.Rdiff_view_set_word_diff(view, r.R_TRUE);
    r.Rdiff_view_set_line_numbers(view, r.R_TRUE);
    r.Rdiff_view_set_names(view, fmtZ("Server ({s})", .{f.path}), fmtZ("Your edits ({s})", .{f.path}));
    if (r.Rlanguage_for_file(z(f.path))) |lang| r.Rdiff_view_set_language(view, lang);
    // Start by showing base vs local while fetching latest server copy.
    r.Rdiff_view_set_texts(view, z(f.base), z(local_now));
    const diff_id = next_file_id;
    next_file_id += 1;
    _ = r.Rwidget_add_child(w_ed_views, view);
    const title = fmtZ("Conflict: {s}", .{std.fs.path.basenamePosix(f.path)});
    open_files.append(gpa, .{
        .id = diff_id,
        .ws = f.ws,
        .path = gpa.dupe(u8, title) catch return,
        .kind = .diff,
        .view = view,
        .diff_split = true,
        .compare_local = gpa.dupe(u8, local_now) catch "",
        .loading = true,
    }) catch return;
    _ = files.submit(.{ .kind = .read, .workspace = f.ws, .path = f.path, .max = max_edit_bytes, .tag = diff_id });
    showFileTab(diff_id);
}

fn readOpenFile(id: u32) void {
    const f = fileById(id) orelse return;
    f.loading = true;
    _ = files.submit(.{ .kind = .read, .workspace = f.ws, .path = f.path, .max = if (f.kind == .image or f.kind == .pdf) max_image_bytes else max_edit_bytes, .tag = id });
}

/// What cannot be shown here: a copy in the temporary folder, opened with
/// the system's program.
fn openWithSystem(n: FileNode) void {
    var tbuf: [260]u16 = undefined;
    const tlen = GetTempPathW(tbuf.len, &tbuf);
    if (tlen == 0 or tlen > tbuf.len) return;
    const dir = std.unicode.utf16LeToUtf8Alloc(gpa, tbuf[0..tlen]) catch return;
    const local = std.fmt.allocPrint(gpa, "{s}AgentStudio\\files\\ws{d}\\{s}", .{ dir, files_ws, n.path }) catch return;
    for (local[dir.len..]) |*ch| if (ch.* == '/') {
        ch.* = '\\';
    };
    _ = files.submit(.{ .kind = .download, .workspace = files_ws, .path = n.path, .other = local, .open_after = true });
}

var img_drag_start: ?struct { x: f32, y: f32 } = null;

fn imageMimeForPath(path: []const u8) [*:0]const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    return "image/png";
}

fn onImageTabEvent(widget: r.Rid, event: ?*const r.REvent, user: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    switch (e.type_) {
        r.R_EVENT_MOUSE_DOWN => if (e.button == r.R_MOUSE_LEFT) {
            img_drag_start = .{ .x = e.local_x, .y = e.local_y };
        },
        r.R_EVENT_MOUSE_MOVE => if (img_drag_start) |s| {
            const dx = e.local_x - s.x;
            const dy = e.local_y - s.y;
            if (dx * dx + dy * dy >= 36.0) {
                img_drag_start = null;
                if (r.Rdrag_external_supported() == 0) return r.R_FALSE;
                const f = fileById(@intCast(@intFromPtr(user))) orelse return r.R_FALSE;
                if (f.raw_bytes.len == 0) return r.R_FALSE;
                const item: r.RDataItem = .{
                    .mime = imageMimeForPath(f.path),
                    .data = f.raw_bytes.ptr,
                    .size = f.raw_bytes.len,
                };
                _ = r.Rdrag_begin_external(widget, &item, 1, r.R_DRAG_OPERATION_COPY, null, null);
            }
        },
        r.R_EVENT_MOUSE_UP => img_drag_start = null,
        else => {},
    }
    return r.R_FALSE;
}

fn onEditorChanged(_: r.Rid, user: ?*anyopaque) callconv(.c) void {
    if (setting_text) return;
    const f = fileById(@intCast(@intFromPtr(user))) orelse return;
    if (f.loading or f.dirty) return;
    f.dirty = true;
    refreshTabs();
    refreshEditorBar();
}

/// The tabs: the chat, then each file ("*" when it has unsaved changes).
fn refreshTabs() void {
    r.Rwidget_clear_children(w_center_tabs);
    r.Rwidget_set_visibility(w_center_tabs_box, if (open_files.items.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
    if (open_files.items.len == 0) return;
    const chat_tab = build("<CenterTab Title=\"Chat\" Select=\"tab.chat\" Close=\"\"/>");
    r.Rwidget_set_visibility(r.Rwidget_find(chat_tab, "close"), r.R_COLLAPSED);
    markTab(chat_tab, active_file == null);
    _ = r.Rwidget_add_child(w_center_tabs, chat_tab);
    for (open_files.items) |f| {
        const name = std.fs.path.basenamePosix(f.path);
        const tab = build(fmtZ("<CenterTab Title=\"{s}{s}\" Select=\"tab.file.{d}\" Close=\"tab.close.{d}\"/>", .{ esc(name), if (f.dirty) " *" else "", f.id, f.id }));
        _ = r.Rwidget_set_attribute(r.Rwidget_find(tab, "title"), "Tooltip", z(f.path));
        markTab(tab, active_file == f.id);
        _ = r.Rwidget_add_child(w_center_tabs, tab);
    }
}

fn markTab(tab: r.Rid, on: bool) void {
    const bg = r.Rwidget_find(tab, "bg");
    if (bg != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(bg, "Background", if (on) "#2B3550" else "transparent");
}

fn showChatTab() void {
    active_file = null;
    board_on = false;
    r.Rswitcher_set_index(w_center_pages, 0);
    refreshTabs();
}

fn showFileTab(id: u32) void {
    const f = fileById(id) orelse return;
    active_file = id;
    board_on = false;
    for (open_files.items) |o| {
        const active_tab = o.id == id;
        r.Rwidget_set_visibility(o.view, if (active_tab and !o.showing_alt) r.R_VISIBLE else r.R_COLLAPSED);
        if (o.alt_view != r.R_INVALID_ID) {
            r.Rwidget_set_visibility(o.alt_view, if (active_tab and o.showing_alt) r.R_VISIBLE else r.R_COLLAPSED);
        }
    }
    r.Rswitcher_set_index(w_center_pages, 1);
    f.last_check = r.Rget_time();
    refreshTabs();
    refreshEditorBar();
    if (f.kind == .text and !f.showing_alt) r.Rwidget_focus(f.view);
}

fn refreshEditorBar() void {
    const id = active_file orelse return;
    const f = fileById(id) orelse return;
    const ws_name = if (mirror.workspace(f.ws)) |w| w.name else "?";
    r.Rlabel_set_text(find("ed.path"), if (f.ws != 0) fmtZ("{s}  ·  {s}", .{ ws_name, f.path }) else z(f.path));
    const is_diff = f.kind == .diff;
    const is_pdf = f.kind == .pdf;
    const is_text = f.kind == .text;
    const state_text: [*:0]const u8 = if (f.loading)
        "Reading..."
    else if (f.saving)
        "Saving..."
    else if (is_diff) blk: {
        const cnt = r.Rdiff_view_get_change_count(f.view);
        break :blk fmtZ("{d} change{s}  ·  {s}", .{ cnt, if (cnt == 1) "" else "s", if (f.diff_split) "Split" else "Unified" });
    } else if (is_pdf) blk: {
        const pages = r.Rpdf_view_get_page_count(f.view);
        const cur_p = r.Rpdf_view_get_page(f.view);
        break :blk if (pages > 0) fmtZ("Page {d} of {d}", .{ cur_p + 1, pages }) else "PDF";
    } else if (f.kind == .web)
        "WebView2"
    else if (f.kind == .image)
        ""
    else if (f.showing_alt)
        "HTML Preview"
    else if (f.dirty)
        "Modified"
    else
        "Saved";
    r.Rlabel_set_text(find("ed.state"), state_text);
    r.Rwidget_set_visibility(find("ed.diff.bar"), if (is_diff) r.R_VISIBLE else r.R_COLLAPSED);
    if (is_diff) r.Rbutton_set_text(find("ed.diff.mode"), if (f.diff_split) "Unified" else "Split");
    r.Rwidget_set_visibility(find("ed.pdf.bar"), if (is_pdf) r.R_VISIBLE else r.R_COLLAPSED);
    if (is_pdf) {
        const fit = r.Rpdf_view_get_fit(f.view);
        r.Rbutton_set_text(find("ed.pdf.fit"), if (fit == r.R_PDF_FIT_PAGE) "Fit width" else "Fit page");
    }
    const html_btn = find("ed.preview");
    if (html_btn != r.R_INVALID_ID) {
        const can_preview = is_text and isHtmlName(f.path);
        r.Rwidget_set_visibility(html_btn, if (can_preview) r.R_VISIBLE else r.R_COLLAPSED);
        if (can_preview) r.Rbutton_set_text(html_btn, if (f.showing_alt) "Edit source" else "Preview");
    }
    r.Rwidget_set_visibility(find("ed.reload"), if (is_text or f.kind == .image or is_pdf) r.R_VISIBLE else r.R_COLLAPSED);
    r.Rwidget_set_visibility(find("ed.save"), if (is_text) r.R_VISIBLE else r.R_COLLAPSED);
    r.Rwidget_set_enabled(find("ed.save"), if (is_text and f.dirty and !f.saving) r.R_TRUE else r.R_FALSE);
    r.Rwidget_set_visibility(w_ed_conflict, if (is_text and f.conflict) r.R_VISIBLE else r.R_COLLAPSED);
}

fn closeFileTab(id: u32, force: bool) void {
    const f = fileById(id) orelse return;
    if (f.dirty and !force) {
        closing_tab = id;
        openFileDialog(.close_tab, f.path, "Close without saving?", fmtZ("{s} has changes that are not saved on the server.", .{f.path}), null, "Close");
        return;
    }
    for (open_files.items, 0..) |o, i| if (o.id == id) {
        r.Rwidget_destroy(o.view);
        if (o.alt_view != r.R_INVALID_ID) r.Rwidget_destroy(o.alt_view);
        if (o.texture != r.R_INVALID_ID) r.Rtexture_destroy(o.texture);
        gpa.free(o.path);
        gpa.free(o.base);
        gpa.free(o.mtime);
        gpa.free(o.compare_local);
        gpa.free(o.raw_bytes);
        _ = open_files.orderedRemove(i);
        break;
    };
    if (active_file == id) {
        if (open_files.items.len > 0) showFileTab(open_files.items[open_files.items.len - 1].id) else showChatTab();
    } else refreshTabs();
}

var closing_tab: u32 = 0;

fn saveActive(force: bool) void {
    const id = active_file orelse return;
    const f = fileById(id) orelse return;
    if (f.kind != .text or f.saving or f.loading) return;
    if (!f.dirty and !force) return;
    const text = std.mem.span(r.Rtext_editor_get_text(f.view) orelse return);
    f.saving = true;
    // (force: over whatever the server has now)
    _ = files.submit(.{ .kind = .write, .workspace = f.ws, .path = f.path, .data = text, .base = f.base, .force = force, .tag = id });
    refreshEditorBar();
}

fn onEdSave(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    saveActive(false);
}

fn onEdOverwrite(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const id = active_file orelse return;
    const f = fileById(id) orelse return;
    f.conflict = false;
    saveActive(true);
}

fn onEdReload(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const id = active_file orelse return;
    const f = fileById(id) orelse return;
    f.conflict = false;
    readOpenFile(id);
    refreshEditorBar();
}

/// A job of an open file ended (read, write, stat). false: not one of theirs.
fn editorJobDone(j: *files.Job) bool {
    if (j.tag == 0 or (j.kind != .read and j.kind != .write and j.kind != .stat)) return false;
    const f = fileById(j.tag) orelse return true;
    switch (j.kind) {
        .read => {
            f.loading = false;
            if (j.failed) {
                toast(r.R_TOAST_WARNING, fmtZ("{s}: {s}", .{ f.path, j.message }));
                if (f.kind == .text) {
                    setting_text = true;
                    r.Rtext_editor_set_text(f.view, z(fmtZ("(could not be read: {s})", .{j.message})));
                    setting_text = false;
                }
            } else if (f.kind == .diff) {
                r.Rdiff_view_set_texts(f.view, z(j.data), z(f.compare_local));
            } else if (f.kind == .pdf) {
                if (r.Rpdf_view_load_memory(f.view, @ptrCast(j.data.ptr), j.data.len, null) == 0) {
                    toast(r.R_TOAST_WARNING, fmtZ("{s}: could not render PDF", .{f.path}));
                }
            } else if (f.kind == .image) {
                if (f.texture != r.R_INVALID_ID) r.Rtexture_destroy(f.texture);
                f.texture = r.Rtexture_create(@ptrCast(j.data.ptr), j.data.len);
                gpa.free(f.raw_bytes);
                f.raw_bytes = gpa.dupe(u8, j.data) catch "";
                if (f.texture != r.R_INVALID_ID) r.Rimage_set_texture(f.view, f.texture) else toast(r.R_TOAST_WARNING, fmtZ("{s}: not an image this can show", .{f.path}));
            } else if (std.mem.indexOfScalar(u8, j.data, 0) != null or !std.unicode.utf8ValidateSlice(j.data)) {
                // not text after all: the system's program
                const n: FileNode = .{ .item = 0, .path = f.path, .is_dir = false };
                const ws_before = files_ws;
                files_ws = f.ws;
                openWithSystem(n);
                files_ws = ws_before;
                closeFileTab(f.id, true);
                return true;
            } else {
                setting_text = true;
                r.Rtext_editor_set_text(f.view, z(j.data));
                r.Rtext_editor_set_read_only(f.view, r.R_FALSE);
                setting_text = false;
                f.dirty = false;
                gpa.free(f.base);
                f.base = gpa.dupe(u8, j.data) catch "";
            }
            gpa.free(f.mtime);
            f.mtime = gpa.dupe(u8, j.mtime) catch "";
            f.last_check = r.Rget_time();
        },
        .write => {
            f.saving = false;
            if (j.failed) {
                if (j.conflict) {
                    f.conflict = true;
                    r.Rlabel_set_text(find("ed.conflict.text"), fmtZ("{s} changed on the server since it was opened here: not saved.", .{f.path}));
                } else toast(r.R_TOAST_WARNING, fmtZ("Not saved: {s}: {s}", .{ f.path, j.message }));
            } else {
                gpa.free(f.mtime);
                f.mtime = gpa.dupe(u8, j.mtime) catch "";
                gpa.free(f.base);
                f.base = gpa.dupe(u8, j.data) catch "";
                // (typed while it saved: still modified)
                const now = std.mem.span(r.Rtext_editor_get_text(f.view) orelse "");
                f.dirty = !std.mem.eql(u8, now, j.data);
                f.conflict = false;
            }
        },
        .stat => {
            f.checking = false;
            f.last_check = r.Rget_time();
            if (j.failed or f.loading or f.saving) return true;
            if (!j.exists) {
                f.conflict = true;
                r.Rlabel_set_text(find("ed.conflict.text"), fmtZ("{s} is gone from the server. Overwrite puts it back.", .{f.path}));
            } else if (!std.mem.eql(u8, j.mtime, f.mtime)) {
                if (f.dirty) {
                    f.conflict = true;
                    r.Rlabel_set_text(find("ed.conflict.text"), fmtZ("{s} changed on the server (the agent?) while you edited it.", .{f.path}));
                } else {
                    // nothing to lose: the new version
                    readOpenFile(f.id);
                }
            }
        },
        else => {},
    }
    refreshTabs();
    refreshEditorBar();
    return true;
}

/// Every tick: the shown file is checked every 3 s.
fn editorTick() void {
    const id = active_file orelse return;
    const f = fileById(id) orelse return;
    if ((f.kind != .text and f.kind != .image) or f.loading or f.saving or f.checking or f.conflict) return;
    const now = r.Rget_time();
    if (now - f.last_check < 3.0) return;
    f.checking = true;
    f.last_check = now;
    _ = files.submit(.{ .kind = .stat, .workspace = f.ws, .path = f.path, .tag = id });
}

// ---------------------------------------------------------------------------
//  The sidebar: hidden or shown (Ctrl+B, the header's button), its width
//  dragged on its edge; both kept in ui.json
// ---------------------------------------------------------------------------

var w_sidebar_box: r.Rid = r.R_INVALID_ID;
var w_sidebar_handle: r.Rid = r.R_INVALID_ID;
const sidebar_min: f32 = 180;
const sidebar_max: f32 = 480;
/// While the edge is dragged: where the pointer and the width were at the start.
var sidebar_drag: ?struct { x0: f32, w0: f32 } = null;

fn applySidebar() void {
    const hidden = prefs.value.sidebar_hidden;
    r.Rwidget_set_visibility(w_sidebar_box, if (hidden) r.R_COLLAPSED else r.R_VISIBLE);
    r.Rwidget_set_visibility(w_sidebar_handle, if (hidden) r.R_COLLAPSED else r.R_VISIBLE);
    const width = std.math.clamp(prefs.value.sidebar_width, sidebar_min, sidebar_max);
    _ = r.Rwidget_set_attribute(w_sidebar_box, "Width", fmtZ("{d}", .{@round(width)}));
}

fn onSidebarToggle(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    prefs.value.sidebar_hidden = !prefs.value.sidebar_hidden;
    applySidebar();
    prefs.save();
}

/// A press on the edge starts the drag; the window's hook follows it (the
/// pointer soon leaves the 5-px edge, and app code cannot capture it).
fn onSidebarHandle(_: r.Rid, event: ?*const r.REvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    if (e.type_ != r.R_EVENT_MOUSE_DOWN or e.button != r.R_MOUSE_LEFT) return r.R_FALSE;
    sidebar_drag = .{ .x0 = e.x, .w0 = std.math.clamp(prefs.value.sidebar_width, sidebar_min, sidebar_max) };
    return r.R_TRUE;
}

/// Every input event of the window, before the widgets: the edge's drag.
fn onWindowEvent(_: r.Rid, event: ?*const r.REvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    if (sidebar_drag == null) return r.R_FALSE;
    switch (e.type_) {
        r.R_EVENT_MOUSE_MOVE => {
            const d = sidebar_drag orelse return r.R_FALSE;
            prefs.value.sidebar_width = std.math.clamp(d.w0 + (e.x - d.x0), sidebar_min, sidebar_max);
            applySidebar();
            return r.R_TRUE;
        },
        r.R_EVENT_MOUSE_UP => {
            if (sidebar_drag == null) return r.R_FALSE;
            sidebar_drag = null;
            prefs.save();
            return r.R_TRUE;
        },
        else => return r.R_FALSE,
    }
}

fn onPanelClose(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    r.Rwidget_set_visibility(w_panel, r.R_COLLAPSED);
    r.Rwidget_set_visibility(w_panel_sep, r.R_COLLAPSED);
}

fn rebuildMcp() void {
    const list = find("mcp.list");
    r.Rwidget_clear_children(list);
    var defs: u64 = 0;
    for (mirror.mcp, 0..) |s, i| {
        const hidden = mirror.mcpHidden(s);
        if (s.enabled and !hidden) defs += s.schema_tokens;
        var tools: std.ArrayList(u8) = .empty;
        for (s.tools, 0..) |t, k| {
            if (k > 0) tools.appendSlice(tmp, ", ") catch {};
            tools.appendSlice(tmp, t) catch {};
        }
        // its own variables, and which have a stored value
        var about: std.ArrayList(u8) = .empty;
        about.appendSlice(tmp, s.description) catch {};
        if (s.env.len > 0) about.appendSlice(tmp, "  ·  its own variables:") catch {};
        for (s.env) |e| {
            const from = types.envEntry(e).from;
            const stored = for (mirror.mcp_secrets) |n| {
                if (std.mem.eql(u8, n, from)) break true;
            } else false;
            about.print(tmp, " {s}{s}", .{ e, if (stored) " (stored)" else "" }) catch {};
        }
        // a real server: what its workers found, and Remove
        const status: []const u8, const status_color: []const u8 = if (!s.isReal())
            .{ "", "#8C91A0" }
        else if (s.status.len == 0)
            .{ "Starts with the agent of a workspace (its tools show up then).", "#8C91A0" }
        else if (std.mem.startsWith(u8, s.status, "ready"))
            .{ if (s.status.len > "ready ".len) fmtZ("Running {s}", .{s.status["ready ".len..]}) else "Running", "#3DD68C" }
        else
            .{ fmtZ("Failed: {s}", .{s.status}), "#F2A7AE" };
        _ = r.Rwidget_add_child(list, build(fmtZ(
            "<McpRow Title=\"{s}\" Transport=\"{s}\" Description=\"{s}\" Tools=\"{s}\" Count=\"{d}\" Tokens=\"{f}\" TokenLine=\"{s}\" Exposure=\"{d}\" ExposureAction=\"mcp.exposure.{d}\" Enabled=\"{}\" Action=\"mcp.toggle.{d}\" Status=\"{s}\" StatusColor=\"{s}\" Removable=\"{}\" Remove=\"mcp.remove.{d}\"/>",
            .{ esc(s.name), esc(s.transport), esc(about.items), esc(tools.items), s.tools.len, tok(s.schema_tokens), esc(if (!s.enabled) "Disabled: not in the context" else if (hidden) fmtZ("Loaded when needed: {f} tokens saved until then", .{tok(s.schema_tokens)}) else fmtZ("{f} tokens of tool definitions in the context", .{tok(s.schema_tokens)})), @intFromEnum(s.exposure), i, s.enabled, i, esc(status), status_color, s.isReal(), i },
        )));
    }
    r.Rlabel_set_text(find("mcp.summary"), fmtZ("{d} of {d} servers enabled  ·  {f} tokens of tool definitions in every LLM call", .{
        mirror.mcpEnabledCount(), mirror.mcp.len, tok(defs),
    }));
    r.Rbutton_set_text(w_btn_mcp, fmtZ("MCP {d}/{d}", .{ mirror.mcpEnabledCount(), mirror.mcp.len }));
}

/// The picker shows the open chat's mode (another UI may have changed it).
fn syncPermPicker() void {
    const m = if (cur) |c| mirror.permModeOf(c) else mirror.perm_mode;
    const mode: c_int = @intFromEnum(m);
    if (r.Rcombo_box_get_selected(w_perm_mode) != mode) r.Rcombo_box_set_selected(w_perm_mode, mode);
    const own = if (cur) |c| c.perm_mode != null else false;
    r.Rlabel_set_text(find("perm.mode.text"), if (cur == null)
        fmtZ("Server default: {s}", .{mirror.perm_mode.label()})
    else if (own)
        fmtZ("This chat: {s}  (other chats: {s})", .{ m.label(), mirror.perm_mode.label() })
    else
        fmtZ("This chat: {s}  (the default)", .{m.label()}));
}

fn rebuildPerm() void {
    syncPermPicker();
    const list = find("perm.rules");
    r.Rwidget_clear_children(list);
    if (mirror.rules.len == 0) {
        _ = r.Rwidget_add_child(list, build("<Label Text=\"No rules yet.\" TextSize=\"12\" Color=\"#6B7080\"/>"));
    }
    for (mirror.rules, 0..) |rl, i| {
        const where: []const u8 = if (rl.workspace == 0) "every workspace" else if (mirror.workspace(rl.workspace)) |ws| ws.name else "a removed workspace";
        _ = r.Rwidget_add_child(list, build(fmtZ("<RuleRow Rule=\"{s}\" Action=\"rule.remove.{d}\"/>", .{ esc(fmtZ("{f}  ·  in {s}", .{ rl, where })), i })));
    }
    const tools = find("perm.tools");
    r.Rwidget_clear_children(tools);
    // the most dangerous first (commands, external, network, edits, reads),
    // then by name: what needs a look is at the top
    const Item = struct { tool: []const u8, server: []const u8, enabled: bool, risk: types.Risk };
    var items: std.ArrayList(Item) = .empty;
    for (mirror.mcp) |s| {
        for (s.tools) |t| items.append(tmp, .{ .tool = t, .server = s.name, .enabled = s.enabled, .risk = mirror.riskOf(t) }) catch break;
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn rank(risk: types.Risk) u8 {
            return switch (risk) {
                .exec => 0,
                .external => 1,
                .network => 2,
                .write => 3,
                .read => 4,
            };
        }
        fn lt(_: void, a: Item, b: Item) bool {
            if (rank(a.risk) != rank(b.risk)) return rank(a.risk) < rank(b.risk);
            return std.mem.lessThan(u8, a.tool, b.tool);
        }
    }.lt);
    for (items.items) |it| {
        _ = r.Rwidget_add_child(tools, build(fmtZ(
            "<ToolRiskRow Tool=\"{s}\" Server=\"{s}{s}\" Risk=\"{s}\" Color=\"{s}\" Background=\"{s}\"/>",
            .{ esc(it.tool), esc(it.server), if (it.enabled) "" else " (disabled)", it.risk.label(), it.risk.color(), it.risk.background() },
        )));
    }
    const n = mirror.rules.len;
    r.Rbutton_set_text(find("btn.perm"), if (n == 0) "Permissions" else fmtZ("Permissions ({d})", .{n}));
}

// ---------------------------------------------------------------------------
//  Edit bar: rename / delete the chat and its workspace, its folder
// ---------------------------------------------------------------------------

var w_edit: r.Rid = undefined;
var edit_open = false;
/// The request whose reply the bar shows.
var edit_req: u32 = 0;
/// A delete waits for a second click (on the same thing).
var delete_armed: enum { none, chat, workspace } = .none;

fn onEditToggle(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (cur == null) return;
    edit_open = !edit_open;
    r.Rwidget_set_visibility(w_edit, if (edit_open) r.R_VISIBLE else r.R_COLLAPSED);
    fillEditBar();
}

var edit_move_targets: std.ArrayList(u32) = .empty;

/// The current names and folder in the bar (when it opens or the chat changes).
fn fillEditBar() void {
    disarmDelete();
    editHint("", false);
    if (!edit_open) return;
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    r.Rtext_input_set_text(find("edit.chat.title"), z(c.title));
    r.Rtext_input_set_text(find("edit.chat.name"), z(c.name));
    r.Rtext_input_set_text(find("edit.ws.name"), z(ws.name));
    r.Rtext_input_set_text(find("edit.ws.root"), z(ws.root));
    r.Rwidget_set_visibility(find("edit.ws.browse"), if (serverIsLocal()) r.R_VISIBLE else r.R_COLLAPSED);

    // Move-chat target workspace picker
    const mv = find("edit.chat.move.ws");
    r.Rcombo_box_clear_items(mv);
    edit_move_targets.clearRetainingCapacity();
    _ = r.Rcombo_box_add_item(mv, "Move to...");
    edit_move_targets.append(gpa, 0) catch {};
    for (mirror.workspaces.items) |other| {
        if (other.id == ws.id or other.archived) continue;
        _ = r.Rcombo_box_add_item(mv, z(other.name));
        edit_move_targets.append(gpa, other.id) catch {};
    }
    r.Rcombo_box_set_selected(mv, 0);

    // WorkBuddy policy row: group, inbox pickup mode, archive toggle
    r.Rtext_input_set_text(find("edit.ws.group"), z(ws.group));
    r.Rcombo_box_set_selected(find("edit.ws.inbox"), @intFromEnum(ws.inbox.mode));
    r.Rbutton_set_text(find("edit.ws.archive"), if (ws.archived) "Unarchive" else "Archive");
    r.Rtext_input_set_text(find("edit.spinoff.name"), "");
    r.Rtext_input_set_text(find("edit.spinoff.handoff"), "");

    // the master agent's triggers
    r.Rwidget_set_visibility(find("edit.master"), if (ws.master) r.R_VISIBLE else r.R_COLLAPSED);
    if (ws.master) {
        const t = ws.triggers;
        r.Rcheckbox_set_checked(find("edit.m.waiting"), @intFromBool(t.waiting));
        r.Rcheckbox_set_checked(find("edit.m.errors"), @intFromBool(t.errors));
        r.Rtext_input_set_text(find("edit.m.cost"), if (t.cost_over > 0) fmtZ("{d}", .{t.cost_over}) else "");
        r.Rtext_input_set_text(find("edit.m.every"), if (t.every_minutes > 0) fmtZ("{d}", .{t.every_minutes}) else "");
        r.Rtext_input_set_text(find("edit.m.stalled"), if (t.stalled_minutes > 0) fmtZ("{d}", .{t.stalled_minutes}) else "");
    }
}

fn onEditChatMove(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const sel = r.Rcombo_box_get_selected(find("edit.chat.move.ws"));
    if (sel <= 0 or @as(usize, @intCast(sel)) >= edit_move_targets.items.len) return editHint("Pick a destination workspace first.", true);
    const dst = edit_move_targets.items[@intCast(sel)];
    edit_req = link.send(.{ .chat_move = .{ .chat = c.id, .to_workspace = dst } });
}

fn onEditWsMetaSave(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    const grp = inputText("edit.ws.group");
    const inbox_sel = r.Rcombo_box_get_selected(find("edit.ws.inbox"));
    if (inbox_sel >= 0 and inbox_sel <= 3) {
        const mode: types.InboxMode = @enumFromInt(inbox_sel);
        if (mode != ws.inbox.mode) {
            edit_req = link.send(.{ .workspace_inbox_set = .{ .workspace = ws.id, .setting = .{ .mode = mode, .max_cost = ws.inbox.max_cost } } });
        }
    }
    const next_grp: []const u8 = if (grp.len > 0) grp else "default";
    if (!std.mem.eql(u8, next_grp, ws.group)) {
        edit_req = link.send(.{ .workspace_set_meta = .{ .workspace = ws.id, .group = next_grp } });
    } else if (edit_req == 0) {
        editHint("Policy unchanged.", false);
    }
}

fn onEditWsArchive(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    const archiving = !ws.archived;
    edit_req = link.send(.{ .workspace_set_meta = .{ .workspace = ws.id, .archived = archiving, .exit_dream = archiving } });
}

fn onEditWsSpinoff(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const name = inputText("edit.spinoff.name");
    if (name.len == 0) return editHint("Enter a name for the new Topic workspace.", true);
    const handoff = inputText("edit.spinoff.handoff");
    open_on_reply = link.send(.{ .workspace_spinoff = .{
        .from_workspace = c.workspace,
        .from_chat = c.id,
        .new_name = name,
        .handoff = handoff,
    } });
    r.Rtext_input_set_text(find("edit.spinoff.name"), "");
    r.Rtext_input_set_text(find("edit.spinoff.handoff"), "");
    editHint("Spinning off workspace...", false);
}

fn onEditMasterSave(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    if (!ws.master) return;
    const cost_text = inputText("edit.m.cost");
    const every_text = inputText("edit.m.every");
    const cost = if (cost_text.len == 0) 0 else std.fmt.parseFloat(f64, cost_text) catch return editHint("The cost: a number of dollars (0: off).", true);
    const every = if (every_text.len == 0) 0 else std.fmt.parseInt(u32, every_text, 10) catch return editHint("The check: a number of minutes (0: off).", true);
    const stalled_text = inputText("edit.m.stalled");
    const stalled = if (stalled_text.len == 0) 0 else std.fmt.parseInt(u32, stalled_text, 10) catch return editHint("Stalled: a number of minutes (0: off).", true);
    edit_req = link.send(.{ .master_triggers = .{ .workspace = ws.id, .triggers = .{
        .waiting = r.Rcheckbox_is_checked(find("edit.m.waiting")) != 0,
        .errors = r.Rcheckbox_is_checked(find("edit.m.errors")) != 0,
        .cost_over = cost,
        .every_minutes = every,
        .stalled_minutes = stalled,
    } } });
}

fn onNewMaster(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    for (mirror.workspaces.items) |ws| if (ws.master) {
        if (ws.chats.items.len > 0) openChat(ws.chats.items[0]);
        return;
    };
    open_on_reply = link.send(.{ .workspace_create = .{ .name = "Master", .master = true } });
}

fn editHint(text: []const u8, err: bool) void {
    const hint = find("edit.hint");
    r.Rlabel_set_text(hint, z(text));
    _ = r.Rwidget_set_attribute(hint, "Color", if (err) "#F2A7AE" else "#3DD68C");
}

fn disarmDelete() void {
    delete_armed = .none;
    r.Rbutton_set_text(find("edit.chat.delete"), "Delete chat");
    r.Rbutton_set_text(find("edit.ws.delete"), "Delete workspace");
}

fn inputText(name: [:0]const u8) []const u8 {
    const text = std.mem.span(r.Rtext_input_get_text(find(name)) orelse "");
    return gpa.dupe(u8, std.mem.trim(u8, text, " \t\r\n")) catch "";
}

fn onEditChatRename(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    disarmDelete();
    const title = inputText("edit.chat.title");
    if (title.len == 0) return editHint("The title cannot be empty.", true);
    var name = inputText("edit.chat.name");
    if (std.mem.startsWith(u8, name, "@")) name = name[1..];
    if (name.len > 0 and !types.validChatName(name)) return editHint("A name: a lowercase letter, then up to 31 of a-z, 0-9, _ and -.", true);
    // two requests at most; the bar shows the last reply
    if (!std.mem.eql(u8, title, c.title)) edit_req = link.send(.{ .chat_rename = .{ .chat = c.id, .title = title } });
    if (!std.mem.eql(u8, name, c.name)) edit_req = link.send(.{ .chat_name = .{ .chat = c.id, .name = name } });
}

fn onEditWsSave(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    disarmDelete();
    const name = inputText("edit.ws.name");
    const root = inputText("edit.ws.root");
    if (name.len == 0) return editHint("The name cannot be empty.", true);
    // two requests at most; the bar shows the last reply
    if (!std.mem.eql(u8, name, ws.name)) edit_req = link.send(.{ .workspace_rename = .{ .workspace = ws.id, .name = name } });
    if (!std.mem.eql(u8, root, ws.root)) edit_req = link.send(.{ .workspace_configure = .{ .workspace = ws.id, .root = root } });
}

fn onEditWsBrowse(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    var desc: r.RFileDialogDesc = .{ .parent = window, .title = "Folder of the workspace" };
    const picked = r.Rfile_dialog_select_folder(&desc) orelse return;
    r.Rtext_input_set_text(find("edit.ws.root"), picked);
}

fn onEditChatDelete(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    if (delete_armed != .chat) {
        disarmDelete();
        delete_armed = .chat;
        r.Rbutton_set_text(find("edit.chat.delete"), "Click again to delete");
        return editHint(if (c.run.phase.busy()) "It is running: deleting it stops it." else "The chat and its subagents are deleted for good.", true);
    }
    disarmDelete();
    edit_req = link.send(.{ .chat_delete = .{ .chat = c.id } });
}

fn onEditWsDelete(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const ws = mirror.workspace(c.workspace) orelse return;
    if (delete_armed != .workspace) {
        disarmDelete();
        delete_armed = .workspace;
        r.Rbutton_set_text(find("edit.ws.delete"), "Click again to delete");
        return editHint(fmtZ("\"{s}\" and its {d} chats are deleted for good (the folder stays).", .{ ws.name, ws.chats.items.len }), true);
    }
    disarmDelete();
    edit_req = link.send(.{ .workspace_delete = .{ .workspace = ws.id } });
}

/// The "add an MCP server" form: a name and a command line.
fn onMcpAdd() void {
    const name_w = find("mcp.new.name");
    const cmd_w = find("mcp.new.cmd");
    const name = std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(name_w) orelse ""), " \t");
    const line = std.mem.span(r.Rtext_input_get_text(cmd_w) orelse "");
    const argv = splitCommand(line);
    const hint = find("mcp.new.hint");
    if (name.len == 0 or argv.len == 0) {
        r.Rlabel_set_text(hint, "A name and a command, please.");
        _ = r.Rwidget_set_attribute(hint, "Color", "#F2A7AE");
        return;
    }
    // its own variables: names, separated by spaces or commas
    var env: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, std.mem.span(r.Rtext_input_get_text(find("mcp.new.env")) orelse ""), " \t,;");
    while (words.next()) |w| env.append(gpa, gpa.dupe(u8, w) catch return) catch return;
    mcp_add_req = link.send(.{ .mcp_add = .{ .name = gpa.dupe(u8, name) catch return, .command = argv, .env = env.items } });
}

/// The id of the whole output a tool's note names ("12-3fa91c2a"), if any.
fn savedOutputId(output: []const u8) ?[]const u8 {
    const key = "kept as output \"";
    const at = std.mem.lastIndexOf(u8, output, key) orelse return null;
    const rest = output[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    if (end == 0 or end > 32) return null;
    return rest[0..end];
}

/// "Open full output": asked of the server; its reply goes to a temporary
/// file, opened with the system's program for text.
var output_req: u32 = 0;
var output_req_name: []const u8 = "";

fn openFullOutput(index: usize) void {
    const c = cur orelse return;
    if (index >= c.messages.items.len or c.messages.items[index] != .tool) return;
    const id = savedOutputId(c.messages.items[index].tool.output) orelse return;
    output_req_name = std.fmt.allocPrint(gpa, "agent_studio_output_{s}.log", .{id}) catch return;
    output_req = link.send(.{ .output_read = .{ .chat = c.id, .id = gpa.dupe(u8, id) catch return } });
    toast(r.R_TOAST_INFO, "Getting the whole output from the server...");
}

fn onOutputReply(rep: protocol.Reply) void {
    if (!rep.ok) {
        toast(r.R_TOAST_WARNING, "The whole output is not kept any more (only the latest are).");
        return;
    }
    var tbuf: [260]u16 = undefined;
    const tlen = GetTempPathW(tbuf.len, &tbuf);
    if (tlen == 0 or tlen > tbuf.len) return;
    const dir = std.unicode.utf16LeToUtf8Alloc(tmp, tbuf[0..tlen]) catch return;
    const path = std.fmt.allocPrintSentinel(tmp, "{s}{s}", .{ dir, output_req_name }, 0) catch return;
    const cut = rep.total > rep.first + rep.output.len;
    const text = if (cut) std.fmt.allocPrint(tmp, "[bytes {d}-{d} of {d}: the rest is on the server, read_output reads it]\n{s}", .{ rep.first, rep.first + rep.output.len, rep.total, rep.output }) catch rep.output else rep.output;
    if (r.Rfile_write(path, text.ptr, text.len) == 0) {
        toast(r.R_TOAST_WARNING, "The output could not be written to a temporary file.");
        return;
    }
    const wpath = std.unicode.utf8ToUtf16LeAllocZ(tmp, path) catch return;
    _ = ShellExecuteW(nativeWindow(), std.unicode.utf8ToUtf16LeStringLiteral("open"), wpath, null, null, 1);
}

/// The request of the last "Add" (its reply clears the form, or says why not).
var mcp_add_req: u32 = 0;

/// "Store": an MCP variable's value into the server's secret store.
fn onMcpSecret() void {
    const name = std.mem.trim(u8, std.mem.span(r.Rtext_input_get_text(find("mcp.secret.name")) orelse ""), " \t");
    const value = std.mem.span(r.Rtext_input_get_text(find("mcp.secret.value")) orelse "");
    const hint = find("mcp.secret.hint");
    if (!types.isEnvName(name)) {
        r.Rlabel_set_text(hint, "The variable: letters, digits and _ (not a digit first).");
        _ = r.Rwidget_set_attribute(hint, "Color", "#F2A7AE");
        return;
    }
    mcp_secret_req = link.send(.{ .mcp_secret_set = .{ .name = gpa.dupe(u8, name) catch return, .value = gpa.dupe(u8, value) catch return } });
}

var mcp_secret_req: u32 = 0;

/// A command line into arguments: spaces separate them, "double quotes" keep
/// spaces in one.
fn splitCommand(line: []const u8) []const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var quoted = false;
    var any = false;
    for (line) |ch| {
        if (ch == '"') {
            quoted = !quoted;
            any = true;
        } else if ((ch == ' ' or ch == '\t') and !quoted) {
            if (any) args.append(gpa, word.toOwnedSlice(gpa) catch "") catch {};
            any = false;
        } else {
            word.append(gpa, ch) catch {};
            any = true;
        }
    }
    if (any) args.append(gpa, word.toOwnedSlice(gpa) catch "") catch {};
    return args.items;
}

// ---------------------------------------------------------------------------
//  Tool permissions
// ---------------------------------------------------------------------------

/// The user decided on the tool call of message `index`.
fn onPermission(index: usize, decision: types.Decision) void {
    const c = cur orelse return;
    if (c.run.phase != .waiting_approval or index >= c.messages.items.len) return;
    // deny: what the user typed in its row (or kept while the row was not built)
    const feedback: []const u8 = if (decision != .deny) "" else blk: {
        const row = vlRow(index) orelse break :blk vl.feedback.get(index) orelse "";
        const input = r.Rwidget_find(row, "feedback");
        if (input == r.R_INVALID_ID) break :blk "";
        break :blk gpa.dupe(u8, std.mem.span(r.Rtext_input_get_text(input) orelse "")) catch "";
    };
    _ = link.send(.{ .approve = .{ .chat = c.id, .index = @intCast(index), .decision = decision, .feedback = feedback } });
}

// ---------------------------------------------------------------------------
//  Questions of the agent (ask_user)
// ---------------------------------------------------------------------------

fn qid(a: *const types.Ask, qi: usize) [:0]const u8 {
    return fmtZ("a{d}.q{d}", .{ a.id, qi });
}

fn buildAskRow(a: *types.Ask) r.Rid {
    const row = build(fmtZ("<QuestionCard Id=\"{d}\" Count=\"{d}\" Form=\"{s}\"/>", .{ a.id, a.questions.len, esc(a.form) }));
    const list = r.Rwidget_find(row, fmtZ("a{d}.list", .{a.id}));
    const tabs = r.Rwidget_find(row, fmtZ("a{d}.tabs", .{a.id}));
    for (a.questions, 0..) |q, qi| {
        const id = qid(a, qi);
        _ = r.Rwidget_add_child(tabs, build(fmtZ("<QuestionTab Id=\"{s}\" Action=\"ask.tab.{d}.{d}\" Index=\"{d}\" Header=\"{s}\"/>", .{
            id, a.id, qi, qi + 1, esc(q.header),
        })));
        const block = build(fmtZ("<QuestionBlock Id=\"{s}\" Header=\"{s}\" Kind=\"{s}\"/>", .{
            id, esc(q.header), @tagName(q.kind),
        }));
        _ = r.Rwidget_add_child(list, block);
        setLabel(block, fmtZ("{s}.text", .{id}), q.text);
        const opts = r.Rwidget_find(block, fmtZ("{s}.opts", .{id}));
        const multi = q.kind == .multi;
        if (q.kind != .text) {
            for (q.options, 0..) |o, oi| {
                _ = r.Rwidget_add_child(opts, build(fmtZ(
                    "<OptionCard Id=\"{s}.o{d}\" Action=\"ask.opt.{d}.{d}.{d}\" Label=\"{s}\" Description=\"{s}\" Multi=\"{}\" Recommended=\"{}\"/>",
                    .{ id, oi, a.id, qi, oi, esc(o.label), esc(o.description), multi, o.recommended },
                )));
            }
            if (q.allow_other) {
                _ = r.Rwidget_add_child(opts, build(fmtZ(
                    "<OptionCard Id=\"{s}.other\" Action=\"ask.opt.{d}.{d}.other\" Label=\"Other...\" Description=\"Type your own answer\" Multi=\"{}\"/>",
                    .{ id, a.id, qi, multi },
                )));
            }
        }
        const placeholder = if (q.kind == .text) q.placeholder else "Your answer";
        const input = build(fmtZ("<TextInput Name=\"{s}.input\" Placeholder=\"{s}\" OnCommitted=\"ask.enter.{d}\" Slot.Padding=\"{s}\"/>", .{
            id, esc(placeholder), a.id, if (q.kind == .text) "0" else "26,0,0,0",
        }));
        _ = r.Rwidget_add_child(opts, input);
        r.Rtext_input_set_text(input, z(a.answers[qi].text));
    }
    if (a.state == .pending) {
        for (0..a.questions.len) |qi| paintQuestion(row, a, qi);
        paintSteps(row, a);
    } else showAskDone(row, a);
    return row;
}

/// One question at a time: its block, the tabs, Back / Next / Submit.
fn paintSteps(scope: r.Rid, a: *const types.Ask) void {
    const last = a.questions.len - 1;
    for (0..a.questions.len) |qi| {
        const id = qid(a, qi);
        const on = qi == a.current;
        const block = r.Rwidget_find(scope, fmtZ("{s}.block", .{id}));
        if (block != r.R_INVALID_ID) r.Rwidget_set_visibility(block, if (on) r.R_VISIBLE else r.R_COLLAPSED);
        const tab = r.Rwidget_find(scope, fmtZ("{s}.tab", .{id}));
        if (tab != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(tab, "Background", if (on) "#2A2650" else "transparent");
        const dot = r.Rwidget_find(scope, fmtZ("{s}.tabdot", .{id}));
        if (dot != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(dot, "Background", if (a.complete(qi)) "#3DD68C" else if (on) "#7C5CFF" else "#4A4F5C");
    }
    const show = struct {
        fn f(s: r.Rid, name: [:0]const u8, on: bool) void {
            const w = r.Rwidget_find(s, name);
            if (w != r.R_INVALID_ID) r.Rwidget_set_visibility(w, if (on) r.R_VISIBLE else r.R_COLLAPSED);
        }
    }.f;
    show(scope, fmtZ("a{d}.back", .{a.id}), a.current > 0);
    show(scope, fmtZ("a{d}.next", .{a.id}), a.current < last);
    show(scope, fmtZ("a{d}.submit", .{a.id}), a.current == last);
}

fn askGoTo(a: *types.Ask, qi: usize) void {
    if (qi >= a.questions.len) return;
    harvestAsk(a);
    a.current = qi;
    paintSteps(window, a);
    const q = a.questions[qi];
    if (q.kind == .text or a.answers[qi].other_selected) r.Rwidget_focus(find(fmtZ("{s}.input", .{qid(a, qi)})));
}

/// Shows which options of question qi are selected.
fn paintQuestion(scope: r.Rid, a: *const types.Ask, qi: usize) void {
    const q = a.questions[qi];
    const ans = a.answers[qi];
    const id = qid(a, qi);
    for (0..q.options.len + 1) |oi| {
        const is_other = oi == q.options.len;
        if (is_other and !q.allow_other) break;
        const on = if (is_other) ans.other_selected else ans.isSelected(oi);
        const base = if (is_other) fmtZ("{s}.other", .{id}) else fmtZ("{s}.o{d}", .{ id, oi });
        const card = r.Rwidget_find(scope, fmtZ("{s}.card", .{base}));
        const dot = r.Rwidget_find(scope, fmtZ("{s}.dot", .{base}));
        if (card != r.R_INVALID_ID) {
            _ = r.Rwidget_set_attribute(card, "Background", if (on) "#2A2650" else "#202230");
            _ = r.Rwidget_set_attribute(card, "BorderColor", if (on) "#7C5CFF" else "#343845");
        }
        if (dot != r.R_INVALID_ID) {
            _ = r.Rwidget_set_attribute(dot, "Background", if (on) "#7C5CFF" else "transparent");
            _ = r.Rwidget_set_attribute(dot, "BorderColor", if (on) "#7C5CFF" else "#6B7080");
        }
    }
    if (q.kind != .text) {
        const input = r.Rwidget_find(scope, fmtZ("{s}.input", .{id}));
        if (input != r.R_INVALID_ID) r.Rwidget_set_visibility(input, if (ans.other_selected) r.R_VISIBLE else r.R_COLLAPSED);
    }
}

/// The card after the questions are closed: the body folds, the answers show.
fn showAskDone(scope: r.Rid, a: *const types.Ask) void {
    const body = r.Rwidget_find(scope, fmtZ("a{d}.body", .{a.id}));
    if (body != r.R_INVALID_ID) r.Rwidget_set_visibility(body, r.R_COLLAPSED);
    const sum = r.Rwidget_find(scope, fmtZ("a{d}.summary", .{a.id}));
    if (sum != r.R_INVALID_ID) {
        r.Rwidget_set_visibility(sum, r.R_VISIBLE);
        r.Rlabel_set_text(sum, z(a.summary(tmp)));
    }
    const label: [:0]const u8, const fg: [:0]const u8, const bg: [:0]const u8 = switch (a.state) {
        .pending => .{ "Waiting for you", "#F5B83D", "#3A3220" },
        .answered => .{ fmtZ("Answered after {f}", .{secs(a.wait_seconds)}), "#3DD68C", "#1F3B2E" },
        .replied_in_chat => .{ "Answered in chat", "#3DD68C", "#1F3B2E" },
        .skipped => .{ "Skipped", "#9BA1B0", "#22252C" },
        .cancelled => .{ "Cancelled", "#F2A7AE", "#3A2326" },
    };
    const state = r.Rwidget_find(scope, fmtZ("a{d}.state", .{a.id}));
    if (state != r.R_INVALID_ID) {
        r.Rlabel_set_text(state, label);
        _ = r.Rwidget_set_attribute(state, "Color", fg);
    }
    const chip = r.Rwidget_find(scope, fmtZ("a{d}.chip", .{a.id}));
    if (chip != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(chip, "Background", bg);
    const card = r.Rwidget_find(scope, fmtZ("a{d}.card", .{a.id}));
    if (card != r.R_INVALID_ID) _ = r.Rwidget_set_attribute(card, "BorderColor", "#2F323C");
}

/// The texts typed in the card go into the draft answers (before the card
/// is read, or rebuilt when the user changes chat).
fn harvestAsk(a: *types.Ask) void {
    if (a.state != .pending) return;
    for (0..a.questions.len) |qi| {
        const input = find(fmtZ("{s}.input", .{qid(a, qi)}));
        if (input == r.R_INVALID_ID) continue;
        const text = std.mem.span(r.Rtext_input_get_text(input) orelse continue);
        a.answers[qi].text = gpa.dupe(u8, text) catch continue;
    }
}

fn harvestVisibleAsks() void {
    const c = cur orelse return;
    for (c.messages.items) |m| {
        if (m == .ask) harvestAsk(m.ask);
    }
}

const AskRef = struct { a: *types.Ask, index: u32 };

fn findAsk(id: u32) ?AskRef {
    const c = cur orelse return null;
    for (c.messages.items, 0..) |m, i| {
        if (m == .ask and m.ask.id == id) return .{ .a = m.ask, .index = @intCast(i) };
    }
    return null;
}

fn onAskOption(id: u32, qi: usize, opt: []const u8) void {
    const a = (findAsk(id) orelse return).a;
    if (a.state != .pending or qi >= a.questions.len) return;
    harvestAsk(a);
    const q = a.questions[qi];
    const ans = &a.answers[qi];
    const other = std.mem.eql(u8, opt, "other");
    const oi = if (other) 0 else (parseIndex(opt) orelse return);
    if (!other and oi >= q.options.len) return;
    if (q.kind == .multi) {
        if (other) ans.other_selected = !ans.other_selected else ans.selected ^= @as(u32, 1) << @intCast(oi);
    } else {
        ans.other_selected = other;
        ans.selected = if (other) 0 else @as(u32, 1) << @intCast(oi);
    }
    paintQuestion(window, a, qi);
    setHint(a, "");
    if (other and ans.other_selected) r.Rwidget_focus(find(fmtZ("{s}.input", .{qid(a, qi)})));
    // picking the one answer of a question moves on to the next one
    if (q.kind == .single and !other and qi + 1 < a.questions.len) {
        askGoTo(a, qi + 1);
    } else paintSteps(window, a);
}

fn setHint(a: *const types.Ask, text: []const u8) void {
    const w = find(fmtZ("a{d}.hint", .{a.id}));
    if (w == r.R_INVALID_ID) return;
    const idle_hint: [:0]const u8 = if (a.form.len > 0) "Your answers go to the server, not to the model. Decline sends nothing." else "Or type a reply in the prompt box below.";
    r.Rlabel_set_text(w, if (text.len == 0) idle_hint else z(text));
    _ = r.Rwidget_set_attribute(w, "Color", if (text.len == 0) "#6B7080" else "#F2A7AE");
}

/// Sends the answers (the server checks them again, and closes the card).
fn onAskSubmit(id: u32) void {
    const ref = findAsk(id) orelse return;
    const a = ref.a;
    if (a.state != .pending) return;
    harvestAsk(a);
    for (a.questions, 0..) |q, qi| {
        if (!a.complete(qi)) {
            askGoTo(a, qi);
            setHint(a, fmtZ("Answer question {d} ({s}) first.", .{ qi + 1, q.header }));
            return;
        }
    }
    _ = link.send(.{ .answer = .{ .chat = cur.?.id, .index = ref.index, .state = .answered, .answers = a.answers } });
}

fn onAskSkip(id: u32) void {
    const ref = findAsk(id) orelse return;
    if (ref.a.state != .pending) return;
    _ = link.send(.{ .answer = .{ .chat = cur.?.id, .index = ref.index, .state = .skipped } });
}

// ---------------------------------------------------------------------------
//  Actions
// ---------------------------------------------------------------------------

fn onSend(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const raw = std.mem.span(r.Rtext_editor_get_text(w_prompt) orelse return);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const imgs = attachedOf(c.id) orelse return;
    // (images alone are a prompt too)
    if (text.len == 0 and imgs.items.len == 0) return;
    // while the agent works: queued, read at its next step (a command waits)
    if (std.mem.eql(u8, text, "/worktree")) {
        r.Rtext_editor_set_text(w_prompt, "");
        onWtCreate(0, null, null);
        return;
    }
    const btw = std.mem.startsWith(u8, text, "/btw ");
    if (c.run.phase.busy() and !c.run.phase.waiting() and text.len > 0 and text[0] == '/' and !btw) {
        toast(r.R_TOAST_WARNING, "A command waits until the agent is done (or Stop it). Plain text is queued for the agent.");
        return;
    }
    // a model that reads no images: the user picks another (or removes them)
    if (imgs.items.len > 0 and !models[selectedModel()].readsImages()) {
        toast(r.R_TOAST_WARNING, fmtZ("{s} does not read images: pick another model, or remove the images.", .{models[selectedModel()].name}));
        return;
    }
    if (c.run.phase.waiting()) harvestVisibleAsks();
    var list: std.ArrayList(types.Image) = .empty;
    defer list.deinit(gpa);
    for (imgs.items) |a| list.append(gpa, a.image()) catch return;
    // Entrance scope pill: optional [Scope: work|personal] hint on HQ prompts
    var send_text: []const u8 = text;
    if (text.len > 0 and text[0] != '/') {
        if (mirror.workspace(c.workspace)) |ws| {
            if (ws.master) {
                const sc = r.Rcombo_box_get_selected(find("entrance.scope"));
                if (sc == 1) send_text = fmtZ("[Scope: work]\n{s}", .{text}) else if (sc == 2) send_text = fmtZ("[Scope: personal]\n{s}", .{text});
            }
        }
    }
    // the text and the images stay if they could not be sent
    if (sendPrompt(c, gpa.dupe(u8, send_text) catch return, list.items)) {
        r.Rtext_editor_set_text(w_prompt, "");
        clearAttachments(c.id);
    } else toast(r.R_TOAST_WARNING, "Not sent: the server is not connected. The text stays in the box.");
}

fn sendPrompt(c: *Chat, text: []const u8, imgs: []const types.Image) bool {
    return link.send(.{ .prompt = .{ .chat = c.id, .text = text, .model = selectedModel(), .thinking = selectedThinking(), .images = imgs } }) != 0;
}

fn onStop(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (palette_open) {
        paletteClose();
        return;
    }
    const c = cur orelse return;
    if (c.run.phase.busy()) _ = link.send(.{ .stop = .{ .chat = c.id } });
}

fn newChat(ws_id: u32) void {
    open_on_reply = link.send(.{ .chat_create = .{ .workspace = ws_id } });
}

fn onNewChat(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    newChat(c.workspace);
}

/// A workspace is a folder: the agent's tools work in it. The folder is
/// on the server's machine (the same one, for now).
/// The server runs on this computer (in this process, or on a loopback
/// address): its folders are ours, the folder picker makes sense.
fn serverIsLocal() bool {
    const w = link.where;
    if (std.mem.indexOf(u8, w, "://") == null) return true; // in-process
    return std.mem.indexOf(u8, w, "://127.") != null or std.mem.indexOf(u8, w, "://localhost") != null or std.mem.indexOf(u8, w, "://[::1]") != null;
}

fn onNewWorkspace(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (!serverIsLocal()) {
        // a remote server's folders are not ours to browse: a workspace
        // without one; its folder is typed in the edit bar
        var n: usize = mirror.workspaces.items.len + 1;
        const name = while (true) : (n += 1) {
            const candidate = fmtZ("Workspace {d}", .{n});
            for (mirror.workspaces.items) |ws| {
                if (std.mem.eql(u8, ws.name, candidate)) break;
            } else break gpa.dupe(u8, candidate) catch return;
        };
        open_on_reply = link.send(.{ .workspace_create = .{ .name = name } });
        open_edit_on_reply = true;
        return;
    }
    var desc: r.RFileDialogDesc = .{ .parent = window, .title = "Folder of the new workspace" };
    const picked = r.Rfile_dialog_select_folder(&desc) orelse return; // cancelled
    const root = gpa.dupe(u8, std.mem.span(picked)) catch return;
    const base = std.fs.path.basename(std.mem.trimEnd(u8, root, "/\\"));
    const name = if (base.len > 0) base else root;
    open_on_reply = link.send(.{ .workspace_create = .{ .name = name, .root = root } });
}

// ---------------------------------------------------------------------------
//  Images attached to the prompt (images.zig): the Attach button, Ctrl+V
//  with an image on the clipboard, files dropped on the window
// ---------------------------------------------------------------------------

/// The images waiting to go with the next prompt, per chat (in memory only).
var attached: std.AutoHashMapUnmanaged(u32, std.ArrayList(images.Attached)) = .empty;
var w_strip: r.Rid = r.R_INVALID_ID;
/// The chips' thumbnails (destroyed when the strip is made again).
var strip_textures: std.ArrayList(r.Rid) = .empty;

fn attachedOf(id: u32) ?*std.ArrayList(images.Attached) {
    const e = attached.getOrPut(gpa, id) catch return null;
    if (!e.found_existing) e.value_ptr.* = .empty;
    return e.value_ptr;
}

/// An attachment made in a scratch arena, copied into gpa (what it took to
/// make it is freed with the arena).
fn keepAttached(a: images.Attached) ?images.Attached {
    const data = gpa.dupe(u8, a.data) catch return null;
    const raw = gpa.dupe(u8, a.raw) catch {
        gpa.free(data);
        return null;
    };
    return .{ .mime = a.mime, .data = data, .raw = raw, .w = a.w, .h = a.h };
}

fn freeAttached(a: images.Attached) void {
    gpa.free(a.data);
    gpa.free(a.raw);
}

/// The images of the current chat's next prompt: these added (at most
/// types.max_prompt_images in all).
fn addAttachments(list: []const images.Attached) void {
    const c = cur orelse return;
    const l = attachedOf(c.id) orelse return;
    var dropped: usize = 0;
    for (list) |a| {
        if (l.items.len >= types.max_prompt_images) {
            dropped += 1;
            continue;
        }
        const kept = keepAttached(a) orelse continue;
        l.append(gpa, kept) catch freeAttached(kept);
    }
    if (dropped > 0) toast(r.R_TOAST_WARNING, fmtZ("At most {d} images per prompt: {d} left out.", .{ types.max_prompt_images, dropped }));
    showAttachments();
}

fn attachError(err: images.Error, what: []const u8) void {
    toast(r.R_TOAST_WARNING, switch (err) {
        error.NotAnImage => fmtZ("{s}: not an image that can be sent (PNG, JPEG, GIF or BMP).", .{what}),
        error.TooLarge => fmtZ("{s}: too large, even scaled down.", .{what}),
        else => fmtZ("{s}: could not be read.", .{what}),
    });
}

/// "312 KB", "1.4 MB"
fn sizeText(n: usize) [:0]const u8 {
    if (n < 1 << 20) return fmtZ("{d} KB", .{@max(1, n / 1024)});
    return fmtZ("{d:.1} MB", .{@as(f64, @floatFromInt(n)) / (1 << 20)});
}

/// The strip of chips above the prompt box, for the chat on screen.
fn showAttachments() void {
    if (w_strip == r.R_INVALID_ID) return;
    for (strip_textures.items) |t| r.Rtexture_destroy(t);
    strip_textures.clearRetainingCapacity();
    r.Rwidget_clear_children(w_strip);
    const c = cur orelse return r.Rwidget_set_visibility(w_strip, r.R_COLLAPSED);
    const l = attachedOf(c.id) orelse return;
    r.Rwidget_set_visibility(w_strip, if (l.items.len > 0) r.R_VISIBLE else r.R_COLLAPSED);
    for (l.items, 0..) |a, i| {
        const chip = build(fmtZ("<AttachChip Remove=\"attach.remove.{d}\"/>", .{i}));
        setLabel(chip, "dims", fmtZ("{d} x {d}", .{ a.w, a.h }));
        const kind = if (std.mem.indexOfScalar(u8, a.mime, '/')) |s| a.mime[s + 1 ..] else a.mime;
        setLabel(chip, "meta", fmtZ("{s}  ·  {s}  ·  ~{f} tokens", .{ kind, sizeText(a.raw.len), tok(a.tokens()) }));
        // the thumbnail (a GIF: none, Raven does not decode it)
        const t = r.Rtexture_create(@ptrCast(a.raw.ptr), a.raw.len);
        if (t != r.R_INVALID_ID) {
            strip_textures.append(gpa, t) catch {};
            const thumb = r.Rwidget_find(chip, "thumb");
            if (thumb != r.R_INVALID_ID) r.Rimage_set_texture(thumb, t);
        }
        _ = r.Rwidget_add_child(w_strip, chip);
    }
}

fn removeAttachment(i: usize) void {
    const c = cur orelse return;
    const l = attachedOf(c.id) orelse return;
    if (i >= l.items.len) return;
    freeAttached(l.orderedRemove(i));
    showAttachments();
}

/// The images went with a prompt: the chat has none waiting any more.
fn clearAttachments(id: u32) void {
    const l = attachedOf(id) orelse return;
    for (l.items) |a| freeAttached(a);
    l.clearRetainingCapacity();
    showAttachments();
}

fn onAttach(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (cur == null) return;
    const filters = [_]r.RFileFilter{.{ .name = "Images", .patterns = "*.png;*.jpg;*.jpeg;*.gif;*.bmp" }};
    var desc: r.RFileDialogDesc = .{ .parent = window, .title = "Attach images", .filters = &filters[0], .filter_count = 1, .flags = r.R_FILE_DIALOG_MULTIPLE };
    if (r.Rfile_dialog_open(&desc) == null) return; // cancelled
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var list: std.ArrayList(images.Attached) = .empty;
    var i: c_int = 0;
    while (i < r.Rfile_dialog_get_result_count()) : (i += 1) {
        const path = std.mem.span(r.Rfile_dialog_get_result(i) orelse continue);
        const a = images.fromFile(arena.allocator(), path) catch |err| {
            attachError(err, std.fs.path.basename(path));
            continue;
        };
        list.append(arena.allocator(), a) catch {};
    }
    addAttachments(list.items);
}

fn nativeWindow() usize {
    var native: r.RNativeWindow = .{};
    if (r.Rwindow_get_native_handle(window, &native) == 0) return 0;
    return native.window;
}

/// Ctrl+V with an image on the clipboard (a snip, a copied picture, copied
/// image files): attached. (Text on the clipboard: the editor pastes it.)
fn pasteImages() void {
    if (cur == null) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var skipped: usize = 0;
    const got = images.fromClipboard(arena.allocator(), nativeWindow(), &skipped) catch |err| return attachError(err, "The pasted image");
    if (skipped > 0) toast(r.R_TOAST_WARNING, fmtZ("{d} of the copied files are not images: left out.", .{skipped}));
    addAttachments(got);
}

fn isImagePath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".bmp" }) |e| {
        if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    }
    return false;
}

/// Files dropped on the window: the images are attached.
fn onDrop(_: r.Rid, event: ?*const r.RDropEvent, _: ?*anyopaque) callconv(.c) c_int {
    const e = event orelse return r.R_FALSE;
    if (cur == null or e.drag_type != null) return r.R_FALSE;
    const paths = e.paths orelse return r.R_FALSE;
    const n: usize = @intCast(@max(0, e.path_count));
    var any = false;
    for (paths[0..n]) |p| if (p) |path| {
        const sp = std.mem.span(path);
        if (isImagePath(sp) or isAudioFilePath(sp)) any = true;
    };
    if (!any) return r.R_FALSE;
    if (e.phase != r.R_DROP_DROPPED) return r.R_TRUE;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var list: std.ArrayList(images.Attached) = .empty;
    for (paths[0..n]) |p| if (p) |path0| {
        const path = std.mem.span(path0);
        if (isAudioFilePath(path)) {
            const ws_id: u32 = if (cur) |c| c.workspace else 0;
            stt_triage_mode = board_on;
            stt_req = link.send(.{ .stt_transcribe = .{
                .workspace = ws_id,
                .file_path = path,
                .triage = board_on,
                .title = std.fs.path.basename(path),
            } });
            toast(r.R_TOAST_INFO, fmtZ("Transcribing audio: {s}...", .{std.fs.path.basename(path)}));
            continue;
        }
        if (!isImagePath(path)) continue;
        const a = images.fromFile(arena.allocator(), path) catch |err| {
            attachError(err, std.fs.path.basename(path));
            continue;
        };
        list.append(arena.allocator(), a) catch {};
    };
    addAttachments(list.items);
    return r.R_TRUE;
}

// ---------------------------------------------------------------------------
//  Images in the user's messages: thumbnails, a click opens them
// ---------------------------------------------------------------------------

/// The thumbnails of the chat on screen, by the address of the image's data
/// (destroyed when another chat opens).
var msg_textures: std.AutoHashMapUnmanaged(usize, r.Rid) = .empty;

fn dropMessageTextures() void {
    var it = msg_textures.valueIterator();
    while (it.next()) |t| r.Rtexture_destroy(t.*);
    msg_textures.clearRetainingCapacity();
}

fn decodeBase64(a: std.mem.Allocator, data: []const u8) ?[]u8 {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(data) catch return null;
    const raw = a.alloc(u8, n) catch return null;
    dec.decode(raw, data) catch return null;
    return raw;
}

fn messageTexture(img: types.Image) r.Rid {
    const key = @intFromPtr(img.data.ptr);
    if (msg_textures.get(key)) |t| return t;
    const raw = decodeBase64(tmp, img.data) orelse return r.R_INVALID_ID;
    const t = r.Rtexture_create(@ptrCast(raw.ptr), raw.len);
    if (t == r.R_INVALID_ID) return t;
    msg_textures.put(gpa, key, t) catch {};
    return t;
}

/// The images of message `index` (the user's, or a tool's) into its row.
fn fillImages(row: r.Rid, index: usize, imgs: []const types.Image) void {
    const box = r.Rwidget_find(row, "images");
    if (box == r.R_INVALID_ID or imgs.len == 0) return;
    r.Rwidget_set_visibility(box, r.R_VISIBLE);
    // (a tool's card is filled again as it changes)
    r.Rwidget_clear_children(box);
    for (imgs, 0..) |img, k| {
        const item = build(fmtZ("<MessageImage Open=\"img.open.{d}.{d}\"/>", .{ index, k }));
        const w = r.Rwidget_find(item, "img");
        // at most 240 x 160, the image's own proportions
        var iw: f32 = 160;
        var ih: f32 = 120;
        if (types.imageSize(tmp, img)) |s| {
            const scale = @min(1.0, @min(240.0 / @as(f32, @floatFromInt(@max(1, s.w))), 160.0 / @as(f32, @floatFromInt(@max(1, s.h)))));
            iw = @max(24, @as(f32, @floatFromInt(s.w)) * scale);
            ih = @max(24, @as(f32, @floatFromInt(s.h)) * scale);
        }
        if (w != r.R_INVALID_ID) {
            r.Rwidget_set_size(w, iw, ih);
            const t = messageTexture(img);
            if (t != r.R_INVALID_ID) r.Rimage_set_texture(w, t);
        }
        _ = r.Rwidget_add_child(box, item);
    }
}

extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn GetTempPathW(len: u32, buf: [*]u16) callconv(.winapi) u32;
extern "shell32" fn ShellExecuteW(hwnd: usize, op: ?[*:0]const u16, file: [*:0]const u16, params: ?[*:0]const u16, dir: ?[*:0]const u16, show: c_int) callconv(.winapi) usize;

/// Image k of user message i, full size: written to a temporary file and
/// opened with the system's viewer.
fn openMessageImage(i: usize, k: usize) void {
    const c = cur orelse return;
    if (i >= c.messages.items.len) return;
    const imgs = switch (c.messages.items[i]) {
        .user => |u| u.images,
        .tool => |t| t.images,
        else => return,
    };
    if (k >= imgs.len) return;
    const img = imgs[k];
    const raw = decodeBase64(tmp, img.data) orelse return;
    const ext = if (std.mem.eql(u8, img.mime, "image/jpeg")) "jpg" else if (std.mem.eql(u8, img.mime, "image/gif")) "gif" else "png";
    var tbuf: [260]u16 = undefined;
    const tlen = GetTempPathW(tbuf.len, &tbuf);
    if (tlen == 0 or tlen > tbuf.len) return;
    const dir = std.unicode.utf16LeToUtf8Alloc(tmp, tbuf[0..tlen]) catch return;
    const path = std.fmt.allocPrintSentinel(tmp, "{s}agent_studio_chat{d}_{d}_{d}.{s}", .{ dir, c.id, i, k, ext }, 0) catch return;
    if (r.Rfile_write(path, raw.ptr, raw.len) == 0) {
        toast(r.R_TOAST_WARNING, "The image could not be written to a temporary file.");
        return;
    }
    const wpath = std.unicode.utf8ToUtf16LeAllocZ(tmp, path) catch return;
    _ = ShellExecuteW(nativeWindow(), std.unicode.utf8ToUtf16LeStringLiteral("open"), wpath, null, null, 1);
}

fn onModelChanged(_: r.Rid, _: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    refreshStats();
}

/// Actions with an id or index in their name.
fn onOtherAction(sender: r.Rid, action_c: ?[*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    const action = std.mem.span(action_c orelse return);
    if (std.mem.startsWith(u8, action, "ws.toggle.")) {
        const id = parseIndex(action["ws.toggle.".len..]) orelse return;
        const ws = mirror.workspace(@intCast(id)) orelse return;
        ws.open = !ws.open;
        later(onRebuildSidebar);
    } else if (std.mem.startsWith(u8, action, "chat.open.")) {
        const id = parseIndex(action["chat.open.".len..]) orelse return;
        openChat(mirror.chat(@intCast(id)) orelse return);
    } else if (std.mem.startsWith(u8, action, "ask.opt.")) {
        // ask.opt.ID.Q.O (O: an index or "other")
        var it = std.mem.splitScalar(u8, action["ask.opt.".len..], '.');
        const id = parseIndex(it.next() orelse return) orelse return;
        const qi = parseIndex(it.next() orelse return) orelse return;
        onAskOption(@intCast(id), qi, it.next() orelse return);
    } else if (std.mem.startsWith(u8, action, "ask.submit.")) {
        onAskSubmit(@intCast(parseIndex(action["ask.submit.".len..]) orelse return));
    } else if (std.mem.startsWith(u8, action, "ask.skip.")) {
        onAskSkip(@intCast(parseIndex(action["ask.skip.".len..]) orelse return));
    } else if (std.mem.startsWith(u8, action, "ask.back.")) {
        const a = (findAsk(@intCast(parseIndex(action["ask.back.".len..]) orelse return)) orelse return).a;
        if (a.state == .pending and a.current > 0) askGoTo(a, a.current - 1);
    } else if (std.mem.startsWith(u8, action, "ask.next.")) {
        const a = (findAsk(@intCast(parseIndex(action["ask.next.".len..]) orelse return)) orelse return).a;
        if (a.state == .pending) askGoTo(a, a.current + 1);
    } else if (std.mem.startsWith(u8, action, "ask.enter.")) {
        // Enter in a text box: the next question, or Submit on the last one
        const a = (findAsk(@intCast(parseIndex(action["ask.enter.".len..]) orelse return)) orelse return).a;
        if (a.state != .pending) return;
        if (a.current + 1 < a.questions.len) askGoTo(a, a.current + 1) else onAskSubmit(a.id);
    } else if (std.mem.startsWith(u8, action, "ask.tab.")) {
        var it = std.mem.splitScalar(u8, action["ask.tab.".len..], '.');
        const a = (findAsk(@intCast(parseIndex(it.next() orelse return) orelse return)) orelse return).a;
        if (a.state == .pending) askGoTo(a, parseIndex(it.next() orelse return) orelse return);
    } else if (std.mem.startsWith(u8, action, "perm.allow.")) {
        onPermission(parseIndex(action["perm.allow.".len..]) orelse return, .allow);
    } else if (std.mem.startsWith(u8, action, "perm.always.")) {
        onPermission(parseIndex(action["perm.always.".len..]) orelse return, .always);
    } else if (std.mem.startsWith(u8, action, "perm.deny.")) {
        onPermission(parseIndex(action["perm.deny.".len..]) orelse return, .deny);
    } else if (std.mem.startsWith(u8, action, "rule.remove.")) {
        const i = parseIndex(action["rule.remove.".len..]) orelse return;
        _ = link.send(.{ .rule_remove = .{ .index = @intCast(i) } });
    } else if (std.mem.eql(u8, action, "perm.mode")) {
        const i = r.Rcombo_box_get_selected(w_perm_mode);
        if (i < 0 or i > 2) return;
        const mode: types.PermMode = @enumFromInt(@as(u8, @intCast(i)));
        // the open chat's (no chat: the server's default)
        const c = cur orelse {
            _ = link.send(.{ .perm_mode = .{ .mode = mode } });
            return;
        };
        if (mode == mirror.permModeOf(c)) return;
        _ = link.send(.{ .perm_mode = .{ .chat = c.id, .mode = mode } });
    } else if (std.mem.startsWith(u8, action, "queue.edit.")) {
        // back into the prompt box (after what is there), out of the queue
        const id = std.fmt.parseInt(u32, action["queue.edit.".len..], 10) catch return;
        const c = cur orelse return;
        for (c.queue) |q| if (q.id == id) {
            const have = std.mem.trim(u8, std.mem.span(r.Rtext_editor_get_text(w_prompt) orelse ""), " \t\r\n");
            r.Rtext_editor_set_text(w_prompt, if (have.len > 0) fmtZ("{s}\n{s}", .{ have, q.text }) else fmtZ("{s}", .{q.text}));
            // its images back on the strip above the box
            if (q.images.len > 0) queuedImagesBack(q.images);
            r.Rwidget_focus(w_prompt);
            _ = link.send(.{ .queue_remove = .{ .chat = c.id, .id = id } });
            break;
        };
    } else if (std.mem.startsWith(u8, action, "side.close.")) {
        const id = std.fmt.parseInt(u32, action["side.close.".len..], 10) catch return;
        const c = cur orelse return;
        _ = link.send(.{ .side_dismiss = .{ .chat = c.id, .id = id } });
    } else if (std.mem.startsWith(u8, action, "queue.rm.")) {
        const id = std.fmt.parseInt(u32, action["queue.rm.".len..], 10) catch return;
        const c = cur orelse return;
        _ = link.send(.{ .queue_remove = .{ .chat = c.id, .id = id } });
    } else if (std.mem.startsWith(u8, action, "run.open.")) {
        const id = std.fmt.parseInt(u32, action["run.open.".len..], 10) catch return;
        if (mirror.chat(id)) |k| openChat(k);
    } else if (std.mem.startsWith(u8, action, "run.stop.")) {
        const id = std.fmt.parseInt(u32, action["run.stop.".len..], 10) catch return;
        _ = link.send(.{ .stop = .{ .chat = id } });
    } else if (std.mem.startsWith(u8, action, "run.task.")) {
        // "run.task.<chat>.<task>"
        const rest = action["run.task.".len..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return;
        const chat_id = std.fmt.parseInt(u32, rest[0..dot], 10) catch return;
        const task_id = std.fmt.parseInt(u32, rest[dot + 1 ..], 10) catch return;
        _ = link.send(.{ .task_stop = .{ .chat = chat_id, .task = task_id } });
    } else if (std.mem.startsWith(u8, action, "tool.diff.")) {
        openToolDiff(parseIndex(action["tool.diff.".len..]) orelse return);
    } else if (std.mem.eql(u8, action, "ed.conflict.diff")) {
        openConflictDiff();
    } else if (std.mem.eql(u8, action, "ed.diff.mode")) {
        if (active_file) |id| if (fileById(id)) |f| if (f.kind == .diff) {
            f.diff_split = !f.diff_split;
            r.Rdiff_view_set_mode(f.view, if (f.diff_split) r.R_DIFF_VIEW_SPLIT else r.R_DIFF_VIEW_UNIFIED);
            refreshEditorBar();
        };
    } else if (std.mem.eql(u8, action, "ed.diff.prev")) {
        if (active_file) |id| if (fileById(id)) |f| if (f.kind == .diff) {
            _ = r.Rdiff_view_prev_change(f.view);
        };
    } else if (std.mem.eql(u8, action, "ed.diff.next")) {
        if (active_file) |id| if (fileById(id)) |f| if (f.kind == .diff) {
            _ = r.Rdiff_view_next_change(f.view);
        };
    } else if (std.mem.eql(u8, action, "ed.pdf.prev")) {
        if (active_file) |id| if (fileById(id)) |f| if (f.kind == .pdf) {
            const p = r.Rpdf_view_get_page(f.view);
            if (p > 0) r.Rpdf_view_set_page(f.view, p - 1);
            refreshEditorBar();
        };
    } else if (std.mem.eql(u8, action, "ed.pdf.next")) {
        if (active_file) |id| if (fileById(id)) |f| if (f.kind == .pdf) {
            const p = r.Rpdf_view_get_page(f.view);
            const n = r.Rpdf_view_get_page_count(f.view);
            if (p + 1 < n) r.Rpdf_view_set_page(f.view, p + 1);
            refreshEditorBar();
        };
    } else if (std.mem.eql(u8, action, "ed.pdf.fit")) {
        if (active_file) |id| if (fileById(id)) |f| if (f.kind == .pdf) {
            const cur_fit = r.Rpdf_view_get_fit(f.view);
            r.Rpdf_view_set_fit(f.view, if (cur_fit == r.R_PDF_FIT_PAGE) r.R_PDF_FIT_WIDTH else r.R_PDF_FIT_PAGE);
            refreshEditorBar();
        };
    } else if (std.mem.eql(u8, action, "ed.preview")) {
        toggleHtmlPreview();
    } else if (std.mem.eql(u8, action, "guide.open")) {
        openUserGuide();
    } else if (std.mem.startsWith(u8, action, "tool.full.")) {
        openFullOutput(parseIndex(action["tool.full.".len..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "tool.link.")) {
        const i = parseIndex(action["tool.link.".len..]) orelse return;
        const c = cur orelse return;
        if (i >= c.messages.items.len or c.messages.items[i] != .tool) return;
        openChat(mirror.chat(c.messages.items[i].tool.link) orelse return);
    } else if (std.mem.eql(u8, action, "tab.chat")) {
        showChatTab();
    } else if (std.mem.startsWith(u8, action, "tab.file.")) {
        showFileTab(@intCast(parseIndex(action["tab.file.".len..]) orelse return));
    } else if (std.mem.startsWith(u8, action, "tab.close.")) {
        closeFileTab(@intCast(parseIndex(action["tab.close.".len..]) orelse return), false);
    } else if (std.mem.startsWith(u8, action, "xfer.cancel.")) {
        cancelTransfer(@intCast(parseIndex(action["xfer.cancel.".len..]) orelse return));
    } else if (std.mem.startsWith(u8, action, "attach.remove.")) {
        removeAttachment(parseIndex(action["attach.remove.".len..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "img.open.")) {
        // "img.open.<message>.<image>"
        const rest = action["img.open.".len..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return;
        openMessageImage(parseIndex(rest[0..dot]) orelse return, parseIndex(rest[dot + 1 ..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "think.toggle.")) {
        // open / close: only on this screen
        const i = parseIndex(action["think.toggle.".len..]) orelse return;
        const c = cur orelse return;
        if (i >= c.messages.items.len) return;
        const m = &c.messages.items[i];
        if (m.* != .thinking) return;
        m.thinking.expanded = !m.thinking.expanded;
        if (vlRow(i)) |row| fillThinking(row, m.thinking);
    } else if (std.mem.startsWith(u8, action, "nav.go.")) {
        jumpToPrompt(parseIndex(action["nav.go.".len..]) orelse return);
    } else if (std.mem.eql(u8, action, "mem.on")) {
        _ = link.send(.{ .memory_set = .{ .on = r.Rcheckbox_is_checked(sender) != 0 } });
    } else if (std.mem.eql(u8, action, "mem.review")) {
        memoryReview();
    } else if (std.mem.eql(u8, action, "mem.dream")) {
        memoryDreamMode(sender);
    } else if (std.mem.eql(u8, action, "mem.dream.now")) {
        memoryDreamNow();
    } else if (std.mem.eql(u8, action, "mem.add")) {
        memoryClearForm();
        memoryShowForm(true);
        r.Rwidget_focus(find("mem.new.name"));
    } else if (std.mem.eql(u8, action, "mem.cancel")) {
        memoryClearForm();
        memoryShowForm(false);
    } else if (std.mem.eql(u8, action, "mem.save")) {
        memorySave();
    } else if (std.mem.startsWith(u8, action, "mem.edit.")) {
        memoryEdit(parseIndex(action["mem.edit.".len..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "mem.remove.")) {
        memoryRemove(parseIndex(action["mem.remove.".len..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "mem.open.")) {
        const n = memoryNote(parseIndex(action["mem.open.".len..]) orelse return) orelse return;
        openChat(mirror.chat(std.math.cast(u32, n.chat) orelse 0) orelse return);
    } else if (std.mem.startsWith(u8, action, "mem.sel.")) {
        const idx = parseIndex(action["mem.sel.".len..]) orelse return;
        memoryToggleSelect(idx, r.Rcheckbox_is_checked(sender) != 0);
    } else if (std.mem.eql(u8, action, "mem.batch.clear")) {
        memoryClearSelect();
    } else if (std.mem.eql(u8, action, "mem.batch.move")) {
        memoryBatchMove();
    } else if (std.mem.startsWith(u8, action, "mem.undo.")) {
        const i = parseIndex(action["mem.undo.".len..]) orelse return;
        const c = cur orelse return;
        mem_undo_req = link.send(.{ .memory_undo = .{ .chat = c.id, .index = @intCast(i) } });
    } else if (std.mem.eql(u8, action, "ssh.save")) {
        sshSave();
    } else if (std.mem.eql(u8, action, "ssh.cancel")) {
        sshClearForm();
        sshShowForm(false);
        sshNeutralHint();
    } else if (std.mem.eql(u8, action, "ssh.add")) {
        sshClearForm();
        sshShowForm(true);
        sshNeutralHint();
        r.Rwidget_focus(find("ssh.new.name"));
    } else if (std.mem.eql(u8, action, "ssh.search")) {
        rebuildSsh();
    } else if (std.mem.eql(u8, action, "files.place")) {
        onFilesPlace();
    } else if (std.mem.startsWith(u8, action, "task.view.")) {
        taskView(@intCast(parseIndex(action["task.view.".len..]) orelse return));
    } else if (std.mem.startsWith(u8, action, "task.stop.")) {
        const c = cur orelse return;
        _ = link.send(.{ .task_stop = .{ .chat = c.id, .task = @intCast(parseIndex(action["task.stop.".len..]) orelse return) } });
    } else if (std.mem.startsWith(u8, action, "watch.view.")) {
        watchView(@intCast(parseIndex(action["watch.view.".len..]) orelse return));
    } else if (std.mem.startsWith(u8, action, "watch.now.")) {
        const c = cur orelse return;
        _ = link.send(.{ .watch_control = .{ .chat = c.id, .watch = @intCast(parseIndex(action["watch.now.".len..]) orelse return), .action = .check_now } });
    } else if (std.mem.startsWith(u8, action, "watch.pause.")) {
        const c = cur orelse return;
        const id: u32 = @intCast(parseIndex(action["watch.pause.".len..]) orelse return);
        const x = c.watch(id) orelse return;
        _ = link.send(.{ .watch_control = .{ .chat = c.id, .watch = id, .action = if (x.state == .paused) .unpause else .pause } });
    } else if (std.mem.startsWith(u8, action, "watch.stop.")) {
        const c = cur orelse return;
        _ = link.send(.{ .watch_control = .{ .chat = c.id, .watch = @intCast(parseIndex(action["watch.stop.".len..]) orelse return), .action = .stop } });
    } else if (std.mem.eql(u8, action, "plan.toggle")) {
        const c = cur orelse return;
        _ = link.send(.{ .plan_mode = .{ .chat = c.id, .on = !c.plan_mode } });
    } else if (std.mem.eql(u8, action, "board.toggle")) {
        if (board_on) showChatTab() else showBoard();
    } else if (std.mem.eql(u8, action, "entrance.open")) {
        openEntrance(false);
    } else if (std.mem.eql(u8, action, "entrance.new")) {
        openEntrance(true);
    } else if (std.mem.eql(u8, action, "palette.toggle")) {
        paletteToggle();
    } else if (std.mem.eql(u8, action, "palette.close")) {
        paletteClose();
    } else if (std.mem.eql(u8, action, "palette.go")) {
        paletteActivate(0);
    } else if (std.mem.startsWith(u8, action, "palette.pick.")) {
        paletteActivate(parseIndex(action["palette.pick.".len..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "tpl.pick.")) {
        activateTemplate(parseIndex(action["tpl.pick.".len..]) orelse return);
    } else if (std.mem.eql(u8, action, "tpl.vars.insert")) {
        insertTemplateVars();
    } else if (std.mem.eql(u8, action, "tpl.vars.cancel")) {
        r.Rwidget_set_visibility(find("tpl.vars.box"), r.R_COLLAPSED);
        tpl_active_idx = null;
        updateEntranceBar();
    } else if (std.mem.eql(u8, action, "board.refresh")) {
        rebuildBoard();
    } else if (std.mem.startsWith(u8, action, "board.open.")) {
        const c = mirror.chat(@intCast(parseIndex(action["board.open.".len..]) orelse return)) orelse return;
        showChatTab();
        openChat(c);
    } else if (std.mem.startsWith(u8, action, "board.stop.")) {
        _ = link.send(.{ .stop = .{ .chat = @intCast(parseIndex(action["board.stop.".len..]) orelse return) } });
    } else if (std.mem.startsWith(u8, action, "inbox.start.")) {
        const id: u64 = std.fmt.parseInt(u64, action["inbox.start.".len..], 10) catch return;
        showChatTab();
        open_on_reply = link.send(.{ .inbox_start = .{ .id = id } });
    } else if (std.mem.startsWith(u8, action, "inbox.read.")) {
        const id: u64 = std.fmt.parseInt(u64, action["inbox.read.".len..], 10) catch return;
        _ = link.send(.{ .inbox_update = .{ .id = id, .state = .read } });
    } else if (std.mem.startsWith(u8, action, "inbox.dismiss.")) {
        const id: u64 = std.fmt.parseInt(u64, action["inbox.dismiss.".len..], 10) catch return;
        _ = link.send(.{ .inbox_update = .{ .id = id, .state = .dismissed } });
    } else if (std.mem.eql(u8, action, "board.capture")) {
        const notes = inputText("board.capture.text");
        if (notes.len == 0) return;
        r.Rtext_input_set_text(find("board.capture.text"), "");
        showChatTab();
        open_on_reply = link.send(.{ .meeting_capture = .{ .notes = notes } });
    } else if (std.mem.eql(u8, action, "board.send.toggle")) {
        const box = find("board.send.box");
        const vis = r.Rwidget_get_visibility(box) == r.R_VISIBLE;
        if (!vis) refreshBoardSendTargets();
        r.Rwidget_set_visibility(box, if (vis) r.R_COLLAPSED else r.R_VISIBLE);
        if (!vis) r.Rwidget_focus(find("board.send.subj"));
    } else if (std.mem.eql(u8, action, "board.send.go")) {
        const subj = inputText("board.send.subj");
        if (subj.len == 0) return toast(r.R_TOAST_WARNING, "Enter an inbox subject.");
        const body = inputText("board.send.body");
        const ws_sel = r.Rcombo_box_get_selected(find("board.send.ws"));
        const dst_ws: u32 = if (ws_sel >= 0 and @as(usize, @intCast(ws_sel)) < board_send_ws_ids.items.len) board_send_ws_ids.items[@intCast(ws_sel)] else 0;
        const prio_sel = r.Rcombo_box_get_selected(find("board.send.prio"));
        const prio: types.InboxPriority = switch (prio_sel) {
            1 => .high,
            2 => .low,
            else => .normal,
        };
        _ = link.send(.{ .inbox_send = .{ .target_workspace = dst_ws, .subject = subj, .body = body, .kind = .note, .priority = prio } });
        r.Rtext_input_set_text(find("board.send.subj"), "");
        r.Rtext_input_set_text(find("board.send.body"), "");
        r.Rwidget_set_visibility(find("board.send.box"), r.R_COLLAPSED);
        toast(r.R_TOAST_SUCCESS, "Queued to inbox.");
    } else if (std.mem.eql(u8, action, "board.goal.toggle")) {
        const box = find("board.goal.box");
        const vis = r.Rwidget_get_visibility(box) == r.R_VISIBLE;
        r.Rwidget_set_visibility(box, if (vis) r.R_COLLAPSED else r.R_VISIBLE);
        if (!vis) r.Rwidget_focus(find("board.goal.title"));
    } else if (std.mem.eql(u8, action, "board.goal.go")) {
        const title = inputText("board.goal.title");
        if (title.len == 0) return toast(r.R_TOAST_WARNING, "Enter a Goal title.");
        const summary = inputText("board.goal.summary");
        r.Rtext_input_set_text(find("board.goal.title"), "");
        r.Rtext_input_set_text(find("board.goal.summary"), "");
        r.Rwidget_set_visibility(find("board.goal.box"), r.R_COLLAPSED);
        showChatTab();
        open_on_reply = link.send(.{ .goal_create = .{ .title = title, .summary = summary } });
    } else if (std.mem.eql(u8, action, "board.rem.toggle")) {
        const box = find("board.rem.box");
        const vis = r.Rwidget_get_visibility(box) == r.R_VISIBLE;
        r.Rwidget_set_visibility(box, if (vis) r.R_COLLAPSED else r.R_VISIBLE);
        if (!vis) {
            const now_s: f64 = @as(f64, @floatFromInt(std.Io.Clock.real.now(io_global).toMilliseconds())) / 1000.0;
            const dp = find("board.rem.date");
            const tp = find("board.rem.time");
            if (dp != r.R_INVALID_ID) r.Rdate_picker_set_instant(dp, now_s + 3600.0);
            if (tp != r.R_INVALID_ID) r.Rtime_picker_set_instant(tp, now_s + 3600.0);
            r.Rwidget_focus(find("board.rem.title"));
        }
    } else if (std.mem.eql(u8, action, "board.rem.due")) {
        const ds = r.Rcombo_box_get_selected(find("board.rem.due"));
        r.Rwidget_set_visibility(find("board.rem.custom"), if (ds == 4) r.R_VISIBLE else r.R_COLLAPSED);
    } else if (std.mem.eql(u8, action, "board.rem.go")) {
        const title = inputText("board.rem.title");
        if (title.len == 0) return toast(r.R_TOAST_WARNING, "Enter a reminder title.");
        const person = inputText("board.rem.person");
        const ks = r.Rcombo_box_get_selected(find("board.rem.kind"));
        const kind: types.FollowUpKind = if (ks == 1) .waiting_on else if (ks == 2) .promised else .reminder;
        const ds = r.Rcombo_box_get_selected(find("board.rem.due"));
        const now_ms: i64 = @intCast(std.Io.Clock.real.now(io_global).toMilliseconds());
        const due_at: i64 = switch (ds) {
            0 => now_ms + 15 * 60_000,
            1 => now_ms + 60 * 60_000,
            2 => now_ms + 180 * 60_000,
            3 => now_ms + 24 * 3600_000,
            4 => blk: {
                const dp = find("board.rem.date");
                const tp = find("board.rem.time");
                var y: c_int = 0;
                var mo: c_int = 0;
                var d: c_int = 0;
                r.Rdate_picker_get_date(dp, &y, &mo, &d);
                r.Rtime_picker_set_date(tp, y, mo, d);
                const inst = r.Rtime_picker_get_instant(tp);
                break :blk if (inst > 0) @as(i64, @intFromFloat(inst * 1000.0)) else 0;
            },
            else => 0,
        };
        const grp: []const u8 = if (cur) |c| (if (mirror.workspace(c.workspace)) |w| w.group else "default") else "default";
        _ = link.send(.{ .followup_add = .{ .kind = kind, .title = title, .person = person, .due_at = due_at, .group = grp } });
        r.Rtext_input_set_text(find("board.rem.title"), "");
        r.Rtext_input_set_text(find("board.rem.person"), "");
        r.Rwidget_set_visibility(find("board.rem.custom"), r.R_COLLAPSED);
        r.Rwidget_set_visibility(find("board.rem.box"), r.R_COLLAPSED);
    } else if (std.mem.startsWith(u8, action, "rem.done.")) {
        const id: u64 = std.fmt.parseInt(u64, action["rem.done.".len..], 10) catch return;
        _ = link.send(.{ .followup_update = .{ .id = id, .state = .done } });
    } else if (std.mem.startsWith(u8, action, "rem.snz15.")) {
        const id: u64 = std.fmt.parseInt(u64, action["rem.snz15.".len..], 10) catch return;
        _ = link.send(.{ .followup_update = .{ .id = id, .snooze_minutes = 15 } });
    } else if (std.mem.startsWith(u8, action, "rem.snz60.")) {
        const id: u64 = std.fmt.parseInt(u64, action["rem.snz60.".len..], 10) catch return;
        _ = link.send(.{ .followup_update = .{ .id = id, .snooze_minutes = 60 } });
    } else if (std.mem.startsWith(u8, action, "rem.snz1440.")) {
        const id: u64 = std.fmt.parseInt(u64, action["rem.snz1440.".len..], 10) catch return;
        _ = link.send(.{ .followup_update = .{ .id = id, .snooze_minutes = 1440 } });
    } else if (std.mem.eql(u8, action, "mp.save")) {
        modelPolicySave();
    } else if (std.mem.eql(u8, action, "tools.refresh")) {
        toolsPanelRefresh();
    } else if (std.mem.startsWith(u8, action, "tools.open.")) {
        toolsOpenRunner(parseIndex(action["tools.open.".len..]) orelse return);
    } else if (std.mem.eql(u8, action, "tools.run.exec")) {
        toolsExec();
    } else if (std.mem.eql(u8, action, "tools.run.cancel")) {
        tools_active_idx = null;
        r.Rwidget_set_visibility(find("tools.run.box"), r.R_COLLAPSED);
    } else if (std.mem.startsWith(u8, action, "tools.promote.")) {
        const idx = parseIndex(action["tools.promote.".len..]) orelse return;
        if (idx >= tools_items.items.len) return;
        const ws_id: u32 = if (cur) |c| c.workspace else 0;
        tools_op_req = link.send(.{ .toolbox_promote = .{ .workspace = ws_id, .name = gpa.dupe(u8, tools_items.items[idx].name) catch return } });
    } else if (std.mem.startsWith(u8, action, "tools.export.")) {
        const idx = parseIndex(action["tools.export.".len..]) orelse return;
        if (idx >= tools_items.items.len) return;
        const ws_id: u32 = if (cur) |c| c.workspace else 0;
        tools_op_req = link.send(.{ .toolbox_export_skill = .{ .workspace = ws_id, .name = gpa.dupe(u8, tools_items.items[idx].name) catch return } });
    } else if (std.mem.eql(u8, action, "alert.save")) {
        alertSave();
    } else if (std.mem.eql(u8, action, "alert.test")) {
        alertTest();
    } else if (std.mem.eql(u8, action, "alert.sec.save")) {
        alertSecretSave();
    } else if (std.mem.eql(u8, action, "policy.save")) {
        policySave();
    } else if (std.mem.eql(u8, action, "teams.save")) {
        teamsSave();
    } else if (std.mem.eql(u8, action, "teams.auth")) {
        teamsSave();
        r.Rlabel_set_text(find("teams.hint"), "Requesting Microsoft Device Code...");
        teams_auth_start_req = link.send(.{ .teams_auth_start = .{} });
    } else if (std.mem.eql(u8, action, "teams.auth.poll")) {
        if (teams_device_code.len == 0) return;
        r.Rlabel_set_text(find("teams.hint"), "Completing sign-in...");
        teams_auth_poll_req = link.send(.{ .teams_auth_poll = .{ .device_code = teams_device_code } });
    } else if (std.mem.eql(u8, action, "teams.poll")) {
        r.Rlabel_set_text(find("teams.hint"), "Polling Teams...");
        teams_poll_req = link.send(.{ .teams_poll_now = .{} });
    } else if (std.mem.eql(u8, action, "teams.test")) {
        r.Rlabel_set_text(find("teams.hint"), "Sending Teams test...");
        teams_test_req = link.send(.{ .teams_test = .{ .message = "Test message from Agent Studio UI" } });
    } else if (std.mem.eql(u8, action, "m365.prep")) {
        r.Rlabel_set_text(find("teams.hint"), "Generating M365 Meeting Prep Brief...");
        m365_prep_req = link.send(.{ .m365_prep_now = .{} });
    } else if (std.mem.eql(u8, action, "stt.save")) {
        sttSave();
    } else if (std.mem.eql(u8, action, "mic.toggle")) {
        micToggle();
    } else if (std.mem.startsWith(u8, action, "goal.done.")) {
        const id: u64 = std.fmt.parseInt(u64, action["goal.done.".len..], 10) catch return;
        _ = link.send(.{ .goal_update = .{ .id = id, .status = .done } });
    } else if (std.mem.startsWith(u8, action, "goal.archive.")) {
        const id: u64 = std.fmt.parseInt(u64, action["goal.archive.".len..], 10) catch return;
        _ = link.send(.{ .goal_update = .{ .id = id, .status = .archived } });
    } else if (std.mem.startsWith(u8, action, "routine.run.")) {
        const id: u64 = std.fmt.parseInt(u64, action["routine.run.".len..], 10) catch return;
        showChatTab();
        open_on_reply = link.send(.{ .routine_run_now = .{ .id = id } });
    } else if (std.mem.startsWith(u8, action, "board.allow.") or std.mem.startsWith(u8, action, "board.deny.")) {
        const allow = std.mem.startsWith(u8, action, "board.allow.");
        const rest = action[if (allow) "board.allow.".len else "board.deny.".len ..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return;
        const chat: u32 = @intCast(parseIndex(rest[0..dot]) orelse return);
        const index: u32 = @intCast(parseIndex(rest[dot + 1 ..]) orelse return);
        _ = link.send(.{ .approve = .{ .chat = chat, .index = index, .decision = if (allow) .allow else .deny } });
    } else if (std.mem.eql(u8, action, "tasks.run")) {
        const c = cur orelse return;
        const cmd = inputText("tasks.run.cmd");
        if (cmd.len == 0) return;
        tasks_run_req = link.send(.{ .task_run = .{ .chat = c.id, .command = cmd } });
    } else if (std.mem.eql(u8, action, "tasks.send") or std.mem.eql(u8, action, "tasks.eof")) {
        const c = cur orelse return;
        const t = c.task(tasks_view) orelse return;
        const eof = std.mem.eql(u8, action, "tasks.eof");
        const raw = std.mem.span(r.Rtext_input_get_text(find("tasks.input.text")) orelse "");
        const text = if (eof and raw.len == 0) "" else fmtZ("{s}\n", .{raw});
        tasks_input_req = link.send(.{ .task_input = .{ .chat = c.id, .task = t.id, .text = text, .close = eof } });
        r.Rtext_input_set_text(find("tasks.input.text"), "");
    } else if (std.mem.eql(u8, action, "tasks.auto")) {
        const c = cur orelse return;
        _ = link.send(.{ .task_auto = .{ .chat = c.id, .on = r.Rcheckbox_is_checked(sender) != 0 } });
    } else if (std.mem.eql(u8, action, "ssh.auth")) {
        sshAuthChanged();
    } else if (std.mem.startsWith(u8, action, "ssh.trust.")) {
        sshSetTrust(parseIndex(action["ssh.trust.".len..]) orelse return, r.Rcheckbox_is_checked(sender) != 0);
    } else if (std.mem.startsWith(u8, action, "ssh.test.")) {
        sshTest(parseIndex(action["ssh.test.".len..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "ssh.edit.")) {
        sshEdit(parseIndex(action["ssh.edit.".len..]) orelse return);
    } else if (std.mem.startsWith(u8, action, "ssh.remove.")) {
        const i = parseIndex(action["ssh.remove.".len..]) orelse return;
        if (i >= mirror.ssh_hosts.len) return;
        ssh_remove_req = link.send(.{ .ssh_host_remove = .{ .name = gpa.dupe(u8, mirror.ssh_hosts[i].name) catch return } });
    } else if (std.mem.eql(u8, action, "mcp.add")) {
        onMcpAdd();
    } else if (std.mem.eql(u8, action, "mcp.secret")) {
        onMcpSecret();
    } else if (std.mem.startsWith(u8, action, "mcp.remove.")) {
        const i = parseIndex(action["mcp.remove.".len..]) orelse return;
        _ = link.send(.{ .mcp_remove = .{ .server = @intCast(i) } });
    } else if (std.mem.startsWith(u8, action, "mcp.exposure.")) {
        const i = parseIndex(action["mcp.exposure.".len..]) orelse return;
        const chosen = r.Rcombo_box_get_selected(sender);
        if (i >= mirror.mcp.len or chosen < 0 or chosen > 2) return;
        // (the row is rebuilt with what the server says: no change, no message)
        if (chosen != @intFromEnum(mirror.mcp[i].exposure)) _ = link.send(.{ .mcp_exposure = .{ .server = @intCast(i), .exposure = @enumFromInt(chosen) } });
    } else if (std.mem.startsWith(u8, action, "mcp.toggle.")) {
        const i = parseIndex(action["mcp.toggle.".len..]) orelse return;
        _ = link.send(.{ .mcp_set = .{ .server = @intCast(i), .enabled = r.Rcheckbox_is_checked(sender) != 0 } });
    }
}

// ---------------------------------------------------------------------------
//  Demo (AGENT_DEMO): plays the user, for screenshots
//  AGENT_DEMO_OPEN=1: tool calls are shown open.
// ---------------------------------------------------------------------------

var demo_mode: ?[]const u8 = null;
var demo_model: ?[]const u8 = null;
var demo_prompt: []const u8 = "The build fails after upgrading Zig. Can you find the bug and fix it?";
var demo_prompt_pending = false;
/// Answers the questions / approvals by itself.
var demo_auto = false;
/// perm3: denies, with instructions.
var demo_deny = false;
var demo_approvals: u32 = 0;
var demo_open_tools = false;

var demo_slash_step: u32 = 0;

fn onDemoSlash(timer: r.Rid, _: ?*anyopaque) callconv(.c) void {
    demo_slash_step += 1;
    r.Rwidget_focus(w_prompt);
    switch (demo_slash_step) {
        1 => {
            requestSkills();
            r.Rtext_editor_set_text(w_prompt, "/");
            r.Rtext_editor_set_cursor(w_prompt, 0, 1);
            r.Rtext_editor_show_completions(w_prompt);
            std.log.info("demo slash: / shown", .{});
        },
        3 => {
            r.Rtext_editor_set_text(w_prompt, "/me");
            r.Rtext_editor_set_cursor(w_prompt, 0, 3);
            r.Rtext_editor_show_completions(w_prompt);
            std.log.info("demo slash: /me shown", .{});
        },
        5 => r.Rtimer_destroy(timer),
        else => {},
    }
}

fn onDemoQueueEdit(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    if (c.queue.len == 0) {
        std.log.info("demo queue-edit: nothing queued", .{});
        return;
    }
    onOtherAction(r.R_INVALID_ID, fmtZ("queue.edit.{d}", .{c.queue[0].id}), null);
    std.log.info("demo queue-edit: done", .{});
}

fn startDemo() void {
    const v = demo_mode orelse return;
    // the scripted demos play the mock (AGENT_DEMO_MODEL to pick another)
    selectModel(if (demo_model) |name| modelIndex(name) orelse 0 else 0);
    demo_mode = null; // once
    // mcp-panel: only shows the MCP panel
    if (std.mem.eql(u8, v, "mcp-panel")) {
        showPanel(1);
        return;
    }
    // slash: "/" then "/me" in the prompt, the proposals shown each time (as
    // typing them would); log lines "demo slash: ..." say when to capture
    if (std.mem.eql(u8, v, "slash")) {
        _ = r.Rtimer_create(1.0, r.R_TRUE, onDemoSlash, null);
        return;
    }
    // queue-edit: Edit on the first queued message (its text and images go
    // back to the prompt box); log line "demo queue-edit: done"
    if (std.mem.eql(u8, v, "queue-edit")) {
        _ = r.Rtimer_create(2.0, r.R_FALSE, onDemoQueueEdit, null);
        return;
    }
    // running: only shows the Running panel
    if (std.mem.eql(u8, v, "running")) {
        showPanel(6);
        return;
    }
    // board: the board of every chat at work, waiting, or finished
    if (std.mem.eql(u8, v, "board")) {
        showBoard();
        return;
    }
    // board-allow: the board, then the Allow of the first card that has one
    // (its button's handler, as a click), logged
    if (std.mem.eql(u8, v, "board-allow")) {
        showBoard();
        _ = r.Rtimer_create(2.0, r.R_FALSE, onDemoBoardAllow, null);
        return;
    }
    // workbuddy: seed an inbox item, goal, routine, open the Board & Tools panel
    if (std.mem.eql(u8, v, "workbuddy")) {
        _ = link.send(.{ .inbox_send = .{ .target_workspace = 0, .subject = "Review Q2 roadmap", .body = "Check backend timeout reduction & Teams bridge scope.", .priority = .high } });
        _ = link.send(.{ .goal_create = .{ .title = "Ship WorkBuddy UI", .summary = "Full Raven UI for Inbox, Goals, Lifecycle, Toolbox & Alerts" } });
        _ = link.send(.{ .routine_set = .{ .id = 0, .name = "Morning Briefing", .kind = .briefing, .mode = .observe, .every_hours = 24 } });
        showBoard();
        showPanel(7);
        std.log.info("demo workbuddy: seeded and opened board + tools panel", .{});
        return;
    }
    // edit-name: the edit bar of the chat on screen (its title and name)
    if (std.mem.eql(u8, v, "edit-name")) {
        onEditToggle(0, null, null);
        return;
    }
    // perm-panel: only shows the Permissions panel (of the chat on screen)
    if (std.mem.eql(u8, v, "perm-panel")) {
        showPanel(2);
        return;
    }
    // edit: the edit bar of the chat on screen, armed to delete it
    // clicks: the handlers of the buttons and rows, one after the other (as
    // a user would click them), logged; the last state stays on screen
    if (std.mem.eql(u8, v, "clicks")) {
        _ = r.Rtimer_create(0.8, r.R_TRUE, onDemoClick, null);
        return;
    }
    // files: the Files page on each host, by the handlers behind its buttons
    if (std.mem.eql(u8, v, "files")) {
        showSidePage(true);
        _ = r.Rtimer_create(2.0, r.R_TRUE, onDemoFiles, null);
        return;
    }
    // tasks: the Tasks panel of the first chat that has some, a task shown
    if (std.mem.eql(u8, v, "tasks")) {
        // (the chat on screen when it has some: AGENT_OPEN_CHAT)
        const here = if (cur) |k| k.tasks.items.len + k.watches.items.len > 0 else false;
        if (!here) for (mirror.workspaces.items) |ws| for (ws.chats.items) |k| {
            if (k.tasks.items.len + k.watches.items.len > 0) {
                openChat(k);
                break;
            }
        };
        showPanel(4);
        _ = r.Rtimer_create(1.5, r.R_TRUE, onDemoTasks, null);
        return;
    }
    // memory: two notes saved as the user, the Memory panel, then a note's
    // edit form (log lines "demo memory: ..." say when to capture)
    if (std.mem.eql(u8, v, "memory")) {
        if (cur) |c| {
            _ = link.send(.{ .memory_put = .{ .workspace = c.workspace, .scope = "user", .name = "prefers-short-answers", .description = "Wants answers without a closing summary", .body = "Why: said so twice on 2026-11-10." } });
            _ = link.send(.{ .memory_put = .{ .workspace = c.workspace, .scope = "project", .name = "tests-fast-flag", .description = "Run tests with `zig build test -Dfast`; the full suite takes 9 minutes" } });
        }
        showPanel(5);
        _ = r.Rtimer_create(2.0, r.R_TRUE, onDemoMemory, null);
        return;
    }
    if (std.mem.eql(u8, v, "edit")) {
        onEditToggle(0, null, null);
        onEditChatDelete(0, null, null);
        return;
    }
    if (std.mem.eql(u8, v, "mcp")) {
        _ = link.send(.{ .mcp_set = .{ .server = 1, .enabled = false } }); // shell: its tool calls fail
        showPanel(1);
    }
    // ask: questions wait for the user; ask2: answered by the demo
    if (std.mem.startsWith(u8, v, "ask")) {
        demo_prompt = "Add a settings page to the app.";
        demo_auto = std.mem.eql(u8, v, "ask2");
    }
    // perm: the first tool call waits for approval; perm2: approved by the demo
    if (std.mem.eql(u8, v, "perm2")) {
        demo_auto = true;
        showPanel(2);
    }
    // stream (with AGENT_DEMO_REPEAT): approvals and questions answered by the demo
    if (std.mem.eql(u8, v, "stream")) demo_auto = true;
    if (std.mem.eql(u8, v, "perm3")) {
        demo_auto = true;
        demo_deny = true;
    }
    if (!std.mem.eql(u8, v, "idle")) {
        demo_prompt_pending = true;
        newChat(cur.?.workspace);
    }
}

var demo_click: usize = 0;

fn onDemoBoardAllow(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    for (mirror.workspaces.items) |ws| for (ws.chats.items) |c| {
        if (c.run.phase != .waiting_approval) continue;
        const index = c.glance_approve orelse continue;
        std.log.info("demo board: Allow on chat {d}, call {d}", .{ c.id, index });
        onOtherAction(0, fmtZ("board.allow.{d}.{d}", .{ c.id, index }), null);
        return;
    };
    std.log.info("demo board: no card to allow", .{});
}

/// One "click" of AGENT_DEMO=clicks per tick (the same handlers as the mouse).
fn onDemoClick(timer: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    const ws_id = c.workspace;
    demo_click += 1;
    const step = demo_click;
    std.log.info("demo click {d}", .{step});
    switch (step) {
        1 => onPanelMcp(0, null, null),
        2 => onPanelPerm(0, null, null),
        3 => onPanelUsage(0, null, null),
        4 => onNavPrev(0, null, null),
        5 => onNavNext(0, null, null),
        6 => onOtherAction(0, fmtZ("ws.toggle.{d}", .{ws_id}), null), // fold
        7 => onOtherAction(0, fmtZ("ws.toggle.{d}", .{ws_id}), null), // unfold
        8 => {
            // a finished thinking block, opened (if the chat has one)
            for (c.messages.items, 0..) |m, i| if (m == .thinking and m.thinking.done) {
                onOtherAction(0, fmtZ("think.toggle.{d}", .{i}), null);
                break;
            };
        },
        9 => {
            // the permission mode: ask for everything, then back
            r.Rcombo_box_set_selected(w_perm_mode, 2);
            onOtherAction(0, "perm.mode", null);
        },
        10 => onEditToggle(0, null, null),
        11 => {
            // another chat of the workspace, if any, and back
            if (mirror.workspace(ws_id)) |ws| for (ws.chats.items) |k| if (k != c) {
                openChat(k);
                break;
            };
        },
        // the tray menu: notifications off, on again, a chat from the tray, Show
        12 => {
            onTrayItem(0, @ptrFromInt(@intFromEnum(TrayAction.notifications)));
            std.log.info("tray: notifications {}", .{prefs.value.notifications});
        },
        13 => {
            onTrayItem(0, @ptrFromInt(@intFromEnum(TrayAction.notifications)));
            std.log.info("tray: notifications {}", .{prefs.value.notifications});
        },
        14 => {
            // another chat than the one on screen
            if (mirror.workspace(ws_id)) |ws| for (ws.chats.items) |k| if (k != c) {
                onTrayItem(0, @ptrFromInt(chat_base + k.id));
                std.log.info("tray: chat {d} asked, on screen: {d}", .{ k.id, cur.?.id });
                break;
            };
        },
        15 => onTrayItem(0, @ptrFromInt(@intFromEnum(TrayAction.show))),
        else => {
            std.log.info("demo clicks: done", .{});
            r.Rtimer_destroy(timer);
        },
    }
}

// AGENT_DEMO=files: for each host of the "whose files" choice, what the Files
// page's buttons do, without a mouse (no window needs the focus), logged as
// "demo files: ...". Only inside a folder it makes itself (agent-demo), which
// it deletes: nothing of the host's is changed. An outside program may take
// its screenshots at the "shot" lines (a tick lasts 2 s).
var demo_tasks_step: u32 = 0;

var demo_memory_step: u32 = 0;

fn onDemoMemory(timer: r.Rid, _: ?*anyopaque) callconv(.c) void {
    demo_memory_step += 1;
    switch (demo_memory_step) {
        1 => std.log.info("demo memory: list shown, {d} notes", .{if (mem_list) |l| l.notes.len else 0}),
        2 => {
            memoryEdit(0);
            std.log.info("demo memory: edit form", .{});
        },
        3 => {
            memoryReview();
            std.log.info("demo memory: review asked", .{});
        },
        4 => std.log.info("demo memory: review chat {d}, {d} messages", .{ if (cur) |c| c.id else 0, if (cur) |c| c.messages.items.len else 0 }),
        else => {
            std.log.info("demo memory: done", .{});
            r.Rtimer_destroy(timer);
        },
    }
}

fn onDemoTasks(timer: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    demo_tasks_step += 1;
    switch (demo_tasks_step) {
        1 => if (c.watches.items.len > 0) watchView(c.watches.items[0].id) else if (c.tasks.items.len > 0) {
            // (a running one when there is: its input box shows)
            var pick = c.tasks.items[0].id;
            for (c.tasks.items) |t| if (t.state == .running) {
                pick = t.id;
            };
            taskView(pick);
        },
        2 => {
            std.log.info("demo files: tasks: {d} in chat {d}, {d} running, auto {}, watches {d}, active {d}", .{ c.tasks.items.len, c.id, c.runningTasks(), c.tasks_auto, c.watches.items.len, c.activeWatches() });
            std.log.info("demo files: shot tasks", .{});
        },
        3 => {},
        else => {
            std.log.info("demo files: done", .{});
            r.Rtimer_destroy(timer);
        },
    }
}

var demo_files_place: c_int = 0;
var demo_files_step: u32 = 0;
var demo_tmp: []const u8 = ".";
const demo_dir = "agent-demo";

fn demoNode(path: []const u8) ?FileNode {
    for (file_nodes.items) |n| if (std.mem.eql(u8, n.path, path) and r.Rtree_table_is_node_valid(w_files_tree, n.item) != 0) return n;
    return null;
}

fn demoTree(what: []const u8) void {
    var names: std.ArrayList(u8) = .empty;
    for (file_nodes.items) |n| {
        if (r.Rtree_table_is_node_valid(w_files_tree, n.item) == 0) continue;
        names.print(tmp, "{s}{s} ", .{ n.path, if (n.is_dir) "/" else "" }) catch {};
    }
    std.log.info("demo files: {s}: tree: {s}", .{ what, names.items });
}

fn demoLocal(name: []const u8) []const u8 {
    return std.fmt.allocPrint(gpa, "{s}{c}agent-demo-{s}", .{ demo_tmp, std.fs.path.sep, name }) catch "";
}

/// The tab on screen.
fn demoTab(host: []const u8) ?*OpenFile {
    const id = active_file orelse {
        std.log.err("demo files: {s}: no tab", .{host});
        return null;
    };
    return fileById(id);
}

/// As typing: the new text, and what the editor's change callback does (it
/// does not fire when the text is set from code).
fn demoType(f: *OpenFile, text: [:0]const u8) void {
    r.Rtext_editor_set_text(f.view, text);
    onEditorChanged(f.view, @ptrFromInt(f.id));
}

fn onDemoFiles(timer: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const combo = find("files.place");
    if (demo_files_step == 0) {
        demo_files_place += 1;
        if (demo_files_place >= r.Rcombo_box_get_item_count(combo)) {
            r.Rcombo_box_set_selected(combo, 0);
            onFilesPlace();
            std.log.info("demo files: done", .{});
            r.Rtimer_destroy(timer);
            return;
        }
    }
    demo_files_step += 1;
    const label = if (r.Rcombo_box_get_item_text(combo, demo_files_place)) |t| std.mem.span(t) else "?";
    const host = label[(std.mem.indexOf(u8, label, ": ") orelse 0) + @as(usize, if (std.mem.indexOf(u8, label, ": ") != null) 2 else 0)..];
    const note = comptime demo_dir ++ "/note.txt";
    const renamed = comptime demo_dir ++ "/renamed.txt";
    const place = files_ws;
    switch (demo_files_step) {
        1 => {
            // the choice above the tree
            r.Rcombo_box_set_selected(combo, demo_files_place);
            onFilesPlace();
            std.log.info("demo files: chose {s}: {s}", .{ label, std.mem.span(r.Rlabel_get_text(w_files_where) orelse "") });
        },
        2 => {
            demoTree(host);
            // New folder, Upload
            const local = demoLocal("up.txt");
            std.Io.Dir.cwd().writeFile(io_global, .{ .sub_path = local, .data = "uploaded by AGENT_DEMO=files\n" }) catch |err| std.log.err("demo files: {s}: {t}", .{ local, err });
            _ = files.submit(.{ .kind = .mkdir, .workspace = place, .path = demo_dir });
            _ = files.submit(.{ .kind = .upload, .workspace = place, .path = note, .other = local });
        },
        3 => {
            // read again; the folder opened (as a click on its arrow)
            listFolder(null);
        },
        4 => {
            demoTree(host);
            if (demoNode(demo_dir)) |n| r.Rtree_table_set_expanded(w_files_tree, n.item, r.R_TRUE) else std.log.err("demo files: {s}: no {s} in the tree", .{ host, demo_dir });
        },
        5 => {
            demoTree(host);
            // a double click on the file: an editor tab
            if (demoNode(note)) |n| openFileTab(n) else std.log.err("demo files: {s}: no {s} in the tree", .{ host, note });
            std.log.info("demo files: shot {s}-tree", .{host});
        },
        6 => {
            const f = demoTab(host) orelse return;
            const text = std.mem.span(r.Rtext_editor_get_text(f.view) orelse "");
            std.log.info("demo files: {s}: the editor has {d} bytes: {s}", .{ host, text.len, std.mem.trim(u8, text, "\r\n") });
            demoType(f, fmtZ("{s}edited in the editor\n", .{text}));
            std.log.info("demo files: {s}: typed: dirty {}", .{ host, f.dirty });
            saveActive(false);
        },
        7 => {
            const f = demoTab(host) orelse return;
            std.log.info("demo files: {s}: saved: dirty {} conflict {} saving {}", .{ host, f.dirty, f.conflict, f.saving });
            std.log.info("demo files: shot {s}-editor", .{host});
            // Download: what the save left on the host
            _ = files.submit(.{ .kind = .download, .workspace = place, .path = note, .other = demoLocal("back.txt") });
        },
        8 => {
            const back = std.Io.Dir.cwd().readFileAlloc(io_global, demoLocal("back.txt"), tmp, .limited(4096)) catch "(no file)";
            std.log.info("demo files: {s}: downloaded back: {s}", .{ host, std.mem.trim(u8, back, "\r\n") });
            // the file changes on the host: the tab reads it again by itself
            _ = files.submit(.{ .kind = .write, .workspace = place, .path = note, .data = "changed on the server\n", .force = true });
        },
        9 => {},
        10 => {
            const f = demoTab(host) orelse return;
            const text = std.mem.span(r.Rtext_editor_get_text(f.view) orelse "");
            std.log.info("demo files: {s}: reloaded by itself: {s}", .{ host, std.mem.trim(u8, text, "\r\n") });
            // unsaved changes, and it changes on the host again: the bar
            demoType(f, fmtZ("{s}my unsaved line\n", .{text}));
            _ = files.submit(.{ .kind = .write, .workspace = place, .path = note, .data = "changed on the server again\n", .force = true });
        },
        11 => {},
        12 => {
            const f = demoTab(host) orelse return;
            const text = std.mem.span(r.Rtext_editor_get_text(f.view) orelse "");
            std.log.info("demo files: {s}: changed under my edits: conflict {} dirty {}, the editor keeps: {s}", .{ host, f.conflict, f.dirty, std.mem.trim(u8, text, "\r\n") });
            std.log.info("demo files: shot {s}-conflict", .{host});
        },
        13 => {
            if (active_file) |id| closeFileTab(id, true);
            // Rename, Compress
            _ = files.submit(.{ .kind = .move, .workspace = place, .path = note, .other = renamed });
        },
        14 => {
            _ = files.submit(.{ .kind = .archive, .workspace = place, .path = demo_dir ++ "/a.tar.gz", .other = "tar.gz", .data = renamed ++ "\n" });
        },
        15 => {
            // Extract here
            _ = files.submit(.{ .kind = .extract, .workspace = place, .path = demo_dir ++ "/a.tar.gz", .other = demo_dir ++ "/a" });
        },
        16 => {
            _ = files.submit(.{ .kind = .download, .workspace = place, .path = demo_dir ++ "/a/renamed.txt", .other = demoLocal("extracted.txt") });
            demoTree(host);
            std.log.info("demo files: shot {s}-after", .{host});
        },
        17 => {
            const back = std.Io.Dir.cwd().readFileAlloc(io_global, demoLocal("extracted.txt"), tmp, .limited(4096)) catch "(no file)";
            std.log.info("demo files: {s}: extracted: {s}", .{ host, std.mem.trim(u8, back, "\r\n") });
            // Delete: all it made
            _ = files.submit(.{ .kind = .delete, .workspace = place, .path = demo_dir, .recursive = true });
        },
        else => {
            demoTree(host);
            for ([_][]const u8{ "up.txt", "back.txt", "extracted.txt" }) |n| std.Io.Dir.cwd().deleteFile(io_global, demoLocal(n)) catch {};
            demo_files_step = 0;
        },
    }
}

/// AGENT_DEMO_JUMP=k: one second after the first chat opened, the prompt
/// navigator jumps to prompt k (measuring far jumps in long chats).
var demo_jump: ?usize = null;

fn onDemoJump(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const k = demo_jump orelse return;
    demo_jump = null;
    std.log.info("demo jump to prompt {d}", .{k});
    jumpToPrompt(k);
}

fn onDemo(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    _ = sendPrompt(cur orelse return, demo_prompt, &.{});
    if (demo_repeat > 0) _ = r.Rtimer_create(1.0, r.R_TRUE, onDemoRepeat, null);
}

/// AGENT_DEMO_REPEAT=n: the demo prompt again once the chat is idle, n times
/// (streams many answers: measuring the UI's memory over a long session).
var demo_repeat: u32 = 0;

fn onDemoRepeat(timer: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    if (c.run.phase.busy()) return;
    if (demo_repeat == 0) {
        std.log.info("demo repeat: done", .{});
        r.Rtimer_destroy(timer);
        return;
    }
    demo_repeat -= 1;
    std.log.info("demo repeat: {d} left", .{demo_repeat});
    _ = sendPrompt(c, demo_prompt, &.{});
}

/// The index of the tool call that waits for approval in the chat on screen.
fn pendingTool() ?usize {
    const c = cur orelse return null;
    var i = c.messages.items.len;
    while (i > 0) {
        i -= 1;
        const m = c.messages.items[i];
        if (m == .tool and m.tool.approval == .pending) return i;
    }
    return null;
}

/// perm2: the first approval adds a rule, the next ones allow once.
/// perm3: denies, with instructions for the agent.
fn onDemoApprove(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const index = pendingTool() orelse return;
    demo_approvals += 1;
    if (demo_deny) {
        if (vlRow(index)) |row| {
            const input = r.Rwidget_find(row, "feedback");
            if (input != r.R_INVALID_ID) r.Rtext_input_set_text(input, "Don't build the whole project, run only `zig build test` for the agent module.");
        }
        onPermission(index, .deny);
        return;
    }
    onPermission(index, if (demo_approvals == 1) .always else .allow);
}

fn onDemoAnswer(_: r.Rid, _: ?*anyopaque) callconv(.c) void {
    const c = cur orelse return;
    var a: ?*types.Ask = null;
    for (c.messages.items) |m| {
        if (m == .ask and m.ask.state == .pending) a = m.ask;
    }
    const ask = a orelse return;
    onAskOption(ask.id, 0, "0");
    onAskOption(ask.id, 1, "1");
    onAskOption(ask.id, 1, "2");
    r.Rtext_input_set_text(find(fmtZ("{s}.input", .{qid(ask, 2)})), "D:\\code\\somezigGUI\\settings.json");
    onAskSubmit(ask.id);
}

// ---------------------------------------------------------------------------
//  Start
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) void {
    // (leak check: the same arena, its blocks counted)
    var counted: std.heap.ArenaAllocator = .init(heap.gpa);
    gpa = if (heap.leak_check) counted.allocator() else init.arena.allocator();
    heap.start(init.io, init.environ_map);
    logfile.open(gpa, init.io, init.environ_map);
    std.log.info("agent_studio started (log: {s})", .{logfile.path});
    const status: u8 = if (run(init)) 0 else |err| blk: {
        std.log.err("agent_studio failed: {t}", .{err});
        break :blk 1;
    };
    std.log.info("agent_studio closed", .{});
    logfile.close();
    // Exit now: returning from main would wait for the background tasks to
    // end, and the WebSocket reader never does (it blocks in a read of the
    // socket): the window was gone but the process stayed.
    std.process.exit(status);
}

fn run(init: std.process.Init) !void {
    mirror = .init(gpa);
    // the messages of the chats it shows only (the server sends them on demand)
    mirror.lazy = true;
    drafts = .init(gpa, init.io, init.environ_map);
    prefs.load(gpa, init.io, init.environ_map);
    const server = init.environ_map.get("AGENT_SERVER") orelse "ws://127.0.0.1:8787";
    link = try Link.open(gpa, init.io, server, init.environ_map.get("AGENT_TOKEN") orelse "", init.environ_map);
    io_global = init.io;
    // the Files panel: the server's workspaces' folders (or our own, in-process)
    files.init(init.io, server, init.environ_map.get("AGENT_TOKEN") orelse "", init.environ_map);

    r.Rapp_set_id("agent-studio");
    if (r.Rinit(r.R_BACKEND_VULKAN) == 0) {
        std.log.err("Rinit failed (no Vulkan?)", .{});
        return;
    }
    defer r.Rshutdown();
    started_at = r.Rget_time();
    md_langs.register();

    if (r.Rxml_register_widgets(widgets_xml, widgets_xml.len) == 0) {
        std.log.err("could not read widgets.xml", .{});
        return;
    }
    window = r.Rwindow_create_from_xml(ui_xml, ui_xml.len);
    if (window == r.R_INVALID_ID) {
        std.log.err("could not create the window from ui.xml", .{});
        return error.WindowFailed;
    }
    r.Rwindow_set_close_callback(window, onCloseWindow, null);
    if (prefs.value.global_hotkey) hotkey.start();
    setupTray();
    r.Rnotification_set_callback(onNotificationEvent, null);

    w_sidebar = find("sidebar.list");
    w_list = find("chat.list");
    w_scroll = find("chat.scroll");
    w_title = find("chat.title");
    w_subtitle = find("chat.subtitle");
    w_status = find("status");
    w_status_pill = find("status.pill");
    w_prompt = find("prompt");
    w_hint = find("keys.hint");
    w_hint_box = find("keys.hint.box");
    r.Rwidget_set_event_callback(w_prompt, onPromptKey, null);
    r.Rtext_editor_set_completion_callback(w_prompt, onPromptComplete, null);
    r.Rtext_editor_set_spell_check(w_prompt, @intFromBool(prefs.value.spell_check));
    w_strip = find("attach.strip");
    w_sidebar_box = find("sidebar");
    w_sidebar_handle = find("sidebar.handle");
    r.Rwidget_set_event_callback(w_sidebar_handle, onSidebarHandle, null);
    r.Rwindow_set_event_hook(window, onWindowEvent, null);
    w_side_pages = find("side.pages");
    w_tab_chats = find("tab.chats");
    w_tab_files = find("tab.files");
    r.Rtext_editor_set_read_only(find("tasks.output"), r.R_TRUE);
    w_files_tree = find("files.tree");
    w_files_where = find("files.where");
    w_transfers = find("files.transfers");
    r.Rtable_set_multi_select(w_files_tree, r.R_TRUE);
    r.Rtable_set_activated_callback(w_files_tree, onFilesActivated, null);
    r.Rtree_table_set_expanded_callback(w_files_tree, onFilesExpanded, null);
    r.Rwidget_set_event_callback(w_files_tree, onFilesMouseEvent, null);
    r.Rwidget_set_drop_callback(w_files_tree, onFilesDrop, null);
    w_run_tree = find("run.tree");
    if (w_run_tree != r.R_INVALID_ID) {
        r.Rtable_set_activated_callback(w_run_tree, onRunActivated, null);
        r.Rwidget_set_event_callback(w_run_tree, onRunMouse, null);
    }
    w_center_pages = find("center.pages");
    w_center_tabs = find("center.tabs");
    w_center_tabs_box = find("center.tabs.box");
    w_ed_views = find("ed.views");
    w_ed_conflict = find("ed.conflict");
    applySidebar();
    // image files dropped on the window: attached
    r.Rwindow_set_drop_callback(window, onDrop, null);
    showKeyHints();
    w_send = find("btn.send");
    w_stop = find("btn.stop");
    w_model = find("model");
    w_thinking = find("thinking");
    w_perm_mode = find("perm.mode");
    w_nav = find("nav.rail");
    w_btn_mcp = find("btn.mcp");
    w_panel = find("panel");
    w_panel_sep = find("panel.sep");
    w_panel_pages = find("panel.pages");
    // the SSH form: the fields of its first way to log in (password)
    sshAuthChanged();
    // the search filters as it is typed (OnChanged fires on Enter only)
    r.Rtext_input_set_changed_callback(find("ssh.search"), onSshSearch, null);
    w_palette = build("<PalettePopup/>");
    if (w_palette != r.R_INVALID_ID) {
        const pq = r.Rwidget_find(w_palette, "palette.query");
        if (pq != r.R_INVALID_ID) r.Rtext_input_set_changed_callback(pq, onPaletteChanged, null);
    }
    w_panel_title = find("panel.title");
    w_edit = find("edit.bar");
    r.Rwidget_set_visibility(w_edit, r.R_COLLAPSED);

    r.Raction_bind("chat.send", onSend, null);
    r.Raction_bind("chat.stop", onStop, null);
    r.Raction_bind("chat.new", onNewChat, null);
    r.Raction_bind("sidebar.toggle", onSidebarToggle, null);
    r.Raction_bind("side.chats", onSideChats, null);
    r.Raction_bind("side.files", onSideFiles, null);
    r.Raction_bind("files.upload", onFilesUpload, null);
    r.Raction_bind("files.mkdir", onFilesMkdir, null);
    r.Raction_bind("files.refresh", onFilesRefresh, null);
    r.Raction_bind("ed.save", onEdSave, null);
    r.Raction_bind("ed.reload", onEdReload, null);
    r.Raction_bind("ed.overwrite", onEdOverwrite, null);
    r.Raction_bind("ws.new", onNewWorkspace, null);
    r.Raction_bind("prompt.attach", onAttach, null);
    r.Raction_bind("model.changed", onModelChanged, null);
    r.Raction_bind("nav.prev", onNavPrev, null);
    r.Raction_bind("nav.next", onNavNext, null);
    r.Raction_bind("panel.usage", onPanelUsage, null);
    r.Raction_bind("panel.mcp", onPanelMcp, null);
    r.Raction_bind("panel.ssh", onPanelSsh, null);
    r.Raction_bind("panel.tasks", onPanelTasks, null);
    r.Raction_bind("panel.memory", onPanelMemory, null);
    r.Raction_bind("panel.running", onPanelRunning, null);
    r.Raction_bind("panel.tools", onPanelTools, null);
    r.Raction_bind("queue.now", onQueueNow, null);
    r.Raction_bind("chat.companion", onCompanion, null);
    r.Raction_bind("wt.create", onWtCreate, null);
    r.Raction_bind("wt.diff", onWtDiff, null);
    r.Raction_bind("wt.update", onWtUpdate, null);
    r.Raction_bind("wt.merge", onWtMerge, null);
    r.Raction_bind("wt.discard", onWtDiscard, null);
    r.Raction_bind("wt.bring", onWtBring, null);
    r.Raction_bind("wt.pr", onWtPr, null);
    r.Raction_bind("panel.close", onPanelClose, null);
    r.Raction_bind("panel.perm", onPanelPerm, null);
    r.Raction_bind("edit.toggle", onEditToggle, null);
    r.Raction_bind("edit.chat.rename", onEditChatRename, null);
    r.Raction_bind("edit.chat.move", onEditChatMove, null);
    r.Raction_bind("edit.chat.delete", onEditChatDelete, null);
    r.Raction_bind("edit.ws.save", onEditWsSave, null);
    r.Raction_bind("edit.ws.browse", onEditWsBrowse, null);
    r.Raction_bind("edit.ws.meta.save", onEditWsMetaSave, null);
    r.Raction_bind("edit.ws.archive", onEditWsArchive, null);
    r.Raction_bind("edit.ws.spinoff", onEditWsSpinoff, null);
    r.Raction_bind("edit.ws.delete", onEditWsDelete, null);
    r.Raction_bind("edit.m.save", onEditMasterSave, null);
    r.Raction_bind("ws.new.master", onNewMaster, null);
    r.Raction_bind("ws.new.topic", onNewTopic, null);
    r.Raction_bind("ws.archived.toggle", onArchivedToggle, null);
    r.Raction_bind("debug.inspector", onInspector, null);
    r.Raction_set_default_handler(onOtherAction, null);

    buildUsageGrid();
    // the built-in models until the server's hello says which it has
    r.Rcombo_box_clear_items(w_model);
    fillModels("claude-opus-5-5");
    demo_mode = init.environ_map.get("AGENT_DEMO");
    demo_tmp = init.environ_map.get("TEMP") orelse init.environ_map.get("TMP") orelse ".";
    // the chat to open first (screenshots, scripts)
    if (init.environ_map.get("AGENT_OPEN_CHAT")) |v| want_chat = std.fmt.parseInt(u32, v, 10) catch null;
    demo_model = init.environ_map.get("AGENT_DEMO_MODEL");
    demo_open_tools = init.environ_map.get("AGENT_DEMO_OPEN") != null;
    if (init.environ_map.get("AGENT_DEMO_PROMPT")) |text| demo_prompt = text;
    vl_debug = init.environ_map.get("AGENT_DEBUG_VLIST") != null;
    if (init.environ_map.get("AGENT_DEMO_JUMP")) |v| demo_jump = std.fmt.parseInt(usize, v, 10) catch null;
    if (init.environ_map.get("AGENT_DEMO_REPEAT")) |v| demo_repeat = std.fmt.parseInt(u32, v, 10) catch 0;

    // the server's hello comes first; onHello subscribes
    _ = r.Rtimer_create(0.03, r.R_TRUE, onPoll, null);
    _ = r.Rtimer_create(0.25, r.R_TRUE, onNavPoll, null);
    r.Rwidget_focus(w_prompt);

    _ = r.Rtimer_create(5.0, r.R_TRUE, onDraftTimer, null);

    while (r.Rwait_frame(-1.0) != 0) {}
    drafts.save();
}
