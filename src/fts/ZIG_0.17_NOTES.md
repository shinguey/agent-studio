# Zig 0.17.0-dev field notes (for humans and LLMs)

Everything below was verified against **Zig 0.17.0-dev.2338+b46a7f3a2** at
`C:\Prog1\zig-x86_64-windows-0.17.0-dev` while writing `src/main.zig`.
Older Zig knowledge (0.11–0.14 era) is mostly wrong for this version. Read
this file before touching the Zig code; only go to `lib/std` when something
here is missing. Paths in this file are relative to `<zig>/lib/std/`.

The single biggest change: **all I/O goes through an `std.Io` interface value**
that is passed explicitly to every file, directory, socket, clock and sleep call.
There is no `std.fs.cwd()`-style global I/O any more.

---

## 1. Toolchain and build

```
& "C:\Prog1\zig-x86_64-windows-0.17.0-dev\zig.exe" build --release   # ReleaseFast if preferred_optimize_mode set
& "C:\Prog1\zig-x86_64-windows-0.17.0-dev\zig.exe" build test --summary all
& "C:\Prog1\zig-x86_64-windows-0.17.0-dev\zig.exe" fmt --check src build.zig
& "C:\Prog1\zig-x86_64-windows-0.17.0-dev\zig.exe" init                 # scaffolds build.zig, build.zig.zon, src/
```

- `zig init` creates `build.zig.zon` with a `.fingerprint` field. Keep that file;
  it is easier than hand-writing it.
- Optimize modes are now lowercase enum tags: `.debug`, `.safe`, `.fast`, `.small`
  (`std.builtin.Optimize`). The old `.ReleaseFast` names still exist as deprecated
  aliases but `.Debug` **does not** work in `optimize != .Debug` comparisons.
- `b.standardOptimizeOption(.{ .preferred_optimize_mode = .fast })` makes
  `zig build --release` produce ReleaseFast.
- Module options: `b.createModule(.{ .root_source_file, .target, .optimize, .strip = true })`.
- Cache lives in `.zig-cache/` and `%LOCALAPPDATA%\zig`; add `.zig-cache/` and
  `zig-out/` to `.gitignore`.

Minimal `build.zig` used here:

```zig
const exe = b.addExecutable(.{
    .name = "fts",
    .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
    }),
});
b.installArtifact(exe);
const exe_tests = b.addTest(.{ .root_module = exe.root_module });
```

---

## 2. `main` signature and process init

`main` takes a `std.process.Init` (or `std.process.Init.Minimal`). This is how
you get the `Io`, allocators, args and environment:

```zig
pub fn main(init: std.process.Init) !void {
    const io = init.io;                         // std.Io, backed by std.Io.Threaded
    const arena = init.arena.allocator();       // process-lifetime allocator
    const gpa = init.gpa;                       // threadsafe general purpose allocator
    const args = try init.minimal.args.toSlice(arena);   // []const [:0]const u8, args[0] is exe
    const tok = init.environ_map.get("FTS_TOKEN");       // ?[]const u8, map is *Environ.Map
}
```

- `std.process.exit(code)` still exists.
- `std.debug.print` still works for stderr.
- Stdout: `var w: Io.File.Writer = .init(.stdout(), io, &buf); try w.interface.print(...); try w.interface.flush();`

Source: `process.zig` (`Init` at ~line 31), `process/Args.zig` (`toSlice`),
`process/Environ.zig` (`Map.get`), `start.zig` ~line 814 shows how `Init` is built.

---

## 3. `std.Io` basics

```zig
const Io = std.Io;
```

- `Io.Reader` / `Io.Writer` (`Io/Reader.zig`, `Io/Writer.zig`) are the generic
  buffered stream interfaces. Concrete streams (`File.Reader`, `net.Stream.Reader`)
  embed one as a field named `interface`; you always pass `&x.interface`.
- `Io.Writer.fixed(&buf)` writes into a fixed buffer; `w.buffered()` returns what
  was written. Handy for building small JSON bodies.
- Writer methods: `writeAll`, `writeByte`, `print(fmt, args)`, `printHex(bytes, .lower)`, `flush`.
- Reader methods: `takeDelimiterInclusive(byte)`, `readSliceShort(buf)` (fills the
  whole buffer unless EOF), `readSliceAll`, `discardAll64(n)`, `peek`, `take`.
- Format specifiers: `{s}` strings, `{d}` ints, `{x}` hex ints, `{t}` **error /
  enum tag name** (use `{t}` for `err`, not `{}`), `{d:0>6}` zero-pad.
