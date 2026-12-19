-- Phase 20: how an incident's location was set. NULL = live GPS, 'MAP_PIN' = hand-placed pin (additive, nullable, safe to run twice)
alter table public.incidents add column if not exists gps_source text;
