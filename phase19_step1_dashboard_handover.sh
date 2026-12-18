#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 19 / STEP 1 : handover on the Patrol reports dashboard (web only)
#
# WHAT: a run that was handed over to a colleague is NOT "Partially ended" any more.
#   * Guard A's row: blue "HANDED OVER -> B" + "Route in progress" (or "Waiting for B to start",
#     or "Route completed together" once the route is finished). The "Reason: Other" text is gone.
#   * Guard B's row: "In progress" + "Continuing from A".
#   * Both rows show the route total in the Stops column: "Route: 3 / 4 (A 2 + B 1)".
#   * Handover chains work for any length (A -> B -> C).
#   * Nothing else changes; a run that really ended early still shows "Partially ended".
#
# Usage from the repo ROOT:  bash phase19_step1_dashboard_handover.sh [--apply|--undo]
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="frontend/src/pages/ReportsPage.tsx"; BK="_phase0_backup/phase19_step1/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup found"; exit 0; fi
python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, p, bk = sys.argv[1:4]
raw = open(p, encoding='utf-8', newline='').read(); crlf = '\r\n' in raw; s = raw.replace('\r\n', '\n')
if 'PHASE19_HANDOVER_VIEW' in s: print("already patched"); sys.exit(0)
def rep(old, new, label):
    global s
    n = s.count(old)
    if n != 1: print(f"STOP: anchor '{label}' found {n} times (expected 1). Nothing changed."); sys.exit(2)
    s = s.replace(old, new)

rep("  verifiedStopsCount: number;\n  scans: ScanRecord[];\n  endReason?: string;\n}\n",
    "  verifiedStopsCount: number;\n  scans: ScanRecord[];\n  endReason?: string;\n  // PHASE19_HANDOVER_VIEW\n  handedTo?: string;\n  handoverState?: 'WAITING' | 'CONTINUING' | 'DONE';\n  continuedFrom?: string;\n  chainText?: string;\n  chainStops?: number;\n}\n", 'interface')

fn = """// PHASE19_HANDOVER_VIEW: link runs that were handed over (A -> B -> C) so the dashboard can say so
// and show the route total, instead of calling the handed-over run "partially ended".
function linkHandoverRuns(runs: PatrolRun[]): PatrolRun[] {
  const ordered = [...runs].sort((a, b) => new Date(a.startTime || 0).getTime() - new Date(b.startTime || 0).getTime());
  const next = new Map<string, PatrolRun>();
  const prev = new Map<string, PatrolRun>();
  const handoverName = new Map<string, string>();
  ordered.forEach((run, i) => {
    const m = String(run.endReason || '').match(/Handed over to (.+)$/i);
    if (!m) return;
    const who = m[1].trim();
    const known = !/^next guard$/i.test(who);
    handoverName.set(run.runId, known ? who : '');
    const taker = ordered.slice(i + 1).find((x) => x.guardName !== run.guardName && !prev.has(x.runId) && (!known || x.guardName === who));
    if (taker) { next.set(run.runId, taker); prev.set(taker.runId, run); }
  });
  for (const run of ordered) {
    if (!handoverName.has(run.runId)) continue;
    const nm = handoverName.get(run.runId) || next.get(run.runId)?.guardName || 'the next guard';
    run.handedTo = nm;
  }
  for (const head of ordered) {
    if (prev.has(head.runId) || (!next.has(head.runId) && !handoverName.has(head.runId))) continue;
    const chain: PatrolRun[] = [head];
    while (next.has(chain[chain.length - 1].runId)) chain.push(next.get(chain[chain.length - 1].runId)!);
    const tail = chain[chain.length - 1];
    const ids = new Set<string>();
    chain.forEach((r) => (r.scans || []).forEach((sc) => ids.add(String(sc.checkpoint_id))));
    const sum = chain.reduce((a, r) => a + (r.verifiedStopsCount || 0), 0);
    const total = head.totalRouteStops || 0;
    const stops = Math.min(total || Number.MAX_SAFE_INTEGER, ids.size > 0 ? ids.size : sum);
    const text = chain.map((r) => `${r.guardName} ${r.verifiedStopsCount}`).join(' + ');
    const tailState: 'WAITING' | 'CONTINUING' | 'DONE' = tail.status === 'COMPLETED' ? 'DONE' : chain.length === 1 || (tail.handedTo && !next.has(tail.runId)) ? 'WAITING' : 'CONTINUING';
    chain.forEach((r) => {
      if (chain.length > 1) { r.chainText = text; r.chainStops = stops; }
      if (r.handedTo) r.handoverState = next.has(r.runId) ? (tailState === 'WAITING' ? 'WAITING' : tailState) : 'WAITING';
      const pv = prev.get(r.runId);
      if (pv) r.continuedFrom = pv.guardName;
    });
  }
  return ordered;
}

"""
rep("function buildPatrolRunsForRound(round: Round, rawScans: ScanRecord[]): PatrolRun[] {", fn + "function buildPatrolRunsForRound(round: Round, rawScans: ScanRecord[]): PatrolRun[] {", 'fn')
rep("      const runs = buildPatrolRunsForRound(r, rScans);\n", "      const runs = linkHandoverRuns(buildPatrolRunsForRound(r, rScans));\n", 'use')

