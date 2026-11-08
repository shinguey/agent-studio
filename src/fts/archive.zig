//! Archives with the system's tools: tar.gz / tar (tar), zip (7-Zip, the
//! bsdtar of Windows, zip/unzip, or Python's zipfile), 7z (7-Zip; for
//! extracting, the bsdtar of Windows too). The first tool found on the PATH
//! is used. An archive's entries are listed and checked before it is
//! extracted (no absolute path, drive letter or "..").

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Format = enum {
    tar_gz,
    tar,
    zip,
    seven_z,

    pub fn ext(f: Format) []const u8 {
        return switch (f) {
            .tar_gz => ".tar.gz",
            .tar => ".tar",
            .zip => ".zip",
            .seven_z => ".7z",
        };
    }
};

/// "tar.gz", "zip", "7z", "tar".
pub fn parseFormat(s: []const u8) ?Format {
    if (std.ascii.eqlIgnoreCase(s, "tar.gz") or std.ascii.eqlIgnoreCase(s, "tgz")) return .tar_gz;
    if (std.ascii.eqlIgnoreCase(s, "tar")) return .tar;
    if (std.ascii.eqlIgnoreCase(s, "zip")) return .zip;
    if (std.ascii.eqlIgnoreCase(s, "7z")) return .seven_z;
    return null;
}

/// The format of an archive, by its name.
pub fn formatOf(name: []const u8) ?Format {
    const lower = struct {
        fn ends(n: []const u8, e: []const u8) bool {
            return n.len > e.len and std.ascii.endsWithIgnoreCase(n, e);
        }
    }.ends;
    if (lower(name, ".tar.gz") or lower(name, ".tgz")) return .tar_gz;
    if (lower(name, ".tar")) return .tar;
    if (lower(name, ".zip")) return .zip;
    if (lower(name, ".7z")) return .seven_z;
    return null;
}

/// The name without its archive extension ("src.tar.gz" -> "src").
pub fn stem(name: []const u8) []const u8 {
    for ([_][]const u8{ ".tar.gz", ".tgz", ".tar", ".zip", ".7z" }) |e| {
        if (name.len > e.len and std.ascii.endsWithIgnoreCase(name, e)) return name[0 .. name.len - e.len];
    }
    return name;
}

pub const Error = error{
    /// No tool for this on the machine (`why` says which to install).
    NoTool,
    /// The tool failed (`why`: what it said).
    ToolFailed,
    /// An entry would land outside the folder.
    UnsafeEntry,
    OutOfMemory,
};

pub const Ctx = struct {
    gpa: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    /// What went wrong, for the answer.
    why: []const u8 = "",
};

const Kind = enum { tar, sevenz, zip, unzip, python };

/// The path of a program on the PATH (Windows: ".exe" added), or null.
fn which(c: *Ctx, name: []const u8) ?[]const u8 {
    const path = c.environ.get("PATH") orelse c.environ.get("Path") orelse "";
    const sep: u8 = if (builtin.os.tag == .windows) ';' else ':';
    var it = std.mem.splitScalar(u8, path, sep);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = if (builtin.os.tag == .windows)
            std.fmt.allocPrint(c.gpa, "{s}\\{s}.exe", .{ std.mem.trimEnd(u8, dir, "\\/"), name }) catch return null
        else
            std.fs.path.join(c.gpa, &.{ dir, name }) catch return null;
        if (Io.Dir.cwd().statFile(c.io, full, .{})) |st| {
            if (st.kind == .file) return full;
        } else |_| {}
        c.gpa.free(full);
    }
    return null;
}

/// Windows' own tar (bsdtar: tar.gz, zip, reads 7z), not another one on the PATH.
fn windowsTar(c: *Ctx) ?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    const root = c.environ.get("SystemRoot") orelse c.environ.get("SYSTEMROOT") orelse "C:\\Windows";
    const p = std.fmt.allocPrint(c.gpa, "{s}\\System32\\tar.exe", .{root}) catch return null;
    if (Io.Dir.cwd().statFile(c.io, p, .{})) |_| return p else |_| return null;
}

