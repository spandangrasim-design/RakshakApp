#!/usr/bin/env bash
# phase9_step1_remove_inert_industry_geofence_flag.sh
# Removes the dead "allow_industry_geofence" switch (old geofence) from the Super Admin feature list
# and from backend/src/rbac.ts. Nothing reads it any more. Dry run by default.
#   bash phase9_step1_remove_inert_industry_geofence_flag.sh            # dry run
#   bash phase9_step1_remove_inert_industry_geofence_flag.sh --apply
#   bash phase9_step1_remove_inert_industry_geofence_flag.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase9_step1"
FILES="backend/src/rbac.ts frontend/src/pages/TenantsPage.tsx"
[ -d backend/src ] && [ -d frontend/src ] || { echo "Run this from the repo root."; exit 1; }
if [ "$MODE" = "--undo" ]; then
  [ -d "$BK" ] || { echo "No backup found."; exit 1; }
  for f in $FILES; do cp "$BK/$(echo $f | tr / _)" "$f"; echo "  restored $f"; done; exit 0
fi
# safety: nothing else may still use the flag
LEFT=$(grep -rln "allow_industry_geofence\|industry_geofence" backend/src frontend/src rakshak_*/lib 2>/dev/null | grep -v "backend/src/rbac.ts\|frontend/src/pages/TenantsPage.tsx" || true)
[ -z "$LEFT" ] || { echo "STOP: other files still use the old flag: $LEFT"; exit 1; }
python3 - "$MODE" "$BK" $FILES <<'PY'
import sys,os,re
mode,bk=sys.argv[1],sys.argv[2]; files=sys.argv[3:]
for f in files:
    s=open(f).read(); o=s
    lines=s.split("\n"); out=[]
    for ln in lines:
        st=ln.strip()
        if re.match(r"^(allow_industry_geofence: boolean|allow_industry_geofence: t\(p\.enabled\) && t\(p\.allow_industry_geofence\),|industry_geofence: tf\.module_patrol\.allow_industry_geofence,)", st): continue
        if "module_patrol.allow_industry_geofence'" in st and st.startswith("{ path:"): continue
        out.append(ln)
    s="\n".join(out)
    s=re.sub(r"allow_industry_geofence: (?:true|false), ","",s)
    n=o.count("industry_geofence")-s.count("industry_geofence")
    if s==o: print("  [skip] %s (already clean)"%f); continue
    print("  [ok]   %s: removed %d mention(s)"%(f,n))
    if mode=="--apply":
        os.makedirs(bk,exist_ok=True); open(os.path.join(bk,f.replace("/","_")),"w").write(o); open(f,"w").write(s)
PY
if grep -rn "industry_geofence" backend/src frontend/src | grep -q .; then
  [ "$MODE" = "--apply" ] && { echo "STILL FOUND:"; grep -rn "industry_geofence" backend/src frontend/src; exit 1; }
fi
[ "$MODE" = "--apply" ] && cat <<M

Done. Next:
  git add -A backend/src frontend/src phase9_step1_remove_inert_industry_geofence_flag.sh
  git commit -m "chore: remove the unused industry geofence switch"
  git push origin HEAD:dev
M
[ "$MODE" = "dry" ] && echo "(dry run - nothing changed. Add --apply to do it.)"
exit 0
