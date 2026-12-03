#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - HOTFIX : old printed QR codes after the QR_SECRET rotation (per-industry, Super-Admin controlled)
#   PROBLEM: QR_SECRET was rotated, so every QR printed with the old secret now says "Invalid or forged QR Code".
#   FIX: a per-industry grace window, managed only by the Super Admin (Industries -> Security -> "Old QR codes"):
#     * Super Admin turns it on for ONE industry for N days (7 / 30 / 90) and can turn it off any time. It ends by itself.
#     * While it is on, that industry's OLD QR codes are accepted:
#         - if the old secret is added in Cloudflare as  QR_SECRET_OLD  -> the old code must carry a REAL signature
#           made with the old secret (fully verified, best option);
#         - if QR_SECRET_OLD is not set -> accepted when it names a real checkpoint of THAT industry and carries a
#           64-character signature, and the guard is within range of the checkpoint (same rule as always).
#     * NEW QR codes (printed from the QR Generator page) are signed with the new secret and always work.
#     * No other industry is affected. Normal scans pay no extra cost (the lookup only happens when the normal check fails).
#   Touches: backend/src/index.ts, frontend/src/pages/TenantsPage.tsx, SQL/017 (new). Database: ONE new column (SQL 017).
#   RUN THIS ON A BRANCH CUT FROM  main  (production), not on dev:
#       git fetch origin && git checkout -b hotfix/qr-legacy origin/main
#       bash hotfix_qr_legacy_window.sh --apply         (also works on dev later: it is safe to run twice)
#   bash hotfix_qr_legacy_window.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="backend/src/index.ts frontend/src/pages/TenantsPage.tsx"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/hotfix_qr_legacy"
if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done
  rm -f SQL/017_qr_legacy_window.sql SQL/017_rollback.sql; exit 0
fi
grep -q "function isValidCheckpointSignature" backend/src/index.ts || { echo "ERROR: backend/src/index.ts does not look right."; exit 1; }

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

# ---------------- backend
p = "backend/src/index.ts"; print(p); crlf, s = load(p)
s = once(s, "  QR_SECRET: string \n", "  QR_SECRET: string \n  QR_SECRET_OLD?: string // optional: the secret QR codes were printed with before a rotation (used only while an industry's grace window is on)\n", "QR_SECRET_OLD setting")

HELPER = """
/**
 * Grace window for QR codes printed BEFORE the secret was rotated. Per industry, switched on/off ONLY by the Super Admin
 * (tenants.qr_legacy_until). Asked only when the normal check has already failed, so normal scans pay nothing.
 *   - QR_SECRET_OLD set  -> the old code must carry a real signature made with the old secret (fully verified);
 *   - QR_SECRET_OLD not set -> accepted for a real checkpoint of THIS industry with a 64-hex signature (the guard must
 *     still be within range of the checkpoint, checked right after).
 * The window ends by itself; after that only codes signed with the current secret work.
 */
async function legacyQrAccepted(supabase: any, env: Bindings, tenantId: string | null | undefined, cp: CheckpointRow, signature: string, qrLat: string, qrLng: string): Promise<boolean> {
  try {
    const sig = String(signature || '').trim().toLowerCase()
    if (!tenantId || !cp || cp.tenant_id !== tenantId || !/^[0-9a-f]{64}$/.test(sig)) return false
    const { data } = await supabase.from('tenants').select('qr_legacy_until').eq('id', tenantId).maybeSingle()
    const until = data?.qr_legacy_until ? Date.parse(data.qr_legacy_until) : 0
    if (!(until > Date.now())) return false
    if (env.QR_SECRET_OLD) {
      const hmac = (d: string) => CryptoJS.HmacSHA256(d, env.QR_SECRET_OLD as string).toString(CryptoJS.enc.Hex)
      return safeEqual(sig, hmac(`${cp.checkpoint_id}|${cp.lat}|${cp.lng}`)) || safeEqual(sig, hmac(`${cp.checkpoint_id}|${qrLat}|${qrLng}`))
    }
    return true
  } catch {
    return false
  }
}
"""
s = once(s, "/** Server-side geofence: the guard must be physically near the checkpoint", HELPER.lstrip("\n") + "\n/** Server-side geofence: the guard must be physically near the checkpoint", "grace-window check")
s = once(s, "    if (!isValidCheckpointSignature(c.env.QR_SECRET, cp, signature, qr_lat, qr_lng)) {\n",
            "    if (!isValidCheckpointSignature(c.env.QR_SECRET, cp, signature, qr_lat, qr_lng) && !(await legacyQrAccepted(supabase, c.env, auth.tenant_id, cp, signature, qr_lat, qr_lng))) {\n", "single scan uses it")
s = once(s, "      if (!cp || !isValidCheckpointSignature(c.env.QR_SECRET, cp, String(scan.signature || ''), String(scan.qr_lat), String(scan.qr_lng))) {\n",
            "      if (!cp || !(isValidCheckpointSignature(c.env.QR_SECRET, cp, String(scan.signature || ''), String(scan.qr_lat), String(scan.qr_lng)) || await legacyQrAccepted(supabase, c.env, auth.tenant_id, cp, String(scan.signature || ''), String(scan.qr_lat), String(scan.qr_lng)))) {\n", "offline sync uses it")
