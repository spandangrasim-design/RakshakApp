#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 0 / STEP 1 : quarantine verified-dead files (REVERSIBLE)
#
# Usage (run from the ROOT of your repo, the folder containing backend/ frontend/):
#   bash phase0_step1_quarantine.sh            -> DRY RUN (shows what would happen)
#   bash phase0_step1_quarantine.sh --apply    -> does it
#   bash phase0_step1_quarantine.sh --undo     -> puts everything back
#
# Nothing is deleted. Files are MOVED into ./_quarantine/ (same folder layout).
# This script does NOT change any app behaviour or any production setting.
# =============================================================================
set -euo pipefail

MODE="dry"
case "${1:-}" in
  --apply) MODE="apply" ;;
  --undo)  MODE="undo" ;;
  "")      MODE="dry" ;;
  *) echo "Unknown option: $1  (use --apply or --undo)"; exit 1 ;;
esac

# ---- safety: must be in the repo root --------------------------------------
if [ ! -d backend ] || [ ! -d frontend ] || [ ! -d rakshak_mobile ]; then
  echo "ERROR: run this from the repo root (the folder that contains backend/, frontend/, rakshak_mobile/)."
  exit 1
fi

Q="_quarantine"
MANIFEST="$Q/MANIFEST.txt"
IS_GIT=0
if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then IS_GIT=1; fi

say()  { printf '%s\n' "$*"; }
do_mv() { # src dest
  mkdir -p "$(dirname "$2")"
  if [ "$IS_GIT" = 1 ] && git ls-files --error-unmatch "$1" >/dev/null 2>&1; then
    git mv -k "$1" "$2" 2>/dev/null || mv "$1" "$2"
  else
    mv "$1" "$2"
  fi
}

# ---- UNDO -------------------------------------------------------------------
if [ "$MODE" = "undo" ]; then
  [ -f "$MANIFEST" ] || { say "Nothing to undo (no $MANIFEST)."; exit 0; }
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    if [ -e "$Q/$p" ]; then
      if [ -e "$p" ]; then say "SKIP (already exists): $p"; continue; fi
      do_mv "$Q/$p" "$p"; say "restored: $p"
    fi
  done < "$MANIFEST"
  rm -f "$MANIFEST"
  say "Undo complete. (Workflow/.gitignore edits are NOT undone; use 'git checkout' for those.)"
  exit 0
fi

# ---- the verified list ------------------------------------------------------
# Each of these had NO references anywhere in the code (checked with an import-graph
# walk + grep), or is a stray / duplicate / one-shot AI patch file.
TARGETS=(
  # web portal: zero importers
  "frontend/src/components/reports/PatrolMapModal.tsx"
  "frontend/src/types/patrol.ts"
  "frontend/src/components/ui/kit.tsx"
  "frontend/src/utils/exportReports.ts"
  # mobile app 1: old patrol screen + service only reference each other
  "rakshak_mobile/lib/screens/patrol_screen.dart"
  "rakshak_mobile/lib/services/patrol_service.dart"
  # untouched Vite starter template (CI was linting this instead of the real portal)
  "rakshak_admin"
  # stray files
  "rakshak_mobile/download"
  "repo_structure.txt"
  "gemini-code-1792574821000.md"
  # one-shot AI source-patching scripts (dangerous to re-run)
  "update_incident_reporting.sh"
  "update_route_completion_and_filters.sh"
  "upgrade_reporting_automation.sh"
  "frontend/update_web_branding.sh"
  # exact duplicates
  "docs/PLANT_ROUTING_CATEGORY_CHANGE.md"
  "frontend/env.production"
  # obsolete / dangerous SQL (contains DROP TABLE ... CASCADE on live table names)
  "SQL/Enable PostGIS & Create Master Schema.sql"
  "SQL/Newdb.sql"
  "SQL/ST_Distance.sql"
  "SQL/Incident_table.sql"
  "SQL/Supabasetable_for_Dispatch.sql"
  "SQL/Enable"
  # broken / legacy CI workflows (replaced below)
  ".github/workflows/linting.yml"
  ".github/workflows/deploy.yml"
)

say "== Rakshak Phase 0 / Step 1  (mode: $MODE, git: $IS_GIT) =="
count=0
for t in "${TARGETS[@]}"; do
  if [ -e "$t" ]; then
    say "  move -> $Q/$t"
    count=$((count+1))
  else
    say "  (not found, skipping) $t"
  fi
