//! Pluggable Voice / Audio Speech-to-Text (Phase 9).
//!
//! Backends:
//!   - `local_whisper`: spawns a local `whisper.cpp` CLI (or custom offline CLI)
//!     with zero cloud uploads (always safe for strict `work` isolation groups).
//!   - `openai`: `POST <base>/audio/transcriptions` (`whisper-1`, multipart/form-data).
//!   - `gemini`: `POST <base>/models/gemini-3.5-flash-lite:generateContent` (`inlineData`).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const llm = @import("llm.zig");
const types = protocol.types;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_audio_bytes: usize = 25 * 1024 * 1024;

pub fn isAudioPath(path: []const u8) bool {
    const exts = [_][]const u8{ ".wav", ".mp3", ".m4a", ".ogg", ".flac", ".webm", ".aac" };
    for (exts) |ext| {
        if (path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext)) return true;
    }
    return false;
}

pub fn mimeOfPath(path: []const u8) []const u8 {
    if (hasExt(path, ".mp3")) return "audio/mpeg";
    if (hasExt(path, ".m4a") or hasExt(path, ".mp4")) return "audio/mp4";
    if (hasExt(path, ".ogg")) return "audio/ogg";
    if (hasExt(path, ".flac")) return "audio/flac";
    if (hasExt(path, ".webm")) return "audio/webm";
    if (hasExt(path, ".aac")) return "audio/aac";
    return "audio/wav";
}

fn extOfMime(mime: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(mime, "audio/mpeg") or std.ascii.eqlIgnoreCase(mime, "audio/mp3")) return "mp3";
    if (std.ascii.eqlIgnoreCase(mime, "audio/mp4") or std.ascii.eqlIgnoreCase(mime, "audio/m4a")) return "m4a";
    if (std.ascii.eqlIgnoreCase(mime, "audio/ogg")) return "ogg";
    if (std.ascii.eqlIgnoreCase(mime, "audio/flac")) return "flac";
    if (std.ascii.eqlIgnoreCase(mime, "audio/webm")) return "webm";
    return "wav";
}

fn hasExt(path: []const u8, ext: []const u8) bool {
    return path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext);
}

pub const Result = struct {
    ok: bool,
    text: []const u8 = "",
    err: []const u8 = "",
};

/// Transcribes either `audio_bytes` or `file_path` using the configured STT backend.
pub fn transcribe(
    a: Allocator,
    io: Io,
    cfg: types.SttConfig,
    providers: *const llm.Configs,
    audio_bytes: []const u8,
    file_path: []const u8,
    mime0: []const u8,
) !Result {
    if (!cfg.enabled) return .{ .ok = false, .err = "Voice / Audio STT is disabled (enable in Tools & Alerts -> Voice / Audio STT)." };

    const mime = if (mime0.len > 0) mime0 else if (file_path.len > 0) mimeOfPath(file_path) else "audio/wav";
    return switch (cfg.backend) {
        .local_whisper => try transcribeLocalWhisper(a, io, cfg, audio_bytes, file_path, mime),
        .openai => blk: {
            const bytes = if (audio_bytes.len > 0) audio_bytes else Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(max_audio_bytes)) catch |err|
                return .{ .ok = false, .err = try std.fmt.allocPrint(a, "cannot read audio file: {t}", .{err}) };
            break :blk try transcribeOpenAi(a, io, cfg, providers, bytes, mime);
        },
        .gemini => blk: {
            const bytes = if (audio_bytes.len > 0) audio_bytes else Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(max_audio_bytes)) catch |err|
                return .{ .ok = false, .err = try std.fmt.allocPrint(a, "cannot read audio file: {t}", .{err}) };
            break :blk try transcribeGemini(a, io, cfg, providers, bytes, mime);
        },
    };
}

