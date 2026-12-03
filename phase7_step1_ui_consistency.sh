#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 7 / STEP 1 : one look for both apps (colours, text size, touch targets)
#   * theme (identical file in both apps): adds a few missing shades to AppColors and sets comfortable touch sizes
#     (icon buttons and text buttons are at least 48x48; the tap area is never shrunk).
#   * every screen/widget: hand-typed colours (Color(0xFF...) and Colors.grey.shade700, Colors.green, Colors.red ...)
#     are switched to the shared AppColors names, so the same meaning always has the same colour in both apps.
#       blue/navy -> brand / brandDark   grey/slate -> ink / inkSoft / inkMid / inkMute / line / lineStrong / surfaceAlt
#       green -> ok / okSoft / okDark    red/rose -> danger / dangerSoft / dangerDark    orange/amber -> warn / warnSoft / warnDark
#   * text smaller than 12 is raised to 12 (12.5 -> 13) so nothing is hard to read outdoors.
#   * the small "View All" button on the home screen gets a proper 48 dp touch area.
#   NOT touched: camera / QR scanner screens (they sit on a black camera view), the work-zone lock page, ui_kit, theme logic.
#   Look changes are small (same meaning, one shade), logic does not change. Test it on the dev APK first.
#   bash phase7_step1_ui_consistency.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
for a in rakshak_mobile rakshak_field; do [ -f "$a/lib/theme/app_theme.dart" ] || { echo "ERROR: run from the repo root ($a/lib/theme/app_theme.dart not found)."; exit 1; }; done
BK="_phase0_backup/phase7_step1"
if [ "$MODE" = undo ]; then
  [ -d "$BK" ] || { echo "nothing to undo"; exit 0; }
  (cd "$BK" && find . -type f -name "*.dart" | while read -r f; do cp "$f" "../../$f" && echo "restored $f"; done); exit 0
fi

python3 - "$MODE" "$BK" <<'PY'
import sys, os, re, shutil
mode, bk = sys.argv[1:3]; apply = mode == "apply"; bad = False
def load(p):
    s = open(p, encoding='utf-8', newline='').read(); return ('\r\n' in s), s.replace('\r\n', '\n')
def save(p, s, crlf):
    dst = os.path.join(bk, p)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if not os.path.exists(dst): shutil.copy2(p, dst)
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)

# ---------------------------------------------------------------- 1. theme
NEW_TOKENS = """  static const surfaceAlt = Color(0xFFF1F5F9);
  static const lineStrong = Color(0xFFCBD5E1);
  static const inkMid = Color(0xFF64748B);
  static const okDark = Color(0xFF047857);
  static const dangerDark = Color(0xFFB91C1C);
  static const warnDark = Color(0xFF92400E);
"""
TAP = """      // Touch targets: never shrunk, icon and text buttons are at least 48 x 48.
      materialTapTargetSize: MaterialTapTargetSize.padded,
      iconButtonTheme: IconButtonThemeData(style: IconButton.styleFrom(minimumSize: const Size(48, 48))),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 48),
          foregroundColor: AppColors.brand,
          textStyle: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ),
"""
for app in ("rakshak_mobile", "rakshak_field"):
    p = f"{app}/lib/theme/app_theme.dart"; print(p); crlf, s = load(p)
    if "surfaceAlt" in s: print("  [skip] colour shades (already done)")
    elif s.count("  static const dangerSoft = Color(0xFFFFF1F2);\n") == 1:
        s = s.replace("  static const dangerSoft = Color(0xFFFFF1F2);\n", "  static const dangerSoft = Color(0xFFFFF1F2);\n" + NEW_TOKENS, 1); print("  [ok] colour shades added")
    else: print("  [ERROR] could not find AppColors.dangerSoft"); bad = True
    if "iconButtonTheme" in s: print("  [skip] touch sizes (already done)")
    elif s.count("      visualDensity: VisualDensity.standard,\n") == 1:
        s = s.replace("      visualDensity: VisualDensity.standard,\n", "      visualDensity: VisualDensity.standard,\n" + TAP, 1); print("  [ok] touch sizes added")
    else: print("  [ERROR] could not find visualDensity line"); bad = True
    if apply and not bad: save(p, s, crlf)

