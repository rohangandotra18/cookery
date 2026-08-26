#!/usr/bin/env python3
"""Re-run the category classifier over the whole D1 corpus.

Why this exists
---------------
`recipe_category.classify` decides which of the app's browse buckets a recipe
lands in, and it was wrong in three ways that only showed up at corpus scale:

* it answered "Vegetarian" to "does this contain dairy?" without first
  establishing that it contained no meat, so lard biscuits, jellied fruit and
  turkey casseroles were vegetarian dishes;
* the corpus had no Dessert or Baking bucket at all, so 28,472 cakes and 5,859
  breads went to Vegetarian for the same reason;
* dish-form words in the title — "stew", "soup", "curry", "casserole" —
  asserted vegetarian-ness outright, whatever was in the pot.

Fixing the classifier only fixes *future* loads. The 140,945 rows already in D1
carry the old answer, so they have to be re-read and re-labelled.

How it works
------------
Reading 140k recipes and a million ingredient rows back out through
`wrangler d1 execute` is the expensive part, so this pages through the corpus
with `GROUP_CONCAT`ed ingredients (one round trip per `--page-size` recipes),
classifies locally, and writes **only the rows whose category actually changes**
as batched `UPDATE` statements under /tmp/d1_chunks. Load them with:

    ./scripts/load_d1_chunks.sh 'reclassify_*'

Run with `--dry-run` first: it prints the before/after distribution and the
biggest moves without writing anything.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys
import time
from collections import Counter, defaultdict

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from recipe_category import classify  # noqa: E402

WORKER_DIR = pathlib.Path(__file__).resolve().parents[1] / "server" / "worker"
WRANGLER = WORKER_DIR / "node_modules" / ".bin" / "wrangler"
CHUNK_DIR = pathlib.Path("/tmp/d1_chunks")

# The separator used to fold a recipe's ingredients into one column. Chosen so
# it cannot occur inside an ingredient name.
SEP = "\x1f||\x1f"


def d1(sql: str, timeout: int = 180, attempts: int = 5) -> list[dict]:
    """Run one read query against the remote database and return its rows.

    Retries on transient failures. A full pass is ~50 sequential round trips
    over several minutes, and Cloudflare will occasionally answer one of them
    with an auth blip or a rate limit — losing the whole run to that, 111,000
    recipes in, is not a reasonable failure mode.
    """
    cmd = [str(WRANGLER), "d1", "execute", "pantry-recipes", "--remote", "--json", "--command", sql]
    last = ""
    for attempt in range(attempts):
        try:
            out = subprocess.run(
                cmd, cwd=WORKER_DIR, capture_output=True, text=True, timeout=timeout
            ).stdout
            match = re.search(r"(\[\s*\{.*\])", out, re.S)
            if match:
                payload = json.loads(match.group(1))[0]
                if "results" in payload:
                    return payload["results"]
            last = out[-300:]
        except Exception as exc:  # noqa: BLE001 - retried below
            last = repr(exc)
        if attempt < attempts - 1:
            wait = 2 ** attempt
            print(f"    retry {attempt + 1}/{attempts - 1} in {wait}s ({last[:120]})", flush=True)
            time.sleep(wait)
    raise RuntimeError(f"d1 failed after {attempts} attempts: {last}")


def page(offset: int, size: int) -> list[dict]:
    return d1(
        f"""
        SELECT r.id, r.name, r.category,
               (SELECT GROUP_CONCAT(i.name, '{SEP}')
                  FROM ingredients i WHERE i.recipe_id = r.id) AS ings
        FROM recipes r
        ORDER BY r.id
        LIMIT {size} OFFSET {offset};
        """
    )


def sql_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--page-size", type=int, default=2000)
    ap.add_argument("--batch", type=int, default=500, help="UPDATEs per chunk file")
    ap.add_argument("--limit", type=int, default=0, help="stop after N recipes (0 = all)")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--from-checkpoint", action="store_true",
                    help="write chunk files from an existing checkpoint without re-reading D1")
    ap.add_argument("--resume", action="store_true",
                    help="continue from the checkpoint left by an interrupted run")
    args = ap.parse_args()

    if args.from_checkpoint:
        saved = json.loads((CHUNK_DIR / "reclassify_checkpoint.json").read_text())
        changes = [tuple(c) for c in saved["changes"]]
        print(f"regenerating chunks from checkpoint: {len(changes)} changes")
        write_chunks(changes, args.batch)
        return 0

    total = d1("SELECT COUNT(*) AS n FROM recipes;")[0]["n"]
    if args.limit:
        total = min(total, args.limit)
    print(f"corpus: {total} recipes")

    before, after = Counter(), Counter()
    moves: Counter = Counter()
    examples = defaultdict(list)
    changes: list[tuple[str, str]] = []

    checkpoint = CHUNK_DIR / "reclassify_checkpoint.json"
    offset = 0
    if args.resume and checkpoint.exists():
        saved = json.loads(checkpoint.read_text())
        offset = saved["offset"]
        changes = [tuple(c) for c in saved["changes"]]
        before = Counter(saved["before"])
        after = Counter(saved["after"])
        moves = Counter({tuple(k.split(" -> ")): v for k, v in saved["moves"].items()})
        print(f"resuming at {offset} with {len(changes)} pending changes")

    while offset < total:
        rows = page(offset, min(args.page_size, total - offset))
        if not rows:
            break
        for row in rows:
            ings = [x for x in (row["ings"] or "").split(SEP) if x]
            old = row["category"] or ""
            new = classify(row["name"] or "", ings)
            before[old] += 1
            after[new] += 1
            if new != old:
                changes.append((row["id"], new))
                moves[(old, new)] += 1
                if len(examples[(old, new)]) < 2:
                    examples[(old, new)].append((row["name"] or "")[:44])
        offset += len(rows)
        print(f"  read {offset}/{total}  ({len(changes)} to change)", flush=True)
        CHUNK_DIR.mkdir(parents=True, exist_ok=True)
        checkpoint.write_text(json.dumps({
            "offset": offset,
            "changes": changes,
            "before": dict(before),
            "after": dict(after),
            "moves": {f"{a} -> {b}": n for (a, b), n in moves.items()},
        }))

    print(f"\n{len(changes)} of {offset} recipes change category\n")
    width = max(len(c) for c in set(before) | set(after))
    print(f"  {'category':<{width}}  {'before':>8}  {'after':>8}")
    for cat in sorted(set(before) | set(after), key=lambda c: -after[c]):
        print(f"  {cat:<{width}}  {before[cat]:>8}  {after[cat]:>8}")
    print("\n  largest moves:")
    for (a, b), n in moves.most_common(15):
        print(f"    {n:6d}  {a or '(none)':<12} -> {b:<11} e.g. {'; '.join(examples[(a, b)])}")

    if args.dry_run:
        print("\ndry run — nothing written")
        return 0

    write_chunks(changes, args.batch)
    return 0


def write_chunks(changes: list[tuple[str, str]], batch_size: int) -> None:
    CHUNK_DIR.mkdir(parents=True, exist_ok=True)
    for old in CHUNK_DIR.glob("reclassify_*.sql"):
        old.unlink()
    args_batch = batch_size
    written = 0
    for index in range(0, len(changes), args_batch):
        batch = changes[index : index + args_batch]
        # One statement per chunk, not one per row.
        #
        # 63,525 individual `UPDATE ... WHERE id=` statements is 63,525 round
        # trips through wrangler's executor, which measured out at hours. A
        # single `CASE` over an `IN` list does the same work in one statement
        # per chunk — the batch size is what keeps that statement inside D1's
        # size limit.
        whens = "\n  ".join(
            f"WHEN {sql_quote(rid)} THEN {sql_quote(cat)}" for rid, cat in batch
        )
        ids = ",".join(sql_quote(rid) for rid, _ in batch)
        body = (
            f"UPDATE recipes SET category = CASE id\n  {whens}\n  ELSE category END\n"
            f"WHERE id IN ({ids});"
        )
        path = CHUNK_DIR / f"reclassify_{index // args_batch:04d}.sql"
        path.write_text(body + "\n")
        written += 1
    print(f"\nwrote {written} chunk files to {CHUNK_DIR}")
    print("load with: ./scripts/load_d1_chunks.sh 'reclassify_*'")


if __name__ == "__main__":
    raise SystemExit(main())
