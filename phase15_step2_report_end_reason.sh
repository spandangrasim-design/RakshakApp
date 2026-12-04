#!/usr/bin/env bash
# phase15_step2_report_end_reason.sh
# Patrol reports: a walk is called "Handed over to next guard" ONLY when another guard scanned the same route
# within 60 minutes after the last scan. Otherwise the report shows what really happened (the app's end reason,
# e.g. "Auto closed" when the guard never pressed End), so a walk that simply stopped is no longer called a handover.
# Web only, no SQL.   bash phase15_step2_report_end_reason.sh [--apply|--undo]
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase15_step2"; F="frontend/src/pages/ReportsPage.tsx"
[ -f "$F" ] || { echo "Run this from the repo root ($F missing)."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/ReportsPage.tsx" ] || { echo "No backup."; exit 1; }; cp "$BK/ReportsPage.tsx" "$F"; echo "  restored $F"; exit 0; fi
python3 - "$MODE" "$BK" "$F" <<'PY'
import sys, os
mode, bk, F = sys.argv[1:4]
s = open(F).read()
if "PHASE15_HANDOVER_FIX" in s: print("  [skip] already done"); sys.exit(0)
old = "    const isHandover = !!nextScan && nextScan.guard_id !== first.guard_id;\n"
new = ("    // PHASE15_HANDOVER_FIX: a handover means the next guard scanned this route soon after (within 60 min), not hours later.\n"
       "    const isHandover = !!nextScan && nextScan.guard_id !== first.guard_id &&\n"
       "      (new Date(nextScan.scan_time).getTime() - new Date(last.scan_time).getTime()) <= 60 * 60000;\n")
if s.count(old) != 1: print("  [STOP] anchor found %d times. Nothing changed." % s.count(old)); sys.exit(2)
s = s.replace(old, new)
print("  [ok]   %s" % F)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(os.path.join(bk, "ReportsPage.tsx"), "w").write(open(F).read()); open(F, "w").write(s)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push:
    (cd frontend && npx tsc --noEmit)
    git add -A frontend/src phase15_step2_report_end_reason.sh
    git commit -m "fix(reports): call a walk a handover only if the next guard scanned within 60 minutes"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
