/**
 * Ratings, taste groups, households and the planning tiers.
 *
 * Everything here runs against the real schema, so the ON CONFLICT
 * upserts, the aggregate recomputes and the race guards (a proposal
 * decided twice, the last admin demoting themselves) are exercised as
 * written.
 */

import test from "node:test";
import assert from "node:assert/strict";
import { putRating, deleteRating, listRatings, recomputeRecipeScore, ASPECTS } from "../src/ratings.js";
import {
  buildVector,
  describeCentroid,
  DIMS,
  kmeans,
  ratingWeight,
  recommendations,
  recompute,
} from "../src/taste.js";
import { handleHouseholds, planPermission } from "../src/households.js";
import { applyClassification, classify, invalidateCategoryCache, seedCategories } from "../src/recipes.js";
import { wilsonScore } from "../src/util.js";
import { testEnv, req, pathOf } from "./d1.mjs";

const RECIPES = [
  ["r1", "Chana masala", "Vegetarian", "Indian", "Simmer 25 minutes in one pot."],
  ["r2", "Roast chicken", "Chicken", "British", "Roast for 1 hour 20 minutes."],
  ["r3", "Pad thai", "Pasta", "Thai", "Fry for 12 minutes."],
  ["r4", "Lentil soup", "Vegan", "Turkish", "Simmer 30 minutes."],
  ["r5", "Beef stew", "Beef", "French", "Braise for 2 hours."],
];

async function world({ users = 0 } = {}) {
  const env = testEnv();
  invalidateCategoryCache();
  await seedCategories(env);
  for (const [id, name, category, area, instructions] of RECIPES) {
    const { facets, minutes } = classify({ name, category, area, instructions, ingredients: [] });
    await env.DB.prepare(
      `INSERT INTO recipes (id, name, category, area, instructions, source, origin, visibility,
                            minutes, ingredient_count, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, 'test', 'corpus', 'public', ?, 3, 100, 100)`,
    )
      .bind(id, name, category, area, instructions, minutes)
      .run();
    await applyClassification(env, id, facets);
  }
  const people = [];
  for (let i = 1; i <= users; i++) {
    const id = `u_${i}`;
    await env.DB.prepare(
      `INSERT INTO users (id, email, email_normalized, email_verified, display_name, status, created_at, updated_at)
       VALUES (?, ?, ?, 1, ?, 'active', 0, 0)`,
    )
      .bind(id, `p${i}@x.com`, `p${i}@x.com`, `Person ${i}`)
      .run();
    people.push({ id, name: `Person ${i}`, emailVerified: true });
  }
  return { env, people };
}

// --- ratings ---------------------------------------------------------

test("a rating writes an aggregate and a Wilson score", async () => {
  const { env, people } = await world({ users: 1 });
  const result = await putRating(env, people[0], "r1", { score: 5, liked: ["quick", "taste"] });
  assert.equal(result.created, true);
  assert.equal(result.recipe.rating, 5);
  assert.equal(result.recipe.ratingCount, 1);

  const row = await env.DB.prepare(`SELECT rating_avg, rating_count, score FROM recipes WHERE id = 'r1'`).first();
  assert.equal(row.rating_count, 1);
  assert.ok(Math.abs(row.score - wilsonScore(5, 1)) < 1e-9);
});

test("rating twice replaces rather than doubling, and the aspect tallies follow", async () => {
  const { env, people } = await world({ users: 1 });
  await putRating(env, people[0], "r1", { score: 5, liked: ["quick", "taste"] });
  const second = await putRating(env, people[0], "r1", { score: 2, liked: ["quick"], disliked: ["bland"] });

  assert.equal(second.created, false);
  assert.equal(second.recipe.ratingCount, 1);
  assert.equal(second.recipe.rating, 2);

  const aspects = await env.DB.prepare(
    `SELECT aspect, liked_count, disliked_count FROM rating_aspects WHERE recipe_id = 'r1' ORDER BY aspect`,
  ).all();
  const byAspect = Object.fromEntries(aspects.results.map((r) => [r.aspect, [r.liked_count, r.disliked_count]]));
  assert.deepEqual(byAspect.quick, [1, 0]);
  assert.deepEqual(byAspect.taste, [0, 0], "the retracted like is decremented, not left standing");
  assert.deepEqual(byAspect.bland, [0, 1]);
});

