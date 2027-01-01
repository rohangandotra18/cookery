/**
 * Server-side grocery scanning for Cookery.
 *
 * The whole recognition path lives here rather than on the phone. The old
 * phone-side pipeline ran Vision OCR, rectangle/contour detection and a CoreML
 * classifier per frame and still could not name a jar; this hands one frame to
 * a vision model and gets product names back. It is also the reason scanning is
 * now testable: `curl -X POST --data-binary @shelf.jpg .../scan` is the whole
 * test, with no simulator and no camera in the loop.
 *
 * Endpoints:
 *   POST /scan?mode=shelf                -> { items:[{name,brand,quantity,unit,size,description,confidence,box,imageUrl,…}] }
 *                                           `box` is [left,top,right,bottom] as 0-1 fractions of the frame — where the
 *                                           item sits, so the app can mark it on the photo. Null when nothing placed it.
 *   POST /scan?mode=receipt              -> same shape read off a till receipt, plus the store the receipt is from.
 *                                           The app does not send receipt photos any more: it OCRs the paper on the
 *                                           phone (measured 100% line capture where the vision models manage 41% —
 *                                           scripts/receipt_bench.py) and POSTs JSON { lines: ["GV WHL MLK GAL 3.48", …] }.
 *                                           A text model expands the abbreviations; the photo body still works as the
 *                                           fallback for a client with no readable OCR result.
 *   GET  /scan/health  (X-Seed-Token)    -> which vision models this deployment can reach
 *   GET  /image?name=<grocery name>      -> { url } product photo, white background
 *   GET  /image?names=a,b,c              -> { images: { a: url, b: url } }
 *
 * Sizing: each item carries the package size when a model could read one off
 * the label (`size: {amount, unit, text}`), and when it could not, the likely
 * sizes for that product at the shopper's store and in their country's units
 * (`sizeOptions` + `needsSizeConfirmation`), so the app can ask the user to
 * confirm one instead of storing a guess. See `sizes.js`.
 *
 * The body may be a raw image (Content-Type: image/jpeg) or JSON
 * { image: "<base64>", store, mode }. Raw is what the app sends — base64 costs
 * a third more bytes on a kitchen connection for nothing.
 */

// Tried in order. The first that answers with parseable items wins, and the
// name of the one that answered comes back in the response so a bad scan can
// be traced to a model rather than guessed at.
//
// Moondream leads because it is the one built for this: a 2B-active vision
// model that answers a structured question about a photo in well under a
// second, where the 11B Llama takes several and is gated behind a licence
// acceptance per account. The others are here so a model being unavailable to
// an account degrades the scan instead of ending it.
//
// `shape` is the input dialect, and they genuinely differ — Moondream wants a
// base64 data URI and a `question`, the Llama and LLaVA families want a byte
// array and a `prompt`. Getting this wrong reads as "the model returned
// nothing", which is why it is a table rather than three call sites.
const VISION_MODELS = [
  { id: "@cf/moondream/moondream3.1-9B-A2B", shape: "moondream" },
  { id: "@cf/meta/llama-3.2-11b-vision-instruct", shape: "bytes" },
  { id: "@cf/llava-hf/llava-1.5-7b-hf", shape: "bytes" },
];

// The receipt-lines path: the phone reads the paper with the OS's OCR and
// sends exact text, so the model's job here is language, not eyesight —
// expanding "GV WHL MLK GAL" into "whole milk". Text models are much better
// at that than the vision models are at reading a till photo (measured in
// scripts/receipt_bench.py: OCR captures every line where moondream drops
// more than half), and a 70B text model costs less per call than a vision
// pass. Ordered like VISION_MODELS: strongest first, fallback after.
const TEXT_MODELS = [
  "@cf/meta/llama-3.3-70b-instruct-fp8-fast",
  "@cf/meta/llama-3.1-8b-instruct-fp8",
];

// Two shelf prompts, selected per model — the dialects genuinely differ, the
// same way the input envelopes do.
//
// What changed, and it is the whole point of this file now: the model is no
// longer asked what the product *is*. It is asked to READ THE LABEL and give
// the words back. "Horizon Organic Whole Milk 1 GAL" is a thing a vision
// model can do well; "this is whole milk, filed under dairy" is a thing it
// does adequately and inconsistently, with a different vocabulary every run.
//
// The naming then happens against `grocery_products` and `grocery_items` in
// src/grocery.js, where a brand and a size are exact strings that either
// match a real package or do not. That moves the hard part from a model's
// judgement to a database lookup, and it is why the same jar photographed
// twice now lands on the same pantry row instead of "pasta sauce" one day
// and "marinara" the next.
//
// Moondream gets the lean schema. Asked for `confidence` and `box` up front
// it answers them — with one box copy-pasted onto every row, a blanket 0.9,
// the example's brand hallucinated as a product — and the good fields degrade
// with them (confirmed on the deployed model, three runs, identical each
// time). Its spatial answers come from the trained detection head instead
// (`groundItems`), and its pre-tick bar from detection succeeding.
//
// The Llama/LLaVA shape gets the rich schema: Llama honours it, returning a
// calibrated confidence and a usable box per row, and it costs LLaVA nothing
// it was going to get right anyway.
const SHELF_RULES_CORE = `- "labelText" is the wording printed on the package, as printed, in reading order: the product line and any descriptor under it. "Organic Whole Milk", "Chunky Garden Vegetable Pasta Sauce". Do not translate it, do not tidy it, do not replace it with what you think the product is.
- "brand" is the brand line exactly as it appears on the package, or null when no brand is legible.
- "size" is the net quantity printed on the package: "1.89 L", "12 oz", "500 g", "12 count". Only what you can actually read — null if it is not legible. Never guess a size.
- "barcode" is the digits under a barcode if any are legible, otherwise null.
- "quantity" is how many of that product are visible, as a number.
- "unit" is the container word: carton, bottle, jar, can, bag, box, bunch, items.
- When no text is legible on a package at all, say what kind of container and food it appears to be in "labelText" (for example "green glass bottle, olive oil") and give it a confidence below 0.4.
- Never invent a product you cannot see. Combine duplicates of the same product into one entry with a higher quantity.`;

// The example row's values are deliberate placeholders, not a plausible
// grocery. Both models leak the example into answers — a fridge would gain a
// phantom row one scan in several, and at every temperature, because the
// platform is not deterministic even at 0. A placeholder leak cleans itself
// instead: "product" is on `cleanLabelText`'s junk list and "BrandName" on
// the brand junk list, so an echoed row dissolves on parse where an echoed
// *milk* went into someone's pantry.
const SHELF_EXAMPLE_ROW =
  '{"labelText":"Product Name Descriptor","brand":"BrandName","barcode":null,"quantity":1,"unit":"bottle","size":"500 ml","confidence":0.9}';

const SHELF_PROMPT_LEAN = `You are looking at a photo of food storage: a fridge, a pantry shelf, a counter or a bag of shopping.
For every distinct food or drink package you can see, read the text printed on it.
Reply with ONLY a JSON array, no prose and no markdown fences:
[${SHELF_EXAMPLE_ROW}]
Rules:
${SHELF_RULES_CORE}
- "confidence" is 0 to 1, and it is about how clearly you could READ the label. Use below 0.5 when the wording is blurred or turned away and you are reconstructing it.`;

