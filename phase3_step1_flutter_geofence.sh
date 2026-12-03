#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 3 / STEP 1 : both Flutter apps learn about the work zone
#
#  NEW  <app>/lib/geofence/geofence_core.dart   (identical in both apps)
#       - downloads + caches the work-zone policy (works offline)
#       - watches GPS; in "Block" mode LOCKS THE WHOLE APP outside every zone (exact message, Retry button)
#       - trial mode ("only record"): phone never locks, server only records
#       - adds the guard's location to EVERY request sent to our server (X-Geo-Fix header)
#       - a server "geofence_locked" refusal also locks the whole app
#  rakshak_mobile (login app): main.dart replaced; dashboard starts/stops the service;
#       QR-scan screens now stop a far-away scan IMMEDIATELY (before selfie / site photo);
#       backend address can be switched for test builds:  --dart-define=API_HOST=https://dev-rakshak-api.spandangrasim.workers.dev
#  rakshak_field (guest app): main.dart replaced; service starts after joining; same early far-from-checkpoint stop.
#
# Industries with geofencing OFF are not affected: no GPS watching, no extra headers.
#
#   bash phase3_step1_flutter_geofence.sh [--apply | --undo]       (run from the repo root)
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
BK="_phase0_backup/phase3_step1"
for f in rakshak_mobile/lib/main.dart rakshak_field/lib/main.dart; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done

if [ "$MODE" = undo ]; then
  if [ -d "$BK" ]; then (cd "$BK" && find . -type f) | while read -r f; do cp "$BK/$f" "$f" && echo "restored $f"; done; fi
  for f in rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart; do [ -f "$f" ] && rm "$f" && rmdir "$(dirname "$f")" 2>/dev/null && echo "removed $f" || true; done
  exit 0
fi

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
cat > "$W/core.dart" <<'CORE_EOF'
// Rakshak work-zone (geofence) core. IDENTICAL file in both apps (rakshak_mobile and rakshak_field).
//
// What it does
//   * downloads the work-zone policy from the server and keeps a copy on the phone (works offline)
//   * watches GPS and LOCKS THE WHOLE APP when the guard is outside every active zone (block mode only)
//   * adds the guard's current location to every request sent to our server (header X-Geo-Fix)
//     so the SERVER can make the real decision; the phone check is only for a fast, friendly lock screen
//   * trial mode ("AUDIT"): the phone never locks, the server only records
//
// Rules mirror backend/src/geofence/policy.ts exactly (same distance maths, same 30 m GPS allowance).
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

const String kOutsideMessage =
    "Your current location is outside your organization's authorized work zone. Please enter an approved geofence area to continue.";
const String kNoGpsMessage = 'Turn on location services so we can verify your work zone.';
const String kMockMessage = 'Mock or fake location is not allowed. Disable it and try again.';

/// Same limit the server uses to accept a scan (backend GEOFENCE_RADIUS_M, default 250 m).
const double kCheckpointRangeM = 250.0;

// ---------------------------------------------------------------- models

class GeoFence {
  GeoFence({
    required this.id,
    required this.name,
    required this.lat,
    required this.lng,
    required this.radiusM,
    this.boundary,
  });

  final String id;
  final String name;
  final double lat;
  final double lng;
  final double radiusM;

  /// Corner points [[lat, lng], ...] of a drawn boundary, or null for a circle.
  final List<List<double>>? boundary;

  factory GeoFence.fromJson(Map<String, dynamic> j) {
    List<List<double>>? b;
    final raw = j['boundary'];
    if (j['shape'] == 'POLYGON' && raw is List && raw.length >= 3) {
      b = raw
          .map<List<double>>((p) => <double>[(p[0] as num).toDouble(), (p[1] as num).toDouble()])
          .toList();
    }
    return GeoFence(
      id: '${j['id']}',
      name: '${j['name']}',
      lat: (j['lat'] as num).toDouble(),
      lng: (j['lng'] as num).toDouble(),
      radiusM: (j['radius_m'] as num).toDouble(),
      boundary: b,
    );
  }
}

class GeoPolicy {
  GeoPolicy({required this.enforced, required this.mode, required this.fences});

  final bool enforced;
  final String mode; // 'ENFORCE' or 'AUDIT'
  final List<GeoFence> fences;

