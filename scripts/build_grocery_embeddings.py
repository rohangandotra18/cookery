#!/usr/bin/env python3
"""Embed every canonical grocery item and write the vectors into D1.

The vectors are the last stage of label matching (see src/grocery.js): when
the words on a package do not lexically match anything — a wording the
catalogue has never seen, a foreign-language label, a description rather
than a name — the label is embedded and compared against these by cosine.

Two things this script exists to guarantee:

  * The same model, the same dimensions. A vector from one embedding model
    compared against another's is noise, not a worse answer, so the model
    id and `EMBED_DIMS` here must equal the ones in src/grocery.js. The
    Worker checks `embedding_dims` before comparing and skips anything that
    disagrees, so a mismatch degrades to lexical-only rather than lying.

  * Vectors on the *items* table, not the products table. A few thousand
    item vectors is a few megabytes, which a Worker can hold and cosine in
    milliseconds. Three hundred thousand product vectors is neither.

Embedding text is the item's name plus its keywords plus its section title
— everything the catalogue knows about what the thing is, and nothing about
any particular package.

Usage:
    python3 scripts/build_grocery_embeddings.py [--limit N] [--dry-run]

Needs CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN in the environment,
with the token allowed Workers AI. Output goes to
/tmp/d1_chunks/grocery_embed_NN.sql, loaded the usual way:

    python3 scripts/load_chunks_parallel.py 'grocery_embed_*' 4
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

# Must match EMBED_MODEL / EMBED_DIMS in server/worker/src/grocery.js.
MODEL = "@cf/baai/bge-small-en-v1.5"
DIMS = 384

ROOT = Path(__file__).resolve().parents[1]
WORKER_DIR = ROOT / "server" / "worker"
WRANGLER = WORKER_DIR / "node_modules" / ".bin" / "wrangler"
OUT_DIR = Path("/tmp/d1_chunks")

# Items per API call. Workers AI takes a list; batching is what keeps a
# few thousand items inside a sane number of requests and a sane number of
# neurons.
BATCH = 100

# Statements per SQL file. Smaller than the product chunks because each
# statement carries a base64 vector and the lines are long.
CHUNK = 250


def d1(sql: str) -> list[dict]:
    """Run a read query against the remote database through wrangler."""
    proc = subprocess.run(
        [str(WRANGLER), "d1", "execute", "pantry-recipes", "--remote", "--json", f"--command={sql}"],
        cwd=WORKER_DIR,
        capture_output=True,
        text=True,
        timeout=180,
    )
    if proc.returncode != 0:
        raise SystemExit(f"wrangler failed:\n{proc.stdout}\n{proc.stderr}")
    # Wrangler prints a banner before the JSON on some versions.
    start = proc.stdout.find("[")
    payload = json.loads(proc.stdout[start:]) if start >= 0 else []
    return payload[0].get("results", []) if payload else []


def embed(texts: list[str], account: str, token: str, attempt: int = 0) -> list[list[float]]:
    request = urllib.request.Request(
        f"https://api.cloudflare.com/client/v4/accounts/{account}/ai/run/{MODEL}",
        data=json.dumps({"text": texts}).encode(),
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(request, timeout=90) as response:
            body = json.loads(response.read())
    except urllib.error.HTTPError as error:
        # 429 is the daily neuron allowance, and it is the failure this
        # script actually hits. Backing off and retrying twice is enough to
        # ride out a burst; a real exhaustion needs tomorrow, and saying so
        # beats a stack trace.
        if error.code in (429, 500, 502, 503) and attempt < 3:
            wait = 5 * (attempt + 1)
            print(f"  {error.code} from Workers AI, retrying in {wait}s", flush=True)
            time.sleep(wait)
            return embed(texts, account, token, attempt + 1)
        detail = error.read().decode()[:300]
        raise SystemExit(f"Workers AI returned {error.code}: {detail}")
    if not body.get("success"):
        raise SystemExit(f"Workers AI refused: {json.dumps(body.get('errors'))[:300]}")
    vectors = body["result"]["data"]
    for vector in vectors:
        if len(vector) != DIMS:
            raise SystemExit(
                f"{MODEL} returned {len(vector)} dimensions, not {DIMS}. "
                "Update DIMS here and EMBED_DIMS in server/worker/src/grocery.js together."
            )
    return vectors


def blob_literal(vector: list[float]) -> str:
    """A float32 little-endian BLOB as a SQLite hex literal.

    X'...' rather than a base64 string, because the Worker reads the column
    straight into a Float32Array — the bytes have to be the array's own.
    """
    packed = struct.pack(f"<{DIMS}f", *vector)
    return "X'" + packed.hex() + "'"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--limit", type=int, default=0, help="stop after N items")
    parser.add_argument("--dry-run", action="store_true", help="show the text, call nothing")
    args = parser.parse_args()

    account = os.environ.get("CLOUDFLARE_ACCOUNT_ID")
    token = os.environ.get("CLOUDFLARE_API_TOKEN")
    if not args.dry_run and not (account and token):
        raise SystemExit("set CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN (Workers AI allowed)")

    rows = d1(
        "SELECT i.id, i.name, i.keywords, COALESCE(c.title, '') AS section "
        "FROM grocery_items i LEFT JOIN grocery_categories c ON c.id = i.category_id "
        "ORDER BY i.id"
    )
    if args.limit:
        rows = rows[: args.limit]
    if not rows:
        raise SystemExit("no grocery items — run load_openfoodfacts.py first")
    print(f"{len(rows)} items to embed with {MODEL}")

    texts = [
        # Order matters a little: the name leads, so a truncated input keeps
        # the most identifying part.
        f"{row['name']}. {row['section']}. {row['keywords'].replace(',', ', ')}"[:512]
        for row in rows
    ]
    if args.dry_run:
        for row, text in list(zip(rows, texts))[:10]:
            print(f"  {row['id']:>4} {text}")
        print(f"... {len(rows)} total, {(len(rows) + BATCH - 1) // BATCH} API calls")
        return 0

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for stale in OUT_DIR.glob("grocery_embed_*.sql"):
        stale.unlink()

    statements: list[str] = []
    chunk_index = 0
    done = 0
    for start in range(0, len(rows), BATCH):
        window = rows[start : start + BATCH]
        vectors = embed(texts[start : start + BATCH], account, token)
        for row, vector in zip(window, vectors):
            statements.append(
                f"UPDATE grocery_items SET embedding = {blob_literal(vector)}, "
                f"embedding_dims = {DIMS} WHERE id = {int(row['id'])};"
            )
        done += len(window)
        print(f"  {done}/{len(rows)}", flush=True)
        while len(statements) >= CHUNK:
            (OUT_DIR / f"grocery_embed_{chunk_index:02d}.sql").write_text("\n".join(statements[:CHUNK]))
            statements = statements[CHUNK:]
            chunk_index += 1
    if statements:
        (OUT_DIR / f"grocery_embed_{chunk_index:02d}.sql").write_text("\n".join(statements))
        chunk_index += 1

    print(f"wrote {chunk_index} files to {OUT_DIR}")
    print("next: python3 scripts/load_chunks_parallel.py 'grocery_embed_*' 4")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
