#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 2 : "QR damaged" manual stop (server + web part)
#
# WHAT:
#   * The scan endpoint accepts an optional manual stop: manual_reason (DAMAGED / MISSING /
#     UNREADABLE / OTHER) + manual_note + a PHOTO (required). The QR signature is not needed for it,
#     but everything else still applies: guard must be inside the geofence of that stop, duplicate
#     rule, scan-in-order rule, route auto-complete. The stop counts immediately and is tagged Manual.
#   * The stop is added to a "QR needs fixing" list (QR Generator page) with the photo, reason, who
#     and when, and a "Mark fixed" button. Reprinting/saving the route also clears it.
#   * SQL/023_qr_manual.sql : additive columns only (safe on the shared dev/prod database).
#     Until the SQL is run, nothing changes for normal scans.
#   * The Flutter apps need a NEW build later to show the "QR damaged" button. Until then this
#     is simply dormant on the server (old apps never send the new fields).
#
# Usage from the repo ROOT:
#   bash phase18_step2_qr_damaged.sh          -> DRY RUN
#   bash phase18_step2_qr_damaged.sh --apply  -> patch (backups kept)
#   bash phase18_step2_qr_damaged.sh --undo   -> restore
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac

BKD="_phase0_backup/phase18_step2"
FILES="backend/src/index.ts frontend/src/pages/QRGenerator.tsx"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done

if [ "$MODE" = undo ]; then
  for f in $FILES; do [ -f "$BKD/$f" ] && cp "$BKD/$f" "$f" && echo "restored $f"; done
  [ -f SQL/023_qr_manual.sql ] && rm SQL/023_qr_manual.sql && echo "removed SQL/023_qr_manual.sql"
  exit 0
fi

