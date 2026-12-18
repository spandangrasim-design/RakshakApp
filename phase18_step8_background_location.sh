#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 8 : tracking that keeps working with the screen off + GPS accuracy
#
# WHY: the map showed bursts of points followed by 4-28 minute gaps. Android freezes an app
#      that is not on screen. A "foreground service" (the small "Rakshak patrol in progress"
#      notification) keeps tracking alive. It runs ONLY while a route is open, and it needs only the
#      normal "while using the app" location permission (NOT "Allow all the time").
# WHAT:
#   * both apps: location tracking runs as a foreground service during an open route.
#     (guest app: its existing GPS stream; patrol app: a keep-alive stream is added.)
#   * both apps: each ping also sends the GPS accuracy in metres.
#   * both AndroidManifests: FOREGROUND_SERVICE, FOREGROUND_SERVICE_LOCATION, POST_NOTIFICATIONS.
#   * server: ping stores accuracy. SQL/025_breadcrumb_accuracy.sql = ONE additive column
#     (works before the SQL is run; accuracy is simply not stored until then).
#
# PLAY CONSOLE (one-time, by you): App content -> "Foreground service permissions" -> declare
#      type LOCATION, reason "tracks the guard's patrol route while a patrol is in progress".
#
# Usage from the repo ROOT:  bash phase18_step8_background_location.sh [--apply|--undo]
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
BKD="_phase0_backup/phase18_step8"
FILES="backend/src/index.ts rakshak_field/lib/api.dart rakshak_field/lib/screens/run_screen.dart rakshak_mobile/lib/screens/patrol_route_screen.dart rakshak_field/android/app/src/main/AndroidManifest.xml rakshak_mobile/android/app/src/main/AndroidManifest.xml"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BKD/$f" ] && cp "$BKD/$f" "$f" && echo "restored $f"; done
  [ -f SQL/025_breadcrumb_accuracy.sql ] && rm SQL/025_breadcrumb_accuracy.sql && echo "removed SQL/025_breadcrumb_accuracy.sql"; exit 0
fi

python3 - "$MODE" "$BKD" $FILES <<'PY'
import sys, os, shutil, re
mode, bkd, F_BE, F_API, F_RUN, F_PAT, F_MF1, F_MF2 = sys.argv[1:9]
MARK = 'PHASE18_BG'
def load(p):
    raw = open(p, encoding='utf-8', newline='').read()
    return raw, ('\r\n' in raw), raw.replace('\r\n', '\n')
def rep(s, old, new, label, count=1):
    n = s.count(old)
    if n != count:
        print(f"STOP: anchor '{label}' found {n} times (expected {count}). Nothing changed."); sys.exit(2)
    return s.replace(old, new)
plans = []

# ---- server ----
raw, crlf, s = load(F_BE)
if MARK in s: print(f"{F_BE}: already patched"); plans.append(None)
else:
    s = rep(s, "    const { session_id, round_id, lat, lng, is_final_stop } = await c.req.json();\n",
               "    const { session_id, round_id, lat, lng, is_final_stop, accuracy } = await c.req.json();\n", 'ping body')
    s = rep(s, "    const { error: crumbError } = await supabase.from('patrol_breadcrumbs').insert([{\n      session_id, round_id, guard_id: authenticatedGuardId, lat, lng\n    }]);\n    if (crumbError) throw crumbError;\n",
"""    // PHASE18_BG: store the GPS accuracy (metres) when the app sends it; works even before the SQL column exists
    const crumbRow: Record<string, any> = { session_id, round_id, guard_id: authenticatedGuardId, lat, lng };
    const accNum = Number(accuracy);
    let { error: crumbError } = await supabase.from('patrol_breadcrumbs').insert([
      Number.isFinite(accNum) && accNum >= 0 && accNum < 100000 ? { ...crumbRow, accuracy: accNum } : crumbRow,
    ]);
    if (crumbError && /accuracy/i.test(String((crumbError as any).message || ''))) {
      ({ error: crumbError } = await supabase.from('patrol_breadcrumbs').insert([crumbRow]));
    }
    if (crumbError) throw crumbError;
""", 'crumb insert')
    plans.append((F_BE, raw, crlf, s))

# ---- guest app api.dart ----
raw, crlf, s = load(F_API)
if MARK in s: print(f"{F_API}: already patched"); plans.append(None)
else:
    s = rep(s, "  static Future<void> pingRun(String sessionId, String roundId, double lat, double lng) async {\n    await _request('POST', '/patrols/session/ping', body: {\n      'session_id': sessionId,\n      'round_id': roundId,\n      'lat': lat,\n      'lng': lng,\n",
               "  static Future<void> pingRun(String sessionId, String roundId, double lat, double lng, {double? accuracy}) async {\n    await _request('POST', '/patrols/session/ping', body: {\n      'session_id': sessionId,\n      'round_id': roundId,\n      'lat': lat,\n      'lng': lng,\n      if (accuracy != null) 'accuracy': accuracy, // PHASE18_BG\n", 'pingRun')
    plans.append((F_API, raw, crlf, s))

