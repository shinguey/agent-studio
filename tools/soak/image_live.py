"""read_file on an image, with real models: can each one see it? This one spends real tokens.

Each model reads a small PNG of a colour it is not told, once it has been told nothing but the
file's name, and must name the colour. Keys come from the environment; they are never printed.

  python image_live.py BIN_DIR MODEL [MODEL ...]

  --damaged   also read a PNG whose data is corrupt (its start and end are whole), and see whether
              the chat still works afterwards.
"""
import argparse, os, re, shutil, socket, struct, subprocess, sys, tempfile, time, zlib

ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("models", nargs="+")
ap.add_argument("--damaged", action="store_true")
a = ap.parse_args()
ext = ".exe" if os.name == "nt" else ""
server_exe = os.path.join(a.bin, "agent_server" + ext)
ctl_exe = os.path.join(a.bin, "agentctl" + ext)


def png(rgb, size=96):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    row = b"\x00" + bytes(rgb) * size
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(row * size)) + chunk(b"IEND", b"")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


tmp = tempfile.mkdtemp(prefix="image_live_")
work = os.path.join(tmp, "work")
os.makedirs(work)
open(os.path.join(work, "picture.png"), "wb").write(png((255, 0, 0)))
bad = bytearray(png((0, 0, 255)))
# the deflate stream of IDAT, overwritten: its start and end stay whole
for i in range(45, len(bad) - 16):
    bad[i] = 0x5A
open(os.path.join(work, "broken.png"), "wb").write(bytes(bad))

port = free_port()
url = f"ws://127.0.0.1:{port}"
log = open(os.path.join(tmp, "server.log"), "wb")
server = subprocess.Popen([server_exe, "--listen", f"127.0.0.1:{port}", "--data", os.path.join(tmp, "data"), "--token", "t", "--no-seed"], env=dict(os.environ, AGENT_TOKEN="t", AGENT_BROWSER="off"), stdout=log, stderr=log)


def ctl(*args, timeout=180):
    p = subprocess.run([ctl_exe, "--server", url, "--token", "t", *args], capture_output=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")


def clean(text, n=300):
    return " ".join(text.split())[-n:]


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
        chat = re.search(r"chat (\d+)", ctl("new-chat", ws)[1]).group(1)
        rc, out = ctl("prompt", "--model", model, chat, "Use read_file on picture.png, then answer with one word: the main colour of the image. If you could not see an image, answer NOTSEEN.")
        # (the end: a model that delegates repeats the question, NOTSEEN and all)
        ok = rc == 0 and "request failed" not in out and "red" in out.lower()[-80:]
        print(f"{model}: {'SEES IT' if ok else 'no'} | rc {rc} | {clean(out)}", flush=True)
        if not ok:
            verdict = 1
        if a.damaged:
            rc, out = ctl("prompt", "--model", model, chat, "Use read_file on broken.png, then say what you got, in a few words.")
            print(f"  damaged: rc {rc} | {clean(out)}", flush=True)
            rc, out = ctl("prompt", "--model", model, chat, "Answer with the single word: OK")
            alive = rc == 0 and "request failed" not in out and "ok" in out.lower()[-60:]
            print(f"  the chat afterwards: {'still works' if alive else 'BROKEN'} | rc {rc} | {clean(out)}", flush=True)
finally:
    server.kill()
    server.wait()
    time.sleep(1)
    log.close()
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(verdict)
