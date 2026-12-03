#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 3 / STEP 2 : photo watermark + smaller photos (both apps) + App 1 camera fix
#
#  1. NEW lib/media/photo_stamp.dart in BOTH apps: shrinks the photo to max 1280 px, JPEG quality 70,
#     and prints a dark strip at the bottom with white text (who / where / when).
#  2. App 1 (rakshak_mobile) locked_camera_screen.dart:
#       - watermark on selfie + checkpoint photo (replaces the small red text)
#       - camera start is retried 4 times (fixes "Initializing Camera..." stuck after the QR scanner)
#       - if it still fails: a message + "Try again" button instead of an endless spinner
#       - GPS wait is limited to 10 s so a weak signal can no longer block the camera
#  3. App 2 (rakshak_field): run_screen.dart stamps both photos (guard name, industry, checkpoint,
#     GPS + accuracy, date/time). pubspec.yaml gets the `image` package (already used by App 1).
#   bash phase3_step2_photos_camera.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
for f in rakshak_mobile/lib/screens/locked_camera_screen.dart rakshak_field/lib/screens/run_screen.dart rakshak_field/pubspec.yaml; do
  [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }
done
BK="_phase0_backup/phase3_step2"
FILES="rakshak_mobile/lib/screens/locked_camera_screen.dart rakshak_field/lib/screens/run_screen.dart rakshak_field/pubspec.yaml"
NEW="rakshak_mobile/lib/media/photo_stamp.dart rakshak_field/lib/media/photo_stamp.dart"
if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done
  for f in $NEW; do rm -f "$f"; rmdir "$(dirname "$f")" 2>/dev/null || true; done; echo "removed photo_stamp.dart files"; exit 0
fi

STAMP=$(cat <<'DART'
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

class _StampJob {
  final Uint8List bytes;
  final List<String> lines;
  final int maxSide;
  final int quality;
  const _StampJob(this.bytes, this.lines, this.maxSide, this.quality);
}

/// Shrinks the photo (longest side [maxSide] px, JPEG [quality]) and prints [lines] on a dark strip at the
/// bottom. Runs in a background isolate so the screen does not freeze. If anything fails, the original
/// photo is returned unchanged so a scan is never blocked by the watermark.
Future<Uint8List> stampPhoto(Uint8List bytes, List<String> lines, {int maxSide = 1280, int quality = 70}) async {
  try {
    return await compute(_stamp, _StampJob(bytes, lines, maxSide, quality));
  } catch (e) {
    debugPrint('stampPhoto failed: $e');
    return bytes;
  }
}

Uint8List _stamp(_StampJob job) {
  var im = img.decodeImage(job.bytes);
  if (im == null) return job.bytes;
  im = img.bakeOrientation(im);
  if (im.width >= im.height ? im.width > job.maxSide : im.height > job.maxSide) {
    im = im.width >= im.height
        ? img.copyResize(im, width: job.maxSide)
        : img.copyResize(im, height: job.maxSide);
  }
  final big = im.width >= 900;
  final font = big ? img.arial24 : img.arial14;
  final lineH = big ? 30 : 18;
  final pad = big ? 12 : 8;
  final stripH = job.lines.length * lineH + pad * 2;
  final top = im.height - stripH;
  img.fillRect(im, x1: 0, y1: top, x2: im.width, y2: im.height, color: img.ColorRgba8(0, 0, 0, 165));
  for (var i = 0; i < job.lines.length; i++) {
    img.drawString(im, job.lines[i], font: font, x: pad, y: top + pad + i * lineH, color: img.ColorRgb8(255, 255, 255));
  }
  return Uint8List.fromList(img.encodeJpg(im, quality: job.quality));
}

/// "02-Dec-2026 17:38:05 UTC+05:30" (device clock, with its own time-zone offset)
String stampTime(DateTime t) {
  const m = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  String two(int n) => n.toString().padLeft(2, '0');
  final l = t.toLocal();
  final o = l.timeZoneOffset;
  final sign = o.isNegative ? '-' : '+';
  final oh = o.inMinutes.abs() ~/ 60;
  final om = o.inMinutes.abs() % 60;
  return '${two(l.day)}-${m[l.month - 1]}-${l.year} ${two(l.hour)}:${two(l.minute)}:${two(l.second)} UTC$sign${two(oh)}:${two(om)}';
}
DART
)

python3 - "$MODE" "$BK" "$STAMP" <<'PY'
import sys, os, re, shutil
mode, bk, stamp = sys.argv[1:4]
apply = mode == "apply"; bad = False

