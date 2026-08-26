/**
 * Households and the two planning tiers.
 *
 * A household picks one of two modes, and the mode is the only thing that
 * decides who may change the meal plan:
 *
 *   flat      Everyone has the same privileges. Anybody adds a meal,
 *             anybody removes one. Two adults sharing a kitchen; a house
 *             share. This is the default, because it is what most
 *             households are and because the other mode has a cost —
 *             somebody has to do the approving.
 *
 *   managed   Admins (parents) decide. Reviewers (kids) propose. A
 *             reviewer's "add spaghetti on Thursday" becomes a pending
 *             row in `plan_proposals` rather than an entry on the plan,
 *             and an admin approves or declines it. Admins still edit the
 *             plan directly — being an admin is what that means.
 *
 * The rule lives in exactly one function, `canWritePlan`, and every write
 * path calls it. Spreading the check across the handlers is how a mode
 * ends up enforced on three routes out of four.
 *
 * Endpoints:
 *   POST   /v2/households                       { name, planMode }
 *   GET    /v2/households/:id
 *   PATCH  /v2/households/:id                   { name, planMode }
 *   POST   /v2/households/:id/invite            -> { code }
 *   POST   /v2/households/join                  { code }
 *   PATCH  /v2/households/:id/members/:userId   { role }
 *   DELETE /v2/households/:id/members/:userId
 *   GET    /v2/households/:id/plan?from=&to=
 *   PUT    /v2/households/:id/plan              { day, slot, recipeId, title, servings }
 *   DELETE /v2/households/:id/plan/:entryId
 *   GET    /v2/households/:id/proposals?status=
 *   POST   /v2/households/:id/proposals/:proposalId/decide  { approve, note }
 */

import { requireUser, requireVerifiedUser } from "./auth.js";
import {
  bad,
  conflict,
  forbidden,
  newId,
  notFound,
  now,
  readJSON,
  slugify,
} from "./util.js";

export const PLAN_MODES = ["flat", "managed"];
export const ROLES = ["admin", "reviewer"];
export const SLOTS = ["breakfast", "lunch", "dinner", "snack"];

/**
 * What a role may do to the plan, given the mode.
 *
 * The one place the tiers exist. `direct` means the write lands on
 * `plan_entries`; `propose` means it lands in `plan_proposals` as pending.
 */
export function planPermission(planMode, role) {
  if (planMode === "flat") return "direct";
  return role === "admin" ? "direct" : "propose";
}

function inviteCode() {
  // Six characters from an alphabet with no 0/O or 1/I/L, because this
  // gets read aloud across a kitchen.
  const alphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
  const bytes = new Uint8Array(6);
  crypto.getRandomValues(bytes);
  return [...bytes].map((b) => alphabet[b % alphabet.length]).join("");
}

/** Membership, or a 403. Every household route starts here. */
async function membership(env, householdId, userId) {
  const row = await env.DB.prepare(
    `SELECT h.id, h.name, h.plan_mode, h.invite_code, m.role
       FROM households h JOIN household_members m ON m.household_id = h.id
      WHERE h.id = ? AND m.user_id = ?`,
  )
    .bind(householdId, userId)
    .first();
  if (!row) throw forbidden("you are not in that household");
  return row;
}

function requireAdmin(member) {
  if (member.role !== "admin") throw forbidden("only an admin can do that");
  return member;
}

async function members(env, householdId) {
  const result = await env.DB.prepare(
    `SELECT m.user_id, m.role, m.display_name, m.joined_at, u.display_name AS account_name
       FROM household_members m JOIN users u ON u.id = m.user_id
      WHERE m.household_id = ? ORDER BY m.joined_at`,
  )
    .bind(householdId)
    .all();
  return (result.results || []).map((row) => ({
    userId: row.user_id,
    role: row.role,
    name: row.display_name || row.account_name || "Someone",
    joinedAt: row.joined_at,
  }));
}

/**
 * A household must always keep one admin.
 *
 * Checked before a demote and before a removal. Without it the last
 * parent can demote themselves in a managed household and leave a plan
 * nobody on earth can approve a change to.
 */
