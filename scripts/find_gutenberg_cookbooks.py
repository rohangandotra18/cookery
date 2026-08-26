#!/usr/bin/env python3
"""Search the Project Gutenberg catalog for public-domain cookbooks.

Downloads Gutenberg's published catalog CSV and prints candidate cookbook
IDs and titles. Used to populate the BOOKS list in load_gutenberg.py.

Usage:
  python3 scripts/find_gutenberg_cookbooks.py [max_results]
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

KEYWORDS = [
    "cook book", "cookbook", "cookery", "recipes", "receipt book",
    "culinary", "housekeeping", "chafing dish", "confectionery",
    "cake", "bread making", "preserving", "canning",
]

# Titles that match keywords but aren't recipe collections.
EXCLUDE = [
    "cookery of the", "history of", "cook's tour", "cook's voyage",
    "captain cook", "cook and peary", "poems", "novel",
]


def main() -> int:
    limit = int(sys.argv[1]) if len(sys.argv) > 1 else 60
    req = urllib.request.Request(CATALOG, headers={"User-Agent": "CookeryBuild/1.0"})
    with urllib.request.urlopen(req, timeout=180, context=SSL_CTX) as resp:
        data = resp.read().decode("utf-8", errors="replace")

    rows = list(csv.DictReader(io.StringIO(data)))
    print(f"Catalog entries: {len(rows)}\n")

    hits = []
    for row in rows:
        if row.get("Type") != "Text" or row.get("Language") != "en":
            continue
        title = (row.get("Title") or "").replace("\n", " ").replace("\r", " ").strip()
        tl = title.lower()
        if not any(k in tl for k in KEYWORDS):
            continue
        if any(x in tl for x in EXCLUDE):
            continue
        authors = (row.get("Authors") or "").replace("\n", " ")[:40]
        hits.append((row["Text#"], title[:72], authors))

    print(f"Cookbook candidates: {len(hits)}\n")
    for tid, title, author in hits[:limit]:
        print(f"{tid:>7}  {title}")
        if author:
            print(f"         by {author}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
