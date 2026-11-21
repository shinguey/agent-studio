# fts — simple HTTP file transfer server (Zig)

A single small `fts.exe` that serves one folder over plain HTTP, plus a Python
helper module, so a Python agent can copy files to and from a remote Windows PC
quickly over a trusted LAN. See `file-transfer-server-requirements.md` for the
requirements this implements.

- Zig **0.17.0-dev.2338** (`C:\Prog1\zig-x86_64-windows-0.17.0-dev`). The HTTP
  layer is hand written on `std.Io` sockets, so it does not depend on `std.http`.
- No dependencies beyond the vendored regex engine zig-regex (`src/vendor/zig-regex`, MIT); ~1.2 MB with -Doptimize=ReleaseSmall.
- One thread per connection with keep-alive; 256 KB file buffers, `TCP_NODELAY`.
- Files are streamed, never loaded whole; listings stream one JSON line per entry.

Working on the Zig code? Read `docs/ZIG_0.17_NOTES.md` first: it lists the
0.17-dev `std.Io` API spellings and gotchas so you do not have to re-read `lib/std`.

## Quick start for an agent

Everything you need is two files: `zig-out/bin/fts.exe` (runs on the remote
Windows PC) and `client/fts_client.py` (runs wherever your Python code runs).

**1. Put `fts.exe` on the remote PC and start it there.** From a Jupyter kernel
on that PC, something like:

```python
import subprocess
p = subprocess.Popen(
    [r"C:\tools\fts.exe", "--root", r"C:\work", "--port", "0", "--token", "secret",
     "--idle-timeout", "3600"],
    stdout=subprocess.PIPE, text=True)
port = int(p.stdout.readline().split("=")[1])   # first line is "READY port=<n>"
print(port)
```

Use a fixed `--port` if you would rather not read it back. Windows Firewall must
allow inbound TCP on that port (or the remote PC must be on a private network
with "allow" for the exe). The server exits by itself after `--idle-timeout`
seconds without requests, so restart it if `ping()` fails.

**2. On your side, copy `fts_client.py` next to your code, `pip install requests`, and:**

```python
from fts_client import Client, FtsError

c = Client("http://<remote-ip>:<port>", token="secret")
c.ping()

print(c.read_text("notes/todo.md"))                     # small text file into memory
c.write_text("scripts/job.py", "print('hello')\n")      # write text, parent folders created
c.grep("def main", "src", glob="*.py")                  # [Match(path, line, text), ...]
c.replace("localhost", "10.0.0.5", "src", glob="*.cfg") # {path: replacements}
c.upload("data.csv", "in/data.csv")                     # -> C:\work\in\data.csv
c.download("out/result.parquet", "result.parquet")
c.sync("./src", "src", mode="push")                     # only changed files
entries = c.list("out")                                 # [Entry(path, type, size, mtime), ...]

try:
    c.download("missing.txt", "x.txt")
except FtsError as e:
    print(e.status, e.message)                          # 404 not found

c.shutdown()                                            # optional, stops the server
```

**Running commands.** Start the server with `--allow-exec`, then:

```python
r = c.exec("dir /b", cwd="src")                        # string = shell command (cmd.exe /c)
print(r.returncode, r.stdout, r.stderr)
r = c.exec(["git", "status", "--short"], cwd="repo")     # list = program + args, no shell, no quoting issues
r = c.exec(["python", "build.py"], timeout=600, check=True, env={"MODE": "release"})
r = c.exec(["python", "-"], stdin="print(6 * 7)")       # feed stdin
c.exec("npm test", on_stdout=lambda b: print(b.decode(), end=""))   # live output
```


All remote paths are relative to `--root`, use `/`, and cannot leave the root.
Every call is synchronous and raises `FtsError` (with `.status` and `.message`)
on a server error, or a `requests` exception if the server is unreachable.

## Build

```
zig build --release          # -> zig-out/bin/fts.exe  (ReleaseFast, stripped)
zig build test               # unit tests (path cleaning, ranges, mtime, token)
python tests/e2e_test.py     # end-to-end tests against zig-out/bin/fts.exe
```

## Run

```
fts.exe --root <folder> --port <n> --token <string> [--read-only] [--allow-exec] [--idle-timeout <seconds>]
```

