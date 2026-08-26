#!/usr/bin/env python3
"""Fetch TheMealDB's full detailed corpus and emit batched SQL for Cloudflare D1.

No API key required (test key 1). Output:
  /tmp/pantry_recipes.sql  - batched INSERT INTO recipes
  /tmp/pantry_ingredients.sql - batched INSERT INTO ingredients
  /tmp/pantry_corpus.json  - normalized dump for verification

This is a one-time load. Re-running upserts (INSERT OR REPLACE).
"""
from __future__ import annotations

import json
import re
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

BASE = "https://www.themealdb.com/api/json/v1/1"
CATEGORIES = [
    "Chicken", "Beef", "Seafood", "Pasta", "Vegetarian", "Vegan",
    "Breakfast", "Pork", "Lamb", "Side", "Starter",
]
OUT_RECIPES = Path("/tmp/pantry_recipes.sql")
OUT_INGREDIENTS = Path("/tmp/pantry_ingredients.sql")
OUT_JSON = Path("/tmp/pantry_corpus.json")
BATCH = 80  # rows per INSERT statement


def _get(url: str, retries: int = 3) -> dict | list | None:
    req = urllib.request.Request(url, headers={"User-Agent": "Cookery/1.0 (corpus loader)"})
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(req, timeout=30, context=SSL_CTX) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            if attempt + 1 == retries:
                print(f"  ! give up: {url} ({exc})", flush=True)
                return None
            time.sleep(1.5 * (attempt + 1))
    return None


def sql_str(value: str | None) -> str:
    if value is None:
        return "NULL"
    v = value.replace("'", "''")
    return f"'{v}'"


def fetch_summaries() -> list[dict]:
    seen: dict[str, dict] = {}
    for cat in CATEGORIES:
        url = f"{BASE}/filter.php?c={urllib.parse.quote(cat)}"
        data = _get(url)
        meals = (data or {}).get("meals") or []
        print(f"  {cat}: {len(meals)} summaries", flush=True)
        for m in meals:
            mid = m.get("idMeal")
            if mid and mid not in seen:
                seen[mid] = {"id": mid, "name": m.get("strMeal", ""), "category": cat}
    return list(seen.values())


def fetch_detail(mid: str) -> dict | None:
    data = _get(f"{BASE}/lookup.php?i={mid}")
    meals = (data or {}).get("meals") or []
    return meals[0] if meals else None


def normalize_recipe(raw: dict, fallback_cat: str) -> dict | None:
    rid = raw.get("idMeal")
    name = (raw.get("strMeal") or "").strip()
    if not rid or not name:
        return None
    ingredients = []
    for i in range(1, 21):
        ingr = (raw.get(f"strIngredient{i}") or "").strip()
        if not ingr:
            continue
        meas = (raw.get(f"strMeasure{i}") or "").strip()
        ingredients.append({"position": i, "name": ingr, "measure": meas})
    return {
        "id": rid,
        "name": name,
        "category": (raw.get("strCategory") or fallback_cat).strip(),
        "area": (raw.get("strArea") or "").strip(),
        "instructions": (raw.get("strInstructions") or "").strip(),
        "thumb_url": (raw.get("strMealThumb") or "").strip() or None,
        "youtube_url": (raw.get("strYoutube") or "").strip() or None,
        "tags": (raw.get("strTags") or "").strip() or None,
        "source": "themealdb",
        "ingredients": ingredients,
    }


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
    flat_ingredients = []
    for r in recipes:
        for ing in r["ingredients"]:
            flat_ingredients.append(
                (r["id"], ing["position"], ing["name"], ing["measure"])
            )
    for i in range(0, len(flat_ingredients), BATCH):
        chunk = flat_ingredients[i : i + BATCH]
        values = []
        for rid, pos, name, meas in chunk:
            values.append(
                "({},{},{},{})".format(
                    sql_str(rid), int(pos), sql_str(name), sql_str(meas)
                )
            )
        lines_i.append(f"INSERT OR REPLACE INTO ingredients {cols_i} VALUES {','.join(values)};")
    lines_i.append("COMMIT;")
    OUT_INGREDIENTS.write_text("\n".join(lines_i), encoding="utf-8")


def main() -> int:
    summaries = fetch_summaries()
    print(f"Total unique summaries: {len(summaries)}", flush=True)

    recipes: list[dict] = []
    failed = 0
    for idx, s in enumerate(summaries, 1):
        raw = fetch_detail(s["id"])
        if not raw:
            failed += 1
            continue
        norm = normalize_recipe(raw, s["category"])
        if norm:
            recipes.append(norm)
        if idx % 50 == 0:
            print(f"  fetched {idx}/{len(summaries)} ({len(recipes)} ok)", flush=True)
        time.sleep(0.05)  # be gentle on the free API

    print(f"Fetched {len(recipes)} detailed recipes ({failed} failed)", flush=True)
    write_sql(recipes)
    OUT_JSON.write_text(json.dumps(recipes, ensure_ascii=False), encoding="utf-8")

    total_ing = sum(len(r["ingredients"]) for r in recipes)
    print(f"Wrote {OUT_RECIPES} ({len(recipes)} rows)", flush=True)
    print(f"Wrote {OUT_INGREDIENTS} ({total_ing} rows)", flush=True)
    print(f"Wrote {OUT_JSON}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
