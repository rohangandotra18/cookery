/**
 * Cookery server (Cloudflare Worker + D1).
 *
 * One Worker, one database, and everything the app needs from a server:
 * accounts, the recipe catalogue, ratings and the taste groups over them,
 * households and their meal plans, the grocery catalogue, and scanning.
 *
 * There are two APIs here, deliberately.
 *
 *   /v2/*   is the real one. Categorical recipe browsing with composing
 *           filters and keyset paging, accounts, ratings, groups, grocery
 *           items, households.
 *
 *   /*.php  is TheMealDB's shape, which is what the corpus was first
 *           mirrored in and what shipped builds of the app call. It is a
 *           thin read-only shim over the same tables (`handleShim` below)
 *           and it stays until no installed build needs it.
 *
 * Routes:
 *
 *   Accounts        POST /auth/signup | /auth/login | /auth/apple | /auth/google
 *                   POST /auth/verify | /auth/verify/resend | /auth/logout
 *                   POST /auth/password/forgot | /auth/password/reset | /auth/password/set
 *                   GET|PATCH /auth/me          GET /auth/config
 *
 *   Recipes         GET  /v2/categories
 *                   GET  /v2/recipes?course=&cuisine=&diet=&method=&time=&occasion=
 *                                    &q=&sort=&cursor=&limit=&maxMinutes=&ingredient=
 *                   GET  /v2/recipes/:id | /v2/recipes/:id/similar
 *
 *   Sharing         POST /v2/recipes/import { url }      a social link -> a recipe
 *                   GET  /v2/recipes/imports
 *
 *   Ratings         PUT|DELETE /v2/recipes/:id/rating    GET /v2/recipes/:id/ratings
 *                   GET  /v2/ratings/aspects | /v2/me/ratings
 *
 *   Taste groups    GET  /v2/me/taste | /v2/me/recommendations | /v2/taste/groups
 *                   POST /taste/recompute                 (seed token)
 *
 *   Households      POST /v2/households | /v2/households/join
 *                   GET|PATCH /v2/households/:id
 *                   GET|PUT   /v2/households/:id/plan
 *                   GET  /v2/households/:id/proposals
 *                   POST /v2/households/:id/proposals/:id/decide
 *
 *   Grocery         GET  /v2/grocery/categories | /v2/grocery/items | /v2/grocery/items/:id
 *                   GET  /v2/grocery/product?gtin=
 *                   POST /v2/grocery/match { labels: [...] }
 *
 *   Scanning        POST /scan?mode=shelf|receipt         GET /scan/health
 *                   GET  /image?name= | ?names=
 *
 *   Seeding         POST /seed?source=themealdb|wikibooks|categories|grocery
 *                   GET  /stats                           (seed token on writes)
 */

import { handleScan, handleScanHealth, handleScanProbe, handleImage, acceptModelLicences } from "./scan.js";
import { embedItems } from "./grocery.js";
import { currentUser, handleAuth } from "./auth.js";
import { handleGrocery } from "./grocery.js";
import { handleHouseholds } from "./households.js";
import { handleProfile } from "./profile.js";
import { handleRatings } from "./ratings.js";
import {
  backfillClassification, handleRecipes, refreshCategoryCounts, seedCategories,
} from "./recipes.js";
import { handleShare } from "./share.js";
import { handleTaste, recompute as recomputeTaste } from "./taste.js";
import { HttpError, timingSafeEqual } from "./util.js";

const THEMEALDB = "https://www.themealdb.com/api/json/v1/1";
const WIKI = "https://en.wikibooks.org/w/api.php";
const CATEGORIES = [
  "Chicken", "Beef", "Seafood", "Pasta", "Vegetarian", "Vegan",
  "Breakfast", "Dessert", "Baking", "Pork", "Lamb", "Side", "Starter",
];

// TheMealDB returns NULL for empty fields. D1 stores NULL/empty; reconstruct.
function mealRowToFlat(row, ingredients) {
  const out = {
    idMeal: row.id,
    strMeal: row.name,
    strCategory: row.category || "",
    strArea: row.area || "",
    strInstructions: row.instructions || "",
    strMealThumb: row.thumb_url || "",
    strYoutube: row.youtube_url || "",
    strTags: row.tags || "",
    strSource: row.source || "themealdb",
    // The yield and the time, in TheMealDB's naming so the shim keeps one
    // idiom. TheMealDB itself has neither field, so nothing that already
    // reads this shape can be confused by them — and without the yield the
    // app has to assume every recipe serves four, which halves the amounts
    // on a recipe that serves two. Empty string, not null, for the same
    // reason strYoutube is: this shape has never carried a null.
    strServings: row.servings == null ? "" : String(row.servings),
    strMinutes: row.minutes == null ? "" : String(row.minutes),
  };
  for (let i = 1; i <= 20; i++) {
    const ing = ingredients.find((x) => x.position === i);
    out[`strIngredient${i}`] = ing ? ing.name : null;
    out[`strMeasure${i}`] = ing ? ing.measure : null;
  }
  return out;
}

function summary(row) {
  const out = { idMeal: row.id, strMeal: row.name, strMealThumb: row.thumb_url || "" };
  // Only when the query asked for them. A listing that has not selected the
  // columns must not claim the recipe serves nobody.
  if (row.servings != null) out.strServings = String(row.servings);
  if (row.minutes != null) out.strMinutes = String(row.minutes);
  return out;
}

async function jsonFetch(url, timeoutMs = 15000) {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const r = await fetch(url, { signal: ctrl.signal, headers: { "User-Agent": "Cookery/1.0 (worker)" } });
    if (!r.ok) return null;
    return await r.json();
  } catch (_) {
    return null;
  } finally {
    clearTimeout(t);
  }
}

// ---- TheMealDB fetch helpers (edge-side, used to lazy-fill D1) ----
async function tmdbDetail(env, id) {
  // Encoded, like the category below. `id` is a query parameter the caller
  // controls, so interpolating it raw let "5000&c=Beef" append parameters of
  // its own to the outbound request.
  const data = await jsonFetch(`${THEMEALDB}/lookup.php?i=${encodeURIComponent(id)}`);
  const raw = data && data.meals && data.meals[0];
  if (!raw) return null;
  return await storeMealFromTmdb(env, raw);
}

async function tmdbByCategory(env, category) {
  const data = await jsonFetch(`${THEMEALDB}/filter.php?c=${encodeURIComponent(category)}`);
  const summaries = (data && data.meals) || [];
  // Store lightweight summaries; details fill lazily on lookup.
  for (const s of summaries) {
    await env.DB.prepare(
      "INSERT OR IGNORE INTO recipes (id,name,category,area,instructions,thumb_url,youtube_url,tags,source) VALUES (?,?,?,?, '', '', '', '', 'themealdb')"
    ).bind(s.idMeal, s.strMeal, category, "").run();
  }
  return summaries;
}

