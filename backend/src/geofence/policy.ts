// =============================================================================
// Geofence policy + distance logic (pure functions, no framework imports).
//
// Enforcement happens ONLY when all three are true:
//   L1  Super Admin enabled   tenants.features.module_geofencing.enabled === true
//   L2  Industry Admin enabled tenants.geofence_enabled === true
//   L3  at least one ACTIVE row in geofences for that tenant
// Anything else => { enforced: false } and the app behaves exactly as before.
// =============================================================================

export type LatLng = [number, number] // [lat, lng]
// shape CIRCLE: centre + radius_m.  shape POLYGON: boundary (3-200 corners); lat/lng/radius_m then hold the
// centre and the smallest circle around it (kept so older app builds that only know circles still work).
export type Fence = { id: string; name: string; lat: number; lng: number; radius_m: number; shape: 'CIRCLE' | 'POLYGON'; boundary: LatLng[] | null }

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
    .select('id, name, center_lat, center_lng, radius_m, shape, boundary')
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
      shape: r.shape === 'POLYGON' && Array.isArray(r.boundary) && r.boundary.length >= 3 ? 'POLYGON' : 'CIRCLE',
      boundary: r.shape === 'POLYGON' && Array.isArray(r.boundary) && r.boundary.length >= 3 ? r.boundary.map((q: any) => [Number(q[0]), Number(q[1])] as LatLng) : null,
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
    const d = f.shape === 'POLYGON' && f.boundary ? distanceToPolygonM(fix.lat, fix.lng, f.boundary) : haversineM(fix.lat, fix.lng, f.lat, f.lng) - f.radius_m
    // d is metres OUTSIDE the edge (<= 0 means inside)
    if (d <= credit) return { allowed: true, fence_id: f.id, distance_m: Math.max(0, Math.round(d)) }
    if (d < best) { best = d; bestId = f.id }
  }
  return deny('OUTSIDE_GEOFENCE', { fence_id: bestId, distance_m: Math.round(best) })
}

// ---------------------------------------------------------------------------
// Polygon helpers. Work in a local flat metre grid around the shape (accurate to well under 1 m
// for sites up to a few km, which is the supported size).
// ---------------------------------------------------------------------------
const M_PER_DEG = 111_320
function toXY(pts: LatLng[], refLat: number, refLng: number): [number, number][] {
  const k = Math.cos(rad(refLat))
  return pts.map(([la, ln]) => [(ln - refLng) * M_PER_DEG * k, (la - refLat) * M_PER_DEG])
}
function segDist(px: number, py: number, ax: number, ay: number, bx: number, by: number): number {
  const dx = bx - ax, dy = by - ay
  const l2 = dx * dx + dy * dy
  const t = l2 === 0 ? 0 : Math.max(0, Math.min(1, ((px - ax) * dx + (py - ay) * dy) / l2))
  return Math.hypot(px - (ax + t * dx), py - (ay + t * dy))
}
/** Metres outside the boundary: negative or 0 when the point is inside (or on the edge), positive when outside. */
export function distanceToPolygonM(lat: number, lng: number, boundary: LatLng[]): number {
  const v = toXY(boundary, lat, lng) // point is the origin
  let inside = false
  let best = Infinity
  for (let i = 0, j = v.length - 1; i < v.length; j = i++) {
    const [xi, yi] = v[i], [xj, yj] = v[j]
    if ((yi > 0) !== (yj > 0) && 0 < ((xj - xi) * (0 - yi)) / (yj - yi) + xi) inside = !inside
    best = Math.min(best, segDist(0, 0, xi, yi, xj, yj))
  }
  return inside ? -best : best
}
export function pointInPolygon(lat: number, lng: number, boundary: LatLng[]): boolean {
  return distanceToPolygonM(lat, lng, boundary) <= 0
}

function segsCross(a: number[], b: number[], c: number[], d: number[]): boolean {
  const o = (p: number[], q: number[], r: number[]) => Math.sign((q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0]))
  return o(a, b, c) !== o(a, b, d) && o(c, d, a) !== o(c, d, b) && o(a, b, c) !== 0 && o(a, b, d) !== 0 && o(c, d, a) !== 0 && o(c, d, b) !== 0
}

/** Validates a drawn boundary and derives centre + enclosing radius. Returns an error string or the derived values. */
export function analyzePolygon(boundary: LatLng[]): { error: string } | { center_lat: number; center_lng: number; radius_m: number; area_m2: number } {
  if (boundary.length < 3 || boundary.length > 200) return { error: 'A boundary needs 3 to 200 corner points.' }
  const lat0 = boundary.reduce((a, p) => a + p[0], 0) / boundary.length
  const lng0 = boundary.reduce((a, p) => a + p[1], 0) / boundary.length
  const v = toXY(boundary, lat0, lng0)
  const n = v.length
  // self-intersection (non-adjacent edges crossing)
  for (let i = 0; i < n; i++) {
    for (let j = i + 1; j < n; j++) {
      if (j === i + 1 || (i === 0 && j === n - 1)) continue
      if (segsCross(v[i], v[(i + 1) % n], v[j], v[(j + 1) % n])) return { error: 'The boundary crosses itself. Move the corner points so the lines do not cross.' }
    }
  }
  let a2 = 0
  for (let i = 0; i < n; i++) { const [x1, y1] = v[i], [x2, y2] = v[(i + 1) % n]; a2 += x1 * y2 - x2 * y1 }
  const area = Math.abs(a2) / 2
  if (area < 400) return { error: 'The boundary is too small (minimum about 20 m x 20 m).' }
  // area-weighted centroid is nicer, but the plain vertex mean can sit outside concave shapes; use the centroid
  let cx = 0, cy = 0
  for (let i = 0; i < n; i++) { const [x1, y1] = v[i], [x2, y2] = v[(i + 1) % n]; const f = x1 * y2 - x2 * y1; cx += (x1 + x2) * f; cy += (y1 + y2) * f }
  cx /= 3 * a2; cy /= 3 * a2
  const radius = Math.max(...v.map(([x, y]) => Math.hypot(x - cx, y - cy)))
  if (radius > 5000) return { error: 'The boundary is too large (maximum about 5 km from centre to the farthest corner).' }
  const k = Math.cos(rad(lat0))
  return {
    center_lat: Number((lat0 + cy / M_PER_DEG).toFixed(7)),
    center_lng: Number((lng0 + cx / (M_PER_DEG * k)).toFixed(7)),
    radius_m: Math.max(25, Math.ceil(radius)),
    area_m2: Math.round(area),
  }
}