fn sevenZip(c: *Ctx) ?[]const u8 {
    for ([_][]const u8{ "7z", "7za", "7zz" }) |n| if (which(c, n)) |p| return p;
    if (builtin.os.tag == .windows) {
        const pf = c.environ.get("ProgramFiles") orelse "C:\\Program Files";
        const p = std.fmt.allocPrint(c.gpa, "{s}\\7-Zip\\7z.exe", .{pf}) catch return null;
        if (Io.Dir.cwd().statFile(c.io, p, .{})) |_| return p else |_| {}
    }
    return null;
}

fn tarTool(c: *Ctx) ?[]const u8 {
    return windowsTar(c) orelse which(c, "tar");
}

fn python(c: *Ctx) ?[]const u8 {
    return which(c, "python3") orelse which(c, "python");
}

const Tool = struct { kind: Kind, exe: []const u8 };

fn toolFor(c: *Ctx, f: Format, for_extract: bool) Error!Tool {
    switch (f) {
        .tar_gz, .tar => if (tarTool(c)) |t| return .{ .kind = .tar, .exe = t },
        .zip => {
            if (sevenZip(c)) |t| return .{ .kind = .sevenz, .exe = t };
            if (windowsTar(c)) |t| return .{ .kind = .tar, .exe = t };
            // (Python before zip/unzip: busybox's unzip lists differently)
            if (python(c)) |t| return .{ .kind = .python, .exe = t };
            if (which(c, if (for_extract) "unzip" else "zip")) |t| return .{ .kind = if (for_extract) .unzip else .zip, .exe = t };
        },
        .seven_z => {
            if (sevenZip(c)) |t| return .{ .kind = .sevenz, .exe = t };
            if (for_extract) if (windowsTar(c)) |t| return .{ .kind = .tar, .exe = t };
        },
    }
    c.why = switch (f) {
        .tar_gz, .tar => "no tar on the server",
        .zip => "no tool for zip on the server: install 7-Zip, zip/unzip or Python",
        .seven_z => "no 7-Zip on the server (7z, 7za or 7zz)",
    };
    return error.NoTool;
}

/// Runs a tool in `cwd`; its output (stdout) when it succeeds.
fn run(c: *Ctx, argv: []const []const u8, cwd: []const u8) Error![]u8 {
    const res = std.process.run(c.gpa, c.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60 * 60), .clock = .awake } },
    }) catch |err| {
        c.why = std.fmt.allocPrint(c.gpa, "{s} did not run: {t}", .{ std.fs.path.basename(argv[0]), err }) catch "the tool did not run";
        return error.ToolFailed;
    };
    if (!res.term.success()) {
        const msg = std.mem.trim(u8, if (res.stderr.len > 0) res.stderr else res.stdout, " \r\n");
        c.why = std.fmt.allocPrint(c.gpa, "{s}: {s}", .{ std.fs.path.basename(argv[0]), msg[0..@min(msg.len, 600)] }) catch "the tool failed";
        return error.ToolFailed;
    }
    return res.stdout;
}

/// Makes `dest` (absolute) from `names` (relative to `dir`, absolute).
pub fn create(c: *Ctx, f: Format, dir: []const u8, names: []const []const u8, dest: []const u8) Error!void {
    const t = try toolFor(c, f, false);
    var argv: std.ArrayList([]const u8) = .empty;
    const a = c.gpa;
    try argv.append(a, t.exe);
    switch (t.kind) {
        .tar => switch (f) {
            .tar_gz => try argv.appendSlice(a, &.{ "-czf", dest }),
            .tar => try argv.appendSlice(a, &.{ "-cf", dest }),
            // (bsdtar: the format from the name)
            .zip => try argv.appendSlice(a, &.{ "-a", "-cf", dest }),
            .seven_z => try argv.appendSlice(a, &.{ "--format", "7zip", "-cf", dest }),
        },
        .sevenz => try argv.appendSlice(a, &.{ "a", "-y", if (f == .zip) "-tzip" else "-t7z", dest }),
        .zip => try argv.appendSlice(a, &.{ "-r", "-q", dest }),
        .python => try argv.appendSlice(a, &.{ "-m", "zipfile", "-c", dest }),
        .unzip => unreachable,
    }
    try argv.appendSlice(a, names);
    _ = try run(c, argv.items, dir);
}

