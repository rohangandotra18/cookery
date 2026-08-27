/**
 * The recipe database: categories, browsing, search, detail.
 *
 * The old API was TheMealDB's shape — /filter.php?c=, /lookup.php?i= — and
 * it decided a lot for us. One category axis, no filters that compose, no
 * sort, `LIKE '%term%'` for search across 144k rows, and a listing row that
 * carried a name and a photo and nothing a person could choose between.
 *
 * This is the replacement:
 *
 *   GET /v2/categories                  every facet and its categories, with counts
 *   GET /v2/recipes?course=&cuisine=&diet=&method=&time=&maxMinutes=&
 *                   ingredient=&q=&sort=&cursor=&limit=
 *   GET /v2/recipes/:id                 one recipe, in full
 *   GET /v2/recipes/:id/similar         more like this one
 *
 * Two things make it fast rather than merely tidier. Filters are integer
 * category ids joined through `recipe_categories`, so a three-facet browse
 * is three index intersections rather than three string comparisons per
 * row. And paging is a keyset cursor — `(score, id) < (?, ?)` — not
 * OFFSET, so page 40 costs the same as page 1 instead of making SQLite
 * walk and discard 40 pages of rows.
 *
 * `/filter.php`, `/lookup.php`, `/search.php` and `/categories.php` still
 * answer, in their exact old shape, from `shim.js`. They are what shipped
 * builds call.
 */

import { ftsQuery, intParam, notFound, slugify } from "./util.js";

/**
 * The facets, in the order the app shows them.
 *
 * `course` is the primary axis — it is what the Cook tab's top row is —
 * and every recipe has exactly one. The rest are optional refinements a
 * recipe may have none, one or several of.
 */
export const FACETS = ["course", "cuisine", "diet", "method", "time", "occasion"];

/**
 * The seed taxonomy.
 *
 * Course carries the same thirteen buckets the corpus was classified into,
 * unchanged, because 144k recipes are already filed under them and a
 * rename here is a full-table rewrite there. The other facets are new and
 * are filled by the classifier in `classify()` below.
 */
export const TAXONOMY = {
  course: [
    // Main, Snack and Other were added because the axis could not answer
    // "what's for dinner". Nine of the original thirteen say what is *in* a
    // dish (chicken, beef, pasta) or what diet it suits, and only four —
    // breakfast, dessert, side, starter — say when it is eaten. So there was
    // no way to ask for a main course, none for a snack, and nowhere for a
    // recipe whose own category matched nothing to land.
    //
    // They sit alongside the original thirteen rather than replacing them: a
    // recipe keeps the one course it was imported under, and these are a
    // second `recipe_categories` row. `applyClassification` reads `course_id`
    // from the first course slug, which is still the imported one, so nothing
    // already filed moves.
    ["main", "Main", "fork.knife"],
    ["chicken", "Chicken", "bird"],
    ["beef", "Beef", "fork.knife"],
    ["seafood", "Seafood", "fish"],
    ["pasta", "Pasta", "fork.knife.circle"],
    ["vegetarian", "Vegetarian", "leaf"],
    ["vegan", "Vegan", "carrot"],
    ["breakfast", "Breakfast", "sun.horizon"],
    ["pork", "Pork", "fork.knife"],
    ["lamb", "Lamb", "fork.knife"],
    ["dessert", "Dessert", "birthday.cake"],
    ["baking", "Baking", "oven"],
    ["side", "Side", "takeoutbag.and.cup.and.straw"],
    ["starter", "Starter", "sparkles"],
    ["snack", "Snack", "popcorn"],
    ["other", "Other", "square.grid.2x2"],
  ],
  cuisine: [
    ["american", "American", ""], ["british", "British", ""], ["chinese", "Chinese", ""],
    ["french", "French", ""], ["greek", "Greek", ""], ["indian", "Indian", ""],
    ["italian", "Italian", ""], ["japanese", "Japanese", ""], ["korean", "Korean", ""],
    ["mexican", "Mexican", ""], ["moroccan", "Moroccan", ""], ["spanish", "Spanish", ""],
    ["thai", "Thai", ""], ["turkish", "Turkish", ""], ["vietnamese", "Vietnamese", ""],
    ["middle-eastern", "Middle Eastern", ""], ["caribbean", "Caribbean", ""],
    ["german", "German", ""], ["polish", "Polish", ""], ["portuguese", "Portuguese", ""],
    ["russian", "Russian", ""], ["irish", "Irish", ""], ["dutch", "Dutch", ""],
    ["egyptian", "Egyptian", ""], ["filipino", "Filipino", ""], ["jamaican", "Jamaican", ""],
    ["kenyan", "Kenyan", ""], ["malaysian", "Malaysian", ""], ["tunisian", "Tunisian", ""],
    ["ukrainian", "Ukrainian", ""], ["canadian", "Canadian", ""], ["croatian", "Croatian", ""],
    ["norwegian", "Norwegian", ""], ["unknown", "Other", ""],
  ],
  diet: [
    ["vegetarian", "Vegetarian", "leaf"],
    ["vegan", "Vegan", "carrot"],
    ["pescatarian", "Pescatarian", "fish"],
    ["gluten-free", "Gluten free", "circle.slash"],
    ["dairy-free", "Dairy free", "drop.triangle"],
    ["nut-free", "Nut free", "exclamationmark.shield"],
    // No "low carb" or "high protein" here on purpose: both are claims
    // about grams, the corpus carries no nutrition data, and a chip that
    // filters on a guess is worse than no chip.
  ],
  method: [
    ["one-pot", "One pot", "circle.circle"],
    ["no-cook", "No cook", "snowflake"],
    ["slow-cooker", "Slow cooker", "clock"],
    ["air-fryer", "Air fryer", "wind"],
    ["grill", "Grill", "flame"],
    ["oven", "Oven", "oven"],
    ["stovetop", "Stovetop", "cooktop"],
    ["baked", "Baked", "birthday.cake"],
  ],
  time: [
    ["under-15", "Under 15 min", "bolt"],
    ["under-30", "Under 30 min", "timer"],
    ["under-60", "Under an hour", "clock"],
    ["over-60", "An hour or more", "hourglass"],
  ],
  occasion: [
    ["weeknight", "Weeknight", "moon"],
    ["meal-prep", "Meal prep", "square.stack.3d.up"],
    ["party", "Party", "party.popper"],
    ["holiday", "Holiday", "gift"],
    ["kids", "Kid friendly", "figure.child"],
    ["budget", "Budget", "dollarsign.circle"],
  ],
};

