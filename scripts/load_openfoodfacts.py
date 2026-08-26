#!/usr/bin/env python3
"""Build the grocery catalogue in D1 from Open Food Facts.

Three tables come out of one pass:

    grocery_categories   the aisle/section tree from grocery_taxonomy.py
    grocery_items        canonical items — what a shopper calls the food
    grocery_products     real packages, with brand, size and GTIN

The products table is what makes label scanning work. A vision model reads
"HORIZON ORGANIC / Organic Whole Milk / 1 GAL" off a carton; those words
only match something if the words on real packages are in a database. The
canonical items are what the pantry then stores, so two people scanning the
same carton get one row rather than two spellings of one.

Open Food Facts publishes a full CSV export, gzipped, around 3 GB. It is
streamed and filtered rather than downloaded whole: a product is kept only
if it has a name, a brand, a readable category and an English-speaking
market, and the run stops at --limit. That turns a 3.9M-row export into the
150-300k rows a phone's scanner will ever plausibly meet.

Output, in the established /tmp/d1_chunks form:
    grocery_00_categories.sql
    grocery_01_items.sql
    grocery_NN_products.sql
    grocery_NN_products_fts.sql

Then:
    python3 scripts/load_chunks_parallel.py 'grocery_*' 4

Usage:
    python3 scripts/load_openfoodfacts.py [--limit 200000] [--sample FILE]
                                          [--countries us,gb] [--keep-download]

--sample takes a local CSV (gzipped or not) instead of downloading, which
is how the parsing is tested without moving three gigabytes.
"""
from __future__ import annotations

import argparse
import csv
import gzip
import io
import re
import sys
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from grocery_taxonomy import (  # noqa: E402
    CORE_ITEMS,
    SECTIONS,
    aisle_for,
    category_rows,
    section_for,
    section_ids,
)

OFF_CSV = "https://static.openfoodfacts.org/data/en.openfoodfacts.org.products.csv.gz"
OUT_DIR = Path("/tmp/d1_chunks")
CACHE = Path("/tmp/openfoodfacts")

# Statements per file. D1 takes a large file but a failed 20MB chunk is a
# 20MB retry; this is the size the recipe loaders settled on.
CHUNK = 2000

# csv.field_size_limit's default is 128k and several OFF rows exceed it
# (the ingredients text on a multi-language product). Raising it is the
# difference between a clean run and a _csv.Error two million rows in.
csv.field_size_limit(4 * 1024 * 1024)

COUNTRY_WORDS = {
    "us": ("united states", "united-states", "usa", "en:united-states"),
    "gb": ("united kingdom", "united-kingdom", "en:united-kingdom"),
    "ca": ("canada", "en:canada"),
    "au": ("australia", "en:australia"),
    "ie": ("ireland", "en:ireland"),
    "nz": ("new zealand", "en:new-zealand"),
}

UNIT_ALIASES = {
    "g": "g", "gr": "g", "gram": "g", "grams": "g", "gramme": "g", "grammes": "g",
    "kg": "kg", "kilo": "kg", "kilogram": "kg", "kilograms": "kg",
    "ml": "ml", "millilitre": "ml", "milliliter": "ml", "cl": "cl",
    "l": "l", "lt": "l", "ltr": "l", "litre": "l", "liter": "l", "litres": "l", "liters": "l",
    "oz": "oz", "ounce": "oz", "ounces": "oz",
    "fl oz": "fl oz", "floz": "fl oz",
    "lb": "lb", "lbs": "lb", "pound": "lb", "pounds": "lb",
    "gal": "gal", "gallon": "gal", "qt": "qt", "quart": "qt", "pt": "pt", "pint": "pt",
    "ct": "count", "count": "count", "pack": "count", "pcs": "count", "pieces": "count",
}

QUANTITY = re.compile(
    r"(\d+(?:[.,]\d+)?)\s*(fl\s?oz|[a-z]+)\b", re.IGNORECASE
)


def sql_str(value: str | None) -> str:
    """A SQL string literal. Nothing here is parameterised — the output is a
    .sql file run by wrangler — so the quoting has to be right at the source."""
    if value is None:
        return "NULL"
    return "'" + str(value).replace("'", "''") + "'"


def normalize(text: str) -> str:
    """The same normaliser as src/util.js.

    It has to be: the matcher compares a label the Worker normalised against
    the `normalized` column this script writes, and two different rules mean
    a silent, total miss rather than a worse score.
    """
    import unicodedata

    text = unicodedata.normalize("NFKD", str(text or ""))
    text = "".join(c for c in text if not unicodedata.combining(c))
    text = text.lower().replace("&", " and ")
    return re.sub(r"[^a-z0-9]+", " ", text).strip()


