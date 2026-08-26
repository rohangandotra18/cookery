/**
 * Public ratings: a score out of five, plus what a person liked and what
 * they didn't.
 *
 * The aspects are the part that earns its keep. A star average tells you a
 * recipe is a 3.8; it cannot tell you that the 3.8 is "everyone loves the
 * taste and nobody finishes it in the time it claims". So a rating carries
 * two sets of slugs from a fixed vocabulary, tallied per recipe in
 * `rating_aspects`, and the detail screen shows the top few of each.
 *
 * A fixed vocabulary rather than free tags, for three reasons: it can be
 * counted, it can be shown as a chip row a person taps rather than types,
 * and it is the feature space the taste vectors in `taste.js` are built
 * from. Free text lives in `note` alongside it.
 *
 * Endpoints:
 *   PUT    /v2/recipes/:id/rating   { score, liked[], disliked[], note, wouldCookAgain }
 *   DELETE /v2/recipes/:id/rating
 *   GET    /v2/recipes/:id/ratings?cursor=  the public list
 *   GET    /v2/ratings/aspects              the vocabulary, for the UI
 *   GET    /v2/me/ratings                   everything the signed-in person rated
 */

import { requireVerifiedUser } from "./auth.js";
import { bad, intParam, notFound, now, readJSON, wilsonScore } from "./util.js";

/**
 * The aspect vocabulary.
 *
 * `polarity` is which side of a rating the aspect can be used on:
 * 'either' for the ones that cut both ways ("quick" is praise, "quick"
 * cannot be a complaint — but "salty" is a complaint and "well seasoned"
 * is praise, so they are separate entries rather than one signed axis).
 *
 * Keep this list stable. The slugs are stored in `ratings.liked`, counted
 * in `rating_aspects`, and are the axes of every taste vector; renaming
 * one orphans all three.
 */
export const ASPECTS = [
  { slug: "taste", title: "Taste", polarity: "either" },
  { slug: "easy", title: "Easy to make", polarity: "either" },
  { slug: "quick", title: "Quick", polarity: "liked" },
  { slug: "slow", title: "Took much longer", polarity: "disliked" },
  { slug: "clear-steps", title: "Clear steps", polarity: "either" },
  { slug: "value", title: "Good value", polarity: "either" },
  { slug: "filling", title: "Filling", polarity: "either" },
  { slug: "healthy", title: "Healthy", polarity: "either" },
  { slug: "kids-ate-it", title: "Kids ate it", polarity: "either" },
  { slug: "leftovers", title: "Good leftovers", polarity: "either" },
  { slug: "spicy", title: "Spicy", polarity: "either" },
  { slug: "bland", title: "Bland", polarity: "disliked" },
  { slug: "salty", title: "Too salty", polarity: "disliked" },
  { slug: "sweet", title: "Sweet", polarity: "either" },
  { slug: "rich", title: "Rich", polarity: "either" },
  { slug: "light", title: "Light", polarity: "either" },
  { slug: "fussy", title: "Fussy", polarity: "disliked" },
  { slug: "hard-to-find", title: "Hard to find ingredients", polarity: "disliked" },
  { slug: "too-much-washing-up", title: "Too much washing up", polarity: "disliked" },
  { slug: "reheats-badly", title: "Reheats badly", polarity: "disliked" },
];

const ASPECT_SLUGS = new Set(ASPECTS.map((a) => a.slug));
const LIKEABLE = new Set(ASPECTS.filter((a) => a.polarity !== "disliked").map((a) => a.slug));
const DISLIKEABLE = new Set(ASPECTS.filter((a) => a.polarity !== "liked").map((a) => a.slug));

const MAX_ASPECTS = 6;
const MAX_NOTE = 1000;

function cleanAspects(value, allowed) {
  if (!Array.isArray(value)) return [];
  const out = [];
  for (const raw of value) {
    const slug = String(raw || "").trim().toLowerCase();
    if (!ASPECT_SLUGS.has(slug)) continue;
    // Silently dropping an aspect used on the wrong side keeps a client
    // that sends "bland" as a like from writing a tally nobody can read.
    if (!allowed.has(slug)) continue;
    if (!out.includes(slug)) out.push(slug);
    if (out.length >= MAX_ASPECTS) break;
  }
  return out;
}

function diff(before, after) {
  const added = after.filter((a) => !before.includes(a));
  const removed = before.filter((a) => !after.includes(a));
  return { added, removed };
}

/**
 * Recompute a recipe's aggregate from the ratings table.
 *
 * A full recount rather than an increment. Incrementing is faster and
 * wrong the first time anything is deleted, replayed, or written twice —
 * and this runs once per rating, on a table indexed by recipe, so the
 * recount costs one indexed scan of a handful of rows.
 */
