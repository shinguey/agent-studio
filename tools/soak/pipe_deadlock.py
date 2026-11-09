"""The hub and a worker each write to the other at once, with both pipes full.

Regression test of a deadlock found by the soak: the hub wrote to the worker's stdin holding
its lock, the worker wrote to its stdout holding its own, and neither read until it got the
lock. Big prompts fill one pipe and big replies the other. Before the fix the server stops
answering within this run; after it, `list` answers to the end. No real API is used.

  python pipe_deadlock.py BIN_DIR [--seconds 120] [--chats 6]

Exit 0: the server still answered at the end. Exit 1: it stopped answering.
"""
import argparse, http.server, json, os, re, shutil, socket, socketserver, subprocess, sys, tempfile, threading, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("--seconds", type=int, default=120)
ap.add_argument("--chats", type=int, default=6)
ap.add_argument("--reply-kb", type=int, default=1500)
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def reply():
    word = "x" * 4000 + " "
    ev = [("message_start", {"type": "message_start", "message": {"model": "claude", "usage": {"input_tokens": 1, "output_tokens": 1}}}),
          ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})]
    ev += [("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": word}})] * (a.reply_kb // 4)
    ev += [("content_block_stop", {"type": "content_block_stop", "index": 0}),
           ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 1}}),
           ("message_stop", {"type": "message_stop"})]
    return "".join(f"event: {e}\ndata: {json.dumps(d)}\n\n" for e, d in ev).encode()


REPLY = reply()


class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *x):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", "0")))
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(REPLY)))
        self.send_header("connection", "close")
        self.end_headers()
        try:
            self.wfile.write(REPLY)
        except OSError:
            pass
        self.close_connection = True


class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


fake = Srv(("127.0.0.1", 0), Fake)
threading.Thread(target=fake.serve_forever, daemon=True).start()
fake_url = f"http://127.0.0.1:{fake.server_address[1]}"

tmp = tempfile.mkdtemp(prefix="pipe_deadlock_")
port = free_port()
url = f"ws://127.0.0.1:{port}"
env = dict(os.environ, ANTHROPIC_API_KEY="fake-key", ANTHROPIC_BASE_URL=fake_url, AGENT_TOKEN="t", AGENT_BROWSER="off")
log = open(os.path.join(tmp, "server.log"), "wb")
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", os.path.join(tmp, "data"), "--token", "t", "--no-seed"], env=env, stdout=log, stderr=log)
stop = threading.Event()
done = [0]


def ctl(*args, timeout=20):
    p = subprocess.run([ctl_exe, "--server", url, "--token", "t", *args], env=env, capture_output=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")


def prompts(chat):
    text = "p" * 28000  # (a Windows command line holds about 32 KB)
    while not stop.is_set():
        try:
            p = subprocess.run([ctl_exe, "--server", url, "--token", "t", "prompt", str(chat), text], env=env, capture_output=True, timeout=60)
            # (one that failed is not one that finished: a client cut off fails at once)
            if p.returncode == 0:
                done[0] += 1
        except subprocess.TimeoutExpired:
            pass


verdict = 1
try:
    for _ in range(50):
        try:
            if ctl("list", timeout=5)[0] == 0:
                break
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.2)
    rc, out = ctl("create-workspace", "pipes", tmp)
    assert rc == 0, out
    ws = re.search(r"\[(\d+)\] pipes", ctl("list")[1])
    assert ws, out
    chats = []
    for _ in range(a.chats):
        rc, out = ctl("new-chat", ws.group(1))
        m = re.search(r"chat (\d+)", out)
        assert m, out
        chats.append(m.group(1))
    for c in chats:
        threading.Thread(target=prompts, args=(c,), daemon=True).start()
    end = time.time() + a.seconds
    while time.time() < end:
        time.sleep(5)
        t0 = time.time()
        try:
            rc, _ = ctl("list", timeout=30)
        except subprocess.TimeoutExpired:
            print(f"FROZEN at {a.seconds - (end - time.time()):.0f} s: list took over 30 s; {done[0]} prompts finished")
            break
        print(f"  {a.seconds - (end - time.time()):4.0f} s: list {time.time() - t0:.1f} s, {done[0]} prompts finished", flush=True)
    else:
        if done[0] == 0:
            print("NOT A TEST: no prompt finished")
            verdict = 2
        else:
            print(f"OK: answered for {a.seconds} s, {done[0]} prompts finished")
            verdict = 0
finally:
    stop.set()
    server.kill()
    server.wait()
    # (its worker ends when its stdin closes)
    time.sleep(1)
    log.close()
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
