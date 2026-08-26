/**
 * Package-size intelligence for scanning.
 *
 * A vision model reads "1.89 L" off a juice bottle maybe half the time; the
 * other half the label is turned away, glared out, or the item is loose
 * produce. This module is what turns that half into a good answer anyway:
 *
 *  - `parseSize` normalises whatever size text a model did read ("64 FL OZ",
 *    "2 x 500ml", "half gallon") into one canonical `{amount, unit, text}`.
 *  - `resolveStoreChain` recognises the shopper's store from the free-text
 *    store setting or a receipt header, worldwide, and knows whether that
 *    chain sells club-bulk or ordinary retail sizes.
 *  - `sizeOptionsFor` proposes the sizes that product is actually sold in at
 *    that store, in that country's units — so when the label was unreadable
 *    the app can ask the user to confirm one of three likely answers instead
 *    of presenting a blank field.
 *
 * Everything here is a pure function over static tables: no network, no D1,
 * fully covered by `test/sizes.test.mjs`.
 */

// ---- size parsing ----------------------------------------------------------

/** Canonical unit spellings. Key: what models/labels write. Value: stored unit. */
const UNIT_ALIASES = new Map(Object.entries({
  ml: "ml", milliliter: "ml", milliliters: "ml", millilitre: "ml", millilitres: "ml", cc: "ml",
  l: "l", liter: "l", liters: "l", litre: "l", litres: "l", lt: "l",
  g: "g", gr: "g", gram: "g", grams: "g", gramme: "g", grammes: "g",
  kg: "kg", kilo: "kg", kilos: "kg", kilogram: "kg", kilograms: "kg",
  oz: "oz", ounce: "oz", ounces: "oz",
  "fl oz": "fl oz", "fluid ounce": "fl oz", "fluid ounces": "fl oz", floz: "fl oz",
  lb: "lb", lbs: "lb", pound: "lb", pounds: "lb",
  gal: "gal", gallon: "gal", gallons: "gal",
  qt: "qt", quart: "qt", quarts: "qt",
  pt: "pt", pint: "pt", pints: "pt",
  count: "count", ct: "count", pack: "count", pk: "count", pieces: "count", piece: "count",
  dozen: "dozen", doz: "dozen",
}));

/** Longest alias first so "fl oz" wins over "oz" and "fluid ounces" over "ounces". */
const UNIT_PATTERN = Array.from(UNIT_ALIASES.keys())
  .sort((a, b) => b.length - a.length)
  .map((a) => a.replace(/ /g, "\\s*"))
  .join("|");

const SIZE_RE = new RegExp(
  `(\\d+(?:[.,]\\d+)?)\\s*(?:-\\s*)?(${UNIT_PATTERN})(?![a-z])`,
  "i"
);
const MULTIPACK_RE = new RegExp(
  `(\\d+)\\s*[x×]\\s*(\\d+(?:[.,]\\d+)?)\\s*(${UNIT_PATTERN})(?![a-z])`,
  "i"
);

const WORD_SIZES = [
  { re: /half\s*[- ]?\s*gal(?:lon)?\b|1\/2\s*gal/i, amount: 0.5, unit: "gal" },
  { re: /half\s*[- ]?\s*(?:liter|litre)/i, amount: 500, unit: "ml" },
  { re: /half\s*[- ]?\s*doz(?:en)?\b|1\/2\s*doz(?:en)?\b/i, amount: 6, unit: "count" },
  { re: /\bdozen\b/i, amount: 12, unit: "count" },
];

/** "1.89 L" for display, with the amount trimmed of trailing zeros. */
function sizeText(amount, unit) {
  // `String` already drops trailing zeros for both cases — 2 prints as "2" and
  // 1.5 as "1.5" — so the integer branch this once had was the same expression
  // written twice, and read as though it did something.
  const n = String(Math.round(amount * 100) / 100);
  if (unit === "count") return `${n} count`;
  if (unit === "dozen") return `${n} dozen`;
  return `${n} ${unit === "l" ? "L" : unit}`;
}

/**
 * A printed package size out of free text, or null when there is not one.
 *
 * Returns `{ amount, unit, text }` with `unit` canonical and `text` ready to
 * show on a pantry row. Multipacks keep their arithmetic — "2 x 500 ml" is a
 * litre of milk however it is bundled — but the text preserves the bundling,
 * because "2 × 500 ml" is what the shopper will recognise on the shelf.
 */
