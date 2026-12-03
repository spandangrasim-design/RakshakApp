#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 3 / STEP 3 : App 1 login keyboard + same watermark as the Field app
#   1. App 1 login: the "Employee code" keyboard no longer forces CAPITALS (login_screen.dart)
#   2. Server login (backend/src/index.ts): tries the exact code first, then a case-insensitive match,
#      so "g-101" finds "G-101" (without this, a normal keyboard would lock guards out). Passwords stay case-sensitive.
#   3. App 1 photo watermark now also prints guard name, industry and checkpoint name (as in the Field app).
#      Needs phase3_step2_photos_camera.sh to be applied first (it is).
#   bash phase3_step3_login_and_stamp_names.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="rakshak_mobile/lib/screens/login_screen.dart rakshak_mobile/lib/screens/locked_camera_screen.dart rakshak_mobile/lib/screens/patrol_route_screen.dart backend/src/index.ts"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase3_step3"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
grep -q "photo_stamp.dart" rakshak_mobile/lib/screens/locked_camera_screen.dart || { echo "ERROR: apply phase3_step2_photos_camera.sh first."; exit 1; }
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

p = "rakshak_mobile/lib/screens/login_screen.dart"; print(p); crlf, s = load(p)
s = once(s, "textCapitalization: TextCapitalization.characters,", "textCapitalization: TextCapitalization.none,", "normal keyboard")
if apply and not bad: save(p, s, crlf)

p = "backend/src/index.ts"; print("\n" + p); crlf, s = load(p)
s = once(s, """    const { data: guard } = await supabase.from('guards').select('*').eq('employee_code', employee_code).maybeSingle()
    // Always run a hash""", """    let { data: guard } = await supabase.from('guards').select('*').eq('employee_code', employee_code).maybeSingle()
    if (!guard) {
      // Not found exactly: allow a different letter case ("g-101" for "G-101"). Wildcard characters are escaped.
      const like = employee_code.trim().replace(/[\\\\%_]/g, (ch) => '\\\\' + ch)
      const { data: ci } = await supabase.from('guards').select('*').ilike('employee_code', like).limit(2)
      if (ci && ci.length === 1) guard = ci[0] // two codes that differ only by case: stay ambiguous, refuse
    }
    // Always run a hash""", "case-insensitive employee code lookup")
if apply and not bad: save(p, s, crlf)

p = "rakshak_mobile/lib/screens/locked_camera_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "  final String signature;\n\n  const LockedCameraScreen({", "  final String signature;\n  final String? checkpointName;\n\n  const LockedCameraScreen({", "checkpointName field")
s = once(s, "    required this.signature,\n  });", "    required this.signature,\n    this.checkpointName,\n  });", "checkpointName constructor")
s = once(s, "  String? _cameraError;\n", "  String? _cameraError;\n  String _guardName = '';\n  String _industry = '';\n", "guard/industry fields")
s = once(s, "  Future<void> _initializeHardware() async {\n", """  Future<void> _initializeHardware() async {
    try {
      final sp = await SharedPreferences.getInstance();
      _guardName = sp.getString('guard_name') ?? '';
      _industry = sp.getString('tenant_name') ?? '';
    } catch (_) {}
""", "load guard name + industry")
s = once(s, "      'RAKSHAK  |  $stepLabel',\n", """      'RAKSHAK  |  $stepLabel',
      if (_guardName.isNotEmpty || _industry.isNotEmpty) '$_guardName  |  $_industry',
      if ((widget.checkpointName ?? '').isNotEmpty) 'Checkpoint: ${widget.checkpointName}',
""", "watermark names")
if apply and not bad: save(p, s, crlf)

p = "rakshak_mobile/lib/screens/patrol_route_screen.dart"; print("\n" + p); crlf, s = load(p)
s = once(s, "          checkpointId: expectedCheckpointId,\n          expectedLat: expectedLat,", "          checkpointId: expectedCheckpointId,\n          checkpointName: checkpointName,\n          expectedLat: expectedLat,", "pass checkpoint name")
if apply and not bad: save(p, s, crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing more changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
if [ "$MODE" = apply ]; then cat <<'MSG'

NEXT:
  cd backend && npx tsc --noEmit && cd ..
  git add backend/src rakshak_mobile phase3_step3_login_and_stamp_names.sh
  git commit -m "feat(app1): normal login keyboard (case-insensitive employee code), watermark with names"
  git push origin HEAD:dev
MSG
fi
