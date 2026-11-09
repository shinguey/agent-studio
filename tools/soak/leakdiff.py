"""What the leak census says (src/heap.zig, a build with -Dleak-check=true).

usage: leakdiff.py DIR [--top 15] [--skip-minutes 15]

For each process that wrote to DIR: its live bytes over time, and the call
stacks that keep growing. A stack is suspect when its live bytes grew over most
of the run, not just between two moments: a chat's data rises and falls with
the load, a leak only rises. The time before --skip-minutes is left out (caches
and pools filling).

Stack names come from sym-<pid>-<n>.txt: write a new number to DIR/symbolize,
wait a little, then run this.
"""
import argparse, glob, os, re

ap = argparse.ArgumentParser()
ap.add_argument("dir")
ap.add_argument("--top", type=int, default=15)
ap.add_argument("--skip-minutes", type=float, default=15)
ap.add_argument("--frames", type=int, default=7)
a = ap.parse_args()


def read_sites(path):
    """{hash: [(t, live_bytes, live_count, total)]}, and the times."""
    sites, times, t = {}, [], 0
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            if line.startswith("@"):
                t = int(line.split()[1])
                times.append(t)
                continue
            p = line.split()
            if len(p) == 4:
                sites.setdefault(p[0], []).append((t, int(p[1]), int(p[2]), int(p[3])))
    return sites, times


def read_names(pid):
    names = {}
    for path in sorted(glob.glob(os.path.join(a.dir, f"sym-{pid}-*.txt")) + glob.glob(os.path.join(a.dir, f"exit-{pid}-*.txt"))):
        cur, lines = None, []
        for line in open(path, encoding="utf-8", errors="replace"):
            if line.startswith("=== "):
                if cur:
                    names[cur] = lines
                cur, lines = line.split()[1], []
            else:
                m = re.match(r".*?([\w./\\:-]+\.zig:\d+):\d+: 0x[0-9a-f]+ in ([^(]+)", line)
                if m:
                    lines.append(f"{m.group(2).strip()} ({os.path.basename(m.group(1))})")
        if cur:
            names[cur] = lines
    return names


def boring(frame):
    return any(x in frame for x in ("heap.zig", "Allocator.zig", "array_list.zig", "ArenaAllocator.zig", "debug_allocator", "mem.zig", "Allocating", "fmt.zig", "hash_map.zig"))


for csv in sorted(glob.glob(os.path.join(a.dir, "census-*.csv"))):
    pid = re.search(r"census-(\d+)", csv).group(1)
    rows = [r.strip().split(",") for r in open(csv)][1:]
    rows = [r for r in rows if len(r) == 5]
    if len(rows) < 2:
        continue
    t = [int(r[0]) for r in rows]
    live = [int(r[1]) for r in rows]
    print(f"\n=== pid {pid}: {t[-1] / 3600:.2f} h, live {live[0] / 1e6:.1f} -> {live[-1] / 1e6:.1f} MB (peak {max(live) / 1e6:.1f}), "
          f"{int(rows[-1][3]) / 1e6:.1f} M allocations, {rows[-1][4]} call stacks")
    path = os.path.join(a.dir, f"sites-{pid}.txt")
    if not os.path.exists(path):
        continue
    sites, times = read_sites(path)
    start = a.skip_minutes * 60
    span = [x for x in times if x >= start]
    if len(span) < 4:
        print("  (too short to tell)")
        continue
    # split what is left in 4 equal parts: the average of each
    q = (span[-1] - span[0]) / 4 or 1
    out = []
    part_times = [[], [], [], []]
    for x in span:
        part_times[min(int((x - span[0]) / q), 3)].append(x)
    for h, ps in sites.items():
        parts = [[], [], [], []]
        for (x, b, c, tot) in ps:
            if x >= start:
                parts[min(int((x - span[0]) / q), 3)].append(b)
        # the floor of each part: what stays when the load falls. Arenas and
        # buffers rise and fall; a leak lifts the floor.
        avg = [min(p) if len(p) == len(ts) else 0 for p, ts in zip(parts, part_times)]
        grow = avg[3] - avg[0]
        rising = sum(1 for i in range(3) if avg[i + 1] > avg[i])
        out.append((grow, rising, avg, h, ps[-1]))
    out.sort(key=lambda x: -x[0])
    names = read_names(pid)
    hours = (span[-1] - span[0]) / 3600 or 1
    print(f"  growth of the whole census after {a.skip_minutes:.0f} min: {sum(o[0] for o in out) / 1e6:+.2f} MB (floor of the last quarter - floor of the first)")
    shown = 0
    for grow, rising, avg, h, last in out:
        if shown >= a.top or grow < 1024:
            break
        shown += 1
        flag = "RISING" if rising == 3 else f"{rising}/3"
        print(f"  {grow / 1e3:10.1f} KB  {flag:7} {'->'.join(f'{x / 1e3:.0f}' for x in avg)} KB; now {last[2]} live of {last[3]} made")
        stack = [f for f in names.get(h, []) if not boring(f)][: a.frames]
        for f in stack or ["(no names: ask for them through DIR/symbolize)"]:
            print(f"               {f}")
