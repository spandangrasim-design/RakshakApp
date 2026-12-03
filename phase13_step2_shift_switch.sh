#!/usr/bin/env bash
# phase13_step2_shift_switch.sh   (run AFTER phase13_step1)
# Shift timing becomes an optional feature, switched per industry by the Super Admin
# (Industries -> edit -> Patrol & Checkpoints -> "Shift for each person").
#  * OFF (default): the Shift Timing box is not shown in Add / Edit person. Nothing stored is deleted.
#  * ON: the box lists the industry's own shift names from Daily Reports settings, e.g. "Morning (06:00 - 14:00)";
#        if none are set up it offers Morning / Evening / Night. A person's existing value always stays selectable.
# No SQL. Backend: 1 file (rbac.ts). Frontend: TenantsPage.tsx, GuardsView.tsx.
#   bash phase13_step2_shift_switch.sh            # dry run
#   bash phase13_step2_shift_switch.sh --apply
#   bash phase13_step2_shift_switch.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase13_step2"
R="backend/src/rbac.ts"; T="frontend/src/pages/TenantsPage.tsx"; G="frontend/src/components/GuardsView.tsx"
for f in "$R" "$T" "$G"; do [ -f "$f" ] || { echo "Run this from the repo root ($f missing)."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then
  [ -f "$BK/rbac.ts" ] || { echo "No backup found."; exit 1; }
  cp "$BK/rbac.ts" "$R"; cp "$BK/TenantsPage.tsx" "$T"; cp "$BK/GuardsView.tsx" "$G"; echo "  restored 3 files"; exit 0
fi
python3 - "$MODE" "$BK" "$R" "$T" "$G" <<'PY'
import sys, os, re
mode, bk, R, T, G = sys.argv[1:6]
files = {p: open(p).read() for p in (R, T, G)}
if "PHASE13_SHIFT_SWITCH" in files[R]: print("  [skip] already done"); sys.exit(0)
if "PHASE13_PEOPLE_PLANTS" not in files[G]: print("  [STOP] run phase13_step1 first. Nothing was changed."); sys.exit(2)
def rep(p, old, new, count=1):
    s = files[p]
    if s.count(old) != count:
        print("  [STOP] %s: expected %d match(es), found %d for: %s\n  Nothing was changed." % (p, count, s.count(old), old[:70].replace("\n"," "))); sys.exit(2)
    files[p] = s.replace(old, new)

# ---- backend rbac.ts
rep(R, "    allow_plant_management: boolean\n  }", "    allow_plant_management: boolean\n    allow_shift_timing: boolean     // PHASE13_SHIFT_SWITCH: a shift can be set for each person\n  }")
rep(R, "allow_daily_reports: false, allow_plant_management: false }", "allow_daily_reports: false, allow_plant_management: false, allow_shift_timing: false }")
rep(R, "      allow_plant_management: t(p.enabled) && t(p.allow_plant_management),\n", "      allow_plant_management: t(p.enabled) && t(p.allow_plant_management),\n      allow_shift_timing: t(p.enabled) && t(p.allow_shift_timing),\n")
rep(R, "      manage_plants: tf.module_patrol.allow_plant_management,\n", "      manage_plants: tf.module_patrol.allow_plant_management,\n      shift_timing: tf.module_patrol.allow_shift_timing,\n")
rep(R, "allow_daily_reports: true, allow_plant_management: true }", "allow_daily_reports: true, allow_plant_management: true, allow_shift_timing: true }")

# ---- TenantsPage
rep(T, "      { path: 'module_patrol.allow_plant_management', label: 'Manage plants & sites' },\n",
       "      { path: 'module_patrol.allow_plant_management', label: 'Manage plants & sites' },\n      { path: 'module_patrol.allow_shift_timing', label: 'Shift for each person (Morning / Evening / Night)' },\n")

# ---- GuardsView
rep(G, "  const [plants, setPlants] = useState<PlantItem[]>([]);",
       "  const [plants, setPlants] = useState<PlantItem[]>([]);\n  // PHASE13_SHIFT_SWITCH: shift names come from Daily Reports settings; box only shows when the industry has it switched on\n  const [shiftNames, setShiftNames] = useState<string[]>([]);")
rep(G, "      if (plantsData.success) setPlants((plantsData.plants || []).filter((p: PlantItem) => p.is_active !== false));\n",
       "      if (plantsData.success) setPlants((plantsData.plants || []).filter((p: PlantItem) => p.is_active !== false));\n      try {\n        const cfgRes = await fetch(`${API_BASE_URL}/admin/configs`, { headers: requestHeaders });\n        const cfgData = await cfgRes.json();\n        const row = (cfgData.configs || []).find((r: any) => r.key_name === 'DAILY_REPORT_SHIFTS');\n        const list = row ? JSON.parse(row.key_value || '[]') : [];\n        setShiftNames(\n          (Array.isArray(list) ? list : [])\n            .filter((x: any) => x && x.name && x.start && x.end)\n            .map((x: any) => `${x.name} (${x.start} - ${x.end})`)\n        );\n      } catch { /* falls back to Morning / Evening / Night */ }\n")
helper = '''  const shiftsOn = isSuper || (me as any)?.visible_modules?.shift_timing === true;
  const shiftChoices = (current: string): string[] => {
    const base = shiftNames.length
      ? shiftNames
      : ['Morning (06:00 - 14:00)', 'Evening (14:00 - 22:00)', 'Night (22:00 - 06:00)'];
    return current && !base.includes(current) ? [current, ...base] : base;
  };

'''
rep(G, "  const renderPlantPicker = ", helper + "  const renderPlantPicker = ")
# payloads: send shift only when the feature is on
rep(G, "        shift_timing: newGuard.shift_timing,\n        assigned_round_ids", "        ...(shiftsOn ? { shift_timing: newGuard.shift_timing } : {}),\n        assigned_round_ids")
rep(G, "        shift_timing: editForm.shift_timing,\n        assigned_round_ids", "        ...(shiftsOn ? { shift_timing: editForm.shift_timing } : {}),\n        assigned_round_ids")
# the two Shift Timing boxes
pat = re.compile(r'( *)<div>\n *<label className="font-bold text-slate-700 block mb-1">Shift Timing</label>\n *<select\n *value=\{(editForm|newGuard)\.shift_timing\}.*?</select>\n *</div>', re.S)
s = files[G]; hits = list(pat.finditer(s))
if len(hits) != 2: print("  [STOP] expected 2 Shift Timing boxes, found %d. Nothing was changed." % len(hits)); sys.exit(2)
for m in reversed(hits):
    ind, v = m.group(1), m.group(2)
    new = (ind + "{shiftsOn && (\n" + ind + "  <div>\n" + ind + "    <label className=\"font-bold text-slate-700 block mb-1\">Shift</label>\n" + ind + "    <select\n" + ind + "      value={%s.shift_timing}\n" % v +
           ind + "      onChange={(e) => set%s({ ...%s, shift_timing: e.target.value })}\n" % ("EditForm" if v == "editForm" else "NewGuard", v) +
           ind + "      className=\"w-full border border-slate-300 rounded-lg p-2 outline-none bg-white text-slate-800\"\n" + ind + "    >\n" +
           ind + "      {shiftChoices(%s.shift_timing).map((n) => (\n" % v + ind + "        <option key={n} value={n}>{n}</option>\n" + ind + "      ))}\n" + ind + "    </select>\n" + ind + "  </div>\n" + ind + ")}")
    s = s[:m.start()] + new + s[m.end():]
files[G] = s
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (R, T, G): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit)
    git add -A backend/src frontend/src phase13_step2_shift_switch.sh
    git commit -m "feat(people): shift per person is an optional per-industry switch"
    git push origin HEAD:dev
Then: Super Admin -> Industries -> edit -> Patrol & Checkpoints -> tick "Shift for each person".
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
