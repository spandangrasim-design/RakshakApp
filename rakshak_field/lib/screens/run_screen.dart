import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import '../geofence/geofence_core.dart';
import 'package:uuid/uuid.dart';

import '../api.dart';
import '../media/photo_stamp.dart';
import '../offline/scan_queue.dart';
import '../widgets/queue_banner.dart';
import '../widgets/scan_success.dart';
import '../session.dart';
import '../util.dart';
import 'camera_capture_screen.dart';
import 'completed_screen.dart';
import 'incident_screen.dart';
import 'scanner_screen.dart';
import '../theme/app_theme.dart';

/// One patrol run: scan every checkpoint's real QR code, with pause / end controls.
/// Progress is shared: checkpoints scanned by another guard in this round are already ticked.
class RunScreen extends StatefulWidget {
  final Map<String, dynamic> route;

  const RunScreen({super.key, required this.route});

  @override
  State<RunScreen> createState() => _RunScreenState();
}

class _EndChoice {
  final String reason;
  final String note;
  _EndChoice(this.reason, this.note);
}

class _RunScreenState extends State<RunScreen> {
  static const _endReasons = <String, String>{
    'SHIFT_ENDING': 'My shift is ending',
    'OTHER_WORK': 'I was called for other work',
    'EMERGENCY': 'Emergency',
    'ROUTE_BLOCKED': 'The route is blocked',
    'OTHER': 'Another reason',
  };

  String? _sessionId;
  bool _starting = true;
  bool _busy = false;
  bool _paused = false;
  String? _error;
  Timer? _clock;
  Timer? _gpsTimer;
  StreamSubscription<Position>? _gpsSub;
  DateTime? _lastPingSentAt;
  bool _gpsPingInFlight = false;

  late final List<Map<String, dynamic>> _cps;
  final Set<String> _scanned = {};

  @override
  void initState() {
    super.initState();
    _cps = ((widget.route['checkpoints'] as List?) ?? [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList()
      ..sort((a, b) {
        final sa = int.tryParse((a['sequence_order'] ?? '').toString()) ?? 9999;
        final sb = int.tryParse((b['sequence_order'] ?? '').toString()) ?? 9999;
        return sa.compareTo(sb);
      });
    for (final c in _cps) {
      if (c['scanned'] == true) _scanned.add(c['id'].toString());
    }
    _scanned.addAll(ScanQueue.instance.pendingCheckpointIds()); // saved on this phone, not uploaded yet
    // Re-check the shift banner once a minute.
    _clock = Timer.periodic(const Duration(seconds: 60), (_) {
      if (mounted) setState(() {});
    });
    _start();
  }

  @override
  void dispose() {
    _clock?.cancel();
    _gpsTimer?.cancel();
    _gpsSub?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      Position? initialPosition;
      try { initialPosition = await _position(); } catch (_) {}
      final d = await Api.startRun(widget.route['id'].toString());
      if (!mounted) return;
      setState(() {
        _sessionId = d['session_id'].toString();
        _paused = d['status'] == 'PAUSED';
        _starting = false;
      });
      if (!_paused) {
        if (initialPosition != null) {
          await _sendLiveLocation(initialPosition);
        }
        _startGpsTracking();
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _starting = false;
      });
    }
  }

  // PHASE18_BG: on Android the stream runs as a foreground service (small notification), so tracking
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
    _gpsTimer?.cancel();
    _gpsSub?.cancel();
    if (_sessionId == null || _paused) return;

    _gpsSub = Geolocator.getPositionStream(
      locationSettings: _trackingSettings(),
    ).listen(
      (pos) async {
        if (!mounted || _paused || _gpsPingInFlight) return;
        final last = _lastPingSentAt;
        if (last != null && DateTime.now().difference(last).inMilliseconds < 3500) return;
        try {
          await _sendLiveLocation(pos);
        } catch (e) {
          debugPrint('Live patrol stream ping failed: $e');
        }
      },
      onError: (e) => debugPrint('GPS stream error: $e'),
    );