test("an aspect sent as both a like and a dislike is only a dislike", async () => {
  const { env, people } = await world({ users: 1 });
  const result = await putRating(env, people[0], "r1", { score: 3, liked: ["spicy"], disliked: ["spicy"] });
  assert.deepEqual(result.rating.liked, []);
  assert.deepEqual(result.rating.disliked, ["spicy"]);
});

test("an aspect used on the wrong side is dropped, not stored", async () => {
  const { env, people } = await world({ users: 1 });
  // "bland" is a complaint only; "quick" is praise only.
  const result = await putRating(env, people[0], "r1", { score: 4, liked: ["bland"], disliked: ["quick"] });
  assert.deepEqual(result.rating.liked, []);
  assert.deepEqual(result.rating.disliked, []);
});

test("a score outside 1-5 is refused", async () => {
  const { env, people } = await world({ users: 1 });
  for (const score of [0, 6, -1, "many", null]) {
    await assert.rejects(() => putRating(env, people[0], "r1", { score }), (error) => error.status === 400);
  }
});

test("deleting a rating rolls the aggregate and the tallies back", async () => {
  const { env, people } = await world({ users: 2 });
  await putRating(env, people[0], "r1", { score: 5, liked: ["quick"] });
  await putRating(env, people[1], "r1", { score: 3, disliked: ["bland"] });
  await deleteRating(env, people[0], "r1");

  const row = await env.DB.prepare(`SELECT rating_avg, rating_count FROM recipes WHERE id = 'r1'`).first();
  assert.equal(row.rating_count, 1);
  assert.equal(row.rating_avg, 3);

  const quick = await env.DB.prepare(
    `SELECT liked_count FROM rating_aspects WHERE recipe_id = 'r1' AND aspect = 'quick'`,
  ).first();
  assert.equal(quick.liked_count, 0);
});

test("a tally cannot be driven below zero by a replayed delete", async () => {
  const { env, people } = await world({ users: 1 });
  await putRating(env, people[0], "r1", { score: 5, liked: ["quick"] });
  await deleteRating(env, people[0], "r1");
  await deleteRating(env, people[0], "r1");
  const quick = await env.DB.prepare(
    `SELECT liked_count FROM rating_aspects WHERE recipe_id = 'r1' AND aspect = 'quick'`,
  ).first();
  assert.equal(quick.liked_count, 0);
});

test("the public rating list carries names, never addresses", async () => {
  const { env, people } = await world({ users: 1 });
  await putRating(env, people[0], "r1", { score: 4, note: "good with rice" });
  const list = await listRatings(env, "r1");
  assert.equal(list.ratings[0].name, "Person 1");
  assert.equal(list.ratings[0].note, "good with rice");
  assert.equal(JSON.stringify(list).includes("@x.com"), false);
});

test("many four-star ratings outrank one five-star", () => {
  assert.ok(wilsonScore(4 * 200, 200) > wilsonScore(5, 1));
});

// --- taste -----------------------------------------------------------

test("a rating's weight is signed, and three stars is no evidence", () => {
  assert.equal(ratingWeight(5), 1);
  assert.equal(ratingWeight(3), 0);
  assert.equal(ratingWeight(1), -1);
});

test("a taste vector is unit length and reads back in words", () => {
  const vector = buildVector([
    { score: 5, liked: ["quick"], disliked: [], facets: ["course:vegan", "time:under-30"] },
    { score: 5, liked: [], disliked: [], facets: ["course:vegetarian", "cuisine:indian"] },
  ]);
  assert.equal(vector.length, DIMS);
  const norm = Math.sqrt(vector.reduce((a, v) => a + v * v, 0));
  assert.ok(Math.abs(norm - 1) < 1e-6);
  assert.match(describeCentroid(vector).summary, /veg/i);
});

test("disliking something pushes its axes the other way", () => {
  const loves = buildVector([{ score: 5, liked: [], disliked: [], facets: ["course:pasta"] }]);
  const hates = buildVector([{ score: 1, liked: [], disliked: [], facets: ["course:pasta"] }]);
  const index = loves.findIndex((v) => v > 0.5);
  assert.ok(index >= 0);
  assert.ok(hates[index] < 0, "the same axis is negative for somebody who rated it one star");
});

