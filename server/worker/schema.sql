-- Cookery schema (Cloudflare D1, SQLite).
--
-- Apply to a fresh database with:
--   wrangler d1 execute pantry-recipes --remote --file=schema.sql
--
-- An existing database is moved forward by the numbered files in
-- migrations/ instead; this file is the end state they add up to.
--
-- Layout, in the order the sections appear:
--   1. Recipes        catalogue, categorised, searchable
--   2. Accounts       users, identities, sessions, email tokens
--   3. Households     membership and the two planning tiers
--   4. Ratings        public scores plus what a person liked and did not
--   5. Taste groups   per-user taste vectors and the clusters over them
--   6. Grocery        canonical items, the product catalogue, embeddings
--   7. Imports        recipes pulled in from a social link
--   8. Images         resolved product photos

-- =====================================================================
-- 1. RECIPES
-- =====================================================================

-- Facets are the axes a recipe is filed under. Keeping them in one table
-- with a `facet` column, rather than one table per axis, is what lets the
-- browse endpoint take a list of (facet, slug) pairs and answer them all
-- with a single join.
--
--   course   what the dish is        chicken, pasta, dessert
--   cuisine  where it is from        italian, thai, mexican
--   diet     who can eat it          vegan, gluten-free, dairy-free
--   method   how it is cooked        one-pot, slow-cooker, no-cook, grill
--   time     how long it takes       under-15, under-30, under-60, longer
--   occasion when it gets made       weeknight, meal-prep, party, holiday
CREATE TABLE IF NOT EXISTS categories (
  id INTEGER PRIMARY KEY,
  facet TEXT NOT NULL,
  slug TEXT NOT NULL,
  title TEXT NOT NULL,
  icon TEXT NOT NULL DEFAULT '',
  sort INTEGER NOT NULL DEFAULT 0,
  recipe_count INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_categories_facet_slug ON categories(facet, slug);
CREATE INDEX IF NOT EXISTS idx_categories_facet_sort ON categories(facet, sort, id);

CREATE TABLE IF NOT EXISTS recipes (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  -- Denormalised titles, kept because every listing row shows them and a
  -- join per row to print one word is not worth it. `course_id` and
  -- `cuisine_id` are what the queries actually filter on.
  category TEXT NOT NULL DEFAULT '',
  area TEXT NOT NULL DEFAULT '',
  course_id INTEGER REFERENCES categories(id),
  cuisine_id INTEGER REFERENCES categories(id),
  instructions TEXT NOT NULL DEFAULT '',
  thumb_url TEXT,
  youtube_url TEXT,
  tags TEXT,
  source TEXT NOT NULL DEFAULT 'themealdb',
  -- Where the row came from: 'corpus' for a seeded cookbook, 'social' for
  -- a link somebody shared, 'user' for one typed in by hand.
  origin TEXT NOT NULL DEFAULT 'corpus',
  submitted_by TEXT REFERENCES users(id),
  -- 'public' is browsable by everyone; 'household' only by the household
  -- that imported it; 'private' only by its author.
  visibility TEXT NOT NULL DEFAULT 'public',
  minutes INTEGER,
  servings INTEGER,
  difficulty INTEGER,
  ingredient_count INTEGER NOT NULL DEFAULT 0,
  -- Running aggregates of `ratings`, maintained on every rating write so a
  -- listing never has to aggregate a million rows to sort by score.
  rating_sum INTEGER NOT NULL DEFAULT 0,
  rating_count INTEGER NOT NULL DEFAULT 0,
  rating_avg REAL NOT NULL DEFAULT 0,
  -- Wilson lower bound on the ratings. This, not `rating_avg`, is what
  -- "best" sorts by: one five-star rating should not outrank two hundred
  -- four-star ones, and an average cannot express that.
  score REAL NOT NULL DEFAULT 0,
  save_count INTEGER NOT NULL DEFAULT 0,
  cook_count INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);

-- The browse indexes. Each is (filter, sort, id): SQLite can then walk the
-- index in order and stop at LIMIT without sorting anything, which is the
-- whole reason a category page answers in milliseconds over 144k rows.
CREATE INDEX IF NOT EXISTS idx_recipes_course_score ON recipes(course_id, score DESC, id);
CREATE INDEX IF NOT EXISTS idx_recipes_cuisine_score ON recipes(cuisine_id, score DESC, id);
CREATE INDEX IF NOT EXISTS idx_recipes_course_recent ON recipes(course_id, created_at DESC, id);
CREATE INDEX IF NOT EXISTS idx_recipes_visibility_score ON recipes(visibility, score DESC, id);
CREATE INDEX IF NOT EXISTS idx_recipes_origin ON recipes(origin, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_recipes_submitted_by ON recipes(submitted_by, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_recipes_category ON recipes(category);
CREATE INDEX IF NOT EXISTS idx_recipes_name ON recipes(name);

CREATE TABLE IF NOT EXISTS recipe_categories (
  recipe_id TEXT NOT NULL,
  category_id INTEGER NOT NULL,
  facet TEXT NOT NULL,
  PRIMARY KEY (recipe_id, category_id)
);
-- (facet, category_id) leads so "every vegan recipe" is one index range.
CREATE INDEX IF NOT EXISTS idx_recipe_categories_lookup
  ON recipe_categories(facet, category_id, recipe_id);

CREATE TABLE IF NOT EXISTS ingredients (
  recipe_id TEXT NOT NULL,
  position INTEGER NOT NULL,
  name TEXT NOT NULL,
  measure TEXT NOT NULL DEFAULT '',
  -- Set once the name resolves against the grocery catalogue, so "what can
  -- I cook from my pantry" is an integer join rather than string matching
  -- a million rows.
  item_id INTEGER REFERENCES grocery_items(id),
  PRIMARY KEY (recipe_id, position)
);
CREATE INDEX IF NOT EXISTS idx_ingredients_name ON ingredients(name);
CREATE INDEX IF NOT EXISTS idx_ingredients_recipe ON ingredients(recipe_id);
CREATE INDEX IF NOT EXISTS idx_ingredients_item ON ingredients(item_id, recipe_id);

-- Full-text search over the fields a person actually types at. External
-- content would keep this smaller, but D1 has no triggers on a table this
-- large without a long backfill, so the rows are duplicated in and kept in
-- step by the writer.
CREATE VIRTUAL TABLE IF NOT EXISTS recipes_fts USING fts5(
  recipe_id UNINDEXED,
  name,
  tags,
  ingredient_names,
  tokenize = 'unicode61 remove_diacritics 2'
);

-- =====================================================================
-- 2. ACCOUNTS
-- =====================================================================

-- One row per person. `email` is the account key across every sign-in
-- method: signing in with Apple and later with Google on the same verified
-- address lands on the same user rather than making a second one.
CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  email TEXT NOT NULL,
  email_normalized TEXT NOT NULL,
  email_verified INTEGER NOT NULL DEFAULT 0,
  display_name TEXT NOT NULL DEFAULT '',
  avatar_url TEXT,
  -- PBKDF2-SHA256. Null for an account that has only ever used Apple or
  -- Google; such an account can add a password later.
  password_hash TEXT,
  password_salt TEXT,
  password_iterations INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'active',
  created_at INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email ON users(email_normalized);

-- Sign-in methods attached to a user. ('apple', <sub>), ('google', <sub>),
-- ('password', <normalised email>).
CREATE TABLE IF NOT EXISTS identities (
  provider TEXT NOT NULL,
  subject TEXT NOT NULL,
  user_id TEXT NOT NULL REFERENCES users(id),
  email TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL DEFAULT 0,
  last_used_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (provider, subject)
);
CREATE INDEX IF NOT EXISTS idx_identities_user ON identities(user_id);

-- Only the SHA-256 of a session token is stored. A dump of this table
-- cannot be replayed as a login.
CREATE TABLE IF NOT EXISTS sessions (
  token_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  created_at INTEGER NOT NULL DEFAULT 0,
  expires_at INTEGER NOT NULL DEFAULT 0,
  revoked_at INTEGER,
  device TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_sessions_user ON sessions(user_id, expires_at DESC);

-- Email confirmation and password reset. Hashed for the same reason as
-- sessions, single-use through `used_at`, and short-lived through
-- `expires_at`. `kind` is 'verify' or 'reset'.
CREATE TABLE IF NOT EXISTS email_tokens (
  token_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  kind TEXT NOT NULL,
  email TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT 0,
  expires_at INTEGER NOT NULL DEFAULT 0,
  used_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_email_tokens_user ON email_tokens(user_id, kind, created_at DESC);

-- =====================================================================
-- 3. HOUSEHOLDS AND PLANNING TIERS
-- =====================================================================

-- `plan_mode` is the whole of the tiers feature:
--
--   'flat'     every member has the same privileges. Anybody schedules a
--              meal, anybody removes one. This is the default and the
--              right answer for a couple or a share house.
--
--   'managed'  admins (parents) decide, reviewers (kids) propose. A
--              reviewer's change lands in `plan_proposals` as 'pending'
--              instead of on the plan, and an admin approves or declines
--              it.
CREATE TABLE IF NOT EXISTS households (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL DEFAULT '',
  plan_mode TEXT NOT NULL DEFAULT 'flat',
  invite_code TEXT,
  created_by TEXT REFERENCES users(id),
  created_at INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_households_invite ON households(invite_code);

-- `role` is 'admin' or 'reviewer'. In 'flat' mode the column is still
-- written and still true — it is who may change the household's settings —
-- but it does not gate the plan. In 'managed' mode it gates both.
--
-- A household always keeps at least one admin; the demote and remove paths
-- refuse the request that would empty it.
CREATE TABLE IF NOT EXISTS household_members (
  household_id TEXT NOT NULL REFERENCES households(id),
  user_id TEXT NOT NULL REFERENCES users(id),
  role TEXT NOT NULL DEFAULT 'admin',
  display_name TEXT NOT NULL DEFAULT '',
  joined_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (household_id, user_id)
);
CREATE INDEX IF NOT EXISTS idx_household_members_user ON household_members(user_id);

-- The meal plan itself. One row per (household, date, slot).
CREATE TABLE IF NOT EXISTS plan_entries (
  id TEXT PRIMARY KEY,
  household_id TEXT NOT NULL REFERENCES households(id),
  day TEXT NOT NULL,
  slot TEXT NOT NULL DEFAULT 'dinner',
  recipe_id TEXT REFERENCES recipes(id),
  title TEXT NOT NULL DEFAULT '',
  servings INTEGER,
  added_by TEXT REFERENCES users(id),
  created_at INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_plan_entries_slot
  ON plan_entries(household_id, day, slot);
CREATE INDEX IF NOT EXISTS idx_plan_entries_household_day
  ON plan_entries(household_id, day);

-- What a reviewer's edit becomes in 'managed' mode. `action` is 'add' or
-- 'remove'; `status` is 'pending', 'approved' or 'declined'.
CREATE TABLE IF NOT EXISTS plan_proposals (
  id TEXT PRIMARY KEY,
  household_id TEXT NOT NULL REFERENCES households(id),
  action TEXT NOT NULL DEFAULT 'add',
  day TEXT NOT NULL,
  slot TEXT NOT NULL DEFAULT 'dinner',
  recipe_id TEXT REFERENCES recipes(id),
  title TEXT NOT NULL DEFAULT '',
  servings INTEGER,
  note TEXT NOT NULL DEFAULT '',
  proposed_by TEXT NOT NULL REFERENCES users(id),
  status TEXT NOT NULL DEFAULT 'pending',
  decided_by TEXT REFERENCES users(id),
  decided_at INTEGER,
  decision_note TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_plan_proposals_queue
  ON plan_proposals(household_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_plan_proposals_author
  ON plan_proposals(proposed_by, created_at DESC);

-- =====================================================================
-- 4. RATINGS
-- =====================================================================

-- One row per person per recipe, rewritten in place when they change their
-- mind. `score` is 1-5.
--
-- `liked` and `disliked` are comma-separated aspect slugs from a fixed
-- list (see ASPECTS in src/ratings.js) — "what you liked and what you
-- didn't" as structured data rather than only prose, because a free-text
-- note cannot be aggregated into "people find this saltier than it reads".
CREATE TABLE IF NOT EXISTS ratings (
  user_id TEXT NOT NULL REFERENCES users(id),
  recipe_id TEXT NOT NULL REFERENCES recipes(id),
  score INTEGER NOT NULL,
  liked TEXT NOT NULL DEFAULT '',
  disliked TEXT NOT NULL DEFAULT '',
  note TEXT NOT NULL DEFAULT '',
  would_cook_again INTEGER,
  created_at INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, recipe_id)
);
CREATE INDEX IF NOT EXISTS idx_ratings_recipe ON ratings(recipe_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_ratings_user ON ratings(user_id, updated_at DESC);

-- Per-recipe tallies of the aspect slugs, so the detail screen can say
-- "34 people called this quick, 6 called it bland" without scanning the
-- ratings.
CREATE TABLE IF NOT EXISTS rating_aspects (
  recipe_id TEXT NOT NULL REFERENCES recipes(id),
  aspect TEXT NOT NULL,
  liked_count INTEGER NOT NULL DEFAULT 0,
  disliked_count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (recipe_id, aspect)
);

-- =====================================================================
-- 5. TASTE GROUPS
-- =====================================================================

-- A person's taste as one float32 vector, built from what they rated (see
-- src/taste.js for the axes). Stored as a BLOB because D1 has no array
-- type and 4 bytes a dimension beats a row a dimension by a long way.
CREATE TABLE IF NOT EXISTS user_taste (
  user_id TEXT PRIMARY KEY REFERENCES users(id),
  vector BLOB NOT NULL,
  dims INTEGER NOT NULL,
  rating_count INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);

-- The clusters. Recomputed in a batch by POST /taste/recompute rather than
-- on every rating: k-means over the whole user set is not a request-path
-- amount of work, and a person's group does not need to move the second
-- they rate something.
CREATE TABLE IF NOT EXISTS taste_groups (
  id INTEGER PRIMARY KEY,
  label TEXT NOT NULL DEFAULT '',
  summary TEXT NOT NULL DEFAULT '',
  centroid BLOB NOT NULL,
  dims INTEGER NOT NULL,
  member_count INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);

-- Which groups a person belongs to, strongest first. Membership is not
-- exclusive: somebody can sit between two clusters and get recommendations
-- weighted from both.
CREATE TABLE IF NOT EXISTS user_groups (
  user_id TEXT NOT NULL REFERENCES users(id),
  group_id INTEGER NOT NULL REFERENCES taste_groups(id),
  affinity REAL NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, group_id)
);
CREATE INDEX IF NOT EXISTS idx_user_groups_group ON user_groups(group_id, affinity DESC);

-- What each group rated well, maintained alongside the clustering. This is
-- the recommendation table: "people whose taste looks like yours rated
-- these highly" is one indexed read, not a join across every rating.
CREATE TABLE IF NOT EXISTS group_recipe_scores (
  group_id INTEGER NOT NULL REFERENCES taste_groups(id),
  recipe_id TEXT NOT NULL REFERENCES recipes(id),
  score REAL NOT NULL DEFAULT 0,
  rating_count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (group_id, recipe_id)
);
CREATE INDEX IF NOT EXISTS idx_group_recipe_scores_rank
  ON group_recipe_scores(group_id, score DESC, recipe_id);

-- =====================================================================
-- 6. GROCERY CATALOGUE
-- =====================================================================

-- A tree, one row per node, `parent_id` null at the top. Two levels are
-- used today (aisle -> section) but nothing here caps it at two.
CREATE TABLE IF NOT EXISTS grocery_categories (
  id INTEGER PRIMARY KEY,
  slug TEXT NOT NULL UNIQUE,
  title TEXT NOT NULL,
  parent_id INTEGER REFERENCES grocery_categories(id),
  aisle TEXT NOT NULL DEFAULT 'other',
  icon TEXT NOT NULL DEFAULT '',
  sort INTEGER NOT NULL DEFAULT 0,
  item_count INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_grocery_categories_parent
  ON grocery_categories(parent_id, sort, id);

-- Canonical items: what a shopper *calls* the food, one row per thing,
-- brand-free. "whole milk", not "Horizon Organic Whole Milk 1 gal". The
-- pantry stores these; products below point at them.
--
-- `embedding` is a float32 BLOB over `keywords` plus the name. This table
-- is small enough — thousands, not hundreds of thousands — that a Worker
-- can cosine every row in a few milliseconds, which is why the vectors
-- live here and not on `grocery_products`.
CREATE TABLE IF NOT EXISTS grocery_items (
  id INTEGER PRIMARY KEY,
  slug TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  plural TEXT NOT NULL DEFAULT '',
  category_id INTEGER REFERENCES grocery_categories(id),
  aisle TEXT NOT NULL DEFAULT 'other',
  -- Comma-separated search terms: synonyms, regional names, the
  -- abbreviations that turn up on a till receipt ("whl mlk").
  keywords TEXT NOT NULL DEFAULT '',
  default_unit TEXT NOT NULL DEFAULT '',
  density_g_ml REAL,
  shelf_life_days INTEGER,
  perishable INTEGER NOT NULL DEFAULT 0,
  image_url TEXT,
  embedding BLOB,
  embedding_dims INTEGER NOT NULL DEFAULT 0,
  product_count INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_grocery_items_category
  ON grocery_items(category_id, name);
CREATE INDEX IF NOT EXISTS idx_grocery_items_aisle ON grocery_items(aisle, name);
CREATE INDEX IF NOT EXISTS idx_grocery_items_name ON grocery_items(name);

CREATE VIRTUAL TABLE IF NOT EXISTS grocery_items_fts USING fts5(
  item_id UNINDEXED,
  name,
  keywords,
  tokenize = 'unicode61 remove_diacritics 2'
);

-- Real packages, from Open Food Facts. This is what label text is matched
-- against: the words the scanner reads off a jar are brand and product
-- words, and they only exist here.
CREATE TABLE IF NOT EXISTS grocery_products (
  gtin TEXT PRIMARY KEY,
  item_id INTEGER REFERENCES grocery_items(id),
  brand TEXT NOT NULL DEFAULT '',
  product_name TEXT NOT NULL DEFAULT '',
  -- Lowercased, punctuation-stripped `brand + product_name`. The lexical
  -- matcher compares against this, never against the display fields.
  normalized TEXT NOT NULL DEFAULT '',
  size_amount REAL,
  size_unit TEXT NOT NULL DEFAULT '',
  size_text TEXT NOT NULL DEFAULT '',
  quantity_text TEXT NOT NULL DEFAULT '',
  off_categories TEXT NOT NULL DEFAULT '',
  countries TEXT NOT NULL DEFAULT '',
  lang TEXT NOT NULL DEFAULT '',
  image_url TEXT,
  -- Open Food Facts' own completeness/scan popularity, used to break ties:
  -- between two equally good text matches the one people actually buy is
  -- the better guess.
  popularity INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_grocery_products_item
  ON grocery_products(item_id, popularity DESC);
CREATE INDEX IF NOT EXISTS idx_grocery_products_brand
  ON grocery_products(brand, popularity DESC);

CREATE VIRTUAL TABLE IF NOT EXISTS grocery_products_fts USING fts5(
  gtin UNINDEXED,
  normalized,
  brand,
  tokenize = 'unicode61 remove_diacritics 2'
);

-- Every label the matcher has already resolved, keyed by the normalised
-- text the scanner read. A shelf photographed twice costs one match.
CREATE TABLE IF NOT EXISTS label_matches (
  label TEXT PRIMARY KEY,
  item_id INTEGER REFERENCES grocery_items(id),
  gtin TEXT,
  confidence REAL NOT NULL DEFAULT 0,
  method TEXT NOT NULL DEFAULT '',
  hits INTEGER NOT NULL DEFAULT 1,
  updated_at INTEGER NOT NULL DEFAULT 0
);

-- USDA FoodData Central's branded foods used to be declared here. They are
-- not any more: the table lives on its own D1 database, created by
-- migrations/0004_usda_standalone.sql and bound as USDA_DB.
--
-- Not a preference. A D1 database is capped at 500 MB on the Workers Free
-- plan, and the recipes, the Open Food Facts catalogue and 300k USDA rows
-- came to 518 MB together — every write then failed with "Exceeded maximum
-- DB size" until the table was moved out. Declaring it here again would
-- rebuild it in the wrong database the next time this file is applied.
--
-- Nothing joins across the two. `usdaByGTIN` in src/grocery.js is an exact
-- hit on `gtin13` returning an `item_id`, which the caller hydrates from
-- this database; it falls back to DB when USDA_DB is not bound, which is
-- what the tests run against.

-- =====================================================================
-- 7. RECIPE IMPORTS
-- =====================================================================

-- One row per person per shared link. Kept after the import succeeds so
-- the same URL shared twice returns the recipe already made instead of
-- paying for the fetch and the model again.
--
-- `quality` and `confidence` are how good the read was, so the app can say
-- whether a recipe came out of the publisher's own markup or was pieced
-- together from a caption.
CREATE TABLE IF NOT EXISTS recipe_imports (
  id TEXT PRIMARY KEY,
  url TEXT NOT NULL,
  url_key TEXT NOT NULL,
  platform TEXT NOT NULL DEFAULT '',
  user_id TEXT REFERENCES users(id),
  household_id TEXT REFERENCES households(id),
  recipe_id TEXT REFERENCES recipes(id),
  status TEXT NOT NULL DEFAULT 'pending',
  method TEXT NOT NULL DEFAULT '',
  quality TEXT NOT NULL DEFAULT '',
  confidence REAL NOT NULL DEFAULT 0,
  error TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0
);
-- Unique per person, not per link. It used to be unique on `url_key`
-- alone, which made a link one row for everybody: the second person to
-- share a reel took the row out of the first person's history and got no
-- history entry of their own. See migrations/0006_import_history.sql.
CREATE UNIQUE INDEX IF NOT EXISTS idx_recipe_imports_user_url
  ON recipe_imports(user_id, url_key);
-- Still needed on its own for the cross-account "has anyone imported this
-- link already?" lookup.
CREATE INDEX IF NOT EXISTS idx_recipe_imports_key ON recipe_imports(url_key);
CREATE INDEX IF NOT EXISTS idx_recipe_imports_user
  ON recipe_imports(user_id, created_at DESC);

-- =====================================================================
-- 8. IMAGES
-- =====================================================================

-- Resolved product photos, keyed by the cleaned grocery name.
--
-- An empty `url` is a remembered miss, not a gap: without it every name that
-- has no photo anywhere is looked up upstream again on every request.
CREATE TABLE IF NOT EXISTS product_images (
  name TEXT PRIMARY KEY,
  url TEXT NOT NULL DEFAULT '',
  resolved_at INTEGER NOT NULL DEFAULT 0
);

-- =====================================================================
-- 9. HOUSEHOLD PROFILE
-- =====================================================================

-- How many people this account cooks for. One row per account, written
-- whole from the app. `household_size` drives portions; the people below
-- carry the names and restrictions.
CREATE TABLE IF NOT EXISTS user_profiles (
  user_id TEXT PRIMARY KEY REFERENCES users(id),
  household_size INTEGER NOT NULL DEFAULT 2,
  diets TEXT NOT NULL DEFAULT '[]',
  updated_at INTEGER NOT NULL DEFAULT 0
);

-- The people behind that number: a name and their dietary restrictions.
-- `diets` and `allergens` are JSON arrays of the app's raw slugs, stored
-- opaquely — the server filters recipes by *recipe* facets, never by these,
-- so it has no reason to constrain the vocabulary and every reason not to
-- drop a slug a newer app added.
CREATE TABLE IF NOT EXISTS user_people (
  id TEXT NOT NULL,
  user_id TEXT NOT NULL REFERENCES users(id),
  name TEXT NOT NULL DEFAULT '',
  diets TEXT NOT NULL DEFAULT '[]',
  allergens TEXT NOT NULL DEFAULT '[]',
  position INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, id)
);

-- =====================================================================
-- 10. SCAN LIMITS
-- =====================================================================

-- Model-backed scans per account per UTC day; see claimScan in src/scan.js.
-- The row with user_id "*" is the total across all accounts.
CREATE TABLE IF NOT EXISTS scan_daily (
  user_id TEXT NOT NULL,
  day TEXT NOT NULL,
  count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, day)
);
