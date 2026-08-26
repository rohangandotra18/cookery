/**
 * Taste groups: clustering people by what they are likely to like.
 *
 * The chain is short and each link is boring on purpose:
 *
 *   ratings  ->  one vector per person  ->  k-means  ->  groups
 *                                                     ->  per-group recipe scores
 *                                                     ->  "people like you rated these"
 *
 * The vector axes are the things a rating already says: the recipe's
 * course, its cuisine, its diet flags, its method, how long it takes, and
 * the aspect slugs the person picked. Nothing is learned end-to-end and
 * nothing is a black box — a person's vector can be printed and read, and
 * "you are in the group that rates quick vegetarian food highly" is a
 * sentence the data actually supports.
 *
 * A rating contributes with a *signed weight*: five stars pushes the
 * recipe's axes up, one star pushes them down. Without the sign, somebody
 * who rates twenty pasta dishes one star looks identical to somebody who
 * loves pasta.
 *
 * Endpoints:
 *   GET  /v2/me/taste                 my vector, my groups, in words
 *   GET  /v2/me/recommendations       recipes my group rated well that I have not
 *   POST /taste/recompute             the batch job (seed token)
 *   GET  /v2/taste/groups             the groups, for a debug screen
 */

import { requireUser } from "./auth.js";
import { blobToVector, cosine, intParam, now, vectorToBlob } from "./util.js";
import { ASPECTS } from "./ratings.js";
import { FACETS, TAXONOMY } from "./recipes.js";

/**
 * The axis list, built once from the same tables everything else uses so
 * the vector cannot drift out of step with the taxonomy.
 *
 * Order is fixed by construction (facets in FACETS order, categories in
 * TAXONOMY order, then aspects). A stored vector is only meaningful
 * against the axis list that built it, so `dims` is stored beside every
 * vector and a mismatch means "rebuild", not "compare anyway".
 */
export function axes() {
  const list = [];
  for (const facet of FACETS) {
    for (const [slug] of TAXONOMY[facet] || []) list.push(`${facet}:${slug}`);
  }
  for (const aspect of ASPECTS) list.push(`liked:${aspect.slug}`);
  for (const aspect of ASPECTS) list.push(`disliked:${aspect.slug}`);
  return list;
}

const AXES = axes();
const AXIS_INDEX = new Map(AXES.map((axis, i) => [axis, i]));
export const DIMS = AXES.length;

/**
 * Five stars -> +1, one star -> -1, three stars -> 0.
 *
 * Three being exactly zero is the point: "it was fine" is genuinely no
 * evidence about taste, and letting it drag a vector towards whatever was
 * cooked most is how a recommender ends up suggesting everybody chicken.
 */
export function ratingWeight(score) {
  return (Math.max(1, Math.min(5, score)) - 3) / 2;
}

/**
 * Build one person's vector from their ratings.
 *
 * `rows` is the join of ratings to recipe facets, already flattened:
 *   { score, liked[], disliked[], facets: ["course:pasta", "cuisine:italian"] }
 *
 * Normalised to unit length at the end so somebody with 400 ratings and
 * somebody with 12 sit on the same sphere and cosine compares their
 * *shape* rather than their volume.
 */
export function buildVector(rows) {
  const vector = new Float32Array(DIMS);
  for (const row of rows) {
    const weight = ratingWeight(row.score);
    for (const axis of row.facets || []) {
      const index = AXIS_INDEX.get(axis);
      if (index != null) vector[index] += weight;
    }
    // Aspects are not weighted by the score. "I found this fussy" is the
    // same statement whether it came with two stars or four, and folding
    // the score in would double-count the star rating.
    for (const aspect of row.liked || []) {
      const index = AXIS_INDEX.get(`liked:${aspect}`);
      if (index != null) vector[index] += 1;
    }
    for (const aspect of row.disliked || []) {
      const index = AXIS_INDEX.get(`disliked:${aspect}`);
      if (index != null) vector[index] += 1;
    }
  }
  let norm = 0;
  for (const value of vector) norm += value * value;
  norm = Math.sqrt(norm);
  if (norm > 0) for (let i = 0; i < vector.length; i++) vector[i] /= norm;
  return vector;
}

