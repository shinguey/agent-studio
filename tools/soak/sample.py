"""Soak test: samples an agent_server from outside, every --every seconds.

usage: sample.py --port PORT --out FILE [--data DIR] [--every 30] [--also LABEL=TEXT,LABEL=TEXT]

It finds the hub by its "--listen ...:PORT" and its workers among the hub's
children, so a restarted server is followed. On Windows it needs psutil; on
Linux it reads /proc.

Columns (MB): the hub's and the workers' resident and private memory, handles
(fds on Linux), threads, what runs under the workers by name, the size of the
data folder, and of the --also programs (the app, fts).
"""
import argparse, os, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("--port", required=True)
ap.add_argument("--out", required=True)
ap.add_argument("--data", default="")
ap.add_argument("--every", type=int, default=30)
ap.add_argument("--also", default="")
ap.add_argument("--stop-file", default="")
a = ap.parse_args()
# label=text: the programs whose command line has the text
also = [x.split("=", 1) for x in a.also.split(",") if x]

try:
    import psutil
except ImportError:
    psutil = None


class P:
    """What is needed of a process."""
    def __init__(s, pid):
        s.pid = pid

    def cmdline(s):
        if psutil:
            return " ".join(psutil.Process(s.pid).cmdline())
        return open(f"/proc/{s.pid}/cmdline", "rb").read().replace(b"\0", b" ").decode("utf-8", "replace")

    def name(s):
        if psutil:
            return psutil.Process(s.pid).name()
        return open(f"/proc/{s.pid}/comm").read().strip()

    def mem(s):
        """rss, private (bytes), handles, threads."""
        if psutil:
            p = psutil.Process(s.pid)
            m = p.memory_info()
            priv = getattr(m, "private", 0) or m.vms
            return m.rss, priv, p.num_handles() if hasattr(p, "num_handles") else 0, p.num_threads()
        rss = priv = thr = 0
        for line in open(f"/proc/{s.pid}/status"):
            if line.startswith("VmRSS:"):
                rss = int(line.split()[1]) * 1024
            elif line.startswith("RssAnon:"):
                priv = int(line.split()[1]) * 1024
            elif line.startswith("Threads:"):
                thr = int(line.split()[1])
        return rss, priv, len(os.listdir(f"/proc/{s.pid}/fd")), thr


def all_procs():
    """{pid: parent}"""
    if psutil:
        return {p.pid: p.info["ppid"] for p in psutil.process_iter(["ppid"])}
    out = {}
    for d in os.listdir("/proc"):
        if d.isdigit():
            try:
                stat = open(f"/proc/{d}/stat").read()
                out[int(d)] = int(stat.rsplit(")", 1)[1].split()[1])
            except OSError:
                pass
    return out


def size_of(d):
    total = 0
    for root, _, files in os.walk(d):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return total


def mb(x):
    return f"{x / (1 << 20):.1f}"


t0 = time.time()
header = "t_s,hub_pid,hub_rss,hub_priv,hub_handles,hub_threads,workers,worker_rss,worker_priv,worker_handles,worker_threads,children,kinds,data_mb"
for n, _ in also:
    header += f",{n}_rss,{n}_priv,{n}_handles,{n}_threads"
first = not os.path.exists(a.out)
out = open(a.out, "a", buffering=1)
if first:
    out.write(header + "\n")
hub = None
while True:
    if a.stop_file and os.path.exists(a.stop_file):
        break
    try:
        parents = all_procs()
        kids = {}
        for pid, pp in parents.items():
            kids.setdefault(pp, []).append(pid)
        if hub is None or hub not in parents:
            hub = None
            for pid in parents:
                try:
                    if f":{a.port}" in P(pid).cmdline() and "--listen" in P(pid).cmdline() and "agent_server" in P(pid).cmdline():
                        hub = pid
                        break
                except Exception:
                    pass
        row = [f"{time.time() - t0:.0f}"]
        if hub is None:
            row += [""] * 13
        else:
            h = P(hub).mem()
            workers, w = [], [0, 0, 0, 0]
            for pid in kids.get(hub, []):
                try:
                    if "--worker" in P(pid).cmdline():
                        workers.append(pid)
                        for i, v in enumerate(P(pid).mem()):
                            w[i] += v
                except Exception:
                    pass
            names = {}
            front = list(workers)
            children = 0
            while front:
                next_front = []
                for f in front:
                    for c in kids.get(f, []):
                        try:
                            n = P(c).name()
                            names[n] = names.get(n, 0) + 1
                            children += 1
                        except Exception:
                            pass
                        next_front.append(c)
                front = next_front
            kinds = " ".join(f"{k}={v}" for k, v in sorted(names.items()))
            row += [str(hub), mb(h[0]), mb(h[1]), str(h[2]), str(h[3]), str(len(workers)), mb(w[0]), mb(w[1]), str(w[2]), str(w[3]), str(children), kinds,
                    mb(size_of(a.data)) if a.data else ""]
        for _, n in also:
            found = [0, 0, 0, 0]
            for pid in parents:
                try:
                    if pid != os.getpid() and n in P(pid).cmdline():
                        for i, v in enumerate(P(pid).mem()):
                            found[i] += v
                except Exception:
                    pass
            row += [mb(found[0]), mb(found[1]), str(found[2]), str(found[3])]
        out.write(",".join(row) + "\n")
    except Exception as e:
        out.write(f"# {type(e).__name__} {e}\n")
    time.sleep(a.every)
