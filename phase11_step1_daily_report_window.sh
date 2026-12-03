#!/usr/bin/env bash
# phase11_step1_daily_report_window.sh
# Scheduled reports cover the period BEFORE the send time, not "midnight until now".
#   send time 9:00 AM  -> 9:00 AM yesterday  to  8:59 AM today
#   send time 2:00 PM  -> 2:00 PM yesterday  to  1:59 PM today
# Applies to the scheduled Daily, Individual and Incident reports (24 h), Weekly (7 days) and Monthly (30 days),
# all counted back from the send time so nothing is missed and nothing is counted twice.
# Shift reports are NOT changed. An empty period still sends the report, with a clear "no activity" line.
# The period is shown in the report header and subject. Manual "Send now" keeps using the dates you pick.
#   bash phase11_step1_daily_report_window.sh            # dry run
#   bash phase11_step1_daily_report_window.sh --apply
#   bash phase11_step1_daily_report_window.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase11_step1"
FILES="backend/src/index.ts frontend/src/pages/DailyReportsPage.tsx"
[ -d backend/src ] && [ -d frontend/src ] || { echo "Run this from the repo root."; exit 1; }
if [ "$MODE" = "--undo" ]; then
  [ -d "$BK" ] || { echo "No backup found."; exit 1; }
  for f in $FILES; do cp "$BK/$(echo $f | tr / _)" "$f"; echo "  restored $f"; done; exit 0
fi
python3 - "$MODE" "$BK" <<'PY'
import sys, os
mode, bk = sys.argv[1], sys.argv[2]
MARK = "PHASE11_DAILY_WINDOW"
def edit(path, ops):
    s = open(path).read()
    if MARK in s: print("  [skip] %s (already done)" % path); return
    o = s
    for label, old, new, cnt in ops:
        c = s.count(old)
        if c != cnt:
            print("  [STOP] %s: '%s' expected %d place(s), found %d. Nothing was changed." % (path, label, cnt, c)); sys.exit(2)
        s = s.replace(old, new)
    print("  [ok]   %s (%d edits)" % (path, len(ops)))
    if mode == "--apply":
        os.makedirs(bk, exist_ok=True)
        open(os.path.join(bk, path.replace("/", "_")), "w").write(o)
        open(path, "w").write(s)

WINDOW = r'''// PHASE11_DAILY_WINDOW
/** The period a SCHEDULED report covers, counted back from its send time (site time zone).
 *  Send 09:00 -> 09:00 yesterday .. 08:59:59 today.  Send 14:00 -> 14:00 yesterday .. 13:59:59 today.
 *  Weekly counts back 7 days and monthly 30 days from the same moment. Start is included, end is the last millisecond before the send time. */
function scheduledReportWindow(env: Bindings, sendTime: string, kind: ReportCategory, nowMs: number): { startMs: number; endMs: number; label: string } {
  const [h, m] = String(sendTime || '20:00').split(':').map((n) => parseInt(n, 10) || 0)
  const off = siteOffsetMinutes(env) * MIN_MS
  const dayStartLocal = Math.floor((nowMs + off) / 86400000) * 86400000
  const targetMs = dayStartLocal + (h * 60 + m) * MIN_MS - off
  const days = kind === 'weekly' ? 7 : kind === 'monthly' ? 30 : 1
  const startMs = targetMs - days * 86400000
  const endMs = targetMs - 1
  const mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']
  const two = (n: number) => String(n).padStart(2, '0')
  const fmt = (ms: number) => { const d = new Date(ms + off); return `${two(d.getUTCDate())} ${mon[d.getUTCMonth()]} ${two(d.getUTCHours())}:${two(d.getUTCMinutes())}` }
  return { startMs, endMs, label: `${fmt(startMs)} to ${fmt(endMs)}` }
}

'''
backend = [
 ("helper", "async function generateTypedReport(\n  supabase: any,", WINDOW + "async function generateTypedReport(\n  supabase: any,", 1),
 ("signature", "  shiftLabel?: string,\n  filterGuardId?: string\n) {\n  const nowMs = customEndMs || Date.now();", "  shiftLabel?: string,\n  filterGuardId?: string,\n  windowLabel?: string\n) {\n  const nowMs = customEndMs || Date.now();", 1),
 ("label", "  const dateLabel = `${localDate(env, startMs)}", "  const dateLabel = windowLabel || `${localDate(env, startMs)}", 1),
 ("empty note", "  const subject = `[${tenantName}] ${TITLES[reportType]} · ${dateLabel}`;\n  const html = `",
  "  const emptyNote = sessions.length + scans.length + incidents.length === 0\n    ? `<div style=\"margin:0 0 18px;padding:14px 18px;background:#f0fdf4;border:1px solid #bbf7d0;border-radius:8px;color:#166534;font-size:13px;font-weight:700;\">No patrol activity, QR scans or incidents were recorded in this period.</div>`\n    : '';\n  const subject = `[${tenantName}] ${TITLES[reportType]} · ${dateLabel}`;\n  const html = `", 1),
 ("empty note shown", "        ${sectionHtml}\n        <div style=\"margin-top:24px;padding-top:14px", "        ${emptyNote}\n        ${sectionHtml}\n        <div style=\"margin-top:24px;padding-top:14px", 1),
 ("scheduler window", "        const built = await generateTypedReport(supabase, env, t.id, t.name, rType);",
  "        const win = scheduledReportWindow(env, sendTime, rType, nowMs);\n        const built = await generateTypedReport(supabase, env, t.id, t.name, rType, win.startMs, win.endMs, undefined, undefined, win.label);", 1),
]
edit("backend/src/index.ts", backend)

