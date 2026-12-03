-- 020: assignment groups for incidents. Additive and safe to run twice.
BEGIN;

CREATE TABLE IF NOT EXISTS assignment_groups (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   UUID NOT NULL,
  name        TEXT NOT NULL,
  description TEXT,
  to_emails   TEXT NOT NULL DEFAULT '',
  cc_emails   TEXT NOT NULL DEFAULT '',
  member_ids  UUID[] NOT NULL DEFAULT '{}',
  is_active   BOOLEAN NOT NULL DEFAULT true,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS assignment_groups_tenant_name_uq ON assignment_groups (tenant_id, lower(name));
CREATE INDEX IF NOT EXISTS assignment_groups_tenant_idx ON assignment_groups (tenant_id);

-- which group an incident was sent to (the old free-text assignment_group column is reused for the display name)
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS assignment_group TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS assignment_group_id UUID REFERENCES assignment_groups(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS incidents_group_idx ON incidents (assignment_group_id);

-- Industries that already use incidents keep their current plant-based alerts: the new "Plant routing" switch is
-- turned ON for them (Super Admin can switch it off later). Assignment groups stay OFF until the Super Admin enables them.
UPDATE tenants
SET features = jsonb_set(features::jsonb, '{module_incidents,allow_plant_routing}', 'true'::jsonb, true)
WHERE (features::jsonb #>> '{module_incidents,enabled}') = 'true'
  AND (features::jsonb #> '{module_incidents,allow_plant_routing}') IS NULL;

COMMIT;