def load(p):
    s = open(p, encoding='utf-8', newline='').read(); return s, ('\r\n' in s), s.replace('\r\n', '\n')
def save(p, s, crlf):
    os.makedirs(os.path.dirname(os.path.join(bk, p)), exist_ok=True)
    if not os.path.exists(os.path.join(bk, p)): shutil.copy2(p, os.path.join(bk, p))
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)

def once(s, old, new, label):
    global bad
    if new in s: print(f"  [skip] {label} (already done)"); return s
    if s.count(old) != 1: print(f"  [ERROR] {label}: expected 1 match, found {s.count(old)}"); bad = True; return s
    print(f"  [ok] {label}"); return s.replace(old, new, 1)

def between(s, start, end, new, label):
    global bad
    if new.strip() in s: print(f"  [skip] {label} (already done)"); return s
    i = s.find(start); j = s.find(end, i + 1) if i >= 0 else -1
    if i < 0 or j < 0 or s.count(start) != 1: print(f"  [ERROR] {label}: markers not found"); bad = True; return s
    print(f"  [ok] {label}"); return s[:i] + new + s[j:]

# ---- 1. new helper files (identical in both apps)
for p in ("rakshak_mobile/lib/media/photo_stamp.dart", "rakshak_field/lib/media/photo_stamp.dart"):
    if os.path.exists(p) and open(p, encoding='utf-8').read().strip() == stamp.strip(): print(f"[skip] {p}"); continue
    print(f"[new] {p}")
    if apply:
        os.makedirs(os.path.dirname(p), exist_ok=True); open(p, 'w', encoding='utf-8').write(stamp + "\n")

# ---- 2. App 1 locked camera
p = "rakshak_mobile/lib/screens/locked_camera_screen.dart"; print(f"\n{p}")
_, crlf, s = load(p)
if "import 'package:image/image.dart' as img;\n" in s: s = s.replace("import 'package:image/image.dart' as img;\n", "", 1); print("  [ok] remove unused image import")
else: print("  [skip] remove unused image import (already done)")
s = once(s, "import '../config/api_config.dart';\n", "import '../config/api_config.dart';\nimport '../media/photo_stamp.dart';\n", "import photo_stamp")
s = once(s, "  bool _isSubmitting = false;\n", "  bool _isSubmitting = false;\n  String? _cameraError;\n", "camera error field")
s = between(s, "  Future<void> _initializeHardware() async {", "  Future<void> _setupCameraForStep(int step) async {", """  Future<void> _initializeHardware() async {
    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.whileInUse ||
          permission == LocationPermission.always) {
        try {
          _guardPosition = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 10),
          );
        } catch (e) {
          debugPrint('GPS wait failed: $e');
          try {
            _guardPosition = await Geolocator.getLastKnownPosition();
          } catch (_) {}
        }
      }

      _availableCameras = await availableCameras();
    } catch (e) {
      debugPrint('Hardware Init Error: $e');
    }
    // The camera is set up separately so a GPS or permission problem can never leave it stuck
    await _setupCameraForStep(_currentStep);
    if (mounted) setState(() => _isInitializing = false);
  }

""", "hardware init (GPS timeout, camera always attempted)")
s = between(s, "  Future<void> _setupCameraForStep(int step) async {", "  void _showSnack(", """  Future<void> _setupCameraForStep(int step) async {
    if (mounted) setState(() => _cameraError = null);
    if (_availableCameras.isEmpty) {
      if (mounted) setState(() => _cameraError = 'No camera was found on this phone.');
      return;
    }

    final targetDirection =
        step == 1 ? CameraLensDirection.front : CameraLensDirection.back;

    final selectedCamera = _availableCameras.firstWhere(
      (c) => c.lensDirection == targetDirection,
      orElse: () => _availableCameras.first,
    );

    // The QR scanner may still be releasing the camera, so try a few times before giving up
    for (var attempt = 0; attempt < 4; attempt++) {
      final old = _cameraController;
      _cameraController = null;
      if (old != null) {
        try {
          await old.dispose();
        } catch (_) {}
      }
      await Future.delayed(Duration(milliseconds: attempt == 0 ? 400 : 700));
      if (!mounted) return;

      final controller = CameraController(
        selectedCamera,
        ResolutionPreset.medium,
        enableAudio: false,
      );
      try {
        await controller.initialize();
        if (!mounted) {
          await controller.dispose();
          return;
        }
        setState(() {
          _cameraController = controller;
          _cameraError = null;
        });
        return;
      } catch (e) {
        debugPrint('Camera start attempt ${attempt + 1} failed: $e');
        try {
          await controller.dispose();
        } catch (_) {}
      }
    }
    if (mounted) {
      setState(() => _cameraError =
          'The camera could not start. Allow camera access, close other apps that use the camera, then tap Try again.');
    }
  }

""", "camera start with retry")
s = between(s, "  Future<String?> _processAndStampImage(", "  Future<void> _captureAndSubmit() async {", """  Future<String?> _processAndStampImage(XFile photoFile, String stepLabel) async {
    final bytes = await photoFile.readAsBytes();
    final p = _guardPosition;
    final out = await stampPhoto(bytes, [
      'RAKSHAK  |  $stepLabel',
      p != null
          ? 'GPS ${p.latitude.toStringAsFixed(6)}, ${p.longitude.toStringAsFixed(6)}  (accuracy ${p.accuracy.round()} m)'
          : 'GPS unavailable',
      stampTime(DateTime.now()),
    ]);
    return 'data:image/jpeg;base64,${base64Encode(out)}';
  }

""", "watermark + resize")
s = once(s, """                  : const Center(
                      child: Text('Initializing Camera...',
                          style: TextStyle(color: Colors.white54)),
                    ),""", """                  : Center(
                      child: _cameraError == null
                          ? const Text('Initializing Camera...',
                              style: TextStyle(color: Colors.white54))
                          : Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.camera_alt_outlined,
                                      color: Colors.amber, size: 54),
                                  const SizedBox(height: 12),
                                  Text(_cameraError!,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(color: Colors.white)),
                                  const SizedBox(height: 16),
                                  ElevatedButton.icon(
                                    onPressed: () => _setupCameraForStep(_currentStep),
                                    icon: const Icon(Icons.refresh),
                                    label: const Text('Try again'),
                                  ),
                                ],
                              ),
                            ),
                    ),""", "error message + Try again button")
