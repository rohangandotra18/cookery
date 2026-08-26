#!/bin/zsh
# Load a set of chunked SQL files into the Cookery D1 database.
#
# Usage:
#   ./scripts/load_d1_chunks.sh 'gutenberg_recipes_*'
#   ./scripts/load_d1_chunks.sh 'wikibooks_*'
#
# Uses the locally installed wrangler (server/worker/node_modules) because npx
# re-resolution adds seconds per invocation and these runs load 100+ files.
set -uo pipefail

PATTERN="${1:-*}"
CHUNK_DIR="${2:-/tmp/d1_chunks}"
WORKER_DIR="$(cd "$(dirname "$0")/../server/worker" && pwd)"
WRANGLER="$WORKER_DIR/node_modules/.bin/wrangler"

if [[ ! -x "$WRANGLER" ]]; then
  echo "wrangler not found at $WRANGLER — run 'npm install' in server/worker" >&2
  exit 1
fi

cd "$WORKER_DIR"

ok=0
fail=0
failed_files=()

for f in ${~CHUNK_DIR}/${~PATTERN}.sql(N); do
  if "$WRANGLER" d1 execute pantry-recipes --remote --file="$f" 2>&1 | grep -q "Executed"; then
    ok=$((ok + 1))
    printf '.'
  else
    fail=$((fail + 1))
    failed_files+=("$(basename "$f")")
    printf 'x'
  fi
done

echo ""
echo "loaded: $ok ok, $fail failed"
if (( fail > 0 )); then
  echo "failed files:"
  for ff in "${failed_files[@]}"; do echo "  $ff"; done
fi
