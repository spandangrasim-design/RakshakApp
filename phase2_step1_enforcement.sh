#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 2 / STEP 1 : server-side geofence enforcement (AUDIT = record only, ENFORCE = block)
#
#   NEW  backend/src/geofence/enforce.ts   the checker
#   EDIT backend/src/index.ts              3 small edits: import, one middleware line, offline-sync check
#
# SAFE BY DEFAULT: nothing happens for an industry unless Level 1 + Level 2 are on AND it has an active
# geofence. With the page set to "Only record it (trial mode)" nobody is ever blocked: every guard action is
# just written to the geofence_events table so you can see who WOULD have been locked out.
# Only guards / field users are checked (not admin consoles). Kill switch: Worker variable GEOFENCE_KILL_SWITCH=true.
#
# Checked actions (POST): shifts start/end, patrol session start/ping, scans, offline sync (per scan),
# field runs start/pause/resume/end/complete, incidents + incident updates.
#
#   bash phase2_step1_enforcement.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
IDX="backend/src/index.ts"; NEWF="backend/src/geofence/enforce.ts"; BK="_phase0_backup/phase2_step1/$IDX"
[ -f "$IDX" ] && [ -f backend/src/geofence/policy.ts ] || { echo "ERROR: run from the repo root, after Phase 1 steps."; exit 1; }
grep -q "shape" backend/src/geofence/policy.ts || { echo "ERROR: apply phase1_step3b first (boundary support missing)."; exit 1; }
if [ "$MODE" = undo ]; then
  [ -f "$BK" ] && cp "$BK" "$IDX" && echo "restored $IDX"; [ -f "$NEWF" ] && rm "$NEWF" && echo "removed $NEWF"; exit 0
fi
python3 - "$MODE" "$IDX" "$BK" <<'PY'
import sys, os, shutil
mode, path, bk = sys.argv[1:4]
s = open(path, encoding='utf-8', newline='').read(); crlf = '\r\n' in s; s = s.replace('\r\n', '\n')
A = "import { registerGeofenceRoutes } from './geofence/routes'"
B = "registerGeofenceRoutes(app, { getSupabase, adminOnly: adminTiers })"
C = """        results.push({ client_scan_id: clientScanId, status: 'failed', reason: syncFenceCheck.message || 'Outside geofence' });
        continue;
      }
"""
E = [
 ("import", A, A + "\nimport { geofenceGate, geofenceDecide } from './geofence/enforce'"),
 ("middleware", B, B + "\n// PHASE2: server-side geofence enforcement for guard actions (AUDIT = record only, ENFORCE = block). Off unless L1+L2+active fence.\napp.use('/api/v1/*', geofenceGate({ getSupabase }))"),
 ("offline sync check", C, C + """      // PHASE2: work-zone policy for queued (offline) scans, judged by where the scan was taken.
      const syncZone = await geofenceDecide(c, supabase, auth, (Number.isFinite(Number(scan.guard_lat)) && Number.isFinite(Number(scan.guard_lng))) ? { lat: Number(scan.guard_lat), lng: Number(scan.guard_lng), is_mocked: scan.is_mocked === true } : null, 'patrols/sync');
      if (syncZone.block) {
        results.push({ client_scan_id: clientScanId, status: 'failed', reason: syncZone.decision.message || 'Outside work zone' });
        continue;
      }
"""),
]
todo = []
for n, a, b in E:
    if "geofenceGate" in s and n == "import" or (n != "import" and b in s):
        print("[skip]", n); continue
    if s.count(a) != 1: print(f"[ERROR] {n}: expected 1 match, found {s.count(a)}. NOTHING changed."); sys.exit(2)
    todo.append((n, a, b))
