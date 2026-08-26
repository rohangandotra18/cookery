/**
 * USDA FoodData Central branded foods.
 *
 * The manufacturer's own label text, loaded by
 * scripts/load_usda_branded.py into `usda_foods`. It is read only as a
 * fallback behind `grocery_products`, so the two things worth pinning are
 * that it never wins when Open Food Facts has an answer, and that a
 * deployment which has never loaded it behaves as it did before.
 *
 * The other half is barcode form. The same tin is an 11-digit UPC to USDA
 * and a zero-padded 13-digit EAN to OFF, and `gtin = ?` on one of those
 * finds neither the other nor anything else.
 */

import test from "node:test";
import assert from "node:assert/strict";
import { matchLabel, handleGrocery } from "../src/grocery.js";
import { canonicalGTIN } from "../src/util.js";
import { testEnv } from "./d1.mjs";

const HORIZON = "0011110038364";   // as Open Food Facts stores it
const PRINTED = "011110038364";    // as it is printed on the carton
const KIOLBASSA = "0074353100011"; // USDA only — OFF has never heard of it

async function catalogue({ withOff = true } = {}) {
  const env = testEnv();
  await env.DB.prepare(
    `INSERT INTO grocery_items (id, slug, name, aisle, keywords)
     VALUES (1, 'whole-milk', 'whole milk', 'dairyEggs', 'whole milk')`,
  ).run();
  await env.DB.prepare(
    `INSERT INTO grocery_items (id, slug, name, aisle, keywords)
     VALUES (2, 'pork-sausages', 'pork sausages', 'meatSeafood', 'pork sausages')`,
  ).run();
  if (withOff) {
    await env.DB.prepare(
      `INSERT INTO grocery_products (gtin, item_id, brand, product_name, normalized, image_url, popularity)
       VALUES (?, 1, 'Horizon Organic', 'Organic Whole Milk', 'horizon organic organic whole milk',
               'https://images.off/horizon.jpg', 900)`,
    )
      .bind(HORIZON)
      .run();
  }
  await env.DB.prepare(
    `INSERT INTO usda_foods (gtin13, gtin, fdc_id, item_id, brand, brand_owner, description,
                             normalized, ingredients, serving_size, serving_size_unit,
                             household_serving, category, market_country, modified_at)
     VALUES (?, '11110038364', 1001, 1, 'Horizon Organic', 'Horizon Organic', 'Organic Whole Milk',
             'horizon organic organic whole milk', 'ORGANIC GRADE A MILK, VITAMIN D3.',
             240, 'ml', '1 cup', 'Milk', 'United States', 20240715)`,
  )
    .bind(HORIZON)
    .run();
  await env.DB.prepare(
    `INSERT INTO usda_foods (gtin13, gtin, fdc_id, item_id, brand, brand_owner, description,
                             normalized, ingredients, serving_size, serving_size_unit,
                             household_serving, category, market_country, modified_at)
     VALUES (?, ?, 1002, 2, 'Kiolbassa', 'Kiolbassa Smoked Meats', 'Beef Smoked Sausage',
             'kiolbassa beef smoked sausage', 'PORK, BEEF, SALT, SPICES.',
             56, 'g', '2 oz', 'Sausages', 'United States', 20250201)`,
  )
    .bind(KIOLBASSA, KIOLBASSA)
    .run();
  return env;
}

const product = (env, gtin) =>
  handleGrocery(
    new Request(`https://x/v2/grocery/product?gtin=${gtin}`),
    env,
    "/v2/grocery/product",
    new URL(`https://x/v2/grocery/product?gtin=${gtin}`),
  );

test("every written form of one barcode canonicalises the same way", () => {
  for (const form of ["11110038364", "011110038364", "0011110038364", "00011110038364"]) {
    assert.equal(canonicalGTIN(form), HORIZON);
  }
  assert.equal(canonicalGTIN(""), "");
  assert.equal(canonicalGTIN("not a barcode"), "");
});

test("Open Food Facts answers the barcode when it can, and keeps its photo", async () => {
  const env = await catalogue();
  const match = await matchLabel(env, HORIZON);
  assert.equal(match.matched, true);
  assert.equal(match.method, "gtin");
  assert.equal(match.itemId, 1);
  // USDA has this barcode too. It must not win — it has no photograph.
  assert.equal(match.product.image_url, "https://images.off/horizon.jpg");
});

test("the printed 12-digit barcode finds the 13-digit row", async () => {
  const env = await catalogue();
  const match = await matchLabel(env, PRINTED);
  assert.equal(match.matched, true);
  assert.equal(match.method, "gtin");
  assert.equal(match.itemId, 1);
});

test("a barcode Open Food Facts has never seen still matches through USDA", async () => {
  const env = await catalogue();
  const match = await matchLabel(env, KIOLBASSA);
  assert.equal(match.matched, true);
  assert.equal(match.method, "gtin-usda");
  assert.equal(match.itemId, 2);
  assert.equal(match.product.image_url, null);
});

test("USDA carries the barcode alone when Open Food Facts is not loaded", async () => {
  const env = await catalogue({ withOff: false });
  const match = await matchLabel(env, PRINTED);
  assert.equal(match.method, "gtin-usda");
  assert.equal(match.itemId, 1);
});

test("the product endpoint returns the manufacturer's label beside the photo", async () => {
  const env = await catalogue();
  const { body } = await product(env, HORIZON);
  assert.equal(body.source, "off");
  assert.equal(body.imageUrl, "https://images.off/horizon.jpg");
  // The photo from OFF, the ingredients from the manufacturer.
  assert.equal(body.ingredients, "ORGANIC GRADE A MILK, VITAMIN D3.");
  assert.equal(body.servingSize, 240);
  assert.equal(body.servingUnit, "ml");
  assert.equal(body.householdServing, "1 cup");
});

test("a USDA-only product answers the endpoint with no photo", async () => {
  const env = await catalogue();
  const { body } = await product(env, KIOLBASSA);
  assert.equal(body.source, "usda");
  assert.equal(body.imageUrl, null);
  assert.equal(body.name, "Beef Smoked Sausage");
  assert.equal(body.ingredients, "PORK, BEEF, SALT, SPICES.");
});

test("a deployment with no usda_foods table matches exactly as before", async () => {
  const env = await catalogue();
  await env.DB.prepare("DROP TABLE usda_foods").run();
  const off = await matchLabel(env, HORIZON);
  assert.equal(off.method, "gtin");
  assert.equal(off.itemId, 1);
  // And the barcode that only USDA knew is simply a miss again, not a throw.
  const gone = await matchLabel(env, KIOLBASSA);
  assert.equal(gone.matched, false);
});
