#!/usr/bin/env python3
"""Download public-domain cookbooks from Project Gutenberg and emit batched SQL
for Cloudflare D1.

Antique cookbooks are written as *prose*: an ALL-CAPS title on its own line
followed by a paragraph that weaves ingredients into the instructions, e.g.

    BOSTON ROAST

    Mash one pound of cooked kidney beans and put them through a food
    chopper, add one-half pound of grated cheese, salt and red pepper to
    taste and sufficient bread crumbs...

So the parser detects titles, captures the prose body as instructions, and
extracts ingredients from quantity phrases ("one pound of X", "two cups of Y")
inside that prose. Word-numbers ("one-half") are converted to digits.

Output (in /tmp/d1_chunks):
  gutenberg_recipes_NN.sql
  gutenberg_ingredients_NN.sql

Load into D1:
  for f in /tmp/d1_chunks/gutenberg_*.sql; do
    wrangler d1 execute pantry-recipes --remote --file="$f"
  done

Find more books:  python3 scripts/find_gutenberg_cookbooks.py
"""
from __future__ import annotations

import re
import ssl
import sys
import time
import urllib.error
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

RECIPES_PER_STATEMENT = 10
STATEMENTS_PER_FILE = 6
INGREDIENTS_PER_STATEMENT = 60
ING_STATEMENTS_PER_FILE = 40

