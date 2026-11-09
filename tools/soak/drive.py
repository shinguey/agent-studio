"""Soak test driver: keeps an agent_server busy for hours, and says how it went.

It starts nothing but its own load: the server, fake_api.py and the hosts are
set up by the caller (see README.md). Threads:

  churn (--churn of them)  prompts in a chat, deleted every 10 rounds: rounds
                           of every tool, stops, images, /compact, watches
                           (some still running when their chat goes)
  keeper                   one chat that is never deleted: a round now and then,
                           up to --watches watches on long jobs
  files                    the Files page's routes on the workspace and on hosts
  clients                  an agentctl that subscribes and goes, again and again

--seconds: how long. Writes progress to --out/progress.json every minute.
"""
import argparse, base64, http.client, json, os, random, re, struct, subprocess, sys, threading, time, urllib.parse, zlib

ap = argparse.ArgumentParser()
ap.add_argument("--port", type=int, required=True)
ap.add_argument("--token", default="soaktoken")
ap.add_argument("--ctl", required=True)
ap.add_argument("--out", required=True)
ap.add_argument("--seconds", type=int, default=600)
ap.add_argument("--churn", type=int, default=2)
ap.add_argument("--watches", type=int, default=4)
ap.add_argument("--file-hosts", default="", help="hosts for the Files page's routes, comma separated")
ap.add_argument("--round-gap", type=float, default=0, help="seconds of rest between churn rounds")
ap.add_argument("--no-files", action="store_true")
a = ap.parse_args()

os.makedirs(a.out, exist_ok=True)
env = dict(os.environ, AGENT_SERVER=f"ws://127.0.0.1:{a.port}", AGENT_TOKEN=a.token, MSYS_NO_PATHCONV="1")
end_at = time.time() + a.seconds
lock = threading.Lock()
progress = {"rounds": 0, "bad_rounds": 0, "stops": 0, "images": 0, "compacts": 0, "watches_made": 0, "watch_controls": 0,
            "chats_deleted": 0, "approvals": 0, "busy_waits": 0, "file_cycles": 0, "file_errors": {}, "client_cycles": 0, "ctl_errors": {}, "keeper_rounds": 0}


def count(key, n=1):
    with lock:
        progress[key] += n


def ctl(*args, timeout=900):
    p = subprocess.run([a.ctl, *args], env=env, capture_output=True, timeout=timeout)
    out = p.stdout.decode("utf-8", "replace") + p.stderr.decode("utf-8", "replace")
    if p.returncode != 0:
        with lock:
            key = re.sub(r"\d+", "#", (args[0] + ": " + out.strip()[-100:]))
            progress["ctl_errors"][key] = progress["ctl_errors"].get(key, 0) + 1
    return p.returncode, out


def alive():
    return time.time() < end_at


def png(size=300):
    """A real PNG of random pixels, not small."""
    raw = b"".join(b"\0" + os.urandom(size * 3) for _ in range(size))
    def chunk(k, d):
        return struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 1)) + chunk(b"IEND", b"")


image = os.path.join(a.out, "image.png")
with open(image, "wb") as f:
    f.write(png())


def workspace():
    _, out = ctl("list")
    for line in out.splitlines():
        if "] soak" in line:
            return int(line[line.index("[") + 1:line.index("]")])
    raise SystemExit("no workspace named soak:\n" + out)


WS = workspace()


def new_chat():
    while alive():
        rc, out = ctl("new-chat", str(WS))
        r = re.search(r"chat (\d+)", out)
        if r:
            return int(r.group(1))
        time.sleep(5)
    return 0


def prompt(chat, text, *extra):
    # busy: an automatic message about a task that ended, or a watch's recovery
    for _ in range(120):
        rc, out = ctl("prompt", *extra, str(chat), text)
        if "refused: Busy" not in out:
            break
        count("busy_waits")
        time.sleep(3)
    # a local address asks in every mode: "always" makes a rule for the site
    if "answer it in Agent Studio" in out:
        ctl("approve", str(chat), "always")
        count("approvals")
        time.sleep(20)
    return rc, out


