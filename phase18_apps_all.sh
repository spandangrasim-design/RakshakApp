#!/usr/bin/env bash
# Runs Phase 18 steps 5, 6, 7, 8 in the right order (or undoes them in reverse order).
#   bash phase18_apps_all.sh            -> DRY RUN of all four
#   bash phase18_apps_all.sh --apply    -> apply all four
#   bash phase18_apps_all.sh --undo     -> undo all four
set -euo pipefail
MODE="${1:-}"
STEPS="phase18_step5_app_field.sh phase18_step6_handover_server.sh phase18_step7_app_handover.sh phase18_step8_background_location.sh"
[ "$MODE" = "--undo" ] && STEPS="phase18_step8_background_location.sh phase18_step7_app_handover.sh phase18_step6_handover_server.sh phase18_step5_app_field.sh"
for s in $STEPS; do
  [ -f "$s" ] || { echo "ERROR: $s not found in this folder"; exit 1; }
done
for s in $STEPS; do echo "=== $s ==="; bash "$s" $MODE; done
echo "=== all done ($MODE) ==="