# Verified public-domain cookbooks (IDs from find_gutenberg_cookbooks.py).
# Non-recipe titles that merely match the keyword filter — taxidermy, insect
# collecting, paper painting, embalming, food history essays — are excluded.
BOOKS = [
    # Tried and rejected: 43278, 52551, 65303, 65572, 66136, 67482, 68137,
    # 68983, 69519, 69876, 73560, 78314, 78839. All are genuine cookbooks,
    # but `parse_book` cannot find recipe boundaries in their typesetting and
    # returns chapter headings instead — "Locust Legs", "Page", "Pope",
    # "Rules For Measuring" — each with a 2,500-character blob of prose
    # attached. Twenty-five rows of that is worse than nothing in a corpus
    # the app ranks and screens for allergens, so they stay out until the
    # parser can read them. A book yielding fewer than ~10 recipes is the
    # signal to check by hand before adding it.
    # Added after re-running scripts/find_gutenberg_cookbooks.py against the
    # 79,190-entry catalogue. That search matches any title containing
    # "recipe" or "cook", which also returns dye manuals, a taxidermy
    # guide, a plague pamphlet and a book about a woman named Canning - so
    # these are the hand-checked food ones, not the raw search output.
    (66069, "Choice Recipes and Menus Using Canned Foods"),
    (68909, "The Auxiliary Cook Book"),
    (69334, "High-Class Cookery Made Easy"),
    (69364, "A Little Girl's Cookery Book"),
    (69812, "Practical Vegetarian Cookery"),
    (71395, "A Guide to Modern Cookery"),
    (71687, "The Art and Mystery of Curing, Preserving and Potting"),
    (72482, "Modern Cookery for Private Families"),
    (77698, "Molly Gavin's Own Cookbook"),
    (77733, "The Progress Meatless Cook Book"),
    (12350, "The International Jewish Cook Book"),
    (13923, "The Whitehouse Cookbook"),
    (6745, "Miss Parloa's New Cook Book"),
    (9624, "Directions for Cookery"),
    (12815, "American Cookery"),
    (8542, "Things Mother Used to Make"),
    (1084, "Recipes Tried and True"),
    (10072, "English Housewifry"),
    (13177, "Chocolate and Cocoa Recipes"),
    (9101, "Domestic Cookery"),
    (6677, "Seventy-Five Receipts for Pastry, Cakes and Sweetmeats"),
    (12238, "Science in the Kitchen"),
    (7223, "The Belgian Cookbook"),
    (6385, "Simple Italian Cookery"),
    (930, "The Cook's Decameron"),
    (19775, "Vaughan's Vegetable Cook Book"),
    (21826, "My Pet Recipes, Tried and True"),
    (22114, "A Plain Cookery Book for the Working Classes"),
    (22790, "The Accomplisht Cook"),
    (22829, "No Animal Food; with Vegetable Recipes"),
    (24387, "The Community Cook Book"),
    (24407, "The Italian Cook Book"),
    (26005, "Armour's Monthly Cook Book"),
    (26032, "American Cookery, November 1921"),
    (26209, "The Golden Age Cook Book"),
    (26311, "Choice Cookery"),
    (26323, "The Suffrage Cook Book"),
    (26374, "The Cookery Blue Book"),
    (28452, "The American Housewife"),
    (29084, "The Cook and Housekeeper's Dictionary"),
    (29232, "The Lady's Own Cookery Book"),
    (29728, "Cookery and Dining in Imperial Rome"),
    (30121, "The Art of Confectionary"),
    (30293, "The Candy Maker's Guide"),
    (30897, "A Little Housekeeping Book for a Little Girl"),
    (31102, "Stevenson Memorial Cook Book"),
    (31605, "The Cooking Manual"),
    (33246, "Civic League Cook Book"),
    (33974, "Candy-Making Revolutionized"),
    (34185, "Recipes for Eatmor Fresh Cranberries"),
    (34822, "The Century Cook Book"),
    (34837, "Domestic French Cookery"),
    (35567, "Lectures on Domestic Economy and Cookery"),
    (35646, "Hand-Book of Practical Cookery"),
    (36689, "The New England Cook Book"),
    (37444, "Cookery for Little Girls"),
    (37680, "The Myrtle Reed Cook Book"),
    (38193, "New Royal Cook Book"),
    (38215, "The Mary Frances Cook Book"),
    (38615, "Quantity Cookery"),
    (38823, "Clayton's Quaker Cook-Book"),
    (39550, "The Hotel St. Francis Cook Book"),
    (39586, "California Mexican-Spanish Cook Book"),
    (40943, "Miss Leslie's New Cookery Book"),
    (41352, "The Art of Cookery Made Easy and Refined"),
    (41406, "Paper-bag Cookery"),
    (42154, "Miss Leslie's Lady's New Receipt-Book"),
    (42450, "Housekeeping in Old Virginia"),
    (42631, "Friendship Club Cook Book"),
    (42868, "A Thousand Ways to Please a Husband"),
    (42955, "Standard Paper-Bag Cookery"),
    (43468, "The Laurel Health Cookery"),
    (43879, "Substitutes for Flesh Foods: Vegetarian Cook Book"),
    (43912, "Practical Italian Recipes for American Kitchens"),
    (44848, "A Little Preserving Book for a Little Girl"),
    (44915, "Margaret Brown's French Cookery Book"),
    (44947, "Allied Cookery: British, French, Italian, Belgian, Russian"),
    (45572, "The National Cook Book"),
    (47444, "The Gastronomic Regenerator"),
    (48695, "The Stag Cook Book"),
    (49155, "Marion Harland's Cookery for Beginners"),
    (49707, "The Sure to Rise Cookery Book"),
    (49797, "Book of American Baking"),
    (50191, "Mrs. Beeton's Dictionary of Every-Day Cookery"),
    (52800, "Lowney's Cook Book"),
    (52815, "The Philadelphia Housewife"),
    (53525, "A Handbook of Fish Cookery"),
    (53627, "The Bread and Biscuit Baker's Assistant"),
    (54039, "Fast-Day Cookery; or, Meals without Meat"),
    (54138, "Camp Cookery"),
    (54965, "Miss Beecher's Domestic Receipt Book"),
    (55314, "The English Housekeeper"),
    (55555, "The Golden Rule Cook Book: 600 Meatless Recipes"),
    (55705, "Canoe and Camp Cookery"),
    (58621, "War-Time Breads and Cakes"),
    # --- International / regional cuisines (from find_cuisine_books.py) ---
    (10011, "365 Foreign Dishes"),
    (10520, "The Compleat Cook"),
    (12327, "The Jewish Manual"),
    (13493, "The American Frugal Housewife"),
    (13545, "Mary at the Farm (Pennsylvania German)"),
    (26558, "Pennsylvania Dutch Cooking"),
    (29970, "Twenty-four Little French Dinners"),
    (45348, "French Dishes for American Tables"),
    (54045, "The Economical Jewish Cook"),
    (62655, "Recipes from American National"),
    (63670, "50 Ways to Use Sour Cream"),
    (63883, "The Art of German Cooking and Baking"),
    (65793, "International Harvester Refrigerator Recipes"),
    (68235, "One Hundred & One Mexican Dishes"),
    (69370, "Leaves from Our Tuscan Kitchen"),
    (74369, "Chinese Cook Book"),
    (75027, "La Cuisine Creole"),
    (76573, "Chinese Recipes"),
    (9464, "Bohemian San Francisco"),
    (4219, "The Art of Living in Australia"),
    # --- Second sweep of the catalog (105 -> 143 books) ---
    (65061, "The Boston Cooking-School Cook Book"),
    (64459, "Marion Harland's Complete Cook Book"),
    (60025, "Miss Leslie's Complete Cookery"),
    (60285, "The Delmonico Cook Book"),
    (9935, "Woman's Institute Library of Cookery, Vol 1"),
    (9936, "Woman's Institute Library of Cookery, Vol 2"),
    (9937, "Woman's Institute Library of Cookery, Vol 3"),
    (9938, "Woman's Institute Library of Cookery, Vol 4"),
    (9939, "Woman's Institute Library of Cookery, Vol 5"),
    (1979, "The Perdue Chicken Cookbook"),
    (6703, "Favorite Dishes"),
    (10632, "The Healthy Life Cook Book"),
    (11067, "Reform Cookery Book"),
    (12069, "Joe Tilden's Recipes for Epicures"),
    (13669, "The New Dr. Price Cookbook"),
    (13775, "Every Step in Canning"),
    (13887, "Dr. Allinson's Cookery Book"),
    (14377, "The Queen-like Closet"),
    (14594, "Cassell's Vegetarian Cookery"),
    (15360, "The Easiest Way in Housekeeping and Cooking"),
    (16514, "A Little Cook Book for a Little Girl"),
    (17438, "Mrs. Wilson's Cook Book"),
    (51542, "The Just-Wed Cook Book"),
    (58948, "Flint Hills Cook Book"),
    (59589, "10 Luscious New Cakes"),
    (59977, "Canning, Freezing, Storing Garden Produce"),
    (60163, "Culinary Chemistry"),
    (60598, "The Fireless Cook Book"),
    (61185, "Common-Sense Papers on Cookery"),
    (62188, "Betty Crocker's Frosting Secrets"),
    (62230, "Kitchen Tested Recipes from Canned Foods"),
    (62345, "Collectors' Items: Spice Islands"),
    (62804, "Let's Cook Meat"),
    (62819, "Successful Baking for Flavor and Texture"),
    (62838, "Lamb: Preserving and Cooking on the Farm"),
    (62841, "Betty Crocker's Bisquick Cook Book"),
    (62848, "Beef: Preserving and Cooking on the Farm"),
    (62859, "Pork: Preserving and Cooking on the Farm"),
    (63004, "10 Cakes Husbands Like Best"),
    (63056, "Home Canning of Meat and Poultry"),
    (64685, "Secrets of Making Frozen Desserts at Home"),
    (64703, "Tested Recipes: Waterless Cooking"),
    (65250, "Recipes Used in the Cooking Schools, U.S. Army"),
]