async function storeMealFromTmdb(env, raw) {
  const ingredients = [];
  for (let i = 1; i <= 20; i++) {
    const name = raw[`strIngredient${i}`];
    if (name && String(name).trim()) {
      ingredients.push({ position: i, name: String(name).trim(), measure: String(raw[`strMeasure${i}`] || "").trim() });
    }
  }
  // An upsert, never INSERT OR REPLACE: REPLACE is delete-plus-insert, so a
  // reseed of an existing id would zero every column this statement does not
  // list — the rating aggregates users built up and the course/cuisine ids
  // the categories seed filed. Only the columns TheMealDB owns are updated.
  await env.DB.prepare(
    "INSERT INTO recipes (id,name,category,area,instructions,thumb_url,youtube_url,tags,source) VALUES (?,?,?,?,?,?,?,?,?) " +
    "ON CONFLICT(id) DO UPDATE SET name=excluded.name, category=excluded.category, area=excluded.area, " +
    "instructions=excluded.instructions, thumb_url=excluded.thumb_url, youtube_url=excluded.youtube_url, " +
    "tags=excluded.tags, source=excluded.source"
  ).bind(
    raw.idMeal, raw.strMeal, raw.strCategory || "", raw.strArea || "",
    raw.strInstructions || "", raw.strMealThumb || "", raw.strYoutube || "",
    raw.strTags || "", "themealdb"
  ).run();
  // Old rows first, unconditionally: the REPLACE key is (recipe_id, position),
  // so a recipe that shrank upstream would otherwise keep its stale tail —
  // ghost ingredients served forever and matched by ingredient search.
  await env.DB.prepare("DELETE FROM ingredients WHERE recipe_id=?").bind(raw.idMeal).run();
  if (ingredients.length) {
    const values = ingredients.map((x) => `(?,?,?,?)`).join(",");
    const stmt = `INSERT OR REPLACE INTO ingredients (recipe_id,position,name,measure) VALUES ${values}`;
    const binds = ingredients.flatMap((x) => [raw.idMeal, x.position, x.name, x.measure]);
    await env.DB.prepare(stmt).bind(...binds).run();
  }
  return mealRowToFlat(
    { id: raw.idMeal, name: raw.strMeal, category: raw.strCategory, area: raw.strArea,
      instructions: raw.strInstructions, thumb_url: raw.strMealThumb, youtube_url: raw.strYoutube,
      tags: raw.strTags, source: "themealdb" },
    ingredients
  );
}

// A summary-only row from tmdbByCategory's lazy category fill: name, category
// and thumb only — no instructions, no ingredients.
function isTmdbStub(meal) {
  return meal.strSource === "themealdb" && !meal.strInstructions && !meal.strIngredient1;
}

// ---- D1 read helpers ----
async function dbFullMeal(env, id) {
  const row = await env.DB.prepare("SELECT * FROM recipes WHERE id=?").bind(id).first();
  if (!row) return null;
  const ings = await env.DB.prepare("SELECT position,name,measure FROM ingredients WHERE recipe_id=? ORDER BY position").bind(id).all();
  return mealRowToFlat(row, ings.results || []);
}

// Most ids a single batch lookup will answer. D1 binds one parameter per id and
// SQLite's variable limit is the real ceiling; 60 keeps two IN-lists (recipes,
// ingredients) comfortably under it and keeps the URL a sane length.
const MAX_BATCH_IDS = 60;

/**
 * Many recipes in two queries instead of two per recipe.
 *
 * This exists because the client's ranking pass needs dozens of full recipes
 * at once and was asking for them one HTTP request at a time — roughly a
 * quarter of a second each, serially, so opening the Cook tab took the better
 * part of twenty seconds. One request, two queries, one round trip.
 *
 * Ingredients come back in one IN-query and are bucketed in memory rather than
 * queried per recipe, for the same reason.
 */
async function dbFullMeals(env, ids) {
  const wanted = [...new Set(ids.filter(Boolean))].slice(0, MAX_BATCH_IDS);
  if (!wanted.length) return [];
  const marks = wanted.map(() => "?").join(",");
  const rows = await env.DB.prepare(`SELECT * FROM recipes WHERE id IN (${marks})`).bind(...wanted).all();
  const recipes = rows.results || [];
  if (!recipes.length) return [];
  const ing = await env.DB.prepare(
    `SELECT recipe_id,position,name,measure FROM ingredients WHERE recipe_id IN (${marks}) ORDER BY recipe_id, position`
  ).bind(...wanted).all();
  const byRecipe = new Map();
  for (const row of ing.results || []) {
    if (!byRecipe.has(row.recipe_id)) byRecipe.set(row.recipe_id, []);
    byRecipe.get(row.recipe_id).push(row);
  }
  const byId = new Map(recipes.map((r) => [r.id, r]));
  // Answer in the order asked for: that order is the client's ranking order.
  return wanted
    .filter((id) => byId.has(id))
    .map((id) => mealRowToFlat(byId.get(id), byRecipe.get(id) || []));
}

// Result caps. The corpus is ~11k recipes, so an unbounded "%egg%" ingredient
// match returns thousands of rows (~400KB of JSON) when the client only ranks
// a couple dozen. Recipes with a photo sort first so the capped slice is the
// most presentable one.
const SUMMARY_LIMIT = 300;

/**
 * A `LIKE '%needle%'` pattern with LIKE's own metacharacters neutralised.
 *
 * Every caller pairs it with `ESCAPE '\'`, and the two must travel together:
 * the pattern is meaningless without the clause, and the clause is a lie
 * without the pattern. Shared rather than written twice because it *was*
 * written twice — one copy escaped and one did not, and only the escaped one
 * had ever been looked at.
 */
export function containsPattern(needle) {
  return "%" + String(needle).replace(/[\\%_]/g, (c) => "\\" + c) + "%";
}

async function dbSummariesByCategory(env, category) {
  const res = await env.DB.prepare(
    `SELECT id,name,thumb_url,minutes,servings FROM recipes WHERE category=?
     ORDER BY (thumb_url IS NOT NULL AND thumb_url != '') DESC, name
     LIMIT ${SUMMARY_LIMIT}`
  ).bind(category).all();
  return (res.results || []).map(summary);
}

async function dbSummariesByIngredient(env, ingredient) {
  // The app sends multi-word ingredients TheMealDB-style, underscores for
  // spaces ("chicken_breast"); D1 stores them with spaces. Map them back
  // *before* escaping, because here an underscore is the app's separator and
  // is meant to become a space — it is only in what survives this line that an
  // underscore is a literal the pattern must not read as a wildcard.
  const norm = ingredient.toLowerCase().replace(/_/g, " ").replace(/\s+/g, " ").trim();
  const like = containsPattern(norm);
  const res = await env.DB.prepare(
    `SELECT DISTINCT r.id, r.name, r.thumb_url, r.minutes, r.servings FROM recipes r
     JOIN ingredients i ON i.recipe_id = r.id
     WHERE LOWER(i.name) LIKE ? ESCAPE '\\'
     ORDER BY (r.thumb_url IS NOT NULL AND r.thumb_url != '') DESC, r.name
     LIMIT ${SUMMARY_LIMIT}`
  ).bind(like).all();
  return (res.results || []).map(summary);
}

