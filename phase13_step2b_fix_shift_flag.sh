#!/usr/bin/env bash
# phase13_step2b_fix_shift_flag.sh  (run after step 2)
# Fix: the Shift box read the switch from the wrong place (the saved user), so Industry Admins never saw it.
# It now reads it from the same place the other switches use (refreshed from the server each time you open the portal).
#   bash phase13_step2b_fix_shift_flag.sh --apply   |   --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase13_step2b"; G="frontend/src/components/GuardsView.tsx"
[ -f "$G" ] || { echo "Run this from the repo root."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/GuardsView.tsx" ] || { echo "No backup."; exit 1; }; cp "$BK/GuardsView.tsx" "$G"; echo "  restored"; exit 0; fi
python3 - "$MODE" "$BK" "$G" <<'PY'
import sys, os
mode, bk, p = sys.argv[1:4]; s = open(p).read()
if "PHASE13_SHIFT_FLAG_FIX" in s: print("  [skip] already done"); sys.exit(0)
a = "  const { user: me, isSuper, token: authToken } = useAuth();"
b = "  const shiftsOn = isSuper || (me as any)?.visible_modules?.shift_timing === true;"
if s.count(a) != 1 or s.count(b) != 1: print("  [STOP] unexpected file. Nothing changed."); sys.exit(2)
s = s.replace(a, "  const { user: me, isSuper, token: authToken, modules: authModules } = useAuth();")
s = s.replace(b, "  // PHASE13_SHIFT_FLAG_FIX\n  const shiftsOn = isSuper || (authModules as any)?.shift_timing === true;")
print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True); open(os.path.join(bk, "GuardsView.tsx"), "w").write(open(p).read()); open(p, "w").write(s)
PY
[ "$MODE" = "--apply" ] && cat <<M

Done:
    (cd frontend && npx tsc --noEmit)
    git add -A frontend/src phase13_step2b_fix_shift_flag.sh
    git commit -m "fix(people): shift box reads the switch from the refreshed modules"
    git push origin HEAD:dev
M
exit 0
