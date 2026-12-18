#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 1 : "Scan in order" checkbox per route
#
# WHAT:
#   * QR Generator page: each saved route gets a "Scan in order" checkbox (default OFF).
#   * When ON, the server accepts only the NEXT unscanned stop of the route.
#     A wrong stop is refused (not stored) with: "Please scan in order. Next stop: <name> (stop N)."
#     Re-scanning a stop that is already done is still allowed. Offline-queued scans are never refused.
#   * When OFF: exactly the old behaviour.
#   * New SQL file SQL/022_route_order.sql (ONE additive line; safe on the shared dev/prod database).
#     The code works even before the SQL is run (checkbox simply cannot save until then).
#
# Usage from the repo ROOT:
#   bash phase18_step1_order.sh          -> DRY RUN (changes nothing)
#   bash phase18_step1_order.sh --apply  -> patch (backups kept)
#   bash phase18_step1_order.sh --undo   -> restore
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac

BKD="_phase0_backup/phase18_step1"
FILES="backend/src/index.ts frontend/src/pages/QRGenerator.tsx"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done

if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BKD/$f" ] && cp "$BKD/$f" "$f" && echo "restored $f"; done
  [ -f SQL/022_route_order.sql ] && rm SQL/022_route_order.sql && echo "removed SQL/022_route_order.sql"
  exit 0
fi

python3 - "$MODE" "$BKD" <<'PY'
import sys, os, shutil
mode, bkd = sys.argv[1:3]
MARK = 'PHASE18_ORDER'

def load(p):
    raw = open(p, encoding='utf-8', newline='').read()
    return raw, ('\r\n' in raw), raw.replace('\r\n', '\n')

def once(s, anchor, label):
    n = s.count(anchor)
    if n != 1:
        print(f"STOP: anchor '{label}' found {n} times (expected 1). Nothing changed."); sys.exit(2)

plans = []

# ---------------- backend ----------------
p = 'backend/src/index.ts'
raw, crlf, s = load(p)
if MARK in s:
    print(f"{p}: already patched"); plans.append(None)
else:
    a1 = "    const origin = new URL(c.req.url).origin;\n    const finalSelfieUrl = await storeImage(c.env.R2_BUCKET, origin, 'scans', 'selfie', selfie_url || photo_url);\n"
    once(s, a1, 'scan origin/selfie')
    enforce = """    // PHASE18_ORDER: a route set to "scan in order" accepts only its next unscanned stop.
    // Fails open: any problem in this check never blocks a normal scan. Offline-queued scans are never refused.
    if (cp.round_id && !(queued_for_seconds && queued_for_seconds > 30)) {
      try {
        const { data: ordRound, error: ordErr } = await supabase.from('rounds').select('require_order').eq('id', cp.round_id).maybeSingle();
        if (!ordErr && (ordRound as any)?.require_order === true) {
          const ordBoard = await computeRouteBoard(supabase, c.env, cp.tenant_id || auth.tenant_id, guard_id, cp.round_id);
          const ordStops: any[] = (ordBoard[0] as any)?.checkpoints || [];
          const nextStop = ordStops.find((x: any) => !x.scanned);
          const thisStop = ordStops.find((x: any) => x.id === cp.checkpoint_id);
          if (nextStop && thisStop && !thisStop.scanned && nextStop.id !== thisStop.id) {
            return c.json({ success: false, message: `Please scan in order. Next stop: ${nextStop.name} (stop ${nextStop.sequence_order}).`, next_checkpoint_id: nextStop.id }, 409);
          }
        }
      } catch (ordCheckErr: any) {
        console.error('scan-order check skipped:', String(ordCheckErr?.message || ordCheckErr).slice(0, 200));
      }
    }

"""
    s = s.replace(a1, enforce + a1)
    a2 = "// ---------- renewal (admins) ----------\n"
    once(s, a2, 'renewal header')
    ep = """// PHASE18_ORDER: switch "scan in order" on or off for one route.
app.patch('/api/v1/rounds/:id/order', async (c) => {
  try {
    const { require_order } = z.object({ require_order: z.boolean() }).parse(await c.req.json());
    const { error } = await getSupabase(c.env).from('rounds').update({ require_order }).eq('id', c.req.param('id'));
    if (error) {
      if (/require_order/i.test(String((error as any).message || ''))) {
        return c.json({ success: false, message: 'Run SQL/022_route_order.sql in Supabase first, then try again.' }, 500);
      }
      throw error;
    }
    return c.json({ success: true, require_order });
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: 'Invalid value.' }, 400);
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

"""
    s = s.replace(a2, ep + a2)
    plans.append((p, raw, crlf, s))