- Time: `Io.Clock.awake.now(io)` (monotonic) / `Io.Clock.real.now(io)` return
  `Io.Timestamp{ .nanoseconds: i96 }` with `.toSeconds()`.
  `Io.Duration.fromSeconds(1)`; `io.sleep(.fromSeconds(1), .awake)` is cancelable
  (returns error union, `catch {}` it).

### Gotcha: `takeDelimiterExclusive` does not consume the delimiter

`takeDelimiterExclusive('\n')` returns the line but leaves `'\n'` in the stream, so
the next call returns an empty slice (looks like a blank line). For line-based
protocols use `takeDelimiterInclusive('\n')` and `std.mem.trimEnd(u8, line, "\r\n")`.
Returns `error.EndOfStream` on closed connection, `error.StreamTooLong` if the line
exceeds the reader buffer, `error.ReadFailed` on socket error.

---

## 4. Files and directories (`Io/Dir.zig`, `Io/File.zig`)

`std.fs.File`/`std.fs.Dir` are now `std.Io.File` / `std.Io.Dir`. Every call takes `io`.

```zig
const Dir = Io.Dir; const File = Io.File;

const root = try Dir.cwd().openDir(io, path, .{ .iterate = true });   // iterate needed to list
defer root.close(io);

const f = try root.openFile(io, "a/b.txt", .{});                          // .mode = .read_only default
const f2 = try root.openFile(io, rel, .{ .mode = .write_only, .allow_directory = false });
defer f.close(io);
const st = try f.stat(io);          // st.size: u64, st.kind: File.Kind (.file/.directory/...),
                                    // st.mtime: Io.Timestamp (ns since epoch, i96)
const st2 = try root.statFile(io, "name", .{});

// positional I/O — threadsafe, no seek state; returns 0 at EOF
const n = try f.readPositional(io, &.{buf[0..want]}, offset);
try f.writePositionalAll(io, bytes, offset);

const out = try root.createFile(io, "x.part", .{ .truncate = true });     // .truncate=false to append/patch
try root.createDirPath(io, "a/b/c");                                       // mkdir -p
const status = try root.createDirPathStatus(io, rel, .default_dir);       // .created / .existed
try Dir.rename(root, "old", root, "new", io);                             // note: io is LAST arg; replaces target
try root.deleteFile(io, rel);      // error.IsDir / AccessDenied for directories on Windows
try root.deleteDir(io, rel);       // error.DirNotEmpty
try root.deleteTree(io, rel);      // recursive
```

Sub-paths use `/` separators and are WTF-8 on Windows; `"."` means the dir itself
(empty string is not valid).

### Iterating

```zig
var it = dir.iterate();                     // dir must be opened with .iterate = true
while (try it.next(io)) |entry| {           // entry.name (invalidated by next call), entry.kind
    const sub = try dir.openDir(io, entry.name, .{ .iterate = true });
}
```
`Entry` has only `name`, `kind`, `inode`; call `dir.statFile(io, name, .{})` for size/mtime.

### Timestamps

- `File.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = ns } } })` works on
  Windows (needs the file opened with write access).
- **`Dir.setTimestamps` panics with "TODO implement dirSetTimestamps windows"** — never
  use the path-based version on Windows.

### Error sets worth handling

`File.OpenError`: `FileNotFound`, `NotDir`, `IsDir`, `AccessDenied`, `PermissionDenied`,
`BadPathName`, `NameTooLong`. `CreateDirPathError` includes `PathAlreadyExists`, `NotDir`.

---

## 5. Networking (`Io/net.zig`)

`std.net` is gone; it is `std.Io.net`.

```zig
const net = Io.net;
const address: net.IpAddress = .{ .ip4 = .unspecified(port) };    // or .loopback(port), .parse
var server = try address.listen(io, .{ .reuse_address = true, .kernel_backlog = 256 });
defer server.deinit(io);
const bound_port = server.socket.address.getPort();               // resolved port when port was 0

while (true) {
    const stream: net.Stream = try server.accept(io);             // blocking
    // stream.socket.handle, stream.socket.address (peer)
}

var reader = stream.reader(io, read_buf);   // net.Stream.Reader; use &reader.interface
var writer = stream.writer(io, write_buf);  // net.Stream.Writer; use &writer.interface
stream.close(io);
```

- `accept` errors that are safe to `continue` on: `ConnectionAborted`, `ProtocolFailure`, `BlockedByFirewall`.
- Writer errors surface as `error.WriteFailed` from the `Io.Writer` interface; the real
  cause is in `writer.err`.