# ---------------------------------------------------------------- 2. colours + text size in screens / widgets
HEX = {
 '1E3A8A':'brandDark','1E40AF':'brandDark','2563EB':'brand','DBEAFE':'brandSoft','BFDBFE':'brandSoft',
 '0F172A':'ink','1E293B':'ink','334155':'inkSoft','475569':'inkSoft','64748B':'inkMid','94A3B8':'inkMute',
 'E2E8F0':'line','CBD5E1':'lineStrong','F8FAFC':'bg','F1F5F9':'surfaceAlt',
 '059669':'ok','10B981':'ok','0D9488':'ok','047857':'okDark','065F46':'okDark','15803D':'okDark','DCFCE7':'okSoft','ECFDF5':'okSoft',
 'DC2626':'danger','EF4444':'danger','F87171':'danger','E11D48':'danger','B91C1C':'dangerDark','FEE2E2':'dangerSoft','FEF2F2':'dangerSoft','FFF1F2':'dangerSoft',
 'D97706':'warn','EA580C':'warn','92400E':'warnDark','78350F':'warnDark','FDE68A':'warnSoft','FEF3C7':'warnSoft','FFFBEB':'warnSoft',
}
def shades(m): return m
GREY  = {50:'surfaceAlt',100:'surfaceAlt',200:'line',300:'lineStrong',400:'inkMute',500:'inkMute',600:'inkSoft',700:'inkSoft',800:'ink',900:'ink'}
GREEN = {50:'okSoft',100:'okSoft',200:'okSoft',300:'ok',400:'ok',500:'ok',600:'ok',700:'ok',800:'okDark',900:'okDark'}
RED   = {50:'dangerSoft',100:'dangerSoft',200:'dangerSoft',300:'danger',400:'danger',500:'danger',600:'danger',700:'danger',800:'dangerDark',900:'dangerDark'}
WARN  = {50:'warnSoft',100:'warnSoft',200:'warnSoft',300:'warn',400:'warn',500:'warn',600:'warn',700:'warn',800:'warnDark',900:'warnDark'}
BLUE  = {50:'brandSoft',100:'brandSoft',200:'brandSoft',300:'brand',400:'brand',500:'brand',600:'brand',700:'brand',800:'brandDark',900:'brandDark'}
BGREY = {50:'surfaceAlt',100:'line',200:'line',300:'lineStrong',400:'inkMute',500:'inkMute',600:'inkSoft',700:'inkSoft',800:'ink',900:'ink'}
FAMILY = {'grey':(GREY,'inkMute'),'gray':(GREY,'inkMute'),'green':(GREEN,'ok'),'red':(RED,'danger'),'orange':(WARN,'warn'),'amber':(WARN,'warn'),'yellow':(WARN,'warn'),
          'blue':(BLUE,'brand'),'blueAccent':(BLUE,'brand'),'blueGrey':(BGREY,'inkSoft'),'purple':(BLUE,'brand'),'indigo':(BLUE,'brand')}
SKIP = {'locked_camera_screen.dart','camera_capture_screen.dart','qr_scanner_screen.dart','scanner_screen.dart','geofence_lock_screen.dart','ui_kit.dart','responsive.dart','app_theme.dart'}

re_hex = re.compile(r'(?:const\s+)?Color\(0xFF([0-9A-Fa-f]{6})\)')
re_mat = re.compile(r'Colors\.(grey|gray|green|red|orange|amber|yellow|blueGrey|blueAccent|blue|purple|indigo)(?![A-Za-z])(?:\.shade(\d{2,3})|\[(\d{2,3})\])?')
re_fs  = re.compile(r'fontSize: (9|10|11|12\.5)(?![0-9.])')

def conv_hex(m):
    t = HEX.get(m.group(1).upper())
    return f"AppColors.{t}" if t else m.group(0)
def conv_mat(m):
    fam, sh1, sh2 = m.group(1), m.group(2), m.group(3)
    table, default = FAMILY[fam]
    sh = sh1 or sh2
    return f"AppColors.{table.get(int(sh), default) if sh else default}"
def conv_fs(m): return "fontSize: 13" if m.group(1) == "12.5" else "fontSize: 12"

total = 0
for app in ("rakshak_mobile", "rakshak_field"):
    for sub in ("screens", "widgets"):
        d = f"{app}/lib/{sub}"
        if not os.path.isdir(d): continue
        for fn in sorted(os.listdir(d)):
            if not fn.endswith(".dart") or fn in SKIP: continue
            p = f"{d}/{fn}"; crlf, s = load(p); orig = s
            s = re_hex.sub(conv_hex, s); s = re_mat.sub(conv_mat, s); s = re_fs.sub(conv_fs, s)
            # the home-screen "View All" button: real touch area
            s = s.replace("                minimumSize: Size.zero,\n                tapTargetSize: MaterialTapTargetSize.shrinkWrap,\n", "                minimumSize: const Size(48, 48),\n")
            if s == orig: continue
            if "AppColors." in s and "app_theme.dart" not in s:
                # add the import after the last existing import line
                lines = s.split("\n"); last = max((i for i, l in enumerate(lines) if l.startswith("import ")), default=-1)
                lines.insert(last + 1, "import '../theme/app_theme.dart';"); s = "\n".join(lines)
            n = len(re_hex.findall(orig)) + len(re_mat.findall(orig)) + len(re_fs.findall(orig))
            total += 1; print(f"  [ok] {p}  ({n} changes)")
            if apply: save(p, s, crlf)
print(f"\n{total} file(s) updated." if total else "\nNothing left to change (already done).")
if bad: print("\n[ERROR] pattern mismatch - nothing was changed; send me the message above."); sys.exit(2)
if not apply: print("DRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  git add rakshak_mobile rakshak_field phase7_step1_ui_consistency.sh
  git commit -m "style(apps): one colour set, minimum text size and touch targets in both apps"
  git push origin HEAD:dev
  -> wait for the GitHub "Test APK (dev)" run (it runs flutter analyze), then compare both apps on the phone.
MSG