const SORTS = {
  // The default. Wilson lower bound on the ratings, which is what makes a
  // 4.9-from-200 outrank a 5.0-from-1 rather than the other way round.
  best: "r.score DESC, r.id DESC",
  new: "r.created_at DESC, r.id DESC",
  quick: "COALESCE(r.minutes, 9999) ASC, r.score DESC, r.id DESC",
  simple: "r.ingredient_count ASC, r.score DESC, r.id DESC",
  popular: "r.rating_count DESC, r.score DESC, r.id DESC",
  name: "r.name ASC, r.id ASC",
};

const MAX_LIMIT = 100;
const DEFAULT_LIMIT = 40;

// ---------------------------------------------------------------------
// Category lookups
// ---------------------------------------------------------------------

/**
 * (facet, slug) -> id, read once per isolate.
 *
 * The table is a couple of hundred rows and never changes inside a
 * deployment, so caching it in module scope turns every filter lookup
 * from a query into a Map read. `/v2/categories` still reads through to
 * D1 for the counts.
 */
let categoryCache = null;

export async function categoryIndex(env) {
  if (categoryCache) return categoryCache;
  const rows = await env.DB.prepare(
    `SELECT id, facet, slug, title, icon, sort, recipe_count FROM categories`,
  ).all();
  const index = new Map();
  for (const row of rows.results || []) index.set(`${row.facet}:${row.slug}`, row);
  categoryCache = index;
  return index;
}

export function invalidateCategoryCache() {
  categoryCache = null;
}

async function categoryId(env, facet, slug) {
  if (!slug) return null;
  const index = await categoryIndex(env);
  return index.get(`${facet}:${slugify(slug)}`)?.id ?? null;
}

/** Seed `categories` from TAXONOMY. Idempotent; safe to re-run after edits. */
export async function seedCategories(env) {
  const statements = [];
  for (const facet of FACETS) {
    (TAXONOMY[facet] || []).forEach(([slug, title, icon], position) => {
      statements.push(
        env.DB.prepare(
          `INSERT INTO categories (facet, slug, title, icon, sort)
           VALUES (?, ?, ?, ?, ?)
           ON CONFLICT (facet, slug) DO UPDATE
             SET title = excluded.title, icon = excluded.icon, sort = excluded.sort`,
        ).bind(facet, slug, title, icon, position),
      );
    });
  }
  await env.DB.batch(statements);
  invalidateCategoryCache();
  return { facets: FACETS.length, categories: statements.length };
}

// ---------------------------------------------------------------------
// Classification
// ---------------------------------------------------------------------

const DIET_BLOCKERS = {
  vegetarian: /\b(chicken|beef|pork|lamb|bacon|ham|turkey|duck|veal|sausage|anchov|fish|salmon|tuna|shrimp|prawn|crab|lobster|gelatin|lard)\b/,
  vegan: /\b(chicken|beef|pork|lamb|bacon|ham|turkey|duck|veal|sausage|anchov|fish|salmon|tuna|shrimp|prawn|crab|lobster|gelatin|lard|milk|cream|butter|cheese|yog(h)?urt|egg|honey|mayonnaise|ghee)\b/,
  pescatarian: /\b(chicken|beef|pork|lamb|bacon|ham|turkey|duck|veal|sausage|lard)\b/,
  "gluten-free": /\b(flour|bread|pasta|noodle|barley|rye|couscous|semolina|cracker|panko|breadcrumb|beer|soy sauce|farro|bulgur|seitan)\b/,
  "dairy-free": /\b(milk|cream|butter|cheese|yog(h)?urt|ghee|custard|buttermilk|mascarpone|ricotta|parmesan)\b/,
  "nut-free": /\b(almond|cashew|walnut|pecan|pistachio|hazelnut|macadamia|peanut|praline|nutella|marzipan)\b/,
};

/**
 * The course slugs, so `classify` can tell a real one from a category string
 * that happens to be free text.
 */
const COURSE_SLUGS = new Set(TAXONOMY.course.map(([slug]) => slug));

/**
 * What the web calls a course, mapped to what we call one.
 *
 * `recipeCategory` in schema.org is free text, and the values that actually
 * turn up are "Main Course", "Dinner", "Appetizer", "Side Dish" — none of
 * which is a slug. They used to resolve to nothing at all, so a shared recipe
 * from an ordinary recipe site got no course row and could not be browsed to.
 */
const COURSE_ALIASES = {
  "main-course": "main",
  "main-dish": "main",
  "main-dishes": "main",
  mains: "main",
  entree: "main",
  entrees: "main",
  dinner: "main",
  lunch: "main",
  supper: "main",
  appetizer: "starter",
  appetizers: "starter",
  "appetizers-and-snacks": "starter",
  "hors-doeuvres": "starter",
  starters: "starter",
  "side-dish": "side",
  "side-dishes": "side",
  sides: "side",
  desserts: "dessert",
  puddings: "dessert",
  pudding: "dessert",
  snacks: "snack",
  breads: "baking",
  bread: "baking",
  brunch: "breakfast",
};

/**
 * Dishes that are a snack rather than a course.
 *
 * Title-only and deliberately narrow. A snack is a thing you eat between meals
 * and there is no field for that, so the honest evidence is what it is called.
 * Guessing from ingredients would file most of the corpus as a snack.
 */
const SNACK_WORDS =
  /\b(snack|dip|dips|salsa|guacamole|hummus|popcorn|trail mix|granola bar|energy ball|energy bite|cracker|crackers|chips|crisps|nachos|pretzel|pretzels|jerky|nut mix|party mix|canape|canapes|bar snack)\b/;

