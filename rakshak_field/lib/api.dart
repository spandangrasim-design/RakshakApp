import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'config.dart';
import 'session.dart';
import 'geofence/geofence_core.dart';

class ApiException implements Exception {
  final String message;
  final int? status;
  final Map<String, dynamic> body;

  ApiException(this.message, {this.status, this.body = const {}});

  @override  bool get isGeofenceLock {
    if (status != 403) return false;
    final code = (body?['code'] ?? body?['error_code'] ?? '').toString().toUpperCase();
    if (code == 'OUTSIDE_GEOFENCE' || code == 'GEOFENCE_MISSING_GPS' || code.contains('GEOFENCE')) {
      return true;
    }
    final m = message.toLowerCase();
    return m.contains('geofence') || m.contains('boundary') || m.contains('gps coordinates are required');
  }

  String toString() => message;
}

class Api {
  /// The current shift window from the server (if the industry configured shifts): {name, start_at, end_at}.
  static Map<String, dynamic>? shift;

  /// Configured Plant Names for the current industry (populated from /field/routes).
  static List<String> plants = [];   // PHASE12_INCIDENT_APPS: real plants only; empty when the industry does not route by plant
  static List<String> incidentCategories = ['Security / Patrol', 'Safety Hazard', 'Fire', 'Medical', 'Theft / Intrusion', 'Equipment Fault', 'Other'];

  static Future<void> loadIncidentCategories() async {
    try {
      final d = await _request('GET', '/incident-categories');
      final rows = (d['categories'] as List?) ?? [];
      final names = rows.map((e) => (e['name'] ?? '').toString()).where((e) => e.isNotEmpty).toList();
      if (names.isNotEmpty) incidentCategories = names;
    } catch (_) {}
  }

  /// Set by main.dart: send the guard back to the join screen.
  static void Function()? onUnauthorized;
  static void Function(String message, String? code)? onGeofenceLocked;

  static Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    bool auth = true,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final uri = Uri.parse('${AppConfig.apiBase}$path');
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (auth && Session.token != null) {
      headers['Authorization'] = 'Bearer ${Session.token}';
    }

    http.Response res;
    try {
      if (method == 'POST') {
        res = await http
            .post(uri, headers: headers, body: jsonEncode(body ?? {}))
            .timeout(timeout);
      } else {
        res = await http.get(uri, headers: headers).timeout(timeout);
      }
    } on TimeoutException {
      throw ApiException('The server took too long. Check your internet and try again.');
    } catch (_) {
      throw ApiException('No internet connection. Please try again.');
    }

    Map<String, dynamic> data = {};
    try {
      final d = jsonDecode(res.body);
      if (d is Map) data = Map<String, dynamic>.from(d);
    } catch (_) {}

    final message = (data['message'] ?? '').toString();

    final suspended = res.statusCode == 403 && message.toLowerCase().contains('suspended');
    if (auth && (res.statusCode == 401 || suspended)) {
      await Session.clear();
      onUnauthorized?.call();
      throw ApiException('Your session has ended. Please join again.', status: res.statusCode);
    }