fn transcribeLocalWhisper(
    a: Allocator,
    io: Io,
    cfg: types.SttConfig,
    audio_bytes: []const u8,
    file_path: []const u8,
    mime: []const u8,
) !Result {
    const bin = std.mem.trim(u8, cfg.whisper_bin, " \t\r\n");
    if (bin.len == 0) return .{ .ok = false, .err = "Local whisper binary path is not configured (set whisper_bin in STT settings)." };

    var temp_path: ?[]const u8 = null;
    defer if (temp_path) |tp| {
        Io.Dir.cwd().deleteFile(io, tp) catch {};
    };

    const target_file: []const u8 = if (file_path.len > 0 and audio_bytes.len == 0) file_path else blk: {
        var rnd: [8]u8 = undefined;
        io.random(&rnd);
        const env_dir: ?[]const u8 = if (std.c.getenv("TEMP")) |p| std.mem.span(p) else if (std.c.getenv("TMP")) |p| std.mem.span(p) else if (std.c.getenv("TMPDIR")) |p| std.mem.span(p) else null;
        const dir = env_dir orelse (if (builtin.os.tag == .windows) "." else "/tmp");
        const tp = try std.fmt.allocPrint(a, "{s}{c}agent-stt-{x}.{s}", .{ dir, std.fs.path.sep, &rnd, extOfMime(mime) });
        Io.Dir.cwd().writeFile(io, .{ .sub_path = tp, .data = audio_bytes }) catch |err|
            return .{ .ok = false, .err = try std.fmt.allocPrint(a, "could not write temp audio file: {t}", .{err}) };
        temp_path = tp;
        break :blk tp;
    };

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, bin);
    const model = std.mem.trim(u8, cfg.whisper_model, " \t\r\n");
    if (model.len > 0) {
        try argv.append(a, "-m");
        try argv.append(a, model);
    }
    const lang = std.mem.trim(u8, cfg.language, " \t\r\n");
    if (lang.len > 0) {
        try argv.append(a, "-l");
        try argv.append(a, lang);
    }
    try argv.append(a, "-f");
    try argv.append(a, target_file);
    try argv.append(a, "-nt");

    const res = std.process.run(a, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| return .{ .ok = false, .err = try std.fmt.allocPrint(a, "failed to launch local whisper ({s}): {t}", .{ bin, err }) };

    if (res.term != .exited or res.term.exited != 0) {
        const err_msg = std.mem.trim(u8, res.stderr, " \t\r\n");
        return .{
            .ok = false,
            .err = if (err_msg.len > 0) err_msg[0..@min(err_msg.len, 300)] else "local whisper exited with an error",
        };
    }
    return .{ .ok = true, .text = try cleanWhisperOutput(a, res.stdout) };
}

pub fn cleanWhisperOutput(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line0| {
        var line = std.mem.trim(u8, line0, " \t\r");
        if (line.len == 0) continue;
        // Strip leading `[00:00:00.000 --> 00:00:03.000]` timestamp prefixes if present
        if (line[0] == '[') {
            if (std.mem.indexOf(u8, line, "-->")) |_| {
                if (std.mem.indexOfScalar(u8, line, ']')) |rb| {
                    line = std.mem.trim(u8, line[rb + 1 ..], " \t");
                }
            }
        }
        if (line.len == 0) continue;
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, line);
    }
    return out.items;
}

pub fn buildOpenAiMultipart(a: Allocator, boundary: []const u8, audio_bytes: []const u8, mime: []const u8, language: []const u8) ![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    const ext = extOfMime(mime);
    try body.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n", .{boundary});
    try body.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n", .{boundary});
    if (language.len > 0) {
        try body.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n{s}\r\n", .{ boundary, language });
    }
    try body.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.{s}\"\r\nContent-Type: {s}\r\n\r\n", .{ boundary, ext, mime });
    try body.appendSlice(a, audio_bytes);
    try body.print(a, "\r\n--{s}--\r\n", .{boundary});
    return body.items;
}

fn transcribeOpenAi(a: Allocator, io: Io, cfg: types.SttConfig, providers: *const llm.Configs, audio_bytes: []const u8, mime: []const u8) !Result {
    const key = providers.openai.api_key;
    if (key.len == 0) return .{ .ok = false, .err = "OpenAI STT requires OPENAI_API_KEY in the server environment." };
    const base_raw = if (cfg.openai_base_url.len > 0)
        cfg.openai_base_url
    else if (providers.openai.base_url.len > 0)
        providers.openai.base_url
    else
        "https://api.openai.com/v1";
    const base = std.mem.trimEnd(u8, base_raw, "/");
    const url = try std.fmt.allocPrint(a, "{s}/audio/transcriptions", .{base});
    const boundary = "----AgentStudioSttBoundary9f3a7c";
    const payload = try buildOpenAiMultipart(a, boundary, audio_bytes, mime, std.mem.trim(u8, cfg.language, " \t\r\n"));
    const ctype = try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary});
    const auth = try std.fmt.allocPrint(a, "Bearer {s}", .{key});

    const resp = httpPost(a, io, url, ctype, auth, payload) catch |err|
        return .{ .ok = false, .err = try std.fmt.allocPrint(a, "OpenAI STT HTTP error: {t}", .{err}) };
    if (resp.status < 200 or resp.status >= 300) {
        return .{ .ok = false, .err = try std.fmt.allocPrint(a, "OpenAI STT HTTP {d}", .{resp.status}) };
    }
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch
        return .{ .ok = true, .text = std.mem.trim(u8, resp.body, " \t\r\n") };
    if (v == .object) if (v.object.get("text")) |tv| if (tv == .string) {
        return .{ .ok = true, .text = std.mem.trim(u8, tv.string, " \t\r\n") };
    };
    return .{ .ok = false, .err = "OpenAI STT returned no text field." };
}