/** Read every rating a person has made, with the rated recipe's facets. */
async function tasteRows(env, userId) {
  const result = await env.DB.prepare(
    `SELECT rt.recipe_id, rt.score, rt.liked, rt.disliked,
            GROUP_CONCAT(c.facet || ':' || c.slug) AS facets
       FROM ratings rt
       LEFT JOIN recipe_categories rc ON rc.recipe_id = rt.recipe_id
       LEFT JOIN categories c ON c.id = rc.category_id
      WHERE rt.user_id = ?
      GROUP BY rt.recipe_id`,
  )
    .bind(userId)
    .all();
  return (result.results || []).map((row) => ({
    score: row.score,
    liked: row.liked ? row.liked.split(",") : [],
    disliked: row.disliked ? row.disliked.split(",") : [],
    facets: row.facets ? row.facets.split(",") : [],
  }));
}

export async function rebuildUserVector(env, userId) {
  const rows = await tasteRows(env, userId);
  const vector = buildVector(rows);
  await env.DB.prepare(
    `INSERT INTO user_taste (user_id, vector, dims, rating_count, updated_at)
     VALUES (?, ?, ?, ?, ?)
     ON CONFLICT (user_id) DO UPDATE SET
       vector = excluded.vector, dims = excluded.dims,
       rating_count = excluded.rating_count, updated_at = excluded.updated_at`,
  )
    .bind(userId, vectorToBlob(vector), DIMS, rows.length, now())
    .run();
  return { vector, ratingCount: rows.length };
}

/**
 * The k-means itself.
 *
 * Deliberately plain: k-means++ seeding, a fixed iteration cap, cosine as
 * the distance. No mini-batching and no fancy initialisation, because the
 * whole point is that this runs over a few thousand short vectors in a
 * batch job and the result has to be explainable, not optimal.
 *
 * `k` scales with the population — one group per ~40 people, between 2 and
 * 12 — so a young install does not shard six users into six groups of one
 * and then recommend each of them their own ratings back.
 */
export function kmeans(vectors, k, { iterations = 25, seed = 1 } = {}) {
  if (!vectors.length) return { centroids: [], assignments: [] };
  const dims = vectors[0].length;
  const clusters = Math.max(1, Math.min(k, vectors.length));

  // A deterministic PRNG rather than Math.random: rerunning the job on the
  // same data should produce the same groups, or a person's "group 3"
  // means something different every night.
  let state = seed >>> 0;
  const random = () => {
    state = (state * 1664525 + 1013904223) >>> 0;
    return state / 4294967296;
  };

  const centroids = [];
  centroids.push(Float32Array.from(vectors[Math.floor(random() * vectors.length)]));
  while (centroids.length < clusters) {
    // k-means++: each next centre is picked with probability proportional
    // to its distance from the nearest existing one.
    const distances = vectors.map((v) => {
      let best = Infinity;
      for (const c of centroids) best = Math.min(best, 1 - cosine(v, c));
      return best * best;
    });
    const total = distances.reduce((a, b) => a + b, 0);
    if (total <= 0) break;
    let target = random() * total;
    let picked = vectors.length - 1;
    for (let i = 0; i < distances.length; i++) {
      target -= distances[i];
      if (target <= 0) {
        picked = i;
        break;
      }
    }
    centroids.push(Float32Array.from(vectors[picked]));
  }

  let assignments = new Array(vectors.length).fill(0);
  for (let round = 0; round < iterations; round++) {
    let moved = 0;
    for (let i = 0; i < vectors.length; i++) {
      let best = 0;
      let bestScore = -Infinity;
      for (let c = 0; c < centroids.length; c++) {
        const score = cosine(vectors[i], centroids[c]);
        if (score > bestScore) {
          bestScore = score;
          best = c;
        }
      }
      if (assignments[i] !== best) moved++;
      assignments[i] = best;
    }
    const sums = centroids.map(() => new Float64Array(dims));
    const counts = new Array(centroids.length).fill(0);
    for (let i = 0; i < vectors.length; i++) {
      const target = sums[assignments[i]];
      for (let d = 0; d < dims; d++) target[d] += vectors[i][d];
      counts[assignments[i]]++;
    }
    for (let c = 0; c < centroids.length; c++) {
      if (!counts[c]) continue;
      const next = new Float32Array(dims);
      let norm = 0;
      for (let d = 0; d < dims; d++) {
        next[d] = sums[c][d] / counts[c];
        norm += next[d] * next[d];
      }
      norm = Math.sqrt(norm);
      if (norm > 0) for (let d = 0; d < dims; d++) next[d] /= norm;
      centroids[c] = next;
    }
    if (!moved) break;
  }
  return { centroids, assignments };
}

