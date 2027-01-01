/**
 * Parser tests for the scan endpoint. `npm test` in server/worker.
 *
 * These cover the half of server scanning that has no model in it: what the
 * Worker does with whatever text a vision model hands back. That is where every
 * bug that reaches the pantry actually lives — a model saying "Sure! Here is
 * the list:" before its JSON, answering "unknown" for a jar it could not read,
 * or claiming four hundred cartons of milk.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  applyDetectOutcome,
  cleanReceiptLines,
  dedupe,
  handleScan,
  cleanReadRows,
  parseItems,
  parseScan,
  attachSizeOptions,
  receiptLinesPrompt,
} from "../src/scan.js";
import { MAX_SCANS_PER_DAY, MAX_SCANS_PER_DAY_TOTAL } from "../src/scan.js";
import worker from "../src/index.js";
import { resolveStoreChain } from "../src/sizes.js";
import { freshDB } from "./d1.mjs";

test("plain JSON array", () => {
  const items = parseItems('[{"labelText":"Organic Whole Milk","brand":"Horizon","quantity":2,"unit":"carton","confidence":0.92}]');
  assert.equal(items.length, 1);
  assert.deepEqual(items[0], {
    // `name` before the catalogue has spoken is the label text, lowercased.
    // `resolveAgainstCatalogue` overwrites it with the canonical grocery
    // name when a product matches; see src/grocery.js.
    name: "organic whole milk", labelText: "Organic Whole Milk",
    brand: "Horizon", barcode: null, quantity: 2, unit: "carton",
    size: null, description: null, confidence: 0.92, box: null,
  });
});

test("a row that only carries `name` still parses", () => {
  // The receipt path returns an expanded name and no label text, and older
  // cached shelf answers are the same shape. Both must survive.
  const items = parseItems('[{"name":"whole milk","quantity":1}]');
  assert.equal(items[0].name, "whole milk");
  assert.equal(items[0].labelText, "whole milk");
});

test("legible barcode digits are kept, junk is not", () => {
  assert.equal(parseItems('[{"labelText":"milk","barcode":"0 12345 67890 5"}]')[0].barcode, "012345678905");
  assert.equal(parseItems('[{"labelText":"milk","barcode":"12 OZ"}]')[0].barcode, null);
});

test("a believable box survives, tidied", () => {
  const items = parseItems('[{"name":"milk","box":[0.6199999,0.11,0.86,0.55]}]');
  assert.deepEqual(items[0].box, [0.62, 0.11, 0.86, 0.55]);
});

test("a percent-form box is brought back to fractions", () => {
  const items = parseItems('[{"name":"milk","box":[12, 40, 35, 90]}]');
  assert.deepEqual(items[0].box, [0.12, 0.4, 0.35, 0.9]);
});

test("unusable boxes are dropped rather than repaired", () => {
  const rows = [
    { name: "a milk", box: [0.4, 0.4, 0.41, 0.9] }, // sliver
    { name: "b milk", box: [0.9, 0.2, 0.3, 0.8] }, // inverted
    { name: "c milk", box: [120, 40, 300, 400] }, // pixels: image size unknown
    { name: "d milk", box: ["l", "t", "r", "b"] },
    { name: "e milk", box: [0.1, 0.2, 0.3] },
    { name: "f milk" },
  ];
  const items = parseItems(JSON.stringify(rows));
  assert.deepEqual(items.map((i) => i.box), [null, null, null, null, null, null]);
});

test("a box is clamped into the frame", () => {
  const items = parseItems('[{"name":"milk","box":[-0.05, 0.1, 1.2, 0.9]}]');
  assert.deepEqual(items[0].box, [0, 0.1, 1, 0.9]);
});

test("dedupe keeps the first box and fills a missing one", () => {
  const raw = JSON.stringify([
    { name: "milk", quantity: 1, box: [0.1, 0.1, 0.3, 0.5] },
    { name: "milk", quantity: 1, box: [0.6, 0.1, 0.8, 0.5] },
    { name: "eggs", quantity: 1 },
    { name: "eggs", quantity: 1, box: [0.2, 0.6, 0.4, 0.9] },
  ]);
  const merged = dedupe(parseScan(raw).items);
  assert.deepEqual(merged.map((i) => [i.name, i.quantity, i.box]), [
    ["milk", 2, [0.1, 0.1, 0.3, 0.5]],
    ["eggs", 2, [0.2, 0.6, 0.4, 0.9]],
  ]);
});

test("a labelled size and a description survive normalisation", () => {
  const items = parseItems(
    '[{"name":"orange juice","size":"1.89 L","description":"Pulp-free orange juice from concentrate.","confidence":0.9}]'
  );
  assert.deepEqual(items[0].size, { amount: 1.89, unit: "l", text: "1.89 L" });
  assert.equal(items[0].description, "Pulp-free orange juice from concentrate.");
});

test("an unreadable size stays null rather than guessed", () => {
  const items = parseItems('[{"name":"milk","size":null},{"name":"rice","size":"the big one"}]');
  assert.deepEqual(items.map((i) => i.size), [null, null]);
});

test("receipt object envelope carries the store", () => {
  const scan = parseScan('{"store":"COSTCO WHSE #1021","items":[{"name":"whole milk","size":"1 gal"}]}');
  assert.equal(scan.store, "COSTCO WHSE #1021");
  assert.equal(scan.items[0].name, "whole milk");
  assert.deepEqual(scan.items[0].size, { amount: 1, unit: "gal", text: "1 gal" });
});

test("placeholder store names are refused", () => {
  assert.equal(parseScan('{"store":"unknown","items":[{"name":"milk"}]}').store, null);
  assert.equal(parseScan('{"store":"not visible","items":[{"name":"milk"}]}').store, null);
});

test("a truncated answer keeps the items that did arrive", () => {
  const cut = '[{"name":"milk","confidence":0.9},{"name":"eggs","confidence":0.8},{"name":"chee';
  assert.deepEqual(parseItems(cut).map((i) => i.name), ["milk", "eggs"]);
  const cutObject = '{"store":"Tesco","items":[{"name":"milk"},{"name":"bre';
  const scan = parseScan(cutObject);
  assert.equal(scan.store, "Tesco");
  assert.deepEqual(scan.items.map((i) => i.name), ["milk"]);
});

test("size options are attached only where a size is missing and plausible", () => {
  const items = [
    { name: "whole milk", unit: "carton", size: null },
    { name: "olive oil", unit: "bottle", size: { amount: 1, unit: "l", text: "1 L" } },
    { name: "banana", unit: "bunch", size: null },
  ];
  attachSizeOptions(items, null, "US");
  assert.equal(items[0].needsSizeConfirmation, true);
  assert.ok(items[0].sizeOptions.includes("1 gal"));
  assert.equal(items[1].sizeOptions, undefined);
  assert.equal(items[2].sizeOptions, undefined);
});

test("a club chain proposes bulk sizes; a metric country proposes metric", () => {
  const costco = [{ name: "eggs", unit: "items", size: null }];
  attachSizeOptions(costco, resolveStoreChain("Costco Wholesale"), "US");
  assert.ok(costco[0].sizeOptions.includes("24 count"));

  const metric = [{ name: "whole milk", unit: "carton", size: null }];
  attachSizeOptions(metric, null, "DE");
  assert.ok(metric[0].sizeOptions.includes("1 L"));
  assert.ok(!metric[0].sizeOptions.includes("1 gal"));
});

test("an echoed example row dissolves in the junk filters", () => {
  // Both models leak the prompt example into answers; the example is built
  // from placeholders so the leak cleans itself. The name alone kills the
  // row, and the placeholder brand, description and store die individually
  // even when attached to a real item.
  const echoed = parseItems(
    '[{"name":"product","brand":"BrandName","quantity":1,"unit":"bottle","size":"500 ml","description":"One short factual sentence.","confidence":0.9}]'
  );
  assert.deepEqual(echoed, []);
  const hybrid = parseItems(
    '[{"name":"ketchup","brand":"BrandName","description":"One short factual sentence.","confidence":0.7}]'
  );
  assert.equal(hybrid[0].name, "ketchup");
  assert.equal(hybrid[0].brand, null);
  assert.equal(hybrid[0].description, null);
  const store = parseScan('{"store":"StoreName","items":[{"name":"milk"}]}');
  assert.equal(store.store, null);
});

test("detection found: box lands and confidence reaches the tick bar", () => {
  const item = { name: "ketchup", confidence: 0.5, box: null };
  applyDetectOutcome(item, [
    { x_min: 0.1, y_min: 0.1, x_max: 0.2, y_max: 0.3 },
    { x_min: 0.5, y_min: 0.1, x_max: 0.9, y_max: 0.9 }, // larger: anchors the marker
  ]);
  assert.deepEqual(item.box, [0.5, 0.1, 0.9, 0.9]);
  assert.equal(item.confidence, 0.6);
});

test("detection empty: confidence is capped below the bar, box kept if any", () => {
  const item = { name: "tea", confidence: 0.9, box: [0.6, 0.1, 0.8, 0.5] };
  applyDetectOutcome(item, []);
  assert.equal(item.confidence, 0.55);
  assert.deepEqual(item.box, [0.6, 0.1, 0.8, 0.5]);
});

test("detection error changes nothing", () => {
  const item = { name: "eggs", confidence: 0.9, box: null };
  applyDetectOutcome(item, null);
  assert.equal(item.confidence, 0.9);
  assert.equal(item.box, null);
});

test("a strong prior confidence is not diluted by a successful detection", () => {
  const item = { name: "cola", confidence: 0.95, box: null };
  applyDetectOutcome(item, [{ x_min: 0.1, y_min: 0.1, x_max: 0.6, y_max: 0.8 }]);
  assert.equal(item.confidence, 0.95);
});

test("markdown fence is stripped", () => {
  const raw = '```json\n[{"name":"Eggs","quantity":12,"unit":"items"}]\n```';
  const items = parseItems(raw);
  assert.equal(items.length, 1);
  assert.equal(items[0].name, "eggs");
});

test("prose either side of the array", () => {
  const raw = 'Sure! Here is what I see: [{"name":"olive oil","unit":"bottle"}] Hope that helps.';
  assert.equal(parseItems(raw)[0].name, "olive oil");
});

test("refusals and non-food placeholders are dropped", () => {
  assert.deepEqual(parseItems("I cannot see anything in this image."), []);
  assert.deepEqual(parseItems('[{"name":"unknown"},{"name":"item"},{"name":"assorted"}]'), []);
});

test("unbelievable quantities fall back to one", () => {
  const items = parseItems('[{"name":"milk","quantity":400},{"name":"rice","quantity":-3},{"name":"beans","quantity":"lots"}]');
  assert.deepEqual(items.map((i) => i.quantity), [1, 1, 1]);
});

test("unrecognised units become items", () => {
  const items = parseItems('[{"name":"milk","unit":"gallon jug"},{"name":"rice","unit":"BAG"}]');
  assert.deepEqual(items.map((i) => i.unit), ["items", "bag"]);
});

test("names are cleaned of articles, parentheticals and quoting", () => {
  const items = parseItems(String.raw`[{"name":"A carton of \"Whole Milk\" (1 gal)"}]`);
  assert.equal(items[0].name, "carton of whole milk");
});

test("confidence is clamped and defaulted", () => {
  const items = parseItems('[{"name":"milk","confidence":5},{"name":"rice","confidence":-1},{"name":"beans"}]');
  assert.deepEqual(items.map((i) => i.confidence), [1, 0, 0.5]);
});

test("a non-array answer is refused rather than half-read", () => {
  assert.deepEqual(parseItems('{"name":"milk"}'), []);
  assert.deepEqual(parseItems(""), []);
  assert.deepEqual(parseItems(null), []);
});

test("an already-parsed array is taken as-is", () => {
  // Llama 3.2 vision returns `response` as a real array rather than text.
  const items = parseItems([{ name: "Cheerios", brand: "Nestle", quantity: 1, unit: "box", confidence: 0.9 }]);
  assert.equal(items.length, 1);
  assert.equal(items[0].name, "cheerios");
  assert.equal(items[0].unit, "box");
});

test("moondream's newline-formatted JSON", () => {
  const raw = '[\n  {\n    "name": "cheerios",\n    "quantity": 300,\n    "unit": "carton"\n  }\n]';
  const items = parseItems(raw);
  assert.equal(items[0].name, "cheerios");
  // 300 is the pack weight read off the label, not a count of cartons.
  assert.equal(items[0].quantity, 1);
});

// ---- the receipt-lines path ------------------------------------------------
//
// The app OCRs the receipt on the phone and POSTs text, so this half of the
// scan runs with no vision model at all. These tests drive handleScan with a
// stub AI binding: what gets asserted is the request plumbing — which model
// family answers, what the prompt carries, how the envelope comes back — not
// any model's judgement.

test("cleanReceiptLines keeps rows and drops junk", () => {
  const lines = cleanReceiptLines([
    "  GV WHL MLK GAL   3.48 ",
    "BNLS\tSKNLS  CHKN BRST 8.97",
    "", " ", "x", 42, null,
    "A".repeat(400),
  ]);
  assert.deepEqual(lines.slice(0, 2), ["GV WHL MLK GAL 3.48", "BNLS SKNLS CHKN BRST 8.97"]);
  assert.equal(lines.length, 3);
  assert.equal(lines[2].length, 120);
});

test("cleanReceiptLines refuses non-arrays and caps the list", () => {
  assert.deepEqual(cleanReceiptLines("GV WHL MLK"), []);
  assert.deepEqual(cleanReceiptLines(null), []);
  assert.equal(cleanReceiptLines(Array(300).fill("KRO 2% MILK 2.99")).length, 120);
});

test("receiptLinesPrompt embeds the rows verbatim", () => {
  const prompt = receiptLinesPrompt(["WALMART", "GV WHL MLK GAL 3.48"]);
  assert.ok(prompt.includes("WALMART\nGV WHL MLK GAL 3.48"));
  assert.ok(prompt.includes('"store"'));
});

const linesRequest = (body, query = "mode=receipt&photos=0") =>
  new Request(`https://worker.test/scan?${query}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });

test("receipt lines run a text model and come back in the scan envelope", async () => {
  const calls = [];
  const env = {
    AI: {
      run: async (model, input) => {
        calls.push({ model, input });
        return {
          response:
            '{"store":"Walmart","items":[{"name":"whole milk","brand":null,"quantity":1,"unit":"items","size":"1 gal","confidence":0.9}]}',
        };
      },
    },
  };
  const result = await handleScan(
    linesRequest({ lines: ["WALMART", "GV WHL MLK GAL 3.48", "TOTAL 3.48"] }), env);
  assert.equal(result.status, 200);
  assert.equal(result.body.model, "@cf/meta/llama-3.3-70b-instruct-fp8-fast");
  assert.equal(result.body.store, "Walmart");
  assert.equal(result.body.items.length, 1);
  assert.equal(result.body.items[0].name, "whole milk");
  assert.equal(result.body.items[0].size.text, "1 gal");
  // One call, to the text model, carrying the rows — never a vision model.
  assert.equal(calls.length, 1);
  assert.ok(calls[0].input.messages[0].content.includes("GV WHL MLK GAL 3.48"));
});

test("a failed text model falls through to the next", async () => {
  const asked = [];
  const env = {
    AI: {
      run: async (model) => {
        asked.push(model);
        if (asked.length === 1) throw new Error("capacity");
        return { response: '{"store":null,"items":[{"name":"bananas","confidence":0.8}]}' };
      },
    },
  };
  const result = await handleScan(linesRequest({ lines: ["BAN 1.24"] }), env);
  assert.equal(result.status, 200);
  assert.equal(result.body.items[0].name, "bananas");
  assert.equal(result.body.model, asked[1]);
  assert.equal(result.body.attempts.length, 1);
});

test("no usable text answer is an empty scan, not an error", async () => {
  const env = { AI: { run: async () => ({ response: "I cannot help with that." }) } };
  const result = await handleScan(linesRequest({ lines: ["BAN 1.24"] }), env);
  assert.equal(result.status, 200);
  assert.deepEqual(result.body.items, []);
  assert.equal(result.body.model, null);
});

test("lines outside receipt mode are ignored, and no image still 400s", async () => {
  const env = { AI: { run: async () => { throw new Error("must not run"); } } };
  const result = await handleScan(linesRequest({ lines: ["BAN 1.24"] }, "mode=shelf&photos=0"), env);
  assert.equal(result.status, 400);
  assert.equal(result.body.error, "no_image");
});

test("an all-junk lines array still 400s rather than scanning nothing", async () => {
  const env = { AI: { run: async () => { throw new Error("must not run"); } } };
  const result = await handleScan(linesRequest({ lines: ["", "x", 7] }), env);
  assert.equal(result.status, 400);
});

test("the OpenAI-dialect text envelope is understood", async () => {
  // llama 3.3 70B answers with choices[0].message.content and a parsed
  // `response` object — the shape that silently emptied the first deploy.
  const env = {
    AI: {
      run: async () => ({
        choices: [{ message: { role: "assistant", content: '{"store":"Kroger","items":[{"name":"whole milk","confidence":0.95}]}' } }],
        response: { store: "Kroger", items: [{ name: "whole milk", confidence: 0.95 }] },
        object: "chat.completion",
      }),
    },
  };
  const result = await handleScan(linesRequest({ lines: ["KRO 2% RDCD FAT MILK 2.99"] }), env);
  assert.equal(result.status, 200);
  assert.equal(result.body.model, "@cf/meta/llama-3.3-70b-instruct-fp8-fast");
  assert.equal(result.body.items[0].name, "whole milk");
  assert.equal(result.body.store, "Kroger");
});

test("receipt mode ignores a stray ocr parameter", async () => {
  const questions = [];
  const env = {
    AI: {
      run: async (model, input) => {
        if (input.messages) return { response: '{"store":null,"items":[{"name":"bananas"}]}' };
        questions.push(input.question);
        return { result: { answer: "[]" } };
      },
    },
  };
  const result = await handleScan(
    linesRequest({ lines: ["BAN 1.24"] }, "mode=receipt&photos=0&ocr=stray%20words"), env);
  assert.equal(result.status, 200);
  assert.equal(result.body.items[0].name, "bananas");
  assert.equal(questions.length, 0);
});

// ---- the shelf-read path ---------------------------------------------------
//
// The app reads the shelf on the phone now — Vision OCR for the printed words,
// Vision barcode detection for the codes, joined by geometry — and POSTs what
// it read. So this half runs with no vision model either, and these tests hold
// that line: the endpoint must not reach for a model when the reading is
// already done.

test("cleanReadRows keeps read rows and drops junk", () => {
  const rows = cleanReadRows([
    { labelText: "Organic Whole Milk", brand: "Horizon", confidence: 0.9 },
    { labelText: "", barcode: "12 OZ" },
    "not an object", null, 42,
  ]);
  assert.equal(rows.length, 1);
  assert.equal(rows[0].labelText, "Organic Whole Milk");
  assert.equal(rows[0].brand, "Horizon");
  assert.equal(rows[0].name, "organic whole milk");
});

test("cleanReadRows refuses non-arrays and caps the list", () => {
  assert.deepEqual(cleanReadRows("Organic Whole Milk"), []);
  assert.deepEqual(cleanReadRows(null), []);
  assert.equal(cleanReadRows(Array(300).fill({ labelText: "milk" })).length, 40);
});

test("a barcode with no readable label is still a row", () => {
  // The shelf's ordinary case: the code faces the camera and the print does
  // not. The digits carry the row into the catalogue on their own.
  const rows = cleanReadRows([{ barcode: "0049000006346", confidence: 0.99 }]);
  assert.equal(rows.length, 1);
  assert.equal(rows[0].barcode, "0049000006346");
  assert.equal(rows[0].labelText, "");
});

const readRequest = (body, query = "mode=shelf&photos=0") =>
  new Request(`https://worker.test/scan?${query}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });

test("read rows come back in the scan envelope without calling a model", async () => {
  const calls = [];
  const env = { AI: { run: async (model) => { calls.push(model); return {}; } } };
  const result = await handleScan(
    readRequest({
      read: [
        { labelText: "Kirkland Olive Oil", barcode: "0049000006346", confidence: 0.99,
          box: [0.2, 0.3, 0.4, 0.7] },
        { labelText: "Lucerne Whole Milk", confidence: 0.8 },
      ],
    }),
    env
  );
  assert.equal(result.status, 200);
  assert.equal(result.body.model, "on-device");
  assert.equal(result.body.items.length, 2);
  assert.equal(result.body.items[0].labelText, "Kirkland Olive Oil");
  assert.deepEqual(result.body.items[0].box, [0.2, 0.3, 0.4, 0.7]);
  // The whole point: no neurons spent. Not for reading, not for grounding.
  assert.equal(calls.length, 0);
});

test("a read shelf scans on a deployment with no AI binding at all", async () => {
  const result = await handleScan(readRequest({ read: [{ labelText: "Barilla Penne" }] }), {});
  assert.equal(result.status, 200);
  assert.equal(result.body.items[0].labelText, "Barilla Penne");
});

test("a photo with no read rows still needs the AI binding", async () => {
  const result = await handleScan(readRequest({ image: "notbase64!!" }), {});
  assert.equal(result.status, 503);
  assert.equal(result.body.error, "vision_unavailable");
});

test("read rows win over an image that arrives with them", async () => {
  const calls = [];
  const env = { AI: { run: async (model) => { calls.push(model); return {}; } } };
  const result = await handleScan(
    readRequest({ read: [{ labelText: "Heinz Ketchup" }], image: "AAAA" }), env);
  assert.equal(result.body.items.length, 1);
  assert.equal(result.body.items[0].labelText, "Heinz Ketchup");
  assert.equal(calls.length, 0);
});

test("two packages read by barcode alone stay two rows", async () => {
  // Neither has a label to key on. Keyed on the label they would share one
  // empty string, collapse, and lose a product without saying so.
  const result = await handleScan(
    readRequest({
      read: [
        { barcode: "0049000006346", confidence: 0.99 },
        { barcode: "0078742000114", confidence: 0.99 },
      ],
    }),
    {}
  );
  assert.equal(result.body.items.length, 2);
  assert.deepEqual(result.body.items.map((i) => i.barcode).sort(), [
    "0049000006346",
    "0078742000114",
  ]);
});

test("read rows come back in the order the shelf was read", async () => {
  const result = await handleScan(
    readRequest({
      read: [
        { labelText: "Top Left" }, { labelText: "Top Right" },
        { labelText: "Bottom Left" }, { labelText: "Bottom Right" },
      ],
    }),
    {}
  );
  assert.deepEqual(
    result.body.items.map((i) => i.labelText),
    ["Top Left", "Top Right", "Bottom Left", "Bottom Right"]
  );
});

// --- who may spend the deployment's neurons ---------------------------

test("a signed-out photo scan is refused before any model runs", async () => {
  // The Worker URL ships inside the app binary, so an ungated model call is
  // anybody's to spend — and once the day's neurons are gone every real
  // scan answers `vision_unavailable`. The router supplies `viewer`; these
  // other tests pass none and stay ungated, because what they exercise is
  // the parsing, against an `env` with no DB to look a session up in.
  const calls = [];
  const env = { AI: { run: async (model) => { calls.push(model); return {}; } } };
  const result = await handleScan(readRequest({ image: "AAAA" }), env, {
    viewer: async () => null,
  });
  assert.equal(result.status, 401);
  assert.equal(result.body.error, "sign_in_required");
  assert.equal(calls.length, 0);
});

test("a signed-in photo scan is let through", async () => {
  const env = { DB: freshDB(), AI: { run: async () => ({ response: '{"items":[]}' }) } };
  const result = await handleScan(readRequest({ image: "AAAA" }), env, {
    viewer: async () => ({ id: "u_1" }),
  });
  assert.notEqual(result.status, 401);
});

test("a phone-read shelf still scans signed out", async () => {
  // It costs no neurons, so it is not gated — a signed-out shelf scan, and a
  // deployment with the day's budget spent, both keep working.
  const result = await handleScan(
    readRequest({ read: [{ labelText: "Barilla Penne" }] }),
    {},
    { viewer: async () => null },
  );
  assert.equal(result.status, 200);
  assert.equal(result.body.items[0].labelText, "Barilla Penne");
});

// --- daily limits ------------------------------------------------------

function limitedEnv() {
  const calls = [];
  const env = {
    DB: freshDB(),
    AI: { run: async (model) => { calls.push(model); return { response: '{"items":[]}' }; } },
  };
  const scan = (id, body = { image: "AAAA" }) =>
    handleScan(readRequest(body), env, { viewer: async () => ({ id }) });
  const setCount = (id, count) =>
    env.DB.prepare("INSERT OR REPLACE INTO scan_daily (user_id, day, count) VALUES (?, ?, ?)")
      .bind(id, new Date().toISOString().slice(0, 10), count).run();
  const getCount = async (id) =>
    (await env.DB.prepare("SELECT count FROM scan_daily WHERE user_id = ?").bind(id).first())?.count ?? 0;
  return { env, calls, scan, setCount, getCount };
}

test("an account's last scan of the day runs and the next is refused before any model", async () => {
  const t = limitedEnv();
  await t.setCount("u_1", MAX_SCANS_PER_DAY - 1);
  assert.equal((await t.scan("u_1")).status, 200);
  const before = t.calls.length;
  const total = await t.getCount("*");
  const refused = await t.scan("u_1");
  assert.equal(refused.status, 429);
  assert.equal(refused.body.error, "scan_limit");
  assert.ok(refused.body.message);
  assert.equal(t.calls.length, before);
  assert.equal(await t.getCount("*"), total, "a refused account must not use up the shared total");
  assert.equal((await t.scan("u_2")).status, 200, "other accounts are unaffected");
});

test("the total across accounts is limited too", async () => {
  const t = limitedEnv();
  await t.setCount("*", MAX_SCANS_PER_DAY_TOTAL);
  assert.equal((await t.scan("u_new")).status, 429);
  assert.equal(t.calls.length, 0);
});

test("yesterday's scans do not count, and neither do invalid or phone-read ones", async () => {
  const t = limitedEnv();
  await t.env.DB.prepare("INSERT INTO scan_daily (user_id, day, count) VALUES ('u_1', '2020-01-01', 9999)").run();
  assert.equal((await t.scan("u_1")).status, 200);
  await t.scan("u_3", {});
  await t.scan("u_3", { read: [{ labelText: "Barilla Penne" }] });
  assert.equal(await t.getCount("u_3"), 0);
});

test("the model health check needs the operator's token", async () => {
  const t = limitedEnv();
  const env = { ...t.env, SEED_TOKEN: "secret" };
  const get = (headers) => worker.fetch(new Request("https://worker.test/scan/health", { headers }), env);
  assert.equal((await get({})).status, 401);
  assert.equal(t.calls.length, 0);
  assert.equal((await get({ "X-Seed-Token": "secret" })).status, 200);
});
