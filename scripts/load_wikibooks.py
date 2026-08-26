#!/usr/bin/env python3
"""Harvest Wikibooks Cookbook recipes locally and emit batched SQL for D1.

Runs client-side instead of edge-side because Cloudflare Workers cap outbound
subrequests (50/request on the free plan), which makes walking thousands of
Wikibooks pages impossible from inside the Worker. The parsing logic mirrors
``parseWikitextRecipe`` in ``server/worker/src/index.js``.

Output (in /tmp/d1_chunks by default):
  wikibooks_recipes_NN.sql
  wikibooks_ingredients_NN.sql

Load into D1:
  for f in /tmp/d1_chunks/wikibooks_*.sql; do
    wrangler d1 execute pantry-recipes --remote --file="$f"
  done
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
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

try:
    import certifi

    SSL_CTX = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    SSL_CTX = ssl.create_default_context()

sys.path.insert(0, str(Path(__file__).resolve().parent))
from recipe_category import classify  # noqa: E402

WIKI = "https://en.wikibooks.org/w/api.php"
OUT_DIR = Path("/tmp/d1_chunks")
OUT_DIR.mkdir(parents=True, exist_ok=True)

# Batch tuning: D1 rejects oversized statements, so keep them small.
RECIPES_PER_STATEMENT = 10
STATEMENTS_PER_FILE = 6
INGREDIENTS_PER_STATEMENT = 60
ING_STATEMENTS_PER_FILE = 40

PAGE_LIMIT = int(sys.argv[1]) if len(sys.argv) > 1 else 4000
# Concurrent page fetches, and the default is 1 for a reason.
#
# Six workers earned an HTTP 429 from Wikimedia about 2,000 pages into a run,
# and because the old `api_get` swallowed the failure the harvest carried on
# silently skipping pages — the yield fell from 8.5% to 1.5% and nothing said
# why. Raise this only if you are watching the skip counters at the end of the
# run, and expect a full namespace walk to take hours: that is what a polite
# client costs against an API that is free to use.
WORKERS = int(sys.argv[2]) if len(sys.argv) > 2 else 1


# Pages the run gave up on. Counted rather than shrugged off: a page that is
# skipped because the API refused us is not the same thing as a page that holds
# no recipe, and the old code could not tell the difference — it returned None
# for both and the caller `continue`d. A rate-limited run therefore looked
# exactly like a run over a stretch of non-recipe pages, and quietly harvested
# a fraction of the namespace while reporting success.
SKIPPED: dict[str, int] = {"rate_limited": 0, "error": 0}


def api_get(params: dict, retries: int = 5) -> dict | None:
    url = f"{WIKI}?{urllib.parse.urlencode(params)}"
    req = urllib.request.Request(url, headers={"User-Agent": "CookeryBuild/1.0 (recipe corpus)"})
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(req, timeout=30, context=SSL_CTX) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            if exc.code == 429:
                # Wikimedia says when to come back; obey it rather than guess.
                # This is somebody else's server and a 429 is them asking.
                wait = float(exc.headers.get("Retry-After") or 0) or 2.0 * (attempt + 1)
                if attempt + 1 == retries:
                    SKIPPED["rate_limited"] += 1
                    return None
                time.sleep(min(wait, 30) + attempt)
                continue
            if attempt + 1 == retries:
                SKIPPED["error"] += 1
                return None
            time.sleep(1.0 * (attempt + 1))
        except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError):
            if attempt + 1 == retries:
                SKIPPED["error"] += 1
                return None
            time.sleep(1.0 * (attempt + 1))
    SKIPPED["error"] += 1
    return None


def list_pages(limit: int) -> list[dict]:
    """Walk all pages in Wikibooks Cookbook namespace 102."""
    collected: list[dict] = []
    cont = ""
    while len(collected) < limit:
        params = {
            "action": "query", "list": "allpages", "apnamespace": "102",
            "aplimit": "500", "format": "json",
        }
        if cont:
            params["apcontinue"] = cont
        data = api_get(params)
        if not data:
            break
        pages = data.get("query", {}).get("allpages", [])
        if not pages:
            break
        for p in pages:
            collected.append({"id": f"wb:{p['pageid']}", "title": p["title"]})
            if len(collected) >= limit:
                return collected
        cont = data.get("continue", {}).get("apcontinue", "")
        if not cont:
            break
        print(f"  listed {len(collected)} pages…", flush=True)
    return collected


def _template_text(match) -> str:
    """Renders `{{convert|8|oz|g|abbr=on}}` as "8 oz".

    The old rule kept *every* argument, joined by the pipes they were separated
    by, so that template reached the corpus as the ingredient
    "8|oz|g|abbr=on wide egg noodles" — which is not a food, and which the
    pantry matcher then has to see through to find "egg noodles".

    What a reader wants is the value and its first unit. Named arguments
    (`abbr=on`, `disp=s`) are formatting directives and are dropped; the
    alternative units that follow the first are redundant once one is kept.
    """
    parts = [a.strip() for a in match.group(1).split("|")]
    name = parts[0].strip().lower() if parts else ""
    args = [a for a in parts[1:] if a and "=" not in a]
    # `{{frac|1|2}}` is one half and `{{frac|1|1|2}}` is one and a half. Joined
    # with spaces they read as "1 2 cup sugar", which is not a quantity.
    if name in ("frac", "fraction"):
        if len(args) >= 3:
            return f"{args[0]} {args[1]}/{args[2]}"
        if len(args) == 2:
            return f"{args[0]}/{args[1]}"
        return args[0] if args else ""
    return " ".join(args[:2])


def strip_wiki(s: str) -> str:
    """Strip wikitext links, templates, and formatting to plain text."""
    s = re.sub(r"\[\[([^\]|]+)(\|([^\]]+))?\]\]", lambda m: m.group(3) or m.group(1), s)
    # Innermost templates first, so a nested one resolves before its parent.
    for _ in range(3):
        s, n = re.subn(r"\{\{([^{}]+)\}\}", _template_text, s)
        if not n:
            break
    s = re.sub(r"\{\{[^}]*\}\}", "", s)
    s = re.sub(r"'''?" , "", s)
    s = re.sub(r"<[^>]+>", "", s)
    # Any pipe that survived was a template separator, not punctuation a cook
    # would write. Collapse it rather than leave "8|oz" in a shopping list.
    s = s.replace("|", " ")
    s = re.sub(r"\s+", " ", s)
    return s.strip()


def _split_name_measure(item: str):
    """Splits "Flour - 2 cups" into a name and a measure, or returns None.

    Requiring whitespace around the dash was not enough. A spaced dash also
    turns up as ordinary punctuation inside these lines — "3 - stew beef",
    "chopped into 3 - pieces", "puffed rice (kurmura/murmura - available in
    Indian groceries)" — and splitting there produced ingredients whose *name*
    was the bare number "3" with the food stranded in the measure column, which
    matches nothing in anybody's pantry.

    So the split has to look like a real one on both sides: a name that
    contains a letter, and a measure that begins with a quantity. Anything else
    keeps the line whole, which is always the safe answer — an over-long
    ingredient name still contains its food, a truncated one does not.
    """
    match = re.match(r"^(.*?)\s+[-\u2013\u2014]\s+(.+)$", item)
    if not match:
        return None
    name, measure = match.group(1).strip(), match.group(2).strip()
    if not any(c.isalpha() for c in name):
        return None
    if not measure[:1].isdigit() and measure[:1] not in "\u00bd\u2153\u00bc\u2155\u215b\u2154\u00be":
        return None
    return match


def parse_recipe(wikitext: str) -> dict | None:
    """Mirror of parseWikitextRecipe in the Worker."""
    sections: dict[str, list[str]] = {}
    current = "Intro"
    for line in wikitext.split("\n"):
        m = re.match(r"^={2,3}\s*([^=}]+?)\s*={2,3}$", line)
        if m:
            current = m.group(1).strip()
            sections.setdefault(current, [])
            continue
        sections.setdefault(current, []).append(line)

    def find_section(names: list[str]) -> list[str] | None:
        for n in names:
            for k in sections:
                if n.lower() in k.lower():
                    return sections[k]
        return None

    ing_lines = find_section(["Ingredients", "Ingredients list"]) or []
    ingredients: list[dict] = []
    for line in ing_lines:
        m = re.match(r"^[#*]\s*(.+)$", line)
        if m:
            item = strip_wiki(m.group(1))
            if not item or len(item) < 2:
                continue
            # Whitespace required on both sides of the separator.
            #
            # The old pattern was `\s*[\[-](.+)` — a character class of "[" or
            # "-", with the whitespace optional — so it split on the first
            # hyphen anywhere in the line. "3 cups all-purpose flour" was stored
            # as the ingredient "3 cups all" with a measure of "purpose flour",
            # and 472 rows in the corpus were cut mid-word that way. Cookbook
            # lines use a spaced dash as the name/measure separator; that is
            # what this matches and nothing else.
            mm = _split_name_measure(item)
            if mm:
                ingredients.append({
                    "position": len(ingredients) + 1,
                    "name": mm.group(1).strip(),
                    "measure": mm.group(2).strip(),
                })
            else:
                ingredients.append({
                    "position": len(ingredients) + 1, "name": item, "measure": ""
                })
        else:
            dl = re.match(r"^;\s*(.+?)\s*:\s*(.*)$", line)
            if dl:
                name = strip_wiki(dl.group(1))
                measure = strip_wiki(dl.group(2))
                if name and len(name) >= 2:
                    ingredients.append({
                        "position": len(ingredients) + 1, "name": name, "measure": measure
                    })
        if len(ingredients) >= 20:
            break

    method_lines = find_section(
        ["Method", "Instructions", "Steps", "Directions", "Procedure"]
    ) or []
    steps = []
    for l in method_lines:
        l = re.sub(r"^[#*]\s*", "", l)
        l = strip_wiki(l)
        if l and not l.startswith("==") and not l.startswith("{{") and len(l) > 2:
            steps.append(l)
    instructions = "\n".join(steps)

    # Both, not either.
    #
    # The old rule accepted a page with no ingredient list at all as long as it
    # had prose, and 113 such rows reached the corpus. They are unusable and
    # slightly unsafe: the app cannot rank a recipe with no ingredients, and
    # `DietaryScreen` falls back to screening the *title* alone — so a peanut
    # recipe whose title does not say "peanut" is cleared for a household with
    # a peanut allergy. A recipe needs a method and something to put in it.
    if not ingredients or len(instructions) < 40:
        return None
    return {"ingredients": ingredients, "instructions": instructions}


def fetch_wikitext(title: str) -> str | None:
    data = api_get({"action": "parse", "page": title, "prop": "wikitext", "format": "json"})
    if not data:
        return None
    return data.get("parse", {}).get("wikitext", {}).get("*")


def sql_str(v) -> str:
    if v is None:
        return "NULL"
    return "'" + str(v).replace("'", "''") + "'"


def write_chunks(recipes: list[dict]) -> tuple[int, int]:
    for f in OUT_DIR.glob("wikibooks_*.sql"):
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
                    "NULL", "NULL", sql_str("wikibooks"), sql_str("wikibooks"),
                )
            )
        stmts.append(f"INSERT OR REPLACE INTO recipes {cols} VALUES " + ",".join(vals) + ";")
    nfiles = 0
    for fi in range(0, len(stmts), STATEMENTS_PER_FILE):
        part = stmts[fi : fi + STATEMENTS_PER_FILE]
        (OUT_DIR / f"wikibooks_recipes_{fi // STATEMENTS_PER_FILE:03d}.sql").write_text(
            "\n".join(part)
        )
        nfiles += 1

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
    nfiles_i = 0
    for fi in range(0, len(stmts_i), ING_STATEMENTS_PER_FILE):
        part = stmts_i[fi : fi + ING_STATEMENTS_PER_FILE]
        (OUT_DIR / f"wikibooks_ingredients_{fi // ING_STATEMENTS_PER_FILE:03d}.sql").write_text(
            "\n".join(part)
        )
        nfiles_i += 1
    return nfiles, nfiles_i


def main() -> int:
    print(f"Listing Wikibooks Cookbook pages (limit {PAGE_LIMIT})…", flush=True)
    pages = list_pages(PAGE_LIMIT)
    print(f"Found {len(pages)} pages in namespace 102\n", flush=True)

    # Fetched concurrently. Each `action=parse` costs a fresh TLS handshake plus
    # one to three seconds of MediaWiki render time, so walking 5,500 pages one
    # at a time is a three-hour job for what is a few minutes of actual work.
    # WORKERS is deliberately modest and the User-Agent identifies the client,
    # which is what Wikimedia's API etiquette asks for.
    recipes: list[dict] = []
    categories: dict[str, int] = {}
    done = 0

    def harvest(page: dict) -> dict | None:
        wikitext = fetch_wikitext(page["title"])
        if not wikitext:
            return None
        parsed = parse_recipe(wikitext)
        if not parsed:
            return None
        name = re.sub(r"^Cookbook:Recipe:", "", page["title"], flags=re.I)
        name = re.sub(r"^Cookbook:", "", name, flags=re.I).replace("_", " ").strip()
        if not name:
            return None
        return {
            "id": page["id"],
            "name": name,
            "category": classify(name, [i["name"] for i in parsed["ingredients"]]),
            "instructions": parsed["instructions"],
            "ingredients": parsed["ingredients"][:20],
        }

    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        for result in pool.map(harvest, pages):
            done += 1
            if result:
                recipes.append(result)
                categories[result["category"]] = categories.get(result["category"], 0) + 1
            if done % 200 == 0:
                print(f"  processed {done}/{len(pages)} ({len(recipes)} recipes)", flush=True)

    print(f"\nParsed {len(recipes)} recipes", flush=True)
    skipped = SKIPPED["rate_limited"] + SKIPPED["error"]
    if skipped:
        print(
            f"!! {skipped} pages were skipped without being read "
            f"({SKIPPED['rate_limited']} rate-limited, {SKIPPED['error']} other errors).\n"
            f"!! This harvest is INCOMPLETE. Lower WORKERS and re-run before loading it.",
            flush=True,
        )
    print("Categories:", json.dumps(categories, indent=2), flush=True)
    nr, ni = write_chunks(recipes)
    total_ing = sum(len(r["ingredients"]) for r in recipes)
    print(f"Wrote {nr} recipe files and {ni} ingredient files ({total_ing} ingredient rows)")
    print(f"Output: {OUT_DIR}/wikibooks_*.sql")
    return 0


if __name__ == "__main__":
    sys.exit(main())
