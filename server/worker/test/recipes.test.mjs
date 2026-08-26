/**
 * Tests for the recipe endpoints in src/index.js. `npm test` in server/worker.
 *
 * The scan suites cover what the Worker does with a model's answer; this one
 * covers what it does with the *user's* text before it reaches D1. That text
 * is free-form — a recipe search field and a pantry item name — and it is
 * pasted straight into a SQL `LIKE` pattern, which has a wildcard vocabulary
 * of its own. Everything here runs against a fake `env.DB` that records the
 * statements and their bindings rather than executing them, so the assertions
 * are about the query the Worker builds, which is where the bug was.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import worker, { containsPattern } from "../src/index.js";

/** A D1 stand-in that answers nothing and remembers every prepared statement. */
function recordingDB(rows = []) {
  const statements = [];
  const db = {
    statements,
    prepare(sql) {
      const entry = { sql: sql.replace(/\s+/g, " ").trim(), binds: [] };
      const stmt = {
        bind(...binds) {
          entry.binds = binds;
          return stmt;
        },
        async all() {
          return { results: rows };
        },
        async first() {
          return rows[0] ?? null;
        },
        async run() {
          return {};
        },
      };
      statements.push(entry);
      return stmt;
    },
  };
  return db;
}

const get = (path) => new Request(`https://worker.test${path}`);

// ---- containsPattern -------------------------------------------------------

test("containsPattern neutralises LIKE's wildcards and its own escape", () => {
  assert.equal(containsPattern("milk"), "%milk%");
  assert.equal(containsPattern("2% milk"), "%2\\% milk%");
  assert.equal(containsPattern("chicken_breast"), "%chicken\\_breast%");
  // The escape character itself has to be escaped, or a trailing backslash
  // escapes the closing "%" and the pattern stops meaning "contains".
  assert.equal(containsPattern("a\\b"), "%a\\\\b%");
});

test("containsPattern leaves ordinary punctuation alone", () => {
  assert.equal(containsPattern("bangers & mash"), "%bangers & mash%");
  assert.equal(containsPattern("sam's pie"), "%sam's pie%");
});

// ---- /search.php -----------------------------------------------------------

test("a search escapes LIKE metacharacters and says so in the SQL", async () => {
  const env = { DB: recordingDB() };
  await worker.fetch(get("/search.php?s=" + encodeURIComponent("2% milk")), env);
  const search = env.DB.statements.find((s) => s.sql.startsWith("SELECT id FROM recipes"));
  assert.ok(search, "the search query ran");
  assert.deepEqual(search.binds, ["%2\\% milk%"]);
  // The pattern and the clause travel together; either alone is wrong.
  assert.match(search.sql, /LIKE \? ESCAPE '\\'/);
});

test("a lone underscore is a search for an underscore, not for everything", async () => {
  // The regression this suite exists for. Unescaped, "%_%" is LIKE's
  // any-one-character wildcard: it matched every recipe in the corpus, and the
  // endpoint answered with fifty arbitrary full recipe bodies presented as
  // hits. The ingredient listing had been fixed for exactly this; search had
  // not, and nothing compared the two.
  const env = { DB: recordingDB() };
  await worker.fetch(get("/search.php?s=" + encodeURIComponent("_")), env);
  const search = env.DB.statements.find((s) => s.sql.startsWith("SELECT id FROM recipes"));
  assert.deepEqual(search.binds, ["%\\_%"]);
});

test("search and the ingredient listing build the same pattern for the same text", async () => {
  const term = "2% milk";
  const searchEnv = { DB: recordingDB() };
  const filterEnv = { DB: recordingDB() };
  await worker.fetch(get("/search.php?s=" + encodeURIComponent(term)), searchEnv);
  await worker.fetch(get("/filter.php?i=" + encodeURIComponent(term)), filterEnv);
  const search = searchEnv.DB.statements.find((s) => s.sql.startsWith("SELECT id FROM recipes"));
  const filter = filterEnv.DB.statements.find((s) => s.sql.includes("JOIN ingredients"));
  assert.deepEqual(search.binds, filter.binds);
});

test("the ingredient listing still maps TheMealDB underscores back to spaces", async () => {
  // "chicken_breast" is the app's wire spelling for a two-word ingredient, so
  // the underscore is a separator there and must not survive as a literal.
  const env = { DB: recordingDB() };
  await worker.fetch(get("/filter.php?i=chicken_breast"), env);
  const filter = env.DB.statements.find((s) => s.sql.includes("JOIN ingredients"));
  assert.deepEqual(filter.binds, ["%chicken breast%"]);
});

test("an empty search never reaches D1", async () => {
  const env = { DB: recordingDB() };
  const res = await worker.fetch(get("/search.php"), env);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { meals: null });
  assert.equal(env.DB.statements.length, 0);
});
