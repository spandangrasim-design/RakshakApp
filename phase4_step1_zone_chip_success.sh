#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 4 / STEP 1 : UI - "work zone" chip + scan success screen (both apps)
#   1. geofence_core.dart (both apps): the service now also publishes `zone` (inside / distance to the zone edge).
#      Locking logic is NOT changed.
#   2. NEW lib/widgets/zone_chip.dart (both apps): green "Inside work zone" / amber "Outside work zone - 320 m away".
#      Shown only for industries that use geofencing. Placed on the home screen of each app.
#   3. NEW lib/widgets/scan_success.dart (both apps): big green tick, checkpoint name, time, haptic buzz,
#      closes by itself after ~2 s (or tap). Shown after a verified scan instead of a small message.
#      (App 1 already has the "pending upload" banner with counts, so it is unchanged.)
#   bash phase4_step1_zone_chip_success.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart rakshak_mobile/lib/screens/dashboard_screen.dart rakshak_mobile/lib/screens/patrol_route_screen.dart rakshak_field/lib/screens/routes_screen.dart rakshak_field/lib/screens/run_screen.dart"
NEW="rakshak_mobile/lib/widgets/zone_chip.dart rakshak_field/lib/widgets/zone_chip.dart rakshak_mobile/lib/widgets/scan_success.dart rakshak_field/lib/widgets/scan_success.dart"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase4_step1"
if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done
  for f in $NEW; do rm -f "$f"; done; echo "removed new widget files"; exit 0
fi
grep -q "photo_stamp.dart" rakshak_field/lib/screens/run_screen.dart || { echo "ERROR: apply phase3_step2_photos_camera.sh first."; exit 1; }

