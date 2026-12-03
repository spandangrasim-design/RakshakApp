#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 8 / STEP 1 : remove the OLD geofence from the server (the new work-zone system is the only one now)
#   The old system (plant / industry / round-override fences, resolved by resolveTenantGeofence) ran in 9 places next to the
#   new work-zone gate. Only a test industry ever used it. Removed here:
#     - the 6 old checks in: scan, route start, patrol ping, offline sync, field run start, incident report
#     - /api/v1/tenant/geofence (GET + PATCH)       (old settings, replaced by the Geofencing page)
#     - /api/v1/field/geofence-check                (only the old Field lock screen used it)
#     - the round "geofence override" check and the override columns written on route save
#     - the old helper functions (resolveTenantGeofence, checkCoordsInGeofence, ...)
#   Nothing in the database is dropped (old columns stay, ignored). The new work-zone gate is untouched.
#   NOTE: saving a route no longer warns when a checkpoint is outside the fence (that check belonged to the old system).
#   Do the web (step 2) and Field app (step 3) cleanups right after; until then the old settings screens just do nothing.
#   bash phase8_step1_remove_old_geofence_server.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="backend/src/index.ts"; [ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
BK="_phase0_backup/phase8_step1"
if [ "$MODE" = undo ]; then [ -f "$BK/$F" ] && cp "$BK/$F" "$F" && echo "restored $F"; exit 0; fi

python3 - "$MODE" "$BK" <<'PY'
import sys, os, re, shutil
mode, bk = sys.argv[1:3]; apply = mode == "apply"; bad = False
p = "backend/src/index.ts"
raw = open(p, encoding='utf-8', newline='').read(); crlf = '\r\n' in raw; s = raw.replace('\r\n', '\n')

def cut(s, start, end, label, must_have=None):
    """remove from `start` through `end` (inclusive); both must be unique, start before end."""
    global bad
    if s.count(start) == 0 and (must_have is None): print(f"  [skip] {label} (already removed)"); return s
    if s.count(start) != 1: print(f"  [ERROR] {label}: start found {s.count(start)}x"); bad = True; return s
    i = s.index(start); j = s.find(end, i)
    if j < 0 or s.count(end) < 1: print(f"  [ERROR] {label}: end marker not found"); bad = True; return s
    j += len(end)
    if must_have and must_have not in s[i:j]: print(f"  [ERROR] {label}: unexpected content"); bad = True; return s
    print(f"  [ok] {label}  ({s[i:j].count(chr(10))} lines)"); return s[:i] + s[j:]
def rep(s, old, new, label):
    global bad
    if new in s and old not in s: print(f"  [skip] {label} (already done)"); return s
    if s.count(old) != 1: print(f"  [ERROR] {label}: found {s.count(old)}x"); bad = True; return s
    print(f"  [ok] {label}"); return s.replace(old, new, 1)

print(p)
s = cut(s, "    const scanFence = await resolveTenantGeofence(", "scanFenceCheck.message }, 403);\n    }\n", "scan: old fence check")
s = cut(s, "    const startFence = await resolveTenantGeofence(", "startFenceCheck.message }, 403);\n    }\n", "route start: old fence check")
s = cut(s, "    const pingFence = await resolveTenantGeofence(", "pingFenceCheck.message }, 403);\n    }\n", "patrol ping: old fence check")
s = cut(s, "      const syncFence = await resolveTenantGeofence(", "reason: syncFenceCheck.message || 'Outside geofence' });\n        continue;\n      }\n", "offline sync: old fence check")
s = cut(s, "    const runStartFence = await resolveTenantGeofence(", "runStartFenceCheck.message }, 403);\n    }\n", "field run start: old fence check")
s = cut(s, "    const incLat = body?.lat ?? body?.guard_lat ?? body?.latitude;\n", "incFenceCheck.message }, 403);\n    }\n", "incident report: old fence check")
s = cut(s, "app.get('/api/v1/tenant/geofence'", "'Failed to update industry geofence') }, 500);\n  }\n});\n", "/tenant/geofence (GET + PATCH)", must_have="app.patch('/api/v1/tenant/geofence'")
s = cut(s, "app.post('/api/v1/field/geofence-check'", "'Geofence check failed') }, 500);\n  }\n});\n\n", "/field/geofence-check")
s = cut(s, "    // RAKSHAK_ROUND_GEOFENCE_CHECK_V1\n", "      roundFenceColumns.geofence_radius_m = fenceOverrideEnabled && body?.geofence_radius_m != null ? Number(body.geofence_radius_m) : null;\n    }\n\n", "route save: override check + columns", must_have="roundFenceColumns")
s = rep(s, ".update({ name, ...roundFenceColumns })", ".update({ name })", "route save: update without override columns")
s = rep(s, ".insert([{ name, tenant_id: roundTenant, ...roundFenceColumns }])", ".insert([{ name, tenant_id: roundTenant }])", "route save: insert without override columns")
s = cut(s, "// ---------- RAKSHAK_GEOFENCE_RBAC_V1: Tenant Geofence & Hierarchical Read/Read-Write ----------\n", "function extractGuardCoordsFromScan", "old helper functions", must_have="function checkCoordsInGeofence")
if "function extractGuardCoordsFromScan" not in s and "extractGuardCoordsFromScan" in raw: s = s  # (marker consumed below)
# the marker itself was consumed by cut(): put it back
if "function extractGuardCoordsFromScan" not in s and "function extractGuardCoordsFromScan" in raw:
    k = s.find("(scan: any): { lat: number; lng: number } {")
    if k >= 0: s = s[:k] + "function extractGuardCoordsFromScan" + s[k:]
    else: print("  [ERROR] could not restore extractGuardCoordsFromScan"); bad = True

# nothing may still refer to the removed pieces
left = [n for n in ("resolveTenantGeofence","checkCoordsInGeofence","ActiveGeofence","BoundaryPoint","buildBoundaryFromRow","parseGeofencePolygon","pointInsideGeofencePolygon","hasValidBoundaryCoords","roundFenceColumns","fenceOverrideEnabled","geofence-check","tenant/geofence") if n in s]
if left: print("  [ERROR] still referenced:", left); bad = True
if "function extractGuardCoordsFromScan" not in s: print("  [ERROR] extractGuardCoordsFromScan lost"); bad = True

if bad: print("\n[ERROR] nothing was changed; send me the message above."); sys.exit(2)
if apply:
    dst = os.path.join(bk, p); os.makedirs(os.path.dirname(dst), exist_ok=True)
    if not os.path.exists(dst): shutil.copy2(p, dst)
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
    print(f"\nDone: {raw.count(chr(10)) - s.count(chr(10))} lines removed.")
else: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  cd backend && npx tsc --noEmit && cd ..
  git add backend/src phase8_step1_remove_old_geofence_server.sh
  git commit -m "refactor(geofence): remove the old plant/industry/round geofence from the server"
  git push origin HEAD:dev
MSG
