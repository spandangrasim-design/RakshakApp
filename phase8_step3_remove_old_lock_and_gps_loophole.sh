#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 8 / STEP 3 : apps - remove the OLD lock screen, close the "no GPS = QR position" loophole
#   FIELD app
#     - removes the old Field-only lock screen (with its "Close Lock Screen" button, which let a guard dismiss the lock).
#       The new whole-app lock (GeofenceGate) already covers everything; a refused scan now just stops, the lock shows.
#     - removes the unused old call to /field/geofence-check (that endpoint was removed in phase8_step1).
#   RAKSHAK MOBILE (App 1)
#     - LOOPHOLE: when the phone had no GPS fix, a scan was sent with the QR code's own coordinates as the guard's
#       position ("I am exactly at the checkpoint"), and so was the route start. Now the app never invents a position:
#       a scan without a real GPS fix is not sent (the guard is asked to turn GPS on and try again); the route start
#       sends no position, so the server's work-zone rule decides (no GPS in a Block industry = locked).
#   bash phase8_step3_remove_old_lock_and_gps_loophole.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="rakshak_field/lib/screens/run_screen.dart rakshak_field/lib/api.dart rakshak_field/lib/widgets/geofence_lock_screen.dart rakshak_mobile/lib/screens/locked_camera_screen.dart rakshak_mobile/lib/screens/patrol_route_screen.dart"
BK="_phase0_backup/phase8_step3"
if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BK/$f" ] && mkdir -p "$(dirname "$f")" && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0
fi
for f in rakshak_field/lib/screens/run_screen.dart rakshak_field/lib/api.dart rakshak_mobile/lib/screens/locked_camera_screen.dart rakshak_mobile/lib/screens/patrol_route_screen.dart; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done

python3 - "$MODE" "$BK" <<'PY'
import sys, os, shutil
mode, bk = sys.argv[1:3]; apply = mode == "apply"; bad = False
def load(p):
    s = open(p, encoding='utf-8', newline='').read(); return ('\r\n' in s), s.replace('\r\n', '\n')
def backup(p):
    dst = os.path.join(bk, p); os.makedirs(os.path.dirname(dst), exist_ok=True)
    if not os.path.exists(dst): shutil.copy2(p, dst)
def save(p, s, crlf):
    backup(p); open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
def swap(s, start, end, new, label, must_have=None):
    global bad
    n = s.count(start)
    if n == 0: print(f"  [skip] {label} (already done)"); return s
    if n != 1: print(f"  [ERROR] {label}: start found {n}x"); bad = True; return s
    i = s.index(start); j = s.find(end, i)
    if j < 0: print(f"  [ERROR] {label}: end marker not found"); bad = True; return s
    j += len(end)
    if must_have and must_have not in s[i:j]: print(f"  [ERROR] {label}: unexpected content"); bad = True; return s
    print(f"  [ok] {label}  ({s[i:j].count(chr(10))} lines)"); return s[:i] + new + s[j:]
def rep(s, old, new, label):
    global bad
    if new in s and old not in s: print(f"  [skip] {label} (already done)"); return s
    if s.count(old) != 1: print(f"  [ERROR] {label}: found {s.count(old)}x"); bad = True; return s
    print(f"  [ok] {label}"); return s.replace(old, new, 1)

# ---------------- FIELD: run screen
p = "rakshak_field/lib/screens/run_screen.dart"; print(p); crlf, s = load(p)
s = rep(s, "import '../widgets/geofence_lock_screen.dart';\n", "", "import of the old lock screen") if "geofence_lock_screen.dart" in s else (print("  [skip] import (already removed)") or s)
s = swap(s, "  bool _geofenceLocked = false;\n", "  Future<void> Function()? _geofenceRetryAction;\n", "", "old lock state", must_have="_geofenceRetryAction")
s = swap(s, "  void _showGeofenceLock(ApiException e, Future<void> Function() retryAction) {", "      setState(() => _geofenceRetrying = false);\n    }\n  }\n", "", "old lock methods", must_have="_handleGeofenceRetry")
s = swap(s, "      if (e.isGeofenceLock) {\n        _showGeofenceLock(e, _scan);\n        return;\n      }\n", "        return;\n      }\n",
         "      if (e.isGeofenceLock) {\n        // Outside the work zone: the whole-app lock (GeofenceGate) is already on screen, nothing more to do here.\n        setState(() => _busy = false);\n        return;\n      }\n", "refused scan: just stop, the app lock shows")
