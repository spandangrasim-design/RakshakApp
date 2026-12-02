#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 4 / STEP 2 : mode changes on the web reach the apps in ~20 s instead of ~75 s
#   Cause: the apps asked the server for the zone settings once a minute, and the server remembered them for
#   15 s on top. Now: apps ask every 15 s (a tiny request, only while the app is open) and the server
#   remembers for 5 s. Also still refreshes immediately when the app is opened again.
#   Files: both geofence_core.dart + backend/src/geofence/enforce.ts
#   bash phase4_step2_faster_policy_refresh.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart backend/src/geofence/enforce.ts"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase4_step2"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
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
for p in ("rakshak_mobile/lib/geofence/geofence_core.dart", "rakshak_field/lib/geofence/geofence_core.dart"):
    print(p); crlf, s = load(p)
    s = once(s, "Timer.periodic(const Duration(seconds: 60),", "Timer.periodic(const Duration(seconds: 15),", "app asks every 15 s")
    if apply and not bad: save(p, s, crlf)
p = "backend/src/geofence/enforce.ts"; print(p); crlf, s = load(p)
s = once(s, "const POLICY_TTL_MS = 15_000", "const POLICY_TTL_MS = 5_000", "server remembers 5 s")
if apply and not bad: save(p, s, crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing changed more."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && echo "NEXT: git add rakshak_mobile rakshak_field backend/src phase4_step2_faster_policy_refresh.sh && git commit -m 'perf(geofence): faster policy refresh' && git push origin HEAD:dev" || true