/**
 * Courses that are not the main event. A dish that is none of these is dinner.
 */
const NOT_MAIN = new Set([
  "breakfast", "dessert", "baking", "side", "starter", "snack",
]);

const METHOD_HINTS = [
  ["slow-cooker", /\b(slow cooker|crock ?pot|slow-cooked)\b/],
  ["air-fryer", /\bair fryer\b/],
  ["grill", /\b(grill|barbecue|bbq|char ?grill|broil)\b/],
  ["no-cook", /\b(no[- ]cook|uncooked|raw)\b/],
  ["one-pot", /\b(one[- ](pot|pan|tray)|sheet ?pan|traybake)\b/],
  ["oven", /\b(oven|bake|roast|preheat)\b/],
  ["stovetop", /\b(saucepan|frying pan|skillet|hob|stovetop|simmer|sauté|saute)\b/],
  ["baked", /\b(bake|baking|batter|dough|proof|knead)\b/],
];

const OCCASION_HINTS = [
  ["meal-prep", /\b(meal ?prep|make ahead|batch|freeze|freezer)\b/],
  ["party", /\b(party|crowd|platter|canap|buffet|potluck)\b/],
  ["holiday", /\b(christmas|thanksgiving|easter|diwali|eid|hanukkah|new year)\b/],
  ["kids", /\b(kid|child|lunchbox|family[- ]friendly)\b/],
  ["budget", /\b(budget|cheap|store ?cupboard|pantry staple|frugal)\b/],
];

/**
 * "Stirring every 5 minutes" is a cadence, not five more minutes of cooking.
 * Blanked before anything is summed, so it cannot be counted as time.
 */
const CADENCE =
  /\b(?:every|each)\s+\d+(?:\.\d+)?\s*(?:-|to|–)?\s*\d*\s*(?:hours?|hrs?|minutes?|mins?|seconds?|secs?)\b/g;

/**
 * How long the food keeps, which is not how long it takes to make.
 *
 * "Keeps in an airtight tin for up to 48 hours" is the closing line of a great
 * many recipes in the corpus, and counted as cook time it lands a batch of
 * cookies in "an hour or more" — or, past the cap, at a flat eight hours. Only
 * long figures are dropped, so "cool in the fridge for 20 minutes" still counts.
 */
const HOLDING =
  /\b(keeps?|kept|stores?|stored|storage|storing|airtight|leftovers?|fridge|freezer|refrigerat\w*)\b/;

const HOLDING_FLOOR = 240;

/**
 * Durations written as words. Longest phrase first, and each match is blanked,
 * because "half an hour" also contains "an hour" — adding both files a
 * thirty-minute bake as ninety.
 *
 * The same table `RecipeTimeEstimator.wordedDurations` carries on the phone, so
 * the two ends of the app read the same sentence the same way.
 */
const WORDED_DURATIONS = [
  [/\bquarter of an hour\b/g, 15],
  [/\ba couple of minutes\b/g, 2],
  [/\bhalf an hour\b/g, 30],
  [/\ba few minutes\b/g, 3],
  [/\ban hour\b/g, 60],
  [/\ba minute\b/g, 1],
  [/\ba moment\b/g, 1],
];

const unitScale = (unit) => (/^h/.test(unit) ? 60 : /^s/.test(unit) ? 1 / 60 : 1);

/** One duration we will believe, and a ceiling for a whole recipe. */
const STEP_CAP = 480;
const TOTAL_CAP = 1440;

/**
 * Read minutes out of instructions.
 *
 * Sums the durations mentioned rather than taking the largest, because a
 * recipe that says "simmer 20 minutes" then "bake 40 minutes" takes an
 * hour, not forty.
 *
 * Four things it deliberately does not count, each of which it used to:
 *
 * - **Fractions.** The old pattern needed a digit immediately before the unit,
 *   so "1/2 hour" matched at the `2`, and a half-hour bake was recorded as two
 *   hours. "1 1/2 hours" came out as 120 the same way. Both are read here
 *   before the bare-number pass, which then cannot claim the same digits again.
 * - **Cadences.** "Simmer for 20 minutes, stirring every 5 minutes" is twenty
 *   minutes, not twenty-five.
 * - **Shelf life.** See `HOLDING`.
 * - **Alternatives.** "Chill 30 minutes, or up to 24 hours" names one wait
 *   twice, not two waits.
 *
 * The cap is per number as well as overall. Capping only the sum meant every
 * long recipe reported exactly eight hours, so a stew and a two-day cure were
 * the same number.
 */
export function estimateMinutes(text) {
  if (!text) return null;
  let source = String(text).toLowerCase().replace(CADENCE, " ");
  let total = 0;

  // Blanks what it consumed, so a later, looser pattern cannot read the same
  // digits twice. The same trick, and for the same reason, as `matches()` in
  // Sources/Pantry/Cook/RecipeTimeEstimator.swift.
  const take = (pattern, toMinutes) => {
    source = source.replace(pattern, (...groups) => {
      const blank = " ".repeat(groups[0].length);
      const index = groups[groups.length - 2];
      const minutes = toMinutes(groups);
      if (!Number.isFinite(minutes) || minutes <= 0) return blank;
      // The sentence this number sits in, not the whole recipe: a storage line
      // three paragraphs away must not delete the baking time.
      const start = source.lastIndexOf(".", index) + 1;
      const clause = source.slice(start, index + groups[0].length);
      if (/\bor\s+(?:up to\s+)?$/.test(source.slice(start, index))) return blank;
      if (minutes > HOLDING_FLOOR && HOLDING.test(clause)) return blank;
      total += Math.min(STEP_CAP, minutes);
      return blank;
    });
  };

  // "1 1/2 hours" and "1/2 hour", first.
  take(
    /(?:(\d+)\s+)?(\d+)\s*\/\s*(\d+)\s*(hours?|hrs?|minutes?|mins?)\b/g,
    (g) => (Number(g[1] || 0) + Number(g[2]) / Number(g[3])) * unitScale(g[4]),
  );
  // A range ("20-25 minutes") counts as its upper end: that is what a person
  // planning a Tuesday needs to budget for.
  take(
    /(\d+(?:\.\d+)?)\s*(?:-|–|to)\s*(\d+(?:\.\d+)?)\s*(hours?|hrs?|minutes?|mins?|seconds?|secs?)\b/g,
    (g) => Number(g[2]) * unitScale(g[3]),
  );
  take(
    /(\d+(?:\.\d+)?)\s*(hours?|hrs?|minutes?|mins?|seconds?|secs?)\b/g,
    (g) => Number(g[1]) * unitScale(g[2]),
  );
  for (const [phrase, minutes] of WORDED_DURATIONS) {
    take(phrase, () => minutes);
  }

  if (total <= 0) return null;
  // At least a minute: "sear 30 seconds" is half a minute, and a recipe stored
  // as 0 sorts ahead of everything under "Quickest first".
  return Math.min(TOTAL_CAP, Math.max(1, Math.round(total)));
}