/**
 * Turn a centroid into a sentence.
 *
 * The groups are shown to people ("you cook like the quick weeknight
 * vegetarian crowd"), and a number is not a group anybody recognises
 * themselves in. Takes the strongest positive axes and reads their titles
 * out of the taxonomy.
 */
export function describeCentroid(centroid, { top = 4 } = {}) {
  const scored = [];
  for (let i = 0; i < centroid.length; i++) {
    if (centroid[i] <= 0.05) continue;
    scored.push([AXES[i], centroid[i]]);
  }
  scored.sort((a, b) => b[1] - a[1]);
  const titles = [];
  for (const [axis] of scored) {
    const [kind, slug] = axis.split(":");
    if (kind === "disliked") continue;
    if (kind === "liked") {
      const aspect = ASPECTS.find((a) => a.slug === slug);
      if (aspect) titles.push(aspect.title.toLowerCase());
      continue;
    }
    const entry = (TAXONOMY[kind] || []).find(([s]) => s === slug);
    if (entry) titles.push(entry[1].toLowerCase());
    if (titles.length >= top) break;
  }
  if (!titles.length) return { label: "Everything", summary: "No clear pattern yet." };
  return {
    label: titles.slice(0, 2).map((t) => t[0].toUpperCase() + t.slice(1)).join(" · "),
    summary: `Rates ${titles.slice(0, top).join(", ")} highly.`,
  };
}

const MIN_RATINGS_FOR_GROUPING = 3;

/**
 * The batch job.
 *
 * Rebuilds every stale vector, clusters everyone with enough ratings to
 * have a shape, writes the groups and each group's best recipes.
 *
 * People below `MIN_RATINGS_FOR_GROUPING` are left out rather than put in
 * a group: two ratings is not a taste, and putting somebody in a cluster
 * on that evidence makes their recommendations worse than the plain
 * "highest rated" list they would otherwise get.
 */
