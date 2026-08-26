-- USDA FoodData Central branded foods: manufacturer-submitted label text.
--
-- Additive only. Nothing already in the catalogue changes, and a deployment
-- that never runs scripts/load_usda_branded.py simply has an empty table:
-- every read of it in src/grocery.js is a fallback behind grocery_products.

CREATE TABLE IF NOT EXISTS usda_foods (
  gtin13 TEXT PRIMARY KEY,
  gtin TEXT NOT NULL DEFAULT '',
  fdc_id INTEGER NOT NULL DEFAULT 0,
  item_id INTEGER REFERENCES grocery_items(id),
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
