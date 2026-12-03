-- 020 rollback (only if you really want to remove assignment groups; incidents keep everything else)
ALTER TABLE incidents DROP COLUMN IF EXISTS assignment_group_id;
DROP TABLE IF EXISTS assignment_groups;