- `Io.Writer.sendFile` → `netWriteFile` is **unimplemented** in `Io.Threaded`
  (returns `error.Unimplemented`, callers fall back to read+write). Do not expect
  zero-copy; plain `readPositional` + `writeAll` loops with a 256 KB buffer are fine.

### Socket options on Windows

Sockets from `Io.Threaded` are raw `\Device\Afd` NT handles, **not** registered with
Winsock, so `ws2_32.setsockopt` fails. Set options with the AFD ioctl instead:

```zig
var value: u32 = 1;
const info: windows.AFD.SOCKOPT_INFO = .{
    .mode = .set, .level = windows.ws2_32.IPPROTO.TCP, .optname = windows.ws2_32.TCP.NODELAY,
    .optval = &value, .optlen = @sizeOf(u32),
};
var iosb: windows.IO_STATUS_BLOCK = undefined;
const status = windows.ntdll.NtDeviceIoControlFile(sock, null, null, null, &iosb,
    windows.IOCTL.AFD.SOCKOPT, @ptrCast(&info), @sizeOf(windows.AFD.SOCKOPT_INFO), null, 0);
if (status == .PENDING) _ = windows.ntdll.NtWaitForSingleObject(sock, .FALSE, null);
```
(`windows.BOOLEAN` is an enum-like type: use `.FALSE`/`.TRUE`, there is no `windows.FALSE`.)
On POSIX: `std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one))`.

Do not set `SO_SNDBUF`/`SO_RCVBUF` on Windows; it disables autotuning.

---

## 6. Threads and concurrency

- `std.Thread.spawn(.{}, func, .{ args... })` still works and is the simplest way to
  do one-thread-per-connection. Call `.detach()` or `.join()`. Default stack 16 MB.
- Threads spawned this way can use the `Io` from `init.io` freely; `Io.Threaded`
  only uses its thread-local bookkeeping for cancellation, which is skipped when
  the thread was not spawned by it.
- `std.atomic.Value(i64)`: `.init(0)`, `.load(.monotonic)`, `.store(v, .monotonic)`, `.fetchAdd(1, .monotonic)`.
- Mutex: `std.Thread.Mutex` is gone; use `Io.Mutex` (`var m: Io.Mutex = .init; m.lockUncancelable(io); m.unlock(io);`).
- Array of optionals init: `var a: [n]?T = @splat(null);` (`.{null} ** n` is rejected by the formatter rule about `**` spacing when written inline).
- Worker-pool pattern used in `/grep`: collect work into an `ArrayList`, atomic `next` index, N `std.Thread.spawn` workers plus the calling thread, join all. A per-request pool is fine; spawning 8 threads costs well under a millisecond.
- Perf note: on Windows the first open of a freshly written file costs ~5 ms (Defender). Sequential per-file work looks 100x slower cold than warm; parallelize file opens.
- The "native" alternatives are `io.async(func, args)` / `io.concurrent(func, args)`
  returning `Io.Future(T)` with `.await(io)` / `.cancel(io)`, and `Io.Group`. Not
  needed for this project.

---

## 7. Misc std API spellings that changed

| Need | 0.17-dev spelling |
|---|---|
| ArrayList | `var l: std.ArrayList(u8) = .empty; try l.append(gpa, x); l.deinit(gpa);` (allocator passed per call) |
| SHA-256 | `std.crypto.hash.sha2.Sha256.init(.{})`, `.update(b)`, `.final(&out)`, `Sha256.digest_length` |
| Hex output | `writer.printHex(bytes, .lower)` |
| Case-insensitive compare | `std.ascii.eqlIgnoreCase(a, b)` |
| Split / trim | `std.mem.splitScalar(u8, s, '/')`, `std.mem.trim`, `trimEnd`, `startsWith`, `endsWith` |
| Substring search | `std.mem.find(u8, hay, needle)`, `findScalar`, `findScalarLast`, `findPos` (the `indexOf*` names are deprecated aliases) |
| Case-insensitive search | `std.ascii.findIgnoreCase(hay, needle)`, `startsWithIgnoreCase`, `toLower(c)` |
| Read whole file | `dir.readFileAlloc(io, sub_path, gpa, .limited(n))` → `error.StreamTooLong` if ≥ n. **Avoid for many files**: it was ~30% slower per file than `openFile` + `stat` + `gpa.alloc(size)` + `readPositionalAll(io, buf, 0)`, which is what `/grep` uses. |
| ArrayList of slices | `var l: std.ArrayList([]const u8) = .empty; try l.append(gpa, try gpa.dupe(u8, s)); for (l.items) \|p\| gpa.free(p); l.deinit(gpa);` |
| ArrayList(u8) as buffer | `try l.appendSlice(gpa, bytes); l.clearRetainingCapacity(); l.items` |
| Growable writer | `var a: Io.Writer.Allocating = .init(gpa); try a.writer.print(...); a.written(); a.deinit();` |
| Regex | none in std. `src/vendor/mvzr.zig` (vendored, see section 7b) provides a small engine |
| Parse int | `std.fmt.parseInt(u64, s, 10)` |
| bufPrint | `std.fmt.bufPrint(&buf, "...", .{})` — escape braces as `{{` `}}` |
| Constants | `std.time.ns_per_s`, `ns_per_us` |

