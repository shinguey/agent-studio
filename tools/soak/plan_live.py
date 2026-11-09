"""Plan mode and todo_write with real models: do they follow it? Spends real tokens.

Each model is asked, in plan mode, for a small change to a file. The file must not change while
it plans, it must present its plan with exit_plan_mode, and once that is approved the change must
happen. Then it is asked to keep a task list. Keys come from the environment; never printed.

  python plan_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, os, re, shutil, socket, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)
START = "greeting = hello\nname = world\n"
WANT = "greeting = hi\n"


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


tmp = tempfile.mkdtemp(prefix="plan_live_")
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


def contents():
    return open(target, newline="").read()


verdict = 0
try:
    for _ in range(50):
        try:
            if ctl("list", timeout=5)[0] == 0:
                break
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.2)
    # the mode that asks for nothing: plan mode must hold by itself
    ctl("perm-mode", "auto_all")
    ctl("create-workspace", "live", work)
    ws = re.search(r"\[(\d+)\] live", ctl("list")[1]).group(1)
    for model in a.models:
        open(target, "w", newline="").write(START)
        chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc, out = ctl("prompt", "--model", model, chat, "/plan In config.txt, change the value of greeting to hi. Read the file first.")
        unchanged = contents() == START
        presented = rc == 0 and "request failed" not in out
        # it waits for the plan (or a command it wants to run: looking is allowed)
        approved = False
        for _ in range(40):
            rc2, said = ctl("approve", chat)
            if rc2 == 0 and "no tool call waits" not in said:
                approved = True
            if WANT in contents():
                break
            time.sleep(3)
        changed = WANT in contents()
        ok = presented and unchanged and approved and changed
        print(f"{model}: {'OK' if ok else 'NO'} | unchanged while planning: {unchanged} | approved: {approved} | changed after: {changed}", flush=True)
        if not ok:
            print("   ", " ".join(out.split())[-500:], flush=True)
            verdict = 1
        # wait for it to end, then the list
        time.sleep(4)
        chat2 = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc3, out3 = ctl("prompt", "--model", model, chat2, "Use todo_write to make a list of three short tasks for making tea: mark the first in_progress, the others pending. Then answer: done.")
        listed = rc3 == 0 and "[ok] todo_write" in out3 and "request failed" not in out3
        print(f"    todo_write: {'OK' if listed else 'NO'}", flush=True)
        if not listed:
            print("   ", " ".join(out3.split())[-400:], flush=True)
            verdict = 1
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
