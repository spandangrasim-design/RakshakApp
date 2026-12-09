BEGIN;
ALTER TABLE public.incidents
 ADD COLUMN IF NOT EXISTS gps_latitude double precision,
 ADD COLUMN IF NOT EXISTS gps_longitude double precision,
 ADD COLUMN IF NOT EXISTS gps_accuracy_m double precision,
 ADD COLUMN IF NOT EXISTS gps_captured_at timestamptz,
 ADD COLUMN IF NOT EXISTS gps_status text;
COMMIT;
