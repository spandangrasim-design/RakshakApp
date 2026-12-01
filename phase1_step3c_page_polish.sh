#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 1 / STEP 3C : Geofencing page polish
#   1. After Create / Save the form resets to "New geofence" and the saved fence shows on the map
#      as a normal (green) fence - no more refresh needed.
#   2. Map and address search are limited to Gujarat (search results come only from inside Gujarat).
#   bash phase1_step3c_page_polish.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="frontend/src/pages/GeofencingPage.tsx"; BK="_phase0_backup/phase1_step3c/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup"; exit 0; fi
python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, path, bk = sys.argv[1:4]
s = open(path, encoding='utf-8', newline='').read(); crlf = '\r\n' in s; s = s.replace('\r\n', '\n')
E = [
 ("reset form after save",
  "      const d = await api(form.id ? `/geofences/${form.id}` : '/geofences', { method: form.id ? 'PATCH' : 'POST', body: JSON.stringify(body) });",
  "      await api(form.id ? `/geofences/${form.id}` : '/geofences', { method: form.id ? 'PATCH' : 'POST', body: JSON.stringify(body) });"),
 ("reset form after save (2)",
  "      await load();\n      if (d?.geofence) edit(d.geofence);",
  "      await load();\n      setForm(EMPTY);\n      setHits([]);"),
 ("gujarat constants",
  "const DEFAULT_CENTER: [number, number] = [22.3072, 73.1812];",
  "const DEFAULT_CENTER: [number, number] = [22.3072, 73.1812];\n// Gujarat bounding box: west, south, east, north\nconst GJ = { w: 68.1, s: 20.1, e: 74.5, n: 24.75 };"),
 ("limit map to gujarat",
  "    const m = L.map(mapEl.current).setView(DEFAULT_CENTER, 15);",
  "    const m = L.map(mapEl.current, { minZoom: 7, maxBounds: [[GJ.s - 0.4, GJ.w - 0.4], [GJ.n + 0.4, GJ.e + 0.4]], maxBoundsViscosity: 0.9 }).setView(DEFAULT_CENTER, 15);"),
 ("nominatim gujarat",
  "new URLSearchParams({ format: 'jsonv2', q: text, limit: '6', countrycodes: 'in', 'accept-language': 'en' })",
  "new URLSearchParams({ format: 'jsonv2', q: text, limit: '8', countrycodes: 'in', viewbox: `${GJ.w},${GJ.n},${GJ.e},${GJ.s}`, bounded: '1', addressdetails: '1', 'accept-language': 'en' })"),
 ("nominatim state filter",
  "out = (Array.isArray(j) ? j : []).map(",
  "out = (Array.isArray(j) ? j : []).filter((r: any) => !r.address?.state || r.address.state === 'Gujarat').map("),
 ("photon gujarat",
  "new URLSearchParams({ q: text, limit: '6', lang: 'en' })",
  "new URLSearchParams({ q: text, limit: '8', lang: 'en', bbox: `${GJ.w},${GJ.s},${GJ.e},${GJ.n}` })"),
 ("search placeholder",
  "placeholder=\"Search an address or site name, then press Enter\"",
  "placeholder=\"Search an address or site name in Gujarat, then press Enter\""),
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
[ "$MODE" = apply ] && echo "VERIFY: cd frontend && npm run build && cd ..   |  Undo: bash phase1_step3c_page_polish.sh --undo" || true
