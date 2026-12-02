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
const NO_ALLOW_LOG = /(\/session\/ping|^app\/location|^app\/zone-still)$/ // pings and app location reports are frequent; only record their blocks
const lastPingEvent = new Map<string, number>() // guard -> time of the last stored ping event (per server instance)

const POLICY_TTL_MS = 5_000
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
  // A guard standing outside the zone sends a background ping every few seconds: keep one such event per 5 minutes.
  let skipPing = false
  if (decision !== 'ALLOW' && NO_ALLOW_LOG.test(op)) {
    const k = `${auth.tenant_id}:${auth.guard_id || ''}`
    const now = Date.now()
    if (now - (lastPingEvent.get(k) || 0) < 300_000) skipPing = true
    else {
      if (lastPingEvent.size > 2000) lastPingEvent.clear()
      lastPingEvent.set(k, now)
    }
  }
  if (!skipPing && (decision !== 'ALLOW' || !NO_ALLOW_LOG.test(op))) {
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
      lat: fix?.lat ?? null, // where it happened (for the admin "Geofence alerts" map)
      lng: fix?.lng ?? null,
    }
    const p = (async () => {
      let r: any = await supabase.from('geofence_events').insert([row])
      if (r?.error && /\b(lat|lng)\b/.test(String(r.error.message || ''))) {
        // location columns not added yet (SQL 016 not run): still record the event, without the position
        const { lat: _la, lng: _ln, ...plain } = row
        r = await supabase.from('geofence_events').insert([plain])
      }
      if (r?.error) console.error('geofence_events insert:', r.error.message)
    })().catch((e: any) => console.error('geofence_events insert:', e?.message || e))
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
