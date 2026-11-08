"""
fts_client - Python helper for the fts file transfer server.

Only depends on `requests`. All paths on the remote side use forward slashes
and are relative to the folder the server was started with.

    from fts_client import Client
    c = Client("http://192.168.1.20:8080", token="secret")
    c.upload("big.bin", "incoming/big.bin")
    c.download("results/out.csv", "out.csv")
    c.sync("./project", "project", mode="push", delete=True)
"""

from __future__ import annotations

import base64
import fnmatch
import hashlib
import json
import os
import re
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath
from typing import Callable, Iterable, Optional
from urllib.parse import quote

import requests
from requests.adapters import HTTPAdapter

__all__ = ["Client", "Entry", "ExecError", "ExecResult", "FtsError", "Match", "SyncPlan", "server_regex_ok"]

MTIME_TOLERANCE = 2.0  # seconds
PART_SUFFIX = ".part"
_MB = 1024 * 1024


class FtsError(Exception):
    """Raised when the server answers with an error status."""

    def __init__(self, status: int, message: str, path: str = ""):
        super().__init__(f"{status} {message}" + (f" ({path})" if path else ""))
        self.status = status
        self.message = message
        self.path = path


@dataclass
class Entry:
    path: str  # relative to the listed folder, forward slashes
    type: str  # "file" or "dir"
    size: int
    mtime: float

    @property
    def is_dir(self) -> bool:
        return self.type == "dir"


@dataclass
class ExecResult:
    """Outcome of Client.exec()."""

    returncode: Optional[int]  # process exit code (None if it could not be determined)
    stdout: str
    stderr: str
    timed_out: bool  # True if the server killed the command at the timeout
    duration: float  # seconds, measured on the server
    stdout_bytes: bytes = b""
    stderr_bytes: bytes = b""

    @property
    def ok(self) -> bool:
        return self.returncode == 0 and not self.timed_out

    def __str__(self) -> str:
        return f"exit={self.returncode} timed_out={self.timed_out} {self.duration:.2f}s"


class ExecError(FtsError):
    """Raised by exec(check=True) when the command fails; `.result` has the output."""

    def __init__(self, result: ExecResult, command):
        reason = "timed out" if result.timed_out else f"exit code {result.returncode}"
        super().__init__(0, f"command failed ({reason}): {command!r}\n{result.stderr[-2000:]}")
        self.result = result


@dataclass
class Match:
    path: str  # remote path
    line: int  # 1-based line number
    text: str  # the matching line without its newline

    def __str__(self) -> str:
        return f"{self.path}:{self.line}: {self.text}"


# The server rewrites (?:...), named groups, leading (?i)(?m)(?s), \A \Z \z and
# POSIX classes itself. What remains client-only: lookaround, backreferences
# (\1, (?P=name)), comments (?#), verbose mode (?x), other inline flags, and
# unicode / anchor escapes \p \P \G \g<..> \N{..}.
_LOOKAROUND_OR_SPECIAL = re.compile(r"\(\?(?:[=!#xuaL]|<[=!]|P=|[imsxuaL]*-)")
_BAD_ESCAPE = re.compile(r"(?<!\\)\\(?:[1-9pPGgN])")


def server_regex_ok(pattern: str) -> bool:
    """True if the server's regex engine can run `pattern` faithfully."""
    return _LOOKAROUND_OR_SPECIAL.search(pattern) is None and _BAD_ESCAPE.search(pattern) is None


def _compile(pattern: str, regex: bool, ignore_case: bool):
    flags = re.IGNORECASE if ignore_case else 0
    return re.compile(pattern if regex else re.escape(pattern), flags)


@dataclass
class SyncPlan:
    mkdir: list[str] = field(default_factory=list)  # destination folders to create
    copy: list[str] = field(default_factory=list)  # relative paths to copy
    delete: list[str] = field(default_factory=list)  # destination paths to delete
    unchanged: int = 0
    bytes_to_copy: int = 0

    def __str__(self) -> str:
        return (
            f"mkdir={len(self.mkdir)} copy={len(self.copy)} ({self.bytes_to_copy} bytes) "
            f"delete={len(self.delete)} unchanged={self.unchanged}"
        )


class _FileSlice:
    """A read()-able view of `length` bytes of a file starting at `offset`.

    Has __len__ so requests sends it with a Content-Length header instead of
    chunked encoding, which the server does not accept.
    """

    def __init__(self, path: str, offset: int, length: int, on_progress=None):
        self._f = open(path, "rb")
        self._f.seek(offset)
        self._remaining = length
        self._len = length
        self._on_progress = on_progress

    def __len__(self) -> int:
        return self._len

    def read(self, n: int = -1) -> bytes:
        if self._remaining <= 0:
            return b""
        if n < 0 or n > self._remaining:
            n = self._remaining
        data = self._f.read(n)
        self._remaining -= len(data)
        if self._on_progress and data:
            self._on_progress(len(data))
        return data

    def close(self) -> None:
        self._f.close()


