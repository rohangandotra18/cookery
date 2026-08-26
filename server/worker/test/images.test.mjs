/**
 * Product photo resolution.
 *
 * `resolveImage` used to know two places to look, both of them across the
 * network: TheMealDB's ingredient library and a live Open Food Facts text
 * search. The catalogue those searches were duplicating was already in D1,
 * with an `image_url` on both `grocery_items` and `grocery_products` that
 * nothing read. These tests pin the order it looks in and, just as much,
 * that a local hit does not go upstream at all.
 *
 * `fetch` is stubbed rather than mocked at module level, so the assertions
 * are about the requests the Worker really makes.
 */

import test from "node:test";
import assert from "node:assert/strict";
import { resolveImage } from "../src/scan.js";
import { testEnv } from "./d1.mjs";

const MEALDB = "https://www.themealdb.com/images/ingredients";
const OFF = "https://world.openfoodfacts.org";

/**
 * Stub `fetch` and record every URL asked for.
 *
 * `themealdb` lists the ingredient names TheMealDB is pretending to stock;
 * everything else 404s, which is what a HEAD for a missing file returns.
 * `offImage` is what the live search answers with, or null for no result.
 */
function stubFetch({ themealdb = [], offImage = null } = {}) {
  const calls = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (url, options = {}) => {
    calls.push(String(url));
    if (String(url).startsWith(MEALDB)) {
      const stocked = themealdb.some(
        (name) => decodeURIComponent(String(url)) === `${MEALDB}/${name}.png`,
      );
      return { ok: stocked, status: stocked ? 200 : 404 };
    }
    if (String(url).startsWith(OFF)) {
      return {
        ok: true,
        status: 200,
        json: async () => ({ products: offImage ? [{ image_front_url: offImage }] : [] }),
      };
    }
    return { ok: false, status: 404 };
  };
  return {
    calls,
    restore: () => {
      globalThis.fetch = real;
    },
  };
}

/** A catalogue with one item and one branded package, both with photos. */
async function catalogue() {
  const env = testEnv();
  await env.DB.prepare(
    `INSERT INTO grocery_items (id, slug, name, aisle, keywords, image_url)
     VALUES (1, 'whole-milk', 'whole milk', 'dairyEggs', 'whole milk,full fat milk', ?)`,
  )
    .bind("https://images.off/whole_milk.jpg")
    .run();
  await env.DB.prepare(
    "INSERT INTO grocery_items_fts (item_id, name, keywords) VALUES (1, 'whole milk', 'whole milk,full fat milk')",
  ).run();
  // An item the catalogue knows but has no photo for, so the lookup has to
  // carry on past a row that matched.
  await env.DB.prepare(
    `INSERT INTO grocery_items (id, slug, name, aisle, keywords, image_url)
     VALUES (2, 'quail-eggs', 'quail eggs', 'dairyEggs', 'quail eggs', '')`,
  ).run();
  await env.DB.prepare(
    "INSERT INTO grocery_items_fts (item_id, name, keywords) VALUES (2, 'quail eggs', 'quail eggs')",
  ).run();
  await env.DB.prepare(
    `INSERT INTO grocery_products (gtin, item_id, brand, product_name, normalized, image_url, popularity)
     VALUES ('0011110038364', 1, 'Horizon Organic', 'Organic Whole Milk',
             'horizon organic organic whole milk', ?, 900)`,
  )
    .bind("https://images.off/horizon.jpg")
    .run();
  await env.DB.prepare(
    `INSERT INTO grocery_products_fts (gtin, normalized, brand)
     VALUES ('0011110038364', 'horizon organic organic whole milk', 'Horizon Organic')`,
  ).run();
  return env;
}

test("a catalogue item's own photo is used, without going upstream", async () => {
  const env = await catalogue();
  const net = stubFetch({ offImage: "https://images.off/should-not-be-used.jpg" });
  try {
    assert.equal(await resolveImage(env, "whole milk"), "https://images.off/whole_milk.jpg");
    // TheMealDB is still asked — it is tried first and it is cheap — but the
    // Open Food Facts search, which is the slow one, never happens.
    assert.equal(net.calls.filter((u) => u.startsWith(OFF)).length, 0);
  } finally {
    net.restore();
  }
});

test("TheMealDB still wins for a bare ingredient it stocks", async () => {
  const env = await catalogue();
  const net = stubFetch({ themealdb: ["Whole Milk"] });
  try {
    assert.equal(await resolveImage(env, "whole milk"), `${MEALDB}/Whole%20Milk.png`);
  } finally {
    net.restore();
  }
});

test("branded label text falls through to the package photo", async () => {
  const env = await catalogue();
  const net = stubFetch({});
  try {
    assert.equal(
      await resolveImage(env, "Horizon Organic Organic Whole Milk"),
      "https://images.off/horizon.jpg",
    );
    assert.equal(net.calls.filter((u) => u.startsWith(OFF)).length, 0);
  } finally {
    net.restore();
  }
});

test("an item row with no photo does not stop the search", async () => {
  const env = await catalogue();
  const net = stubFetch({ offImage: "https://images.off/quail.jpg" });
  try {
    // `quail eggs` matches an item, but that item's `image_url` is empty. The
    // lookup has to keep going rather than treat the match as the answer.
    assert.equal(await resolveImage(env, "quail eggs"), "https://images.off/quail.jpg");
  } finally {
    net.restore();
  }
});

test("a name the catalogue has never heard of still reaches Open Food Facts", async () => {
  const env = await catalogue();
  const net = stubFetch({ offImage: "https://images.off/dragonfruit.jpg" });
  try {
    assert.equal(await resolveImage(env, "dragonfruit"), "https://images.off/dragonfruit.jpg");
    assert.ok(net.calls.some((u) => u.startsWith(OFF)));
  } finally {
    net.restore();
  }
});

test("a resolved photo is remembered, and so is a miss", async () => {
  const env = await catalogue();
  let net = stubFetch({ offImage: "https://images.off/dragonfruit.jpg" });
  try {
    await resolveImage(env, "dragonfruit");
  } finally {
    net.restore();
  }
  // Second time round nothing upstream may be touched at all — not for the
  // hit, and not for a name that has no photo anywhere.
  net = stubFetch({});
  try {
    assert.equal(await resolveImage(env, "dragonfruit"), "https://images.off/dragonfruit.jpg");
    assert.equal(await resolveImage(env, "nonesuch"), null);
    assert.equal(await resolveImage(env, "nonesuch"), null);
    assert.equal(net.calls.filter((u) => u.startsWith(OFF)).length, 1);
  } finally {
    net.restore();
  }
});

test("a deployment with no catalogue tables resolves photos as it did before", async () => {
  const env = testEnv();
  await env.DB.prepare("DROP TABLE grocery_items").run();
  await env.DB.prepare("DROP TABLE grocery_products").run();
  const net = stubFetch({ offImage: "https://images.off/plain.jpg" });
  try {
    assert.equal(await resolveImage(env, "whole milk"), "https://images.off/plain.jpg");
  } finally {
    net.restore();
  }
});
