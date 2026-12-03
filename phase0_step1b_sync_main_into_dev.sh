#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 0 / STEP 1B : bring the 'main' hotfix into 'dev' (SAFE)
#
# Run from the repo root:   bash phase0_step1b_sync_main_into_dev.sh
#
# What it does:
#   1. makes a backup tag of dev (so you can always get back)
#   2. creates a NEW local branch 'sync-main-into-dev' from dev
#   3. merges main into that new branch
#   4a. if clean  -> tells you the next commands (nothing is pushed by this script)
#   4b. if conflict -> lists the files, CANCELS the merge, deletes the work branch,
#       and puts you back where you were. Nothing is damaged. Send me the file list.
#
# It NEVER pushes. Pushing 'dev' is a separate step you do yourself.
# =============================================================================
set -uo pipefail

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "ERROR: not in a git repo."; exit 1; }

START_BRANCH="$(git branch --show-current)"
WORK="sync-main-into-dev"
TAG="backup-dev-$(date +%Y%m%d-%H%M%S)"

# no half-finished edits to tracked files allowed (untracked files like these scripts are fine)
if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "ERROR: you have uncommitted changes to tracked files:"
  git status --short | grep -v '^??'
  echo "Commit or discard them first (tell me if unsure), then re-run."
  exit 1
fi

echo "downloading latest info from GitHub..."
git fetch origin --prune || { echo "ERROR: fetch failed (network?)"; exit 1; }
for b in main dev; do git rev-parse --verify -q "origin/$b" >/dev/null || { echo "ERROR: origin/$b missing"; exit 1; }; done

if git rev-parse --verify -q "$WORK" >/dev/null; then
  echo "ERROR: a local branch named '$WORK' already exists."
  echo "Delete it first with:  git branch -D $WORK   (only if you do not need it)"
  exit 1
fi

git tag "$TAG" origin/dev
echo "backup tag created: $TAG  (points at the current GitHub dev)"

git checkout -q -b "$WORK" origin/dev || { echo "ERROR: could not create work branch"; exit 1; }
echo "merging origin/main into $WORK ..."

if git merge --no-ff -m "Merge main (production hotfix) into dev" origin/main >/tmp/merge_out.txt 2>&1; then
  echo
  echo "SUCCESS: clean merge, no conflicts."
  echo "Files brought in from main:"
  git diff --stat origin/dev HEAD | tail -5
  echo
  echo "You are now on local branch '$WORK'. NEXT (in this order):"
  echo "  1) (optional) run my Step-1 and Step-2 scripts here:"
  echo "       bash phase0_step1_quarantine.sh --apply"
  echo "       bash phase0_step2_gate_and_field_fix.sh --apply"
  echo "  2) check the web builds:   cd frontend && npm install && npm run build && cd .."
  echo "  3) when happy, update dev:"
  echo "       git checkout dev"
  echo "       git merge --ff-only $WORK"
  echo "       git push origin dev"
  echo "     (only do 3 after the old 'Deploy Cloudflare Worker' GitHub workflow is DISABLED)"
  echo "To abandon everything:  git checkout dev && git branch -D $WORK"
  exit 0
else
  echo
  echo "CONFLICT. These files could not be merged automatically:"
  git diff --name-only --diff-filter=U
  echo
  git merge --abort 2>/dev/null
  git checkout -q "${START_BRANCH:-dev}" 2>/dev/null || git checkout -q dev
  git branch -D "$WORK" >/dev/null 2>&1
  echo "Merge CANCELLED. Your repo is back to how it was (branch: $(git branch --show-current))."
  echo "Please copy the file list above and send it to me; I will prepare the exact fix."
  exit 2
fi
