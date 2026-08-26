#!/usr/bin/env python3
"""Find international / regional cuisine cookbooks in the Project Gutenberg catalog.

Broader than find_gutenberg_cookbooks.py: matches a cuisine or region word
anywhere in the title as long as the title also looks food-related, so books
like "The Hindoo Cookery Book" or "Salads, Sandwiches and Chafing-Dish Dainties"
are surfaced.

Usage:
  python3 scripts/find_cuisine_books.py [max_results]
"""
from __future__ import annotations

import csv
import io
import ssl
import sys
import urllib.request

try:
    import certifi

    SSL_CTX = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    SSL_CTX = ssl.create_default_context()

CATALOG = "https://www.gutenberg.org/cache/epub/feeds/pg_catalog.csv"

FOOD_WORDS = [
    "cook", "recipe", "receipt", "cuisine", "culinary", "kitchen", "dish",
    "food", "menu", "dinner", "salad", "bread", "cake", "pastry", "candy",
    "confection", "preserv", "canning", "meat", "vegetable", "soup", "sauce",
    "baking", "brewing", "dining", "housekeep", "housewife", "table",
]

CUISINE_WORDS = [
    "chinese", "japanese", "indian", "hindoo", "hindu", "mexican", "spanish",
    "french", "german", "italian", "russian", "jewish", "kosher", "creole",
    "cajun", "turkish", "arab", "persian", "greek", "hungarian", "polish",
    "scandinavian", "danish", "swedish", "norwegian", "dutch", "belgian",
    "korean", "thai", "vietnamese", "african", "cuban", "filipino",
    "oriental", "east indian", "west indian", "colonial", "southern",
    "new orleans", "international", "foreign", "national", "swiss",
    "austrian", "bohemian", "portuguese", "brazilian", "argentine",
    "peruvian", "hawaiian", "australian", "canadian", "scottish", "irish",
    "welsh", "english", "british", "american", "roman", "greek", "egyptian",
    "moroccan", "syrian", "armenian", "czech", "serbian", "croatian",
    "romanian", "bulgarian", "finnish", "icelandic", "basque", "catalan",
    "sicilian", "tuscan", "provencal", "alsatian", "bavarian", "saxon",
    "yankee", "pennsylvania dutch", "shaker", "quaker", "amish",
]

EXCLUDE = [
    "taxidermy", "insect", "embalm", "paint", "printing", "dye", "carriage",
    "wagon", "natural-history", "poems", "sermon", "history of the",
    "captain cook", "cook's voyage", "cook's tour",
]


def main() -> int:
    limit = int(sys.argv[1]) if len(sys.argv) > 1 else 80
    req = urllib.request.Request(CATALOG, headers={"User-Agent": "CookeryBuild/1.0"})
    with urllib.request.urlopen(req, timeout=180, context=SSL_CTX) as resp:
        data = resp.read().decode("utf-8", errors="replace")

    rows = list(csv.DictReader(io.StringIO(data)))
    hits = []
    for row in rows:
        if row.get("Type") != "Text" or row.get("Language") != "en":
            continue
        title = (row.get("Title") or "").replace("\n", " ").replace("\r", " ").strip()
        tl = title.lower()
        if any(x in tl for x in EXCLUDE):
            continue
        if not any(f in tl for f in FOOD_WORDS):
            continue
        cuisines = [c for c in CUISINE_WORDS if c in tl]
        if not cuisines:
            continue
        hits.append((row["Text#"], title[:74], ",".join(cuisines[:3])))

    print(f"Cuisine cookbook candidates: {len(hits)}\n")
    for tid, title, cuisines in hits[:limit]:
        print(f"    ({tid}, \"{title[:58]}\"),   # {cuisines}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
