import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/token_store.dart';

import '../config/api_config.dart';
import '../widgets/qr_light_button.dart';
import 'locked_camera_screen.dart';
import '../widgets/scan_success.dart';
import '../geofence/geofence_core.dart';
import '../theme/app_theme.dart';

class PatrolRouteScreen extends StatefulWidget {
  const PatrolRouteScreen({super.key});

  @override
  State<PatrolRouteScreen> createState() => _PatrolRouteScreenState();
}

class _PatrolRouteScreenState extends State<PatrolRouteScreen> {
  static const double _maxAllowedDistanceMeters = 50.0;

  bool _isLoading = true;
  String _token = '';
  List<dynamic> _assignedRoutes = [];
  int _selectedRouteIndex = 0;
  String _statusMessage = 'No Route Assigned';
  final Set<String> _verifiedCheckpointIds = {};

  // Live Breadcrumb Tracking State
  Timer? _breadcrumbTimer;
  String? _activeSessionId;
  bool _isLiveTracking = false;
  int _pingCount = 0;
  String _lastPingTime = '';
  double? _lastPingLat;
  double? _lastPingLng;
  List<dynamic> _handovers = []; // PHASE18_HANDOVER_APP
  bool _runEndedShown = false;

  @override
  void initState() {
    super.initState();
    _loadSessionAndRoutes();
  }

  @override
  void dispose() {
    _breadcrumbTimer?.cancel();
    _stopKeepAlive();
    super.dispose();
  }

  String _getCpId(dynamic cp) {
    return (cp['checkpoint_id'] ?? cp['id'] ?? '').toString().trim();
  }

  String _getTodayStorageKey() {
    final now = DateTime.now();
    final dateStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    return 'verified_checkpoints_$dateStr';
  }

