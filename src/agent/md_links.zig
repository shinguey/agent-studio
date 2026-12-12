//! What a link clicked in a Markdown label means: Raven itself only opens
//! web and mail addresses, but an LLM also links files, as `D:\x\a.md`,
//! `file:///D:/x/a.md`, or relative to the workspace (`src/a.zig:42`).
//! Pure: the caller says which paths exist and does the opening.

const std = @import("std");

pub const Target = union(enum) {
    /// http, https, mailto: the system's browser or mail program
    web,
    /// `action:NAME`: a Raven action
    action: []const u8,
    /// a local path (backslashes), maybe not existing (`exists` said no)
    path: []const u8,
    /// another scheme, or a relative path with no workspace folder
    none,
};

/// `exists(path)`: whether `path` is on this computer.
/// `root`: the workspace folder relative paths are in ("": none).
pub fn resolve(a: std.mem.Allocator, url: []const u8, root: []const u8, exists: *const fn ([]const u8) bool) !Target {
    if (url.len == 0) return .none;
    if (std.ascii.startsWithIgnoreCase(url, "action:")) return if (url.len > 7) .{ .action = url[7..] } else .none;
    if (std.ascii.startsWithIgnoreCase(url, "http://") or std.ascii.startsWithIgnoreCase(url, "https://") or std.ascii.startsWithIgnoreCase(url, "mailto:")) return .web;

    var p = url;
    var is_file_url = false;
    if (std.ascii.startsWithIgnoreCase(p, "file:")) {
        p = p[5..];
        is_file_url = true;
        if (std.mem.startsWith(u8, p, "///")) {
            p = p[3..]; // file:///D:/x
        } else if (std.mem.startsWith(u8, p, "//localhost/")) {
            p = p["//localhost/".len..];
        } else if (std.mem.startsWith(u8, p, "//")) {
            p = try std.fmt.allocPrint(a, "\\\\{s}", .{p[2..]}); // file://server/share
        }
    } else if (hasScheme(p)) return .none;
    // (the fragment of a file is no part of its name: #L42)
    if (std.mem.indexOfScalar(u8, p, '#')) |h| p = p[0..h];
    if (p.len == 0) return .none;

    const absolute = isAbsolute(p);
    const full = if (absolute) p else blk: {
        if (root.len == 0) return .none;
        var rel = p;
        while (std.mem.startsWith(u8, rel, "./") or std.mem.startsWith(u8, rel, ".\\")) rel = rel[2..];
        break :blk try std.fmt.allocPrint(a, "{s}\\{s}", .{ std.mem.trimEnd(u8, root, "/\\"), rel });
    };
    const norm = try a.dupe(u8, full);
    std.mem.replaceScalar(u8, norm, '/', '\\');

    // as written (decoded first for a file: URL), then decoded, then without :line
    const decoded = try percentDecode(a, norm);
    const first = if (is_file_url) decoded else norm;
    if (exists(first)) return .{ .path = first };
    if (!is_file_url and exists(decoded)) return .{ .path = decoded };
    if (stripLineSuffix(first)) |s| if (exists(s)) return .{ .path = s };
    return .{ .path = first };
}

/// `scheme:` (two characters or more: `D:` is a drive).
fn hasScheme(s: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon < 2 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[0..colon]) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    return true;
}

fn isAbsolute(s: []const u8) bool {
    if (s.len >= 3 and std.ascii.isAlphabetic(s[0]) and s[1] == ':' and (s[2] == '\\' or s[2] == '/')) return true;
    return s[0] == '/' or s[0] == '\\';
}

/// `path:42` or `path:42:7` without the line (and column); null: none.
fn stripLineSuffix(s: []const u8) ?[]const u8 {
    var end = s.len;
    var cut = false;
    for (0..2) |_| {
        var i = end;
        while (i > 0 and std.ascii.isDigit(s[i - 1])) i -= 1;
        if (i == end or i < 2 or s[i - 1] != ':') break;
        end = i - 1;
        cut = true;
    }
    return if (cut) s[0..end] else null;
}

fn percentDecode(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    const out = try a.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                out[n] = b;
                i += 3;
                continue;
            } else |_| {}
        }
        out[n] = s[i];
        i += 1;
    }
    return out[0..n];
}

