/**
 * The grocery database: a category tree, canonical items, and the real
 * packages those items appear as.
 *
 * Three tables, and the split between them is the whole design:
 *
 *   grocery_categories   the tree. Aisle -> section.
 *   grocery_items        what a shopper *calls* the food. "whole milk".
 *                        Thousands of rows, each with a vector.
 *   grocery_products     what is actually on the shelf. "Horizon Organic
 *                        Whole Milk, 1 gal", with its GTIN and its brand.
 *                        Hundreds of thousands of rows, no vector.
 *
 * The pantry stores items. The scanner matches products. That split is
 * what lets both halves be fast: brute-force cosine over a few thousand
 * item vectors runs in a few milliseconds inside a Worker, and it would
 * not over 300k products — while brand and size matching *needs* the
 * products, because "Horizon" and "1 gal" only exist there.
 *
 * Matching a label runs cheapest-first and stops as soon as it is sure:
 *
 *   1. cache        this exact label text was matched before
 *   2. GTIN         the scanner read a barcode number off the package
 *   3. products     FTS over brand + product name
 *   4. items        FTS over the canonical name and its keywords
 *   5. vector       cosine against the item embeddings
 *
 * Steps 1-4 are free. Step 5 costs one embedding call, so it only runs
 * when the lexical stages came back weak or empty.
 *
 * Endpoints:
 *   GET  /v2/grocery/categories                 the tree
 *   GET  /v2/grocery/items?q=&category=&limit=  search or browse the items
 *   GET  /v2/grocery/items/:id                  one item and its top products
 *   POST /v2/grocery/match { labels: [...] }    label text -> items
 *   GET  /v2/grocery/product?gtin=              one package by barcode
 */

import {
  blobToVector,
  canonicalGTIN,
  cosine,
  ftsQuery,
  intParam,
  normalizeText,
  notFound,
  now,
  readJSON,
  tokens,
  vectorToBlob,
} from "./util.js";

/**
 * The embedding model.
 *
 * bge-small rather than bge-base: 384 dimensions against 768, which halves
 * the BLOB column and the cosine loop for a difference in retrieval
 * quality that does not show up on strings this short. The offline script
 * (scripts/build_grocery_embeddings.py) must use the same model — a
 * vector from one model compared against another's is noise, not a worse
 * answer, so `embedding_dims` is checked before any comparison.
 */
export const EMBED_MODEL = "@cf/baai/bge-small-en-v1.5";
export const EMBED_DIMS = 384;

/**
 * Confidence at which the lexical stages are trusted outright and the
 * embedding call is skipped.
 *
 * 0.72 is where a match is carrying a brand or a full product-name
 * overlap rather than one shared common word. Below it, "milk" would
 * confidently resolve to whichever milk product happens to sort first.
 */
const LEXICAL_CONFIDENT = 0.72;

/** Below this nothing is returned at all: a wrong item is worse than none. */
const MATCH_FLOOR = 0.42;

const CANDIDATES = 25;

// ---------------------------------------------------------------------
// Item vector cache
// ---------------------------------------------------------------------

/**
 * Every item vector, loaded once per isolate.
 *
 * A few thousand rows at 384 floats is a few megabytes — small enough to
 * hold, and the alternative is reading the whole table on every scan.
 * Loaded lazily so a request that never needs the vector stage never pays
 * for it.
 */
let vectorCache = null;
let vectorCacheAt = 0;
const VECTOR_CACHE_TTL = 900;

async function itemVectors(env) {
  if (vectorCache && now() - vectorCacheAt < VECTOR_CACHE_TTL) return vectorCache;
  const result = await env.DB.prepare(
    `SELECT id, name, aisle, embedding, embedding_dims FROM grocery_items
      WHERE embedding IS NOT NULL AND embedding_dims = ?`,
  )
    .bind(EMBED_DIMS)
    .all();
  const rows = [];
  for (const row of result.results || []) {
    const vector = blobToVector(row.embedding);
    if (vector && vector.length === EMBED_DIMS) {
      rows.push({ id: row.id, name: row.name, aisle: row.aisle, vector });
    }
  }
  vectorCache = rows;
  vectorCacheAt = now();
  return rows;
}

export function invalidateVectorCache() {
  vectorCache = null;
}

