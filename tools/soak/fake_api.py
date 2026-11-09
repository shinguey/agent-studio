"""Soak test: a fake Anthropic API that walks an agent through every tool.

Also a fake page for web_fetch and a fake Tavily for web_search. Nothing here
costs money or reaches the internet.

A prompt names what to do:
  round N TAG        one call per answer through the list in `steps`, then text
  stop N TAG         one long call, which the driver stops
  watch N TAG        a background job and a watch on it
  watchctl K N TAG   status, update, pause, go on, then stop of the chat's watch K
Checks of a watch are recognised by their system prompt; they look, sometimes
recover, and report (see `check`). Faults are made on purpose: a share of the
requests answer 500, are cut in the middle, or do not report.

GET /stats: how each tool did, as the model saw it. That is what shows that a
feature really ran rather than failing the same way for hours.

usage: fake_api.py PORT PYTHON [--hosts a,b,c] [--fts NAME] [--faults 0.02]
"""
import argparse, json, random, re, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

ap = argparse.ArgumentParser()
ap.add_argument("port", type=int)
ap.add_argument("python")
ap.add_argument("--hosts", default="soak_key,soak_pp,soak_pw,soak_via")
ap.add_argument("--fts", default="")
ap.add_argument("--faults", type=float, default=0.003)
args = ap.parse_args()
PORT, PY = args.port, args.python
HOSTS = args.hosts.split(",")
FTS = args.fts

lock = threading.Lock()
stats = {"requests": 0, "pages": 0, "searches": 0, "faults": 0, "checks": 0, "compactions": 0, "subagents": 0,
         "models": {}, "check_status": {}, "tools": {}, "errors": {}}


def tally(name, ok, text=""):
    with lock:
        t = stats["tools"].setdefault(name, {"ok": 0, "err": 0})
        t["ok" if ok else "err"] += 1
        if not ok:
            e = stats["errors"].setdefault(name, {})
            key = re.sub(r"\d+", "#", text[:120])
            if key in e or len(e) < 12:
                e[key] = e.get(key, 0) + 1


def fts_steps(n, tag):
    """A Windows host: no shell tricks."""
    h, d = FTS, f"soak_{tag}"
    return [
        ("ssh", {"host": h, "command": f"mkdir {d} 2>nul & echo alpha> {d}\\e.txt & echo beta>> {d}\\e.txt & ver"}),
        ("read_file", {"host": h, "path": f"{d}/e.txt"}),
        ("edit_file", {"host": h, "path": f"{d}/e.txt", "old_string": "alpha", "new_string": "ALPHA"}),
        ("write_file", {"host": h, "path": f"{d}/w.txt", "content": f"round {n}\n"}),
        ("list_dir", {"host": h, "path": d}),
        ("grep", {"host": h, "pattern": "beta", "path": d}),
        ("glob", {"host": h, "pattern": "*.txt", "path": d}),
        ("python", {"host": h, "code": "try: acc\nexcept NameError: acc = []\nacc.append('x' * 1000)\nlen(acc)", "reset": n % 7 == 6}),
        ("ssh_upload", {"host": h, "local_path": f"up_{tag}.txt", "remote_path": f"{d}/up.txt"}),
        ("ssh_download", {"host": h, "remote_path": f"{d}/up.txt", "local_path": f"down/{tag}_fts.txt"}),
    ]