  factory GeoPolicy.fromJson(Map<String, dynamic> j) {
    final fences = <GeoFence>[];
    final raw = j['fences'];
    if (raw is List) {
      for (final f in raw) {
        try {
          fences.add(GeoFence.fromJson(Map<String, dynamic>.from(f as Map)));
        } catch (_) {
          // a malformed fence must never crash the app
        }
      }
    }
    return GeoPolicy(
      enforced: j['enforced'] == true && fences.isNotEmpty,
      mode: j['mode'] == 'AUDIT' ? 'AUDIT' : 'ENFORCE',
      fences: fences,
    );
  }
}

class GeoLock {
  const GeoLock(this.code, this.message, {this.distanceM});
  final String code;
  final String message;
  final double? distanceM;
}

// ---------------------------------------------------------------- maths

double _rad(double d) => d * math.pi / 180.0;

double haversineM(double aLat, double aLng, double bLat, double bLng) {
  final dLat = _rad(bLat - aLat);
  final dLng = _rad(bLng - aLng);
  final h = math.pow(math.sin(dLat / 2), 2) +
      math.cos(_rad(aLat)) * math.cos(_rad(bLat)) * math.pow(math.sin(dLng / 2), 2);
  return 2 * 6371008.8 * math.asin(math.min(1.0, math.sqrt(h)));
}

double _segDist(double px, double py, double ax, double ay, double bx, double by) {
  final dx = bx - ax;
  final dy = by - ay;
  final l2 = dx * dx + dy * dy;
  var t = l2 == 0 ? 0.0 : ((px - ax) * dx + (py - ay) * dy) / l2;
  t = math.max(0.0, math.min(1.0, t));
  final cx = ax + t * dx;
  final cy = ay + t * dy;
  return math.sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
}

/// Metres OUTSIDE the boundary: <= 0 means inside (or on the edge).
double _polygonOutsideM(List<List<double>> b, double lat, double lng) {
  final k = math.cos(_rad(lat));
  final xs = <double>[];
  final ys = <double>[];
  for (final p in b) {
    xs.add((p[1] - lng) * 111320.0 * k);
    ys.add((p[0] - lat) * 111320.0);
  }
  var inside = false;
  var best = double.infinity;
  for (var i = 0, j = b.length - 1; i < b.length; j = i++) {
    final xi = xs[i], yi = ys[i], xj = xs[j], yj = ys[j];
    if ((yi > 0) != (yj > 0) && 0 < ((xj - xi) * (0 - yi)) / (yj - yi) + xi) inside = !inside;
    best = math.min(best, _segDist(0, 0, xi, yi, xj, yj));
  }
  return inside ? -best : best;
}

double _outsideM(GeoFence f, double lat, double lng) {
  final b = f.boundary;
  if (b != null) return _polygonOutsideM(b, lat, lng);
  return haversineM(lat, lng, f.lat, f.lng) - f.radiusM;
}

/// Returns null when the guard is inside a zone, otherwise the shortest distance (m) to the nearest zone edge.
double? distanceOutsideAllZones(GeoPolicy p, double lat, double lng, double accuracyM) {
  final credit = math.min(math.max(accuracyM, 0.0), 30.0); // small GPS-noise allowance, capped
  var best = double.infinity;
  for (final f in p.fences) {
    final d = _outsideM(f, lat, lng);
    if (d <= credit) return null;
    if (d < best) best = d;
  }
  return best;
}

// ---------------------------------------------------------------- service

class GeofenceService with WidgetsBindingObserver {
  GeofenceService._();
  static final GeofenceService instance = GeofenceService._();

  static const String _prefsKey = 'geofence_policy_v1';

  /// Not null => the whole app must show the lock screen.
  final ValueNotifier<GeoLock?> lock = ValueNotifier<GeoLock?>(null);
  final ValueNotifier<bool> checking = ValueNotifier<bool>(false);

  String _apiBase = '';
  Future<String?> Function()? _token;
  String appBuild = 'dev';

  GeoPolicy? _policy;
  Position? _last;
  int _lastAtMs = 0;
  int _skewMs = 0; // server clock minus phone clock, so a wrong phone clock cannot look like "stale GPS"
  bool _gpsProblem = false;
  bool _started = false;
  StreamSubscription<Position>? _sub;
  Timer? _timer;

  bool get active => _started;

  /// Only industries that actually use geofencing pay for GPS lookups on every request.
  bool get wantsFix => _policy?.enforced == true;
  String get apiHost => _apiBase.isEmpty ? '' : Uri.parse(_apiBase).host;

