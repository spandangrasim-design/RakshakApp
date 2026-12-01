-- Undo 015. Delete drawn-boundary fences first (they cannot exist without the columns).
DELETE FROM public.geofences WHERE shape = 'POLYGON';
ALTER TABLE public.geofences DROP CONSTRAINT IF EXISTS geofences_shape_chk;
ALTER TABLE public.geofences DROP COLUMN IF EXISTS boundary, DROP COLUMN IF EXISTS shape;
