#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 0 / STEP 2 : two tiny, exact code fixes (REVERSIBLE)
#
#  FIX A (backend/src/index.ts)   Super Admin master switch now gates EVERY
#        geofence source (round override + plant fences used to ignore it).
#        Effect for tenants without the flag: geofencing can never apply.
#  FIX B (rakshak_field/lib/api.dart)  adds the missing Api.checkGeofence()
#        method that main.dart already calls (the Field app cannot compile
#        without it).
#
# Usage from the repo ROOT:
#   bash phase0_step2_gate_and_field_fix.sh          -> DRY RUN
#   bash phase0_step2_gate_and_field_fix.sh --apply  -> patch (backups kept)
#   bash phase0_step2_gate_and_field_fix.sh --undo   -> restore originals
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac

[ -f backend/src/index.ts ] && [ -f rakshak_field/lib/api.dart ] || { echo "ERROR: run from repo root."; exit 1; }
BK="_phase0_backup"
FILES=("backend/src/index.ts" "rakshak_field/lib/api.dart")

if [ "$MODE" = undo ]; then
  for f in "${FILES[@]}"; do
    if [ -f "$BK/$f" ]; then cp "$BK/$f" "$f"; echo "restored $f"; fi
  done
  exit 0
fi

python3 - "$MODE" <<'PY'
import sys
mode = sys.argv[1]

def patch(path, old, new, marker):
    s = open(path, encoding='utf-8', newline='').read()
    crlf = '\r\n' in s
    norm = s.replace('\r\n', '\n')
    if marker in norm:
        print(f"[skip] {path}: already patched"); return None
    n = norm.count(old)
    if n != 1:
        print(f"[ERROR] {path}: expected exactly 1 match, found {n}. NOT patching (file differs from what I audited)."); sys.exit(2)
    out = norm.replace(old, new)
    if crlf: out = out.replace('\n', '\r\n')
    return out

# ---------------- FIX A ----------------
A_OLD = """  if (!tenantId) return { enforced: false, source: 'NONE' };

  if (opts.roundId) {
    const { data: rRow } = await supabase"""
A_NEW = """  if (!tenantId) return { enforced: false, source: 'NONE' };

  // PHASE0: Level-1 master switch. The Super Admin entitlement must be ON before ANY fence
  // (round override, tenant, plant) can apply. Missing/false/error => no enforcement.
  const { data: gateRow } = await supabase.from('tenants').select('features').eq('id', tenantId).maybeSingle();
  if (gateRow?.features?.module_patrol?.allow_industry_geofence !== true) return { enforced: false, source: 'NONE' };

  if (opts.roundId) {
    const { data: rRow } = await supabase"""

# ---------------- FIX B ----------------
B_OLD = """  /// Set by main.dart: send the guard back to the join screen."""
B_NEW = """  /// Asks the server whether this GPS position is inside the allowed work zone.
  /// Throws ApiException (status 403, code OUTSIDE_GEOFENCE) when outside.
  static Future<void> checkGeofence({required double lat, required double lng}) async {
    await _request('POST', '/field/geofence-check', body: {'lat': lat, 'lng': lng});
  }

  /// Set by main.dart: send the guard back to the join screen."""

jobs = [
  ("backend/src/index.ts", A_OLD, A_NEW, "PHASE0: Level-1 master switch"),
  ("rakshak_field/lib/api.dart", B_OLD, B_NEW, "static Future<void> checkGeofence("),
]
results = []
for path, old, new, marker in jobs:
    results.append((path, patch(path, old, new, marker)))

if mode == "dry":
    for path, out in results:
        print(f"[dry] would patch {path}" if out is not None else f"[dry] nothing to do for {path}")
    print("\nDRY RUN ONLY - nothing changed. Re-run with --apply.")
else:
    import os, shutil
    for path, out in results:
        if out is None: continue
        bk = os.path.join("_phase0_backup", path)
        os.makedirs(os.path.dirname(bk), exist_ok=True)
        if not os.path.exists(bk): shutil.copy2(path, bk)
        open(path, 'w', encoding='utf-8', newline='').write(out)
        print(f"patched {path}   (backup: {bk})")
PY

if [ "$MODE" = apply ]; then
  echo
  echo "VERIFY:"
  echo "  cd backend && npm install && npx tsc --noEmit     (no NEW errors compared to before)"
  echo "  cd ../rakshak_field && flutter pub get && flutter analyze"
  echo "Undo any time:  bash phase0_step2_gate_and_field_fix.sh --undo"
fi