export async function recomputeRecipeScore(env, recipeId) {
  const row = await env.DB.prepare(
    `SELECT COUNT(*) AS c, COALESCE(SUM(score), 0) AS s FROM ratings WHERE recipe_id = ?`,
  )
    .bind(recipeId)
    .first();
  const count = row?.c || 0;
  const sum = row?.s || 0;
  const average = count ? sum / count : 0;
  await env.DB.prepare(
    `UPDATE recipes
        SET rating_count = ?, rating_sum = ?, rating_avg = ?, score = ?, updated_at = ?
      WHERE id = ?`,
  )
    .bind(count, sum, average, wilsonScore(sum, count), now(), recipeId)
    .run();
  return { count, sum, average };
}

async function applyAspectDelta(env, recipeId, column, { added, removed }) {
  const statements = [];
  for (const aspect of added) {
    statements.push(
      env.DB.prepare(
        `INSERT INTO rating_aspects (recipe_id, aspect, liked_count, disliked_count)
         VALUES (?, ?, ?, ?)
         ON CONFLICT (recipe_id, aspect) DO UPDATE SET ${column} = ${column} + 1`,
      ).bind(recipeId, aspect, column === "liked_count" ? 1 : 0, column === "disliked_count" ? 1 : 0),
    );
  }
  for (const aspect of removed) {
    // MAX(0, …) so a replayed delete cannot drive a tally negative and
    // put "-1 people found this bland" on a screen.
    statements.push(
      env.DB.prepare(
        `UPDATE rating_aspects SET ${column} = MAX(0, ${column} - 1)
          WHERE recipe_id = ? AND aspect = ?`,
      ).bind(recipeId, aspect),
    );
  }
  if (statements.length) await env.DB.batch(statements);
}

export async function putRating(env, user, recipeId, body) {
  const score = Math.round(Number(body.score));
  if (!Number.isFinite(score) || score < 1 || score > 5) {
    throw bad("score must be a whole number from 1 to 5");
  }
  const recipe = await env.DB.prepare(`SELECT id, visibility, submitted_by FROM recipes WHERE id = ?`)
    .bind(recipeId)
    .first();
  if (!recipe) throw notFound("no such recipe");

  const liked = cleanAspects(body.liked, LIKEABLE);
  const disliked = cleanAspects(body.disliked, DISLIKEABLE);
  // An aspect cannot be both. When a client sends both, the dislike wins:
  // it is the more specific complaint and the more useful signal.
  const likedFinal = liked.filter((a) => !disliked.includes(a));
  const note = String(body.note || "").trim().slice(0, MAX_NOTE);
  const wouldCookAgain =
    body.wouldCookAgain == null ? null : body.wouldCookAgain ? 1 : 0;

  const existing = await env.DB.prepare(
    `SELECT liked, disliked, created_at FROM ratings WHERE user_id = ? AND recipe_id = ?`,
  )
    .bind(user.id, recipeId)
    .first();

  const stamp = now();
  await env.DB.prepare(
    `INSERT INTO ratings
       (user_id, recipe_id, score, liked, disliked, note, would_cook_again, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT (user_id, recipe_id) DO UPDATE SET
       score = excluded.score, liked = excluded.liked, disliked = excluded.disliked,
       note = excluded.note, would_cook_again = excluded.would_cook_again,
       updated_at = excluded.updated_at`,
  )
    .bind(
      user.id,
      recipeId,
      score,
      likedFinal.join(","),
      disliked.join(","),
      note,
      wouldCookAgain,
      existing?.created_at || stamp,
      stamp,
    )
    .run();

  await applyAspectDelta(
    env,
    recipeId,
    "liked_count",
    diff(existing?.liked ? existing.liked.split(",") : [], likedFinal),
  );
  await applyAspectDelta(
    env,
    recipeId,
    "disliked_count",
    diff(existing?.disliked ? existing.disliked.split(",") : [], disliked),
  );

  const aggregate = await recomputeRecipeScore(env, recipeId);
  // The taste vector is rebuilt now; the *clusters* are not. Clustering is
  // a batch job (POST /taste/recompute) — one person rating one thing is
  // not a reason to re-run k-means over everybody.
  await markTasteStale(env, user.id);

  return {
    rating: {
      score,
      liked: likedFinal,
      disliked,
      note,
      wouldCookAgain: wouldCookAgain == null ? null : Boolean(wouldCookAgain),
      updatedAt: stamp,
    },
    recipe: {
      id: recipeId,
      rating: aggregate.count ? Number(aggregate.average.toFixed(2)) : null,
      ratingCount: aggregate.count,
    },
    created: !existing,
  };
}

