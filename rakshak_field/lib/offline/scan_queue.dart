import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../api.dart';
import '../session.dart';

/// One scan waiting on the phone: everything the server needs, including both stamped photos.
class QueuedScan {
  final String id; // = client_scan_id, so the server can never record the same scan twice
  final String checkpointId;
  final String checkpointName;
  final String qrLat;
  final String qrLng;
  final String signature;
  final double guardLat;
  final double guardLng;
  final String selfieBase64;
  final String siteBase64;
  final int capturedAtMs;
  String status; // 'pending' | 'failed'
  String error;

  QueuedScan({
    required this.id,
    required this.checkpointId,
    required this.checkpointName,
    required this.qrLat,
    required this.qrLng,
    required this.signature,
    required this.guardLat,
    required this.guardLng,
    required this.selfieBase64,
    required this.siteBase64,
    required this.capturedAtMs,
    this.status = 'pending',
    this.error = '',
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'cp': checkpointId,
        'cpName': checkpointName,
        'qrLat': qrLat,
        'qrLng': qrLng,
        'sig': signature,
        'lat': guardLat,
        'lng': guardLng,
        'selfie': selfieBase64,
        'site': siteBase64,
        'at': capturedAtMs,
        'status': status,
        'error': error,
      };

  factory QueuedScan.fromJson(Map<String, dynamic> j) => QueuedScan(
        id: j['id'].toString(),
        checkpointId: j['cp'].toString(),
        checkpointName: (j['cpName'] ?? '').toString(),
        qrLat: j['qrLat'].toString(),
        qrLng: j['qrLng'].toString(),
        signature: j['sig'].toString(),
        guardLat: (j['lat'] as num).toDouble(),
        guardLng: (j['lng'] as num).toDouble(),
        selfieBase64: j['selfie'].toString(),
        siteBase64: j['site'].toString(),
        capturedAtMs: (j['at'] as num).toInt(),
        status: (j['status'] ?? 'pending').toString(),
        error: (j['error'] ?? '').toString(),
      );
}

/// Offline scan queue for the Field app. Files live in the app's private folder (one file per scan).
/// A scan leaves the queue ONLY when the server has accepted it.
class ScanQueue with WidgetsBindingObserver {
  ScanQueue._();
  static final ScanQueue instance = ScanQueue._();

  final ValueNotifier<int> pending = ValueNotifier<int>(0);
  final ValueNotifier<int> failed = ValueNotifier<int>(0);
  final List<QueuedScan> _items = [];
  Directory? _dir;
  Timer? _timer;
  bool _started = false;
  bool _flushing = false;

  int get pendingCount => pending.value;
  List<QueuedScan> get failedItems => _items.where((i) => i.status == 'failed').toList();

  /// Checkpoints that are saved on this phone but not yet on the server (so they stay ticked in the route).
  Set<String> pendingCheckpointIds() => _items.where((i) => i.status == 'pending').map((i) => i.checkpointId).toSet();

