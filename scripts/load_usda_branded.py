#!/usr/bin/env python3
"""Load USDA FoodData Central branded foods into `usda_foods`.

This is the manufacturer's own label text. Brands submit it themselves —
through GS1's GDSN, or through the Label Insight portal — so the ingredient
list and the serving size are what is printed on the package rather than
somebody's reading of a photograph of it.

It carries no photographs at all. That is the whole reason it sits beside
`grocery_products` rather than replacing anything in it: Open Food Facts has
the pictures and is thin on US ingredient text; USDA is the other way round.

Two things come out of one run:

    usda_foods      one row per branded product, keyed by canonical GTIN
    (nothing else)  no table already in the catalogue is written to

`src/grocery.js` reads it as a *fallback* behind `grocery_products`, so a
deployment that never runs this script is exactly the deployment that
existed before it.

The join key is `gtin13`, never `gtin`. The same tin is an 11-digit UPC in
this export and a zero-padded 13-digit EAN in Open Food Facts, and a string
compare between those two finds nothing at all. `canonical_gtin` below and
`canonicalGTIN` in src/util.js are the same function; they write and read
the same column, so they have to agree exactly.

Source, about 427 MB zipped and 2.9 GB open:
    https://fdc.nal.usda.gov/fdc-datasets/FoodData_Central_branded_food_csv_<release>.zip

USDA regenerates the bulk download roughly every six months, so `--release`
is a date rather than a guess baked into the code. The API is monthly and
fresher, but it is rate limited per key and this is a few hundred thousand
rows; the bulk file is the right shape for a load and needs no key at all.

Output, in the established /tmp/d1_chunks form:
    usda_00_foods.sql ... usda_NN_foods.sql

Then, into its own database — `usda_foods` does not fit alongside the
recipes and the OFF catalogue under D1's 500 MB per-database free cap:
    python3 scripts/load_chunks_parallel.py 'usda_*' 1 pantry-usda

Usage:
    python3 scripts/load_usda_branded.py [--limit 300000] [--release 2025-12-18]
                                         [--countries "United States"]
                                         [--sample FILE.zip] [--keep-download]

--sample takes a local zip, or a directory holding branded_food.csv and
food.csv, which is how the parsing is tested without moving 427 MB.
"""
from __future__ import annotations

import argparse
import csv
import heapq
import io
import json
import re
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from grocery_taxonomy import CORE_ITEMS  # noqa: E402
from load_openfoodfacts import (  # noqa: E402
    CHUNK,
    OUT_DIR,
    build_items,
    item_for_product,
    normalize,
    sql_str,
)

CACHE = Path("/tmp/usda_fdc")
BASE = "https://fdc.nal.usda.gov/fdc-datasets"
WORKER_DIR = Path(__file__).resolve().parents[1] / "server" / "worker"
WRANGLER = WORKER_DIR / "node_modules" / ".bin" / "wrangler"
MAIN_DATABASE = "pantry-recipes"


