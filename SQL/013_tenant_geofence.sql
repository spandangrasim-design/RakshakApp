ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS geofence_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS geofence_mode text NOT NULL DEFAULT 'RADIUS',
  ADD COLUMN IF NOT EXISTS geofence_center_lat double precision,
  ADD COLUMN IF NOT EXISTS geofence_center_lng double precision,
  ADD COLUMN IF NOT EXISTS geofence_radius_m double precision,
  ADD COLUMN IF NOT EXISTS geofence_polygon jsonb;
