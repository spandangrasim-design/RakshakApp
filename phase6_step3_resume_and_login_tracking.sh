#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 6 / STEP 3 : alerts that were missed when the app is minimised/resumed or after logout/login
#   BUG 1 (resume): coming back to the app within 2 min of the last report was ignored, so a Trial -> Block change that
#          happened while the app was in the background produced no alert.  Now a changed mode is always reported (MODE).
#   BUG 2 (logout/login): logging in again within 2 min of the last report was ignored.  Logout now resets that timer,
#          so logging in outside the zone always records "Opened the app outside the zone".
#   BUG 3 (came back while logged out / app closed): the "came back inside" event was only sent if the app had seen the
#          guard go outside in the SAME session.  The phone now remembers "was outside" and sends "came back inside"
#          as soon as the app opens (or resumes) inside the zone - so the incident closes.
#   Both geofence_core.dart files (identical edits). No backend / database / web change.
#   bash phase6_step3_resume_and_login_tracking.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase6_step3"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
grep -q "_trackZone" rakshak_mobile/lib/geofence/geofence_core.dart || { echo "ERROR: apply phase6_step2_incidents_and_tracking.sh first."; exit 1; }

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

for app in ("rakshak_mobile", "rakshak_field"):
    p = f"{app}/lib/geofence/geofence_core.dart"; print(p); crlf, s = load(p)

    s = once(s, "  String? _modeReported;\n  int _lastReportMs = 0;\n",
"  String? _modeReported;\n  int _lastReportMs = 0;\n  bool _wasOutside = false; // remembered on the phone, so \"came back inside\" is still sent after logout / app closed\n  static const String _outsideKey = 'geofence_was_outside_v1';\n\n  void _markOutside(bool v) {\n    if (_wasOutside == v) return;\n    _wasOutside = v;\n    unawaited(() async {\n      try {\n        final prefs = await SharedPreferences.getInstance();\n        await prefs.setBool(_outsideKey, v);\n      } catch (_) {}\n    }());\n  }\n",
      "remember 'was outside' on the phone")

    s = once(s, "      final s = prefs.getString(_prefsKey);\n      if (s == null || s.isEmpty) return;",
"      _wasOutside = prefs.getBool(_outsideKey) ?? false;\n      final s = prefs.getString(_prefsKey);\n      if (s == null || s.isEmpty) return;",
      "load 'was outside' at start")

    s = once(s, "      if (first && prev == 'unknown' && t - _lastReportMs < 120000) {\n        _modeReported = p.mode; // the app only came back to the front a moment after the last report\n        return;\n      }\n      final modeChanged = !first && _modeReported != null && _modeReported != p.mode;\n",
"      // The app only came back to the front a moment after the last report: nothing new, UNLESS the mode changed meanwhile.\n      final recent = first && prev == 'unknown' && t - _lastReportMs < 120000;\n      if (recent && _modeReported == p.mode) return;\n      final modeChanged = (!first || recent) && _modeReported != null && _modeReported != p.mode;\n",
      "a mode change is never swallowed")

    s = once(s, "        _modeReported = p.mode;\n        _lastReportMs = t;\n        unawaited(_sendReport(fix, first ? (prev == 'inside' ? 'EXIT' : 'OPEN') : (modeChanged ? 'MODE' : 'STILL')));",
"        _modeReported = p.mode;\n        _lastReportMs = t;\n        _markOutside(true);\n        unawaited(_sendReport(fix, modeChanged ? 'MODE' : (first ? (prev == 'inside' ? 'EXIT' : 'OPEN') : 'STILL')));",
      "report MODE first, remember outside")

    s = once(s, "      if (prev == 'outside') unawaited(_sendReport(fix, 'ENTER'));\n      _modeReported = null;",
"      if (prev == 'outside' || (prev == 'unknown' && _wasOutside)) unawaited(_sendReport(fix, 'ENTER'));\n      _markOutside(false);\n      _modeReported = null;",
      "send 'came back inside' even after logout / app closed")

    s = once(s, "    _zoneState = 'unknown';\n    _modeReported = null;\n    lock.value = null;\n    WidgetsBinding.instance.removeObserver(this);",
"    _zoneState = 'unknown';\n    _modeReported = null;\n    _lastReportMs = 0; // the next login outside the zone is always reported\n    lock.value = null;\n    WidgetsBinding.instance.removeObserver(this);",
      "logout resets the report timer")
    if apply and not bad: save(p, s, crlf)
    print()
if bad: print("[ERROR] pattern mismatch - nothing changed; send me the message above."); sys.exit(2)
if not apply: print("DRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  git add rakshak_mobile rakshak_field phase6_step3_resume_and_login_tracking.sh
  git commit -m "fix(geofence): report mode change on resume, login outside, and 'came back' after logout"
  git push origin HEAD:dev
MSG