def parse_quantity(raw: str) -> tuple[float | None, str, str]:
    """"1 GAL (3.78 L)" -> (1.0, 'gal', '1 GAL').

    The first quantity wins, not the largest or the last: packages print the
    market's own unit first and the metric conversion in brackets after, and
    a shopper in the US recognises "1 gal", not "3.78 L".
    """
    text = str(raw or "").strip()
    if not text:
        return None, "", ""
    match = QUANTITY.search(text)
    if not match:
        return None, "", text[:40]
    try:
        amount = float(match.group(1).replace(",", "."))
    except ValueError:
        return None, "", text[:40]
    unit = UNIT_ALIASES.get(match.group(2).lower().replace("  ", " "), "")
    if not unit:
        return None, "", text[:40]
    return amount, unit, text[:40]


def best_image(row: dict) -> str | None:
    """The front-of-pack photo for a product row, smallest usable first.

    Open Food Facts fills these unevenly: plenty of products carry
    `image_url` and no `image_small_url` at all. Taking only the small one
    threw away a photo we already had, for no reason other than the column
    it arrived in. The small variant is still preferred — these are shown
    at thumbnail size in a list — but a full-size photo beats a grey box.
    """
    for key in ("image_small_url", "image_url", "image_front_small_url", "image_front_url"):
        value = (row.get(key) or "").strip()
        if value.startswith("https://"):
            return value
    return None


def wanted_country(value: str, allowed: set[str]) -> bool:
    haystack = (value or "").lower()
    return any(word in haystack for code in allowed for word in COUNTRY_WORDS[code])


def source_rows(sample: Path | None, keep: bool):
    """Yield OFF rows as dicts, streaming, from a sample or the live export."""
    if sample:
        opener = gzip.open if sample.suffix == ".gz" else open
        with opener(sample, "rt", encoding="utf-8", errors="replace", newline="") as handle:
            yield from csv.DictReader(handle, delimiter="\t")
        return

    CACHE.mkdir(parents=True, exist_ok=True)
    local = CACHE / "products.csv.gz"
    if not local.exists():
        print(f"downloading {OFF_CSV} -> {local} (about 3 GB, once)", flush=True)
        with urllib.request.urlopen(OFF_CSV) as response, local.open("wb") as out:
            copied = 0
            while chunk := response.read(1 << 20):
                out.write(chunk)
                copied += len(chunk)
                if copied % (100 << 20) < (1 << 20):
                    print(f"  {copied / (1 << 30):.1f} GB", flush=True)
    with gzip.open(local, "rt", encoding="utf-8", errors="replace", newline="") as handle:
        yield from csv.DictReader(handle, delimiter="\t")
    if not keep:
        local.unlink(missing_ok=True)


def build_items() -> tuple[list[dict], dict[str, int]]:
    """The canonical item rows, and slug -> id for the product pass."""
    ids = section_ids()
    items: list[dict] = []
    by_slug: dict[str, int] = {}
    for index, (slug, name, section, keywords) in enumerate(CORE_ITEMS, start=1):
        if section not in ids:
            raise SystemExit(f"{slug} names an unknown section: {section}")
        by_slug[slug] = index
        items.append(
            {
                "id": index,
                "slug": slug,
                "name": name,
                "category_id": ids[section],
                "aisle": aisle_for(section),
                # The name is repeated into the keywords so the FTS row and
                # the embedding both see it; a keywords column that omits
                # the item's own name matches "whole milk" on synonyms only.
                "keywords": ",".join([name, *filter(None, keywords.split(","))]),
            }
        )
    return items, by_slug


