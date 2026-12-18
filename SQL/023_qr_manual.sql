-- Phase 18 step 2: manual (QR damaged) stops. Additive and safe to run more than once.
ALTER TABLE public.scans       ADD COLUMN IF NOT EXISTS is_manual     boolean NOT NULL DEFAULT false;
ALTER TABLE public.scans       ADD COLUMN IF NOT EXISTS manual_reason text;
ALTER TABLE public.scans       ADD COLUMN IF NOT EXISTS manual_note   text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_at     timestamptz;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_reason text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_note   text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_by     text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_photo  text;