async function embed(env, text) {
  if (!env.AI) return null;
  try {
    const result = await env.AI.run(EMBED_MODEL, { text: [text] });
    const vector = result?.data?.[0];
    if (Array.isArray(vector) && vector.length === EMBED_DIMS) return Float32Array.from(vector);
    console.warn("embedding returned unexpected shape", vector?.length);
  } catch (error) {
    // A spent Workers AI quota must degrade the match, not fail the scan.
    console.warn("embedding failed:", error.message);
  }
  return null;
}

/**
 * Fill in the item vectors, using this Worker's own AI binding.
 *
 * scripts/build_grocery_embeddings.py does the same job from a laptop, but
 * it needs a CLOUDFLARE_API_TOKEN with Workers AI on it. The Worker already
 * holds an `AI` binding and needs no token at all, which is the same reason
 * scanning runs here rather than on the phone.
 *
 * Resumable rather than one long call: a Worker has a CPU budget and 671
 * items is several inference round trips. Each call takes the next batch
 * that still has no vector, so the caller simply POSTs again until
 * `remaining` reaches zero, and a run that dies half way through has still
 * banked everything it embedded.
 *
 * A rebuild cannot resume off the table — a re-embedded row still holds a
 * vector, so "which rows are done" is invisible in SQL. It carries an id
 * cursor instead: each response's `nextAfter` goes back in as `?after=`,
 * and `remaining` counts the rows past the cursor, so the same
 * POST-until-zero loop covers both modes. Without the cursor a rebuild
 * re-embedded the same first batch on every call and reported itself done.
 *
 * The embedding text is `name. section. keywords` — the same string the
 * Python script builds, because two different strings through the same
 * model are two different vectors and the catalogue would quietly stop
 * matching.
 */
export async function embedItems(env, { batch = 100, batches = 3, rebuild = false, after = 0 } = {}) {
  if (!env.AI) return { embedded: 0, remaining: null, error: "no AI binding" };
  let embedded = 0;
  let failed = 0;
  let cursor = rebuild ? Math.max(0, after) : 0;

  for (let round = 0; round < batches; round++) {
    const due = await env.DB.prepare(
      `SELECT i.id, i.name, i.keywords, COALESCE(c.title, '') AS section
         FROM grocery_items i
         LEFT JOIN grocery_categories c ON c.id = i.category_id
        WHERE ${rebuild ? "i.id > ?" : "i.embedding IS NULL OR i.embedding_dims <> ?"}
        ORDER BY i.id LIMIT ?`,
    )
      .bind(...(rebuild ? [cursor, batch] : [EMBED_DIMS, batch]))
      .all();
    const rows = due.results || [];
    if (!rows.length) break;

    const texts = rows.map((row) =>
      `${row.name}. ${row.section}. ${String(row.keywords || "").replace(/,/g, ", ")}`.slice(0, 512),
    );
    let vectors = null;
    try {
      const result = await env.AI.run(EMBED_MODEL, { text: texts });
      vectors = result?.data;
    } catch (error) {
      // A spent quota stops the run rather than failing it: what has been
      // written stays written and the next call picks up where this left off.
      return { embedded, failed, remaining: null, stopped: error.message, nextAfter: rebuild ? cursor : null };
    }
    if (!Array.isArray(vectors) || vectors.length !== rows.length) {
      return { embedded, failed, remaining: null, stopped: "unexpected embedding shape", nextAfter: rebuild ? cursor : null };
    }

    const writes = [];
    for (const [index, row] of rows.entries()) {
      const vector = vectors[index];
      if (!Array.isArray(vector) || vector.length !== EMBED_DIMS) {
        failed++;
        continue;
      }
      writes.push(
        env.DB.prepare(
          "UPDATE grocery_items SET embedding = ?, embedding_dims = ? WHERE id = ?",
        ).bind(vectorToBlob(vector), EMBED_DIMS, row.id),
      );
    }
    if (writes.length) await env.DB.batch(writes);
    embedded += writes.length;
    // The cursor moves only after the round's writes land, so a stopped
    // round is retried from its own start rather than skipped.
    if (rebuild) cursor = rows[rows.length - 1].id;
  }

  const left = rebuild
    ? await env.DB.prepare("SELECT COUNT(*) AS n FROM grocery_items WHERE id > ?").bind(cursor).first()
    : await env.DB.prepare(
        "SELECT COUNT(*) AS n FROM grocery_items WHERE embedding IS NULL OR embedding_dims <> ?",
      )
        .bind(EMBED_DIMS)
        .first();
  invalidateVectorCache();
  const remaining = left?.n ?? null;
  return rebuild
    ? { embedded, failed, remaining, nextAfter: remaining ? cursor : null }
    : { embedded, failed, remaining };
}