async function dbSearch(env, query) {
  // Escaped, exactly like the ingredient listing above, and for the same
  // reason: `s` is whatever the user typed into the recipe search field. An
  // unescaped "_" is LIKE's any-one-character wildcard, so searching for a
  // single underscore matched *every* recipe in the corpus and answered with
  // fifty arbitrary full recipe bodies as if they were hits; "2% milk" matched
  // anything with a 2 somewhere before the word milk.
  const q = containsPattern(query.toLowerCase());
  // Photo-bearing rows first, same rule as the listings, so the capped slice is
  // the most presentable one.
  const res = await env.DB.prepare(
    `SELECT id FROM recipes WHERE LOWER(name) LIKE ? ESCAPE '\\'
     ORDER BY (thumb_url IS NOT NULL AND thumb_url != '') DESC, name
     LIMIT 50`
  ).bind(q).all();
  const ids = (res.results || []).map((r) => r.id);
  // One IN-query for the bodies and one for the ingredients. This used to run a
  // separate ingredients query per hit — 50 sequential D1 round trips for one
  // search, which is most of why search felt slower than it looked.
  const out = [];
  for (let i = 0; i < ids.length; i += MAX_BATCH_IDS) {
    out.push(...(await dbFullMeals(env, ids.slice(i, i + MAX_BATCH_IDS))));
  }
  return out;
}

// ---- Wikibooks Cookbook ingestion (edge-side) ----

// Strip wikitext templates, links, and formatting to plain text.
// `{{convert|8|oz|g|abbr=on}}` -> "8 oz", `{{frac|1|2}}` -> "1/2".
//
// The old rule kept every argument joined by the pipes that separated them, so
// the template reached the corpus as the ingredient "8|oz|g|abbr=on wide egg
// noodles" — not a food, and something the pantry matcher then has to see
// through. Named arguments are formatting directives and are dropped; the
// alternative units after the first are redundant once one is kept.
function templateText(_, body) {
  const parts = body.split("|").map((a) => a.trim());
  const name = (parts[0] || "").toLowerCase();
  const args = parts.slice(1).filter((a) => a && !a.includes("="));
  if (name === "frac" || name === "fraction") {
    if (args.length >= 3) return `${args[0]} ${args[1]}/${args[2]}`;
    if (args.length === 2) return `${args[0]}/${args[1]}`;
    return args[0] || "";
  }
  return args.slice(0, 2).join(" ");
}