  Future<void> _saveVerifiedCheckpointsToPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _getTodayStorageKey(),
      _verifiedCheckpointIds.toList(),
    );
  }

  Future<void> _loadSessionAndRoutes() async {
    setState(() => _isLoading = true);

    final prefs = await SharedPreferences.getInstance();
    _token = await TokenStore.read();

    // Restore today's verified stops from local storage
    final savedIds = prefs.getStringList(_getTodayStorageKey()) ?? [];
    _verifiedCheckpointIds.addAll(savedIds);

    if (_token.isEmpty) {
      if (mounted) {
        setState(() {
          _statusMessage = 'Please log in again';
          _isLoading = false;
        });
      }
      return;
    }

    await Future.wait([
      _fetchAssignedRoutes(),
      _syncTodayVerifiedScansFromServer(),
      _fetchHandovers(),
    ]);

    if (mounted) {
      setState(() => _isLoading = false);
    }
  }

  // Syncs today's completed scans from backend so unlocked stops stay unlocked
  Future<void> _syncTodayVerifiedScansFromServer() async {
    try {
      final res = await http.get(
        Uri.parse(ApiConfig.scansUrl),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_token',
        },
      ).timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final List scans = data['scans'] ?? [];
        final now = DateTime.now();

        for (final s in scans) {
          final scanTimeStr = s['scan_time']?.toString() ?? '';
          final cpId = s['checkpoint_id']?.toString() ?? '';
          if (cpId.isEmpty || scanTimeStr.isEmpty) continue;

          final parsedTime = DateTime.tryParse(scanTimeStr)?.toLocal();
          if (parsedTime != null &&
              parsedTime.year == now.year &&
              parsedTime.month == now.month &&
              parsedTime.day == now.day) {
            _verifiedCheckpointIds.add(cpId);
          }
        }
        await _saveVerifiedCheckpointsToPrefs();
      }
    } catch (e) {
      debugPrint('Failed to sync today scans: $e');
    }
  }

  Future<bool> _didCheckpointJustUpload(String checkpointId) async {
    try {
      final res = await http.get(
        Uri.parse(ApiConfig.scansUrl),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_token',
        },
      ).timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final List scans = data['scans'] ?? [];
        final now = DateTime.now();

        for (final s in scans) {
          final cpId = (s['checkpoint_id'] ?? '').toString().trim();
          if (cpId.toLowerCase() != checkpointId.toLowerCase()) continue;

          final scanTimeStr = s['scan_time']?.toString() ?? '';
          final parsedTime = DateTime.tryParse(scanTimeStr)?.toLocal();
          if (parsedTime != null &&
              now.difference(parsedTime).inMinutes.abs() <= 5) {
            return true;
          }
        }
      }
    } catch (_) {}
    return false;
  }

  Future<void> _fetchAssignedRoutes() async {
    try {
      final res = await http.get(
        Uri.parse(ApiConfig.myAssignedRouteUrl),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_token',
        },
      ).timeout(const Duration(seconds: 10));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        if (data['success'] == true && data['has_route'] == true) {
          final List routes =
              data['routes'] ?? (data['route'] != null ? [data['route']] : []);
          _assignedRoutes = routes;
          if (_selectedRouteIndex >= _assignedRoutes.length) {
            _selectedRouteIndex = 0;
          }
        } else {
          _assignedRoutes = [];
          _statusMessage = data['message'] ?? 'No Route Assigned';
        }
      }
    } catch (e) {
      debugPrint('Error fetching assigned routes: $e');
    }
  }

  Future<void> _startLivePatrolSession(
      String roundId, double startLat, double startLng) async {
    try {
      // Never use the QR code's coordinates as the guard's position: without a real GPS fix, send none.
      double? initLat;
      double? initLng;

      try {
        final pos = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
        );
        initLat = pos.latitude;
        initLng = pos.longitude;
      } catch (_) {}

      final res = await http.post(
        Uri.parse(ApiConfig.sessionStartUrl),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_token',
        },
        body: jsonEncode({
          'round_id': roundId,
          if (initLat != null && initLng != null) ...{'lat': initLat, 'lng': initLng},
        }),
      );

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        if (data['success'] == true && data['session'] != null) {
          _breadcrumbTimer?.cancel();
          _stopKeepAlive();
          setState(() {
            _activeSessionId = data['session']['id']?.toString();
            _isLiveTracking = true;
            _pingCount = 1;
            _lastPingLat = initLat;
            _lastPingLng = initLng;
            _lastPingTime = TimeOfDay.now().format(context);
          });

          _breadcrumbTimer = Timer.periodic(const Duration(seconds: 10), (_) {
            _sendBreadcrumbPing(
                roundId: roundId, isFinalStop: false, forceSend: true);
          });
          _startKeepAlive(); // PHASE18_BG
        }
      }
    } catch (e) {
      debugPrint('Failed to start live session: $e');
    }
  }

  Future<void> _sendBreadcrumbPing({
    required String roundId,
    required bool isFinalStop,
    bool forceSend = false,
  }) async {
    if (_activeSessionId == null) return;

    try {
      final pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
      );

      if (!forceSend && !isFinalStop && pos.accuracy > 35.0) {
        return;
      }

      if (!forceSend &&
          !isFinalStop &&
          _lastPingLat != null &&
          _lastPingLng != null) {
        final movedMeters = Geolocator.distanceBetween(
          _lastPingLat!,
          _lastPingLng!,
          pos.latitude,
          pos.longitude,
        );
        if (movedMeters < 8.0) {
          return;
        }
      }

      final http.Response pingRes = await http.post(
        Uri.parse(ApiConfig.sessionPingUrl),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_token',
        },
        body: jsonEncode({
          'session_id': _activeSessionId,
          'round_id': roundId,
          'lat': pos.latitude,
          'lng': pos.longitude,
          'accuracy': pos.accuracy,
          'is_final_stop': isFinalStop,
        }),
      );

      if (pingRes.statusCode == 409 && !isFinalStop) {
        // PHASE18_HANDOVER_APP: the server says this run was ended (taken over by a colleague, closed...)
        try {
          final b = jsonDecode(pingRes.body);
          if (b is Map && b['run_ended'] == true) {
            await _onRunEnded((b['notice'] ?? 'This route was ended.').toString());
            return;
          }
        } catch (_) {}
      }

      if (!mounted) return;
      if (isFinalStop) {
        _breadcrumbTimer?.cancel();
        _stopKeepAlive();
        setState(() {
          _isLiveTracking = false;
          _activeSessionId = null;
        });
      } else {
        setState(() {
          _pingCount += 1;
          _lastPingLat = pos.latitude;
          _lastPingLng = pos.longitude;
          _lastPingTime = TimeOfDay.now().format(context);
        });
      }
    } catch (e) {
      debugPrint('Breadcrumb ping error: $e');
    }
  }

  Future<bool> _verifyProximityOrWarn({
    required String checkpointName,
    required double expectedLat,
    required double expectedLng,
  }) async {
    if (expectedLat == 0.0 && expectedLng == 0.0) return true;

    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      final pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
      ).timeout(const Duration(seconds: 8));

      final distanceMeters = Geolocator.distanceBetween(
        pos.latitude,
        pos.longitude,
        expectedLat,
        expectedLng,
      );

      if (distanceMeters <= _maxAllowedDistanceMeters) {
        return true;
      }

      if (!mounted) return false;

      // Beyond the server's range the scan would be refused AFTER the photos: stop right here instead.
      if (distanceMeters > kCheckpointRangeM) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Too far from the checkpoint'),
            content: Text(
                'You are ${distanceMeters.round()} m away from "$checkpointName". Move within ${kCheckpointRangeM.round()} m of the checkpoint and scan again.'),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
          ),
        );
        return false;
      }

      final bool? proceedAnyway = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Row(
            children: [
              Icon(Icons.warning_amber_rounded,
                  color: AppColors.warnDark, size: 28),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Far From QR Location!',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.dangerSoft,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.dangerSoft),
                ),
                child: Text(
                  'You are ${distanceMeters.round()} meters away from "$checkpointName" (Allowed range: ${_maxAllowedDistanceMeters.round()}m).',
                  style: TextStyle(
                    color: AppColors.dangerDark,
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '• Expected QR GPS: ${expectedLat.toStringAsFixed(5)}, ${expectedLng.toStringAsFixed(5)}',
                style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
              ),
              const SizedBox(height: 4),
              Text(
                '• Your Current GPS: ${pos.latitude.toStringAsFixed(5)}, ${pos.longitude.toStringAsFixed(5)}',
                style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
              ),
              const SizedBox(height: 12),
              const Text(
                'If you continue, your actual capture location will be logged and flagged on the Admin Report Map.',
                style: TextStyle(fontSize: 12, color: Colors.black87),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel & Move Closer'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.warnDark,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Proceed Anyway (Flagged)'),
            ),
          ],
        ),
      );

      return proceedAnyway == true;
    } catch (e) {
      debugPrint('Proximity check error: $e');
      return true;
    }
  }

  // PHASE18_MANUAL_APP: why is the QR not usable? (reason + optional note)
  Future<Map<String, String>?> _askManualReason(String stopName) async {
    String reason = 'DAMAGED';
    final noteCtl = TextEditingController();
    final result = await showDialog<Map<String, String>>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('QR code problem'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Stop: $stopName\nNext you will take a selfie and a photo of the damaged QR. This needs an internet connection.',
                  style: const TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 12),
                DropdownButton<String>(
                  isExpanded: true,
                  value: reason,
                  items: const [
                    DropdownMenuItem(value: 'DAMAGED', child: Text('QR is damaged')),
                    DropdownMenuItem(value: 'UNREADABLE', child: Text('QR will not scan')),
                    DropdownMenuItem(value: 'MISSING', child: Text('QR is missing')),
                    DropdownMenuItem(value: 'OTHER', child: Text('Other')),
                  ],
                  onChanged: (v) => setLocal(() => reason = v ?? 'DAMAGED'),
                ),
                TextField(
                  controller: noteCtl,
                  maxLength: 200,
                  decoration: const InputDecoration(labelText: 'Note (optional)'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, <String, String>{'reason': reason, 'note': noteCtl.text.trim()}),
              child: const Text('Continue'),
            ),
          ],
        ),
      ),
    );
    return result;
  }

  // PHASE18_HANDOVER_APP
  // PHASE18_BG: keeps tracking alive with the screen off (Android foreground service, only while a route is open)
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

  Future<void> _fetchHandovers() async {
    try {
      final r = await http.get(
        Uri.parse(ApiConfig.handoversUrl),
        headers: {'Authorization': 'Bearer $_token'},
      );
      final b = jsonDecode(r.body);
      if (b is Map && b['handovers'] is List && mounted) {
        setState(() => _handovers = b['handovers'] as List);
      }
    } catch (_) {}
  }

  Future<void> _onRunEnded(String notice) async {
    if (_runEndedShown || !mounted) return;
    _runEndedShown = true;
    _breadcrumbTimer?.cancel();
    _stopKeepAlive();
    setState(() {
      _isLiveTracking = false;
      _activeSessionId = null;
    });
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Route update'),
        content: Text(notice),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
    _runEndedShown = false;
  }

  Future<void> _handoverRoute() async {
    final sid = _activeSessionId;
    if (sid == null) return;
    List<dynamic> guards = [];
    try {
      final r = await http.get(
        Uri.parse(ApiConfig.handoverGuardsUrl),
        headers: {'Authorization': 'Bearer $_token'},
      );
      final b = jsonDecode(r.body);
      if (b is Map && b['guards'] is List) guards = b['guards'] as List;
    } catch (_) {}
    if (!mounted) return;
    if (guards.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No colleague is available to hand over to.')),
      );
      return;
    }
    String? toId = guards.first['guard_id'].toString();
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('Hand over this route'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${_verifiedCheckpointIds.length} stops are done. The colleague you choose will see this route waiting for them and continue the rest.',
                style: const TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 12),
              DropdownButton<String>(
                isExpanded: true,
                value: toId,
                items: [
                  for (final g in guards)
                    DropdownMenuItem<String>(
                      value: g['guard_id'].toString(),
                      child: Text(g['full_name'].toString()),
                    ),
                ],
                onChanged: (v) => setLocal(() => toId = v),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, toId), child: const Text('Hand over')),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    try {
      final r = await http.post(
        Uri.parse(ApiConfig.handoverUrl),
        headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $_token'},
        body: jsonEncode({'session_id': sid, 'to_guard_id': picked}),
      );
      final b = jsonDecode(r.body);
      if (!mounted) return;
      if (b is Map && b['success'] == true) {
        _breadcrumbTimer?.cancel();
        _stopKeepAlive();
        setState(() {
          _isLiveTracking = false;
          _activeSessionId = null;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Route handed over.')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text((b is Map ? b['message'] : null)?.toString() ?? 'Could not hand over.')),
        );
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No connection. Try again when you are online.')),
      );
    }
  }

  Future<void> _handleScanCheckpoint({
    required dynamic checkpoint,
    required int stopIndex,
    required List<dynamic> currentCheckpoints,
    required String roundId,
    required String routeName,
  }) async {
    final String expectedCheckpointId = _getCpId(checkpoint);
    final String checkpointName =
        checkpoint['name']?.toString() ?? 'Stop #${stopIndex + 1}';
    final String storedQrPayload = checkpoint['qr_payload']?.toString() ?? '';

    // STEP 1: Open Physical QR Code Scanner FIRST
    final dynamic qrMatched = await Navigator.push<dynamic>(
      context,
      MaterialPageRoute<dynamic>(
        builder: (context) => _RouteCheckpointQrScanner(
          checkpointName: checkpointName,
          stopNumber: stopIndex + 1,
          expectedCheckpointId: expectedCheckpointId,
          storedQrPayload: storedQrPayload,
          allRouteCheckpoints: currentCheckpoints,
        ),
      ),
    );

    // PHASE18_MANUAL_APP: the guard pressed "QR damaged" on the scanner screen
    final bool manualStop = qrMatched == 'manual';
    if (qrMatched != true && !manualStop) {
      return;
    }

    final parts = storedQrPayload.split('|');
    final double expectedLat = parts.length >= 2
        ? (double.tryParse(parts[1]) ??
            double.tryParse(checkpoint['lat']?.toString() ?? '') ??
            0.0)
        : (double.tryParse(checkpoint['lat']?.toString() ?? '') ?? 0.0);
    final double expectedLng = parts.length >= 3
        ? (double.tryParse(parts[2]) ??
            double.tryParse(checkpoint['lng']?.toString() ?? '') ??
            0.0)
        : (double.tryParse(checkpoint['lng']?.toString() ?? '') ?? 0.0);
    final String signature = parts.length >= 4 ? parts[3].trim() : '';

    if (!mounted) return;

    Map<String, String>? manualInfo;
    if (manualStop) {
      manualInfo = await _askManualReason(checkpointName);
      if (manualInfo == null || !mounted) return;
    }

    // STEP 2: Check GPS Distance & Warn Guard if Far Away (> 50m) Before Selfie
    final bool canProceed = await _verifyProximityOrWarn(
      checkpointName: checkpointName,
      expectedLat: expectedLat,
      expectedLng: expectedLng,
    );

    if (!canProceed || !mounted) {
      return;
    }

    final int previousVerifiedCount = _verifiedCheckpointIds.length;

    // STEP 3: Launch LockedCameraScreen (Step 1/2 Selfie -> Step 2/2 Rear Photo)
    final bool? cameraResult = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => LockedCameraScreen(
          checkpointId: expectedCheckpointId,
          checkpointName: checkpointName,
          expectedLat: expectedLat,
          expectedLng: expectedLng,
          signature: manualStop ? '' : signature,
          manualReason: manualInfo?['reason'],
          manualNote: manualInfo?['note'],
        ),
      ),
    );

    // Auto-sync scans from server immediately upon camera completion
    await _syncTodayVerifiedScansFromServer();

    final bool scanVerified = cameraResult == true ||
        _verifiedCheckpointIds.contains(expectedCheckpointId) ||
        _verifiedCheckpointIds.length > previousVerifiedCount ||
        await _didCheckpointJustUpload(expectedCheckpointId);

    if (scanVerified) {
      setState(() {
        _verifiedCheckpointIds.add(expectedCheckpointId);
      });
      await _saveVerifiedCheckpointsToPrefs();

      final bool isFirstStop = stopIndex == 0;
      final bool isFinalStop = stopIndex == currentCheckpoints.length - 1;

      if (currentCheckpoints.length == 1) {
        await _startLivePatrolSession(roundId, expectedLat, expectedLng);
        await _sendBreadcrumbPing(
          roundId: roundId,
          isFinalStop: true,
          forceSend: true,
        );
      } else if (isFirstStop) {
        await _startLivePatrolSession(roundId, expectedLat, expectedLng);
      } else if (isFinalStop) {
        await _sendBreadcrumbPing(
          roundId: roundId,
          isFinalStop: true,
          forceSend: true,
        );
      } else {
        await _sendBreadcrumbPing(
          roundId: roundId,
          isFinalStop: false,
          forceSend: true,
        );
      }

      if (!mounted) return;

      // Force UI rebuild so Stop #(stopIndex + 2) unlocks automatically
      setState(() {});
      await showScanSuccess(context, name: checkpointName);
      if (!mounted) return;

      final verifiedInRoute = currentCheckpoints
          .where((cp) => _verifiedCheckpointIds.contains(_getCpId(cp)))
          .length;

      if (currentCheckpoints.isNotEmpty &&
          verifiedInRoute >= currentCheckpoints.length) {
        _showRoundCompleteDialog(routeName, currentCheckpoints.length);
      } else if (stopIndex + 1 < currentCheckpoints.length) {
        final nextCp = currentCheckpoints[stopIndex + 1];
        final nextName = nextCp['name']?.toString() ?? 'Stop #${stopIndex + 2}';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 4),
            backgroundColor: AppColors.okDark,
            content: Text(
              'Stop #${stopIndex + 1} Done! Next unlocked: Stop #${stopIndex + 2} ($nextName)',
            ),
            action: SnackBarAction(
              label: 'SCAN NEXT',
              textColor: Colors.yellowAccent,
              onPressed: () {
                _handleScanCheckpoint(
                  checkpoint: nextCp,
                  stopIndex: stopIndex + 1,
                  currentCheckpoints: currentCheckpoints,
                  roundId: roundId,
                  routeName: routeName,
                );
              },
            ),
          ),
        );
      }
    }
  }

  void _showRoundCompleteDialog(String routeName, int stopCount) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.check_circle, color: AppColors.ok, size: 28),
            SizedBox(width: 8),
            Text('Patrol Complete',
                style: TextStyle(fontWeight: FontWeight.bold)),
          ],
        ),
        content: Text(
          'All $stopCount QR stops for "$routeName" have been scanned and verified.',
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.brandDark,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentRoute = _assignedRoutes.isNotEmpty
        ? _assignedRoutes[_selectedRouteIndex]
        : null;
    final String currentRoundId =
        currentRoute != null ? (currentRoute['id']?.toString() ?? '') : '';
    final String currentRouteName = currentRoute != null
        ? (currentRoute['name'] ?? 'Patrol Route')
        : _statusMessage;
    final List<dynamic> checkpoints =
        currentRoute != null ? (currentRoute['checkpoints'] ?? []) : [];

    final totalStops = checkpoints.length;
    final verifiedCount = checkpoints
        .where((cp) => _verifiedCheckpointIds.contains(_getCpId(cp)))
        .length;
    final isRoundFinished = totalStops > 0 && verifiedCount == totalStops;

    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        title: const Text('Patrol Routes',
            style: TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: AppColors.brandDark,
        foregroundColor: Colors.white,
        elevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh Routes',
            onPressed: _loadSessionAndRoutes,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(
              child: CircularProgressIndicator(color: AppColors.brandDark))
          : Column(
              children: [
                if (_isLiveTracking)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    color: AppColors.okDark,
                    child: Row(
                      children: [
                        const Icon(Icons.my_location,
                            color: Colors.greenAccent, size: 18),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'LIVE TRACKING ACTIVE — Sending GPS path ($_pingCount pts • $_lastPingTime)',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                if (_assignedRoutes.length > 1)
                  Container(
                    width: double.infinity,
                    color: AppColors.ink,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 12),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children:
                            List.generate(_assignedRoutes.length, (idx) {
                          final r = _assignedRoutes[idx];
                          final bool isSelected = idx == _selectedRouteIndex;
                          final List cps = r['checkpoints'] ?? [];
                          final String rName =
                              r['name']?.toString() ?? 'Route ${idx + 1}';

                          return Padding(
                            padding: const EdgeInsets.only(right: 10.0),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: () =>
                                  setState(() => _selectedRouteIndex = idx),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 180),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 9),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? AppColors.brand
                                      : AppColors.ink,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: isSelected
                                        ? Colors.white
                                        : AppColors.inkSoft,
                                    width: isSelected ? 1.5 : 1,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      isSelected
                                          ? Icons.route
                                          : Icons.location_on_outlined,
                                      size: 15,
                                      color: isSelected
                                          ? Colors.white
                                          : AppColors.inkMute,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      '$rName (${cps.length})',
                                      style: TextStyle(
                                        color: isSelected
                                            ? Colors.white
                                            : AppColors.line,
                                        fontWeight: isSelected
                                            ? FontWeight.bold
                                            : FontWeight.w500,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        }),
                      ),
                    ),
                  ),

                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(20),
                  decoration: const BoxDecoration(
                    color: AppColors.brandDark,
                    borderRadius:
                        BorderRadius.vertical(bottom: Radius.circular(24)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              currentRouteName,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          if (_activeSessionId != null)
                            TextButton.icon(
                              onPressed: _handoverRoute,
                              icon: const Icon(Icons.swap_horiz,
                                  size: 14, color: Colors.white70),
                              label: const Text(
                                'Hand over',
                                style: TextStyle(
                                    color: Colors.white70, fontSize: 12),
                              ),
                            ),
                          if (verifiedCount > 0)
                            TextButton.icon(
                              onPressed: () async {
                                _breadcrumbTimer?.cancel();
                                _stopKeepAlive();
                                setState(() {
                                  _isLiveTracking = false;
                                  _activeSessionId = null;
                                  for (final cp in checkpoints) {
                                    _verifiedCheckpointIds.remove(_getCpId(cp));
                                  }
                                });
                                await _saveVerifiedCheckpointsToPrefs();
                              },
                              icon: const Icon(Icons.replay,
                                  size: 14, color: Colors.white70),
                              label: const Text(
                                'Reset Run',
                                style: TextStyle(
                                    color: Colors.white70, fontSize: 12),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        totalStops == 0
                            ? 'No checkpoints assigned'
                            : 'Progress: $verifiedCount of $totalStops QR Stops Captured',
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 13),
                      ),
                      const SizedBox(height: 12),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: LinearProgressIndicator(
                          value:
                              totalStops == 0 ? 0 : (verifiedCount / totalStops),
                          minHeight: 8,
                          backgroundColor: Colors.white24,
                          valueColor: const AlwaysStoppedAnimation<Color>(
                              Colors.greenAccent),
                        ),
                      ),
                    ],
                  ),
                ),

                for (final h in _handovers)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFFF59E0B)),
                    ),
                    child: Text(
                      '${h['from']} handed "${h['route']}" over to you (${h['scanned']} of ${h['total']} stops done). Start the route to continue.',
                      style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF92400E),
                          fontSize: 13),
                    ),
                  ),

                Expanded(
                  child: checkpoints.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24.0),
                            child: Text(
                              _statusMessage,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  fontSize: 14, color: AppColors.inkSoft),
                            ),
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.all(16),
                          itemCount: checkpoints.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 12),
                          itemBuilder: (context, index) {
                            final cp = checkpoints[index];
                            final cpId = _getCpId(cp);
                            final bool isDone =
                                _verifiedCheckpointIds.contains(cpId);

                            final bool isUnlocked = index == 0 ||
                                _verifiedCheckpointIds
                                    .contains(_getCpId(checkpoints[index - 1]));

                            String roleBadge = 'STOP #${index + 1}';
                            if (index == 0) {
                              roleBadge = 'START POINT QR';
                            } else if (index == checkpoints.length - 1 &&
                                checkpoints.length > 1) {
                              roleBadge = 'FINAL FINISH QR';
                            }

                            return Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: isUnlocked || isDone
                                    ? Colors.white
                                    : AppColors.surfaceAlt,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: isDone
                                      ? AppColors.ok
                                      : isUnlocked
                                          ? AppColors.brandSoft
                                          : AppColors.lineStrong,
                                  width: isDone || isUnlocked ? 1.5 : 1,
                                ),
                              ),
                              child: Row(
                                children: [
                                  CircleAvatar(
                                    radius: 18,
                                    backgroundColor: isDone
                                        ? AppColors.okSoft
                                        : isUnlocked
                                            ? AppColors.brandDark
                                                .withOpacity(0.1)
                                            : AppColors.line,
                                    child: isDone
                                        ? const Icon(Icons.check,
                                            color: AppColors.ok, size: 20)
                                        : isUnlocked
                                            ? Text(
                                                '${index + 1}',
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.bold,
                                                  color: AppColors.brandDark,
                                                  fontSize: 13,
                                                ),
                                              )
                                            : const Icon(Icons.lock_outline,
                                                color: AppColors.inkMute, size: 16),
                                  ),
                                  const SizedBox(width: 14),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: isDone
                                                ? AppColors.okSoft
                                                : index == 0
                                                    ? AppColors.brandSoft
                                                    : index ==
                                                            checkpoints.length -
                                                                1
                                                        ? AppColors.brandSoft
                                                        : AppColors.surfaceAlt,
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            isDone
                                                ? 'QR CAPTURED ✓'
                                                : roleBadge,
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.bold,
                                              color: isDone
                                                  ? AppColors.okDark
                                                  : index == 0
                                                      ? AppColors.brandDark
                                                      : index ==
                                                              checkpoints
                                                                      .length -
                                                                  1
                                                          ? Colors
                                                              .purple.shade800
                                                          : Colors
                                                              .grey.shade700,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          cp['name'] ?? 'Stop #${index + 1}',
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 14,
                                            color: isDone
                                                ? AppColors.okDark
                                                : isUnlocked
                                                    ? AppColors.ink
                                                    : AppColors.inkMute,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          isDone
                                              ? 'QR Scanned + Dual Photos Verified'
                                              : isUnlocked
                                                  ? 'Step 1: Scan QR -> Step 2: GPS Check & Selfie'
                                                  : 'Locked — Complete Stop #$index first',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: isDone
                                                ? AppColors.ok
                                                : isUnlocked
                                                    ? AppColors.inkSoft
                                                    : AppColors.inkMute,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (!isDone)
                                    ElevatedButton.icon(
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: isUnlocked
                                            ? AppColors.brandDark
                                            : AppColors.lineStrong,
                                        foregroundColor: Colors.white,
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 12, vertical: 8),
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(8),
                                        ),
                                      ),
                                      onPressed: isUnlocked
                                          ? () => _handleScanCheckpoint(
                                                checkpoint: cp,
                                                stopIndex: index,
                                                currentCheckpoints: checkpoints,
                                                roundId: currentRoundId,
                                                routeName: currentRouteName,
                                              )
                                          : null,
                                      icon: Icon(
                                        isUnlocked
                                            ? Icons.qr_code_scanner
                                            : Icons.lock,
                                        size: 14,
                                      ),
                                      label: const Text(
                                        'Scan QR',
                                        style: TextStyle(fontSize: 12),
                                      ),
                                    ),
                                ],
                              ),
                            );
                          },
                        ),
                ),

                if (isRoundFinished)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      border:
                          Border(top: BorderSide(color: AppColors.line)),
                    ),
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.ok,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () =>
                          _showRoundCompleteDialog(currentRouteName, totalStops),
                      icon: const Icon(Icons.verified, color: Colors.white),
                      label: const Text(
                        'Patrol Round Complete (All Stops Verified)',
                        style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 14),
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

