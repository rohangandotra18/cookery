/**
 * The grocery catalogue and label matching.
 *
 * The interesting cases are the ones where the matcher must *refuse*: a
 * label that reads like nothing in the catalogue, a barcode that is really
 * a net-weight line, a generic word that would otherwise resolve to
 * whichever product sorts first.
 */

import test from "node:test";
import assert from "node:assert/strict";
import {
  EMBED_DIMS,
  categoryTree,
  extractGTIN,
  hydrateItems,
  invalidateVectorCache,
  lexicalScore,
  matchLabel,
  searchItems,
} from "../src/grocery.js";
import { invalidateCatalogueCache, resolveAgainstCatalogue } from "../src/scan.js";
import { normalizeText, tokens, vectorToBlob } from "../src/util.js";
import { testEnv } from "./d1.mjs";

const CATEGORIES = [
  [1, "dairy-eggs", "Dairy & Eggs", null, "dairyEggs"],
  [2, "milk", "Milk", 1, "dairyEggs"],
  [3, "pantry", "Pantry", null, "pantry"],
  [4, "pasta-sauce", "Pasta sauce", 3, "pantry"],
];

const ITEMS = [
  [1, "whole-milk", "whole milk", 2, "dairyEggs", "milk,full fat milk,vitamin d milk,whl mlk"],
  [2, "skim-milk", "skim milk", 2, "dairyEggs", "fat free milk,nonfat milk,skm mlk"],
  [3, "marinara-sauce", "marinara sauce", 4, "pantry", "pasta sauce,tomato sauce,red sauce"],
  [4, "olive-oil", "olive oil", 3, "pantry", "extra virgin olive oil,evoo"],
];

const PRODUCTS = [
  ["0012345678905", 1, "Horizon Organic", "Organic Whole Milk", 1, "gal", "1 gal", 900],
  ["0087654321098", 2, "Great Value", "Fat Free Skim Milk", 1, "gal", "1 gal", 700],
  ["0011111111116", 3, "Rao's Homemade", "Marinara Sauce", 24, "oz", "24 oz", 800],
  ["0022222222226", 4, "Filippo Berio", "Extra Virgin Olive Oil", 500, "ml", "500 ml", 500],
];

async function catalogue({ withVectors = false } = {}) {
  const env = testEnv();
  invalidateVectorCache();
  invalidateCatalogueCache();
  for (const [id, slug, title, parent, aisle] of CATEGORIES) {
    await env.DB.prepare(
      `INSERT INTO grocery_categories (id, slug, title, parent_id, aisle, sort) VALUES (?, ?, ?, ?, ?, ?)`,
    )
      .bind(id, slug, title, parent, aisle, id)
      .run();
  }
  for (const [id, slug, name, categoryId, aisle, keywords] of ITEMS) {
    const embedding = withVectors ? fakeVector(name) : null;
    await env.DB.prepare(
      `INSERT INTO grocery_items (id, slug, name, category_id, aisle, keywords, embedding, embedding_dims, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0)`,
    )
      .bind(id, slug, name, categoryId, aisle, keywords, embedding, withVectors ? EMBED_DIMS : 0)
      .run();
    await env.DB.prepare(`INSERT INTO grocery_items_fts (item_id, name, keywords) VALUES (?, ?, ?)`)
      .bind(id, name, keywords)
      .run();
  }
  for (const [gtin, itemId, brand, name, amount, unit, text, popularity] of PRODUCTS) {
    const normalized = normalizeText(`${brand} ${name}`);
    await env.DB.prepare(
      `INSERT INTO grocery_products
         (gtin, item_id, brand, product_name, normalized, size_amount, size_unit, size_text, popularity, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)`,
    )
      .bind(gtin, itemId, brand, name, normalized, amount, unit, text, popularity)
      .run();
    await env.DB.prepare(`INSERT INTO grocery_products_fts (gtin, normalized, brand) VALUES (?, ?, ?)`)
      .bind(gtin, normalized, brand)
      .run();
  }
  return env;
}

/**
 * A stand-in embedding: a deterministic bag-of-characters vector.
 *
 * The matcher only ever asks for cosine between two of these, so what
 * matters for the test is that similar strings sit closer together than
 * different ones — not that the numbers look like a real model's.
 */
function fakeVector(text) {
  const values = new Float32Array(EMBED_DIMS);
  for (const token of tokens(text)) {
    for (let i = 0; i < token.length; i++) {
      values[(token.charCodeAt(i) * 7 + i * 13) % EMBED_DIMS] += 1;
    }
  }
  return vectorToBlob(values);
}

test("lexical score rewards covering the label, not the candidate", () => {
  const label = tokens("horizon whole milk");
  assert.ok(lexicalScore(label, "Horizon Organic Whole Milk") > 0.9);
  assert.equal(lexicalScore(label, "Great Value Tomato Passata"), 0);
  // "organic" alone is not a match: it is on every second package.
  assert.ok(lexicalScore(tokens("organic"), "Horizon Organic Whole Milk") < 0.5);
});

test("a barcode is read only when it really is one", () => {
  assert.equal(extractGTIN("0 12345 67890 5"), "012345678905");
  assert.equal(extractGTIN("8901234567890"), "8901234567890");
  assert.equal(extractGTIN("NET WT 12 OZ 0 12345 67890 5"), null, "digits glued from separate numbers");
  assert.equal(extractGTIN("whole milk"), null);
  assert.equal(extractGTIN("12 34"), null);
});

