#!/usr/bin/env bash
# phase13_step1_people_plants_roles.sh
# People & access, step 1 (frontend only, no SQL, no backend change):
#  * "Site / Deployment Area" free text  ->  tick-list of your real plants (Add + Edit forms)
#  * Role list shows the three roles: Guard / Supervisor / Industry Admin (stored names unchanged,
#    so nothing existing breaks; an old "Security Manager" keeps showing for people who already have it)
#  * Plants picked here are saved with the same API the "Assign plants" button already uses.
#   bash phase13_step1_people_plants_roles.sh            # dry run
#   bash phase13_step1_people_plants_roles.sh --apply
#   bash phase13_step1_people_plants_roles.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase13_step1"; F="frontend/src/components/GuardsView.tsx"
[ -f "$F" ] || { echo "Run this from the repo root."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/GuardsView.tsx" ] || { echo "No backup found."; exit 1; }; cp "$BK/GuardsView.tsx" "$F"; echo "  restored $F"; exit 0; fi
python3 - "$MODE" "$BK" "$F" <<'PY'
import sys, os
mode, bk, p = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
if "PHASE13_PEOPLE_PLANTS" in s: print("  [skip] already done"); sys.exit(0)
def rep(old, new, count=1):
    global s
    if s.count(old) != count:
        print("  [STOP] expected %d match(es), found %d for: %s\n  Nothing was changed." % (count, s.count(old), old[:70].replace("\n"," "))); sys.exit(2)
    s = s.replace(old, new)

# 1. state: plant names on both forms
rep("    site_location: 'Main Plant & Gate 1',\n    shift_timing: 'Morning (06:00 - 14:00)',\n    assigned_round_ids: [] as string[],\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n  });",
    "    site_location: 'Main Plant & Gate 1',\n    shift_timing: 'Morning (06:00 - 14:00)',\n    assigned_round_ids: [] as string[],\n    assigned_plants: [] as string[], // PHASE13_PEOPLE_PLANTS\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n  });")
rep("    assigned_round_ids: [] as string[],\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n    reporting_to: '' as string,\n  });",
    "    assigned_round_ids: [] as string[],\n    assigned_plants: [] as string[],\n    tier: 'USER' as string,\n    tenant_id: '' as string,\n    reporting_to: '' as string,\n  });")

# 2. create: keep site text derived from ticked plants, then save plants through the PATCH (keeps plant-side list in sync)
rep("        site_location: newGuard.site_location,\n        shift_timing: newGuard.shift_timing,",
    "        site_location: newGuard.assigned_plants.length ? newGuard.assigned_plants.join(', ') : newGuard.site_location,\n        shift_timing: newGuard.shift_timing,")
rep("      if (data.success) {\n        setShowAddModal(false);",
    "      if (data.success) {\n        const createdId = data.guard?.guard_id;\n        if (createdId && newGuard.assigned_plants.length) {\n          try {\n            await fetch(`${API_BASE_URL}/guards/${createdId}`, {\n              method: 'PATCH',\n              headers: { 'Content-Type': 'application/json' },\n              body: JSON.stringify({ assigned_plants: newGuard.assigned_plants }),\n            });\n          } catch { /* person is created; plants can be set from Edit */ }\n        }\n        setShowAddModal(false);")
rep("          assigned_round_ids: [],\n          tier: 'USER',\n          tenant_id: newGuard.tenant_id,",
    "          assigned_round_ids: [],\n          assigned_plants: [],\n          tier: 'USER',\n          tenant_id: newGuard.tenant_id,")

# 3. edit open + save
rep("      assigned_round_ids: getGuardRoundIds(guard),\n      tier: guard.tier === 'INDUSTRY_ADMIN'",
    "      assigned_round_ids: getGuardRoundIds(guard),\n      assigned_plants: Array.isArray(guard.assigned_plants) ? [...guard.assigned_plants] : [],\n      tier: guard.tier === 'INDUSTRY_ADMIN'")
rep("        site_location: editForm.site_location,\n        shift_timing: editForm.shift_timing,",
    "        site_location: editForm.assigned_plants.length ? editForm.assigned_plants.join(', ') : editForm.site_location,\n        assigned_plants: editForm.assigned_plants,\n        shift_timing: editForm.shift_timing,")

# 4. plant picker UI (shared renderer) placed before renderMultiRouteSelector usage: define as const inside component via marker
picker = '''  const renderPlantPicker = (selected: string[], onChange: (names: string[]) => void) => (
    <div>
      {plants.length === 0 ? (
        <p className="rounded-lg border border-dashed border-slate-300 p-3 text-center text-[11px] text-slate-500">
          No plants yet. Add plants under Manage Plants first.
        </p>
      ) : (
        <div className="max-h-36 overflow-y-auto rounded-lg border border-slate-200 divide-y divide-slate-100">
          {plants.map((pl) => {
            const on = selected.some((n) => n.trim().toLowerCase() === pl.name.trim().toLowerCase());
            return (
              <label key={pl.id} className="flex cursor-pointer items-center gap-2 px-3 py-2 hover:bg-slate-50">
                <input
                  type="checkbox"
                  checked={on}
                  onChange={() =>
                    onChange(
                      on
                        ? selected.filter((n) => n.trim().toLowerCase() !== pl.name.trim().toLowerCase())
                        : [...selected, pl.name]
                    )
                  }
                />
                <span className="font-semibold text-slate-800">{pl.name}</span>
              </label>
            );
          })}
        </div>
      )}
    </div>
  );

'''
rep("  const openEditModal = (guard: Guard) => {", picker + "  const openEditModal = (guard: Guard) => {")

def site_block(var, setter):
    return '''              <div>
                <label className="font-bold text-slate-700 block mb-1">Site / Deployment Area</label>
                <input
                  type="text"
                  value=%s.site_location
                  onChange={(e) => %s({ ...%s, site_location: e.target.value })}
                  className="w-full border border-slate-300 rounded-lg p-2 outline-none text-slate-800"
                />
              </div>''' % ("{"+var, setter, var) 
def site_old(var, setter):
    return site_block(var, setter).replace("value={%s.site_location\n" % var, "value={%s.site_location}\n" % var)
for var, setter in (("editForm","setEditForm"),("newGuard","setNewGuard")):
    old = site_old(var, setter)
    new = '''              <div>
                <label className="font-bold text-slate-700 block mb-1">
                  Plants / Sites ({%s.assigned_plants.length} selected)
                </label>
                {renderPlantPicker(%s.assigned_plants, (names) => %s({ ...%s, assigned_plants: names }))}
                <p className="mt-1 text-[11px] text-slate-500">Incident alerts for these plants reach this person. Leave empty for none.</p>
              </div>''' % (var, var, setter, var)
    rep(old, new)

# 5. role labels: three roles (both forms)
import re
pat = re.compile(r'([ \t]*)<option value="Guard">Guard / Patrol Staff</option>\n\s*<option value="Shift Supervisor">[^\n]*\n\s*<option value="Security Manager">[^\n]*\n\s*<option value="Chief Security Officer">[^\n]*')
hits = list(pat.finditer(s))
if len(hits) != 2: print("  [STOP] expected 2 role lists, found %d. Nothing was changed." % len(hits)); sys.exit(2)
for m in reversed(hits):
    ind = m.group(1)
    form = "editForm" if "editForm" in s[max(0, m.start()-700):m.start()] else "newGuard"
    legacy = (ind + "{editForm.role === 'Security Manager' && <option value=\"Security Manager\">Security Manager (older role)</option>}") if form == "editForm" else ""
    rep_txt = ind + '<option value="Guard">Guard</option>\n' + ind + '<option value="Shift Supervisor">Supervisor</option>' + (("\n" + legacy) if legacy else "") + "\n" + ind + '<option value="Chief Security Officer">Industry Admin</option>'
    s = s[:m.start()] + rep_txt + s[m.end():]
print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(os.path.join(bk, "GuardsView.tsx"), "w").write(open(p).read()); open(p, "w").write(s)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    cd frontend && npx tsc --noEmit && cd ..
    git add -A frontend/src phase13_step1_people_plants_roles.sh
    git commit -m "feat(people): plant tick-list instead of free-text site; three role names"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
