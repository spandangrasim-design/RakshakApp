#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 0 / STEP 4 : repair the broken PlantManagementPanel.tsx
#
# WHY: an earlier "decouple geofence from plant management" commit on dev removed
#      the START of the geofence section from this form but left its middle and
#      END behind. That leaves broken JSX, so the website cannot build.
#      (This is NOT caused by my scripts - dev was already broken.)
#
# WHAT: removes ONLY the leftover geofence fragment inside the Add/Edit Plant form.
#       Plant geofence fields never saved anyway (the code hard-codes
#       geofence_enabled: false and the backend ignores them).
#
# Usage from the repo ROOT:
#   bash phase0_step4_fix_plant_panel.sh          -> DRY RUN
#   bash phase0_step4_fix_plant_panel.sh --apply  -> patch (backup kept)
#   bash phase0_step4_fix_plant_panel.sh --undo   -> restore original
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac

F="frontend/src/components/PlantManagementPanel.tsx"
BK="_phase0_backup/step4/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }

if [ "$MODE" = undo ]; then
  [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup found"
  exit 0
fi

python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, re, os, shutil
mode, path, bk = sys.argv[1:4]
raw = open(path, encoding='utf-8', newline='').read()
crlf = '\r\n' in raw
s = raw.replace('\r\n', '\n')

START = '            <label className="inline-flex cursor-pointer items-center gap-2 text-xs font-semibold text-slate-700">'
END_ANCHOR = '        <div className="flex justify-end">'
if 'geofenceEnabled && (' not in s or s.count(START) != 1 or s.count(END_ANCHOR) != 1:
    if 'geofenceEnabled && (' not in s:
        print("[skip] no leftover geofence fragment found - nothing to fix"); sys.exit(0)
    print("[ERROR] file differs from what I audited (start/end markers not unique). NOT patching."); sys.exit(2)

a = s.index(START)
b = s.index(END_ANCHOR)
if a >= b:
    print("[ERROR] markers out of order. NOT patching."); sys.exit(2)
removed = s[a:b]
# sanity: removed block must be only the geofence leftovers
if 'Polygon Coordinates JSON' not in removed or 'handleSubmit' in removed or '<form' in removed:
    print("[ERROR] unexpected content in the block to remove. NOT patching."); sys.exit(2)

# keep the blank line that originally separated sections
out = s[:a].rstrip('\n') + '\n\n' + s[b:]
print(f"will remove {removed.count(chr(10))} leftover lines (geofence fragment inside the plant form)")
if mode == "apply":
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    if crlf: out = out.replace('\n', '\r\n')
    open(path, 'w', encoding='utf-8', newline='').write(out)
    print(f"patched {path}   (backup: {bk})")
else:
    print("\nDRY RUN ONLY - nothing changed. Re-run with --apply.")
PY

if [ "$MODE" = apply ]; then
  echo
  echo "VERIFY:  cd frontend && npm run build && cd .."
  echo "Undo:    bash phase0_step4_fix_plant_panel.sh --undo"
fi
