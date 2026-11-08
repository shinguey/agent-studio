"""Compare server-side (/grep) and client-side (regex) search on a synthetic tree.

    python tests/bench_grep.py [n_files]
"""
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path

n = int(sys.argv.pop(1)) if len(sys.argv) > 1 else 5000  # pop before e2e_test reads argv
ext = sys.argv.pop(1) if len(sys.argv) > 1 else ".py"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "client"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from e2e_test import TOKEN, ServerProc  # noqa: E402
from fts_client import Client  # noqa: E402

tmp = Path(tempfile.mkdtemp(prefix="fts_bench_"))
root = tmp / "root"
for i in range(n):
    p = root / f"pkg{i % 50}" / f"mod{i}{ext}"
    p.parent.mkdir(parents=True, exist_ok=True)
    body = "".join(f"def func{i}_{j}(x):\n    return x + {j}\n" for j in range(40))
    if i % 100 == 0:
        body += "# TODO needle here\n"
    p.write_text(body)
srv = ServerProc(str(root))
try:
    c = Client(srv.url, TOKEN)
    for label, kw in [
        ("server cold", dict(regex=False)),
        ("server warm", dict(regex=False)),
        ("client (regex)", dict(regex=True)),
        ("server after client", dict(regex=False)),
    ]:
        t = time.perf_counter()
        hits = c.grep("TODO needle", "", glob="*" + ext, **kw)
        dt = time.perf_counter() - t
        print(f"{label:18} {n} files: {len(hits)} matches in {dt:.2f} s")
finally:
    srv.stop()
    shutil.rmtree(tmp, ignore_errors=True)