- A function parameter cannot shadow a top-level declaration
  (`fn setNoDelay(handle: ...)` failed because a fn named `handle` existed).
- `@memcpy(dst[0..n], src)` requires equal lengths.
- `for (a, b) |x, y|` multi-object for loops require equal lengths.
- Tests: `test "name" { try std.testing.expectEqualStrings(...); expectError(error.X, f()); }`
  and run with `zig build test`.

---

## 7a. Child processes (`process.zig`, `process/Child.zig`)

```zig
var child = try std.process.spawn(io, .{
    .argv = &.{ "git", "status" },           // argv[0] resolved via PATH + PATHEXT on Windows
    .cwd = .{ .dir = some_dir },             // or .{ .path = "..." } or .inherit
    .environ_map = &map,                     // ?*const Environ.Map, replaces the whole environment
    .stdin = .ignore, .stdout = .pipe, .stderr = .pipe,   // .inherit | .ignore | .pipe | .close | .{ .file = f }
    .create_no_window = true,                // Windows
    .pgid = 0,                               // POSIX: own process group (then kill(-pid) kills the tree)
});
// child.id: ?Id  (HANDLE on Windows, pid_t on POSIX); child.stdin/stdout/stderr: ?File
const n = try child.stdout.?.readStreaming(io, &.{buf});   // error.EndOfStream at EOF
try child.stdin.?.writeStreamingAll(io, bytes); child.stdin.?.close(io); child.stdin = null;
const term = try child.wait(io);             // .exited: u8 | .signal | .stopped | .unknown; closes all handles
child.kill(io);                              // terminate + wait + cleanup (do not race it with wait())
```

- `std.process.run(gpa, io, .{...})` is the collect-everything convenience.
- Environment: `init.environ_map` (`*Environ.Map`), `map.clone(gpa)`, `map.put(k, v)`,
  `map.createWindowsBlock(gpa, .{})` → UTF-16 block for `CreateProcessW`.
- JSON: `std.json.parseFromSlice(std.json.Value, gpa, bytes, .{})` → `Parsed` with `.value`
  (`.object` is a map with `.get(key)` / `.iterator()`, `.array.items`, `.string`, `.integer`, `.float`) and `.deinit()`.
- Base64: `std.base64.standard.Encoder.encode(dest, src)` returns the written slice;
  `Decoder.calcSizeForSlice(b64)` then `Decoder.decode(dest, b64)`.

Gotchas found while writing `/exec`:

- **Reading two pipes needs two threads** (or the child blocks when one pipe fills). `/exec`
  uses one pump thread per pipe plus a timer thread, all writing frames under an `Io.Mutex`.
- **`wait` and `kill` both clean up the Child**; calling them from two threads races. To stop a
  child from another thread, terminate it through a separate handle (a Job Object) and let the
  owning thread call `wait`.
- **Killing only the child leaves grandchildren alive holding the pipes**, so the pumps never
  see EOF. Windows fix: `CreateJobObjectW` + `AssignProcessToJobObject` right after spawn,
  `TerminateJobObject` to kill the tree, and `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` so children
  die if the server dies. These are declared as `extern "kernel32"` in `main.zig` (std does not
  wrap them). POSIX: `.pgid = 0` and `std.posix.kill(-pid, .KILL)`.
- **Windows exit codes are truncated to `u8`** by `Child.wait`. Call `GetExitCodeProcess` on
  `child.id.?` (after `NtWaitForSingleObject`) before `wait` to get the 32-bit value.