export async function deleteRating(env, user, recipeId) {
  const existing = await env.DB.prepare(
    `SELECT liked, disliked FROM ratings WHERE user_id = ? AND recipe_id = ?`,
  )
    .bind(user.id, recipeId)
    .first();
  if (!existing) return { deleted: false };
  await env.DB.prepare(`DELETE FROM ratings WHERE user_id = ? AND recipe_id = ?`)
    .bind(user.id, recipeId)
    .run();
  await applyAspectDelta(env, recipeId, "liked_count", {
    added: [],
    removed: existing.liked ? existing.liked.split(",") : [],
  });
  await applyAspectDelta(env, recipeId, "disliked_count", {
    added: [],
    removed: existing.disliked ? existing.disliked.split(",") : [],
  });
  const aggregate = await recomputeRecipeScore(env, recipeId);
  await markTasteStale(env, user.id);
  return { deleted: true, ratingCount: aggregate.count };
}

/**
 * Flag a person's taste vector as needing a rebuild.
 *
 * Writing `updated_at = 0` rather than deleting the row keeps whatever
 * vector exists usable for recommendations until the rebuild runs — a
 * slightly stale taste profile beats none.
 */
async function markTasteStale(env, userId) {
  await env.DB.prepare(`UPDATE user_taste SET updated_at = 0 WHERE user_id = ?`)
    .bind(userId)
    .run();
}

export async function listRatings(env, recipeId, { limit = 20, before = null } = {}) {
  const binds = [recipeId];
  let clause = "";
  if (before) {
    clause = " AND r.updated_at < ?";
    binds.push(before);
  }
  const result = await env.DB.prepare(
    `SELECT r.score, r.liked, r.disliked, r.note, r.would_cook_again, r.updated_at,
            u.display_name, u.id AS user_id
       FROM ratings r JOIN users u ON u.id = r.user_id
      WHERE r.recipe_id = ?${clause}
      ORDER BY r.updated_at DESC
      LIMIT ?`,
  )
    .bind(...binds, limit)
    .all();
  const rows = result.results || [];
  return {
    ratings: rows.map((row) => ({
      userId: row.user_id,
      // A public list, so only the display name — never the address.
      name: row.display_name || "Someone",
      score: row.score,
      liked: row.liked ? row.liked.split(",") : [],
      disliked: row.disliked ? row.disliked.split(",") : [],
      note: row.note || "",
      wouldCookAgain: row.would_cook_again == null ? null : Boolean(row.would_cook_again),
      updatedAt: row.updated_at,
    })),
    nextBefore: rows.length === limit ? rows[rows.length - 1].updated_at : null,
  };
}

export async function handleRatings(request, env, path, viewer) {
  const url = new URL(request.url);

  if (path === "/v2/ratings/aspects" && request.method === "GET") {
    return { status: 200, body: { aspects: ASPECTS }, cache: "listing" };
  }

  const match = /^\/v2\/recipes\/([^/]+)\/rating$/.exec(path);
  if (match) {
    const recipeId = decodeURIComponent(match[1]);
    if (request.method === "PUT" || request.method === "POST") {
      const user = await requireVerifiedUser(request, env);
      const result = await putRating(env, user, recipeId, await readJSON(request));
      return { status: result.created ? 201 : 200, body: result };
    }
    if (request.method === "DELETE") {
      const user = await requireVerifiedUser(request, env);
      return { status: 200, body: await deleteRating(env, user, recipeId) };
    }
  }

  const listMatch = /^\/v2\/recipes\/([^/]+)\/ratings$/.exec(path);
  if (listMatch && request.method === "GET") {
    const limit = intParam(url.searchParams, "limit", 20, 1, 50);
    const before = parseInt(url.searchParams.get("before") || "", 10);
    return {
      status: 200,
      body: await listRatings(env, decodeURIComponent(listMatch[1]), {
        limit,
        before: Number.isFinite(before) ? before : null,
      }),
    };
  }

  if (path === "/v2/me/ratings" && request.method === "GET") {
    if (!viewer) return null;
    const result = await env.DB.prepare(
      `SELECT rt.recipe_id, rt.score, rt.liked, rt.disliked, rt.updated_at,
              r.name, r.thumb_url, r.category
         FROM ratings rt JOIN recipes r ON r.id = rt.recipe_id
        WHERE rt.user_id = ? ORDER BY rt.updated_at DESC LIMIT ?`,
    )
      .bind(viewer.id, intParam(url.searchParams, "limit", 100, 1, 200))
      .all();
    return {
      status: 200,
      body: {
        ratings: (result.results || []).map((row) => ({
          recipeId: row.recipe_id,
          name: row.name,
          thumbUrl: row.thumb_url || null,
          course: row.category || "",
          score: row.score,
          liked: row.liked ? row.liked.split(",") : [],
          disliked: row.disliked ? row.disliked.split(",") : [],
          updatedAt: row.updated_at,
        })),
      },
    };
  }

  return null;
}

export const _internals = { cleanAspects, diff, LIKEABLE, DISLIKEABLE };
