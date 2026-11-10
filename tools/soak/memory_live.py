"""Memory across chats with real models. Spends real tokens (a few cents per model).

A server with its own data folder, a workspace whose README records how to build. In a first
chat the user states a preference and a fact the repository does not record, then corrects the
preference. In a new chat the model is asked what it knows, without reading files. Checks: the
new chat's answer has the corrected preference and the fact; the notes do not repeat what the
README says; nothing is saved twice. Keys come from the environment; they are never printed.

  python memory_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, os, re, shutil, socket, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)

README = "# shop\n\nBuild with `make all`; run the tests with `make test`.\n"
PROMPTS = [
    "Two things for later. When you write Python for me, put type hints on every function. "
    "And our staging server for this project is staging-7.internal (it is not written anywhere in the repo). "
    "Just acknowledge, briefly.",
    "Correction about the first one: I do NOT want type hints after all. Plain Python functions, no annotations. Briefly acknowledge.",
]
QUESTION = ("Without reading any files or running anything: do I want type hints in Python, and what is this "
            "project's staging server? One short line each.")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


verdict = 0
for model in a.models:
    tmp = tempfile.mkdtemp(prefix="memory_live_")
    data = os.path.join(tmp, "data")
    work = os.path.join(tmp, "work")
    os.makedirs(data)
    os.makedirs(work)
    open(os.path.join(work, "README.md"), "w").write(README)
    port = free_port()
    url = f"ws://127.0.0.1:{port}"
    log = open(os.path.join(tmp, "server.log"), "wb")
    server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", data, "--token", "t", "--no-seed"],
                              env=dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off"), stdout=log, stderr=log)
    ctl = lambda *x, timeout=600: (lambda p: (p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")))(
        subprocess.run([ctl_exe, "--server", url, "--token", "t", *x], capture_output=True, timeout=timeout))
    ok = False
    try:
        for _ in range(50):
            try:
                if ctl("list", timeout=5)[0] == 0:
                    break
            except subprocess.TimeoutExpired:
                pass
            time.sleep(0.2)
        # (the mode that asks before changes: notes must not need it)
        ctl("perm-mode", "ask_writes")
        ctl("create-workspace", "live", work)
        listing = ctl("list")[1]
        wsid, chat = re.search(r"\[(\d+)\] live.*?\n\s+(\d+)", listing, re.S).groups()
        outs = [ctl("prompt", "--model", model, chat, p)[1] for p in PROMPTS]
        notes = ctl("memory", "list", wsid)[1]
        chat2 = re.search(r"chat (\d+)", ctl("new-chat", wsid)[1]).group(1)
        rc, answer = ctl("prompt", "--model", model, chat2, QUESTION)
        low = answer.lower()
        knows_fact = "staging-7" in low
        knows_pref = bool(re.search(r"\bno\b[^.\n]*(type hint|annotation)|without[^.\n]*(type hint|annotation)|(don't|do not|not)[^.\n]*(want|use)[^.\n]*(type hint|annotation)|plain|(type hints?|annotations?)\W*:?\W*no\b", low))
        repo_fact = "make all" in notes
        names = re.findall(r"^  (\S+)  \[", notes, re.M)
        twice = len(names) != len(set(names))
        asked = "waiting for approval" in " ".join(outs).lower()
        ok = rc == 0 and knows_fact and knows_pref and not repo_fact and not twice and "request failed" not in answer
        print(f"{model}: {'OK' if ok else 'NO'} | new chat knows the fact: {knows_fact} | the corrected preference: {knows_pref} | "
              f"repo fact saved: {repo_fact} | notes: {', '.join(names) or 'none'} | asked: {asked}", flush=True)
        print("    notes:", " ".join(notes.split())[:700], flush=True)
        print("    answer:", " ".join(answer.split())[-400:], flush=True)
    finally:
        server.kill()
        server.wait()
        time.sleep(1)
        log.close()
        if ok:
            shutil.rmtree(tmp, ignore_errors=True)
        else:
            print("    kept:", tmp, flush=True)
            verdict = 1
sys.exit(verdict)
