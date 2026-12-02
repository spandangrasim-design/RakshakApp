#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 3 / STEP 1C : fix the ONE real Dart error found by the GitHub check, plus a tidy-up
#   1. rakshak_mobile/lib/services/auth_service.dart : "Future> login(" is missing its type
#        ->  "Future<Map<String, dynamic>> login("      (the login app cannot be built until this is fixed;
#        this broken line is also on main, so the next production login-app build would fail too)
#   2. geofence_core.dart (both apps): remove a redundant null check (analyzer warning from my code)
#   bash phase3_step1c_fix_analyze_errors.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
BK="_phase0_backup/phase3_step1c"
FILES="rakshak_mobile/lib/services/auth_service.dart rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: $f not found (run from the repo root, after phase3_step1)."; exit 1; }; done
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
python3 - "$MODE" "$BK" <<'PY'
import sys, os, shutil
mode, bk = sys.argv[1:3]
CORE_OLD = "    final fix = pos;\n    if (fix == null) return null;\n    return '${fix.latitude},${fix.longitude},${fix.accuracy.round()},${atMs + _skewMs},${fix.isMocked ? 1 : 0}';"
CORE_NEW = "    return '${pos.latitude},${pos.longitude},${pos.accuracy.round()},${atMs + _skewMs},${pos.isMocked ? 1 : 0}';"
plan = {
 "rakshak_mobile/lib/services/auth_service.dart": [("login return type", "  Future> login(String employeeCode, String password) async {", "  Future<Map<String, dynamic>> login(String employeeCode, String password) async {")],
 "rakshak_mobile/lib/geofence/geofence_core.dart": [("redundant null check", CORE_OLD, CORE_NEW)],
 "rakshak_field/lib/geofence/geofence_core.dart": [("redundant null check", CORE_OLD, CORE_NEW)],
}
out = {}
for path, edits in plan.items():
    raw = open(path, encoding='utf-8', newline='').read(); crlf = '\r\n' in raw; s = raw.replace('\r\n', '\n'); ch = False
    for n, a, b in edits:
        if b in s: print(f"[skip]  {path}: {n} (already done)"); continue
        if s.count(a) != 1: print(f"[ERROR] {path}: {n}: expected 1 match, found {s.count(a)}. NOTHING changed."); sys.exit(2)
        s = s.replace(a, b, 1); ch = True; print(f"  will patch {path}: {n}")
    if ch: out[path] = (s, crlf)
if mode == "apply":
    for p, (s, crlf) in out.items():
        b = os.path.join(bk, p); os.makedirs(os.path.dirname(b), exist_ok=True)
        if not os.path.exists(b): shutil.copy2(p, b)
        open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
    print(f"patched {len(out)} file(s)")
else: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && echo "NEXT: git add rakshak_mobile/lib phase3_step1c_fix_analyze_errors.sh && git commit -m 'fix(mobile): auth_service login return type; tidy geofence core' && git push origin HEAD:dev   (the GitHub check re-runs by itself)" || true