// ---------------------------------------------------------------------
// Lexical scoring
// ---------------------------------------------------------------------

/**
 * Words that appear on nearly every package and carry no identity.
 *
 * Left in the stored text (they are part of the product's real name) but
 * discounted when scoring, so "organic whole milk" does not match
 * "organic tomato passata" on the strength of "organic".
 */
const NOISE = new Set([
  "organic", "natural", "original", "classic", "premium", "fresh", "new", "value",
  "great", "brand", "the", "and", "with", "free", "of", "no", "all", "pure", "real",
  "net", "wt", "oz", "fl", "ml", "kg", "lb", "lbs", "g", "l", "ct", "pack", "count",
  "gal", "gallon", "qt", "quart", "pt", "pint", "litre", "liter", "cl", "mg", "pcs",
]);

/**
 * How well a candidate's text matches the label, 0 to 1.
 *
 * Coverage of the *label*'s meaningful words, not of the candidate's: a
 * label reading "horizon whole milk" should match "Horizon Organic Whole
 * Milk" highly even though the candidate has a word the label does not.
 * The reverse — scoring by candidate coverage — makes every short generic
 * product beat every specific one.
 */
export function lexicalScore(labelTokens, candidateText) {
  const candidate = new Set(tokens(candidateText));
  if (!candidate.size || !labelTokens.length) return 0;

  let signalTotal = 0;
  let signalHits = 0;
  let noiseTotal = 0;
  let noiseHits = 0;
  for (const token of labelTokens) {
    if (NOISE.has(token)) {
      noiseTotal++;
      if (candidate.has(token)) noiseHits++;
    } else {
      signalTotal++;
      if (candidate.has(token)) signalHits++;
    }
  }

  // A label made entirely of noise words carries no identity. Scoring it
  // on coverage alone gave "ORGANIC" a 0.91 against every organic product
  // in the catalogue, which is a confident match to an arbitrary one.
  let score;
  if (signalTotal === 0) {
    score = 0.3 * (noiseTotal ? noiseHits / noiseTotal : 0);
  } else {
    score = signalHits / signalTotal;
    // Matching noise words too is weak corroboration, never the basis.
    if (noiseTotal) score += 0.05 * (noiseHits / noiseTotal);
  }

  // A small penalty for a candidate carrying a lot the label did not, so
  // between two equally-covering matches the tighter one wins.
  const extra = [...candidate].filter((t) => !labelTokens.includes(t) && !NOISE.has(t)).length;
  return Math.max(0, Math.min(1, score) - Math.min(0.2, extra * 0.03));
}

/**
 * A GTIN read off a package: 8, 12, 13 or 14 digits.
 *
 * Two accepted forms, and the second one is why this is not a one-liner.
 * Either the text contains a run of exactly that many digits, or the text
 * *is* a barcode with the group spacing printed under it ("0 12345 67890
 * 5"). Anything else is left alone: "NET WT 12 OZ" also strips to digits,
 * and gluing unrelated numbers together produces a barcode that looks
 * plausible and belongs to a different product.
 */
const GTIN_LENGTHS = [14, 13, 12, 8];
const GTIN_RUNS = GTIN_LENGTHS.map((n) => [n, new RegExp(`(?<!\\d)\\d{${n}}(?!\\d)`)]);

export function extractGTIN(text) {
  const source = String(text || "");
  for (const [, pattern] of GTIN_RUNS) {
    const match = pattern.exec(source);
    if (match) return match[0];
  }
  // Digits and separators only — no letters, no other words.
  if (!/^[\d\s-]+$/.test(source.trim())) return null;
  const digits = source.replace(/[^0-9]/g, "");
  return GTIN_LENGTHS.includes(digits.length) ? digits : null;
}

