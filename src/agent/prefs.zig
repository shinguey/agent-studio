//! The UI's own settings, kept in %LOCALAPPDATA%\AgentStudio\ui.json (beside
//! the log and the drafts). Settings of the agent itself live in the server.

const std = @import("std");
const Io = std.Io;

pub const Prefs = struct {
    /// Desktop notifications when a chat finishes or waits for the user.
    notifications: bool = true,
    /// The prompt box: Enter sends and Shift+Enter starts a new line (as in
    /// Claude and ChatGPT); false: Enter starts a new line, Ctrl+Enter sends.
    enter_sends: bool = true,
    /// The chat on screen when the app closed, and the server's log it is in
    /// (Hello.log_id: in another log the same id is another chat).
    last_chat: u32 = 0,
    last_log: []const u8 = "",
    /// The sidebar (workspaces, chats): hidden (Ctrl+B), and its width.
    sidebar_hidden: bool = false,
    sidebar_width: f32 = 260,
    /// Register a system-wide Windows hotkey (Alt+Shift+Space) to summon Entrance.
    global_hotkey: bool = true,
    /// Open Entrance lobby by default when no previous chat is restored.
    entrance_default: bool = true,
    /// Native OS spell checking in the prose prompt box.
    spell_check: bool = true,
};

pub var value: Prefs = .{};
var path: []const u8 = "";
var io: Io = undefined;
var gpa: std.mem.Allocator = undefined;

pub fn load(gpa_: std.mem.Allocator, io_: Io, environ: *const std.process.Environ.Map) void {
    gpa = gpa_;
    io = io_;
    path = if (environ.get("LOCALAPPDATA")) |base|
        std.fs.path.join(gpa, &.{ base, "AgentStudio", "ui.json" }) catch ""
    else
        "ui.json";
    if (path.len == 0) return;
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
        if (err != error.FileNotFound) std.log.warn("settings: cannot read {s}: {t}", .{ path, err });
        return;
    };
    value = std.json.parseFromSliceLeaky(Prefs, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        std.log.warn("settings: {s} is not valid ({t}); using the defaults", .{ path, err });
        return;
    };
}

pub fn save() void {
    if (path.len == 0) return;
    const json = std.json.Stringify.valueAlloc(gpa, value, .{ .whitespace = .indent_1 }) catch return;
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch {};
    const tmp = std.fmt.allocPrint(gpa, "{s}.new", .{path}) catch return;
    const f = cwd.createFile(io, tmp, .{}) catch |err| {
        std.log.warn("settings: cannot write {s}: {t}", .{ tmp, err });
        return;
    };
    f.writeStreamingAll(io, json) catch |err| {
        f.close(io);
        std.log.warn("settings: cannot write {s}: {t}", .{ tmp, err });
        return;
    };
    f.close(io);
    cwd.rename(tmp, cwd, path, io) catch |err| std.log.warn("settings: cannot replace {s}: {t}", .{ path, err });
}
