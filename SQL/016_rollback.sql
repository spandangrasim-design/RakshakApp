-- 016 rollback
ALTER TABLE public.geofence_events DROP COLUMN IF EXISTS lat;
ALTER TABLE public.geofence_events DROP COLUMN IF EXISTS lng;
