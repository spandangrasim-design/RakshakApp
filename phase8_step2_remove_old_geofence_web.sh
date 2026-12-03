#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 8 / STEP 2 : remove the OLD geofence screens from the web portal
#   (the server side was removed in phase8_step1; the Geofencing page is the only way to set work zones now)
#     - Admin configs page : "Industry Geofence Boundary" box (it called /tenant/geofence, which no longer exists)
#     - QR / Routes page   : "Round Geofence Override" box, and the override fields sent when a route is saved
#     - Plant management   : leftover geofence fields (their screen was already hidden) and what the save sent
#   Nothing else on these pages changes. No database change.
#   bash phase8_step2_remove_old_geofence_web.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="frontend/src/pages/AdminConfigsPage.tsx frontend/src/pages/QRGenerator.tsx frontend/src/components/PlantManagementPanel.tsx"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase8_step2"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi

python3 - "$MODE" "$BK" <<'PY'
import sys, os, shutil
mode, bk = sys.argv[1:3]; apply = mode == "apply"; bad = False
def load(p):
    s = open(p, encoding='utf-8', newline='').read(); return ('\r\n' in s), s.replace('\r\n', '\n')
def save(p, s, crlf):
    dst = os.path.join(bk, p); os.makedirs(os.path.dirname(dst), exist_ok=True)
    if not os.path.exists(dst): shutil.copy2(p, dst)
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
def swap(s, start, end, new, label, must_have=None):
    """replace from `start` through `end` (inclusive) with `new` (may be empty)."""
    global bad
    n = s.count(start)
    if n == 0: print(f"  [skip] {label} (already removed)"); return s
    if n != 1: print(f"  [ERROR] {label}: start found {n}x"); bad = True; return s
    i = s.index(start); j = s.find(end, i)
    if j < 0: print(f"  [ERROR] {label}: end marker not found"); bad = True; return s
    j += len(end)
    if must_have and must_have not in s[i:j]: print(f"  [ERROR] {label}: unexpected content"); bad = True; return s
    print(f"  [ok] {label}  ({s[i:j].count(chr(10))} lines)"); return s[:i] + new + s[j:]

# ---------------- Admin configs
p = "frontend/src/pages/AdminConfigsPage.tsx"; print(p); crlf, s = load(p)
s = swap(s, "  const allowIndustryGeofence = ", "      setGfSaving(false);\n    }\n  };\n\n", "", "old industry boundary: state + load + save", must_have="saveIndustryGeofence")
s = swap(s, "      {allowIndustryGeofence && (\n", "              {gfSaving ? 'Saving Boundary...' : 'Save Industry Boundary'}\n            </button>\n          </div>\n        </div>\n      )}\n", "", "old industry boundary box")
for n in ("allowIndustryGeofence", "gfEnabled", "gfSaving", "saveIndustryGeofence", "tenant/geofence"):
    if n in s: print(f"  [ERROR] still referenced: {n}"); bad = True
if apply and not bad: save(p, s, crlf)

# ---------------- QR / Routes
p = "frontend/src/pages/QRGenerator.tsx"; print("\n" + p); crlf, s = load(p)
s = swap(s, "  // RAKSHAK_ROUND_GEOFENCE_OVERRIDE_UI_V1\n", "  const [roundFencePolygon, setRoundFencePolygon] = useState('');\n", "", "round override: state")
s = swap(s, "        body: JSON.stringify((() => {\n          let parsedPoly: any = null;", "        })()),\n",
         "        body: JSON.stringify({\n          id: editingRoundId || undefined,\n          name: roundName,\n          checkpoints: currentCheckpoints,\n        }),\n", "round override: fields sent on save", must_have="geofence_polygon: parsedPoly")
s = swap(s, "            <div className=\"mt-3 rounded-lg border border-slate-200 bg-slate-50 p-3 text-xs\">\n              <div className=\"flex items-center justify-between gap-2\">\n                <span className=\"font-bold text-slate-700\">Round Geofence Override</span>",
         "                </div>\n              )}\n            </div>\n", "", "round override: box", must_have="roundFenceOverride")
for n in ("roundFence", "geofence_override", "parsedPoly"):
    if n in s: print(f"  [ERROR] still referenced: {n}"); bad = True
if apply and not bad: save(p, s, crlf)

# ---------------- Plant management
p = "frontend/src/components/PlantManagementPanel.tsx"; print("\n" + p); crlf, s = load(p)
s = swap(s, "  // RAKSHAK_PLANT_GEOFENCE_UI_V1\n", "  geofence_radius_m?: number | null;\n", "", "plant record: old fence fields")
s = swap(s, "  const [geofenceEnabled, setGeofenceEnabled] = useState(false);\n", "  const [geofencePolygonJson, setGeofencePolygonJson] = useState('');\n", "", "old fence state")
s = swap(s, "    setGeofenceEnabled(false);\n", "    setGeofencePolygonJson('');\n", "", "form reset")
s = swap(s, "    setGeofenceEnabled(Boolean(plant.geofence_enabled));\n", "    setGeofencePolygonJson(plant.geofence_polygon ? JSON.stringify(plant.geofence_polygon) : '');\n", "", "edit form fill")
s = swap(s, "      if (geofenceEnabled && geofenceMode === 'POLYGON' && geofencePolygonJson.trim()) {\n        try {", "          return;\n        }\n      }\n", "", "polygon check before save", must_have="Invalid polygon JSON")
s = swap(s, "        body: JSON.stringify((() => {\n          let parsedPolygon: any = null;", "        })()),\n",
         "        body: JSON.stringify({\n          name: name.trim(),\n          plant_code: plantCode.trim(),\n          assigned_guard_ids: selectedGuardIds,\n          email_notifications_enabled: emailNotificationsEnabled,\n        }),\n", "fields sent on save", must_have="geofence_polygon: parsedPolygon")
for n in ("geofence", "Geofence"):
    if n in s: print(f"  [ERROR] still referenced: {n}"); bad = True
if apply and not bad: save(p, s, crlf)

if bad: print("\n[ERROR] nothing was changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  cd frontend && npx tsc --noEmit && cd ..
  git add frontend/src phase8_step2_remove_old_geofence_web.sh
  git commit -m "refactor(geofence): remove the old industry / round / plant fence screens from the web portal"
  git push origin HEAD:dev
MSG