python3 - "$MODE" "$BKD" <<'PY'
import sys, os, shutil
mode, bkd = sys.argv[1:3]
MARK = 'PHASE18_MANUAL'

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
    if 'PHASE18_ORDER' not in s:
        print("STOP: apply phase18_step1_order.sh first."); sys.exit(2)

    # 1. schema
    a = "  queued_for_seconds: z.number().min(0).max(172800).optional() // offline scans"
    once(s, a, 'scanSchema queued_for_seconds')
    s = s.replace(a, "  manual_reason: z.enum(['DAMAGED', 'MISSING', 'UNREADABLE', 'OTHER']).optional(), // PHASE18_MANUAL\n  manual_note: z.string().max(300).optional(),\n" + a)

    # 2. signature check skipped for a manual stop (photo + GPS are required instead)
    a = "    if (!isValidCheckpointSignature(c.env.QR_SECRET, cp, signature, qr_lat, qr_lng) && !(await legacyQrAccepted(supabase, c.env, auth.tenant_id, cp, signature, qr_lat, qr_lng))) {\n      return c.json({ success: false, message: 'Invalid or forged QR Code detected.' }, 403);"
    once(s, a, 'signature check in /scans')
    b = "    // PHASE18_MANUAL: a manual (QR damaged) stop needs a photo of the damaged QR; its signature cannot be checked.\n    if (manual_reason && !(location_photo_url || selfie_url || photo_url)) {\n      return c.json({ success: false, message: 'Take a photo of the damaged QR code first.' }, 400);\n    }\n" + a.replace("if (!isValidCheckpointSignature", "if (!manual_reason && !isValidCheckpointSignature")
    s = s.replace(a, b)

    # 3. destructure
    a = "guard_lat, guard_lng, uptime_seconds, selfie_url, location_photo_url, photo_url, queued_for_seconds\n    } = scanSchema.parse(body);"
    once(s, a, 'scan destructure')
    s = s.replace(a, "guard_lat, guard_lng, uptime_seconds, selfie_url, location_photo_url, photo_url, queued_for_seconds, manual_reason, manual_note\n    } = scanSchema.parse(body);")

    # 4. tag the stored scan + flag the checkpoint (separate update, so a missing column can never lose the scan)
    a = "      .eq('client_scan_id', client_scan_id)\n      .eq('guard_id', guard_id); // can only touch your own scan\n\n    let routeCompleted = false;"
    once(s, a, 'scan update end')
    tag = """      .eq('client_scan_id', client_scan_id)
      .eq('guard_id', guard_id); // can only touch your own scan

    if (manual_reason) {
      try {
        const nowIso = new Date().toISOString();
        const r1 = await supabase.from('scans').update({ is_manual: true, manual_reason, manual_note: manual_note || null })
          .eq('client_scan_id', client_scan_id).eq('guard_id', guard_id);
        const r2 = await supabase.from('checkpoints').update({
          qr_issue_at: nowIso, qr_issue_reason: manual_reason, qr_issue_note: manual_note || null,
          qr_issue_by: guard_id, qr_issue_photo: finalLocationUrl || finalSelfieUrl || null,
        }).eq('checkpoint_id', cp.checkpoint_id);
        if (r1.error || r2.error) console.error('manual stop tag failed (run SQL/023_qr_manual.sql):', String((r1.error || r2.error)?.message || '').slice(0, 200));
      } catch (manErr: any) {
        console.error('manual stop tag failed:', String(manErr?.message || manErr).slice(0, 200));
      }
    }

    let routeCompleted = false;"""
    s = s.replace(a, tag)

    # 5. endpoints
    a = "// PHASE18_ORDER: switch \"scan in order\" on or off for one route.\n"
    once(s, a, 'order endpoint header')
    ep = """// PHASE18_MANUAL: stops whose QR needed a manual (photo) scan and have not been fixed yet.
app.get('/api/v1/qr-issues', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data, error } = await applyTenant(
      supabase.from('checkpoints').select('checkpoint_id, name, round_id, qr_issue_at, qr_issue_reason, qr_issue_note, qr_issue_by, qr_issue_photo').not('qr_issue_at', 'is', null),
      scopeTenant(c)
    ).order('qr_issue_at', { ascending: false });
    if (error) {
      if (/qr_issue/i.test(String((error as any).message || ''))) return c.json({ success: true, issues: [] });
      throw error;
    }
    const rows: any[] = data || [];
    const roundIds = [...new Set(rows.map((r) => r.round_id).filter(Boolean))];
    const guardIds = [...new Set(rows.map((r) => r.qr_issue_by).filter(Boolean))];
    const [rr, gg] = await Promise.all([
      roundIds.length ? supabase.from('rounds').select('id, name').in('id', roundIds) : Promise.resolve({ data: [] as any[] }),
      guardIds.length ? supabase.from('guards').select('guard_id, full_name').in('guard_id', guardIds) : Promise.resolve({ data: [] as any[] }),
    ]);
    const rn = new Map<string, string>(((rr as any).data || []).map((x: any) => [x.id, x.name]));
    const gn = new Map<string, string>(((gg as any).data || []).map((x: any) => [x.guard_id, x.full_name]));
    return c.json({
      success: true,
      issues: rows.map((r) => ({
        checkpoint_id: r.checkpoint_id, stop: r.name, route: rn.get(r.round_id) || '', reason: r.qr_issue_reason,
        note: r.qr_issue_note, reported_at: r.qr_issue_at, reported_by: gn.get(r.qr_issue_by) || '', photo: r.qr_issue_photo,
      })),
    });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

app.post('/api/v1/qr-issues/:id/fixed', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data: found } = await applyTenant(supabase.from('checkpoints').select('checkpoint_id'), scopeTenant(c)).eq('checkpoint_id', c.req.param('id')).maybeSingle();
    if (!found) return c.json({ success: false, message: 'Stop not found.' }, 404);
    const { error } = await supabase.from('checkpoints').update({ qr_issue_at: null, qr_issue_reason: null, qr_issue_note: null, qr_issue_by: null, qr_issue_photo: null }).eq('checkpoint_id', c.req.param('id'));
    if (error) throw error;
    return c.json({ success: true });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

"""
    s = s.replace(a, ep + a)
    plans.append((p, raw, crlf, s))

# ---------------- frontend ----------------
p = 'frontend/src/pages/QRGenerator.tsx'
raw, crlf, s = load(p)
if MARK in s:
    print(f"{p}: already patched"); plans.append(None)