def _sha256_file(path: str, chunk: int = 4 * _MB) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def _matches(rel: str, patterns: Iterable[str]) -> bool:
    name = rel.rsplit("/", 1)[-1]
    for p in patterns:
        if fnmatch.fnmatch(rel, p) or fnmatch.fnmatch(name, p):
            return True
        # "build/" style pattern: exclude a whole folder
        if p.endswith("/") and (rel == p[:-1] or rel.startswith(p)):
            return True
    return False


class Client:
    """Client for one fts server.

    workers:            threads used for parallel chunks / parallel files
    chunk_size:         size of each range in a parallel transfer
    parallel_threshold: files at least this big use parallel ranges
    """

    def __init__(
        self,
        base_url: str,
        token: Optional[str] = None,
        workers: int = 8,
        chunk_size: int = 32 * _MB,
        parallel_threshold: int = 64 * _MB,
        timeout: float = 120.0,
        io_chunk: int = 1 * _MB,
    ):
        self.base_url = base_url.rstrip("/")
        self.token = token if token is not None else os.environ.get("FTS_TOKEN", "")
        if not self.token:
            raise ValueError("token required (argument or FTS_TOKEN env var)")
        self.workers = max(1, workers)
        self.chunk_size = chunk_size
        self.parallel_threshold = parallel_threshold
        self.timeout = timeout
        self.io_chunk = io_chunk
        self._local = threading.local()

    # ------------------------------------------------------------------ http

    def _session(self) -> requests.Session:
        s = getattr(self._local, "session", None)
        if s is None:
            s = requests.Session()
            s.headers["Authorization"] = f"Bearer {self.token}"
            adapter = HTTPAdapter(pool_connections=4, pool_maxsize=4, max_retries=0)
            s.mount("http://", adapter)
            s.mount("https://", adapter)
            self._local.session = s
        return s

    def _url(self, route: str, path: str = "") -> str:
        path = path.strip("/")
        return f"{self.base_url}/{route}/{quote(path, safe='/')}"

    def _request(self, method: str, url: str, ok=(200, 201, 204, 206), **kw) -> requests.Response:
        kw.setdefault("timeout", self.timeout)
        r = self._session().request(method, url, **kw)
        if r.status_code not in ok:
            msg = ""
            try:
                msg = r.json().get("error", "")
            except Exception:
                msg = r.text[:200]
            r.close()
            raise FtsError(r.status_code, msg or r.reason, url)
        return r

    # ----------------------------------------------------------- basic calls

    def ping(self) -> bool:
        self._request("GET", f"{self.base_url}/ping").close()
        return True

    def shutdown(self) -> None:
        try:
            self._request("POST", f"{self.base_url}/shutdown").close()
        except requests.ConnectionError:
            pass  # server exits right after replying; a reset here is normal

    def stat(self, remote: str) -> Optional[Entry]:
        """Size and mtime of a remote file, or None if it does not exist."""
        r = self._request("HEAD", self._url("files", remote), ok=(200, 404))
        r.close()
        if r.status_code == 404:
            return None
        return Entry(remote, "file", int(r.headers["X-Size"]), float(r.headers["X-Mtime"]))

    def list(self, remote_folder: str = "", recursive: bool = True) -> list[Entry]:
        url = self._url("list", remote_folder) + ("?recursive=1" if recursive else "")
        r = self._request("GET", url, stream=True)
        out = []
        try:
            for line in r.iter_lines():
                if line:
                    d = json.loads(line)
                    out.append(Entry(d["path"], d["type"], d["size"], d["mtime"]))
        finally:
            r.close()
        return out

    def iter_list(self, remote_folder: str = "", recursive: bool = True):
        """Like list() but yields entries as they arrive (for huge trees)."""
        url = self._url("list", remote_folder) + ("?recursive=1" if recursive else "")
        r = self._request("GET", url, stream=True)
        try:
            for line in r.iter_lines():
                if line:
                    d = json.loads(line)
                    yield Entry(d["path"], d["type"], d["size"], d["mtime"])
        finally:
            r.close()

    def mkdir(self, remote_folder: str) -> None:
        self._request("POST", self._url("mkdir", remote_folder)).close()

    def delete(self, remote: str, recursive: bool = False) -> bool:
        """Delete a file or folder. Returns False if it did not exist."""
        url = self._url("files", remote) + ("?recursive=1" if recursive else "")
        r = self._request("DELETE", url, ok=(204, 404))
        r.close()
        return r.status_code == 204

    def hash(self, remote: str) -> str:
        r = self._request("GET", self._url("hash", remote))
        try:
            return r.json()["sha256"]
        finally:
            r.close()

    # --------------------------------------------------- in-memory read/write

    def exists(self, remote: str) -> bool:
        return self.stat(remote) is not None

    def read_bytes(self, remote: str) -> bytes:
        """Return the whole content of a remote file (meant for small files)."""
        r = self._request("GET", self._url("files", remote), ok=(200,))
        try:
            return r.content
        finally:
            r.close()

    def read_text(self, remote: str, encoding: str = "utf-8", errors: str = "strict") -> str:
        return self.read_bytes(remote).decode(encoding, errors)

    def write_bytes(self, remote: str, data: bytes, mtime: Optional[float] = None) -> None:
        """Create or overwrite a remote file with `data`. Parent folders are created."""
        headers = {"Content-Length": str(len(data))}
        if mtime is not None:
            headers["X-Mtime"] = f"{mtime:.6f}"
        self._request("PUT", self._url("files", remote), data=data, headers=headers, ok=(201,)).close()

    def write_text(self, remote: str, text: str, encoding: str = "utf-8", mtime: Optional[float] = None) -> None:
        self.write_bytes(remote, text.encode(encoding), mtime=mtime)

    def read_many(self, remotes: Iterable[str], text: bool = True, encoding: str = "utf-8") -> dict:
        """Read several small files in parallel. Returns {remote: content}."""
        remotes = [r for r in remotes]
        fn = (lambda r: self.read_text(r, encoding)) if text else self.read_bytes
        with ThreadPoolExecutor(self.workers) as ex:
            return dict(zip(remotes, ex.map(fn, remotes)))

    def write_many(self, files: dict, encoding: str = "utf-8") -> None:
        """Write several small files in parallel from {remote: str | bytes}."""
        def one(item):
            remote, content = item
            if isinstance(content, str):
                content = content.encode(encoding)
            self.write_bytes(remote, content)
        with ThreadPoolExecutor(self.workers) as ex:
            list(ex.map(one, files.items()))

    # ------------------------------------------------------------------- exec

    def exec(
        self,
        command,
        cwd: str = "",
        timeout: Optional[float] = None,
        stdin=None,
        env: Optional[dict] = None,
        check: bool = False,
        encoding: str = "utf-8",
        on_stdout: Optional[Callable[[bytes], None]] = None,
        on_stderr: Optional[Callable[[bytes], None]] = None,
    ) -> ExecResult:
        """Run a command on the server machine and return its output.

        The server must have been started with --allow-exec.

        command:  a list is run directly as program + arguments (no shell, no
                  quoting problems); a string is run through the shell
                  (`cmd.exe /c` on Windows, `sh -c` elsewhere).
        cwd:      working directory relative to the server root ("" = root).
        timeout:  seconds; the command and everything it started are killed
                  when exceeded and `timed_out` is set. None = no limit.
        stdin:    str or bytes fed to the command's standard input.
        env:      extra environment variables (added to the server's own).
        check:    raise ExecError if the exit code is not 0 or it timed out.
        encoding: used to decode stdout/stderr into str (errors replaced). Raw
                  bytes are always available as stdout_bytes / stderr_bytes.
                  Windows console tools often print in an OEM code page, e.g.
                  encoding="cp437" or "mbcs".
        on_stdout / on_stderr: called with each chunk of bytes as it arrives,
                  for live progress of long commands.
        """
        body: dict = {}
        if isinstance(command, str):
            body["shell"] = command
        else:
            body["argv"] = [str(a) for a in command]
        if cwd:
            body["cwd"] = cwd
        if timeout is not None:
            body["timeout"] = timeout
        if stdin is not None:
            if isinstance(stdin, str):
                stdin = stdin.encode(encoding)
            body["stdin_b64"] = base64.b64encode(stdin).decode("ascii")
        if env:
            body["env"] = {str(k): str(v) for k, v in env.items()}
        payload = json.dumps(body).encode("utf-8")

        # The server sends a heartbeat every 10 s, so the normal read timeout
        # still detects a dead connection during long silent commands.
        r = self._request(
            "POST",
            f"{self.base_url}/exec",
            data=payload,
            headers={"Content-Type": "application/json", "Content-Length": str(len(payload))},
            stream=True,
            ok=(200,),
        )
        out = bytearray()
        err = bytearray()
        final = None
        try:
            for line in r.iter_lines():
                if not line:
                    continue
                d = json.loads(line)
                if "o" in d:
                    chunk = base64.b64decode(d["o"])
                    out += chunk
                    if on_stdout:
                        on_stdout(chunk)
                elif "e" in d:
                    chunk = base64.b64decode(d["e"])
                    err += chunk
                    if on_stderr:
                        on_stderr(chunk)
                elif "exit" in d:
                    final = d
        finally:
            r.close()
        if final is None:
            raise FtsError(0, "connection closed before the command finished", "/exec")
        result = ExecResult(
            returncode=final["exit"],
            stdout=out.decode(encoding, "replace"),
            stderr=err.decode(encoding, "replace"),
            timed_out=bool(final.get("timed_out")),
            duration=final.get("ms", 0) / 1000.0,
            stdout_bytes=bytes(out),
            stderr_bytes=bytes(err),
        )
        if check and not result.ok:
            raise ExecError(result, command)
        return result

    # -------------------------------------------------------- grep / replace

    def text_files(
        self,
        folder: str = "",
        glob: str | Iterable[str] | None = None,
        recursive: bool = True,
        exclude: Iterable[str] = (),
        max_file_size: int = 10 * _MB,
    ) -> list[str]:
        """Remote paths of files under `folder` matching `glob` (fnmatch on the
        relative path or file name), skipping excludes and files over max_file_size."""
        globs = [glob] if isinstance(glob, str) else list(glob or [])
        out = []
        for e in self.list(folder, recursive=recursive):
            if e.is_dir or e.size > max_file_size or _matches(e.path, exclude):
                continue
            if globs and not _matches(e.path, globs):
                continue
            out.append(_join(folder, e.path))
        return out

    def grep(
        self,
        pattern: str,
        folder: str = "",
        glob: str | Iterable[str] | None = None,
        regex: bool = True,
        ignore_case: bool = False,
        recursive: bool = True,
        exclude: Iterable[str] = (),
        max_file_size: int = 10 * _MB,
        max_matches: int = 10000,
        files: Optional[Iterable[str]] = None,
        server: Optional[bool] = None,
    ) -> list["Match"]:
        """Search text files on the server. Returns Match(path, line, text) sorted by path.

        The search runs on the server (`/grep`) whenever possible, so no file
        contents cross the network. The server's regex engine (mvzr) covers the
        common syntax: literals, `.`, classes `[a-z]`, `\w \d \s \b`, anchors,
        `|`, groups, `* + ? {m,n}` and lazy variants. It has no lookaround,
        backreferences or named groups; if the server rejects the pattern
        (400), the candidate files are fetched and matched locally with Python
        `re` instead. `server=False` forces local matching, `files=` searches an
        explicit list. Binary files (containing NUL) are skipped in both modes.
        """
        if files is None and server is not False:
            if regex and not server_regex_ok(pattern):
                if server is True:
                    raise ValueError("pattern uses regex syntax the server engine does not support")
                server = False
        if files is None and server is not False:
            try:
                return self.server_grep(pattern, folder, glob, ignore_case, recursive, exclude, max_file_size, max_matches, regex=regex)
            except FtsError as e:
                if e.status != 400 or server is True:
                    raise
        rx = _compile(pattern, regex, ignore_case)
        paths = list(files) if files is not None else self.text_files(folder, glob, recursive, exclude, max_file_size)
        results: list[Match] = []

        def one(path: str) -> list[Match]:
            data = self.read_bytes(path)
            if b"\x00" in data:
                return []
            text = data.decode("utf-8", "surrogateescape")
            found = []
            for i, line in enumerate(text.splitlines(), 1):
                if rx.search(line):
                    found.append(Match(path, i, line))
            return found

        with ThreadPoolExecutor(self.workers) as ex:
            for hits in ex.map(one, paths):
                results.extend(hits)
                if len(results) >= max_matches:
                    break
        results.sort(key=lambda m: (m.path, m.line))
        return results[:max_matches]

    def server_grep(
        self,
        text: str,
        folder: str = "",
        glob: str | Iterable[str] | None = None,
        ignore_case: bool = False,
        recursive: bool = True,
        exclude: Iterable[str] = (),
        max_file_size: int = 10 * _MB,
        max_matches: int = 10000,
        regex: bool = False,
    ) -> list["Match"]:
        """Search done by the server (GET /grep): literal text, or an mvzr regex
        with regex=True (400 FtsError if the pattern is not supported). Streams
        matches without transferring file contents. Sets
        `self.last_grep_summary` to {"files", "matches", "truncated"}.
        """
        globs = [glob] if isinstance(glob, str) else list(glob or [])
        params = [("q", text), ("max", str(max_matches)), ("max_size", str(max_file_size))]
        if regex:
            params.append(("regex", "1"))
        if ignore_case:
            params.append(("ignore_case", "1"))
        if not recursive:
            params.append(("recursive", "0"))
        params += [("glob", g) for g in globs]
        query = "&".join(f"{k}={quote(v, safe='')}" for k, v in params)
        r = self._request("GET", self._url("grep", folder) + "?" + query, stream=True)
        out: list[Match] = []
        self.last_grep_summary = {}
        exclude = tuple(exclude)
        try:
            for line in r.iter_lines():
                if not line:
                    continue
                d = json.loads(line)
                if d.get("done"):
                    self.last_grep_summary = d
                    break
                if exclude and _matches(d["path"], exclude):
                    continue
                out.append(Match(_join(folder, d["path"]), d["line"], d["text"]))
        finally:
            r.close()
        out.sort(key=lambda m: (m.path, m.line))  # the server searches files in parallel
        return out

    def replace(
        self,
        pattern: str,
        replacement: str,
        folder: str = "",
        glob: str | Iterable[str] | None = None,
        regex: bool = True,
        ignore_case: bool = False,
        recursive: bool = True,
        exclude: Iterable[str] = (),
        dry_run: bool = False,
        count: int = 0,
        max_file_size: int = 10 * _MB,
        files: Optional[Iterable[str]] = None,
    ) -> dict[str, int]:
        """sed-like replace across text files. Returns {path: replacements} for
        files that would change; only those files are written back (unless
        dry_run=True). With regex=True, `replacement` may use \\1 / \\g<name>.
        Line endings and non-UTF-8 bytes are preserved. `count` limits
        replacements per file (0 = all).
        """
        rx = _compile(pattern, regex, ignore_case)
        repl = replacement if regex else replacement.replace("\\", "\\\\")
        if files is not None:
            paths = list(files)
        else:
            # Let the server find which files contain the pattern so only those
            # are fetched. Falls back to every text file if the server cannot
            # compile the regex.
            paths = None
            if not regex or server_regex_ok(pattern):
                try:
                    hits = self.server_grep(pattern, folder, glob, ignore_case, recursive, exclude, max_file_size, 10**9, regex=regex)
                    paths = sorted({m.path for m in hits})
                except FtsError as e:
                    if e.status != 400:
                        raise
            if paths is None:
                paths = self.text_files(folder, glob, recursive, exclude, max_file_size)

        def one(path: str) -> tuple[str, int]:
            data = self.read_bytes(path)
            if b"\x00" in data:
                return path, 0
            text = data.decode("utf-8", "surrogateescape")
            new_text, n = rx.subn(repl, text, count=count)
            if n and not dry_run and new_text != text:
                self.write_bytes(path, new_text.encode("utf-8", "surrogateescape"))
            return path, n if new_text != text else 0

        with ThreadPoolExecutor(self.workers) as ex:
            return {p: n for p, n in ex.map(one, paths) if n}

    # --------------------------------------------------------------- download

    def download(
        self,
        remote: str,
        local: str,
        resume: bool = True,
        parallel: Optional[bool] = None,
        verify: bool = False,
        progress: Optional[Callable[[int], None]] = None,
    ) -> Entry:
        """Download one file. Keeps the remote modified time.

        Data goes to `<local>.part` and is renamed when complete. With resume=True
        an interrupted download continues from what is already in the .part file
        (chunk bookkeeping for parallel downloads lives in `<local>.part.json`).
        """
        info = self.stat(remote)
        if info is None:
            raise FtsError(404, "not found", remote)
        local = str(local)
        Path(local).parent.mkdir(parents=True, exist_ok=True)
        part = local + PART_SUFFIX
        state_file = part + ".json"

        if parallel is None:
            parallel = info.size >= self.parallel_threshold
        chunks = self._chunks(info.size) if parallel else [(0, info.size)]
        if len(chunks) <= 1:
            parallel = False

        # Figure out what is already done.
        done: set[int] = set()
        stamp = {"remote": remote, "size": info.size, "mtime": info.mtime}
        fresh = True
        if resume and os.path.exists(part):
            if parallel:
                try:
                    with open(state_file) as f:
                        st = json.load(f)
                    if st.get("stamp") == stamp and os.path.getsize(part) == info.size:
                        done = set(st.get("done", []))
                        fresh = False
                except (OSError, ValueError):
                    pass
            else:
                fresh = False
        if fresh:
            with open(part, "wb") as f:
                if parallel:
                    f.truncate(info.size)

        lock = threading.Lock()

        def save_state():
            with open(state_file, "w") as f:
                json.dump({"stamp": stamp, "done": sorted(done)}, f)

        def fetch_range(start: int, length: int, offset_in_file: int):
            end = start + length - 1
            with open(part, "r+b") as f:
                f.seek(offset_in_file)
                r = self._request(
                    "GET",
                    self._url("files", remote),
                    headers={"Range": f"bytes={start}-{end}"},
                    stream=True,
                    ok=(206,),
                )
                try:
                    got = 0
                    for block in r.iter_content(self.io_chunk):
                        f.write(block)
                        got += len(block)
                        if progress:
                            progress(len(block))
                finally:
                    r.close()
                if got != length:
                    raise FtsError(0, f"short read: {got} of {length} bytes", remote)

        if parallel:
            todo = [(i, c) for i, c in enumerate(chunks) if i not in done]
            with ThreadPoolExecutor(self.workers) as ex:
                futures = {}
                for i, (start, length) in todo:
                    futures[ex.submit(fetch_range, start, length, start)] = i
                for fut in as_completed(futures):
                    fut.result()
                    with lock:
                        done.add(futures[fut])
                        save_state()
            if os.path.exists(state_file):
                os.remove(state_file)
        else:
            have = os.path.getsize(part)
            if have > info.size:
                have = 0
                open(part, "wb").close()
            if have < info.size:
                if have == 0:
                    with open(part, "wb") as f:
                        r = self._request("GET", self._url("files", remote), stream=True, ok=(200,))
                        try:
                            for block in r.iter_content(self.io_chunk):
                                f.write(block)
                                if progress:
                                    progress(len(block))
                        finally:
                            r.close()
                else:
                    fetch_range(have, info.size - have, have)
            elif progress:
                progress(0)

        if os.path.getsize(part) != info.size:
            raise FtsError(0, f"size mismatch after download: {os.path.getsize(part)} != {info.size}", remote)
        if verify and _sha256_file(part) != self.hash(remote):
            os.remove(part)
            raise FtsError(0, "hash mismatch after download", remote)
        os.replace(part, local)
        os.utime(local, ns=(time.time_ns(), int(round(info.mtime * 1e9))))
        return info

    # ----------------------------------------------------------------- upload

    def upload(
        self,
        local: str,
        remote: str,
        parallel: Optional[bool] = None,
        verify: bool = False,
        progress: Optional[Callable[[int], None]] = None,
    ) -> int:
        """Upload one file, keeping its modified time. Returns bytes sent.

        Large files are sent as parallel Content-Range chunks into a server-side
        .part file, then committed atomically. Progress of a parallel upload is
        remembered in `<local>.upload.json` so an interrupted upload resumes.
        """
        local = str(local)
        size = os.path.getsize(local)
        mtime = os.stat(local).st_mtime
        mtime_header = {"X-Mtime": f"{mtime:.6f}"}

        if parallel is None:
            parallel = size >= self.parallel_threshold
        chunks = self._chunks(size) if parallel else [(0, size)]
        if len(chunks) <= 1:
            parallel = False

        if not parallel:
            body = _FileSlice(local, 0, size, progress)
            try:
                self._request(
                    "PUT",
                    self._url("files", remote),
                    data=body,
                    headers={**mtime_header, "Content-Length": str(size)},
                    ok=(201,),
                ).close()
            finally:
                body.close()
        else:
            state_file = local + ".upload.json"
            stamp = {"remote": remote, "base": self.base_url, "size": size, "mtime": mtime}
            done: set[int] = set()
            try:
                with open(state_file) as f:
                    st = json.load(f)
                if st.get("stamp") == stamp and self.stat(remote + PART_SUFFIX) is not None:
                    done = set(st.get("done", []))
            except (OSError, ValueError, FtsError):
                pass
            if not done:
                # Fresh start: make sure no stale partial upload is reused.
                self.delete(remote + PART_SUFFIX)
            lock = threading.Lock()

            def save_state():
                with open(state_file, "w") as f:
                    json.dump({"stamp": stamp, "done": sorted(done)}, f)

            def send_chunk(start: int, length: int):
                body = _FileSlice(local, start, length, progress)
                try:
                    self._request(
                        "PUT",
                        self._url("files", remote),
                        data=body,
                        headers={
                            "Content-Range": f"bytes {start}-{start + length - 1}/{size}",
                            "Content-Length": str(length),
                        },
                        ok=(200,),
                    ).close()
                finally:
                    body.close()

            with ThreadPoolExecutor(self.workers) as ex:
                futures = {ex.submit(send_chunk, s, n): i for i, (s, n) in enumerate(chunks) if i not in done}
                for fut in as_completed(futures):
                    fut.result()
                    with lock:
                        done.add(futures[fut])
                        save_state()
            self._request(
                "POST",
                self._url("commit", remote) + f"?size={size}",
                headers=mtime_header,
                ok=(201,),
            ).close()
            if os.path.exists(state_file):
                os.remove(state_file)

        if verify and self.hash(remote) != _sha256_file(local):
            raise FtsError(0, "hash mismatch after upload", remote)
        return size

    # ------------------------------------------------------------- many files

    def upload_many(self, pairs: Iterable[tuple[str, str]], verify: bool = False) -> int:
        """Upload (local, remote) pairs in parallel. Returns total bytes."""
        return self._many([(l, r) for l, r in pairs], lambda l, r: self.upload(l, r, parallel=False, verify=verify))

    def download_many(self, pairs: Iterable[tuple[str, str]], verify: bool = False) -> int:
        """Download (remote, local) pairs in parallel. Returns total bytes."""
        return self._many(
            [(r, l) for r, l in pairs],
            lambda r, l: self.download(r, l, parallel=False, verify=verify).size,
        )

    def _many(self, pairs: list[tuple[str, str]], fn) -> int:
        total = 0
        if not pairs:
            return 0
        with ThreadPoolExecutor(self.workers) as ex:
            for n in ex.map(lambda p: fn(*p), pairs):
                total += int(n)
        return total

    # ---------------------------------------------------------------- folders

    def upload_dir(self, local_dir: str, remote_dir: str, exclude: Iterable[str] = ()) -> int:
        """Copy a whole folder to the server (always copies everything)."""
        files, dirs = self._scan_local(local_dir, exclude)
        self.mkdir(remote_dir)
        for d in sorted(dirs):
            self.mkdir(_join(remote_dir, d))
        return self.upload_many((os.path.join(local_dir, f), _join(remote_dir, f)) for f in files)

    def download_dir(self, remote_dir: str, local_dir: str, exclude: Iterable[str] = ()) -> int:
        """Copy a whole folder from the server (always copies everything)."""
        entries = [e for e in self.list(remote_dir, recursive=True) if not _matches(e.path, exclude)]
        os.makedirs(local_dir, exist_ok=True)
        for e in entries:
            if e.is_dir:
                os.makedirs(os.path.join(local_dir, e.path), exist_ok=True)
        pairs = [(_join(remote_dir, e.path), os.path.join(local_dir, e.path)) for e in entries if not e.is_dir]
        return self.download_many(pairs)

    # ------------------------------------------------------------------- sync

    def sync(
        self,
        local_dir: str,
        remote_dir: str,
        mode: str = "push",
        delete: bool = False,
        dry_run: bool = False,
        exclude: Iterable[str] = (),
        verify: bool = False,
    ) -> SyncPlan:
        """One-way sync. mode="push" makes the remote look like local;
        mode="pull" makes local look like remote.

        A file is unchanged when size and mtime (2 s tolerance) match; with
        verify=True such files are also compared by SHA-256. Deletions only
        happen with delete=True. dry_run=True returns the plan without touching
        anything.
        """
        if mode not in ("push", "pull"):
            raise ValueError("mode must be 'push' or 'pull'")
        exclude = tuple(exclude)

        local_files, local_dirs = self._scan_local(local_dir, exclude) if os.path.isdir(local_dir) else ({}, set())
        remote_files: dict[str, Entry] = {}
        remote_dirs: set[str] = set()
        try:
            for e in self.list(remote_dir, recursive=True):
                if _matches(e.path, exclude):
                    continue
                if e.is_dir:
                    remote_dirs.add(e.path)
                else:
                    remote_files[e.path] = e
        except FtsError as err:
            if err.status != 404:
                raise

        if mode == "push":
            src_files, src_dirs = local_files, local_dirs
            dst_files, dst_dirs = remote_files, remote_dirs
        else:
            src_files, src_dirs = remote_files, remote_dirs
            dst_files, dst_dirs = local_files, local_dirs

        plan = SyncPlan()
        plan.mkdir = sorted(d for d in src_dirs if d not in dst_dirs)
        for rel, s in src_files.items():
            d = dst_files.get(rel)
            same = d is not None and d.size == s.size and abs(d.mtime - s.mtime) <= MTIME_TOLERANCE
            if same and verify:
                lp = os.path.join(local_dir, rel)
                rp = _join(remote_dir, rel)
                same = _sha256_file(lp) == self.hash(rp)
            if same:
                plan.unchanged += 1
            else:
                plan.copy.append(rel)
                plan.bytes_to_copy += s.size
        plan.copy.sort()
        if delete:
            plan.delete = sorted(
                [f for f in dst_files if f not in src_files]
                + [d for d in dst_dirs if d not in src_dirs],
                key=lambda p: (-p.count("/"), p),  # deepest first
            )
        if dry_run:
            return plan

        if mode == "push":
            self.mkdir(remote_dir)
            for d in plan.mkdir:
                self.mkdir(_join(remote_dir, d))
            self.upload_many((os.path.join(local_dir, f), _join(remote_dir, f)) for f in plan.copy)
            for p in plan.delete:
                self.delete(_join(remote_dir, p), recursive=True)
        else:
            os.makedirs(local_dir, exist_ok=True)
            for d in plan.mkdir:
                os.makedirs(os.path.join(local_dir, d), exist_ok=True)
            self.download_many((_join(remote_dir, f), os.path.join(local_dir, f)) for f in plan.copy)
            for p in plan.delete:
                lp = os.path.join(local_dir, p)
                if os.path.isdir(lp):
                    _rmtree(lp)
                elif os.path.exists(lp):
                    os.remove(lp)
        return plan

    # ---------------------------------------------------------------- helpers

    def _chunks(self, size: int) -> list[tuple[int, int]]:
        if size == 0:
            return [(0, 0)]
        out = []
        pos = 0
        while pos < size:
            n = min(self.chunk_size, size - pos)
            out.append((pos, n))
            pos += n
        return out

    @staticmethod
    def _scan_local(local_dir: str, exclude: Iterable[str]) -> tuple[dict[str, Entry], set[str]]:
        files: dict[str, Entry] = {}
        dirs: set[str] = set()
        root = Path(local_dir)
        for dirpath, dirnames, filenames in os.walk(root):
            rel_dir = PurePosixPath(Path(dirpath).relative_to(root).as_posix())
            rel_dir_s = "" if str(rel_dir) == "." else str(rel_dir)
            keep = []
            for d in dirnames:
                rel = _join(rel_dir_s, d)
                if _matches(rel, exclude) or _matches(rel + "/", exclude):
                    continue
                dirs.add(rel)
                keep.append(d)
            dirnames[:] = keep
            for f in filenames:
                rel = _join(rel_dir_s, f)
                if f.endswith(PART_SUFFIX) or f.endswith(".upload.json") or _matches(rel, exclude):
                    continue
                st = os.stat(os.path.join(dirpath, f))
                files[rel] = Entry(rel, "file", st.st_size, st.st_mtime)
        return files, dirs