# Cuisine tag per book, written to the recipe's `area` column so the app can
# show and filter by cuisine the way it does for TheMealDB's strArea.
CUISINE_BY_BOOK = {
    12350: "Jewish", 12327: "Jewish", 54045: "Jewish",
    6385: "Italian", 24407: "Italian", 43912: "Italian", 69370: "Italian",
    930: "Italian",
    34837: "French", 44915: "French", 29970: "French", 45348: "French",
    47444: "French",
    74369: "Chinese", 76573: "Chinese",
    39586: "Mexican", 68235: "Mexican",
    63883: "German", 13545: "German", 26558: "German",
    7223: "Belgian",
    75027: "Creole",
    4219: "Australian",
    10520: "British", 10072: "British", 55314: "British", 22114: "British",
    22790: "British", 29232: "British", 41352: "British", 50191: "British",
    53627: "British", 54039: "British", 35567: "British",
    29728: "Roman",
    44947: "Allied (British/French/Italian/Belgian/Russian)",
    10011: "International", 65793: "International",
    12815: "American", 13493: "American", 28452: "American", 36689: "American",
    42450: "American", 49797: "American", 52815: "American", 62655: "American",
    38823: "American", 9464: "American",
}

WORD_NUMBERS = {
    "one": 1.0, "two": 2.0, "three": 3.0, "four": 4.0, "five": 5.0,
    "six": 6.0, "seven": 7.0, "eight": 8.0, "nine": 9.0, "ten": 10.0,
    "eleven": 11.0, "twelve": 12.0, "a": 1.0, "an": 1.0, "half": 0.5,
    "quarter": 0.25, "third": 0.3333,
}
FRACTION_WORDS = {
    "half": 0.5, "quarter": 0.25, "third": 0.3333, "fourth": 0.25,
    "eighth": 0.125, "sixteenth": 0.0625, "quarters": 0.25, "thirds": 0.3333,
}
# Numbers and durations that signal the end of an ingredient name.
TIME_WORDS = {
    "twenty", "thirty", "forty", "fifty", "sixty", "fifteen", "ten", "five",
    "minute", "minutes", "hour", "hours", "second", "seconds", "day", "days",
}
UNITS = (
    "pounds?|lbs?|ounces?|oz|cups?|tablespoonfuls?|tablespoons?|tbsp|"
    "teaspoonfuls?|teaspoons?|tsp|quarts?|pints?|gills?|gallons?|"
    "saltspoons?|dessertspoons?|wineglass(?:es|fuls?)?|"
    "cupfuls?|spoonfuls?|dashes|pinch(?:es)?|slices?|sprigs?|"
    "cloves?|sticks?|heads?|bunch(?:es)?|stalks?|sheets?|drops?|grains?"
)
# Words that end an ingredient name — verbs and connectives.
STOP_WORDS = {
    "and", "then", "add", "put", "boil", "mix", "stir", "pour", "bake",
    "serve", "cook", "with", "into", "over", "until", "when", "if", "for",
    "or", "in", "on", "to", "the", "this", "that", "which", "after",
    "before", "let", "set", "place", "remove", "drain", "cover", "beat",
    "cut", "chop", "roll", "spread", "lay", "take", "make", "turn", "keep",
}


