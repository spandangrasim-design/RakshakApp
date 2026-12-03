#!/usr/bin/env bash
# phase14_step3_renewal_safe.sh
# A route renewal (hourly auto-renew, "Renew now", "Renew all", or "renew when a new guard joins") must NEVER wipe or disturb a walk that is already running.
# Found on real data: routes renew every 60 min, a guard's walk took 68 min -> the board forgot his first scans at the renewal,
# the route could never reach 11/11, so it never completed (session stayed ACTIVE) and the report showed it as partial.
# New rule (server side, one function):
#   * A run that STARTED in an earlier cycle and is still going (active; or paused) keeps counting ITS OWN scans. Renewal has no effect on it.
#     An active run counts as "going" while there was activity (start, ping or scan) in the last 90 minutes; a paused run until it is ended.
#   * When that run finishes, it counts for the cycle it STARTED in. The new cycle then starts clean (not pre-filled, not marked done).
#   * Everything else (normal walks inside one cycle, handover between guards, renewals when nobody is walking) works exactly as before.
# No SQL. Apps need no new build (the server decides).
#   bash phase14_step3_renewal_safe.sh            # dry run
#   bash phase14_step3_renewal_safe.sh --apply
#   bash phase14_step3_renewal_safe.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase14_step3"; B="backend/src/index.ts"
[ -f "$B" ] || { echo "Run this from the repo root."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; echo "  restored $B"; exit 0; fi
python3 - "$MODE" "$BK" "$B" <<'PY'
import sys, os
mode, bk, p = sys.argv[1:4]
s = open(p).read()
if "PHASE14_RUN_PINS_CYCLE" in s: print("  [skip] already done"); sys.exit(0)
def rep(old, new):
    global s
    if s.count(old) != 1: print("  [STOP] found %d match(es) for: %s\n  Nothing changed." % (s.count(old), old[:80].replace("\n"," "))); sys.exit(2)
    s = s.replace(old, new)
rep("const SESSION_COLS = 'id, round_id, guard_id, status, completed_route, start_time, end_time, ended_reason, paused_at, pause_reason';",
    "const SESSION_COLS = 'id, round_id, guard_id, status, completed_route, start_time, end_time, ended_reason, paused_at, pause_reason, last_ping_at';")
rep("  const minCycle = Math.min(...cycleStarts.values());\n",
    "  const minCycle = Math.min(...cycleStarts.values());\n  // PHASE14_RUN_PINS_CYCLE: a walk that began before the current cycle keeps its own scans, so look back to where open runs began\n  const openStarts = (openRes.data || []).map((x: any) => new Date(x.start_time).getTime()).filter((n: number) => Number.isFinite(n));\n  const scanFrom = Math.min(minCycle, ...openStarts);\n")
rep(".in('checkpoint_id', cps.map((x) => x.checkpoint_id)).gte('scan_time', new Date(minCycle).toISOString()).limit(5000);",
    ".in('checkpoint_id', cps.map((x) => x.checkpoint_id)).gte('scan_time', new Date(scanFrom).toISOString()).limit(5000);")
rep("""    // Latest scan of each checkpoint inside THIS cycle, by anyone.
    const scanned = new Map<string, { guard_id: string; at: string }>();
    for (const s of scans) {
      if (!cpIds.has(s.checkpoint_id) || ms(s.scan_time) < cStart) continue;""",
"""    const rSess = sessions.filter((s) => s.round_id === r.id);

    // PHASE14_RUN_PINS_CYCLE: where does "this cycle's" counting start?
    //  1) a walk that began in an earlier cycle and ended inside this one used up the scans up to its end -> start after it
    //  2) a walk that began in an earlier cycle and is STILL going keeps its own scans -> start where it began
    let effStart = cStart;
    for (const s of rSess) {
      if ((s.completed_route || s.status === 'ENDED_EARLY') && ms(s.start_time) < cStart && ms(s.end_time) >= cStart) effStart = Math.max(effStart, ms(s.end_time));
    }
    const RUN_ALIVE_MS = 90 * MIN_MS;
    for (const s of rSess) {
      if (s.completed_route || ms(s.start_time) >= effStart) continue;
      let alive = s.status === 'PAUSED';
      if (!alive && s.status === 'ACTIVE') {
        let last = Math.max(ms(s.last_ping_at), ms(s.start_time));
        for (const x of scans) if (x.guard_id === s.guard_id && cpIds.has(x.checkpoint_id)) { const t = ms(x.scan_time); if (t >= ms(s.start_time) && t > last) last = t; }
        alive = last >= nowMs - RUN_ALIVE_MS;
      }
      if (alive) effStart = Math.min(effStart, ms(s.start_time));
    }

    // Latest scan of each checkpoint inside THIS cycle, by anyone.
    const scanned = new Map<string, { guard_id: string; at: string }>();
    for (const s of scans) {
      if (!cpIds.has(s.checkpoint_id) || ms(s.scan_time) < effStart) continue;""")
rep("    const rSess = sessions.filter((s) => s.round_id === r.id);\n    const doneSession = rSess.filter((s) => s.completed_route && ms(s.end_time) >= cStart)",
    "    const doneSession = rSess.filter((s) => s.completed_route && ms(s.end_time) >= cStart && ms(s.start_time) >= cStart)")
print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read()); open(p, "w").write(s)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    (cd backend && npx tsc --noEmit)
    git add -A backend/src phase14_step3_renewal_safe.sh
    git commit -m "fix(patrol): route renewal never disturbs a walk that is already running"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
