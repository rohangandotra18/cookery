/**
 * The household profile: private to the account, written whole, and
 * readable without email confirmation — a person's own allergy list must
 * never be held hostage by a confirmation link.
 */

import test from "node:test";
import assert from "node:assert/strict";
import { handleAuth } from "../src/auth.js";
import { handleProfile } from "../src/profile.js";
import { testEnv, req, pathOf } from "./d1.mjs";

const call = (env, method, path, options) => {
  const request = req(method, path, options);
  return handleProfile(request, env, pathOf(request));
};

async function signUp(env, email = "sam@example.com") {
  const result = await handleAuth(
    req("POST", "/auth/signup", { body: { email, password: "correct horse", name: "Sam" } }),
    env,
    "/auth/signup",
  );
  return result.body.token;
}

test("a fresh account has an empty profile with a null size", async () => {
  const env = testEnv();
  const token = await signUp(env);
  const result = await call(env, "GET", "/v2/me/profile", { token });
  assert.equal(result.status, 200);
  assert.equal(result.body.householdSize, null);
  assert.deepEqual(result.body.people, []);
});

test("the profile needs a session but not a confirmed address", async () => {
  const env = testEnv();
  await assert.rejects(
    () => call(env, "GET", "/v2/me/profile", {}),
    (error) => error.status === 401,
  );
  // signUp leaves the address unconfirmed; the write must still land.
  const token = await signUp(env);
  const result = await call(env, "PUT", "/v2/me/profile", {
    token,
    body: { householdSize: 3, people: [] },
  });
  assert.equal(result.status, 200);
});

test("a profile round-trips: size, people, diets, allergens, order", async () => {
  const env = testEnv();
  const token = await signUp(env);
  const put = await call(env, "PUT", "/v2/me/profile", {
    token,
    body: {
      householdSize: 4,
      diets: ["halal"],
      people: [
        { name: "Sam", diets: ["vegetarian"], allergens: ["peanuts", "treeNuts"] },
        { name: "Alex", diets: [], allergens: [] },
        { name: "Riya", diets: ["glutenFree"], allergens: ["sesame"] },
      ],
    },
  });
  assert.equal(put.status, 200);
  assert.equal(put.body.householdSize, 4);
  assert.deepEqual(put.body.diets, ["halal"]);
  assert.ok(put.body.updatedAt > 0);

  const got = await call(env, "GET", "/v2/me/profile", { token });
  assert.deepEqual(
    got.body.people.map((p) => p.name),
    ["Sam", "Alex", "Riya"],
  );
  assert.deepEqual(got.body.people[0].diets, ["vegetarian"]);
  assert.deepEqual(got.body.people[0].allergens, ["peanuts", "treeNuts"]);
  assert.deepEqual(got.body.people[2].diets, ["glutenFree"]);
});

test("a PUT replaces the whole set — removed people stay removed", async () => {
  const env = testEnv();
  const token = await signUp(env);
  await call(env, "PUT", "/v2/me/profile", {
    token,
    body: { householdSize: 3, people: [{ name: "Sam" }, { name: "Alex" }, { name: "Riya" }] },
  });
  const smaller = await call(env, "PUT", "/v2/me/profile", {
    token,
    body: { householdSize: 2, people: [{ name: "Sam" }] },
  });
  assert.equal(smaller.body.people.length, 1);
  const got = await call(env, "GET", "/v2/me/profile", { token });
  assert.deepEqual(got.body.people.map((p) => p.name), ["Sam"]);
  assert.equal(got.body.householdSize, 2);
});

test("a person keeps the id the client sent, so edits are not re-creations", async () => {
  const env = testEnv();
  const token = await signUp(env);
  const first = await call(env, "PUT", "/v2/me/profile", {
    token,
    body: { householdSize: 2, people: [{ id: "ABC-123", name: "Sam" }] },
  });
  assert.equal(first.body.people[0].id, "ABC-123");
  const renamed = await call(env, "PUT", "/v2/me/profile", {
    token,
    body: { householdSize: 2, people: [{ id: "ABC-123", name: "Samuel" }] },
  });
  assert.equal(renamed.body.people[0].id, "ABC-123");
  assert.equal(renamed.body.people[0].name, "Samuel");
});

test("two accounts cannot see each other's people", async () => {
  const env = testEnv();
  const sam = await signUp(env, "sam@example.com");
  const rae = await signUp(env, "rae@example.com");
  await call(env, "PUT", "/v2/me/profile", {
    token: sam,
    body: { householdSize: 2, people: [{ name: "Sam", allergens: ["peanuts"] }] },
  });
  const other = await call(env, "GET", "/v2/me/profile", { token: rae });
  assert.equal(other.body.householdSize, null);
  assert.deepEqual(other.body.people, []);
});

test("nonsense is refused or cleaned rather than stored", async () => {
  const env = testEnv();
  const token = await signUp(env);
  await assert.rejects(
    () => call(env, "PUT", "/v2/me/profile", { token, body: { householdSize: 0, people: [] } }),
    (error) => error.status === 400,
  );
  await assert.rejects(
    () => call(env, "PUT", "/v2/me/profile", { token, body: { householdSize: "many", people: [] } }),
    (error) => error.status === 400,
  );
  await assert.rejects(
    () =>
      call(env, "PUT", "/v2/me/profile", {
        token,
        body: { householdSize: 2, people: Array.from({ length: 13 }, () => ({ name: "x" })) },
      }),
    (error) => error.status === 400,
  );
  // Non-string tags are dropped, duplicates collapse, names are trimmed.
  const cleaned = await call(env, "PUT", "/v2/me/profile", {
    token,
    body: {
      householdSize: 2,
      people: [{ name: "  Sam  ", diets: ["vegan", "vegan", 7, null], allergens: [""] }],
    },
  });
  assert.equal(cleaned.body.people[0].name, "Sam");
  assert.deepEqual(cleaned.body.people[0].diets, ["vegan"]);
  assert.deepEqual(cleaned.body.people[0].allergens, []);
});