def steps(n, tag, last_task):
    h = HOSTS[n % len(HOSTS)]
    d = f"soak/{tag}"
    sess = "main" if n % 3 else f"s{n % 4}"
    big = "".join(random.choice("abcdefghij\n") for _ in range(3000))
    s = [
        ("bash", {"command": PY + f" -c \"import os;open('up_{tag}.txt','w').write(os.urandom(30000).hex())\" && echo made"}),
        ("edit_file", {"path": "notes.txt", "edits": [{"old_string": "line two", "new_string": "LINE TWO"}, {"old_string": "line three", "new_string": "LINE THREE"}]}),
        ("edit_file", {"path": "notes.txt", "edits": [{"old_string": "LINE TWO", "new_string": "line two"}, {"old_string": "LINE THREE", "new_string": "line three"}]}),
        ("write_file", {"path": f"written/{tag}.txt", "content": f"round {n}\n" + big[:300]}),
        ("write_file", {"path": f"written/{tag}.txt", "content": f"round {n}, all of it again\n"}),
        ("read_file", {"path": "notes.txt", "lines": "1-5"}),
        ("list_dir", {"path": "."}),
        ("grep", {"pattern": "round", "path": "."}),
        ("glob", {"pattern": "**/*.txt"}),
        # the same page twice: the second comes from the cache
        ("web_fetch", {"url": f"http://127.0.0.1:{PORT}/page/{n}", "start": 0}),
        ("web_fetch", {"url": f"http://127.0.0.1:{PORT}/page/{n}", "start": 0}),
        # large: saved to a file. A redirect. Not there.
        ("web_fetch", {"url": f"http://127.0.0.1:{PORT}/large/{n}", "start": 0}),
        ("web_fetch", {"url": f"http://127.0.0.1:{PORT}/redirect/{n}", "start": 0}),
        ("web_fetch", {"url": f"http://127.0.0.1:{PORT}/missing/{n}", "start": 0}),
        ("web_search", {"query": f"soak test {n}", "max_results": 5}),
        ("python", {"code": "import math\ntry: acc\nexcept NameError: acc = []\nacc.append(sum(range(100000)))\nlen(acc), math.pi", "session": sess, "reset": n % 7 == 6}),
        ("ssh", {"host": h, "command": f"mkdir -p {d} && printf 'a=1\\nb=2\\n' > {d}/e.txt && seq 1 5000 && uname -a"}),
        ("ssh_upload", {"host": h, "local_path": f"up_{tag}.txt", "remote_path": f"{d}/up.txt"}),
        ("ssh_download", {"host": h, "remote_path": f"{d}/up.txt", "local_path": f"down/{tag}.txt"}),
        ("ssh_download", {"host": h, "remote_path": f"{d}/*.txt", "local_path": f"down/{tag}_glob/"}),
        ("ssh_run_script", {"host": h, "script": "script.py", "args": [str(n), "x y"]}),
        ("ssh_run_script", {"host": h, "script": "script.sh", "args": [str(n)]}),
        ("read_file", {"host": h, "path": f"{d}/e.txt"}),
        ("edit_file", {"host": h, "path": f"{d}/e.txt", "old_string": "a=1", "new_string": f"a={n}\n{big[:200]}"}),
        ("list_dir", {"host": h, "path": d}),
        ("grep", {"host": h, "pattern": "b=2", "path": d}),
        ("glob", {"host": h, "pattern": "*.txt", "path": d}),
        ("python", {"host": h, "code": "try: acc\nexcept NameError: acc = []\nacc.append('x' * 1000)\nlen(acc)", "session": sess, "reset": n % 7 == 6}),
        ("ssh", {"host": h, "command": "exit 3"}),
        ("python", {"code": "1/0"}),
        ("read_file", {"path": "missing.txt"}),
        ("ssh", {"host": "nosuchhost", "command": "true"}),
        # background tasks: short ones that end (and bring an automatic
        # message), a long one that is stopped, here and on a host
        ("bash", {"command": PY + " -c \"import time;print('bg here');time.sleep(1);print('end')\"", "background": True}),
        ("task_output", {}),
        ("task_output", {"id": "$TASK"}),
        ("ssh", {"host": h, "command": "for i in 1 2 3; do echo bg $i; sleep 1; done", "background": True}),
        ("task_output", {"id": "$TASK", "start": 0, "bytes": 100}),
        ("ssh", {"host": h, "command": "sleep 300", "background": True}),
        ("task_stop", {"id": "$TASK"}),
        ("bash", {"command": PY + " -c \"import time;time.sleep(300)\"", "background": True}),
        ("task_stop", {"id": "$TASK"}),
        ("task_output", {"id": 9999}),
        ("watch_status", {}),
    ]
    if n % 5 == 0:
        s.append(("delegate_task", {"task": "subtask: answer in one word.", "title": f"sub {n}", "max_calls": 3}))
    if n % 5 == 2:
        s.append(("fork_agent", {"task": "subtask: answer in one word.", "title": f"fork {n}"}))
    if n % 10 == 3:
        # built by a script: the headless browser
        s.append(("web_fetch", {"url": f"http://127.0.0.1:{PORT}/spa/{n}", "start": 0}))
    if FTS:
        s += fts_steps(n, tag)
    return s


