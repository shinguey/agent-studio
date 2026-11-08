//! Images the user attaches to a prompt: from a file, the clipboard
//! (Windows: a snip, a copied picture, copied image files) or a drop.
//!
//! What goes to the server is PNG, JPEG or GIF in base64 (the models read
//! those). A file that already fits (types.max_prompt_image_bytes, and at
//! most `max_edge` pixels on its long side) goes as it is; anything else
//! (a bitmap from the clipboard, BMP, a large picture) is decoded, scaled
//! down to fit and encoded as PNG here.

const std = @import("std");
const builtin = @import("builtin");
const r = @import("raven");
const protocol = @import("protocol");
const types = protocol.types;
const Allocator = std.mem.Allocator;

/// The long side of an image the model gets, at most (Anthropic's advice:
/// a larger image is scaled down by the API anyway, and costs more).
pub const max_edge = 1568;

pub const Attached = struct {
    mime: []const u8,
    /// base64, what is sent
    data: []const u8,
    /// The file's bytes (the thumbnail is made from them).
    raw: []const u8,
    w: u32,
    h: u32,

    pub fn image(a: Attached) types.Image {
        return .{ .mime = a.mime, .data = a.data };
    }

    /// About how many input tokens it costs.
    pub fn tokens(a: Attached) u64 {
        return types.imageTokens(.{ .w = a.w, .h = a.h });
    }
};

pub const Error = error{ NotAnImage, TooLarge, OutOfMemory, WriteFailed };

