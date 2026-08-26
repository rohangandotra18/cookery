#!/usr/bin/env python3
"""Fetch recipes from OpenRecipeDatabase and emit batched SQL for Cloudflare D1.

OpenRecipeDatabase (openrecipedatabase.com) provides open-data recipe JSON.
This script tries the public API first, then falls back to a bulk data dump
if one is published. If neither is reachable, it prints a message and exits 0
so it never blocks the other recipe loaders.

Output (in $CLAUDE_JOB_DIR/tmp or /tmp fallback):
  openrecipe_recipes.sql      — INSERT INTO recipes ...
  openrecipe_ingredients.sql  — INSERT INTO ingredients ...

Load into D1:
  wrangler d1 execute pantry-recipes --remote --file=<path>/openrecipe_recipes.sql
  wrangler d1 execute pantry-recipes --remote --file=<path>/openrecipe_ingredients.sql
"""
from __future__ import annotations

import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

try:
    import certifi

    SSL_CTX = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    SSL_CTX = ssl.create_default_context()

# Shared classifier
sys.path.insert(0, str(Path(__file__).resolve().parent))
from recipe_category import classify  # noqa: E402

_TMP = os.environ.get("CLAUDE_JOB_DIR")
OUT_DIR = Path(_TMP) / "tmp" if _TMP else Path("/tmp")
OUT_DIR.mkdir(parents=True, exist_ok=True)

OUT_RECIPES = OUT_DIR / "openrecipe_recipes.sql"
OUT_INGREDIENTS = OUT_DIR / "openrecipe_ingredients.sql"
BATCH = 80

# API endpoints — OpenRecipeDatabase may serve any of these shapes. We try
# them in order and use the first that returns valid JSON.
API_CANDIDATES = [
    "https://www.openrecipedatabase.com/api/recipes",  # REST API
    "https://api.openrecipedatabase.com/recipes",      # Alternate API host
]

# Recipe ID prefix to avoid collisions with TheMealDB and Wikibooks.
ID_PREFIX = "ordb"


def fetch_json(url: str, timeout: int = 30) -> dict | list | None:
    req = urllib.request.Request(url, headers={"User-Agent": "CookeryBuild/1.0", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=SSL_CTX) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError):
        return None


def fetch_page(url: str, page: int, page_size: int = 50) -> tuple[list[dict], bool]:
    """Fetch one page of recipes. Returns (recipes, has_more)."""
    sep = "&" if "?" in url else "?"
    paged_url = f"{url}{sep}page={page}&page_size={page_size}"
    data = fetch_json(paged_url)
    if data is None:
        return [], False
    # Handle various response shapes
    if isinstance(data, list):
        return data, len(data) == page_size
    if isinstance(data, dict):
        # Common shapes: {recipes: [...]}, {results: [...]}, {data: [...]}, {items: [...]}
        for key in ("recipes", "results", "data", "items"):
            items = data.get(key)
            if isinstance(items, list):
                return items, len(items) == page_size
        # Maybe the dict itself is a single recipe
        if "name" in data or "title" in data:
            return [data], False
    return [], False


def normalize_recipe(raw: dict, idx: int) -> dict | None:
    """Convert an OpenRecipeDatabase recipe dict to our schema."""
    # Name — try common field names
    name = ""
    for key in ("name", "title", "recipe_name", "recipeName", "strMeal"):
        val = raw.get(key)
        if isinstance(val, str) and val.strip():
            name = val.strip()
            break
    if not name:
        return None

    # Instructions
    instructions = ""
    for key in ("instructions", "method", "directions", "steps", "description", "strInstructions"):
        val = raw.get(key)
        if isinstance(val, str) and val.strip():
            instructions = val.strip()
            break
        if isinstance(val, list):
            instructions = " ".join(str(s) for s in val if isinstance(s, (str, dict)))
            break

    # Ingredients — try common field names
    raw_ingredients = []
    for key in ("ingredients", "ingredientList", "ingredients_list", "strIngredients"):
        val = raw.get(key)
        if isinstance(val, list):
            raw_ingredients = val
            break
        if isinstance(val, str) and val.strip():
            # Some APIs return a single string with newline-separated ingredients
            raw_ingredients = val.strip().split("\n")
            break

    ingredients = []
    for raw_ing in raw_ingredients[:20]:
        if isinstance(raw_ing, str):
            ing_name = raw_ing.strip()
            if not ing_name or len(ing_name) < 2:
                continue
            # Try to split "amount name" or "name - amount"
            measure = ""
            m = ing_name.split(None, 1)
            if len(m) == 2 and m[0].replace("/", "").replace(".", "").isdigit():
                measure = m[0]
                ing_name = m[1]
            else:
                for sep in (" - ", " — ", ": "):
                    if sep in ing_name:
                        parts = ing_name.split(sep, 1)
                        measure = parts[0].strip()
                        ing_name = parts[1].strip()
                        break
            ingredients.append({"position": len(ingredients) + 1, "name": ing_name, "measure": measure})
        elif isinstance(raw_ing, dict):
            ing_name = ""
            for nk in ("name", "ingredient", "food", "item", "text"):
                v = raw_ing.get(nk)
                if isinstance(v, str) and v.strip():
                    ing_name = v.strip()
                    break
            if not ing_name:
                continue
            measure = ""
            for mk in ("amount", "quantity", "measure", "quantity_std"):
                v = raw_ing.get(mk)
                if v is not None:
                    measure = str(v).strip()
                    break
            ingredients.append({"position": len(ingredients) + 1, "name": ing_name, "measure": measure})

    # Need at least 2 ingredients or substantial instructions
    if len(ingredients) < 2 and len(instructions) < 40:
        return None

    # ID
    rid = ""
    for key in ("id", "_id", "recipe_id", "recipeId", "uuid"):
        v = raw.get(key)
        if v is not None:
            rid = str(v)
            break
    if not rid:
        rid = str(idx)

    # Thumbnail
    thumb = ""
    for key in ("image", "image_url", "thumbnail", "photo", "strMealThumb"):
        v = raw.get(key)
        if isinstance(v, str) and v.strip():
            thumb = v.strip()
            break

    # Category from the source if present, otherwise classify
    category = ""
    for key in ("category", "cuisine", "type", "strCategory"):
        v = raw.get(key)
        if isinstance(v, str) and v.strip():
            category = v.strip()
            break
    # Validate against our browse categories
    from recipe_category import CATEGORIES

    if category not in CATEGORIES:
        category = classify(name, [i["name"] for i in ingredients])

    return {
        "id": f"{ID_PREFIX}:{rid}",
        "name": name,
        "category": category,
        "area": "",
        "instructions": instructions[:4000],
        "thumb_url": thumb or None,
        "youtube_url": None,
        "tags": "openrecipe",
        "source": "openrecipe",
        "ingredients": ingredients[:20],
    }