export function parseSize(raw) {
  if (typeof raw === "number" && Number.isFinite(raw) && raw > 0) {
    return { amount: raw, unit: "count", text: sizeText(raw, "count") };
  }
  if (typeof raw !== "string") return null;
  // Labels punctuate their units — "12 FL. OZ.", "NET WT. 15 OZ." — so a
  // period after a letter is spelling, not syntax, and goes. A period after a
  // digit is a decimal and stays. Likewise "1,000 g": a comma followed by
  // exactly three digits is a thousands separator, where "1,5 l" keeps its
  // European decimal comma.
  const text = raw
    .replace(/(?<=[a-z])\./gi, "")
    .replace(/(\d),(?=\d{3}(?!\d))/g, "$1")
    .trim();
  if (!text || text.length > 60) return null;

  // "2 dozen" is 24 count, and it must be read before the word table's bare
  // "dozen" flattens it to 12. The lookbehind excludes "/" so "1/2 dozen"
  // falls through to the half-dozen word size instead of reading as 2 dozen.
  const dozens = text.match(/(?<![\d./])(\d+)\s*(?:dozen|doz)\b/i);
  if (dozens) {
    const n = Number(dozens[1]);
    if (n > 0 && n <= 20) {
      return { amount: n * 12, unit: "count", text: sizeText(n * 12, "count") };
    }
  }

  // Word sizes precede the digit patterns — "half gallon" has no digits at all.
  // Table order is match order: "half dozen" sits above bare "dozen".
  for (const word of WORD_SIZES) {
    if (word.re.test(text)) {
      const t = word.unit === "gal" && word.amount === 0.5 ? "half gallon" : sizeText(word.amount, word.unit);
      return { amount: word.amount, unit: word.unit, text: t };
    }
  }

  const multi = text.match(MULTIPACK_RE);
  if (multi) {
    const packs = Number(multi[1]);
    const each = Number(multi[2].replace(",", "."));
    const unit = UNIT_ALIASES.get(multi[3].toLowerCase().replace(/\s+/g, " ").trim());
    if (packs > 0 && packs <= 60 && each > 0 && unit) {
      return {
        amount: Math.round(packs * each * 100) / 100,
        unit,
        text: `${packs} × ${sizeText(each, unit).replace(/^1 count$/, "1")}`,
      };
    }
  }

  const match = text.match(SIZE_RE);
  if (!match) return null;
  const amount = Number(match[1].replace(",", "."));
  const unit = UNIT_ALIASES.get(match[2].toLowerCase().replace(/\s+/g, " ").trim());
  if (!Number.isFinite(amount) || amount <= 0 || amount > 100000 || !unit) return null;
  return { amount, unit, text: sizeText(amount, unit) };
}

// ---- stores ----------------------------------------------------------------

/**
 * Grocery chains the sizing logic knows, worldwide.
 *
 * `system` is what the chain prints on its shelves, which matters more than
 * the country the phone is in — a Costco in Japan still sells the 2.84 L
 * twin-pack. `profile` scales the proposed sizes: "club" chains sell bulk,
 * "discount" chains sell mid-size private label, "standard" is everything else.
 */
