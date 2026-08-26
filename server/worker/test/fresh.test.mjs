/**
 * Adversarial tests written against inputs the original suites never used.
 *
 * The original tests grew alongside the code and the code was tuned until they
 * passed — which is how a parser ends up correct for "2 x 500ml" and wrong for
 * "12 FL. OZ." These cases were chosen from real label spellings, real receipt
 * headers, and real model misbehaviour that the first suites simply never
 * sampled. Anything that fails here is a bug in the source, not in the test.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { parseItems, parseScan, dedupe, handleScan } from "../src/scan.js";
import { parseSize, resolveStoreChain, sizeOptionsFor } from "../src/sizes.js";

// ---- parseSize: label spellings off real packaging -------------------------

test("US labels write FL. OZ. with periods", () => {
  assert.deepEqual(parseSize("12 FL. OZ."), { amount: 12, unit: "fl oz", text: "12 fl oz" });
  assert.deepEqual(parseSize("NET WT. 15 OZ."), { amount: 15, unit: "oz", text: "15 oz" });
  assert.equal(parseSize("32oz.").amount, 32);
});

test("a label carrying both systems reads the first size", () => {
  const size = parseSize("NET WT 12 OZ (340g)");
  assert.equal(size.amount, 12);
  assert.equal(size.unit, "oz");
});

test("1/2 dozen is six, not twenty-four", () => {
  assert.equal(parseSize("1/2 dozen").amount, 6);
  assert.equal(parseSize("half dozen").amount, 6);
  // The plain forms still work.
  assert.equal(parseSize("2 dozen").amount, 24);
});

test("half gal without the full word gallon", () => {
  assert.equal(parseSize("half gal").amount, 0.5);
  assert.equal(parseSize("half gal").unit, "gal");
});

test("a thousands comma is not a decimal comma", () => {
  assert.deepEqual(parseSize("1,000 g"), { amount: 1000, unit: "g", text: "1000 g" });
  // The European decimal comma keeps working.
  assert.equal(parseSize("1,5 l").amount, 1.5);
});

test("multipack with times sign and club-scale packs", () => {
  assert.equal(parseSize("36 × 330 ml").amount, 11880);
  assert.equal(parseSize("40 x 16.9 fl oz").unit, "fl oz");
});

// ---- resolveStoreChain: substrings are not store names ---------------------

test("chain keys do not fire inside unrelated words", () => {
  // "heb" in Hebrew, "aldi" in Vivaldi, "coles" in Coleslaw Corner.
  assert.equal(resolveStoreChain("The Hebrew Market"), null);
  assert.equal(resolveStoreChain("Vivaldi Groceries"), null);
  assert.equal(resolveStoreChain("Coleslaw Corner Deli"), null);
});

test("real headers still resolve after the word-boundary fix", () => {
  assert.equal(resolveStoreChain("HEB #612 AUSTIN TX").key, "heb");
  assert.equal(resolveStoreChain("ALDI SUD Filiale 44").key, "aldi");
  assert.equal(resolveStoreChain("Sam's Club #4711").key, "sams");
  assert.equal(resolveStoreChain("BJ'S WHOLESALE CLUB").key, "bjs");
  assert.equal(resolveStoreChain("no frills toronto").key, "loblaws");
});

// ---- sizeOptionsFor: compound names must not match the wrong row -----------

test("ice cream is not half-and-half cream", () => {
  const options = sizeOptionsFor("ice cream", "tub", null, "US");
  assert.ok(options.includes("1.5 qt"), `got ${options}`);
});

test("cream cheese is cheese, chocolate ice cream is ice cream", () => {
  assert.ok(sizeOptionsFor("cream cheese", "tub", null, "US").includes("8 oz"));
  assert.ok(sizeOptionsFor("chocolate ice cream", "tub", null, "US").includes("1.5 qt"));
});

test("chicken noodle soup is soup, not pasta and not raw chicken", () => {
  const options = sizeOptionsFor("chicken noodle soup", "can", null, "US");
  assert.ok(options.includes("10.5 oz"), `got ${options}`);
});

// ---- normalizeItem: plural container words ---------------------------------

test("plural container words keep their meaning", () => {
  const items = parseItems(
    '[{"name":"kombucha","unit":"bottles"},{"name":"pickles","unit":"jars"},{"name":"clementines","unit":"boxes"},{"name":"lentils","unit":"bags"}]'
  );
  assert.deepEqual(items.map((i) => i.unit), ["bottle", "jar", "box", "bag"]);
});

// ---- dedupe: quantities must not wrap around the noise filter --------------

test("summed duplicate quantities cap instead of collapsing to one", () => {
  const merged = dedupe([
    { name: "water bottle", quantity: 60, unit: "items", confidence: 0.8, brand: null, size: null, description: null, box: null },
    { name: "water bottle", quantity: 60, unit: "items", confidence: 0.7, brand: null, size: null, description: null, box: null },
  ]);
  assert.equal(merged.length, 1);
  assert.ok(merged[0].quantity >= 99, `two 60s merged into ${merged[0].quantity}`);
});

// ---- parseScan: model output shapes the first suite never sampled ----------

test("reasoning prose with braces ahead of the array still parses", () => {
  const raw =
    'Looking at the shelf {top to bottom}, I can identify these items: ' +
    '[{"name":"soy sauce","confidence":0.8},{"name":"rice vinegar","confidence":0.7}]';
  assert.deepEqual(parseItems(raw).map((i) => i.name), ["soy sauce", "rice vinegar"]);
});

test("non-object rows inside a valid array are dropped, not fatal", () => {
  const items = parseItems('[1, "milk", null, {"name":"oat milk"}]');
  assert.deepEqual(items.map((i) => i.name), ["oat milk"]);
});

test("a parsed-object response envelope is not flattened to nothing", async () => {
  // Some instruct deployments answer with `response` as an already-parsed
  // OBJECT (not a string, not an array). The items inside must survive.
  const env = {
    AI: {
      run: async () => ({
        response: { store: "Aldi", items: [{ name: "muesli", confidence: 0.9 }] },
      }),
    },
  };
  const result = await handleScan(
    new Request("https://worker.test/scan?mode=receipt&photos=0", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ lines: ["ALDI", "MUESLI 750G 2.19"] }),
    }),
    env
  );
  assert.equal(result.status, 200);
  assert.equal(result.body.items.length, 1, JSON.stringify(result.body));
  assert.equal(result.body.items[0].name, "muesli");
});

test("a receipt header store is normalised to the chain label end to end", async () => {
  const env = {
    AI: {
      run: async () => ({
        response:
          '{"store":"COSTCO WHSE #1021","items":[{"name":"eggs","quantity":1,"unit":"items","size":null,"confidence":0.9}]}',
      }),
    },
  };
  const result = await handleScan(
    new Request("https://worker.test/scan?mode=receipt&photos=0", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ lines: ["COSTCO WHSE #1021", "EGGS 5DZ 12.99"] }),
    }),
    env
  );
  assert.equal(result.body.store, "Costco");
  // And the club profile drives the proposed sizes for the unlabelled item.
  assert.ok(result.body.items[0].sizeOptions.includes("24 count"));
});

test("truncation salvage inside the object envelope keeps completed items", () => {
  const cut =
    '{"store":"Wegmans","items":[{"name":"gouda","confidence":0.9},{"name":"salami","confidence":0.85},{"name":"crack';
  const scan = parseScan(cut);
  assert.equal(scan.store, "Wegmans");
  assert.deepEqual(scan.items.map((i) => i.name), ["gouda", "salami"]);
});

// ---- round two: parser resilience ------------------------------------------

test("trailing commas do not cost the scan", () => {
  const items = parseItems(String.raw`[{"name":"almond butter","confidence":0.9,},]`);
  assert.deepEqual(items.map((i) => i.name), ["almond butter"]);
  const scan = parseScan(String.raw`{"store":"Lidl","items":[{"name":"quark",},],}`);
  assert.equal(scan.store, "Lidl");
  assert.equal(scan.items[0].name, "quark");
});

test("a rambling name is trimmed at a word break, not deleted", () => {
  const items = parseItems(JSON.stringify([
    { name: "organic free range boneless skinless chicken breast family pack value size" },
  ]));
  assert.equal(items.length, 1);
  assert.ok(items[0].name.length <= 60);
  assert.ok(items[0].name.startsWith("organic free range"));
  assert.ok(!items[0].name.endsWith(" "));
});

test("box coordinates arriving as strings are read as numbers", () => {
  const items = parseItems('[{"name":"jam","box":["0.1","0.2","0.5","0.9"]}]');
  assert.deepEqual(items[0].box, [0.1, 0.2, 0.5, 0.9]);
});

test("a packet gets the same size question a pack does", () => {
  assert.ok(sizeOptionsFor("instant yeast", "packet", null, "US").length > 0);
});

// ---- round two: the shelf path end to end ----------------------------------
//
// Everything above the receipt-lines tests drove parsers directly; the shelf
// branch of handleScan — model order, per-model prompt dialects, fallback on
// error, detection grounding — had no integration coverage at all.

const shelfRequest = (query = "photos=0") =>
  new Request(`https://worker.test/scan?${query}`, {
    method: "POST",
    headers: { "Content-Type": "image/jpeg" },
    body: new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4]),
  });

test("a failed vision model falls through with the right prompt dialects", async () => {
  const calls = [];
  const env = {
    AI: {
      run: async (model, input) => {
        calls.push({ model, input });
        if (input.task === "detect") return { objects: [{ x_min: 0.2, y_min: 0.3, x_max: 0.6, y_max: 0.8 }] };
        if (model.includes("moondream")) throw new Error("5016: capacity");
        return { response: [{ name: "hummus", quantity: 1, unit: "tub", confidence: 0.9, box: [0.1, 0.1, 0.5, 0.5] }] };
      },
    },
  };
  const result = await handleScan(shelfRequest(), env);
  assert.equal(result.status, 200);
  assert.equal(result.body.model, "@cf/meta/llama-3.2-11b-vision-instruct");
  assert.equal(result.body.items[0].name, "hummus");
  assert.equal(result.body.attempts.length, 1);

  const moondream = calls.find((c) => c.model.includes("moondream") && c.input.task === "query");
  const llama = calls.find((c) => c.model.includes("llama-3.2"));
  // Moondream speaks question + data URI; Llama speaks prompt + byte array.
  assert.ok(typeof moondream.input.question === "string");
  assert.ok(moondream.input.image.startsWith("data:image/jpeg;base64,"));
  assert.ok(typeof llama.input.prompt === "string");
  assert.ok(llama.input.prompt.includes('"box"'));
  assert.ok(Array.isArray(llama.input.image));

  // Grounding ran against the detection head and its box replaced the JSON one.
  const detect = calls.find((c) => c.input.task === "detect");
  assert.equal(detect.input.target, "hummus");
  assert.deepEqual(result.body.items[0].box, [0.2, 0.3, 0.6, 0.8]);
});

test("detection finding nothing drops the item below the pre-tick bar", async () => {
  const env = {
    AI: {
      run: async (model, input) => {
        if (input.task === "detect") return { objects: [] };
        return { result: { answer: '[{"name":"saffron","quantity":1,"unit":"jar","confidence":0.95}]' } };
      },
    },
  };
  const result = await handleScan(shelfRequest(), env);
  assert.equal(result.body.items[0].name, "saffron");
  assert.equal(result.body.items[0].confidence, 0.55);
});

test("every vision model failing is an empty 200 with the attempt trail", async () => {
  const env = { AI: { run: async () => { throw new Error("down"); } } };
  const result = await handleScan(shelfRequest(), env);
  assert.equal(result.status, 200);
  assert.deepEqual(result.body.items, []);
  assert.equal(result.body.model, null);
  assert.equal(result.body.attempts.length, 3);
});