  Future<void> ensureStarted() async {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    await _load();
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => flush());
    unawaited(flush());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _started) unawaited(flush());
  }

  Future<Directory> _folder() async {
    final d = _dir;
    if (d != null) return d;
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/scan_queue');
    if (!await dir.exists()) await dir.create(recursive: true);
    return _dir = dir;
  }

  Future<void> _load() async {
    _items.clear();
    try {
      final dir = await _folder();
      await for (final e in dir.list()) {
        if (e is File && e.path.endsWith('.json')) {
          try {
            final j = jsonDecode(await e.readAsString());
            if (j is Map) _items.add(QueuedScan.fromJson(Map<String, dynamic>.from(j)));
          } catch (_) {}
        }
      }
      _items.sort((a, b) => a.capturedAtMs.compareTo(b.capturedAtMs));
    } catch (e) {
      debugPrint('Scan queue load failed: $e');
    }
    _publish();
  }

  void _publish() {
    pending.value = _items.where((i) => i.status == 'pending').length;
    failed.value = _items.where((i) => i.status == 'failed').length;
  }

  Future<void> _write(QueuedScan s) async {
    final dir = await _folder();
    await File('${dir.path}/${s.id}.json').writeAsString(jsonEncode(s.toJson()), flush: true);
  }

  Future<void> _delete(String id) async {
    try {
      final dir = await _folder();
      final f = File('${dir.path}/$id.json');
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// Sends the scan now; if there is no internet (or the server is briefly unavailable) saves it on the phone.
  /// Returns true when the scan was SAVED OFFLINE, false when the server has it. Other errors are rethrown.
  Future<bool> submitOrQueue({
    required String checkpointId,
    required String checkpointName,
    required String qrLat,
    required String qrLng,
    required String signature,
    required double guardLat,
    required double guardLng,
    required String clientScanId,
    required String selfieBase64,
    required String locationPhotoBase64,
  }) async {
    final capturedAt = DateTime.now().millisecondsSinceEpoch;
    try {
      await Api.submitScan(
        checkpointId: checkpointId,
        qrLat: qrLat,
        qrLng: qrLng,
        signature: signature,
        guardLat: guardLat,
        guardLng: guardLng,
        clientScanId: clientScanId,
        selfieBase64: selfieBase64,
        locationPhotoBase64: locationPhotoBase64,
      );
      return false;
    } on ApiException catch (e) {
      final offline = e.status == null || e.status == 502 || e.status == 503 || e.status == 504;
      if (!offline) rethrow;
      final item = QueuedScan(
        id: clientScanId,
        checkpointId: checkpointId,
        checkpointName: checkpointName,
        qrLat: qrLat,
        qrLng: qrLng,
        signature: signature,
        guardLat: guardLat,
        guardLng: guardLng,
        selfieBase64: selfieBase64,
        siteBase64: locationPhotoBase64,
        capturedAtMs: capturedAt,
      );
      try {
        await _write(item);
      } catch (_) {
        throw ApiException('No internet, and the scan could not be saved on this phone. Free some storage and try again.');
      }
      _items.add(item);
      _publish();
      return true;
    }
  }

  static bool _transient(ApiException e) =>
      e.status == null || e.status! >= 500 || e.status == 401 || e.status == 429 || e.isGeofenceLock;

  /// Uploads waiting scans, oldest first. Stops at the first "no internet" so the order is kept.
  Future<void> flush() async {
    if (_flushing || !Session.signedIn) return;
    _flushing = true;
    try {
      for (final s in _items.where((i) => i.status == 'pending').toList()) {
        try {
          final waited = ((DateTime.now().millisecondsSinceEpoch - s.capturedAtMs) / 1000).round();
          await Api.submitScan(
            checkpointId: s.checkpointId,
            qrLat: s.qrLat,
            qrLng: s.qrLng,
            signature: s.signature,
            guardLat: s.guardLat,
            guardLng: s.guardLng,
            clientScanId: s.id,
            selfieBase64: s.selfieBase64,
            locationPhotoBase64: s.siteBase64,
            queuedForSeconds: waited < 0 ? 0 : waited,
          );
          await _delete(s.id);
          _items.remove(s);
          _publish();
        } on ApiException catch (e) {
          if (_transient(e)) break; // still offline / app locked outside the zone / server busy: try again later
          s.status = 'failed';
          s.error = e.message;
          try {
            await _write(s);
          } catch (_) {}
          _publish();
        }
      }
    } finally {
      _flushing = false;
    }
  }

  /// Puts rejected scans back in line for another attempt.
  Future<void> retryFailed() async {
    for (final s in _items.where((i) => i.status == 'failed')) {
      s.status = 'pending';
      s.error = '';
      try {
        await _write(s);
      } catch (_) {}
    }
    _publish();
    await flush();
  }

  /// Deletes the rejected scans (the guard has seen the reason in the banner).
  Future<void> discardFailed() async {
    for (final s in _items.where((i) => i.status == 'failed').toList()) {
      await _delete(s.id);
      _items.remove(s);
    }
    _publish();
  }

  /// Used when the guard leaves this device.
  Future<void> clearAll() async {
    for (final s in _items.toList()) {
      await _delete(s.id);
    }
    _items.clear();
    _publish();
  }
}
