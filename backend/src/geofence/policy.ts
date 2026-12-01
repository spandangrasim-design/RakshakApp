// =============================================================================
// Geofence policy + distance logic (pure functions, no framework imports).
//
// Enforcement happens ONLY when all three are true:
//   L1  Super Admin enabled   tenants.features.module_geofencing.enabled === true
//   L2  Industry Admin enabled tenants.geofence_enabled === true
//   L3  at least one ACTIVE row in geofences for that tenant
// Anything else => { enforced: false } and the app behaves exactly as before.
// =============================================================================

export type Fence = { id: string; name: string; lat: number; lng: number; radius_m: number }

export type Policy =
  | { enforced: false }
  | { enforced: true; mode: 'AUDIT' | 'ENFORCE'; version: number; fences: Fence[] }

export class GeofenceUnavailable extends Error {}

export const OUTSIDE_MSG =
  "Your current location is outside your organization's authorized work zone. Please enter an approved geofence area to continue."

export function isLevel1Enabled(features: any): boolean {
  return !!features && typeof features === 'object' && features.module_geofencing?.enabled === true
}

/** Reads tenant switches + active fences. Throws GeofenceUnavailable on any DB error (callers must NOT fail open). */
export async function loadPolicy(supabase: any, tenantId: string | null | undefined, killSwitch?: string): Promise<Policy> {
  if (killSwitch === 'true') return { enforced: false }
  if (!tenantId) return { enforced: false }

  const t = await supabase
    .from('tenants')
    .select('features, geofence_enabled, geofence_enforcement, geofence_version')
    .eq('id', tenantId)
    .maybeSingle()
  if (t.error) throw new GeofenceUnavailable('tenant lookup failed')
  if (!t.data) return { enforced: false }
  if (!isLevel1Enabled(t.data.features)) return { enforced: false }      // L1
  if (t.data.geofence_enabled !== true) return { enforced: false }       // L2

  const f = await supabase
    .from('geofences')
    .select('id, name, center_lat, center_lng, radius_m')
    .eq('tenant_id', tenantId)
    .eq('is_active', true)
    .order('created_at', { ascending: true })
  if (f.error) throw new GeofenceUnavailable('fence lookup failed')
  if (!f.data || f.data.length === 0) return { enforced: false }         // L3

  return {
    enforced: true,
    mode: t.data.geofence_enforcement === 'AUDIT' ? 'AUDIT' : 'ENFORCE',
    version: Number(t.data.geofence_version) || 0,
    fences: f.data.map((r: any) => ({
      id: r.id,
      name: r.name,
      lat: Number(r.center_lat),
      lng: Number(r.center_lng),
      radius_m: Number(r.radius_m),
    })),
  }
}

// ---------------------------------------------------------------------------
// Distance + evaluation (used by the enforcement step that follows this one)
// ---------------------------------------------------------------------------
export type Fix = { lat: number; lng: number; accuracy_m?: number; captured_at?: number; is_mocked?: boolean }
export type Decision = { allowed: boolean; code?: string; message?: string; fence_id?: string; distance_m?: number }

const MSG: Record<string, string> = {
  OUTSIDE_GEOFENCE: OUTSIDE_MSG,
  GEOFENCE_MISSING_GPS: 'Turn on location services so we can verify your work zone.',
  GEOFENCE_MOCK_LOCATION: 'Mock or fake location is not allowed. Disable it and try again.',
  GEOFENCE_STALE_FIX: 'Your location is out of date. Please wait for a fresh GPS fix.',
}
const deny = (code: string, extra: Partial<Decision> = {}): Decision => ({ allowed: false, code, message: MSG[code], ...extra })

const rad = (d: number) => (d * Math.PI) / 180
export function haversineM(aLat: number, aLng: number, bLat: number, bLng: number): number {
  const dLat = rad(bLat - aLat)
  const dLng = rad(bLng - aLng)
  const h = Math.sin(dLat / 2) ** 2 + Math.cos(rad(aLat)) * Math.cos(rad(bLat)) * Math.sin(dLng / 2) ** 2
  return 2 * 6371008.8 * Math.asin(Math.min(1, Math.sqrt(h)))
}

export function evaluate(p: Policy, fix: Fix | null, now = Date.now(), maxAgeMs = 120_000): Decision {
  if (!p.enforced) return { allowed: true }
  if (!fix) return deny('GEOFENCE_MISSING_GPS')
  if (fix.is_mocked) return deny('GEOFENCE_MOCK_LOCATION')
  if (fix.captured_at && (now - fix.captured_at > maxAgeMs || fix.captured_at - now > 60_000)) return deny('GEOFENCE_STALE_FIX')
  if ((fix.accuracy_m ?? 0) > 100) return deny('GEOFENCE_STALE_FIX')
  const credit = Math.min(fix.accuracy_m ?? 0, 30) // small GPS-noise allowance, capped
  let best = Infinity
  let bestId: string | undefined
  for (const f of p.fences) {
    const d = haversineM(fix.lat, fix.lng, f.lat, f.lng)
    if (d <= f.radius_m + credit) return { allowed: true, fence_id: f.id, distance_m: Math.round(d) }
    if (d < best) { best = d; bestId = f.id }
  }
  return deny('OUTSIDE_GEOFENCE', { fence_id: bestId, distance_m: Math.round(best) })
}