  /// Safe to call many times; only the first call after sign-in does the work.
  Future<void> start({
    required String apiBase,
    required Future<String?> Function() tokenProvider,
    String appBuild = 'dev',
  }) async {
    if (_started) return;
    _started = true;
    _apiBase = apiBase;
    _token = tokenProvider;
    this.appBuild = appBuild;
    WidgetsBinding.instance.addObserver(this);
    await _loadCached();
    _reevaluate();
    await refreshPolicy();
    await _syncStream();
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 60), (_) async {
      await refreshPolicy();
      await _syncStream();
      _reevaluate();
    });
  }

  /// Call on logout / session end.
  Future<void> stop() async {
    _started = false;
    _timer?.cancel();
    _timer = null;
    await _sub?.cancel();
    _sub = null;
    _token = null;
    _policy = null;
    _last = null;
    _gpsProblem = false;
    lock.value = null;
    WidgetsBinding.instance.removeObserver(this);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefsKey);
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _started) {
      recheck();
    }
  }

  // ---- policy ----

  Future<void> _loadCached() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final s = prefs.getString(_prefsKey);
      if (s == null || s.isEmpty) return;
      final j = jsonDecode(s);
      if (j is Map) _policy = GeoPolicy.fromJson(Map<String, dynamic>.from(j));
    } catch (_) {}
  }

  Future<void> refreshPolicy() async {
    final tokenProvider = _token;
    if (tokenProvider == null) return;
    try {
      final token = await tokenProvider();
      if (token == null || token.isEmpty) return;
      final res = await http
          .get(Uri.parse('$_apiBase/geofence/policy'), headers: {'Authorization': 'Bearer $token'})
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return; // offline / server trouble: keep the last known policy
      final j = jsonDecode(res.body);
      if (j is! Map || j['success'] != true) return;
      final m = Map<String, dynamic>.from(j);
      _policy = GeoPolicy.fromJson(m);
      final st = m['server_time'];
      if (st is num) _skewMs = st.toInt() - DateTime.now().millisecondsSinceEpoch;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, res.body);
    } catch (_) {
      // keep the last known policy: going offline must not switch the zone off
    }
  }

  // ---- location ----

  Future<bool> _permissionOk() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return false;
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
      return perm == LocationPermission.whileInUse || perm == LocationPermission.always;
    } catch (_) {
      return false;
    }
  }

  Future<void> _startPositionStream() async {
    await _sub?.cancel();
    _sub = null;
    final ok = await _permissionOk();
    _gpsProblem = !ok;
    if (ok) {
      _sub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, distanceFilter: 10),
      ).listen(_onPosition, onError: (Object _) {});
    }
    _reevaluate();
  }

  /// GPS is only watched for industries that use geofencing: no battery or permission cost for the others.
  Future<void> _syncStream() async {
    final want = _policy?.enforced == true;
    if (want && _sub == null) {
      await _startPositionStream();
    } else if (!want && _sub != null) {
      await _sub!.cancel();
      _sub = null;
      _gpsProblem = false;
    }
  }

  void _onPosition(Position p) {
    _last = p;
    _lastAtMs = DateTime.now().millisecondsSinceEpoch;
    _gpsProblem = false;
    _reevaluate();
  }

  void _reevaluate() {
    final p = _policy;
    // Trial mode and "off" never lock the phone. (In trial mode the server still records.)
    if (p == null || !p.enforced || p.mode != 'ENFORCE') {
      lock.value = null;
      return;
    }
    if (_gpsProblem) {
      lock.value = const GeoLock('GEOFENCE_MISSING_GPS', kNoGpsMessage);
      return;
    }
    final pos = _last;
    if (pos == null) return; // still waiting for the very first GPS fix: do not flash a lock
    if (pos.isMocked) {
      lock.value = const GeoLock('GEOFENCE_MOCK_LOCATION', kMockMessage);
      return;
    }
    if (pos.accuracy > 100) return; // too imprecise to judge: keep the previous state
    final out = distanceOutsideAllZones(p, pos.latitude, pos.longitude, pos.accuracy);
    lock.value = out == null ? null : GeoLock('OUTSIDE_GEOFENCE', kOutsideMessage, distanceM: out);
  }

  /// "Retry" button, app resume: fresh policy + fresh GPS fix + decide again.
  Future<void> recheck() async {
    if (!_started || checking.value) return;
    checking.value = true;
    try {
      await refreshPolicy();
      if (_policy?.enforced != true) {
        await _syncStream();
        _reevaluate();
        return;
      }
      final ok = await _permissionOk();
      _gpsProblem = !ok;
      if (ok) {
        if (_sub == null) {
          await _startPositionStream();
        }
        try {
          final p = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 15),
          );
          _last = p;
          _lastAtMs = DateTime.now().millisecondsSinceEpoch;
        } catch (_) {}
      }
      _reevaluate();
    } finally {
      checking.value = false;
    }
  }

  /// The server refused an action with geofence_locked. Lock now, even if our own copy of the policy is old.
  void forceLock(String message, String? code) {
    if (!_started) return;
    lock.value = GeoLock(
      (code == null || code.isEmpty) ? 'OUTSIDE_GEOFENCE' : code,
      message.isNotEmpty ? message : kOutsideMessage,
    );
  }

  /// Value for the X-Geo-Fix request header, or null when no usable fix exists.
  /// Format: lat,lng,accuracy_m,captured_at_ms(server clock),is_mocked(0|1)
  Future<String?> fixHeader() async {
    var pos = _last;
    var atMs = _lastAtMs;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (pos == null || now - atMs > 20000) {
      try {
        pos = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 6),
        );
        _last = pos;
        _lastAtMs = DateTime.now().millisecondsSinceEpoch;
        atMs = _lastAtMs;
      } catch (_) {
        if (pos == null || now - atMs > 90000) return null; // better no fix than a stale one
      }
    }
    final fix = pos;
    if (fix == null) return null;
    return '${fix.latitude},${fix.longitude},${fix.accuracy.round()},${atMs + _skewMs},${fix.isMocked ? 1 : 0}';
  }

  /// Checkpoint range check done at QR-scan time, BEFORE any selfie or photo.
  /// Returns a message when the guard is too far; null when close enough (or when GPS is unavailable and the
  /// existing screens/server should decide).
  Future<String?> tooFarFromCheckpoint(double cpLat, double cpLng, {String? name}) async {
    if (cpLat == 0 && cpLng == 0) return null;
    try {
      if (!await _permissionOk()) return null;
      final pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 10),
      );
      final d = Geolocator.distanceBetween(pos.latitude, pos.longitude, cpLat, cpLng);
      if (d > kCheckpointRangeM) {
        final who = (name == null || name.isEmpty) ? 'this checkpoint' : '"$name"';
        return 'You are ${d.round()} m away from $who. Move within ${kCheckpointRangeM.round()} m of the checkpoint and scan again.';
      }
    } catch (_) {}
    return null;
  }
}