def stop_step(n):
    h = HOSTS[n % len(HOSTS)]
    k = n % 3
    if k == 0:
        return ("ssh", {"host": h, "command": "sleep 60"})
    if k == 1:
        return ("python", {"code": "import time\ntime.sleep(60)"})
    return ("python", {"host": h, "code": "import time\ntime.sleep(60)"})


def watch_steps(n, tag, last_task):
    h = HOSTS[n % len(HOSTS)]
    here = n % 4 == 3
    job = PY + " -c \"import time\nfor i in range(400):\n print('step',i,flush=True);time.sleep(3)\"" if here else \
        "i=0; while [ $i -lt 400 ]; do echo step $i; i=$((i+1)); sleep 3; done"
    start = ("bash", {"command": job, "background": True}) if here else ("ssh", {"host": h, "command": job, "background": True})
    watch = {
        "title": f"job {n} {tag}",
        "brief": f"HOST={'' if here else h} The job counts steps; it should end by itself. A soak test, nothing real. " + "words " * 40,
        "task": "$TASK",
        "observe": ["uname -a", "echo look"],
        "recover": ["echo recover"],
        "may_stop": n % 2 == 0,
        "interval_minutes": 2,
        "min_interval_minutes": 1,
        "max_recoveries": 3,
        "max_checks": 40,
    }
    if not here:
        watch["host"] = h
    return [start, ("watch_create", watch), ("watch_status", {}), ("watch_status", {"id": 0})]


def watchctl_steps(k, tag):
    return [
        ("watch_status", {"id": k}),
        ("watch_update", {"id": k, "check_now": True}),
        ("watch_update", {"id": k, "note": "soak: look again"}),
        ("watch_update", {"id": k, "interval_minutes": 3, "pinned": False}),
        ("watch_update", {"id": k, "paused": True}),
        ("watch_update", {"id": k, "paused": False}),
        ("watch_status", {"id": k}),
        ("watch_stop", {"id": k}),
        ("watch_stop", {"id": 9999}),
    ]


def user_text(m):
    c = m.get("content")
    if isinstance(c, str):
        return c
    return "".join(b.get("text", "") for b in c if isinstance(b, dict) and b.get("type") == "text")


def prompt_and_step(body):
    """The last prompt of the driver's in the messages, and the answers since."""
    msgs = body.get("messages", [])
    start, text = None, ""
    for i, m in enumerate(msgs):
        if m.get("role") != "user":
            continue
        t = user_text(m)
        if t.startswith("(automatic)"):
            continue
        if re.search(r"\b(round|stop|watch|watchctl) \d+", t):
            start, text = i, t
    if start is None:
        return "", 0
    return text, sum(1 for m in msgs[start + 1:] if m.get("role") == "assistant")


def see_results(body):
    """How the calls of the last answer did, as the model is told."""
    msgs = body.get("messages", [])
    if len(msgs) < 2 or msgs[-1].get("role") != "user" or isinstance(msgs[-1].get("content"), str):
        return
    names = {}
    for m in msgs[-3:]:
        if m.get("role") == "assistant" and not isinstance(m.get("content"), str):
            for b in m["content"]:
                if b.get("type") == "tool_use":
                    names[b["id"]] = b["name"]
    for b in msgs[-1]["content"]:
        if b.get("type") != "tool_result":
            continue
        c = b.get("content")
        text = c if isinstance(c, str) else "".join(x.get("text", "") for x in c or [] if isinstance(x, dict))
        tally(names.get(b.get("tool_use_id"), "?"), not b.get("is_error"), text)


