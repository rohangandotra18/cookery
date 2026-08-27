/**
 * The recipe catalogue: classification, the browse query, keyset paging,
 * search, and the detail shape.
 *
 * Runs against the real schema through node:sqlite (see d1.mjs), so the
 * index-friendly cursor comparisons and the FTS5 queries are the ones the
 * Worker actually issues rather than a paraphrase of them.
 */

import test from "node:test";
import assert from "node:assert/strict";
import {
  backfillClassification,
  browse,
  classify,
  detail,
  estimateMinutes,
  applyClassification,
  invalidateCategoryCache,
  refreshCategoryCounts,
  reindex,
  search,
  seedCategories,
  similar,
} from "../src/recipes.js";
import { testEnv } from "./d1.mjs";

async function corpus() {
  const env = testEnv();
  invalidateCategoryCache();
  await seedCategories(env);

  const rows = [
    ["r1", "Chana masala", "Vegetarian", "Indian", "Simmer 25 minutes in one pot.", 0.9,
      [["chickpeas", "1 can"], ["tomato", "2"], ["onion", "1"]]],
    ["r2", "Roast chicken", "Chicken", "British", "Roast in the oven for 1 hour 20 minutes.", 0.8,
      [["chicken", "1"], ["butter", "50g"], ["lemon", "1"]]],
    ["r3", "Pad thai", "Pasta", "Thai", "Fry in a wok for 12 minutes.", 0.7,
      [["rice noodles", "200g"], ["egg", "2"], ["peanuts", "50g"]]],
    ["r4", "Chocolate cake", "Dessert", "American", "Bake for 40 minutes.", 0.6,
      [["flour", "200g"], ["sugar", "200g"], ["butter", "200g"], ["egg", "3"]]],
    ["r5", "Lentil soup", "Vegan", "Turkish", "Simmer 30 minutes.", 0.95,
      [["red lentils", "200g"], ["onion", "1"], ["cumin", "1 tsp"]]],
  ];

  for (const [id, name, category, area, instructions, score, ingredients] of rows) {
    const { facets, minutes } = classify({ name, category, area, instructions, ingredients: ingredients.map(([n]) => ({ name: n })) });
    await env.DB.prepare(
      `INSERT INTO recipes (id, name, category, area, instructions, thumb_url, source,
                            origin, visibility, minutes, ingredient_count, score, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, 'test', 'corpus', 'public', ?, ?, ?, ?, ?)`,
    )
      .bind(id, name, category, area, instructions, `https://img/${id}.jpg`, minutes, ingredients.length, score, 100, 100)
      .run();
    for (const [index, [ingredient, measure]] of ingredients.entries()) {
      await env.DB.prepare(
        `INSERT INTO ingredients (recipe_id, position, name, measure) VALUES (?, ?, ?, ?)`,
      )
        .bind(id, index + 1, ingredient, measure)
        .run();
    }
    await applyClassification(env, id, facets);
    await reindex(env, id, { name, tags: "", ingredientNames: ingredients.map(([n]) => n).join(" ") });
  }
  return env;
}

const params = (query) => new URLSearchParams(query);

test("estimateMinutes sums the durations rather than taking the largest", () => {
  assert.equal(estimateMinutes("Simmer for 20 minutes, then bake 40 minutes"), 60);
  assert.equal(estimateMinutes("Rest for 20-25 mins"), 25);
  assert.equal(estimateMinutes("Roast for 1 hour"), 60);
  assert.equal(estimateMinutes("Cook until done"), null);
  assert.equal(estimateMinutes("Leave overnight for 24 hours"), 480, "one wait is capped at 8 hours");
  assert.equal(estimateMinutes("Roast in the oven for 1 hour 20 minutes."), 80, "hours and minutes compose");
});

// The old pattern needed a digit against the unit, so it matched at the
// denominator: "1/2 hour" was read as two hours, and a half-hour bake was
// recorded as 120 minutes.
test("a fraction is not its denominator", () => {
  assert.equal(estimateMinutes("Bake for 1 1/2 hours."), 90);
  assert.equal(estimateMinutes("Boil for 1/2 hour."), 30);
  assert.equal(estimateMinutes("Chill for 1/4 hour."), 15);
});

