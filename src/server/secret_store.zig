//! The server's secrets (the passwords and passphrases of the ssh hosts),
//! by name, in one file of the data folder: `secrets`. Never in the event
//! log, never sent to the apps.
//!
//! Windows: the file is encrypted for the Windows user that runs the server
//! (DPAPI, CryptProtectData): another user, or the file copied to another
//! machine, cannot read it. Elsewhere: plain JSON that only the server's user
//! may read (mode 0600), as ~/.ssh keeps its keys.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const file_name = "secrets";
const magic = "AGENT-SECRETS-DPAPI-1\n";

pub const Entry = struct { name: []const u8, secret: []const u8 };
const Doc = struct { secrets: []const Entry = &.{} };

/// The secrets of `dir` (none: the file is not there).
pub fn load(gpa: Allocator, io: Io, dir: []const u8) ![]const Entry {
    const path = try std.fs.path.join(gpa, &.{ dir, file_name });
    const data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    const json = if (builtin.os.tag == .windows) blk: {
        if (!std.mem.startsWith(u8, data, magic)) return error.NotEncrypted;
        break :blk try unprotect(gpa, data[magic.len..]);
    } else data;
    const doc = try std.json.parseFromSliceLeaky(Doc, gpa, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return doc.secrets;
}

/// Writes them all (a new file, then renamed over the old one).
pub fn save(gpa: Allocator, io: Io, dir: []const u8, entries: []const Entry) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, Doc{ .secrets = entries }, .{});
    defer gpa.free(json);
    const data = if (builtin.os.tag == .windows) blk: {
        const sealed = try protect(gpa, json);
        defer gpa.free(sealed);
        break :blk try std.mem.concat(gpa, u8, &.{ magic, sealed });
    } else try gpa.dupe(u8, json);
    defer gpa.free(data);
    const cwd = Io.Dir.cwd();
    const path = try std.fs.path.join(gpa, &.{ dir, file_name });
    defer gpa.free(path);
    const tmp = try std.fmt.allocPrint(gpa, "{s}.new", .{path});
    defer gpa.free(tmp);
    {
        const f = try cwd.createFile(io, tmp, .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }
    try cwd.rename(tmp, cwd, path, io);
}

// ---------------------------------------------------------------------------
//  DPAPI
// ---------------------------------------------------------------------------

const DataBlob = extern struct { cbData: u32, pbData: ?[*]u8 };
const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x1;

extern "crypt32" fn CryptProtectData(
    in: *const DataBlob,
    description: ?[*:0]const u16,
    entropy: ?*const DataBlob,
    reserved: ?*anyopaque,
    prompt: ?*anyopaque,
    flags: u32,
    out: *DataBlob,
) callconv(.winapi) i32;

extern "crypt32" fn CryptUnprotectData(
    in: *const DataBlob,
    description: ?*?[*:0]u16,
    entropy: ?*const DataBlob,
    reserved: ?*anyopaque,
    prompt: ?*anyopaque,
    flags: u32,
    out: *DataBlob,
) callconv(.winapi) i32;

extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;

/// Ties the file to this program (with the user's key).
const entropy_text = "Agent Studio server secrets";

fn protect(gpa: Allocator, plain: []const u8) ![]u8 {
    var in: DataBlob = .{ .cbData = @intCast(plain.len), .pbData = @constCast(plain.ptr) };
    var ent: DataBlob = .{ .cbData = entropy_text.len, .pbData = @constCast(entropy_text.ptr) };
    var out: DataBlob = .{ .cbData = 0, .pbData = null };
    if (CryptProtectData(&in, null, &ent, null, null, CRYPTPROTECT_UI_FORBIDDEN, &out) == 0) return error.EncryptFailed;
    defer _ = LocalFree(out.pbData);
    return gpa.dupe(u8, out.pbData.?[0..out.cbData]);
}

fn unprotect(gpa: Allocator, sealed: []const u8) ![]u8 {
    var in: DataBlob = .{ .cbData = @intCast(sealed.len), .pbData = @constCast(sealed.ptr) };
    var ent: DataBlob = .{ .cbData = entropy_text.len, .pbData = @constCast(entropy_text.ptr) };
    var out: DataBlob = .{ .cbData = 0, .pbData = null };
    if (CryptUnprotectData(&in, null, &ent, null, null, CRYPTPROTECT_UI_FORBIDDEN, &out) == 0) return error.DecryptFailed;
    defer _ = LocalFree(out.pbData);
    return gpa.dupe(u8, out.pbData.?[0..out.cbData]);
}

test "the secrets file: saved, read back, and not readable as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    try std.testing.expectEqual(@as(usize, 0), (try load(gpa, io, dir)).len);
    try save(gpa, io, dir, &.{ .{ .name = "web1", .secret = "hunter2-very-secret" }, .{ .name = "db", .secret = "pass phrase" } });
    const back = try load(gpa, io, dir);
    try std.testing.expectEqual(@as(usize, 2), back.len);
    try std.testing.expectEqualStrings("web1", back[0].name);
    try std.testing.expectEqualStrings("hunter2-very-secret", back[0].secret);
    try std.testing.expectEqualStrings("pass phrase", back[1].secret);
    const raw = try tmp.dir.readFileAlloc(io, file_name, gpa, .unlimited);
    if (builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.indexOf(u8, raw, "hunter2") == null);
        try std.testing.expect(std.mem.startsWith(u8, raw, magic));
    }
}
