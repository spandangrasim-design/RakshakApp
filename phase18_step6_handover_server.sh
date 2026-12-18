#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 18 / STEP 6 : handover - SERVER part
#
# WHAT:
#   1. Ping reply tells an app when its run was ended (taken over / closed): the old 409 stays,
#      extra fields run_ended + notice are added (old apps ignore them).
#   2. GET  /api/v1/patrols/handover-guards : colleagues of the same industry to hand over to.
#   3. POST /api/v1/patrols/handover        : guard A hands the open run to guard B (run is closed
#      ENDED_EARLY "Handed over to B", B can start at once - no 60 minute wait).
#   4. GET  /api/v1/patrols/handovers       : routes handed over TO me (banner data).
#   5. SQL/024_handover.sql : ONE additive column (patrol_sessions.handover_to).
#      The code works before the SQL is run (handover works, only the banner needs the column).
#
# Usage from the repo ROOT:  bash phase18_step6_handover_server.sh [--apply|--undo]
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="backend/src/index.ts"; BK="_phase0_backup/phase18_step6/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then
  [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F"
  [ -f SQL/024_handover.sql ] && rm SQL/024_handover.sql && echo "removed SQL/024_handover.sql"; exit 0
fi
python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, p, bk = sys.argv[1:4]
raw = open(p, encoding='utf-8', newline='').read(); crlf = '\r\n' in raw; s = raw.replace('\r\n', '\n')
if 'PHASE18_HANDOVER' in s: print("already patched"); sys.exit(0)
if 'PHASE16_HANDOVER' not in s: print("STOP: phase16 handover is missing."); sys.exit(2)
def rep(old, new, label):
    global s
    n = s.count(old)
    if n != 1: print(f"STOP: anchor '{label}' found {n} times (expected 1). Nothing changed."); sys.exit(2)
    s = s.replace(old, new)

rep("app.on('POST',   '/api/v1/patrols/sync', requireModule('module_patrol'), requirePermission('patrol_route'))\n",
    "app.on('POST',   '/api/v1/patrols/sync', requireModule('module_patrol'), requirePermission('patrol_route'))\napp.on('GET',    '/api/v1/patrols/handover-guards', requireModule('module_patrol'), requirePermission('patrol_route'))\napp.on('POST',   '/api/v1/patrols/handover', requireModule('module_patrol'), requirePermission('patrol_route'))\napp.on('GET',    '/api/v1/patrols/handovers', requireModule('module_patrol'), requirePermission('patrol_route'))\n", 'middleware')

rep(".select('id, guard_id, tenant_id, round_id, status')\n      .eq('id', session_id)\n      .eq('guard_id', authenticatedGuardId)",
    ".select('id, guard_id, tenant_id, round_id, status, ended_reason, ended_note')\n      .eq('id', session_id)\n      .eq('guard_id', authenticatedGuardId)", 'ping select')
rep("    if (ownedSession.status !== 'ACTIVE' && !is_final_stop) {\n      return c.json({ success: false, message: 'Patrol tracking is not active.' }, 409);\n    }",
    """    if (ownedSession.status !== 'ACTIVE' && !is_final_stop) {
      // PHASE18_HANDOVER: tell the app WHY, so it can say so to the guard (old apps ignore the extra fields)
      if (ownedSession.status === 'ENDED_EARLY' || ownedSession.status === 'COMPLETED') {
        const note = String((ownedSession as any).ended_note || '').trim();
        const taken = note.match(/^Handed over to (.+)$/i);
        const notice = taken ? `Your route was taken over by ${taken[1]}. You can stop patrolling it.`
          : String((ownedSession as any).ended_reason || '') === 'AUTO_CLOSED' ? 'This route was closed automatically.'
          : ownedSession.status === 'COMPLETED' ? 'This route is already completed.' : 'This route was ended.';
        return c.json({ success: false, message: 'Patrol tracking is not active.', run_ended: true, notice }, 409);
      }
      return c.json({ success: false, message: 'Patrol tracking is not active.' }, 409);
    }""", 'ping 409')

ep = """// PHASE18_HANDOVER: colleagues a guard can hand the route to
app.get('/api/v1/patrols/handover-guards', async (c) => {
  try {
    const a = c.get('auth');
    if (!a.tenant_id) return c.json({ success: true, guards: [] });
    const { data } = await getSupabase(c.env).from('guards').select('guard_id, full_name, is_active')
      .eq('tenant_id', a.tenant_id).eq('tier', 'USER').neq('guard_id', a.guard_id).order('full_name');
    return c.json({ success: true, guards: (data || []).filter((g: any) => g.is_active !== false && g.full_name).map((g: any) => ({ guard_id: g.guard_id, full_name: g.full_name })) });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// PHASE18_HANDOVER: guard A hands the open run to guard B
app.post('/api/v1/patrols/handover', async (c) => {
  try {
    const a = c.get('auth');
    const { session_id, to_guard_id } = z.object({ session_id: z.string().min(1), to_guard_id: z.string().min(1) }).parse(await c.req.json());
    const supabase = getSupabase(c.env);
    const { data: sess } = await supabase.from('patrol_sessions').select('id, guard_id, tenant_id, round_id, status')
      .eq('id', session_id).eq('guard_id', a.guard_id).maybeSingle();
    if (!sess || (sess.status !== 'ACTIVE' && sess.status !== 'PAUSED')) return c.json({ success: false, message: 'This route is not open any more.' }, 404);
    if (to_guard_id === a.guard_id) return c.json({ success: false, message: 'Choose another guard.' }, 400);
    const { data: to } = await supabase.from('guards').select('guard_id, full_name, tenant_id, is_active').eq('guard_id', to_guard_id).maybeSingle();
    if (!to || to.tenant_id !== sess.tenant_id || to.is_active === false) return c.json({ success: false, message: 'That guard is not available.' }, 400);
    const iso = new Date().toISOString();
    const base: Record<string, any> = { status: 'ENDED_EARLY', end_time: iso, ended_reason: 'OTHER', ended_note: `Handed over to ${to.full_name}`, paused_at: null };
    let { error } = await supabase.from('patrol_sessions').update({ ...base, handover_to: to.guard_id }).eq('id', sess.id);
    if (error) ({ error } = await supabase.from('patrol_sessions').update(base).eq('id', sess.id)); // column not created yet
    if (error) throw error;
    return c.json({ success: true, handed_to: to.full_name });
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: 'Invalid request.' }, 400);
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// PHASE18_HANDOVER: routes handed over TO the caller (for the banner), still waiting to be taken
app.get('/api/v1/patrols/handovers', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const since = new Date(Date.now() - 8 * 3600000).toISOString();
    const { data, error } = await supabase.from('patrol_sessions').select('id, round_id, guard_id, end_time')
      .eq('handover_to', a.guard_id).gte('end_time', since).order('end_time', { ascending: false }).limit(10);
    if (error) return c.json({ success: true, handovers: [] }); // column not created yet
    const out: any[] = [];
    for (const h of data || []) {
      if (out.some((x) => x.round_id === h.round_id)) continue;
      const { data: later } = await supabase.from('patrol_sessions').select('id').eq('round_id', h.round_id).gt('start_time', h.end_time).limit(1);
      if (later && later.length > 0) continue; // somebody (usually me) already took it
      const board = await computeRouteBoard(supabase, c.env, a.tenant_id, a.guard_id, h.round_id);
      const r: any = board[0];
      if (!r || r.status === 'DONE') continue;
      const { data: from } = await supabase.from('guards').select('full_name').eq('guard_id', h.guard_id).maybeSingle();
      out.push({ round_id: h.round_id, route: r.name, from: from?.full_name || 'A colleague', at: h.end_time, scanned: r.progress.scanned, total: r.progress.total });
    }
    return c.json({ success: true, handovers: out });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

"""
rep("app.get('/api/v1/rounds/:id/live-trail', async (c) => {\n", ep + "app.get('/api/v1/rounds/:id/live-trail', async (c) => {\n", 'live-trail')
if mode == 'dry': print("would patch", p, "\nwould add SQL/024_handover.sql\nDRY RUN: nothing changed. Run again with --apply."); sys.exit(0)
os.makedirs(os.path.dirname(bk), exist_ok=True)
if not os.path.exists(bk): shutil.copy(p, bk)
open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
print("patched", p)
if not os.path.exists('SQL/024_handover.sql'):
    open('SQL/024_handover.sql', 'w').write("-- Phase 18 step 6: who a run was handed over to. Additive and safe to run more than once.\nALTER TABLE public.patrol_sessions ADD COLUMN IF NOT EXISTS handover_to text;\n")
    print("created SQL/024_handover.sql")
print("DONE. Next: (cd backend && npx tsc --noEmit)")
PY