function stripWiki(s) {
  // [[Link|Display]] → Display, [[Link]] → Link
  let out = s.replace(/\[\[([^\]|]+)(\|([^\]]+))?\]\]/g, (_, a, _b, c) => c || a);
  // Innermost templates first, so a nested one resolves before its parent.
  for (let i = 0; i < 3; i++) {
    const next = out.replace(/\{\{([^{}]+)\}\}/g, templateText);
    if (next === out) break;
    out = next;
  }
  return out
    // Anything left unbalanced goes entirely.
    .replace(/\{\{[^}]*\}\}/g, "")
    // bold and italic markers
    .replace(/'''?/g, "")
    // HTML tags
    .replace(/<[^>]+>/g, "")
    // A surviving pipe was a template separator, not punctuation a cook wrote.
    .replace(/\|/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

// Splits "Flour - 2 cups" into a name and a measure, or returns null.
//
// Requiring whitespace around the dash was not enough: a spaced dash also turns
// up as ordinary punctuation ("3 - stew beef", "chopped into 3 - pieces"), and
// splitting there produced ingredients whose *name* was a bare number with the
// food stranded in the measure column. A real split has a name containing a
// letter and a measure beginning with a quantity; anything else keeps the line
// whole, which is always the safe answer.
function splitNameMeasure(item) {
  const m = item.match(/^(.*?)\s+[-\u2013\u2014]\s+(.+)$/);
  if (!m) return null;
  const name = m[1].trim();
  const measure = m[2].trim();
  if (!/[a-z]/i.test(name)) return null;
  if (!/^[0-9\u00bd\u2153\u00bc\u2155\u215b\u2154\u00be]/.test(measure)) return null;
  return m;
}

function parseWikitextRecipe(title, text) {
  // Split into sections by == Headings == and === Subheadings ===. Ingredients
  // list = lines beginning with "# ", "* ", or definition-list markers (";"
  // and ":") under an Ingredients section. Method sections get the same
  // treatment for instructions.
  const sections = {};
  let current = "Intro";
  for (const line of text.split("\n")) {
    const m = line.match(/^={2,3}\s*([^=}]+?)\s*={2,3}$/);
    if (m) { current = m[1].trim(); sections[current] = sections[current] || []; continue; }
    (sections[current] = sections[current] || []).push(line);
  }
  const findSection = (names) => {
    for (const n of names) {
      const key = Object.keys(sections).find((k) => k.toLowerCase().includes(n.toLowerCase()));
      if (key) return sections[key];
    }
    return null;
  };

  const ingLines = findSection(["Ingredients", "Ingredients list"]) || [];
  const ingredients = [];
  for (const line of ingLines) {
    // Standard list items: "# " or "* "
    let m = line.match(/^[#*]\s*(.+)$/);
    if (m) {
      let item = stripWiki(m[1]);
      if (!item || item.length < 2) continue;
      // Whitespace on both sides of the separator, deliberately. The old
      // pattern split on a bare hyphen anywhere in the line, so
      // "Extra-virgin olive oil, 2 tbsp" was stored as the ingredient "Extra"
      // with a measure of "virgin olive oil, 2 tbsp" — and every hyphenated
      // ingredient in the corpus was truncated at its first hyphen. (The stray
      // `[` in the character class was a typo for the en/em dashes Cookbook
      // lines actually use as a separator.)
      const mm = splitNameMeasure(item);
      if (mm) ingredients.push({ position: ingredients.length + 1, name: mm[1].trim(), measure: mm[2].trim() });
      else ingredients.push({ position: ingredients.length + 1, name: item, measure: "" });
    } else {
      // Definition lists: ";Term:Description" (common in older Cookbook recipes)
      const dl = line.match(/^;\s*(.+?)\s*:\s*(.*)$/);
      if (dl) {
        const name = stripWiki(dl[1]);
        const measure = stripWiki(dl[2]);
        if (name && name.length >= 2) {
          ingredients.push({ position: ingredients.length + 1, name, measure });
        }
      }
    }
    if (ingredients.length >= 20) break;
  }

  const methodLines = findSection(["Method", "Instructions", "Steps", "Directions", "Procedure"]) || [];
  const steps = methodLines
    .map((l) => l.replace(/^[#*]\s*/, ""))
    .map(stripWiki)
    .filter((l) => l && !l.startsWith("==") && !l.startsWith("{{") && l.length > 2);
  const instructions = steps.join("\n");

  // Both, not either. Accepting a page with no ingredient list at all put 113
  // unusable rows in the corpus: the app cannot rank a recipe with no
  // ingredients, and `DietaryScreen` falls back to screening the title alone —
  // so a peanut recipe whose title does not say "peanut" clears an allergic
  // household. A recipe needs a method and something to put in it.
  if (!ingredients.length || instructions.length < 40) return null;
  return { ingredients, instructions };
}

// Classify a recipe into one of the app's browse categories.
//
// Kept in step with scripts/recipe_category.py and, for its vegetarian
// vocabulary, with Diet.meatWords in the iOS app. All three used to disagree,
// and the disagreement was not cosmetic: this function asked "does it contain
// dairy?" and answered "Vegetarian" without ever establishing that it contained
// no meat, so lard biscuits and turkey casseroles were vegetarian dishes and
// 28,000 cakes were filed alongside them. Run
// `python3 scripts/recipe_category.py` for the shared test cases.
const WORD = (w) => new RegExp("(?<![a-z])" + w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "(?:s|es)?(?![a-z])");
const _wordCache = new Map();
function hasWord(text, words) {
  if (!text) return false;
  for (const w of words) {
    let re = _wordCache.get(w);
    if (!re) { re = WORD(w); _wordCache.set(w, re); }
    if (re.test(text)) return true;
  }
  return false;
}

const BREAKFAST = ["breakfast", "pancake", "waffle", "oatmeal", "porridge", "cereal", "omelet", "omelette", "frittata", "quiche", "hash", "granola", "french toast", "eggs benedict", "scrambled egg"];
const DESSERT_STRONG = ["cake", "cupcake", "cookie", "biscotti", "brownie", "blondie", "cheesecake", "shortcake", "custard", "mousse", "trifle", "parfait", "ice cream", "sorbet", "sherbet", "gelato", "sundae", "popsicle", "candy", "fudge", "toffee", "praline", "brittle", "frosting", "icing", "ganache", "dessert", "eclair", "meringue", "macaron", "macaroon", "baklava", "churro", "doughnut", "donut", "cannoli", "tiramisu", "flan", "creme brulee", "panna cotta", "compote", "marzipan"];
const DESSERT_WEAK = ["pie", "tart", "tartlet", "pudding", "crumble", "cobbler", "turnover", "strudel"];
const SAVOURY_GUARD = ["shepherd", "cottage", "pot pie", "meat", "savoury", "savory", "black pudding", "white pudding", "blood", "yorkshire", "kidney", "onion", "cheese", "spinach", "leek", "quiche"];
// The corpus is not monolingual — Spanish, French and Italian dish names come
// through verbatim, and "Pollo en Salsa" otherwise matched only "salsa".
const CHICKEN = ["chicken", "hen", "rooster", "wing", "drumstick", "thigh", "breast", "pollo", "poulet", "poule", "gallina", "frango", "huhn", "hahnchen"];
const POULTRY_OTHER = ["turkey", "duck", "goose", "poultry", "quail", "pheasant"];
const BEEF = ["beef", "steak", "brisket", "mince", "meatloaf", "meat loaf", "meatball", "roast beef", "veal", "hamburger", "burger patty", "carne", "ternera", "boeuf", "bœuf", "manzo", "rindfleisch", "bistec"];
const GAME = ["venison", "rabbit", "hare", "bison", "boar", "elk", "goat"];
// "Goat" is why this exists: goat's cheese and goat's milk are dairy, and
// without stripping them a roast aubergine was classified as a game dish.
const GAME_FALSE_FRIENDS = ["goat cheese", "goats cheese", "goat's cheese", "goat milk", "goats milk", "goat's milk", "goat butter", "goat yogurt", "goat curd"];
const PORK = ["pork", "bacon", "ham", "sausage", "chorizo", "ribs", "cerdo", "puerco", "porc", "maiale", "schwein", "jamon", "jambon", "salchicha", "saucisse", "salsiccia", "lardons"];
const LAMB = ["lamb", "mutton", "cordero", "agneau", "agnello", "lammfleisch"];
const SEAFOOD = ["fish", "salmon", "tuna", "cod", "prawn", "shrimp", "anchovy", "haddock", "mackerel", "crab", "lobster", "squid", "oyster", "clam", "mussel", "scallop", "sardine", "herring", "trout", "bass", "perch", "pike", "sole", "halibut", "eel", "caviar", "roe", "whitefish", "flounder", "turbot", "smelt", "shad", "crayfish", "crawfish", "terrapin", "shellfish", "seafood", "kipper", "whiting", "plaice", "bloater", "sturgeon", "mullet", "snapper", "pescado", "poisson", "pesce", "gambas", "camarones", "crevette", "atun", "thon", "bacalao", "morue", "marisco", "fruits de mer"];
const PASTA = ["pasta", "spaghetti", "penne", "fettuccine", "linguine", "rigatoni", "noodle", "lasagna", "macaroni", "ravioli", "gnocchi", "orzo"];
const VEGAN_WORDS = ["vegan", "tofu", "tempeh", "seitan", "plant-based"];
const VEGETARIAN_HINT = ["vegetable", "vegetarian", "veggie", "salad", "soup", "stew", "curry", "risotto", "casserole", "gratin", "ratatouille", "mushroom", "pumpkin", "lentil"];
const BAKING = ["bread", "loaf", "roll", "bun", "biscuit", "scone", "muffin", "bagel", "brioche", "croissant", "focaccia", "ciabatta", "baguette", "sourdough", "cornbread", "flatbread", "pita", "naan", "tortilla", "pretzel", "dough", "pastry", "crust"];
const SIDE = ["side", "sauce", "dressing", "dip", "relish", "chutney", "salsa", "gravy", "spread", "topping", "garnish", "jam", "jelly", "marmalade", "pickle", "pickled", "preserve", "condiment", "marinade", "rub", "seasoning", "stock", "broth", "brine", "syrup"];
const STARTER = ["starter", "appetizer", "appetiser", "canape", "tapas", "antipasto", "bruschetta", "crostini", "finger food", "snack"];
const VEGAN_BLOCKERS = ["milk", "cream", "butter", "cheese", "egg", "yogurt", "yoghurt", "honey", "gelatin", "whey", "casein", "lard", "bacon", "pancetta"];
// Plant foods that carry a dairy word. Stripped before the blocker test for
// the same reason GAME_FALSE_FRIENDS is stripped before the game test: a
// coconut milk curry is vegan, and "milk" matching inside "coconut milk"
// makes it vegetarian. `GroceryAisle.falseFriends` in the iOS app is the
// same list for the same words; the three classifiers have to agree.
const VEGAN_FALSE_FRIENDS = ["coconut milk", "coconut cream", "coconut butter", "coconut yogurt", "coconut yoghurt", "almond milk", "almond butter", "soy milk", "soya milk", "oat milk", "rice milk", "cashew milk", "cashew butter", "hemp milk", "peanut butter", "nut butter", "seed butter", "cocoa butter", "shea butter", "milk thistle", "cream of tartar", "buttermilk substitute", "butternut", "butterhead", "vegan butter", "vegan cheese", "vegan cream", "plant milk", "nutritional yeast"];
// Animal-derived, but not what the dish is about. These rule out the
// vegetarian labels without making the dish a meat dish.
const NON_VEG_TRACE = ["lard", "suet", "tallow", "dripping", "gelatin", "gelatine", "isinglass", "rennet", "anchovy", "fish sauce", "worcestershire", "chicken stock", "beef stock", "chicken broth", "beef broth", "bone broth", "meat stock", "bacon fat", "chicken bouillon", "beef bouillon", "chicken cube", "beef cube", "stock cube", "bouillon cube", "chicken powder", "chicken seasoning", "chicken base", "beef base", "oyster sauce", "shrimp paste", "lard oil"];
// "liver", "kidney" and bare "meat" match Diet.meatWords in the iOS app:
// without them "Liver and Onions" was a vegetarian dish wearing the dietary
// screen's own "not vegetarian" badge.
const MEAT_INGREDIENTS = ["chicken", "beef", "pork", "lamb", "bacon", "ham", "sausage", "mince", "steak", "salmon", "tuna", "prawn", "shrimp", "fish", "turkey", "duck", "veal", "mutton", "liver", "kidney", "meat", "prosciutto", "pancetta", "salami", "chorizo", "speck", "capicola", "coppa", "bresaola", "pastrami", "pepperoni", "guanciale", "lardon", "andouille", "kielbasa"];

function classifyRecipe(name, ingredientNames) {
  let n = (name || "").toLowerCase();
  for (const f of GAME_FALSE_FRIENDS) n = n.split(f).join(" ");
  const ing = (ingredientNames || []).join(" ").toLowerCase();
  // Stock and broth carry an animal's name but are not the dish's protein.
  let flesh = ing;
  for (const t of NON_VEG_TRACE) flesh = flesh.split(t).join(" ");
  for (const f of GAME_FALSE_FRIENDS) flesh = flesh.split(f).join(" ");
  // The same text again with the plant foods that carry a dairy word taken
  // out, for the VEGAN_BLOCKERS tests only. `ing` stays intact for everything
  // else, which is why this is a third string and not a narrowing of `flesh`.
  let dairy = ing;
  for (const f of VEGAN_FALSE_FRIENDS) dairy = dairy.split(f).join(" ");
  const hasIngredients = (ingredientNames || []).length > 0;
  const vegHint = hasWord(n, VEGETARIAN_HINT);
  const meatInIngredients = () =>
    hasWord(flesh, MEAT_INGREDIENTS) || hasWord(flesh, POULTRY_OTHER) ||
    hasWord(flesh, GAME) || hasWord(flesh, SEAFOOD);

  if (hasWord(n, BREAKFAST)) return "Breakfast";
  if (hasWord(n, DESSERT_STRONG)) return "Dessert";

  if (hasWord(n, CHICKEN) || hasWord(n, POULTRY_OTHER)) return "Chicken";
  if (hasWord(n, BEEF) || hasWord(n, GAME)) return "Beef";
  if (hasWord(n, PORK)) return "Pork";
  if (hasWord(n, LAMB)) return "Lamb";
  if (hasWord(n, SEAFOOD)) return "Seafood";
  if (hasWord(n, PASTA)) return "Pasta";

  if (hasWord(n, DESSERT_WEAK) && !hasWord(n, SAVOURY_GUARD)) return "Dessert";
  // A vegan-sounding title is believed only when the ingredient list does not
  // contradict it. "Tofu Curry" made with fish sauce is not a vegan dish, and
  // answering the category off the title alone is the same mistake that once
  // filed lard biscuits as vegetarian: a claim accepted without establishing
  // the negative. With no ingredients there is nothing to check it against,
  // and the title is the only evidence there is.
  if (
    hasWord(n, VEGAN_WORDS) &&
    !(hasIngredients &&
      (hasWord(dairy, VEGAN_BLOCKERS) || hasWord(ing, NON_VEG_TRACE) || meatInIngredients()))
  ) {
    return "Vegan";
  }
  if (vegHint && !hasIngredients) return "Vegetarian";

  const bakingTitle = hasWord(n, BAKING);
  if (bakingTitle && !(hasIngredients && meatInIngredients())) return "Baking";
  if (!bakingTitle) {
    if (hasWord(n, SIDE)) return "Side";
    if (hasWord(n, STARTER)) return "Starter";
  }

  if (hasIngredients) {
    if (hasWord(flesh, ["chicken", "hen"]) || hasWord(flesh, POULTRY_OTHER)) return "Chicken";
    if (hasWord(flesh, ["lamb", "mutton"])) return "Lamb";
    if (hasWord(flesh, ["pork", "bacon", "ham", "sausage", "prosciutto", "pancetta", "salami", "chorizo", "speck", "coppa", "pepperoni", "guanciale", "lardon", "kielbasa"])) return "Pork";
    // Generic offal and bare "meat" read as beef; species-qualified offal
    // ("chicken liver", "lamb's kidney") was claimed by the checks above.
    if (hasWord(flesh, ["beef", "steak", "veal", "mince", "meat", "liver", "kidney"]) || hasWord(flesh, GAME)) return "Beef";
    if (hasWord(flesh, SEAFOOD)) return "Seafood";
    if (hasWord(ing, PASTA)) return "Pasta";
    // Not "Baking if it has flour" — flour thickens soups too. A baked thing
    // has already been caught by the title rule above.
    if (hasWord(ing, NON_VEG_TRACE)) return "Side";
    // Soy protein says the dish is plant-based, not that it is vegan: a tofu
    // curry finished with butter is vegetarian. Same guard as the title rule
    // above, and needed in both places — the title rule sends "Tofu Curry"
    // here rather than answering it, so a check in only one of them leaves
    // the case open.
    if (hasWord(ing, ["tofu", "tempeh", "seitan"])) {
      return hasWord(dairy, VEGAN_BLOCKERS) ? "Vegetarian" : "Vegan";
    }
    // Safe to label meatless here: cakes went to Dessert, bread to Baking,
    // sauces and pickles to Side on their titles, and anything carrying lard,
    // stock or gelatin was sent to Side above.
    return hasWord(dairy, VEGAN_BLOCKERS) ? "Vegetarian" : "Vegan";
  }

  return "Starter";
}

async function wikibooksAllPages(env, limit, offset = 0) {
  // Walk all pages in Wikibooks Cookbook namespace 102 (not just "Recipe:"
  // prefix) to capture sub-recipes, ingredient guides with recipes, and full
  // cookbook chapters. `offset` skips pages an earlier /seed call already
  // handled, so a seed that ran out of subrequest budget can resume.
  const collected = [];
  let skip = offset;
  let cont = "";
  do {
    const params = new URLSearchParams({
      action: "query", list: "allpages", apnamespace: "102",
      aplimit: "500", format: "json",
    });
    if (cont) params.set("apcontinue", cont);
    const data = await jsonFetch(`${WIKI}?${params.toString()}`);
    // A null is the list walk itself failing — usually the invocation's
    // subrequest cap. Report the truncation rather than pretending the wiki
    // ended here.
    if (!data) return { pages: collected, listTruncated: true };
    const pages = (data.query && data.query.allpages) || [];
    for (const p of pages) {
      if (skip > 0) { skip--; continue; }
      collected.push({ id: `wb:${p.pageid}`, title: p.title });
      if (collected.length >= limit) return { pages: collected, listTruncated: false };
    }
    cont = data.continue ? data.continue.apcontinue : "";
  } while (cont && collected.length < limit);
  return { pages: collected, listTruncated: false };
}

// Give up after this many fetches fail in a row. jsonFetch returns null for
// any failure, and once the invocation's subrequest budget is spent every
// remaining fetch fails identically — iterating on is pure waste, and worse,
// it used to read as a successful seed with a plausible {added, failed}.
const SEED_ABORT_AFTER_NULLS = 5;

async function seedWikibooks(env, limit, batchSize, offset = 0) {
  let added = 0;
  let failed = 0;
  let fetchFailed = 0;
  let consecutiveNulls = 0;
  // First page whose fetch failed: where a resume should restart. Re-running
  // the pages after it is harmless — every write is INSERT OR REPLACE.
  let firstFailedIndex = -1;
  const categoryCounts = {};
  const { pages, listTruncated } = await wikibooksAllPages(env, limit, offset);
  outer:
  for (let i = 0; i < pages.length; i += batchSize) {
    const batch = pages.slice(i, i + batchSize);
    for (let j = 0; j < batch.length; j++) {
      const p = batch[j];
      try {
        const params = new URLSearchParams({ action: "parse", page: p.title, prop: "wikitext", format: "json" });
        const data = await jsonFetch(`${WIKI}?${params.toString()}`);
        if (!data) {
          fetchFailed++;
          if (firstFailedIndex < 0) firstFailedIndex = offset + i + j;
          if (++consecutiveNulls >= SEED_ABORT_AFTER_NULLS) break outer;
          continue;
        }
        consecutiveNulls = 0;
        const wikitext = data.parse && data.parse.wikitext && data.parse.wikitext["*"];
        if (!wikitext) continue;
        const parsed = parseWikitextRecipe(p.title, wikitext);
        if (!parsed) continue;
        // Strip the "Cookbook:" and "Cookbook:Recipe:" namespace prefixes.
        const name = p.title.replace(/^Cookbook:Recipe:/i, "").replace(/^Cookbook:/i, "").replace(/_/g, " ").trim();
        const category = classifyRecipe(name, parsed.ingredients.map((x) => x.name));
        categoryCounts[category] = (categoryCounts[category] || 0) + 1;
        // Five placeholders for five bound values. This statement used to have
        // four, with `instructions` hard-coded to '' — so every Wikibooks
        // recipe was stored with an empty method, and the fifth bound value
        // (the method itself) went nowhere. `parseWikitextRecipe` accepts a
        // recipe on instructions alone, so thousands of rows landed with an
        // ingredient list and no directions at all.
        // Upsert, not REPLACE, for the same reason as `storeMealFromTmdb`:
        // REPLACE would zero the rating aggregates and facet ids on every
        // re-run of a seed the code promises is harmless to repeat.
        await env.DB.prepare(
          "INSERT INTO recipes (id,name,category,area,instructions,thumb_url,youtube_url,tags,source) VALUES (?,?,?,?,?, '', '', 'wikibooks', 'wikibooks') " +
          "ON CONFLICT(id) DO UPDATE SET name=excluded.name, category=excluded.category, instructions=excluded.instructions"
        ).bind(p.id, name, category, "", parsed.instructions).run();
        // Same clear-then-write as `storeMealFromTmdb`: a page edited down
        // to fewer ingredient lines must not keep its old tail positions.
        await env.DB.prepare("DELETE FROM ingredients WHERE recipe_id=?").bind(p.id).run();
        if (parsed.ingredients.length) {
          const values = parsed.ingredients.map((x) => `(?,?,?,?)`).join(",");
          const stmt = `INSERT OR REPLACE INTO ingredients (recipe_id,position,name,measure) VALUES ${values}`;
          const binds = parsed.ingredients.flatMap((x) => [p.id, x.position, x.name, x.measure]);
          await env.DB.prepare(stmt).bind(...binds).run();
        }
        added++;
      } catch (_) {
        // Counted rather than swallowed. A systematic error — a bind mismatch,
        // a schema change — used to read identically to "nothing on this page
        // was parseable", which is how the instructions bug above went
        // unnoticed through a full 5,000-page seed.
        failed++;
      }
    }
  }
  const incomplete = fetchFailed > 0 || listTruncated;
  return {
    added, failed, fetchFailed, categoryCounts, incomplete,
    // Where the next invocation should pick up. When no fetch failed but the
    // page list itself was cut short, everything listed was processed and the
    // resume point is right after it.
    nextOffset: incomplete ? (firstFailedIndex >= 0 ? firstFailedIndex : offset + pages.length) : null,
  };
}

// ---- Seed all TheMealDB ----
async function seedTheMealDB(env) {
  let added = 0;
  let fetchFailed = 0;
  let consecutiveNulls = 0;
  outer:
  for (const cat of CATEGORIES) {
    const data = await jsonFetch(`${THEMEALDB}/filter.php?c=${encodeURIComponent(cat)}`);
    if (!data) {
      fetchFailed++;
      if (++consecutiveNulls >= SEED_ABORT_AFTER_NULLS) break;
      continue;
    }
    consecutiveNulls = 0;
    const summaries = data.meals || [];
    for (const s of summaries) {
      const det = await jsonFetch(`${THEMEALDB}/lookup.php?i=${s.idMeal}`);
      if (!det) {
        fetchFailed++;
        if (++consecutiveNulls >= SEED_ABORT_AFTER_NULLS) break outer;
        continue;
      }
      consecutiveNulls = 0;
      const raw = det.meals && det.meals[0];
      if (raw) { await storeMealFromTmdb(env, raw); added++; }
    }
  }
  // Rerunning /seed?source=themealdb is cheap and idempotent, so incomplete
  // runs are reported rather than made resumable.
  return { added, fetchFailed, incomplete: fetchFailed > 0 };
}

// Cache-Control on the read endpoints.
//
// The corpus only changes when somebody reseeds it, so every GET here is
// safely cacheable — by Cloudflare's edge, and by the URLSession cache on the
// phone. Without these headers neither cached anything and identical requests
// paid full price every time. Recipe bodies never change once written, so they
// get the long window; listings get a day because a reseed adds rows.
const CACHE_DETAIL = "public, max-age=86400, stale-while-revalidate=604800";
const CACHE_LISTING = "public, max-age=3600, stale-while-revalidate=86400";

function jsonResponse(data, status = 200, cacheControl = null) {
  const headers = { "Content-Type": "application/json", "Access-Control-Allow-Origin": "*" };
  if (cacheControl) headers["Cache-Control"] = cacheControl;
  return new Response(JSON.stringify(data), { status, headers });
}

function authorized(request, env) {
  // Fail closed: no token means seeding is disabled, not open. The Worker URL
  // ships inside the app binary, so "open until configured" left /seed — and
  // the D1 daily write quota — available to anyone who extracted it.
  if (!env.SEED_TOKEN) return false;
  const h = request.headers.get("X-Seed-Token") || "";
  // `timingSafeEqual`, not `===`: this is a secret compare, and `===`
  // returns at the first differing byte. util.js owns the one copy.
  return timingSafeEqual(h, String(env.SEED_TOKEN));
}

/**
 * The TheMealDB-shaped read API, unchanged.
 *
 * Shipped builds of the app call these four paths and will keep calling
 * them until everyone has updated, so they answer exactly what they always
 * did — same field names, same `{"meals": null}` for an empty result, same
 * lazy backfill from TheMealDB for an id the corpus has not seen.
 *
 * Nothing new should be added here. `/v2/recipes` is where filters, sorts,
 * paging and ratings live; this is a compatibility surface with a finite
 * life.
 */
async function handleShim(request, env, path, url) {
  if (path === "/categories.php") {
    return jsonResponse(
      { categories: CATEGORIES.map((c) => ({ strCategory: c })) }, 200, CACHE_LISTING);
  }

  if (path === "/filter.php") {
    const c = url.searchParams.get("c");
    const i = url.searchParams.get("i");
    if (c) {
      let rows = await dbSummariesByCategory(env, c);
      if (rows.length === 0) rows = await tmdbByCategory(env, c);
      return jsonResponse({ meals: rows.length ? rows : null }, 200, CACHE_LISTING);
    }
    if (i) {
      const rows = await dbSummariesByIngredient(env, i);
      return jsonResponse({ meals: rows.length ? rows : null }, 200, CACHE_LISTING);
    }
    return jsonResponse({ meals: null });
  }

  if (path === "/lookup.php") {
    // Batch form. Deliberately a *different* parameter from `i` rather than
    // a comma-separated `i`: a deployment that predates this code answers
    // an unknown parameter with {"meals":null} and no side effect, which is
    // exactly the signal the client uses to fall back to one-at-a-time.
    const ids = url.searchParams.get("ids");
    if (ids) {
      const meals = await dbFullMeals(env, ids.split(",").map((s) => s.trim()));
      // "Not found" is not immutable the way a recipe body is: the id may
      // simply not have been seeded yet. Caching the negative answer for a
      // day kept recipes unopenable long after their rows landed in D1.
      if (!meals.length) return jsonResponse({ meals: null });
      return jsonResponse({ meals }, 200, CACHE_DETAIL);
    }
    const id = url.searchParams.get("i");
    if (!id) return jsonResponse({ meals: null });
    let meal = await dbFullMeal(env, id);
    // tmdbByCategory stores summary-only stub rows when a category is
    // browsed before its details exist. A stub has to read as "missing"
    // here, or the lazy backfill below never runs and an empty recipe —
    // one the dietary screen cannot check a single ingredient of — is
    // served and cached instead. tmdbDetail's INSERT OR REPLACE repairs
    // the row for good on the first successful lookup.
    if ((!meal || isTmdbStub(meal)) && id.startsWith("5")) {
      const fresh = await tmdbDetail(env, id);
      if (fresh) meal = fresh;
    }
    if (!meal) return jsonResponse({ meals: null });
    // A stub that survived (TheMealDB unreachable) is better than nothing,
    // but must not be pinned into the edge cache for a day.
    return jsonResponse({ meals: [meal] }, 200, isTmdbStub(meal) ? null : CACHE_DETAIL);
  }

  if (path === "/search.php") {
    const s = url.searchParams.get("s");
    if (!s) return jsonResponse({ meals: null });
    const meals = await dbSearch(env, s);
    return jsonResponse({ meals: meals.length ? meals : null }, 200, CACHE_LISTING);
  }

  return null;
}

/**
 * Dispatch table for the /v2 and /auth surfaces.
 *
 * Every handler returns `{ status, body, cache }` or null for "not mine",
 * and each is tried in turn. A table rather than a chain of `if (path ===
 * …)` because the handlers own their own path matching — they have to,
 * since most of their routes carry ids — and the router's only job is to
 * find the first one that claims the request.
 */
const HANDLERS = [
  (request, env, path) => handleAuth(request, env, path),
  (request, env, path, viewer) => handleShare(request, env, path, viewer),
  (request, env, path, viewer) => handleRatings(request, env, path, viewer),
  (request, env, path, viewer) => handleTaste(request, env, path, viewer),
  (request, env, path, viewer) => handleRecipes(request, env, path, viewer),
  (request, env, path) => handleHouseholds(request, env, path),
  (request, env, path) => handleProfile(request, env, path),
  (request, env, path) => handleGrocery(request, env, path),
];

const CACHE_BY_NAME = { listing: CACHE_LISTING, detail: CACHE_DETAIL };

/**
 * Whether a request needs the signed-in user resolved before dispatch.
 *
 * Resolving it costs one indexed query, so it is skipped for the paths
 * that could not use it. `/auth/*` is excluded because those handlers do
 * their own thing with the header — half of them are how you get a token
 * in the first place.
 */
function wantsViewer(path) {
  return path.startsWith("/v2/") && !path.startsWith("/v2/grocery/");
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/$/, "");

    // The app sends Authorization on every /v2 call, which makes these
    // cross-origin preflighted from a browser. Answering here rather than
    // per-route keeps one copy of the header list.
    if (request.method === "OPTIONS") {
      return new Response(null, {
        status: 204,
        headers: {
          "Access-Control-Allow-Origin": "*",
          "Access-Control-Allow-Methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
          "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Seed-Token",
          "Access-Control-Max-Age": "86400",
        },
      });
    }

    try {
      if (path === "/health") {
        const n = await env.DB.prepare("SELECT COUNT(*) c FROM recipes").first();
        return jsonResponse({ ok: true, recipes: n ? n.c : 0 });
      }

      if (path === "/stats") {
        const r = await env.DB.prepare("SELECT COUNT(*) c FROM recipes").first();
        const i = await env.DB.prepare("SELECT COUNT(*) c FROM ingredients").first();
        const s = await env.DB.prepare("SELECT source, COUNT(*) c FROM recipes GROUP BY source").all();
        // Every count here is wrapped: a database that has not run the v2
        // migration yet still answers /stats, with the new tables absent
        // rather than the whole endpoint 500ing.
        const count = async (table) => {
          try {
            const row = await env.DB.prepare(`SELECT COUNT(*) c FROM ${table}`).first();
            return row ? row.c : 0;
          } catch {
            return null;
          }
        };
        return jsonResponse({
          recipes: r ? r.c : 0,
          ingredients: i ? i.c : 0,
          sources: s.results || [],
          users: await count("users"),
          ratings: await count("ratings"),
          households: await count("households"),
          groceryItems: await count("grocery_items"),
          groceryProducts: await count("grocery_products"),
          sharedRecipes: await count("recipe_imports"),
        });
      }

      // --- the v2 and auth surfaces ---
      if (path.startsWith("/v2/") || path.startsWith("/auth/")) {
        const viewer = wantsViewer(path) ? await currentUser(request, env) : null;
        for (const handler of HANDLERS) {
          const result = await handler(request, env, path, viewer);
          if (!result) continue;
          if (result.raw) return result.raw;
          return jsonResponse(result.body, result.status, CACHE_BY_NAME[result.cache] || null);
        }
        return jsonResponse({ error: "not_found", path }, 404);
      }

      // --- scanning ---
      //
      // The paths that call a model need a signed-in account. The Worker URL
      // ships inside the app binary, exactly as it does for /seed, and an
      // ungated model call spends the deployment's daily neurons for whoever
      // extracted it — after which every real user's scan answers
      // `vision_unavailable`. The phone-read paths (`read`, `lines`) cost no
      // neurons and stay open, so a shelf the phone read itself still works
      // signed out and still works on a deployment with no AI at all.
      if (path === "/scan") {
        const result = await handleScan(request, env, {
          viewer: () => currentUser(request, env),
        });
        return jsonResponse(result.body, result.status);
      }

      if (path === "/scan/agree" && request.method === "POST") {
        if (!authorized(request, env)) return jsonResponse({ error: "unauthorized" }, 401);
        return jsonResponse({ licences: await acceptModelLicences(env) });
      }

      if (path === "/scan/probe" && request.method === "POST") {
        if (!authorized(request, env)) return jsonResponse({ error: "unauthorized" }, 401);
        const result = await handleScanProbe(request, env);
        return jsonResponse(result.body, result.status);
      }

      if (path === "/scan/health") {
        // Each check runs every vision model, so it is the operator's only.
        if (!authorized(request, env)) return jsonResponse({ error: "unauthorized" }, 401);
        const result = await handleScanHealth(env);
        return jsonResponse(result.body, result.status);
      }

      if (path === "/image") {
        const result = await handleImage(request, env);
        return jsonResponse(result.body, result.status, result.status === 200 ? CACHE_LISTING : null);
      }

      // --- the TheMealDB-shaped shim, for shipped builds ---
      const shimmed = await handleShim(request, env, path, url);
      if (shimmed) return shimmed;

      // --- batch jobs ---
      if (path === "/grocery/embed" && request.method === "POST") {
        if (!authorized(request, env)) return jsonResponse({ error: "unauthorized" }, 401);
        const batch = parseInt(url.searchParams.get("batch") || "", 10);
        const batches = parseInt(url.searchParams.get("batches") || "", 10);
        const after = parseInt(url.searchParams.get("after") || "", 10);
        const result = await embedItems(env, {
          batch: Number.isFinite(batch) ? Math.min(Math.max(batch, 1), 200) : 100,
          batches: Number.isFinite(batches) ? Math.min(Math.max(batches, 1), 10) : 3,
          rebuild: url.searchParams.get("rebuild") === "1",
          after: Number.isFinite(after) ? Math.max(after, 0) : 0,
        });
        // 206 while there is more to do, the same contract the wikibooks
        // seed uses: POST again until `remaining` is 0. A rebuild resumes
        // by passing the response's `nextAfter` back as `?after=`.
        return jsonResponse(result, result.remaining ? 206 : 200);
      }

      if (path === "/taste/recompute" && request.method === "POST") {
        if (!authorized(request, env)) return jsonResponse({ error: "unauthorized" }, 401);
        const k = parseInt(url.searchParams.get("k") || "", 10);
        return jsonResponse(await recomputeTaste(env, { k: Number.isFinite(k) ? k : null }));
      }

      if (path === "/seed" && request.method === "POST") {
        if (!authorized(request, env)) return jsonResponse({ error: "unauthorized" }, 401);
        const source = url.searchParams.get("source") || "themealdb";
        if (source === "categories") {
          return jsonResponse({ seeded: "categories", ...(await seedCategories(env)) });
        }
        // The corpus was loaded without ever running the classifier over it,
        // so every recipe had a null cook time and the diet, method, time and
        // occasion chips matched nothing. This fills all of it in. Paged: 144k
        // rows is far past one invocation's budget, so a 206 and `nextAfter`
        // means POST again with after=<id>.
        if (source === "classify") {
          const after = url.searchParams.get("after") || "";
          const limit = Math.min(1000, parseInt(url.searchParams.get("limit") || "400", 10));
          const result = await backfillClassification(env, { after, limit });
          return jsonResponse({ seeded: "classify", ...result }, result.incomplete ? 206 : 200);
        }
        if (source === "counts") {
          return jsonResponse({ seeded: "counts", facets: await refreshCategoryCounts(env) });
        }
        if (source === "wikibooks") {
          const limit = parseInt(url.searchParams.get("limit") || "5000", 10);
          const offset = parseInt(url.searchParams.get("offset") || "0", 10);
          const result = await seedWikibooks(env, limit, 25, offset);
          const body = {
            seeded: "wikibooks", added: result.added, failed: result.failed,
            fetchFailed: result.fetchFailed, incomplete: result.incomplete,
            categories: result.categoryCounts,
          };
          // An exhausted subrequest budget is not success. 206 plus nextOffset
          // tells the caller to POST again with offset=nextOffset until the
          // response comes back complete.
          if (result.incomplete) body.nextOffset = result.nextOffset;
          return jsonResponse(body, result.incomplete ? 206 : 200);
        }
        const result = await seedTheMealDB(env);
        return jsonResponse(
          { seeded: "themealdb", added: result.added, fetchFailed: result.fetchFailed, incomplete: result.incomplete },
          result.incomplete ? 206 : 200
        );
      }

      return jsonResponse({ error: "not_found", path }, 404);
    } catch (err) {
      // A handler that threw an HttpError meant a status, not a crash.
      // Everything else is a 500 and gets logged with its stack, because a
      // 500 the logs cannot explain is the expensive kind.
      if (err instanceof HttpError) {
        return jsonResponse({ error: err.message, ...err.extra }, err.status);
      }
      // The stack goes to the log, where it is useful. The message does not
      // go to the caller: an unexpected throw here is usually D1 talking, and
      // its text names tables, columns and constraints to anyone who can
      // provoke one — a duplicate signup is enough.
      console.error("unhandled", err && err.stack ? err.stack : err);
      return jsonResponse({ error: "server_error" }, 500);
    }
  },
};
