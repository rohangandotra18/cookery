# Cookery

An iOS app that photographs your shelves, keeps a pantry, and cooks from what you actually have.

Scanning is **server-side**, and it works by **reading the label rather than guessing the product**. A photo goes to Cookery's own Cloudflare Worker, a vision model reads the words printed on each package, and those words are matched against a grocery database of real products — brands, sizes and barcodes — to name them. "Read `HORIZON ORGANIC / Organic Whole Milk / 1 GAL`" is a thing a vision model does well; "this is whole milk, filed under dairy" is a thing it does adequately, inconsistently, and with a different vocabulary every run. Moving the naming from the model's judgement to a database lookup is what makes the same jar photographed twice land on the same pantry row.

```bash
curl -X POST -H 'Content-Type: image/jpeg' -H "Authorization: Bearer $SESSION_TOKEN" \
  --data-binary @shelf.jpg "https://<your-worker>.workers.dev/scan?mode=shelf"
```

Photo and receipt scans need a signed-in account and are limited per day: 40 for each account and 300 in total. Change the limits with `MAX_SCANS_PER_DAY` and `MAX_SCANS_PER_DAY_TOTAL` in [`server/worker/src/scan.js`](server/worker/src/scan.js).

Barcodes are still read on the phone, deliberately: a symbology that passes its own check digit is exact, instant and works with no signal.

## Architecture

One Cloudflare Worker, one D1 database, one iOS app.

| Piece | What it holds |
| --- | --- |
| `recipes`, `categories`, `recipe_categories` | 144k recipes across six category facets, full-text searchable |
| `users`, `identities`, `sessions`, `email_tokens` | Accounts: Sign in with Apple, Google, and email/password, all confirming their address |
| `ratings`, `rating_aspects` | Public scores, plus what people liked and didn't as countable aspects |
| `user_taste`, `taste_groups`, `user_groups`, `group_recipe_scores` | Taste vectors and the clusters over them |
| `households`, `household_members`, `plan_entries`, `plan_proposals` | Shared meal plans and the two planning tiers |
| `grocery_categories`, `grocery_items`, `grocery_products`, `label_matches` | The grocery database scanning matches label text against |
| `usda_foods` | Manufacturer-submitted label text — ingredients, serving sizes — keyed by canonical GTIN |
| `recipe_imports` | Recipes shared in from a social link |

Full schema in [`server/worker/schema.sql`](server/worker/schema.sql); the API surface is listed at the top of [`server/worker/src/index.js`](server/worker/src/index.js).

## What it does

1. **Shelf scan** — point at a shelf, a fridge or a bag of shopping and tap the shutter. The tap flashes, the screen freezes on the exact frame being read with a sweep moving over it, and the answer comes back drawn on that frame: a labelled box on each recognised item where the model saw it — solid when it is sure, dashed when the row deserves a look — held for a beat before the viewfinder returns. The Worker grounds each name with the vision model's detection head, so the boxes are where the model *found* the product, not decoration. Found items also accumulate as chips over the viewfinder; overlapping shots merge rather than duplicating, then tap Add. Names the model was confident about arrive pre-ticked in the review list; guesses are listed unticked rather than dropped, because by then the shelf is no longer in front of the camera.
2. **Grocery store + location** — Settings stores your shop. Scanning and receipts prefer that store’s brands.
3. **Recipes, as a database** — one tab, three sections in the order you use them: this week's plan, then what you saved, then Explore. Explore browses 144,000 recipes across six category axes that compose — dish, cuisine, diet, method, time, occasion — so "vegan, Thai, under 30 minutes" is one query rather than three screens. Sorting includes a "best rated" that weighs how many people rated a recipe, so one five-star rating does not outrank two hundred four-star ones. Paging is keyset, so page 40 costs what page 1 costs. Explore is never gated on the pantry — an empty pantry used to produce an empty Cook tab, so a fresh install showed nothing to cook at the moment it most needed to. "From your pantry" is a filter over it, ranked so the answer is "what can I cook tonight" rather than "what do I own most of": salt and water do not count towards whether a dish is cookable, being one or two items short is "Almost" however long the list is, and a dish that uses three things about to go off outranks one that uses one. Star a recipe and the whole thing is kept on the phone. On a recipe you can change people and convert the list to grams using density.
4. **Barcode / receipt / type** — packaged goods, grocery receipts, or a name. Receipts are read on the phone (Vision OCR) and the rows sent as text to the same endpoint in `mode=receipt`, where a language model expands the till abbreviations (`GV WHL MLK GAL` → whole milk). Barcode stays on the phone. The NFC route was removed: grocery packaging does not carry NFC tags, so it was a row in the list that could only ever fail.
5. **Who's eating** — a first-launch wizard asks household size, diets, and per-person allergies. Recipes containing anyone's allergen are hidden everywhere; diet clashes get an overridable badge. All editable in Settings.
6. **Meal planning, your way** — inside the Recipes tab rather than a tab of its own, because choosing a dish and reading it are one task. Plan by day of the week or as a flat list, whichever you picked during setup. Plans persist; "Build from pantry" auto-fills as a starting point you can edit.
7. **Grocery list** — what the planned meals need that the pantry lacks, grouped by supermarket aisle with amounts scaled to each meal's servings. Add your own items, tick things off, and push them into the pantry in one tap.
8. **Cook with me** — a guided cook that reads the recipe, works out the equipment it needs from the instruction text, adapts quantities and batching to the pans you actually own, remembers which utensil substitutions you accept or refuse, and learns how long *you* take so recipe times get rewritten to match. It talks and it listens: turn the microphone on and say "next", "back", "repeat", or ask "how much garlic?" without touching anything. The screen stays awake for the whole cook. Works fully without Apple Intelligence; on an eligible device Apple Intelligence rephrases the same brief, and is never allowed to invent a quantity, a time or a step.
9. **Share with your household** — off by default. Turn it on and your grocery list and the meals you have planned are shared with the people you cook for, through a private CloudKit share in your own iCloud. The pantry, allergies and diets stay on the phone that entered them.
10. **Share a recipe in** — paste a link from Instagram, TikTok, YouTube, Pinterest or any food blog, or tap Share in that app and pick Cookery. The Worker fetches the page, takes the schema.org recipe if the publisher has one and reads the caption with a language model if not, and files the result as a real recipe with ingredients, a method and the same category facets as everything else. It browses, filters and gets rated alongside the corpus rather than sitting in a separate pile of links. You choose who sees it: everyone, your household, or just you.
11. **Rate what you liked and what you didn't** — a score out of five plus two rows of chips. A star average says a recipe is a 3.8; it cannot say the 3.8 is "everyone loves the taste and nobody finishes it in the time it claims". The chips come from a fixed vocabulary, so a recipe can say "34 people called this quick, 6 called it bland", and so the same words can be counted rather than only read.
12. **People who cook like you** — the server builds one vector per person from what they rated: the recipe's course, cuisine, diet, method and time, plus the aspects they picked, each weighted by the stars they gave. Five stars pushes those axes up, one star pushes them down, three stars counts as no evidence at all. k-means over those vectors gives taste groups, and "people whose taste looks like yours rated these highly, and you haven't tried them" is one indexed read. Nothing here is a black box: your group is named after the things it actually rates highly, and the profile screen lists the axes that produced it.
13. **Two ways to plan** — a household is either *everyone plans* or *parents approve*. In the first, anybody adds a meal and anybody removes one; it is the default and it is what most households are. In the second, admins edit the plan directly and everyone else suggests — a child's "spaghetti on Thursday" becomes a request in a queue, and a parent says yes or no. The rule lives in one function on the server and every write path goes through it.