def verify_item_parity(items: list[dict], skip: bool) -> None:
    """Refuse to emit item ids the live catalogue does not agree with.

    `usda_foods.item_id` is joined to `grocery_items.id` across two
    databases, and both sides are numbered positionally from CORE_ITEMS —
    the numbers only mean the same product when both loads came from the
    same list. No SQL can check that across two databases, so it is checked
    here, against the deployed table, before a single row is written: an
    insertion mid-list shifts every id after it, and a shifted id names the
    wrong product at catalogue confidence.
    """
    if skip:
        print("item-id parity check skipped")
        return
    query = "SELECT id, slug FROM grocery_items ORDER BY id"
    try:
        proc = subprocess.run(
            [str(WRANGLER), "d1", "execute", MAIN_DATABASE, "--remote", "--json",
             f"--command={query}"],
            cwd=WORKER_DIR, capture_output=True, text=True, timeout=120,
        )
        rows = json.loads(proc.stdout)[0]["results"] if proc.returncode == 0 else None
    except Exception:
        rows = None
    if rows is None:
        sys.exit(
            "could not read grocery_items from the live database to verify\n"
            "item-id parity (wrangler failed, or is not logged in). Refusing\n"
            "to emit chunks whose item_id column might point at the wrong\n"
            "products; pass --skip-parity-check to override deliberately."
        )
    ours = {item["id"]: item["slug"] for item in items}
    drifted = [
        f"  id {row['id']}: live '{row['slug']}' vs this checkout '{ours.get(row['id'])}'"
        for row in rows
        if ours.get(row["id"]) != row["slug"]
    ]
    if drifted:
        sys.exit(
            "grocery_items ids in the live database disagree with this\n"
            "checkout's CORE_ITEMS numbering — a mid-list edit shifted them.\n"
            "Reload the grocery catalogue first, or fix the list:\n"
            + "\n".join(drifted[:10])
        )
    print(f"item-id parity verified against {MAIN_DATABASE} ({len(rows)} items)")
# The most recent bulk release known to work. Overridable, because USDA cuts
# a new one about twice a year and an old date still downloads.
DEFAULT_RELEASE = "2025-12-18"

csv.field_size_limit(4 * 1024 * 1024)

# FDC writes units as GS1 codes in some rows and as words in others.
SERVING_UNITS = {
    "grm": "g", "g": "g", "gram": "g", "grams": "g",
    "mlt": "ml", "ml": "ml", "millilitre": "ml", "milliliter": "ml",
    "ltr": "l", "l": "l",
    "oz": "oz", "ozа": "oz", "onz": "oz",
    "lb": "lb", "lbr": "lb",
}


def canonical_gtin(value: str) -> str:
    """One barcode written the one way, so two sources can be joined on it.

    `canonicalGTIN` in src/util.js is this function. See the module
    docstring — they write and read the same column.
    """
    digits = re.sub(r"[^0-9]", "", str(value or ""))
    if not digits:
        return ""
    trimmed = digits.lstrip("0") or "0"
    if len(trimmed) > 13:
        return trimmed[:14]
    return trimmed.rjust(13, "0")


def modified_key(value: str) -> int:
    """`2024-07-15` -> 20240715, and anything unreadable sorts oldest.

    Used only to choose *which* rows to keep when `--limit` bites. A brand
    that resubmitted its label last year describes today's package better
    than one that last touched it in 2017.
    """
    digits = re.sub(r"[^0-9]", "", str(value or ""))[:8]
    return int(digits) if len(digits) == 8 else 0


def serving(raw_size: str, raw_unit: str) -> tuple[float | None, str]:
    try:
        amount = float(str(raw_size or "").strip())
    except (TypeError, ValueError):
        return None, ""
    if amount <= 0:
        return None, ""
    return amount, SERVING_UNITS.get(str(raw_unit or "").strip().lower(), "")


def open_member(source: Path | None, release: str, keep: bool, name: str):
    """Yield rows of one CSV out of the release zip, as dicts."""
    if source and source.is_dir():
        with (source / name).open("rt", encoding="utf-8", errors="replace", newline="") as handle:
            yield from csv.DictReader(handle)
        return

    archive = source
    if archive is None:
        CACHE.mkdir(parents=True, exist_ok=True)
        archive = CACHE / f"branded_{release}.zip"
        if not archive.exists():
            url = f"{BASE}/FoodData_Central_branded_food_csv_{release}.zip"
            print(f"downloading {url} -> {archive} (about 427 MB, once)", flush=True)
            try:
                with urllib.request.urlopen(url) as response, archive.open("wb") as out:
                    copied = 0
                    while chunk := response.read(1 << 20):
                        out.write(chunk)
                        copied += len(chunk)
                        if copied % (50 << 20) < (1 << 20):
                            print(f"  {copied / (1 << 20):.0f} MB", flush=True)
            except Exception as error:
                archive.unlink(missing_ok=True)
                raise SystemExit(
                    f"could not download {url}: {error}\n"
                    f"USDA cuts a new release about twice a year — check "
                    f"https://fdc.nal.usda.gov/download-datasets and pass --release."
                )

    with zipfile.ZipFile(archive) as zf:
        # The zip has held its CSVs at the root and inside a dated folder in
        # different releases, so the member is found rather than assumed.
        members = [m for m in zf.namelist() if m.rsplit("/", 1)[-1] == name]
        if not members:
            raise SystemExit(f"{archive} has no {name} — is this the branded-food release?")
        with zf.open(members[0]) as raw:
            yield from csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8", errors="replace", newline=""))


