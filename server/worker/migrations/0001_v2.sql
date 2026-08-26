-- Move the live database (144k recipes) to the v2 schema.
--
--   wrangler d1 execute pantry-recipes --remote --file=migrations/0001_v2.sql
--   wrangler d1 execute pantry-recipes --remote --file=schema.sql
--
-- Run this file first, then schema.sql: this one adds the columns SQLite
-- cannot add through CREATE TABLE IF NOT EXISTS, and schema.sql creates
-- everything that is genuinely new.
--
-- Every statement is written to be safe to run twice. SQLite has no
-- ADD COLUMN IF NOT EXISTS, so a re-run reports "duplicate column name"
-- per line and changes nothing — that error is the no-op, not a failure.

ALTER TABLE recipes ADD COLUMN course_id INTEGER;
ALTER TABLE recipes ADD COLUMN cuisine_id INTEGER;
ALTER TABLE recipes ADD COLUMN origin TEXT NOT NULL DEFAULT 'corpus';
ALTER TABLE recipes ADD COLUMN submitted_by TEXT;
ALTER TABLE recipes ADD COLUMN visibility TEXT NOT NULL DEFAULT 'public';
ALTER TABLE recipes ADD COLUMN minutes INTEGER;
ALTER TABLE recipes ADD COLUMN servings INTEGER;
ALTER TABLE recipes ADD COLUMN difficulty INTEGER;
ALTER TABLE recipes ADD COLUMN ingredient_count INTEGER NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN rating_sum INTEGER NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN rating_count INTEGER NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN rating_avg REAL NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN score REAL NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN save_count INTEGER NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN cook_count INTEGER NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN created_at INTEGER NOT NULL DEFAULT 0;
ALTER TABLE recipes ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0;

ALTER TABLE ingredients ADD COLUMN item_id INTEGER;
