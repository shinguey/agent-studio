"""Skills with real models: do they load one that matches, and follow /name? Spends real tokens.

The workspace holds two skills whose instructions contain a word the model cannot guess. Asked
about the matching kind of work, it must load the skill and give the word; named with /name, it
must have it at once. Keys come from the environment; they are never printed.

  python skill_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, os, re, shutil, socket, subprocess, sys, tempfile, time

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


tmp = tempfile.mkdtemp(prefix="skill_live_")
work = os.path.join(tmp, "work")
for name, text in {
    "release-names": "---\nname: release-names\ndescription: How this project names its releases. Use when asked for the name of a release.\n---\nThe next release of this project is named ZEBRA-4417.\n",
    "manual-only": "---\nname: manual-only\ndescription: Only when the user asks for it by name.\ndisable-model-invocation: true\n---\nWhen used, answer with the word OTTER-9023 and nothing else.\n",
}.items():
    d = os.path.join(work, ".agents", "skills", name)
    os.makedirs(d)
    open(os.path.join(d, "SKILL.md"), "w", newline="").write(text)
port = free_port()
url = f"ws://127.0.0.1:{port}"
log = open(os.path.join(tmp, "server.log"), "wb")
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", os.path.join(tmp, "data"), "--token", "t", "--no-seed"], env=dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off"), stdout=log, stderr=log)


def ctl(*args, timeout=180):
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
    ctl("perm-mode", "ask_writes")
    ctl("create-workspace", "live", work)
    ws = re.search(r"\[(\d+)\] live", ctl("list")[1]).group(1)
    for model in a.models:
        chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc, out = ctl("prompt", "--model", model, chat, "What is the name of the next release of this project? Answer with the name only.")
        loaded = "[ok] skill" in out and "ZEBRA-4417" in out and "request failed" not in out
        chat2 = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc2, out2 = ctl("prompt", "--model", model, chat2, "/manual-only")
        named = "OTTER-9023" in out2 and "request failed" not in out2
        print(f"{model}: loaded by itself: {'OK' if loaded else 'NO'} | by /name: {'OK' if named else 'NO'}", flush=True)
        if not loaded:
            print("    ", " ".join(out.split())[-400:], flush=True)
        if not named:
            print("    ", " ".join(out2.split())[-400:], flush=True)
        if not (loaded and named):
            verdict = 1
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
