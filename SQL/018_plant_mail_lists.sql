-- 018: mail lists on each Plant (no login needed). Additive; empty by default.
ALTER TABLE plants ADD COLUMN IF NOT EXISTS to_emails TEXT NOT NULL DEFAULT '';
ALTER TABLE plants ADD COLUMN IF NOT EXISTS cc_emails TEXT NOT NULL DEFAULT '';