if apply and not bad: save(p, s, crlf)

# ---- 3. App 2 run screen
p = "rakshak_field/lib/screens/run_screen.dart"; print(f"\n{p}")
_, crlf, s = load(p)
s = once(s, "import 'dart:convert';\n", "import 'dart:convert';\nimport 'dart:typed_data';\n", "import typed_data")
s = once(s, "import '../api.dart';\n", "import '../api.dart';\nimport '../media/photo_stamp.dart';\n", "import photo_stamp")
s = once(s, "  Future<Position> _position() async {", """  /// Prints who / where / when on the photo and shrinks it before upload. Never blocks a scan.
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

  Future<Position> _position() async {""", "stamp helper")
s = once(s, """    if (selfieBytes == null || !mounted) {
      _snack('Selfie is required to verify "$cpName".');
      return;
    }
""", """    if (selfieBytes == null || !mounted) {
      _snack('Selfie is required to verify "$cpName".');
      return;
    }
    final selfieStamped = await _stampShot(selfieBytes, 'Guard selfie', cpName);
""", "stamp selfie")
s = once(s, """    if (siteBytes == null || !mounted) {
      _snack('Site photo is required to verify "$cpName".');
      return;
    }
""", """    if (siteBytes == null || !mounted) {
      _snack('Site photo is required to verify "$cpName".');
      return;
    }
    final siteStamped = await _stampShot(siteBytes, 'Site photo', cpName);
""", "stamp site photo")
s = once(s, "selfieBase64: base64Encode(selfieBytes),", "selfieBase64: base64Encode(selfieStamped),", "send stamped selfie")
s = once(s, "locationPhotoBase64: base64Encode(siteBytes),", "locationPhotoBase64: base64Encode(siteStamped),", "send stamped site photo")
if apply and not bad: save(p, s, crlf)

# ---- 4. App 2 pubspec
p = "rakshak_field/pubspec.yaml"; print(f"\n{p}")
_, crlf, s = load(p)
s = once(s, "  camera: ^0.11.0\n", "  camera: ^0.11.0\n  image: ^4.1.7\n", "add image package")
if apply and not bad: save(p, s, crlf)

if bad: print("\n[ERROR] a pattern did not match - the files may differ from what I tested. NOTHING more was changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
if [ "$MODE" = apply ]; then
cat <<'MSG'

NEXT:
  git add rakshak_mobile rakshak_field phase3_step2_photos_camera.sh
  git commit -m "feat(apps): location watermark + smaller photos; fix camera init (App 1)"
  git push origin HEAD:dev
Then wait for the "Test APK" run on GitHub (Actions) and install the new APKs.
MSG
fi