def churn(tag):
    chat = new_chat()
    n = 0
    made = 0
    while alive():
        n += 1
        if n % 5 == 0:
            # stopped while a long call runs
            p = subprocess.Popen([a.ctl, "prompt", str(chat), f"stop {n} {tag}"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(4)
            ctl("stop", str(chat))
            try:
                p.wait(120)
            except subprocess.TimeoutExpired:
                p.kill()
            count("stops")
        elif n % 7 == 0:
            _, out = prompt(chat, f"round {n} {tag}", "--image", image)
            count("images")
            count("rounds")
            count("bad_rounds", 0 if "every tool ran" in out else 1)
        elif n % 11 == 0:
            prompt(chat, "/compact")
            count("compacts")
        elif n % 13 == 0 and made < 3:
            _, out = prompt(chat, f"watch {n} {tag}")
            made += 1
            count("watches_made")
            if n % 2:
                prompt(chat, f"watchctl {made} {n} {tag}")
                count("watch_controls")
        else:
            _, out = prompt(chat, f"round {n} {tag}")
            count("rounds")
            if "every tool ran" not in out:
                count("bad_rounds")
                with open(os.path.join(a.out, f"bad_{tag}.txt"), "w", encoding="utf-8") as f:
                    f.write(out[-4000:])
        if n % 10 == 0:
            # what still runs in it goes with it, watches too
            ctl("delete-chat", str(chat))
            count("chats_deleted")
            chat = new_chat()
            made = 0
        if a.round_gap:
            time.sleep(a.round_gap)
    ctl("delete-chat", str(chat))


def keeper():
    """The chat of someone who works for days: it is never deleted."""
    chat = new_chat()
    with open(os.path.join(a.out, "keeper_chat.txt"), "w") as f:
        f.write(str(chat))
    n, made = 0, 0
    while alive():
        n += 1
        if made < a.watches or n % 6 == 0:
            prompt(chat, f"watch {1000 + n} P{a.port}keeper")
            made += 1
            count("watches_made")
        else:
            prompt(chat, f"round {n} P{a.port}keeper")
            count("keeper_rounds")
        if n % 40 == 0:
            prompt(chat, "/compact")
            count("compacts")
        for _ in range(60):
            if not alive():
                return
            time.sleep(1)


# ---------------------------------------------------------------------------
#  The Files page
# ---------------------------------------------------------------------------

def req(method, base, route, path="", query="", body=None, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", a.port, timeout=300)
    url = base + route + ("/" + urllib.parse.quote(path) if path else "") + ("?" + query if query else "")
    h = {"authorization": "Bearer " + a.token}
    h.update(headers or {})
    conn.request(method, url, body=body, headers=h)
    r = conn.getresponse()
    data = r.read()
    conn.close()
    return r.status, data


def expect(where, st, data, ok=(200, 201, 204, 206)):
    if st not in ok:
        with lock:
            key = re.sub(r"\d+", "#", f"{where} {st} {data[:80]!r}")
            progress["file_errors"][key] = progress["file_errors"].get(key, 0) + 1


def file_cycle(base, name, n):
    d = f"agent-soak-{a.port}-{name}"
    try:
        expect("mkdir", *req("POST", base, "/mkdir", d))
        blob = os.urandom(1 << 20)
        p = f"{d}/a{n % 3}.bin"
        expect("put", *req("PUT", base, "/files", p, body=blob))
        expect("get", *req("GET", base, "/files", p))
        expect("range", *req("GET", base, "/files", p, headers={"range": "bytes=100-5000"}))
        expect("hash", *req("GET", base, "/hash", p))
        expect("list", *req("GET", base, "/list", d, "recursive=1"))
        expect("grep", *req("GET", base, "/grep", d, "q=never"), ok=(200, 400, 404))
        # the editor: a small text file saved, then a save over a change
        txt = f"{d}/t.txt"
        expect("put text", *req("PUT", base, "/files", txt, body=b"hello\n" * 200))
        expect("save", *req("PUT", base, "/files", txt, body=b"edited\n" * 200))
        # a ranged upload, then its commit (every 5th, the Files page's large file)
        if n % 5 == 0:
            big = os.urandom(3 << 20)
            q = f"{d}/big.bin"
            size = len(big)
            for start in range(0, size, 1 << 20):
                part = big[start:start + (1 << 20)]
                expect("ranged", *req("PUT", base, "/files", q, body=part, headers={"content-range": f"bytes {start}-{start + len(part) - 1}/{size}"}), ok=(200, 201, 204, 206, 308))
            expect("commit", *req("POST", base, "/commit", q, f"size={size}"))
        q = "from=" + urllib.parse.quote(p, safe="") + "&to=" + urllib.parse.quote(f"{d}/moved.bin", safe="") + "&overwrite=1"
        expect("move", *req("POST", base, "/move", "", q))
        if n % 3 == 0:
            arch = json.dumps({"paths": [f"{d}/t.txt"], "dest": f"{d}/x.tar.gz", "format": "tar.gz"})
            expect("archive", *req("POST", base, "/archive", body=arch, headers={"content-type": "application/json"}))
            ext = json.dumps({"path": f"{d}/x.tar.gz", "into": f"{d}/x{n}"})
            expect("extract", *req("POST", base, "/extract", body=ext, headers={"content-type": "application/json"}))
        expect("nothing", *req("GET", base, "/files", f"{d}/not-there"), ok=(404,))
        expect("delete", *req("DELETE", base, "/files", d, "recursive=1"))
        count("file_cycles")
    except Exception as e:
        with lock:
            key = f"{name}: {type(e).__name__} {str(e)[:60]}"
            progress["file_errors"][key] = progress["file_errors"].get(key, 0) + 1
        time.sleep(5)


def files():
    bases = [(f"/fs/{WS}", "workspace")] + [(f"/fs/@host/{h}", h) for h in a.file_hosts.split(",") if h]
    n = 0
    while alive():
        n += 1
        for base, name in bases:
            file_cycle(base, name, n)
        time.sleep(10)


def clients():
    while alive():
        ctl("list")
        count("client_cycles")
        time.sleep(30)


def writer():
    while True:
        with lock:
            snap = dict(progress, left_s=int(end_at - time.time()))
        tmp = os.path.join(a.out, "progress.tmp")
        with open(tmp, "w") as f:
            json.dump(snap, f, indent=1)
        os.replace(tmp, os.path.join(a.out, "progress.json"))
        if not alive():
            return
        time.sleep(60)


def guarded(fn, *args):
    """A thread that fails is told, and starts again."""
    while alive():
        try:
            fn(*args)
            return
        except Exception as e:
            with lock:
                key = f"{fn.__name__}: {type(e).__name__} {str(e)[:80]}"
                progress["ctl_errors"][key] = progress["ctl_errors"].get(key, 0) + 1
            time.sleep(10)


# the rule for the fake site, before anything else runs
first = new_chat()
prompt(first, f"round 0 P{a.port}setup")
ctl("stop", str(first))
ctl("delete-chat", str(first))

threads = [threading.Thread(target=guarded, args=(churn, f"P{a.port}c{i}")) for i in range(a.churn)]
threads += [threading.Thread(target=guarded, args=(keeper,)), threading.Thread(target=guarded, args=(clients,))]
if not a.no_files:
    threads.append(threading.Thread(target=guarded, args=(files,)))
w = threading.Thread(target=writer, daemon=True)
w.start()
for t in threads:
    t.start()
for t in threads:
    t.join()
w.join(90)
print(json.dumps(progress, indent=1))