/// The entries of `archive` (absolute), as the tool names them.
pub fn list(c: *Ctx, f: Format, archive: []const u8, cwd: []const u8) Error![]const []const u8 {
    const t = try toolFor(c, f, true);
    const a = c.gpa;
    const out = switch (t.kind) {
        .tar => try run(c, &.{ t.exe, if (f == .tar_gz) "-tzf" else "-tf", archive }, cwd),
        .sevenz => try run(c, &.{ t.exe, "l", "-ba", "-slt", archive }, cwd),
        // "  Length  Date  Time  Name" rows between two dashed lines
        .unzip => try run(c, &.{ t.exe, "-l", archive }, cwd),
        .python => try run(c, &.{ t.exe, "-c", "import sys,zipfile;print('\\n'.join(zipfile.ZipFile(sys.argv[1]).namelist()))", archive }, cwd),
        .zip => unreachable,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, out, '\n');
    var dashes: usize = 0;
    while (it.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        if (t.kind == .unzip) {
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "---")) {
                dashes += 1;
                continue;
            }
            if (dashes != 1) continue;
            // the 4th column on: the name (it may hold spaces)
            var cols = std.mem.tokenizeScalar(u8, line, ' ');
            _ = cols.next() orelse continue;
            _ = cols.next() orelse continue;
            _ = cols.next() orelse continue;
            line = cols.rest();
        }
        if (t.kind == .sevenz) {
            if (!std.mem.startsWith(u8, line, "Path = ")) continue;
            line = line["Path = ".len..];
        }
        if (line.len == 0) continue;
        try names.append(a, line);
    }
    return names.items;
}

/// An entry that stays inside the folder it is extracted into.
pub fn safeEntry(name: []const u8) bool {
    if (name.len == 0) return true;
    if (name[0] == '/' or name[0] == '\\') return false;
    if (name.len >= 2 and name[1] == ':') return false;
    var it = std.mem.tokenizeAny(u8, name, "/\\");
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return false;
    return true;
}

/// Extracts `archive` (absolute) into `into` (absolute, an existing empty
/// folder), after checking its entries. Returns how many there were.
pub fn extract(c: *Ctx, f: Format, archive: []const u8, into: []const u8) Error!usize {
    const names = try list(c, f, archive, into);
    for (names) |n| if (!safeEntry(n)) {
        c.why = std.fmt.allocPrint(c.gpa, "refused: the entry \"{s}\" would land outside the folder", .{n}) catch "an unsafe entry";
        return error.UnsafeEntry;
    };
    const t = try toolFor(c, f, true);
    _ = switch (t.kind) {
        .tar => try run(c, &.{ t.exe, if (f == .tar_gz) "-xzf" else "-xf", archive }, into),
        .sevenz => try run(c, &.{ t.exe, "x", "-y", archive }, into),
        .unzip => try run(c, &.{ t.exe, "-q", "-o", archive }, into),
        .python => try run(c, &.{ t.exe, "-m", "zipfile", "-e", archive, "." }, into),
        .zip => unreachable,
    };
    return names.len;
}

test "archive names and entries" {
    try std.testing.expectEqual(Format.tar_gz, formatOf("a/src.tar.gz").?);
    try std.testing.expectEqual(Format.tar_gz, formatOf("x.TGZ").?);
    try std.testing.expectEqual(Format.zip, formatOf("x.zip").?);
    try std.testing.expectEqual(Format.seven_z, formatOf("x.7z").?);
    try std.testing.expect(formatOf("x.txt") == null);
    try std.testing.expectEqualStrings("src", stem("src.tar.gz"));
    try std.testing.expectEqualStrings("data", stem("data.ZIP"));
    try std.testing.expect(safeEntry("src/a.zig"));
    try std.testing.expect(safeEntry("dir/"));
    try std.testing.expect(!safeEntry("/etc/passwd"));
    try std.testing.expect(!safeEntry("\\x"));
    try std.testing.expect(!safeEntry("C:\\x"));
    try std.testing.expect(!safeEntry("a/../../x"));
    try std.testing.expect(!safeEntry("..\\x"));
}