# ---------------- frontend ----------------
p = 'frontend/src/pages/QRGenerator.tsx'
raw, crlf, s = load(p)
if MARK in s:
    print(f"{p}: already patched"); plans.append(None)
else:
    b1 = "  renewed_at?: string | null;\n}\n"
    once(s, b1, 'PatrolRound interface')
    s = s.replace(b1, "  renewed_at?: string | null;\n  require_order?: boolean; // PHASE18_ORDER\n}\n")
    b2 = "  const renewNow = async (round: PatrolRound) => {\n"
    once(s, b2, 'renewNow')
    handler = """  // PHASE18_ORDER: "scan in order" checkbox
  const changeOrder = async (roundId: string, value: boolean) => {
    setSavedRounds((prev) => prev.map((r) => (r.id === roundId ? { ...r, require_order: value } : r)));
    try {
      const res = await fetch(`${API_BASE}/api/v1/rounds/${roundId}/order`, {
        method: 'PATCH', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ require_order: value }),
      });
      const data = await res.json();
      if (!data.success) throw new Error(data.message);
    } catch (e: any) {
      alert(e.message || 'Could not save the scan-order setting.');
      fetchRounds();
    }
  };

"""
    s = s.replace(b2, handler + b2)
    b3 = """                                Renewed {new Date(round.renewed_at).toLocaleString()}
                              </div>
                            )}
"""
    once(s, b3, 'renewed_at block')
    box = b3 + """                            <label className="mt-1.5 flex cursor-pointer items-center gap-1.5 text-[11px] font-semibold text-slate-600" title="When ticked, guards must scan the stops in the order shown. Off = any order.">
                              <input
                                type="checkbox"
                                checked={!!round.require_order}
                                onChange={(e) => changeOrder(round.id, e.target.checked)}
                                className="h-3.5 w-3.5 rounded border-slate-300"
                              />
                              Scan in order
                            </label>
"""
    s = s.replace(b3, box)
    plans.append((p, raw, crlf, s))

if mode == 'dry':
    for pl in plans:
        if pl: print(f"would patch {pl[0]}")
    print("would add SQL/022_route_order.sql")
    print("DRY RUN: nothing changed. Run again with --apply.")
    sys.exit(0)

for pl in plans:
    if not pl: continue
    p, raw, crlf, s = pl
    d = os.path.join(bkd, os.path.dirname(p)); os.makedirs(d, exist_ok=True)
    if not os.path.exists(os.path.join(bkd, p)): shutil.copy(p, os.path.join(bkd, p))
    out = s.replace('\n', '\r\n') if crlf else s
    open(p, 'w', encoding='utf-8', newline='').write(out)
    print(f"patched {p}")

sqlp = 'SQL/022_route_order.sql'
if not os.path.exists(sqlp):
    open(sqlp, 'w').write("""-- Phase 18 step 1: per-route "scan in order" switch. Additive and safe to run more than once.
ALTER TABLE public.rounds ADD COLUMN IF NOT EXISTS require_order boolean NOT NULL DEFAULT false;
""")
    print("created SQL/022_route_order.sql")
print("DONE. Next: (cd backend && npx tsc --noEmit) and (cd frontend && npx tsc --noEmit)")
PY