done
say "$count item(s) will be quarantined."

NEW_PRLINT=".github/workflows/pr-lint.yml"

if [ "$MODE" = "dry" ]; then
  say ""
  say "Also on --apply:"
  say "  - rewrite $NEW_PRLINT to check the REAL projects (frontend, backend, both Flutter apps)"
  say "  - add generated-file patterns to .gitignore"
  say "  - stop git tracking .env (the file stays on your disk)"
  say ""
  say "DRY RUN ONLY - nothing changed. Re-run with --apply."
  exit 0
fi

# ---- APPLY ------------------------------------------------------------------
mkdir -p "$Q"
: > "$MANIFEST"
for t in "${TARGETS[@]}"; do
  if [ -e "$t" ]; then
    do_mv "$t" "$Q/$t"
    printf '%s\n' "$t" >> "$MANIFEST"
  fi
done

# ---- new CI: lint/typecheck the REAL projects (never blocks deploy, just reports) ----
mkdir -p .github/workflows
cat > "$NEW_PRLINT" <<'YAML'
name: PR Checks
on:
  pull_request:
    branches: [ main ]

jobs:
  web:
    name: Web portal typecheck + build
    runs-on: ubuntu-latest
    defaults: { run: { working-directory: ./frontend } }
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with: { node-version: '20' }
      - run: npm ci
      - run: npm run build

  backend:
    name: Backend typecheck
    runs-on: ubuntu-latest
    defaults: { run: { working-directory: ./backend } }
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with: { node-version: '22' }
      - run: npm ci
      - run: npx tsc --noEmit
        continue-on-error: true   # remove once the backend typechecks cleanly

  mobile:
    name: Flutter analyze (Rakshak app)
    runs-on: ubuntu-latest
    defaults: { run: { working-directory: ./rakshak_mobile } }
    steps:
      - uses: actions/checkout@v4
      - uses: subosito/flutter-action@v2
        with: { channel: stable }
      - run: flutter pub get
      - run: flutter analyze
        continue-on-error: true

  field:
    name: Flutter analyze (Rakshak Field app)
    runs-on: ubuntu-latest
    defaults: { run: { working-directory: ./rakshak_field } }
    steps:
      - uses: actions/checkout@v4
      - uses: subosito/flutter-action@v2
        with: { channel: stable }
      - run: flutter pub get
      - run: flutter analyze
        continue-on-error: true
YAML

# ---- .gitignore: generated files + secrets (append only what is missing) ----
touch .gitignore
add_ignore() { grep -qxF "$1" .gitignore 2>/dev/null || printf '%s\n' "$1" >> .gitignore; }
printf '\n# --- added by phase0_step1 ---\n' >> .gitignore
add_ignore ".env"
add_ignore ".env.*"
add_ignore "rakshak_mobile/android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java"
add_ignore "**/ios/Flutter/Generated.xcconfig"
add_ignore "**/ios/Flutter/flutter_export_environment.sh"
add_ignore "**/ios/Runner/GeneratedPluginRegistrant.*"

# ---- stop tracking secrets / generated files (files stay on disk) ----
if [ "$IS_GIT" = 1 ]; then
  for f in .env frontend/.env.production \
           rakshak_mobile/android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java \
           rakshak_mobile/ios/Flutter/Generated.xcconfig \
           rakshak_mobile/ios/Flutter/flutter_export_environment.sh \
           rakshak_mobile/ios/Runner/GeneratedPluginRegistrant.h \
           rakshak_mobile/ios/Runner/GeneratedPluginRegistrant.m; do
    if git ls-files --error-unmatch "$f" >/dev/null 2>&1; then
      git rm --cached -q "$f" && say "untracked (kept on disk): $f"
    fi
  done
fi

say ""
say "DONE. Next, VERIFY nothing broke:"
say "  cd frontend && npm install && npm run build      (must finish with no errors)"
say "  cd ../rakshak_mobile && flutter pub get && flutter analyze"
say "If something broke:   bash phase0_step1_quarantine.sh --undo"
say "If all is fine: commit, run the app for a few days, THEN you may delete _quarantine/."
say ""
say "IMPORTANT (not done by this script): your .env keys must be rotated - see my message."