def fetch_book(book_id: int) -> str | None:
    for url in [
        f"https://www.gutenberg.org/cache/epub/{book_id}/pg{book_id}.txt",
        f"https://www.gutenberg.org/files/{book_id}/{book_id}-0.txt",
        f"https://www.gutenberg.org/files/{book_id}/{book_id}.txt",
    ]:
        req = urllib.request.Request(url, headers={"User-Agent": "CookeryBuild/1.0"})
        try:
            with urllib.request.urlopen(req, timeout=60, context=SSL_CTX) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except (urllib.error.URLError, TimeoutError, OSError):
            continue
    return None


def strip_gutenberg_boilerplate(text: str) -> str:
    m = re.search(r"\*\*\*\s*START OF.*?\*\*\*", text, re.IGNORECASE)
    if m:
        text = text[m.end():]
    m = re.search(r"\*\*\*\s*END OF.*?\*\*\*", text, re.IGNORECASE)
    if m:
        text = text[: m.start()]
    return text.strip()


def parse_amount(raw: str) -> str:
    """Convert a word-number phrase to a compact numeric string.

    "one" -> "1", "one-half" -> "0.5", "two and one-half" -> "2.5", "3" -> "3"
    """
    raw = raw.strip().lower().replace("—", " ").replace("--", " ")
    if re.fullmatch(r"[\d./]+", raw):
        return raw
    # "one-half", "three-quarters"
    m = re.fullmatch(r"([a-z]+)[-\s]+([a-z]+)", raw)
    if m:
        whole, frac = m.group(1), m.group(2)
        if frac in FRACTION_WORDS and whole in WORD_NUMBERS:
            val = WORD_NUMBERS[whole] * FRACTION_WORDS[frac]
            # "one-half" = 0.5, "three-quarters" = 0.75
            return f"{val:g}"
        if whole in WORD_NUMBERS and frac in WORD_NUMBERS:
            return f"{WORD_NUMBERS[whole] + WORD_NUMBERS[frac]:g}"
    if raw in WORD_NUMBERS:
        return f"{WORD_NUMBERS[raw]:g}"
    return raw


def clean_ingredient_name(raw: str) -> str:
    """Trim an ingredient phrase to its core noun phrase."""
    words = re.split(r"[\s]+", raw.strip().lower())
    out: list[str] = []
    for w in words:
        stripped = w.strip(".,;:()\"'")
        if not stripped:
            break
        if out and stripped in STOP_WORDS:
            break
        # A number word starts the next clause ("asparagus twenty minutes")
        if out and (stripped in WORD_NUMBERS or stripped in TIME_WORDS
                    or re.fullmatch(r"\d+", stripped)):
            break
        out.append(stripped)
        if len(out) >= 4:
            break
    name = " ".join(out).strip(".,;: ")
    return name