const SHELF_PROMPT_RICH = `You are looking at a photo of food storage: a fridge, a pantry shelf, a counter or a bag of shopping.
For every distinct food or drink package you can see, read the text printed on it.
Reply with ONLY a JSON array, no prose and no markdown fences:
[${SHELF_EXAMPLE_ROW.replace("}", ',"box":[0.62,0.11,0.86,0.55]}')}]
Rules:
${SHELF_RULES_CORE}
- "confidence" is 0 to 1, and it is about how clearly you could READ the label. Use below 0.5 when the wording is blurred or turned away and you are reconstructing it.
- "box" is where the product sits in the photo: [left, top, right, bottom] as fractions of the image size from the top-left corner, each 0 to 1. Bound the product itself, tightly. When the same product appears in several places, bound the clearest one. Use null if you cannot place it.`;

// The receipt example keeps a *real* expanded name where the shelf example
// uses a placeholder, deliberately: the example is how the model learns that
// "GV WHL MLK GAL" comes back as "whole milk" — with a placeholder name it
// returned every line verbatim-abbreviated (both benchmark runs). The
// example-leak risk that forced the shelf placeholder has not been observed
// on receipts (a receipt is text, not ambiguous objects); what *did* leak was
// the old example's "quantity":2 onto real rows, so the example count is 1.
const RECEIPT_PROMPT = `You are looking at a photo of a grocery till receipt.
Read the store name and the purchased line items.
Reply with ONLY a JSON object, no prose and no markdown fences:
{"store":"StoreName","items":[{"name":"whole milk","brand":null,"quantity":1,"unit":"items","size":"1 gal","confidence":0.9}]}
Rules:
- "store" is the store name printed at the top of the receipt, null when it is not visible.
- "name" is the expanded grocery name, lowercase. Receipts abbreviate: "GV WHL MLK GAL" is "whole milk", "BNLS SKNLS CHKN BRST" is "chicken breast".
- Include EVERY purchased line on the receipt, top to bottom. Do not stop early. A line you cannot fully expand still goes in, with your best guess and low confidence.
- Skip totals, subtotals, tax, change, loyalty lines, coupons and payment rows. Items only.
- "quantity" is 1 unless a count is explicitly printed on that line ("2 @", "QTY 3", "X2"). Never infer one.
- "size" is the package size when the line carries one ("GAL" is "1 gal", "2L" is "2 L", "18CT" is "18 count"), else null.
- "confidence" is 0 to 1; below 0.5 when the abbreviation is a guess.`;

// The lines variant shares RECEIPT_PROMPT's rules — same envelope, same
// quantity discipline, same confidence semantics — but the input is exact
// OCR text rather than pixels, so "include every line" stops being a plea to
// a vision model's attention and becomes a mapping over a list it was handed.
export function receiptLinesPrompt(lines) {
  return `These lines were read off a grocery till receipt by OCR, in printed order, one receipt row per line. A price usually ends its line.

${lines.join("\n")}

Reply with ONLY a JSON object, no prose and no markdown fences:
{"store":"StoreName","items":[{"name":"whole milk","brand":null,"quantity":1,"unit":"items","size":"1 gal","confidence":0.9}]}
Rules:
- "store" is the store named in the header rows, null when none is printed.
- "name" is the expanded grocery name, lowercase. Receipts abbreviate: "GV WHL MLK GAL" is "whole milk", "BNLS SKNLS CHKN BRST" is "chicken breast".
- Every purchased row becomes exactly one item, in order. Do not stop early. A row you cannot fully expand still goes in, with your best guess and low confidence.
- Skip totals, subtotals, tax, change, loyalty rows, coupons, payment rows, store and register numbers, dates and barcodes. Items only.
- "quantity" is 1 unless a count is printed on the row ("2 @", "QTY 3", "X2"). Never infer one.
- "size" is the package size when the row carries one ("GAL" is "1 gal", "18CT" is "18 count"), else null.
- "confidence" is 0 to 1; below 0.5 when the expansion is a guess.`;
}

// OCR rows as sent by the app, made safe to embed in a prompt: strings only,
// control characters and runs of whitespace collapsed, blank and one-glyph
// rows dropped, each row capped, the list capped. The caps are generous — a
// club-store run tops out around a hundred rows with header and footer — and
// exist so a hostile or buggy client cannot buy a megabyte of model context
// with a POST.
export function cleanReceiptLines(value) {
  if (!Array.isArray(value)) return [];
  const out = [];
  for (const entry of value) {
    if (typeof entry !== "string") continue;
    // eslint-disable-next-line no-control-regex
    const line = entry.replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim();
    if (line.length < 2) continue;
    out.push(line.slice(0, 120));
    if (out.length >= 120) break;
  }
  return out;
}

const MAX_IMAGE_BYTES = 6 * 1024 * 1024;

import { parseSize, resolveStoreChain, sizeOptionsFor, storePromptHint } from "./sizes.js";
import { hydrateItems, matchLabel } from "./grocery.js";
import { ftsQuery } from "./util.js";

// ---- request body ----------------------------------------------------------

/** Raw bytes out of whatever the client sent. */
async function imageBytes(request) {
  const type = (request.headers.get("Content-Type") || "").toLowerCase();
  if (type.startsWith("image/") || type === "application/octet-stream") {
    const buf = await request.arrayBuffer();
    return { bytes: new Uint8Array(buf), body: {} };
  }
  const body = await request.json().catch(() => null);
  if (!body || typeof body.image !== "string") return { bytes: null, body: body || {} };
  return { bytes: base64Bytes(body.image), body };
}

function base64Bytes(value) {
  // Tolerates a data: URL prefix, which is what a browser test harness sends.
  const comma = value.indexOf(",");
  const raw = value.startsWith("data:") && comma > 0 ? value.slice(comma + 1) : value;
  try {
    const binary = atob(raw.replace(/\s/g, ""));
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
    return out;
  } catch (_) {
    return null;
  }
}

// ---- model plumbing --------------------------------------------------------

/**
 * One vision call. Workers AI vision models disagree about both the input and
 * the output shape, so both are normalised here and every caller gets plain
 * text back.
 */
async function runVision(env, model, prompt, bytes, { reasoning = false } = {}) {
  const input =
    model.shape === "moondream"
      ? {
          task: "query",
          question: prompt,
          image: dataURI(bytes),
          // `reasoning` prepends a paragraph of thinking to the answer —
          // wasted tokens for a shelf, where the JSON is the whole point, but
          // callers can turn it on where enumeration quality is worth the
          // latency. `stream` stays off because it defaults to *true* — left
          // alone it returns an event stream rather than the object this
          // reads. Temperature 0 on purpose: at 0.1 the same photo flipped
          // between "cheerios" and "whole milk" run to run, and a scanner
          // that answers differently per tap reads as broken.
          reasoning,
          stream: false,
          temperature: 0,
          max_tokens: 2048,
        }
      : { prompt, image: Array.from(bytes), max_tokens: 2048 };
  return payload(await env.AI.run(model.id, input));
}

/**
 * One text-model call, for the receipt-lines path. Same temperature-zero
 * reasoning as vision: the same lines must expand to the same pantry, or a
 * rescan of the same paper reads as broken. `payload` already speaks the
 * `{ response: "…" }` envelope the instruct models answer with.
 */
async function runText(env, model, prompt) {
  return payload(
    await env.AI.run(model, {
      messages: [{ role: "user", content: prompt }],
      temperature: 0,
      max_tokens: 2048,
    })
  );
}

/**
 * The answer out of whatever envelope a model wrapped it in.
 *
 * All three shapes were confirmed against the deployed account rather than
 * taken from the catalogue, because all three are different and two of them
 * are not what the docs imply:
 *
 *   Moondream  { result: { answer: "<json text>", … }, usage }
 *   Llama 3.2  { response: [ …already-parsed array… ], tool_calls, usage }
 *   LLaVA      { description: "<json text>" }
 *
 * Llama returning a parsed array rather than text is why this returns
 * `string | array` and `parseItems` takes both: stringifying it here only to
 * parse it again downstream is a round trip that can only lose.
 */
