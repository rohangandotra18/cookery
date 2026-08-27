/**
 * Share a recipe into the database from a link.
 *
 * Somebody sees a recipe on Instagram, TikTok, YouTube or a food blog and
 * shares it to Cookery. This turns that URL into a real row in `recipes`,
 * with ingredients, a method, and the same category facets as every other
 * recipe — so it browses, filters, sorts and gets rated alongside the
 * corpus rather than sitting in a separate "my links" pile.
 *
 * Extraction runs best-source-first and stops at the first one that
 * yields a usable recipe:
 *
 *   1. JSON-LD schema.org/Recipe. Most food blogs publish it, and it is
 *      already the exact data we want — an ingredient list, steps, a
 *      time, a yield. No model involved and nothing to get wrong.
 *   2. Microdata. The same schema.org vocabulary spelled as `itemprop`
 *      attributes. Older blogs, and plenty of them, publish only this.
 *   3. The recipe-plugin markup that dominates WordPress food blogs —
 *      WP Recipe Maker, Tasty Recipes, Mediavine Create. Class-name
 *      scrapes, so they are kept narrow and allowed to fail.
 *   4. The post's caption. On Instagram and TikTok the caption IS the
 *      recipe, so it is worth fetching properly rather than hoping an
 *      og: tag survived.
 *   5. Open Graph, then the page's visible text, trimmed.
 *
 * Whatever 4-5 produce is prose, so a text model turns it into the same
 * structure step 1 hands over for free. What comes back from a model is
 * checked before it is stored: an ingredient the source text never
 * mentions is dropped, a quantity that ended up in the food's name is put
 * back where it belongs, and the result carries a confidence and a
 * quality so the app can say how much to trust it.
 *
 * Nothing here reaches 100% on arbitrary pages, and the response says so:
 * a recipe read from JSON-LD is exact, one reconstructed from a caption is
 * a best effort and the person is told to check it.
 *
 * Endpoints:
 *   POST /v2/recipes/import  { url, visibility, householdId }
 *   GET  /v2/recipes/imports my import history
 */

import { requireVerifiedUser } from "./auth.js";
import { applyClassification, classify, estimateMinutes, reindex } from "./recipes.js";
import { bad, HttpError, newId, normalizeText, now, readJSON } from "./util.js";

const TEXT_MODELS = [
  "@cf/meta/llama-3.3-70b-instruct-fp8-fast",
  "@cf/meta/llama-3.1-8b-instruct-fp8",
];

const FETCH_TIMEOUT_MS = 12000;
const MAX_HTML_BYTES = 1_500_000;

/**
 * A browser User-Agent.
 *
 * Not a disguise — the request is one a person asked for, from a link they
 * already have. It is that several of these sites serve a JavaScript stub
 * with no Open Graph tags to anything that does not look like a browser,
 * and the stub contains no recipe at all.
 */
const UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
  "(KHTML, like Gecko) Chrome/125.0 Safari/537.36 Cookery/1.0 (+https://cookery.app)";

export function platformOf(url) {
  const host = url.hostname.replace(/^www\./, "").toLowerCase();
  if (/(^|\.)instagram\.com$/.test(host)) return "instagram";
  if (/(^|\.)tiktok\.com$/.test(host)) return "tiktok";
  if (/(^|\.)(youtube\.com|youtu\.be)$/.test(host)) return "youtube";
  if (/(^|\.)pinterest\.[a-z.]+$/.test(host)) return "pinterest";
  if (/(^|\.)facebook\.com$/.test(host)) return "facebook";
  if (/(^|\.)reddit\.com$/.test(host)) return "reddit";
  if (/(^|\.)threads\.net$/.test(host)) return "threads";
  return "web";
}

/**
 * Canonicalise a URL for deduplication.
 *
 * Strips the tracking parameters every share button adds — `igshid`,
 * `utm_*`, TikTok's `_t`/`_r` — so the same reel shared by two people, or
 * by one person twice from different apps, is recognised as one link and
 * imported once.
 */
export function urlKey(url) {
  const clone = new URL(url.toString());
  clone.hash = "";
  clone.hostname = clone.hostname.replace(/^www\./, "").toLowerCase();
  clone.protocol = "https:";
  const drop = [];
  for (const key of clone.searchParams.keys()) {
    if (/^(utm_|fbclid|gclid|igshid|igsh|_t$|_r$|si$|feature$|share_|ref$|source$|is_from_|web_id$|sender_|mibextid$)/i.test(key)) {
      drop.push(key);
    }
  }
  for (const key of drop) clone.searchParams.delete(key);
  clone.pathname = clone.pathname.replace(/\/+$/, "") || "/";
  return clone.toString();
}

/**
 * Only http(s), and never a private address.
 *
 * This endpoint fetches a URL a user supplies, which is the exact shape of
 * a server-side request forgery. A Worker has no route to a private
 * network, so the risk is lower than it would be on a normal host, but the
 * check is cheap and the alternative is trusting that to stay true.
 */
/**
 * A hostname as a 32-bit IPv4 address, or null when it is not one.
 *
 * Matching the text of an address is not enough, because one address has
 * many spellings: 127.0.0.1 is also 2130706433, 0177.0.0.1, 0x7f000001 and
 * 127.1, and a check written against dotted-quad passes every one of the
 * others straight through. `URL` keeps whatever form was typed, so the
 * forms are collapsed to a number here and the ranges are tested on that.
 */
function ipv4Number(host) {
  const parts = host.split(".");
  if (parts.length < 1 || parts.length > 4) return null;
  const values = [];
  for (const part of parts) {
    if (!part) return null;
    let value;
    if (/^0[xX][0-9a-fA-F]+$/.test(part)) value = parseInt(part.slice(2), 16);
    else if (/^0[0-7]+$/.test(part)) value = parseInt(part.slice(1), 8);
    else if (/^\d+$/.test(part)) value = parseInt(part, 10);
    else return null;
    if (!Number.isFinite(value) || value < 0) return null;
    values.push(value);
  }
  // inet_aton's short forms, which every resolver still honours: the last
  // part fills all the bytes the leading parts did not. "127.1" is
  // 127.0.0.1, and a bare "2130706433" is the same address again.
  const last = values.pop();
  if (values.some((v) => v > 255)) return null;
  const tailBytes = 4 - values.length;
  if (last >= 2 ** (8 * tailBytes)) return null;
  let result = last;
  for (let i = 0; i < values.length; i++) {
    result += values[i] * 2 ** (8 * (3 - i));
  }
  return result >>> 0;
}

function isPrivateIPv4Number(n) {
  const a = (n >>> 24) & 255;
  const b = (n >>> 16) & 255;
  return (
    a === 0 || // 0.0.0.0/8, "this network"
    a === 10 || // 10/8
    a === 127 || // loopback
    (a === 169 && b === 254) || // link-local, the metadata address lives here
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) ||
    (a === 100 && b >= 64 && b <= 127) || // carrier-grade NAT
    a >= 224 // multicast and reserved
  );
}

function isPrivateIPv4(host) {
  const n = ipv4Number(host);
  return n === null ? false : isPrivateIPv4Number(n);
}

/**
 * The eight 16-bit groups of an IPv6 literal, or null when the host is not
 * one. `URL` hands back the compressed lowercase form, so `::ffff:127.0.0.1`
 * arrives already rewritten as `::ffff:7f00:1`; a literal read straight out
 * of a redirect's Location header need not be, so the dotted tail is
 * accepted too.
 */
