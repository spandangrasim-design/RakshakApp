#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 4 / STEP 3 : Field app works offline (scan queue)
#   When a scan cannot be sent because there is no internet, the Field app now SAVES it on the phone
#   (both stamped photos included) and uploads it by itself when the network is back.
#     - NEW rakshak_field/lib/offline/scan_queue.dart   (queue: saves, retries every 20 s, on app open/resume)
#     - NEW rakshak_field/lib/widgets/queue_banner.dart (orange "N scans waiting to upload", red when rejected)
#     - run_screen.dart: scan falls back to the queue; success screen says "Saved on this phone";
#       finishing the route first uploads what is waiting; checkpoints saved offline stay ticked
#     - routes_screen.dart: starts the queue, shows the banner, warns before "Leave this device"
#     - api.dart + backend /scans: the server records the REAL scan time (queued_for_seconds, measured on the
#       phone so a wrong phone clock cannot fake it) instead of the upload time
#     - pubspec.yaml: path_provider (to store the files); scan_success.dart: "Saved on this phone" wording
#   Rules: a scan is only dropped from the queue when the server accepted it. Rejected scans (too far from the
#   checkpoint, forged QR ...) are kept and shown in red so nothing disappears silently.
#   bash phase4_step3_field_offline_queue.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="rakshak_field/lib/api.dart rakshak_field/lib/screens/run_screen.dart rakshak_field/lib/screens/routes_screen.dart rakshak_field/lib/widgets/scan_success.dart rakshak_mobile/lib/widgets/scan_success.dart rakshak_field/pubspec.yaml backend/src/index.ts"
NEW="rakshak_field/lib/offline/scan_queue.dart rakshak_field/lib/widgets/queue_banner.dart"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase4_step3"
if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done
  for f in $NEW; do rm -f "$f"; done; rmdir rakshak_field/lib/offline 2>/dev/null || true; echo "removed new files"; exit 0
fi
[ -f rakshak_field/lib/widgets/scan_success.dart ] || { echo "ERROR: apply phase4_step1_zone_chip_success.sh first."; exit 1; }

