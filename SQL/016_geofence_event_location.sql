-- 016: remember WHERE a blocked / trial-blocked check happened (for the "Geofence alerts" map)
ALTER TABLE public.geofence_events ADD COLUMN IF NOT EXISTS lat double precision;
ALTER TABLE public.geofence_events ADD COLUMN IF NOT EXISTS lng double precision;
