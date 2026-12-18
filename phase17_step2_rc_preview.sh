#!/usr/bin/env bash
# phase17_step2_rc_preview.sh   (apply AFTER phase17_reports.sh)
# Why: the "Route Completion Report" card on the Daily Reports page built the generic daily-style report
# ("Route Completion & Guard-Isolated Incident Report"), while the report emailed the moment a guard finishes a route
# ("Route Completed: P1") has a different layout - the one the management changes were written for.
# Now Preview / PDF / Download / manual Send on that card build the REAL "Route Completed" report for the most recent completed
# route in the chosen dates (pick a guard or date to choose another one). The automatic email on route finish is unchanged.
# Files: backend/src/index.ts, frontend/src/pages/DailyReportsPage.tsx. No SQL, no app change.
#   bash phase17_step2_rc_preview.sh [--apply|--undo]
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase17_step2"; B="backend/src/index.ts"; F="frontend/src/pages/DailyReportsPage.tsx"
for f in "$B" "$F"; do [ -f "$f" ] || { echo "Run this from the repo root ($f missing)."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/DailyReportsPage.tsx" "$F"; echo "  restored 2 files"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$F" <<'PY'
import sys, os
mode, bk, B, F = sys.argv[1:5]
files = {p: open(p).read() for p in (B, F)}
if "PHASE17_RC_PREVIEW" in files[B]: print("  [skip] already done"); sys.exit(0)
if "PHASE17_REPORTS" not in files[B]: print("  [STOP] apply phase17_reports.sh first."); sys.exit(2)
def rep(p, old, new):
    n = files[p].count(old)
    if n != 1: print("  [STOP] %s: expected 1 match, found %d for: %s\n  Nothing changed." % (p, n, old[:100].replace("\n", " "))); sys.exit(2)
    files[p] = files[p].replace(old, new)

rep(B, "async function dispatchRouteCompletionReport(\n  env: Bindings,\n  tenantId: string,\n  guardId: string,\n  session: any,\n  doneAt: string\n) {",
       "async function dispatchRouteCompletionReport(\n  env: Bindings,\n  tenantId: string,\n  guardId: string,\n  session: any,\n  doneAt: string,\n  previewOnly = false // PHASE17_RC_PREVIEW: true = build the report and return it, send nothing, skip the send checks\n): Promise<any> {")
rep(B, "    if (!tenant || (tenant.status || 'ACTIVE') !== 'ACTIVE') return;\n    const f = normalizeTenantFeatures(tenant.features);\n    if (!f.module_patrol.allow_daily_reports || !f.module_integrations.channels.gmail_oauth) return;\n\n    const cfg = await loadTenantConfig(supabase, tenantId);\n    if (cfg['DAILY_REPORT_ENABLED'] === 'false') return;\n\n    const [guardRes, roundRes, cpsRes] = await Promise.all([",
       "    if (!tenant || (!previewOnly && (tenant.status || 'ACTIVE') !== 'ACTIVE')) return;\n    const f = normalizeTenantFeatures(tenant.features);\n    if (!previewOnly && (!f.module_patrol.allow_daily_reports || !f.module_integrations.channels.gmail_oauth)) return;\n\n    const cfg = await loadTenantConfig(supabase, tenantId);\n    if (!previewOnly && cfg['DAILY_REPORT_ENABLED'] === 'false') return;\n\n    const [guardRes, roundRes, cpsRes] = await Promise.all([")
rep(B, "    if (schedules.route_completion && schedules.route_completion.enabled === false) return;", "    if (!previewOnly && schedules.route_completion && schedules.route_completion.enabled === false) return;")
rep(B, "    const recipients = mail.to;\n    if (recipients.length === 0) return;\n\n    // Reverse-geocode", "    const recipients = mail.to;\n    if (!previewOnly && recipients.length === 0) return;\n\n    // Reverse-geocode")
rep(B, "    const res = await sendReportEmail(env, tenantId, mail, subject, html, {\n      filename,\n      contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',\n      contentBase64: excelBase64,\n    });\n\n    await supabase.from('daily_report_log').insert({\n      tenant_id: tenantId,\n      guard_id: guardId,\n      shift_name: `Route Completed: ${roundName}`,",
       "    if (previewOnly) return { subject, html, filename, excelBase64 };\n\n    const res = await sendReportEmail(env, tenantId, mail, subject, html, {\n      filename,\n      contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',\n      contentBase64: excelBase64,\n    });\n\n    await supabase.from('daily_report_log').insert({\n      tenant_id: tenantId,\n      guard_id: guardId,\n      shift_name: `Route Completed: ${roundName}`,")
rep(B, "      const built = await generateTypedReport(supabase, c.env, tenantId, plantName, rType, customStartMs, customEndMs, shiftLabel, filterGuardId);",
"""      let built: any;
      if (rType === 'route_completion') {
        // PHASE17_RC_PREVIEW: this card now builds the same "Route Completed" report that is emailed when a guard finishes a route
        const toMs = customEndMs ?? Date.now();
        const fromMs = customStartMs ?? (toMs - 24 * 3600000);
        let sq = supabase.from('patrol_sessions').select('id, round_id, guard_id, start_time, end_time, completed_route, status, paused_seconds')
          .eq('tenant_id', tenantId).eq('status', 'COMPLETED')
          .gte('end_time', new Date(fromMs).toISOString()).lte('end_time', new Date(toMs).toISOString());
        if (filterGuardId) sq = sq.eq('guard_id', filterGuardId);
        if (body?.round_id) sq = sq.eq('round_id', String(body.round_id));
        const { data: doneRuns } = await sq.order('end_time', { ascending: false }).limit(1);
        const run: any = doneRuns && doneRuns[0];
        if (!run) return c.json({ success: false, message: 'No completed route found in the selected dates. Choose dates (and a guard) that have a completed route.' }, 404);
        const rc: any = await dispatchRouteCompletionReport(c.env, tenantId, String(run.guard_id), run, String(run.end_time), true);
        if (!rc) return c.json({ success: false, message: 'Could not build the Route Completed report for that run.' }, 500);
        built = { subject: rc.subject, html: rc.html, filename: rc.filename, excelBase64: rc.excelBase64, reportData: undefined };
      } else {
        built = await generateTypedReport(supabase, c.env, tenantId, plantName, rType, customStartMs, customEndMs, shiftLabel, filterGuardId);
      }""")
rep(F, "subtitle: 'Sent immediately when a guard completes a route—includes route map, GPS logs, and only incidents logged by that guard during that route.',",
       "subtitle: 'Sent immediately when a guard completes a route—includes route map, GPS logs, and only incidents logged by that guard during that route. Preview, PDF and Download show the most recent completed route in the selected dates (choose a guard to narrow it).',")
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (B, F): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push to dev:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit) && echo TSC_OK
    git add -A backend/src frontend/src phase17_step2_rc_preview.sh
    git commit -m "fix(reports): Route Completion card builds the real Route Completed report"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
