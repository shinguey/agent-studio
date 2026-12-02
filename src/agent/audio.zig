//! Native Windows push-to-talk microphone capture via WinMM (`winmm.dll`).
//! Records 16 kHz, 16-bit mono PCM (Whisper's native format) into memory and
//! wraps it in a standard RIFF WAV header on `stop()`. Zero external deps.

const std = @import("std");
const builtin = @import("builtin");

const HWAVEIN = *opaque {};
const HANDLE = *anyopaque;

const WAVE_FORMAT_PCM: u16 = 1;
const WAVE_MAPPER: u32 = 0xFFFF_FFFF;
const CALLBACK_EVENT: u32 = 0x0005_0000;
const WHDR_DONE: u32 = 0x0000_0001;
const MMSYSERR_NOERROR: u32 = 0;

const WAVEFORMATEX = extern struct {
    wFormatTag: u16,
    nChannels: u16,
    nSamplesPerSec: u32,
    nAvgBytesPerSec: u32,
    nBlockAlign: u16,
    wBitsPerSample: u16,
    cbSize: u16,
};

const WAVEHDR = extern struct {
    lpData: [*]u8,
    dwBufferLength: u32,
    dwBytesRecorded: u32,
    dwUser: usize,
    dwFlags: u32,
    dwLoops: u32,
    lpNext: ?*WAVEHDR,
    reserved: usize,
};

extern "winmm" fn waveInOpen(phwi: *?HWAVEIN, uDeviceID: u32, pwfx: *const WAVEFORMATEX, dwCallback: usize, dwInstance: usize, fdwOpen: u32) callconv(.winapi) u32;
extern "winmm" fn waveInPrepareHeader(hwi: HWAVEIN, pwh: *WAVEHDR, cbwh: u32) callconv(.winapi) u32;
extern "winmm" fn waveInUnprepareHeader(hwi: HWAVEIN, pwh: *WAVEHDR, cbwh: u32) callconv(.winapi) u32;
extern "winmm" fn waveInAddBuffer(hwi: HWAVEIN, pwh: *WAVEHDR, cbwh: u32) callconv(.winapi) u32;
extern "winmm" fn waveInStart(hwi: HWAVEIN) callconv(.winapi) u32;
extern "winmm" fn waveInStop(hwi: HWAVEIN) callconv(.winapi) u32;
extern "winmm" fn waveInReset(hwi: HWAVEIN) callconv(.winapi) u32;
extern "winmm" fn waveInClose(hwi: HWAVEIN) callconv(.winapi) u32;

extern "kernel32" fn CreateEventW(lpEventAttributes: ?*anyopaque, bManualReset: i32, bInitialState: i32, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) i32;

const sample_rate: u32 = 16_000;
const channels: u16 = 1;
const bits_per_sample: u16 = 16;
const block_align: u16 = channels * (bits_per_sample / 8);
const buf_count = 4;
const buf_bytes: usize = 3200; // 100 ms chunks at 16 kHz mono 16-bit
const max_pcm_bytes: usize = 10 * 1024 * 1024; // ~5.5 minutes max

const State = struct {
    gpa: std.mem.Allocator,
    hwi: HWAVEIN,
    event: HANDLE,
    stop_flag: std.atomic.Value(bool) = .init(false),
    pcm: std.ArrayList(u8) = .empty,
    hdrs: [buf_count]WAVEHDR = undefined,
    bufs: [buf_count][buf_bytes]u8 = undefined,
    thread: ?std.Thread = null,
};

var active: ?*State = null;

pub fn isRecording() bool {
    return active != null;
}