async function assertNotLastAdmin(env, householdId, userId) {
  const row = await env.DB.prepare(
    `SELECT COUNT(*) AS c FROM household_members
      WHERE household_id = ? AND role = 'admin' AND user_id <> ?`,
  )
    .bind(householdId, userId)
    .first();
  if (!row || row.c === 0) throw conflict("a household needs at least one admin");
}

function cleanDay(value) {
  const day = String(value || "").trim();
  if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) throw bad("day must be YYYY-MM-DD");
  return day;
}

function cleanSlot(value) {
  const slot = slugify(value || "dinner");
  if (!SLOTS.includes(slot)) throw bad(`slot must be one of ${SLOTS.join(", ")}`);
  return slot;
}

// ---------------------------------------------------------------------
// Plan reads and writes
// ---------------------------------------------------------------------

async function readPlan(env, householdId, from, to) {
  const binds = [householdId];
  let clause = "";
  if (from) {
    clause += " AND p.day >= ?";
    binds.push(from);
  }
  if (to) {
    clause += " AND p.day <= ?";
    binds.push(to);
  }
  const result = await env.DB.prepare(
    `SELECT p.id, p.day, p.slot, p.recipe_id, p.title, p.servings, p.added_by, p.updated_at,
            r.name AS recipe_name, r.thumb_url, r.minutes
       FROM plan_entries p LEFT JOIN recipes r ON r.id = p.recipe_id
      WHERE p.household_id = ?${clause}
      ORDER BY p.day, p.slot`,
  )
    .bind(...binds)
    .all();
  return (result.results || []).map((row) => ({
    id: row.id,
    day: row.day,
    slot: row.slot,
    recipeId: row.recipe_id || null,
    title: row.recipe_name || row.title || "",
    thumbUrl: row.thumb_url || null,
    minutes: row.minutes ?? null,
    servings: row.servings ?? null,
    addedBy: row.added_by || null,
    updatedAt: row.updated_at,
  }));
}

async function writePlanEntry(env, householdId, user, body) {
  const day = cleanDay(body.day);
  const slot = cleanSlot(body.slot);
  const recipeId = body.recipeId ? String(body.recipeId) : null;
  const title = String(body.title || "").trim().slice(0, 200);
  if (!recipeId && !title) throw bad("send a recipeId or a title");
  if (recipeId) {
    const exists = await env.DB.prepare(`SELECT 1 FROM recipes WHERE id = ?`).bind(recipeId).first();
    if (!exists) throw notFound("no such recipe");
  }
  const servings = Number.isFinite(Number(body.servings)) ? Math.max(1, Math.round(Number(body.servings))) : null;
  const stamp = now();
  const id = newId("pe_");
  await env.DB.prepare(
    `INSERT INTO plan_entries
       (id, household_id, day, slot, recipe_id, title, servings, added_by, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT (household_id, day, slot) DO UPDATE SET
       recipe_id = excluded.recipe_id, title = excluded.title,
       servings = excluded.servings, added_by = excluded.added_by,
       updated_at = excluded.updated_at`,
  )
    .bind(id, householdId, day, slot, recipeId, title, servings, user.id, stamp, stamp)
    .run();
  const row = await env.DB.prepare(
    `SELECT id FROM plan_entries WHERE household_id = ? AND day = ? AND slot = ?`,
  )
    .bind(householdId, day, slot)
    .first();
  return { id: row?.id || id, day, slot, recipeId, title, servings };
}

async function createProposal(env, householdId, user, body, action = "add") {
  const day = cleanDay(body.day);
  const slot = cleanSlot(body.slot);
  const recipeId = body.recipeId ? String(body.recipeId) : null;
  const title = String(body.title || "").trim().slice(0, 200);
  if (action === "add" && !recipeId && !title) throw bad("send a recipeId or a title");
  const id = newId("pp_");
  await env.DB.prepare(
    `INSERT INTO plan_proposals
       (id, household_id, action, day, slot, recipe_id, title, servings, note,
        proposed_by, status, created_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?)`,
  )
    .bind(
      id,
      householdId,
      action,
      day,
      slot,
      recipeId,
      title,
      Number.isFinite(Number(body.servings)) ? Math.round(Number(body.servings)) : null,
      String(body.note || "").trim().slice(0, 500),
      user.id,
      now(),
    )
    .run();
  return { id, action, day, slot, recipeId, title, status: "pending" };
}

