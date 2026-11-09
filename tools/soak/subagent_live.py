"""Follow-ups to subagents with real models. Spends real tokens.

A file holds a word only a subagent reads. Asked more with message_agent, the subagent must give
it from memory; the parent is told not to read the file itself, and the file is deleted between
the two so that nobody can read it again. Then a subagent runs on its own, and the parent must
report what it found, from the automatic message. Keys come from the environment; never printed.

  python subagent_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, os, re, shutil, socket, subprocess, sys, tempfile, threading, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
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


tmp = tempfile.mkdtemp(prefix="subagent_live_")
work = os.path.join(tmp, "work")
os.makedirs(work)
port = free_port()
url = f"ws://127.0.0.1:{port}"
log = open(os.path.join(tmp, "server.log"), "wb")
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", os.path.join(tmp, "data"), "--token", "t", "--no-seed"], env=dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off"), stdout=log, stderr=log)


def automatic_with(word):
    """An automatic message that holds `word`, in the data folder's log."""
    for root, _, files in os.walk(os.path.join(tmp, "data")):
        for name in files:
            try:
                data = open(os.path.join(root, name), "rb").read().decode("utf-8", "replace")
            except OSError:
                continue
            for line in data.splitlines():
                if word in line and "(automatic)" in line:
                    return True
    return False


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
        # a follow-up: from the subagent's memory
        secret = os.path.join(work, "secret.txt")
        open(secret, "w").write("The word is KESTREL-7731.\n")
        chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc, out = ctl("prompt", "--model", model, chat, "Use delegate_task to have a subagent read secret.txt, and for now answer only with the word: seen. Tell it you will ask it about the file afterwards. Do not read the file yourself. Then answer: ready.")
        started = rc == 0 and "[ok] delegate_task" in out and "request failed" not in out
        os.remove(secret)
        rc, out2 = ctl("prompt", "--model", model, chat, "Now use message_agent to ask that same subagent which word the file held, and answer with that word. The file is gone, so only that subagent can know.")
        asked = "[ok] message_agent" in out2
        remembered = asked and "KESTREL-7731" in out2 and "request failed" not in out2
        # on its own: the parent ends its turn, and hears
        open(os.path.join(work, "other.txt"), "w").write("The other word is HERON-5512.\n")
        chat2 = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc, out3 = ctl("prompt", "--model", model, chat2, "Use delegate_task with background true to have a subagent read other.txt and answer with the word in it. Do not read the file yourself. Then end your turn with: started. When its answer comes, tell me the word.")
        backgrounded = "started: it runs on its own" in out3 and "request failed" not in out3
        # the parent hears by itself: an automatic message, in the server's log, with the word
        heard = False
        for _ in range(40):
            time.sleep(2)
            if automatic_with("HERON-5512"):
                heard = True
                break
        ok = started and remembered and backgrounded and heard
        print(f"{model}: {'OK' if ok else 'NO'} | delegated: {started} | follow-up used: {asked}, remembered: {remembered} | background: {backgrounded}, heard: {heard}", flush=True)
        if not ok:
            print("   ", " ".join((out + " || " + out2 + " || " + out3).split())[-700:], flush=True)
            verdict = 1
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
