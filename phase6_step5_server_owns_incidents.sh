#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 6 / STEP 5 : PERMANENT FIX - the SERVER decides when an incident ends (replaces the phone-memory approach)
#   Why: "came back inside" depended on the phone REMEMBERING it had been outside (logout wipes phone data, an app can be
#   closed or killed, a phone can be changed). Any memory on the phone can be lost, so it can never be reliable.
#   Now:
#     SERVER (routes.ts): when an app reports that the guard is verified INSIDE the zone, the server looks at that guard's
#       latest recorded zone event. If it was an "outside" event (within 24 h) it stores ONE "Came back inside" event.
#       Nothing depends on what the phone remembers, and a duplicate can never be stored.
#     APPS (both geofence_core.dart): a simple hello - when the app opens, resumes or logs in and the guard is inside, it
#       sends HELLO (at most once a minute). Live returns still send ENTER. The "was outside" note on the phone
#       (steps 3 and 4) is REMOVED.
#   Needs phase6_step3 applied (step 4's app change, if applied, is removed by this step; its map-window change stays).
#   No database change.   bash phase6_step5_server_owns_incidents.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="backend/src/geofence/routes.ts rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase6_step5"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
grep -q "_trackZone" rakshak_mobile/lib/geofence/geofence_core.dart || { echo "ERROR: apply phase6_step2/3 first."; exit 1; }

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
def drop(s, olds, new, label):
    # remove an old piece (any of several exact forms); fine if it is already gone
    for o in olds:
        if s.count(o) == 1: print(f"  [ok] {label}"); return s.replace(o, new, 1)
    print(f"  [skip] {label} (not present)"); return s

# ---------------- backend
p = "backend/src/geofence/routes.ts"; print(p); crlf, s = load(p)
HELPER = """// The SERVER decides when an incident ends: when a guard is verified INSIDE the zone and their latest zone event is an
// "outside" one (last 24 h), store ONE "came back inside". Nothing depends on what the phone remembers (logout, app closed,
// phone data cleared) and a duplicate can never be stored.
async function closeOpenIncident(sb: any, a: any, fix: any, build: string | undefined) {
  const since = new Date(Date.now() - 24 * 3600_000).toISOString()
  const q = await sb.from('geofence_events').select('id, op').eq('tenant_id', a.tenant_id).eq('guard_id', a.guard_id)
    .gte('created_at', since).or('decision.in.(BLOCK,AUDIT_BLOCK),op.eq.app/zone-enter').order('created_at', { ascending: false }).limit(1)
  const last = q?.data?.[0]
  if (q?.error || !last || last.op === 'app/zone-enter') return
  const row: any = {
    tenant_id: a.tenant_id, guard_id: a.guard_id, op: 'app/zone-enter', decision: 'ALLOW', code: null, fence_id: null,
    distance_m: null, accuracy_m: fix?.accuracy_m ?? null, is_mocked: false, app_build: String(build || '').slice(0, 40) || null,
    lat: fix?.lat ?? null, lng: fix?.lng ?? null,
  }
  let r: any = await sb.from('geofence_events').insert([row])
  if (r?.error && /\\b(lat|lng)\\b/.test(String(r.error.message || ''))) { delete row.lat; delete row.lng; r = await sb.from('geofence_events').insert([row]) }
  if (r?.error) console.error('geofence close incident:', r.error.message)
}
"""
s = once(s, "ENTER: 'app/zone-enter' }\n", "ENTER: 'app/zone-enter' }\n" + HELPER, "server-side 'came back inside'")
s = once(s, "      const op = REPORT_OPS[String(body?.kind || '').toUpperCase()] || 'app/zone-still'\n      const r = await geofenceDecide(c, getSupabase(c.env), a, fix, op)\n      return c.json({ success: true, inside: r.decision.allowed === true })\n",
"      const kind = String(body?.kind || '').toUpperCase()\n      // ENTER / HELLO only say \"I am inside\": the server verifies it itself and records the return (below), nothing else.\n      const op = kind === 'ENTER' || kind === 'HELLO' ? 'app/zone-still' : (REPORT_OPS[kind] || 'app/zone-still')\n      const sb = getSupabase(c.env)\n      const r = await geofenceDecide(c, sb, a, fix, op)\n      const inside = r.decision.allowed === true\n      if (inside && r.mode && fix && a.guard_id && (kind === 'ENTER' || kind === 'HELLO' || kind === 'STILL' || kind === '')) {\n        await closeOpenIncident(sb, a, fix, c.req?.header?.('X-App-Build'))\n      }\n      return c.json({ success: true, inside })\n",
  "report handler closes the incident")
if apply and not bad: save(p, s, crlf)

# ---------------- apps
for app in ("rakshak_mobile", "rakshak_field"):
    p = f"{app}/lib/geofence/geofence_core.dart"; print("\n" + p); crlf, s = load(p)
    s = drop(s, ["  bool _wasOutside = false; // remembered on the phone, so \"came back inside\" is still sent after logout / app closed\n  static const String _outsideKey = 'geofence_was_outside_v1';\n\n  void _markOutside(bool v) {\n    if (_wasOutside == v) return;\n    _wasOutside = v;\n    unawaited(() async {\n      try {\n        final prefs = await SharedPreferences.getInstance();\n        await prefs.setBool(_outsideKey, v);\n      } catch (_) {}\n    }());\n  }\n"],
             "  int _lastHelloMs = 0;\n", "remove the phone-memory note")
    s = drop(s, ["      _wasOutside = prefs.getBool(_outsideKey) ?? false;\n", "      _wasOutside = prefs.getBool(_outsideKey) ?? _wasOutside; // logout wipes saved data; the in-memory note survives\n"], "", "remove loading it")
    s = drop(s, ["        _markOutside(true);\n"], "", "remove saving it (outside)")
    s = once(s, "      if (prev == 'outside' || (prev == 'unknown' && _wasOutside)) unawaited(_sendReport(fix, 'ENTER'));\n      _markOutside(false);\n      _modeReported = null;",
"      // Live return: say so at once. First look after opening / resuming / logging in: say \"hello, I am inside\" - the SERVER\n      // closes any open incident itself, so this also works after logout or a closed app.\n      if (prev == 'outside') {\n        unawaited(_sendReport(fix, 'ENTER'));\n      } else if (prev == 'unknown' && t - _lastHelloMs > 60000) {\n        _lastHelloMs = t;\n        unawaited(_sendReport(fix, 'HELLO'));\n      }\n      _modeReported = null;", "send HELLO when inside")
    s = once(s, "    _lastReportMs = 0; // the next login outside the zone is always reported\n", "    _lastReportMs = 0; // the next login outside the zone is always reported\n    _lastHelloMs = 0;\n", "logout resets hello timer")
    if "_wasOutside" in s or "_markOutside" in s: print("  [ERROR] leftover phone-memory code"); bad = True
    if apply and not bad: save(p, s, crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  cd backend && npx tsc --noEmit && cd ..
  git add backend/src rakshak_mobile rakshak_field phase6_step5_server_owns_incidents.sh
  git commit -m "fix(geofence): server closes incidents (came back inside); apps say hello instead of remembering"
  git push origin HEAD:dev
MSG
