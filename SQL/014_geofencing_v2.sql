-- =============================================================================
-- RAKSHAK  SQL/014_geofencing_v2.sql      (ADDITIVE, safe to re-run)
--
-- What this does:
--   1. tenants: adds 3 columns (Industry Admin switch = OFF, enforcement mode, version counter)
--   2. creates table  geofences        (many geofences per industry)
--   3. creates table  geofence_events  (log of allowed / blocked checks)
--   4. locks both new tables so only the backend (service_role) can touch them
--
-- What this does NOT do:
--   * does not change, delete or rewrite any existing row or column
--   * does not turn geofencing on for anyone (geofence_enabled defaults to false,
--     and the Super Admin master switch lives in tenants.features JSON, which is
--     not touched here, so it stays "off" for every tenant)
--   * does not touch the old geofence columns on plants / rounds (left in place, ignored)
--
-- Run in: Supabase -> SQL Editor.  Runs as ONE transaction: if anything fails,
-- nothing is applied.  Rollback file: 014_rollback.sql
-- =============================================================================
BEGIN;

-- 1) tenants -----------------------------------------------------------------
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS geofence_enabled     boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS geofence_enforcement text    NOT NULL DEFAULT 'ENFORCE',
  ADD COLUMN IF NOT EXISTS geofence_version     bigint  NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'tenants_geofence_enforcement_chk') THEN
    ALTER TABLE public.tenants
      ADD CONSTRAINT tenants_geofence_enforcement_chk
      CHECK (geofence_enforcement IN ('AUDIT','ENFORCE'));
  END IF;
END $$;

COMMENT ON COLUMN public.tenants.geofence_enabled IS
  'Level 2 switch: Industry Admin turned geofencing on. Only matters if Super Admin enabled features.module_geofencing.';
COMMENT ON COLUMN public.tenants.geofence_enforcement IS
  'ENFORCE = block outside the fence. AUDIT = only log what would be blocked (for pilots).';

-- 2) geofences ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.geofences (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  plant_id    uuid REFERENCES public.plants(id) ON DELETE SET NULL,
  name        text NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 120),
  site_name   text CHECK (site_name IS NULL OR char_length(site_name) <= 160),
  address     text CHECK (address   IS NULL OR char_length(address)   <= 400),
  center_lat  double precision NOT NULL CHECK (center_lat BETWEEN -90  AND 90),
  center_lng  double precision NOT NULL CHECK (center_lng BETWEEN -180 AND 180),
  radius_m    integer NOT NULL CHECK (radius_m BETWEEN 25 AND 5000),
  is_active   boolean NOT NULL DEFAULT true,
  created_by  uuid REFERENCES public.guards(guard_id) ON DELETE SET NULL,
  updated_by  uuid REFERENCES public.guards(guard_id) ON DELETE SET NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS geofences_tenant_name_uq
  ON public.geofences (tenant_id, lower(btrim(name)));
CREATE INDEX IF NOT EXISTS geofences_tenant_active_idx
  ON public.geofences (tenant_id) WHERE is_active;

-- keep updated_at fresh
CREATE OR REPLACE FUNCTION public.geofences_touch_updated_at() RETURNS trigger
LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS geofences_touch ON public.geofences;
CREATE TRIGGER geofences_touch BEFORE UPDATE ON public.geofences
  FOR EACH ROW EXECUTE FUNCTION public.geofences_touch_updated_at();

-- bump tenants.geofence_version whenever a fence changes (apps use it to refresh their cache)
CREATE OR REPLACE FUNCTION public.geofences_bump_version() RETURNS trigger
LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  UPDATE public.tenants
     SET geofence_version = geofence_version + 1
   WHERE id = COALESCE(NEW.tenant_id, OLD.tenant_id);
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS geofences_bump ON public.geofences;
CREATE TRIGGER geofences_bump AFTER INSERT OR UPDATE OR DELETE ON public.geofences
  FOR EACH ROW EXECUTE FUNCTION public.geofences_bump_version();

-- 3) geofence_events ---------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.geofence_events (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id   uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  guard_id    uuid,
  op          text NOT NULL,
  decision    text NOT NULL CHECK (decision IN ('ALLOW','BLOCK','AUDIT_BLOCK')),
  code        text,
  fence_id    uuid,
  distance_m  real,
  accuracy_m  real,
  is_mocked   boolean,
  app_build   text,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS geofence_events_tenant_time_idx
  ON public.geofence_events (tenant_id, created_at DESC);

-- 4) lock the new tables (only the backend's service key may use them) --------
ALTER TABLE public.geofences       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.geofence_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.geofences, public.geofence_events FROM anon, authenticated;
GRANT  ALL ON public.geofences, public.geofence_events TO service_role;
GRANT  USAGE, SELECT ON SEQUENCE public.geofence_events_id_seq TO service_role;

COMMIT;