/**
 * The time chips a recipe qualifies for.
 *
 * Cumulative, not exclusive: a 25-minute recipe is filed under both
 * "under-30" and "under-60", because somebody tapping "Under an hour"
 * means "at most an hour" and exclusive buckets would hide every quick
 * recipe from them. "over-60" is the one that stands alone.
 */
function timeSlugs(minutes) {
  if (minutes == null) return [];
  if (minutes >= 60) return ["over-60"];
  const slugs = ["under-60"];
  if (minutes < 30) slugs.unshift("under-30");
  if (minutes < 15) slugs.unshift("under-15");
  return slugs;
}

/**
 * Every facet a recipe belongs to, from its own text.
 *
 * Diets are computed as absences: a recipe is vegan when nothing in its
 * ingredient list matches the blocker pattern. Getting that backwards —
 * looking for the word "vegan" — files four recipes and misses forty
 * thousand.
 */
export function classify({ name, category, area, instructions, tags, ingredients, minutes: stated }) {
  const ingredientText = (ingredients || []).map((i) => i.name || i).join(" ").toLowerCase();
  const all = [name, category, area, tags, instructions, ingredientText]
    .filter(Boolean)
    .join(" ")
    .toLowerCase();

  const facets = { course: [], cuisine: [], diet: [], method: [], time: [], occasion: [] };

  // The base course, first — `applyClassification` reads `recipes.course_id`
  // from whichever course slug comes first, so the imported one has to lead or
  // 144,711 rows change what they are filed under.
  const raw = slugify(category || "");
  const base = COURSE_SLUGS.has(raw) ? raw : COURSE_ALIASES[raw] || null;
  if (base) facets.course.push(base);
  else if (category) facets.course.push("other");

  // Then the overlay: what course this is, on top of what is in it. A recipe
  // can be both Chicken and Main, and until these existed there was no way to
  // ask the library for dinner.
  const title = (name || "").toLowerCase();
  if (SNACK_WORDS.test(title)) {
    if (!facets.course.includes("snack")) facets.course.push("snack");
  } else if (base && !NOT_MAIN.has(base)) {
    if (!facets.course.includes("main")) facets.course.push("main");
  }
  facets.cuisine.push(area ? slugify(area) : "unknown");

  // A dessert is not a "diet"; running the blocker rules over a cake files
  // it as vegetarian and dairy-free-if-it-happens-to-be, which is true and
  // useless. Diets are only claimed for savoury courses.
  const savoury = !["dessert", "baking"].includes(base || "");
  if (ingredientText) {
    for (const [diet, blocker] of Object.entries(DIET_BLOCKERS)) {
      if (!savoury && ["vegetarian", "vegan", "pescatarian"].includes(diet)) continue;
      if (!blocker.test(ingredientText)) facets.diet.push(diet);
    }
    // Vegan implies vegetarian; listing both is noise on a filter chip row.
    if (facets.diet.includes("vegan")) {
      facets.diet = facets.diet.filter((d) => d !== "pescatarian");
    }
  }

  for (const [slug, pattern] of METHOD_HINTS) if (pattern.test(all)) facets.method.push(slug);
  for (const [slug, pattern] of OCCASION_HINTS) if (pattern.test(all)) facets.occasion.push(slug);

  // The caller may pass the time the source itself stated; the estimate is only
  // the fallback. Without this a shared recipe stored `recipes.minutes` from
  // its page's own figure and filed its time chips from a parse of the prose —
  // two different numbers for the same recipe, so an eight-hour brisket showed
  // up under "Under 15 min". Guarded rather than `??`, which would let 0 and
  // NaN through and file a recipe as instant.
  const minutes =
    Number.isFinite(stated) && stated > 0 ? Math.round(stated) : estimateMinutes(instructions);
  facets.time.push(...timeSlugs(minutes));
  if (minutes != null && minutes <= 35 && (ingredients || []).length <= 10) {
    if (!facets.occasion.includes("weeknight")) facets.occasion.push("weeknight");
  }

  return { facets, minutes };
}

/**
 * Fill in `recipes.minutes` and the facet rows the corpus never got.
 *
 * The classifier has always been able to work out a cook time, a diet, a
 * method and an occasion from a recipe's own text — but nothing ever ran it
 * over the corpus. `classify()` is called from exactly one place, the
 * shared-link import in `share.js`, and none of the loaders under `scripts/`
 * writes a `minutes` value at all. So of 144,711 recipes every single one had
 * `minutes` NULL, and `recipe_categories` held rows for `course` and `cuisine`
 * and nothing else.
 *
 * Everything downstream of that was quietly dead. The time pill on a recipe
 * card never drew, because `minutes` was always null. "Quickest first" sorted
 * on `COALESCE(minutes, 9999)`, which was 9999 for every row, so it returned
 * the default order. And the filter sheet offered Under 15 min, Vegan, One pot
 * and Weeknight — twenty-four chips across four facets — every one of which
 * matched nothing at all.
 *
 * Keyset-paged over the recipe id so it can be run to completion across many
 * calls: 144k rows is far past one Worker invocation's budget. Answers 206 and
 * a cursor while there is more to do, the same shape `seedWikibooks` uses.
 */
