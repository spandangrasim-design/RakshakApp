#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 7 : handover in BOTH apps (needs steps 6 on the server)
#
# PLAY STORE SAFE: additive only. Old app versions keep working.
# WHAT, in the guest app (rakshak_field) and the patrol app (rakshak_mobile):
#   1. "Your route was taken over by <name>" notice: when the server says this run was ended
#      (taken over, closed automatically...) the app tells the guard and stops tracking.
#   2. "Hand over to a colleague": pick a colleague, the open run is handed over at once.
#   3. Banner for the colleague: "<A> handed '<route>' over to you (6 of 11 stops done)".
#      No push notifications exist, so the notice/banner show the next time the app talks to
#      the server (within about 15 seconds while the app is open, or when the route list reloads).
#
# Usage from the repo ROOT:  bash phase18_step7_app_handover.sh [--apply|--undo]
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
BKD="_phase0_backup/phase18_step7"
FILES="rakshak_field/lib/api.dart rakshak_field/lib/screens/run_screen.dart rakshak_field/lib/screens/routes_screen.dart rakshak_mobile/lib/config/api_config.dart rakshak_mobile/lib/screens/patrol_route_screen.dart"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BKD/$f" ] && cp "$BKD/$f" "$f" && echo "restored $f"; done; exit 0; fi

python3 - "$MODE" "$BKD" $FILES <<'PY'
import sys, os, shutil
mode, bkd, F_API, F_RUN, F_ROUTES, F_CFG, F_PAT = sys.argv[1:8]
MARK = 'PHASE18_HANDOVER_APP'
def load(p):
    raw = open(p, encoding='utf-8', newline='').read()
    return raw, ('\r\n' in raw), raw.replace('\r\n', '\n')
def rep(s, old, new, label):
    n = s.count(old)
    if n != 1:
        print(f"STOP: anchor '{label}' found {n} times (expected 1). Nothing changed."); sys.exit(2)
    return s.replace(old, new)
plans = []

# ================= guest app: api.dart =================
raw, crlf, s = load(F_API)
if MARK in s: print(f"{F_API}: already patched"); plans.append(None)
else:
    s = rep(s, "  static Future<void> pauseRun(String sessionId, {String? reason}) async {",
"""  // PHASE18_HANDOVER_APP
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

  static Future<void> pauseRun(String sessionId, {String? reason}) async {""", 'api pauseRun')
    plans.append((F_API, raw, crlf, s))

# ================= guest app: run_screen.dart =================
raw, crlf, s = load(F_RUN)
if MARK in s: print(f"{F_RUN}: already patched"); plans.append(None)
else:
    s = rep(s, "      await Api.pingRun(id, widget.route['id'].toString(), position.latitude, position.longitude);\n      _lastPingSentAt = DateTime.now();\n    } finally {",
               "      await Api.pingRun(id, widget.route['id'].toString(), position.latitude, position.longitude);\n      _lastPingSentAt = DateTime.now();\n    } on ApiException catch (e) {\n      // PHASE18_HANDOVER_APP: the server says this run was ended (taken over by a colleague, closed...)\n      if (e.status == 409 && e.body['run_ended'] == true) {\n        _onRunEnded((e.body['notice'] ?? 'This route was ended.').toString());\n        return;\n      }\n      rethrow;\n    } finally {", 'ping catch')
    new_methods = """  // PHASE18_HANDOVER_APP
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

"""
    s = rep(s, "  Future<void> _sendLiveLocation(Position position) async {\n", new_methods + "  Future<void> _sendLiveLocation(Position position) async {\n", 'sendLive def')
    s = rep(s, "                if (v == 'end') _end();\n              },\n              itemBuilder: (_) => [\n                if (!_paused) const PopupMenuItem(value: 'pause', child: Text('Pause route')),\n",
               "                if (v == 'end') _end();\n                if (v == 'handover') _handover();\n              },\n              itemBuilder: (_) => [\n                if (!_paused) const PopupMenuItem(value: 'pause', child: Text('Pause route')),\n                const PopupMenuItem(value: 'handover', child: Text('Hand over to a colleague')),\n", 'menu')
    plans.append((F_RUN, raw, crlf, s))

