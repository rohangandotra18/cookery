#!/usr/bin/env python3
"""Load community recipes from the `corbt/all-recipes` HuggingFace dataset and
emit batched SQL for Cloudflare D1.

The dataset is 2.1M recipes across four parquet files, each row a single
`input` string in a consistent block format:

    No-Bake Nut Cookies

    Ingredients:
    - 1 c. firmly packed brown sugar
    - 1/2 c. evaporated milk

    Directions:
    - In a heavy 2-quart saucepan, mix brown sugar...
    - Boil and stir 5 minutes more.

Unlike the Gutenberg prose books, ingredients here are already one per line
with the measure leading, so parsing is a split rather than a rescue. What the
rows lack is a photo, a cuisine, and a category — categories are inferred with
the shared classifier, and the app falls back to a placeholder thumbnail.

Output (in /tmp/d1_chunks):
  allrecipes_recipes_NN.sql
  allrecipes_ingredients_NN.sql

Usage:
  python3 scripts/load_allrecipes.py [target_count]      # default 126000
"""
from __future__ import annotations

import re
import ssl
import sys
import urllib.request
from pathlib import Path

try:
    import certifi

    SSL_CTX = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    SSL_CTX = ssl.create_default_context()

sys.path.insert(0, str(Path(__file__).resolve().parent))
from recipe_category import classify  # noqa: E402

OUT_DIR = Path("/tmp/d1_chunks")
OUT_DIR.mkdir(parents=True, exist_ok=True)
CACHE = Path("/tmp/allrecipes_parquet")
CACHE.mkdir(parents=True, exist_ok=True)

BASE = "https://huggingface.co/datasets/corbt/all-recipes/resolve/main/data"
FILES = [
    "train-00000-of-00004-237b1b1141fdcfa1.parquet",
    "train-00001-of-00004-d46654ac93566129.parquet",
    "train-00002-of-00004-3b4f78b99eedadc2.parquet",
    "train-00003-of-00004-2369b90eb0860a76.parquet",
]

# D1 rejects oversized statements. These rows are shorter than the Gutenberg
# prose, so the batches can be bigger, but files stay modest so a single
# failure costs little.
RECIPES_PER_STATEMENT = 25
STATEMENTS_PER_FILE = 20
INGREDIENTS_PER_STATEMENT = 100
ING_STATEMENTS_PER_FILE = 40

TARGET = int(sys.argv[1]) if len(sys.argv) > 1 else 126_000

# Units that may lead an ingredient line, longest first so "tablespoons" wins
# over "tbsp" style prefixes.
UNIT_WORDS = [
    "tablespoons", "tablespoon", "teaspoons", "teaspoon", "ounces", "ounce",
    "pounds", "pound", "packages", "package", "containers", "container",
    "envelopes", "envelope", "cloves", "clove", "cups", "cup", "pints", "pint",
    "quarts", "quart", "gallons", "gallon", "liters", "liter", "grams", "gram",
    "cans", "can", "jars", "jar", "bags", "bag", "boxes", "box", "sticks",
    "stick", "slices", "slice", "pieces", "piece", "bunches", "bunch", "heads",
    "head", "stalks", "stalk", "sprigs", "sprig", "dashes", "dash", "pinches",
    "pinch", "drops", "drop", "tbsp", "tbsps", "tsp", "tsps", "lbs", "lb",
    "oz", "pkg", "pkgs", "qt", "pt", "gal", "ml", "kg", "g", "c", "t",
]
UNIT_PATTERN = "|".join(re.escape(u) for u in UNIT_WORDS)

# A leading amount. Order matters: regex alternation is first-match-wins, so
# the mixed number must be tried before the bare fraction, and both before the
# plain integer — otherwise "1/2 c. milk" matches just the "1" and leaves
# "/2 c. milk" as the ingredient name.
AMOUNT = (
    r"\d+\s+\d+/\d+"                              # 3 1/2
    r"|\d+/\d+"                                   # 1/2
    r"|\d+(?:\.\d+)?(?:\s*[-–]\s*\d+(?:\.\d+)?)?"  # 2, 1.5, 2-3
)

LEADING_MEASURE = re.compile(
    rf"^\(?({AMOUNT})\)?\s*(?:\(([^)]*)\)\s*)?(?:({UNIT_PATTERN})\.?\b)?\s*(.*)$",
    re.IGNORECASE,
)