export async function backfillClassification(env, { after = "", limit = 400 } = {}) {
  const rows = await env.DB.prepare(
    `SELECT r.id, r.name, r.category, r.area, r.instructions, r.tags, r.minutes,
            (SELECT GROUP_CONCAT(i.name, ' ') FROM ingredients i WHERE i.recipe_id = r.id) AS ingredient_names
       FROM recipes r
      WHERE r.id > ?
      ORDER BY r.id
      LIMIT ?`,
  ).bind(after, limit).all();

  const found = rows.results || [];
  const index = await categoryIndex(env);
  let timed = 0;
  let classified = 0;
  // Every statement for the whole page, sent in a handful of batches. One
  // round trip per recipe is what made a first attempt at this take four
  // hours over the corpus.
  let pending = [];
  const flush = async () => {
    if (!pending.length) return;
    await env.DB.batch(pending);
    pending = [];
  };
  for (const row of found) {
    const { facets, minutes } = classify({
      name: row.name,
      category: row.category,
      area: row.area,
      instructions: row.instructions,
      tags: row.tags,
      ingredients: (row.ingredient_names || "").split(" ").filter(Boolean).map((name) => ({ name })),
      // A row that already carries a time keeps it. The only ones that do are
      // recipes somebody shared in, where the number came off the page itself
      // and is better than any parse of the prose.
      minutes: row.minutes,
    });
    if (minutes != null && row.minutes == null) {
      pending.push(env.DB.prepare(`UPDATE recipes SET minutes = ? WHERE id = ?`).bind(minutes, row.id));
      timed++;
    }
    // The statements delete and rewrite every facet row for the recipe, course
    // included — and re-derive `course_id` from the first course slug, which
    // `classify` still takes from `recipes.category`. So a row's existing
    // course survives this rather than being re-decided.
    pending.push(...classificationStatements(env, index, row.id, facets).statements);
    classified++;
    // Chunked rather than one batch for the page: a batch is one transaction,
    // and a few thousand statements in one is where D1 starts refusing.
    if (pending.length >= 400) await flush();
  }
  await flush();

  const done = found.length < limit;
  return {
    scanned: found.length,
    timed,
    classified,
    nextAfter: done ? null : found[found.length - 1].id,
    incomplete: !done,
  };
}

/**
 * Recompute `categories.recipe_count`.
 *
 * It is written in exactly one place otherwise — the last statement of
 * `migrations/0002_backfill.sql` — so a category seeded after that ran shows
 * zero in the app forever, however many recipes are filed under it.
 */
export async function refreshCategoryCounts(env) {
  await env.DB.prepare(
    `UPDATE categories
        SET recipe_count = (
          SELECT COUNT(*) FROM recipe_categories rc WHERE rc.category_id = categories.id
        )`,
  ).run();
  invalidateCategoryCache();
  const rows = await env.DB.prepare(
    `SELECT facet, SUM(recipe_count) AS total FROM categories GROUP BY facet`,
  ).all();
  return Object.fromEntries((rows.results || []).map((r) => [r.facet, r.total]));
}

/** Write a recipe's facet rows, replacing whatever was there. */
export async function applyClassification(env, recipeId, facets) {
  const index = await categoryIndex(env);
  const { statements, courseId, cuisineId } = classificationStatements(env, index, recipeId, facets);
  await env.DB.batch(statements);
  return { courseId, cuisineId, rows: statements.length - 2 };
}

/**
 * The statements one recipe's classification needs, without running them.
 *
 * Split out so a bulk job can collect a page's worth and send them in a few
 * batches instead of one round trip per recipe. Over 144,711 recipes that is
 * the difference between a job that takes minutes and one that takes hours.
 */
function classificationStatements(env, index, recipeId, facets) {
  const statements = [
    env.DB.prepare(`DELETE FROM recipe_categories WHERE recipe_id = ?`).bind(recipeId),
  ];
  let courseId = null;
  let cuisineId = null;
  for (const facet of FACETS) {
    for (const slug of new Set(facets[facet] || [])) {
      const row = index.get(`${facet}:${slug}`);
      if (!row) continue;
      if (facet === "course" && courseId == null) courseId = row.id;
      if (facet === "cuisine" && cuisineId == null) cuisineId = row.id;
      statements.push(
        env.DB.prepare(
          `INSERT OR IGNORE INTO recipe_categories (recipe_id, category_id, facet) VALUES (?, ?, ?)`,
        ).bind(recipeId, row.id, facet),
      );
    }
  }
  statements.push(
    env.DB.prepare(`UPDATE recipes SET course_id = ?, cuisine_id = ? WHERE id = ?`).bind(
      courseId,
      cuisineId,
      recipeId,
    ),
  );
  return { statements, courseId, cuisineId };
}

// ---------------------------------------------------------------------
// Browse
// ---------------------------------------------------------------------

const SUMMARY_COLUMNS = `
  r.id, r.name, r.thumb_url, r.category, r.area, r.minutes, r.servings,
  r.ingredient_count, r.rating_avg, r.rating_count, r.score, r.origin, r.source,
  r.youtube_url, r.created_at`;

function summary(row) {
  return {
    id: row.id,
    name: row.name,
    thumbUrl: row.thumb_url || null,
    course: row.category || "",
    cuisine: row.area || "",
    minutes: row.minutes ?? null,
    servings: row.servings ?? null,
    ingredientCount: row.ingredient_count || 0,
    rating: row.rating_count ? Number(row.rating_avg.toFixed(2)) : null,
    ratingCount: row.rating_count || 0,
    score: row.score || 0,
    origin: row.origin || "corpus",
    source: row.source || "",
    // The listing carries the video link, not just the detail. A card in the
    // grid marks a recipe you can watch, and fetching the whole body of every
    // row on the page to find that out is 40 requests for one glyph.
    // Normalised to null: the column is `''` for most of the corpus and an
    // empty string on a card would read as "there is a video".
    youtubeUrl: row.youtube_url || null,
  };
}

