#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 3 / STEP 1B : a button on GitHub that CHECKS the Flutter code and builds a TEST APK
#
# Adds ONE new file:  .github/workflows/test-apk-dev.yml
#   * runs automatically when app code is pushed to the DEV branch (never for main)
#   * runs `flutter analyze` first (so you see Dart errors in the log - no Flutter needed on your PC)
#   * builds a DEBUG apk that talks to the DEV server (dev-rakshak-api...), NOT production
#   * gives you the APK as a download (Artifacts) at the bottom of the run page
# Your existing release workflows are not touched.
#
#   bash phase3_step1b_test_apk_workflow.sh [--apply | --undo]       (repo root)
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F=".github/workflows/test-apk-dev.yml"
[ -d .github/workflows ] || { echo "ERROR: run from the repo root."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$F" ] && rm "$F" && echo "removed $F" || echo "nothing to undo"; exit 0; fi
if [ "$MODE" = dry ]; then echo "will create $F"; echo; echo "DRY RUN ONLY - nothing changed. Re-run with --apply."; exit 0; fi
cat > "$F" <<'YML'
name: Test APK (dev branch, dev server)

# Runs by itself whenever app code (or this file) is pushed to the dev branch. Never runs for main.
on:
  push:
    branches: [ dev ]
    paths:
      - 'rakshak_mobile/**'
      - 'rakshak_field/**'
      - '.github/workflows/test-apk-dev.yml'

jobs:
  check-and-build:
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        app: [ rakshak_mobile, rakshak_field ]
    steps:
      - name: Checkout Repository
        uses: actions/checkout@v4

      - name: Set up Java JDK 17
        uses: actions/setup-java@v4
        with:
          distribution: 'temurin'
          java-version: '17'

      - name: Set up Flutter SDK
        uses: subosito/flutter-action@v2
        with:
          channel: 'stable'
          cache: true

      - name: Install dependencies
        working-directory: ${{ matrix.app }}
        run: flutter pub get

      # Errors stop the run (read them in this log). Style hints and warnings are shown but do not stop it.
      - name: Check the code (flutter analyze)
        working-directory: ${{ matrix.app }}
        run: flutter analyze --no-fatal-infos --no-fatal-warnings

      - name: Build TEST debug APK (points at the DEV server, not production)
        working-directory: ${{ matrix.app }}
        run: |
          if [ "${{ matrix.app }}" = "rakshak_mobile" ]; then
            flutter build apk --debug --dart-define=API_HOST=https://dev-rakshak-api.spandangrasim.workers.dev
          else
            flutter build apk --debug --dart-define=API_BASE=https://dev-rakshak-api.spandangrasim.workers.dev/api/v1
          fi

      - name: Upload TEST APK
        uses: actions/upload-artifact@v4
        with:
          name: test-apk-${{ matrix.app }}-DEV-SERVER
          path: ${{ matrix.app }}/build/app/outputs/flutter-apk/*.apk
YML
echo "created $F"
echo
echo "NEXT:  git add $F phase3_step1b_test_apk_workflow.sh && git commit -m 'ci: manual flutter check + test APK against dev server' && git push origin HEAD:dev"
echo "Then on GitHub: Actions tab -> 'Test APK (dev branch, dev server)' -> open the newest run (it starts by itself after the push)."
