#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 4 : "QR damaged" button in the PATROL app (rakshak_mobile)
#
# PLAY STORE SAFE: purely additive. Old app versions keep working (they never send the new
# fields). New behaviour only appears in the new build. Pushing to DEV only builds a TEST APK;
# the Play Store build only runs when something is pushed to MAIN.
#
# WHAT (scanner screen): after a QR mismatch, or 15 seconds without a good scan, a button
#   "QR damaged or missing? Scan manually" appears. It asks for the reason (+ note), then the normal
#   GPS check, then the normal selfie + photo (the photo shows the damaged QR). The server counts
#   the stop immediately and tags it Manual (steps 1-3). Manual stops need internet: if the phone
#   is offline it says so and does NOT queue it.
#
# Usage from the repo ROOT:
#   bash phase18_step4_app_patrol.sh          -> DRY RUN
#   bash phase18_step4_app_patrol.sh --apply  -> patch (backups kept)
#   bash phase18_step4_app_patrol.sh --undo   -> restore
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
BKD="_phase0_backup/phase18_step4"
F1="rakshak_mobile/lib/screens/patrol_route_screen.dart"
F2="rakshak_mobile/lib/screens/locked_camera_screen.dart"
for f in $F1 $F2; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
if [ "$MODE" = undo ]; then
  for f in $F1 $F2; do [ -f "$BKD/$f" ] && cp "$BKD/$f" "$f" && echo "restored $f"; done; exit 0
fi

python3 - "$MODE" "$BKD" "$F1" "$F2" <<'PY'
import sys, os, shutil
mode, bkd, F1, F2 = sys.argv[1:5]
MARK = 'PHASE18_MANUAL_APP'
def load(p):
    raw = open(p, encoding='utf-8', newline='').read()
    return raw, ('\r\n' in raw), raw.replace('\r\n', '\n')
def rep(s, old, new, label):
    n = s.count(old)
    if n != 1:
        print(f"STOP: anchor '{label}' found {n} times (expected 1). Nothing changed."); sys.exit(2)
    return s.replace(old, new)
plans = []

# ---------------- patrol_route_screen.dart ----------------
raw1, crlf1, s = load(F1)
if MARK in s:
    print(f"{F1}: already patched"); plans.append(None)
else:
    # 1. scanner can return 'manual'
    s = rep(s, "    final bool? qrMatched = await Navigator.push<bool>(\n      context,\n      MaterialPageRoute(\n        builder: (context) => _RouteCheckpointQrScanner(",
               "    final dynamic qrMatched = await Navigator.push<dynamic>(\n      context,\n      MaterialPageRoute<dynamic>(\n        builder: (context) => _RouteCheckpointQrScanner(", 'push scanner')
    s = rep(s, "    if (qrMatched != true) {\n      return;\n    }\n",
               "    // PHASE18_MANUAL_APP: the guard pressed \"QR damaged\" on the scanner screen\n    final bool manualStop = qrMatched == 'manual';\n    if (qrMatched != true && !manualStop) {\n      return;\n    }\n", 'qrMatched check')
    # 2. ask the reason before the GPS check
    s = rep(s, "    if (!mounted) return;\n\n    // STEP 2: Check GPS Distance & Warn Guard if Far Away (> 50m) Before Selfie\n",
               "    if (!mounted) return;\n\n    Map<String, String>? manualInfo;\n    if (manualStop) {\n      manualInfo = await _askManualReason(checkpointName);\n      if (manualInfo == null || !mounted) return;\n    }\n\n    // STEP 2: Check GPS Distance & Warn Guard if Far Away (> 50m) Before Selfie\n", 'step2 marker')
    # 3. pass to the camera screen
    s = rep(s, "          expectedLng: expectedLng,\n          signature: signature,\n        ),\n      ),\n    );\n\n    // Auto-sync scans from server immediately upon camera completion",
               "          expectedLng: expectedLng,\n          signature: manualStop ? '' : signature,\n          manualReason: manualInfo?['reason'],\n          manualNote: manualInfo?['note'],\n        ),\n      ),\n    );\n\n    // Auto-sync scans from server immediately upon camera completion", 'camera args')
    # 4. reason dialog
    dlg = """  // PHASE18_MANUAL_APP: why is the QR not usable? (reason + optional note)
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
                  'Stop: $stopName\\nNext you will take a selfie and a photo of the damaged QR. This needs an internet connection.',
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

"""
    s = rep(s, "  Future<void> _handleScanCheckpoint({\n", dlg + "  Future<void> _handleScanCheckpoint({\n", 'handleScan')
    # 5. scanner: button state
    s = rep(s, "  bool _hasPopped = false;\n  String? _errorText;\n\n  @override\n  void dispose() {\n    _controller.dispose();\n    super.dispose();\n  }\n",
               "  bool _hasPopped = false;\n  String? _errorText;\n  bool _showManual = false; // PHASE18_MANUAL_APP\n\n  @override\n  void initState() {\n    super.initState();\n    // A damaged QR never gives a \"failed scan\", so the button also appears after 15 seconds.\n    Future.delayed(const Duration(seconds: 15), () {\n      if (mounted && !_hasPopped) setState(() => _showManual = true);\n    });\n  }\n\n  @override\n  void dispose() {\n    _controller.dispose();\n    super.dispose();\n  }\n", 'scanner state')
    s = rep(s, "        setState(() {\n          _errorText =\n              'Wrong Checkpoint!", "        setState(() {\n          _showManual = true;\n          _errorText =\n              'Wrong Checkpoint!", 'wrong cp')
    s = rep(s, "      setState(() {\n        _errorText =\n            'QR mismatch!", "      setState(() {\n        _showManual = true;\n        _errorText =\n            'QR mismatch!", 'mismatch')
    btn = """                if (_showManual)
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
"""
    s = rep(s, "                Container(\n                  padding:\n                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),\n                  decoration: BoxDecoration(\n                    color: Colors.black87,",
               btn + "                Container(\n                  padding:\n                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),\n                  decoration: BoxDecoration(\n                    color: Colors.black87,", 'button')
    plans.append((F1, raw1, crlf1, s))