test("a stirring cadence is not more cooking time", () => {
  assert.equal(estimateMinutes("Simmer for 20 minutes, stirring every 5 minutes."), 20);
  assert.equal(estimateMinutes("Fry for 12 minutes, stirring every 2-3 minutes."), 12);
});

test("durations written as words count, and the longest phrase wins", () => {
  assert.equal(estimateMinutes("Roast for an hour."), 60);
  assert.equal(estimateMinutes("Bake for half an hour."), 30, "not also an hour");
  assert.equal(estimateMinutes("Cook for a quarter of an hour."), 15);
  assert.equal(estimateMinutes("Rest a few minutes."), 3);
});

test("seconds are read, and never round down to nothing", () => {
  assert.equal(estimateMinutes("Simmer 90 seconds"), 2);
  assert.equal(estimateMinutes("Sear 30 seconds."), 1, "a recipe stored as 0 sorts first under Quickest");
});

// How long the food keeps is not how long it takes to make. Counted as cook
// time, the closing line of a cookie recipe filed it under "an hour or more".
test("shelf life and alternatives are not cook time", () => {
  assert.equal(estimateMinutes("Bake 12 minutes. Keeps in an airtight tin for up to 48 hours."), 12);
  assert.equal(
    estimateMinutes("Chill for at least 30 minutes, or up to 24 hours. Bake for 12 minutes."),
    42,
    "one wait named twice is one wait");
  assert.equal(
    estimateMinutes("Cool in the fridge for 20 minutes."), 20,
    "only long figures are read as storage");
});

// The row's own time column and its time chips used to come from two
// different readings of the same recipe, so a dish stored at eight hours
// could be listed under "Under 15 min".
test("a stated time beats the estimate, for the column and the chips alike", () => {
  const args = {
    name: "Tomato soup", category: "", area: "",
    instructions: "Bake for 45 minutes, then rest 10 minutes.",
    ingredients: [{ name: "tomato" }],
  };
  const stated = classify({ ...args, minutes: 20 });
  assert.equal(stated.minutes, 20);
  assert.deepEqual(stated.facets.time, ["under-30", "under-60"]);

  const guessed = classify(args);
  assert.equal(guessed.minutes, 55);
  assert.deepEqual(guessed.facets.time, ["under-60"]);

  // Guarded rather than `??`: zero is not "instant".
  assert.equal(classify({ ...args, minutes: 0 }).minutes, 55);
});

test("diets are computed as absences, not as words in the text", () => {
  const vegan = classify({
    name: "Lentil soup", category: "Vegan", area: "Turkish",
    instructions: "Simmer 30 minutes.",
    ingredients: [{ name: "red lentils" }, { name: "onion" }],
  });
  assert.ok(vegan.facets.diet.includes("vegan"));
  assert.ok(vegan.facets.diet.includes("dairy-free"));

  const meaty = classify({
    name: "Roast chicken", category: "Chicken", area: "British",
    instructions: "Roast for an hour.",
    ingredients: [{ name: "chicken" }, { name: "butter" }],
  });
  assert.equal(meaty.facets.diet.includes("vegan"), false);
  assert.equal(meaty.facets.diet.includes("vegetarian"), false);
  assert.equal(meaty.facets.diet.includes("dairy-free"), false);
});

test("a dessert is not given vegetarian or vegan chips", () => {
  const cake = classify({
    name: "Chocolate cake", category: "Dessert", area: "American",
    instructions: "Bake for 40 minutes.",
    ingredients: [{ name: "flour" }, { name: "sugar" }, { name: "butter" }],
  });
  assert.equal(cake.facets.diet.includes("vegetarian"), false);
  assert.equal(cake.facets.diet.includes("vegan"), false);
});

test("browse filters by one facet", async () => {
  const env = await corpus();
  const result = await browse(env, params("course=vegetarian"), null);
  assert.deepEqual(result.recipes.map((r) => r.id), ["r1"]);
});

test("browse composes facets, and an empty intersection is empty", async () => {
  const env = await corpus();
  const both = await browse(env, params("diet=vegan&time=under-60"), null);
  assert.deepEqual(both.recipes.map((r) => r.id).sort(), ["r1", "r5"]);

  const none = await browse(env, params("course=chicken&diet=vegan"), null);
  assert.deepEqual(none.recipes, []);
});