function payload(result) {
  if (result == null) return "";
  if (typeof result === "string" || Array.isArray(result)) return result;
  if (result.result != null) return payload(result.result);
  // The OpenAI-dialect envelope the newer text models answer with (llama 3.3
  // 70B, confirmed via /scan/probe?textmodel=…): the text lives in
  // `choices[0].message.content`, and `response` holds an already-*parsed*
  // object, which the string/array key loop below rightly refuses.
  if (Array.isArray(result.choices)) {
    const message = result.choices[0] && result.choices[0].message;
    if (message && typeof message.content === "string" && message.content.trim()) {
      return message.content;
    }
  }
  for (const key of ["answer", "response", "description", "text", "caption"]) {
    const value = result[key];
    if (typeof value === "string" && value.trim()) return value;
    if (Array.isArray(value)) return value;
    // Some deployments hand `response` back as an already-parsed OBJECT —
    // the receipt envelope itself. `parseScan` takes that shape directly;
    // flattening it to "" here silently emptied the whole scan.
    if (value && typeof value === "object" && Array.isArray(value.items)) return value;
  }
  return "";
}

/** `data:image/jpeg;base64,...` — what Moondream takes for a local image. */
function dataURI(bytes, mime = "image/jpeg") {
  let binary = "";
  // Chunked: `String.fromCharCode(...bytes)` on a multi-megabyte photo blows
  // the argument limit and throws RangeError rather than returning a URI.
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
  }
  return `data:${mime};base64,${btoa(binary)}`;
}

/**
 * Submits the one-time licence acceptance some gated models require.
 *
 * Meta's vision models answer every real request with error 5016 until the
 * literal prompt "agree" has been sent once per account. It is not something a
 * user can be asked to do from a phone, and it is not something a deploy script
 * can do without an account token, so it is exposed here behind the same secret
 * that guards seeding.
 */
export async function acceptModelLicences(env) {
  const out = [];
  for (const model of VISION_MODELS) {
    try {
      await env.AI.run(model.id, { prompt: "agree" });
      out.push({ model: model.id, agreed: true });
    } catch (err) {
      out.push({ model: model.id, agreed: false, error: String((err && err.message) || err).slice(0, 200) });
    }
  }
  return out;
}

/**
 * A scan out of a model's answer: `{ store, items }`.
 *
 * Deliberately forgiving. Instruction-tuned models wrap JSON in prose or in a
 * ```json fence perhaps a third of the time, and rejecting those answers would
 * throw away a perfectly good scan. Two envelopes are accepted — the receipt
 * prompt asks for `{"store":…,"items":[…]}` so the till header comes back too,
 * and the shelf prompt (plus any model that ignores instructions) answers with
 * a bare array. Anything else is still refused — half-parsed junk in the
 * pantry is worse than a retry.
 */
export function parseScan(raw) {
  const none = { store: null, items: [] };
  // Llama hands back a parsed array; the rest hand back text that contains one.
  if (Array.isArray(raw)) return { store: null, items: raw.map(normalizeItem).filter(Boolean) };
  if (raw && typeof raw === "object" && Array.isArray(raw.items)) {
    return { store: cleanStore(raw.store), items: raw.items.map(normalizeItem).filter(Boolean) };
  }
  if (!raw || typeof raw !== "string") return none;
  let text = raw.trim();
  const fence = text.match(/```(?:json)?\s*([\s\S]*?)```/i);
  if (fence) text = fence[1].trim();

  const parsed = parseLoose(text);
  if (Array.isArray(parsed)) {
    return { store: null, items: parsed.map(normalizeItem).filter(Boolean) };
  }
  if (parsed && typeof parsed === "object" && Array.isArray(parsed.items)) {
    return { store: cleanStore(parsed.store), items: parsed.items.map(normalizeItem).filter(Boolean) };
  }
  return none;
}

/** The item list alone — what the parser tests and older callers use. */
export function parseItems(raw) {
  return parseScan(raw).items;
}

/**
 * JSON out of text that may carry prose around it or a truncated tail.
 *
 * The truncation branch matters: a long receipt with sizes can overrun
 * `max_tokens`, and the failure mode without this is the whole scan falling
 * through to a slower model that then truncates too. Cutting back to the last
 * complete object keeps the twenty items that did arrive.
 */
function parseLoose(text) {
  // Whichever bracket opens first decides which envelope to try first: the
  // receipt object `{"store":…,"items":[…]}` contains a `[`, and a
  // prose-wrapped array contains `{`s, so a fixed order misreads one of them.
  const objectFirst =
    text.indexOf("{") >= 0 && (text.indexOf("[") < 0 || text.indexOf("{") < text.indexOf("["));
  const shapes = objectFirst
    ? [["{", "}"], ["[", "]"]]
    : [["[", "]"], ["{", "}"]];
  for (const [open, close] of shapes) {
    const start = text.indexOf(open);
    if (start < 0) continue;
    const end = text.lastIndexOf(close);
    if (end > start) {
      const candidate = text.slice(start, end + 1);
      try {
        return JSON.parse(candidate);
      } catch (_) {
        // Trailing commas — `[{"name":"milk",},]` — are the commonest way a
        // model's otherwise-valid JSON fails to parse, and losing the scan
        // over one is absurd. Tried only after the strict parse fails, so
        // valid JSON is never rewritten.
        try {
          return JSON.parse(candidate.replace(/,\s*(?=[}\]])/g, ""));
        } catch (_) {
          /* fall through to the truncation salvage */
        }
      }
    }
    const cut = text.lastIndexOf("}");
    if (cut > start) {
      const salvaged = text.slice(start, cut + 1) + (open === "{" ? "]}" : "]");
      try {
        return JSON.parse(salvaged);
      } catch (_) {
        /* try the other bracket, or give up */
      }
    }
  }
  return null;
}

/** A believable store name off a receipt header, or null. */
function cleanStore(value) {
  if (typeof value !== "string") return null;
  const store = value.replace(/\s+/g, " ").trim();
  if (store.length < 2 || store.length > 40) return null;
  if (/^(unknown|null|none|n\/a|not visible|store|storename|receipt)$/i.test(store)) return null;
  return store;
}

const UNITS = new Set([
  "carton", "bottle", "jar", "can", "cans", "bag", "box", "packet", "pack",
  "bunch", "head", "loaf", "tub", "block", "punnet", "items", "item",
  "g", "kg", "ml", "l", "oz", "lb", "lbs",
]);

/**
 * One model row, cleaned into the shape the app stores.
 *
 * The row arrives with `labelText` — words read off a package — and leaves
 * with a `name` only if the catalogue matched it; see
 * `resolveAgainstCatalogue`. Until then `name` is the tidied label text, so
 * a scan still works end to end against a database with an empty catalogue.
 *
 * The receipt path is the same shape from the other direction: there the
 * model expands "GV WHL MLK GAL" and that expansion *is* the label text.
 */