const STORE_CHAINS = [
  { key: "costco", label: "Costco", names: ["costco"], country: "US", system: "imperial", profile: "club" },
  { key: "sams", label: "Sam's Club", names: ["sam's club", "sams club"], country: "US", system: "imperial", profile: "club" },
  { key: "bjs", label: "BJ's", names: ["bj's", "bjs wholesale"], country: "US", system: "imperial", profile: "club" },
  { key: "walmart", label: "Walmart", names: ["walmart", "wal-mart"], country: "US", system: "imperial", profile: "standard" },
  { key: "target", label: "Target", names: ["target"], country: "US", system: "imperial", profile: "standard" },
  { key: "kroger", label: "Kroger", names: ["kroger", "ralphs", "fred meyer", "king soopers"], country: "US", system: "imperial", profile: "standard" },
  { key: "safeway", label: "Safeway", names: ["safeway", "albertsons", "vons"], country: "US", system: "imperial", profile: "standard" },
  { key: "publix", label: "Publix", names: ["publix"], country: "US", system: "imperial", profile: "standard" },
  { key: "heb", label: "H-E-B", names: ["h-e-b", "heb"], country: "US", system: "imperial", profile: "standard" },
  { key: "wholefoods", label: "Whole Foods", names: ["whole foods"], country: "US", system: "imperial", profile: "standard" },
  { key: "traderjoes", label: "Trader Joe's", names: ["trader joe's", "trader joes"], country: "US", system: "imperial", profile: "discount" },
  { key: "aldi", label: "Aldi", names: ["aldi"], country: "US", system: "imperial", profile: "discount" },
  { key: "lidl", label: "Lidl", names: ["lidl"], country: "DE", system: "metric", profile: "discount" },
  { key: "wegmans", label: "Wegmans", names: ["wegmans"], country: "US", system: "imperial", profile: "standard" },
  { key: "meijer", label: "Meijer", names: ["meijer"], country: "US", system: "imperial", profile: "standard" },
  { key: "tesco", label: "Tesco", names: ["tesco"], country: "GB", system: "metric", profile: "standard" },
  { key: "sainsburys", label: "Sainsbury's", names: ["sainsbury's", "sainsburys"], country: "GB", system: "metric", profile: "standard" },
  { key: "asda", label: "Asda", names: ["asda"], country: "GB", system: "metric", profile: "standard" },
  { key: "morrisons", label: "Morrisons", names: ["morrisons"], country: "GB", system: "metric", profile: "standard" },
  { key: "waitrose", label: "Waitrose", names: ["waitrose"], country: "GB", system: "metric", profile: "standard" },
  { key: "carrefour", label: "Carrefour", names: ["carrefour"], country: "FR", system: "metric", profile: "standard" },
  { key: "auchan", label: "Auchan", names: ["auchan"], country: "FR", system: "metric", profile: "standard" },
  { key: "edeka", label: "Edeka", names: ["edeka"], country: "DE", system: "metric", profile: "standard" },
  { key: "rewe", label: "REWE", names: ["rewe"], country: "DE", system: "metric", profile: "standard" },
  { key: "mercadona", label: "Mercadona", names: ["mercadona"], country: "ES", system: "metric", profile: "standard" },
  { key: "loblaws", label: "Loblaws", names: ["loblaws", "no frills", "real canadian superstore"], country: "CA", system: "metric", profile: "standard" },
  { key: "sobeys", label: "Sobeys", names: ["sobeys"], country: "CA", system: "metric", profile: "standard" },
  { key: "woolworths", label: "Woolworths", names: ["woolworths"], country: "AU", system: "metric", profile: "standard" },
  { key: "coles", label: "Coles", names: ["coles"], country: "AU", system: "metric", profile: "standard" },
  { key: "countdown", label: "Countdown", names: ["countdown"], country: "NZ", system: "metric", profile: "standard" },
  { key: "dmart", label: "DMart", names: ["d-mart", "dmart"], country: "IN", system: "metric", profile: "standard" },
  { key: "bigbazaar", label: "Big Bazaar", names: ["big bazaar"], country: "IN", system: "metric", profile: "standard" },
];

/**
 * The chain behind whatever the user typed or a receipt header said —
 * "COSTCO WHSE #1021" and "my local Costco" both land on the same row.
 * Null when the store is unknown, which downgrades sizing to country defaults
 * rather than failing it.
 */
export function resolveStoreChain(store) {
  if (typeof store !== "string") return null;
  const needle = store.toLowerCase().trim();
  if (!needle) return null;
  for (const chain of STORE_CHAINS) {
    if (chain.names.some((name) => wordMatch(needle, name))) return chain;
  }
  return null;
}

/**
 * Whole-word containment: "HEB #612" names the chain, "The Hebrew Market"
 * does not — a bare `includes` fired the short keys ("heb", "aldi", "coles")
 * inside unrelated words. The characters either side of the match must not be
 * letters or digits; punctuation and edges are fine, which is what keeps
 * "sam's club #4711" and "wal-mart" matching.
 */
function wordMatch(haystack, name) {
  let from = 0;
  for (;;) {
    const at = haystack.indexOf(name, from);
    if (at < 0) return false;
    const before = at === 0 ? "" : haystack[at - 1];
    const after = at + name.length >= haystack.length ? "" : haystack[at + name.length];
    if (!/[a-z0-9]/.test(before) && !/[a-z0-9]/.test(after)) return true;
    from = at + 1;
  }
}

/** The measurement system groceries are labelled in for a country code. */
export function measurementSystem(country) {
  // The US is the one grocery market that genuinely shelves in customary
  // units. (Liberia and Myanmar are nominally non-metric but their retail
  // shelves are metric in practice.)
  return country === "US" ? "imperial" : "metric";
}

// ---- size catalogue --------------------------------------------------------