# Lines that are notes rather than ingredients.
SKIP_INGREDIENT = re.compile(
    r"^(optional|to taste|as needed|for serving|for garnish|garnish|note|notes)\b",
    re.IGNORECASE,
)


def download(name: str) -> Path:
    dest = CACHE / name
    if dest.exists() and dest.stat().st_size > 1_000_000:
        return dest
    url = f"{BASE}/{name}"
    print(f"    downloading {name}…", flush=True)
    req = urllib.request.Request(url, headers={"User-Agent": "CookeryBuild/1.0"})
    with urllib.request.urlopen(req, timeout=600, context=SSL_CTX) as resp, dest.open("wb") as out:
        while chunk := resp.read(1 << 20):
            out.write(chunk)
    return dest


def split_blocks(text: str) -> tuple[str, list[str], list[str]]:
    """Split one `input` string into (title, ingredient lines, direction lines)."""
    title = ""
    ingredients: list[str] = []
    directions: list[str] = []
    section = "title"

    for raw in text.split("\n"):
        line = raw.strip()
        if not line:
            continue
        low = line.lower().rstrip(":")
        if low == "ingredients":
            section = "ing"
            continue
        if low in ("directions", "instructions", "method", "steps"):
            section = "dir"
            continue
        if section == "title":
            if not title:
                title = line
            continue
        item = line.lstrip("-•* ").strip()
        if not item:
            continue
        if section == "ing":
            ingredients.append(item)
        else:
            directions.append(item)
    return title, ingredients, directions


def parse_ingredient(line: str) -> tuple[str, str] | None:
    """Split '1 1/2 c. brown sugar' into ('brown sugar', '1 1/2 c')."""
    line = line.strip().strip(".,;")
    if not line or len(line) < 2:
        return None
    if SKIP_INGREDIENT.match(line):
        return None

    m = LEADING_MEASURE.match(line)
    if m:
        amount, paren, unit, rest = m.group(1), m.group(2), m.group(3), m.group(4)
        name = (rest or "").strip(" .,;:-")
        measure_bits = [b for b in [amount, unit] if b]
        measure = " ".join(measure_bits).strip()
        if paren:
            # "(14 oz.)" style pack sizes belong in the measure, not the name.
            measure = f"{measure} ({paren.strip()})".strip()
        if name:
            return clean_name(name), measure
        # Amount but no name: not usable.
        return None

    return clean_name(line), ""


def clean_name(raw: str) -> str:
    """Trim an ingredient to a matchable food name."""
    name = raw.lower()
    # Drop trailing preparation clauses: "onion, finely chopped" -> "onion"
    name = re.split(r",\s*(?:finely|thinly|coarsely|roughly|freshly|well)?\s*"
                    r"(?:chopped|sliced|diced|minced|grated|shredded|beaten|melted|"
                    r"softened|drained|rinsed|peeled|crushed|cubed|halved|quartered|"
                    r"divided|optional|to taste|cut .*|for .*)\b", name)[0]
    name = re.sub(r"\([^)]*\)", " ", name)          # leftover parentheticals
    name = re.sub(r"[^a-z0-9'\- ]+", " ", name)      # punctuation
    name = re.sub(r"\s+", " ", name).strip(" -'")
    # Very long strings are prose that slipped through; keep the head.
    words = name.split()
    if len(words) > 6:
        name = " ".join(words[:6])
    return name


def sql_str(v) -> str:
    if v is None:
        return "NULL"
    return "'" + str(v).replace("'", "''") + "'"


def title_case(raw: str) -> str:
    """The corpus has shouty and odd casing ("Jewell Ball'S Chicken")."""
    cleaned = re.sub(r"\s+", " ", raw).strip(" .,-")
    if not cleaned:
        return ""
    out = cleaned.title()
    # Repair possessives the naive title-caser breaks.
    out = re.sub(r"'S\b", "'s", out)
    return out


