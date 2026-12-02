#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 2 / STEP 2 : a good scan can no longer fail because of the route auto-complete step
#
# PROBLEM: the field app showed "Server error" after a scan; 3 patrol runs stayed ACTIVE. The only part of
#          POST /scans that was switched on recently is "auto-complete the route on the last checkpoint".
# FIX (backend/src/index.ts, POST /api/v1/scans only):
#   1. The auto-complete step is wrapped in its own try/catch. The scan is ALREADY saved at that point, so if this
#      optional step fails the guard still gets success (and the error is written to the Worker log).
#   2. On the dev/preview server ONLY (never production) the response now also carries the real reason:
#        - a failed auto-complete adds  "auto_complete_error": "..."  to the JSON
#        - any other 500 shows  "Server error [real reason]"  in the app, so we can see what broke without logs.
#   bash phase2_step2_scan_resilience.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="backend/src/index.ts"; BK="_phase0_backup/phase2_step2/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup"; exit 0; fi
python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, path, bk = sys.argv[1:4]
s = open(path, encoding='utf-8', newline='').read(); crlf = '\r\n' in s; s = s.replace('\r\n', '\n')
E = [
 ("wrap auto-complete (start)",
  "    let routeCompleted = false;\n    if (cp.round_id) {\n      const rb = await computeRouteBoard(",
  "    let routeCompleted = false;\n    let autoCompleteError: string | null = null;\n    try {\n    if (cp.round_id) {\n      const rb = await computeRouteBoard("),
 ("wrap auto-complete (end) + dev-only details",
  "    return c.json({ success: true, verification: data, route_completed: routeCompleted });\n\n  } catch (error) {\n    if (error instanceof z.ZodError) {\n      return c.json({ success: false, message: 'Invalid data format' }, 400);\n    }\n    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);\n  }\n});",
  "    } catch (acErr: any) {\n"
  "      // The scan is ALREADY saved. A problem in this optional extra step must not turn a good scan into an error.\n"
  "      autoCompleteError = String(acErr?.message || acErr?.code || JSON.stringify(acErr) || 'unknown').slice(0, 300);\n"
  "      console.error('route auto-complete failed (scan was saved):', autoCompleteError);\n"
  "    }\n"
  "    const showDetail = (c.env as any).ENVIRONMENT !== 'production';\n"
  "    return c.json({ success: true, verification: data, route_completed: routeCompleted, ...(autoCompleteError && showDetail ? { auto_complete_error: autoCompleteError } : {}) });\n\n"
  "  } catch (error: any) {\n"
  "    if (error instanceof z.ZodError) {\n      return c.json({ success: false, message: 'Invalid data format' }, 400);\n    }\n"
  "    const detail = String(error?.message || error?.code || (typeof error === 'string' ? error : '') || '').slice(0, 200);\n"
  "    const showDetail = (c.env as any).ENVIRONMENT !== 'production';\n"
  "    return c.json({ success: false, message: errMsg(error, 'Server error') + (showDetail && detail ? ` [${detail}]` : '') }, 500);\n  }\n});"),
]
todo = []
for n, a, b in E:
    if b in s: print("[skip]", n); continue
    if s.count(a) != 1: print(f"[ERROR] {n}: expected 1 match, found {s.count(a)}. NOTHING changed."); sys.exit(2)
    todo.append((n, a, b))
for n, a, b in todo: s = s.replace(a, b, 1); print("  will patch:", n)
if mode == "apply" and todo:
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    open(path, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s); print("patched", path)
elif mode != "apply": print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && echo "VERIFY: cd backend && npx tsc --noEmit && cd ..    then: git add backend/src phase2_step2_scan_resilience.sh && git commit -m 'fix(scans): auto-complete failure cannot fail a saved scan; dev-only error details' && git push origin HEAD:dev" || true
