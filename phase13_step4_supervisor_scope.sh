#!/usr/bin/env bash
# phase13_step4_supervisor_scope.sh   (run after phase12 step 3 and phase13 steps 1-3)
# Supervisors in the mobile app now see incidents for their industry, and the Industry Admin can LIMIT a supervisor
# to the plants ticked on their profile.
#   Guard                         -> unchanged: only incidents they reported or that are assigned to them.
#   Supervisor, no limit (default)-> every incident of their industry.
#   Supervisor, "limit" ticked    -> incidents of their ticked plants + the ones they reported / are assigned to.
# "Supervisor" = role "Shift Supervisor" (also the older "Security Manager" role when it is an app user).
# Applies to the incident list, counts, detail and updates. Web console admins are unaffected.
# No SQL: the limit is stored with the person's profile (like email/phone/plants).
#   bash phase13_step4_supervisor_scope.sh            # dry run
#   bash phase13_step4_supervisor_scope.sh --apply
#   bash phase13_step4_supervisor_scope.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase13_step4"; B="backend/src/index.ts"; G="frontend/src/components/GuardsView.tsx"
for f in "$B" "$G"; do [ -f "$f" ] || { echo "Run this from the repo root."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/GuardsView.tsx" "$G"; echo "  restored 2 files"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$G" <<'PY'
import sys, os, re
mode, bk, B, G = sys.argv[1:5]
files = {p: open(p).read() for p in (B, G)}
if "PHASE13_SUPERVISOR_SCOPE" in files[B]: print("  [skip] already done"); sys.exit(0)
if "PHASE12_INCIDENT_APPS" not in files[B] or "PHASE13_SHIFT_DEFINE" not in files[G]:
    print("  [STOP] run phase12 step 3 and phase13 steps 1-3 first. Nothing changed."); sys.exit(2)
def rep(p, old, new, count=1):
    s = files[p]
    if s.count(old) != count: print("  [STOP] %s: expected %d, found %d for: %s\n  Nothing changed." % (p, count, s.count(old), old[:70].replace("\n"," "))); sys.exit(2)
    files[p] = s.replace(old, new)

# ---------- backend
rep(B, "  app_permissions: z.record(z.boolean()).optional().nullable(),\n  tenant_id: sanitizeUuid,\n  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional()\n})",
       "  app_permissions: z.record(z.boolean()).optional().nullable(),\n  limit_to_plants: z.boolean().optional(), // PHASE13_SUPERVISOR_SCOPE\n  tenant_id: sanitizeUuid,\n  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional()\n})")
rep(B, "  app_permissions: z.record(z.boolean()).optional().nullable(),\n  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional(),   // Super Admin only",
       "  app_permissions: z.record(z.boolean()).optional().nullable(),\n  limit_to_plants: z.boolean().optional(),\n  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional(),   // Super Admin only")
rep(B, "  app_permissions?: Record<string, boolean> | null;\n}", "  app_permissions?: Record<string, boolean> | null;\n  limit_to_plants?: boolean;\n}")
rep(B, "    ...(updates.app_permissions !== undefined ? { app_permissions: updates.app_permissions } : {}),\n  };",
       "    ...(updates.app_permissions !== undefined ? { app_permissions: updates.app_permissions } : {}),\n    ...(updates.limit_to_plants !== undefined ? { limit_to_plants: updates.limit_to_plants } : {}),\n  };")
rep(B, "        assigned_plants: parsed.assigned_plants || [],\n        app_permissions: clampedPerms\n      });",
       "        assigned_plants: parsed.assigned_plants || [],\n        app_permissions: clampedPerms,\n        limit_to_plants: parsed.limit_to_plants === true\n      });")
rep(B, "    if (parsed.assigned_plants !== undefined) {\n      updates.assigned_plants = parsed.assigned_plants;\n      extUpdates.assigned_plants = parsed.assigned_plants;\n    }",
       "    if (parsed.assigned_plants !== undefined) {\n      updates.assigned_plants = parsed.assigned_plants;\n      extUpdates.assigned_plants = parsed.assigned_plants;\n    }\n    if (parsed.limit_to_plants !== undefined) extUpdates.limit_to_plants = parsed.limit_to_plants;")
rep(B, "        assigned_plants: uniquePlants,\n        assigned_round_id: uniqueRoundIds[0] || null,",
       "        assigned_plants: uniquePlants,\n        limit_to_plants: ext.limit_to_plants === true,\n        assigned_round_id: uniqueRoundIds[0] || null,")

helper = '''// PHASE13_SUPERVISOR_SCOPE: which incidents an app user may see.
//   guard -> own (reported by / assigned to them); supervisor -> whole industry, or only their ticked plants when limited.
const SUPERVISOR_ROLES = ['shift supervisor', 'security manager'];
type IncidentScope = { kind: 'own' } | { kind: 'all' } | { kind: 'plants'; plants: string[] };

async function incidentScopeFor(supabase: any, a: any): Promise<IncidentScope> {
  if (a.tier !== 'USER') return { kind: 'all' };
  const { data: g } = await supabase.from('guards').select('role, assigned_plants').eq('guard_id', a.guard_id).maybeSingle();
  if (!g || !SUPERVISOR_ROLES.includes(String(g.role || '').trim().toLowerCase())) return { kind: 'own' };
  const ext = (await getGuardExtendedProfilesMap(supabase))[a.guard_id] || {};
  if (ext.limit_to_plants !== true) return { kind: 'all' };
  const raw: string[] = Array.isArray(g.assigned_plants) && g.assigned_plants.length > 0 ? g.assigned_plants : (Array.isArray(ext.assigned_plants) ? ext.assigned_plants : []);
  return { kind: 'plants', plants: Array.from(new Set<string>(raw.map((n: any) => String(n).trim()).filter(Boolean))) };
}

// PostgREST .or() filter for the scope, or null when nothing needs filtering
function scopeOrFilter(scope: IncidentScope, guardId: string, name: string): string | null {
  if (scope.kind === 'all') return null;
  let f = mineFilter(guardId, name);
  if (scope.kind === 'plants' && scope.plants.length > 0) {
    f += `,plant_name.in.(${scope.plants.map((p) => `"${p.replace(/[\\\\"]/g, '\\\\$&')}"`).join(',')})`;
  }
  return f;
}

'''
rep(B, "async function isMyIncident(supabase: any, a: any, inc: any): Promise<boolean> {\n  if (inc.guard_id === a.guard_id) return true;\n",
       helper + "async function isMyIncident(supabase: any, a: any, inc: any): Promise<boolean> {\n  if (inc.guard_id === a.guard_id) return true;\n  const scope = await incidentScopeFor(supabase, a);\n  if (scope.kind === 'all') return true;\n  if (scope.kind === 'plants') {\n    const pn = String(inc.plant_name || '').trim().toLowerCase();\n    if (pn && scope.plants.some((p) => p.toLowerCase() === pn)) return true;\n  }\n")
rep(B, "    const myName = a.tier === 'USER' ? String((guardsMap.get(a.guard_id) as any)?.full_name || '') : '';\n",
       "    const myName = a.tier === 'USER' ? String((guardsMap.get(a.guard_id) as any)?.full_name || '') : '';\n    const scopeOr = a.tier === 'USER' ? scopeOrFilter(await incidentScopeFor(supabase, a), a.guard_id, myName) : null;\n")
rep(B, "    if (a.tier === 'USER') summaryQuery = summaryQuery.or(mineFilter(a.guard_id, myName));", "    if (scopeOr) summaryQuery = summaryQuery.or(scopeOr);")
rep(B, "    if (a.tier === 'USER') incQuery = incQuery.or(mineFilter(a.guard_id, myName));", "    if (scopeOr) incQuery = incQuery.or(scopeOr);")

# ---------- frontend
rep(G, "  assigned_plants?: string[];\n", "  assigned_plants?: string[];\n  limit_to_plants?: boolean;\n")
rep(G, "    assigned_plants: [] as string[], // PHASE13_PEOPLE_PLANTS\n", "    assigned_plants: [] as string[], // PHASE13_PEOPLE_PLANTS\n    limit_to_plants: false,\n")
rep(G, "    assigned_plants: [] as string[],\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n    reporting_to: '' as string,", "    assigned_plants: [] as string[],\n    limit_to_plants: false,\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n    reporting_to: '' as string,")
rep(G, "          assigned_plants: [],\n          tier: 'USER',", "          assigned_plants: [],\n          limit_to_plants: false,\n          tier: 'USER',")
rep(G, "      assigned_plants: Array.isArray(guard.assigned_plants) ? [...guard.assigned_plants] : [],\n", "      assigned_plants: Array.isArray(guard.assigned_plants) ? [...guard.assigned_plants] : [],\n      limit_to_plants: guard.limit_to_plants === true,\n")
rep(G, "        assigned_plants: editForm.assigned_plants,\n", "        assigned_plants: editForm.assigned_plants,\n        limit_to_plants: editForm.limit_to_plants,\n")
rep(G, "        tenant_id: resolvedTenantId,\n        ...(isSuper ? { tier: newGuard.tier } : {}),", "        tenant_id: resolvedTenantId,\n        limit_to_plants: newGuard.limit_to_plants,\n        ...(isSuper ? { tier: newGuard.tier } : {}),")
for var, setter in (("editForm", "setEditForm"), ("newGuard", "setNewGuard")):
    old = "                <p className=\"mt-1 text-[11px] text-slate-500\">Incident alerts for these plants reach this person. Leave empty for none.</p>\n"
    # both forms share the same text; handled below by position
s = files[G]
old = "                <p className=\"mt-1 text-[11px] text-slate-500\">Incident alerts for these plants reach this person. Leave empty for none.</p>\n"
if s.count(old) != 2: print("  [STOP] expected 2 plant hints, found %d. Nothing changed." % s.count(old)); sys.exit(2)
def block(var, setter):
    return old + ('''                {['Shift Supervisor', 'Security Manager'].includes(%s.role) && (
                  <label className="mt-2 flex cursor-pointer items-start gap-2 rounded-lg border border-indigo-100 bg-indigo-50/60 p-2.5">
                    <input
                      type="checkbox"
                      className="mt-0.5"
                      checked={%s.limit_to_plants}
                      onChange={(e) => %s({ ...%s, limit_to_plants: e.target.checked })}
                    />
                    <span className="text-[11px] text-slate-700">
                      <strong>Limit this supervisor to the plants ticked above.</strong> Unticked (default): sees every incident of the industry. Ticked: sees only incidents of these plants, plus the ones they reported or are assigned to.
                    </span>
                  </label>
                )}
''' % (var, var, setter, var))
i = s.index(old); s = s[:i] + block("editForm", "setEditForm") + s[i+len(old):]
j = s.index(old, i + len(block("editForm", "setEditForm"))); s = s[:j] + block("newGuard", "setNewGuard") + s[j+len(old):]
files[G] = s
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (B, G): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit)
    git add -A backend/src frontend/src phase13_step4_supervisor_scope.sh
    git commit -m "feat(people): supervisors see industry incidents; optional limit to their ticked plants"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
