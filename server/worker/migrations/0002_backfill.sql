-- Backfill after 0001_v2.sql and schema.sql have both run.
--
--   wrangler d1 execute pantry-recipes --remote --file=migrations/0002_backfill.sql
--
-- Fills the derived columns from what the corpus already knows, so a
-- category page is answerable before a single person has rated anything.
-- Idempotent: every statement is a recomputation, not an increment.

-- Point every recipe at its course and cuisine rows. `categories` is
-- seeded by POST /seed?source=categories, which must run before this.
UPDATE recipes
   SET course_id = (
         SELECT c.id FROM categories c
          WHERE c.facet = 'course' AND c.slug = lower(replace(recipes.category, ' ', '-'))
       )
 WHERE recipes.category <> '';

UPDATE recipes
   SET cuisine_id = (
         SELECT c.id FROM categories c
          WHERE c.facet = 'cuisine' AND c.slug = lower(replace(recipes.area, ' ', '-'))
       )
 WHERE recipes.area <> '';

UPDATE recipes
   SET ingredient_count = (
         SELECT COUNT(*) FROM ingredients i WHERE i.recipe_id = recipes.id
       );

-- Nothing is rated yet, so seed the sort key from what is knowable: a
-- recipe with a photo and a sane ingredient count is a better first
-- impression than one with neither. Ratings overwrite this the moment they
-- exist (see bumpRecipeScore in src/ratings.js).
UPDATE recipes
   SET score = CASE WHEN thumb_url IS NOT NULL AND thumb_url <> '' THEN 0.30 ELSE 0.0 END
             + CASE WHEN youtube_url IS NOT NULL AND youtube_url <> '' THEN 0.10 ELSE 0.0 END
             + CASE WHEN length(instructions) > 200 THEN 0.10 ELSE 0.0 END
             + CASE WHEN ingredient_count BETWEEN 3 AND 18 THEN 0.10 ELSE 0.0 END
 WHERE rating_count = 0;

-- Mirror the denormalised course/cuisine into the many-to-many table so
-- the multi-facet browse query has one shape for every axis.
INSERT OR IGNORE INTO recipe_categories (recipe_id, category_id, facet)
SELECT id, course_id, 'course' FROM recipes WHERE course_id IS NOT NULL;

INSERT OR IGNORE INTO recipe_categories (recipe_id, category_id, facet)
SELECT id, cuisine_id, 'cuisine' FROM recipes WHERE cuisine_id IS NOT NULL;

UPDATE categories
   SET recipe_count = (
         SELECT COUNT(*) FROM recipe_categories rc
          WHERE rc.category_id = categories.id
       );
