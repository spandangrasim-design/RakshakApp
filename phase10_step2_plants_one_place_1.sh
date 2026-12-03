#!/usr/bin/env bash
# phase10_step2_plants_one_place.sh
# Plants are managed in ONE place (People & access). Removes the duplicate Plant section from Integrations
# and makes the server keep "plant -> users" and "user -> plants" in step.
#   * frontend AdminConfigsPage.tsx   Integrations keeps Gmail / SMTP / WhatsApp / Telegram only
#   * backend/src/index.ts            saving a plant's users also updates each user's plant list; renaming or deleting a plant
#                                     renames / removes it for its users (the link used to break on rename)
#   * SQL/019_plant_assignment_repair.sql   ONE-TIME repair: merges both lists for existing plants (only adds, never removes anyone)
# Dry run by default.
#   bash phase10_step2_plants_one_place.sh            # dry run
#   bash phase10_step2_plants_one_place.sh --apply
#   bash phase10_step2_plants_one_place.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase10_step2"
FILES="backend/src/index.ts frontend/src/pages/AdminConfigsPage.tsx"
[ -d backend/src ] && [ -d frontend/src ] && [ -d SQL ] || { echo "Run this from the repo root."; exit 1; }
grep -q "PHASE10_MAIL_GROUPS" backend/src/index.ts || { echo "STOP: run phase10_step1_mail_to_cc_bcc.sh first."; exit 1; }
if [ "$MODE" = "--undo" ]; then
  [ -d "$BK" ] || { echo "No backup found."; exit 1; }
  for f in $FILES; do cp "$BK/$(echo $f | tr / _)" "$f"; echo "  restored $f"; done
  rm -f SQL/019_plant_assignment_repair.sql; echo "  removed SQL/019"; exit 0
fi
python3 - "$MODE" "$BK" <<'PY'
import sys, os
mode, bk = sys.argv[1], sys.argv[2]
MARK = "PHASE10_PLANT_SYNC"
def finish(path, o, s, n):
    print("  [ok]   %s (%s)" % (path, n))
    if mode == "--apply":
        os.makedirs(bk, exist_ok=True)
        open(os.path.join(bk, path.replace("/", "_")), "w").write(o)
        open(path, "w").write(s)
def edit(path, ops):
    s = open(path).read()
    if MARK in s: print("  [skip] %s (already done)" % path); return
    o = s
    for label, old, new, cnt in ops:
        c = s.count(old)
        if c != cnt:
            print("  [STOP] %s: '%s' expected %d place(s), found %d. Nothing was changed." % (path, label, cnt, c)); sys.exit(2)
        s = s.replace(old, new)
    finish(path, o, s, "%d edits" % len(ops))
def cut(s, start, end, label, keep_end=True, path=""):
    a = s.find(start)
    if a < 0 or s.count(start) != 1: print("  [STOP] %s: start of '%s' not found exactly once. Nothing was changed." % (path, label)); sys.exit(2)
    b = s.find(end, a)
    if b < 0: print("  [STOP] %s: end of '%s' not found. Nothing was changed." % (path, label)); sys.exit(2)
    return s[:a] + s[b if keep_end else b + len(end):]

# ============================== BACKEND ==============================
SYNC = r'''// PHASE10_PLANT_SYNC: a user's plant list (guards.assigned_plants, by name) and a plant's user list (plants.assigned_guard_ids)
// are two views of one fact. Every plant change updates both, so Integrations / People & access / incidents always agree.
//   memberIds === null  -> only rename / remove: users keep (or lose) the plant as it was
//   memberIds = [...]   -> exactly these users belong to the plant
async function syncPlantMembersToGuards(supabase: any, tenantId: string, oldName: string | null, newName: string | null, memberIds: string[] | null): Promise<void> {
  const lc = (v: any) => String(v ?? '').trim().toLowerCase()
  const { data: rows, error } = await supabase.from('guards').select('guard_id, assigned_plants').eq('tenant_id', tenantId)
  if (error) throw error
  const members = memberIds ? new Set(memberIds.map((x) => String(x))) : null
  for (const g of rows || []) {
    const cur: string[] = Array.isArray(g.assigned_plants) ? g.assigned_plants : []
    const had = cur.some((n) => lc(n) === lc(oldName))
    const next = cur.filter((n) => lc(n) !== lc(oldName) && (newName === null || lc(n) !== lc(newName)))
    if (newName !== null) {
      const belongs = members ? members.has(String(g.guard_id)) : had
      if (belongs) next.push(newName)
    }
    const same = next.length === cur.length && next.every((n, i) => n === cur[i])
    if (same) continue
    const { error: upErr } = await supabase.from('guards').update({ assigned_plants: next }).eq('guard_id', g.guard_id).eq('tenant_id', tenantId)
    if (upErr) throw upErr
  }
}

'''
backend = [
 ("helper", "app.post('/api/v1/plants', async (c) => {", SYNC + "app.post('/api/v1/plants', async (c) => {", 1),
 ("plant create sync", "    if (error) return c.json({ success: false, message: 'A plant with this name may already exist.' }, 400);\n    return c.json({ success: true, plant: data }, 201);",
  "    if (error) return c.json({ success: false, message: 'A plant with this name may already exist.' }, 400);\n    if (assigned_guard_ids.length > 0) {\n      try { await syncPlantMembersToGuards(supabase, tenantId, null, name, assigned_guard_ids) } catch (e) { console.error('plant -> user sync failed', e) }\n    }\n    return c.json({ success: true, plant: data }, 201);", 1),
 ("plant patch before", "    const body = await c.req.json();\n    const updates: Record<string, any> = { updated_at: new Date().toISOString() };\n\n    if (body.name !== undefined) {\n      const n = String(body.name).trim();\n      if (!n) return c.json({ success: false, message: 'Plant Name cannot be empty.' }, 400);",
  "    const body = await c.req.json();\n    const { data: before } = await supabase.from('plants').select('name').eq('id', c.req.param('id')).eq('tenant_id', tenantId).maybeSingle();\n    if (!before) return c.json({ success: false, message: 'Plant not found.' }, 404);\n    const updates: Record<string, any> = { updated_at: new Date().toISOString() };\n\n    if (body.name !== undefined) {\n      const n = String(body.name).trim();\n      if (!n) return c.json({ success: false, message: 'Plant Name cannot be empty.' }, 400);", 1),
 ("plant patch sync", "    if (error) throw error;\n    return c.json({ success: true, plant: data });",
  "    if (error) throw error;\n    try {\n      const nameChanged = String(before.name || '').trim() !== String(data.name || '').trim();\n      if (body.assigned_guard_ids !== undefined) await syncPlantMembersToGuards(supabase, tenantId, before.name, data.name, (Array.isArray(data.assigned_guard_ids) ? data.assigned_guard_ids : []).map((x: any) => String(x)));\n      else if (nameChanged) await syncPlantMembersToGuards(supabase, tenantId, before.name, data.name, null);\n    } catch (e) { console.error('plant -> user sync failed', e) }\n    return c.json({ success: true, plant: data });", 1),
 ("plant delete sync", "    const { error } = await supabase.from('plants').delete().eq('id', c.req.param('id')).eq('tenant_id', tenantId);\n    if (error) throw error;\n    return c.json({ success: true, message: 'Plant deleted' });",
  "    const { data: gone } = await supabase.from('plants').select('name').eq('id', c.req.param('id')).eq('tenant_id', tenantId).maybeSingle();\n    const { error } = await supabase.from('plants').delete().eq('id', c.req.param('id')).eq('tenant_id', tenantId);\n    if (error) throw error;\n    if (gone?.name) { try { await syncPlantMembersToGuards(supabase, tenantId, gone.name, null, null) } catch (e) { console.error('plant -> user sync failed', e) } }\n    return c.json({ success: true, message: 'Plant deleted' });", 1),
]
edit("backend/src/index.ts", backend)