### How dietary screening works

Allergens are a safety matter, so those recipes are filtered out of Cook, the
picker and the grocery list entirely — not merely flagged. Diets are
preferences, so a clashing dish still appears with a "not vegetarian" badge and
sinks below dishes that fit.

A dish **already on the plan** is the one exception, and it is flagged in red
rather than removed. Two routes put a dish there without it ever passing a
picker: household sharing merges in the plan from another phone, and an allergy
added in Settings applies to a week that was planned before it existed. Deleting
someone's planned dinner without a word is its own kind of unsafe, so the plan
row says who cannot eat it and the grocery list stops shopping for it. That
screening is per-device: `HouseholdSnapshot` carries the list, the plan and one
display name, and deliberately not anyone's allergies — so the phone that holds
the allergy is the phone that enforces it, and the burial it writes is marked
local so it never deletes a row on a housemate's phone.

Matching is word-boundary aware, which is the whole difficulty: a naive
`contains` reads "butternut squash" as butter, "eggplant" as egg and "coconut"
as a tree nut. Recipe **titles** are screened alongside ingredients, because
source ingredient lists are sometimes incomplete — TheMealDB's "Antiguan
Breakfast (Chop Up and 'Saltfish')" lists no fish at all.

### Recognising an item

One photo, one request, one list back — but the model's job changed. It is no
longer asked *what* the product is; it is asked to **read the words on the
package** and give them back. The naming happens afterwards, against a database
of real products.

```
photo -> vision model reads the label -> label text
      -> grocery_products / grocery_items  -> a canonical item
```

Matching runs cheapest-first and stops as soon as it is sure
(`server/worker/src/grocery.js`):

| Stage | What it uses | Cost |
| --- | --- | --- |
| cache | this exact label text was matched before | one indexed read |
| GTIN | the barcode digits, when they were legible | one indexed read |
| products | FTS over brand + product name, scored on how much of the *label* is covered | one FTS query |
| items | FTS over the canonical name and its synonyms — including receipt abbreviations like `whl mlk` | one FTS query |
| vector | cosine against the item embeddings | one embedding call |

The vector stage only runs when the words did not settle it, so a confident
lexical match costs no Workers AI neurons at all. A label that matches nothing
above the floor is **refused rather than guessed**: the row keeps the text that
was read, is marked as unmatched, and arrives in the review list unticked. A
wrong item in somebody's pantry is worse than a row they have to fix.

Retrieval is an OR over the words that carry identity, and ranking is a separate
scorer — that split matters. FTS5's default implicit AND meant that one extra
word on a label (a size, a descriptor the catalogue's product name does not
carry) returned zero candidates, and the scan silently found nothing.

Common words are discounted rather than dropped: `ORGANIC` alone scored 0.91
against every organic product in the catalogue, which is a confident match to an
arbitrary one. A label made entirely of such words now cannot carry a match.

Three vision models are tried in order, and which one answered comes back in the
response so a bad scan can be traced rather than guessed at:

| Model | Why it is in the list |
| --- | --- |
| `@cf/moondream/moondream3.1-9B-A2B` | First. 2B active parameters, built for structured answers about a photo; ~1s end to end. |
| `@cf/meta/llama-3.2-11b-vision-instruct` | Stronger, slower, and gated behind a per-account licence acceptance. |
| `@cf/llava-hf/llava-1.5-7b-hf` | Last resort. |

All three disagree about **both** the input and the output shape, and two of
them are not what the catalogue implies — Moondream wants a base64 data URI and
a `question` and answers under `result.answer`; Llama wants a byte array and a
`prompt` and answers with an already-parsed array under `response`; LLaVA
answers under `description`. `src/scan.js` normalises all of it.

### Building the grocery database