CLOCK = r'''// PHASE11_DAILY_WINDOW: show the report period for a send time, e.g. 09:00 -> "9:00 AM yesterday to 8:59 AM today"
const clock12 = (t: string): string => {
  const [h, m] = String(t || '20:00').split(':').map((n) => parseInt(n, 10) || 0);
  return `${((h + 11) % 12) + 1}:${String(m).padStart(2, '0')} ${h < 12 ? 'AM' : 'PM'}`;
};
const clockMinusOneMin = (t: string): string => {
  let [h, m] = String(t || '20:00').split(':').map((n) => parseInt(n, 10) || 0);
  m -= 1;
  if (m < 0) { m = 59; h = (h + 23) % 24; }
  return clock12(`${h}:${m}`);
};

'''
fe = [
 ("clock helpers", "const todayISO = () => new Date().toISOString().slice(0, 10);", CLOCK + "const todayISO = () => new Date().toISOString().slice(0, 10);", 1),
 ("daily text", "    frequency: 'Once daily (Default 8:00 PM)',", "    frequency: 'Once daily at the send time: covers the 24 hours before it',", 1),
 ("individual text", "    frequency: 'Daily at configured time or On-Demand',", "    frequency: 'Daily at the send time (previous 24 hours) or On-Demand',", 1),
 ("weekly text", "    frequency: 'Every Sunday at configured time',", "    frequency: 'Every Sunday at the send time (previous 7 days)',", 1),
 ("monthly text", "    frequency: '1st of every month at configured time',", "    frequency: '1st of every month at the send time (previous 30 days)',", 1),
 ("incident text", "    frequency: 'Daily at configured time',", "    frequency: 'Daily at the send time (previous 24 hours)',", 1),
 ("send time help", "                />\n              </div>\n              <div>\n                <label className=\"mb-1 block text-xs font-bold text-slate-700\">Post-Shift Buffer Delay (Minutes)</label>",
  "                />\n                <p className=\"mt-1 text-xs text-slate-500\">\n                  Scheduled reports sent at <strong>{clock12(sendTime)}</strong> cover <strong>{clock12(sendTime)} yesterday</strong> to <strong>{clockMinusOneMin(sendTime)} today</strong>. Shift reports are not affected.\n                </p>\n              </div>\n              <div>\n                <label className=\"mb-1 block text-xs font-bold text-slate-700\">Post-Shift Buffer Delay (Minutes)</label>", 1),
]
edit("frontend/src/pages/DailyReportsPage.tsx", fe)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. No SQL is needed. Commit and push:
    git add -A backend/src frontend/src phase11_step1_daily_report_window.sh
    git commit -m "fix(reports): scheduled reports cover the period before the send time; empty periods say so"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