def last_task(body):
    """The id the last "Background task N started" said."""
    found = 0
    for m in body.get("messages", []):
        c = m.get("content")
        if m.get("role") != "user" or isinstance(c, str):
            continue
        for b in c:
            if b.get("type") != "tool_result":
                continue
            x = b.get("content")
            text = x if isinstance(x, str) else "".join(y.get("text", "") for y in x or [] if isinstance(y, dict))
            r = re.search(r"Background task (\d+) started", text)
            if r:
                found = int(r.group(1))
    return found


def sse_tool(name, inp, i, usage=100):
    tid = f"toolu_{random.randrange(1 << 40):x}_{i}"
    ev = [
        ("message_start", {"type": "message_start", "message": {"model": "claude", "usage": {"input_tokens": usage, "cache_read_input_tokens": 1000, "output_tokens": 1}}}),
        ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
        ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": f"Step {i}: {name}."}}),
        ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ("content_block_start", {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": tid, "name": name, "input": {}}}),
        ("content_block_delta", {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": json.dumps(inp)}}),
        ("content_block_stop", {"type": "content_block_stop", "index": 1}),
        ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 50}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(f"event: {e}\ndata: {json.dumps(d)}\n\n" for e, d in ev)


def sse_text(text, usage=100):
    ev = [
        ("message_start", {"type": "message_start", "message": {"model": "claude", "usage": {"input_tokens": usage, "output_tokens": 1}}}),
        ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
    ]
    for w in text.split(" "):
        ev.append(("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": w + " "}}))
    ev += [
        ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 30}}),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(f"event: {e}\ndata: {json.dumps(d)}\n\n" for e, d in ev)


def fill(inp, task):
    return {k: (task if v == "$TASK" else v) for k, v in inp.items()}


