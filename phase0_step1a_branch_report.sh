#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 0 / STEP 1A : READ-ONLY branch report (changes NOTHING)
#
# Run from the repo root:   bash phase0_step1a_branch_report.sh
# Then copy everything it prints and paste it to me.
#
# It only runs "git fetch" (downloads info) and read-only git commands.
# It never edits, commits, merges or pushes anything.
# =============================================================================
set -uo pipefail

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "ERROR: not inside a git repository. cd into your RakshakApp folder first."; exit 1
fi

echo "================ RAKSHAK BRANCH REPORT ================"
echo "date:            $(date)"
echo "you are on:      $(git branch --show-current)"
echo "uncommitted changes in your working folder (should be empty):"
git status --porcelain | head -15
echo "-------"

echo "downloading latest info from GitHub (fetch only)..."
git fetch origin --prune 2>&1 | tail -3

for b in main dev; do
  if ! git rev-parse --verify -q "origin/$b" >/dev/null; then
    echo "ERROR: branch origin/$b not found on GitHub."; exit 1
  fi
done

BASE=$(git merge-base origin/main origin/dev)
echo
echo "main is at: $(git log -1 --format='%h %ad %an | %s' --date=format:'%b %d %H:%M' origin/main)"
echo "dev  is at: $(git log -1 --format='%h %ad %an | %s' --date=format:'%b %d %H:%M' origin/dev)"
echo "they last agreed at commit: $(git log -1 --format='%h %ad | %s' --date=format:'%b %d %H:%M' "$BASE")"

echo
echo "=== A) In MAIN but NOT in DEV  (production fixes that dev is missing) ==="
git log --format='%h  %ad  %an  %s' --date=format:'%b %d %H:%M' origin/dev..origin/main | head -40
echo "count: $(git rev-list --count origin/dev..origin/main)"

echo
echo "=== B) In DEV but NOT in MAIN  (new work not yet in production) ==="
git log --format='%h  %ad  %an  %s' --date=format:'%b %d %H:%M' origin/main..origin/dev | head -60
echo "count: $(git rev-list --count origin/main..origin/dev)"

echo
echo "=== C) Files changed on MAIN since they split ==="
git diff --stat "$BASE" origin/main | tail -30
echo
echo "=== D) Files changed on BOTH branches (these will conflict when merging) ==="
comm -12 <(git diff --name-only "$BASE" origin/main | sort) <(git diff --name-only "$BASE" origin/dev | sort)
echo "(empty = no overlapping files = easy merge)"

echo
echo "=== E) Deploy settings on each branch ==="
for br in main dev; do
  echo "----- origin/$br : .github/workflows/deploy-worker.yml (first 14 lines) -----"
  git show "origin/$br:.github/workflows/deploy-worker.yml" 2>/dev/null | tr -d '\r' | sed -n 1,14p || echo "(file not found)"
  echo "----- origin/$br : backend/wrangler.toml (first 4 lines) -----"
  git show "origin/$br:backend/wrangler.toml" 2>/dev/null | tr -d '\r' | sed -n 1,4p || echo "(file not found)"
done

echo
echo "=== F) Who has been committing (last 30 days) ==="
git shortlog -sn --since="30 days ago" origin/main origin/dev | head

echo "================ END OF REPORT (nothing was changed) ================"
