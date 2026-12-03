#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 6 / STEP 1 : "outside the zone" reports from the apps (shows on Geofence alerts)
#   Until now an incident only appeared when the guard TRIED to do something (scan, start route ...).
#   Now each app also reports by itself when the phone is outside the zone (also "no GPS" and "fake GPS"):
#     - guard opens the app / returns to it while outside  -> report
#     - app locks itself (Block mode)                       -> report  (before: nothing reached the server)
#     - still outside                                       -> at most one report every 5 minutes
#     - back inside, then outside again                     -> new report at once
#   The SERVER decides Blocked / Trial / nothing (it re-checks the position with its own rules, the app only
#   sends where the phone is). Reports never block or slow the app: if sending fails it is simply retried.
#   Files: backend enforce.ts + routes.ts (new POST /api/v1/geofence/report), both geofence_core.dart,
#          alerts page label "Was in the app outside the zone".
#   bash phase6_step1_location_reports.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="backend/src/geofence/enforce.ts backend/src/geofence/routes.ts rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart frontend/src/pages/GeofenceAlertsPage.tsx"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase6_step1"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
grep -q "_updateZone" rakshak_field/lib/geofence/geofence_core.dart || { echo "ERROR: apply phase4_step1_zone_chip_success.sh first."; exit 1; }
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

p = "backend/src/geofence/enforce.ts"; print(p); crlf, s = load(p)
s = once(s, "const NO_ALLOW_LOG = /\\/session\\/ping$/ // pings are frequent; only record their blocks", "const NO_ALLOW_LOG = /(\\/session\\/ping|^app\\/location)$/ // pings and app location reports are frequent; only record their blocks", "app/location is stored only when outside")
if apply and not bad: save(p, s, crlf)

p = "backend/src/geofence/routes.ts"; print("\n" + p); crlf, s = load(p)
s = once(s, "import { isLevel1Enabled, loadPolicy, GeofenceUnavailable, analyzePolygon, type LatLng } from './policy'\n", "import { isLevel1Enabled, loadPolicy, GeofenceUnavailable, analyzePolygon, type LatLng } from './policy'\nimport { geofenceDecide, fixFromBody } from './enforce'\n", "import")
s = once(s, "  // ---- policy for the mobile apps (any signed-in user of the tenant) -------------------\n", """  // ---- the apps report where they are when OUTSIDE the zone (so Block-mode locks and "app opened outside" are seen) ----
  // The server re-checks the position with its own rules; the app only says where the phone is. Never fails the app.
  app.post('/api/v1/geofence/report', async (c: any) => {
    try {
      const a = c.get('auth')
      const fix = fixFromBody(await c.req.json().catch(() => null)) // null = the app had no GPS: recorded as "No GPS signal"
      const r = await geofenceDecide(c, getSupabase(c.env), a, fix, 'app/location')
      return c.json({ success: true, inside: r.decision.allowed === true })
    } catch (e: any) {
      if (!(e instanceof GeofenceUnavailable)) console.error('geofence report:', e?.message || e)
      return c.json({ success: true, recorded: false })
    }
  })

  // ---- policy for the mobile apps (any signed-in user of the tenant) -------------------
""", "POST /geofence/report")
if apply and not bad: save(p, s, crlf)

for app in ("rakshak_mobile", "rakshak_field"):
    p = f"{app}/lib/geofence/geofence_core.dart"; print("\n" + p); crlf, s = load(p)
    s = once(s, "  void _updateZone() {\n", """  int _lastReportMs = 0;

  /// Tells the server when the phone is outside the zone / has no GPS / uses a fake location, so the admin sees it
  /// even when the app locks itself. At most one report per 5 minutes; a new one at once after coming back inside.
  void _reportIfOutside() {
    final p = _policy;
    if (!_started || p == null || !p.enforced) return;
    final pos = _last;
    Position? fix;
    bool bad;
    if (_gpsProblem) {
      bad = true;
    } else if (pos == null) {
      return;
    } else if (pos.isMocked) {
      bad = true;
      fix = pos;
    } else if (pos.accuracy > 100) {
      return;
    } else {
      bad = distanceOutsideAllZones(p, pos.latitude, pos.longitude, pos.accuracy) != null;
      fix = pos;
    }
    if (!bad) {
      _lastReportMs = 0;
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastReportMs < 300000) return;
    _lastReportMs = now;
    unawaited(_sendReport(fix));
  }

  Future<void> _sendReport(Position? pos) async {
    final tokenProvider = _token;
    if (tokenProvider == null) return;
    try {
      final token = await tokenProvider();
      if (token == null || token.isEmpty) return;
      final res = await http
          .post(
            Uri.parse('$_apiBase/geofence/report'),
            headers: {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'},
            body: jsonEncode(pos == null
                ? <String, dynamic>{}
                : {'lat': pos.latitude, 'lng': pos.longitude, 'accuracy': pos.accuracy, 'is_mocked': pos.isMocked}),
          )
          .timeout(const Duration(seconds: 10));
      if (res.statusCode >= 500) throw Exception('server');
    } catch (_) {
      // offline or server busy: try again in about 30 seconds
      _lastReportMs = DateTime.now().millisecondsSinceEpoch - 270000;
    }
  }

  void _updateZone() {
""", "report method")
    s = once(s, "  void _reevaluate() {\n    _updateZone();\n", "  void _reevaluate() {\n    _updateZone();\n    _reportIfOutside();\n", "call it on every evaluation")
    if apply and not bad: save(p, s, crlf)

p = "frontend/src/pages/GeofenceAlertsPage.tsx"; print("\n" + p); crlf, s = load(p)
s = once(s, "const opLabel = (op: string) => {\n", "const opLabel = (op: string) => {\n  if (/app\\/location/i.test(op)) return 'Was in the app outside the zone';\n", "friendly label")
if apply and not bad: save(p, s, crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing more changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  cd backend && npx tsc --noEmit && cd ../frontend && npx tsc --noEmit && cd ..
  git add backend/src frontend/src rakshak_mobile rakshak_field phase6_step1_location_reports.sh
  git commit -m "feat(geofence): apps report when outside the zone (lock / app open) to the alerts page"
  git push origin HEAD:dev
MSG