- **`cmd.exe /c <string>` cannot be done with `std.process.spawn`.** Zig quotes argv with C
  runtime rules (`\"`), which `cmd.exe` does not understand, so any shell string containing
  quotes breaks. Re-parsing tricks (env var expansion, nested cmd, temp .bat) all change
  semantics. `spawnShellWindows` calls `CreateProcessW` directly with
  `cmd.exe /d /s /c "<string>"` (what Python's `shell=True` does), creating its own pipes with
  `CreatePipe` and wrapping the handles as `File{ .handle = h, .flags = .{ .nonblocking = false } }`,
  which `readStreaming` / `writeStreamingAll` accept.
- **Handle inheritance:** `CreateProcessW(bInheritHandles=TRUE)` inherits every inheritable
  handle that exists at that instant, so concurrent spawns must be serialized
  (`server.spawn_mutex`) or a pipe end leaks into an unrelated child and never reports EOF.
- `Dir.realPath` may return a `\\?\` prefixed path; `cmd.exe` refuses that as a current
  directory, so the prefix is stripped.
- Declaring your own `extern "kernel32" fn` with `c_int`/`u32` parameters is simpler than
  using std's typed wrappers (std's `BOOL`/`BOOLEAN` are enum-like: `.TRUE` / `.FALSE`).

---

## 7b. Vendored regex: mvzr

`src/vendor/mvzr.zig` is https://github.com/mnemnion/mvzr v0.3.12 (MIT, single
file, license in `src/vendor/LICENSE-mvzr`). It targets Zig 0.15/0.16 and needed
two kinds of patches for 0.17-dev, both marked `// patched for Zig 0.17`:

- The array-repeat operator `x ** n` no longer exists (error: "binary operator
  '*' has whitespace on one side"). Field defaults became `@splat(.{ ... })`; the
  `"a" ** 2048` test strings became `&@as([2048]u8, @splat('a'))` and a comptime
  block. Its own 31 tests then pass with `zig test src/vendor/mvzr.zig`.
- Note: a `test` block inside an imported file is analyzed when the importing
  file is tested, so vendored test code must compile too.

API used:

```zig
const mvzr = @import("vendor/mvzr.zig");
const re: mvzr.Regex = mvzr.compile(pattern) orelse return error.BadRegex; // ?Regex, value type, threadsafe to share read-only
re.isMatch(line)                 // bool
re.match(hay)                    // ?Match{ .slice, .start, .end }
re.iterator(hay)                 // all matches
```

Limits: `Regex` = `SizedRegex(64 ops, 8 char sets)`; longer patterns fail to
compile (use `mvzr.SizedRegex(n, m)` for bigger). ASCII only for classes and
case handling; no `(?i)` flag, so `/grep` lowercases both the line and the
pattern's literal characters for `ignore_case`.

`src/main.zig` wraps it: `const Regex = mvzr.SizedRegex(256, 32)` for a larger
budget, and `normalizePattern()` rewrites what mvzr lacks but which is
equivalent for per-line match/no-match: `(?:` / `(?P<n>` / `(?<n>` → `(`,
leading `(?i)(?m)(?s)` → ignore_case flag, `\A` → `^`, `\Z` `\z` → `$`,
`[[:alpha:]]`-style classes → ranges. It returns `error.Unsupported` for
lookaround, backreferences, `\p`, `(?#`, `(?x`, so the server answers 400
instead of matching wrongly. Unit tests in `main.zig` cover both the rewrite
and that the results compile and match in mvzr.

**Silent-acceptance trap** (verified with a probe): `(?<=x)y`, `(?=x)y`, `(?!x)y`,
`(?i)abc`, `(?P<n>a)` and `(a)\1` all *compile* but mean something else;
`(?:ab)+` and `[unclosed` fail to compile; `[[:alpha:]]` compiles and never
matches. So the Python client screens patterns (`server_regex_ok`) and runs
those locally instead of relying on a 400 from the server.

---

## 8. Where to look in `lib/std` when something is missing

| Topic | File | Tip |
|---|---|---|
| Io interface, Clock, Timestamp, Future, async | `Io.zig` | `Timestamp` ~line 1015, `Clock` ~830 |
| Reader/Writer methods | `Io/Reader.zig`, `Io/Writer.zig` | grep `^pub fn` |
| Files | `Io/File.zig`, `Io/File/Reader.zig`, `Io/File/Writer.zig` | `Stat` struct ~line 57 |
| Dirs | `Io/Dir.zig` | option structs are right above each fn |
| Sockets | `Io/net.zig` | `IpAddress` ~57, `Stream` ~1267, `Server` ~1432 |
| Actual OS behaviour / TODO panics | `Io/Threaded.zig` (19k lines) | grep `@panic("TODO` to find unimplemented paths before relying on an API |
| Windows structs/ioctls | `os/windows.zig`, `os/windows/ntdll.zig`, `os/windows/ws2_32.zig` | `AFD` structs ~1298, `IOCTL.AFD` ~2300 |
| Template project | `<zig>/lib/init/` | canonical `main(init: std.process.Init)` example |

Fast way to discover an API: `Grep` for `^pub (fn|const) \w+` in the file, then read
only the surrounding 50 lines.