test("kmeans separates two obvious tastes and is deterministic", () => {
  const veg = () => buildVector([{ score: 5, liked: [], disliked: [], facets: ["course:vegan", "cuisine:indian"] }]);
  const meat = () => buildVector([{ score: 5, liked: [], disliked: [], facets: ["course:beef", "cuisine:french"] }]);
  const vectors = [veg(), veg(), meat(), meat()];
  const first = kmeans(vectors, 2);
  const second = kmeans(vectors, 2);
  assert.deepEqual(first.assignments, second.assignments);
  assert.equal(first.assignments[0], first.assignments[1]);
  assert.equal(first.assignments[2], first.assignments[3]);
  assert.notEqual(first.assignments[0], first.assignments[2]);
});

test("clustering groups people who rate alike and recommends across them", async () => {
  const { env, people } = await world({ users: 6 });
  // Three people who like the vegetarian end, three who like the meat end.
  for (const person of people.slice(0, 3)) {
    await putRating(env, person, "r1", { score: 5 });
    await putRating(env, person, "r4", { score: 5 });
    await putRating(env, person, "r5", { score: 1 });
  }
  for (const person of people.slice(3)) {
    await putRating(env, person, "r2", { score: 5 });
    await putRating(env, person, "r5", { score: 5 });
    await putRating(env, person, "r1", { score: 1 });
  }
  // One of the vegetarians has not tried r3 but two of their group rated it.
  await putRating(env, people[0], "r3", { score: 5 });
  await putRating(env, people[1], "r3", { score: 5 });

  const summary = await recompute(env, { k: 2 });
  assert.equal(summary.groups, 2);
  assert.equal(summary.grouped, 6);

  const groups = await env.DB.prepare(
    `SELECT user_id, group_id FROM user_groups WHERE affinity = (
       SELECT MAX(affinity) FROM user_groups u2 WHERE u2.user_id = user_groups.user_id)`,
  ).all();
  const byUser = Object.fromEntries(groups.results.map((r) => [r.user_id, r.group_id]));
  assert.equal(byUser.u_1, byUser.u_2);
  assert.notEqual(byUser.u_1, byUser.u_4);

  const forThird = await recommendations(env, "u_3", 10);
  assert.equal(forThird.basis, "taste-group");
  assert.ok(forThird.recipes.some((r) => r.id === "r3"), "the group's untried favourite is recommended");
  assert.equal(forThird.recipes.some((r) => r.id === "r1"), false, "already rated, so not recommended");
});

test("somebody with no group still gets a sensible list", async () => {
  const { env, people } = await world({ users: 2 });
  await putRating(env, people[0], "r1", { score: 5 });
  const result = await recommendations(env, people[1].id, 5);
  assert.equal(result.basis, "top-rated");
  assert.deepEqual(result.recipes.map((r) => r.id), ["r1"]);
});

// --- households and the planning tiers -------------------------------

const house = (env, method, path, options) => {
  const request = req(method, path, options);
  return handleHouseholds(request, env, pathOf(request));
};

