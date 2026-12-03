-- 018 rollback (only if you really want to drop the plant mail lists)
ALTER TABLE plants DROP COLUMN IF EXISTS to_emails;
ALTER TABLE plants DROP COLUMN IF EXISTS cc_emails;
