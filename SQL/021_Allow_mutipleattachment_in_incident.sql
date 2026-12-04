-- SQL/021_incident_multi_photos.sql
ALTER TABLE incidents
  ADD COLUMN IF NOT EXISTS photo_urls jsonb NOT NULL DEFAULT '[]'::jsonb;

-- Backfill existing single-photo records into photo_urls
UPDATE incidents
SET photo_urls = jsonb_build_array(photo_url)
WHERE photo_url IS NOT NULL
  AND photo_url <> ''
  AND (photo_urls IS NULL OR jsonb_array_length(photo_urls) = 0);