/**
 * The sizes a product is actually sold in, by keyword.
 *
 * Two lists per row — what an imperial (US) shelf carries and what a metric
 * one does — plus an optional `club` override for bulk warehouses. First
 * matching row wins, and rows are ordered so "peanut butter" is matched
 * before "butter". Options are ordered most-common-first because the first
 * one becomes the one-tap default in the app.
 */
const SIZE_CATALOG = [
  { match: ["peanut butter", "almond butter", "nutella", "hazelnut spread"],
    imperial: ["16 oz", "28 oz", "40 oz"], metric: ["350 g", "500 g", "1 kg"], club: ["40 oz", "2 × 40 oz"] },
  { match: ["olive oil", "vegetable oil", "canola oil", "sunflower oil", "avocado oil", "sesame oil", "cooking oil"],
    imperial: ["500 ml", "750 ml", "1 L", "3 L"], metric: ["500 ml", "750 ml", "1 L", "5 L"], club: ["2 L", "3 L"] },
  { match: ["milk", "oat milk", "almond milk", "soy milk"],
    imperial: ["1 qt", "half gallon", "1 gal"], metric: ["500 ml", "1 L", "2 L"], club: ["1 gal", "2 × 1 gal"] },
  { match: ["cream", "half and half", "creamer"],
    imperial: ["1 pt", "1 qt"], metric: ["250 ml", "500 ml"] },
  { match: ["yogurt", "yoghurt", "skyr", "kefir"],
    imperial: ["5.3 oz", "32 oz"], metric: ["150 g", "500 g", "1 kg"], club: ["32 oz", "48 oz"] },
  { match: ["butter", "margarine", "ghee"],
    imperial: ["8 oz", "16 oz"], metric: ["250 g", "500 g"], club: ["2 lb"] },
  { match: ["cheese", "cheddar", "mozzarella", "parmesan"],
    imperial: ["8 oz", "16 oz", "2 lb"], metric: ["200 g", "400 g", "1 kg"], club: ["2 lb"] },
  { match: ["egg"],
    imperial: ["6 count", "12 count", "18 count"], metric: ["6 count", "10 count", "12 count"], club: ["24 count", "5 dozen"] },
  { match: ["orange juice", "apple juice", "juice", "lemonade"],
    imperial: ["52 fl oz", "64 fl oz", "89 fl oz"], metric: ["1 L", "1.5 L", "2 L"], club: ["2 × 1.89 L"] },
  { match: ["soda", "cola", "sparkling water", "soft drink"],
    imperial: ["12 fl oz", "2 L", "12 × 12 fl oz"], metric: ["330 ml", "1.5 L", "2 L"], club: ["24 × 12 fl oz", "36 × 330 ml"] },
  { match: ["water", "spring water", "mineral water"],
    imperial: ["16.9 fl oz", "1 gal", "24 × 16.9 fl oz"], metric: ["500 ml", "1.5 L", "5 L"], club: ["40 × 16.9 fl oz"] },
  { match: ["coffee", "espresso", "ground coffee", "coffee beans"],
    imperial: ["12 oz", "2 lb"], metric: ["250 g", "500 g", "1 kg"], club: ["2.5 lb", "3 lb"] },
  { match: ["tea", "tea bags", "green tea"],
    imperial: ["20 count", "100 count"], metric: ["20 count", "40 count", "80 count"], club: ["100 count", "312 count"] },
  { match: ["flour", "all purpose flour", "bread flour"],
    imperial: ["2 lb", "5 lb", "10 lb"], metric: ["500 g", "1 kg", "2 kg"], club: ["25 lb"] },
  { match: ["sugar", "brown sugar", "cane sugar"],
    imperial: ["2 lb", "4 lb", "10 lb"], metric: ["500 g", "1 kg", "2 kg"], club: ["10 lb", "25 lb"] },
  { match: ["rice", "basmati", "jasmine rice"],
    imperial: ["2 lb", "5 lb", "20 lb"], metric: ["1 kg", "2 kg", "5 kg"], club: ["25 lb", "50 lb"] },
  { match: ["pasta", "spaghetti", "penne", "macaroni", "noodle"],
    imperial: ["16 oz", "32 oz"], metric: ["500 g", "1 kg"], club: ["6 × 16 oz"] },
  { match: ["cereal", "granola", "oats", "oatmeal", "muesli"],
    imperial: ["12 oz", "18 oz", "42 oz"], metric: ["375 g", "500 g", "1 kg"], club: ["2 × 29 oz"] },
  { match: ["bread", "loaf", "baguette", "sourdough"],
    imperial: ["20 oz", "24 oz"], metric: ["400 g", "800 g"] },
  { match: ["ketchup", "mustard", "mayonnaise", "mayo", "sriracha", "hot sauce", "bbq sauce"],
    imperial: ["14 oz", "20 oz", "32 oz"], metric: ["300 ml", "500 ml", "875 ml"], club: ["44 oz", "2 × 32 oz"] },
  { match: ["jam", "jelly", "preserves", "honey", "maple syrup"],
    imperial: ["12 oz", "18 oz", "32 oz"], metric: ["250 g", "370 g", "500 g"], club: ["32 oz", "42 oz"] },
  { match: ["canned beans", "black beans", "chickpeas", "kidney beans", "baked beans"],
    imperial: ["15 oz", "15.5 oz"], metric: ["400 g", "425 g"], club: ["8 × 15 oz"] },
  { match: ["canned tomatoes", "tomato sauce", "tomato paste", "passata", "marinara"],
    imperial: ["6 oz", "15 oz", "28 oz"], metric: ["200 g", "400 g", "700 g"] },
  { match: ["tuna", "canned tuna", "salmon", "canned salmon", "sardines"],
    imperial: ["5 oz", "12 oz"], metric: ["120 g", "160 g", "200 g"], club: ["8 × 5 oz"] },
  { match: ["broth", "stock", "chicken broth", "beef broth", "bouillon"],
    imperial: ["14.5 fl oz", "32 fl oz"], metric: ["500 ml", "1 L"], club: ["6 × 32 fl oz"] },
  { match: ["soup"],
    imperial: ["10.5 oz", "18.8 oz"], metric: ["300 g", "400 g", "500 ml"] },
  { match: ["chicken breast", "chicken thigh", "chicken", "ground beef", "beef", "pork", "turkey", "steak", "mince"],
    imperial: ["1 lb", "2 lb", "3 lb"], metric: ["500 g", "1 kg", "2 kg"], club: ["6 lb", "10 lb"] },
  { match: ["bacon", "sausage", "ham", "salami", "prosciutto", "deli"],
    imperial: ["8 oz", "12 oz", "16 oz"], metric: ["100 g", "200 g", "400 g"], club: ["3 lb"] },
  { match: ["salt", "sea salt", "kosher salt"],
    imperial: ["26 oz", "3 lb"], metric: ["500 g", "750 g", "1 kg"] },
  { match: ["pepper", "black pepper", "paprika", "cumin", "cinnamon", "oregano", "spice", "seasoning"],
    imperial: ["1 oz", "2 oz", "4 oz"], metric: ["30 g", "50 g", "100 g"] },
  { match: ["chips", "crisps", "tortilla chips", "crackers", "pretzels", "popcorn"],
    imperial: ["8 oz", "13 oz"], metric: ["150 g", "200 g", "300 g"], club: ["28 oz", "2 lb"] },
  { match: ["chocolate", "candy", "cookies", "biscuits"],
    imperial: ["4 oz", "12 oz"], metric: ["100 g", "200 g", "300 g"], club: ["2 lb"] },
  { match: ["ice cream", "gelato", "sorbet"],
    imperial: ["1 pt", "1.5 qt"], metric: ["500 ml", "1 L", "2 L"] },
  { match: ["frozen"],
    imperial: ["10 oz", "16 oz", "32 oz"], metric: ["300 g", "500 g", "1 kg"], club: ["4 lb", "5 lb"] },
  { match: ["wine", "prosecco", "champagne"],
    imperial: ["750 ml"], metric: ["750 ml"] },
  { match: ["beer", "lager", "ale", "ipa"],
    imperial: ["6 × 12 fl oz", "12 × 12 fl oz"], metric: ["6 × 330 ml", "4 × 440 ml"], club: ["24 × 12 fl oz"] },
];