s = swap(s, "    if (_geofenceLocked) {\n      return GeofenceLockScreen(", "        onDismiss: () => setState(() => _geofenceLocked = false),\n      );\n    }\n", "", "old lock screen in build")
for n in ("_geofenceLocked", "_geofenceRetry", "_geofenceLockMessage", "_geofenceLockCode", "GeofenceLockScreen", "_showGeofenceLock", "_handleGeofenceRetry", "geofence_lock_screen"):
    if n in s: print(f"  [ERROR] still referenced: {n}"); bad = True
if apply and not bad: save(p, s, crlf)

# ---------------- FIELD: api
p = "rakshak_field/lib/api.dart"; print("\n" + p); crlf, s = load(p)
s = swap(s, "  /// Asks the server whether this GPS position is inside the allowed work zone.\n", "    await _request('POST', '/field/geofence-check', body: {'lat': lat, 'lng': lng});\n  }\n\n", "", "unused call to the removed endpoint", must_have="geofence-check")
if "geofence-check" in s or "checkGeofence" in s: print("  [ERROR] still referenced"); bad = True
if apply and not bad: save(p, s, crlf)

# ---------------- FIELD: delete the old lock screen file
p = "rakshak_field/lib/widgets/geofence_lock_screen.dart"; print("\n" + p)
if os.path.exists(p):
    print("  [ok] file removed")
    if apply and not bad: backup(p); os.remove(p)
else: print("  [skip] already removed")

# ---------------- MOBILE: scan
p = "rakshak_mobile/lib/screens/locked_camera_screen.dart"; print("\n" + p); crlf, s = load(p)
GUARD_BLOCK = """      // Never invent the guard's position: without a real GPS fix the scan cannot be proven, so it is not sent.
      var guardPos = _guardPosition;
      if (guardPos == null) {
        try {
          guardPos = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 8),
          );
          _guardPosition = guardPos;
        } catch (_) {}
      }
      if (guardPos == null) {
        _showSnack('Location is not available. Turn on GPS, wait a few seconds and try again.', Colors.red, seconds: 5);
        return;
      }

"""
PAYLOAD_START = "      final payload = <String, dynamic>{\n        'client_scan_id': clientScanId,"
copies = s.count(GUARD_BLOCK)
if copies == 0:
    if s.count(PAYLOAD_START) != 1: print("  [ERROR] no GPS: payload start found %dx" % s.count(PAYLOAD_START)); bad = True
    else: s = s.replace(PAYLOAD_START, GUARD_BLOCK + PAYLOAD_START, 1); print("  [ok] no GPS: do not send the scan")
elif copies == 1: print("  [skip] no GPS: do not send the scan (already done)")
else:
    s = s.replace(GUARD_BLOCK, "", copies - 1); print("  [ok] no GPS: removed %d duplicated copy(ies) of the check (left by running --apply twice)" % (copies - 1))
s = rep(s, "        'guard_lat': _guardPosition?.latitude ?? widget.expectedLat,\n        'guard_lng': _guardPosition?.longitude ?? widget.expectedLng,\n",
           "        'guard_lat': guardPos.latitude,\n        'guard_lng': guardPos.longitude,\n", "send the real position only")
if "?? widget.expectedLat" in s or "?? widget.expectedLng" in s: print("  [ERROR] fallback still present"); bad = True
if apply and not bad: save(p, s, crlf)

# ---------------- MOBILE: route start
p = "rakshak_mobile/lib/screens/patrol_route_screen.dart"; print("\n" + p); crlf, s = load(p)
s = rep(s, "      double initLat = startLat;\n      double initLng = startLng;\n",
           "      // Never use the QR code's coordinates as the guard's position: without a real GPS fix, send none.\n      double? initLat;\n      double? initLng;\n", "route start: no invented position")
s = rep(s, "          'lat': initLat,\n          'lng': initLng,\n", "          if (initLat != null && initLng != null) ...{'lat': initLat, 'lng': initLng},\n", "route start: send position only if real")
if apply and not bad: save(p, s, crlf)

if bad: print("\n[ERROR] nothing was changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  git add -A rakshak_field rakshak_mobile phase8_step3_remove_old_lock_and_gps_loophole.sh
  git commit -m "refactor(geofence): remove the old Field lock screen; never invent a GPS position in App 1"
  git push origin HEAD:dev
  -> the GitHub "Test APK" run does flutter analyze; send me any error lines.
MSG