export async function recompute(env, { k = null } = {}) {
  const stale = await env.DB.prepare(
    `SELECT DISTINCT rt.user_id
       FROM ratings rt
       LEFT JOIN user_taste t ON t.user_id = rt.user_id
      WHERE t.user_id IS NULL OR t.updated_at = 0`,
  ).all();
  for (const row of stale.results || []) await rebuildUserVector(env, row.user_id);

  const loaded = await env.DB.prepare(
    `SELECT user_id, vector, dims, rating_count FROM user_taste
      WHERE rating_count >= ? AND dims = ?`,
  )
    .bind(MIN_RATINGS_FOR_GROUPING, DIMS)
    .all();
  const people = (loaded.results || [])
    .map((row) => ({ userId: row.user_id, vector: blobToVector(row.vector) }))
    .filter((p) => p.vector && p.vector.length === DIMS);

  if (people.length < 2) {
    return { rebuilt: (stale.results || []).length, grouped: 0, groups: 0 };
  }

  const clusters = k || Math.max(2, Math.min(12, Math.round(people.length / 40) || 2));
  const { centroids, assignments } = kmeans(people.map((p) => p.vector), clusters);

  const stamp = now();
  const statements = [
    env.DB.prepare(`DELETE FROM user_groups`),
    env.DB.prepare(`DELETE FROM group_recipe_scores`),
    env.DB.prepare(`DELETE FROM taste_groups`),
  ];
  centroids.forEach((centroid, index) => {
    const size = assignments.filter((a) => a === index).length;
    const described = describeCentroid(centroid);
    statements.push(
      env.DB.prepare(
        `INSERT INTO taste_groups (id, label, summary, centroid, dims, member_count, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
      ).bind(index + 1, described.label, described.summary, vectorToBlob(centroid), DIMS, size, stamp),
    );
  });
  await env.DB.batch(statements);

  // Affinity to *every* centroid, not just the assigned one. Somebody
  // sitting between two clusters should draw recommendations from both,
  // and the threshold keeps that from meaning "all of them".
  const membership = [];
  people.forEach((person, i) => {
    centroids.forEach((centroid, index) => {
      const affinity = cosine(person.vector, centroid);
      if (index === assignments[i] || affinity >= 0.5) {
        membership.push(
          env.DB.prepare(
            `INSERT INTO user_groups (user_id, group_id, affinity, updated_at)
             VALUES (?, ?, ?, ?)
             ON CONFLICT (user_id, group_id) DO UPDATE SET affinity = excluded.affinity`,
          ).bind(person.userId, index + 1, affinity, stamp),
        );
      }
    });
  });
  for (let i = 0; i < membership.length; i += 50) {
    await env.DB.batch(membership.slice(i, i + 50));
  }

  await rebuildGroupScores(env);

  return {
    rebuilt: (stale.results || []).length,
    grouped: people.length,
    groups: centroids.length,
  };
}

/**
 * What each group rated well.
 *
 * Weighted by affinity, so a person on the edge of a group influences its
 * list less than one at its centre. `HAVING COUNT(*) >= 2` keeps a single
 * enthusiast from putting their favourite in front of everybody who
 * happens to share a cluster with them.
 */
export async function rebuildGroupScores(env) {
  await env.DB.prepare(`DELETE FROM group_recipe_scores`).run();
  const result = await env.DB.prepare(
    `SELECT g.group_id, rt.recipe_id,
            SUM(rt.score * g.affinity) / SUM(g.affinity) AS score,
            COUNT(*) AS c
       FROM user_groups g
       JOIN ratings rt ON rt.user_id = g.user_id
      WHERE g.affinity > 0
      GROUP BY g.group_id, rt.recipe_id
     HAVING COUNT(*) >= 2 AND score >= 3.5
      ORDER BY g.group_id, score DESC`,
  ).all();
  const rows = result.results || [];
  for (let i = 0; i < rows.length; i += 50) {
    await env.DB.batch(
      rows.slice(i, i + 50).map((row) =>
        env.DB.prepare(
          `INSERT INTO group_recipe_scores (group_id, recipe_id, score, rating_count)
           VALUES (?, ?, ?, ?)
           ON CONFLICT (group_id, recipe_id) DO UPDATE
             SET score = excluded.score, rating_count = excluded.rating_count`,
        ).bind(row.group_id, row.recipe_id, row.score, row.c),
      ),
    );
  }
  return { rows: rows.length };
}

/**
 * Recommendations for one person.
 *
 * Their groups' best recipes, minus everything they have already rated,
 * ordered by group score times their affinity to that group.
 *
 * Falls back to the plain top-rated list when the person has no group.
 * That is the honest answer for a new account, and it is a much better one
 * than an empty screen.
 */
export async function recommendations(env, userId, limit = 30) {
  const groups = await env.DB.prepare(
    `SELECT group_id, affinity FROM user_groups WHERE user_id = ? ORDER BY affinity DESC LIMIT 3`,
  )
    .bind(userId)
    .all();
  const rows = groups.results || [];
  if (!rows.length) {
    const fallback = await env.DB.prepare(
      `SELECT r.id, r.name, r.thumb_url, r.category, r.area, r.minutes, r.rating_avg,
              r.rating_count, r.score
         FROM recipes r
        WHERE r.visibility = 'public' AND r.rating_count > 0
          AND NOT EXISTS (SELECT 1 FROM ratings x WHERE x.recipe_id = r.id AND x.user_id = ?)
        ORDER BY r.score DESC LIMIT ?`,
    )
      .bind(userId, limit)
      .all();
    return { basis: "top-rated", groups: [], recipes: fallback.results || [] };
  }

  const ids = rows.map((r) => r.group_id);
  const affinity = new Map(rows.map((r) => [r.group_id, r.affinity]));
  const result = await env.DB.prepare(
    `SELECT gs.group_id, gs.score AS group_score, gs.rating_count AS group_ratings,
            r.id, r.name, r.thumb_url, r.category, r.area, r.minutes, r.rating_avg,
            r.rating_count, r.score
       FROM group_recipe_scores gs
       JOIN recipes r ON r.id = gs.recipe_id
      WHERE gs.group_id IN (${ids.map(() => "?").join(",")})
        AND r.visibility = 'public'
        AND NOT EXISTS (SELECT 1 FROM ratings x WHERE x.recipe_id = r.id AND x.user_id = ?)
      ORDER BY gs.score DESC
      LIMIT ?`,
  )
    .bind(...ids, userId, limit * 3)
    .all();

  const best = new Map();
  for (const row of result.results || []) {
    const weighted = row.group_score * (affinity.get(row.group_id) || 0);
    const existing = best.get(row.id);
    if (!existing || weighted > existing.weighted) best.set(row.id, { row, weighted });
  }
  const recipes = [...best.values()]
    .sort((a, b) => b.weighted - a.weighted)
    .slice(0, limit)
    .map(({ row, weighted }) => ({
      id: row.id,
      name: row.name,
      thumbUrl: row.thumb_url || null,
      course: row.category || "",
      cuisine: row.area || "",
      minutes: row.minutes ?? null,
      rating: row.rating_count ? Number(row.rating_avg.toFixed(2)) : null,
      ratingCount: row.rating_count || 0,
      groupScore: Number(weighted.toFixed(3)),
      groupRatings: row.group_ratings,
    }));
  return { basis: "taste-group", groups: ids, recipes };
}

export async function handleTaste(request, env, path, viewer) {
  const url = new URL(request.url);

  if (path === "/v2/me/taste" && request.method === "GET") {
    const user = await requireUser(request, env);
    const row = await env.DB.prepare(
      `SELECT vector, dims, rating_count, updated_at FROM user_taste WHERE user_id = ?`,
    )
      .bind(user.id)
      .first();
    // A stale or missing vector is rebuilt here rather than left to the
    // batch job: this endpoint is a person looking at their own profile,
    // and showing them yesterday's would be strange.
    let vector = row && row.updated_at ? blobToVector(row.vector) : null;
    let ratingCount = row?.rating_count || 0;
    if (!vector || vector.length !== DIMS) {
      const rebuilt = await rebuildUserVector(env, user.id);
      vector = rebuilt.vector;
      ratingCount = rebuilt.ratingCount;
    }
    const groups = await env.DB.prepare(
      `SELECT g.id, g.label, g.summary, g.member_count, ug.affinity
         FROM user_groups ug JOIN taste_groups g ON g.id = ug.group_id
        WHERE ug.user_id = ? ORDER BY ug.affinity DESC`,
    )
      .bind(user.id)
      .all();
    const described = describeCentroid(vector, { top: 5 });
    return {
      status: 200,
      body: {
        ratingCount,
        needsMore: Math.max(0, MIN_RATINGS_FOR_GROUPING - ratingCount),
        profile: described,
        // The strongest axes, in words, so the app can show "you rate
        // these highly" rather than 200 floats.
        strongest: AXES.map((axis, i) => ({ axis, weight: Number(vector[i].toFixed(3)) }))
          .filter((a) => Math.abs(a.weight) > 0.05)
          .sort((a, b) => Math.abs(b.weight) - Math.abs(a.weight))
          .slice(0, 12),
        groups: (groups.results || []).map((g) => ({
          id: g.id,
          label: g.label,
          summary: g.summary,
          memberCount: g.member_count,
          affinity: Number(g.affinity.toFixed(3)),
        })),
      },
    };
  }

  if (path === "/v2/me/recommendations" && request.method === "GET") {
    const user = await requireUser(request, env);
    const limit = intParam(url.searchParams, "limit", 30, 1, 100);
    return { status: 200, body: await recommendations(env, user.id, limit) };
  }

  if (path === "/v2/taste/groups" && request.method === "GET") {
    const result = await env.DB.prepare(
      `SELECT id, label, summary, member_count, updated_at FROM taste_groups
        ORDER BY member_count DESC`,
    ).all();
    return {
      status: 200,
      body: {
        groups: (result.results || []).map((g) => ({
          id: g.id,
          label: g.label,
          summary: g.summary,
          memberCount: g.member_count,
          updatedAt: g.updated_at,
        })),
      },
    };
  }

  return null;
}

export const _internals = { AXES, AXIS_INDEX, MIN_RATINGS_FOR_GROUPING };