rep("""                          <span className="ml-1 text-slate-400">stops</span>
                        </td>""",
    """                          <span className="ml-1 text-slate-400">stops</span>
                          {run.chainText && (
                            <div className="mt-0.5 whitespace-normal text-[10px] font-semibold leading-snug text-indigo-700">
                              Route: {run.chainStops} / {run.totalRouteStops} ({run.chainText})
                            </div>
                          )}
                        </td>""", 'stops cell')

rep("                          {run.status === 'PARTIAL' && (\n", """                          {run.handedTo && (
                            <div className="flex max-w-xs flex-col gap-0.5 whitespace-normal break-words">
                              <span className="inline-flex w-fit items-center rounded-full border border-indigo-200 bg-indigo-50 px-2.5 py-0.5 text-[10px] font-extrabold text-indigo-700">
                                HANDED OVER → {run.handedTo}
                              </span>
                              <span className="text-[10px] font-semibold leading-snug text-indigo-800">
                                {run.handoverState === 'DONE'
                                  ? 'Route completed together'
                                  : run.handoverState === 'CONTINUING'
                                    ? 'Route in progress'
                                    : `Route in progress · waiting for ${run.handedTo} to start`}
                              </span>
                            </div>
                          )}
                          {run.status === 'PARTIAL' && !run.handedTo && (
""", 'partial')

rep("""                          {run.status === 'IN_PROGRESS' && (
                            <span className="inline-flex items-center rounded-full border border-amber-200 bg-amber-50 px-2.5 py-0.5 text-[10px] font-extrabold text-amber-800">
                              IN PROGRESS
                            </span>
                          )}""",
    """                          {run.status === 'IN_PROGRESS' && (
                            <div className="flex flex-col gap-0.5">
                              <span className="inline-flex w-fit items-center rounded-full border border-amber-200 bg-amber-50 px-2.5 py-0.5 text-[10px] font-extrabold text-amber-800">
                                IN PROGRESS
                              </span>
                              {run.continuedFrom && (
                                <span className="text-[10px] font-semibold text-indigo-700">Continuing from {run.continuedFrom}</span>
                              )}
                            </div>
                          )}""", 'inprogress')
if mode == 'dry': print("would patch", p, "\nDRY RUN: nothing changed. Run again with --apply."); sys.exit(0)
os.makedirs(os.path.dirname(bk), exist_ok=True)
if not os.path.exists(bk): shutil.copy(p, bk)
open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
print("patched", p, "\nDONE. Next: (cd frontend && npx tsc --noEmit)")
PY