```bash
# 1. The category tree, the canonical items, and an Open Food Facts subset.
#    Streams the ~3 GB gzipped CSV export and keeps what a phone's scanner
#    will plausibly meet: a name, a brand, a category, an English-speaking
#    market. Writes SQL chunks rather than talking to D1 directly.
python3 scripts/load_openfoodfacts.py --limit 200000
python3 scripts/load_chunks_parallel.py 'grocery_*' 4

# 2. Embeddings for the canonical items. Only the items — a few thousand
#    vectors is a few megabytes a Worker can hold and cosine in
#    milliseconds; three hundred thousand product vectors is neither.
#    Re-run this whenever CORE_ITEMS changes: `itemVectors` selects only rows
#    that have an embedding, so a new item without one is silently invisible
#    to the vector stage rather than an error anybody would notice.
export CLOUDFLARE_ACCOUNT_ID=... CLOUDFLARE_API_TOKEN=...
python3 scripts/build_grocery_embeddings.py
python3 scripts/load_chunks_parallel.py 'grocery_embed_*' 4

# 3. The manufacturers' own label text, from USDA FoodData Central.
#    Optional and additive — see below. Needs no API key. Note the third
#    argument: this one goes to its own database.
python3 scripts/load_usda_branded.py --limit 300000
python3 scripts/load_chunks_parallel.py 'usda_*' 1 pantry-usda

# 4. Vectors for the canonical items, through the Worker's own AI binding.
#    POST until `remaining` is 0; it answers 206 until then. To re-embed
#    rows that already hold vectors (a changed embedding text), add
#    `rebuild=1` and feed each response's `nextAfter` back as `after=`.
curl -X POST "$WORKER/grocery/embed?batch=100&batches=3" -H "X-Seed-Token: $SEED_TOKEN"
```

**Load with one worker.** The grocery chunks carry
`grocery_products.item_id REFERENCES grocery_items(id)`, and four at a time
starts the product files while `grocery_01_items.sql` is still running — 173 of
204 chunks then fail on `SQLITE_CONSTRAINT_FOREIGNKEY`. Worse, FTS5 tables
enforce nothing, so the `_fts` files succeed and leave an index pointing at rows
that were never written. D1 also rejects chunks under lock contention at four
workers even without foreign keys.

**Two databases, not one.** A D1 database is capped at **500 MB on the Workers
Free plan** — the 10 GB figure is the paid plan, and the 5 GB free figure is the
total across databases, not the per-database limit. The recipes, the Open Food
Facts catalogue and 300k USDA rows come to 518 MB together, and every write then
fails with `Exceeded maximum DB size`. So `usda_foods` lives on `pantry-usda`,
bound as `USDA_DB`:

| database | holds | size |
|---|---|---|
| `pantry-recipes` | recipes, ingredients, the OFF catalogue, accounts, households | 324 MB |
| `pantry-usda` | `usda_foods` | 193 MB |

Nothing joins across them. `usdaByGTIN` is an exact hit on `gtin13` returning an
`item_id` the caller hydrates from the main database, and it falls back to `DB`
when `USDA_DB` is not bound — which is what the tests run against.

Chunk files are loaded in plain lexical filename order, which is why the two
trailing files are named `grocery_zy_…` and `grocery_zz_…` rather than `98`
and `99`. A 200k run reaches `grocery_101_products.sql`, and `grocery_1…`
sorts *before* `grocery_99…`, so a numbered counts file was recomputing
`product_count` before the last chunks had been loaded.

The taxonomy lives in [`scripts/grocery_taxonomy.py`](scripts/grocery_taxonomy.py)
— nine aisles, forty-odd sections, and a canonical item list of about 670.
`python3 scripts/grocery_taxonomy.py` self-tests it: the section routing cases,
and the invariant that no section is left without a canonical item. An empty
section is a hole rather than a gap — `item_for_product` can neither name-match
nor fall back into one, so every product Open Food Facts files there attaches to
nothing at all. The aisle slugs are
`GroceryAisle`'s cases spelt identically, so an item's aisle survives the round
trip into the app without a translation table; `GroceryCatalogTests` asserts
that in both directions.

Two details that are load-bearing rather than tuning:

- The embedding model and dimension count must match `EMBED_MODEL` and
  `EMBED_DIMS` in `src/grocery.js`. A vector from one model compared against
  another's is noise, not a worse answer — so `embedding_dims` is checked before
  any comparison and a mismatch degrades to lexical-only rather than lying.
- `section_for` weighs a match in the product *name* at twice a match in the
  Open Food Facts category list. Without that, "Extra Virgin Olive Oil" — filed
  by OFF under "Plant-based foods, Vegetable oils, Olive oils" — matched the
  word "vegetable" and the phrase "olive oil" at the same keyword length, and
  the tie went to whichever section happened to be declared first. Olive oil
  ended up in the produce aisle.
- Section keywords are matched with an optional trailing `s`. They are written
  singular ("baked bean", "kidney bean", "cold cut") and shelves are stocked
  plural, so a strict word boundary refused "Baked Beans" outright — the tin
  then scored on "tomato" from its own sauce and was filed under produce. The
  boundary still holds on the other side, so "corn" does not fire on
  "cornflour".
- `item_for_product` searches the whole item list when the section it was given
  yields no match. `section_for` reads someone else's category tree and gets it
  wrong often enough that a wrong section should cost accuracy rather than the
  entire match.

### The manufacturers' label text

[`scripts/load_usda_branded.py`](scripts/load_usda_branded.py) loads USDA
FoodData Central's Branded Foods set into `usda_foods`. Brands submit that data
themselves, through GS1's GDSN or the Label Insight portal, so the ingredient
list and the serving size are what is printed on the package rather than
somebody's reading of a photograph of it. It needs no API key: the bulk release
is a public 427 MB zip, cut about twice a year, so `--release` is a date rather
than a constant.