else:
    if 'PHASE18_ORDER' not in s:
        print("STOP: apply phase18_step1_order.sh first."); sys.exit(2)
    a = "interface Checkpoint {\n"
    once(s, a, 'Checkpoint interface')
    comp = """// PHASE18_MANUAL: stops whose QR was damaged and scanned by hand (photo) - waiting for a new QR.
function QrIssuesPanel() {
  const [issues, setIssues] = useState<any[]>([]);
  const [busy, setBusy] = useState<string | null>(null);
  const load = async () => {
    try {
      const res = await fetch(`${API_BASE}/api/v1/qr-issues`);
      const d = await res.json();
      if (d.success) setIssues(d.issues || []);
    } catch { /* the list is optional */ }
  };
  useEffect(() => { load(); }, []);
  const fixed = async (id: string) => {
    setBusy(id);
    try {
      const res = await fetch(`${API_BASE}/api/v1/qr-issues/${id}/fixed`, { method: 'POST' });
      const d = await res.json();
      if (!d.success) throw new Error(d.message);
      await load();
    } catch (e: any) { alert(e.message || 'Could not update.'); }
    setBusy(null);
  };
  if (issues.length === 0) return null;
  return (
    <div className="rounded-2xl border border-amber-300 bg-amber-50 p-4 shadow-xs">
      <div className="mb-2 text-sm font-bold text-amber-900">QR needs fixing ({issues.length})</div>
      <div className="space-y-2">
        {issues.map((i) => (
          <div key={i.checkpoint_id} className="flex flex-wrap items-center gap-3 rounded-xl border border-amber-200 bg-white p-2.5">
            {i.photo ? <a href={i.photo} target="_blank" rel="noreferrer"><img src={i.photo} alt="damaged QR" className="h-14 w-14 rounded-lg object-cover" /></a> : null}
            <div className="min-w-0 flex-1 text-xs text-slate-700">
              <div className="font-bold text-slate-900">{i.stop} <span className="font-normal text-slate-500">· {i.route}</span></div>
              <div>{String(i.reason || '').toLowerCase()}{i.note ? ` - ${i.note}` : ''}</div>
              <div className="text-[11px] text-slate-500">{i.reported_by ? `by ${i.reported_by}, ` : ''}{i.reported_at ? new Date(i.reported_at).toLocaleString() : ''}</div>
            </div>
            <button type="button" disabled={busy === i.checkpoint_id} onClick={() => fixed(i.checkpoint_id)}
              className="rounded-lg border border-emerald-200 bg-emerald-50 px-2.5 py-1 text-xs font-bold text-emerald-700 hover:bg-emerald-100 disabled:opacity-50">
              Mark fixed
            </button>
          </div>
        ))}
      </div>
    </div>
  );
}

"""
    s = s.replace(a, comp + a)
    b = "        {routeWorkspace === 'routes' && (\n          <div className=\"space-y-4\">\n"
    once(s, b, 'routes workspace open')
    s = s.replace(b, b + "            <QrIssuesPanel />\n")
    plans.append((p, raw, crlf, s))

if mode == 'dry':
    for pl in plans:
        if pl: print(f"would patch {pl[0]}")
    print("would add SQL/023_qr_manual.sql")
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

sqlp = 'SQL/023_qr_manual.sql'
if not os.path.exists(sqlp):
    open(sqlp, 'w').write("""-- Phase 18 step 2: manual (QR damaged) stops. Additive and safe to run more than once.
ALTER TABLE public.scans       ADD COLUMN IF NOT EXISTS is_manual     boolean NOT NULL DEFAULT false;
ALTER TABLE public.scans       ADD COLUMN IF NOT EXISTS manual_reason text;
ALTER TABLE public.scans       ADD COLUMN IF NOT EXISTS manual_note   text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_at     timestamptz;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_reason text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_note   text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_by     text;
ALTER TABLE public.checkpoints ADD COLUMN IF NOT EXISTS qr_issue_photo  text;
""")
    print("created SQL/023_qr_manual.sql")
print("DONE. Next: (cd backend && npx tsc --noEmit) and (cd frontend && npx tsc --noEmit)")
PY
