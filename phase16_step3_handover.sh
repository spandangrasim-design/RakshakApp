#!/usr/bin/env bash
# phase16_step3_handover.sh   (apply AFTER phase16_step2_report_reasons.sh)
# Route handover between guards.
#  Rules:  * Another guard's open walk blocks a route only while it is ACTIVE (any scan/ping in the last 60 minutes).
#            After 60 minutes of no activity the next guard can start the route; the old walk is closed as "Handed over to <name>".
#          * The route board counts every guard's scans in the current cycle, so the second guard only has to finish the remaining stops.
#          * Dashboard / app: "Completed by A + B" (names of everyone who scanned stops in the cycle), plus a `contributors` list.
#          * Patrol reports: first guard's row says "Handed over to B", second guard's row is COMPLETED with
#            "Completed together with A: 6 + 5 = 11/11 stops".
#  Unchanged: 8-hour auto-close, renewal rules, duplicate-session handling.
#  Both start endpoints (patrol app and field app) use the same rule. No SQL. The Flutter apps are not changed.
#  bash phase16_step3_handover.sh [--apply|--undo]
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase16_step3"; B="backend/src/index.ts"; R="frontend/src/pages/ReportsPage.tsx"
for f in "$B" "$R"; do [ -f "$f" ] || { echo "Run this from the repo root ($f missing)."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/ReportsPage.tsx" "$R"; echo "  restored 2 files"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$R" <<'PY'
import sys, os
mode, bk, B, R = sys.argv[1:5]
files = {p: open(p).read() for p in (B, R)}
if "PHASE16_HANDOVER" in files[B]: print("  [skip] already done"); sys.exit(0)
if "PHASE16_REPORT_REASONS" not in files[R]: print("  [STOP] apply phase16_step2_report_reasons.sh first."); sys.exit(2)
def rep(p, old, new):
    n = files[p].count(old)
    if n != 1: print("  [STOP] %s: expected 1 match, found %d for: %s\n  Nothing changed." % (p, n, old[:90].replace("\n", " "))); sys.exit(2)
    files[p] = files[p].replace(old, new)

# ---------------- backend ----------------
rep(B, "async function computeRouteBoard(supabase: any, env: Bindings, tenant: string | null | undefined, viewerGuardId: string | null, onlyRoundId?: string) {",
"""// PHASE16_HANDOVER: who has done stops in this cycle (several guards can share one route)
function routeContributors(scanned: Map<string, { guard_id: string }>, nm: (id: string) => string): { name: string; stops: number }[] {
  const byGuard = new Map<string, number>();
  for (const v of scanned.values()) byGuard.set(v.guard_id, (byGuard.get(v.guard_id) || 0) + 1);
  return [...byGuard.entries()].sort((x, y) => y[1] - x[1]).map(([id, n]) => ({ name: nm(id), stops: n }));
}

// PHASE16_HANDOVER: another guard's open walk blocks the route only while it is alive. After TAKEOVER_IDLE_MS without a scan or ping,
// the next guard may start; the old walk is closed as "Handed over to <name>" (reason OTHER keeps the existing database values).
const TAKEOVER_IDLE_MS = 60 * 60000;
async function resolveRouteLockForStart(supabase: any, tenantId: string | null | undefined, roundId: string, newGuardId: string): Promise<{ blocked: boolean; message?: string }> {
  let q = supabase.from('patrol_sessions').select('id, guard_id, status, start_time, last_ping_at')
    .eq('round_id', roundId).in('status', ['ACTIVE', 'PAUSED']).or('completed_route.is.null,completed_route.eq.false').neq('guard_id', newGuardId);
  if (tenantId) q = q.eq('tenant_id', tenantId);
  const { data: others } = await q;
  if (!others || others.length === 0) return { blocked: false };

  const t = (v: any) => (v ? new Date(v).getTime() : 0);
  const nowMs = Date.now();
  const { data: cps } = await supabase.from('checkpoints').select('checkpoint_id').eq('round_id', roundId);
  const cpIds = (cps || []).map((x: any) => x.checkpoint_id).filter(Boolean);
  const lastScan = new Map<string, number>();
  if (cpIds.length > 0) {
    const since = new Date(Math.min(...others.map((o: any) => t(o.start_time)))).toISOString();
    const { data: sc } = await supabase.from('scans').select('guard_id, scan_time')
      .in('guard_id', [...new Set(others.map((o: any) => o.guard_id))]).in('checkpoint_id', cpIds).gte('scan_time', since);
    for (const s of sc || []) { const x = t(s.scan_time); if (x > (lastScan.get(s.guard_id) || 0)) lastScan.set(s.guard_id, x); }
  }
  const lastActivity = (o: any) => Math.max(t(o.last_ping_at), t(o.start_time), lastScan.get(o.guard_id) || 0);
  const busy = others.filter((o: any) => nowMs - lastActivity(o) < TAKEOVER_IDLE_MS);

  const names = new Map<string, string>();
  const ids = [...new Set([newGuardId, ...others.map((o: any) => o.guard_id)])];
  const { data: gs } = await supabase.from('guards').select('guard_id, full_name').in('guard_id', ids);
  for (const g of gs || []) names.set(g.guard_id, g.full_name);

  if (busy.length > 0) {
    const o = busy.sort((x: any, y: any) => lastActivity(y) - lastActivity(x))[0];
    const mins = Math.max(1, Math.round((nowMs - lastActivity(o)) / 60000));
    return { blocked: true, message: `${names.get(o.guard_id) || 'Another guard'} is on this route (last activity ${mins} min ago). You can take it over after 60 minutes without activity.` };
  }
  const iso = new Date(nowMs).toISOString();
  await supabase.from('patrol_sessions').update({
    status: 'ENDED_EARLY', end_time: iso, ended_reason: 'OTHER', ended_note: `Handed over to ${names.get(newGuardId) || 'next guard'}`, paused_at: null,
  }).in('id', others.map((o: any) => o.id));
  return { blocked: false };
}

async function computeRouteBoard(supabase: any, env: Bindings, tenant: string | null | undefined, viewerGuardId: string | null, onlyRoundId?: string) {""")

rep(B, """    // Lock route if another guard currently holds an ACTIVE or PAUSED session
    const { data: otherActive } = await supabase
      .from('patrol_sessions')
      .select('id, guard_id, status')
      .eq('round_id', round_id)
      .in('status', ['ACTIVE', 'PAUSED'])
      .or('completed_route.is.null,completed_route.eq.false')
      .neq('guard_id', guard_id)
      .order('start_time', { ascending: false })
      .limit(1)
      .maybeSingle();

    if (otherActive?.id) {
      return c.json({
        success: false,
        message: 'This route is currently in progress by another guard until completed or ended.'
      }, 409);
    }
""", """    // PHASE16_HANDOVER: blocked only while the other guard is active; after 60 idle minutes the route is handed over
    const lock = await resolveRouteLockForStart(supabase, tenantId, round_id, guard_id);
    if (lock.blocked) return c.json({ success: false, message: lock.message }, 409);
""")

rep(B, """    // Lock route while another guard has an ACTIVE or PAUSED session
    const { data: otherGuardSession } = await supabase
      .from('patrol_sessions')
      .select('id, guard_id, status')
      .eq('tenant_id', a.tenant_id)
      .eq('round_id', round_id)
      .in('status', ['ACTIVE', 'PAUSED'])
      .or('completed_route.is.null,completed_route.eq.false')
      .neq('guard_id', a.guard_id)
      .order('start_time', { ascending: false })
      .limit(1)
      .maybeSingle();

    if (otherGuardSession?.id) {
      return c.json({
        success: false,
        message: 'This route is currently in progress by another guard until completed or ended.'
      }, 409);
    }
""", """    // PHASE16_HANDOVER: blocked only while the other guard is active; after 60 idle minutes the route is handed over
    const lock = await resolveRouteLockForStart(supabase, a.tenant_id, round_id, a.guard_id);
    if (lock.blocked) return c.json({ success: false, message: lock.message }, 409);
""")

rep(B, "    const total = rCps.length;\n    const progress = scanned.size;\n",
       "    const total = rCps.length;\n    const progress = scanned.size;\n    const contributors = routeContributors(scanned, nm);\n")
rep(B, "      done_by: status === 'DONE' ? (doneSession ? nm(doneSession.guard_id) : lastScan ? nm(lastScan.guard_id) : null) : null,",
       "      done_by: status === 'DONE' ? (contributors.length > 1 ? contributors.map((x) => x.name).join(' + ') : doneSession ? nm(doneSession.guard_id) : lastScan ? nm(lastScan.guard_id) : null) : null,\n      contributors,")

# ---------------- web: Patrol reports ----------------
rep(R, """        if (ms && ms.ended_reason && ms.ended_reason !== 'AUTO_CLOSED') {
          endReason = formatEndedReasonText(ms.ended_reason, ms.ended_note);
          handoverNote = `Ended in the app${ms.end_time ? ' at ' + hm(ms.end_time) : ''} · last scan ${hm(last.scan_time)} · ${tail}`;
        } else if""", """        const handedOver = !!ms && /^Handed over to /i.test(String(ms.ended_note || ''));
        if (ms && ms.ended_reason && ms.ended_reason !== 'AUTO_CLOSED') {
          endReason = handedOver ? String(ms.ended_note) : formatEndedReasonText(ms.ended_reason, ms.ended_note);
          handoverNote = `${handedOver ? 'Handed over' : 'Ended in the app'}${ms.end_time ? ' at ' + hm(ms.end_time) : ''} · last scan ${hm(last.scan_time)} · ${tail}`;
        } else if""")

rep(R, """    if (isCompleted) {
      runStatus = 'COMPLETED';
    } else if (isHandover) {""", """    // PHASE16_HANDOVER: a walk that finished a route another guard handed over is "completed together", not a partial run
    const sessDone = (round.completed_sessions || []).find((cs: any) => {
      const csStart = new Date(cs.start_time).getTime();
      const csEnd = cs.end_time ? new Date(cs.end_time).getTime() : Date.now();
      const firstMs = new Date(first.scan_time).getTime();
      return cs.guard_id === first.guard_id && (cs.completed_route || cs.status === 'COMPLETED') && firstMs >= csStart - 300000 && firstMs <= csEnd + 300000;
    });
    const prevRun: any = runs.length > 0 ? runs[runs.length - 1] : null;
    const togetherWith = !isCompleted && sessDone && prevRun && prevRun.roundId === round.id && /^Handed over to /i.test(String(prevRun.endReason || '')) ? prevRun : null;

    if (isCompleted) {
      runStatus = 'COMPLETED';
    } else if (togetherWith) {
      runStatus = 'COMPLETED';
      handoverNote = `Completed together with ${togetherWith.guardName}: ${togetherWith.verifiedStopsCount} + ${uniqueCps} = ${totalStops}/${totalStops} stops`;
    } else if (isHandover) {""")

rep(R, """                          {run.status === 'COMPLETED' && (
                            <span className="inline-flex items-center rounded-full border border-emerald-200 bg-emerald-50 px-2.5 py-0.5 text-[10px] font-extrabold text-emerald-700">
                              COMPLETED
                            </span>
                          )}""", """                          {run.status === 'COMPLETED' && (
                            <div className="flex max-w-xs flex-col gap-0.5 whitespace-normal break-words">
                              <span className="inline-flex w-fit items-center rounded-full border border-emerald-200 bg-emerald-50 px-2.5 py-0.5 text-[10px] font-extrabold text-emerald-700">
                                COMPLETED
                              </span>
                              {run.handoverNote && (
                                <span className="text-[9px] font-medium leading-snug text-emerald-700 whitespace-normal break-words">
                                  {run.handoverNote}
                                </span>
                              )}
                            </div>
                          )}""")
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (B, R): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push to dev:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit)
    git add -A backend/src frontend/src phase16_step3_handover.sh
    git commit -m "feat(routes): guards can hand a route over after 60 idle minutes; completed together shows both names"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