It carries **no photographs at all**. That is the whole reason it sits beside
`grocery_products` instead of replacing anything in it — Open Food Facts has the
pictures and is thin on US ingredient text, and USDA is the other way round.
Measured on the OFF export, only 1.8% of English-market rows are producer-owned,
and almost all of those are a USDA bulk import rather than a brand; producer-
owned rows have a photo 5.1% of the time against 50.7% for crowd rows. Preferring
the manufacturer for *photos* would make them ten times worse. For *text* it is
the better source.

Everything reading it in `src/grocery.js` is a fallback behind
`grocery_products`, and a missing table is a miss rather than an error, so a
deployment that never runs the loader is the deployment that existed before it.

The join key is `gtin13`, never `gtin`. The same tin is an 11-digit UPC in the
USDA export, the 12 digits printed on the package, and a zero-padded 13-digit
EAN in Open Food Facts — and `gtin = ?` on any one of those finds none of the
others. `canonicalGTIN` in `src/util.js` and `canonical_gtin` in the loader are
the same function and have to stay that way. Widening the barcode lookup fixed a
real miss that predates USDA: a scanner reading the printed 12 digits could not
find an OFF row stored as 13.

### Product photos

Pantry rows show the item on a white background, the way a supermarket does.

The URL is resolved by the Worker (`GET /image?names=a,b,c`) in three stages,
and caches the answer in D1. Misses are cached too, so a name with no photo
anywhere is looked up once rather than on every request.

1. **TheMealDB's ingredient library** — clean cut-outs on white, which is the
   look wanted, but only a few hundred generic ingredients.
2. **The grocery catalogue already in D1.** `grocery_items` and
   `grocery_products` both carry an `image_url` that
   `scripts/load_openfoodfacts.py` fills from Open Food Facts. An exact hit on
   an item name uses the item's own photo; past that the text is a specific
   package rather than an item name, so products are searched first —
   "Horizon Organic Organic Whole Milk" should show the Horizon carton, not a
   generic milk.
3. **A live Open Food Facts search**, for names the catalogue has never heard
   of.

Stage 2 is the one that stops a name the database already has a picture of
going out to the network to be told about a row sitting one query away. A
deployment with no catalogue tables skips it and behaves as it did before.

The phone's half is `ProductImageStore`: one batched request per screenful of
new names, cached to disk, so a relaunch costs nothing. It replaced a
client-side guess that built a TheMealDB URL from any name and handed it to
`AsyncImage` — which 404'd for almost every real pantry row, so the pantry
filled with grey glyphs that looked like broken images.

## Setup

```bash
cd ~/Desktop/Pantry
xcodegen generate
open Pantry.xcodeproj
```

To regenerate the bundled scan lexicon — the brand list and receipt
abbreviations the phone uses when reading a till receipt (optional, spends a
little Fireworks credit):

```bash
./scripts/codegen_lexicon.py
```

Keys stay in your shell (`FIREWORKS_API_KEY`, `LANGSMITH_API_KEY`). You do not need `run-api.sh` to scan.

### Sign-in providers

Apple works out of the box against `com.aptoswasthy.cookery`. Google and email delivery
need secrets on the Worker; without them the app hides the Google button and the
server reports `emailDelivery: "log"`, which writes confirmation mails to the
Worker log and returns the token in the API response so a local run works end to
end.

```bash
cd server/worker
npx wrangler secret put APPLE_BUNDLE_IDS      # com.aptoswasthy.cookery (comma-separated for more)
npx wrangler secret put GOOGLE_CLIENT_IDS     # your OAuth client ids, comma-separated
npx wrangler secret put RESEND_API_KEY        # or MAILCHANNELS_DOMAIN
npx wrangler secret put MAIL_FROM             # "Cookery <no-reply@yourdomain>"
npx wrangler secret put PUBLIC_BASE_URL       # where the confirm links point
```

Cookery does not embed Google's SDK — it is a large dependency for one button,
and the Worker only needs the resulting ID token. Set
`GoogleSignInBridge.shared.handler` at launch to something that presents
Google's sheet and returns the `id_token`.

## Recipe sources

The app reads recipes from the deployed Cloudflare Worker
(`cookery-recipes.ceo-0ee.workers.dev`), which serves TheMealDB's exact JSON
shape backed by D1. **143,319 recipes / 1,026,735 ingredients, 175 MB.**

| Source | Recipes | Notes |
|---|---:|---|
| `corbt/all-recipes` | 126,000 | Community recipes with full directions. No photos, no declared license (traces to RecipeNLG / Food.com scrapes) |
| Project Gutenberg | 15,768 | 158 public-domain cookbooks, 14 cuisines |
| Wikibooks Cookbook | 960 | CC BY-SA, namespace 102 |
| TheMealDB | 591 | Photos and 25+ cuisine tags |

