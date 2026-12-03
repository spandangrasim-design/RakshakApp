#!/usr/bin/env bash
# phase14_step2_duplicate_scan.sh
# Fixes the "one walk shows as two runs" problem (e.g. Abhishek Rai: CPP scanned twice 12 seconds apart -> Run #1 + Run #2, both "6/11").
#  * Report page: scanning the SAME checkpoint again within 10 minutes of the guard's previous scan no longer starts a new run.
#  * Server: a second scan of the same checkpoint by the same guard within 2 minutes is accepted ("scan recorded") but not stored twice.
#    (Scans that were queued offline are exempt.) Existing duplicate rows stay in the data; the report page now handles them.
# No SQL.
#   bash phase14_step2_duplicate_scan.sh            # dry run
#   bash phase14_step2_duplicate_scan.sh --apply
#   bash phase14_step2_duplicate_scan.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase14_step2"; B="backend/src/index.ts"; R="frontend/src/pages/ReportsPage.tsx"
for f in "$B" "$R"; do [ -f "$f" ] || { echo "Run this from the repo root ($f missing)."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/ReportsPage.tsx" "$R"; echo "  restored 2 files"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$R" <<'PY'
import sys, os
mode, bk, B, R = sys.argv[1:5]
files = {p: open(p).read() for p in (B, R)}
if "PHASE14_DUP_SCAN" in files[B]: print("  [skip] already done"); sys.exit(0)
def rep(p, old, new):
    s = files[p]
    if s.count(old) != 1: print("  [STOP] %s: found %d match(es) for: %s\n  Nothing changed." % (p, s.count(old), old[:80].replace("\n"," "))); sys.exit(2)
    files[p] = s.replace(old, new)
rep(B, "    const origin = new URL(c.req.url).origin;\n    const finalSelfieUrl = await storeImage(c.env.R2_BUCKET, origin, 'scans', 'selfie', selfie_url || photo_url);",
"""    // PHASE14_DUP_SCAN: the same guard scanning the same checkpoint again within 2 minutes is one visit, not two.
    if (!(queued_for_seconds && queued_for_seconds > 30)) {
      const { data: recentSame } = await supabase.from('scans').select('*')
        .eq('guard_id', guard_id).eq('checkpoint_id', cp.checkpoint_id)
        .gte('scan_time', new Date(Date.now() - 120000).toISOString())
        .neq('client_scan_id', client_scan_id)
        .order('scan_time', { ascending: false }).limit(1);
      if (recentSame && recentSame.length > 0) {
        return c.json({ success: true, duplicate: true, verification: recentSame[0], route_completed: false });
      }
    }

    const origin = new URL(c.req.url).origin;
    const finalSelfieUrl = await storeImage(c.env.R2_BUCKET, origin, 'scans', 'selfie', selfie_url || photo_url);""")
rep(R, "    const isNewGuard = currentBucket.length > 0 && scan.guard_id && prevScan?.guard_id && scan.guard_id !== prevScan.guard_id;\n",
"""    const isNewGuard = currentBucket.length > 0 && scan.guard_id && prevScan?.guard_id && scan.guard_id !== prevScan.guard_id;
    // PHASE14_DUP_SCAN: the same checkpoint scanned again within 10 minutes by the same guard is a double scan, not a new run
    const isQuickRepeat = !!prevScan && prevScan.checkpoint_id === scan.checkpoint_id && prevScan.guard_id === scan.guard_id && gapHours < 10 / 60;
""")
rep(R, "        seenCheckpoints.has(scan.checkpoint_id) ||\n", "        (seenCheckpoints.has(scan.checkpoint_id) && !isQuickRepeat) ||\n")
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (B, R): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit)
    git add -A backend/src frontend/src phase14_step2_duplicate_scan.sh
    git commit -m "fix(scans): double scan of a checkpoint no longer splits one patrol into two runs"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