        if (res.statusCode == 403) {
      final code = (data['code'] ?? data['error_code'])?.toString();
      final isFence = code == 'OUTSIDE_GEOFENCE' ||
          code == 'GEOFENCE_MISSING_GPS' ||
          (code ?? '').toUpperCase().contains('GEOFENCE') ||
          message.toLowerCase().contains('geofence') ||
          message.toLowerCase().contains('boundary');
      if (isFence) {
        onGeofenceLocked?.call(message, code);
      }
    }
if (res.statusCode >= 400) {
      throw ApiException(
        message.isNotEmpty ? message : 'Something went wrong (${res.statusCode}).',
        status: res.statusCode,
        body: data,
      );
    }
    return data;
  }

  // ---------- joining (no login) ----------
  static Future<List<Map<String, dynamic>>> industries() async {
    final d = await _request('GET', '/guest/industries', auth: false);
    final list = (d['industries'] as List?) ?? [];
    return list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  static Future<void> register({
    required String tenantId,
    required String joinCode,
    required String fullName,
    required String phone,
    required String selfieBase64,
  }) async {
    final d = await _request(
      'POST',
      '/guest/register',
      auth: false,
      timeout: const Duration(seconds: 60),
      body: {
        'tenant_id': tenantId,
        'join_code': joinCode,
        'full_name': fullName,
        'phone': phone,
        'device_id': Session.deviceId,
        'selfie': selfieBase64,
      },
    );
    await Session.save(
      accessToken: d['access_token'].toString(),
      guard: Map<String, dynamic>.from(d['guard'] as Map),
      perms: Map<String, dynamic>.from((d['app_permissions'] as Map?) ?? {}),
      fields: ((d['incident_form_fields'] as List?) ?? []).map((e) => e.toString()).toList(),
    );
    GeofenceService.instance.start(
      apiBase: AppConfig.apiBase,
      tokenProvider: () async => Session.token,
      appBuild: 'field',
    );
  }

  // ---------- routes ----------
  static Future<List<Map<String, dynamic>>> routes() async {
    final d = await _request('GET', '/field/routes');
    shift = d['shift'] is Map ? Map<String, dynamic>.from(d['shift'] as Map) : null;
    final pList = (d['plants'] as List?)
        ?.map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList();
    plants = pList ?? [];
    await Session.updateAccess(
      Map<String, dynamic>.from((d['app_permissions'] as Map?) ?? {}),
      ((d['incident_form_fields'] as List?) ?? []).map((e) => e.toString()).toList(),
    );
    final list = (d['routes'] as List?) ?? [];
    return list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  /// Returns {session_id, status ('ACTIVE' or 'PAUSED'), resumed}.
  static Future<Map<String, dynamic>> startRun(String roundId) async {
    return _request('POST', '/field/runs/start', body: {'round_id': roundId});
  }

  static Future<void> pingRun(String sessionId, String roundId, double lat, double lng, {double? accuracy}) async {
    await _request('POST', '/patrols/session/ping', body: {
      'session_id': sessionId,
      'round_id': roundId,
      'lat': lat,
      'lng': lng,
      if (accuracy != null) 'accuracy': accuracy, // PHASE18_BG
      'is_final_stop': false,
    });
  }

  // PHASE18_HANDOVER_APP
  static Future<List<Map<String, dynamic>>> handoverGuards() async {
    final d = await _request('GET', '/patrols/handover-guards');
    return ((d['guards'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  static Future<void> handoverRun(String sessionId, String toGuardId) async {
    await _request('POST', '/patrols/handover', body: {'session_id': sessionId, 'to_guard_id': toGuardId});
  }

  static Future<List<Map<String, dynamic>>> handovers() async {
    final d = await _request('GET', '/patrols/handovers');
    return ((d['handovers'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  static Future<void> pauseRun(String sessionId, {String? reason}) async {
    await _request('POST', '/field/runs/$sessionId/pause', body: {if (reason != null) 'reason': reason});
  }

  static Future<void> resumeRun(String sessionId) async {
    await _request('POST', '/field/runs/$sessionId/resume');
  }

  /// Stops the run before the route is finished. Returns {completed, scanned, total}.
  static Future<Map<String, dynamic>> endRun(String sessionId, {required String reason, String? note}) async {
    return _request('POST', '/field/runs/$sessionId/end', body: {
      'reason': reason,
      if (note != null && note.isNotEmpty) 'note': note,
    });
  }

  static Future<String?> completeRun(String sessionId) async {
    final d = await _request('POST', '/field/runs/$sessionId/complete');
    return d['done_at']?.toString();
  }

  // ---------- scan + incident ----------
  static Future<void> submitScan({
    required String checkpointId,
    required String qrLat,
    required String qrLng,
    required String signature,
    required double guardLat,
    required double guardLng,
    required String clientScanId,
    required String selfieBase64,
    required String locationPhotoBase64,
    int queuedForSeconds = 0,
    String? manualReason, // PHASE18_MANUAL_APP
    String? manualNote,
  }) async {
    await _request(
      'POST',
      '/scans',
      timeout: const Duration(seconds: 60),
      body: {
        'client_scan_id': clientScanId,
        'checkpoint_id': checkpointId,
        'qr_lat': qrLat,
        'qr_lng': qrLng,
        'signature': signature,
        'guard_lat': guardLat,
        'guard_lng': guardLng,
        'uptime_seconds': 0,
        'selfie_url': selfieBase64,
        'location_photo_url': locationPhotoBase64,
        if (queuedForSeconds > 30) 'queued_for_seconds': queuedForSeconds,
        if (manualReason != null) 'manual_reason': manualReason,
        if (manualReason != null && (manualNote ?? '').isNotEmpty) 'manual_note': manualNote,
      },
    );
  }

  static Future<void> createIncident(Map<String, dynamic> payload) async {
    await _request('POST', '/incidents', body: payload, timeout: const Duration(seconds: 60));
  }
}