Recipes carry a `category` (the app's browse list) and an `area` (cuisine),
both shown on the recipe detail screen. Variations of the same dish from
different cookbooks are kept on purpose — the second and later copies get the
source book appended, e.g. "Roast Chicken (Miss Parloa's)".

Gutenberg grew by 2,624 recipes in the last pass. `find_gutenberg_cookbooks.py`
matches any catalogue title containing "recipe" or "cook", which over 79,190
entries also returns dye manuals, a taxidermy guide, a plague pamphlet and a
book about a woman named Canning — so candidates are hand-checked before being
added to `BOOKS`. Thirteen genuine cookbooks were then tried and dropped again:
`parse_book` cannot find recipe boundaries in their typesetting and returns
chapter headings ("Locust Legs", "Page", "Pope") with 2,500-character blobs of
prose attached. **A book yielding fewer than about ten recipes is the signal to
look by hand before keeping it** — twenty-five rows of that kind are worse than
nothing in a corpus the app ranks and screens for allergens.

Only TheMealDB rows have photos, so most of the Cook list shows the placeholder
thumbnail. `source` is stored per row, so any one corpus can be dropped with a
single `DELETE FROM recipes WHERE source = '…'` if its licensing ever matters.

**Result caps matter at this size.** An unbounded `%egg%` ingredient match now
spans a million ingredient rows; `SUMMARY_LIMIT` in the Worker caps every
listing at 300 and sorts photo-bearing recipes first, which keeps ingredient
queries near 0.7s and category queries near 0.2s.

### Fetching

Three things, in the order they matter.

**Listings used to decode to nothing.** Only TheMealDB's 590 rows carry a
photo, so the Worker sends `strMealThumb: ""` for most of a listing —
219 of the 300 rows of `filter.php?c=Chicken`, to pick a real one.
`RecipeSummary` decoded that field straight into `URL?`, and `URL(string: "")`
is nil, so `URL.init(from:)` threw `dataCorrupted`. One thrown element fails
the whole array. Every category and every ingredient search decoded to nothing,
Cook ranked an empty candidate set, and the tab was blank. The field is now
read as a string and converted leniently, and `MealListResponse` decodes
element by element so one malformed row cannot take 299 good ones with it.

**Details are batched, not queued.** Ranking a pantry needs dozens of full
recipes, and `rankedForPantry` fetched them in a `for` loop with an `await` in
it — about a quarter of a second each, serially, so Cook took the better part of
twenty seconds to draw its first row. `GET /lookup.php?ids=a,b,c` answers up to
sixty in one request and two D1 queries. The client probes for it once and falls
back to a bounded eight-wide fan-out against an older deployment, so it works
either way; the parameter is `ids` rather than a comma-separated `i` precisely
so an old Worker answers `{"meals":null}` with no side effect.

**Nothing is fetched twice.** `RecipeCache` persists listings and recipe bodies
across launches (14 days for bodies, a day for listings, 500-body LRU cap), the
read endpoints now send `Cache-Control` so Cloudflare's edge and the phone's
`URLCache` both hold them, and an expired listing is still served when the
network cannot be reached — yesterday's category list beats an empty Cook tab.

### Recipes kept on the device

Starring a recipe, or putting one on the meal plan, writes the **whole thing** —
ingredients, method, times — to `SavedRecipeStore`. Not a bookmark holding an
id: a recipe is read in a kitchen, which is reliably the worst signal in the
house, and a bookmark is worth nothing the moment the Worker is unreachable.
`RecipeService.detail(id:)` looks there first, so a saved recipe opens with no
spinner and no network, and the Cook tab renders its "Saved" section before
anything has been fetched at all.

The plan's recipes are pulled down at launch by `warmSavedRecipes()`, which is
also where copies that are neither starred nor planned any more get dropped.
Deliberately device-local rather than synced: a household favourite is a row
worth sharing, a saved recipe is this person's copy of a document, and pushing
kilobytes of method text through a shared CloudKit zone buys nobody anything.

### Rebuilding the corpus

Fetching runs **locally**, not in the Worker: Cloudflare caps outbound
subrequests at 50 per request, which is far too few to walk thousands of
Gutenberg and Wikibooks pages. Each script writes batched SQL to
`/tmp/d1_chunks`, which is then loaded into D1.

```bash
# Discover source material
python3 scripts/find_gutenberg_cookbooks.py   # cookbook IDs by keyword
python3 scripts/find_cuisine_books.py         # international cuisine books

# Harvest (each writes /tmp/d1_chunks/*.sql)
python3 scripts/load_corpus.py                # TheMealDB, all 590 with details
python3 scripts/load_gutenberg.py             # 143 public-domain cookbooks
python3 scripts/load_wikibooks.py 5000        # Wikibooks Cookbook namespace
python3 scripts/load_allrecipes.py 126000     # HuggingFace corbt/all-recipes

# Load into D1 (wrangler must be installed: cd server/worker && npm install)
./scripts/load_d1_chunks.sh 'merged_ar_rec_*'
./scripts/load_d1_chunks.sh 'merged_ar_ing_*'
./scripts/load_d1_chunks.sh 'wikibooks_*'
```

D1 rejects oversized statements, so the loaders emit small batches; merge them
6-to-1 before loading to cut wrangler invocations (each costs ~4s regardless of
file size, so bigger merged files are strictly faster until D1 rejects them).

The Wikibooks walk takes ~2 hours for the full 5,000-page namespace, and the
all-recipes loader caches its 122 MB parquet files under `/tmp` so re-running
after a classifier change costs ~90s rather than a re-download.

### Categories

Category assignment shares one classifier (`scripts/recipe_category.py`, with a
JS twin in the Worker) that matches on **word boundaries**. That is not
fussiness: a plain substring test files every graham-cracker dessert under Pork
(“gra-HAM”) and every casserole under Seafood (“cas-SOLE-role”). Run
`python3 scripts/recipe_category.py` for its self-test, then
`node scripts/check_classifier_parity.mjs /tmp/recipe_category_cases.json` to
confirm the JavaScript twin still agrees — they have drifted once already, and
the drift is what the rest of this section is about.

An audit of the loaded corpus found **47% of it in a single category**. Three
compounding faults:

- **There was no Dessert or Baking bucket at all.** Every cake contains butter,
  no protein rule matched, and the classifier's last resort asked "does it
  contain dairy?" and answered "Vegetarian". 28,472 desserts and 5,859 breads
  were filed as vegetarian main courses, so browsing Vegetarian for dinner
  handed you cookies. Both categories now exist, and the sweet words are split
  into an unambiguous set checked before the proteins (nothing savoury is
  called a cupcake) and an ambiguous one checked after, behind a savoury guard
  — which is what keeps "Chicken Pot Pie" and "Steak and Kidney Pudding" out of
  Dessert.
- **"Vegetarian" was answered before "is there meat in it".** The dairy test ran
  ahead of any check for the proteins the four main rules miss, so lard, suet,
  gelatin, dripping, turkey, duck and venison all produced vegetarian recipes —
  2,396 of them, including lard biscuits and jellied fruit. Note that the *app*
  was never wrong about this: `Diet.meatWords` in `Diet.swift` has always listed
  gelatin, lard and suet, so the dietary badge on the recipe screen was correct
  while the browse bucket was not. Only the corpus classifier disagreed, and it
  now consults the same vocabulary.
- **Dish forms were read as diets.** "Stew", "soup", "curry" and "casserole" in
  a *title* returned Vegetarian outright, whatever was in the pot, so
  "Hunter's Stew" made of venison was a vegetarian dish. A title is a claim; an
  ingredient list is evidence. The title words are a hint now, believed only
  when there is no ingredient list to check them against.

Smaller things the same audit turned up and fixed: stock and broth were read as
the animal they were made from ("Italian Bean Soup" was a chicken dish), goat's
cheese was read as game, cured meats were not in the meat vocabulary at all, and
the classifier knew only English — so "Pollo en Salsa" matched nothing but
"salsa" and became a side dish.

The result, over 140,776 recipes:

| category | before | after |
|---|---:|---:|
| Vegetarian | 66,484 | 24,924 |
| Dessert | 1 | 32,362 |
| Baking | 0 | 8,285 |
| Side | 23,744 | 11,900 |
| Vegan | 5,407 | 13,653 |

Re-labelling the rows already in D1 is `scripts/reclassify_corpus.py`, which
pages the corpus out, classifies locally, and writes only the rows that actually
change as batched `UPDATE` chunks. Run it `--dry-run` first.

### Other corpus repairs

- **472 Wikibooks ingredients were cut in half mid-word.** The loader's
  name/measure split was `\s*[\[-](.+)` — a character class of "[" or "-" with
  the whitespace *optional* — so it split on the first hyphen anywhere in the
  line. "3 cups all-purpose flour" was stored as the ingredient "3 cups all"
  with a measure of "purpose flour", which then matched nothing in anybody's
  pantry. Cookbook lines use a spaced dash as the separator; that is now what
  the pattern requires, in both the Python loader and the Worker.
- **The Worker's Wikibooks seed bound five values to four placeholders**, with
  `instructions` hard-coded to `''`, so every recipe it wrote had no method. Its
  `catch` swallowed the failure, which is why a systematic bind error read as
  "nothing on this page was parseable" for a whole seeding run.
- 169 recipes that could not work were deleted: 56 with no method, and 113 with
  no ingredient list. The second group matters beyond tidiness —
  `DietaryScreen` falls back to the title alone when a recipe lists no
  ingredients, and a title that does not say "peanut" would clear a peanut
  recipe for an allergic household.
- 81 exact duplicates (same source, same title, same method) were removed. The
  1,825 groups that share a *title* but not a method are the deliberate
  variations described above, and were left alone.
- 801 names carried a leading recipe number from the book they came from
  ("1005—Éperlans Grillés"). Stripped, and the loader strips them now — but only
  where digits are followed immediately by an em or en dash, because "1-2-3-4
  Sheet Cake" is a real name and a looser rule ate it.

Two script fixes came out of loading at this scale. `load_d1_chunks.sh` pipes
wrangler into `grep -q`, which exits on its first match and closes the pipe
under a process still writing to it; wrangler then stalls on EPIPE, and a
three-second chunk takes closer to two minutes. `scripts/load_chunks_parallel.py`
reads the output to completion and runs several chunks at once — 159 chunks in
about a minute rather than four hours. And `load_wikibooks.py` fetched pages one
at a time, a three-hour walk for 5,000 pages when most of the wall time is TLS
setup.

Parallelising that was a mistake worth writing down. Six concurrent fetches
earned an **HTTP 429** from Wikimedia about 2,000 pages in — and because
`api_get` returned `None` for a refused request exactly as it did for a page
with no recipe, the caller `continue`d and the run carried on *silently
skipping pages*. The only symptom was the yield falling from 8.5% to 1.5%, with
nothing in the log to say why. A harvest that quietly covers a third of the
namespace and reports success is worse than a slow one.

So: `WORKERS` defaults to 1, a 429 is honoured with the server's own
`Retry-After`, and skipped pages are counted and printed as a loud warning that
the harvest is incomplete. A full namespace walk takes hours. That is what a
polite client costs against an API that is free to use, and the Wikibooks rows
already in D1 had their ingredient splits repaired in place, so there is no
urgency to re-walk it.

### Deploying the Worker

A fresh database takes `schema.sql`. An existing one — the deployed database
holds 144k recipes — is moved forward by the numbered migrations first, because
`CREATE TABLE IF NOT EXISTS` cannot add a column to a table that already exists.

```bash
cd server/worker
npm install
npx wrangler login

# Existing database: migrations, then the schema, then the backfill.
npx wrangler d1 execute pantry-recipes --remote --file=migrations/0001_v2.sql
npx wrangler d1 execute pantry-recipes --remote --file=schema.sql
npx wrangler deploy
curl -X POST -H "X-Seed-Token: $SEED_TOKEN" "$WORKER/seed?source=categories"
npx wrangler d1 execute pantry-recipes --remote --file=migrations/0002_backfill.sql

# Fresh database: schema.sql alone, then seed the categories.
```

`0001_v2.sql` reports "duplicate column name" per line on a re-run and changes
nothing — that error *is* the no-op, not a failure.

The taste groups are a batch job rather than a per-rating recompute. Run it on a
cron; nightly is plenty.

```bash
curl -X POST -H "X-Seed-Token: $SEED_TOKEN" "$WORKER/taste/recompute"
```

`RecipeService.workerBase` and `PantryAPI.base` both point at the deployed
Worker; `AccountTests` asserts they are equal. Falling back to
`https://www.themealdb.com/api/json/v1/1` keeps the old read paths working if
the Worker is ever unavailable — those response shapes are identical, and the
Worker still answers them from `handleShim`.

## Where your data lives

Cookery has a server, and the parts that involve other people run on it.

**On the server.** Your account and the address it confirms. Your ratings, which
are public and attributed by your display name. Recipes you share in, at the
visibility you chose — everyone, your household, or just you. Your household's
membership, roles and meal plan. The taste vector built from your ratings, and
the group it puts you in. Label text from a shelf scan, matched against the
grocery database and cached so the same shelf costs one match.

**On the phone.** Your pantry and its quantities. Everyone's allergies and
diets. Your grocery store, household size and settings. The kitchen inventory
and the cook coach's brief.

**Through your own iCloud.** Household sharing of the grocery list and the meal
plan, in a private CloudKit share. Off by default, and the sharing screen lists
exactly what is in it and what is not.

Rating a recipe, sharing one in and inviting somebody to a household all require
a confirmed email address. They are the actions other people see, and an address
nobody can reach is not an identity.

The **cooking coach makes no network request of any kind**. The brief it works
from contains your pantry, your kitchen inventory and your household's
allergies. Where Apple Intelligence is available it rephrases that brief, and is
constrained to rephrasing — it is not allowed to invent a quantity, a time or a
step.

The 99% number is a refuse-below-0.99 gate, not a promise that every label is that accurate. On the live scan it decides what is pre-ticked in the review list rather than what is thrown away, because you are no longer holding the camera on the shelf by the time you can see the list. Fill level is set on the pantry row, in quarters or in words, and a re-scan of something already on the shelf carries the figure forward.

## Scanning performance

Measured against the deployed Worker with a real product photo:

| | |
| --- | --- |
| Moondream, end to end | **~1.0 s** |
| LLaVA fallback, end to end | ~10.7 s |
| Frame sent | ≤1280px on the long edge, JPEG q0.78 |
| Frame read on the phone | ≤2400px, JPEG q0.9, never uploaded |

The frame is downscaled and re-drawn on the phone before it is sent. The model
resizes anything larger before it looks at it, so the extra pixels buy nothing
and cost upload seconds on the connection a kitchen actually has. Re-drawing
also bakes in the EXIF rotation: the model reads pixels, so a portrait shelf
sent unrotated was described as a shelf lying on its side.

## Shelf scanning

The shelf is read on the phone too, and for the same reason the receipt is.

`ShelfFrameReader` runs three Vision requests over one decode of one frame:
text recognition for the printed wording, barcode detection for any code in
view, and objectness saliency for rough package outlines. One decode matters
less than one *coordinate space* — every observation comes back normalized to
the same frame, which is what lets a code be joined to the label above it by
geometry alone. Run separately, as the live barcode scanner runs its
`AVCaptureMetadataOutput`, the two results have nothing in common to join on.

`ShelfFusion` does the joining, and it is pure — no camera, no network, no
model, tested with hand-checked rectangles. Label clusters are the anchors
(`ScanClustering` already groups words into labels); a package outline only
regroups them, so nothing depends on saliency being right; a barcode attaches
to the package it sits on, or stands as a package of its own. Then packages
are grouped into shelf rows and numbered left to right, so every item knows it
is third from the left on the second shelf down. Rows cluster on **base**
alignment first, because that is the physical fact — things on a shelf rest on
it, so their bottoms line up even when a tall bottle stands beside a short tub.

What goes up is what was read: `{"read":[…]}` to the same endpoint in
`mode=shelf`, in the same field names a model's rows use, so the Worker needs
no second dialect to understand it. The Worker skips every model and does what
it is genuinely better at — matching a GTIN or a label against the grocery
catalogue. A shelf that used to cost eleven model round trips (one to read,
up to ten more for `groundItems` to place boxes) now costs none, and the read
path works on a deployment with no AI binding at all — which is also what a
deployment whose daily neurons are spent looks like.

The two identity signals fail in opposite directions, which is the whole
reason for fusing them. A barcode is exact and carries the net weight with it,
but on a shelf it usually faces the back. Label text faces the camera but
comes back with 0/O swaps and half-read words. Where both are present the GTIN
decides — it has a check digit and the OCR does not — and the label text stays
for display and for the catalogue search.

The three requests are performed one at a time rather than in a single
`perform`, because they fail independently. All three are model-backed in
current Vision, and the models do not all load everywhere: on the simulators
this was written against, text recognition loads and saliency does not.
Batched, one missing model returned an empty shelf. Separated, a frame that
yielded no words and no codes is the only kind that errors.

Barcode detection needs one more step, because it is model-backed *and* has a
classical ancestor. Revisions 2, 3 and 4 all answer `Could not create inference
context` on those simulators; revision 1 — no model, no inference context —
reads the same Code 128 correctly. So `ShelfFrameReader.workingBarcodeRevision`
asks newest-first which revision this OS build can actually run and remembers
the answer. A machine that can run the model gets the model; one that cannot
falls back rather than reporting a shelf with no codes on it. The fallback
revision reads fewer symbologies, and the request is filtered to whatever the
chosen revision supports.

That older decoder reports the **scan line** it read along rather than the
printed rectangle — measured, two thousandths of the frame tall and a quarter
of it wide, three times over for one barcode. `usableCodeBox` grows a
degenerate box about its own centre before any geometry touches it: the
position it reports is real, only the height is missing, and against a line
every question downstream is meaningless. `ShelfFrameReader.merged` then
collapses repeat readings of one code into one sighting — but only when their
boxes are the same piece of packaging, because two of the same product side by
side are two, and the Worker adds their quantities on purpose.

The fallback ladder is the receipt path's, one rung shorter. What the phone
read goes as text when it is worth sending — any GTIN settles it, otherwise at
least two readable labels, because one label off a whole shelf is the
signature of a frame that was not read rather than a shelf with one thing on
it. Otherwise the photo goes to the vision model as before. A Worker that
refuses the text body gets the photo; no network at all and the rows become
pantry rows here, unticked, named from the label.

Known limits, none of them hidden by the code:

- The photo fallback is per **frame**, not per package. A shelf where two
  labels read and three did not is sent as the two. Asking a model about only
  the packages that failed needs the Worker to crop, which is a later step.
- Barcodes on a wide shelf shot are mostly unreadable — bars are a third of a
  millimetre wide. Reading at 2400px and re-running detection cropped to each
  package (`regionOfInterest`) buys back the close-up cases; it does not make
  a whole aisle scannable by its codes.
- A code joins the nearest name above it that shares its column, within six
  times that name's own height. A multiple, not a distance: what scales with
  the scene is the printing. *Nearest* is what keeps a code on its own shelf
  — the jar below has its own name closer than anything above it does — but a
  package whose label is illegible and whose code is readable can still be
  claimed by the name above it. It arrives as its own row when nothing is in
  reach, which is the safer failure.
- A package with no legible print and no visible code is still a vision
  model's job. Naming a jar from its shape is not OCR.
- Shelf and slot are computed but not stored: `PantryItem` has no place on
  it yet, and they are not sent. What survives is the order — rows go up in
  reading order and come back in it, so the review list follows the shelf
  top-left to bottom-right.

## Receipt scanning

A receipt is text, not a scene, and the two halves of reading one live where
each is measurably best. The *reading* happens on the phone: `ReceiptFrameOCR`
runs Vision's accurate OCR over the captured frame and merges the fragments
into printed rows (item at the left margin, price at the right, one row). The
*naming* happens on the Worker: the rows go up as JSON (`{"lines":[…]}` to the
same endpoint in `mode=receipt`) and a text model expands the till
abbreviations — `GV WHL MLK GAL` is whole milk, `BNLS SKNLS CHKN BRST` is
chicken breast — dropping totals, tax, loyalty and payment rows on the way.

Measured, not preferred (`scripts/receipt_bench.py`, three store layouts ×
five photo degradations): the OS's OCR captures 105/105 printed lines and
the OCR+text pipeline turns 105/105 into the right items, where sending the
photo to the vision models manages 44/105 — and the text round trip is faster,
~2–4s against ~3–7s. The fallback ladder keeps every rung: a frame with no
legible print sends the photo after all; a Worker that refuses the text body
(an older deployment) gets the photo; no network at all and the rows are
parsed on the phone (`PantryReceiptOCR`) — abbreviated, unticked, correctable,
never a dead scanner.

## Purchase time drives expiry

Food bought on Saturday and scanned on Tuesday has already used three of the
milk's twelve days. `ReceiptDateParser` reads the till time off the paper and
`PantryItem.stocked(purchasedAt:)` counts shelf life from it; `addedAt` still
means when the row entered the app.

The parser is deliberately suspicious — a receipt is covered in numbers that
look like dates and are not. Card expiries, "valid thru" lines and phone numbers
are skipped by word-boundary match; anything in the future beyond a day of clock
skew, older than two years, or impossible (02/30) is rejected. Returning nil is
a good outcome: the caller falls back to now, which is the old behaviour, where
a wrong date silently mis-dates every item on the receipt. DD/MM vs MM/DD is
settled by a component above 12 when there is one, and otherwise by the order
the device's locale writes dates in, read out of the locale rather than
hardcoded. A date with no time lands at midday, the one hour a timezone wobble
cannot drag onto the wrong day.

On a top-up, expiry only ever moves later. Buying more milk today is fresher
stock; a receipt from last Saturday scanned on Tuesday must not shorten the
expiry of stock the user already has and start nagging them to throw away good
food.

## Talking through a cook

The guided cook now listens as well as talks, because the situation it is built
for is one where your hands are in a bowl. Until now the only way to ask it
anything was to type into a text field — a feature you could only use when you
did not need it.

Turn the microphone on and:

- **"next", "back", "repeat"** move the recipe.
- **anything else** goes to the coach as a question — "how much garlic?",
  "how long on this one?", "I don't have a wok".

The line between those two is the whole difficulty, and it lives in
`CookVoiceCommand`, which is pure and `nonisolated` so it can be tested without
a microphone. **"What's next?" is a question, not a command.** Answering it by
skipping a step loses the user's place in a recipe with their hands full, so any
utterance opening with a question word routes to the coach however many command
words it also contains. In the other direction, commands are matched against the
*whole* utterance rather than searched for inside it: "add the next handful of
spinach" is a step being read back, not an instruction to skip one.

Three more things it is careful about:

- **The microphone shuts while the coach speaks.** Otherwise the recognizer
  transcribes the synthesizer and the screen acts on the coach's own words — a
  step reading "next, add the onions" advances itself. `CookCoachVoice` reports
  every start and stop, and the listener holds and resumes on it.
- **Recognition is local or not at all.** `requiresOnDeviceRecognition` is
  set, and where the device or the language cannot do it the microphone button
  says so rather than quietly sending kitchen audio to a server. The privacy
  claim on this screen is worth more than the feature.
- **The screen stays awake while cooking.** Reading a step and then doing it
  takes longer than the auto-lock, and the coach cannot speak with the screen
  off — that needs the `audio` background mode, which this app deliberately does
  not declare. A locked phone used to end the hands-free cook mid-recipe, with
  wet hands. Only during the cooking phase; the brief and the done screen behave
  like ordinary screens.

Speaking and listening want different audio categories — `.playback` cannot
record, and a recording category applied while nothing is recording changes how
the ring/silent switch and routing behave. Two owners each calling `setCategory`
on their own schedule is a race whose loser goes silent with no error, so
neither of them does: they state what they need and `KitchenAudioSession`
computes one category from both answers.

## Credits

Pearl pantry store, `matchScore`, aisle classification, receipt OCR, and barcode scanner were reused from the Pearl app sources.
