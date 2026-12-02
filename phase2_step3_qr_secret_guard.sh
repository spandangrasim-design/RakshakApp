#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 2 / STEP 3 : scanning no longer crashes when the server has no QR_SECRET
#
# CAUSE of "Server error [Cannot read properties of undefined (reading 'sigBytes')]":
#   the dev (preview) server has no QR_SECRET setting. The signature check tried to compute an HMAC with an
#   empty secret, which crashes. (The production server has the secret, so it was never seen there.)
# FIX (backend/src/index.ts, isValidCheckpointSignature only):
#   - with a QR_SECRET: behaviour is exactly as before
#   - without it: skip the HMAC comparisons and accept ONLY the signature stored with the checkpoint in the
#     database (qr_payload), which is the existing fallback. A missing secret can never let a forged QR through.
#   bash phase2_step3_qr_secret_guard.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="backend/src/index.ts"; BK="_phase0_backup/phase2_step3/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup"; exit 0; fi
python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, path, bk = sys.argv[1:4]
s = open(path, encoding='utf-8', newline='').read(); crlf = '\r\n' in s; s = s.replace('\r\n', '\n')
old = """  if (safeEqual(sig, hmac(`${cp.checkpoint_id}|${cp.lat}|${cp.lng}`))) return true
  if (safeEqual(sig, hmac(`${cp.checkpoint_id}|${qrLat}|${qrLng}`))) return true // legacy QR codes printed with other number formatting
"""
new = """  if (qrSecret) { // no secret configured (e.g. a preview server): skip the HMAC and rely on the signature stored in the database below
    if (safeEqual(sig, hmac(`${cp.checkpoint_id}|${cp.lat}|${cp.lng}`))) return true
    if (safeEqual(sig, hmac(`${cp.checkpoint_id}|${qrLat}|${qrLng}`))) return true // legacy QR codes printed with other number formatting
  }
"""
if new in s: print("[skip] already done"); sys.exit(0)
if s.count(old) != 1: print(f"[ERROR] expected 1 match, found {s.count(old)}. NOTHING changed."); sys.exit(2)
print("  will patch: isValidCheckpointSignature")
if mode == "apply":
    s = s.replace(old, new, 1)
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    open(path, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s); print("patched", path)
else: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && echo "NEXT: cd backend && npx tsc --noEmit && cd .. && git add backend/src phase2_step3_qr_secret_guard.sh && git commit -m 'fix(scans): no crash when QR_SECRET is not set' && git push origin HEAD:dev" || true