def check(body):
    """One check of a watch: look, perhaps recover, report."""
    msgs = body["messages"]
    first = user_text(msgs[0])
    step = sum(1 for m in msgs if m.get("role") == "assistant")
    model = body.get("model", "")
    cheap = "haiku" in model
    with lock:
        stats["checks"] += step == 0
        stats["models"][model] = stats["models"].get(model, 0) + (step == 0)
    r = re.search(r"HOST=(\S*)", first)
    host = r.group(1) if r else ""
    look = {"command": "echo look"}
    if host:
        look["host"] = host
    tool = "ssh" if host else "bash"
    if step == 0:
        # sometimes one that is not on the list: refused
        if random.random() < 0.1:
            look["command"] = "rm -rf /tmp/never"
        return sse_tool(tool, look, 0)
    if step == 1 and not cheap and random.random() < 0.7:
        look["command"] = "echo recover"
        return sse_tool(tool, look, 1)
    # a check that talks instead of reporting: told to report
    if step == 1 and random.random() < 0.03:
        return sse_text("I think all is fine.")
    roll = random.random()
    if not cheap:
        status = "recovering" if roll < 0.6 else "recovered" if roll < 0.85 else "needs_attention"
    elif roll < 0.8:
        status = "ok"
    elif roll < 0.9:
        status = "stuck"
    elif roll < 0.94:
        status = "needs_attention"
    elif roll < 0.98:
        status = "done"
    else:
        status = "failed"
    with lock:
        stats["check_status"][status] = stats["check_status"].get(status, 0) + 1
    rep = {"status": status, "marker": f"step {random.randrange(3)}", "summary": "Soak check: " + status + ". " + "s" * 300,
           "notes": "What the next check must know. " + "n" * random.randrange(3000)}
    if random.random() < 0.3:
        rep["next_check_minutes"] = 1
        rep["reason"] = "soak"
    return sse_tool("check_report", rep, 2)


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 120

    def log_message(self, *a):
        pass

    def send(self, code, ctype, data, headers=()):
        b = data.encode()
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(b)))
        self.send_header("connection", "close")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)
        self.close_connection = True

    def do_GET(self):
        if self.path == "/stats":
            with lock:
                return self.send(200, "application/json", json.dumps(stats))
        with lock:
            stats["pages"] += 1
        if self.path.startswith("/missing"):
            return self.send(404, "text/html", "<html><body>not here</body></html>")
        if self.path.startswith("/redirect"):
            return self.send(302, "text/html", "", [("location", self.path.replace("/redirect", "/page"))])
        if self.path.startswith("/spa"):
            page = "<html><head><title>Spa</title></head><body><div id=app></div><script>document.getElementById('app').innerHTML='<h1>Built</h1>'+'<p>by script</p>'.repeat(50)</script></body></html>"
            return self.send(200, "text/html; charset=utf-8", page)
        count = 20000 if self.path.startswith("/large") else 600
        items = "".join(f"<li><a href='/x/{i}'>item {i}</a> some text &amp; more</li>" for i in range(count))
        page = f"<html><head><title>Soak {self.path}</title><script>var x=1;</script></head><body><h1>Page</h1><p>Hello <b>world</b></p><ul>{items}</ul></body></html>"
        self.send(200, "text/html; charset=utf-8", page)

    def do_POST(self):
        n = int(self.headers.get("content-length", "0"))
        raw = self.rfile.read(n)
        if self.path.endswith("/search"):
            with lock:
                stats["searches"] += 1
            q = json.loads(raw).get("query", "")
            res = {"answer": f"About {q}.", "results": [{"title": f"Result {i}", "url": f"https://example.com/{i}", "content": "passage " * 40, "published_date": "2026-11-01"} for i in range(5)]}
            return self.send(200, "application/json", json.dumps(res))
        body = json.loads(raw)
        with lock:
            stats["requests"] += 1
        see_results(body)

        # faults: the provider fails, or the stream is cut
        roll = random.random()
        if roll < args.faults / 2:
            with lock:
                stats["faults"] += 1
            return self.send(500, "application/json", '{"type":"error","error":{"type":"api_error","message":"soak fault"}}')
        if roll < args.faults:
            with lock:
                stats["faults"] += 1
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.end_headers()
            self.wfile.write(sse_text("cut in the middle")[:200].encode())
            self.wfile.flush()
            self.close_connection = True
            return

        sysp = body.get("system")
        sys_text = sysp if isinstance(sysp, str) else "".join(b.get("text", "") for b in sysp or [] if isinstance(b, dict))
        if "You are a monitor" in sys_text:
            return self.send(200, "text/event-stream", check(body))

        msgs = body.get("messages", [])
        last = user_text(msgs[-1]) if msgs else ""
        if "Your context is about to be compacted" in last:
            with lock:
                stats["compactions"] += 1
            return self.send(200, "text/event-stream", sse_text("Summary of the soak so far. " + "s " * 400))

        text, step = prompt_and_step(body)
        if not text:
            # a subagent, or an automatic message after the driver's prompt
            with lock:
                stats["subagents"] += "subtask" in (user_text(msgs[0]) if msgs else "")
            return self.send(200, "text/event-stream", sse_text("Fine."))
        words = text.split()
        tag = words[-1] if words else "c"
        task = last_task(body)
        try:
            if words[0] == "watchctl":
                seq = watchctl_steps(int(words[1]), tag)
            elif words[0] == "watch":
                seq = watch_steps(int(words[1]), tag, task)
            elif words[0] == "stop":
                seq = [stop_step(int(words[1]))]
            else:
                seq = steps(int(words[1]), tag, task)
        except (ValueError, IndexError):
            seq = []
        if step < len(seq):
            name, inp = seq[step]
            return self.send(200, "text/event-stream", sse_tool(name, fill(inp, task), step))
        self.send(200, "text/event-stream", sse_text(f"Done {words[0]} {words[1] if len(words) > 1 else ''}: every tool ran."))


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