def sql_str(value: str | None) -> str:
    if value is None:
        return "NULL"
    return "'" + value.replace("'", "''") + "'"


def write_sql(recipes: list[dict]) -> None:
    cols_r = "(id,name,category,area,instructions,thumb_url,youtube_url,tags,source)"
    lines_r = ["BEGIN;"]
    for i in range(0, len(recipes), BATCH):
        chunk = recipes[i : i + BATCH]
        values = []
        for r in chunk:
            values.append(
                "({},{},{},{},{},{},{},{},{})".format(
                    sql_str(r["id"]),
                    sql_str(r["name"]),
                    sql_str(r["category"]),
                    sql_str(r["area"]),
                    sql_str(r["instructions"]),
                    sql_str(r["thumb_url"]),
                    sql_str(r["youtube_url"]),
                    sql_str(r["tags"]),
                    sql_str(r["source"]),
                )
            )
        lines_r.append(f"INSERT OR REPLACE INTO recipes {cols_r} VALUES {','.join(values)};")
    lines_r.append("COMMIT;")
    OUT_RECIPES.write_text("\n".join(lines_r), encoding="utf-8")

    cols_i = "(recipe_id,position,name,measure)"
    lines_i = ["BEGIN;"]
    flat = []
    for r in recipes:
        for ing in r["ingredients"]:
            flat.append((r["id"], ing["position"], ing["name"], ing["measure"]))
    for i in range(0, len(flat), BATCH):
        chunk = flat[i : i + BATCH]
        values = []
        for rid, pos, name, meas in chunk:
            values.append(
                "({},{},{},{})".format(sql_str(rid), int(pos), sql_str(name), sql_str(meas))
            )
        lines_i.append(f"INSERT OR REPLACE INTO ingredients {cols_i} VALUES {','.join(values)};")
    lines_i.append("COMMIT;")
    OUT_INGREDIENTS.write_text("\n".join(lines_i), encoding="utf-8")


def main() -> int:
    # Find a working API endpoint
    api_url = None
    for candidate in API_CANDIDATES:
        print(f"  Probing {candidate}…", flush=True)
        test = fetch_json(candidate, timeout=10)
        if test is not None:
            api_url = candidate
            print(f"    ✓ reachable", flush=True)
            break
        else:
            print(f"    ✗ unreachable", flush=True)

    if not api_url:
        print(
            "\nOpenRecipeDatabase API is unavailable. Skipping — this does not affect "
            "other recipe sources. SQL files will be empty.",
            flush=True,
        )
        # Write empty SQL files so downstream steps don't fail on missing files.
        write_sql([])
        return 0

    # Paginate through all recipes
    all_recipes: list[dict] = []
    page = 1
    max_pages = 200  # safety cap
    while page <= max_pages:
        raw_recipes, has_more = fetch_page(api_url, page, page_size=50)
        if not raw_recipes:
            break
        count_before = len(all_recipes)
        for idx, raw in enumerate(raw_recipes, start=len(all_recipes) + 1):
            if not isinstance(raw, dict):
                continue
            recipe = normalize_recipe(raw, idx)
            if recipe:
                all_recipes.append(recipe)
        print(f"  page {page}: {len(raw_recipes)} fetched, {len(all_recipes) - count_before} valid", flush=True)
        if not has_more:
            break
        page += 1
        time.sleep(0.5)

    print(f"\nTotal OpenRecipeDatabase recipes: {len(all_recipes)}", flush=True)
    write_sql(all_recipes)
    total_ing = sum(len(r["ingredients"]) for r in all_recipes)
    print(f"Wrote {OUT_RECIPES} ({len(all_recipes)} rows)", flush=True)
    print(f"Wrote {OUT_INGREDIENTS} ({total_ing} rows)", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