fn transcribeGemini(a: Allocator, io: Io, cfg: types.SttConfig, providers: *const llm.Configs, audio_bytes: []const u8, mime: []const u8) !Result {
    const key = providers.gemini.api_key;
    if (key.len == 0) return .{ .ok = false, .err = "Gemini STT requires GEMINI_API_KEY in the server environment." };
    const base_raw = if (cfg.gemini_base_url.len > 0)
        cfg.gemini_base_url
    else if (providers.gemini.base_url.len > 0)
        providers.gemini.base_url
    else
        "https://generativelanguage.googleapis.com/v1beta";
    const base = std.mem.trimEnd(u8, base_raw, "/");
    const url = try std.fmt.allocPrint(a, "{s}/models/gemini-3.5-flash-lite:generateContent?key={s}", .{ base, key });

    const b64_len = std.base64.standard.Encoder.calcSize(audio_bytes.len);
    const b64_buf = try a.alloc(u8, b64_len);
    const b64 = std.base64.standard.Encoder.encode(b64_buf, audio_bytes);

    const lang = std.mem.trim(u8, cfg.language, " \t\r\n");
    const prompt = if (lang.len > 0)
        try std.fmt.allocPrint(a, "Transcribe this audio verbatim (language hint: {s}). Return only the plain transcript text.", .{lang})
    else
        "Transcribe this audio verbatim. Return only the plain transcript text.";

    const payload = try std.json.Stringify.valueAlloc(a, .{
        .contents = &.{.{
            .parts = &.{
                .{ .text = prompt },
                .{ .inlineData = .{ .mimeType = mime, .data = b64 } },
            },
        }},
    }, .{});

    const resp = httpPost(a, io, url, "application/json", "", payload) catch |err|
        return .{ .ok = false, .err = try std.fmt.allocPrint(a, "Gemini STT HTTP error: {t}", .{err}) };
    if (resp.status < 200 or resp.status >= 300) {
        return .{ .ok = false, .err = try std.fmt.allocPrint(a, "Gemini STT HTTP {d}", .{resp.status}) };
    }
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{}) catch
        return .{ .ok = false, .err = "Invalid JSON from Gemini STT." };
    if (v == .object) if (v.object.get("candidates")) |ca| if (ca == .array and ca.array.items.len > 0) {
        const c0 = ca.array.items[0];
        if (c0 == .object) if (c0.object.get("content")) |co| if (co == .object) {
            if (co.object.get("parts")) |pa| if (pa == .array and pa.array.items.len > 0) {
                var out: std.ArrayList(u8) = .empty;
                for (pa.array.items) |pt| {
                    if (pt == .object) if (pt.object.get("text")) |tv| if (tv == .string) {
                        try out.appendSlice(a, tv.string);
                    };
                }
                return .{ .ok = true, .text = std.mem.trim(u8, out.items, " \t\r\n") };
            };
        };
    };
    return .{ .ok = false, .err = "Gemini STT returned no transcript text." };
}

const HttpResp = struct { status: u16, body: []const u8 };

fn httpPost(a: Allocator, io: Io, url: []const u8, content_type: []const u8, auth_header: []const u8, payload: []const u8) !HttpResp {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();

    var hdrs: std.ArrayList(std.http.Header) = .empty;
    try hdrs.append(a, .{ .name = "content-type", .value = content_type });
    if (auth_header.len > 0) try hdrs.append(a, .{ .name = "authorization", .value = auth_header });

    const uri = try std.Uri.parse(url);
    var req = try client.request(.POST, uri, .{
        .extra_headers = hdrs.items,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = payload.len };
    try req.sendBodyComplete(@constCast(payload));

    var rbuf: [16 * 1024]u8 = undefined;
    var response = try req.receiveHead(&rbuf);
    const status: u16 = @intFromEnum(response.head.status);
    var tbuf: [16 * 1024]u8 = undefined;
    var dec: std.http.Decompress = undefined;
    const dec_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try a.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try a.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    const r = response.readerDecompressing(&tbuf, &dec, dec_buf);
    const body = r.allocRemaining(a, .limited(2 * 1024 * 1024)) catch "";
    return .{ .status = status, .body = body };
}

test "stt: audio extensions, whisper timestamp cleaning, and OpenAI multipart body" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expect(isAudioPath("standup.WAV"));
    try std.testing.expect(isAudioPath("voice.m4a"));
    try std.testing.expect(!isAudioPath("notes.md"));
    try std.testing.expectEqualStrings("audio/mpeg", mimeOfPath("clip.mp3"));

    const cleaned = try cleanWhisperOutput(a, "[00:00:00.000 --> 00:00:02.000]  Ship v2 Friday.\n[00:00:02.000 --> 00:00:04.000] Update Alice.\n");
    try std.testing.expectEqualStrings("Ship v2 Friday. Update Alice.", cleaned);

    const mp = try buildOpenAiMultipart(a, "BND", "RIFFDATA", "audio/wav", "en");
    try std.testing.expect(std.mem.indexOf(u8, mp, "name=\"model\"\r\n\r\nwhisper-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, mp, "filename=\"audio.wav\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mp, "RIFFDATA") != null);
}
