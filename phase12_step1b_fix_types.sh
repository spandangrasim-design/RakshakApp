#!/usr/bin/env bash
# phase12_step1b_fix_types.sh - fixes the 3 type errors from `npx tsc --noEmit` after phase12 step 1
# (the helpers must accept a tenant id that can be empty). Three one-line changes in backend/src/index.ts.
#   bash phase12_step1b_fix_types.sh            # dry run
#   bash phase12_step1b_fix_types.sh --apply
#   bash phase12_step1b_fix_types.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase12_step1b"; F=backend/src/index.ts
[ -f "$F" ] || { echo "Run this from the repo root."; exit 1; }
grep -q "PHASE12_INCIDENT_GROUPS" $F || { echo "STOP: run phase12_step1_incident_groups_routing.sh first."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup found."; exit 1; }; cp "$BK/index.ts" $F; echo "  restored $F"; exit 0; fi
python3 - "$MODE" "$BK" <<'PY'
import sys, os
mode, bk = sys.argv[1], sys.argv[2]; p = "backend/src/index.ts"; s = open(p).read(); o = s
ops = [("async function loadActiveGroup(supabase: any, tenantId: string, groupId: any)", "async function loadActiveGroup(supabase: any, tenantId: string | null, groupId: any)"),
       ("async function resolveIncidentPlant(supabase: any, tenantId: string, guardId", "async function resolveIncidentPlant(supabase: any, tenantId: string | null, guardId"),
       ("  supabase: any, tenantId: string, assignee: string,", "  supabase: any, tenantId: string | null, assignee: string,")]
if all(n in s for _, n in ops): print("  [skip] already fixed"); sys.exit(0)
for a, b in ops:
    if s.count(a) != 1: print("  [STOP] expected 1 place for: " + a[:60] + ", found %d. Nothing changed." % s.count(a)); sys.exit(2)
    s = s.replace(a, b)
print("  [ok]   %s (3 edits)" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(bk + "/index.ts", "w").write(o); open(p, "w").write(s)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Now:
    cd backend && npx tsc --noEmit && cd ..
    git add -A backend/src phase12_step1b_fix_types.sh
    git commit -m "fix(incidents): allow empty tenant id in routing helpers (type check)"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
