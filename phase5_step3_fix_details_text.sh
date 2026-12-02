#!/usr/bin/env bash
# RAKSHAK - PHASE 5 / STEP 3 : Geofence alerts "Details" list showed the text "&middot;" - now shows a dot.
#   bash phase5_step3_fix_details_text.sh [--apply | --undo]
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="frontend/src/pages/GeofenceAlertsPage.tsx"; BK="_phase0_backup/phase5_step3/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup"; exit 0; fi
python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, path, bk = sys.argv[1:4]
s = open(path, encoding='utf-8', newline='').read(); crlf = '\r\n' in s; s = s.replace('\r\n', '\n')
old = "` &middot; ${fmtDist(e.distance_m)} outside`"
new = "` \\u00b7 ${fmtDist(e.distance_m)} outside`"
if new in s: print("[skip] already done"); sys.exit(0)
if s.count(old) != 1: print(f"[ERROR] expected 1 match, found {s.count(old)}. NOTHING changed."); sys.exit(2)
print("  will fix: details list separator")
if mode == "apply":
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    s = s.replace(old, new, 1)
    open(path, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s); print("patched", path)
else: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && echo "NEXT: cd frontend && npx tsc --noEmit && cd .. && git add frontend/src phase5_step3_fix_details_text.sh && git commit -m 'fix(alerts): details separator' && git push origin HEAD:dev" || true
