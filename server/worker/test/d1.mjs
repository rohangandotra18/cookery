/**
 * A D1 binding backed by Node's built-in SQLite.
 *
 * The point is to test the handlers against the *real* schema and real
 * SQL — FTS5 tables, the keyset cursor comparisons, the ON CONFLICT
 * upserts, the aggregate recomputes — rather than against a hand-written
 * fake that agrees with whatever the code happens to do.
 *
 * D1's surface is small: prepare().bind().run()/first()/all(), batch(),
 * and exec(). This implements those over `node:sqlite` with the same
 * return shapes, including `meta.changes`, which several handlers use to
 * detect a lost race.
 */

import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));

class Statement {
  constructor(db, sql, binds = []) {
    this.db = db;
    this.sql = sql;
    this.binds = binds;
  }

  bind(...values) {
    // D1 has no boolean or undefined; normalise the way it does so a test
    // cannot pass something the real binding would reject.
    return new Statement(
      this.db,
      this.sql,
      values.map((v) => {
        if (v === undefined) return null;
        if (typeof v === "boolean") return v ? 1 : 0;
        // D1 takes an ArrayBuffer for a BLOB; node:sqlite only takes a
        // view over one. The vectors in taste.js and grocery.js bind
        // ArrayBuffers, so the harness converts rather than making the
        // production code work around a test detail.
        if (v instanceof ArrayBuffer) return new Uint8Array(v);
        return v;
      }),
    );
  }

  #prepared() {
    return this.db.prepare(this.sql);
  }

  async run() {
    const result = this.#prepared().run(...this.binds);
    return {
      success: true,
      meta: { changes: Number(result.changes), last_row_id: Number(result.lastInsertRowid) },
    };
  }

  async first(column) {
    const row = this.#prepared().get(...this.binds);
    if (!row) return null;
    return column ? row[column] : { ...row };
  }

  async all() {
    const rows = this.#prepared().all(...this.binds).map((row) => ({ ...row }));
    return { success: true, results: rows, meta: { changes: 0 } };
  }
}

class D1 {
  constructor(db) {
    this.db = db;
  }

  prepare(sql) {
    return new Statement(this.db, sql);
  }

  async batch(statements) {
    // D1 runs a batch in one implicit transaction; so does this, which is
    // what makes "the batch threw halfway" behave the same in a test.
    this.db.exec("BEGIN");
    try {
      const out = [];
      for (const statement of statements) out.push(await statement.run());
      this.db.exec("COMMIT");
      return out;
    } catch (error) {
      this.db.exec("ROLLBACK");
      throw error;
    }
  }

  async exec(sql) {
    this.db.exec(sql);
    return { count: 0, duration: 0 };
  }
}

/**
 * Apply schema.sql, minus the things SQLite will not take from it.
 *
 * The file is written for D1 and declares foreign keys against tables that
 * appear later in the same file. D1 does not enforce them by default;
 * plain SQLite parses them the same way but the ordering makes the file
 * unrunnable as one script, so the statements are applied one at a time
 * and a REFERENCES to a not-yet-created table is harmless.
 */
export function freshDB({ schema = "schema.sql", extra = ["migrations/0004_usda_standalone.sql"] } = {}) {
  const db = new DatabaseSync(":memory:");
  // D1 does not enforce foreign keys unless a session asks it to, and the
  // handlers are written for that. Enforcing them here would make the
  // tests reject writes the deployed Worker accepts, which is a fake
  // failure and — worse — hides the real ones behind it.
  db.exec("PRAGMA foreign_keys = OFF");
  const sql = readFileSync(join(here, "..", schema), "utf8");
  const statements = sql
    .split(/;\s*$/m)
    .map((s) => s.replace(/^\s*--.*$/gm, "").trim())
    .filter(Boolean);
  for (const statement of statements) db.exec(statement + ";");
  // `usda_foods` is not in schema.sql: it lives on a second D1 database,
  // because the three datasets together exceed the 500 MB per-database cap.
  // The tests run against one database, which is the fallback `usdaByGTIN`
  // takes when USDA_DB is not bound — so the table has to be here.
  for (const file of extra) {
    for (const statement of readFileSync(join(here, "..", file), "utf8")
      .split(/;\s*$/m)
      .map((s) => s.replace(/^\s*--.*$/gm, "").trim())
      .filter(Boolean)) {
      db.exec(statement + ";");
    }
  }
  return new D1(db);
}

/** An `env` shaped like the Worker's, with no AI binding unless asked. */
export function testEnv(overrides = {}) {
  return { DB: freshDB(), SEED_TOKEN: "test-token", ...overrides };
}

/** A Request, with a JSON body and an optional bearer token. */
export function req(method, path, { body, token, headers = {} } = {}) {
  const init = { method, headers: { ...headers } };
  if (body !== undefined) {
    init.body = JSON.stringify(body);
    init.headers["Content-Type"] = "application/json";
  }
  if (token) init.headers.Authorization = `Bearer ${token}`;
  return new Request(`https://pantry.test${path}`, init);
}

/** The path a handler expects: pathname with any trailing slash removed. */
export function pathOf(request) {
  return new URL(request.url).pathname.replace(/\/$/, "");
}