    _gpsTimer = Timer.periodic(const Duration(seconds: 8), (_) async {
      if (!mounted || _paused || _gpsPingInFlight) return;
      final last = _lastPingSentAt;
      if (last != null && DateTime.now().difference(last).inSeconds < 7) return;
      try {
        await _sendLiveLocation(await _position());
      } catch (e) {
        debugPrint('Live patrol GPS heartbeat failed: $e');
      }
    });
  }

  // PHASE18_HANDOVER_APP
  bool _runEndedShown = false;

  Future<void> _onRunEnded(String notice) async {
    if (_runEndedShown || !mounted) return;
    _runEndedShown = true;
    _gpsTimer?.cancel();
    _gpsSub?.cancel();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Route update'),
        content: Text(notice),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  Future<void> _handover() async {
    if (_busy || _sessionId == null) return;
    List<Map<String, dynamic>> guards;
    try {
      guards = await Api.handoverGuards();
    } on ApiException catch (e) {
      _snack(e.message);
      return;
    }
    if (guards.isEmpty) {
      _snack('No colleague is available to hand over to.');
      return;
    }
    if (!mounted) return;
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
                '${_scanned.length} of ${_cps.length} stops are done. The colleague you choose will see this route waiting for them and continue the rest.',
                style: const TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 12),
              DropdownButton<String>(
                isExpanded: true,
                value: toId,
                items: [
                  for (final g in guards)
                    DropdownMenuItem<String>(value: g['guard_id'].toString(), child: Text(g['full_name'].toString())),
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

    await ScanQueue.instance.flush();
    if (ScanQueue.instance.pendingCount > 0) {
      _snack('${ScanQueue.instance.pendingCount} scan(s) are still waiting to upload. Connect to the internet and try again.');
      return;
    }
    setState(() => _busy = true);
    try {
      await Api.handoverRun(_sessionId!, picked);
      _gpsTimer?.cancel();
      _gpsSub?.cancel();
      if (!mounted) return;
      setState(() => _busy = false);
      _snack('Route handed over.');
      Navigator.of(context).pop();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(e.message);
    }
  }

  Future<void> _sendLiveLocation(Position position) async {
    final id = _sessionId;
    if (id == null || _gpsPingInFlight || position.isMocked) return;
    _gpsPingInFlight = true;
    try {
      await Api.pingRun(id, widget.route['id'].toString(), position.latitude, position.longitude, accuracy: position.accuracy);
      _lastPingSentAt = DateTime.now();
    } on ApiException catch (e) {
      // PHASE18_HANDOVER_APP: the server says this run was ended (taken over by a colleague, closed...)
      if (e.status == 409 && e.body['run_ended'] == true) {
        _onRunEnded((e.body['notice'] ?? 'This route was ended.').toString());
        return;
      }
      rethrow;
    } finally {
      _gpsPingInFlight = false;
    }
  }


  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // ---------- shift banner ----------
  /// Text for the banner when the industry's shift is about to end (or already ended); null otherwise.
  String? _shiftNotice() {
    final end = DateTime.tryParse((Api.shift?['end_at'] ?? '').toString())?.toLocal();
    if (end == null) return null;
    final left = end.difference(DateTime.now()).inMinutes;
    if (left > 20) return null;
    if (left <= 0) {
      return 'Your shift ended at ${fmtTime(end.toUtc().toIso8601String())}. Finish the route, or pause / end it if you have to leave.';
    }
    return 'Your shift ends in $left min (${fmtTime(end.toUtc().toIso8601String())}). Finish the route, or pause / end it if you have to leave.';
  }

  // ---------- QR + GPS ----------
  /// rakshak://cp?id=..&lat=..&lng=..&s=<signature>
  Map<String, String>? _parseQr(String raw) {
    try {
      final u = Uri.parse(raw);
      if (u.scheme != 'rakshak') return null;
      final id = u.queryParameters['id'];
      final lat = u.queryParameters['lat'];
      final lng = u.queryParameters['lng'];
      final sig = u.queryParameters['s'];
      if ([id, lat, lng, sig].any((v) => v == null || v.isEmpty)) return null;
      return {'id': id!, 'lat': lat!, 'lng': lng!, 's': sig!};
    } catch (_) {
      return null;
    }
  }

  /// Prints who / where / when on the photo and shrinks it before upload. Never blocks a scan.
  Future<Uint8List> _stampShot(Uint8List raw, String label, String checkpoint) async {
    Position? p;
    try {
      p = await _position();
    } catch (_) {}
    return stampPhoto(raw, [
      'RAKSHAK  |  $label',
      '${Session.name}  |  ${Session.industry}',
      'Checkpoint: $checkpoint',
      p != null
          ? 'GPS ${p.latitude.toStringAsFixed(6)}, ${p.longitude.toStringAsFixed(6)}  (accuracy ${p.accuracy.round()} m)'
          : 'GPS unavailable',
      stampTime(DateTime.now()),
    ]);
  }

  Future<Position> _position() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        throw ApiException('Please turn on location (GPS).');
      }
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
        throw ApiException('Location permission is needed to confirm you are at the checkpoint.');
      }
      final pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 20),
      );
      if (pos.isMocked) {
        throw ApiException('Fake GPS detected. Turn off any mock-location app.');
      }
      return pos;
    } on ApiException {
      rethrow;
    } catch (_) {
      throw ApiException('Could not get your location. Move to open sky and try again.');
    }
  }

  // PHASE18_MANUAL_APP: scan a stop by hand because its QR is damaged or missing (needs internet, never queued).
  Future<void> _scanManual() async {
    final open = _cps.where((c) => !_scanned.contains(c['id'].toString())).toList();
    if (open.isEmpty) {
      _snack('All checkpoints of this route are already scanned.');
      return;
    }
    String stopId = open.first['id'].toString();
    String reason = 'DAMAGED';
    final noteCtl = TextEditingController();
    final info = await showDialog<Map<String, String>>(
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
                const Text(
                  'Choose the stop whose QR is not working. Next you will take a selfie and a photo of the damaged QR. This needs an internet connection.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 12),
                DropdownButton<String>(
                  isExpanded: true,
                  value: stopId,
                  items: [
                    for (final c in open)
                      DropdownMenuItem<String>(value: c['id'].toString(), child: Text(c['name'].toString())),
                  ],
                  onChanged: (v) => setLocal(() => stopId = v ?? stopId),
                ),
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
              onPressed: () => Navigator.pop(ctx, <String, String>{'cp': stopId, 'reason': reason, 'note': noteCtl.text.trim()}),
              child: const Text('Continue'),
            ),
          ],
        ),
      ),
    );
    if (info == null || !mounted) return;

    final cp = open.firstWhere((c) => c['id'].toString() == info['cp']);
    final cpId = cp['id'].toString();
    final cpName = cp['name'].toString();

    final selfieBytes = await captureImage(context, title: 'Step 1 of 2: Take a Selfie', startFront: true);
    if (selfieBytes == null || !mounted) {
      _snack('Selfie is required to verify "$cpName".');
      return;
    }
    final selfieStamped = await _stampShot(selfieBytes, 'Guard selfie', cpName);

    final siteBytes = await captureImage(context, title: 'Step 2 of 2: Photo of the damaged QR', startFront: false);
    if (siteBytes == null || !mounted) {
      _snack('A photo of the damaged QR is required for "$cpName".');
      return;
    }
    final siteStamped = await _stampShot(siteBytes, 'Damaged QR photo', cpName);

    setState(() => _busy = true);
    try {
      final pos = await _position();
      await Api.submitScan(
        checkpointId: cpId,
        qrLat: '',
        qrLng: '',
        signature: '',
        guardLat: pos.latitude,
        guardLng: pos.longitude,
        clientScanId: const Uuid().v4(),
        selfieBase64: base64Encode(selfieStamped),
        locationPhotoBase64: base64Encode(siteStamped),
        manualReason: info['reason'],
        manualNote: info['note'],
      );
      if (!mounted) return;
      setState(() {
        _scanned.add(cpId);
        cp['scanned_by'] = Session.name;
        cp['scanned_at'] = DateTime.now().toUtc().toIso8601String();
        _busy = false;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      if (e.isGeofenceLock) return;
      _snack(e.status == null ? 'No connection: a manual stop needs internet. Try again when you are online.' : e.message);
      return;
    }

    await showScanSuccess(context, name: cpName, photo: siteStamped, savedOffline: false);
    if (!mounted) return;
    if (_scanned.length >= _cps.length) await _finish();
  }

  Future<void> _scan() async {
    if (_busy || _sessionId == null || _paused) return;

    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const ScannerScreen()),
    );
    if (raw == null || !mounted) return;

    // PHASE18_MANUAL_APP: the guard pressed "QR damaged" on the scanner
    if (raw == '__manual__') {
      await _scanManual();
      return;
    }

    final qr = _parseQr(raw);
    if (qr == null) {
      _snack('That is not a Rakshak checkpoint QR code.');
      return;
    }
    final match = _cps.where((c) => c['id'].toString() == qr['id']).toList();
    if (match.isEmpty) {
      _snack('This QR code does not belong to this route.');
      return;
    }
    final cpId = qr['id']!;
    final cpName = match.first['name'].toString();
    if (_scanned.contains(cpId)) {
      _snack('"$cpName" is already scanned in this round.');
      return;
    }

    // Too far from the checkpoint? Say so NOW, before any selfie or site photo is taken.
    final qrLat = double.tryParse(qr['lat'] ?? '');
    final qrLng = double.tryParse(qr['lng'] ?? '');
    if (qrLat != null && qrLng != null) {
      final tooFar = await GeofenceService.instance.tooFarFromCheckpoint(qrLat, qrLng, name: cpName);
      if (tooFar != null) {
        if (!mounted) return;
        _snack(tooFar);
        return;
      }
    }

    // Step 1: Capture Selfie (front camera)
    final selfieBytes = await captureImage(
      context,
      title: 'Step 1 of 2: Take a Selfie',
      startFront: true,
    );
    if (selfieBytes == null || !mounted) {
      _snack('Selfie is required to verify "$cpName".');
      return;
    }
    final selfieStamped = await _stampShot(selfieBytes, 'Guard selfie', cpName);

    // Step 2: Capture Field / Site Photo (rear camera)
    final siteBytes = await captureImage(
      context,
      title: 'Step 2 of 2: Take Site Photo',
      startFront: false,
    );
    if (siteBytes == null || !mounted) {
      _snack('Site photo is required to verify "$cpName".');
      return;
    }
    final siteStamped = await _stampShot(siteBytes, 'Site photo', cpName);

    // Step 3: Complete QR verification only after both photos are captured
    var savedOffline = false;
    setState(() => _busy = true);
    try {
      final pos = await _position();
      savedOffline = await ScanQueue.instance.submitOrQueue(
        checkpointId: cpId,
        qrLat: qr['lat']!,
        qrLng: qr['lng']!,
        signature: qr['s']!,
        guardLat: pos.latitude,
        guardLng: pos.longitude,
        clientScanId: const Uuid().v4(),
        selfieBase64: base64Encode(selfieStamped),
        locationPhotoBase64: base64Encode(siteStamped),
        checkpointName: cpName,
      );
      if (!mounted) return;
      setState(() {
        _scanned.add(cpId);
        match.first['scanned_by'] = Session.name;
        match.first['scanned_at'] = DateTime.now().toUtc().toIso8601String();
        _busy = false;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.isGeofenceLock) {
        // Outside the work zone: the whole-app lock (GeofenceGate) is already on screen, nothing more to do here.
        setState(() => _busy = false);
        return;
      }
      setState(() => _busy = false);
      _snack(e.message);
      return;
    }

    await showScanSuccess(context, name: cpName, photo: siteStamped, savedOffline: savedOffline);

    if (!mounted) return;
    if (_scanned.length >= _cps.length) {
      if (savedOffline) {
        _snack('All checkpoints are saved on this phone. Tap Finish when you are online to complete the route.');
      } else {
        await _finish();
      }
    }
  }

  Future<void> _finish() async {
    // Scans saved offline must reach the server first, or the route cannot be completed.
    await ScanQueue.instance.flush();
    if (ScanQueue.instance.pendingCount > 0) {
      _snack('${ScanQueue.instance.pendingCount} scan(s) still waiting to upload. Connect to the internet and tap Finish again.');
      return;
    }
    setState(() => _busy = true);
    try {
      try {
        final finalPos = await _position();
        await _sendLiveLocation(finalPos);
      } catch (_) {}
      final doneAt = await Api.completeRun(_sessionId!);
      _gpsTimer?.cancel();
      if (!mounted) return;
      setState(() => _busy = false);
      await Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => CompletedScreen(routeName: widget.route['name'].toString(), doneAt: doneAt),
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(e.message);
    }
  }

  // ---------- pause / resume / end ----------
  Future<void> _pause() async {
    if (_busy || _sessionId == null) return;
    setState(() => _busy = true);
    try {
      await Api.pauseRun(_sessionId!);
      if (!mounted) return;
      _gpsTimer?.cancel();
      setState(() {
        _paused = true;
        _busy = false;
      });
      _snack('Route paused. Resume when you are back.');
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(e.message);
    }
  }

  Future<void> _resume() async {
    if (_busy || _sessionId == null) return;
    setState(() => _busy = true);
    try {
      await Api.resumeRun(_sessionId!);
      if (!mounted) return;
      setState(() {
        _paused = false;
        _busy = false;
      });
      _startGpsTracking();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(e.message);
    }
  }

  Future<_EndChoice?> _askEnd() {
    var reason = _shiftNotice() != null ? 'SHIFT_ENDING' : 'OTHER_WORK';
    final note = TextEditingController();
    return showDialog<_EndChoice>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('End this route?'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${_scanned.length} of ${_cps.length} checkpoints are done. The next guard can continue with the rest.',
                  style: const TextStyle(fontSize: 13, color: Colors.black54),
                ),
                const SizedBox(height: 8),
                for (final e in _endReasons.entries)
                  RadioListTile<String>(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: e.key,
                    groupValue: reason,
                    title: Text(e.value),
                    onChanged: (v) => setLocal(() => reason = v ?? reason),
                  ),
                TextField(
                  controller: note,
                  maxLength: 200,
                  decoration: const InputDecoration(labelText: 'Note (optional)', border: OutlineInputBorder()),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Keep going')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
              onPressed: () => Navigator.pop(ctx, _EndChoice(reason, note.text.trim())),
              child: const Text('End route'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _end() async {
    if (_busy || _sessionId == null) return;
    final choice = await _askEnd();
    if (choice == null || !mounted) return;

    setState(() => _busy = true);
    try {
      final d = await Api.endRun(_sessionId!, reason: choice.reason, note: choice.note);
      _gpsTimer?.cancel();
      if (!mounted) return;
      setState(() => _busy = false);
      if (d['completed'] == true) {
        await Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => CompletedScreen(routeName: widget.route['name'].toString(), doneAt: d['done_at']?.toString()),
          ),
        );
        return;
      }
      _snack('Route ended at ${_scanned.length} of ${_cps.length}. The next guard can continue.');
      Navigator.of(context).pop();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(e.message);
    }
  }

  // ---------- UI ----------
  @override
  Widget build(BuildContext context) {
    final total = _cps.length;
    final done = _scanned.length;
    final allScanned = total > 0 && done >= total;
    final notice = _shiftNotice();

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.route['name'].toString()),
        actions: [
          if (Session.can('report_incident') && Session.formFields.where((f) => f != 'group').isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: AppColors.danger,
                  backgroundColor: AppColors.dangerSoft,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                ),
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => IncidentScreen(checkpointName: widget.route['name']?.toString()),
                    ),
                  );
                },
                icon: const Icon(Icons.report_problem_rounded, size: 18),
                label: const Text('Report', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
              ),
            ),
          if (!_starting && _error == null)
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'pause') _pause();
                if (v == 'end') _end();
                if (v == 'handover') _handover();
              },
              itemBuilder: (_) => [
                if (!_paused) const PopupMenuItem(value: 'pause', child: Text('Pause route')),
                const PopupMenuItem(value: 'handover', child: Text('Hand over to a colleague')),
                const PopupMenuItem(value: 'end', child: Text('End route')),
              ],
            ),
        ],
      ),
      body: _starting
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        OutlinedButton(onPressed: _start, child: const Text('Try again')),
                        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Back')),
                      ],
                    ),
                  ),
                )
              : Column(
                  children: [
                    const QueueBanner(),
                    if (notice != null)
                      Container(
                        width: double.infinity,
                        color: AppColors.warnSoft,
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        child: Row(
                          children: [
                            Icon(Icons.schedule, color: AppColors.warnDark, size: 20),
                            const SizedBox(width: 10),
                            Expanded(child: Text(notice, style: TextStyle(color: AppColors.warnDark, fontSize: 13))),
                          ],
                        ),
                      ),
                    if (_paused)
                      Container(
                        width: double.infinity,
                        color: AppColors.brandSoft,
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        child: Row(
                          children: [
                            Icon(Icons.pause_circle, color: AppColors.brand),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text('Route paused. Scanning is off until you resume.',
                                  style: TextStyle(color: AppColors.brandDark, fontWeight: FontWeight.w600)),
                            ),
                          ],
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('$done of $total checkpoints scanned',
                              style: const TextStyle(fontWeight: FontWeight.w700)),
                          const SizedBox(height: 8),
                          LinearProgressIndicator(value: total == 0 ? 0 : done / total, minHeight: 8),
                        ],
                      ),
                    ),
                    if (_busy) const LinearProgressIndicator(),
                    Expanded(
                      child: ListView.separated(
                        padding: const EdgeInsets.all(12),
                        itemCount: _cps.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (_, i) {
                          final cp = _cps[i];
                          final ok = _scanned.contains(cp['id'].toString());
                          final by = (cp['scanned_by'] ?? '').toString();
                          final at = fmtTime(cp['scanned_at']?.toString());
                          return Container(
                            decoration: BoxDecoration(
                              color: ok ? AppColors.okSoft : Colors.white,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: ok ? AppColors.okSoft : AppColors.line),
                            ),
                            child: ListTile(
                              leading: CircleAvatar(
                                radius: 16,
                                backgroundColor: ok ? AppColors.ok : AppColors.line,
                                child: ok
                                    ? const Icon(Icons.check, color: Colors.white, size: 18)
                                    : Text(
                                        '${i + 1}',
                                        style: TextStyle(
                                          color: AppColors.ink,
                                          fontWeight: FontWeight.w800,
                                          fontSize: 13,
                                        ),
                                      ),
                              ),
                              title: Text(cp['name'].toString(), style: const TextStyle(fontWeight: FontWeight.w600)),
                              subtitle: Text(ok
                                  ? 'Verified${by.isEmpty ? '' : ' · $by'}${at.isEmpty ? '' : ' · $at'}'
                                  : 'Step ${i + 1} · Waiting to be scanned'),
                            ),
                          );
                        },
                      ),
                    ),
                    SafeArea(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FilledButton.icon(
                              onPressed: _busy ? null : (_paused ? _resume : (allScanned ? _finish : _scan)),
                              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                              icon: Icon(_paused ? Icons.play_arrow : (allScanned ? Icons.flag : Icons.qr_code_scanner)),
                              label: Text(
                                _paused ? 'Resume route' : (allScanned ? 'Finish route' : 'Scan next checkpoint'),
                                style: const TextStyle(fontSize: 16),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                if (!_paused)
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      onPressed: _busy ? null : _pause,
                                      icon: const Icon(Icons.pause),
                                      label: const Text('Pause'),
                                    ),
                                  ),
                                if (!_paused) const SizedBox(width: 10),
                                Expanded(
                                  child: OutlinedButton.icon(
                                    onPressed: _busy ? null : _end,
                                    style: OutlinedButton.styleFrom(foregroundColor: AppColors.danger),
                                    icon: const Icon(Icons.stop_circle_outlined),
                                    label: const Text('End route'),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}