fn mimeOf(raw: []const u8) ?[]const u8 {
    if (raw.len >= 8 and std.mem.eql(u8, raw[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (raw.len >= 3 and raw[0] == 0xFF and raw[1] == 0xD8 and raw[2] == 0xFF) return "image/jpeg";
    if (raw.len >= 6 and std.mem.startsWith(u8, raw, "GIF8")) return "image/gif";
    return null;
}

/// An image file's bytes (PNG, JPEG, GIF, BMP), made ready to send.
pub fn fromBytes(gpa: Allocator, raw: []const u8) Error!Attached {
    if (mimeOf(raw)) |mime| if (types.imageSizeRaw(raw)) |size| {
        const fits = @max(size.w, size.h) <= max_edge and std.base64.standard.Encoder.calcSize(raw.len) <= types.max_prompt_image_bytes;
        if (fits) return .{ .mime = mime, .data = try b64(gpa, raw), .raw = try gpa.dupe(u8, raw), .w = size.w, .h = size.h };
        // a GIF Raven cannot decode: too large to send as it is
        if (std.mem.eql(u8, mime, "image/gif")) return error.TooLarge;
    };
    // decoded, scaled down, PNG
    var w: c_int = 0;
    var h: c_int = 0;
    const px = r.Rimage_decode(raw.ptr, raw.len, &w, &h) orelse return error.NotAnImage;
    defer r.Rpixels_free(px);
    if (w <= 0 or h <= 0) return error.NotAnImage;
    const uw: u32 = @intCast(w);
    const uh: u32 = @intCast(h);
    return fromRgba(gpa, px[0 .. @as(usize, uw) * uh * 4], uw, uh);
}

/// RGBA pixels, scaled down to fit and encoded as PNG.
pub fn fromRgba(gpa: Allocator, rgba: []const u8, w: u32, h: u32) Error!Attached {
    var edge: u32 = @min(max_edge, @max(w, h));
    while (true) {
        const nw: u32 = if (w >= h) edge else @max(1, @as(u32, @intCast(@as(u64, w) * edge / h)));
        const nh: u32 = if (w >= h) @max(1, @as(u32, @intCast(@as(u64, h) * edge / w))) else edge;
        const px = if (nw == w and nh == h) rgba else try scaleDown(gpa, rgba, w, h, nw, nh);
        const png = try encodePng(gpa, px, nw, nh);
        if (std.base64.standard.Encoder.calcSize(png.len) <= types.max_prompt_image_bytes)
            return .{ .mime = "image/png", .data = try b64(gpa, png), .raw = png, .w = nw, .h = nh };
        // still too large (a photo as PNG): smaller
        if (edge <= 256) return error.TooLarge;
        edge = edge * 3 / 4;
    }
}

fn b64(gpa: Allocator, raw: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const out = try gpa.alloc(u8, enc.calcSize(raw.len));
    return enc.encode(out, raw);
}

/// Area-average down-scaling (each output pixel: the mean of the input
/// pixels it covers).
pub fn scaleDown(gpa: Allocator, src: []const u8, w: u32, h: u32, nw: u32, nh: u32) ![]u8 {
    const out = try gpa.alloc(u8, @as(usize, nw) * nh * 4);
    var y: u32 = 0;
    while (y < nh) : (y += 1) {
        const y0 = @as(u64, y) * h / nh;
        const y1 = @max(y0 + 1, @as(u64, y + 1) * h / nh);
        var x: u32 = 0;
        while (x < nw) : (x += 1) {
            const x0 = @as(u64, x) * w / nw;
            const x1 = @max(x0 + 1, @as(u64, x + 1) * w / nw);
            var sum: [4]u64 = @splat(0);
            var yy = y0;
            while (yy < y1) : (yy += 1) {
                var xx = x0;
                while (xx < x1) : (xx += 1) {
                    const i = (yy * w + xx) * 4;
                    for (0..4) |c| sum[c] += src[i + c];
                }
            }
            const n = (y1 - y0) * (x1 - x0);
            const o = (@as(usize, y) * nw + x) * 4;
            for (0..4) |c| out[o + c] = @intCast(sum[c] / n);
        }
    }
    return out;
}

/// RGBA8 pixels as a PNG file (no filter, zlib at the default level).
pub fn encodePng(gpa: Allocator, rgba: []const u8, w: u32, h: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const ow = &out.writer;
    try ow.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = 8; // bits per channel
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(ow, "IHDR", &ihdr);
    // the rows, each after its filter byte (0: none), compressed
    var z: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 * 1024);
    defer z.deinit();
    {
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        const c = try gpa.create(std.compress.flate.Compress);
        defer gpa.destroy(c);
        c.* = try .init(&z.writer, window, .zlib, .default);
        const stride = @as(usize, w) * 4;
        var y: usize = 0;
        while (y < h) : (y += 1) {
            try c.writer.writeByte(0);
            try c.writer.writeAll(rgba[y * stride ..][0..stride]);
        }
        try c.finish();
    }
    try chunk(ow, "IDAT", z.written());
    try chunk(ow, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}

// ---------------------------------------------------------------------------
//  The clipboard (Windows)
// ---------------------------------------------------------------------------

const win = struct {
    extern "user32" fn OpenClipboard(hwnd: usize) callconv(.winapi) c_int;
    extern "user32" fn CloseClipboard() callconv(.winapi) c_int;
    extern "user32" fn IsClipboardFormatAvailable(format: u32) callconv(.winapi) c_int;
    extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?*anyopaque;
    extern "user32" fn RegisterClipboardFormatW(name: [*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn GlobalLock(mem: ?*anyopaque) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn GlobalUnlock(mem: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GlobalSize(mem: ?*anyopaque) callconv(.winapi) usize;
    extern "shell32" fn DragQueryFileW(drop: ?*anyopaque, index: u32, file: ?[*]u16, len: u32) callconv(.winapi) u32;
    const CF_UNICODETEXT = 13;
    const CF_DIB = 8;
    const CF_HDROP = 15;
};

/// Whether the clipboard has an image to paste (and no text: a text paste
/// stays the editor's).
pub fn clipboardHasImage() bool {
    if (builtin.os.tag != .windows) return false;
    if (win.IsClipboardFormatAvailable(win.CF_UNICODETEXT) != 0) return false;
    const png = win.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
    return (png != 0 and win.IsClipboardFormatAvailable(png) != 0) or
        win.IsClipboardFormatAvailable(win.CF_DIB) != 0 or
        win.IsClipboardFormatAvailable(win.CF_HDROP) != 0;
}

/// The clipboard's image ("PNG", a bitmap) or image files (copied in the
/// Explorer). `skipped`: files that are not images.
pub fn fromClipboard(gpa: Allocator, hwnd: usize, skipped: *usize) Error![]Attached {
    if (builtin.os.tag != .windows) return &.{};
    if (win.OpenClipboard(hwnd) == 0) return &.{};
    defer _ = win.CloseClipboard();
    var out: std.ArrayList(Attached) = .empty;
    const png = win.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
    if (png != 0 and win.IsClipboardFormatAvailable(png) != 0) {
        if (globalBytes(win.GetClipboardData(png))) |bytes| {
            try out.append(gpa, try fromBytes(gpa, bytes));
            return out.items;
        }
    }
    if (win.IsClipboardFormatAvailable(win.CF_DIB) != 0) {
        if (globalBytes(win.GetClipboardData(win.CF_DIB))) |bytes| {
            const px = try dibToRgba(gpa, bytes);
            try out.append(gpa, try fromRgba(gpa, px.rgba, px.w, px.h));
            return out.items;
        }
    }
    if (win.IsClipboardFormatAvailable(win.CF_HDROP) != 0) {
        const drop = win.GetClipboardData(win.CF_HDROP);
        const n = win.DragQueryFileW(drop, 0xFFFFFFFF, null, 0);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var buf: [1024]u16 = undefined;
            const len = win.DragQueryFileW(drop, i, &buf, buf.len);
            const path = std.unicode.utf16LeToUtf8Alloc(gpa, buf[0..len]) catch continue;
            if (fromFile(gpa, path)) |a| try out.append(gpa, a) else |_| skipped.* += 1;
        }
    }
    return out.items;
}

fn globalBytes(h: ?*anyopaque) ?[]const u8 {
    const p = win.GlobalLock(h) orelse return null;
    defer _ = win.GlobalUnlock(h);
    return p[0..win.GlobalSize(h)];
}

pub const Pixels = struct { rgba: []u8, w: u32, h: u32 };

/// A device-independent bitmap (CF_DIB: BITMAPINFOHEADER and the pixels,
/// 24 or 32 bits) as RGBA, top row first.
pub fn dibToRgba(gpa: Allocator, dib: []const u8) Error!Pixels {
    if (dib.len < 40) return error.NotAnImage;
    const hsize = std.mem.readInt(u32, dib[0..4], .little);
    const width = std.mem.readInt(i32, dib[4..8], .little);
    const height = std.mem.readInt(i32, dib[8..12], .little);
    const bpp = std.mem.readInt(u16, dib[14..16], .little);
    const compression = std.mem.readInt(u32, dib[16..20], .little);
    if (width <= 0 or height == 0 or (bpp != 24 and bpp != 32)) return error.NotAnImage;
    // BI_RGB, or BI_BITFIELDS (the masks follow a 40-byte header)
    if (compression != 0 and compression != 3) return error.NotAnImage;
    var off: usize = hsize;
    if (compression == 3 and hsize == 40) off += 12;
    const w: u32 = @intCast(width);
    const h: u32 = @abs(height);
    const bottom_up = height > 0;
    const stride = ((@as(usize, w) * bpp + 31) / 32) * 4;
    if (dib.len < off + stride * h) return error.NotAnImage;
    const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
    var any_alpha = false;
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const src_row = if (bottom_up) h - 1 - y else y;
        const row = dib[off + src_row * stride ..];
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const s = row[x * (bpp / 8) ..];
            const o = (y * w + x) * 4;
            out[o] = s[2];
            out[o + 1] = s[1];
            out[o + 2] = s[0];
            out[o + 3] = if (bpp == 32) s[3] else 255;
            if (bpp == 32 and s[3] != 0) any_alpha = true;
        }
    }
    // 32 bits with no alpha written (most programs): opaque
    if (bpp == 32 and !any_alpha) {
        var i: usize = 3;
        while (i < out.len) : (i += 4) out[i] = 255;
    }
    return .{ .rgba = out, .w = w, .h = h };
}

/// An image file, by its path.
pub fn fromFile(gpa: Allocator, path: []const u8) Error!Attached {
    const ext = std.ascii.allocLowerString(gpa, std.fs.path.extension(path)) catch return error.OutOfMemory;
    const known = for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".bmp" }) |e| {
        if (std.mem.eql(u8, e, ext)) break true;
    } else false;
    if (!known) return error.NotAnImage;
    const pz = gpa.dupeSentinel(u8, path, 0) catch return error.OutOfMemory;
    var size: usize = 0;
    const data = r.Rfile_read(pz, &size) orelse return error.NotAnImage;
    defer r.Rmemory_free(data);
    // (a huge file is not read into a prompt)
    if (size > 64 << 20) return error.TooLarge;
    return fromBytes(gpa, data[0..size]);
}

test "a PNG of ours decodes to the same pixels; a bitmap becomes RGBA; scaling" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 3x2: red, green, blue / white, black, half-transparent grey
    const px = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255, 128, 128, 128, 128 };
    const png = try encodePng(a, &px, 3, 2);
    try std.testing.expectEqual(types.ImageSize{ .w = 3, .h = 2 }, types.imageSizeRaw(png).?);
    var w: c_int = 0;
    var h: c_int = 0;
    const back = r.Rimage_decode(png.ptr, png.len, &w, &h) orelse return error.NotDecoded;
    defer r.Rpixels_free(back);
    try std.testing.expectEqual(@as(c_int, 3), w);
    try std.testing.expectEqualSlices(u8, &px, back[0..px.len]);
    // a file that fits goes as it is
    const att = try fromBytes(a, png);
    try std.testing.expectEqualStrings("image/png", att.mime);
    try std.testing.expectEqualSlices(u8, png, att.raw);

    // a 2x2 bottom-up 24-bit DIB: rows of 8 bytes (6 + padding)
    var dib: [40 + 16]u8 = @splat(0);
    std.mem.writeInt(u32, dib[0..4], 40, .little);
    std.mem.writeInt(i32, dib[4..8], 2, .little);
    std.mem.writeInt(i32, dib[8..12], 2, .little);
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 24, .little);
    // bottom row (stored first): blue, green (BGR)
    @memcpy(dib[40..46], &[_]u8{ 255, 0, 0, 0, 255, 0 });
    // top row: red, white
    @memcpy(dib[48..54], &[_]u8{ 0, 0, 255, 255, 255, 255 });
    const rgba = try dibToRgba(a, &dib);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 255, 255, 255, 255, 255, 0, 0, 255, 255, 0, 255, 0, 255 }, rgba.rgba);

    // 4x2 -> 2x1: each pixel the mean of a 2x2 block
    const big = [_]u8{ 0, 0, 0, 255, 100, 100, 100, 255, 200, 0, 0, 255, 200, 0, 0, 255, 0, 0, 0, 255, 100, 100, 100, 255, 0, 0, 200, 255, 0, 0, 200, 255 };
    const small = try scaleDown(a, &big, 4, 2, 2, 1);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 50, 50, 50, 255, 100, 0, 100, 255 }, small);
    // a large image: scaled to max_edge on its long side
    const wide = try a.alloc(u8, 2000 * 10 * 4);
    @memset(wide, 200);
    const fitted = try fromRgba(a, wide, 2000, 10);
    try std.testing.expectEqual(@as(u32, max_edge), fitted.w);
    try std.testing.expectEqual(@as(u32, 7), fitted.h);
}