async function listProposals(env, householdId, status) {
  const binds = [householdId];
  let clause = "";
  if (status) {
    clause = " AND p.status = ?";
    binds.push(status);
  }
  const result = await env.DB.prepare(
    `SELECT p.id, p.action, p.day, p.slot, p.recipe_id, p.title, p.servings, p.note,
            p.status, p.created_at, p.decided_at, p.decision_note,
            p.proposed_by, u.display_name AS proposer_name,
            r.name AS recipe_name, r.thumb_url, r.minutes
       FROM plan_proposals p
       JOIN users u ON u.id = p.proposed_by
       LEFT JOIN recipes r ON r.id = p.recipe_id
      WHERE p.household_id = ?${clause}
      ORDER BY p.created_at DESC LIMIT 200`,
  )
    .bind(...binds)
    .all();
  return (result.results || []).map((row) => ({
    id: row.id,
    action: row.action,
    day: row.day,
    slot: row.slot,
    recipeId: row.recipe_id || null,
    title: row.recipe_name || row.title || "",
    thumbUrl: row.thumb_url || null,
    minutes: row.minutes ?? null,
    servings: row.servings ?? null,
    note: row.note || "",
    status: row.status,
    proposedBy: { userId: row.proposed_by, name: row.proposer_name || "Someone" },
    createdAt: row.created_at,
    decidedAt: row.decided_at ?? null,
    decisionNote: row.decision_note || "",
  }));
}

async function decideProposal(env, householdId, admin, proposalId, { approve, note }) {
  const row = await env.DB.prepare(
    `SELECT * FROM plan_proposals WHERE id = ? AND household_id = ?`,
  )
    .bind(proposalId, householdId)
    .first();
  if (!row) throw notFound("no such proposal");
  if (row.status !== "pending") throw conflict("that proposal has already been decided");

  // The status flips first, guarded on still being pending, so two admins
  // tapping approve at the same moment cannot both apply it.
  const claimed = await env.DB.prepare(
    `UPDATE plan_proposals
        SET status = ?, decided_by = ?, decided_at = ?, decision_note = ?
      WHERE id = ? AND status = 'pending'`,
  )
    .bind(
      approve ? "approved" : "declined",
      admin.id,
      now(),
      String(note || "").trim().slice(0, 500),
      proposalId,
    )
    .run();
  if (!claimed.meta?.changes) throw conflict("that proposal has already been decided");

  if (!approve) return { id: proposalId, status: "declined" };

  if (row.action === "remove") {
    await env.DB.prepare(`DELETE FROM plan_entries WHERE household_id = ? AND day = ? AND slot = ?`)
      .bind(householdId, row.day, row.slot)
      .run();
    return { id: proposalId, status: "approved", removed: { day: row.day, slot: row.slot } };
  }

  const entry = await writePlanEntry(env, householdId, { id: row.proposed_by }, {
    day: row.day,
    slot: row.slot,
    recipeId: row.recipe_id,
    title: row.title,
    servings: row.servings,
  });
  return { id: proposalId, status: "approved", entry };
}

// ---------------------------------------------------------------------
// Routes
// ---------------------------------------------------------------------