// ---------------------------------------------------------------- http hook

/// Wraps the app's HTTP client: adds the location header to every POST to our server and turns a
/// "geofence_locked" refusal into the full-app lock screen. Installed once in main() with http.runWithClient.
class GeoHeaderClient extends http.BaseClient {
  GeoHeaderClient(this._inner);
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final svc = GeofenceService.instance;
    final ours = svc.active && request.url.host == svc.apiHost;
    if (ours && svc.wantsFix && request.method == 'POST' && !request.url.path.endsWith('/auth/login')) {
      request.headers['X-App-Build'] = svc.appBuild;
      final fix = await svc.fixHeader();
      if (fix != null) request.headers['X-Geo-Fix'] = fix;
    }
    final res = await _inner.send(request);
    if (ours && res.statusCode == 403) {
      final bytes = await res.stream.toBytes();
      try {
        final j = jsonDecode(utf8.decode(bytes, allowMalformed: true));
        if (j is Map && j['geofence_locked'] == true) {
          svc.forceLock('${j['message'] ?? ''}', j['code']?.toString());
        }
      } catch (_) {}
      return http.StreamedResponse(
        http.ByteStream.fromBytes(bytes),
        res.statusCode,
        contentLength: bytes.length,
        request: res.request,
        headers: res.headers,
        isRedirect: res.isRedirect,
        persistentConnection: res.persistentConnection,
        reasonPhrase: res.reasonPhrase,
      );
    }
    return res;
  }

  @override
  void close() => _inner.close();
}

// ---------------------------------------------------------------- full-app lock

/// Put this around the whole app (MaterialApp.builder). While locked it covers EVERYTHING,
/// including dialogs and open screens, and nothing underneath can be touched.
class GeofenceGate extends StatelessWidget {
  const GeofenceGate({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<GeoLock?>(
      valueListenable: GeofenceService.instance.lock,
      builder: (context, lock, _) {
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            child,
            if (lock != null) Positioned.fill(child: _GeoLockPage(lock: lock)),
          ],
        );
      },
    );
  }
}

