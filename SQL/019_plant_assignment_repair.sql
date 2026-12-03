-- 019: ONE-TIME repair. A plant's users and a user's plants were stored in two places that could disagree.
-- This merges both directions (only ADDS, never removes anyone). Safe to run twice.
-- Optional check first: how many plants disagree today?
--   SELECT p.name, p.tenant_id,
--          (SELECT count(*) FROM guards g WHERE g.tenant_id=p.tenant_id AND lower(btrim(p.name)) = ANY(SELECT lower(btrim(x)) FROM unnest(coalesce(g.assigned_plants,'{}')) x)) AS users_by_name,
--          coalesce(array_length(p.assigned_guard_ids,1),0) AS users_by_id
--   FROM plants p ORDER BY 2,1;

BEGIN;

-- 1) plants.assigned_guard_ids  += users that list the plant by name
UPDATE plants p
SET assigned_guard_ids = ARRAY(
  SELECT DISTINCT x::uuid FROM unnest(
    coalesce(p.assigned_guard_ids, '{}')::text[]
    || ARRAY(SELECT g.guard_id::text FROM guards g
             WHERE g.tenant_id = p.tenant_id
               AND lower(btrim(p.name)) = ANY (SELECT lower(btrim(n)) FROM unnest(coalesce(g.assigned_plants, '{}')) n))
  ) AS x
);

-- 2) guards.assigned_plants  += plants that list the user by id
UPDATE guards g
SET assigned_plants = ARRAY(
  SELECT DISTINCT n FROM unnest(
    coalesce(g.assigned_plants, '{}')
    || ARRAY(SELECT p.name FROM plants p
             WHERE p.tenant_id = g.tenant_id
               AND g.guard_id::text = ANY (coalesce(p.assigned_guard_ids, '{}')::text[]))
  ) AS n
)
WHERE EXISTS (SELECT 1 FROM plants p WHERE p.tenant_id = g.tenant_id AND g.guard_id::text = ANY (coalesce(p.assigned_guard_ids, '{}')::text[]));

COMMIT;
