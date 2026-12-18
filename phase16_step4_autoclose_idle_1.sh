#!/usr/bin/env bash
# phase16_step4_autoclose_idle.sh
# Auto-close rule change: a run is closed 8 hours after its LAST SCAN (or after its start, if it has no scan), not 8 hours after it started.
# The 60-minute takeover rule from phase16_step3 uses the same definition (last scan, else start). App pings are not counted.
# Safety net: any run still open 24 hours after it started is closed anyway (so a phone left on cannot keep a route locked for days).
# Only the backend cleanup job changes. No SQL, no app change.   bash phase16_step4_autoclose_idle.sh [--apply|--undo]
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase16_step4"; B="backend/src/index.ts"
[ -f "$B" ] || { echo "Run this from the repo root."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; echo "  restored"; exit 0; fi
python3 - "$MODE" "$BK" "$B" <<'PY'
import sys, os
mode, bk, B = sys.argv[1:4]
s = open(B).read()
if "PHASE16_IDLE_AUTOCLOSE" in s: print("  [skip] already done"); sys.exit(0)
old2 = "const lastActivity = (o: any) => Math.max(t(o.last_ping_at), t(o.start_time), lastScan.get(o.guard_id) || 0);"
if s.count(old2) != 1: print("  [STOP] apply phase16_step3_handover.sh first (takeover rule not found). Nothing changed."); sys.exit(2)
s = s.replace(old2, "const lastActivity = (o: any) => Math.max(t(o.start_time), lastScan.get(o.guard_id) || 0); // PHASE16_IDLE_AUTOCLOSE: last scan, else start (pings ignored)")
old = """async function closeStaleRuns(env: Bindings) {
  const supabase = getSupabase(env);
  const cutoff = new Date(Date.now() - 8 * 3600000).toISOString();
  await supabase.from('patrol_sessions')
    .update({ status: 'ENDED_EARLY', end_time: new Date().toISOString(), ended_reason: 'AUTO_CLOSED', paused_at: null })
    .in('status', ['ACTIVE', 'PAUSED']).lt('start_time', cutoff);
}"""
new = """// PHASE16_IDLE_AUTOCLOSE: closed 8 hours after the LAST SCAN (or after the start when there is no scan). App pings are not counted.
// Hard stop: 24 hours after the start.
const IDLE_AUTOCLOSE_MS = 8 * 3600000;
const HARD_AUTOCLOSE_MS = 24 * 3600000;
async function closeStaleRuns(env: Bindings) {
  const supabase = getSupabase(env);
  const nowMs = Date.now();
  const startedBefore = new Date(nowMs - IDLE_AUTOCLOSE_MS).toISOString();
  const { data: cands } = await supabase.from('patrol_sessions')
    .select('id, round_id, guard_id, start_time, last_ping_at')
    .in('status', ['ACTIVE', 'PAUSED']).lt('start_time', startedBefore).limit(25);
  const t = (v: any) => (v ? new Date(v).getTime() : 0);
  const toClose: string[] = [];
  for (const s of cands || []) {
    const startMs = t(s.start_time);
    if (nowMs - startMs >= HARD_AUTOCLOSE_MS) { toClose.push(s.id); continue; }
    let last = startMs;
    const { data: cps } = await supabase.from('checkpoints').select('checkpoint_id').eq('round_id', s.round_id);
    const ids = (cps || []).map((x: any) => x.checkpoint_id).filter(Boolean);
    if (ids.length > 0) {
      const { data: sc } = await supabase.from('scans').select('scan_time').eq('guard_id', s.guard_id)
        .in('checkpoint_id', ids).gte('scan_time', s.start_time).order('scan_time', { ascending: false }).limit(1);
      if (sc && sc[0]) last = Math.max(last, t(sc[0].scan_time));
    }
    if (nowMs - last >= IDLE_AUTOCLOSE_MS) toClose.push(s.id);
  }
  if (toClose.length > 0) {
    await supabase.from('patrol_sessions')
      .update({ status: 'ENDED_EARLY', end_time: new Date().toISOString(), ended_reason: 'AUTO_CLOSED', paused_at: null })
      .in('id', toClose).in('status', ['ACTIVE', 'PAUSED']);
  }
}"""
if s.count(old) != 1: print("  [STOP] closeStaleRuns not found exactly once. Nothing changed."); sys.exit(2)
s = s.replace(old, new); print("  [ok]   backend/src/index.ts")
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(os.path.join(bk, "index.ts"), "w").write(open(B).read()); open(B, "w").write(s)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push to dev:
    (cd backend && npx tsc --noEmit)
    git add -A backend/src phase16_step4_autoclose_idle.sh
    git commit -m "fix(routes): auto-close 8h after last activity (24h hard stop)"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