/**
 * The keyset cursor.
 *
 * Encodes the last row's sort key plus its id, so the next page is
 * "everything ordered after this exact row". Base64 only to keep it
 * opaque; there is nothing secret in it, and a malformed one is ignored
 * rather than rejected — a stale cursor should show page one, not an
 * error screen.
 */
function encodeCursor(values) {
  return btoa(JSON.stringify(values)).replace(/=+$/, "");
}

/**
 * A cursor is only valid for the sort that produced it, so its length has to
 * match that sort's key count. `JSON.parse` succeeds on a cursor written by
 * another sort — or by an older build, which wrote two elements for every
 * sort — and the try/catch would not catch that. Binds would then go out of
 * step with the placeholders and the page would be nonsense.
 */
function decodeCursor(raw, keys) {
  if (!raw) return null;
  try {
    const values = JSON.parse(atob(raw));
    if (!Array.isArray(values) || values.length !== keys.length) return null;
    if (values[values.length - 1] == null) return null;
    return values;
  } catch {
    return null;
  }
}

/**
 * The keyset cursor's columns, in the same order and the same direction as
 * that sort's ORDER BY.
 *
 * Every term of the ORDER BY has to be here, and this is the whole bug the
 * shape fixes. The cursor used to carry one value and the row id, and it broke
 * paging two separate ways:
 *
 * - **The id ran the wrong way.** `quick`, `simple` and `name` compared the id
 *   with the same operator as their leading column — `r.id > ?` — while their
 *   ORDER BY ends `r.id DESC`. Every tie at a page boundary was therefore
 *   walked backwards: rows were skipped, and others repeated.
 * - **The middle term was invisible.** `quick`, `simple` and `popular` all
 *   break ties on `r.score DESC` before the id, and the cursor did not carry
 *   the score at all. Once ratings exist, a page boundary landing inside a run
 *   of equal-minutes recipes drops rows silently.
 */
const CURSOR_KEYS = {
  best: [["r.score", "<"], ["r.id", "<"]],
  new: [["r.created_at", "<"], ["r.id", "<"]],
  quick: [["COALESCE(r.minutes, 9999)", ">"], ["r.score", "<"], ["r.id", "<"]],
  simple: [["r.ingredient_count", ">"], ["r.score", "<"], ["r.id", "<"]],
  popular: [["r.rating_count", "<"], ["r.score", "<"], ["r.id", "<"]],
  name: [["r.name", ">"], ["r.id", ">"]],
};

/** The row's value for each of that sort's cursor columns, in order. */
function cursorValues(sort, row) {
  const score = row.score ?? 0;
  switch (sort) {
    case "new": return [row.created_at ?? 0, row.id];
    case "quick": return [row.minutes ?? 9999, score, row.id];
    case "simple": return [row.ingredient_count ?? 0, score, row.id];
    case "popular": return [row.rating_count ?? 0, score, row.id];
    case "name": return [row.name, row.id];
    default: return [score, row.id];
  }
}

/**
 * The lexicographic "everything after this exact row" test, spelt out.
 *
 * `(a, b, c) < (?, ?, ?)` is not portable SQLite through D1's binder, and the
 * expanded form is also what lets the index be used for the leading column.
 * Clause i is "the first i keys are equal and key i is past the cursor";
 * ORing them is the tuple comparison.
 */
function cursorClause(keys) {
  const clauses = [];
  const binds = [];
  for (let i = 0; i < keys.length; i++) {
    const parts = [];
    for (let j = 0; j < i; j++) parts.push(`${keys[j][0]} = ?`);
    parts.push(`${keys[i][0]} ${keys[i][1]} ?`);
    clauses.push(`(${parts.join(" AND ")})`);
    binds.push(i);
  }
  return { sql: `(${clauses.join(" OR ")})`, order: binds };
}

export async function browse(env, params, viewer) {
  const sort = SORTS[params.get("sort")] ? params.get("sort") : "best";
  const limit = intParam(params, "limit", DEFAULT_LIMIT, 1, MAX_LIMIT);
  const cursor = decodeCursor(params.get("cursor"), CURSOR_KEYS[sort]);

  const where = [];
  const binds = [];

  // Visibility, in three parts: everything public, everything this person
  // submitted whatever they set it to, and anything a household-mate
  // shared to the household they share.
  //
  // The third clause is the one worth spelling out. Without it a recipe
  // shared with `visibility: 'household'` is readable by its household
  // through `detail()` and invisible in every listing — which is a recipe
  // nobody can find, and the share sheet offers that option.
  if (viewer?.id) {
    where.push(
      `(r.visibility = 'public'
        OR r.submitted_by = ?
        OR (r.visibility = 'household' AND EXISTS (
              SELECT 1 FROM household_members me
                JOIN household_members them ON them.household_id = me.household_id
               WHERE me.user_id = ? AND them.user_id = r.submitted_by)))`,
    );
    binds.push(viewer.id, viewer.id);
  } else {
    where.push(`r.visibility = 'public'`);
  }

  // One EXISTS per facet, which is what makes filters compose: three
  // chips are three index probes ANDed together, and adding a fourth
  // facet later needs no new query shape.
  for (const facet of FACETS) {
    const values = params.getAll(facet).flatMap((v) => v.split(",")).map((v) => v.trim()).filter(Boolean);
    if (!values.length) continue;
    const ids = [];
    for (const value of values) {
      const id = await categoryId(env, facet, value);
      if (id != null) ids.push(id);
    }
    // An unknown slug must return nothing, not silently drop the filter:
    // "vegan" misspelt should show an empty list, not every recipe.
    if (!ids.length) return { recipes: [], nextCursor: null, sort, exhausted: true };
    where.push(
      `EXISTS (SELECT 1 FROM recipe_categories rc
                WHERE rc.recipe_id = r.id AND rc.facet = ?
                  AND rc.category_id IN (${ids.map(() => "?").join(",")}))`,
    );
    binds.push(facet, ...ids);
  }

  const maxMinutes = parseInt(params.get("maxMinutes") || "", 10);
  if (Number.isFinite(maxMinutes) && maxMinutes > 0) {
    where.push(`r.minutes IS NOT NULL AND r.minutes <= ?`);
    binds.push(maxMinutes);
  }

  const maxIngredients = parseInt(params.get("maxIngredients") || "", 10);
  if (Number.isFinite(maxIngredients) && maxIngredients > 0) {
    where.push(`r.ingredient_count > 0 AND r.ingredient_count <= ?`);
    binds.push(maxIngredients);
  }

  for (const raw of params.getAll("ingredient").flatMap((v) => v.split(","))) {
    const ingredient = raw.trim().toLowerCase();
    if (!ingredient) continue;
    where.push(
      `EXISTS (SELECT 1 FROM ingredients i WHERE i.recipe_id = r.id AND lower(i.name) = ?)`,
    );
    binds.push(ingredient);
  }

  if (params.get("origin")) {
    where.push(`r.origin = ?`);
    binds.push(params.get("origin"));
  }

  if (params.get("author")) {
    where.push(`r.submitted_by = ?`);
    binds.push(params.get("author"));
  }

  const keys = CURSOR_KEYS[sort];
  if (cursor) {
    const { sql: clause } = cursorClause(keys);
    where.push(clause);
    // One bind per placeholder, in the order `cursorClause` wrote them: the
    // i-th clause carries the first i values again, then its own.
    for (let i = 0; i < keys.length; i++) {
      for (let j = 0; j <= i; j++) binds.push(cursor[j]);
    }
  }

  const sql = `SELECT ${SUMMARY_COLUMNS} FROM recipes r
                WHERE ${where.join(" AND ")}
                ORDER BY ${SORTS[sort]}
                LIMIT ?`;
  const result = await env.DB.prepare(sql).bind(...binds, limit + 1).all();
  const rows = result.results || [];
  const page = rows.slice(0, limit);
  const next =
    rows.length > limit && page.length
      ? encodeCursor(cursorValues(sort, page[page.length - 1]))
      : null;
  return { recipes: page.map(summary), nextCursor: next, sort };
}

