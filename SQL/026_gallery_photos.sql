-- Phase 20: which incident photos came from the phone gallery (additive, nullable, safe to run twice)
alter table public.incidents add column if not exists photo_sources jsonb;
