/**
 * The account's household profile: how many people this person cooks for,
 * and each person's name and dietary restrictions.
 *
 * This is private data — nobody but the signed-in account ever reads it —
 * so it needs `requireUser`, not `requireVerifiedUser`. Locking a person's
 * own allergy list behind email confirmation would be a safety bug, not a
 * safeguard.
 *
 * Endpoints:
 *   GET /v2/me/profile             -> { householdSize, updatedAt, people }
 *   PUT /v2/me/profile             { householdSize, people } -> the same
 *
 * PUT replaces the whole profile. The app owns the editing UX and always
 * has the full list in hand; a whole-set write is what makes "remove Sam"
 * and "rename Sam" the same operation and leaves no orphan rows to merge.
 *
 * Diets and allergens travel as arrays of the app's raw slugs
 * ("vegetarian", "treeNuts", …). They are stored as opaque strings rather
 * than validated against today's enum, so a newer app with a new diet does
 * not have its data silently dropped by an older server.
 */

import { requireUser } from "./auth.js";
import { bad, newId, now, readJSON } from "./util.js";

const MAX_PEOPLE = 12;
const MAX_SIZE = 12;
const MAX_NAME = 80;
const MAX_TAGS = 16;
const MAX_TAG_LENGTH = 40;

/** A JSON column's worth of slugs: strings only, trimmed, capped. */
function cleanTags(value) {
  if (!Array.isArray(value)) return [];
  const seen = new Set();
  for (const entry of value) {
    if (typeof entry !== "string") continue;
    const tag = entry.trim().slice(0, MAX_TAG_LENGTH);
    if (tag) seen.add(tag);
    if (seen.size >= MAX_TAGS) break;
  }
  return [...seen];
}

function parseTags(text) {
  try {
    const parsed = JSON.parse(text || "[]");
    return Array.isArray(parsed) ? parsed.filter((t) => typeof t === "string") : [];
  } catch {
    return [];
  }
}

async function readProfile(env, userId) {
  const profile = await env.DB.prepare(
    `SELECT household_size, diets, updated_at FROM user_profiles WHERE user_id = ?`,
  )
    .bind(userId)
    .first();
  const people = await env.DB.prepare(
    `SELECT id, name, diets, allergens FROM user_people WHERE user_id = ? ORDER BY position, id`,
  )
    .bind(userId)
    .all();
  return {
    // null, not a default: the app needs to tell "never saved" apart from
    // "saved a household of two" when deciding which side wins a restore.
    householdSize: profile ? profile.household_size : null,
    // Diets the whole table follows, as opposed to one person's.
    diets: parseTags(profile?.diets),
    updatedAt: profile?.updated_at || 0,
    people: (people.results || []).map((p) => ({
      id: p.id,
      name: p.name,
      diets: parseTags(p.diets),
      allergens: parseTags(p.allergens),
    })),
  };
}

export async function handleProfile(request, env, path) {
  if (path !== "/v2/me/profile") return null;
  const method = request.method;

  if (method === "GET") {
    const user = await requireUser(request, env);
    return { status: 200, body: await readProfile(env, user.id) };
  }

  if (method === "PUT" || method === "POST") {
    const user = await requireUser(request, env);
    const body = await readJSON(request);

    const size = Number(body.householdSize);
    if (!Number.isInteger(size) || size < 1 || size > MAX_SIZE) {
      throw bad(`householdSize must be a whole number from 1 to ${MAX_SIZE}`);
    }
    const rawPeople = Array.isArray(body.people) ? body.people : [];
    if (rawPeople.length > MAX_PEOPLE) throw bad(`at most ${MAX_PEOPLE} people`);

    const stamp = now();
    const people = rawPeople.map((person, index) => ({
      // Keep the client's id when it sends one, so a person keeps their
      // identity across edits from two devices instead of being recreated
      // as a stranger on every save.
      id:
        typeof person?.id === "string" && person.id.trim()
          ? person.id.trim().slice(0, 64)
          : newId("p_"),
      name: String(person?.name ?? "").trim().slice(0, MAX_NAME),
      diets: cleanTags(person?.diets),
      allergens: cleanTags(person?.allergens),
      position: index,
    }));

    // One batch: the delete and the re-insert land together or not at all,
    // so a dropped connection cannot leave the account with half a family.
    const statements = [
      env.DB.prepare(
        `INSERT INTO user_profiles (user_id, household_size, diets, updated_at)
         VALUES (?, ?, ?, ?)
         ON CONFLICT (user_id) DO UPDATE SET
           household_size = excluded.household_size,
           diets = excluded.diets,
           updated_at = excluded.updated_at`,
      ).bind(user.id, size, JSON.stringify(cleanTags(body.diets)), stamp),
      env.DB.prepare(`DELETE FROM user_people WHERE user_id = ?`).bind(user.id),
      ...people.map((p) =>
        env.DB.prepare(
          `INSERT INTO user_people (id, user_id, name, diets, allergens, position)
           VALUES (?, ?, ?, ?, ?, ?)`,
        ).bind(p.id, user.id, p.name, JSON.stringify(p.diets), JSON.stringify(p.allergens), p.position),
      ),
    ];
    await env.DB.batch(statements);
    return { status: 200, body: await readProfile(env, user.id) };
  }

  return null;
}
