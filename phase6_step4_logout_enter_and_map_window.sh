#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 6 / STEP 4
#   1) APPS (both geofence_core.dart): logout cleared ALL saved phone data (prefs.clear()), including the note
#      "I was outside" added in step 3, so after logout -> walk inside -> login, "came back inside" was never sent and the
#      incident stayed "Still outside". The app now keeps that note in memory too, so it survives the logout.
#   2) WEB (GeofenceAlertsPage.tsx): the map window opened INSIDE the page area, so the left menu covered part of it.
#      It now opens above everything (whole browser window, nearly full screen) - no need to collapse the menu.
#   Needs phase6_step3 applied first.   bash phase6_step4_logout_enter_and_map_window.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart frontend/src/pages/GeofenceAlertsPage.tsx"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase6_step4"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
grep -q "_wasOutside" rakshak_mobile/lib/geofence/geofence_core.dart || { echo "ERROR: apply phase6_step3_resume_and_login_tracking.sh first."; exit 1; }

python3 - "$MODE" "$BK" <<'PY'
import sys, os, shutil
mode, bk = sys.argv[1:3]; apply = mode == "apply"; bad = False
def load(p):
    s = open(p, encoding='utf-8', newline='').read(); return ('\r\n' in s), s.replace('\r\n', '\n')
def save(p, s, crlf):
    os.makedirs(os.path.dirname(os.path.join(bk, p)), exist_ok=True)
    if not os.path.exists(os.path.join(bk, p)): shutil.copy2(p, os.path.join(bk, p))
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
def once(s, old, new, label):
    global bad
    if new in s: print(f"  [skip] {label} (already done)"); return s
    if s.count(old) != 1: print(f"  [ERROR] {label}: expected 1 match, found {s.count(old)}"); bad = True; return s
    print(f"  [ok] {label}"); return s.replace(old, new, 1)

for app in ("rakshak_mobile", "rakshak_field"):
    p = f"{app}/lib/geofence/geofence_core.dart"; print(p); crlf, s = load(p)
    s = once(s, "      _wasOutside = prefs.getBool(_outsideKey) ?? false;\n", "      _wasOutside = prefs.getBool(_outsideKey) ?? _wasOutside; // logout wipes saved data; the in-memory note survives\n", "keep 'was outside' across logout")
    if apply and not bad: save(p, s, crlf)
    print()

p = "frontend/src/pages/GeofenceAlertsPage.tsx"; print(p); crlf, s = load(p)
s = once(s, "import 'leaflet/dist/leaflet.css';\n", "import 'leaflet/dist/leaflet.css';\nimport { createPortal } from 'react-dom';\n", "import createPortal")
s = once(s, "  return (\n    <div className=\"fixed inset-0 z-[1000] flex items-center justify-center bg-slate-900/60 p-3\" onClick={onClose}>\n      <div className=\"flex max-h-[94vh] w-full max-w-6xl flex-col overflow-hidden rounded-2xl bg-white shadow-2xl\"",
  "  return createPortal(\n    <div className=\"fixed inset-0 z-[10000] flex items-center justify-center bg-slate-900/60 p-3\" onClick={onClose}>\n      <div className=\"flex h-[92vh] w-full max-w-[1600px] flex-col overflow-hidden rounded-2xl bg-white shadow-2xl\"",
  "map window above the menu, nearly full screen")
s = once(s, "    </div>\n  );\n};\n\n/* ---------------------------------------------------------------- page */", "    </div>,\n    document.body,\n  );\n};\n\n/* ---------------------------------------------------------------- page */", "render into the page body")
s = once(s, "grid min-h-0 flex-1 gap-0 ${single", "grid min-h-0 flex-1 grid-rows-[minmax(0,1fr)] gap-0 ${single", "map fills the window height")
if apply and not bad: save(p, s, crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  cd frontend && npx tsc --noEmit && cd ..
  git add frontend/src rakshak_mobile rakshak_field phase6_step4_logout_enter_and_map_window.sh
  git commit -m "fix(geofence): keep 'was outside' across logout; map window above the side menu"
  git push origin HEAD:dev
MSG
