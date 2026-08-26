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
 * Read minutes out of instructions.
 *
 * Sums the durations mentioned rather than taking the largest, because a
 * recipe that says "simmer 20 minutes" then "bake 40 minutes" takes an
 * hour, not forty. Capped at 8 hours so a "leave overnight" line does not
 * file a stew under "over 60" via a number that is really a marinade.
 */
export function estimateMinutes(text) {
  if (!text) return null;
  const source = String(text).toLowerCase();
  let total = 0;
  const pattern = /(\d+(?:\.\d+)?)\s*(?:-|to|–)?\s*(\d+(?:\.\d+)?)?\s*(hours?|hrs?|minutes?|mins?)\b/g;
  let match;
  while ((match = pattern.exec(source))) {
    // A range ("20-25 minutes") counts as its upper end: that is what a
    // person planning a Tuesday needs to budget for.
    const value = parseFloat(match[2] || match[1]);
    if (!Number.isFinite(value)) continue;
    total += /^h/.test(match[3]) ? value * 60 : value;
  }
  if (total <= 0) return null;
  return Math.min(480, Math.round(total));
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
export function classify({ name, category, area, instructions, tags, ingredients }) {
  const ingredientText = (ingredients || []).map((i) => i.name || i).join(" ").toLowerCase();
  const all = [name, category, area, tags, instructions, ingredientText]
    .filter(Boolean)
    .join(" ")
    .toLowerCase();

  const facets = { course: [], cuisine: [], diet: [], method: [], time: [], occasion: [] };

  if (category) facets.course.push(slugify(category));
  facets.cuisine.push(area ? slugify(area) : "unknown");

  // A dessert is not a "diet"; running the blocker rules over a cake files
  // it as vegetarian and dairy-free-if-it-happens-to-be, which is true and
  // useless. Diets are only claimed for savoury courses.
  const savoury = !["dessert", "baking"].includes(slugify(category || ""));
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

  const minutes = estimateMinutes(instructions);
  facets.time.push(...timeSlugs(minutes));
  if (minutes != null && minutes <= 35 && (ingredients || []).length <= 10) {
    if (!facets.occasion.includes("weeknight")) facets.occasion.push("weeknight");
  }

  return { facets, minutes };
}

/** Write a recipe's facet rows, replacing whatever was there. */
export async function applyClassification(env, recipeId, facets) {
  const index = await categoryIndex(env);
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
  await env.DB.batch(statements);
  return { courseId, cuisineId, rows: statements.length - 2 };
}

// ---------------------------------------------------------------------
// Browse
// ---------------------------------------------------------------------

const SUMMARY_COLUMNS = `
  r.id, r.name, r.thumb_url, r.category, r.area, r.minutes, r.servings,
  r.ingredient_count, r.rating_avg, r.rating_count, r.score, r.origin, r.source,
  r.youtube_url`;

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
function encodeCursor(value, id) {
  return btoa(JSON.stringify([value, id])).replace(/=+$/, "");
}

function decodeCursor(raw) {
  if (!raw) return null;
  try {
    const [value, id] = JSON.parse(atob(raw));
    if (id == null) return null;
    return { value, id: String(id) };
  } catch {
    return null;
  }
}

const CURSOR_KEYS = {
  best: { column: "r.score", direction: "<" },
  new: { column: "r.created_at", direction: "<" },
  quick: { column: "COALESCE(r.minutes, 9999)", direction: ">" },
  simple: { column: "r.ingredient_count", direction: ">" },
  popular: { column: "r.rating_count", direction: "<" },
  name: { column: "r.name", direction: ">" },
};

function cursorValue(sort, row) {
  switch (sort) {
    case "new": return row.created_at ?? 0;
    case "quick": return row.minutes ?? 9999;
    case "simple": return row.ingredient_count ?? 0;
    case "popular": return row.rating_count ?? 0;
    case "name": return row.name;
    default: return row.score ?? 0;
  }
}

export async function browse(env, params, viewer) {
  const sort = SORTS[params.get("sort")] ? params.get("sort") : "best";
  const limit = intParam(params, "limit", DEFAULT_LIMIT, 1, MAX_LIMIT);
  const cursor = decodeCursor(params.get("cursor"));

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

  const key = CURSOR_KEYS[sort];
  if (cursor) {
    // The tuple comparison, spelt out. `(a, b) < (?, ?)` is not portable
    // SQLite through D1's binder, and the expanded form is also what lets
    // the index be used for the leading column.
    where.push(
      `(${key.column} ${key.direction} ? OR (${key.column} = ? AND r.id ${key.direction} ?))`,
    );
    binds.push(cursor.value, cursor.value, cursor.id);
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
      ? encodeCursor(cursorValue(sort, page[page.length - 1]), page[page.length - 1].id)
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
    return { status: 200, body: await browse(env, url.searchParams, viewer), cache: "listing" };
  }

  const detailMatch = /^\/v2\/recipes\/([^/]+)$/.exec(path);
  if (detailMatch && request.method === "GET") {
    return {
      status: 200,
      body: await detail(env, decodeURIComponent(detailMatch[1]), viewer),
      // Not cacheable at the edge: the body carries `myRating`, which is
      // per-viewer. The listing endpoints, which carry nothing personal,
      // still are.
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