test("an unknown facet value returns nothing rather than silently dropping the filter", async () => {
  const env = await corpus();
  const result = await browse(env, params("diet=vegn"), null);
  assert.deepEqual(result.recipes, []);
  assert.equal(result.exhausted, true);
});

test("browse sorts by score and pages with a keyset cursor", async () => {
  const env = await corpus();
  const first = await browse(env, params("limit=2"), null);
  assert.deepEqual(first.recipes.map((r) => r.id), ["r5", "r1"]);
  assert.ok(first.nextCursor);

  const second = await browse(env, params(`limit=2&cursor=${encodeURIComponent(first.nextCursor)}`), null);
  assert.deepEqual(second.recipes.map((r) => r.id), ["r2", "r3"]);

  const third = await browse(env, params(`limit=2&cursor=${encodeURIComponent(second.nextCursor)}`), null);
  assert.deepEqual(third.recipes.map((r) => r.id), ["r4"]);
  assert.equal(third.nextCursor, null, "the last page carries no cursor");
});

test("a garbled cursor shows page one rather than erroring", async () => {
  const env = await corpus();
  const result = await browse(env, params("limit=2&cursor=!!!not-base64!!!"), null);
  assert.deepEqual(result.recipes.map((r) => r.id), ["r5", "r1"]);
});

test("sort=quick puts the fastest first and the timeless last", async () => {
  const env = await corpus();
  const result = await browse(env, params("sort=quick&limit=3"), null);
  assert.deepEqual(result.recipes.map((r) => r.id), ["r3", "r1", "r5"]);
});

// Paging has to walk the same order the unpaged query does. It did not: for
// quick, simple and name the cursor compared the row id with the operator of
// its leading column while the ORDER BY ended `r.id DESC`, so every tie at a
// page boundary was walked backwards — rows skipped, rows repeated.
test("every sort pages in the same order it lists", async () => {
  const env = await corpus();
  for (const sort of ["best", "new", "quick", "simple", "popular", "name"]) {
    const whole = await browse(env, params(`sort=${sort}&limit=50`), null);
    const walked = [];
    let cursor = null;
    for (let guard = 0; guard < 20; guard++) {
      const query = `sort=${sort}&limit=2` + (cursor ? `&cursor=${encodeURIComponent(cursor)}` : "");
      const page = await browse(env, params(query), null);
      walked.push(...page.recipes.map((r) => r.id));
      cursor = page.nextCursor;
      if (!cursor) break;
    }
    assert.deepEqual(walked, whole.recipes.map((r) => r.id), `${sort} paged out of order`);
  }
});

test("a cursor from another sort is ignored rather than binding out of step", async () => {
  const env = await corpus();
  const quick = await browse(env, params("sort=quick&limit=2"), null);
  const page = await browse(
    env, params(`sort=best&limit=2&cursor=${encodeURIComponent(quick.nextCursor)}`), null);
  const first = await browse(env, params("sort=best&limit=2"), null);
  assert.deepEqual(page.recipes.map((r) => r.id), first.recipes.map((r) => r.id));
});

test("maxMinutes and ingredient filters bite", async () => {
  const env = await corpus();
  const quick = await browse(env, params("maxMinutes=15"), null);
  assert.deepEqual(quick.recipes.map((r) => r.id), ["r3"]);

  const withOnion = await browse(env, params("ingredient=onion"), null);
  assert.deepEqual(withOnion.recipes.map((r) => r.id).sort(), ["r1", "r5"]);
});

test("a private recipe is hidden from everyone but its author", async () => {
  const env = await corpus();
  await env.DB.prepare(`UPDATE recipes SET visibility = 'private', submitted_by = 'u_1' WHERE id = 'r3'`).run();

  const anonymous = await browse(env, params("limit=10"), null);
  assert.equal(anonymous.recipes.some((r) => r.id === "r3"), false);

  const author = await browse(env, params("limit=10"), { id: "u_1" });
  assert.equal(author.recipes.some((r) => r.id === "r3"), true);

  await assert.rejects(() => detail(env, "r3", null), (error) => error.status === 404);
  assert.equal((await detail(env, "r3", { id: "u_1" })).id, "r3");
});