// ---------------------------------------------------------------------
// Search
// ---------------------------------------------------------------------

/**
 * FTS5 search, with a LIKE fallback.
 *
 * The fallback exists because `recipes_fts` is backfilled by a seed job
 * and a database that has not run it yet must still answer a search — but
 * the fallback is prefix-anchored (`name LIKE 'term%'`) rather than
 * `%term%`, because an unanchored LIKE over 144k rows is a full scan and
 * that was the old behaviour this replaces.
 */
export async function search(env, query, { limit = DEFAULT_LIMIT, viewer } = {}) {
  const match = ftsQuery(query, { prefix: true });
  if (!match) return { recipes: [], method: "empty" };

  // Same three-part rule as `browse`. A recipe you can browse to and not
  // search for is the sort of inconsistency nobody reports as a bug and
  // everybody works around.
  const visibility = viewer?.id
    ? {
        clause: `(r.visibility = 'public'
                  OR r.submitted_by = ?
                  OR (r.visibility = 'household' AND EXISTS (
                        SELECT 1 FROM household_members me
                          JOIN household_members them ON them.household_id = me.household_id
                         WHERE me.user_id = ? AND them.user_id = r.submitted_by)))`,
        binds: [viewer.id, viewer.id],
      }
    : { clause: `r.visibility = 'public'`, binds: [] };

  try {
    const result = await env.DB.prepare(
      `SELECT ${SUMMARY_COLUMNS}
         FROM recipes_fts f
         JOIN recipes r ON r.id = f.recipe_id
        WHERE recipes_fts MATCH ? AND ${visibility.clause}
        ORDER BY bm25(recipes_fts, 8.0, 2.0, 1.0) ASC, r.score DESC
        LIMIT ?`,
    )
      .bind(match, ...visibility.binds, limit)
      .all();
    const rows = result.results || [];
    if (rows.length) return { recipes: rows.map(summary), method: "fts" };
  } catch (error) {
    // A database with no FTS table at all. Worth a log line, not a 500.
    console.warn("fts search unavailable:", error.message);
  }

  const prefix = String(query).trim().toLowerCase().replace(/[%_]/g, "");
  if (!prefix) return { recipes: [], method: "empty" };
  const fallback = await env.DB.prepare(
    `SELECT ${SUMMARY_COLUMNS} FROM recipes r
      WHERE lower(r.name) LIKE ? AND ${visibility.clause}
      ORDER BY r.score DESC LIMIT ?`,
  )
    .bind(`${prefix}%`, ...visibility.binds, limit)
    .all();
  return { recipes: (fallback.results || []).map(summary), method: "prefix" };
}

/** Keep `recipes_fts` in step with a row that just changed. */
export async function reindex(env, recipeId, { name, tags, ingredientNames }) {
  try {
    await env.DB.batch([
      env.DB.prepare(`DELETE FROM recipes_fts WHERE recipe_id = ?`).bind(recipeId),
      env.DB.prepare(
        `INSERT INTO recipes_fts (recipe_id, name, tags, ingredient_names) VALUES (?, ?, ?, ?)`,
      ).bind(recipeId, name || "", tags || "", ingredientNames || ""),
    ]);
  } catch (error) {
    console.warn("fts reindex failed:", error.message);
  }
}

// ---------------------------------------------------------------------
// Detail
// ---------------------------------------------------------------------