/// What Windows runs (or hands to a script host) when it is opened: shown in
/// Explorer instead, since an LLM (or what it read) wrote the link.
pub fn isRunnable(path: []const u8) bool {
    const runnable = [_][]const u8{
        ".exe",        ".com",        ".bat", ".cmd", ".ps1",               ".psm1",       ".psd1",      ".vbs",
        ".vbe",        ".js",         ".jse", ".wsf", ".wsh",               ".ws",         ".msi",       ".msp",
        ".mst",        ".scr",        ".pif", ".lnk", ".url",               ".hta",        ".cpl",       ".msc",
        ".jar",        ".reg",        ".inf", ".scf", ".application",       ".appref-ms",  ".gadget",    ".py",
        ".pyw",        ".pyz",        ".pl",  ".rb",  ".sh",                ".chm",        ".appx",      ".msix",
        ".appxbundle", ".msixbundle", ".dll", ".sys", ".settingcontent-ms", ".library-ms", ".search-ms", ".diagcab",
    };
    // (a name ending with dots or spaces opens as the name without them)
    const name = std.mem.trimEnd(u8, path, ". ");
    const ext = std.fs.path.extension(name);
    for (runnable) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

// ---- tests

const t = std.testing;

const present = [_][]const u8{
    "D:\\code\\somezigGUI\\README.md",
    "D:\\code\\somezigGUI\\src\\agent\\main.zig",
    "D:\\My Docs\\a b.md",
    "\\\\srv\\share\\x.txt",
};
fn fakeExists(p: []const u8) bool {
    for (present) |q| if (std.ascii.eqlIgnoreCase(p, q)) return true;
    return false;
}

fn expectPath(url: []const u8, root: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const got = try resolve(arena.allocator(), url, root, fakeExists);
    try t.expect(got == .path);
    try t.expectEqualStrings(want, got.path);
}

fn expectKind(url: []const u8, root: []const u8, want: std.meta.Tag(Target)) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(want, std.meta.activeTag(try resolve(arena.allocator(), url, root, fakeExists)));
}

test "web, mail and actions are not paths" {
    try expectKind("https://example.com/a", "", .web);
    try expectKind("HTTP://example.com", "", .web);
    try expectKind("mailto:a@b.c", "", .web);
    try expectKind("action:file.save", "", .action);
    try expectKind("action:", "", .none);
    try expectKind("javascript:alert(1)", "D:\\code", .none);
    try expectKind("ms-settings:privacy", "D:\\code", .none);
    try expectKind("", "D:\\code", .none);
}

test "absolute paths and file URLs" {
    try expectPath("D:\\code\\somezigGUI\\README.md", "", "D:\\code\\somezigGUI\\README.md");
    try expectPath("D:/code/somezigGUI/README.md", "", "D:\\code\\somezigGUI\\README.md");
    try expectPath("file:///D:/code/somezigGUI/README.md", "", "D:\\code\\somezigGUI\\README.md");
    try expectPath("FILE:///D:/code/somezigGUI/README.md", "", "D:\\code\\somezigGUI\\README.md");
    try expectPath("file://localhost/D:/code/somezigGUI/README.md", "", "D:\\code\\somezigGUI\\README.md");
    try expectPath("file:///D:/My%20Docs/a%20b.md", "", "D:\\My Docs\\a b.md");
    try expectPath("D:/My%20Docs/a%20b.md", "", "D:\\My Docs\\a b.md");
    try expectPath("file://srv/share/x.txt", "", "\\\\srv\\share\\x.txt");
}

test "relative paths are in the workspace" {
    try expectPath("README.md", "D:\\code\\somezigGUI", "D:\\code\\somezigGUI\\README.md");
    try expectPath("./src/agent/main.zig", "D:\\code\\somezigGUI\\", "D:\\code\\somezigGUI\\src\\agent\\main.zig");
    try expectPath("src\\agent\\main.zig", "D:/code/somezigGUI", "D:\\code\\somezigGUI\\src\\agent\\main.zig");
    try expectKind("README.md", "", .none);
}

test "line suffixes and fragments" {
    try expectPath("src/agent/main.zig:42", "D:\\code\\somezigGUI", "D:\\code\\somezigGUI\\src\\agent\\main.zig");
    try expectPath("src/agent/main.zig:42:7", "D:\\code\\somezigGUI", "D:\\code\\somezigGUI\\src\\agent\\main.zig");
    try expectPath("D:/code/somezigGUI/src/agent/main.zig#L42", "", "D:\\code\\somezigGUI\\src\\agent\\main.zig");
    // not found: the path as written (the caller says so)
    try expectPath("D:/nowhere/x.md:3", "", "D:\\nowhere\\x.md:3");
}

test "runnable names" {
    try t.expect(isRunnable("C:\\x\\setup.exe"));
    try t.expect(isRunnable("C:\\x\\RUN.CMD"));
    try t.expect(isRunnable("C:\\x\\a.ps1"));
    try t.expect(isRunnable("C:\\x\\evil.exe. . "));
    try t.expect(isRunnable("C:\\x\\link.lnk"));
    try t.expect(!isRunnable("C:\\x\\README.md"));
    try t.expect(!isRunnable("C:\\x\\notes.txt"));
    try t.expect(!isRunnable("C:\\x\\photo.png"));
    try t.expect(!isRunnable("C:\\x\\Makefile"));
}
