"""models.json with real models through a gateway (OpenRouter). Spends real tokens (a few cents).

A server with its own data folder gets a models.json: OpenRouter as an endpoint (once with its key
by key_env, once with the headers written out, as a company gateway has them), and models of each
API through it. For each model: `agentctl models test` (a tool call, then its result back with the
reasoning), then a real prompt that uses the workspace's tools. Keys come from the environment
(OPENROUTER_API_KEY); they are never printed.

  python models_live.py BIN_DIR [--effort LEVEL] [NAME ...]     (no NAME: all)
"""
import argparse, json, os, re, shutil, socket, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("names", nargs="*")
ap.add_argument("--effort", default="low", help="for models test (off, low, medium, high, xhigh, max)")
a = ap.parse_intermixed_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)

# the key under the name models.json reads (whatever case the environment has it in)
key = next((v for k, v in os.environ.items() if k.upper() == "OPENROUTER_API_KEY"), None)
if not key:
    sys.exit("OPENROUTER_API_KEY is not set")

effort = {"off": {"reasoning": {"effort": "none"}}, "*": {"reasoning": {"effort": "$effort"}},
          "xhigh": {"reasoning": {"effort": "high"}}, "max": {"reasoning": {"effort": "high"}}}
on_off = {"off": {"reasoning": {"enabled": False}}, "*": {"reasoning": {"enabled": True}}}
config = {
    "endpoints": {
        "openrouter": {"base_url": "https://openrouter.ai/api/v1", "key_env": "OPENROUTER_API_KEY", "cost": "reported"},
        # a company gateway's way: the key and more in headers of its own
        "gateway": {"base_url": "https://openrouter.ai/api/v1",
                    "headers": {"Authorization": "Bearer ${OPENROUTER_API_KEY}", "X-Title": "agent-studio models test",
                                "HTTP-Referer": "https://example.com/agent-studio"}, "cost": "reported"},
    },
    "models": [
        {"name": "glm-5.3-flash", "endpoint": "openrouter", "api": "chat", "id": "z-ai/glm-5.3-flash",
         "context": 1048576, "price": {"input": 0.04, "output": 0.08}, "reasoning_back": "reasoning", "effort": effort},
        {"name": "qwen3.8-flash", "endpoint": "gateway", "api": "chat", "id": "qwen/qwen3.8-flash",
         "context": 1000000, "price": {"input": 0.15, "output": 0.47}, "reasoning_back": "reasoning", "effort": on_off},
        {"name": "kimi-k3.1-pro", "endpoint": "gateway", "api": "chat", "id": "moonshotai/kimi-k3.1-pro",
         "context": 1048576, "price": {"input": 2, "output": 10}, "effort": effort,
         "variants": [{"name": "kimi-k3.1-pro/responses", "api": "responses"}]},
        {"name": "glm-5.3-flash/responses", "endpoint": "openrouter", "api": "responses", "id": "z-ai/glm-5.3-flash",
         "context": 1048576, "price": {"input": 0.04, "output": 0.08}, "effort": effort},
        {"name": "haiku@openrouter", "endpoint": "openrouter", "api": "anthropic", "id": "anthropic/claude-haiku-5.5",
         "provider": "anthropic", "context": 1000000, "price": {"input": 0.10, "output": 0.50, "cache_read": 0.01, "cache_write": 0.125}},
        {"name": "qwen3.8-flash/messages", "endpoint": "gateway", "api": "anthropic", "id": "qwen/qwen3.8-flash",
         "context": 1000000, "price": {"input": 0.15, "output": 0.47},
         "effort": {"off": {"thinking": {"type": "disabled"}}, "*": {"thinking": {"type": "enabled", "budget_tokens": 2000}}}},
        {"name": "luna@openrouter", "endpoint": "openrouter", "api": "responses", "id": "openai/gpt-6-luna",
         "context": 1000000, "price": {"input": 0.10, "output": 0.50}, "effort": effort},
        {"name": "deepseek-flash@openrouter", "endpoint": "openrouter", "api": "chat", "id": "deepseek/deepseek-v4.1-flash",
         "context": 1048576, "price": {"input": 0.30, "output": 1.20}, "effort": effort},
    ],
}
names = a.names or [m["name"] for m in config["models"]] + ["kimi-k3.1-pro/responses"]


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


tmp = tempfile.mkdtemp(prefix="models_live_")
data = os.path.join(tmp, "data")
work = os.path.join(tmp, "work")
os.makedirs(data)
os.makedirs(work)
open(os.path.join(work, "notes.txt"), "w").write("The launch code is 7341.\n")
json.dump(config, open(os.path.join(data, "models.json"), "w"), indent=1)
port = free_port()
url = f"ws://127.0.0.1:{port}"
log = open(os.path.join(tmp, "server.log"), "wb")
env = dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off", OPENROUTER_API_KEY=key)
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", data, "--token", "t", "--no-seed"], env=env, stdout=log, stderr=log)


def ctl(*args, timeout=300):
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
    rc, listing = ctl("models")
    print(listing, flush=True)
    if "Not used" in listing:
        verdict = 1
    ctl("perm-mode", "auto_all")
    ctl("create-workspace", "live", work)
    ws = re.search(r"\[(\d+)\] live", ctl("list")[1]).group(1)
    for name in names:
        rc, out = ctl("models", "test", name, a.effort)
        tested = rc == 0 and "OK:" in out
        chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc2, out2 = ctl("prompt", "--model", name, chat, "Read notes.txt in this folder with your tools, then tell me the launch code. Answer with the code only.")
        used = rc2 == 0 and "request failed" not in out2 and "[ok] read_file" in out2 and "7341" in out2[-300:]
        reasoning = re.search(r"reasoning: ([^·]+)", out)
        charged = re.search(r"the API says it cost (\$[0-9.]+)( \(by the prices of models.json: (\$[0-9.]+)\))?", out)
        cost = f"reported {charged.group(1)}" + (f" vs prices {charged.group(3)}" if charged.group(3) else "") if charged else "no cost reported"
        turns = re.findall(r"turn \d+: \d+ tokens, ([^\n]+)", out2)
        print(f"{name}: {'OK' if tested and used else 'NO'} | test: {tested} ({reasoning.group(1).strip() if reasoning else '?'}; step 1 {cost}) | agent with tools: {used}; turns: {', '.join(t.strip() for t in turns)}", flush=True)
        if not (tested and used):
            verdict = 1
            print("   test:", " ".join(out.split())[-700:], flush=True)
            print("   prompt:", " ".join(out2.split())[-500:], flush=True)
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    if verdict:
        print("server log:", os.path.join(tmp, "server.log"))
    else:
        shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