# Countable foods that appear without a unit ("four eggs", "two onions").
# A whitelist keeps prose nouns like "food chopper" and "moderate oven" out.
COUNTABLE_FOODS = (
    "eggs?|onions?|apples?|lemons?|limes?|oranges?|potatoes|tomatoes|carrots?|"
    "bananas?|peaches|pears?|plums?|cloves?|shallots?|leeks?|cucumbers?|"
    "peppers?|chickens?|ducks?|herrings?|anchovies|sardines?|oysters?|"
    "bay leaves|egg yolks?|egg whites?|yolks?|whites?|biscuits?|crackers?|"
    "almonds?|walnuts?|chestnuts?|raisins?|figs?|dates?|prunes?|"
    "mushrooms?|turnips?|parsnips?|beets?|radishes|cabbages?|cauliflowers?"
)

# Words that never stand alone as an ingredient name.
NON_FOOD_NAMES = {
    "and one-half", "and one", "moderate oven", "food chopper", "hot oven",
    "slow oven", "quick oven", "large ball", "small ball", "ball", "time",
    "times", "hour", "hours", "minute", "minutes", "day", "days", "inch",
    "inches", "layer", "layers", "piece", "pieces", "quantity", "size",
    "person", "persons", "people", "way", "ways", "part", "parts",
}


def extract_ingredients(prose: str) -> list[dict]:
    """Pull ingredient phrases out of prose recipe text."""
    ingredients: list[dict] = []
    seen: set[str] = set()

    amount_pat = (
        r"(\d+(?:[./]\d+)?|[a-z]+(?:[-\s]+(?:half|quarter|quarters|third|thirds|fourth|eighth))?)"
    )
    # Ingredient name: up to 4 words, refusing to cross a connective so one
    # match doesn't swallow the next ingredient in the sentence.
    name_pat = (
        r"([a-z][a-z\-]*(?:\s+(?!and\b|then\b|with\b|to\b|for\b|in\b|on\b|or\b|"
        r"until\b|of\b|the\b|a\b|an\b|into\b|over\b)[a-z][a-z\-]*){0,3})"
    )

    # Pattern A: <amount> <unit> of <ingredient>
    pat_a = re.compile(rf"\b{amount_pat}\s+({UNITS})\s+of\s+{name_pat}", re.IGNORECASE)
    for m in pat_a.finditer(prose):
        amount = parse_amount(m.group(1))
        unit = m.group(2).lower().rstrip(".")
        name = clean_ingredient_name(m.group(3))
        if not name or len(name) < 3 or name in seen or name in NON_FOOD_NAMES:
            continue
        seen.add(name)
        ingredients.append({
            "position": len(ingredients) + 1,
            "name": name,
            "measure": f"{amount} {unit}".strip(),
        })
        if len(ingredients) >= 20:
            return ingredients

    # Pattern B: <amount> <countable food> — "four eggs", "two onions".
    # The amount must be an actual number word or digit, otherwise the regex
    # latches onto whatever word precedes the food ("beat UP four eggs").
    number_words = "|".join(sorted(WORD_NUMBERS, key=len, reverse=True))
    strict_amount = rf"(\d+(?:[./]\d+)?|(?:{number_words})(?:[-\s]+(?:half|quarter|quarters|third|thirds|fourth|eighth))?)"
    pat_b = re.compile(
        rf"\b{strict_amount}\s+((?:[a-z]+\s+)?(?:{COUNTABLE_FOODS}))\b", re.IGNORECASE
    )
    for m in pat_b.finditer(prose):
        raw_amount = m.group(1).lower()
        base = raw_amount.split("-")[0].split()[0]
        if base not in WORD_NUMBERS and not re.fullmatch(r"[\d./]+", raw_amount):
            continue
        name = clean_ingredient_name(m.group(2))
        if not name or len(name) < 3 or name in seen or name in NON_FOOD_NAMES:
            continue
        if re.match(rf"^({UNITS})\b", name, re.IGNORECASE):
            continue
        seen.add(name)
        ingredients.append({
            "position": len(ingredients) + 1,
            "name": name,
            "measure": parse_amount(raw_amount),
        })
        if len(ingredients) >= 20:
            break
    return ingredients