// ---------------------------------------------------------------------
// The matcher
// ---------------------------------------------------------------------

async function cachedMatch(env, label) {
  const row = await env.DB.prepare(
    `SELECT item_id, gtin, confidence, method FROM label_matches WHERE label = ?`,
  )
    .bind(label)
    .first();
  if (!row || !row.item_id) return null;
  await env.DB.prepare(`UPDATE label_matches SET hits = hits + 1, updated_at = ? WHERE label = ?`)
    .bind(now(), label)
    .run();
  return { itemId: row.item_id, gtin: row.gtin, confidence: row.confidence, method: "cache" };
}

async function rememberMatch(env, label, match) {
  if (!match?.itemId) return;
  await env.DB.prepare(
    `INSERT INTO label_matches (label, item_id, gtin, confidence, method, hits, updated_at)
     VALUES (?, ?, ?, ?, ?, 1, ?)
     ON CONFLICT (label) DO UPDATE SET
       item_id = excluded.item_id, gtin = excluded.gtin,
       confidence = excluded.confidence, method = excluded.method,
       hits = label_matches.hits + 1, updated_at = excluded.updated_at`,
  )
    .bind(label, match.itemId, match.gtin || null, match.confidence, match.method, now())
    .run();
}

/**
 * The manufacturer's own row for a barcode, when Open Food Facts has none.
 *
 * `usda_foods` is loaded by scripts/load_usda_branded.py and may simply not
 * exist — the table is additive and a deployment that never loads it should
 * behave exactly as it did before. So a missing table is a miss, not a 500.
 */
async function usdaByGTIN(env, gtin13) {
  if (!gtin13) return null;
  // Its own database when there is one. A D1 database is capped at 500 MB on
  // the free plan and the recipes, the OFF catalogue and this come to about
  // 550 MB together, so `usda_foods` was moved out rather than trimmed. The
  // fallback to DB is not politeness: the tests run against one database,
  // and so does any deployment that has not added the second binding.
  const db = env.USDA_DB || env.DB;
  try {
    return await db.prepare(
      `SELECT gtin, gtin13, item_id, brand, description, ingredients,
              serving_size, serving_size_unit, household_serving
         FROM usda_foods WHERE gtin13 = ?`,
    )
      .bind(gtin13)
      .first();
  } catch (error) {
    console.warn("usda_foods unavailable:", error.message);
    return null;
  }
}

async function matchByGTIN(env, gtin) {
  if (!gtin) return null;
  // Both forms of the same barcode. Open Food Facts stores a US product as a
  // zero-padded 13-digit EAN and a scanner reads the 12 digits printed on
  // the package, and `gtin = ?` on one of those never finds the other.
  const canonical = canonicalGTIN(gtin);
  const row = await env.DB.prepare(
    `SELECT gtin, item_id, brand, product_name, size_amount, size_unit, size_text, image_url
       FROM grocery_products WHERE gtin = ? OR gtin = ? LIMIT 1`,
  )
    .bind(gtin, canonical)
    .first();
  if (row?.item_id) {
    return {
      itemId: row.item_id,
      gtin: row.gtin,
      // A barcode is an identifier, not a guess. The only reason this is not
      // 1.0 is that the *reading* of it could be wrong.
      confidence: 0.98,
      method: "gtin",
      product: row,
    };
  }

  // Only then the manufacturer's own data. It is preferred second rather
  // than first because it has no photograph — a scan that matches here gets
  // the right item and the right words but nothing to show for it, which is
  // a worse row than the OFF one when both exist.
  const usda = await usdaByGTIN(env, canonical);
  if (!usda?.item_id) return null;
  return {
    itemId: usda.item_id,
    gtin: usda.gtin || usda.gtin13,
    confidence: 0.98,
    method: "gtin-usda",
    product: {
      gtin: usda.gtin || usda.gtin13,
      item_id: usda.item_id,
      brand: usda.brand,
      product_name: usda.description,
      size_amount: null,
      size_unit: "",
      size_text: "",
      image_url: null,
    },
  };
}

