"""
End-to-end test for fts.exe + fts_client.py.

Starts the server on a temporary folder and checks the acceptance criteria
from the requirements document. Run from the repo root:

    python tools/fts/e2e_test.py [path/to/fts.exe]
"""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import requests

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from fts_client import Client, ExecError, FtsError  # noqa: E402

EXE = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "zig-out" / "bin" / "fts.exe"
TOKEN = "s3cret"
MB = 1024 * 1024

passed = 0
failed = 0


def check(name: str, cond: bool, extra: str = ""):
    global passed, failed
    if cond:
        passed += 1
        print(f"  ok   {name}")
    else:
        failed += 1
        print(f"  FAIL {name} {extra}")


def sha256(path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(4 * MB), b""):
            h.update(b)
    return h.hexdigest()


def write_random(path, size: int):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        remaining = size
        block = os.urandom(4 * MB)
        while remaining > 0:
            n = min(remaining, len(block))
            f.write(block[:n])
            remaining -= n


class ServerProc:
    def __init__(self, root: str, extra_args=(), idle_timeout=300):
        self.proc = subprocess.Popen(
            [str(EXE), "--root", root, "--port", "0", "--token", TOKEN, "--idle-timeout", str(idle_timeout), *extra_args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        line = self.proc.stdout.readline().strip()
        assert line.startswith("READY port="), f"unexpected startup line: {line!r}"
        self.port = int(line.split("=", 1)[1])
        self.url = f"http://127.0.0.1:{self.port}"
        self._stderr_lines = []
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        for line in self.proc.stderr:
            self._stderr_lines.append(line.rstrip())

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()

    @property
    def stderr(self) -> str:
        return "\n".join(self._stderr_lines)


def main():
    if not EXE.exists():
        print(f"server binary not found: {EXE}")
        sys.exit(2)
    tmp = Path(tempfile.mkdtemp(prefix="fts_e2e_"))
    root = tmp / "root"
    work = tmp / "work"
    root.mkdir()
    work.mkdir()
    srv = ServerProc(str(root))
    try:
        run_tests(srv, root, work, tmp)
    finally:
        srv.stop()
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"\n{passed} passed, {failed} failed")
    sys.exit(1 if failed else 0)


def run_tests(srv: ServerProc, root: Path, work: Path, tmp: Path):
    c = Client(srv.url, TOKEN, workers=8, chunk_size=8 * MB, parallel_threshold=32 * MB)

    print("binary")
    check("exe under 1.5 MB (ReleaseSmall)", EXE.stat().st_size < 1536 * 1024, str(EXE.stat().st_size))

    print("auth")
    check("ping ok", c.ping())
    bad = requests.get(srv.url + "/ping", headers={"Authorization": "Bearer nope"})
    check("wrong token -> 401", bad.status_code == 401)
    none = requests.get(srv.url + "/ping")
    check("missing token -> 401", none.status_code == 401)

    print("path safety")
    for p in ["/files/..%2Fx", "/files/a/..%2F..%2Fx", "/files/C:%5Cwindows", "/files/a%5Cb", "/list/..%2F"]:
        r = requests.get(srv.url + p, headers={"Authorization": f"Bearer {TOKEN}"})
        check(f"{p} -> 403", r.status_code == 403, str(r.status_code))
    r = requests.delete(srv.url + "/files/", headers={"Authorization": f"Bearer {TOKEN}"})
    check("delete root refused", r.status_code in (403, 404), str(r.status_code))

    print("small file round trip")
    small = work / "small.txt"
    small.write_bytes(b"hello fts\n" * 100)
    os.utime(small, (1600000000, 1600000000.25))
    c.upload(str(small), "in/small.txt")
    check("upload creates parent folders", (root / "in" / "small.txt").exists())
    check("upload keeps mtime", abs(os.stat(root / "in" / "small.txt").st_mtime - 1600000000.25) < 0.01)
    out = work / "small_dl.txt"
    c.download("in/small.txt", str(out))
    check("download byte identical", out.read_bytes() == small.read_bytes())
    check("download keeps mtime", abs(os.stat(out).st_mtime - 1600000000.25) < 0.01)
    check("hash matches", c.hash("in/small.txt") == sha256(small))
    check("no .part left behind", not list(root.rglob("*.part")))

    print("in-memory text/bytes")
    c.write_text("notes/hello.txt", "héllo\nworld\n")
    check("write_text creates file", (root / "notes/hello.txt").read_bytes() == "héllo\nworld\n".encode())
    check("read_text round trip", c.read_text("notes/hello.txt") == "héllo\nworld\n")
    c.write_bytes("notes/raw.bin", b"\x00\x01\x02")
    check("read_bytes round trip", c.read_bytes("notes/raw.bin") == b"\x00\x01\x02")
    c.write_many({"notes/a.txt": "A", "notes/b.txt": b"B"})
    check("write_many / read_many", c.read_many(["notes/a.txt", "notes/b.txt"]) == {"notes/a.txt": "A", "notes/b.txt": "B"})
    check("exists", c.exists("notes/a.txt") and not c.exists("notes/zzz"))
    try:
        c.read_text("notes/zzz")
        check("read_text missing raises", False)
    except FtsError as e:
        check("read_text missing raises 404", e.status == 404)

    print("grep / replace")
    c.write_many({
        "proj/main.py": "import os\nfoo = 1\nprint(FOO)\n",
        "proj/lib/util.py": "def foo():\n    return 'foo'\r\n",
        "proj/readme.md": "foo bar\n",
        "proj/bin.dat": b"foo\x00bar",
    })
    hits = c.grep("foo", "proj", glob="*.py")
    check("grep literal in glob", [(m.path, m.line) for m in hits] == [("proj/lib/util.py", 1), ("proj/lib/util.py", 2), ("proj/main.py", 2)], str(hits))
    check("grep skips binary", not any(m.path.endswith(".dat") for m in c.grep("foo", "proj")))
    check("grep ignore_case", any(m.line == 3 for m in c.grep("foo", "proj", glob="main.py", ignore_case=True)))
    check("grep regex", [m.line for m in c.grep(r"^def \w+\(\):", "proj")] == [1])
    # server-side literal search
    hits = c.grep("foo", "proj", glob="*.py", regex=False)
    check("server grep literal in glob", [(m.path, m.line) for m in hits] == [("proj/lib/util.py", 1), ("proj/lib/util.py", 2), ("proj/main.py", 2)], str(hits))
    check("server grep summary", c.last_grep_summary.get("files") == 2 and c.last_grep_summary.get("matches") == 3, str(c.last_grep_summary))
    check("server grep skips binary", not any(m.path.endswith(".dat") for m in c.grep("foo", "proj", regex=False)))
    check("server grep ignore_case", [m.line for m in c.grep("foo", "proj", glob="main.py", regex=False, ignore_case=True)] == [2, 3])
    check("server grep text", c.grep("return", "proj", regex=False)[0].text == "    return 'foo'")
    check("server grep multiple globs", {m.path for m in c.grep("foo", "proj", glob=["*.md", "main.py"], regex=False)} == {"proj/readme.md", "proj/main.py"})
    check("server grep non-recursive", {m.path for m in c.grep("foo", "proj", regex=False, recursive=False)} == {"proj/main.py", "proj/readme.md"})
    check("server grep max truncates", len(c.grep("foo", "proj", regex=False, max_matches=2)) == 2 and c.last_grep_summary.get("truncated") is True)
    check("server grep special chars in q", c.grep("print(FOO)", "proj", regex=False)[0].line == 3)
    check("server grep no match", c.grep("zzzz&q=x", "proj", regex=False) == [])
    # server-side regex (zig-regex) with client fallback
    hits = c.grep(r"^def \w+\(\):", "proj", regex=True)
    check("server regex grep", [(m.path, m.line) for m in hits] == [("proj/lib/util.py", 1)] and c.last_grep_summary.get("files") == 3, str(hits))
    check("server regex ignore_case", [m.line for m in c.grep("^print\(foo", "proj", regex=True, ignore_case=True)] == [3])
    check("server regex alternation", {m.line for m in c.grep("import|print", "proj", glob="main.py")} == {1, 3})
    hits = c.grep(r"(?<=print\()FOO", "proj", regex=True, server=True)  # lookbehind: on the server now
    check("lookbehind on the server", [(m.path, m.line) for m in hits] == [("proj/main.py", 3)], str(hits))
    hits = c.grep(r"(?#c)print\(FOO", "proj", regex=True)  # a comment: the server lacks it -> local fallback
    check("unsupported regex falls back to client", [(m.path, m.line) for m in hits] == [("proj/main.py", 3)], str(hits))
    try:
        c.grep(r"\Gy", "proj", server=True)
        check("server=True rejects unsupported syntax", False)
    except ValueError:
        check("server=True rejects unsupported syntax", True)
    try:
        c.grep("[unclosed", "proj", server=True)  # passes client screening, the server cannot compile it
        check("server=True surfaces bad regex", False)
    except FtsError as e:
        check("server=True surfaces bad regex", e.status == 400 and "regex" in e.message, str(e))
    check("(?:ab)+ now works on the server", c.grep("(?:ab)+", "proj", server=True) == [])
    from fts_client import server_regex_ok
    check("server_regex_ok screening", server_regex_ok(r"^def \w+\(") and server_regex_ok(r"a\\G")
          and server_regex_ok("(?i)x(?:y)(?P<n>z)\\A") and server_regex_ok(r"(a)\1")
          and server_regex_ok("(?<=a)x") and server_regex_ok(r"\p{L}") and not server_regex_ok(r"\Gx")
          and not server_regex_ok("(?#c)x") and not server_regex_ok("(?u)x") and not server_regex_ok(r"\N{DIGIT ONE}"))
    check("server handles (?i) and (?:)", [m.line for m in c.grep("(?i)^(?:print)\\(foo", "proj", glob="main.py", server=True)] == [3])
    check("server handles named groups and \\A", [m.path for m in c.grep(r"\A(?P<kw>import) os\Z", "proj", server=True)] == ["proj/main.py"])
    check("server handles POSIX classes", [m.line for m in c.grep(r"^[[:alpha:]]+ = [[:digit:]]+$", "proj", glob="main.py", server=True)] == [2])
    check("replace with unsupported regex still works", c.replace(r"(?<=print\()FOO", "BAR", "proj", glob="main.py", dry_run=True) == {"proj/main.py": 1})
    hh = {"Authorization": f"Bearer {TOKEN}"}
    r = requests.get(srv.url + "/grep/proj", headers=hh)
    check("grep without q -> 400", r.status_code == 400)
    r = requests.get(srv.url + "/grep/nope?q=x", headers=hh)
    check("grep missing folder -> 404", r.status_code == 404)
    plan = c.replace("foo", "baz", "proj", glob="*.py", dry_run=True)
    check("replace dry_run reports", plan == {"proj/main.py": 1, "proj/lib/util.py": 2}, str(plan))
    check("replace dry_run changes nothing", c.read_text("proj/main.py") == "import os\nfoo = 1\nprint(FOO)\n")
    done = c.replace(r"foo(\(\))", r"bar\1", "proj", glob="*.py")
    check("replace regex with group", done == {"proj/lib/util.py": 1} and c.read_bytes("proj/lib/util.py") == b"def bar():\n    return 'foo'\r\n", str(done))
    check("replace keeps untouched files", c.read_text("proj/readme.md") == "foo bar\n")

    print("large file, parallel ranges")
    big = work / "big.bin"
    size = 100 * MB
    write_random(big, size)
    big_hash = sha256(big)
    t = time.perf_counter()
    c.upload(str(big), "big.bin", verify=True)
    up_dt = time.perf_counter() - t
    check("parallel upload hash matches", sha256(root / "big.bin") == big_hash)
    check("no .part after commit", not (root / "big.bin.part").exists())
    dl = work / "big_dl.bin"
    t = time.perf_counter()
    c.download("big.bin", str(dl), verify=True)
    dl_dt = time.perf_counter() - t
    check("parallel download byte identical", sha256(dl) == big_hash)
    print(f"       loopback: upload {size / up_dt / MB:.0f} MB/s, download {size / dl_dt / MB:.0f} MB/s")

    print("resume")
    # Sequential download interrupted half way: the .part keeps what arrived.
    part = work / "resume.bin.part"
    with open(big, "rb") as f, open(part, "wb") as p:
        p.write(f.read(37 * MB))
    c.download("big.bin", str(work / "resume.bin"), parallel=False)
    check("sequential resume completes to identical file", sha256(work / "resume.bin") == big_hash)
    # Parallel download interrupted: pretend chunks 0 and 2 are done.
    part = work / "resume2.bin.part"
    with open(part, "wb") as p:
        p.truncate(size)
    import json

    info = c.stat("big.bin")
    with open(str(part) + ".json", "w") as f:
        json.dump({"stamp": {"remote": "big.bin", "size": size, "mtime": info.mtime}, "done": [0, 2]}, f)
    with open(big, "rb") as f, open(part, "r+b") as p:
        for i in (0, 2):
            f.seek(i * 8 * MB)
            p.seek(i * 8 * MB)
            p.write(f.read(8 * MB))
    c.download("big.bin", str(work / "resume2.bin"))
    check("parallel resume completes to identical file", sha256(work / "resume2.bin") == big_hash)
    # Upload resume: chunk state says 0 and 1 are done and the server has them.
    c.delete("big2.bin.part")
    st = os.stat(big)
    with open(str(big) + ".upload.json", "w") as f:
        json.dump({"stamp": {"remote": "big2.bin", "base": srv.url, "size": size, "mtime": st.st_mtime}, "done": [0, 1]}, f)
    with open(big, "rb") as f:
        head = f.read(16 * MB)
    requests.put(
        srv.url + "/files/big2.bin",
        data=head,
        headers={"Authorization": f"Bearer {TOKEN}", "Content-Range": f"bytes 0-{16 * MB - 1}/{size}"},
    ).raise_for_status()
    c.upload(str(big), "big2.bin")
    check("upload resume completes to identical file", sha256(root / "big2.bin") == big_hash)
    check("upload state file removed", not os.path.exists(str(big) + ".upload.json"))

    print("range edge cases")
    h = {"Authorization": f"Bearer {TOKEN}"}
    r = requests.get(srv.url + "/files/in/small.txt", headers={**h, "Range": "bytes=999999-"})
    check("range past end -> 416", r.status_code == 416 and r.headers.get("Content-Range", "").startswith("bytes */"))
    r = requests.get(srv.url + "/files/in/small.txt", headers={**h, "Range": "bytes=-5"})
    check("suffix range", r.status_code == 206 and r.content == (b"hello fts\n" * 100)[-5:])
    r = requests.head(srv.url + "/files/in/small.txt", headers=h)
    check("HEAD has size and mtime", r.status_code == 200 and r.headers["X-Size"] == "1000" and "X-Mtime" in r.headers)
    r = requests.get(srv.url + "/files/in", headers=h)
    check("GET a folder -> 404", r.status_code == 404)
    r = requests.get(srv.url + "/files/does/not/exist", headers=h)
    check("GET missing -> 404", r.status_code == 404)

    print("folder copy")
    tree = work / "tree"
    for rel in ["a.txt", "sub/b.txt", "sub/deep/c.bin", "empty_dir/.keep"]:
        p = tree / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(os.urandom(1000 + len(rel)))
    (tree / "sub" / "skip.tmp").write_bytes(b"tmp")
    os.utime(tree / "sub" / "b.txt", (1500000000, 1500000000))
    c.upload_dir(str(tree), "tree", exclude=["*.tmp"])
    check("upload_dir reproduces tree", (root / "tree/sub/deep/c.bin").read_bytes() == (tree / "sub/deep/c.bin").read_bytes())
    check("upload_dir excludes pattern", not (root / "tree/sub/skip.tmp").exists())
    check("upload_dir keeps mtime", abs(os.stat(root / "tree/sub/b.txt").st_mtime - 1500000000) < 0.01)
    back = work / "tree_back"
    c.download_dir("tree", str(back))
    check("download_dir reproduces tree", (back / "sub/deep/c.bin").read_bytes() == (tree / "sub/deep/c.bin").read_bytes())
    check("download_dir keeps mtime", abs(os.stat(back / "sub/b.txt").st_mtime - 1500000000) < 0.01)
    listing = c.list("tree")
    check("listing has dirs and files", {e.path for e in listing} >= {"a.txt", "sub", "sub/b.txt", "sub/deep", "sub/deep/c.bin"})

    print("sync")
    plan = c.sync(str(tree), "tree", mode="push", dry_run=True, exclude=["*.tmp"])
    check("sync unchanged copies nothing", not plan.copy and not plan.mkdir, str(plan))
    (tree / "a.txt").write_bytes(b"changed")
    (tree / "sub" / "new.txt").write_bytes(b"new")
    os.remove(tree / "sub" / "deep" / "c.bin")
    plan = c.sync(str(tree), "tree", mode="push", dry_run=True, delete=True, exclude=["*.tmp"])
    check("dry-run plan lists only differences", sorted(plan.copy) == ["a.txt", "sub/new.txt"] and plan.delete == ["sub/deep/c.bin"], str(plan))
    check("dry-run changed nothing", (root / "tree/sub/deep/c.bin").exists() and not (root / "tree/sub/new.txt").exists())
    plan = c.sync(str(tree), "tree", mode="push", exclude=["*.tmp"])  # delete=False
    check("sync without delete keeps extra remote file", (root / "tree/sub/deep/c.bin").exists())
    check("sync copied the changes", (root / "tree/a.txt").read_bytes() == b"changed" and (root / "tree/sub/new.txt").exists())
    plan = c.sync(str(tree), "tree", mode="push", delete=True, exclude=["*.tmp"])
    check("sync with delete removes extra remote file", not (root / "tree/sub/deep/c.bin").exists())
    plan = c.sync(str(tree), "tree", mode="push", dry_run=True, exclude=["*.tmp"])
    check("second sync is a no-op", not plan.copy and not plan.delete, str(plan))
    # pull direction
    pulled = work / "pulled"
    c.sync(str(pulled), "tree", mode="pull")
    check("pull creates local copy", (pulled / "sub/new.txt").read_bytes() == b"new")
    (root / "tree" / "server_only.txt").write_bytes(b"srv")
    (pulled / "local_only.txt").write_bytes(b"loc")
    plan = c.sync(str(pulled), "tree", mode="pull", delete=True)
    check("pull with delete", (pulled / "server_only.txt").exists() and not (pulled / "local_only.txt").exists(), str(plan))
    # verify=True detects same size+mtime but different content
    (root / "tree" / "a.txt").write_bytes(b"CHANGED")  # same length as "changed"
    os.utime(root / "tree" / "a.txt", (os.stat(tree / "a.txt").st_mtime,) * 2)
    plan = c.sync(str(tree), "tree", mode="push", dry_run=True, exclude=["*.tmp"])
    check("without verify looks unchanged", "a.txt" not in plan.copy)
    plan = c.sync(str(tree), "tree", mode="push", dry_run=True, verify=True, exclude=["*.tmp"])
    check("verify=True finds content difference", "a.txt" in plan.copy, str(plan))

    print("delete / mkdir")
    c.mkdir("made/deep/dir")
    check("mkdir nested", (root / "made/deep/dir").is_dir())
    r = requests.delete(srv.url + "/files/made", headers=h)
    check("delete non-empty folder without recursive -> 409", r.status_code == 409, str(r.status_code))
    check("delete recursive", c.delete("made", recursive=True) and not (root / "made").exists())
    check("delete missing returns False", c.delete("nope") is False)

    print("large listing streams")
    many = root / "many"
    many.mkdir()
    n_files = 20000
    for i in range(n_files):
        (many / f"f{i:06d}.txt").write_bytes(b"x")
    t = time.perf_counter()
    count = 0
    first_at = None
    for _ in c.iter_list("many"):
        count += 1
        if first_at is None:
            first_at = time.perf_counter() - t
    dt = time.perf_counter() - t
    check(f"listing {n_files} files complete", count == n_files, str(count))
    print(f"       first entry after {first_at * 1000:.0f} ms, all after {dt:.2f} s")
    shutil.rmtree(many)

    print("keep-alive")
    s = requests.Session()
    s.headers["Authorization"] = f"Bearer {TOKEN}"
    t = time.perf_counter()
    for _ in range(200):
        s.get(srv.url + "/ping").raise_for_status()
    dt = time.perf_counter() - t
    check("200 pings on one connection under 2 s", dt < 2.0, f"{dt:.2f}s")

    print("exec")
    try:
        c.exec("echo hi")
        check("exec disabled by default", False)
    except FtsError as e:
        check("exec disabled by default -> 403", e.status == 403, str(e))
    ex_root = tmp / "exroot"
    (ex_root / "sub dir").mkdir(parents=True)
    (ex_root / "sub dir" / "marker.txt").write_text("found me")
    ex = ServerProc(str(ex_root), ["--allow-exec"])
    try:
        xc = Client(ex.url, TOKEN)
        py = sys.executable
        r = xc.exec("echo hello")
        check("shell command stdout", r.returncode == 0 and r.stdout.strip() == "hello" and r.ok, repr(r.stdout))
        r = xc.exec("echo out && echo err 1>&2 && exit 3")
        check("stdout/stderr separate and exit code", r.returncode == 3 and "out" in r.stdout and "err" in r.stderr and "err" not in r.stdout, str(r))
        r = xc.exec([py, "-c", "import sys; print(sys.argv[1:])", "a b", 'q"uote', "x&y"])
        check("argv passes arguments exactly", r.stdout.strip() == str(["a b", 'q"uote', "x&y"]), r.stdout)
        r = xc.exec([py, "-X", "utf8", "-c", "import sys; sys.stdout.write(sys.stdin.read().upper())"], stdin="héllo")
        check("stdin text", r.stdout == "HÉLLO", repr(r.stdout))
        blob = bytes(range(256)) * 40
        r = xc.exec([py, "-c", "import sys; sys.stdout.buffer.write(sys.stdin.buffer.read()[::-1])"], stdin=blob)
        check("stdin/stdout binary safe", r.stdout_bytes == blob[::-1])
        r = xc.exec([py, "-c", "import os; print(os.getcwd()); print(open('marker.txt').read())"], cwd="sub dir")
        check("cwd relative to root", r.stdout.splitlines()[0].rstrip("\\/").endswith("sub dir") and "found me" in r.stdout, r.stdout + r.stderr)
        r = xc.exec([py, "-c", "import os; print(os.environ['FTS_TEST_VAR'], 'PATH' in os.environ)"], env={"FTS_TEST_VAR": "v1"})
        check("env added to server environment", r.stdout.split() == ["v1", "True"], r.stdout + r.stderr)
        t = time.perf_counter()
        r = xc.exec(f'"{py}" -c "import time; time.sleep(30)"', timeout=1)  # via shell: python is a grandchild
        dt = time.perf_counter() - t
        check("timeout kills the whole process tree", r.timed_out and not r.ok and dt < 5, f"{r} dt={dt:.1f}")
        r = xc.exec(f'"{py}" -c "print(1 + 1)" && echo "a & b" | findstr "a & b"')
        check("shell string with quotes, pipes and &&", r.returncode == 0 and r.stdout.split()[0] == "2" and '"a & b"' in r.stdout, repr(r.stdout + r.stderr))
        r = xc.exec("echo %FTS_SHELL_VAR%-%CD%", env={"FTS_SHELL_VAR": "expanded"}, cwd="sub dir")
        check("shell expands variables, honours env and cwd", r.stdout.startswith("expanded-") and r.stdout.strip().endswith("sub dir"), repr(r.stdout))
        r = xc.exec("findstr x", stdin="axb\nnope\n")
        check("shell command reads stdin", r.stdout.strip() == "axb", repr(r.stdout))
        r = xc.exec([py, "-c", "import sys; sys.stdout.write('x' * 3_000_000); sys.stderr.write('y' * 1_000_000)"])
        check("large output intact", len(r.stdout) == 3_000_000 and len(r.stderr) == 1_000_000 and set(r.stdout) == {"x"})
        chunks = []
        r = xc.exec([py, "-u", "-c", "import time\nfor i in range(3):\n    print(i, flush=True); time.sleep(0.4)"],
                    on_stdout=lambda b: chunks.append(time.perf_counter()))
        check("output streams while running", len(chunks) >= 3 and chunks[-1] - chunks[0] > 0.5, str(len(chunks)))
        try:
            xc.exec(["no_such_program_xyz"])
            check("missing program -> 400", False)
        except FtsError as e:
            check("missing program -> 400", e.status == 400 and "spawn failed" in e.message, str(e))
        try:
            xc.exec("exit 2", check=True)
            check("check=True raises", False)
        except ExecError as e:
            check("check=True raises ExecError with result", e.result.returncode == 2)
        try:
            xc.exec("echo x", cwd="../")
            check("cwd cannot leave root", False)
        except FtsError as e:
            check("cwd cannot leave root -> 403", e.status == 403, str(e))
        try:
            xc.exec("echo x", cwd="nope")
            check("missing cwd -> 404", False)
        except FtsError as e:
            check("missing cwd -> 404", e.status == 404, str(e))
        if os.name == "nt":
            r = xc.exec("exit 3221225477")
            check("full 32-bit exit code", r.returncode == 3221225477, str(r.returncode))
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(8) as pool:
            outs = list(pool.map(lambda i: xc.exec([py, "-c", f"print({i} * 2)"]).stdout.strip(), range(16)))
        check("16 concurrent commands", outs == [str(i * 2) for i in range(16)], str(outs))
        r = xc.exec("echo after")
        check("connection reusable after exec", r.stdout.strip() == "after" and xc.ping())
        if os.name == "nt":
            # Dropping the connection must kill the command, including grandchildren.
            (ex_root / "loop.py").write_text(
                "import os,time\nopen('pid.txt','w').write(str(os.getpid()))\nwhile True:\n    print('tick', flush=True); time.sleep(0.2)\n")
            import json as _json
            rr = requests.post(ex.url + "/exec", data=_json.dumps({"shell": f'"{py}" loop.py'}),
                               headers={"Authorization": f"Bearer {TOKEN}"}, stream=True)
            lines = rr.iter_lines()
            next(lines); next(lines)
            pid = (ex_root / "pid.txt").read_text()
            alive = lambda: pid in subprocess.run(["tasklist", "/FI", f"PID eq {pid}"], capture_output=True, text=True).stdout
            was_alive = alive()
            rr.close()
            t0 = time.perf_counter()
            while alive() and time.perf_counter() - t0 < 15:
                time.sleep(0.2)
            check("dropped connection kills the command tree", was_alive and not alive())
        bad = requests.post(ex.url + "/exec", data="not json", headers={"Authorization": f"Bearer {TOKEN}"})
        check("invalid JSON -> 400", bad.status_code == 400)
        bad = requests.post(ex.url + "/exec", json={"argv": ["x"]})
        check("exec without token -> 401", bad.status_code == 401)
    finally:
        ex.stop()

    print("read-only server")
    ro_root = tmp / "ro"
    ro_root.mkdir()
    (ro_root / "x.txt").write_bytes(b"x")
    ro = ServerProc(str(ro_root), ["--read-only"])
    try:
        rc = Client(ro.url, TOKEN)
        check("read-only allows download", rc.download("x.txt", str(work / "x.txt")).size == 1)
        try:
            rc.upload(str(small), "y.txt")
            check("read-only blocks upload", False)
        except FtsError as e:
            check("read-only blocks upload", e.status == 403, str(e))
        try:
            rc.delete("x.txt")
            check("read-only blocks delete", False)
        except FtsError as e:
            check("read-only blocks delete", e.status == 403, str(e))
        try:
            rc.mkdir("d")
            check("read-only blocks mkdir", False)
        except FtsError as e:
            check("read-only blocks mkdir", e.status == 403, str(e))
    finally:
        ro.stop()

    print("idle timeout")
    it = ServerProc(str(ro_root), idle_timeout=2)
    t = time.perf_counter()
    Client(it.url, TOKEN).ping()
    it.proc.wait(timeout=10)
    dt = time.perf_counter() - t
    check("server exits after idle timeout", it.proc.returncode == 0 and 1.5 <= dt <= 6, f"rc={it.proc.returncode} dt={dt:.1f}")

    print("shutdown")
    sd = ServerProc(str(ro_root))
    Client(sd.url, TOKEN).shutdown()
    sd.proc.wait(timeout=5)
    check("POST /shutdown stops the server", sd.proc.returncode == 0)

    print("env token")
    env = dict(os.environ, FTS_TOKEN="fromenv")
    p = subprocess.Popen([str(EXE), "--root", str(ro_root), "--port", "0"], stdout=subprocess.PIPE, text=True, env=env)
    port = int(p.stdout.readline().split("=")[1])
    try:
        check("FTS_TOKEN env works", Client(f"http://127.0.0.1:{port}", "fromenv").ping())
    finally:
        p.kill()

    if srv.stderr:
        print("server stderr:\n" + srv.stderr)


if __name__ == "__main__":
    main()
