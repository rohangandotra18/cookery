/**
 * Tests for the pure sizing logic: label parsing, store recognition, and the
 * proposed-size catalogue. `npm test` in server/worker.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  parseSize,
  resolveStoreChain,
  measurementSystem,
  sizeOptionsFor,
  storePromptHint,
} from "../src/sizes.js";

test("plain metric and imperial sizes parse", () => {
  assert.deepEqual(parseSize("500 ml"), { amount: 500, unit: "ml", text: "500 ml" });
  assert.deepEqual(parseSize("1.89 L"), { amount: 1.89, unit: "l", text: "1.89 L" });
  assert.deepEqual(parseSize("12 oz"), { amount: 12, unit: "oz", text: "12 oz" });
  assert.deepEqual(parseSize("64 FL OZ"), { amount: 64, unit: "fl oz", text: "64 fl oz" });
  assert.deepEqual(parseSize("5lb"), { amount: 5, unit: "lb", text: "5 lb" });
});

test("label spellings and comma decimals normalise", () => {
  assert.equal(parseSize("1,5 litre").text, "1.5 L");
  assert.equal(parseSize("400 grams").unit, "g");
  assert.equal(parseSize("2 Litres").text, "2 L");
  assert.equal(parseSize("18 ct").text, "18 count");
  assert.equal(parseSize("12-pack").text, "12 count");
});

test("word sizes: half gallon and dozens", () => {
  assert.deepEqual(parseSize("half gallon"), { amount: 0.5, unit: "gal", text: "half gallon" });
  // Dozens land as counts so "1 dozen" and "12 count" eggs are the same size.
  assert.deepEqual(parseSize("1 dozen"), { amount: 12, unit: "count", text: "12 count" });
  assert.equal(parseSize("2 dozen").amount, 24);
  assert.equal(parseSize("half dozen").amount, 6);
  assert.equal(parseSize("a dozen").amount, 12);
});

test("multipacks total up but keep their bundling in the text", () => {
  const size = parseSize("2 x 500ml");
  assert.equal(size.amount, 1000);
  assert.equal(size.unit, "ml");
  assert.equal(size.text, "2 × 500 ml");
});

test("junk is refused", () => {
  assert.equal(parseSize(""), null);
  assert.equal(parseSize("the big one"), null);
  assert.equal(parseSize(null), null);
  assert.equal(parseSize("999999 kg"), null);
  assert.equal(parseSize("oz"), null);
});

test("stores are recognised from receipt headers and casual names", () => {
  assert.equal(resolveStoreChain("COSTCO WHSE #1021").key, "costco");
  assert.equal(resolveStoreChain("my local Trader Joe's").key, "traderjoes");
  assert.equal(resolveStoreChain("TESCO EXTRA").key, "tesco");
  assert.equal(resolveStoreChain("Wal-Mart Supercenter").key, "walmart");
  assert.equal(resolveStoreChain("Corner shop"), null);
  assert.equal(resolveStoreChain(""), null);
});

test("only the US shelves in customary units", () => {
  assert.equal(measurementSystem("US"), "imperial");
  assert.equal(measurementSystem("GB"), "metric");
  assert.equal(measurementSystem("IN"), "metric");
  assert.equal(measurementSystem(""), "metric");
});

test("options follow the store's system over the request country", () => {
  // A Tesco shopper's phone roaming in the US still buys metric milk.
  const tesco = resolveStoreChain("Tesco");
  assert.ok(sizeOptionsFor("whole milk", "carton", tesco, "US").includes("1 L"));
  // No store set: the country decides.
  assert.ok(sizeOptionsFor("whole milk", "carton", null, "US").includes("1 gal"));
});

test("club stores lead with bulk sizes", () => {
  const costco = resolveStoreChain("Costco");
  const rice = sizeOptionsFor("rice", "bag", costco, "US");
  assert.equal(rice[0], "25 lb");
});

test("keyword matching is longest-first: peanut butter is not butter", () => {
  const options = sizeOptionsFor("peanut butter", "jar", null, "US");
  assert.ok(options.includes("16 oz"));
  assert.ok(!options.includes("8 oz"));
});

test("loose produce never asks for a size", () => {
  assert.deepEqual(sizeOptionsFor("banana", "bunch", null, "US"), []);
  assert.deepEqual(sizeOptionsFor("garlic", "items", null, "FR"), []);
});

test("unknown products fall back to container-word sizes", () => {
  const options = sizeOptionsFor("fancy fermented thing", "jar", null, "GB");
  assert.ok(options.length > 0);
  assert.ok(options.includes("400 g"));
});

test("no match and no container word means no options", () => {
  assert.deepEqual(sizeOptionsFor("mystery", "items", null, "US"), []);
});

test("prompt hint names the store and the unit system", () => {
  const chain = resolveStoreChain("Costco");
  const hint = storePromptHint("Costco", chain, "US");
  assert.ok(hint.includes("Costco"));
  assert.ok(hint.includes("bulk"));
  assert.ok(storePromptHint("", null, "FR").includes("metric"));
  assert.ok(storePromptHint("", null, "US").includes("US units"));
});