# ---------------- locked_camera_screen.dart ----------------
raw2, crlf2, s = load(F2)
if MARK in s:
    print(f"{F2}: already patched"); plans.append(None)
else:
    s = rep(s, "  final String? checkpointName;\n\n  const LockedCameraScreen({\n    super.key,\n    required this.checkpointId,\n    required this.expectedLat,\n    required this.expectedLng,\n    required this.signature,\n    this.checkpointName,\n  });",
               "  final String? checkpointName;\n  // PHASE18_MANUAL_APP: set only for a \"QR damaged\" manual stop\n  final String? manualReason;\n  final String? manualNote;\n\n  const LockedCameraScreen({\n    super.key,\n    required this.checkpointId,\n    required this.expectedLat,\n    required this.expectedLng,\n    required this.signature,\n    this.checkpointName,\n    this.manualReason,\n    this.manualNote,\n  });", 'ctor')
    s = rep(s, "        'photo_url': _locationBase64 ?? _selfieBase64,\n      };\n",
               "        'photo_url': _locationBase64 ?? _selfieBase64,\n        if (widget.manualReason != null) 'manual_reason': widget.manualReason,\n        if (widget.manualReason != null && (widget.manualNote ?? '').isNotEmpty) 'manual_note': widget.manualNote,\n      };\n", 'payload')
    s = rep(s, "      if (outcome.shouldQueue) {\n        await LocalDbService().queueScan(clientScanId, payload);",
               "      if (outcome.shouldQueue && widget.manualReason != null) {\n        // A manual stop is never queued offline (the server must see the photo and the reason now).\n        _showSnack('No connection: a manual stop needs internet. Try again when you are online.', Colors.red.shade700, seconds: 6);\n        return;\n      }\n\n      if (outcome.shouldQueue) {\n        await LocalDbService().queueScan(clientScanId, payload);", 'queue')
    plans.append((F2, raw2, crlf2, s))

if mode == 'dry':
    for pl in plans:
        if pl: print(f"would patch {pl[0]}")
    print("DRY RUN: nothing changed. Run again with --apply."); sys.exit(0)
for pl in plans:
    if not pl: continue
    p, raw, crlf, s = pl
    s = s.replace("// PHASE18_MANUAL_APP: the guard pressed", "// PHASE18_MANUAL_APP: the guard pressed")
    d = os.path.join(bkd, os.path.dirname(p)); os.makedirs(d, exist_ok=True)
    if not os.path.exists(os.path.join(bkd, p)): shutil.copy(p, os.path.join(bkd, p))
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
    print(f"patched {p}")
print("DONE. Push to dev: the dev build runs 'flutter analyze' and makes a TEST APK.")
PY
