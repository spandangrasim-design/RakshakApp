#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 0 / STEP 3 : stop 'dev' from touching production (REVERSIBLE)
#
#  FIX A  Remove .github/workflows/deploy-worker.yml (moved to _quarantine).
#         Cloudflare's own Git connection already deploys main -> production and
#         dev -> preview, so this GitHub workflow only caused double deploys and
#         let 'dev' pushes overwrite the live API.
#  FIX B  frontend/src/lib/api.ts : website previews (*.rakshakapp.pages.dev) now
#         call the DEV preview Worker instead of the PRODUCTION Worker.
#
# Usage from the repo ROOT:
#   bash phase0_step3_deploy_isolation.sh          -> DRY RUN
#   bash phase0_step3_deploy_isolation.sh --apply  -> do it
#   bash phase0_step3_deploy_isolation.sh --undo   -> put things back
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac

DEV_URL="https://dev-rakshak-api.spandangrasim.workers.dev"
WF=".github/workflows/deploy-worker.yml"
API="frontend/src/lib/api.ts"
Q="_quarantine"
BK="_phase0_backup"

[ -f "$API" ] && [ -d backend ] || { echo "ERROR: run from the repo root."; exit 1; }

IS_GIT=0
if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then IS_GIT=1; fi
mv_file() { mkdir -p "$(dirname "$2")"; if [ "$IS_GIT" = 1 ] && git ls-files --error-unmatch "$1" >/dev/null 2>&1; then git mv -k "$1" "$2" 2>/dev/null || mv "$1" "$2"; else mv "$1" "$2"; fi; }

# ---------------- UNDO ----------------
if [ "$MODE" = undo ]; then
  if [ -f "$Q/$WF" ] && [ ! -e "$WF" ]; then mv_file "$Q/$WF" "$WF"; echo "restored $WF"; fi
  if [ -f "$BK/step3/$API" ]; then cp "$BK/step3/$API" "$API"; echo "restored $API"; fi
  exit 0
fi

# ---------------- plan ----------------
echo "== Phase 0 / Step 3  (mode: $MODE) =="
if [ -f "$WF" ]; then echo "  A) move $WF -> $Q/$WF"; else echo "  A) $WF not present (already removed) - skipping"; fi

python3 - "$MODE" "$DEV_URL" <<'PY'
import sys, os, shutil
mode, dev_url = sys.argv[1], sys.argv[2]
path = "frontend/src/lib/api.ts"
s = open(path, encoding='utf-8', newline='').read()
crlf = '\r\n' in s
n = s.replace('\r\n', '\n')
old = "const DEV_WORKER_ORIGIN = PROD_WORKER_ORIGIN;"
new = f"const DEV_WORKER_ORIGIN = '{dev_url}';"
if new in n:
    print("  B) api.ts already points previews at the dev Worker - skipping"); sys.exit(0)
if n.count(old) != 1:
    print(f"[ERROR] {path}: expected exactly 1 match of the DEV_WORKER_ORIGIN line, found {n.count(old)}. NOT patching."); sys.exit(2)
print(f"  B) api.ts: previews will call {dev_url}")
if mode == "apply":
    bk = os.path.join("_phase0_backup", "step3", path)
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    out = n.replace(old, new)
    if crlf: out = out.replace('\n', '\r\n')
    open(path, 'w', encoding='utf-8', newline='').write(out)
PY

if [ "$MODE" = dry ]; then
  echo; echo "DRY RUN ONLY - nothing changed. Re-run with --apply."; exit 0
fi

# ---------------- apply A ----------------
if [ -f "$WF" ]; then mv_file "$WF" "$Q/$WF"; echo "moved $WF"; fi

echo
echo "DONE. Now check the website still builds:"
echo "  cd frontend && npm install && npm run build && cd .."
echo "Undo any time:  bash phase0_step3_deploy_isolation.sh --undo"
echo
echo "REMINDER: the dev preview Worker still uses the SAME Supabase database and R2 bucket as production."
echo "Anything you create while testing on dev is REAL customer-database data. We fix that in a later step."