class _GeoLockPage extends StatelessWidget {
  const _GeoLockPage({required this.lock});
  final GeoLock lock;

  @override
  Widget build(BuildContext context) {
    final noGps = lock.code == 'GEOFENCE_MISSING_GPS';
    final mock = lock.code == 'GEOFENCE_MOCK_LOCATION';
    final title = noGps
        ? 'Location is off'
        : mock
            ? 'Fake location detected'
            : 'Outside your work zone';
    final d = lock.distanceM;
    return Material(
      color: const Color(0xFF0F172A),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    width: 84,
                    height: 84,
                    decoration: BoxDecoration(
                      color: const Color(0x29DC2626),
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0xFFEF4444), width: 2),
                    ),
                    child: Icon(
                      noGps ? Icons.gps_off_rounded : Icons.location_off_rounded,
                      size: 42,
                      color: const Color(0xFFF87171),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 22, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    lock.message,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 15, height: 1.45),
                  ),
                  if (d != null && d.isFinite && !noGps && !mock) ...<Widget>[
                    const SizedBox(height: 10),
                    Text(
                      'About ${d.round()} m from the nearest work zone.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                    ),
                  ],
                  const SizedBox(height: 32),
                  ValueListenableBuilder<bool>(
                    valueListenable: GeofenceService.instance.checking,
                    builder: (context, busy, _) => GestureDetector(
                      onTap: busy ? null : () => GeofenceService.instance.recheck(),
                      child: Container(
                        width: double.infinity,
                        height: 52,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: busy ? const Color(0xFF475569) : const Color(0xFF2563EB),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Text(
                          busy ? 'Checking location...' : 'Retry',
                          style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 16, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
CORE_EOF
cat > "$W/main_mobile.dart" <<'MM_EOF'
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'geofence/geofence_core.dart';
import 'screens/login_screen.dart';
import 'services/sync_service.dart';
import 'theme/app_theme.dart';
import 'widgets/responsive.dart';

void main() {
  // Every request to our server now carries the guard's location, so the SERVER can enforce the work zone.
  http.runWithClient(() {
    WidgetsFlutterBinding.ensureInitialized();
    SyncService().initialize();
    runApp(const RakshakApp());
  }, () => GeoHeaderClient(IOClient()));
}

class RakshakApp extends StatelessWidget {
  const RakshakApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Rakshak Patrol',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      // keeps layouts intact with very large system fonts, and covers the whole app with the work-zone lock when needed
      builder: (context, child) => GeofenceGate(child: clampTextScale(context, child)),
      home: const LoginScreen(),
    );
  }
}
MM_EOF
cat > "$W/main_field.dart" <<'MF_EOF'
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'api.dart';
import 'config.dart';
import 'geofence/geofence_core.dart';
import 'screens/onboarding_screen.dart';
import 'screens/routes_screen.dart';
import 'session.dart';
import 'theme/app_theme.dart';
import 'widgets/responsive.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  // Every request to our server now carries the guard's location, so the SERVER can enforce the work zone.
  await http.runWithClient(() async {
    WidgetsFlutterBinding.ensureInitialized();
    await Session.load();

    Api.onUnauthorized = () {
      GeofenceService.instance.stop();
      navigatorKey.currentState?.pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const OnboardingScreen()),
        (route) => false,
      );
    };

    // The server refused an action because the guard is outside the work zone: lock the whole app now.
    Api.onGeofenceLocked = (message, code) {
      GeofenceService.instance.forceLock(message, code);
    };

    if (Session.signedIn) {
      GeofenceService.instance.start(
        apiBase: AppConfig.apiBase,
        tokenProvider: () async => Session.token,
        appBuild: 'field',
      );
    }

    runApp(const RakshakFieldApp());
  }, () => GeoHeaderClient(IOClient()));
}

class RakshakFieldApp extends StatelessWidget {
  const RakshakFieldApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Rakshak Field',
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      theme: AppTheme.light(),
      builder: (context, child) => GeofenceGate(child: clampTextScale(context, child)),
      home: Session.signedIn ? const RoutesScreen() : const OnboardingScreen(),
    );
  }
}
MF_EOF