function normalizeItem(row) {
  if (!row || typeof row !== "object") return null;
  const labelText = cleanLabelText(row.labelText ?? row.label ?? row.text ?? row.name);
  if (!labelText) return null;
  const name = cleanName(row.name) || cleanName(labelText) || labelText.toLowerCase();
  const quantity = believableQuantity(row.quantity);
  let unit = typeof row.unit === "string" ? row.unit.trim().toLowerCase() : "";
  // Models pluralise container words as often as not — "bottles", "boxes" —
  // and losing that to "items" loses real information. Try the word as given,
  // then singularised, before giving up.
  if (!UNITS.has(unit)) {
    const singular = [unit.replace(/s$/, ""), unit.replace(/es$/, "")].find((u) => u !== unit && UNITS.has(u));
    unit = singular || "items";
  }
  let confidence = Number(row.confidence);
  if (!Number.isFinite(confidence)) confidence = 0.5;
  confidence = Math.min(1, Math.max(0, confidence));
  // Llama writes the *word* "null" for a brand it could not read.
  const rawBrand = typeof row.brand === "string" ? row.brand.trim() : "";
  const brand = rawBrand && !/^(null|none|unknown|n\/a|brandname)$/i.test(rawBrand) ? rawBrand : null;
  // `parseSize(null)` is null, so a model that could not read the label leaves
  // `size` null here and the store-aware options fill in downstream.
  const size = parseSize(row.size);
  const description = cleanDescription(row.description);
  const box = normalizeBox(row.box);
  const barcode = cleanBarcode(row.barcode);
  return { name, labelText, brand, barcode, quantity, unit, size, description, confidence, box };
}

/** How many read rows one request may carry. A shelf is not a warehouse. */
export const MAX_READ_ROWS = 40;

/**
 * Rows the phone read off a shelf itself, cleaned into the shape a model row
 * leaves `normalizeItem` in.
 *
 * The counterpart to `cleanReceiptLines`, and the same argument behind it:
 * the OS's OCR reads printed text the vision models cannot, and a barcode
 * carried by a check-digit symbology is not a reading at all, it is a fact.
 * When the phone can do the reading there is nothing left here for a vision
 * model to do — naming is a catalogue lookup, which is what this endpoint
 * was already good at.
 *
 * A row may arrive with no label text. On a shelf that is ordinary rather
 * than exceptional: codes face the back and print faces the front, so a
 * package usually offers one or the other. The barcode carries such a row
 * alone — it is the first term of the key in `resolveAgainstCatalogue` — so
 * the label `normalizeItem` insists on for model output is satisfied with
 * the digits and then withdrawn.
 */
export function cleanReadRows(value) {
  if (!Array.isArray(value)) return [];
  const out = [];
  for (const entry of value.slice(0, MAX_READ_ROWS)) {
    if (!entry || typeof entry !== "object") continue;
    const barcode = cleanBarcode(entry.barcode);
    const codeOnly = Boolean(barcode) && !cleanLabelText(entry.labelText ?? entry.name);
    const item = normalizeItem(codeOnly ? { ...entry, labelText: barcode } : entry);
    if (!item) continue;
    if (codeOnly) {
      item.labelText = "";
      // Named the way the barcode scanner and the offline path already name
      // a code they cannot look up, so the routes agree in the same list —
      // a row must never reach the app called by its raw digits. A
      // catalogue match replaces this with the product's real name.
      item.name = `Code ${barcode.slice(-5)}`;
    }
    out.push(item);
  }
  return out;
}

/**
 * The words off a package, kept as words.
 *
 * Much gentler than `cleanName`: this text is a search key against real
 * product names, so casing, brand words and descriptors all carry signal
 * and none of them are stripped. Only the things a model adds that were
 * never on the label go — quote marks, markdown, its own hedging.
 */