test("a household recipe is browsable and searchable by the household, and nobody else", async () => {
  const env = await corpus();
  // r3 is shared to a household by u_1. u_2 is in it; u_3 is not.
  await env.DB.prepare(
    `UPDATE recipes SET visibility = 'household', submitted_by = 'u_1' WHERE id = 'r3'`,
  ).run();
  await env.DB.batch([
    env.DB.prepare(`INSERT INTO households (id, name, plan_mode) VALUES ('h_1', 'Home', 'flat')`),
    env.DB.prepare(
      `INSERT INTO household_members (household_id, user_id, role) VALUES ('h_1', 'u_1', 'admin')`),
    env.DB.prepare(
      `INSERT INTO household_members (household_id, user_id, role) VALUES ('h_1', 'u_2', 'admin')`),
  ]);

  const has = (rows) => rows.some((r) => r.id === "r3");
  assert.equal(has((await browse(env, params("limit=10"), { id: "u_2" })).recipes), true);
  assert.equal(has((await search(env, "pad thai", { viewer: { id: "u_2" } })).recipes), true);
  assert.equal(has((await browse(env, params("limit=10"), { id: "u_3" })).recipes), false);
  assert.equal(has((await search(env, "pad thai", { viewer: { id: "u_3" } })).recipes), false);
  assert.equal(has((await browse(env, params("limit=10"), null)).recipes), false);
  // And its author sees it whoever else does.
  assert.equal(has((await browse(env, params("limit=10"), { id: "u_1" })).recipes), true);
});

test("search finds a recipe by name and by ingredient", async () => {
  const env = await corpus();
  const byName = await search(env, "chana");
  assert.equal(byName.method, "fts");
  assert.deepEqual(byName.recipes.map((r) => r.id), ["r1"]);

  const byIngredient = await search(env, "peanuts");
  assert.deepEqual(byIngredient.recipes.map((r) => r.id), ["r3"]);
});

test("search survives punctuation that FTS5 would read as syntax", async () => {
  const env = await corpus();
  for (const query of ['mac & cheese', 'chana "masala"', "soup -lentil", "NEAR OR AND"]) {
    const result = await search(env, query);
    assert.ok(Array.isArray(result.recipes), `${query} did not throw`);
  }
});

test("detail carries the facets, the ingredients and no rating when nobody has rated", async () => {
  const env = await corpus();
  const recipe = await detail(env, "r1", null);
  assert.equal(recipe.name, "Chana masala");
  assert.equal(recipe.ingredients.length, 3);
  // Two course rows now: what is in it, and that it is dinner. The listing
  // order is the taxonomy's, and `main` leads it.
  assert.deepEqual(recipe.facets.course.map((c) => c.slug), ["main", "vegetarian"]);
  assert.equal(recipe.course, "Vegetarian", "the imported course still owns the column");
  assert.deepEqual(recipe.facets.cuisine.map((c) => c.slug), ["indian"]);
  assert.equal(recipe.rating, null);
  assert.equal(recipe.myRating, null);
});

test("similar ranks by how many facets overlap", async () => {
  const env = await corpus();
  const rows = await similar(env, "r1", 5);
  assert.ok(rows.length > 0);
  assert.equal(rows.some((r) => r.id === "r1"), false, "a recipe is not similar to itself");
  assert.equal(rows[0].id, "r5", "the other vegan one-pot simmer leads");
});


