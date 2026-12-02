//! System-wide Windows global hotkey (`Alt+Shift+Space`, fallback `Ctrl+Alt+Space`)
//! to summon Agent Studio directly into Entrance from any Windows application.
//!
//! Runs a tiny dedicated Win32 message-loop thread so Raven's own event loop
//! stays untouched; `poll()` is called from the UI timer on the main thread.

const std = @import("std");
const builtin = @import("builtin");

const MOD_ALT: u32 = 0x0001;
const MOD_CONTROL: u32 = 0x0002;
const MOD_SHIFT: u32 = 0x0004;
const MOD_NOREPEAT: u32 = 0x4000;
const VK_SPACE: u32 = 0x20;
const WM_HOTKEY: u32 = 0x0312;
const WM_QUIT: u32 = 0x0012;
const HOTKEY_ID: c_int = 1;

const POINT = extern struct { x: i32, y: i32 };
const MSG = extern struct {
    hwnd: usize,
    message: u32,
    wParam: usize,
    lParam: isize,
    time: u32,
    pt: POINT,
};

extern "user32" fn RegisterHotKey(hwnd: usize, id: c_int, modifiers: u32, vk: u32) callconv(.winapi) c_int;
extern "user32" fn UnregisterHotKey(hwnd: usize, id: c_int) callconv(.winapi) c_int;
extern "user32" fn GetMessageW(msg: *MSG, hwnd: usize, min: u32, max: u32) callconv(.winapi) c_int;
extern "user32" fn PostThreadMessageW(tid: u32, msg: u32, wp: usize, lp: isize) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;

var thread: ?std.Thread = null;
var thread_id = std.atomic.Value(u32).init(0);
var triggered = std.atomic.Value(bool).init(false);
var active_label: []const u8 = "";

pub fn start() void {
    if (builtin.os.tag != .windows) return;
    if (thread != null) return;
    triggered.store(false, .release);
    thread_id.store(0, .release);
    thread = std.Thread.spawn(.{}, run, .{}) catch |err| {
        std.log.warn("global hotkey thread failed: {t}", .{err});
        return;
    };
}

pub fn stop() void {
    if (builtin.os.tag != .windows) return;
    const tid = thread_id.load(.acquire);
    if (tid != 0) _ = PostThreadMessageW(tid, WM_QUIT, 0, 0);
    if (thread) |t| {
        t.join();
        thread = null;
    }
    thread_id.store(0, .release);
    active_label = "";
}

pub fn label() []const u8 {
    return active_label;
}

/// Returns true once each time the user presses the global hotkey.
pub fn poll() bool {
    return triggered.swap(false, .acq_rel);
}

fn run() void {
    const tid = GetCurrentThreadId();
    thread_id.store(tid, .release);

    var registered = false;
    if (RegisterHotKey(0, HOTKEY_ID, MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_SPACE) != 0) {
        registered = true;
        active_label = "Alt+Shift+Space";
    } else if (RegisterHotKey(0, HOTKEY_ID, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_SPACE) != 0) {
        registered = true;
        active_label = "Ctrl+Alt+Space";
    }
    if (!registered) {
        std.log.warn("global hotkey: could not register Alt+Shift+Space or Ctrl+Alt+Space", .{});
        return;
    }
    defer _ = UnregisterHotKey(0, HOTKEY_ID);
    std.log.info("global hotkey registered: {s}", .{active_label});

    var msg: MSG = undefined;
    while (GetMessageW(&msg, 0, 0, 0) > 0) {
        if (msg.message == WM_HOTKEY and msg.wParam == @as(usize, @intCast(HOTKEY_ID))) {
            triggered.store(true, .release);
        }
    }
}