python3 - "$MODE" "$BK" "$W" <<'PY'
import sys, os, shutil
mode, bk, W = sys.argv[1:4]
rd = lambda p: open(p, encoding='utf-8', newline='').read()
core = rd(f"{W}/core.dart")

# (path, [(name, old, new)])  -- 'old' = None means: replace the WHOLE file / create it
plan = []
plan.append(("rakshak_mobile/lib/geofence/geofence_core.dart", [("create", None, core)]))
plan.append(("rakshak_field/lib/geofence/geofence_core.dart",  [("create", None, core)]))
plan.append(("rakshak_mobile/lib/main.dart", [("replace whole file", None, rd(f"{W}/main_mobile.dart"))]))
plan.append(("rakshak_field/lib/main.dart",  [("replace whole file", None, rd(f"{W}/main_field.dart"))]))

plan.append(("rakshak_mobile/lib/config/api_config.dart", [
 ("API_HOST build setting",
  "static const String host = 'https://rakshak-api.spandangrasim.workers.dev';",
  "static const String host = String.fromEnvironment('API_HOST', defaultValue: 'https://rakshak-api.spandangrasim.workers.dev');"),
]))

plan.append(("rakshak_mobile/lib/screens/dashboard_screen.dart", [
 ("import", "import '../services/token_store.dart';\n", "import '../services/token_store.dart';\nimport '../geofence/geofence_core.dart';\n"),
 ("start service",
  "    final isSuper = prefs.getBool('is_super_admin') ?? false;\n",
  "    final isSuper = prefs.getBool('is_super_admin') ?? false;\n"
  "    // Work-zone service: guards only (admin consoles have no GPS rule). Does nothing if the industry has geofencing off.\n"
  "    if (!isSuper && savedToken.isNotEmpty) {\n"
  "      GeofenceService.instance.start(\n"
  "        apiBase: ApiConfig.apiBase,\n"
  "        tokenProvider: () async => TokenStore.read(),\n"
  "        appBuild: 'mobile',\n"
  "      );\n"
  "    }\n"),
 ("stop on logout",
  "    await TokenStore.clear();\n    await prefs.clear();\n",
  "    await GeofenceService.instance.stop();\n    await TokenStore.clear();\n    await prefs.clear();\n"),
]))

plan.append(("rakshak_mobile/lib/screens/patrol_route_screen.dart", [
 ("import", "import 'locked_camera_screen.dart';\n", "import 'locked_camera_screen.dart';\nimport '../geofence/geofence_core.dart';\n"),
 ("hard stop when too far (before selfie)",
  "      if (!mounted) return false;\n\n      final bool? proceedAnyway = await showDialog<bool>(",
  "      if (!mounted) return false;\n\n"
  "      // Beyond the server's range the scan would be refused AFTER the photos: stop right here instead.\n"
  "      if (distanceMeters > kCheckpointRangeM) {\n"
  "        await showDialog<void>(\n"
  "          context: context,\n"
  "          builder: (ctx) => AlertDialog(\n"
  "            title: const Text('Too far from the checkpoint'),\n"
  "            content: Text(\n"
  "                'You are ${distanceMeters.round()} m away from \"$checkpointName\". Move within ${kCheckpointRangeM.round()} m of the checkpoint and scan again.'),\n"
  "            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],\n"
  "          ),\n"
  "        );\n"
  "        return false;\n"
  "      }\n\n"
  "      final bool? proceedAnyway = await showDialog<bool>("),
]))

plan.append(("rakshak_mobile/lib/screens/qr_scanner_screen.dart", [
 ("import", "import 'locked_camera_screen.dart';\n", "import 'locked_camera_screen.dart';\nimport '../geofence/geofence_core.dart';\n"),
 ("early far-from-checkpoint stop",
  "          _isNavigatingAway = true;\n",
  "          // Too far from the checkpoint? Say so NOW, before any selfie or site photo.\n"
  "          final tooFar = await GeofenceService.instance\n"
  "              .tooFarFromCheckpoint(double.parse(lat), double.parse(lng));\n"
  "          if (tooFar != null) {\n"
  "            if (!mounted) return;\n"
  "            await showDialog<void>(\n"
  "              context: context,\n"
  "              builder: (ctx) => AlertDialog(\n"
  "                title: const Text('Too far from the checkpoint'),\n"
  "                content: Text(tooFar),\n"
  "                actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],\n"
  "              ),\n"
  "            );\n"
  "            await Future.delayed(const Duration(seconds: 2));\n"
  "            if (mounted) setState(() => _isProcessing = false);\n"
  "            return;\n"
  "          }\n"
  "          _isNavigatingAway = true;\n"),
]))