def write_chunks(recipes: list[dict]) -> tuple[int, int]:
    for f in OUT_DIR.glob("allrecipes_*.sql"):
        f.unlink()

    cols = "(id,name,category,area,instructions,thumb_url,youtube_url,tags,source)"
    stmts = []
    for i in range(0, len(recipes), RECIPES_PER_STATEMENT):
        chunk = recipes[i : i + RECIPES_PER_STATEMENT]
        vals = []
        for r in chunk:
            vals.append(
                "({},{},{},{},{},{},{},{},{})".format(
                    sql_str(r["id"]), sql_str(r["name"]), sql_str(r["category"]),
                    sql_str(""), sql_str(r["instructions"][:2500]),
                    "NULL", "NULL", sql_str("community"), sql_str("allrecipes"),
                )
            )
        stmts.append(f"INSERT OR REPLACE INTO recipes {cols} VALUES " + ",".join(vals) + ";")
    nr = 0
    for fi in range(0, len(stmts), STATEMENTS_PER_FILE):
        (OUT_DIR / f"allrecipes_recipes_{fi // STATEMENTS_PER_FILE:04d}.sql").write_text(
            "\n".join(stmts[fi : fi + STATEMENTS_PER_FILE])
        )
        nr += 1

    flat = []
    for r in recipes:
        for ing in r["ingredients"]:
            flat.append((r["id"], ing["position"], ing["name"], ing["measure"]))
    cols_i = "(recipe_id,position,name,measure)"
    stmts_i = []
    for i in range(0, len(flat), INGREDIENTS_PER_STATEMENT):
        chunk = flat[i : i + INGREDIENTS_PER_STATEMENT]
        vals = [
            "({},{},{},{})".format(sql_str(a), int(b), sql_str(c), sql_str(d))
            for a, b, c, d in chunk
        ]
        stmts_i.append(
            f"INSERT OR REPLACE INTO ingredients {cols_i} VALUES " + ",".join(vals) + ";"
        )
    ni = 0
    for fi in range(0, len(stmts_i), ING_STATEMENTS_PER_FILE):
        (OUT_DIR / f"allrecipes_ingredients_{fi // ING_STATEMENTS_PER_FILE:04d}.sql").write_text(
            "\n".join(stmts_i[fi : fi + ING_STATEMENTS_PER_FILE])
        )
        ni += 1
    return nr, ni


def main() -> int:
    import pyarrow.parquet as pq

    print(f"Target: {TARGET:,} recipes\n", flush=True)

    recipes: list[dict] = []
    seen_titles: set[str] = set()
    categories: dict[str, int] = {}
    skipped = 0
    index = 0

    for name in FILES:
        if len(recipes) >= TARGET:
            break
        path = download(name)
        print(f"  reading {name}", flush=True)
        table = pq.read_table(path, columns=["input"])
        rows = table.column("input").to_pylist()
        del table

        for text in rows:
            if len(recipes) >= TARGET:
                break
            index += 1
            if not text:
                continue
            raw_title, ing_lines, dir_lines = split_blocks(text)
            title = title_case(raw_title)
            if not title or len(title) < 3 or len(title) > 110:
                skipped += 1
                continue
            key = title.lower()
            if key in seen_titles:
                skipped += 1
                continue

            parsed = []
            for line in ing_lines[:20]:
                got = parse_ingredient(line)
                if not got:
                    continue
                nm, measure = got
                if not nm or len(nm) < 2:
                    continue
                parsed.append({"position": len(parsed) + 1, "name": nm, "measure": measure})

            instructions = "\n".join(dir_lines).strip()
            # Same bar as the other loaders: a recipe needs real ingredients
            # and a real method to be useful for pantry matching and cooking.
            if len(parsed) < 2 or len(instructions) < 30:
                skipped += 1
                continue

            seen_titles.add(key)
            category = classify(title, [p["name"] for p in parsed])
            categories[category] = categories.get(category, 0) + 1
            recipes.append({
                "id": f"ar:{index}",
                "name": title[:110],
                "category": category,
                "instructions": instructions,
                "ingredients": parsed,
            })

            if len(recipes) % 25_000 == 0:
                print(f"    kept {len(recipes):,}…", flush=True)

    print(f"\nParsed {len(recipes):,} recipes ({skipped:,} skipped)", flush=True)
    print("Categories:")
    for c, n in sorted(categories.items(), key=lambda x: -x[1]):
        print(f"  {c:<12} {n:,}")

    nr, ni = write_chunks(recipes)
    total_ing = sum(len(r["ingredients"]) for r in recipes)
    print(f"\nWrote {nr} recipe files, {ni} ingredient files ({total_ing:,} ingredient rows)")
    print(f"Output: {OUT_DIR}/allrecipes_*.sql")
    return 0


if __name__ == "__main__":
    sys.exit(main())