function cleanLabelText(value) {
  if (typeof value !== "string") return "";
  let text = value.replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/["`*_#]/g, "");
  text = text.replace(/\s+/g, " ").trim();
  if (text.length < 2) return "";
  if (text.length > 120) {
    const cut = text.lastIndexOf(" ", 120);
    text = (cut > 40 ? text.slice(0, cut) : text.slice(0, 120)).trim();
  }
  // What a model writes when it could not read anything. Not a label.
  if (/^(unknown|unclear|not visible|no text|illegible|n\/a|none|various|assorted|food|product|item|grocery|groceries|product name descriptor)$/i.test(text)) {
    return "";
  }
  return text;
}

/** Barcode digits read off a package, or null. */
function cleanBarcode(value) {
  if (typeof value !== "string" && typeof value !== "number") return null;
  const digits = String(value).replace(/[^0-9]/g, "");
  return [8, 12, 13, 14].includes(digits.length) ? digits : null;
}

/**
 * A believable bounding box, or null: [left, top, right, bottom] as fractions
 * of the image, exactly as the shelf prompt asks for it.
 *
 * The box is decoration — the app draws a marker on the captured frame so the
 * user can see *where* each item was recognised — so anything doubtful is
 * dropped rather than repaired. The one repair worth doing is percent form:
 * a model that answers [12, 40, 35, 90] meant 0-100, and dividing is safer
 * than losing every box it produces. Pixel answers are unknowable without the
 * image dimensions and are refused.
 */
function normalizeBox(value) {
  if (!Array.isArray(value) || value.length !== 4) return null;
  let nums = value.map(Number);
  if (!nums.every(Number.isFinite)) return null;
  if (nums.some((n) => n > 1.5)) {
    if (nums.every((n) => n >= 0 && n <= 100)) nums = nums.map((n) => n / 100);
    else return null;
  }
  nums = nums.map((n) => Math.min(1, Math.max(0, n)));
  const [x0, y0, x1, y1] = nums;
  // A box thinner than 2% of the frame is jitter, not a product.
  if (x1 - x0 < 0.02 || y1 - y0 < 0.02) return null;
  return nums.map((n) => Math.round(n * 1000) / 1000);
}

/** One believable sentence, or null. Models pad, apologise, and ramble. */
function cleanDescription(value) {
  if (typeof value !== "string") return null;
  let text = value.replace(/\s+/g, " ").replace(/["`*_#]/g, "").trim();
  if (text.length < 8) return null;
  if (/^(unknown|not visible|n\/a|none|a food item|a product)\.?$/i.test(text)) return null;
  // The prompt's example sentence parroted back. The milk sentence is the
  // previous prompt's example, blocked for as long as cached answers echoing
  // it can arrive; a ketchup row "describing" itself as milk is stored wrong
  // forever, where a dropped description regrows on a later scan.
  if (/^(pasteurized whole cow'?s milk|one short factual sentence)\.?$/i.test(text)) return null;
  if (text.length > 160) {
    // Cut at the sentence end when one fits, otherwise hard-trim.
    const stop = text.lastIndexOf(". ", 160);
    text = stop > 40 ? text.slice(0, stop + 1) : text.slice(0, 157).trimEnd() + "…";
  }
  return text[0].toUpperCase() + text.slice(1);
}

/**
 * Model quantities are the least reliable field on the row — "12" for a carton
 * of eggs and "12" for twelve cartons look identical in the JSON. Anything
 * outside a believable shelf count is treated as noise and dropped back to one,
 * matching `PantryItem.believableQuantity` on the phone.
 */
function believableQuantity(value) {
  const n = Number(value);
  if (!Number.isFinite(n) || n <= 0) return 1;
  if (n > 99) return 1;
  return Math.round(n * 100) / 100;
}

/** Lowercased, de-branded, stripped of the noise models like to add. */
function cleanName(value) {
  if (typeof value !== "string") return "";
  let name = value.trim().toLowerCase();
  name = name.replace(/^(a|an|the|some)\s+/, "");
  name = name.replace(/\s*\([^)]*\)\s*/g, " ");
  name = name.replace(/["'`*_#]/g, "");
  name = name.replace(/\s+/g, " ").trim();
  // A rambling name is trimmed to its first sixty characters at a word break
  // rather than dropped — returning "" here deletes the whole item, and a
  // verbose model ("organic free range boneless skinless…") still saw food.
  if (name.length > 60) {
    const cut = name.lastIndexOf(" ", 60);
    name = (cut > 20 ? name.slice(0, cut) : name.slice(0, 60)).trim();
  }
  if (name.length < 2) return "";
  // Models fall back to these when they cannot read a label. They are not food.
  if (/^(unknown|unclear|not visible|n\/a|none|various|assorted|food|product|item|grocery|groceries)$/.test(name)) {
    return "";
  }
  return name;
}

/** Same product named twice in one photo collapses into one row. */
export function dedupe(items, { key: keyOf = (item) => item.name } = {}) {
  const byKey = new Map();
  for (const item of items) {
    const key = keyOf(item);
    const existing = byKey.get(key);
    if (!existing) {
      byKey.set(key, { ...item });
      continue;
    }
    // Cap, don't launder: both quantities already passed `believableQuantity`,
    // so a sum past 99 is two believable counts adding up, not model noise —
    // sending it back through the noise filter collapsed 60+60 to 1.
    existing.quantity = Math.min(99, Math.round((existing.quantity + item.quantity) * 100) / 100);
    existing.confidence = Math.max(existing.confidence, item.confidence);
    existing.brand = existing.brand || item.brand;
    // A duplicate that *did* get its label read fills the gaps in one that
    // did not — the second photo of the same jar is often the readable one.
    existing.size = existing.size || item.size;
    existing.description = existing.description || item.description;
    existing.box = existing.box || item.box;
    existing.barcode = existing.barcode || item.barcode;
  }
  return Array.from(byKey.values());
}

/**
 * Collapse rows that matched the same catalogue item.
 *
 * Runs after `resolveAgainstCatalogue`, and it catches what the pre-match
 * dedupe cannot: two cartons whose labels read differently — one turned
 * away, one lit badly — that are the same product. Rows that matched
 * nothing keep their own identity and are never merged with each other,
 * because without a catalogue id "green bottle" and "olive oil bottle"
 * being the same thing is exactly the guess this whole path removed.
 */
export function dedupeByItem(items) {
  return dedupe(items, { key: scanRowKey });
}

/**
 * What makes two scanned rows the same row.
 *
 * The catalogue's answer first, the label second — and the barcode third,
 * because a shelf row read by its code alone has no label to key on. Two of
 * those are two different products, and keying them both on the same empty
 * string collapses them into one and silently drops the other.
 */
function scanRowKey(item) {
  if (item.itemId) return `item:${item.itemId}`;
  if (item.labelText) return `raw:${item.labelText}`;
  return `code:${item.barcode || item.name}`;
}

// ---- product photos --------------------------------------------------------

const THEMEALDB_INGREDIENT = "https://www.themealdb.com/images/ingredients";
const OFF_SEARCH =
  "https://world.openfoodfacts.org/cgi/search.pl?search_simple=1&action=process&json=1&page_size=5&fields=product_name,image_front_url,brands";

/**
 * A product photo for a grocery name — the item on a white background, which
 * is what TheMealDB's ingredient library and Open Food Facts' front-of-pack
 * shots both are.
 *
 * Resolved once per name and then kept in D1. The lookup costs two upstream
 * requests, and a pantry of forty items would pay that on every launch of every
 * phone in the household otherwise.
 */
export async function resolveImage(env, rawName) {
  const name = cleanName(rawName);
  if (!name) return null;

  const cached = await env.DB.prepare("SELECT url FROM product_images WHERE name = ?")
    .bind(name)
    .first()
    .catch(() => null);
  // An empty string is a remembered miss, not a cache gap: without it every
  // name that has no photo anywhere is looked up again on every request.
  if (cached) return cached.url || null;

  const url =
    (await themealdbImage(name)) ||
    (await catalogueImage(env, name)) ||
    (await openFoodFactsImage(name));
  await env.DB.prepare(
    "INSERT OR REPLACE INTO product_images (name, url, resolved_at) VALUES (?, ?, ?)"
  )
    .bind(name, url || "", Date.now())
    .run()
    .catch(() => {});
  return url;
}

/** Title-cased path segment, matching TheMealDB's file naming. */
function themealdbPath(name) {
  return name
    .split(" ")
    .map((w) => (w ? w[0].toUpperCase() + w.slice(1) : w))
    .join(" ");
}

async function themealdbImage(name) {
  const url = `${THEMEALDB_INGREDIENT}/${encodeURIComponent(themealdbPath(name))}.png`;
  // HEAD rather than GET: the answer needed is whether the file exists, and the
  // bytes are megabytes the Worker would only throw away.
  const ok = await headOK(url);
  return ok ? url : null;
}

/**
 * A photo already in D1, from the catalogue the label matcher uses.
 *
 * `grocery_items` and `grocery_products` both carry an `image_url` filled by
 * `scripts/load_openfoodfacts.py`, and until now nothing read them: every
 * name that TheMealDB did not stock went out to Open Food Facts' search
 * endpoint over the network, to be told about a product already sitting in
 * the database one query away.
 *
 * Three stages, surest first. An exact hit on `grocery_items.name` is the
 * canonical vocabulary — "whole milk" is a row, not a guess — and the item's
 * own photo is the right illustration of it.
 *
 * Past that the text is a specific package rather than an item name, and the
 * order flips: "Horizon Organic Organic Whole Milk" should show the Horizon
 * carton, not a generic milk. So products are searched before items, and the
 * item FTS is the last resort before the network.
 */
async function catalogueImage(env, name) {
  if (!env || !env.DB) return null;
  try {
    const exact = await env.DB.prepare(
      "SELECT image_url FROM grocery_items WHERE name = ? AND image_url IS NOT NULL AND image_url <> ''"
    )
      .bind(name)
      .first();
    if (exact && exact.image_url) return exact.image_url;

    const match = ftsQuery(name, { mode: "or" });
    if (!match) return null;

    const product = await env.DB.prepare(
      `SELECT p.image_url
         FROM grocery_products_fts f JOIN grocery_products p ON p.gtin = f.gtin
        WHERE grocery_products_fts MATCH ? AND p.image_url IS NOT NULL AND p.image_url <> ''
        ORDER BY bm25(grocery_products_fts) ASC, p.popularity DESC LIMIT 1`
    )
      .bind(match)
      .first();
    if (product && product.image_url) return product.image_url;

    const item = await env.DB.prepare(
      `SELECT i.image_url
         FROM grocery_items_fts f JOIN grocery_items i ON i.id = f.item_id
        WHERE grocery_items_fts MATCH ? AND i.image_url IS NOT NULL AND i.image_url <> ''
        ORDER BY bm25(grocery_items_fts) ASC LIMIT 1`
    )
      .bind(match)
      .first();
    if (item && item.image_url) return item.image_url;
  } catch (error) {
    // A deployment without the catalogue tables still resolves photos the
    // way it did before this stage existed.
    console.warn("catalogue image lookup unavailable:", error.message);
  }
  return null;
}

async function openFoodFactsImage(name) {
  const search = `${OFF_SEARCH}&search_terms=${encodeURIComponent(name)}`;
  const data = await jsonGET(search);
  const products = (data && data.products) || [];
  for (const product of products) {
    const image = product.image_front_url;
    if (typeof image === "string" && image.startsWith("https://")) return image;
  }
  return null;
}

async function headOK(url, timeoutMs = 6000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const r = await fetch(url, { method: "HEAD", signal: ctrl.signal });
    return r.ok;
  } catch (_) {
    return false;
  } finally {
    clearTimeout(timer);
  }
}

async function jsonGET(url, timeoutMs = 8000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const r = await fetch(url, {
      signal: ctrl.signal,
      headers: { "User-Agent": "Cookery/1.0 (cookery-recipes.workers.dev)" },
    });
    if (!r.ok) return null;
    return await r.json();
  } catch (_) {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

// ---- handlers --------------------------------------------------------------

/**
 * Turn read label text into catalogue items.
 *
 * This is the step that replaced "ask the model what it is". Every row's
 * brand, label text, size and any barcode digits are joined into one search
 * key and matched against `grocery_products` / `grocery_items`, cheapest
 * stage first (see src/grocery.js).
 *
 * A match rewrites the row's `name` to the catalogue's canonical name and
 * attaches the item id, its aisle and its category — so two people scanning
 * the same jar get the same pantry row, and the pantry can join to recipes
 * on an integer instead of on a string somebody's phone invented.
 *
 * A miss leaves the tidied label text as the name and marks the row
 * `matched: false`. It also caps confidence below the review screen's
 * pre-tick bar: an unmatched row is exactly the one a person should look at
 * before it enters their pantry.
 *
 * A thrown lookup — a spent subrequest budget, a flaky D1 call — counts as
 * a miss for that row alone: the row is capped and left unticked rather
 * than passed through looking verified, and the rows around it keep the
 * answers they already earned. A scan that names things loosely is worth
 * far more than a scan that 500s.
 */
const UNMATCHED_CONFIDENCE_CAP = 0.55;

let cataloguePopulated = null;

/**
 * Whether there is a catalogue to match against at all.
 *
 * A deployment that has not run the grocery seed yet has zero items, and
 * matching every row against nothing would cap every scan below the review
 * screen's pre-tick bar — turning "no catalogue" into "we are unsure about
 * all of your groceries". A miss only means something when there was
 * something to miss.
 *
 * Remembered per isolate after the first affirmative: a catalogue does not
 * become empty again, and the negative is re-checked so the first scan
 * after a seed picks it up.
 */
export function invalidateCatalogueCache() {
  cataloguePopulated = null;
}

async function haveCatalogue(env) {
  if (cataloguePopulated) return true;
  try {
    const row = await env.DB.prepare(`SELECT 1 FROM grocery_items LIMIT 1`).first();
    cataloguePopulated = Boolean(row);
    return cataloguePopulated;
  } catch {
    return false;
  }
}

export async function resolveAgainstCatalogue(env, items) {
  if (!items.length || !env.DB) return items;
  if (!(await haveCatalogue(env))) return items;
  const matches = [];
  for (const item of items) {
    // Brand first: it is the most selective word on a package, and the
    // lexical scorer weights coverage of the *query*, so leading with it
    // costs nothing when it is absent.
    const key = [item.barcode, item.brand, item.labelText, item.size?.text]
      .filter(Boolean)
      .join(" ");
    try {
      matches.push(await matchLabel(env, key, { sizeHint: item.size || null }));
    } catch (error) {
      // One row's failure is one row's answer. Caught per row rather than
      // around the loop, because a single throw — the subrequest budget
      // running out mid-scan — used to abandon every row's match state,
      // and rows with `matched` undefined sail past the app's tick rule.
      console.warn("catalogue match failed:", error.message);
      matches.push(null);
    }
  }
  let hydrated = new Map();
  try {
    hydrated = await hydrateItems(env, matches.map((m) => m?.itemId));
  } catch (error) {
    console.warn("catalogue hydrate failed:", error.message);
  }
  items.forEach((item, index) => {
    const match = matches[index];
    const catalogueItem = match?.itemId ? hydrated.get(match.itemId) : null;
    if (!catalogueItem) {
      item.matched = false;
      item.confidence = Math.min(item.confidence, UNMATCHED_CONFIDENCE_CAP);
      return;
    }
    item.matched = true;
    item.name = catalogueItem.name;
    item.itemId = catalogueItem.id;
    item.itemSlug = catalogueItem.slug;
    item.aisle = catalogueItem.aisle;
    item.category = catalogueItem.category?.title || null;
    item.matchMethod = match.method;
    item.matchConfidence = Number(match.confidence.toFixed(3));
    if (!item.imageUrl && catalogueItem.imageUrl) item.imageUrl = catalogueItem.imageUrl;
    // Reading confidence and matching confidence are different questions.
    // The row's confidence is the weaker of the two, because a crisp read
    // of a label that matched nothing well is still a guess.
    item.confidence = Math.min(item.confidence, match.confidence);
  });
  return items;
}

/** Model-backed scans one account may run in a UTC day. */
export const MAX_SCANS_PER_DAY = 40;
/** The same, across every account: signing up is free, so one cap is not enough. */
export const MAX_SCANS_PER_DAY_TOTAL = 300;
/** The `scan_daily.user_id` that holds the total. Real ids are never "*". */
const EVERYONE = "*";

/**
 * Counts one scan against today's limits. Returns a 429 to send, or null.
 *
 * Each count is a single upsert, so two scans arriving together cannot both
 * take the last place. The account is checked first: somebody already over
 * their own limit must not use up everyone else's.
 */
async function claimScan(env, userId) {
  const day = new Date().toISOString().slice(0, 10);
  const claim = async (id) => {
    const row = await env.DB.prepare(
      `INSERT INTO scan_daily (user_id, day, count) VALUES (?, ?, 1)
       ON CONFLICT(user_id, day) DO UPDATE SET count = count + 1
       RETURNING count`,
    ).bind(id, day).first();
    return row.count;
  };
  const refusal = (message) => ({ status: 429, body: { error: "scan_limit", message } });
  if ((await claim(userId)) > MAX_SCANS_PER_DAY) {
    return refusal("That's all the scans for today. You can still add items by hand.");
  }
  if ((await claim(EVERYONE)) > MAX_SCANS_PER_DAY_TOTAL) {
    return refusal("The scanner is at its limit for today. You can still add items by hand.");
  }
  return null;
}

/**
 * A scan.
 *
 * `viewer` resolves the signed-in user, and is supplied by the router. It is
 * a parameter rather than a direct `currentUser` call because the paths that
 * spend model neurons are the ones that need an account, and the tests below
 * exercise the parsing — model envelopes, receipt lines, truncation salvage —
 * against an `env` that has no `DB` to look a session up in. The router
 * always passes it; see `index.js`.
 */
export async function handleScan(request, env, { viewer = null } = {}) {
  if (request.method !== "POST") {
    return { status: 405, body: { error: "method_not_allowed" } };
  }

  const url = new URL(request.url);
  const { bytes, body } = await imageBytes(request);
  const mode = (url.searchParams.get("mode") || body.mode || "shelf").toLowerCase();
  // The app's receipt scan sends OCR text, not pixels — see the header note.
  // Lines win over an image when both arrive; nobody sends both on purpose.
  const lines = mode === "receipt" ? cleanReceiptLines(body.lines) : [];
  // The shelf scan sends what the phone read off the packages: label wording,
  // any barcode, and a box for each. Same argument as the receipt path, and
  // the same precedence over an image that happens to arrive too.
  const read = mode === "receipt" ? [] : cleanReadRows(body.read);
  // Only the paths that call a model need the binding. A shelf the phone read
  // itself is answered out of the catalogue, so it works on a deployment with
  // no AI at all — and, more to the point, on one whose daily neurons are
  // spent.
  if (!env.AI && !read.length) {
    return { status: 503, body: { error: "vision_unavailable", message: "No AI binding on this deployment." } };
  }
  // Everything except a phone-read shelf goes on to call a model, and a model
  // call spends the deployment's daily neurons. The Worker URL ships in the
  // app binary — the same reason /seed is gated — so an ungated model call is
  // anybody's to spend, and when they are gone every real scan answers
  // `vision_unavailable`. The `read` path costs nothing and stays open.
  const user = viewer && !read.length ? await viewer() : null;
  if (viewer && !read.length && !user) {
    return {
      status: 401,
      body: { error: "sign_in_required", message: "Sign in to Cookery to scan." },
    };
  }
  if (!lines.length && !read.length) {
    if (!bytes || bytes.length === 0) {
      return { status: 400, body: { error: "no_image", message: "POST a JPEG body, {\"image\":\"<base64>\"}, {\"read\":[…]} for a shelf the phone read, or {\"lines\":[…]} for a receipt." } };
    }
    if (bytes.length > MAX_IMAGE_BYTES) {
      return { status: 413, body: { error: "image_too_large", bytes: bytes.length, limit: MAX_IMAGE_BYTES } };
    }
  }

  // Counted last, so a scan refused above never uses up somebody's allowance.
  if (user) {
    const refused = await claimScan(env, user.id);
    if (refused) return refused;
  }

  const store = url.searchParams.get("store") || body.store || "";
  // Where the request came from, per Cloudflare — the "anywhere in the world"
  // signal. A store setting beats it (a chain implies its own shelf units),
  // but a blank settings field in Mumbai must not propose gallons.
  const country = (request.cf && request.cf.country) || "";
  const chain = resolveStoreChain(store);
  const hint = storePromptHint(store, chain, country);
  const withPhotos = (url.searchParams.get("photos") || "1") !== "0";

  // ?prefer=llama reorders the chain for this request. A benchmarking and
  // debugging knob — every model in the list is one the account may use, so
  // choosing among them needs no token — and the affordance a future "deep
  // scan" gesture in the app would want anyway.
  const prefer = (url.searchParams.get("prefer") || "").toLowerCase();
  const models = prefer
    ? [...VISION_MODELS].sort(
        (a, b) => Number(b.id.includes(prefer)) - Number(a.id.includes(prefer)))
    : VISION_MODELS;

  const started = Date.now();
  const attempts = [];

  // The enrichment and envelope both model paths share once a model has
  // answered with items. A receipt header naming the store is better sizing
  // context than a blank setting: "COSTCO WHSE #1021" on the paper tells us
  // the shelf was bulk. The header text goes back as the chain's clean name
  // when it matches one, so the app can offer "Set Costco as your store"
  // rather than the till's shouting.
  const finishScan = async (scanned, parsedItems, modelId, { ground = true } = {}) => {
    let items = parsedItems;
    const rawReceiptStore = mode === "receipt" ? scanned.store : null;
    const receiptChain = resolveStoreChain(rawReceiptStore);
    const receiptStore = receiptChain ? receiptChain.label : rawReceiptStore;
    const effectiveChain = chain || receiptChain;
    // Grounding and product photos are independent lookups touching disjoint
    // fields, so they share the wait — and the wait has a ceiling. Whatever
    // has not resolved when the budget runs out is simply absent: a marker or
    // a thumbnail fewer, never a slow scan. A receipt is a list, not a scene
    // — nothing to place markers on there.
    // Naming happens before enrichment, not beside it: the product photo
    // lookup and the size options both key off the *catalogue* name, and
    // running them against raw label text looks up "Chunky Garden Vegetable"
    // as if it were a grocery.
    const named = dedupeByItem(await resolveAgainstCatalogue(env, items));
    items = named;
    const enrich = [];
    if (mode !== "receipt" && ground) enrich.push(groundItems(env, bytes, items));
    if (withPhotos) enrich.push(attachImages(env, items));
    if (enrich.length) await withBudget(Promise.all(enrich), 2800);
    attachSizeOptions(items, effectiveChain, country);
    return {
      status: 200,
      body: {
        items,
        mode,
        store: receiptStore || undefined,
        region: country || undefined,
        model: modelId,
        ms: Date.now() - started,
        attempts: attempts.length ? attempts : undefined,
      },
    };
  };

  // The phone read this shelf itself. No model call, no neurons, and no photo
  // on the wire at all. Boxes arrived with the rows, so there is nothing for
  // the detection head to add either.
  if (read.length) {
    return finishScan({ items: read }, read, "on-device", { ground: false });
  }

  if (lines.length) {
    const prompt = receiptLinesPrompt(lines) + (hint ? `\n${hint}` : "");
    for (const model of TEXT_MODELS) {
      let text = "";
      try {
        text = await runText(env, model, prompt);
      } catch (err) {
        attempts.push({ model, error: String((err && err.message) || err).slice(0, 200) });
        continue;
      }
      const scanned = parseScan(text);
      const items = dedupe(scanned.items);
      if (items.length === 0) {
        attempts.push({ model, error: "no_items", raw: JSON.stringify(text).slice(0, 300) });
        continue;
      }
      return finishScan(scanned, items, model);
    }
    return { status: 200, body: { items: [], mode, model: null, ms: Date.now() - started, attempts } };
  }

  for (const model of models) {
    let prompt =
      mode === "receipt"
        ? RECEIPT_PROMPT
        : model.shape === "moondream"
          ? SHELF_PROMPT_LEAN
          : SHELF_PROMPT_RICH;
    if (hint) prompt += `\n${hint}`;
    let text = "";
    try {
      // Every Moondream scan gets the thinking pass now, not just receipts.
      // It was receipt-only for latency; the standing instruction is best
      // accuracy, and enumeration drops are the shelf path's dominant error.
      // (A dual-draw union was tried for those drops instead — no measured
      // gain: the drops are correlated across draws, not independent noise.)
      text = await runVision(env, model, prompt, bytes, { reasoning: model.shape === "moondream" });
    } catch (err) {
      attempts.push({ model: model.id, error: String((err && err.message) || err).slice(0, 200) });
      continue;
    }
    const scanned = parseScan(text);
    const items = dedupe(scanned.items);
    if (items.length === 0) {
      attempts.push({ model: model.id, error: "no_items", raw: JSON.stringify(text).slice(0, 300) });
      continue;
    }
    return finishScan(scanned, items, model.id);
  }

  // Every model refused or returned nothing usable. 200 with an empty list
  // rather than an error: the app's job here is to say "nothing recognised,
  // try again" and let the user type, and an error status routes it into the
  // offline branch instead, which is the wrong sentence.
  return { status: 200, body: { items: [], mode, model: null, ms: Date.now() - started, attempts } };
}

/**
 * Grounds every shelf item with Moondream's detection head — and reads the
 * result as evidence, not just coordinates.
 *
 * The query prompt asks for a box in the JSON, but Moondream — the model that
 * answers nearly every scan — emits the fields it feels like and never that
 * one, and Llama's JSON boxes are sloppy halves of the frame. The trained
 * grounding head is better than both: given `target:"ketchup"` it returns
 * normalized rectangles for every ketchup it can find. So detection runs for
 * every item regardless of which model answered, and its box wins over
 * whatever the JSON carried.
 *
 * The outcome then cuts both ways. Found: the box lands on the wire and the
 * row is lifted to the review screen's 0.6 pre-tick bar — the model finding
 * the product where it said it was is cross-validation the plain answer never
 * had. Definitively *not* found: confidence is capped below the bar, so a
 * name detection cannot corroborate arrives unticked and its marker dashed.
 * Errors and timeouts change nothing — absence of evidence, in both
 * directions.
 */
const GROUNDING_CAP = 10;

/** One detect outcome applied to one item. Pure, and therefore tested. */
export function applyDetectOutcome(item, objects) {
  if (!Array.isArray(objects)) return item; // error/timeout: no evidence
  let best = null;
  let bestArea = 0;
  for (const o of objects) {
    const box = normalizeBox([o.x_min, o.y_min, o.x_max, o.y_max]);
    if (!box) continue;
    const area = (box[2] - box[0]) * (box[3] - box[1]);
    if (area > bestArea) {
      best = box;
      bestArea = area;
    }
  }
  if (best) {
    item.box = best;
    item.confidence = Math.max(item.confidence, 0.6);
  } else {
    item.confidence = Math.min(item.confidence, 0.55);
  }
  return item;
}

async function groundItems(env, bytes, items) {
  const detector = VISION_MODELS[0];
  const targets = items.slice(0, GROUNDING_CAP);
  if (targets.length === 0) return items;
  const image = dataURI(bytes);
  await Promise.all(
    targets.map(async (item) => {
      try {
        // `target` names the thing to find. Not `object`, whatever the docs
        // imply — that parameter is silently ignored and the model boxes the
        // most salient thing in frame instead, which was only visible because
        // the probe's input-token count refused to change with the word.
        const res = await env.AI.run(detector.id, {
          task: "detect", image, target: item.name, stream: false,
        });
        const found =
          (res && res.result && res.result.objects) || (res && res.objects) || null;
        applyDetectOutcome(item, Array.isArray(found) ? found : []);
      } catch (_) {
        /* decoration only — never fail a scan over a box */
      }
    })
  );
  return items;
}

/** Resolves when the work does, or when the budget runs out — whichever is
 * first. Enrichment (boxes, photos) is worth waiting a moment for, never
 * worth holding a scan hostage for. */
function withBudget(promise, ms) {
  return Promise.race([promise, new Promise((resolve) => setTimeout(resolve, ms))]);
}

/**
 * Marks every item whose label could not be read with the sizes it is likely
 * to be, so the app can ask the user to confirm one instead of storing a
 * blank. Loose produce gets no options and no question — a banana has no
 * net-weight label and asking for one reads as a bug.
 */
export function attachSizeOptions(items, chain, country) {
  for (const item of items) {
    if (item.size) continue;
    const options = sizeOptionsFor(item.name, item.unit, chain, country);
    if (options.length === 0) continue;
    item.sizeOptions = options;
    item.needsSizeConfirmation = true;
  }
  return items;
}

/**
 * Fills in `imageUrl` for a scanned batch, in parallel.
 *
 * Capped, because each unresolved name costs up to two upstream requests and a
 * Worker invocation has a subrequest budget — a twenty-item shelf could spend
 * it all on pictures and leave none for the retry of a failed model. The phone
 * resolves the rest on its own schedule (`ProductImageStore`), so the cap costs
 * a moment, not a photo.
 */
const PHOTOS_PER_SCAN = 12;

async function attachImages(env, items) {
  await Promise.all(
    items.slice(0, PHOTOS_PER_SCAN).map(async (item) => {
      // A photo the catalogue match already attached is the right answer;
      // the cache behind `resolveImage` remembers misses forever, so
      // overwriting here let a miss cached years ago null a real picture.
      if (item.imageUrl) return;
      item.imageUrl = (await resolveImage(env, item.name).catch(() => null)) || null;
    })
  );
}

export async function handleImage(request, env) {
  const url = new URL(request.url);
  const names = url.searchParams.get("names");
  if (names) {
    const list = names.split(",").map((s) => s.trim()).filter(Boolean).slice(0, 40);
    const images = {};
    await Promise.all(
      list.map(async (name) => {
        const resolved = await resolveImage(env, name).catch(() => null);
        if (resolved) images[name] = resolved;
      })
    );
    return { status: 200, body: { images } };
  }
  const name = url.searchParams.get("name");
  if (!name) return { status: 400, body: { error: "no_name" } };
  const resolved = await resolveImage(env, name).catch(() => null);
  return { status: 200, body: { name: cleanName(name), url: resolved } };
}

/**
 * Which vision models this deployment can actually reach, checked with a 1×1
 * pixel rather than trusted from the catalogue. A model can be listed and still
 * be unavailable to an account, and finding that out from a failed shelf scan
 * in a kitchen is the worst possible time.
 */
/**
 * The raw object each model returns for one image, stringified.
 *
 * Kept because two of the three models answered with a shape this file did not
 * expect — an empty string and a bare `[object Object]` — and the only way to
 * find that out from a deployed Worker is to look at what came back rather
 * than at what the docs say comes back.
 */
export async function handleScanProbe(request, env) {
  // ?textmodel=@cf/…&q=… probes a text model's raw envelope the same way the
  // vision probes below learned theirs — the receipt-lines path depends on
  // `payload` recognising whatever shape the model actually answers with.
  const probeUrl = new URL(request.url);
  const textModel = probeUrl.searchParams.get("textmodel");
  if (textModel) {
    const question = probeUrl.searchParams.get("q") || "Reply with the single word ok.";
    try {
      const raw = await env.AI.run(textModel, {
        messages: [{ role: "user", content: question }],
        temperature: 0,
        max_tokens: 256,
      });
      return { status: 200, body: { model: textModel, raw: JSON.stringify(raw).slice(0, 3000) } };
    } catch (err) {
      return { status: 200, body: { model: textModel, error: String((err && err.message) || err).slice(0, 400) } };
    }
  }
  const { bytes } = await imageBytes(request);
  if (!bytes) return { status: 400, body: { error: "no_image" } };
  // ?task=detect&object=ketchup probes the grounding head by itself: the raw
  // envelope for one named object, straight off the model. How the `object`
  // parameter actually behaves was only ever learned this way.
  const url = new URL(request.url);
  const task = url.searchParams.get("task");
  if (task) {
    const model = VISION_MODELS[0];
    let extra = {};
    try {
      extra = JSON.parse(url.searchParams.get("extra") || "{}");
    } catch (_) {}
    const input = {
      task,
      image: dataURI(bytes),
      stream: false,
      ...(url.searchParams.get("object") ? { object: url.searchParams.get("object") } : {}),
      ...(url.searchParams.get("question") ? { question: url.searchParams.get("question") } : {}),
      ...extra,
    };
    try {
      const raw = await env.AI.run(model.id, input);
      return { status: 200, body: { model: model.id, task, raw: JSON.stringify(raw).slice(0, 3000) } };
    } catch (err) {
      return { status: 200, body: { model: model.id, task, error: String((err && err.message) || err).slice(0, 400) } };
    }
  }
  const out = [];
  for (const model of VISION_MODELS) {
    const input =
      model.shape === "moondream"
        ? { task: "query", question: SHELF_PROMPT_LEAN, image: dataURI(bytes), reasoning: false, stream: false, max_tokens: 512 }
        : { prompt: SHELF_PROMPT_RICH, image: Array.from(bytes), max_tokens: 512 };
    try {
      const raw = await env.AI.run(model.id, input);
      out.push({ model: model.id, type: typeof raw, keys: raw && typeof raw === "object" ? Object.keys(raw) : null, raw: JSON.stringify(raw).slice(0, 1500) });
    } catch (err) {
      out.push({ model: model.id, error: String((err && err.message) || err).slice(0, 300) });
    }
  }
  return { status: 200, body: { probes: out } };
}

export async function handleScanHealth(env) {
  if (!env.AI) return { status: 200, body: { ai: false, models: [] } };
  const pixel = base64Bytes(
    "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAP//////////////////////////////////////" +
      "////////////////////////////////////////////////////wgALCAABAAEBAREA/8QA" +
      "FBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA//9k="
  );
  const models = [];
  for (const model of VISION_MODELS) {
    const started = Date.now();
    try {
      const text = await runVision(env, model, "Reply with the single word ok.", pixel);
      models.push({
        model: model.id, ok: true, ms: Date.now() - started,
        sample: JSON.stringify(text).slice(0, 80),
      });
    } catch (err) {
      models.push({
        model: model.id,
        ok: false,
        ms: Date.now() - started,
        error: String((err && err.message) || err).slice(0, 200),
      });
    }
  }
  return { status: 200, body: { ai: true, models } };
}