CHIP=$(cat <<'DART'
import 'package:flutter/material.dart';

import '../geofence/geofence_core.dart';

/// Small status pill for the home screen: tells the guard at a glance whether they are inside the work zone.
/// Invisible when the industry does not use geofencing or no GPS fix is available yet.
class ZoneChip extends StatelessWidget {
  const ZoneChip({super.key});

  static String _distance(int m) => m >= 1000 ? '${(m / 1000).toStringAsFixed(1)} km' : '$m m';

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ZoneStatus?>(
      valueListenable: GeofenceService.instance.zone,
      builder: (context, z, _) {
        if (z == null) return const SizedBox.shrink();
        final ok = z.inside;
        final color = ok ? const Color(0xFF15803D) : const Color(0xFFB45309);
        final bg = ok ? const Color(0xFFDCFCE7) : const Color(0xFFFEF3C7);
        final text = ok ? 'Inside work zone' : 'Outside work zone  -  ${_distance(z.distanceM ?? 0)} away';
        return Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 4, 0, 10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(24), border: Border.all(color: color.withAlpha(90))),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(ok ? Icons.check_circle : Icons.location_off, size: 20, color: color),
                  const SizedBox(width: 8),
                  Flexible(child: Text(text, style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 14))),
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
SUCCESS=$(cat <<'DART'
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Full-screen confirmation after a verified scan: green tick, checkpoint, time, and a short buzz.
/// Closes by itself after about 2 seconds; tapping anywhere closes it sooner.
Future<void> showScanSuccess(BuildContext context, {required String name, Uint8List? photo}) async {
  try {
    HapticFeedback.heavyImpact();
  } catch (_) {}
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.black87,
    builder: (_) => _ScanSuccess(name: name, photo: photo),
  );
}

class _ScanSuccess extends StatefulWidget {
  final String name;
  final Uint8List? photo;
  const _ScanSuccess({required this.name, this.photo});

  @override
  State<_ScanSuccess> createState() => _ScanSuccessState();
}

class _ScanSuccessState extends State<_ScanSuccess> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String _time() {
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => Navigator.of(context).pop(),
      child: Dialog(
        backgroundColor: Colors.white,
        insetPadding: const EdgeInsets.symmetric(horizontal: 28),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircleAvatar(radius: 38, backgroundColor: Color(0xFFDCFCE7), child: Icon(Icons.check_rounded, size: 52, color: Color(0xFF15803D))),
              const SizedBox(height: 16),
              const Text('Checkpoint verified', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6),
              Text(widget.name, textAlign: TextAlign.center, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text('Recorded at ${_time()}', style: const TextStyle(fontSize: 14, color: Colors.black54)),
              if (widget.photo != null) ...[
                const SizedBox(height: 14),
                ClipRRect(borderRadius: BorderRadius.circular(12), child: Image.memory(widget.photo!, height: 120, fit: BoxFit.cover)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
DART
)
export CHIP SUCCESS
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

for p, code in (("rakshak_mobile/lib/widgets/zone_chip.dart", os.environ['CHIP']), ("rakshak_field/lib/widgets/zone_chip.dart", os.environ['CHIP']),
                ("rakshak_mobile/lib/widgets/scan_success.dart", os.environ['SUCCESS']), ("rakshak_field/lib/widgets/scan_success.dart", os.environ['SUCCESS'])):
    if os.path.exists(p) and open(p, encoding='utf-8').read().strip() == code.strip(): print(f"[skip] {p}"); continue
    print(f"[new] {p}")
    if apply: open(p, 'w', encoding='utf-8').write(code + "\n")

ZONE_CLASS = """/// Where the guard stands relative to the work zone (for the home-screen chip only; locking is decided elsewhere).
class ZoneStatus {
  final bool inside;
  final int? distanceM; // metres to the nearest zone edge when outside (rounded to 5 m so the chip does not flicker)
  const ZoneStatus(this.inside, this.distanceM);
  @override
  bool operator ==(Object other) => other is ZoneStatus && other.inside == inside && other.distanceM == distanceM;
  @override
  int get hashCode => Object.hash(inside, distanceM);
}

class GeofenceService with WidgetsBindingObserver {"""
for app in ("rakshak_mobile", "rakshak_field"):
    p = f"{app}/lib/geofence/geofence_core.dart"; print("\n" + p); crlf, s = load(p)
    s = once(s, "class GeofenceService with WidgetsBindingObserver {", ZONE_CLASS, "ZoneStatus class")
    s = once(s, "  final ValueNotifier<bool> checking = ValueNotifier<bool>(false);\n",
             "  final ValueNotifier<bool> checking = ValueNotifier<bool>(false);\n\n  /// For the home-screen chip: null = not applicable / no GPS fix yet.\n  final ValueNotifier<ZoneStatus?> zone = ValueNotifier<ZoneStatus?>(null);\n", "zone notifier")
    s = once(s, "  void _reevaluate() {\n    final p = _policy;\n", """  void _updateZone() {
    final p = _policy;
    final pos = _last;
    if (p == null || !p.enforced || p.fences.isEmpty || pos == null || pos.accuracy > 100) {
      zone.value = null;
      return;
    }
    final out = distanceOutsideAllZones(p, pos.latitude, pos.longitude, pos.accuracy);
    zone.value = out == null ? const ZoneStatus(true, null) : ZoneStatus(false, (out / 5).round() * 5);
  }

  void _reevaluate() {
    _updateZone();
    final p = _policy;
""", "update zone on every evaluation")
    if apply and not bad: save(p, s, crlf)

p = "rakshak_mobile/lib/screens/dashboard_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "import '../widgets/offline_banner.dart';\n", "import '../widgets/offline_banner.dart';\nimport '../widgets/zone_chip.dart';\n", "import zone_chip")
s = once(s, "                          _buildShiftHero(),\n", "                          const ZoneChip(),\n                          _buildShiftHero(),\n", "chip on home screen")
if apply and not bad: save(p, s, crlf)

p = "rakshak_mobile/lib/screens/patrol_route_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "import 'locked_camera_screen.dart';\n", "import 'locked_camera_screen.dart';\nimport '../widgets/scan_success.dart';\n", "import scan_success")
s = once(s, "      // Force UI rebuild so Stop #(stopIndex + 2) unlocks automatically\n      setState(() {});\n",
         "      // Force UI rebuild so Stop #(stopIndex + 2) unlocks automatically\n      setState(() {});\n      await showScanSuccess(context, name: checkpointName);\n      if (!mounted) return;\n", "success screen")
if apply and not bad: save(p, s, crlf)

p = "rakshak_field/lib/screens/routes_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "import '../widgets/ui_kit.dart';\n", "import '../widgets/ui_kit.dart';\nimport '../widgets/zone_chip.dart';\n", "import zone_chip")
s = once(s, "                slivers: [\n                  if (_routes.isNotEmpty)\n", "                slivers: [\n                  SliverToBoxAdapter(child: Padding(padding: EdgeInsets.fromLTRB(pad.left, 0, pad.right, 0), child: const ZoneChip())),\n                  if (_routes.isNotEmpty)\n", "chip on home screen")
if apply and not bad: save(p, s, crlf)

p = "rakshak_field/lib/screens/run_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "import '../media/photo_stamp.dart';\n", "import '../media/photo_stamp.dart';\nimport '../widgets/scan_success.dart';\n", "import scan_success")
s = once(s, "    _snack('\"$cpName\" verified');\n", "    await showScanSuccess(context, name: cpName, photo: siteStamped);\n", "success screen")
if apply and not bad: save(p, s, crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing more changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
if [ "$MODE" = apply ]; then cat <<'MSG'

NEXT:
  git add rakshak_mobile rakshak_field phase4_step1_zone_chip_success.sh
  git commit -m "feat(ui): work-zone chip + scan success screen (both apps)"
  git push origin HEAD:dev
MSG
fi
