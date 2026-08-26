-- One import row per person per link, and a record of how good the read was.
--
--   wrangler d1 execute pantry-recipes --remote --file=migrations/0006_import_history.sql
--
-- Two changes, and the first is the one that matters.
--
-- `url_key` was unique across the whole database, which made a link one row
-- for everybody. That is wrong twice over: the second person to share a reel
-- took the row out of the first person's history, and a link somebody had
-- imported privately could not be imported again by anybody else — the
-- import either failed or handed over a private recipe. History is per
-- account, so the row is per account, and `url_key` keeps a plain index
-- because the cross-account "has anyone imported this?" lookup still needs
-- to be fast.
--
-- Then `quality` and `confidence`, so the app can say whether a recipe was
-- read out of the publisher's own markup or pieced together from a caption.
-- share.js writes both through a fallback, so a database that has not run
-- this file still imports; it just does not remember the quality.

DROP INDEX IF EXISTS idx_recipe_imports_url;

CREATE UNIQUE INDEX IF NOT EXISTS idx_recipe_imports_user_url
  ON recipe_imports(user_id, url_key);
CREATE INDEX IF NOT EXISTS idx_recipe_imports_key
  ON recipe_imports(url_key);

-- SQLite has no ADD COLUMN IF NOT EXISTS. These two lines are the only part
-- of this file that is not safe to run twice: on a second run they fail with
-- "duplicate column name", which is the harmless answer. A database built
-- from schema.sql already has the whole of this file and needs none of it.
ALTER TABLE recipe_imports ADD COLUMN quality TEXT NOT NULL DEFAULT '';
ALTER TABLE recipe_imports ADD COLUMN confidence REAL NOT NULL DEFAULT 0;
