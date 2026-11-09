"""A command prints far more than the model should read, on a real server.

A fake model runs one command that prints --mb megabytes and fails, reads the saved output with
read_output, and answers. Checks what no unit test can: the file lands in the data folder, it
stops at its limit, the worker's memory stays flat while the command prints, the log does not
take the output in, and the file goes with the chat. No real API is used.

  python long_output.py BIN_DIR [--mb 1024]

Exit 0: all held. Exit 1: something did not (it says what). Needs psutil.
"""
import argparse, http.server, json, os, re, shutil, socket, socketserver, subprocess, sys, tempfile, threading, time
import psutil

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("--mb", type=int, default=1024)
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)

SAVED_LIMIT = 64 << 20
py = sys.executable.replace("\\", "/")
COMMAND = (
    f'"{py}" -c "import sys\n'
    f"for i in range({a.mb}): sys.stdout.write('block %d ' % i + 'x' * (1 << 20) + chr(10))\n"
    "print('THE REASON IT FAILED'); sys.exit(3)\""
)
seen = {}


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def sse(events):
    return "".join(f"event: {e}\ndata: {json.dumps(d)}\n\n" for e, d in events).encode()


def start():
    return ("message_start", {"type": "message_start", "message": {"model": "claude", "usage": {"input_tokens": 1, "output_tokens": 1}}})


def stop(reason):
    return [("message_delta", {"type": "message_delta", "delta": {"stop_reason": reason}, "usage": {"output_tokens": 1}}), ("message_stop", {"type": "message_stop"})]


def text_reply(text):
    return sse([start(), ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
                ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}),
                ("content_block_stop", {"type": "content_block_stop", "index": 0})] + stop("end_turn"))


def call(tool, args, tid):
    return sse([start(), ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": tid, "name": tool, "input": {}}}),
                ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": json.dumps(args)}}),
                ("content_block_stop", {"type": "content_block_stop", "index": 0})] + stop("tool_use"))


def last_result(body):
    last = body["messages"][-1]["content"]
    if isinstance(last, str):
        return None
    for b in last:
        if b.get("type") == "tool_result":
            c = b.get("content", "")
            return c if isinstance(c, str) else "".join(x.get("text", "") for x in c)
    return None


class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *x):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", "0"))))
        res = last_result(body)
        if res is None:
            reply = call("bash", {"command": COMMAND}, "t1")
        elif "bash" not in seen:
            seen["bash"] = res
            m = re.search(r'kept as output "([^"]+)"', res)
            seen["id"] = m.group(1) if m else ""
            reply = call("read_output", {"id": seen["id"], "pattern": "block 7 "}, "t2")
        else:
            seen["read"] = res
            reply = text_reply("Done.")
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(reply)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(reply)
        self.close_connection = True


class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


fake = Srv(("127.0.0.1", 0), Fake)
threading.Thread(target=fake.serve_forever, daemon=True).start()
tmp = tempfile.mkdtemp(prefix="long_output_")
data = os.path.join(tmp, "data")
outputs = os.path.join(data, "outputs")
port = free_port()
url = f"ws://127.0.0.1:{port}"
env = dict(os.environ, ANTHROPIC_API_KEY="fake-key", ANTHROPIC_BASE_URL=f"http://127.0.0.1:{fake.server_address[1]}", AGENT_TOKEN="t", AGENT_BROWSER="off")
log = open(os.path.join(tmp, "server.log"), "wb")
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", data, "--token", "t", "--no-seed"], env=env, stdout=log, stderr=log)
failures = []


def check(ok, what):
    print(("  ok   " if ok else "  FAIL ") + what, flush=True)
    if not ok:
        failures.append(what)


def ctl(*args, timeout=30):
    p = subprocess.run([ctl_exe, "--server", url, "--token", "t", *args], env=env, capture_output=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")


def tree_mb():
    # the worker: what the output could pile up in
    for c in psutil.Process(server.pid).children():
        if "worker" in c.name().lower() or "agent" in c.name().lower():
            m = c.memory_info()
            return m.rss / 1e6, getattr(m, "private", m.rss) / 1e6
    return 0.0, 0.0


def log_size():
    total = 0
    for root, _, files in os.walk(data):
        if os.path.basename(root) != "outputs":
            total += sum(os.path.getsize(os.path.join(root, f)) for f in files)
    return total


verdict = 1
try:
    for _ in range(50):
        try:
            if ctl("list", timeout=5)[0] == 0:
                break
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.2)
    check(ctl("perm-mode", "auto_all")[0] == 0, "permissions set")
    rc, out = ctl("create-workspace", "long", tmp)
    check(rc == 0, "workspace made")
    ws = re.search(r"\[(\d+)\] long", ctl("list")[1]).group(1)
    chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)

    peak = [0.0, 0.0]
    done = threading.Event()

    def sample():
        while not done.wait(0.1):
            try:
                r, p = tree_mb()
            except psutil.Error:
                continue
            peak[0], peak[1] = max(peak[0], r), max(peak[1], p)

    threading.Thread(target=sample, daemon=True).start()
    before = None
    t0 = time.time()
    p = subprocess.Popen([ctl_exe, "--server", url, "--token", "t", "prompt", chat, "Run it."], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)
    before = tree_mb()
    rc = p.wait(timeout=600)
    took = time.time() - t0
    done.set()
    print(f"  {a.mb} MB printed, {took:.0f} s. Worker: {before[0]:.0f} MB resident after 1 s, peak {peak[0]:.0f} MB resident, {peak[1]:.0f} MB private")

    shown = seen.get("bash", "")
    check(rc == 0, "the prompt finished")
    check(0 < len(shown) < 17 * 1024, f"what the model read is {len(shown)} bytes")
    check(shown.startswith("block 0 "), "it starts at the start")
    check("THE REASON IT FAILED" in shown, "it holds the reason, at the end")
    check("[exit code 3]" in shown, "it holds the exit code")
    check("block 7 " not in shown, "it does not hold the middle")
    check(bool(seen.get("id")), f"it gives an id: {seen.get('id')}")
    files = os.listdir(outputs) if os.path.isdir(outputs) else []
    check(len(files) == 1 and files[0].startswith(f"chat{chat}-"), f"one file in <data>/outputs: {files}")
    size = os.path.getsize(os.path.join(outputs, files[0])) if files else 0
    expected = min(SAVED_LIMIT, a.mb << 20)
    check(size == expected or (a.mb << 20) < SAVED_LIMIT, f"it stopped at its limit: {size} bytes")
    check((a.mb << 20) <= SAVED_LIMIT or "The first" in shown, "the note says only the first bytes are kept")
    check("block 7 " in seen.get("read", ""), "read_output found the middle")
    logged = log_size()
    check(logged < 8 << 20, f"the server's own data is {logged} bytes: it did not take the output in")
    # the worker holds a Sink, not the output
    check(peak[1] < before[1] + 64, f"the worker's memory stayed flat ({before[1]:.0f} -> {peak[1]:.0f} MB private)")
    check(ctl("list")[0] == 0, "the server still answers")
    check(ctl("delete-chat", chat)[0] == 0, "the chat deleted")
    for _ in range(100):
        if not os.listdir(outputs):
            break
        time.sleep(0.1)
    check(not os.listdir(outputs), "its file went with it")
    if not failures:
        print("OK")
        verdict = 0
    else:
        print(f"{len(failures)} failed")
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    if verdict != 0:
        print(open(os.path.join(tmp, "server.log"), "rb").read()[-1500:].decode("utf-8", "replace"))
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