function ipv6Parts(host) {
  if (!host.includes(":")) return null;
  let text = host;
  const cut = text.lastIndexOf(":") + 1;
  const tail = text.slice(cut);
  if (tail.includes(".")) {
    // A trailing dotted quad is the low 32 bits written the IPv4 way. Only a
    // real four-part quad is legal there, so inet_aton's short forms are not
    // accepted at this position.
    if (tail.split(".").length !== 4) return null;
    const n = ipv4Number(tail);
    if (n === null) return null;
    text = text.slice(0, cut) +
      ((n >>> 16) & 0xffff).toString(16) + ":" + (n & 0xffff).toString(16);
  }
  const halves = text.split("::");
  if (halves.length > 2) return null;
  const head = halves[0] ? halves[0].split(":") : [];
  const rest = halves.length === 2 ? (halves[1] ? halves[1].split(":") : []) : null;
  let groups;
  if (rest === null) {
    groups = head;
  } else {
    const gap = 8 - head.length - rest.length;
    if (gap < 0) return null;
    groups = [...head, ...new Array(gap).fill("0"), ...rest];
  }
  if (groups.length !== 8) return null;
  const out = [];
  for (const g of groups) {
    if (!/^[0-9a-f]{1,4}$/.test(g)) return null;
    out.push(parseInt(g, 16));
  }
  return out;
}

/**
 * The IPv6 half of the same question, and the reason it is a parse rather
 * than a set of prefix strings: an IPv4-mapped address carries a real IPv4
 * address in its last 32 bits, and `URL` writes those 32 bits as hex.
 * `::ffff:169.254.169.254` becomes `::ffff:a9fe:a9fe` and reaches the
 * metadata service exactly as the bare address does, so the low groups have
 * to be read as a number and put through the IPv4 ranges.
 */
function isPrivateIPv6(host) {
  const parts = ipv6Parts(host);
  if (parts === null) return false;
  const [a, , , , , f, g, h] = parts;
  const topZero = parts.slice(0, 5).every((x) => x === 0);
  // ::ffff:0:0/96 is IPv4-mapped and ::/96 IPv4-compatible. `::` and `::1`
  // land here too and are caught by the 0.0.0.0/8 range.
  if (topZero && (f === 0xffff || f === 0)) {
    return isPrivateIPv4Number(((g << 16) | h) >>> 0);
  }
  if ((a & 0xfe00) === 0xfc00) return true; // fc00::/7, unique local
  if ((a & 0xffc0) === 0xfe80) return true; // fe80::/10, link-local
  return false;
}

function safeURL(raw) {
  let url;
  try {
    url = new URL(String(raw || "").trim());
  } catch {
    throw bad("that is not a link");
  }
  if (!/^https?:$/.test(url.protocol)) throw bad("only http and https links can be imported");
  const host = url.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  const privateHost =
    host === "localhost" ||
    host.endsWith(".localhost") ||
    host.endsWith(".internal") ||
    host.endsWith(".local") ||
    isPrivateIPv4(host) ||
    isPrivateIPv6(host);
  if (privateHost) throw bad("that link cannot be imported");
  return url;
}

/** How many hops a shortened link is allowed. Recipe links are usually one. */
const MAX_REDIRECTS = 5;