plan.append(("rakshak_field/lib/api.dart", [
 ("import", "import 'session.dart';\n", "import 'session.dart';\nimport 'geofence/geofence_core.dart';\n"),
 ("start service after joining",
  "      fields: ((d['incident_form_fields'] as List?) ?? []).map((e) => e.toString()).toList(),\n    );\n  }\n",
  "      fields: ((d['incident_form_fields'] as List?) ?? []).map((e) => e.toString()).toList(),\n    );\n"
  "    GeofenceService.instance.start(\n"
  "      apiBase: AppConfig.apiBase,\n"
  "      tokenProvider: () async => Session.token,\n"
  "      appBuild: 'field',\n"
  "    );\n  }\n"),
]))

plan.append(("rakshak_field/lib/screens/run_screen.dart", [
 ("import", "import '../widgets/geofence_lock_screen.dart';\n", "import '../widgets/geofence_lock_screen.dart';\nimport '../geofence/geofence_core.dart';\n"),
 ("early far-from-checkpoint stop",
  "    // Step 1: Capture Selfie (front camera)\n",
  "    // Too far from the checkpoint? Say so NOW, before any selfie or site photo is taken.\n"
  "    final qrLat = double.tryParse(qr['lat'] ?? '');\n"
  "    final qrLng = double.tryParse(qr['lng'] ?? '');\n"
  "    if (qrLat != null && qrLng != null) {\n"
  "      final tooFar = await GeofenceService.instance.tooFarFromCheckpoint(qrLat, qrLng, name: cpName);\n"
  "      if (tooFar != null) {\n"
  "        if (!mounted) return;\n"
  "        _snack(tooFar);\n"
  "        return;\n"
  "      }\n"
  "    }\n\n"
  "    // Step 1: Capture Selfie (front camera)\n"),
]))

new_files = {}
for path, edits in plan:
    exists = os.path.exists(path)
    cur = rd(path) if exists else None
    crlf = bool(cur and '\r\n' in cur)
    s = cur.replace('\r\n', '\n') if cur is not None else None
    changed = False
    for name, old, new in edits:
        if old is None:
            if s is not None and s == new.replace('\r\n', '\n'):
                print(f"[skip]  {path}: {name} (already done)"); continue
            if path.endswith('main.dart') and s is not None and 'GeoHeaderClient' in s:
                print(f"[skip]  {path}: {name} (already done)"); continue
            s = new; changed = True; print(f"  will {'replace' if exists else 'create'} {path}")
        else:
            if new in s:
                print(f"[skip]  {path}: {name} (already done)"); continue
            if s.count(old) != 1:
                print(f"[ERROR] {path}: {name}: expected exactly 1 match, found {s.count(old)}. NOTHING was changed."); sys.exit(2)
            s = s.replace(old, new, 1); changed = True; print(f"  will patch {path}: {name}")
    if changed: new_files[path] = (s, crlf, exists)

if mode == "apply":
    for path, (s, crlf, exists) in new_files.items():
        if exists:
            b = os.path.join(bk, path); os.makedirs(os.path.dirname(b), exist_ok=True)
            if not os.path.exists(b): shutil.copy2(path, b)
        else:
            os.makedirs(os.path.dirname(path), exist_ok=True)
        open(path, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
    print(f"done: {len(new_files)} file(s) written; backups in {bk}")
else:
    print("\nDRY RUN ONLY - nothing changed. Re-run with --apply.")
PY
if [ "$MODE" = apply ]; then
  echo
  echo "VERIFY (on your PC, in each app folder):   flutter pub get && flutter analyze"
  echo "  cd rakshak_mobile && flutter pub get && flutter analyze && cd .."
  echo "  cd rakshak_field  && flutter pub get && flutter analyze && cd .."
  echo "TEST BUILD against the dev server (does not touch production):"
  echo "  cd rakshak_mobile && flutter run --dart-define=API_HOST=https://dev-rakshak-api.spandangrasim.workers.dev"
  echo "  cd rakshak_field  && flutter run --dart-define=API_BASE=https://dev-rakshak-api.spandangrasim.workers.dev/api/v1"
  echo "Undo: bash phase3_step1_flutter_geofence.sh --undo"
fi