QUEUE=$(cat <<'DART'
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
DART
)
BANNER=$(cat <<'DART'
import 'package:flutter/material.dart';

import '../offline/scan_queue.dart';

/// Orange bar: scans saved on the phone that are still waiting for internet. Red bar: scans the server rejected.
/// Disappears by itself once everything is uploaded. Tap: retry now (orange) / see the reason (red).
class QueueBanner extends StatelessWidget {
  const QueueBanner({super.key});

  void _showFailed(BuildContext context) {
    final q = ScanQueue.instance;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('These scans were not accepted', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(height: 10),
              for (final s in q.failedItems)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text('${s.checkpointName.isEmpty ? 'Checkpoint' : s.checkpointName}: ${s.error}', style: const TextStyle(fontSize: 15)),
                ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await q.discardFailed();
                      },
                      child: const Text('Discard'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: () {
                        Navigator.pop(ctx);
                        q.retryFailed();
                      },
                      child: const Text('Try again'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final q = ScanQueue.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([q.pending, q.failed]),
      builder: (context, _) {
        final p = q.pending.value;
        final f = q.failed.value;
        if (p == 0 && f == 0) return const SizedBox.shrink();
        final bad = f > 0;
        return Material(
          color: bad ? Colors.red.shade700 : Colors.orange.shade800,
          child: InkWell(
            onTap: () => bad ? _showFailed(context) : q.flush(),
            child: Container(
              width: double.infinity,
              constraints: const BoxConstraints(minHeight: 56),
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
              child: Row(
                children: [
                  Icon(bad ? Icons.error_outline : Icons.cloud_upload_outlined, color: Colors.white, size: 24),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          bad ? '$f scan${f > 1 ? 's' : ''} not accepted' : '$p scan${p > 1 ? 's' : ''} waiting to upload',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16),
                        ),
                        Text(
                          bad ? 'Tap to see why' : 'Saved on this phone. Uploads when you are online. Tap to retry now.',
                          style: const TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
DART
)
export QUEUE BANNER
python3 - "$MODE" "$BK" <<'PY'
import sys, os, shutil
mode, bk = sys.argv[1:3]; apply = mode == "apply"; bad = False
def load(p):
    s = open(p, encoding='utf-8', newline='').read(); return ('\r\n' in s), s.replace('\r\n', '\n')
def save(p, s, crlf):
    os.makedirs(os.path.dirname(os.path.join(bk, p)), exist_ok=True)
    if not os.path.exists(os.path.join(bk, p)): shutil.copy2(p, os.path.join(bk, p))
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
def once(s, old, new, label):
    global bad
    if new in s: print(f"  [skip] {label} (already done)"); return s
    if s.count(old) != 1: print(f"  [ERROR] {label}: expected 1 match, found {s.count(old)}"); bad = True; return s
    print(f"  [ok] {label}"); return s.replace(old, new, 1)

for p, code in (("rakshak_field/lib/offline/scan_queue.dart", os.environ['QUEUE']), ("rakshak_field/lib/widgets/queue_banner.dart", os.environ['BANNER'])):
    if os.path.exists(p) and open(p, encoding='utf-8').read().strip() == code.strip(): print(f"[skip] {p}"); continue
    print(f"[new] {p}")
    if apply: os.makedirs(os.path.dirname(p), exist_ok=True); open(p, 'w', encoding='utf-8').write(code + "\n")

p = "rakshak_field/pubspec.yaml"; print("\n" + p); crlf, s = load(p)
s = once(s, "  uuid: ^4.3.3\n", "  uuid: ^4.3.3\n  path_provider: ^2.1.0\n", "path_provider package")
if apply and not bad: save(p, s, crlf)

p = "rakshak_field/lib/api.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "    required String locationPhotoBase64,\n  }) async {", "    required String locationPhotoBase64,\n    int queuedForSeconds = 0,\n  }) async {", "api: queuedForSeconds param")
s = once(s, "        'location_photo_url': locationPhotoBase64,\n      },", "        'location_photo_url': locationPhotoBase64,\n        if (queuedForSeconds > 30) 'queued_for_seconds': queuedForSeconds,\n      },", "api: send queued_for_seconds")
if apply and not bad: save(p, s, crlf)

for p in ("rakshak_field/lib/widgets/scan_success.dart", "rakshak_mobile/lib/widgets/scan_success.dart"):
    print("\n" + p); crlf, s = load(p)
    s = once(s, "{required String name, Uint8List? photo}) async {", "{required String name, Uint8List? photo, bool savedOffline = false}) async {", "param")
    s = once(s, "builder: (_) => _ScanSuccess(name: name, photo: photo),", "builder: (_) => _ScanSuccess(name: name, photo: photo, savedOffline: savedOffline),", "pass param")
    s = once(s, "  final Uint8List? photo;\n  const _ScanSuccess({required this.name, this.photo});", "  final Uint8List? photo;\n  final bool savedOffline;\n  const _ScanSuccess({required this.name, this.photo, this.savedOffline = false});", "widget field")
    s = once(s, "const Text('Checkpoint verified', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),", "Text(widget.savedOffline ? 'Saved on this phone' : 'Checkpoint verified', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),", "title")
    s = once(s, "Text('Recorded at ${_time()}', style: const TextStyle(fontSize: 14, color: Colors.black54)),", "Text(widget.savedOffline ? 'No internet - it uploads by itself later' : 'Recorded at ${_time()}', textAlign: TextAlign.center, style: const TextStyle(fontSize: 14, color: Colors.black54)),", "subtitle")
    if apply and not bad: save(p, s, crlf)

p = "rakshak_field/lib/screens/run_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "import '../media/photo_stamp.dart';\n", "import '../media/photo_stamp.dart';\nimport '../offline/scan_queue.dart';\nimport '../widgets/queue_banner.dart';\n", "imports")
s = once(s, "      if (c['scanned'] == true) _scanned.add(c['id'].toString());\n    }\n", "      if (c['scanned'] == true) _scanned.add(c['id'].toString());\n    }\n    _scanned.addAll(ScanQueue.instance.pendingCheckpointIds()); // saved on this phone, not uploaded yet\n", "keep offline checkpoints ticked")
s = once(s, "    setState(() => _busy = true);\n    try {\n      final pos = await _position();\n      await Api.submitScan(", "    var savedOffline = false;\n    setState(() => _busy = true);\n    try {\n      final pos = await _position();\n      savedOffline = await ScanQueue.instance.submitOrQueue(", "scan uses the queue")
s = once(s, "        locationPhotoBase64: base64Encode(siteStamped),\n      );", "        locationPhotoBase64: base64Encode(siteStamped),\n        checkpointName: cpName,\n      );", "pass checkpoint name")
s = once(s, "    await showScanSuccess(context, name: cpName, photo: siteStamped);\n\n    if (!mounted) return;\n    if (_scanned.length >= _cps.length) await _finish();",
"""    await showScanSuccess(context, name: cpName, photo: siteStamped, savedOffline: savedOffline);

    if (!mounted) return;
    if (_scanned.length >= _cps.length) {
      if (savedOffline) {
        _snack('All checkpoints are saved on this phone. Tap Finish when you are online to complete the route.');
      } else {
        await _finish();
      }
    }""", "success screen + finish rule")
s = once(s, "  Future<void> _finish() async {\n    setState(() => _busy = true);\n", """  Future<void> _finish() async {
    // Scans saved offline must reach the server first, or the route cannot be completed.
    await ScanQueue.instance.flush();
    if (ScanQueue.instance.pendingCount > 0) {
      _snack('${ScanQueue.instance.pendingCount} scan(s) still waiting to upload. Connect to the internet and tap Finish again.');
      return;
    }
    setState(() => _busy = true);
""", "finish uploads first")
s = once(s, "                  children: [\n                    if (notice != null)\n", "                  children: [\n                    const QueueBanner(),\n                    if (notice != null)\n", "banner on run screen")
if apply and not bad: save(p, s, crlf)

p = "rakshak_field/lib/screens/routes_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "import '../widgets/zone_chip.dart';\n", "import '../widgets/zone_chip.dart';\nimport '../offline/scan_queue.dart';\nimport '../widgets/queue_banner.dart';\n", "imports")
s = once(s, "    super.initState();\n    _load();\n", "    super.initState();\n    ScanQueue.instance.ensureStarted();\n    _load();\n", "start the queue")
s = once(s, "                slivers: [\n                  SliverToBoxAdapter(child: Padding(", "                slivers: [\n                  const SliverToBoxAdapter(child: QueueBanner()),\n                  SliverToBoxAdapter(child: Padding(", "banner on home screen")
s = once(s, "        content: const Text('You will need the site code and a new selfie to join again.'),", "        content: Text(ScanQueue.instance.pendingCount > 0\n            ? '${ScanQueue.instance.pendingCount} scan(s) are still waiting to upload and will be LOST. Connect to the internet first if you can. You will need the site code and a new selfie to join again.'\n            : 'You will need the site code and a new selfie to join again.'),", "warn before leaving")
s = once(s, "    await Session.clear();\n    if (!mounted) return;\n    Navigator.of(context).pushAndRemoveUntil(", "    await ScanQueue.instance.clearAll();\n    await Session.clear();\n    if (!mounted) return;\n    Navigator.of(context).pushAndRemoveUntil(", "clear queue on leave")
if apply and not bad: save(p, s, crlf)

p = "backend/src/index.ts"; print("\n" + p); crlf, s = load(p)
s = once(s, "  photo_url: z.string().optional()\n})\n\nconst roundSaveSchema", "  photo_url: z.string().optional(),\n  queued_for_seconds: z.number().min(0).max(172800).optional() // offline scans: how long the phone held it (the phone's own measurement, so its clock cannot fake the time)\n})\n\nconst roundSaveSchema", "scan schema")
s = once(s, "guard_lat, guard_lng, uptime_seconds, selfie_url, location_photo_url, photo_url\n    } = scanSchema.parse(body);", "guard_lat, guard_lng, uptime_seconds, selfie_url, location_photo_url, photo_url, queued_for_seconds\n    } = scanSchema.parse(body);", "read the field")
s = once(s, "        guard_lat: guard_lat,\n        guard_lng: guard_lng,\n        tenant_id: cp.tenant_id\n      })", "        guard_lat: guard_lat,\n        guard_lng: guard_lng,\n        tenant_id: cp.tenant_id,\n        ...(queued_for_seconds && queued_for_seconds > 30 ? { scan_time: new Date(Date.now() - queued_for_seconds * 1000).toISOString() } : {})\n      })", "record the real scan time")
if apply and not bad: save(p, s, crlf)

if bad: print("\n[ERROR] pattern mismatch - nothing more changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
if [ "$MODE" = apply ]; then cat <<'MSG'

NEXT:
  cd backend && npx tsc --noEmit && cd ..
  git add rakshak_field rakshak_mobile backend/src phase4_step3_field_offline_queue.sh
  git commit -m "feat(field): offline scan queue; server records real scan time for offline scans"
  git push origin HEAD:dev
MSG
fi