def clean_title(raw: str) -> str | None:
    """Normalize a recipe title, or return None when it isn't a real recipe name.

    Antique texts wrap headings in '=' markers, number them ("60. Chickens
    Surprise"), and use parenthetical cross-references ("(For Eggs, Chicken,
    Etc.)") that are section labels rather than dishes.
    """
    s = raw.strip()
    s = s.strip("=").strip()          # =Boiled Chicken= -> Boiled Chicken
    s = re.sub(r"^\d+[.)]\s*", "", s)  # 60. Chickens Surprise -> Chickens Surprise
    s = re.sub(r"^No\.\s*\d+[.)]?\s*", "", s, flags=re.I)
    s = s.strip(" .*-—_")
    if not s:
        return None
    # Cross-reference headers, not dishes.
    if s.startswith("(") or s.lower().startswith("for "):
        return None
    if re.fullmatch(r"[\W\d]+", s):
        return None
    if len([c for c in s if c.isalpha()]) < 3:
        return None
    # Index/table-of-contents entries carry trailing page numbers
    # ("Vegetables, 191" / "Soups 12, 45"). They are not recipes.
    if re.search(r",\s*\d{1,4}\s*$", s) or re.search(r"\s\d{1,4}(,\s*\d{1,4})*\s*$", s):
        return None
    return s.title()


def is_title_line(line: str) -> bool:
    """A recipe title: short, ALL CAPS, mostly letters, not a chapter header."""
    s = line.strip().strip("=").strip()
    if not (3 <= len(s) <= 70):
        return False
    letters = [c for c in s if c.isalpha()]
    if len(letters) < 3:
        return False
    if not all(c.isupper() for c in letters):
        return False
    if len(s.split()) > 9:
        return False
    upper = s.upper()
    for bad in ("CHAPTER", "CONTENTS", "INDEX", "PREFACE", "APPENDIX",
                "ILLUSTRATION", "FOOTNOTE", "TRANSCRIBER", "PROJECT GUTENBERG",
                "SECTION", "PART ", "BOOK ", "TABLE OF", "COPYRIGHT",
                "PUBLISHED", "PRINTED", "EDITION", "VOLUME"):
        if bad in upper:
            return False
    if s.strip(".").isdigit():
        return False
    return True


def parse_book(text: str) -> list[dict]:
    """Extract prose recipes: ALL-CAPS title followed by a prose body."""
    recipes: list[dict] = []
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        if not is_title_line(lines[i]):
            i += 1
            continue
        title = clean_title(lines[i])
        if not title:
            i += 1
            continue
        i += 1
        # Collect body until the next title or a long run of blanks
        body: list[str] = []
        blanks = 0
        while i < len(lines):
            ln = lines[i]
            if is_title_line(ln):
                break
            if not ln.strip():
                blanks += 1
                # Two blank lines after some body usually ends the recipe
                if blanks >= 2 and body:
                    break
                i += 1
                continue
            blanks = 0
            body.append(ln.strip())
            i += 1
            if len(body) > 60:
                break
        prose = " ".join(body).strip()
        prose = re.sub(r"\s+", " ", prose)
        if len(prose) < 80:
            continue
        ingredients = extract_ingredients(prose)
        if len(ingredients) < 2:
            continue
        recipes.append({
            "name": strip_recipe_number(title), "instructions": prose,
            "ingredients": ingredients,
        })
    return recipes


def strip_recipe_number(title: str) -> str:
    """Drops a leading recipe number: "1005—Eperlans Grilles" -> "Eperlans Grilles".

    Escoffier and several of the older books number every recipe, and the number
    is part of the heading the parser reads. It is meaningless as a name in the
    app: it reads badly, and it sorts every one of Escoffier's 800 recipes into
    a numeric block.

    Deliberately narrow. Only an em or en dash immediately after digits counts,
    because "1-2-3-4 Sheet Cake" is a real name and a looser rule ate it.
    """
    return re.sub(r"^\s*\d{1,5}\s*[\u2014\u2013]\s*", "", title).strip() or title


def sql_str(v) -> str:
    if v is None:
        return "NULL"
    return "'" + str(v).replace("'", "''") + "'"