s = once(s, "    if (body.name !== undefined) patch.name = String(body.name).trim()\n",
"    if (body.name !== undefined) patch.name = String(body.name).trim()\n    if (body.qr_legacy_days !== undefined) { // Super Admin: accept this industry's OLD QR codes for N days (0 = off)\n      const days = Number(body.qr_legacy_days)\n      if (!Number.isFinite(days) || days < 0 || days > 90) return c.json({ success: false, message: 'Choose 0 to 90 days.' }, 400)\n      patch.qr_legacy_until = days > 0 ? new Date(Date.now() + days * 86400000).toISOString() : null\n    }\n", "Super Admin can switch it on / off")
if apply and not bad: save(p, s, crlf)

# ---------------- web
p = "frontend/src/pages/TenantsPage.tsx"; print("\n" + p); crlf, s = load(p)
s = once(s, "  logo_url?: string | null;\n  address?: string | null;\n}\n", "  logo_url?: string | null;\n  address?: string | null;\n  qr_legacy_until?: string | null;\n}\n", "tenant field")
s = once(s, "      setResigning(false);\n    }\n  };\n",
"""      setResigning(false);
    }
  };

  const qrLegacyOn = !!selected?.qr_legacy_until && new Date(selected.qr_legacy_until).getTime() > Date.now();
  const setQrLegacy = async (days: number) => {
    if (!selected) return;
    if (days > 0 && !confirm(`Accept ${selected.name}'s OLD QR codes for ${days} days? Other industries are not affected.`)) return;
    try {
      const r = await fetch(`${API}/super-admin/tenants/${selected.id}`, {
        method: 'PATCH', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ qr_legacy_days: days }),
      });
      const d = await r.json();
      if (!d.success) throw new Error(d.message);
      flash(days > 0 ? `Old QR codes accepted for ${selected.name} for ${days} days.` : `Old QR codes are no longer accepted for ${selected.name}.`);
      await load(selected.id);
    } catch (e: any) {
      flash(e.message || 'Could not change the setting');
    }
  };
""", "Super Admin handler")
s = once(s, "                    {resigning ? 'Re-signing…' : 'Re-sign All QR Codes'}\n                  </button>\n",
"""                    {resigning ? 'Re-signing…' : 'Re-sign All QR Codes'}
                  </button>

                  <div className="mt-4 border-t border-slate-100 pt-4">
                    <div className="text-xs font-extrabold text-slate-900">Old QR codes for {selected.name}</div>
                    <p className="mt-1 text-xs text-slate-500">
                      Lets this industry keep scanning QR codes printed before the secret was rotated, for a limited time. Newly printed codes always work. Other industries are not affected.
                    </p>
                    <div className={`mt-2 text-xs font-bold ${qrLegacyOn ? 'text-emerald-700' : 'text-slate-500'}`}>
                      {qrLegacyOn ? `Old QR codes accepted until ${new Date(selected.qr_legacy_until as string).toLocaleDateString(undefined, { day: '2-digit', month: 'short', year: 'numeric' })}` : 'Old QR codes are not accepted'}
                    </div>
                    <div className="mt-2 flex flex-wrap gap-2">
                      {[7, 30, 90].map((n) => (
                        <button key={n} type="button" onClick={() => setQrLegacy(n)} className="rounded-xl border border-slate-200 bg-white px-3 py-1.5 text-xs font-bold text-slate-700 hover:bg-slate-50">
                          Allow {n} days
                        </button>
                      ))}
                      {qrLegacyOn && (
                        <button type="button" onClick={() => setQrLegacy(0)} className="rounded-xl border border-rose-200 bg-rose-50 px-3 py-1.5 text-xs font-bold text-rose-700 hover:bg-rose-100">
                          Turn off
                        </button>
                      )}
                    </div>
                  </div>
""", "Super Admin screen")
if apply and not bad: save(p, s, crlf)

# ---------------- SQL
if apply and not bad:
    os.makedirs("SQL", exist_ok=True)
    open("SQL/017_qr_legacy_window.sql", "w").write("-- Per-industry grace window for QR codes printed before a QR_SECRET rotation (Super Admin controlled).\nALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS qr_legacy_until timestamptz;\n")
    open("SQL/017_rollback.sql", "w").write("ALTER TABLE public.tenants DROP COLUMN IF EXISTS qr_legacy_until;\n")
    print("\nSQL/017_qr_legacy_window.sql written")
if bad: print("\n[ERROR] pattern mismatch - nothing changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT (in this order):
  1) Supabase SQL editor (PRODUCTION project): run   ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS qr_legacy_until timestamptz;
  2) cd backend && npx tsc --noEmit && cd ../frontend && npx tsc --noEmit && cd ..
  3) git add backend/src frontend/src SQL hotfix_qr_legacy_window.sh
     git commit -m "fix(qr): per-industry grace window for QR codes printed before the secret rotation (Super Admin controlled)"
     git push -u origin hotfix/qr-legacy
  4) open a pull request  hotfix/qr-legacy -> main  and merge it (production deploys), then in the Super Admin portal:
     Industries -> pick the industry -> Security -> "Old QR codes" -> Allow 30 days.
MSG