for n, a, b in todo: s = s.replace(a, b, 1); print("  will patch index.ts:", n)
if mode == "apply" and todo:
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    open(path, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s); print("patched", path)
PY
if [ "$MODE" = dry ]; then echo "will write $NEWF"; echo; echo "DRY RUN ONLY - nothing changed. Re-run with --apply."; exit 0; fi
cat > "$NEWF" <<'ENFORCE_EOF'
// =============================================================================
// Geofence enforcement (server side)
//
// One middleware watches the guard actions that must only happen inside an approved work zone.
// It never trusts the app to police itself: the app only SENDS where the phone is, the server decides.
//
//   mode AUDIT   -> records what WOULD have been blocked (geofence_events), blocks nothing
//   mode ENFORCE -> answers 403 { code, message, geofence_locked: true }
//
// Only guards/field users (tier USER) are checked. Admin consoles have no GPS.
// Where the location comes from (first one found):
//   1. header  X-Geo-Fix: "lat,lng,accuracy_m,captured_at_ms,is_mocked(0|1)"      (new apps, every request)
//   2. JSON body fields guard_lat/guard_lng | lat/lng | latitude/longitude          (older app builds)
// =============================================================================
import { loadPolicy, evaluate, GeofenceUnavailable, type Fix, type Policy, type Decision } from './policy'

type Deps = { getSupabase: (env: any) => any }

// POST routes that are gated. Everything else (login, reads, admin, the policy endpoint) is never touched.
const GATED: RegExp[] = [
  /^\/api\/v1\/shifts\/(start|end)$/,
  /^\/api\/v1\/patrols\/session\/(start|ping)$/,
  /^\/api\/v1\/scans$/,
  /^\/api\/v1\/field\/runs\/start$/,
  /^\/api\/v1\/field\/runs\/[^/]+\/(pause|resume|end|complete)$/,
  /^\/api\/v1\/incidents$/,
  /^\/api\/v1\/incidents\/[^/]+\/updates$/,
]
const NO_ALLOW_LOG = /\/session\/ping$/ // pings are frequent; only record their blocks

const POLICY_TTL_MS = 15_000
const cache = new Map<string, { at: number; policy: Policy }>()
/** Test helper */
export function _clearGeofencePolicyCache() { cache.clear() }

async function policyFor(supabase: any, tenantId: string, killSwitch?: string): Promise<Policy> {
  const hit = cache.get(tenantId)
  const now = Date.now()
  if (hit && now - hit.at < POLICY_TTL_MS && killSwitch !== 'true') return hit.policy
  const policy = await loadPolicy(supabase, tenantId, killSwitch)
  if (cache.size > 500) cache.clear()
  cache.set(tenantId, { at: now, policy })
  return policy
}

const num = (v: any): number | null => {
  const n = typeof v === 'string' && v.trim() !== '' ? Number(v) : v
  return typeof n === 'number' && Number.isFinite(n) ? n : null
}
const validLatLng = (la: number | null, ln: number | null) =>
  la !== null && ln !== null && la >= -90 && la <= 90 && ln >= -180 && ln <= 180 && !(la === 0 && ln === 0)

export function parseFixHeader(h: string | undefined | null): Fix | null {
  if (!h) return null
  const p = String(h).split(',')
  const la = num(p[0]), ln = num(p[1])
  if (!validLatLng(la, ln)) return null
  const acc = num(p[2]), ts = num(p[3])
  return {
    lat: la as number, lng: ln as number,
    accuracy_m: acc !== null && acc >= 0 ? acc : undefined,
    captured_at: ts !== null && ts > 0 ? ts : undefined,
    is_mocked: p[4] === '1',
  }
}

export function fixFromBody(b: any): Fix | null {
  if (!b || typeof b !== 'object') return null
  const la = num(b.guard_lat ?? b.lat ?? b.latitude), ln = num(b.guard_lng ?? b.lng ?? b.longitude)
  if (!validLatLng(la, ln)) return null
  const acc = num(b.accuracy ?? b.accuracy_m)
  return { lat: la as number, lng: ln as number, accuracy_m: acc !== null && acc >= 0 ? acc : undefined, is_mocked: b.is_mocked === true || b.mocked === true }
}