# ================= guest app: routes_screen.dart =================
raw, crlf, s = load(F_ROUTES)
if MARK in s: print(f"{F_ROUTES}: already patched"); plans.append(None)
else:
    s = rep(s, "  List<Map<String, dynamic>> _routes = [];\n  bool _loading = true;\n",
               "  List<Map<String, dynamic>> _routes = [];\n  List<Map<String, dynamic>> _handovers = []; // PHASE18_HANDOVER_APP\n  bool _loading = true;\n", 'state')
    s = rep(s, "      final r = await Api.routes();\n      if (!mounted) return;\n      setState(() {\n        _routes = r;\n",
               "      final r = await Api.routes();\n      List<Map<String, dynamic>> h = <Map<String, dynamic>>[];\n      try {\n        h = await Api.handovers();\n      } catch (_) {}\n      if (!mounted) return;\n      setState(() {\n        _routes = r;\n        _handovers = h;\n", 'load')
    banner = """                  const SliverToBoxAdapter(child: QueueBanner()),
                  for (final h in _handovers)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(pad.left, 12, pad.right, 0),
                        child: AppCard(
                          color: const Color(0xFFFEF3C7),
                          borderColor: const Color(0xFFF59E0B),
                          child: Row(children: [
                            const Icon(Icons.swap_horiz, color: Color(0xFF92400E)),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                '${h['from']} handed "${h['route']}" over to you (${h['scanned']} of ${h['total']} stops done). Open it from the list below to continue.',
                                style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFF92400E), fontSize: 13),
                              ),
                            ),
                          ]),
                        ),
                      ),
                    ),
"""
    s = rep(s, "                  const SliverToBoxAdapter(child: QueueBanner()),\n", banner, 'banner')
    plans.append((F_ROUTES, raw, crlf, s))

# ================= patrol app: api_config.dart =================
raw, crlf, s = load(F_CFG)
if MARK in s: print(f"{F_CFG}: already patched"); plans.append(None)
else:
    s = rep(s, "  static const String sessionPingUrl = '$apiBase/patrols/session/ping';\n",
               "  static const String sessionPingUrl = '$apiBase/patrols/session/ping';\n  // PHASE18_HANDOVER_APP\n  static const String handoverGuardsUrl = '$apiBase/patrols/handover-guards';\n  static const String handoverUrl = '$apiBase/patrols/handover';\n  static const String handoversUrl = '$apiBase/patrols/handovers';\n", 'cfg')
    plans.append((F_CFG, raw, crlf, s))

# ================= patrol app: patrol_route_screen.dart =================
raw, crlf, s = load(F_PAT)
if MARK in s: print(f"{F_PAT}: already patched"); plans.append(None)
else:
    s = rep(s, "  double? _lastPingLng;\n\n  @override\n  void initState() {",
               "  double? _lastPingLng;\n  List<dynamic> _handovers = []; // PHASE18_HANDOVER_APP\n  bool _runEndedShown = false;\n\n  @override\n  void initState() {", 'state')
    s = rep(s, "    await Future.wait([\n      _fetchAssignedRoutes(),\n      _syncTodayVerifiedScansFromServer(),\n    ]);\n",
               "    await Future.wait([\n      _fetchAssignedRoutes(),\n      _syncTodayVerifiedScansFromServer(),\n      _fetchHandovers(),\n    ]);\n", 'wait')
    s = rep(s, "      await http.post(\n        Uri.parse(ApiConfig.sessionPingUrl),",
               "      final http.Response pingRes = await http.post(\n        Uri.parse(ApiConfig.sessionPingUrl),", 'post')
    s = rep(s, "      if (!mounted) return;\n      if (isFinalStop) {\n        _breadcrumbTimer?.cancel();",
               "      if (pingRes.statusCode == 409 && !isFinalStop) {\n        // PHASE18_HANDOVER_APP: the server says this run was ended (taken over by a colleague, closed...)\n        try {\n          final b = jsonDecode(pingRes.body);\n          if (b is Map && b['run_ended'] == true) {\n            await _onRunEnded((b['notice'] ?? 'This route was ended.').toString());\n            return;\n          }\n        } catch (_) {}\n      }\n\n      if (!mounted) return;\n      if (isFinalStop) {\n        _breadcrumbTimer?.cancel();", 'after post')
    methods = """  // PHASE18_HANDOVER_APP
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

"""
    s = rep(s, "  Future<void> _handleScanCheckpoint({\n", methods + "  Future<void> _handleScanCheckpoint({\n", 'methods')
    s = rep(s, "                          if (verifiedCount > 0)\n                            TextButton.icon(",
               "                          if (_activeSessionId != null)\n                            TextButton.icon(\n                              onPressed: _handoverRoute,\n                              icon: const Icon(Icons.swap_horiz,\n                                  size: 14, color: Colors.white70),\n                              label: const Text(\n                                'Hand over',\n                                style: TextStyle(\n                                    color: Colors.white70, fontSize: 12),\n                              ),\n                            ),\n                          if (verifiedCount > 0)\n                            TextButton.icon(", 'button')
    banner = """                for (final h in _handovers)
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

"""
    s = rep(s, "                Expanded(\n                  child: checkpoints.isEmpty", banner + "                Expanded(\n                  child: checkpoints.isEmpty", 'banner')
    plans.append((F_PAT, raw, crlf, s))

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