test("a barcode match beats everything and is near-certain", async () => {
  const env = await catalogue();
  const result = await matchLabel(env, "0012345678905", { useVectors: false });
  assert.equal(result.matched, true);
  assert.equal(result.method, "gtin");
  assert.equal(result.itemId, 1);
  assert.ok(result.confidence > 0.95);
});

test("brand plus product text resolves to the right item", async () => {
  const env = await catalogue();
  const result = await matchLabel(env, "Horizon Organic Organic Whole Milk 1 gal", { useVectors: false });
  assert.equal(result.matched, true);
  assert.equal(result.itemId, 1);
  assert.equal(result.method, "product-text");
});

test("two milks are told apart by their words, not by popularity", async () => {
  const env = await catalogue();
  const skim = await matchLabel(env, "Great Value Fat Free Skim Milk", { useVectors: false });
  assert.equal(skim.itemId, 2);
});

test("a receipt abbreviation matches through the keyword list", async () => {
  const env = await catalogue();
  const result = await matchLabel(env, "whl mlk", { useVectors: false });
  assert.equal(result.matched, true);
  assert.equal(result.itemId, 1);
  assert.equal(result.method, "item-text");
});

test("an unrecognisable label is refused rather than guessed", async () => {
  const env = await catalogue();
  const result = await matchLabel(env, "green glass bottle", { useVectors: false });
  assert.equal(result.matched, false);
  assert.equal(result.reason, "no confident match");
});

test("a matched label is remembered and answered from cache next time", async () => {
  const env = await catalogue();
  const first = await matchLabel(env, "Rao's Homemade Marinara Sauce", { useVectors: false });
  assert.equal(first.itemId, 3);
  const second = await matchLabel(env, "Rao's Homemade Marinara Sauce", { useVectors: false });
  assert.equal(second.method, "cache");
  assert.equal(second.itemId, 3);

  const row = await env.DB.prepare(`SELECT hits FROM label_matches WHERE label = ?`)
    .bind(normalizeText("Rao's Homemade Marinara Sauce"))
    .first();
  assert.equal(row.hits, 2);
});

test("the vector stage runs only when the words did not settle it", async () => {
  const env = await catalogue({ withVectors: true });
  let embedCalls = 0;
  env.AI = {
    run: async (_model, { text }) => {
      embedCalls++;
      const blob = fakeVector(text[0]);
      return { data: [Array.from(new Float32Array(blob))] };
    },
  };

  await matchLabel(env, "Horizon Organic Organic Whole Milk");
  assert.equal(embedCalls, 0, "a confident lexical match costs no embedding");

  const vague = await matchLabel(env, "extra virgin oil from olives");
  assert.ok(embedCalls > 0);
  assert.equal(vague.itemId, 4);
});

test("a spent AI quota degrades the match instead of failing the scan", async () => {
  const env = await catalogue({ withVectors: true });
  env.AI = { run: async () => { throw new Error("quota exceeded"); } };
  const result = await matchLabel(env, "something entirely unknown");
  assert.equal(result.matched, false);
});

test("scan rows are renamed from the catalogue, and misses are capped", async () => {
  const env = await catalogue();
  const items = [
    { name: "organic whole milk", labelText: "Organic Whole Milk", brand: "Horizon Organic",
      barcode: null, size: null, confidence: 0.95 },
    { name: "green glass bottle", labelText: "green glass bottle", brand: null,
      barcode: null, size: null, confidence: 0.95 },
  ];
  await resolveAgainstCatalogue(env, items);

  assert.equal(items[0].matched, true);
  assert.equal(items[0].name, "whole milk", "renamed to the canonical grocery name");
  assert.equal(items[0].itemId, 1);
  assert.equal(items[0].aisle, "dairyEggs");

  assert.equal(items[1].matched, false);
  assert.equal(items[1].name, "green glass bottle", "the read text stands in");
  assert.ok(items[1].confidence <= 0.55, "an unmatched row cannot arrive pre-ticked");
});

test("a catalogue that is not there leaves the scan alone", async () => {
  const env = testEnv();
  invalidateCatalogueCache();
  await env.DB.exec("DROP TABLE grocery_items_fts");
  await env.DB.exec("DROP TABLE grocery_products_fts");
  const items = [{ name: "whole milk", labelText: "Whole Milk", confidence: 0.9 }];
  await resolveAgainstCatalogue(env, items);
  assert.equal(items[0].name, "whole milk");
  assert.equal(items[0].confidence, 0.9);
});

test("item search finds by name and by synonym", async () => {
  const env = await catalogue();
  assert.equal((await searchItems(env, "marinara"))[0].slug, "marinara-sauce");
  assert.equal((await searchItems(env, "evoo"))[0].slug, "olive-oil");
});

test("the category tree nests", async () => {
  const env = await catalogue();
  const tree = await categoryTree(env);
  assert.deepEqual(tree.map((c) => c.slug).sort(), ["dairy-eggs", "pantry"]);
  const dairy = tree.find((c) => c.slug === "dairy-eggs");
  assert.deepEqual(dairy.children.map((c) => c.slug), ["milk"]);
});

test("hydrate returns the shape the app stores", async () => {
  const env = await catalogue();
  const map = await hydrateItems(env, [1, 3, 999]);
  assert.equal(map.size, 2);
  assert.deepEqual(map.get(1).category, { slug: "milk", title: "Milk" });
});