def _join(a: str, b: str) -> str:
    a = a.strip("/")
    b = b.strip("/")
    if not a:
        return b
    if not b:
        return a
    return f"{a}/{b}"


def _rmtree(path: str) -> None:
    import shutil

    shutil.rmtree(path, ignore_errors=True)


if __name__ == "__main__":  # tiny CLI for quick checks
    import argparse

    ap = argparse.ArgumentParser(description="fts client")
    ap.add_argument("url")
    ap.add_argument("--token", default=None)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("ls"); p.add_argument("folder", nargs="?", default="")
    p = sub.add_parser("get"); p.add_argument("remote"); p.add_argument("local")
    p = sub.add_parser("put"); p.add_argument("local"); p.add_argument("remote")
    p = sub.add_parser("rm"); p.add_argument("remote"); p.add_argument("-r", action="store_true")
    p = sub.add_parser("hash"); p.add_argument("remote")
    p = sub.add_parser("sync"); p.add_argument("local"); p.add_argument("remote")
    p.add_argument("--mode", default="push"); p.add_argument("--delete", action="store_true")
    p.add_argument("--dry-run", action="store_true"); p.add_argument("--exclude", action="append", default=[])
    p = sub.add_parser("exec"); p.add_argument("command"); p.add_argument("--cwd", default=""); p.add_argument("--timeout", type=float)
    sub.add_parser("ping"); sub.add_parser("shutdown")
    a = ap.parse_args()
    c = Client(a.url, a.token)
    if a.cmd == "ls":
        for e in c.list(a.folder):
            print(f"{e.type:4} {e.size:>12} {e.mtime:.3f} {e.path}")
    elif a.cmd == "get":
        t = time.perf_counter(); e = c.download(a.remote, a.local)
        dt = time.perf_counter() - t; print(f"{e.size} bytes in {dt:.2f}s = {e.size / dt / _MB:.1f} MB/s")
    elif a.cmd == "put":
        t = time.perf_counter(); n = c.upload(a.local, a.remote)
        dt = time.perf_counter() - t; print(f"{n} bytes in {dt:.2f}s = {n / dt / _MB:.1f} MB/s")
    elif a.cmd == "rm":
        print(c.delete(a.remote, recursive=a.r))
    elif a.cmd == "hash":
        print(c.hash(a.remote))
    elif a.cmd == "sync":
        print(c.sync(a.local, a.remote, mode=a.mode, delete=a.delete, dry_run=a.dry_run, exclude=a.exclude))
    elif a.cmd == "exec":
        import sys
        res = c.exec(a.command, cwd=a.cwd, timeout=a.timeout,
                     on_stdout=lambda b: (sys.stdout.buffer.write(b), sys.stdout.flush()),
                     on_stderr=lambda b: (sys.stderr.buffer.write(b), sys.stderr.flush()))
        sys.exit(res.returncode if res.returncode is not None and not res.timed_out else 124)
    elif a.cmd == "ping":
        print(c.ping())
    elif a.cmd == "shutdown":
        c.shutdown()