/** Fallback options by container word when no catalogue row matches. */
const UNIT_FALLBACK = {
  bottle: { imperial: ["16.9 fl oz", "1 L", "2 L"], metric: ["500 ml", "1 L", "2 L"] },
  jar: { imperial: ["12 oz", "16 oz", "24 oz"], metric: ["250 g", "400 g", "700 g"] },
  can: { imperial: ["12 fl oz", "15 oz"], metric: ["330 ml", "400 g"] },
  carton: { imperial: ["1 qt", "half gallon"], metric: ["500 ml", "1 L"] },
  bag: { imperial: ["12 oz", "1 lb", "2 lb"], metric: ["300 g", "500 g", "1 kg"] },
  box: { imperial: ["12 oz", "16 oz"], metric: ["350 g", "500 g"] },
  tub: { imperial: ["8 oz", "16 oz", "32 oz"], metric: ["250 g", "500 g", "1 kg"] },
  pack: { imperial: ["6 count", "12 count"], metric: ["4 count", "6 count", "10 count"] },
  // Same shelf as "pack" — the scanner's unit list treats them as distinct
  // words, and a "packet" of yeast deserves the same question a "pack" gets.
  packet: { imperial: ["6 count", "12 count"], metric: ["4 count", "6 count", "10 count"] },
};

