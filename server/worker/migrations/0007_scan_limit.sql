-- How many model-backed scans each account has run per UTC day.
--
--   wrangler d1 execute pantry-recipes --remote --file=migrations/0007_scan_limit.sql
--
-- Run this before deploying: every photo scan writes to it. The row with
-- user_id "*" is the total across all accounts.

CREATE TABLE IF NOT EXISTS scan_daily (
  user_id TEXT NOT NULL,
  day TEXT NOT NULL,
  count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, day)
);
