-- 015: geofence boundaries (polygons). Additive and safe: existing circle fences are untouched.
-- Run in the Supabase SQL editor. Undo: SQL/015_rollback.sql
ALTER TABLE public.geofences
  ADD COLUMN IF NOT EXISTS shape    text  NOT NULL DEFAULT 'CIRCLE',
  ADD COLUMN IF NOT EXISTS boundary jsonb;

ALTER TABLE public.geofences DROP CONSTRAINT IF EXISTS geofences_shape_chk;
ALTER TABLE public.geofences ADD CONSTRAINT geofences_shape_chk CHECK (
  (shape = 'CIRCLE'  AND boundary IS NULL)
  OR
  (shape = 'POLYGON' AND boundary IS NOT NULL AND jsonb_typeof(boundary) = 'array'
                     AND jsonb_array_length(boundary) BETWEEN 3 AND 200)
);
