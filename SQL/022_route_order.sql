-- Phase 18 step 1: per-route "scan in order" switch. Additive and safe to run more than once.
ALTER TABLE public.rounds ADD COLUMN IF NOT EXISTS require_order boolean NOT NULL DEFAULT false;
