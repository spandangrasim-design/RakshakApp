-- Phase 18 step 6: who a run was handed over to. Additive and safe to run more than once.
ALTER TABLE public.patrol_sessions ADD COLUMN IF NOT EXISTS handover_to text;
