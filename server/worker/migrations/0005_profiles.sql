-- The account household profile: household size plus each person's name
-- and dietary restrictions (see section 9 of schema.sql).
--
--   wrangler d1 execute pantry-recipes --remote --file=migrations/0005_profiles.sql
--
-- Pure CREATE TABLE IF NOT EXISTS, so running it twice is a no-op.

CREATE TABLE IF NOT EXISTS user_profiles (
  user_id TEXT PRIMARY KEY REFERENCES users(id),
  household_size INTEGER NOT NULL DEFAULT 2,
  diets TEXT NOT NULL DEFAULT '[]',
  updated_at INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS user_people (
  id TEXT NOT NULL,
  user_id TEXT NOT NULL REFERENCES users(id),
  name TEXT NOT NULL DEFAULT '',
  diets TEXT NOT NULL DEFAULT '[]',
  allergens TEXT NOT NULL DEFAULT '[]',
  position INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, id)
);