def write_chunks(recipes: list[dict]) -> tuple[int, int]:
    for f in OUT_DIR.glob("gutenberg_*.sql"):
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
                    sql_str(r.get("area", "")), sql_str(r["instructions"][:2500]),
                    "NULL", "NULL", sql_str(r["tags"]), sql_str("gutenberg"),
                )
            )
        stmts.append(f"INSERT OR REPLACE INTO recipes {cols} VALUES " + ",".join(vals) + ";")
    nr = 0
    for fi in range(0, len(stmts), STATEMENTS_PER_FILE):
        (OUT_DIR / f"gutenberg_recipes_{fi // STATEMENTS_PER_FILE:03d}.sql").write_text(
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
        (OUT_DIR / f"gutenberg_ingredients_{fi // ING_STATEMENTS_PER_FILE:03d}.sql").write_text(
            "\n".join(stmts_i[fi : fi + ING_STATEMENTS_PER_FILE])
        )
        ni += 1
    return nr, ni


def short_book_label(title: str) -> str:
    """A compact book name for disambiguating repeated dish titles."""
    t = re.sub(r"^(The|A|An)\s+", "", title).strip()
    t = re.split(r"[:;(]", t)[0].strip()
    words = t.split()
    return " ".join(words[:3])[:28]


def main() -> int:
    # `--only 123,456` restricts the run to those book ids. Adding a handful of
    # cookbooks should not re-download and re-parse the 161 already loaded;
    # every id is stable (`gut:<book>:<n>`) so a partial run merges cleanly.
    only: set[int] = set()
    for arg in sys.argv[1:]:
        if arg.startswith("--only"):
            value = arg.split("=", 1)[1] if "=" in arg else sys.argv[sys.argv.index(arg) + 1]
            only = {int(x) for x in value.replace(",", " ").split()}
    books = [(b, t) for b, t in BOOKS if not only or b in only]
    print(f"Loading {len(books)} of {len(BOOKS)} books", flush=True)

    all_recipes: list[dict] = []
    categories: dict[str, int] = {}
    cuisines: dict[str, int] = {}
    # Variations of the same dish across different cookbooks are kept on
    # purpose. Only the *display name* is disambiguated on collision, so the
    # user sees "Roast Chicken" and "Roast Chicken (Miss Parloa's)" rather than
    # ten identical rows.
    name_counts: dict[str, int] = {}
    # Within one book the same title twice is a parser artifact, not a variation.
    per_book_seen: set[tuple[int, str]] = set()

    for book_id, title in books:
        print(f"  [{book_id}] {title}…", flush=True)
        raw = fetch_book(book_id)
        if not raw:
            print("      ! download failed, skipping", flush=True)
            continue
        text = strip_gutenberg_boilerplate(raw)
        recipes = parse_book(text)
        area = CUISINE_BY_BOOK.get(book_id, "")
        kept = 0
        for idx, r in enumerate(recipes):
            key = r["name"].lower()
            if (book_id, key) in per_book_seen:
                continue
            per_book_seen.add((book_id, key))

            display_name = r["name"]
            seen_before = name_counts.get(key, 0)
            name_counts[key] = seen_before + 1
            if seen_before:
                display_name = f"{r['name']} ({short_book_label(title)})"

            ing_names = [i["name"] for i in r["ingredients"]]
            category = classify(r["name"], ing_names)
            categories[category] = categories.get(category, 0) + 1
            if area:
                cuisines[area] = cuisines.get(area, 0) + 1
            all_recipes.append({
                "id": f"gut:{book_id}:{idx + 1}",
                "name": display_name[:120],
                "category": category,
                "area": area,
                "instructions": r["instructions"],
                "tags": f"gutenberg,{book_id}",
                "ingredients": r["ingredients"][:20],
            })
            kept += 1
        print(f"      parsed {len(recipes)}, kept {kept}", flush=True)
        time.sleep(0.5)

    print(f"\nTotal Gutenberg recipes: {len(all_recipes)}", flush=True)
    variations = sum(1 for n in name_counts.values() if n > 1)
    print(f"Dishes with multiple variations kept: {variations}")
    if categories:
        print("Categories:")
        for c, n in sorted(categories.items(), key=lambda x: -x[1]):
            print(f"  {c:<12} {n}")
    if cuisines:
        print("Cuisines (area):")
        for c, n in sorted(cuisines.items(), key=lambda x: -x[1]):
            print(f"  {c:<45} {n}")
    nr, ni = write_chunks(all_recipes)
    total_ing = sum(len(r["ingredients"]) for r in all_recipes)
    print(f"\nWrote {nr} recipe files, {ni} ingredient files ({total_ing} ingredient rows)")
    print(f"Output: {OUT_DIR}/gutenberg_*.sql")
    return 0


if __name__ == "__main__":
    sys.exit(main())
