"""edit_file and write_file with real models: are their schemas accepted, and do they use them?
Spends real tokens.

Each model gets a small file and is asked for several changes to it, in one call, plus a change
to every place a word appears. The file must end up right. A wrong schema shows here at once, as
every request of that provider fails. Keys come from the environment; they are never printed.

  python edit_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, os, re, shutil, socket, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)

START = "alpha = 1\nbeta = 2\ngamma = 3\nname = old\nother = old\n"
WANT = "alpha = 10\nbeta = 2\ngamma = 30\nname = new\nother = new\n"
PROMPT = ("Read config.txt. Then change the value of alpha to 10 and of gamma to 30, in one edit_file call using "
          "its edits parameter. Then, in a second call using replace_all, change every 'old' to 'new'. "
          "Then answer: done.")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


tmp = tempfile.mkdtemp(prefix="edit_live_")
work = os.path.join(tmp, "work")
os.makedirs(work)
target = os.path.join(work, "config.txt")
port = free_port()
url = f"ws://127.0.0.1:{port}"
log = open(os.path.join(tmp, "server.log"), "wb")
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", os.path.join(tmp, "data"), "--token", "t", "--no-seed"], env=dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off"), stdout=log, stderr=log)


def ctl(*args, timeout=240):
    p = subprocess.run([ctl_exe, "--server", url, "--token", "t", *args], capture_output=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")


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
    ws = re.search(r"\[(\d+)\] live", ctl("list")[1]).group(1)
    for model in a.models:
        open(target, "w", newline="").write(START)
        chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc, out = ctl("prompt", "--model", model, chat, PROMPT)
        got = open(target, newline="").read()
        ok = rc == 0 and "request failed" not in out and got == WANT
        results = " | ".join(re.findall(r"\d+ edits? applied[^\n]*", out))
        # all of the file, then a new one
        rc2, out2 = ctl("prompt", "--model", model, chat, "Use write_file to replace all of config.txt with the single line: all new. Then use write_file to create sub/made.txt with the single line: made. Then answer: done.")
        whole = open(target, newline="").read().strip()
        made = os.path.join(work, "sub", "made.txt")
        fresh = open(made, newline="").read().strip() if os.path.exists(made) else ""
        wrote = rc2 == 0 and "request failed" not in out2 and whole == "all new" and fresh == "made"
        results += " | write_file " + ("ok" if wrote else f"NO ({whole!r}, {fresh!r})")
        if os.path.exists(made):
            os.remove(made)
        ok = ok and wrote
        print(f"{model}: {'OK' if ok else 'NO'} | {results}", flush=True)
        if not ok:
            print("   ", " ".join((out + out2).split())[-500:], flush=True)
            print("    file:", repr(got), flush=True)
            verdict = 1
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