async function ftsCandidates(env, table, match, limit) {
  if (!match) return [];
  try {
    const sql =
      table === "products"
        ? `SELECT p.gtin, p.item_id, p.brand, p.product_name, p.normalized, p.size_amount,
                  p.size_unit, p.size_text, p.image_url, p.popularity
             FROM grocery_products_fts f JOIN grocery_products p ON p.gtin = f.gtin
            WHERE grocery_products_fts MATCH ? AND p.item_id IS NOT NULL
            ORDER BY bm25(grocery_products_fts) ASC LIMIT ?`
        : `SELECT i.id, i.name, i.keywords, i.aisle, i.category_id, i.image_url
             FROM grocery_items_fts f JOIN grocery_items i ON i.id = f.item_id
            WHERE grocery_items_fts MATCH ?
            ORDER BY bm25(grocery_items_fts) ASC LIMIT ?`;
    const result = await env.DB.prepare(sql).bind(match, limit).all();
    return result.results || [];
  } catch (error) {
    console.warn(`grocery fts (${table}) unavailable:`, error.message);
    return [];
  }
}

/**
 * Resolve one piece of label text to a catalogue item.
 *
 * `label` is what the scanner read off the package — brand line, product
 * line, size line, run together. `sizeHint` is the package size if the
 * model read one, used only to break ties between candidates.
 */
export async function matchLabel(env, label, { sizeHint = null, useVectors = true } = {}) {
  const normalized = normalizeText(label);
  if (!normalized) return { matched: false, reason: "empty label" };

  const cached = await cachedMatch(env, normalized);
  if (cached) return { matched: true, ...cached, label: normalized };

  const gtin = extractGTIN(label);
  const byBarcode = await matchByGTIN(env, gtin);
  if (byBarcode) {
    await rememberMatch(env, normalized, byBarcode);
    return { matched: true, ...byBarcode, label: normalized };
  }

  const labelTokens = tokens(normalized);
  // Candidates are retrieved on the words that carry identity, ORed. The
  // noise words are dropped from the *query* (they would pull in half the
  // catalogue) but stay in `labelTokens` for scoring, where they are worth
  // a quarter of a real word.
  const query = ftsQuery(labelTokens.filter((t) => !NOISE.has(t)).join(" "), { mode: "or" });
  let best = null;

  // Stage 3: real packages.
  const products = await ftsCandidates(env, "products", query, CANDIDATES);
  for (const row of products) {
    let score = lexicalScore(labelTokens, `${row.brand} ${row.product_name}`);
    // The brand appearing in full is strong evidence — it is the one word
    // on a package that is not shared with every competitor.
    const brandTokens = tokens(row.brand);
    if (brandTokens.length && brandTokens.every((t) => labelTokens.includes(t))) score += 0.12;
    if (sizeHint?.amount && row.size_amount) {
      const ratio = Math.min(sizeHint.amount, row.size_amount) / Math.max(sizeHint.amount, row.size_amount);
      if (ratio > 0.95 && (!sizeHint.unit || sizeHint.unit === row.size_unit)) score += 0.08;
    }
    // Popularity only ever breaks a tie. Letting it contribute more turns
    // the matcher into "suggest the best-selling thing", which is right
    // about half the time and unexplainable the other half.
    score += Math.min(0.03, (row.popularity || 0) / 100000);
    if (!best || score > best.confidence) {
      best = {
        itemId: row.item_id,
        gtin: row.gtin,
        confidence: Math.min(0.97, score),
        method: "product-text",
        product: row,
      };
    }
  }

  // Stage 4: canonical items.
  if (!best || best.confidence < LEXICAL_CONFIDENT) {
    const items = await ftsCandidates(env, "items", query, CANDIDATES);
    for (const row of items) {
      const score = lexicalScore(labelTokens, `${row.name} ${row.keywords}`);
      if (!best || score > best.confidence) {
        best = { itemId: row.id, gtin: null, confidence: Math.min(0.95, score), method: "item-text" };
      }
    }
  }

  // Stage 5: vectors. Only when the words did not settle it.
  if (useVectors && (!best || best.confidence < LEXICAL_CONFIDENT)) {
    const vector = await embed(env, normalized);
    if (vector) {
      const rows = await itemVectors(env);
      let top = null;
      for (const row of rows) {
        const similarity = cosine(vector, row.vector);
        if (!top || similarity > top.similarity) top = { row, similarity };
      }
      if (top) {
        // Cosine over short product strings sits high even for unrelated
        // pairs, so the raw similarity is rescaled: 0.60 maps to 0, 1.0
        // maps to 1. Without this every label "matches" at 0.7.
        const scaled = Math.max(0, (top.similarity - 0.6) / 0.4);
        if (!best || scaled > best.confidence) {
          best = {
            itemId: top.row.id,
            gtin: null,
            confidence: Math.min(0.9, scaled),
            method: "vector",
            similarity: Number(top.similarity.toFixed(3)),
          };
        }
      }
    }
  }

  if (!best || best.confidence < MATCH_FLOOR) {
    return { matched: false, label: normalized, reason: "no confident match", best: best || null };
  }
  await rememberMatch(env, normalized, best);
  return { matched: true, ...best, label: normalized };
}