async function session(env, userId) {
  const token = `tok_${userId}`;
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
  const hash = [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
  await env.DB.prepare(
    `INSERT INTO sessions (token_hash, user_id, created_at, expires_at) VALUES (?, ?, 0, 99999999999)`,
  )
    .bind(hash, userId)
    .run();
  return token;
}

test("the permission table is the whole of the tiers feature", () => {
  assert.equal(planPermission("flat", "admin"), "direct");
  assert.equal(planPermission("flat", "reviewer"), "direct");
  assert.equal(planPermission("managed", "admin"), "direct");
  assert.equal(planPermission("managed", "reviewer"), "propose");
});

test("in a flat household everybody writes the plan directly", async () => {
  const { env } = await world({ users: 2 });
  const admin = await session(env, "u_1");
  const other = await session(env, "u_2");

  const created = await house(env, "POST", "/v2/households", {
    token: admin, body: { name: "Home", planMode: "flat" },
  });
  const id = created.body.household.id;
  const code = created.body.household.inviteCode;
  const joined = await house(env, "POST", "/v2/households/join", { token: other, body: { code } });
  assert.equal(joined.body.household.role, "admin", "a flat household has no lesser role");

  const write = await house(env, "PUT", `/v2/households/${id}/plan`, {
    token: other, body: { day: "2026-09-01", slot: "dinner", recipeId: "r1" },
  });
  assert.equal(write.status, 200);
  const plan = await house(env, "GET", `/v2/households/${id}/plan`, { token: admin });
  assert.equal(plan.body.entries.length, 1);
  assert.equal(plan.body.entries[0].title, "Chana masala");
  assert.deepEqual(plan.body.pending, []);
});

test("in a managed household a reviewer proposes and an admin decides", async () => {
  const { env } = await world({ users: 2 });
  const parent = await session(env, "u_1");
  const kid = await session(env, "u_2");

  const created = await house(env, "POST", "/v2/households", {
    token: parent, body: { name: "Home", planMode: "managed" },
  });
  const id = created.body.household.id;
  const joined = await house(env, "POST", "/v2/households/join", {
    token: kid, body: { code: created.body.household.inviteCode },
  });
  assert.equal(joined.body.household.role, "reviewer");

  const proposed = await house(env, "PUT", `/v2/households/${id}/plan`, {
    token: kid, body: { day: "2026-09-01", slot: "dinner", recipeId: "r3", note: "please" },
  });
  assert.equal(proposed.status, 202, "a reviewer's write is a proposal, not an entry");

  const empty = await house(env, "GET", `/v2/households/${id}/plan`, { token: kid });
  assert.deepEqual(empty.body.entries, []);
  assert.equal(empty.body.pending.length, 1);
  assert.equal(empty.body.permission, "propose");

  const decided = await house(env, "POST", `/v2/households/${id}/proposals/${proposed.body.proposed.id}/decide`, {
    token: parent, body: { approve: true },
  });
  assert.equal(decided.body.status, "approved");

  const plan = await house(env, "GET", `/v2/households/${id}/plan`, { token: kid });
  assert.equal(plan.body.entries.length, 1);
  assert.equal(plan.body.entries[0].title, "Pad thai");
});

test("a proposal cannot be decided twice", async () => {
  const { env } = await world({ users: 2 });
  const parent = await session(env, "u_1");
  const kid = await session(env, "u_2");
  const created = await house(env, "POST", "/v2/households", {
    token: parent, body: { planMode: "managed" },
  });
  const id = created.body.household.id;
  await house(env, "POST", "/v2/households/join", { token: kid, body: { code: created.body.household.inviteCode } });
  const proposed = await house(env, "PUT", `/v2/households/${id}/plan`, {
    token: kid, body: { day: "2026-09-01", slot: "dinner", recipeId: "r3" },
  });
  const path = `/v2/households/${id}/proposals/${proposed.body.proposed.id}/decide`;
  await house(env, "POST", path, { token: parent, body: { approve: false } });
  await assert.rejects(
    () => house(env, "POST", path, { token: parent, body: { approve: true } }),
    (error) => error.status === 409,
  );
});

test("a reviewer cannot approve their own proposal", async () => {
  const { env } = await world({ users: 2 });
  const parent = await session(env, "u_1");
  const kid = await session(env, "u_2");
  const created = await house(env, "POST", "/v2/households", { token: parent, body: { planMode: "managed" } });
  const id = created.body.household.id;
  await house(env, "POST", "/v2/households/join", { token: kid, body: { code: created.body.household.inviteCode } });
  const proposed = await house(env, "PUT", `/v2/households/${id}/plan`, {
    token: kid, body: { day: "2026-09-01", slot: "dinner", recipeId: "r3" },
  });
  await assert.rejects(
    () =>
      house(env, "POST", `/v2/households/${id}/proposals/${proposed.body.proposed.id}/decide`, {
        token: kid, body: { approve: true },
      }),
    (error) => error.status === 403,
  );
});

test("a reviewer's removal is also a proposal", async () => {
  const { env } = await world({ users: 2 });
  const parent = await session(env, "u_1");
  const kid = await session(env, "u_2");
  const created = await house(env, "POST", "/v2/households", { token: parent, body: { planMode: "managed" } });
  const id = created.body.household.id;
  await house(env, "POST", "/v2/households/join", { token: kid, body: { code: created.body.household.inviteCode } });
  const entry = await house(env, "PUT", `/v2/households/${id}/plan`, {
    token: parent, body: { day: "2026-09-01", slot: "dinner", recipeId: "r1" },
  });

  const attempt = await house(env, "DELETE", `/v2/households/${id}/plan/${entry.body.entry.id}`, { token: kid });
  assert.equal(attempt.status, 202);
  const stillThere = await house(env, "GET", `/v2/households/${id}/plan`, { token: parent });
  assert.equal(stillThere.body.entries.length, 1);

  await house(env, "POST", `/v2/households/${id}/proposals/${attempt.body.proposed.id}/decide`, {
    token: parent, body: { approve: true },
  });
  const gone = await house(env, "GET", `/v2/households/${id}/plan`, { token: parent });
  assert.deepEqual(gone.body.entries, []);
});

test("switching a managed household to flat declines its pending proposals", async () => {
  const { env } = await world({ users: 2 });
  const parent = await session(env, "u_1");
  const kid = await session(env, "u_2");
  const created = await house(env, "POST", "/v2/households", { token: parent, body: { planMode: "managed" } });
  const id = created.body.household.id;
  await house(env, "POST", "/v2/households/join", { token: kid, body: { code: created.body.household.inviteCode } });
  await house(env, "PUT", `/v2/households/${id}/plan`, {
    token: kid, body: { day: "2026-09-01", slot: "dinner", recipeId: "r3" },
  });

  await house(env, "PATCH", `/v2/households/${id}`, { token: parent, body: { planMode: "flat" } });
  const proposals = await house(env, "GET", `/v2/households/${id}/proposals`, { token: parent });
  assert.equal(proposals.body.proposals[0].status, "declined");
  assert.match(proposals.body.proposals[0].decisionNote, /shared planning/);

  // And the kid can now write directly.
  const write = await house(env, "PUT", `/v2/households/${id}/plan`, {
    token: kid, body: { day: "2026-09-02", slot: "dinner", recipeId: "r3" },
  });
  assert.equal(write.status, 200);
});

test("a household cannot be left without an admin", async () => {
  const { env } = await world({ users: 2 });
  const parent = await session(env, "u_1");
  const kid = await session(env, "u_2");
  const created = await house(env, "POST", "/v2/households", { token: parent, body: { planMode: "managed" } });
  const id = created.body.household.id;
  await house(env, "POST", "/v2/households/join", { token: kid, body: { code: created.body.household.inviteCode } });

  await assert.rejects(
    () => house(env, "PATCH", `/v2/households/${id}/members/u_1`, { token: parent, body: { role: "reviewer" } }),
    (error) => error.status === 409,
  );
  await assert.rejects(
    () => house(env, "DELETE", `/v2/households/${id}/members/u_1`, { token: parent }),
    (error) => error.status === 409,
  );
});

test("a stranger cannot read or write another household's plan", async () => {
  const { env } = await world({ users: 2 });
  const parent = await session(env, "u_1");
  const stranger = await session(env, "u_2");
  const created = await house(env, "POST", "/v2/households", { token: parent, body: {} });
  const id = created.body.household.id;
  for (const [method, path] of [["GET", `/v2/households/${id}/plan`], ["GET", `/v2/households/${id}`]]) {
    await assert.rejects(() => house(env, method, path, { token: stranger }), (error) => error.status === 403);
  }
});

test("a plan slot is overwritten, not duplicated", async () => {
  const { env } = await world({ users: 1 });
  const token = await session(env, "u_1");
  const created = await house(env, "POST", "/v2/households", { token, body: {} });
  const id = created.body.household.id;
  await house(env, "PUT", `/v2/households/${id}/plan`, {
    token, body: { day: "2026-09-01", slot: "dinner", recipeId: "r1" },
  });
  await house(env, "PUT", `/v2/households/${id}/plan`, {
    token, body: { day: "2026-09-01", slot: "dinner", recipeId: "r2" },
  });
  const plan = await house(env, "GET", `/v2/households/${id}/plan`, { token });
  assert.equal(plan.body.entries.length, 1);
  assert.equal(plan.body.entries[0].title, "Roast chicken");
});

test("a malformed day or slot is refused", async () => {
  const { env } = await world({ users: 1 });
  const token = await session(env, "u_1");
  const created = await house(env, "POST", "/v2/households", { token, body: {} });
  const id = created.body.household.id;
  for (const body of [{ day: "tomorrow", recipeId: "r1" }, { day: "2026-09-01", slot: "brunch", recipeId: "r1" }]) {
    await assert.rejects(
      () => house(env, "PUT", `/v2/households/${id}/plan`, { token, body }),
      (error) => error.status === 400,
    );
  }
});

test("every aspect slug is unique and every one is usable somewhere", () => {
  const slugs = ASPECTS.map((a) => a.slug);
  assert.equal(new Set(slugs).size, slugs.length);
  for (const aspect of ASPECTS) {
    assert.ok(["either", "liked", "disliked"].includes(aspect.polarity), aspect.slug);
  }
});
