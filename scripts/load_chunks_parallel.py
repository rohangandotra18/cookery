#!/usr/bin/env python3
"""Load chunked SQL files into D1, several at a time.

Why not `load_d1_chunks.sh`: that script pipes wrangler into `grep -q`, which
exits on its first match and closes the pipe underneath a process that is still
writing. Wrangler then stalls on EPIPE, and a run that should take three
seconds a chunk took closer to two minutes. This reads the output to
completion, and runs a few chunks concurrently because most of the wall time is
node start-up rather than database work.

  python3 scripts/load_chunks_parallel.py 'reclassify_*' [workers] [database]

Use one worker for anything with a foreign key in it. The grocery chunks
have `grocery_products.item_id REFERENCES grocery_items(id)`, and four at a
time starts the product files while `grocery_01_items.sql` is still running
— 173 of 204 chunks then fail on SQLITE_CONSTRAINT_FOREIGNKEY. Worse, FTS5
tables enforce nothing, so the `_fts` files succeed and leave an index
pointing at rows that were never written.
"""
from __future__ import annotations

import pathlib
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKER_DIR = ROOT / "server" / "worker"
WRANGLER = WORKER_DIR / "node_modules" / ".bin" / "wrangler"


DATABASE = "pantry-recipes"


def load(path: pathlib.Path) -> tuple[str, bool, str]:
    proc = subprocess.run(
        [str(WRANGLER), "d1", "execute", DATABASE, "--remote", f"--file={path}"],
        cwd=WORKER_DIR, capture_output=True, text=True, timeout=300,
    )
    out = proc.stdout + proc.stderr
    return path.name, ("Executed" in out), out[-160:].replace("\n", " ")


def main() -> int:
    global DATABASE
    pattern = sys.argv[1] if len(sys.argv) > 1 else "*"
    workers = int(sys.argv[2]) if len(sys.argv) > 2 else 4
    if len(sys.argv) > 3:
        DATABASE = sys.argv[3]
    files = sorted(pathlib.Path("/tmp/d1_chunks").glob(f"{pattern}.sql"))
    if not files:
        print(f"no files matching {pattern}")
        return 1
    print(f"loading {len(files)} files, {workers} at a time", flush=True)
    ok = failed = 0
    bad: list[str] = []

    def results():
        # The first chunk runs alone, before the pool starts anything else:
        # chunk 00 of a set carries the destructive reset ("DELETE FROM
        # usda_foods;" sits in usda_00_foods.sql), and a pool that starts
        # later chunks alongside it can commit inserts the DELETE then
        # wipes — silently, because the DELETE also prints "Executed" and
        # the run still exits 0.
        yield load(files[0])
        with ThreadPoolExecutor(max_workers=workers) as pool:
            yield from pool.map(load, files[1:])

    for name, good, tail in results():
        if good:
            ok += 1
        else:
            failed += 1
            bad.append(f"{name}: {tail}")
        if (ok + failed) % 10 == 0:
            print(f"  {ok + failed}/{len(files)}  ({failed} failed)", flush=True)
    print(f"\nloaded: {ok} ok, {failed} failed")
    for line in bad[:10]:
        print("  " + line)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
