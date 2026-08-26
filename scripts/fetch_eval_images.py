#!/usr/bin/env python3
"""
Download real product photographs for the embedding evaluation.

`training_data/` is synthetic on purpose — flat PIL shapes with the class name
printed across them — and `PROVENANCE.json` says so. Measuring an embedding on
that data answers the wrong question: flat colours with distinct printed words
separate trivially, so every threshold looks excellent and none of the numbers
survive contact with a camera.

This fetches actual front-of-pack photographs instead, from the same two
sources the app already uses at runtime (`resolveImage` in
`server/worker/src/scan.js`): TheMealDB's ingredient library and Open Food
Facts. One real photograph per product is enough for the robustness test —
`embed_eval.swift` generates the re-shot variants itself — and having many
*different* real products is what makes the negative distribution meaningful.

USAGE
  python3 scripts/fetch_eval_images.py                  # default ~40 products
  python3 scripts/fetch_eval_images.py --out eval_data/real_products

OUTPUT
  eval_data/real_products/<slug>.jpg
  eval_data/real_products/PROVENANCE.json

These are third-party images fetched over the network, kept for local
evaluation only. They are not training data and not redistributable; the
provenance file records where each one came from.
"""

import argparse
import json
import re
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

USER_AGENT = "Cookery-eval/1.0 (local embedding evaluation)"

THEMEALDB = "https://www.themealdb.com/images/ingredients"
OFF_SEARCH = (
    "https://world.openfoodfacts.org/cgi/search.pl"
    "?search_simple=1&action=process&json=1&page_size=5"
    "&fields=product_name,image_front_url,brands"
)

# Deliberately includes near-neighbours — three milks, two juices, several
# cans. An embedding that only has to tell a banana from a bleach bottle is not
# being tested; the pantry cases that actually go wrong are two flavours of one
# brand's yogurt, and the set has to contain some of that difficulty.
PRODUCTS = [
    "whole milk", "skimmed milk", "almond milk",
    "orange juice", "apple juice",
    "greek yogurt", "strawberry yogurt",
    "cheddar cheese", "mozzarella",
    "butter", "olive oil", "sunflower oil",
    "tomato ketchup", "mayonnaise", "mustard",
    "peanut butter", "strawberry jam", "honey",
    "baked beans", "chopped tomatoes", "sweetcorn", "tuna",
    "white rice", "spaghetti", "penne",
    "plain flour", "caster sugar", "table salt", "black pepper",
    "cornflakes", "porridge oats", "digestive biscuits",
    "ground coffee", "tea bags", "cola", "sparkling water",
    "banana", "apple", "carrot", "broccoli", "onion", "garlic",
]


def slug(name: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", name.lower()).strip("_")


def get(url: str, timeout: int = 20) -> bytes | None:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            if r.status != 200:
                return None
            return r.read()
    except Exception:
        return None


def themealdb_url(name: str) -> str:
    path = " ".join(w.capitalize() for w in name.split())
    return f"{THEMEALDB}/{urllib.parse.quote(path)}.png"


def openfoodfacts_url(name: str) -> str | None:
    """The first front-of-pack photo Open Food Facts has for this term."""
    raw = get(f"{OFF_SEARCH}&search_terms={urllib.parse.quote(name)}")
    if not raw:
        return None
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return None
    for product in data.get("products", []):
        image = product.get("image_front_url")
        if isinstance(image, str) and image.startswith("https://"):
            return image
    return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="eval_data/real_products")
    ap.add_argument("--limit", type=int, default=len(PRODUCTS))
    args = ap.parse_args()

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    # Open Food Facts is preferred over TheMealDB here, the reverse of the
    # app's order. The app wants a clean white-background thumbnail for a
    # pantry row; this wants a photograph of real packaging under real
    # lighting, because that is what the camera will actually be pointed at.
    provenance = {}
    fetched = 0
    for name in PRODUCTS[: args.limit]:
        target = out / f"{slug(name)}.jpg"
        if target.exists():
            fetched += 1
            continue
        source = openfoodfacts_url(name)
        origin = "openfoodfacts"
        blob = get(source) if source else None
        if not blob:
            source = themealdb_url(name)
            origin = "themealdb"
            blob = get(source)
        if not blob:
            print(f"  miss  {name}", file=sys.stderr)
            continue
        target.write_bytes(blob)
        provenance[target.name] = {"product": name, "source": source, "origin": origin}
        fetched += 1
        print(f"  ok    {name}  ({origin}, {len(blob) // 1024} KB)")
        # Both APIs are free and community-run. A short pause is the polite
        # cost of using them for a one-off evaluation set.
        time.sleep(0.4)

    manifest = out / "PROVENANCE.json"
    existing = {}
    if manifest.exists():
        existing = json.loads(manifest.read_text()).get("images", {})
    existing.update(provenance)
    manifest.write_text(
        json.dumps(
            {
                "synthetic": False,
                "note": (
                    "Third-party product photographs fetched for local embedding "
                    "evaluation only. Not training data, not redistributable."
                ),
                "fetcher": "scripts/fetch_eval_images.py",
                "images": existing,
            },
            indent=2,
        )
    )
    print(f"\n{fetched} images in {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