async function getText(url, { accept = "text/html,application/xhtml+xml" } = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
  try {
    // `redirect: "manual"`, and `safeURL` again on every hop. Following
    // redirects automatically made the check above decorative: a public
    // host that answers 302 with `Location: http://169.254.169.254/…` put
    // the Worker on the far side of the guard, and the body came back to
    // the caller. Recipe links do redirect for real — shorteners, http to
    // https, /amp — so the hops are followed, one re-checked step at a time.
    let target = url;
    for (let hop = 0; ; hop++) {
      const response = await fetch(target, {
        headers: { "User-Agent": UA, Accept: accept, "Accept-Language": "en" },
        signal: controller.signal,
        redirect: "manual",
      });
      if (response.status >= 300 && response.status < 400) {
        const location = response.headers.get("Location");
        if (!location || hop >= MAX_REDIRECTS) return null;
        // Resolved against the hop it came from, so a relative Location
        // works, and re-validated — a redirect is a fresh URL from an
        // untrusted party, which is exactly what `safeURL` guards.
        try {
          target = safeURL(new URL(location, target).toString());
        } catch {
          return null;
        }
        continue;
      }
      if (!response.ok) return null;
      const body = await response.text();
      return body.length > MAX_HTML_BYTES ? body.slice(0, MAX_HTML_BYTES) : body;
    }
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

// ---------------------------------------------------------------------
// Text
// ---------------------------------------------------------------------

/**
 * Pictographs, skin tones, the zero-width joiner that welds them together,
 * and the variation selector that turns a plain character into one.
 *
 * A caption is a third emoji by weight. They carry nothing a recipe needs
 * and they cost prompt budget and confuse the tokenizer, so they go before
 * the model ever sees the text — and again on the way out, because a model
 * that read them will happily put one back in the dish name.
 */
const EMOJI = /[\p{Extended_Pictographic}\u{1F3FB}-\u{1F3FF}\u{FE0F}\u{200D}\u{20E3}]/gu;

function decodeEntities(value) {
  return String(value || "")
    .replace(/&quot;/g, '"')
    .replace(/&#0?39;|&apos;|&#x27;/gi, "'")
    .replace(/&nbsp;/g, " ")
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&#(\d+);/g, (_, code) => String.fromCharCode(Number(code)));
}

function stripTags(html) {
  return decodeEntities(
    String(html || "")
      .replace(/<script[\s\S]*?<\/script>/gi, " ")
      .replace(/<style[\s\S]*?<\/style>/gi, " ")
      .replace(/<[^>]+>/g, " "),
  )
    .replace(/\s+/g, " ")
    // Tags become spaces, which puts one in front of the punctuation that
    // followed them: "Sweat the <b>onion</b>." came out as "onion .". The
    // step text is stored and shown, so this is visible in every imported
    // recipe, not an internal detail.
    .replace(/\s+([.,;:!?%)\]])/g, "$1")
    .replace(/([(\[])\s+/g, "$1")
    .trim();
}

/**
 * The same, but a line break where the markup had one.
 *
 * `stripTags` flattens everything to one line, which is right for prose and
 * wrong for a list: an ingredient list scraped out of `<li>` elements comes
 * back as "400g rigatoni 2 tbsp olive oil 3 garlic cloves" and there is no
 * way left to tell where one ingredient ended. Every list scrape below and
 * every caption goes through this one instead.
 */
export function textWithLines(html) {
  return decodeEntities(
    String(html || "")
      .replace(/<script[\s\S]*?<\/script>/gi, " ")
      .replace(/<style[\s\S]*?<\/style>/gi, " ")
      .replace(/<br\s*\/?>/gi, "\n")
      .replace(/<\/(p|div|li|ul|ol|h[1-6]|tr|section)>/gi, "\n")
      .replace(/<[^>]+>/g, " "),
  )
    .replace(/[ \t ]+/g, " ")
    .replace(/ ?\n ?/g, "\n")
    .replace(/\s+([.,;:!?%)\]])/g, "$1")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

/**
 * A social caption, with the furniture taken off.
 *
 * Captions end in a wall of forty hashtags and a row of handles, and both
 * survive into the prompt as plausible-looking words: a model reading
 * "#chickenrecipe #dinnerideas" adds chicken to a vegetarian dish. Emoji
 * go for the same reason. What is left is the part a person would read.
 */
export function cleanCaption(raw) {
  let text = decodeEntities(String(raw || ""))
    .replace(/\r\n?/g, "\n")
    .replace(/[​‎‏﻿]/g, "")
    .replace(EMOJI, " ")
    .replace(/(^|[\s([])#[\p{L}\p{N}_]+/gu, "$1")
    .replace(/(^|[\s([])@[\p{L}\p{N}_.]+/gu, "$1");
  text = text
    .split("\n")
    .map((line) => line.replace(/[ \t]+/g, " ").trim())
    // What is left of a pure hashtag line is nothing, and of a "Follow for
    // more!" line is a sentence about the account rather than the food.
    .filter((line) => line && !/^(follow|save this|link in bio|comment |full recipe below|tag a)/i.test(line))
    .join("\n");
  return text.replace(/\n{3,}/g, "\n\n").trim();
}

function metaContent(html, patterns) {
  for (const pattern of patterns) {
    const match = pattern.exec(html);
    if (match) return decodeEntities(match[1]).trim();
  }
  return "";
}

export function readMeta(html) {
  return {
    title: metaContent(html, [
      /<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']*)["']/i,
      /<meta[^>]+content=["']([^"']*)["'][^>]+property=["']og:title["']/i,
      /<title[^>]*>([\s\S]*?)<\/title>/i,
    ]),
    description: metaContent(html, [
      /<meta[^>]+property=["']og:description["'][^>]+content=["']([^"']*)["']/i,
      /<meta[^>]+content=["']([^"']*)["'][^>]+property=["']og:description["']/i,
      /<meta[^>]+name=["']description["'][^>]+content=["']([^"']*)["']/i,
    ]),
    image: metaContent(html, [
      /<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']*)["']/i,
      /<meta[^>]+content=["']([^"']*)["'][^>]+property=["']og:image["']/i,
    ]),
  };
}

// ---------------------------------------------------------------------
// 1. JSON-LD
// ---------------------------------------------------------------------

/**
 * Every object anywhere inside a parsed JSON-LD block, in document order.
 *
 * The old version walked only the top level and `@graph`. That is two of
 * the shapes publishers use and there are more than two: a recipe reached
 * through `mainEntity`, a graph nested inside a framework's page props, a
 * `@graph` whose Recipe is only pointed at by `@id` from the page node. A
 * full walk finds the node wherever it was put, and the depth and count
 * caps keep a hostile or merely enormous document from costing anything.
 */
function collectNodes(value, out, depth = 0) {
  if (!value || typeof value !== "object" || out.length >= 400 || depth > 12) return;
  if (Array.isArray(value)) {
    for (const entry of value) collectNodes(entry, out, depth + 1);
    return;
  }
  out.push(value);
  for (const entry of Object.values(value)) {
    if (entry && typeof entry === "object") collectNodes(entry, out, depth + 1);
  }
}

function isRecipeNode(node) {
  const type = node["@type"];
  return (Array.isArray(type) ? type : [type]).some((t) => String(t).toLowerCase() === "recipe");
}

export function findJSONLDRecipe(html) {
  const blocks = [...String(html || "").matchAll(
    /<script[^>]+type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi,
  )];
  const nodes = [];
  for (const [, raw] of blocks) {
    let parsed;
    try {
      parsed = JSON.parse(raw.trim());
    } catch {
      continue;
    }
    collectNodes(parsed, nodes);
  }
  for (const node of nodes) if (isRecipeNode(node)) return node;
  // No node claims to be a Recipe. A handful of plugins emit the recipe
  // untyped, or typed as an Article with the recipe fields on it. Anything
  // carrying a real ingredient list is the recipe whatever it calls itself,
  // and this is still the no-guessing path.
  for (const node of nodes) {
    if (Array.isArray(node.recipeIngredient) && node.recipeIngredient.length >= 2) return node;
  }
  return null;
}

/** ISO 8601 duration ("PT1H15M") to minutes. */
export function isoDurationMinutes(value) {
  const match = /^P(?:.*?T)?(?:(\d+)H)?(?:(\d+)M)?/.exec(String(value || "").toUpperCase());
  if (!match || (!match[1] && !match[2])) return null;
  return (parseInt(match[1] || "0", 10) * 60 + parseInt(match[2] || "0", 10)) || null;
}

/**
 * A yield, however it was written.
 *
 * "4", "4 servings", "Serves 4-6", "Makes 24 cookies" and a schema.org
 * QuantitativeValue all mean a number, and the old digit-strip turned
 * "Serves 4-6" into 46 — a recipe for forty-six people, silently, on a
 * page that said nothing of the sort. The low end of a range is the
 * honest figure to scale from.
 */
export function parseServings(value) {
  if (value && typeof value === "object" && !Array.isArray(value)) {
    return parseServings(value.value ?? value.valueReference ?? value.name ?? "");
  }
  if (Array.isArray(value)) {
    for (const entry of value) {
      const found = parseServings(entry);
      if (found) return found;
    }
    return null;
  }
  if (typeof value === "number") {
    return Number.isFinite(value) && value > 0 && value <= 100 ? Math.round(value) : null;
  }
  const match = /(\d+)/.exec(String(value ?? ""));
  if (!match) return null;
  const count = parseInt(match[1], 10);
  return count > 0 && count <= 100 ? count : null;
}

const SECTION_HEADINGS = /^(instructions?|directions?|method|steps?|preparation|ingredients?)$/i;

/**
 * schema.org lists, flattened to strings.
 *
 * The case that matters is `HowToSection`. A recipe with "For the sauce"
 * and "For the base" puts its steps inside sections, and a reader that
 * only looks for `text` drops every one of them — the recipe imports with
 * an ingredient list and no method at all. The section's own name is kept
 * as a heading line, because "simmer for ten minutes" belongs to one half
 * of the recipe and the reader needs to know which.
 */
function asList(value, depth = 0) {
  if (!value || depth > 6) return [];
  if (typeof value === "string") return [value];
  if (Array.isArray(value)) return value.flatMap((entry) => asList(entry, depth + 1));
  if (typeof value !== "object") return [];
  if (value.itemListElement) {
    const inner = asList(value.itemListElement, depth + 1);
    if (inner.length) {
      const heading = stripTags(value.name || "").trim();
      if (!heading || SECTION_HEADINGS.test(heading)) return inner;
      return [`${heading.replace(/:$/, "")}:`, ...inner];
    }
  }
  if (value.text) return [String(value.text)];
  if (value.name) return [String(value.name)];
  return [];
}

export function fromJSONLD(node) {
  const ingredients = asList(node.recipeIngredient || node.ingredients)
    .map((line) => stripTags(line).trim())
    .filter(Boolean);
  const steps = asList(node.recipeInstructions).map((line) => stripTags(line)).filter(Boolean);
  if (ingredients.length < 2) return null;
  const image = Array.isArray(node.image)
    ? typeof node.image[0] === "string"
      ? node.image[0]
      : node.image[0]?.url
    : typeof node.image === "object"
      ? node.image?.url
      : node.image;
  return {
    name: stripTags(node.name || "").slice(0, 200),
    ingredients,
    instructions: steps.join("\n\n"),
    imageUrl: typeof image === "string" ? image : null,
    minutes:
      isoDurationMinutes(node.totalTime) ||
      (isoDurationMinutes(node.cookTime) || 0) + (isoDurationMinutes(node.prepTime) || 0) ||
      null,
    servings: parseServings(node.recipeYield ?? node.yield),
    cuisine: Array.isArray(node.recipeCuisine) ? node.recipeCuisine[0] : node.recipeCuisine || "",
    category: Array.isArray(node.recipeCategory) ? node.recipeCategory[0] : node.recipeCategory || "",
    method: "json-ld",
    confidence: 0.98,
  };
}

// ---------------------------------------------------------------------
// 2. Microdata
// ---------------------------------------------------------------------

/**
 * HTML lets these end tags be left out, and food blogs leave them out.
 *
 * `<li>one<li>two</li>` is a list of two items, not an item nested inside
 * an item, so for these the first close tag that turns up is the right
 * one. Every other element has to be closed, which is what makes counting
 * its opens safe below.
 */
const OPTIONAL_END_TAGS = new Set([
  "li", "p", "dt", "dd", "tr", "td", "th", "thead", "tbody", "tfoot",
  "option", "optgroup", "rt", "rp",
]);

/**
 * Where the element opened at the start of `rest` closes, or -1.
 *
 * Taking the first `</tag>` was wrong for the shape microdata usually uses
 * for the method: `<div itemprop="recipeInstructions">` holding a `<div>`
 * per step stopped at the end of step one and the recipe was stored a
 * third complete — and, because it came out of the publisher's own markup,
 * labelled "exact" with nothing for the cook to check. So the opens are
 * counted. Not for the tags above, where an unclosed one would swallow the
 * rest of the page.
 */
function closeIndex(rest, tag) {
  if (OPTIONAL_END_TAGS.has(tag.toLowerCase())) {
    const first = new RegExp(`</${tag}\\s*>`, "i").exec(rest);
    return first ? first.index : -1;
  }
  const scan = new RegExp(`<(/?)${tag}\\b[^>]*>`, "gi");
  let depth = 0;
  let match;
  while ((match = scan.exec(rest))) {
    if (match[1]) {
      if (depth === 0) return match.index;
      depth -= 1;
    } else if (!match[0].endsWith("/>")) {
      depth += 1;
    }
  }
  return -1;
}

/**
 * The text of every element carrying an attribute we asked for.
 *
 * `attrPattern` is spliced into the tag regex, so it must match inside the
 * attribute's quotes and nowhere else. An element that was never closed is
 * dropped rather than allowed to swallow the rest of the page.
 */
function elementTexts(html, attribute, valuePattern, limit = 120) {
  const open = new RegExp(
    `<([a-z][a-z0-9]*)\\b([^>]*\\b${attribute}=["'][^"']*(?<![-\\w])(?:${valuePattern})(?![-\\w])[^"']*["'][^>]*)>`,
    "gi",
  );
  const found = [];
  let match;
  while ((match = open.exec(html)) && found.length < limit) {
    const [, tag, attrs] = match;
    // `<meta itemprop="totalTime" content="PT30M">` and
    // `<time itemprop="totalTime" datetime="PT30M">` carry their value in
    // an attribute and have no text worth reading.
    const literal =
      /\bcontent=["']([^"']*)["']/i.exec(attrs) || /\bdatetime=["']([^"']*)["']/i.exec(attrs);
    if (literal) {
      const value = decodeEntities(literal[1]).trim();
      if (value) found.push(value);
      continue;
    }
    const rest = html.slice(open.lastIndex);
    const close = closeIndex(rest, tag);
    if (close < 0) continue;
    const text = textWithLines(rest.slice(0, close));
    if (text) found.push(text);
  }
  return found;
}

/**
 * A block of scraped text back into a list.
 *
 * Two shapes come out of the scrapes: one element per ingredient, and one
 * container holding all of them. `textWithLines` leaves a newline where the
 * markup had a row either way, so splitting on newlines handles both, and
 * a plugin's own furniture — its "Ingredients" heading, its 1x/2x/3x
 * scaler, its "keep the screen awake" toggle — is dropped by name.
 */
const LIST_JUNK =
  /^(ingredients?|instructions?|directions?|method|notes?|equipment|scale|1x|2x|3x|cook mode|prevent your screen|print recipe|pin recipe|save recipe|us customary|metric|\d+x)\b/i;

function linesFromBlocks(blocks) {
  return blocks
    .flatMap((block) => String(block).split("\n"))
    .map((line) => line.replace(/\s+/g, " ").trim())
    .filter((line) => line.length > 1 && !LIST_JUNK.test(line));
}

export function fromMicrodata(html) {
  const anchor = /<[a-z][a-z0-9]*\b[^>]*itemtype=["'][^"']*schema\.org\/Recipe["'][^>]*>/i.exec(
    String(html || ""),
  );
  if (!anchor) return null;
  // The itemscope's real end needs tag balancing, which a regex cannot do.
  // A window from the opening tag is what is left, and it is enough: the
  // recipe markup is contiguous, and anything after it that happens to
  // carry a recipe itemprop is another copy of the same recipe.
  const scope = html.slice(anchor.index, anchor.index + 300_000);
  const ingredients = linesFromBlocks(elementTexts(scope, "itemprop", "recipeIngredient|ingredients"));
  if (ingredients.length < 2) return null;
  const steps = linesFromBlocks(elementTexts(scope, "itemprop", "recipeInstructions|instructions"));
  const totalTime = elementTexts(scope, "itemprop", "totalTime")[0] || "";
  const cookTime = elementTexts(scope, "itemprop", "cookTime")[0] || "";
  const prepTime = elementTexts(scope, "itemprop", "prepTime")[0] || "";
  const image = /\bitemprop=["'][^"']*\bimage\b[^"']*["'][^>]*\b(?:src|content)=["']([^"']+)["']/i.exec(scope);
  return {
    name: stripTags(elementTexts(scope, "itemprop", "name", 1)[0] || "").slice(0, 200),
    ingredients,
    instructions: steps.join("\n\n"),
    imageUrl: image ? decodeEntities(image[1]) : null,
    minutes:
      isoDurationMinutes(totalTime) ||
      estimateMinutes(totalTime) ||
      (isoDurationMinutes(cookTime) || estimateMinutes(cookTime) || 0) +
        (isoDurationMinutes(prepTime) || estimateMinutes(prepTime) || 0) ||
      null,
    servings: parseServings(elementTexts(scope, "itemprop", "recipeYield|yield", 1)[0] || ""),
    cuisine: elementTexts(scope, "itemprop", "recipeCuisine", 1)[0] || "",
    category: elementTexts(scope, "itemprop", "recipeCategory", 1)[0] || "",
    method: "microdata",
    confidence: 0.95,
  };
}

// ---------------------------------------------------------------------
// 3. WordPress recipe plugins
// ---------------------------------------------------------------------

/**
 * Three plugins publish most of the world's food-blog recipes, and each
 * has one stable set of class names.
 *
 * This is a scrape and it is allowed to break: a plugin that renames a
 * class simply stops matching, `null` comes back, and the model path picks
 * the page up. That is why it sits after the two schema.org readers and
 * before the model, and why it never guesses — no ingredients found means
 * no recipe found.
 */
const PLUGIN_MARKUP = [
  {
    method: "wprm",
    title: "wprm-recipe-name",
    ingredients: "wprm-recipe-ingredient",
    steps: "wprm-recipe-instruction-text",
    servings: "wprm-recipe-servings",
    minutes: "wprm-recipe-total_time",
  },
  {
    method: "tasty-recipes",
    title: "tasty-recipes-title",
    ingredients: "tasty-recipes-ingredients",
    steps: "tasty-recipes-instructions",
    servings: "tasty-recipes-yield",
    minutes: "tasty-recipes-total-time",
  },
  {
    method: "mediavine-create",
    title: "mv-create-title",
    ingredients: "mv-create-ingredients",
    steps: "mv-create-instructions",
    servings: "mv-create-yield",
    minutes: "mv-create-time",
  },
];

export function fromPluginMarkup(html) {
  const page = String(html || "");
  for (const plugin of PLUGIN_MARKUP) {
    const ingredients = linesFromBlocks(elementTexts(page, "class", plugin.ingredients));
    if (ingredients.length < 2) continue;
    const steps = linesFromBlocks(elementTexts(page, "class", plugin.steps));
    const time = elementTexts(page, "class", plugin.minutes, 1)[0] || "";
    return {
      name: stripTags(elementTexts(page, "class", plugin.title, 1)[0] || "").slice(0, 200),
      ingredients,
      instructions: steps.join("\n\n"),
      imageUrl: null,
      minutes: isoDurationMinutes(time) || estimateMinutes(time),
      servings: parseServings(elementTexts(page, "class", plugin.servings, 1)[0] || ""),
      cuisine: "",
      category: "",
      method: plugin.method,
      confidence: 0.92,
    };
  }
  return null;
}

// ---------------------------------------------------------------------
// 4. Captions
// ---------------------------------------------------------------------

/** oEmbed, where the platform offers it. Instagram's needs a token; see below. */
async function oEmbed(url, platform) {
  const endpoints = {
    tiktok: `https://www.tiktok.com/oembed?url=${encodeURIComponent(url.toString())}`,
    youtube: `https://www.youtube.com/oembed?format=json&url=${encodeURIComponent(url.toString())}`,
    pinterest: `https://www.pinterest.com/oembed.json?url=${encodeURIComponent(url.toString())}`,
  };
  const endpoint = endpoints[platform];
  if (!endpoint) return null;
  const body = await getText(endpoint, { accept: "application/json" });
  if (!body) return null;
  try {
    const parsed = JSON.parse(body);
    return {
      // TikTok's oEmbed `title` is the caption in full, not a title. That
      // is the recipe on TikTok, so it is the best text this import will
      // ever see and it is worth asking for even when the page fetch
      // already worked.
      title: parsed.title || "",
      author: parsed.author_name || "",
      image: parsed.thumbnail_url || "",
    };
  } catch {
    return null;
  }
}

/** The `/p/<id>/embed/captioned/` URL for a post, reel or IGTV link. */
export function instagramEmbedURL(url) {
  const match = /^\/(?:p|reel|reels|tv)\/([A-Za-z0-9_-]+)/.exec(url.pathname);
  return match ? `https://www.instagram.com/p/${match[1]}/embed/captioned/` : null;
}

/**
 * Instagram's og:description, with the post's chatter taken off.
 *
 * It reads `1,234 likes, 56 comments - handle on January 1, 2026: "the
 * caption"`. The caption is the part in quotes; the rest is a like count
 * that the model would otherwise try to read as a yield.
 */
export function instagramMetaCaption(description) {
  const text = String(description || "").trim();
  const quoted = /:\s*["“]([\s\S]*)["”]\s*$/.exec(text);
  return (quoted ? quoted[1] : text).trim();
}

/**
 * The caption off an Instagram post.
 *
 * Instagram's oEmbed needs an app token we do not have, so the reel used to
 * reach the model with whatever og: tags survived — often nothing, and a
 * caption is where the recipe is on Instagram. The `embed/captioned` page
 * needs no token, is served to anyone, and carries the caption twice: once
 * as escaped JSON inside a script, and once as markup. The JSON copy still
 * has its line breaks, which is what turns a wall of text back into an
 * ingredient per line.
 */
async function instagramCaption(url) {
  const embed = instagramEmbedURL(url);
  if (!embed) return "";
  const html = await getText(embed);
  if (!html) return "";

  const json = /"caption"\s*:\s*"((?:[^"\\]|\\.)*)"/.exec(html);
  if (json) {
    try {
      const text = JSON.parse(`"${json[1]}"`);
      if (String(text).trim().length > 20) return String(text);
    } catch {
      // Not our string after all; the markup copy below is the fallback.
    }
  }

  const start = html.search(/<div[^>]+class=["'][^"']*(?<![-\w])Caption(?![-\w])[^"']*["']/i);
  if (start >= 0) {
    let slice = html.slice(start, start + 8000);
    const comments = slice.search(/class=["'][^"']*CaptionComments/i);
    if (comments > 0) slice = slice.slice(0, comments);
    // The anchor at the front of the caption is the poster's handle, not
    // an ingredient.
    slice = slice.replace(/<a[^>]*class=["'][^"']*CaptionUsername[\s\S]*?<\/a>/i, " ");
    const text = textWithLines(slice);
    if (text.length > 20) return text;
  }
  return "";
}

// ---------------------------------------------------------------------
// 5. The model pass
// ---------------------------------------------------------------------

/**
 * One worked example, then the real one.
 *
 * A small model given only rules guesses at the shape and gets the
 * ingredient split wrong on about a fifth of captions. Given one input and
 * its exact output it copies the shape instead, which is the single
 * largest accuracy win available here and costs about 300 tokens.
 */
const STRUCTURE_PROMPT = `You are converting a social media caption or a web page into a recipe.

Return ONLY a JSON object, no prose and no markdown fence:
{"name":"...","servings":4,"minutes":30,"cuisine":"...","category":"...","confidence":0.9,
 "ingredients":[{"name":"whole milk","measure":"2 cups"}],
 "steps":["...","..."]}

Rules:
- "name" is what a person would call the dish. Title case, no hashtags, no emoji, no site name, no "Recipe" suffix.
- "ingredients[].name" is the food alone, lowercase, no quantity and no brand ("whole milk", not "2 cups Horizon milk").
- "ingredients[].measure" is the quantity exactly as written ("2 cups", "1 tbsp", "a pinch"). Empty string if none was given. Never a sentence.
- Every ingredient must appear in the TEXT. Never add one the text does not mention, however obvious it seems.
- "steps" are the method in order, one instruction each, full sentences. Never a hashtag, never an aside about the account.
- "category" is one of: Chicken, Beef, Seafood, Pasta, Vegetarian, Vegan, Breakfast, Pork, Lamb, Dessert, Baking, Side, Starter.
- "cuisine" is the country or region, or "" if the text does not say.
- "minutes" and "servings" are numbers, or null if the text does not say. Do not guess them.
- "confidence" is between 0 and 1: how sure you are this is the whole recipe. 0.9 when the text lists every ingredient and every step, 0.5 when you had to infer the method, 0.2 when the text only describes the dish.
- If the text is not a recipe at all, return {"error":"not a recipe"}.

EXAMPLE
TEXT:
Creamy tomato pasta the one my flatmates ask for every week. Ready in 20 minutes.
400g rigatoni
2 tbsp olive oil
3 garlic cloves, sliced
1 tin chopped tomatoes
100ml double cream
a big handful of basil
Boil the pasta. Soften the garlic in the oil, add the tomatoes, simmer 10 min, stir in the cream. Toss with the drained pasta and the basil.
Serves 2

JSON:
{"name":"Creamy Tomato Pasta","servings":2,"minutes":20,"cuisine":"Italian","category":"Pasta","confidence":0.9,
 "ingredients":[{"name":"rigatoni","measure":"400g"},{"name":"olive oil","measure":"2 tbsp"},{"name":"garlic cloves","measure":"3"},{"name":"chopped tomatoes","measure":"1 tin"},{"name":"double cream","measure":"100ml"},{"name":"basil","measure":"a big handful"}],
 "steps":["Boil the rigatoni until al dente.","Soften the sliced garlic in the olive oil.","Add the chopped tomatoes and simmer for 10 minutes.","Stir in the double cream.","Toss with the drained pasta and the basil."]}

NOW DO THIS ONE
TEXT:
`;

function parseModelJSON(raw) {
  const text = typeof raw === "string" ? raw : raw?.response || raw?.result?.response || "";
  if (!text) return null;
  // Models add a fence or a sentence in front more often than not; take
  // the outermost braces rather than trusting the whole string.
  const start = text.indexOf("{");
  const end = text.lastIndexOf("}");
  if (start < 0 || end <= start) return null;
  try {
    return JSON.parse(text.slice(start, end + 1));
  } catch {
    return null;
  }
}

/**
 * A dish name, without the things a title tag and a caption put on it.
 *
 * "Best Ever Banana Bread | Recipe | Sally's Baking" and "Banana Bread -
 * Sally's Baking" are both the same bread. The site name is only stripped
 * when it is actually the site's name — a blind "everything after the last
 * dash" rule eats "Sweet and Sour Pork - Takeaway Style", which is part of
 * the dish.
 */
export function cleanRecipeName(raw, host = "") {
  let name = decodeEntities(String(raw || ""))
    .replace(EMOJI, " ")
    .replace(/(^|[\s([])#[\p{L}\p{N}_]+/gu, "$1")
    .split(/\s+[|•·»]\s+/)[0];
  const brand = String(host || "").replace(/^www\./, "").split(".")[0];
  if (brand.length > 2) {
    const loose = brand.replace(/[^a-z0-9]/gi, "").split("").join("[^a-z0-9]?");
    name = name.replace(new RegExp(`\\s*[-–—|:]\\s*${loose}\\b.*$`, "i"), "");
  }
  return name
    .replace(/\s*\(?\brecipes?\b\)?\s*$/i, "")
    .replace(/\s+/g, " ")
    .replace(/^[\s\-–—:|,.]+|[\s\-–—:|,]+$/g, "")
    .slice(0, 200);
}

const MEASURE_UNITS =
  "cups?|tbsps?|tablespoons?|tsps?|teaspoons?|g|kg|ml|l|litres?|liters?|oz|ounces?|lbs?|pounds?|" +
  "cloves?|cans?|tins?|packs?|packets?|sprigs?|bunch(?:es)?|slices?|pinch(?:es)?|handfuls?|sticks?|pieces?";

/**
 * "2 cups whole milk" -> { measure: "2 cups", name: "whole milk" }.
 *
 * Used on every path that hands over one string per ingredient — JSON-LD,
 * microdata, the plugin scrapes — and again on the model path when the
 * model puts the quantity in the wrong field.
 *
 * Only splits on a leading quantity. A line with no number at the front
 * ("salt to taste") keeps its whole text as the name, which is right:
 * inventing a measure there would put "to" in the measure column.
 *
 * The quantity is one flat character class and nothing repeats a repeat.
 * It used to be `(?:\d+[\d/.,\s-]*|[½¼¾])+`, a quantifier wrapped around a
 * quantifier over the same characters, so a line starting with 25-odd
 * digits and punctuation and no space made the engine try every way of
 * cutting that run up: 22 characters took 13 seconds here, 24 took 90, and
 * the ingredient list comes straight off the page. One class matches the
 * same quantities in linear time.
 */
export function splitIngredient(line) {
  const text = String(line || "").replace(/\s+/g, " ").trim();
  if (!text) return null;
  const match = new RegExp(
    `^([\\d½¼¾⅓⅔⅛][\\d½¼¾⅓⅔⅛/.,\\s-]*(?:${MEASURE_UNITS})?)\\s+(.*)$`,
    "i",
  ).exec(text);
  if (!match || !match[2]) return { name: text.toLowerCase().slice(0, 120), measure: "" };
  const measure = match[1].trim();
  let name = match[2].trim();
  // "2 cups of milk" and "1 large onion, diced" — the connector and the
  // preparation clause are not part of what you buy.
  name = name.replace(/^of\s+/i, "").split(/,\s*/)[0];
  return { name: name.toLowerCase().slice(0, 120), measure: measure.slice(0, 60) };
}

/**
 * One ingredient the model returned, put right or thrown away.
 *
 * Four things go wrong often enough to be worth code: the quantity ends up
 * inside the food's name, the whole line ends up inside the measure, a
 * preparation clause rides along, and emoji come back out. Every one of
 * them is visible in the app — a pantry item called "2 cups flour" never
 * matches anything — so they are repaired here rather than stored.
 */
export function repairIngredient(row) {
  let name = String(row?.name || "").replace(EMOJI, " ").replace(/\s+/g, " ").trim();
  let measure = String(row?.measure || "").replace(EMOJI, " ").replace(/\s+/g, " ").trim();
  if (/^[\d½¼¾⅓⅔⅛]/.test(name)) {
    const split = splitIngredient(name);
    if (split?.measure) {
      name = split.name;
      if (!measure) measure = split.measure;
    }
  }
  if (measure.length > 40 || /[.!?]$/.test(measure) || measure.split(" ").length > 5) measure = "";
  name = name
    .replace(/^of\s+/i, "")
    .split(/[,;(]/)[0]
    .trim()
    .toLowerCase()
    .slice(0, 120);
  if (name.length < 2 || !/[a-z]/.test(name)) return null;
  return { name, measure: measure.slice(0, 60) };
}

/** One step, or "" when what came back was caption furniture. */
export function repairStep(step) {
  let text = String(step || "").replace(/\s+/g, " ").trim();
  if (!text || /^[#@]/.test(text)) return "";
  if (/^(link in bio|follow|save this|comment|tag a|full recipe)/i.test(text)) return "";
  text = text
    .replace(/(^|[\s([])#[\p{L}\p{N}_]+/gu, "$1")
    .replace(EMOJI, " ")
    .replace(/\s+/g, " ")
    .trim();
  return text.length < 4 ? "" : text.slice(0, 1200);
}

const STEM_STOP_WORDS = new Set([
  "the", "and", "for", "with", "into", "fresh", "large", "small", "medium", "chopped", "sliced",
  "diced", "minced", "ground", "plain", "whole", "your", "any", "some", "extra", "optional",
]);

/**
 * Did the source text actually mention this ingredient?
 *
 * This is the hallucination that matters. A model handed a caption that
 * says "my mum's dal" will cheerfully return cumin, turmeric and ginger
 * because that is what dal contains — and the user gets a shopping list
 * for a recipe nobody wrote. Anything whose words are nowhere in the
 * source is dropped.
 *
 * Matched on a stem rather than the whole word, because the caption says
 * "tomatoes" and the model says "tomato" constantly, and being strict
 * there throws away more real ingredients than it catches invented ones.
 */
function mentionedIn(sourceText, name) {
  const words = normalizeText(name)
    .split(" ")
    .filter((word) => word.length >= 3 && !STEM_STOP_WORDS.has(word));
  if (!words.length) return true;
  return words.some((word) => sourceText.includes(word.length > 5 ? word.slice(0, word.length - 2) : word));
}

function shapeModelAnswer(parsed, { model, sourceText, host }) {
  const returned = Array.isArray(parsed.ingredients) ? parsed.ingredients : [];
  const repaired = returned
    .map((row) => repairIngredient(typeof row === "string" ? { name: row } : row))
    .filter(Boolean);
  const rows = repaired.filter((row) => mentionedIn(sourceText, row.name));
  if (rows.length < 2) return null;

  const steps = (Array.isArray(parsed.steps) ? parsed.steps : []).map(repairStep).filter(Boolean);
  const servings = parseServings(parsed.servings);
  const minutesValue = Number(parsed.minutes);
  const minutes = Number.isFinite(minutesValue) && minutesValue > 0 && minutesValue <= 1440
    ? Math.round(minutesValue)
    : null;

  // The model's own confidence, then the things we can see that it cannot:
  // how much of its answer survived the cross-check, whether it produced a
  // method at all, and how short the ingredient list is.
  let confidence = Number.isFinite(Number(parsed.confidence))
    ? Math.max(0, Math.min(1, Number(parsed.confidence)))
    : 0.6;
  if (returned.length) confidence *= 0.4 + 0.6 * (rows.length / returned.length);
  if (!steps.length) confidence -= 0.25;
  if (rows.length < 4) confidence -= 0.1;
  confidence = Math.max(0.05, Math.min(0.95, confidence));

  return {
    name: cleanRecipeName(parsed.name, host),
    ingredients: rows.map((row) => `${row.measure} ${row.name}`.trim()),
    structured: rows,
    instructions: steps.join("\n\n"),
    minutes,
    servings,
    cuisine: String(parsed.cuisine || "").trim().slice(0, 60),
    category: String(parsed.category || "").trim().slice(0, 60),
    method: `model:${model.split("/").pop()}`,
    confidence,
    dropped: returned.length - rows.length,
  };
}

/**
 * Two models, and never more than two.
 *
 * The free Workers AI tier is 10,000 neurons a day. A speculative second
 * call on every import — asking the small model to check the big one —
 * would spend it before lunch, so the second model is only reached when
 * the first produced nothing usable, and the first answer is returned the
 * moment it validates.
 */
async function structureWithModel(env, text, { host = "" } = {}) {
  if (!env.AI) return null;
  const trimmed = text.slice(0, 6000);
  const sourceText = normalizeText(trimmed);
  let best = null;
  for (const model of TEXT_MODELS) {
    let parsed;
    try {
      parsed = parseModelJSON(
        await env.AI.run(model, {
          messages: [
            { role: "system", content: "You output JSON and nothing else." },
            { role: "user", content: STRUCTURE_PROMPT + trimmed },
          ],
          max_tokens: 1600,
          temperature: 0.1,
        }),
      );
    } catch (error) {
      console.warn(`structure model ${model} failed:`, error.message);
      continue;
    }
    if (!parsed || parsed.error) continue;
    const candidate = shapeModelAnswer(parsed, { model, sourceText, host });
    if (!candidate) continue;
    if (!best || candidate.confidence > best.confidence) best = candidate;
    if (candidate.confidence >= 0.6 && candidate.structured.length >= 3) return best;
  }
  return best;
}

// ---------------------------------------------------------------------
// Quality
// ---------------------------------------------------------------------

const EXACT_METHODS = /^(json-ld|microdata|wprm|tasty-recipes|mediavine-create)/;

/**
 * How much of this recipe the app should ask the cook to check.
 *
 * "exact" came out of markup the publisher wrote and is as right as the
 * page is. "good" and "rough" came out of a model reading prose, and the
 * difference between them is whether the source read like a recipe or like
 * a description of one. Telling somebody which they have is the difference
 * between a useful import and a quietly wrong one.
 */
export function qualityOf(method, confidence) {
  if (EXACT_METHODS.test(String(method || ""))) return "exact";
  return confidence >= 0.7 ? "good" : "rough";
}

/**
 * The confidence on a stored import row, or null when there isn't one.
 *
 * Two things this has to get right. A stored zero is a real answer — the
 * model path writes one — so it must not read as "missing". And missing
 * must not read as certain: a row written before migration 0006, or on a
 * database that never ran it, has no confidence at all, and passing the
 * highest possible value on to `qualityOf` labelled a caption-derived
 * recipe "good" when it is the one the cook most needs to check. Callers
 * pass `?? 0` into `qualityOf`, so unknown reads as rough.
 */
function storedConfidence(row) {
  if (row?.confidence == null) return null;
  const value = Number(row.confidence);
  return Number.isFinite(value) ? value : null;
}

export function qualityWarning(quality) {
  switch (quality) {
    case "exact":
      return null;
    case "good":
      return "Read from the post rather than a recipe card. Worth a glance before you cook.";
    default:
      return "Cookery pieced this together from a caption. Check the ingredients and the method.";
  }
}

// ---------------------------------------------------------------------
// Extraction, in order
// ---------------------------------------------------------------------

async function extract(env, url, platform) {
  const html = await getText(url);
  const meta = html ? readMeta(html) : { title: "", description: "", image: "" };
  const host = url.hostname;

  // Structured first, best to worst. Nothing in these three guesses, so
  // anything one of them returns beats anything a model could say about
  // the same page — and a page that has them costs no model call at all.
  if (html) {
    const node = findJSONLDRecipe(html);
    const parsed = (node && fromJSONLD(node)) || fromMicrodata(html) || fromPluginMarkup(html);
    if (parsed) {
      return {
        ...parsed,
        name: cleanRecipeName(parsed.name || meta.title, host),
        imageUrl: parsed.imageUrl || meta.image || null,
      };
    }
  }

  // Nothing structured. The caption is the recipe on the platforms people
  // share from most, so it is fetched properly rather than left to
  // whatever og: tag the page happened to carry.
  const embed = platform === "web" ? null : await oEmbed(url, platform);
  const caption =
    platform === "instagram"
      ? (await instagramCaption(url)) || instagramMetaCaption(meta.description)
      : "";

  // The same caption comes back from two or three of these sources at
  // once — Instagram's og:description is the caption with a like count
  // bolted on the front — and feeding the model two copies makes it repeat
  // steps. So: the best copy, the page title, and the description only
  // when there is no real caption to have.
  const lead = caption || embed?.title || "";
  const pieces = [lead, meta.title, lead.length > 120 ? "" : meta.description]
    .map((value) => cleanCaption(value))
    .filter(Boolean)
    .filter((value, index, list) => list.findIndex((v) => normalizeText(v) === normalizeText(value)) === index);
  const prose = pieces.join("\n\n");

  const pageText = html ? textWithLines(html).slice(0, 8000) : "";
  const source = prose.length > 200 ? prose : `${prose}\n\n${pageText}`.trim();
  if (!source) throw new HttpError(422, "nothing on that page could be read as a recipe");

  const structured = await structureWithModel(env, source, { host });
  if (!structured) throw new HttpError(422, "that link did not look like a recipe");
  // Fail honestly. An ingredient list of two with no method is not a
  // recipe anybody can cook, and storing it means the user finds out the
  // next time they open it rather than now.
  if (!structured.instructions && structured.structured.length < 4) {
    throw new HttpError(422, "there was not enough of a recipe there to save");
  }
  return {
    ...structured,
    name: structured.name || cleanRecipeName(meta.title, host),
    imageUrl: structured.imageUrl || embed?.image || meta.image || null,
  };
}

async function insertRecipe(env, extracted, { url, platform, user, visibility }) {
  const id = newId("s_");
  const stamp = now();
  const name =
    extracted.name || `Recipe from ${platform === "web" ? new URL(url).hostname : platform}`;
  const rows = (extracted.structured || extracted.ingredients.map(splitIngredient)).filter(Boolean);
  const minutes = extracted.minutes || estimateMinutes(extracted.instructions);

  // `minutes` goes in as well as being stored. Without it the row's own time
  // column and its time chips came from two different readings of the same
  // recipe — the page's stated figure in one, a parse of the prose in the
  // other — so a dish stored at eight hours could be listed under "Under 15
  // min".
  const { facets } = classify({
    name,
    category: extracted.category,
    area: extracted.cuisine,
    instructions: extracted.instructions,
    tags: platform,
    ingredients: rows,
    minutes,
  });

  await env.DB.prepare(
    `INSERT INTO recipes
       (id, name, category, area, instructions, thumb_url, youtube_url, tags, source,
        origin, submitted_by, visibility, minutes, servings, ingredient_count,
        created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'social', ?, ?, ?, ?, ?, ?, ?)`,
  )
    .bind(
      id,
      name,
      extracted.category || "",
      extracted.cuisine || "",
      extracted.instructions || "",
      extracted.imageUrl || null,
      platform === "youtube" ? url : null,
      [platform, "shared"].join(","),
      url,
      user.id,
      visibility,
      minutes,
      extracted.servings ?? null,
      rows.length,
      stamp,
      stamp,
    )
    .run();

  await env.DB.batch(
    rows.slice(0, 60).map((row, index) =>
      env.DB.prepare(
        `INSERT INTO ingredients (recipe_id, position, name, measure) VALUES (?, ?, ?, ?)`,
      ).bind(id, index + 1, row.name, row.measure || ""),
    ),
  );

  await applyClassification(env, id, facets);
  await reindex(env, id, {
    name,
    tags: `${platform} shared`,
    ingredientNames: rows.map((r) => r.name).join(" "),
  });

  return { id, name, ingredientCount: rows.length, minutes, facets };
}

// ---------------------------------------------------------------------
// The import row
// ---------------------------------------------------------------------

/**
 * Whether `recipe_imports` has the `quality` and `confidence` columns.
 *
 * They arrive in migration 0006. A deployment that has not run it yet must
 * still be able to import — a share that 500s because the history table
 * grew a column is the worst possible way to find that out — so the rich
 * statement is tried once, and if the column is genuinely missing the
 * plain one takes over for the life of the isolate. Any other error is
 * rethrown: a broken query should not be silently downgraded.
 */
let hasQualityColumns = null;

async function tolerant(rich, plain) {
  if (hasQualityColumns !== false) {
    try {
      const value = await rich();
      hasQualityColumns = true;
      return value;
    } catch (error) {
      if (!/no such column|has no column/i.test(String(error?.message || ""))) throw error;
      hasQualityColumns = false;
      console.warn("recipe_imports predates migration 0006; quality not recorded");
    }
  }
  return plain();
}

async function sharesHousehold(env, viewerId, otherId) {
  if (!viewerId || !otherId) return false;
  const row = await env.DB.prepare(
    `SELECT 1 FROM household_members me
       JOIN household_members them ON them.household_id = me.household_id
      WHERE me.user_id = ? AND them.user_id = ? LIMIT 1`,
  )
    .bind(viewerId, otherId)
    .first();
  return Boolean(row);
}

/**
 * A recipe this link already produced, if this person is allowed to see it.
 *
 * This is the one place the feature can leak between accounts. The link is
 * shared, the recipe it produced is not: somebody who imported a reel and
 * kept it private has a row keyed by the same `url_key` as the person
 * importing it now, and handing that row over would show one user's
 * private recipe to another. So the candidates are filtered by exactly the
 * rules `browse` and `detail` use, and a link whose only import is
 * somebody else's private one is imported again, fresh, for this person.
 */
async function reusableRecipe(env, key, user) {
  const query = (columns) =>
    env.DB.prepare(
      `SELECT r.id, r.name, r.visibility, r.submitted_by, r.minutes, r.ingredient_count,
              i.method${columns}
         FROM recipe_imports i JOIN recipes r ON r.id = i.recipe_id
        WHERE i.url_key = ? AND i.status = 'done'
        ORDER BY (r.submitted_by = ?) DESC, (r.visibility = 'public') DESC, i.updated_at DESC
        LIMIT 8`,
    )
      .bind(key, user.id)
      .all();
  const result = await tolerant(
    () => query(", i.quality, i.confidence"),
    () => query(""),
  );

  for (const row of result.results || []) {
    const mine = row.submitted_by === user.id;
    const visible =
      mine ||
      row.visibility === "public" ||
      (row.visibility === "household" && (await sharesHousehold(env, user.id, row.submitted_by)));
    if (!visible) continue;
    const confidence = storedConfidence(row);
    const quality = row.quality || qualityOf(row.method, confidence ?? 0);
    return {
      recipeId: row.id,
      name: row.name,
      minutes: row.minutes ?? null,
      ingredientCount: row.ingredient_count ?? null,
      method: row.method || "",
      quality,
      confidence,
    };
  }
  return null;
}

/**
 * This person's row for this link, set back to pending.
 *
 * One row per person per link, so two accounts sharing the same reel each
 * keep their own history and neither can overwrite the other's. Before
 * migration 0006 the unique index was on `url_key` alone, which makes that
 * impossible; there the insert fails, the import still runs, and only this
 * person's history entry is missing until the migration lands. That is a
 * better trade than stealing the row out of the first importer's history.
 */
async function claimImport(env, { key, url, platform, user, householdId }) {
  const stamp = now();
  const existing = await env.DB.prepare(
    `SELECT id FROM recipe_imports WHERE url_key = ? AND user_id = ? LIMIT 1`,
  )
    .bind(key, user.id)
    .first();
  if (existing?.id) {
    await env.DB.prepare(
      `UPDATE recipe_imports
          SET status = 'pending', url = ?, platform = ?, household_id = ?, error = '', updated_at = ?
        WHERE id = ?`,
    )
      .bind(url, platform, householdId || null, stamp, existing.id)
      .run();
    return existing.id;
  }
  const id = newId("im_");
  try {
    await env.DB.prepare(
      `INSERT INTO recipe_imports
         (id, url, url_key, platform, user_id, household_id, status, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, 'pending', ?, ?)`,
    )
      .bind(id, url, key, platform, user.id, householdId || null, stamp, stamp)
      .run();
    return id;
  } catch (error) {
    console.warn("import row not claimed:", error.message);
    return null;
  }
}

async function settleImport(env, importId, fields) {
  if (!importId) return;
  const stamp = now();
  await tolerant(
    () =>
      env.DB.prepare(
        `UPDATE recipe_imports
            SET status = ?, recipe_id = ?, method = ?, quality = ?, confidence = ?, error = ?, updated_at = ?
          WHERE id = ?`,
      )
        .bind(
          fields.status,
          fields.recipeId || null,
          fields.method || "",
          fields.quality || "",
          fields.confidence ?? 0,
          fields.error || "",
          stamp,
          importId,
        )
        .run(),
    () =>
      env.DB.prepare(
        `UPDATE recipe_imports
            SET status = ?, recipe_id = ?, method = ?, error = ?, updated_at = ?
          WHERE id = ?`,
      )
        .bind(fields.status, fields.recipeId || null, fields.method || "", fields.error || "", stamp, importId)
        .run(),
  );
}

// ---------------------------------------------------------------------
// Routes
// ---------------------------------------------------------------------

export async function handleShare(request, env, path, viewer) {
  if (path === "/v2/recipes/import" && request.method === "POST") {
    const user = await requireVerifiedUser(request, env);
    const body = await readJSON(request);
    const url = safeURL(body.url);
    const platform = platformOf(url);
    const key = urlKey(url);
    const householdId = body.householdId || null;

    // Already imported, by anybody, into a recipe this person is allowed
    // to see? Hand that back rather than paying for the fetch and the
    // model again. Two people sharing the same viral reel is the common
    // case, not the rare one, and it is the whole point of the shared
    // database.
    const reused = await reusableRecipe(env, key, user);
    if (reused) {
      const importId = await claimImport(env, { key, url: url.toString(), platform, user, householdId });
      await settleImport(env, importId, {
        status: "done",
        recipeId: reused.recipeId,
        method: reused.method,
        quality: reused.quality,
        confidence: reused.confidence ?? 0,
      });
      return {
        status: 200,
        body: {
          ...reused,
          platform,
          reused: true,
          warning: qualityWarning(reused.quality),
        },
      };
    }

    const visibility = ["public", "household", "private"].includes(body.visibility)
      ? body.visibility
      : "public";
    const importId = await claimImport(env, { key, url: url.toString(), platform, user, householdId });

    try {
      const extracted = await extract(env, url, platform);
      const recipe = await insertRecipe(env, extracted, {
        url: url.toString(),
        platform,
        user,
        visibility,
      });
      const confidence = Number(extracted.confidence ?? 0.6);
      const quality = qualityOf(extracted.method, confidence);
      await settleImport(env, importId, {
        status: "done",
        recipeId: recipe.id,
        method: extracted.method || "",
        quality,
        confidence,
      });
      return {
        status: 201,
        body: {
          recipeId: recipe.id,
          name: recipe.name,
          ingredientCount: recipe.ingredientCount,
          minutes: recipe.minutes,
          platform,
          method: extracted.method,
          quality,
          confidence: Math.round(confidence * 100) / 100,
          warning: qualityWarning(quality),
          visibility,
          reused: false,
        },
      };
    } catch (error) {
      await settleImport(env, importId, {
        status: "failed",
        method: "",
        quality: "",
        confidence: 0,
        error: String(error.message || error).slice(0, 300),
      });
      throw error;
    }
  }

  // Who can see a recipe this person shared in.
  //
  // A link that arrives from the iOS share sheet is imported the moment the
  // sheet opens, with the default visibility, because a tap that has already
  // been made should not need a second one. That only works if the choice
  // stays changeable afterwards, which is what this is. Scoped to recipes
  // this account submitted: it is the share screen's own control, not an
  // edit endpoint for the corpus.
  if (path === "/v2/recipes/import/visibility" && request.method === "POST") {
    const user = await requireVerifiedUser(request, env);
    const body = await readJSON(request);
    const visibility = ["public", "household", "private"].includes(body.visibility)
      ? body.visibility
      : null;
    if (!visibility) throw bad("that is not a visibility");
    const result = await env.DB.prepare(
      `UPDATE recipes SET visibility = ?, updated_at = ?
        WHERE id = ? AND submitted_by = ?`,
    )
      .bind(visibility, now(), String(body.recipeId || ""), user.id)
      .run();
    if (!result.meta?.changes) throw new HttpError(404, "no recipe of yours with that id");
    return { status: 200, body: { recipeId: body.recipeId, visibility } };
  }

  if (path === "/v2/recipes/imports" && request.method === "GET") {
    if (!viewer) return null;
    const query = (columns) =>
      env.DB.prepare(
        `SELECT i.url, i.platform, i.status, i.error, i.method, i.created_at, i.recipe_id,
                r.name, r.thumb_url${columns}
           FROM recipe_imports i LEFT JOIN recipes r ON r.id = i.recipe_id
          WHERE i.user_id = ? ORDER BY i.created_at DESC LIMIT 100`,
      )
        .bind(viewer.id)
        .all();
    const result = await tolerant(
      () => query(", i.quality, i.confidence"),
      () => query(""),
    );
    return {
      status: 200,
      body: {
        imports: (result.results || []).map((row) => {
          const confidence = storedConfidence(row);
          return {
            url: row.url,
            platform: row.platform,
            status: row.status,
            error: row.error || "",
            recipeId: row.recipe_id || null,
            name: row.name || "",
            thumbUrl: row.thumb_url || null,
            method: row.method || "",
            quality: row.quality || (row.recipe_id ? qualityOf(row.method, confidence ?? 0) : ""),
            confidence,
            createdAt: row.created_at,
          };
        }),
      },
    };
  }

  return null;
}

export const _internals = {
  extract,
  insertRecipe,
  safeURL,
  stripTags,
  structureWithModel,
  parseModelJSON,
  elementTexts,
  linesFromBlocks,
  mentionedIn,
  shapeModelAnswer,
  claimImport,
  reusableRecipe,
};