/** Produce sold loose has no package size; asking for one is noise. */
const LOOSE_PRODUCE = new Set([
  "banana", "bananas", "apple", "apples", "orange", "oranges", "lemon", "lemons",
  "lime", "limes", "onion", "onions", "garlic", "potato", "potatoes", "tomato",
  "tomatoes", "avocado", "avocados", "broccoli", "cauliflower", "carrot", "carrots",
  "cucumber", "zucchini", "courgette", "pepper", "bell pepper", "peppers", "ginger",
  "lettuce", "spinach", "kale", "celery", "mushroom", "mushrooms", "cabbage",
  "corn", "eggplant", "aubergine", "pear", "pears", "peach", "peaches", "plum",
  "mango", "pineapple", "melon", "watermelon", "grapes", "cilantro", "coriander",
  "parsley", "basil", "mint", "scallions", "green onions", "leek", "leeks",
]);

/**
 * The package sizes worth offering for a product the model could not read a
 * size from. Empty for loose produce — a banana does not have a net-weight
 * label, and asking the user to confirm one would read as a bug.
 *
 * `chain` (from `resolveStoreChain`) beats `country` when both are present:
 * the store the user actually shops at knows more about its shelf than the
 * country the request came from.
 */
export function sizeOptionsFor(name, unit, chain, country) {
  const n = typeof name === "string" ? name.toLowerCase().trim() : "";
  if (!n) return [];
  if (LOOSE_PRODUCE.has(n)) return [];

  const system = chain ? chain.system : measurementSystem(country);
  const club = chain && chain.profile === "club";

  // Best keyword across the whole catalogue, not first row to contain one —
  // first-row-wins sent "ice cream" to the half-and-half row and "chicken
  // noodle soup" to pasta. Tiers: an exact keyword beats a keyword the name
  // ends with (the head noun of an English compound — "cream CHEESE" is
  // cheese), which beats a keyword buried anywhere inside. Longer keywords
  // beat shorter within a tier, catalogue order breaks the remaining ties.
  let best = null;
  for (const row of SIZE_CATALOG) {
    for (const m of row.match) {
      const tier = n === m ? 0 : n.endsWith(" " + m) ? 1 : n.includes(m) ? 2 : -1;
      if (tier < 0) continue;
      if (!best || tier < best.tier || (tier === best.tier && m.length > best.len)) {
        best = { row, tier, len: m.length };
      }
    }
  }
  if (best) {
    const row = best.row;
    const base = row[system] || row.metric;
    // Club stores still shelve the standard sizes' upper end; lead with the
    // bulk sizes but keep the largest standard one reachable.
    if (club && row.club) {
      const merged = [...row.club, ...base.slice(-1).filter((s) => !row.club.includes(s))];
      return merged.slice(0, 4);
    }
    return base.slice(0, 4);
  }

  const fallback = UNIT_FALLBACK[typeof unit === "string" ? unit.toLowerCase() : ""];
  if (fallback) return (fallback[system] || fallback.metric).slice(0, 4);
  return [];
}

/**
 * One line of store context for the vision prompt, or empty.
 *
 * Telling the model the shelf is a Costco shelf measurably changes what it
 * reads a blurry "1.89" as — but the sentence has to be short, because every
 * prompt token is latency on a scan the user is standing there watching.
 */
export function storePromptHint(store, chain, country) {
  const parts = [];
  if (store) {
    parts.push(`The shopper buys at ${store}; prefer brands and package sizes that store carries when a label is ambiguous.`);
    if (chain && chain.profile === "club") {
      parts.push("It is a bulk warehouse club, so multi-packs and oversized packages are the norm.");
    }
  }
  const system = chain ? chain.system : measurementSystem(country);
  parts.push(
    system === "imperial"
      ? "Package sizes are printed in US units (oz, fl oz, lb, gallons)."
      : "Package sizes are printed in metric units (g, kg, ml, L)."
  );
  return parts.join(" ");
}