export async function handleHouseholds(request, env, path) {
  const method = request.method;

  if (path === "/v2/households" && method === "POST") {
    const user = await requireVerifiedUser(request, env);
    const body = await readJSON(request);
    const planMode = PLAN_MODES.includes(body.planMode) ? body.planMode : "flat";
    const id = newId("h_");
    const stamp = now();
    await env.DB.batch([
      env.DB.prepare(
        `INSERT INTO households (id, name, plan_mode, invite_code, created_by, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
      ).bind(id, String(body.name || "Home").trim().slice(0, 80), planMode, inviteCode(), user.id, stamp, stamp),
      env.DB.prepare(
        `INSERT INTO household_members (household_id, user_id, role, display_name, joined_at)
         VALUES (?, ?, 'admin', ?, ?)`,
      ).bind(id, user.id, user.name || "", stamp),
    ]);
    const row = await env.DB.prepare(`SELECT * FROM households WHERE id = ?`).bind(id).first();
    return {
      status: 201,
      body: {
        household: {
          id,
          name: row.name,
          planMode: row.plan_mode,
          inviteCode: row.invite_code,
          role: "admin",
          members: await members(env, id),
        },
      },
    };
  }

  if (path === "/v2/households/join" && method === "POST") {
    const user = await requireVerifiedUser(request, env);
    const body = await readJSON(request);
    const code = String(body.code || "").trim().toUpperCase();
    if (!code) throw bad("send an invite code");
    const household = await env.DB.prepare(`SELECT * FROM households WHERE invite_code = ?`)
      .bind(code)
      .first();
    if (!household) throw notFound("that invite code is not valid");
    // Joining by code lands you as a reviewer in a managed household and
    // an admin in a flat one — a flat household has no lesser role, and
    // making somebody an admin of a managed one is a deliberate act.
    const role = household.plan_mode === "managed" ? "reviewer" : "admin";
    await env.DB.prepare(
      `INSERT INTO household_members (household_id, user_id, role, display_name, joined_at)
       VALUES (?, ?, ?, ?, ?)
       ON CONFLICT (household_id, user_id) DO NOTHING`,
    )
      .bind(household.id, user.id, role, user.name || "", now())
      .run();
    const member = await membership(env, household.id, user.id);
    return {
      status: 200,
      body: {
        household: {
          id: household.id,
          name: household.name,
          planMode: household.plan_mode,
          role: member.role,
          members: await members(env, household.id),
        },
      },
    };
  }

  const idMatch = /^\/v2\/households\/([^/]+)$/.exec(path);
  if (idMatch) {
    const user = await requireUser(request, env);
    const householdId = decodeURIComponent(idMatch[1]);
    const member = await membership(env, householdId, user.id);

    if (method === "GET") {
      return {
        status: 200,
        body: {
          household: {
            id: member.id,
            name: member.name,
            planMode: member.plan_mode,
            role: member.role,
            inviteCode: member.role === "admin" ? member.invite_code : null,
            permission: planPermission(member.plan_mode, member.role),
            members: await members(env, householdId),
          },
        },
      };
    }

    if (method === "PATCH" || method === "PUT") {
      requireAdmin(member);
      const body = await readJSON(request);
      const name = body.name == null ? member.name : String(body.name).trim().slice(0, 80);
      let planMode = member.plan_mode;
      if (body.planMode != null) {
        if (!PLAN_MODES.includes(body.planMode)) throw bad(`planMode must be one of ${PLAN_MODES.join(", ")}`);
        planMode = body.planMode;
      }
      await env.DB.prepare(`UPDATE households SET name = ?, plan_mode = ?, updated_at = ? WHERE id = ?`)
        .bind(name, planMode, now(), householdId)
        .run();
      // Switching *out* of managed mode leaves pending proposals that can
      // never be decided, and every member can now edit the plan
      // directly. Declining them is the honest outcome; silently deleting
      // them would lose what a kid asked for with no trace.
      if (planMode === "flat" && member.plan_mode === "managed") {
        await env.DB.prepare(
          `UPDATE plan_proposals
              SET status = 'declined', decided_by = ?, decided_at = ?,
                  decision_note = 'household switched to shared planning'
            WHERE household_id = ? AND status = 'pending'`,
        )
          .bind(user.id, now(), householdId)
          .run();
      }
      return {
        status: 200,
        body: {
          household: {
            id: householdId,
            name,
            planMode,
            role: member.role,
            permission: planPermission(planMode, member.role),
            members: await members(env, householdId),
          },
        },
      };
    }
  }

  const inviteMatch = /^\/v2\/households\/([^/]+)\/invite$/.exec(path);
  if (inviteMatch && method === "POST") {
    const user = await requireUser(request, env);
    const householdId = decodeURIComponent(inviteMatch[1]);
    requireAdmin(await membership(env, householdId, user.id));
    const code = inviteCode();
    await env.DB.prepare(`UPDATE households SET invite_code = ?, updated_at = ? WHERE id = ?`)
      .bind(code, now(), householdId)
      .run();
    return { status: 200, body: { code } };
  }

  const memberMatch = /^\/v2\/households\/([^/]+)\/members\/([^/]+)$/.exec(path);
  if (memberMatch) {
    const user = await requireUser(request, env);
    const householdId = decodeURIComponent(memberMatch[1]);
    const targetId = decodeURIComponent(memberMatch[2]);
    const member = await membership(env, householdId, user.id);

    if (method === "PATCH" || method === "PUT") {
      requireAdmin(member);
      const body = await readJSON(request);
      if (!ROLES.includes(body.role)) throw bad(`role must be one of ${ROLES.join(", ")}`);
      if (body.role !== "admin") await assertNotLastAdmin(env, householdId, targetId);
      const changed = await env.DB.prepare(
        `UPDATE household_members SET role = ? WHERE household_id = ? AND user_id = ?`,
      )
        .bind(body.role, householdId, targetId)
        .run();
      if (!changed.meta?.changes) throw notFound("that person is not in this household");
      return { status: 200, body: { members: await members(env, householdId) } };
    }

    if (method === "DELETE") {
      // Leaving is always allowed; removing somebody else needs admin.
      if (targetId !== user.id) requireAdmin(member);
      await assertNotLastAdmin(env, householdId, targetId);
      await env.DB.prepare(`DELETE FROM household_members WHERE household_id = ? AND user_id = ?`)
        .bind(householdId, targetId)
        .run();
      return { status: 200, body: { removed: targetId } };
    }
  }

  const planMatch = /^\/v2\/households\/([^/]+)\/plan$/.exec(path);
  if (planMatch) {
    const user = await requireUser(request, env);
    const householdId = decodeURIComponent(planMatch[1]);
    const member = await membership(env, householdId, user.id);
    const url = new URL(request.url);

    if (method === "GET") {
      return {
        status: 200,
        body: {
          planMode: member.plan_mode,
          permission: planPermission(member.plan_mode, member.role),
          entries: await readPlan(env, householdId, url.searchParams.get("from"), url.searchParams.get("to")),
          pending:
            member.plan_mode === "managed"
              ? await listProposals(env, householdId, "pending")
              : [],
        },
      };
    }

    if (method === "PUT" || method === "POST") {
      const body = await readJSON(request);
      if (planPermission(member.plan_mode, member.role) === "propose") {
        const proposal = await createProposal(env, householdId, user, body, "add");
        return { status: 202, body: { proposed: proposal } };
      }
      return { status: 200, body: { entry: await writePlanEntry(env, householdId, user, body) } };
    }
  }

  const entryMatch = /^\/v2\/households\/([^/]+)\/plan\/([^/]+)$/.exec(path);
  if (entryMatch && method === "DELETE") {
    const user = await requireUser(request, env);
    const householdId = decodeURIComponent(entryMatch[1]);
    const entryId = decodeURIComponent(entryMatch[2]);
    const member = await membership(env, householdId, user.id);
    const entry = await env.DB.prepare(
      `SELECT day, slot FROM plan_entries WHERE id = ? AND household_id = ?`,
    )
      .bind(entryId, householdId)
      .first();
    if (!entry) throw notFound("no such plan entry");
    if (planPermission(member.plan_mode, member.role) === "propose") {
      const proposal = await createProposal(env, householdId, user, entry, "remove");
      return { status: 202, body: { proposed: proposal } };
    }
    await env.DB.prepare(`DELETE FROM plan_entries WHERE id = ? AND household_id = ?`)
      .bind(entryId, householdId)
      .run();
    return { status: 200, body: { removed: entryId } };
  }

  const proposalsMatch = /^\/v2\/households\/([^/]+)\/proposals$/.exec(path);
  if (proposalsMatch && method === "GET") {
    const user = await requireUser(request, env);
    const householdId = decodeURIComponent(proposalsMatch[1]);
    await membership(env, householdId, user.id);
    const status = new URL(request.url).searchParams.get("status");
    return { status: 200, body: { proposals: await listProposals(env, householdId, status) } };
  }

  const decideMatch = /^\/v2\/households\/([^/]+)\/proposals\/([^/]+)\/decide$/.exec(path);
  if (decideMatch && method === "POST") {
    const user = await requireUser(request, env);
    const householdId = decodeURIComponent(decideMatch[1]);
    requireAdmin(await membership(env, householdId, user.id));
    const body = await readJSON(request);
    return {
      status: 200,
      body: await decideProposal(env, householdId, user, decodeURIComponent(decideMatch[2]), {
        approve: body.approve !== false,
        note: body.note,
      }),
    };
  }

  return null;
}

export const _internals = { assertNotLastAdmin, cleanDay, cleanSlot, inviteCode };
