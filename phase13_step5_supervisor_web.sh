#!/usr/bin/env bash
# phase13_step5_supervisor_web.sh   (run after phase13_step4)
# Supervisors can use the WEB console (Incidents) - same scope rules as in the app (all of the industry, or only their ticked plants).
#  * Industry Admin ticks "Can sign in to the web console" on a Supervisor (Add / Edit person). Nothing else changes for guards.
#  * That supervisor signs in on the web and sees ONLY the Incidents page: list, open, assign to a responder, update, resolve.
#    Everything is checked on the server: only incidents inside their scope; no delete; no People, Reports, Setup, Plants, QR.
#  * The responder list for them is a slim list (name, role, plants). No emails, phones or permissions.
# No SQL (the flag is stored with the person's profile, like the plant limit).
#   bash phase13_step5_supervisor_web.sh            # dry run
#   bash phase13_step5_supervisor_web.sh --apply
#   bash phase13_step5_supervisor_web.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase13_step5"
B="backend/src/index.ts"; G="frontend/src/components/GuardsView.tsx"; L="frontend/src/pages/Login.tsx"; X="frontend/src/context/AuthContext.tsx"; S="frontend/src/components/AppShell.tsx"; A="frontend/src/App.tsx"
for f in "$B" "$G" "$L" "$X" "$S" "$A"; do [ -f "$f" ] || { echo "Run this from the repo root ($f missing)."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then
  [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }
  for f in "$B" "$G" "$L" "$X" "$S" "$A"; do cp "$BK/$(basename "$f")" "$f"; done; echo "  restored 6 files"; exit 0
fi
python3 - "$MODE" "$BK" "$B" "$G" "$L" "$X" "$S" "$A" <<'PY'
import sys, os, re
mode, bk = sys.argv[1], sys.argv[2]
B, G, L, X, S, A = sys.argv[3:9]
files = {p: open(p).read() for p in (B, G, L, X, S, A)}
if "PHASE13_SUPERVISOR_WEB" in files[B]: print("  [skip] already done"); sys.exit(0)
if "PHASE13_SUPERVISOR_SCOPE" not in files[B]: print("  [STOP] run phase13_step4 first. Nothing changed."); sys.exit(2)
def rep(p, old, new):
    s = files[p]
    if s.count(old) != 1: print("  [STOP] %s: found %d match(es) for: %s\n  Nothing changed." % (p, s.count(old), old[:80].replace("\n"," "))); sys.exit(2)
    files[p] = s.replace(old, new)

# ---------------- backend: store the flag
rep(B, "  limit_to_plants: z.boolean().optional(), // PHASE13_SUPERVISOR_SCOPE\n", "  limit_to_plants: z.boolean().optional(), // PHASE13_SUPERVISOR_SCOPE\n  web_console: z.boolean().optional(), // PHASE13_SUPERVISOR_WEB\n")
rep(B, "  limit_to_plants: z.boolean().optional(),\n  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional(),   // Super Admin only", "  limit_to_plants: z.boolean().optional(),\n  web_console: z.boolean().optional(),\n  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional(),   // Super Admin only")
rep(B, "  limit_to_plants?: boolean;\n}", "  limit_to_plants?: boolean;\n  web_console?: boolean;\n}")
rep(B, "    ...(updates.limit_to_plants !== undefined ? { limit_to_plants: updates.limit_to_plants } : {}),\n  };", "    ...(updates.limit_to_plants !== undefined ? { limit_to_plants: updates.limit_to_plants } : {}),\n    ...(updates.web_console !== undefined ? { web_console: updates.web_console } : {}),\n  };")
rep(B, "        limit_to_plants: parsed.limit_to_plants === true\n      });", "        limit_to_plants: parsed.limit_to_plants === true,\n        web_console: parsed.web_console === true\n      });")
rep(B, "    if (parsed.limit_to_plants !== undefined) extUpdates.limit_to_plants = parsed.limit_to_plants;", "    if (parsed.limit_to_plants !== undefined) extUpdates.limit_to_plants = parsed.limit_to_plants;\n    if (parsed.web_console !== undefined) extUpdates.web_console = parsed.web_console;")
rep(B, "        limit_to_plants: ext.limit_to_plants === true,\n        assigned_round_id", "        limit_to_plants: ext.limit_to_plants === true,\n        web_console: ext.web_console === true,\n        assigned_round_id")

# ---------------- backend: gates
gate = '''
// PHASE13_SUPERVISOR_WEB: a supervisor with "web console" ticked may use the Incidents page; everything else stays admin-only.
async function webSupervisorOk(supabase: any, a: any): Promise<boolean> {
  if (a.tier !== 'USER') return false
  const scope = await incidentScopeFor(supabase, a)
  if (scope.kind === 'own') return false // guards (and anyone who is not a supervisor) never
  const ext = (await getGuardExtendedProfilesMap(supabase))[a.guard_id] || {}
  return ext.web_console === true
}
async function adminOrWebSupervisor(c: any, next: () => Promise<void>) {
  const a = c.get('auth')
  if (a.tier === 'SUPER_ADMIN' || a.tier === 'INDUSTRY_ADMIN') return next()
  if (await webSupervisorOk(getSupabase(c.env), a)) return next()
  return c.json({ success: false, message: 'Not Found' }, 404)
}
// same, and for a USER the incident itself must be inside their scope
async function adminOrWebSupervisorOnIncident(c: any, next: () => Promise<void>) {
  const a = c.get('auth')
  if (a.tier !== 'USER') return adminOrWebSupervisor(c, next)
  const supabase = getSupabase(c.env)
  if (!(await webSupervisorOk(supabase, a))) return c.json({ success: false, message: 'Not Found' }, 404)
  const inc = await resolveIncidentRecord(supabase, c.req.param('id'), scopeTenant(c))
  if (!inc || !(await isMyIncident(supabase, a, inc))) return c.json({ success: false, message: 'Not Found' }, 404)
  await next()
}
'''
rep(B, "const superOnly = requireTier('SUPER_ADMIN')\n", "const superOnly = requireTier('SUPER_ADMIN')\n" + gate)
rep(B, "app.on('GET',    '/api/v1/guards', adminTiers)", "app.on('GET',    '/api/v1/guards', adminOrWebSupervisor)")
rep(B, "app.on('PATCH',  '/api/v1/incidents/:id', adminTiers, incidentsMod)", "app.on('PATCH',  '/api/v1/incidents/:id', adminOrWebSupervisorOnIncident, incidentsMod)")
rep(B, "app.on('PATCH',  '/api/v1/incidents/:id/resolve', adminTiers, incidentsMod)", "app.on('PATCH',  '/api/v1/incidents/:id/resolve', adminOrWebSupervisorOnIncident, incidentsMod)")
# slim guard list for a supervisor
rep(B, "app.get('/api/v1/guards', async (c) => {\n  try {\n    const supabase = getSupabase(c.env);\n",
"""app.get('/api/v1/guards', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    if (c.get('auth').tier === 'USER') {
      // PHASE13_SUPERVISOR_WEB: a web supervisor only gets who can be chosen as a responder (no emails, phones, permissions)
      const [gr, extMap] = await Promise.all([
        applyTenant(supabase.from('guards').select('guard_id, full_name, role, assigned_plants, is_active, tenant_id'), scopeTenant(c)).eq('tier', 'USER'),
        getGuardExtendedProfilesMap(supabase),
      ]);
      const slim = (gr.data || []).filter((g: any) => g.is_active !== false).map((g: any) => ({
        guard_id: g.guard_id, full_name: g.full_name, role: g.role, tenant_id: g.tenant_id, is_active: true, tier: 'USER',
        assigned_plants: Array.isArray(g.assigned_plants) && g.assigned_plants.length > 0 ? g.assigned_plants : (extMap[g.guard_id]?.assigned_plants || []),
      }));
      return c.json({ success: true, guards: slim, tenants: [] });
    }
""")
# login payload
rep(B, "    const ctx = await buildAuthContext(supabase, guard, loadUserPerms)\n    if (ctx.tier !== 'SUPER_ADMIN' && !ctx.tenant_active) {",
       "    const ctx = await buildAuthContext(supabase, guard, loadUserPerms)\n    const webConsole = ctx.tier === 'USER' ? await webSupervisorOk(supabase, { tier: 'USER', guard_id: guard.guard_id }) : false // PHASE13_SUPERVISOR_WEB\n    if (ctx.tier !== 'SUPER_ADMIN' && !ctx.tenant_active) {")
rep(B, "        is_super_admin: ctx.tier !== 'USER', // legacy flag kept for older clients: \"can use admin console\"\n", "        is_super_admin: ctx.tier !== 'USER', // legacy flag kept for older clients: \"can use admin console\"\n        web_console: webConsole,\n")

# ---------------- frontend: login, redirect, shell, routes
rep(L, "      if (userData.tier === 'USER') {", "      if (userData.tier === 'USER' && userData.web_console !== true) { // PHASE13_SUPERVISOR_WEB")
rep(L, "      navigate(userData.tier === 'SUPER_ADMIN' ? '/platform' : '/overview');", "      navigate(userData.tier === 'SUPER_ADMIN' ? '/platform' : userData.tier === 'USER' ? '/incidents' : '/overview');")
rep(X, "  const defaultRedirect = isSuper ? '/platform' : '/overview';", "  const defaultRedirect = isSuper ? '/platform' : user?.tier === 'USER' ? '/incidents' : '/overview'; // PHASE13_SUPERVISOR_WEB")
rep(S, "  const flat = useMemo(", "  // PHASE13_SUPERVISOR_WEB: a supervisor on the web sees the Incidents page only\n  if (user?.tier === 'USER') groups.forEach((g) => g.items.forEach((i) => { i.show = i.show && i.to === '/incidents'; }));\n\n  const flat = useMemo(")
rep(A, "          path=\"/guards\"\n          element={\n            token ? (", "          path=\"/guards\"\n          element={\n            token && user?.tier !== 'USER' ? (")
rep(A, "            token && can('module_patrol') ? (\n              renderShell(<ReportsPage />)", "            token && can('module_patrol') && user?.tier !== 'USER' ? (\n              renderShell(<ReportsPage />)")

# ---------------- frontend: People form
rep(G, "  limit_to_plants?: boolean;\n", "  limit_to_plants?: boolean;\n  web_console?: boolean;\n")
rep(G, "    assigned_plants: [] as string[], // PHASE13_PEOPLE_PLANTS\n    limit_to_plants: false,\n", "    assigned_plants: [] as string[], // PHASE13_PEOPLE_PLANTS\n    limit_to_plants: false,\n    web_console: false,\n")
rep(G, "    limit_to_plants: false,\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n    reporting_to", "    limit_to_plants: false,\n    web_console: false,\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n    reporting_to")
rep(G, "          limit_to_plants: false,\n          tier: 'USER',", "          limit_to_plants: false,\n          web_console: false,\n          tier: 'USER',")
rep(G, "      limit_to_plants: guard.limit_to_plants === true,\n", "      limit_to_plants: guard.limit_to_plants === true,\n      web_console: guard.web_console === true,\n")
rep(G, "        limit_to_plants: editForm.limit_to_plants,\n", "        limit_to_plants: editForm.limit_to_plants,\n        web_console: editForm.web_console,\n")
rep(G, "        limit_to_plants: newGuard.limit_to_plants,\n", "        limit_to_plants: newGuard.limit_to_plants,\n        web_console: newGuard.web_console,\n")
s = files[G]
tail = "assigned to.\n                    </span>\n                  </label>\n                )}\n"
if s.count(tail) != 2: print("  [STOP] expected 2 supervisor blocks, found %d. Nothing changed." % s.count(tail)); sys.exit(2)
def blk(var, setter):
    return tail + '''                {['Shift Supervisor', 'Security Manager'].includes(%s.role) && (
                  <label className="mt-2 flex cursor-pointer items-start gap-2 rounded-lg border border-emerald-100 bg-emerald-50/60 p-2.5">
                    <input
                      type="checkbox"
                      className="mt-0.5"
                      checked={%s.web_console}
                      onChange={(e) => %s({ ...%s, web_console: e.target.checked })}
                    />
                    <span className="text-[11px] text-slate-700">
                      <strong>Can sign in to the web console.</strong> They see the Incidents page only (open, assign, update, resolve), inside the plants above if limited. They keep using the app as before.
                    </span>
                  </label>
                )}
''' % (var, var, setter, var)
i = s.index(tail); s = s[:i] + blk("editForm", "setEditForm") + s[i+len(tail):]
j = s.index(tail, i + len(blk("editForm", "setEditForm"))); s = s[:j] + blk("newGuard", "setNewGuard") + s[j+len(tail):]
files[G] = s
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in files: open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit)
    git add -A backend/src frontend/src phase13_step5_supervisor_web.sh
    git commit -m "feat(people): supervisors can use the web console (incidents only, scoped)"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
