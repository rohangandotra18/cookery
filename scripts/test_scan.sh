#!/bin/zsh
# End-to-end check of the server-side scanner.
#
# This is the whole test loop for scanning now — no simulator, no camera, no
# phone. Point it at an image and it reports what the Worker made of it.
#
#   ./scripts/test_scan.sh                     # uses a fetched sample product photo
#   ./scripts/test_scan.sh path/to/shelf.jpg
#   ./scripts/test_scan.sh receipt.jpg receipt
#
# For the parser (the half with no model in it) run the unit tests instead:
#   cd server/worker && npm test
set -euo pipefail

WORKER="${COOKERY_WORKER:-https://cookery-recipes.ceo-0ee.workers.dev}"
IMAGE="${1:-}"
MODE="${2:-shelf}"
TMP="${TMPDIR:-/tmp}/pantry-scan-test"
mkdir -p "$TMP"
export TMP_DIR="$TMP"

# A URL is as good as a path.
if [[ "$IMAGE" == http://* || "$IMAGE" == https://* ]]; then
  curl -sSL -A "Cookery-dev/1.0" -o "$TMP/given.jpg" "$IMAGE"
  IMAGE="$TMP/given.jpg"
fi

# No image given: fetch one real grocery photo and keep it, so repeat runs are
# offline-ish and Open Food Facts is asked once rather than on every run.
if [[ -z "$IMAGE" ]]; then
  IMAGE="$TMP/sample.jpg"
  if [[ ! -s "$IMAGE" ]]; then
    echo "no image given — fetching a sample product photo"
    for term in cheerios "olive oil" ketchup; do
      url=$(curl -sS --max-time 20 -A "Cookery-dev/1.0" \
        "https://world.openfoodfacts.org/cgi/search.pl?search_simple=1&action=process&json=1&page_size=3&fields=image_front_url&search_terms=$(printf '%s' "$term" | tr ' ' '+')" \
        2>/dev/null \
        | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
print(next((p['image_front_url'] for p in d.get('products',[]) if p.get('image_front_url')),''))
" 2>/dev/null || true)
      [[ -n "$url" ]] || continue
      curl -sSL --max-time 30 -A "Cookery-dev/1.0" -o "$IMAGE" "$url" || continue
      # Open Food Facts answers a miss with an HTML error page, which would be
      # POSTed as a "JPEG" and come back as an unhelpful empty scan.
      [[ "$(file -b --mime-type "$IMAGE")" == image/* ]] && break
      rm -f "$IMAGE"
    done
  fi
  if [[ ! -s "$IMAGE" ]]; then
    echo "could not fetch a sample; pass an image path or URL as \$1" >&2
    exit 1
  fi
fi

[[ -s "$IMAGE" ]] || { echo "no such image: $IMAGE" >&2; exit 1; }
echo "worker : $WORKER"
echo "image  : $IMAGE ($(wc -c <"$IMAGE" | tr -d ' ') bytes)"
echo "mode   : $MODE"
echo

start=$(python3 -c 'import time; print(time.time())')
body=$(curl -sS --max-time 120 -X POST \
  -H "Content-Type: image/jpeg" \
  --data-binary "@$IMAGE" \
  "$WORKER/scan?mode=$MODE")
elapsed=$(python3 -c "import time; print(f'{time.time()-$start:.2f}')")

printf '%s' "$body" >"$TMP/response.json"

# The formatter is a heredoc rather than `python3 -c '…'`: zsh treats the
# brackets and quotes inside an inline script as glob patterns and mangles it.
if ! python3 <<'PYEOF'
import json, os, sys

path = os.path.join(os.environ["TMP_DIR"], "response.json")
with open(path) as handle:
    try:
        data = json.load(handle)
    except json.JSONDecodeError:
        print("the worker did not answer with JSON:")
        print(open(path).read()[:500])
        sys.exit(1)

items = data.get("items") or []
print("model  : {}   worker {} ms".format(data.get("model") or "none answered", data.get("ms")))
if data.get("store"):
    print("store  : {}".format(data["store"]))
if data.get("region"):
    print("region : {}".format(data["region"]))
print("items  : {}".format(len(items)))
for item in items:
    bits = [item["name"]]
    if item.get("brand"):
        bits.append("({})".format(item["brand"]))
    bits.append("x{} {}".format(item.get("quantity", 1), item.get("unit", "items")))
    size = item.get("size")
    if size and size.get("text"):
        bits.append("[{}]".format(size["text"]))
    elif item.get("sizeOptions"):
        bits.append("[size? {}]".format(" / ".join(item["sizeOptions"])))
    bits.append("conf {}".format(item.get("confidence")))
    if item.get("imageUrl"):
        bits.append("photo")
    print("  - " + " ".join(str(b) for b in bits))
    if item.get("description"):
        print("      {}".format(item["description"]))
for attempt in data.get("attempts") or []:
    print("  ! {}: {}".format(attempt.get("model"), attempt.get("error")))
sys.exit(0 if items else 1)
PYEOF
then
  echo
  echo "no items recognised — full response in $TMP/response.json"
  exit 1
fi

echo
echo "round trip including upload: ${elapsed}s"