def item_for_product(name: str, categories: str, section_to_items: dict[str, list[dict]]) -> dict | None:
    """Attach a product to a canonical item, or to nothing.

    Two stages, and the order matters. An item whose *name* appears in the
    product's text is a direct hit ("Organic Whole Milk" -> whole milk).
    Otherwise the product falls back to the section, and only when that
    section has exactly one canonical item — with three milks in the section
    there is no way to tell which, and a wrong item is worse than none.
    """
    haystack = f" {normalize(name)} {normalize(categories)} "
    section = section_for(name, categories)
    candidates = section_to_items.get(section or "", [])
    everything = [i for group in section_to_items.values() for i in group]

    def best_in(items: list[dict]) -> dict | None:
        best: tuple[int, dict] | None = None
        for item in items:
            for term in item["keywords"].split(","):
                term = normalize(term)
                if len(term) < 4:
                    continue
                # Singular keyword against a plural shelf, and the reverse.
                # "green beans" has to find an item called "green bean" and
                # "Baked Bean" has to find "baked beans".
                if not any(f" {form} " in haystack for form in (term, term + "s", term.rstrip("s"))):
                    continue
                if best is None or len(term) > best[0]:
                    best = (len(term), item)
        return best[1] if best else None

    # The section first, because it is the better guess when it is right.
    hit = best_in(candidates)
    if hit:
        return hit
    # Then everything, because a section being wrong should cost accuracy and
    # not the whole match. `section_for` reads someone else's category tree
    # and gets it wrong often enough that "Sliced Ham" landing in `pork`
    # meant the ham item, sitting in `deli-meat`, was never even compared.
    hit = best_in(everything)
    if hit:
        return hit
    if len(candidates) == 1:
        return candidates[0]
    return None


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--limit", type=int, default=200_000)
    parser.add_argument("--sample", type=Path)
    parser.add_argument("--countries", default="us,gb,ca,au,ie,nz")
    parser.add_argument("--keep-download", action="store_true")
    args = parser.parse_args()

    allowed = {c.strip() for c in args.countries.split(",") if c.strip() in COUNTRY_WORDS}
    if not allowed:
        parser.error(f"--countries must name some of {sorted(COUNTRY_WORDS)}")

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for stale in OUT_DIR.glob("grocery_*.sql"):
        stale.unlink()

    # --- categories -------------------------------------------------------
    lines = ["DELETE FROM grocery_categories;"]
    for row_id, slug, title, parent, aisle, icon, sort in category_rows():
        lines.append(
            "INSERT INTO grocery_categories (id, slug, title, parent_id, aisle, icon, sort) "
            f"VALUES ({row_id}, {sql_str(slug)}, {sql_str(title)}, "
            f"{parent if parent is not None else 'NULL'}, {sql_str(aisle)}, {sql_str(icon)}, {sort});"
        )
    (OUT_DIR / "grocery_00_categories.sql").write_text("\n".join(lines))

    # --- canonical items --------------------------------------------------
    items, _by_slug = build_items()
    section_to_items: dict[str, list[dict]] = {}
    slug_to_section = {slug: section for slug, _n, section, _k in CORE_ITEMS}
    for item in items:
        section_to_items.setdefault(slug_to_section[item["slug"]], []).append(item)

    lines = ["DELETE FROM grocery_items_fts;", "DELETE FROM grocery_items;"]
    for item in items:
        lines.append(
            "INSERT INTO grocery_items (id, slug, name, category_id, aisle, keywords, created_at) "
            f"VALUES ({item['id']}, {sql_str(item['slug'])}, {sql_str(item['name'])}, "
            f"{item['category_id']}, {sql_str(item['aisle'])}, {sql_str(item['keywords'])}, 0);"
        )
        lines.append(
            "INSERT INTO grocery_items_fts (item_id, name, keywords) "
            f"VALUES ({item['id']}, {sql_str(item['name'])}, {sql_str(item['keywords'])});"
        )
    (OUT_DIR / "grocery_01_items.sql").write_text("\n".join(lines))
    print(f"{len(items)} canonical items, {len(SECTIONS)} sections")

    # --- products ---------------------------------------------------------
    kept = 0
    seen: set[str] = set()
    # item id -> (popularity, url) for the best photo seen for that item
    item_images: dict[int, tuple[int, str]] = {}
    scanned = 0
    matched = 0
    batch: list[str] = []
    fts_batch: list[str] = []
    chunk_index = 2

    def flush() -> None:
        nonlocal batch, fts_batch, chunk_index
        if not batch:
            return
        (OUT_DIR / f"grocery_{chunk_index:02d}_products.sql").write_text("\n".join(batch))
        (OUT_DIR / f"grocery_{chunk_index:02d}_products_fts.sql").write_text("\n".join(fts_batch))
        batch, fts_batch = [], []
        chunk_index += 1

    for row in source_rows(args.sample, args.keep_download):
        scanned += 1
        if scanned % 250_000 == 0:
            print(f"  scanned {scanned:,}, kept {kept:,}", flush=True)
        if kept >= args.limit:
            break

        gtin = (row.get("code") or "").strip()
        if not gtin.isdigit() or len(gtin) not in (8, 12, 13, 14) or gtin in seen:
            continue
        name = (row.get("product_name") or "").strip()
        brand = (row.get("brands") or "").split(",")[0].strip()
        categories = (row.get("categories_en") or row.get("categories") or "").strip()
        if len(name) < 3 or not brand or not categories:
            continue
        if not wanted_country(row.get("countries_en") or row.get("countries") or "", allowed):
            continue
        # A product name that is mostly punctuation or a bare number is a
        # data-entry accident, and it would match label text at random.
        if not re.search(r"[a-z]{3}", name.lower()):
            continue

        item = item_for_product(name, categories, section_to_items)
        section = section_for(name, categories)
        amount, unit, size_text = parse_quantity(row.get("quantity") or "")
        normalized = normalize(f"{brand} {name}")
        if not normalized:
            continue
        popularity = 0
        for key in ("unique_scans_n", "scans_n", "completeness"):
            try:
                popularity = max(popularity, int(float(row.get(key) or 0) * (1000 if key == "completeness" else 1)))
            except (TypeError, ValueError):
                pass

        seen.add(gtin)
        kept += 1
        image = best_image(row)
        if item:
            matched += 1
            # `grocery_items.image_url` has always existed and has never been
            # filled, so every canonical item asked the Worker for a photo it
            # could have read locally. The most-scanned package carrying a
            # photo is the one a shopper pictures when they read the item's
            # name, so popularity picks it rather than row order.
            if image and popularity >= item_images.get(item["id"], (-1, ""))[0]:
                item_images[item["id"]] = (popularity, image)
        batch.append(
            "INSERT OR REPLACE INTO grocery_products "
            "(gtin, item_id, brand, product_name, normalized, size_amount, size_unit, size_text, "
            "quantity_text, off_categories, countries, lang, image_url, popularity, updated_at) VALUES ("
            f"{sql_str(gtin)}, {item['id'] if item else 'NULL'}, {sql_str(brand[:80])}, "
            f"{sql_str(name[:160])}, {sql_str(normalized[:200])}, "
            f"{amount if amount is not None else 'NULL'}, {sql_str(unit)}, {sql_str(size_text)}, "
            f"{sql_str((row.get('quantity') or '')[:60])}, {sql_str((section or '')[:60])}, "
            f"{sql_str((row.get('countries_en') or '')[:80])}, {sql_str((row.get('lang') or 'en')[:8])}, "
            f"{sql_str(image)}, {popularity}, 0);"
        )
        fts_batch.append(
            "INSERT INTO grocery_products_fts (gtin, normalized, brand) VALUES "
            f"({sql_str(gtin)}, {sql_str(normalized[:200])}, {sql_str(brand[:80])});"
        )
        if len(batch) >= CHUNK:
            flush()

    flush()

    # A photo per canonical item, taken from its most-scanned package.
    #
    # This is what stops `resolveImage` going to the network for a name the
    # catalogue already has a picture of. Written as a separate file so a
    # re-run of the photo pass does not mean reloading every product.
    (OUT_DIR / "grocery_zy_item_images.sql").write_text(
        "\n".join(
            f"UPDATE grocery_items SET image_url = {sql_str(url)} WHERE id = {item_id};"
            for item_id, (_popularity, url) in sorted(item_images.items())
        )
        or "-- no item photos found"
    )

    # Counters the app reads to rank items, recomputed rather than incremented.
    #
    # `zz` rather than `99` because load_chunks_parallel.py sorts the file
    # names as text. A 200k run reaches `grocery_101_products.sql`, and
    # "grocery_1..." sorts before "grocery_99_counts.sql" — so the counts
    # were recomputed before the last chunks had been loaded, and every item
    # in them was left with a product_count of zero.
    (OUT_DIR / "grocery_zz_counts.sql").write_text(
        "\n".join(
            [
                "UPDATE grocery_items SET product_count = "
                "(SELECT COUNT(*) FROM grocery_products p WHERE p.item_id = grocery_items.id);",
                "UPDATE grocery_categories SET item_count = "
                "(SELECT COUNT(*) FROM grocery_items i WHERE i.category_id = grocery_categories.id);",
            ]
        )
    )

    print(f"scanned {scanned:,} rows, kept {kept:,} products, {matched:,} attached to a canonical item")
    print(f"{len(item_images):,} of {len(items):,} canonical items got a photo")
    print(f"wrote {len(list(OUT_DIR.glob('grocery_*.sql')))} files to {OUT_DIR}")
    print("next: python3 scripts/load_chunks_parallel.py 'grocery_*' 4")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
