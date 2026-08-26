-- `usda_foods` on its own database.
--
-- Same table as migrations/0003_usda.sql with one difference: `item_id` is a
-- plain INTEGER rather than a reference to grocery_items, because that table
-- lives in the other database and D1 enforces foreign keys — a REFERENCES to
-- a table that is not there fails every insert rather than being ignored.
--
-- The id still means the same thing. It is computed by
-- scripts/load_usda_branded.py from the same CORE_ITEMS list that numbers
-- grocery_items, so the two agree as long as both are loaded from the same
-- checkout. Nothing in src/grocery.js joins across the two databases; the
-- USDA lookup returns item_id and the caller hydrates it from the main one.

CREATE TABLE IF NOT EXISTS usda_foods (
  gtin13 TEXT PRIMARY KEY,
  gtin TEXT NOT NULL DEFAULT '',
  fdc_id INTEGER NOT NULL DEFAULT 0,
  item_id INTEGER,
  brand TEXT NOT NULL DEFAULT '',
  brand_owner TEXT NOT NULL DEFAULT '',
  description TEXT NOT NULL DEFAULT '',
  normalized TEXT NOT NULL DEFAULT '',
  ingredients TEXT NOT NULL DEFAULT '',
  serving_size REAL,
  serving_size_unit TEXT NOT NULL DEFAULT '',
  household_serving TEXT NOT NULL DEFAULT '',
  category TEXT NOT NULL DEFAULT '',
  market_country TEXT NOT NULL DEFAULT '',
  modified_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_usda_foods_item ON usda_foods(item_id);
CREATE INDEX IF NOT EXISTS idx_usda_foods_gtin ON usda_foods(gtin);