class _RouteCheckpointQrScanner extends StatefulWidget {
  final String checkpointName;
  final int stopNumber;
  final String expectedCheckpointId;
  final String storedQrPayload;
  final List<dynamic> allRouteCheckpoints;

  const _RouteCheckpointQrScanner({
    required this.checkpointName,
    required this.stopNumber,
    required this.expectedCheckpointId,
    required this.storedQrPayload,
    required this.allRouteCheckpoints,
  });

  @override
  State<_RouteCheckpointQrScanner> createState() =>
      _RouteCheckpointQrScannerState();
}

class _RouteCheckpointQrScannerState extends State<_RouteCheckpointQrScanner> {
  final MobileScannerController _controller = MobileScannerController();
  bool _hasPopped = false;
  String? _errorText;
  bool _showManual = false; // PHASE18_MANUAL_APP

  @override
  void initState() {
    super.initState();
    // A damaged QR never gives a "failed scan", so the button also appears after 15 seconds.
    Future.delayed(const Duration(seconds: 15), () {
      if (mounted && !_hasPopped) setState(() => _showManual = true);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_hasPopped) return;

    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue?.trim();
      if (raw == null || raw.isEmpty) continue;

      final rawLower = raw.toLowerCase();
      final expectedIdLower = widget.expectedCheckpointId.trim().toLowerCase();
      final expectedNameLower = widget.checkpointName.trim().toLowerCase();

      final bool matchesExpected =
          (expectedIdLower.isNotEmpty && rawLower.contains(expectedIdLower)) ||
              (widget.storedQrPayload.isNotEmpty &&
                  rawLower == widget.storedQrPayload.trim().toLowerCase()) ||
              rawLower == expectedNameLower;

      if (matchesExpected) {
        _hasPopped = true;
        Navigator.pop(context, true);
        return;
      }

      String? otherMatchedStop;
      for (int i = 0; i < widget.allRouteCheckpoints.length; i++) {
        final cp = widget.allRouteCheckpoints[i];
        final otherId = ((cp['checkpoint_id'] ?? cp['id'])?.toString() ?? '')
            .trim()
            .toLowerCase();
        if (otherId.isNotEmpty && rawLower.contains(otherId)) {
          otherMatchedStop = 'Stop #${i + 1} (${cp['name']})';
          break;
        }
      }

      if (otherMatchedStop != null) {
        setState(() {
          _showManual = true;
          _errorText =
              'Wrong Checkpoint! You scanned $otherMatchedStop.\nPlease scan Stop #${widget.stopNumber} (${widget.checkpointName}).';
        });
        continue;
      }

      try {
        if (raw.startsWith('{') && raw.endsWith('}')) {
          final Map<String, dynamic> decoded = jsonDecode(raw);
          final String jsonId =
              (decoded['checkpoint_id'] ?? decoded['id'] ?? '')
                  .toString()
                  .toLowerCase();
          final String jsonName =
              (decoded['name'] ?? '').toString().toLowerCase();
          if ((expectedIdLower.isNotEmpty && jsonId == expectedIdLower) ||
              (expectedNameLower.isNotEmpty && jsonName == expectedNameLower)) {
            _hasPopped = true;
            Navigator.pop(context, true);
            return;
          }
        }
      } catch (_) {}

      setState(() {
        _showManual = true;
        _errorText =
            'QR mismatch! Please scan the QR code for Stop #${widget.stopNumber} (${widget.checkpointName}).';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          'Scan Stop #${widget.stopNumber}: ${widget.checkpointName}',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
        ),
      ),
      body: Stack(
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
          ),
          Center(
            child: Container(
              width: 260,
              height: 260,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.greenAccent, width: 3),
                borderRadius: BorderRadius.circular(20),
              ),
            ),
          ),
          Positioned(
            top: 12,
            right: 12,
            child: QrLightButton(controller: _controller),
          ),
          Positioned(
            bottom: 36,
            left: 20,
            right: 20,
            child: Column(
              children: [
                if (_errorText != null)
                  Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppColors.dangerDark,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      _errorText!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                      ),
                    ),
                  ),
                if (_showManual)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: ElevatedButton.icon(
                      onPressed: () {
                        if (_hasPopped) return;
                        _hasPopped = true;
                        Navigator.pop(context, 'manual');
                      },
                      icon: const Icon(Icons.report_problem_outlined),
                      label: const Text('QR damaged or missing? Scan manually'),
                    ),
                  ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: Colors.black87,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    'Point camera at the QR Code for "${widget.checkpointName}".\nAfter scanning, GPS distance will be checked before Selfie.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}