# ============================== FRONTEND ==============================
P = "frontend/src/pages/AdminConfigsPage.tsx"
s = open(P).read()
if MARK in s: print("  [skip] %s (already done)" % P)
else:
    o = s
    s = s.replace("const DEFAULT_PLANTS = ['Test - P1', 'Test2 - P2'];\n", "// PHASE10_PLANT_SYNC: plants are managed on People & access (one place)\n", 1)
    s = cut(s, "  // Plant Name & User Assignment State\n", "  const visibleModules = React.useMemo", "plant state", True, P)
    s = cut(s, "      const [cfgRes, guardsRes, plantsRes] = await Promise.all([", "\n      if (data.success) {", "fetches", True, P)
    s = s.replace("\n      if (data.success) {", "\n      const cfgRes = await fetch(`${API_BASE_URL}/api/v1/admin/configs`, { headers: getAuthHeaders() });\n      const data = await cfgRes.json();\n\n      if (data.success) {", 1)
    s = cut(s, "        if (pData.success && Array.isArray(pData.plants)) {", "        if (allowGmail && configMap['ENABLE_GMAIL'] === undefined) {", "plant parse", True, P)
    s = cut(s, "  const persistPlants = async (next: string[]) => {", "      setBulkAddingUsers(false);\n    }\n  };\n", "plant handlers", False, P)
    s = s.replace(" | 'TELEGRAM' | 'PLANT_ALERTS'>('ALL')", " | 'TELEGRAM'>('ALL')", 1)
    s = s.replace('                  <option value="PLANT_ALERTS">Plant Names &amp; Incident Email Alerts</option>\n', "", 1)
    s = cut(s, "          <button\n            type=\"button\"\n            onClick={() => {\n              setChannelFilter('PLANT_ALERTS');", "        </div>\n\n        {message.text && (", "plant card", True, P)
    s = cut(s, "        {/* Plant Names & Incident Email Alert Assignments (Collapsible + Plant Click Modal) */}\n", "        <div className=\"space-y-5\">\n          {/* 1. Google Gmail", "plant section", True, P)
    s = s.replace("Plant Routing, Notification Channels &amp; API Integrations", "Notification Channels &amp; API Integrations", 1)
    s = s.replace("Manage Plant Names and user alert assignments, plus configure enterprise email, WhatsApp, and Telegram gateways.", "Configure enterprise email, WhatsApp, and Telegram gateways. Plants and their users are managed on People & access.", 1)
    for gone in ("plants", "guards", "modalPlant", "plantRecords", "pData", "gData", "plantSectionOpen", "selectedPlant"):
        pass
    finish(P, o, s, "plant section removed")

# ============================== SQL ==============================
sql = """-- 019: ONE-TIME repair. A plant's users and a user's plants were stored in two places that could disagree.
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
"""
p = "SQL/019_plant_assignment_repair.sql"
if os.path.exists(p): print("  [skip] %s (exists)" % p)
else:
    print("  [ok]   %s" % p)
    if mode == "--apply": open(p, "w").write(sql)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done.
STEP A - run once in the Supabase SQL editor:   SQL/019_plant_assignment_repair.sql
STEP B - commit and push:
    git add -A backend/src frontend/src SQL phase10_step2_plants_one_place.sh
    git commit -m "refactor(plants): one place for plants (People & access); keep plant and user lists in step"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
