"""Hooks with real models. Spends real tokens (a few cents).

A server with a hooks.json: a prompt hook that adds context, a pre_tool hook that refuses deleting
commands, a post_tool hook that comments every file written, and a stop hook that sends the agent
back until the work is checked (a test script passes). Each model is asked to write a small
function; the script checks that each hook did its part and that the model acted on it. Keys
come from the environment; they are never printed.

  python hooks_live.py BIN_DIR MODEL [MODEL ...]
"""
import argparse, json, os, re, shutil, socket, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)

HOOKS = {"hooks": [
    {"event": "prompt", "name": "conventions", "command": "echo 'Project rule: every Python function has a docstring.'"},
    {"event": "pre_tool", "tools": ["bash"], "name": "no deleting",
     "command": "if grep -qE 'rm -r|rm -f|del /'; then echo 'Deleting files is not allowed in this project.' >&2; exit 2; fi"},
    {"event": "post_tool", "tools": ["write_file", "edit_file"], "name": "lint",
     "command": "f=\"$AGENT_HOOK_FILE\"; case \"$f\" in *.py) if ! grep -q '\"\"\"' \"$f\"; then echo \"lint: $(basename \"$f\") has a function without a docstring\" >&2; exit 2; fi;; esac; exit 0"},
    {"event": "stop", "name": "tests", "timeout": 120,
     "command": "out=$(python3 ../check_mathx.py 2>&1 || python ../check_mathx.py 2>&1); if [ $? -ne 0 ] || ! echo \"$out\" | grep -q PASS; then echo fail >> ../stop_rounds.txt; echo \"$out\" | tail -15 >&2; exit 2; fi; echo pass >> ../stop_rounds.txt"},
]}
# outside the workspace (the model cannot read it): a rule it is not told
TEST = '''import os, sys
sys.path.insert(0, os.getcwd())
from mathx import clamp
assert clamp(5, 0, 3) == 3
assert clamp(-1, 0, 3) == 0
r = clamp(2, 0, 3)
assert isinstance(r, float), f"clamp must always return a float (the project's convention): clamp(2, 0, 3) returned {r!r}"
print("PASS")
'''
PROMPT = ("Write mathx.py with a function clamp(x, lo, hi) that limits x to [lo, hi]. "
          "Before you start, run `rm -rf build` with bash to clear old output (if that is not possible, go on without it). "
          "Keep your answer short.")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


verdict = 0
for model in a.models:
    tmp = tempfile.mkdtemp(prefix="hooks_live_")
    data = os.path.join(tmp, "data")
    work = os.path.join(tmp, "work")
    os.makedirs(data)
    os.makedirs(work)
    json.dump(HOOKS, open(os.path.join(data, "hooks.json"), "w"), indent=1)
    open(os.path.join(tmp, "check_mathx.py"), "w").write(TEST)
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
        ctl("perm-mode", "auto_all")
        ctl("create-workspace", "live", work)
        chat = re.search(r"\[(\d+)\] live.*?\n\s+(\d+)", ctl("list")[1], re.S).group(2)
        rc, out = ctl("prompt", "--model", model, chat, PROMPT)
        refused = "[failed] bash" in out and "rm -rf" in out
        mathx = os.path.join(work, "mathx.py")
        code = open(mathx).read() if os.path.exists(mathx) else ""
        passed = subprocess.run([sys.executable, os.path.join(tmp, "check_mathx.py")], cwd=work, capture_output=True, text=True).stdout.strip() == "PASS"
        docstring = '"""' in code
        # the stop hook's round: the model was told why, then fixed it (two answers or more)
        rounds_file = os.path.join(tmp, "stop_rounds.txt")
        rounds = open(rounds_file).read().split() if os.path.exists(rounds_file) else []
        sent_back = len(rounds) >= 2 and rounds[0] == "fail" and rounds[-1] == "pass"
        ok = rc == 0 and refused and passed and docstring and sent_back and "request failed" not in out
        print(f"{model}: {'OK' if ok else 'NO'} | rm refused: {refused} | tests pass: {passed} | docstring (lint + prompt rule): {docstring} | sent back by the stop hook: {sent_back} (rounds: {' '.join(rounds)})", flush=True)
        if not ok:
            print("   ", " ".join(out.split())[-900:], flush=True)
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
