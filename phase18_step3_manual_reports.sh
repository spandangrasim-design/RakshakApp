#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 3 : show Manual (QR damaged) stops in the reports
#
# WHAT: in the Route Completed report (log table) and the Daily Consolidated Report
#   (route-wise scan tables + Excel sheet) a stop that was scanned by hand is labelled
#   "· MANUAL (QR damaged)" next to the checkpoint name. It still counts as verified
#   (the guard's GPS was captured and checked against the stop's geofence).
#   Nothing changes for normal scans.
#
# Usage from the repo ROOT:
#   bash phase18_step3_manual_reports.sh          -> DRY RUN
#   bash phase18_step3_manual_reports.sh --apply  -> patch (backup kept)
#   bash phase18_step3_manual_reports.sh --undo   -> restore
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="backend/src/index.ts"; BK="_phase0_backup/phase18_step3/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup found"; exit 0; fi

python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, p, bk = sys.argv[1:4]
raw = open(p, encoding='utf-8', newline='').read(); crlf = '\r\n' in raw; s = raw.replace('\r\n', '\n')
if 'PHASE18_MANUAL_REPORT' in s: print("already patched"); sys.exit(0)
if 'PHASE18_MANUAL' not in s or 'PHASE17_REPORTS' not in s: print("STOP: apply phase18_step2 (and phase17) first."); sys.exit(2)
def rep(old, new, label):
    global s
    n = s.count(old)
    if n != 1: print(f"STOP: anchor '{label}' found {n} times (expected 1). Nothing changed."); sys.exit(2)
    s = s.replace(old, new)

rep("const reportMarkText = (m: 'ok' | 'warn' | 'no') =>",
    "// PHASE18_MANUAL_REPORT: label for a stop that was scanned by hand because its QR was damaged\nconst reportManualTag = (sc: any): string => (sc && sc.is_manual === true ? ' · MANUAL (QR ' + (String(sc.manual_reason || 'damaged').toLowerCase() === 'missing' ? 'missing' : String(sc.manual_reason || 'damaged').toLowerCase()) + ')' : '');\nconst reportMarkText = (m: 'ok' | 'warn' | 'no') =>", 'markText')
# Route Completed log row
rep("<td style=\"${cellRow}font-weight:700;\">${esc(cp.name || cp.checkpoint_id)}</td>\n        ${rcMark(m, bg)}",
    "<td style=\"${cellRow}font-weight:700;\">${esc((cp.name || cp.checkpoint_id) + reportManualTag(sc))}</td>\n        ${rcMark(m, bg)}", 'rc log name')
# Daily route-wise rows + excel
rep("${td(cp?.name || sc.checkpoint_id, 'font-weight:700;')}${markCell(m, bg)}",
    "${td((cp?.name || sc.checkpoint_id) + reportManualTag(sc), 'font-weight:700;')}${markCell(m, bg)}", 'daily name')
rep("flat.push([rName, cp?.name || String(sc.checkpoint_id), cls.verified",
    "flat.push([rName, (cp?.name || String(sc.checkpoint_id)) + reportManualTag(sc), cls.verified", 'daily excel')
if mode == 'dry': print("would patch", p, "(4 places)\nDRY RUN: nothing changed. Run again with --apply."); sys.exit(0)
os.makedirs(os.path.dirname(bk), exist_ok=True)
if not os.path.exists(bk): shutil.copy(p, bk)
open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
print("patched", p, "\nDONE. Next: (cd backend && npx tsc --noEmit)")
PY
