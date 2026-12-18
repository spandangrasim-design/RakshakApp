#!/usr/bin/env bash
# phase16_step2_report_reasons.sh
# Patrol reports: one clear reason per walk, and it tells the truth.
#  Before: a walk that stopped scanning showed the guard's reason AND a fixed line "No scan activity for 1+ hour (not ended in app)",
#          even when the guard HAD ended it in the app. "Other" showed as "Other reason: ...".  Session-only rows (no scans) showed no reason at all.
#  Now:    * guard ended it in the app  -> Reason: what the guard chose / typed;   note: "Ended in the app at 02:19 PM · last scan 10:28 AM · 10/11 stops done"
#          * closed by the 8-hour timer  -> Reason: "Not ended by the guard: closed automatically";  note shows last scan, close time, stops
#          * no matching session         -> Reason: "Not ended in the app"
#          * session with no scans       -> shows its reason and "No scans recorded in this session"
# Web only, no SQL.   bash phase16_step2_report_reasons.sh [--apply|--undo]
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase16_step2"; F="frontend/src/pages/ReportsPage.tsx"
[ -f "$F" ] || { echo "Run this from the repo root ($F missing)."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/ReportsPage.tsx" ] || { echo "No backup."; exit 1; }; cp "$BK/ReportsPage.tsx" "$F"; echo "  restored $F"; exit 0; fi
python3 - "$MODE" "$BK" "$F" <<'PY'
import sys, os
mode, bk, F = sys.argv[1:4]
s = open(F).read()
if "PHASE16_REPORT_REASONS" in s: print("  [skip] already done"); sys.exit(0)
def rep(old, new):
    global s
    n = s.count(old)
    if n != 1: print("  [STOP] expected 1 match, found %d for: %s\n  Nothing changed." % (n, old[:90].replace("\n", " "))); sys.exit(2)
    s = s.replace(old, new)

rep("  OTHER: 'Other reason',\n", "  OTHER: 'Other',\n")

rep("""        const sessionReason = matchedSession
          ? formatEndedReasonText((matchedSession as any).ended_reason, (matchedSession as any).ended_note)
          : '';
        endReason = sessionReason || 'Auto-closed after timeout';
        handoverNote = `No scan activity for 1+ hour (not ended in app) (${uniqueCps}/${totalStops} stops done)`;
""", """        // PHASE16_REPORT_REASONS: one reason, and it says what really happened.
        const ms: any = matchedSession || null;
        const hm = (iso?: string | null) => (iso ? new Date(iso).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : '');
        const tail = `${uniqueCps}/${totalStops} stops done`;
        if (ms && ms.ended_reason && ms.ended_reason !== 'AUTO_CLOSED') {
          endReason = formatEndedReasonText(ms.ended_reason, ms.ended_note);
          handoverNote = `Ended in the app${ms.end_time ? ' at ' + hm(ms.end_time) : ''} · last scan ${hm(last.scan_time)} · ${tail}`;
        } else if (ms && ms.ended_reason === 'AUTO_CLOSED') {
          endReason = 'Not ended by the guard: closed automatically';
          handoverNote = `Last scan ${hm(last.scan_time)} · closed by the system${ms.end_time ? ' at ' + hm(ms.end_time) : ''} · ${tail}`;
        } else {
          endReason = 'Not ended in the app';
          handoverNote = `No scan activity for 1+ hour · last scan ${hm(last.scan_time)} · ${tail}`;
        }
""")

rep("""        status: isDone ? 'COMPLETED' : 'PARTIAL',
        verifiedStopsCount: isDone ? totalStops : 0,
        scans: [],
      });
    }
  }

  if (round.active_session) {""", """        status: isDone ? 'COMPLETED' : 'PARTIAL',
        verifiedStopsCount: isDone ? totalStops : 0,
        scans: [],
        ...(isDone ? {} : {
          endReason: ((cs as any).ended_reason === 'AUTO_CLOSED' ? 'Not ended by the guard: closed automatically' : formatEndedReasonText((cs as any).ended_reason, (cs as any).ended_note)) || 'Not ended in the app',
          handoverNote: 'No scans recorded in this session',
        }),
      });
    }
  }

  if (round.active_session) {""")
print("  [ok]   %s" % F)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(os.path.join(bk, "ReportsPage.tsx"), "w").write(open(F).read()); open(F, "w").write(s)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push:
    (cd frontend && npx tsc --noEmit)
    git add -A frontend/src phase16_step2_report_reasons.sh
    git commit -m "fix(reports): one truthful end reason per walk (guard ended / closed automatically / not ended)"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
