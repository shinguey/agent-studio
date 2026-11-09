"""MCP tools when needed, with real models and mcp_echo. Spends real tokens.

With the server's tools hidden, each model must find a tool with tool_search and call it, by the
name it found, and the API must accept the tool declared afterwards. The same question is asked
with the tools always loaded, to show what the first request costs each way. Keys come from the
environment; they are never printed.

  python mcp_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, os, re, shutil, socket, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)
echo_exe = os.path.join(a.bin, "mcp_echo" + ext)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


tmp = tempfile.mkdtemp(prefix="mcp_live_")
work = os.path.join(tmp, "work")
os.makedirs(work)
port = free_port()
url = f"ws://127.0.0.1:{port}"
log = open(os.path.join(tmp, "server.log"), "wb")
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", os.path.join(tmp, "data"), "--token", "t", "--no-seed"], env=dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off"), stdout=log, stderr=log)


def ctl(*args, timeout=180):
    p = subprocess.run([ctl_exe, "--server", url, "--token", "t", *args], capture_output=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")


QUESTION = "Use the echo server's tool that adds two numbers to compute 17 + 25. Answer with the result only."
verdict = 0
try:
    for _ in range(50):
        try:
            if ctl("list", timeout=5)[0] == 0:
                break
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.2)
    ctl("perm-mode", "auto_all")
    ctl("create-workspace", "live", work)
    listing = ctl("list")[1]
    ws = re.search(r"\[(\d+)\] live", listing).group(1)
    ctl("mcp-add", "echo", echo_exe)
    index = re.search(r"(\d+)\. echo ", ctl("list")[1]).group(1)
    # the server starts with the worker: its tools are known after a moment
    for _ in range(40):
        if "ready" in ctl("list")[1] or " 11 tools" in ctl("list")[1]:
            break
        chat0 = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        ctl("prompt", chat0, "/tool echo__echo {\"text\": \"up\"}")
        time.sleep(0.5)
    first_turn = lambda out: (re.search(r"turn 1: (\d+) tokens", out) or [0, "?"])[1]
    for model in a.models:
        ctl("mcp-exposure", index, "on_demand")
        chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc, out = ctl("prompt", "--model", model, chat, QUESTION)
        ok = rc == 0 and "request failed" not in out and "[ok] tool_search" in out and "[ok] echo__add" in out and "42" in out[-200:]
        ctl("mcp-exposure", index, "always")
        chat2 = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc2, out2 = ctl("prompt", "--model", model, chat2, QUESTION)
        direct = rc2 == 0 and "request failed" not in out2 and "[ok] echo__add" in out2 and "tool_search" not in out2
        print(f"{model}: {'OK' if ok and direct else 'NO'} | hidden: searched and called: {ok}, first request {first_turn(out)} tokens | always loaded: {direct}, first request {first_turn(out2)} tokens", flush=True)
        if not (ok and direct):
            print("   ", " ".join((out + " || " + out2).split())[-600:], flush=True)
            verdict = 1
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