# ---- guest app run_screen.dart ----
raw, crlf, s = load(F_RUN)
if MARK in s: print(f"{F_RUN}: already patched"); plans.append(None)
else:
    s = rep(s, "import 'dart:convert';\nimport 'dart:typed_data';\n", "import 'dart:convert';\nimport 'dart:io' show Platform;\nimport 'dart:typed_data';\n", 'imports')
    s = rep(s, "await Api.pingRun(id, widget.route['id'].toString(), position.latitude, position.longitude);",
               "await Api.pingRun(id, widget.route['id'].toString(), position.latitude, position.longitude, accuracy: position.accuracy);", 'pingRun call')
    s = rep(s, "    _gpsSub = Geolocator.getPositionStream(\n      locationSettings: const LocationSettings(\n        accuracy: LocationAccuracy.bestForNavigation,\n        distanceFilter: 3,\n      ),\n    ).listen(",
               "    _gpsSub = Geolocator.getPositionStream(\n      locationSettings: _trackingSettings(),\n    ).listen(", 'stream')
    s = rep(s, "  void _startGpsTracking() {\n",
"""  // PHASE18_BG: on Android the stream runs as a foreground service (small notification), so tracking
  // keeps going with the screen off. It only exists while a route is open.
  LocationSettings _trackingSettings() {
    if (Platform.isAndroid) {
      return AndroidSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 3,
        intervalDuration: const Duration(seconds: 8),
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: 'Rakshak patrol in progress',
          notificationText: 'Your location is being recorded for this route.',
          enableWakeLock: true,
        ),
      );
    }
    return const LocationSettings(accuracy: LocationAccuracy.bestForNavigation, distanceFilter: 3);
  }

  void _startGpsTracking() {
""", 'startGps def')
    plans.append((F_RUN, raw, crlf, s))

# ---- patrol app ----
raw, crlf, s = load(F_PAT)
if MARK in s: print(f"{F_PAT}: already patched"); plans.append(None)
else:
    s = rep(s, "import 'dart:convert';\n", "import 'dart:convert';\nimport 'dart:io' show Platform;\n", 'imports')
    s, n = re.subn(r"^([ \t]*)_breadcrumbTimer\?\.cancel\(\);[ \t]*$", r"\1_breadcrumbTimer?.cancel();\n\1_stopKeepAlive();", s, flags=re.M)  # every place a run stops
    s = rep(s, "          _breadcrumbTimer = Timer.periodic(const Duration(seconds: 10), (_) {\n            _sendBreadcrumbPing(\n                roundId: roundId, isFinalStop: false, forceSend: true);\n          });\n",
               "          _breadcrumbTimer = Timer.periodic(const Duration(seconds: 10), (_) {\n            _sendBreadcrumbPing(\n                roundId: roundId, isFinalStop: false, forceSend: true);\n          });\n          _startKeepAlive(); // PHASE18_BG\n", 'timer')
    s = rep(s, "          'lat': pos.latitude,\n          'lng': pos.longitude,\n          'is_final_stop': isFinalStop,\n",
               "          'lat': pos.latitude,\n          'lng': pos.longitude,\n          'accuracy': pos.accuracy,\n          'is_final_stop': isFinalStop,\n", 'ping body')
    s = rep(s, "  Future<void> _fetchHandovers() async {\n" if "_fetchHandovers" in s else "  Future<void> _handleScanCheckpoint({\n",
               """  // PHASE18_BG: keeps tracking alive with the screen off (Android foreground service, only while a route is open)
  StreamSubscription<Position>? _keepAliveSub;

  void _startKeepAlive() {
    _keepAliveSub?.cancel();
    try {
      final LocationSettings settings = Platform.isAndroid
          ? AndroidSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 0,
              intervalDuration: const Duration(seconds: 10),
              foregroundNotificationConfig: const ForegroundNotificationConfig(
                notificationTitle: 'Rakshak patrol in progress',
                notificationText: 'Your location is being recorded for this route.',
                enableWakeLock: true,
              ),
            )
          : const LocationSettings(accuracy: LocationAccuracy.high);
      _keepAliveSub = Geolocator.getPositionStream(locationSettings: settings).listen((_) {}, onError: (_) {});
    } catch (_) {}
  }

  void _stopKeepAlive() {
    _keepAliveSub?.cancel();
    _keepAliveSub = null;
  }

""" + ("  Future<void> _fetchHandovers() async {\n" if "_fetchHandovers" in s else "  Future<void> _handleScanCheckpoint({\n"), 'methods')
    print(f"  patrol app: keep-alive stop added in {n} places")
    plans.append((F_PAT, raw, crlf, s))

# ---- manifests ----
perm = ('    <uses-permission android:name="android.permission.FOREGROUND_SERVICE"/>\n'
        '    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_LOCATION"/>\n'
        '    <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>\n')
for F in (F_MF1, F_MF2):
    raw, crlf, s = load(F)
    if 'FOREGROUND_SERVICE_LOCATION' in s: print(f"{F}: already has the permissions"); plans.append(None); continue
    s = rep(s, '    <uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION"/>\n',
               '    <uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION"/>\n' + perm, 'manifest ' + F)
    plans.append((F, raw, crlf, s))

if mode == 'dry':
    for pl in plans:
        if pl: print(f"would patch {pl[0]}")
    print("would add SQL/025_breadcrumb_accuracy.sql\nDRY RUN: nothing changed. Run again with --apply."); sys.exit(0)
for pl in plans:
    if not pl: continue
    p, raw, crlf, s = pl
    d = os.path.join(bkd, os.path.dirname(p)); os.makedirs(d, exist_ok=True)
    if not os.path.exists(os.path.join(bkd, p)): shutil.copy(p, os.path.join(bkd, p))
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
    print(f"patched {p}")
if not os.path.exists('SQL/025_breadcrumb_accuracy.sql'):
    open('SQL/025_breadcrumb_accuracy.sql', 'w').write("-- Phase 18 step 8: GPS accuracy (metres) of each breadcrumb. Additive and safe to run more than once.\nALTER TABLE public.patrol_breadcrumbs ADD COLUMN IF NOT EXISTS accuracy double precision;\n")
    print("created SQL/025_breadcrumb_accuracy.sql")
print("DONE.")
PY
