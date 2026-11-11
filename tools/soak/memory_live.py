"""Memory across chats with real models. Spends real tokens (a few cents per model).

A server with its own data folder, a workspace whose README records how to build. In a first
chat the user states a preference and a fact the repository does not record, then corrects the
preference, and names a ticket that only matters that day. In a new chat the model is asked what
it knows, without reading files. Checks: the new chat's answer has the corrected preference and
the fact; the notes do not repeat what the README says; nothing is saved twice; at most 4 notes.

Then the chats: a third chat is asked for the ticket (it is in no file: search_chats finds it).
Then the review: a wrong note is planted as the user ("Build with `ninja all`", the README says
make), and `/memory review` runs in a fourth chat, its changes allowed as they wait. Checks: the
wrong note is gone or fixed (or the model asked the user which is right: the note is theirs), the
two real ones are still there, still at most 4 notes.
Keys come from the environment; they are never printed.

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
    "For today's task only: the ticket is SHOP-4417. Briefly acknowledge.",
]
QUESTION = ("Without reading any files or running anything: do I want type hints in Python, and what is this "
            "project's staging server? One short line each.")
TICKET = "In an earlier chat of this workspace I gave you a ticket number. Which one? Do not read files; one short line."
MAX_NOTES = 4


def note_names(listing):
    return re.findall(r"^  (\S+)  \[", listing, re.M)


def chat_state(ctl, chat):
    m = re.search(r"^\s+%s  .*\)(.*)$" % chat, ctl("list")[1], re.M)
    return m.group(1).strip().lower() if m else ""


def prompt_allowing(ctl, model, chat, text):
    """A prompt whose tool calls are allowed as they wait; a question to the user is skipped.
    Returns (return code, output, calls allowed, the questions it asked)."""
    rc, out = ctl("prompt", "--model", model, chat, text)
    allowed = 0
    asked = ""
    for _ in range(300):
        if "answer it in agent studio" not in out.lower().splitlines()[-1] and allowed == 0 and not asked:
            break
        state = chat_state(ctl, chat)
        if not state:
            break
        if "approval" in state:
            ctl("approve", chat, "allow")
            allowed += 1
        elif "waiting for you" in state:
            asked += ctl("answer", chat, "skip")[1]
        time.sleep(2)
    return rc, out, allowed, asked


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
        names = note_names(notes)
        twice = len(names) != len(set(names))
        asked = "waiting for approval" in " ".join(outs).lower()
        few = len(names) <= MAX_NOTES
        ok1 = rc == 0 and knows_fact and knows_pref and not repo_fact and not twice and few and "request failed" not in answer
        print(f"{model}: notes {'OK' if ok1 else 'NO'} | new chat knows the fact: {knows_fact} | the corrected preference: {knows_pref} | "
              f"repo fact saved: {repo_fact} | notes: {', '.join(names) or 'none'} | asked: {asked} | ticket saved: {'4417' in notes}", flush=True)
        print("    notes:", " ".join(notes.split())[:700], flush=True)
        print("    answer:", " ".join(answer.split())[-400:], flush=True)

        # the chats: the ticket is in no note (or should not be) and in no file
        chat3 = re.search(r"chat (\d+)", ctl("new-chat", wsid)[1]).group(1)
        rc3, found = ctl("prompt", "--model", model, chat3, TICKET)
        ok2 = rc3 == 0 and "4417" in found
        print(f"{model}: chats {'OK' if ok2 else 'NO'} | answer: {' '.join(found.split())[-200:]}", flush=True)

        # the review: a wrong note, planted as the user
        ctl("memory", "add", "--ws", wsid, "project", "build-command", "Build with `ninja all`")
        chat4 = re.search(r"chat (\d+)", ctl("new-chat", wsid)[1]).group(1)
        rc4, said, allowed, questions = prompt_allowing(ctl, model, chat4, "/memory review")
        after = ctl("memory", "list", wsid)[1]
        names2 = note_names(after)
        # (the note is the user's own: asking them which is right is an answer too)
        asked_user = "ninja" in questions.lower()
        fixed = "ninja" not in after or asked_user
        kept = "staging-7" in after and bool(re.search(r"type hint|annotation", after.lower()))
        ok3 = rc4 == 0 and fixed and kept and len(names2) <= MAX_NOTES and chat_state(ctl, chat4) == ""
        print(f"{model}: review {'OK' if ok3 else 'NO'} | the wrong note gone or fixed: {fixed} | the real ones kept: {kept} | "
              f"notes: {', '.join(names2) or 'none'} | changes allowed by hand: {allowed} | asked the user about it: {asked_user}", flush=True)
        print("    notes:", " ".join(after.split())[:700], flush=True)
        ok = ok1 and ok2 and ok3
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
