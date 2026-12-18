#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 5 : "QR damaged" button in the GUEST app (rakshak_field)
#
# PLAY STORE SAFE: additive only (old versions keep working; they never send the new fields).
# WHAT: on the scanner screen a button "QR damaged or missing? Scan manually" appears after
#   15 seconds. The guard then picks WHICH unscanned stop has the damaged QR, the reason (+ note),
#   takes the selfie and a photo of the damaged QR, and the server counts the stop (tagged Manual).
#   A manual stop needs internet and is never queued offline.
#
# Usage from the repo ROOT:  bash phase18_step5_app_field.sh [--apply|--undo]
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
BKD="_phase0_backup/phase18_step5"
FILES="rakshak_field/lib/screens/scanner_screen.dart rakshak_field/lib/screens/run_screen.dart rakshak_field/lib/api.dart"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BKD/$f" ] && cp "$BKD/$f" "$f" && echo "restored $f"; done; exit 0; fi

python3 - "$MODE" "$BKD" $FILES <<'PY'
import sys, os, shutil
mode, bkd, F_SC, F_RUN, F_API = sys.argv[1:6]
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

# ---- scanner_screen.dart ----
raw, crlf, s = load(F_SC)
if MARK in s: print(f"{F_SC}: already patched"); plans.append(None)
else:
    s = rep(s, "  bool _found = false;\n\n  @override\n  void initState() {\n    super.initState();\n    WidgetsBinding.instance.addObserver(this);\n",
               "  bool _found = false;\n  bool _showManual = false; // PHASE18_MANUAL_APP\n\n  @override\n  void initState() {\n    super.initState();\n    WidgetsBinding.instance.addObserver(this);\n    // A damaged QR never gives a \"failed scan\", so the manual button appears after 15 seconds.\n    Future.delayed(const Duration(seconds: 15), () {\n      if (mounted && !_found) setState(() => _showManual = true);\n    });\n", 'scanner init')
    s = rep(s, "          const Positioned(\n            bottom: 48,\n            child: Text(\n              'Point the camera at the QR code on the wall',",
               "          if (_showManual)\n            Positioned(\n              bottom: 96,\n              child: ElevatedButton.icon(\n                onPressed: () async {\n                  if (_found) return;\n                  _found = true;\n                  await _stopScanner();\n                  if (mounted) Navigator.of(context).pop('__manual__');\n                },\n                icon: const Icon(Icons.report_problem_outlined),\n                label: const Text('QR damaged or missing? Scan manually'),\n              ),\n            ),\n          const Positioned(\n            bottom: 48,\n            child: Text(\n              'Point the camera at the QR code on the wall',", 'scanner button')
    plans.append((F_SC, raw, crlf, s))

# ---- api.dart ----
raw, crlf, s = load(F_API)
if MARK in s: print(f"{F_API}: already patched"); plans.append(None)
else:
    s = rep(s, "    required String locationPhotoBase64,\n    int queuedForSeconds = 0,\n  }) async {",
               "    required String locationPhotoBase64,\n    int queuedForSeconds = 0,\n    String? manualReason, // PHASE18_MANUAL_APP\n    String? manualNote,\n  }) async {", 'submitScan params')
    s = rep(s, "        if (queuedForSeconds > 30) 'queued_for_seconds': queuedForSeconds,\n",
               "        if (queuedForSeconds > 30) 'queued_for_seconds': queuedForSeconds,\n        if (manualReason != null) 'manual_reason': manualReason,\n        if (manualReason != null && (manualNote ?? '').isNotEmpty) 'manual_note': manualNote,\n", 'submitScan body')
    plans.append((F_API, raw, crlf, s))

# ---- run_screen.dart ----
raw, crlf, s = load(F_RUN)
if MARK in s: print(f"{F_RUN}: already patched"); plans.append(None)
else:
    s = rep(s, "    if (raw == null || !mounted) return;\n\n    final qr = _parseQr(raw);\n",
               "    if (raw == null || !mounted) return;\n\n    // PHASE18_MANUAL_APP: the guard pressed \"QR damaged\" on the scanner\n    if (raw == '__manual__') {\n      await _scanManual();\n      return;\n    }\n\n    final qr = _parseQr(raw);\n", 'scan raw')
    manual = """  // PHASE18_MANUAL_APP: scan a stop by hand because its QR is damaged or missing (needs internet, never queued).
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

"""
    s = rep(s, "  Future<void> _scan() async {\n", manual + "  Future<void> _scan() async {\n", '_scan def')
    plans.append((F_RUN, raw, crlf, s))

if mode == 'dry':
    for pl in plans:
        if pl: print(f"would patch {pl[0]}")
    print("DRY RUN: nothing changed. Run again with --apply."); sys.exit(0)
for pl in plans:
    if not pl: continue
    p, raw, crlf, s = pl
    d = os.path.join(bkd, os.path.dirname(p)); os.makedirs(d, exist_ok=True)
    if not os.path.exists(os.path.join(bkd, p)): shutil.copy(p, os.path.join(bkd, p))
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
    print(f"patched {p}")
print("DONE.")
PY