/** Hydrate matched item ids into the shape the app and the scanner want. */
export async function hydrateItems(env, ids) {
  const unique = [...new Set(ids.filter(Boolean))];
  if (!unique.length) return new Map();
  const result = await env.DB.prepare(
    `SELECT i.id, i.slug, i.name, i.aisle, i.default_unit, i.image_url,
            i.shelf_life_days, i.perishable, c.slug AS category_slug, c.title AS category_title
       FROM grocery_items i
       LEFT JOIN grocery_categories c ON c.id = i.category_id
      WHERE i.id IN (${unique.map(() => "?").join(",")})`,
  )
    .bind(...unique)
    .all();
  const map = new Map();
  for (const row of result.results || []) {
    map.set(row.id, {
      id: row.id,
      slug: row.slug,
      name: row.name,
      aisle: row.aisle,
      category: row.category_slug ? { slug: row.category_slug, title: row.category_title } : null,
      defaultUnit: row.default_unit || "",
      imageUrl: row.image_url || null,
      shelfLifeDays: row.shelf_life_days ?? null,
      perishable: Boolean(row.perishable),
    });
  }
  return map;
}

// ---------------------------------------------------------------------
// Browse and search
// ---------------------------------------------------------------------

export async function searchItems(env, query, { limit = 25, categoryId = null } = {}) {
  if (query) {
    const match = ftsQuery(query, { prefix: true, mode: "or" });
    const rows = await ftsCandidates(env, "items", match, limit * 2);
    const labelTokens = tokens(query);
    const scored = rows
      .map((row) => ({ row, score: lexicalScore(labelTokens, `${row.name} ${row.keywords}`) }))
      .sort((a, b) => b.score - a.score)
      .slice(0, limit);
    if (scored.length) {
      const hydrated = await hydrateItems(env, scored.map((s) => s.row.id));
      return scored.map((s) => hydrated.get(s.row.id)).filter(Boolean);
    }
  }
  const binds = [];
  let clause = "1 = 1";
  if (categoryId) {
    clause = "i.category_id = ?";
    binds.push(categoryId);
  }
  const result = await env.DB.prepare(
    `SELECT i.id FROM grocery_items i WHERE ${clause} ORDER BY i.product_count DESC, i.name LIMIT ?`,
  )
    .bind(...binds, limit)
    .all();
  const ids = (result.results || []).map((r) => r.id);
  const hydrated = await hydrateItems(env, ids);
  return ids.map((id) => hydrated.get(id)).filter(Boolean);
}

export async function categoryTree(env) {
  const result = await env.DB.prepare(
    `SELECT id, slug, title, parent_id, aisle, icon, sort, item_count
       FROM grocery_categories ORDER BY sort, id`,
  ).all();
  const rows = result.results || [];
  const byId = new Map(rows.map((r) => [r.id, { ...r, children: [] }]));
  const roots = [];
  for (const row of byId.values()) {
    if (row.parent_id && byId.has(row.parent_id)) byId.get(row.parent_id).children.push(row);
    else roots.push(row);
  }
  const shape = (node) => ({
    slug: node.slug,
    title: node.title,
    aisle: node.aisle,
    icon: node.icon,
    itemCount: node.item_count,
    children: node.children.map(shape),
  });
  return roots.map(shape);
}