pub fn start(gpa: std.mem.Allocator) !void {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (active != null) return;

    const ev = CreateEventW(null, 0, 0, null) orelse return error.AudioEventFailed;
    errdefer _ = CloseHandle(ev);

    const wfx: WAVEFORMATEX = .{
        .wFormatTag = WAVE_FORMAT_PCM,
        .nChannels = channels,
        .nSamplesPerSec = sample_rate,
        .nAvgBytesPerSec = sample_rate * block_align,
        .nBlockAlign = block_align,
        .wBitsPerSample = bits_per_sample,
        .cbSize = 0,
    };
    var hwi_opt: ?HWAVEIN = null;
    if (waveInOpen(&hwi_opt, WAVE_MAPPER, &wfx, @intFromPtr(ev), 0, CALLBACK_EVENT) != MMSYSERR_NOERROR) {
        return error.MicrophoneOpenFailed;
    }
    const hwi = hwi_opt orelse return error.MicrophoneOpenFailed;
    errdefer _ = waveInClose(hwi);

    const st = try gpa.create(State);
    errdefer gpa.destroy(st);
    st.* = .{
        .gpa = gpa,
        .hwi = hwi,
        .event = ev,
    };

    for (0..buf_count) |i| {
        st.hdrs[i] = .{
            .lpData = &st.bufs[i],
            .dwBufferLength = buf_bytes,
            .dwBytesRecorded = 0,
            .dwUser = 0,
            .dwFlags = 0,
            .dwLoops = 0,
            .lpNext = null,
            .reserved = 0,
        };
        if (waveInPrepareHeader(hwi, &st.hdrs[i], @sizeOf(WAVEHDR)) != MMSYSERR_NOERROR) return error.AudioBufferFailed;
        if (waveInAddBuffer(hwi, &st.hdrs[i], @sizeOf(WAVEHDR)) != MMSYSERR_NOERROR) return error.AudioBufferFailed;
    }

    if (waveInStart(hwi) != MMSYSERR_NOERROR) return error.AudioStartFailed;
    st.thread = try std.Thread.spawn(.{}, captureLoop, .{st});
    active = st;
}

fn captureLoop(st: *State) void {
    while (!st.stop_flag.load(.acquire)) {
        _ = WaitForSingleObject(st.event, 50);
        drainBuffers(st, true);
    }
    _ = waveInStop(st.hwi);
    _ = waveInReset(st.hwi);
    drainBuffers(st, false);
}

fn drainBuffers(st: *State, requeue: bool) void {
    for (0..buf_count) |i| {
        if ((st.hdrs[i].dwFlags & WHDR_DONE) != 0) {
            const n: usize = st.hdrs[i].dwBytesRecorded;
            if (n > 0 and st.pcm.items.len + n <= max_pcm_bytes) {
                st.pcm.appendSlice(st.gpa, st.bufs[i][0..n]) catch {};
            }
            st.hdrs[i].dwBytesRecorded = 0;
            if (requeue and !st.stop_flag.load(.acquire)) {
                _ = waveInAddBuffer(st.hwi, &st.hdrs[i], @sizeOf(WAVEHDR));
            }
        }
    }
}

/// Stops recording and returns a complete RIFF WAV file owned by `out_alloc`.
pub fn stop(out_alloc: std.mem.Allocator) ![]u8 {
    const st = active orelse return error.NotRecording;
    active = null;
    st.stop_flag.store(true, .release);
    _ = SetEvent(st.event);
    if (st.thread) |th| th.join();

    for (0..buf_count) |i| {
        _ = waveInUnprepareHeader(st.hwi, &st.hdrs[i], @sizeOf(WAVEHDR));
    }
    _ = waveInClose(st.hwi);
    _ = CloseHandle(st.event);

    const wav = try encodeWav(out_alloc, st.pcm.items);
    st.pcm.deinit(st.gpa);
    st.gpa.destroy(st);
    return wav;
}

pub fn encodeWav(a: std.mem.Allocator, pcm: []const u8) ![]u8 {
    const data_len: u32 = @intCast(pcm.len);
    const out = try a.alloc(u8, 44 + pcm.len);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_len, .little);
    @memcpy(out[8..12], "WAVE");
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], WAVE_FORMAT_PCM, .little);
    std.mem.writeInt(u16, out[22..24], channels, .little);
    std.mem.writeInt(u32, out[24..28], sample_rate, .little);
    std.mem.writeInt(u32, out[28..32], sample_rate * block_align, .little);
    std.mem.writeInt(u16, out[32..34], block_align, .little);
    std.mem.writeInt(u16, out[34..36], bits_per_sample, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_len, .little);
    @memcpy(out[44..], pcm);
    return out;
}