export async function detail(env, id, viewer) {
  const row = await env.DB.prepare(`SELECT * FROM recipes WHERE id = ?`).bind(id).first();
  if (!row) throw notFound("no such recipe");
  if (row.visibility !== "public" && row.submitted_by !== viewer?.id) {
    const allowed = viewer?.id
      ? await env.DB.prepare(
          `SELECT 1 FROM household_members me
             JOIN household_members them ON them.household_id = me.household_id
            WHERE me.user_id = ? AND them.user_id = ? LIMIT 1`,
        )
          .bind(viewer.id, row.submitted_by || "")
          .first()
      : null;
    if (!allowed) throw notFound("no such recipe");
  }

  const ingredients = await env.DB.prepare(
    `SELECT position, name, measure, item_id FROM ingredients
      WHERE recipe_id = ? ORDER BY position`,
  )
    .bind(id)
    .all();

  const categories = await env.DB.prepare(
    `SELECT c.facet, c.slug, c.title FROM recipe_categories rc
       JOIN categories c ON c.id = rc.category_id
      WHERE rc.recipe_id = ? ORDER BY c.facet, c.sort`,
  )
    .bind(id)
    .all();

  const aspects = await env.DB.prepare(
    `SELECT aspect, liked_count, disliked_count FROM rating_aspects
      WHERE recipe_id = ? AND (liked_count > 0 OR disliked_count > 0)
      ORDER BY (liked_count + disliked_count) DESC LIMIT 12`,
  )
    .bind(id)
    .all();

  let mine = null;
  if (viewer?.id) {
    const own = await env.DB.prepare(
      `SELECT score, liked, disliked, note, would_cook_again, updated_at
         FROM ratings WHERE user_id = ? AND recipe_id = ?`,
    )
      .bind(viewer.id, id)
      .first();
    if (own) {
      mine = {
        score: own.score,
        liked: own.liked ? own.liked.split(",") : [],
        disliked: own.disliked ? own.disliked.split(",") : [],
        note: own.note || "",
        wouldCookAgain: own.would_cook_again == null ? null : Boolean(own.would_cook_again),
        updatedAt: own.updated_at,
      };
    }
  }

  const facets = {};
  for (const c of categories.results || []) {
    (facets[c.facet] ||= []).push({ slug: c.slug, title: c.title });
  }

  return {
    ...summary(row),
    instructions: row.instructions || "",
    youtubeUrl: row.youtube_url || null,
    tags: row.tags ? row.tags.split(",").map((t) => t.trim()).filter(Boolean) : [],
    visibility: row.visibility,
    submittedBy: row.submitted_by || null,
    createdAt: row.created_at || 0,
    facets,
    ingredients: (ingredients.results || []).map((i) => ({
      position: i.position,
      name: i.name,
      measure: i.measure || "",
      itemId: i.item_id ?? null,
    })),
    aspects: (aspects.results || []).map((a) => ({
      aspect: a.aspect,
      liked: a.liked_count,
      disliked: a.disliked_count,
    })),
    myRating: mine,
  };
}

/**
 * More like this one.
 *
 * Same course, and as many of the same other facets as possible, ordered
 * by how many facets overlap. Cheap because the whole comparison happens
 * on `recipe_categories`, which is integers.
 */
export async function similar(env, id, limit = 12) {
  const row = await env.DB.prepare(`SELECT course_id FROM recipes WHERE id = ?`).bind(id).first();
  if (!row) throw notFound("no such recipe");
  const result = await env.DB.prepare(
    `SELECT ${SUMMARY_COLUMNS}, COUNT(*) AS overlap
       FROM recipe_categories mine
       JOIN recipe_categories theirs ON theirs.category_id = mine.category_id
       JOIN recipes r ON r.id = theirs.recipe_id
      WHERE mine.recipe_id = ? AND theirs.recipe_id <> ? AND r.visibility = 'public'
      GROUP BY r.id
      ORDER BY overlap DESC, r.score DESC
      LIMIT ?`,
  )
    .bind(id, id, limit)
    .all();
  return (result.results || []).map(summary);
}

// ---------------------------------------------------------------------
// Route
// ---------------------------------------------------------------------

export async function handleRecipes(request, env, path, viewer) {
  const url = new URL(request.url);

  if (path === "/v2/categories" && request.method === "GET") {
    const rows = await env.DB.prepare(
      `SELECT facet, slug, title, icon, sort, recipe_count FROM categories
        ORDER BY facet, sort, id`,
    ).all();
    const facets = FACETS.map((facet) => ({
      facet,
      categories: (rows.results || [])
        .filter((r) => r.facet === facet)
        .map((r) => ({ slug: r.slug, title: r.title, icon: r.icon, count: r.recipe_count })),
    }));
    return { status: 200, body: { facets }, cache: "listing" };
  }

  if (path === "/v2/recipes" && request.method === "GET") {
    const query = url.searchParams.get("q");
    if (query) {
      const limit = intParam(url.searchParams, "limit", DEFAULT_LIMIT, 1, MAX_LIMIT);
      const found = await search(env, query, { limit, viewer });
      return { status: 200, body: { ...found, nextCursor: null } };
    }
    // Not cacheable, and not because of anything in the response shape:
    // `browse` widens visibility to the viewer's own recipes and to what
    // their household shared, so two people asking the same URL are owed
    // different answers. Marking it `public, max-age=3600` handed one of
    // those answers to whoever asked next — URLCache on the phone keys on
    // the URL alone and never sees the Authorization header, so signing out
    // and back in as somebody else replayed the previous account's private
    // rows. `/v2/categories` and `/similar` below are genuinely public and
    // keep their cache.
    return { status: 200, body: await browse(env, url.searchParams, viewer), cache: null };
  }

  const detailMatch = /^\/v2\/recipes\/([^/]+)$/.exec(path);
  if (detailMatch && request.method === "GET") {
    return {
      status: 200,
      body: await detail(env, decodeURIComponent(detailMatch[1]), viewer),
      // Not cacheable at the edge: the body carries `myRating`, which is
      // per-viewer. So is `/v2/recipes` above, for a different reason.
      // `/v2/categories` and `/similar` carry nothing personal and still are.
      cache: null,
    };
  }

  const similarMatch = /^\/v2\/recipes\/([^/]+)\/similar$/.exec(path);
  if (similarMatch && request.method === "GET") {
    const limit = intParam(url.searchParams, "limit", 12, 1, 50);
    return {
      status: 200,
      body: { recipes: await similar(env, decodeURIComponent(similarMatch[1]), limit) },
      cache: "listing",
    };
  }

  return null;
}

export const _internals = { decodeCursor, encodeCursor, summary, SORTS, CURSOR_KEYS };
