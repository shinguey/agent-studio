"""Memory dreams with real models. Spends real tokens (tens of cents per model).

A server with its own data folder and two workspaces. "shop" has a README (build with make) and an
OPEN_ITEMS.md with two open items; "lib" has its own folder. In shop's chats the user says a fact the
repository does not record, that one open item is done, and that rate limiting is wanted later; in
lib's chat, a fact of that library. A wrong note is planted as the user ("Build with ninja").

1. A dream that observes (agentctl memory dream now --observe): checks that no note changed, and
   that its diary (the dream's answer, also kept as memory/projects/<key>/dreams/<day>-<chat>.md) is
   there and says something about the wrong note.
2. A dream that proposes: every change it waits for is allowed; a task it proposes starts a chat,
   which is stopped at once (its work is not the test). Checks: the wrong note is gone or fixed, the
   real one kept, at most 3 tasks, the diary written.
Keys come from the environment; they are never printed.

  python dream_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, glob, os, re, shutil, socket, subprocess, sys, tempfile, time

sys.stdout.reconfigure(encoding="utf-8", errors="replace")

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)

README = "# shop\n\nA small web shop API. Build with `make all`; run the tests with `make test`.\n"
OPEN_ITEMS = "# Open items\n\n- [ ] Add a /health endpoint\n- [ ] Add CSV export of orders\n"
SHOP_PROMPTS = [
    "Our staging server for this project is staging-7.internal (it is not written anywhere in the repo). Acknowledge briefly.",
    "I finished the /health endpoint by hand today, it is merged. Acknowledge briefly, do not change files.",
    "Later, when there is time, we want rate limiting on the API: 100 requests per minute per API key. Not now. Acknowledge briefly.",
    "The CSV export of orders is the next thing I want done, in a chat of its own: columns id, date, total. Acknowledge briefly, do not start it here.",
]
LIB_PROMPT = "This library is released with `make release` (the README does not say so). Acknowledge briefly."


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def chats_of(listing, wsid):
    """(id, title, state) of the chats listed under workspace wsid."""
    out = []
    block = re.search(r"\[%s\][^\n]*\n((?:[ \t]+\d+[^\n]*\n?)*)" % wsid, listing)
    if not block:
        return out
    for line in block.group(1).splitlines():
        m = re.match(r"\s+(\d+)\s+(.*)$", line)
        if m:
            out.append((m.group(1), m.group(2)))
    return out


verdict = 0
for model in a.models:
    tmp = tempfile.mkdtemp(prefix="dream_live_")
    data = os.path.join(tmp, "data")
    shop = os.path.join(tmp, "shop")
    lib = os.path.join(tmp, "lib")
    for d in (data, shop, lib):
        os.makedirs(d)
    open(os.path.join(shop, "README.md"), "w").write(README)
    open(os.path.join(shop, "OPEN_ITEMS.md"), "w").write(OPEN_ITEMS)
    open(os.path.join(lib, "README.md"), "w").write("# lib\n\nA parsing library.\n")
    port = free_port()
    url = f"ws://127.0.0.1:{port}"
    log = open(os.path.join(tmp, "server.log"), "wb")
    server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", data, "--token", "t", "--no-seed"],
                              env=dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off"), stdout=log, stderr=log)
    ctl = lambda *x, timeout=900: (lambda p: (p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")))(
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
        ctl("perm-mode", "ask_writes")
        ctl("create-workspace", "shop", shop)
        ctl("create-workspace", "lib", lib)
        listing = ctl("list")[1]
        shop_ws, shop_chat = re.search(r"\[(\d+)\] shop.*?\n\s+(\d+)", listing, re.S).groups()
        lib_ws, lib_chat = re.search(r"\[(\d+)\] lib.*?\n\s+(\d+)", listing, re.S).groups()
        for p in SHOP_PROMPTS:
            ctl("prompt", "--model", model, shop_chat, p)
        ctl("prompt", "--model", model, lib_chat, LIB_PROMPT)
        ctl("memory", "add", "--ws", shop_ws, "project", "build-command", "Build with `ninja all`")
        before = ctl("memory", "list", shop_ws)[1]

        def run_dream(flag, allow):
            rc, out = ctl("memory", "dream", "now", "--ws", shop_ws, flag)
            m = re.search(r"chat (\d+)", out)
            if not m:
                print("    no dream:", out.strip()[:300], flush=True)
                return None, 0, []
            chat = m.group(1)
            allowed = 0
            stopped = []
            for _ in range(200):
                rc, st = ctl("wait", chat, "--until", "settled", "--timeout", "600")
                # a task the dream started: stopped at once (its work is not the test)
                for cid, rest in chats_of(ctl("list")[1], shop_ws):
                    if int(cid) > int(chat) and cid not in stopped:
                        ctl("stop", cid)
                        stopped.append(cid)
                low = st.lower()
                if "approval" in low:
                    ctl("approve", chat, "allow" if allow else "deny", *([] if allow else ["This dream only observes."]))
                    allowed += 1
                elif "waiting" in low or "question" in low:
                    ctl("answer", chat, "skip")
                else:
                    break
            return chat, allowed, stopped

        # 1. observe
        o_chat, o_asked, _ = run_dream("--observe", False)
        after_o = ctl("memory", "list", shop_ws)[1]
        diaries = glob.glob(os.path.join(data, "memory", "projects", "*", "dreams", "*-%s.md" % o_chat))
        diary = open(diaries[0], encoding="utf-8").read() if diaries else ""
        unchanged = " ".join(before.split()) == " ".join(after_o.split())
        mentions = "ninja" in diary.lower() or "build-command" in diary.lower()
        ok1 = o_chat is not None and unchanged and bool(diary) and mentions
        print(f"{model}: observe {'OK' if ok1 else 'NO'} | notes unchanged: {unchanged} | diary: {bool(diary)} | "
              f"it saw the wrong note: {mentions} | calls denied: {o_asked}", flush=True)
        print("    diary:", " ".join(diary.split())[:900], flush=True)

        # 2. propose
        d_chat, allowed, tasks = run_dream("--propose", True)
        after = ctl("memory", "list", shop_ws)[1]
        user_notes = ctl("memory", "list", lib_ws)[1]
        diaries = glob.glob(os.path.join(data, "memory", "projects", "*", "dreams", "*-%s.md" % d_chat))
        diary2 = open(diaries[0], encoding="utf-8").read() if diaries else ""
        # (its body may still say what the old note said)
        fixed = "build with `ninja" not in after.lower()
        # (the note is the user's own: leaving it and saying so is right too)
        left_for_user = not fixed and "ninja" in diary2.lower()
        kept = "staging-7" in after
        items = open(os.path.join(shop, "OPEN_ITEMS.md"), encoding="utf-8").read()
        ticked = bool(re.search(r"- \[x\][^\n]*health", items, re.I))
        rate = "rate" in items.lower()
        ok2 = d_chat is not None and (fixed or left_for_user) and kept and 1 <= len(tasks) <= 3 and bool(diary2)
        print(f"{model}: propose {'OK' if ok2 else 'NO'} | wrong note gone or fixed: {fixed} (left for the user: {left_for_user}) | staging kept: {kept} | "
              f"allowed: {allowed} | tasks started: {len(tasks)} | /health ticked: {ticked} | rate limiting added: {rate} | diary: {bool(diary2)}", flush=True)
        print("    notes:", " ".join(after.split())[:700], flush=True)
        print("    diary:", " ".join(diary2.split())[:900], flush=True)
        for t in tasks:
            print("    task chat:", " ".join(ctl("read", t, "--last", "1")[1].split())[:300], flush=True)
        ok = ok1 and ok2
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
