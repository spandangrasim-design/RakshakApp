#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 1 / STEP 2B : make the "auto-complete route on final scan" fix actually work
#
# PROBLEM (found by `tsc`, present on main since commit 6cd31a1):
#   loadCheckpointForScan() selects  checkpoint_id, lat, lng, qr_payload, tenant_id
#   but the new auto-complete code reads  cp.round_id  -> it is ALWAYS undefined,
#   so `if (cp.round_id) {...}` never runs and routes never auto-complete.
#
# FIX (3 tiny edits in backend/src/index.ts):
#   1. CheckpointRow type gets  round_id
#   2. the checkpoint query also selects  round_id
#   3. a type-only cast on tenant id (it is already guarded by an `if`)
#
# !! BEHAVIOUR CHANGE: this switches the auto-complete feature ON. After a guard scans the
# !! LAST missing checkpoint, their open patrol session is marked COMPLETED and the route
# !! completion report is dispatched (emails / WhatsApp / Telegram if the tenant configured them).
# !! The dev Worker uses the REAL database, so test with a TEST tenant only.
#
# Usage from the repo ROOT:
#   bash phase1_step2b_fix_route_autocomplete.sh          -> DRY RUN
#   bash phase1_step2b_fix_route_autocomplete.sh --apply  -> patch (backup kept)
#   bash phase1_step2b_fix_route_autocomplete.sh --undo   -> restore
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac

F="backend/src/index.ts"
BK="_phase0_backup/phase1_step2b/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }

if [ "$MODE" = undo ]; then
  [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup found"
  exit 0
fi

python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, path, bk = sys.argv[1:4]
raw = open(path, encoding='utf-8', newline='').read()
crlf = '\r\n' in raw
s = raw.replace('\r\n', '\n')

edits = [
  ("CheckpointRow type",
   "interface CheckpointRow { checkpoint_id: string; lat: any; lng: any; qr_payload: string | null; tenant_id: string | null }",
   "interface CheckpointRow { checkpoint_id: string; lat: any; lng: any; qr_payload: string | null; tenant_id: string | null; round_id?: string | null }"),
  ("checkpoint select",
   "    .select('checkpoint_id, lat, lng, qr_payload, tenant_id')\n    .eq('checkpoint_id', checkpointId)",
   "    .select('checkpoint_id, lat, lng, qr_payload, tenant_id, round_id')\n    .eq('checkpoint_id', checkpointId)"),
  ("tenant id cast",
   "dispatchRouteCompletionReport(c.env, cp.tenant_id || auth.tenant_id, guard_id, s, doneAt)",
   "dispatchRouteCompletionReport(c.env, (cp.tenant_id || auth.tenant_id) as string, guard_id, s, doneAt)"),
]
todo = []
for name, old, new in edits:
    if new in s:
        print(f"[skip] {name}: already fixed"); continue
    n = s.count(old)
    if n != 1:
        print(f"[ERROR] {name}: expected exactly 1 match, found {n}. NOT patching (file differs from what I audited)."); sys.exit(2)
    todo.append((name, old, new))
if not todo:
    sys.exit(0)
for name, old, new in todo:
    s = s.replace(old, new); print(f"  will fix: {name}")
if mode == "apply":
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    if crlf: s = s.replace('\n', '\r\n')
    open(path, 'w', encoding='utf-8', newline='').write(s)
    print(f"patched {path}   (backup: {bk})")
else:
    print("\nDRY RUN ONLY - nothing changed. Re-run with --apply.")
PY

if [ "$MODE" = apply ]; then
  echo
  echo "VERIFY:  cd backend && npx tsc --noEmit && cd ..     (the 4 errors should be gone)"
  echo "Undo:    bash phase1_step2b_fix_route_autocomplete.sh --undo"
fi
