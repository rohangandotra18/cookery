#!/bin/zsh
# Seed the deployed Cookery recipe Worker.
#
# Usage:
#   SEED_TOKEN=... ./scripts/seed_worker.sh https://<worker>.workers.dev themealdb
#   SEED_TOKEN=... ./scripts/seed_worker.sh https://<worker>.workers.dev wikibooks 2000
#
# POST /seed refuses every request without an X-Seed-Token header matching the
# Worker's SEED_TOKEN secret. A single Worker invocation can also run out of
# Cloudflare's subrequest budget mid-seed; it reports that as HTTP 206 with a
# nextOffset, and this script loops on that offset until the seed completes.
set -euo pipefail

WORKER="${1:?usage: seed_worker.sh <worker-url> [source] [limit]}"
SOURCE="${2:-themealdb}"
LIMIT="${3:-5000}"

if [[ -z "${SEED_TOKEN:-}" ]]; then
  echo "SEED_TOKEN is not set. Export the token that matches the Worker's" >&2
  echo "SEED_TOKEN secret (set with: npx wrangler secret put SEED_TOKEN," >&2
  echo "run in server/worker) and re-run." >&2
  exit 1
fi

offset=0
while true; do
  url="$WORKER/seed?source=$SOURCE"
  if [[ "$SOURCE" == "wikibooks" ]]; then
    url="$url&limit=$LIMIT&offset=$offset"
  fi
  resp=$(curl -sS -X POST -H "X-Seed-Token: $SEED_TOKEN" "$url")
  echo "$resp"
  next=$(printf '%s' "$resp" | python3 -c \
    'import json,sys; d=json.load(sys.stdin); print(d.get("nextOffset","") if d.get("incomplete") else "")' \
    2>/dev/null || true)
  if [[ -z "$next" || "$SOURCE" != "wikibooks" ]]; then
    break
  fi
  if [[ "$next" == "$offset" ]]; then
    # A fresh invocation could not get past the same page twice: not a budget
    # problem, so looping again would just hammer the same failure.
    echo "no progress past offset $offset; giving up" >&2
    exit 1
  fi
  echo "resuming at offset $next"
  offset=$next
done