// Seeded the way production actually was: rows written by a loader that never
// called the classifier, so `minutes` is NULL and the only facet rows are the
// course. That is the gap that let 144,711 recipes ship with no cook time,
// with "Quickest first" sorting on nothing, and with four whole facets of
// filter chips that matched no recipe at all.
test("the backfill gives an unclassified corpus its times and its facets", async () => {
  const env = await testEnv();
  await seedCategories(env);
  const rows = [
    ["b1", "Lentil soup", "Vegetarian", "Turkish",
      "Simmer for 20 minutes, stirring every 5 minutes. Bake 10 minutes.", "lentil onion"],
    ["b2", "Slow beef stew", "Beef", "British",
      "Brown the beef. Cover and cook in the oven for 3 hours.", "beef stock carrot"],
    ["b3", "Quick salsa", "Vegan", "Mexican",
      "Chop everything. Rest for a few minutes.", "tomato lime coriander"],
  ];
  for (const [id, name, category, area, instructions, ingredients] of rows) {
    await env.DB.prepare(
      `INSERT INTO recipes (id, name, category, area, instructions, source, origin, ingredient_count)
       VALUES (?, ?, ?, ?, ?, 'test', 'corpus', 3)`,
    ).bind(id, name, category, area, instructions).run();
    const names = ingredients.split(" ");
    for (let position = 0; position < names.length; position++) {
      await env.DB.prepare(
        `INSERT INTO ingredients (recipe_id, position, name) VALUES (?, ?, ?)`,
      ).bind(id, position, names[position]).run();
    }
  }

  const before = await env.DB.prepare(
    `SELECT COUNT(*) AS n FROM recipes WHERE minutes IS NOT NULL`).first();
  assert.equal(before.n, 0, "the loaders write no time at all");

  const result = await backfillClassification(env, { limit: 100 });
  assert.equal(result.incomplete, false);
  assert.equal(result.timed, 3);

  const times = await env.DB.prepare(
    `SELECT id, minutes FROM recipes ORDER BY id`).all();
  assert.deepEqual(
    times.results.map((r) => [r.id, r.minutes]),
    [["b1", 30], ["b2", 180], ["b3", 3]]);

  // The chips that matched nothing now match something.
  const quick = await browse(env, params("time=under-60"), null);
  assert.deepEqual(quick.recipes.map((r) => r.id).sort(), ["b1", "b3"]);
  const slow = await browse(env, params("time=over-60"), null);
  assert.deepEqual(slow.recipes.map((r) => r.id), ["b2"]);
  // Diets are computed as absences, so the lentil soup is vegan too — it has
  // no blocker in it. The beef stew is the one that is not.
  const vegan = await browse(env, params("diet=vegan"), null);
  assert.deepEqual(vegan.recipes.map((r) => r.id).sort(), ["b1", "b3"]);
  const oven = await browse(env, params("method=oven"), null);
  assert.deepEqual(oven.recipes.map((r) => r.id).sort(), ["b1", "b2"]);

  // The course each row was already filed under survives.
  const full = await detail(env, "b2", null);
  assert.deepEqual(full.facets.course.map((c) => c.slug), ["main", "beef"]);
  assert.equal(full.course, "Beef", "the imported course still owns the column");

  // The two axes the course list could not express before.
  const mains = await browse(env, params("course=main"), null);
  assert.deepEqual(mains.recipes.map((r) => r.id).sort(), ["b1", "b2"]);
  const snacks = await browse(env, params("course=snack"), null);
  assert.deepEqual(snacks.recipes.map((r) => r.id), ["b3"], "a salsa is a snack, not dinner");

  const counts = await refreshCategoryCounts(env);
  assert.ok(counts.time > 0, "the time chips stop reading zero");
});

test("the backfill pages, and leaves a shared recipe's own time alone", async () => {
  const env = await testEnv();
  await seedCategories(env);
  for (const id of ["p1", "p2", "p3"]) {
    await env.DB.prepare(
      `INSERT INTO recipes (id, name, category, area, instructions, source, origin, minutes, ingredient_count)
       VALUES (?, 'Dish', 'Beef', '', 'Bake for 40 minutes.', 'test', 'corpus', ?, 1)`,
    ).bind(id, id === "p2" ? 12 : null).run();
  }
  const first = await backfillClassification(env, { limit: 2 });
  assert.equal(first.incomplete, true);
  assert.equal(first.nextAfter, "p2");
  const second = await backfillClassification(env, { after: first.nextAfter, limit: 2 });
  assert.equal(second.incomplete, false);

  const rows = await env.DB.prepare(`SELECT id, minutes FROM recipes ORDER BY id`).all();
  assert.deepEqual(
    rows.results.map((r) => [r.id, r.minutes]),
    [["p1", 40], ["p2", 12], ["p3", 40]],
    "a stated time is not overwritten by the parse");
});