def eligible(row: dict, countries: set[str]) -> str:
    """The canonical GTIN if this row is worth keeping, else ''."""
    if (row.get("discontinued_date") or "").strip():
        return ""
    market = (row.get("market_country") or "").strip().lower()
    if countries and market not in countries:
        return ""
    gtin13 = canonical_gtin(row.get("gtin_upc"))
    # A GTIN of all zeros is FDC's placeholder for "no barcode supplied",
    # and it would collapse every such product onto one primary key.
    if not gtin13 or not gtin13.strip("0"):
        return ""
    if not (row.get("brand_owner") or row.get("brand_name") or "").strip():
        return ""
    return gtin13


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--limit", type=int, default=300_000)
    parser.add_argument("--release", default=DEFAULT_RELEASE)
    parser.add_argument("--countries", default="United States")
    parser.add_argument("--sample", type=Path)
    parser.add_argument("--keep-download", action="store_true")
    parser.add_argument("--skip-parity-check", action="store_true")
    args = parser.parse_args()

    countries = {c.strip().lower() for c in args.countries.split(",") if c.strip()}
    if args.countries.strip().lower() in ("", "all", "*"):
        countries = set()

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for stale in OUT_DIR.glob("usda_*.sql"):
        stale.unlink()

    def rows(name):
        return open_member(args.sample, args.release, args.keep_download, name)

    # --- pass 1: one row per barcode, newest first ------------------------
    #
    # The export is overwhelmingly repeats. 1.98M eligible US rows carry
    # only 439k distinct barcodes — a relabel, a size change, a
    # resubmission, each landing as its own fdc_id, one tin of soup
    # appearing 32 times. So the deduplication happens *here* rather than at
    # emit time: `--limit` should cap products, and capping rows first meant
    # asking for 300,000 and loading 149,126.
    #
    # Keyed by barcode rather than heaped, because the winner is decided per
    # barcode and only then across barcodes. 439k entries is tens of
    # megabytes; the alternative is a sort of two million rows.
    scanned = 0
    best: dict[str, tuple[int, int]] = {}   # gtin13 -> (modified, fdc_id)
    for row in rows("branded_food.csv"):
        scanned += 1
        if scanned % 500_000 == 0:
            print(f"  scanned {scanned:,}, {len(best):,} distinct barcodes", flush=True)
        gtin13 = eligible(row, countries)
        if not gtin13:
            continue
        try:
            fdc_id = int(row.get("fdc_id") or 0)
        except ValueError:
            continue
        entry = (modified_key(row.get("modified_date")), fdc_id)
        if entry > best.get(gtin13, (-1, -1)):
            best[gtin13] = entry
    distinct = len(best)
    chosen = heapq.nlargest(args.limit, best.items(), key=lambda kv: kv[1])
    wanted = {fdc_id for _g, (_m, fdc_id) in chosen}
    print(f"scanned {scanned:,} branded rows, {distinct:,} distinct barcodes, "
          f"keeping the {len(wanted):,} most recently updated")

    # --- pass 2: descriptions, for the survivors only ---------------------
    descriptions: dict[int, str] = {}
    for row in rows("food.csv"):
        try:
            fdc_id = int(row.get("fdc_id") or 0)
        except ValueError:
            continue
        if fdc_id in wanted:
            text = (row.get("description") or "").strip()
            if text:
                descriptions[fdc_id] = text
    print(f"{len(descriptions):,} of them have a description in food.csv")

    # --- pass 3: emit -----------------------------------------------------
    items, _by_slug = build_items()
    # Sample runs test the parsing offline and load nothing, so they skip
    # the live-database comparison along with the download.
    verify_item_parity(items, skip=args.skip_parity_check or args.sample is not None)
    slug_to_section = {slug: section for slug, _n, section, _k in CORE_ITEMS}
    section_to_items: dict[str, list[dict]] = {}
    for item in items:
        section_to_items.setdefault(slug_to_section[item["slug"]], []).append(item)

    batch: list[str] = ["DELETE FROM usda_foods;"]
    chunk_index = 0
    written = attached = 0
    seen: set[str] = set()

    def flush() -> None:
        nonlocal batch, chunk_index
        if not batch:
            return
        (OUT_DIR / f"usda_{chunk_index:02d}_foods.sql").write_text("\n".join(batch))
        batch = []
        chunk_index += 1

    for row in rows("branded_food.csv"):
        try:
            fdc_id = int(row.get("fdc_id") or 0)
        except ValueError:
            continue
        if fdc_id not in wanted:
            continue
        gtin13 = canonical_gtin(row.get("gtin_upc"))
        # FDC ships the same barcode more than once — a relabel, a size
        # change, a resubmission. `gtin13` is the primary key, so the first
        # (most recently modified, by pass 1) wins and the rest are dropped
        # rather than left to collide at load time.
        if not gtin13 or gtin13 in seen:
            continue
        description = descriptions.get(fdc_id, "")
        if len(description) < 3:
            continue
        brand = (row.get("brand_name") or "").strip() or (row.get("brand_owner") or "").strip()
        category = (row.get("branded_food_category") or "").strip()
        normalized = normalize(f"{brand} {description}")
        if not normalized:
            continue
        item = item_for_product(description, category, section_to_items)
        amount, unit = serving(row.get("serving_size"), row.get("serving_size_unit"))

        seen.add(gtin13)
        written += 1
        attached += bool(item)
        batch.append(
            "INSERT OR REPLACE INTO usda_foods "
            "(gtin13, gtin, fdc_id, item_id, brand, brand_owner, description, normalized, "
            "ingredients, serving_size, serving_size_unit, household_serving, category, "
            "market_country, modified_at) VALUES ("
            f"{sql_str(gtin13)}, {sql_str(re.sub(r'[^0-9]', '', row.get('gtin_upc') or '')[:14])}, "
            f"{fdc_id}, {item['id'] if item else 'NULL'}, "
            f"{sql_str(brand[:80])}, {sql_str((row.get('brand_owner') or '').strip()[:80])}, "
            f"{sql_str(description[:200])}, {sql_str(normalized[:200])}, "
            f"{sql_str((row.get('ingredients') or '').strip()[:2000])}, "
            f"{amount if amount is not None else 'NULL'}, {sql_str(unit)}, "
            f"{sql_str((row.get('household_serving_fulltext') or '').strip()[:80])}, "
            f"{sql_str(category[:80])}, "
            f"{sql_str((row.get('market_country') or '').strip()[:40])}, "
            f"{modified_key(row.get('modified_date'))});"
        )
        if len(batch) >= CHUNK:
            flush()
    flush()

    print(f"wrote {written:,} products, {attached:,} attached to a canonical item")
    print(f"wrote {len(list(OUT_DIR.glob('usda_*.sql')))} files to {OUT_DIR}")
    print("next: python3 scripts/load_chunks_parallel.py 'usda_*' 1 pantry-usda")
    if not args.keep_download and args.sample is None:
        archive = CACHE / f"branded_{args.release}.zip"
        archive.unlink(missing_ok=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
