-- ============================================================================
-- 1A. TENANT-SCOPED GEOFENCE BOUNDARIES (PLANT DEFAULT + OPTIONAL ROUND OVERRIDE)
-- ============================================================================
-- Supports either a closed polygon (JSON array of [lat, lng] or {lat, lng} points)
-- or a center coordinate + radius in meters. Enforcement is OFF by default.

ALTER TABLE public.plants
  ADD COLUMN IF NOT EXISTS geofence_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS geofence_mode text NOT NULL DEFAULT 'POLYGON', -- 'POLYGON' | 'RADIUS'
  ADD COLUMN IF NOT EXISTS geofence_polygon jsonb NULL,
  ADD COLUMN IF NOT EXISTS geofence_center_lat double precision NULL,
  ADD COLUMN IF NOT EXISTS geofence_center_lng double precision NULL,
  ADD COLUMN IF NOT EXISTS geofence_radius_m integer NULL;

ALTER TABLE public.rounds
  ADD COLUMN IF NOT EXISTS geofence_override_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS geofence_mode text NULL, -- 'POLYGON' | 'RADIUS' | NULL (inherits plant)
  ADD COLUMN IF NOT EXISTS geofence_polygon jsonb NULL,
  ADD COLUMN IF NOT EXISTS geofence_center_lat double precision NULL,
  ADD COLUMN IF NOT EXISTS geofence_center_lng double precision NULL,
  ADD COLUMN IF NOT EXISTS geofence_radius_m integer NULL;

CREATE INDEX IF NOT EXISTS idx_plants_tenant_geofence
  ON public.plants (tenant_id, geofence_enabled);

CREATE INDEX IF NOT EXISTS idx_rounds_tenant_geofence_override
  ON public.rounds (tenant_id, geofence_override_enabled);

-- ============================================================================
-- 1B. DELEGATED ADMIN RIGHTS & GRANULAR READ / READ-WRITE MODULE ACCESS
-- ============================================================================
-- Preserves existing guards.tier ('SUPER_ADMIN' | 'INDUSTRY_ADMIN' | 'USER')
-- and guards.role labels while adding explicit module access levels:
--   'NONE' | 'READ' | 'READ_WRITE'

ALTER TABLE public.guards
  ADD COLUMN IF NOT EXISTS delegated_admin_modules jsonb NULL,
  ADD COLUMN IF NOT EXISTS module_access jsonb NULL;

-- Optional normalized audit/policy table for Admin -> User/Guard module grants
CREATE TABLE IF NOT EXISTS public.guard_module_access (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  guard_id uuid NOT NULL REFERENCES public.guards(guard_id) ON DELETE CASCADE,
  module_key text NOT NULL,
  access_level text NOT NULL DEFAULT 'READ' CHECK (access_level IN ('NONE', 'READ', 'READ_WRITE')),
  granted_by_guard_id uuid NULL REFERENCES public.guards(guard_id) ON DELETE SET NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, guard_id, module_key)
);

CREATE INDEX IF NOT EXISTS idx_guard_module_access_tenant_guard
  ON public.guard_module_access (tenant_id, guard_id);