function opName(path: string): string {
  return path.replace(/^\/api\/v1\//, '').replace(/[0-9a-f]{8}-[0-9a-f-]{27}/gi, ':id')
}

export const LOCKED_CODE = 'GEOFENCE_LOCKED'

/**
 * Core decision. Returns { block, decision }. Records the event. Throws GeofenceUnavailable if the policy
 * cannot be read (callers answer 503: never silently allow when we could not check).
 */
export async function geofenceDecide(
  c: any, supabase: any, auth: any, fix: Fix | null, op: string,
): Promise<{ block: boolean; decision: Decision; mode: 'AUDIT' | 'ENFORCE' | null }> {
  const allowed: Decision = { allowed: true }
  if (!auth || auth.tier !== 'USER' || !auth.tenant_id) return { block: false, decision: allowed, mode: null }
  const policy = await policyFor(supabase, auth.tenant_id, c.env?.GEOFENCE_KILL_SWITCH)
  if (!policy.enforced) return { block: false, decision: allowed, mode: null }

  const d = evaluate(policy, fix)
  const decision = d.allowed ? 'ALLOW' : policy.mode === 'AUDIT' ? 'AUDIT_BLOCK' : 'BLOCK'
  if (decision !== 'ALLOW' || !NO_ALLOW_LOG.test(op)) {
    const row = {
      tenant_id: auth.tenant_id,
      guard_id: auth.guard_id || null,
      op: op.slice(0, 80),
      decision,
      code: d.code || null,
      fence_id: d.fence_id || null,
      distance_m: d.distance_m ?? null,
      accuracy_m: fix?.accuracy_m ?? null,
      is_mocked: fix?.is_mocked === true,
      app_build: String(c.req?.header?.('X-App-Build') || '').slice(0, 40) || null,
    }
    const p = Promise.resolve(supabase.from('geofence_events').insert([row])).then((r: any) => {
      if (r?.error) console.error('geofence_events insert:', r.error.message)
    }).catch((e: any) => console.error('geofence_events insert:', e?.message || e))
    try { c.executionCtx.waitUntil(p) } catch { /* no execution context (tests / local) */ }
  }
  return { block: decision === 'BLOCK', decision: d, mode: policy.mode }
}

export const lockedResponse = (c: any, d: Decision) =>
  c.json({ success: false, code: d.code || LOCKED_CODE, message: d.message, geofence_locked: true, distance_m: d.distance_m }, 403)

export function geofenceGate({ getSupabase }: Deps) {
  return async (c: any, next: any) => {
    if (c.req.method !== 'POST') return next()
    const path = c.req.path as string
    if (!GATED.some((re) => re.test(path))) return next()
    const auth = c.get('auth')
    if (!auth || auth.tier !== 'USER') return next()

    try {
      let fix = parseFixHeader(c.req.header('X-Geo-Fix'))
      if (!fix) {
        const ct = String(c.req.header('Content-Type') || '')
        if (ct.includes('json')) fix = fixFromBody(await c.req.json().catch(() => null))
      }
      const r = await geofenceDecide(c, getSupabase(c.env), auth, fix, opName(path))
      if (r.block) return lockedResponse(c, r.decision)
    } catch (e) {
      if (e instanceof GeofenceUnavailable) {
        return c.json({ success: false, code: 'GEOFENCE_UNAVAILABLE', message: 'Could not verify your work zone right now. Please try again.' }, 503)
      }
      // A bug in this file must never take patrols down: log and let the request continue.
      console.error('geofence gate error:', (e as any)?.message || e)
    }
    return next()
  }
}
ENFORCE_EOF
echo "wrote $NEWF"
echo
echo "VERIFY:  cd backend && npx tsc --noEmit && cd .."
echo "Commit:  git add backend/src && git commit -m 'phase2: geofence enforcement (audit/enforce)' && git push origin HEAD:dev"
echo "Undo:    bash phase2_step1_enforcement.sh --undo"