export async function handleGrocery(request, env, path) {
  const url = new URL(request.url);

  if (path === "/v2/grocery/categories" && request.method === "GET") {
    return { status: 200, body: { categories: await categoryTree(env) }, cache: "listing" };
  }

  if (path === "/v2/grocery/items" && request.method === "GET") {
    const limit = intParam(url.searchParams, "limit", 25, 1, 100);
    const categorySlug = url.searchParams.get("category");
    let categoryId = null;
    if (categorySlug) {
      const row = await env.DB.prepare(`SELECT id FROM grocery_categories WHERE slug = ?`)
        .bind(categorySlug)
        .first();
      if (!row) throw notFound("no such grocery category");
      categoryId = row.id;
    }
    const items = await searchItems(env, url.searchParams.get("q") || "", { limit, categoryId });
    return { status: 200, body: { items } };
  }

  const itemMatch = /^\/v2\/grocery\/items\/([^/]+)$/.exec(path);
  if (itemMatch && request.method === "GET") {
    const key = decodeURIComponent(itemMatch[1]);
    const row = await env.DB.prepare(
      `SELECT id FROM grocery_items WHERE ${/^\d+$/.test(key) ? "id" : "slug"} = ?`,
    )
      .bind(/^\d+$/.test(key) ? Number(key) : key)
      .first();
    if (!row) throw notFound("no such grocery item");
    const hydrated = await hydrateItems(env, [row.id]);
    const products = await env.DB.prepare(
      `SELECT gtin, brand, product_name, size_text, size_amount, size_unit, image_url
         FROM grocery_products WHERE item_id = ? ORDER BY popularity DESC LIMIT 20`,
    )
      .bind(row.id)
      .all();
    return {
      status: 200,
      body: {
        item: hydrated.get(row.id),
        products: (products.results || []).map((p) => ({
          gtin: p.gtin,
          brand: p.brand,
          name: p.product_name,
          size: p.size_text || null,
          sizeAmount: p.size_amount ?? null,
          sizeUnit: p.size_unit || "",
          imageUrl: p.image_url || null,
        })),
      },
    };
  }

  if (path === "/v2/grocery/product" && request.method === "GET") {
    const gtin = extractGTIN(url.searchParams.get("gtin") || "");
    if (!gtin) throw notFound("no such product");
    const match = await matchByGTIN(env, gtin);
    if (!match) throw notFound("no such product");
    const hydrated = await hydrateItems(env, [match.itemId]);
    // The label, from whoever printed it. Fetched even when Open Food Facts
    // answered the barcode, because the two sources are complementary: OFF
    // has the photograph and USDA has the ingredient list.
    const label = await usdaByGTIN(env, canonicalGTIN(gtin));
    return {
      status: 200,
      body: {
        gtin,
        item: hydrated.get(match.itemId) || null,
        brand: match.product.brand,
        name: match.product.product_name,
        size: match.product.size_text || null,
        imageUrl: match.product.image_url || null,
        source: match.method === "gtin-usda" ? "usda" : "off",
        ingredients: label?.ingredients || null,
        servingSize: label?.serving_size ?? null,
        servingUnit: label?.serving_size_unit || "",
        householdServing: label?.household_serving || null,
      },
    };
  }

  if (path === "/v2/grocery/match" && request.method === "POST") {
    const body = await readJSON(request);
    const labels = Array.isArray(body.labels) ? body.labels.slice(0, 40) : [];
    if (!labels.length) return { status: 400, body: { error: "send { labels: [...] }" } };
    const matches = [];
    for (const entry of labels) {
      const text = typeof entry === "string" ? entry : entry?.text || "";
      const sizeHint = typeof entry === "object" ? entry?.size || null : null;
      matches.push({ input: text, ...(await matchLabel(env, text, { sizeHint })) });
    }
    const hydrated = await hydrateItems(env, matches.map((m) => m.itemId));
    return {
      status: 200,
      body: {
        matches: matches.map((m) => ({
          input: m.input,
          matched: m.matched,
          confidence: m.matched ? Number(m.confidence.toFixed(3)) : 0,
          method: m.method || null,
          item: m.itemId ? hydrated.get(m.itemId) || null : null,
          gtin: m.gtin || null,
        })),
      },
    };
  }

  return null;
}

export const _internals = { NOISE, LEXICAL_CONFIDENT, MATCH_FLOOR, itemVectors };
