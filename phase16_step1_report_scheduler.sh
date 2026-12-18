#!/usr/bin/env bash
# phase16_step1_report_scheduler.sh
# Automatic reports (Individual / Incident / Daily / Shift) were getting stuck at PENDING and the Incident report never arrived,
# because every report starts in the same worker run and the run is stopped before it can finish. This makes the scheduler safe:
#   1. Order: Individual, Incident, Daily first; the heaviest report (Shift) last, so it can never starve the others.
#   2. One report per run (the worker runs every 10 minutes) and a 60-minute send window, so every report gets its own run.
#      The period a report covers does NOT change (it is counted back from the send time, not from when the run happens).
#   3. A report that was stopped twice is marked FAILED "Timed out twice" and skipped (it no longer blocks the ones behind it, every day).
#   4. A report that is switched on but has no saved recipient is now written to the log as SKIPPED with the reason (before: silent).
# Backend only, no SQL.      bash phase16_step1_report_scheduler.sh [--apply|--undo]
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase16_step1"; F="backend/src/index.ts"
[ -f "$F" ] || { echo "Run this from the repo root ($F missing)."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$F"; echo "  restored $F"; exit 0; fi
python3 - "$MODE" "$BK" "$F" <<'PY'
import sys, os
mode, bk, F = sys.argv[1:4]
s = open(F).read()
if "PHASE16_SCHEDULER_SAFE" in s: print("  [skip] already done"); sys.exit(0)
def rep(old, new):
    global s
    n = s.count(old)
    if n != 1: print("  [STOP] expected 1 match, found %d for: %s\n  Nothing changed." % (n, old[:90].replace("\n", " "))); sys.exit(2)
    s = s.replace(old, new)

rep("    if (curMinutes >= targetMinutes && curMinutes < targetMinutes + 30) {\n      let schedules",
    "    // PHASE16_SCHEDULER_SAFE: 60-minute window = six 10-minute runs, one report per run (the covered period is anchored to the send time).\n    if (curMinutes >= targetMinutes && curMinutes < targetMinutes + 60) {\n      let schedules")

rep("const typesToCheck: ReportCategory[] = ['individual', 'shift', 'daily', 'incident'];",
    "const typesToCheck: ReportCategory[] = ['individual', 'incident', 'daily', 'shift']; // heaviest last")

rep("""        const recips = mail.to;
        if (recips.length === 0) continue;

        const logKey = { tenant_id: t.id, guard_id: `AUTO_${rType.toUpperCase()}`, shift_name: `Scheduled ${rType.toUpperCase()} (${sendTime})`, report_date: todayStr };
""", """        const recips = mail.to;
        const logKey = { tenant_id: t.id, guard_id: `AUTO_${rType.toUpperCase()}`, shift_name: `Scheduled ${rType.toUpperCase()} (${sendTime})`, report_date: todayStr };
        if (recips.length === 0) {
          // Switched on but nobody to send to: say so in the log (the insert is ignored if today's row already exists).
          try { await supabase.from('daily_report_log').insert([{ ...logKey, status: 'SKIPPED', error: 'No recipient saved for this report. Add an email or plant and press Save.' }]); } catch (_) {}
          continue;
        }
""")

rep("""        const claim = await supabase.from('daily_report_log').insert([{ ...logKey, status: 'PENDING', recipients: mailLogText(mail) }]);
        if (claim.error) {
          const { data: existing } = await supabase.from('daily_report_log').select('status, created_at').match(logKey).maybeSingle();
          const stalePending = existing?.status === 'PENDING' && existing?.created_at && (nowMs - new Date(existing.created_at).getTime() > 5 * MIN_MS);
          if (!existing || (existing.status !== 'FAILED' && !stalePending)) continue;
          await supabase.from('daily_report_log').update({ status: 'PENDING', error: null, recipients: mailLogText(mail) }).match(logKey);
        }
""", """        const claim = await supabase.from('daily_report_log').insert([{ ...logKey, status: 'PENDING', error: 'attempt 1', recipients: mailLogText(mail) }]);
        if (claim.error) {
          const { data: existing } = await supabase.from('daily_report_log').select('status, created_at, error').match(logKey).maybeSingle();
          const stalePending = existing?.status === 'PENDING' && existing?.created_at && (nowMs - new Date(existing.created_at).getTime() > 5 * MIN_MS);
          if (!existing) continue;
          if (existing.status === 'FAILED' && /^Timed out/.test(String(existing.error || ''))) continue; // already given up on today
          if (existing.status !== 'FAILED' && !stalePending) continue;
          const attempts = existing.status === 'PENDING' ? (parseInt((String(existing.error || '').match(/^attempt (\\d+)/) || [])[1], 10) || 1) : 0;
          if (attempts >= 2) {
            // Stopped twice while building/sending: give up for today so it cannot block the other reports.
            await supabase.from('daily_report_log').update({ status: 'FAILED', error: 'Timed out twice: the worker was stopped while building this report. Use Send Now, or ask support to lighten the report.' }).match(logKey);
            continue;
          }
          await supabase.from('daily_report_log').update({ status: 'PENDING', error: `attempt ${attempts + 1}`, recipients: mailLogText(mail) }).match(logKey);
        }
""")

rep("""            error: String(err?.message || err || 'Unknown scheduler error').slice(0, 500),
            recipients: mailLogText(mail),
          }).match(logKey);
        }
""", """            error: String(err?.message || err || 'Unknown scheduler error').slice(0, 500),
            recipients: mailLogText(mail),
          }).match(logKey);
        }
        break; // one report per run: the next report is picked up by the next 10-minute run
""")
print("  [ok]   %s" % F)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(os.path.join(bk, "index.ts"), "w").write(open(F).read()); open(F, "w").write(s)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push:
    (cd backend && npx tsc --noEmit)
    git add -A backend/src phase16_step1_report_scheduler.sh
    git commit -m "fix(reports): scheduled reports run one per worker run, cheap first, stuck ones are skipped, empty recipients are logged"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
