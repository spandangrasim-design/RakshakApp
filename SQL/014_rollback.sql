-- =============================================================================
-- RAKSHAK  014_rollback.sql  -- undoes 014_geofencing_v2.sql
-- WARNING: deletes every geofence and every geofence event. Nothing else is touched.
-- =============================================================================
BEGIN;
DROP TRIGGER IF EXISTS geofences_bump  ON public.geofences;
DROP TRIGGER IF EXISTS geofences_touch ON public.geofences;
DROP TABLE   IF EXISTS public.geofence_events;
DROP TABLE   IF EXISTS public.geofences;
DROP FUNCTION IF EXISTS public.geofences_bump_version();
DROP FUNCTION IF EXISTS public.geofences_touch_updated_at();
ALTER TABLE public.tenants DROP CONSTRAINT IF EXISTS tenants_geofence_enforcement_chk;
ALTER TABLE public.tenants
  DROP COLUMN IF EXISTS geofence_enabled,
  DROP COLUMN IF EXISTS geofence_enforcement,
  DROP COLUMN IF EXISTS geofence_version;
COMMIT;
