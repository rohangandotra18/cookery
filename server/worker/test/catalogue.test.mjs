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
  browse,
  classify,
  detail,
  estimateMinutes,
  applyClassification,
  invalidateCategoryCache,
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
  assert.equal(estimateMinutes("Leave overnight for 24 hours"), 480, "capped at 8 hours");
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
  assert.deepEqual(recipe.facets.course.map((c) => c.slug), ["vegetarian"]);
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
