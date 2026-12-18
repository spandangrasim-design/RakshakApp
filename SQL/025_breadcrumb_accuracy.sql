-- Phase 18 step 8: GPS accuracy (metres) of each breadcrumb. Additive and safe to run more than once.
ALTER TABLE public.patrol_breadcrumbs ADD COLUMN IF NOT EXISTS accuracy double precision;