| Option | Default | Notes |
|---|---|---|
| `--root` | required | Folder that is served. Nothing outside it is reachable. |
| `--port` | required | `0` picks a free port. |
| `--token` | required | Shared secret. Falls back to env var `FTS_TOKEN`. |
| `--read-only` | off | Refuse `PUT`, `DELETE`, `/mkdir`, `/commit`. |
| `--allow-exec` | off | Enable `POST /exec`: run commands on this machine. See the security note below. |
| `--idle-timeout` | `300` | Exit after this many seconds without any request activity. `0` disables. |

The server prints `READY port=<n>` on stdout once it is listening.

## HTTP API

Every request needs `Authorization: Bearer <token>`; anything else gets `401`.
Paths are relative to `--root`, use `/`, and are percent-decoded. Paths with
`..`, drive letters, backslashes or characters Windows forbids in names get `403`.

| Method | Path | What it does |
|---|---|---|
| `GET` | `/files/<path>` | Download. Supports `Range: bytes=a-b`, `bytes=a-`, `bytes=-n` (→ `206`, `416` if unsatisfiable). Response headers `X-Size` and `X-Mtime`. |
| `HEAD` | `/files/<path>` | `X-Size` (bytes) and `X-Mtime` (Unix seconds, 6 decimals). `404` if missing. |
| `PUT` | `/files/<path>` | Upload. Body length from `Content-Length`. Creates parent folders. Optional `X-Mtime` sets the modified time. Written to `<path>.part` then renamed → `201`. |
| `PUT` + `Content-Range: bytes a-b/total` | `/files/<path>` | Writes that byte range into `<path>.part` without finishing it → `200`. Any number of ranges may be sent in parallel or resumed. |
| `POST` | `/commit/<path>?size=<n>` | Renames `<path>.part` to `<path>` once all ranges are in. `409` if the size does not match. Optional `X-Mtime`. → `201` |
| `DELETE` | `/files/<path>[?recursive=1]` | Delete a file or empty folder (`204`), or a whole tree with `recursive=1`. `409` for a non-empty folder without it. The root itself is refused (`403`). |
| `GET` | `/list/<folder>[?recursive=1]` | Chunked stream of JSON lines `{"path","type":"file"\|"dir","size","mtime"}`. `path` is relative to `<folder>`. `.part` files are hidden. |
| `POST` | `/mkdir/<folder>` | Create a folder and any parents. `201` created / `200` existed. |
| `GET` | `/hash/<path>` | `{"sha256":"…","size":n,"start":0,"length":n}`. Accepts `Range` to hash part of a file. |
| `GET` | `/grep/<folder>?q=<text>` | Text search under `<folder>`. `q` is literal, or a regex with `regex=1` (engine: vendored [zig-regex](https://github.com/zig-utils/zig-regex), PCRE-style: lookaround, backreferences, named groups, inline flags, POSIX classes; `\G`, `\g<..>`, `\N{..}` and what it cannot compile → `400 bad regex`)`, named groups, `(?i)`, `\A \Z` and POSIX classes; unsupported syntax → `400 bad regex: unsupported syntax`). Options: `glob=*.py` (repeatable, matched on file name or relative path), `ignore_case=1`, `recursive=0`, `max=<matches>` (10000), `max_size=<bytes>` (10 MB). Streams JSON lines `{"path","line","text"}` then `{"done":true,"files","matches","truncated"}`. Binary files (NUL byte) and `.part` files are skipped; `text` is cut at 4096 bytes. |
| `POST` | `/exec` | Run a command (needs `--allow-exec`, else `403`). JSON body: `argv` (array: program + arguments, no shell) **or** `shell` (string for `cmd.exe /c` on Windows, `sh -c` elsewhere); optional `cwd` (relative to root), `timeout` (seconds), `stdin` (text) or `stdin_b64`, `env` (object, added to the server's environment). Response is a live stream of JSON lines: `{"o":"<base64 stdout>"}`, `{"e":"<base64 stderr>"}`, `{"hb":1}` heartbeat every 10 s, and last `{"exit":<code>,"term":"exited","timed_out":false,"ms":<n>}`. A command that cannot start gets `400 spawn failed: <reason>`. |
| `POST` | `/proc` | Start a process that keeps running between requests (an interpreter whose variables stay; needs `--allow-exec`). JSON body: `argv`, optional `cwd`, `env`, `idle` (seconds unused before it is killed; 3600). Answer: `{"id":"<hex>"}`. At most 64 at once. |
| `POST` | `/proc/<id>/io?until=<text>` | Writes the body to its stdin, then streams its output (stdout and stderr) as `{"o":"<base64>"}` lines, `{"hb":1}` every 10 s, and last `{"until":"<line>"}` once a line starting with `<text>` came (that line is not in the output), or `{"exit":<code>}` when it ended (it is then gone). One at a time per process (`409`). A client that goes away leaves the process running. |
| `POST` | `/proc/<id>/write` | Writes the body to its stdin, even while an `/io` waits (an interrupt, say). |
| `DELETE` | `/proc/<id>` | Kills it and what it started. |
| `GET` | `/ping` | `{"ok":true}` |
| `POST` | `/shutdown` | Replies then exits. |

Status codes: `200/201/204` OK, `206` partial, `400` bad request, `401` bad token,
`403` path not allowed / read-only, `404` not found, `409` conflict, `416` bad range.

## Python client

`client/fts_client.py` needs only `requests`.

```python
from fts_client import Client

c = Client("http://192.168.1.20:8080", token="secret")   # or FTS_TOKEN env var

# small files straight from / to memory
text = c.read_text("config/settings.toml")               # str  (read_bytes for bytes)
c.write_text("scripts/run.py", "print('hi')\n")          # creates parent folders
c.read_many(["a.txt", "b.txt"])                          # {"a.txt": "...", "b.txt": "..."}
c.write_many({"a.txt": "A", "b.bin": b"\x00"})
c.exists("a.txt")

# search and replace across text files (binary files skipped)
for m in c.grep("needle", "project", glob="*.py", regex=False):   # literal: runs on the server
    print(m)                                             # project/app.py:12: needle = 1
c.grep(r"TODO|FIXME", "project", glob=["*.py", "*.md"], ignore_case=True)  # regex: also on the server
c.grep(r"(?<=import )\w+", "project")                    # Python-only syntax: fetched, matched locally
c.replace("old_name", "new_name", "project", glob="*.py", dry_run=True)   # {path: count}
c.replace(r"version = \"(\d+)\"", r'version = "\1-dev"', "project", glob="setup.py")
c.text_files("project", glob="*.py")                     # the paths grep/replace would touch

# run commands on the server machine (server started with --allow-exec)
r = c.exec("dir /b", cwd="project")                    # ExecResult: returncode, stdout, stderr, timed_out, duration, ok
r = c.exec(["git", "log", "-1"], cwd="project", timeout=30, check=True)

# files on disk
c.upload("big.bin", "incoming/big.bin", verify=True)     # parallel ranges for large files, resumable
c.download("results/out.csv", "out.csv")                 # resumable, keeps mtime
c.upload_many([("a.txt", "in/a.txt"), ("b.txt", "in/b.txt")])
c.download_many([("in/a.txt", "a.txt")])
c.upload_dir("./project", "project", exclude=["*.tmp", "build/"])
c.download_dir("project", "./copy")
for e in c.list("project", recursive=True): print(e.path, e.size, e.mtime)
c.stat("project/a.txt")     # Entry or None
c.hash("project/a.txt")
c.mkdir("x/y"); c.delete("x", recursive=True)

plan = c.sync("./project", "project", mode="push", delete=True, dry_run=True, exclude=["*.tmp"])
print(plan)                 # mkdir=… copy=… delete=… unchanged=…
c.sync("./project", "project", mode="push", delete=True)
c.sync("./results", "results", mode="pull", verify=True)
```

Client options: `workers` (threads, default 8), `chunk_size` (32 MB),
`parallel_threshold` (files ≥ 64 MB use parallel ranges).

`exec(command, cwd="", timeout=None, stdin=None, env=None, check=False, encoding="utf-8", on_stdout=None, on_stderr=None)`
runs a command on the server machine. A **list** is executed directly as
program + arguments, which is exact and needs no quoting. A **string** goes
through the shell with the same semantics as Python's
`subprocess.run(..., shell=True)`, so pipes, `&&`, redirection, quotes and
`%VAR%` work. `cwd` is relative to the server root. On `timeout` the command
**and everything it started** is killed and `timed_out` is set. `check=True`
raises `ExecError` (with `.result`) on a non-zero exit or timeout. Output is
decoded with `encoding` (errors replaced); raw bytes are in `stdout_bytes` /
`stderr_bytes`. Windows console tools often use an OEM code page, so pass
e.g. `encoding="cp437"` or `"mbcs"` if text looks wrong; for Python children
use `python -X utf8`. The command gets no stdin unless `stdin=` is given, so
it cannot hang waiting for input. If the HTTP connection drops or the server
exits, the command tree is killed.

`grep` runs on the server (`/grep`) whenever it can, so no file contents cross
the network and it scales to large trees. Literal searches (`regex=False`)
always do. Regex searches (the default) do when the pattern uses only what the
server supports: literals, `.`, classes `[a-z]` and POSIX `[[:alpha:]]`,
`\w \d \s `, anchors `^ $ \A \Z`, alternation `|`, capturing,
non-capturing `(?:)` and named `(?P<n>)` groups, leading flags `(?i)` `(?m)`
`(?s)`, quantifiers `* + ? {m,n}` and lazy/possessive forms (up to 256 ops per
pattern). Patterns with lookaround, backreferences, `(?x)` or `\p{..}` are
matched on the client with Python `re` after fetching candidate files in
parallel (fine for a few thousand small files). `server=False` forces local
matching, `server=True` raises instead of falling back. `server_grep(...)`
calls the endpoint directly and `c.last_grep_summary` holds its file/match
counts. `files=[...]` searches an explicit list; `max_file_size` (10 MB) and
NUL detection skip big and binary files in both
modes. `replace` asks the server which files contain the pattern, fetches only
those, substitutes with Python `re` (so any Python syntax works), preserves line
endings and non-UTF-8 bytes, and writes back only files that change; use
`dry_run=True` first.

Sync rules: a file is unchanged when size and mtime match within 2 s; with
`verify=True` such files are also compared by SHA-256. Deletes happen only with
`delete=True`; `dry_run=True` returns the plan and changes nothing. Excludes are
`fnmatch` patterns matched against the relative path and the file name; a
pattern ending in `/` excludes a folder.

Resume: downloads go to `<local>.part` (sequential downloads resume from its
size; parallel ones keep finished chunks in `<local>.part.json`). Parallel
uploads keep finished chunks in `<local>.upload.json` and reuse the server-side
`.part` file.

There is also a tiny CLI: `python client/fts_client.py http://host:port --token T ls|get|put|rm|hash|sync|ping|shutdown …`.

## Security

- Everything is plain HTTP with one shared bearer token: use it only on a
  network you trust. Anyone who can sniff the traffic can read the token.
- `--allow-exec` turns the server into remote command execution with the
  rights of the account that started it. `cwd` is confined to `--root`, but
  the command itself can touch anything that account can, so `--root` and
  `--read-only` are **not** a sandbox once exec is on. Leave the flag off
  unless you need it, use a long random token, and prefer a firewall rule
  limited to the client's address.

## Notes

- Socket buffers are left to Windows' autotuning: setting `SO_SNDBUF`/`SO_RCVBUF`
  explicitly on Windows disables dynamic tuning, which is slower on a LAN.
  Throughput comes from the large user-space buffers and parallel ranges.
- Loopback measurement in the e2e test: ~300 MB/s each direction for a 100 MB
  file with 8 MB chunks, i.e. gigabit Ethernet will be the limit.
- `/grep` reads files on 8 threads. On Windows the first open of a freshly
  written file costs ~5 ms (antivirus scan), so a cold search of 5000 files
  takes ~3 s; the same search warm takes ~0.04 s. `tests/bench_grep.py`
  reproduces this.
- The idle timer counts time since the last request activity, including chunks
  of an in-progress transfer, so a slow transfer never triggers it.
- `/exec` on Windows puts each command in a Job Object, which is how a
  timeout, a dropped connection or a server exit kills grandchildren too. A
  dropped connection is noticed at the next output or heartbeat (≤ 10 s).
  The exit code is the full 32-bit value (e.g. `3221225477` for a crash).
- `.part` files are addressable through `/files/` (e.g. `HEAD` to find a resume
  offset) but hidden from `/list`.
- Chunked request bodies (`Transfer-Encoding: chunked`) are rejected; clients
  always send `Content-Length`.
- The server runs on Linux/macOS too (`zig build -Dtarget=x86_64-linux`), but
  has only been tested on Windows.
