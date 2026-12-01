#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 1 / STEP 3B : (1) fix the blank map  (2) boundary-shaped geofences
#
#   (1) GeofencingPage: the map was created before its box existed on screen -> blank. Fixed.
#   (2) A geofence can now be a CIRCLE (centre + radius) or a drawn BOUNDARY (polygon, 3-200 corners)
#       for uneven sites. Both can be mixed in one industry. Enforcement (later step) uses the true shape.
#
# !! ORDER MATTERS: run SQL/015_geofence_boundary.sql in the Supabase SQL editor FIRST (it is created by
# !! this script), THEN push. Existing circle geofences are untouched.
#
# Files written (backups kept):
#   SQL/015_geofence_boundary.sql, SQL/015_rollback.sql      (new)
#   backend/src/geofence/policy.ts, backend/src/geofence/routes.ts   (replaced)
#   frontend/src/pages/GeofencingPage.tsx                    (replaced)
#
#   bash phase1_step3b_geofence_boundary.sh          -> DRY RUN
#   bash phase1_step3b_geofence_boundary.sh --apply
#   bash phase1_step3b_geofence_boundary.sh --undo
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
BK="_phase0_backup/phase1_step3b"
REPL="backend/src/geofence/policy.ts backend/src/geofence/routes.ts frontend/src/pages/GeofencingPage.tsx"
NEW="SQL/015_geofence_boundary.sql SQL/015_rollback.sql"
for f in $REPL; do [ -f "$f" ] || { echo "ERROR: $f not found. Run from the repo root, after Phase 1 step 2 and 3."; exit 1; }; done

if [ "$MODE" = undo ]; then
  for f in $REPL; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done
  for f in $NEW; do [ -f "$f" ] && rm "$f" && echo "removed $f"; done
  echo "If you already ran 015 in Supabase, also run the 015_rollback.sql text there (deletes boundary fences)."
  exit 0
fi

if [ "$MODE" = dry ]; then
  for f in $REPL; do echo "will replace $f"; done
  for f in $NEW; do echo "will create  $f"; done
  echo; echo "DRY RUN ONLY - nothing changed. Re-run with --apply."; exit 0
fi

for f in $REPL; do mkdir -p "$BK/$(dirname "$f")"; [ -f "$BK/$f" ] || cp "$f" "$BK/$f"; done
mkdir -p SQL

cat > "SQL/015_geofence_boundary.sql" <<'SQLA_EOF'
-- 015: geofence boundaries (polygons). Additive and safe: existing circle fences are untouched.
-- Run in the Supabase SQL editor. Undo: SQL/015_rollback.sql
ALTER TABLE public.geofences
  ADD COLUMN IF NOT EXISTS shape    text  NOT NULL DEFAULT 'CIRCLE',
  ADD COLUMN IF NOT EXISTS boundary jsonb;

ALTER TABLE public.geofences DROP CONSTRAINT IF EXISTS geofences_shape_chk;
ALTER TABLE public.geofences ADD CONSTRAINT geofences_shape_chk CHECK (
  (shape = 'CIRCLE'  AND boundary IS NULL)
  OR
  (shape = 'POLYGON' AND boundary IS NOT NULL AND jsonb_typeof(boundary) = 'array'
                     AND jsonb_array_length(boundary) BETWEEN 3 AND 200)
);
SQLA_EOF
echo "wrote SQL/015_geofence_boundary.sql"

cat > "SQL/015_rollback.sql" <<'SQLB_EOF'
-- Undo 015. Delete drawn-boundary fences first (they cannot exist without the columns).
DELETE FROM public.geofences WHERE shape = 'POLYGON';
ALTER TABLE public.geofences DROP CONSTRAINT IF EXISTS geofences_shape_chk;
ALTER TABLE public.geofences DROP COLUMN IF EXISTS boundary, DROP COLUMN IF EXISTS shape;
SQLB_EOF
echo "wrote SQL/015_rollback.sql"

cat > "backend/src/geofence/policy.ts" <<'POLICY_EOF'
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
POLICY_EOF
echo "wrote backend/src/geofence/policy.ts"

cat > "backend/src/geofence/routes.ts" <<'ROUTES_EOF'
// =============================================================================
// Geofence API (Level 2 admin management + policy for the mobile apps)
//
//   GET    /api/v1/geofence/policy      any signed-in user  -> what the apps cache
//   GET    /api/v1/geofences            admin tiers         -> list + settings
//   PATCH  /api/v1/geofences/settings   admin tiers         -> Level-2 on/off, mode
//   POST   /api/v1/geofences            admin tiers         -> create
//   PATCH  /api/v1/geofences/:id        admin tiers         -> edit / activate / deactivate
//   DELETE /api/v1/geofences/:id        admin tiers         -> delete
//
// Industry Admins can use the admin routes only if the Super Admin enabled
// tenants.features.module_geofencing.enabled (otherwise the routes answer 404, as if absent).
// Nothing here blocks any user action; enforcement is a separate, later step.
// =============================================================================
import { z } from 'zod'
import { isLevel1Enabled, loadPolicy, GeofenceUnavailable, analyzePolygon, type LatLng } from './policy'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const MAX_FENCES_PER_TENANT = 50
const FENCE_COLS = 'id, tenant_id, plant_id, name, site_name, address, center_lat, center_lng, radius_m, is_active, shape, boundary, created_by, updated_by, created_at, updated_at'

// numbers may arrive as "22.3" from a form; empty string / null must NOT silently become 0
const num = (inner: z.ZodNumber) =>
  z.preprocess((v) => (typeof v === 'string' && v.trim() !== '' ? Number(v) : v), inner)

const optText = (max: number) =>
  z.preprocess((v) => (typeof v === 'string' && v.trim() === '' ? null : v), z.string().trim().max(max).nullable().optional())

const createSchema = z.object({
  name: z.string().trim().min(1).max(120),
  site_name: optText(160),
  address: optText(400),
  plant_id: z.preprocess((v) => (v === '' ? null : v), z.string().regex(UUID).nullable().optional()),
  center_lat: num(z.number().min(-90).max(90)),
  center_lng: num(z.number().min(-180).max(180)),
  radius_m: num(z.number().int().min(25).max(5000)),
  is_active: z.boolean().optional(),
})
// A drawn boundary: centre and radius are derived by the server, so the client does not send them.
const boundarySchema = z.array(z.tuple([num(z.number().min(-90).max(90)), num(z.number().min(-180).max(180))])).min(3).max(200)
const polygonCreateSchema = z.object({
  name: createSchema.shape.name,
  site_name: createSchema.shape.site_name,
  address: createSchema.shape.address,
  plant_id: createSchema.shape.plant_id,
  is_active: z.boolean().optional(),
  shape: z.literal('POLYGON'),
  boundary: boundarySchema,
})
const patchSchema = createSchema.partial().extend({
  shape: z.enum(['CIRCLE', 'POLYGON']).optional(),
  boundary: boundarySchema.optional(),
})
const settingsSchema = z.object({
  geofence_enabled: z.boolean().optional(),
  geofence_enforcement: z.enum(['AUDIT', 'ENFORCE']).optional(),
})

async function supabase_shape_check(supabase: any, id: string, tenantId: string): Promise<string | null> {
  const r = await supabase.from('geofences').select('shape').eq('id', id).eq('tenant_id', tenantId).maybeSingle()
  return r?.data?.shape ?? null
}

type Deps = { getSupabase: (env: any) => any; adminOnly: any }

export function registerGeofenceRoutes(app: any, { getSupabase, adminOnly }: Deps) {
  const fail = (c: any, status: number, message: string, extra: Record<string, unknown> = {}) =>
    c.json({ success: false, message, ...extra }, status)

  /** Which tenant is this admin call about? Super Admin must say so explicitly (?tenant_id=). */
  function targetTenant(c: any): string | null {
    const a = c.get('auth')
    if (a.tier === 'SUPER_ADMIN') {
      const q = String(c.req.query('tenant_id') || '')
      return UUID.test(q) ? q : null
    }
    return a.tenant_id || null
  }

  /** Loads tenant switches and applies the Level-1 gate. Returns a Response to send, or the row. */
  async function gate(c: any, supabase: any, tenantId: string) {
    const a = c.get('auth')
    const { data, error } = await supabase
      .from('tenants')
      .select('id, features, geofence_enabled, geofence_enforcement, geofence_version')
      .eq('id', tenantId)
      .maybeSingle()
    if (error) { console.error('geofence gate:', error.message); return { res: fail(c, 500, 'Internal server error.') } }
    if (!data) return { res: fail(c, 404, 'Not Found') }
    if (a.tier !== 'SUPER_ADMIN' && !isLevel1Enabled(data.features)) return { res: fail(c, 404, 'Not Found') }
    return { tenant: data }
  }

  const settingsOf = (t: any) => ({
    level1_enabled: isLevel1Enabled(t.features),
    geofence_enabled: t.geofence_enabled === true,
    geofence_enforcement: t.geofence_enforcement === 'AUDIT' ? 'AUDIT' : 'ENFORCE',
    geofence_version: Number(t.geofence_version) || 0,
  })

  // ---- policy for the mobile apps (any signed-in user of the tenant) -------------------
  app.get('/api/v1/geofence/policy', async (c: any) => {
    const a = c.get('auth')
    c.header('Cache-Control', 'no-store')
    try {
      const p = await loadPolicy(getSupabase(c.env), a.tenant_id, c.env?.GEOFENCE_KILL_SWITCH)
      const base = { success: true, max_stale_seconds: 900, server_time: Date.now() }
      if (!p.enforced) return c.json({ ...base, enforced: false, mode: null, version: 0, fences: [] })
      return c.json({ ...base, enforced: true, mode: p.mode, version: p.version, fences: p.fences })
    } catch (e) {
      // Never fail open silently: tell the app we could not verify, so it keeps its cached policy.
      if (!(e instanceof GeofenceUnavailable)) console.error('geofence policy:', e)
      return fail(c, 503, 'Could not load the work-zone policy. Please try again.', { code: 'GEOFENCE_UNAVAILABLE' })
    }
  })

  // ---- admin: list + settings ---------------------------------------------------------
  app.get('/api/v1/geofences', adminOnly, async (c: any) => {
    try {
      const tenantId = targetTenant(c)
      if (!tenantId) return fail(c, 400, 'tenant_id is required.')
      const supabase = getSupabase(c.env)
      const g = await gate(c, supabase, tenantId)
      if (g.res) return g.res
      const { data, error } = await supabase.from('geofences').select(FENCE_COLS).eq('tenant_id', tenantId).order('created_at', { ascending: true })
      if (error) throw error
      return c.json({ success: true, settings: settingsOf(g.tenant), geofences: data || [] })
    } catch (e: any) {
      console.error('geofences list:', e?.message || e)
      return fail(c, 500, 'Internal server error.')
    }
  })

  // NOTE: registered BEFORE '/:id' so "settings" is never read as an id.
  app.patch('/api/v1/geofences/settings', adminOnly, async (c: any) => {
    try {
      const tenantId = targetTenant(c)
      if (!tenantId) return fail(c, 400, 'tenant_id is required.')
      const parsed = settingsSchema.safeParse(await c.req.json().catch(() => ({})))
      if (!parsed.success || Object.keys(parsed.data).length === 0) return fail(c, 400, 'Nothing valid to update.')
      const supabase = getSupabase(c.env)
      const g = await gate(c, supabase, tenantId)
      if (g.res) return g.res
      const { data, error } = await supabase
        .from('tenants')
        .update(parsed.data)
        .eq('id', tenantId)
        .select('id, features, geofence_enabled, geofence_enforcement, geofence_version')
        .maybeSingle()
      if (error) throw error
      return c.json({ success: true, settings: settingsOf(data) })
    } catch (e: any) {
      console.error('geofence settings:', e?.message || e)
      return fail(c, 500, 'Internal server error.')
    }
  })

  // ---- admin: create ------------------------------------------------------------------
  app.post('/api/v1/geofences', adminOnly, async (c: any) => {
    try {
      const a = c.get('auth')
      const tenantId = targetTenant(c)
      if (!tenantId) return fail(c, 400, 'tenant_id is required.')
      const raw = await c.req.json().catch(() => null)
      const isPoly = !!raw && typeof raw === 'object' && raw.shape === 'POLYGON'
      const parsed: any = isPoly ? polygonCreateSchema.safeParse(raw) : createSchema.safeParse(raw)
      if (!parsed.success) return fail(c, 400, 'Invalid geofence: ' + parsed.error.issues.map((i: any) => i.path.join('.') || 'body').join(', '))
      const b: any = { ...parsed.data }
      let shape: 'CIRCLE' | 'POLYGON' = 'CIRCLE'
      let boundary: LatLng[] | null = null
      if (isPoly) {
        const an = analyzePolygon(b.boundary)
        if ('error' in an) return fail(c, 400, 'Invalid geofence: ' + an.error)
        shape = 'POLYGON'; boundary = b.boundary
        b.center_lat = an.center_lat; b.center_lng = an.center_lng; b.radius_m = an.radius_m
      }
      if (b.center_lat === 0 && b.center_lng === 0) return fail(c, 400, 'Invalid geofence: pick a real location on the map.')

      const supabase = getSupabase(c.env)
      const g = await gate(c, supabase, tenantId)
      if (g.res) return g.res

      const cnt = await supabase.from('geofences').select('id', { count: 'exact', head: true }).eq('tenant_id', tenantId)
      if (cnt.error) throw cnt.error
      if ((cnt.count || 0) >= MAX_FENCES_PER_TENANT) return fail(c, 400, `Limit reached (${MAX_FENCES_PER_TENANT} geofences).`)

      if (b.plant_id) {
        const p = await supabase.from('plants').select('id').eq('id', b.plant_id).eq('tenant_id', tenantId).maybeSingle()
        if (p.error) throw p.error
        if (!p.data) return fail(c, 400, 'Invalid geofence: plant not found.')
      }

      const { data, error } = await supabase
        .from('geofences')
        .insert([{
          tenant_id: tenantId,
          plant_id: b.plant_id || null,
          name: b.name,
          site_name: b.site_name ?? null,
          address: b.address ?? null,
          center_lat: b.center_lat,
          center_lng: b.center_lng,
          radius_m: b.radius_m,
          is_active: b.is_active !== false,
          shape,
          boundary,
          created_by: a.guard_id,
          updated_by: a.guard_id,
        }])
        .select(FENCE_COLS)
        .single()
      if (error) {
        if ((error as any).code === '23505') return fail(c, 409, 'A geofence with this name already exists.')
        throw error
      }
      return c.json({ success: true, geofence: data }, 201)
    } catch (e: any) {
      console.error('geofence create:', e?.message || e)
      return fail(c, 500, 'Internal server error.')
    }
  })

  // ---- admin: edit / activate / deactivate -------------------------------------------
  app.patch('/api/v1/geofences/:id', adminOnly, async (c: any) => {
    try {
      const a = c.get('auth')
      const id = String(c.req.param('id') || '')
      if (!UUID.test(id)) return fail(c, 400, 'Invalid id.')
      const tenantId = targetTenant(c)
      if (!tenantId) return fail(c, 400, 'tenant_id is required.')
      const parsed = patchSchema.safeParse(await c.req.json().catch(() => null))
      if (!parsed.success) return fail(c, 400, 'Invalid geofence: ' + parsed.error.issues.map((i) => i.path.join('.') || 'body').join(', '))
      const b: any = { ...parsed.data }
      if (Object.keys(b).length === 0) return fail(c, 400, 'Nothing to update.')
      if (b.shape === 'POLYGON' || b.boundary) {
        if (!b.boundary) return fail(c, 400, 'Invalid geofence: boundary is required.')
        if (b.shape === 'CIRCLE') return fail(c, 400, 'Invalid geofence: shape and boundary do not match.')
        const an = analyzePolygon(b.boundary)
        if ('error' in an) return fail(c, 400, 'Invalid geofence: ' + an.error)
        b.shape = 'POLYGON'
        b.center_lat = an.center_lat; b.center_lng = an.center_lng; b.radius_m = an.radius_m
      } else if (b.shape === 'CIRCLE') {
        // switching back to a circle needs the circle values
        if (b.center_lat === undefined || b.center_lng === undefined || b.radius_m === undefined) return fail(c, 400, 'Invalid geofence: circle needs centre and radius.')
        b.boundary = null
      } else if (b.center_lat !== undefined || b.center_lng !== undefined || b.radius_m !== undefined) {
        // editing a drawn boundary's centre/radius directly would desync it; boundaries are edited by redrawing
        const cur = await supabase_shape_check(getSupabase(c.env), id, tenantId)
        if (cur === 'POLYGON') return fail(c, 400, 'Invalid geofence: edit a drawn boundary by moving its corner points.')
      }
      if (b.center_lat === 0 && b.center_lng === 0) return fail(c, 400, 'Invalid geofence: pick a real location on the map.')

      const supabase = getSupabase(c.env)
      const g = await gate(c, supabase, tenantId)
      if (g.res) return g.res

      if (b.plant_id) {
        const p = await supabase.from('plants').select('id').eq('id', b.plant_id).eq('tenant_id', tenantId).maybeSingle()
        if (p.error) throw p.error
        if (!p.data) return fail(c, 400, 'Invalid geofence: plant not found.')
      }

      const { data, error } = await supabase
        .from('geofences')
        .update({ ...b, updated_by: a.guard_id })
        .eq('id', id)
        .eq('tenant_id', tenantId) // tenant isolation: another industry's id simply matches nothing
        .select(FENCE_COLS)
        .maybeSingle()
      if (error) {
        if ((error as any).code === '23505') return fail(c, 409, 'A geofence with this name already exists.')
        throw error
      }
      if (!data) return fail(c, 404, 'Not Found')
      return c.json({ success: true, geofence: data })
    } catch (e: any) {
      console.error('geofence update:', e?.message || e)
      return fail(c, 500, 'Internal server error.')
    }
  })

  // ---- admin: delete -----------------------------------------------------------------
  app.delete('/api/v1/geofences/:id', adminOnly, async (c: any) => {
    try {
      const id = String(c.req.param('id') || '')
      if (!UUID.test(id)) return fail(c, 400, 'Invalid id.')
      const tenantId = targetTenant(c)
      if (!tenantId) return fail(c, 400, 'tenant_id is required.')
      const supabase = getSupabase(c.env)
      const g = await gate(c, supabase, tenantId)
      if (g.res) return g.res
      const { data, error } = await supabase.from('geofences').delete().eq('id', id).eq('tenant_id', tenantId).select('id').maybeSingle()
      if (error) throw error
      if (!data) return fail(c, 404, 'Not Found')
      return c.json({ success: true })
    } catch (e: any) {
      console.error('geofence delete:', e?.message || e)
      return fail(c, 500, 'Internal server error.')
    }
  })
}
ROUTES_EOF
echo "wrote backend/src/geofence/routes.ts"

cat > "frontend/src/pages/GeofencingPage.tsx" <<'PAGE_EOF'
import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import L from 'leaflet';
import 'leaflet/dist/leaflet.css';
import { MapPin, Search, Crosshair, Plus, Trash2, Save, Loader2, ShieldCheck, AlertTriangle } from 'lucide-react';
import { API_V1 } from '../lib/api';
import { useAuth } from '../context/AuthContext';
import { toast } from '../components/ui/Toast';

/**
 * Industry Admin: geofence management.
 * Reachable only when Super Admin enabled the Geofencing module for this industry.
 * Talks to /api/v1/geofences (list/create/edit/delete) and /api/v1/geofences/settings.
 */

interface Fence {
  id: string;
  name: string;
  site_name: string | null;
  address: string | null;
  center_lat: number;
  center_lng: number;
  radius_m: number;
  is_active: boolean;
  shape?: 'CIRCLE' | 'POLYGON';
  boundary?: [number, number][] | null;
  created_at?: string;
  updated_at?: string;
}
interface Settings {
  level1_enabled: boolean;
  geofence_enabled: boolean;
  geofence_enforcement: 'AUDIT' | 'ENFORCE';
}
interface FormState {
  id: string | null;
  name: string;
  site_name: string;
  address: string;
  lat: string;
  lng: string;
  radius: number;
  is_active: boolean;
  shape: 'CIRCLE' | 'POLYGON';
  points: [number, number][];
}
interface Hit { label: string; lat: number; lng: number }

const EMPTY: FormState = { id: null, name: '', site_name: '', address: '', lat: '', lng: '', radius: 200, is_active: true, shape: 'CIRCLE', points: [] };
const DEFAULT_CENTER: [number, number] = [22.3072, 73.1812];
const TILE_STREET = (import.meta as any).env?.VITE_MAP_TILE_URL || 'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png';
const TILE_SAT = 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';

const validNum = (s: string, lo: number, hi: number) => {
  if (s.trim() === '') return null;
  const n = Number(s);
  return Number.isFinite(n) && n >= lo && n <= hi ? n : null;
};

const crosses = (pts: [number, number][]): boolean => {
  const n = pts.length;
  if (n < 4) return false;
  const o = (p: number[], q: number[], r: number[]) => Math.sign((q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0]));
  for (let i = 0; i < n; i++) {
    for (let j = i + 1; j < n; j++) {
      if (j === i + 1 || (i === 0 && j === n - 1)) continue;
      const a = pts[i], b = pts[(i + 1) % n], c = pts[j], d = pts[(j + 1) % n];
      if (o(a, b, c) !== o(a, b, d) && o(c, d, a) !== o(c, d, b) && o(a, b, c) !== 0 && o(a, b, d) !== 0 && o(c, d, a) !== 0 && o(c, d, b) !== 0) return true;
    }
  }
  return false;
};

const corner = (first: boolean) =>
  L.divIcon({
    className: '',
    iconSize: [18, 18],
    iconAnchor: [9, 9],
    html: `<div style="width:18px;height:18px;border-radius:50%;background:${first ? '#059669' : '#fff'};border:3px solid #2563eb;box-shadow:0 1px 5px rgba(0,0,0,.5)"></div>`,
  });

const pin = () =>
  L.divIcon({
    className: '',
    iconSize: [26, 26],
    iconAnchor: [13, 13],
    html: '<div style="width:26px;height:26px;border-radius:50%;background:#2563eb;border:3px solid #fff;box-shadow:0 2px 8px rgba(0,0,0,.45)"></div>',
  });

const GeofencingPage: React.FC = () => {
  const { token } = useAuth();
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState(false);
  const [settings, setSettings] = useState<Settings | null>(null);
  const [fences, setFences] = useState<Fence[]>([]);
  const [form, setForm] = useState<FormState>(EMPTY);
  const [q, setQ] = useState('');
  const [searching, setSearching] = useState(false);
  const [hits, setHits] = useState<Hit[]>([]);
  const [layer, setLayer] = useState<'street' | 'satellite'>('street');
  const [mapReady, setMapReady] = useState(false);

  const mapEl = useRef<HTMLDivElement | null>(null);
  const map = useRef<L.Map | null>(null);
  const street = useRef<L.TileLayer | null>(null);
  const sat = useRef<L.TileLayer | null>(null);
  const draw = useRef<{ circle?: L.Circle; marker?: L.Marker; poly?: L.Polygon; corners: L.Marker[]; others: L.Layer[] }>({ corners: [], others: [] });
  const shapeRef = useRef<'CIRCLE' | 'POLYGON'>('CIRCLE');
  const fitted = useRef(false);

  const api = useCallback(
    async (path: string, init?: RequestInit) => {
      const res = await fetch(`${API_V1}${path}`, {
        ...init,
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}`, ...(init?.headers || {}) },
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || data?.success === false) throw new Error(data?.message || `Request failed (${res.status})`);
      return data;
    },
    [token]
  );

  const load = useCallback(async () => {
    try {
      const d = await api('/geofences');
      setSettings(d.settings);
      setFences(d.geofences || []);
    } catch (e: any) {
      toast(e.message || 'Could not load geofences.', 'error');
    } finally {
      setLoading(false);
    }
  }, [api]);

  useEffect(() => { load(); }, [load]);

  /* ---------------- map init (once) ---------------- */
  // Runs again when loading finishes: the map container only exists after the first load.
  useEffect(() => {
    if (loading || !mapEl.current || map.current) return;
    const m = L.map(mapEl.current).setView(DEFAULT_CENTER, 15);
    street.current = L.tileLayer(TILE_STREET, { attribution: '&copy; OpenStreetMap', maxZoom: 19 }).addTo(m);
    sat.current = L.tileLayer(TILE_SAT, { attribution: 'Tiles &copy; Esri', maxZoom: 19 });
    m.on('click', (e: L.LeafletMouseEvent) => {
      if (shapeRef.current === 'POLYGON') {
        setForm((f) => (f.points.length >= 200 ? f : { ...f, points: [...f.points, [Number(e.latlng.lat.toFixed(6)), Number(e.latlng.lng.toFixed(6))]] }));
      } else {
        setForm((f) => ({ ...f, lat: e.latlng.lat.toFixed(6), lng: e.latlng.lng.toFixed(6) }));
      }
    });
    map.current = m;
    setTimeout(() => m.invalidateSize(), 0);
    setMapReady(true);
    return () => { m.remove(); map.current = null; draw.current = { corners: [], others: [] }; setMapReady(false); };
  }, [loading]);

  useEffect(() => {
    const m = map.current;
    if (!m || !street.current || !sat.current) return;
    if (layer === 'satellite') { m.removeLayer(street.current); sat.current.addTo(m); }
    else { m.removeLayer(sat.current); street.current.addTo(m); }
  }, [layer, mapReady]);

  /* ---------------- draw the geofence being edited (circle + draggable pin) ---------------- */
  const lat = validNum(form.lat, -90, 90);
  const lng = validNum(form.lng, -180, 180);
  useEffect(() => {
    const m = map.current;
    if (!m) return;
    const d = draw.current;
    if (form.shape !== 'CIRCLE' || lat === null || lng === null) {
      d.circle?.remove(); d.marker?.remove(); d.circle = undefined; d.marker = undefined;
      return;
    }
    const ll = L.latLng(lat, lng);
    if (!d.circle) d.circle = L.circle(ll, { radius: form.radius, color: '#2563eb', weight: 2, fillOpacity: 0.18 }).addTo(m);
    else d.circle.setLatLng(ll).setRadius(form.radius);
    if (!d.marker) {
      d.marker = L.marker(ll, { icon: pin(), draggable: true }).addTo(m);
      d.marker.on('drag', (e: any) => d.circle?.setLatLng(e.target.getLatLng()));
      d.marker.on('dragend', (e: any) => {
        const p = e.target.getLatLng();
        setForm((f) => ({ ...f, lat: p.lat.toFixed(6), lng: p.lng.toFixed(6) }));
      });
    } else d.marker.setLatLng(ll);
  }, [lat, lng, form.radius, form.shape, mapReady]);

  /* ---------------- boundary (polygon) being drawn: shape + draggable corner points ---------------- */
  useEffect(() => {
    shapeRef.current = form.shape;
    const m = map.current;
    if (!m) return;
    const d = draw.current;
    d.poly?.remove(); d.poly = undefined;
    d.corners.forEach((c) => c.remove()); d.corners = [];
    if (form.shape !== 'POLYGON' || form.points.length === 0) return;
    const pts = form.points;
    const style = { color: '#2563eb', weight: 3, fillOpacity: 0.18 };
    d.poly = (pts.length >= 3 ? L.polygon(pts, style) : L.polyline(pts, style) as any).addTo(m);
    d.corners = pts.map((p, i) => {
      const mk = L.marker(p, { icon: corner(i === 0), draggable: true, title: 'Drag to move. Right-click or long-press to delete.' }).addTo(m);
      mk.on('drag', (e: any) => {
        const ll = e.target.getLatLng();
        const next = pts.map((q, k) => (k === i ? [ll.lat, ll.lng] : q)) as [number, number][];
        d.poly?.setLatLngs(next as any);
      });
      mk.on('dragend', (e: any) => {
        const ll = e.target.getLatLng();
        setForm((f) => ({ ...f, points: f.points.map((q, k) => (k === i ? [Number(ll.lat.toFixed(6)), Number(ll.lng.toFixed(6))] : q)) as [number, number][] }));
      });
      mk.on('contextmenu', () => setForm((f) => ({ ...f, points: f.points.filter((_, k) => k !== i) })));
      return mk;
    });
  }, [form.shape, form.points, mapReady]);

  /* ---------------- draw the other saved geofences ---------------- */
  useEffect(() => {
    const m = map.current;
    if (!m) return;
    draw.current.others.forEach((c) => c.remove());
    draw.current.others = fences
      .filter((f) => f.id !== form.id)
      .map((f) => {
        const st = {
          color: f.is_active ? '#059669' : '#94a3b8',
          weight: 2,
          dashArray: f.is_active ? undefined : '6 6',
          fillOpacity: f.is_active ? 0.1 : 0.04,
        };
        const layer: L.Layer =
          f.shape === 'POLYGON' && f.boundary && f.boundary.length >= 3
            ? L.polygon(f.boundary, st)
            : L.circle([f.center_lat, f.center_lng], { radius: f.radius_m, ...st });
        return (layer as any).bindTooltip(f.name + (f.is_active ? '' : ' (inactive)')).addTo(m) as L.Layer;
      });
    if (!fitted.current && fences.length > 0) {
      fitted.current = true;
      const b = L.latLngBounds(fences.map((f) => [f.center_lat, f.center_lng] as [number, number]));
      m.fitBounds(b.pad(0.4), { maxZoom: 17 });
    }
  }, [fences, form.id, mapReady]);

  /* ---------------- actions ---------------- */
  const flyTo = (la: number, ln: number, zoom = 17) => map.current?.flyTo([la, ln], zoom);

  const edit = (f: Fence) => {
    const poly = f.shape === 'POLYGON' && !!f.boundary && f.boundary.length >= 3;
    setForm({
      id: f.id, name: f.name, site_name: f.site_name || '', address: f.address || '',
      lat: String(f.center_lat), lng: String(f.center_lng), radius: poly ? 200 : f.radius_m, is_active: f.is_active,
      shape: poly ? 'POLYGON' : 'CIRCLE', points: poly ? (f.boundary as [number, number][]) : [],
    });
    if (poly) map.current?.fitBounds(L.latLngBounds(f.boundary as [number, number][]).pad(0.4), { maxZoom: 18 });
    else flyTo(f.center_lat, f.center_lng, 17);
  };

  const search = async (e: React.FormEvent) => {
    e.preventDefault();
    const text = q.trim();
    if (text.length < 3) return;
    setSearching(true);
    setHits([]);
    try {
      let out: Hit[] = [];
      const nr = await fetch(
        `https://nominatim.openstreetmap.org/search?${new URLSearchParams({ format: 'jsonv2', q: text, limit: '6', countrycodes: 'in', 'accept-language': 'en' })}`,
        { headers: { Accept: 'application/json' } }
      );
      if (nr.ok) {
        const j = await nr.json();
        out = (Array.isArray(j) ? j : []).map((r: any) => ({ label: r.display_name, lat: Number(r.lat), lng: Number(r.lon) }));
      }
      if (out.length === 0) {
        const pr = await fetch(`https://photon.komoot.io/api/?${new URLSearchParams({ q: text, limit: '6', lang: 'en' })}`);
        if (pr.ok) {
          const j = await pr.json();
          out = (j?.features || []).map((x: any) => {
            const p = x.properties || {};
            return {
              label: [p.name, p.street, p.city || p.county, p.state].filter(Boolean).join(', '),
              lat: Number(x.geometry?.coordinates?.[1]),
              lng: Number(x.geometry?.coordinates?.[0]),
            };
          });
        }
      }
      out = out.filter((h) => Number.isFinite(h.lat) && Number.isFinite(h.lng));
      setHits(out);
      if (out.length === 0) toast('No places found. Try a more specific name, or click the map.', 'info');
    } catch {
      toast('Search is unavailable right now. You can still click on the map.', 'error');
    } finally {
      setSearching(false);
    }
  };

  const pick = (h: Hit) => {
    setForm((f) => ({ ...f, ...(f.shape === 'CIRCLE' ? { lat: h.lat.toFixed(6), lng: h.lng.toFixed(6) } : {}), address: f.address || h.label }));
    flyTo(h.lat, h.lng, 17);
    setHits([]);
  };

  const useMyLocation = () => {
    if (!navigator.geolocation) return toast('Location is not available in this browser.', 'error');
    navigator.geolocation.getCurrentPosition(
      (p) => {
        setForm((f) => (f.shape === 'CIRCLE' ? { ...f, lat: p.coords.latitude.toFixed(6), lng: p.coords.longitude.toFixed(6) } : f));
        flyTo(p.coords.latitude, p.coords.longitude, 17);
      },
      () => toast('Could not get your location. Allow location access, or click the map.', 'error'),
      { enableHighAccuracy: true, timeout: 10000 }
    );
  };

  const save = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!form.name.trim()) return toast('Please enter a geofence name.', 'error');
    const common = { name: form.name.trim(), site_name: form.site_name.trim() || null, address: form.address.trim() || null, is_active: form.is_active };
    let body: Record<string, unknown>;
    if (form.shape === 'POLYGON') {
      if (form.points.length < 3) return toast('Click at least 3 corner points on the map to draw the boundary.', 'error');
      if (crosses(form.points)) return toast('The boundary lines cross each other. Move the corner points so they do not cross.', 'error');
      body = { ...common, shape: 'POLYGON', boundary: form.points };
    } else {
      if (lat === null || lng === null) return toast('Please pick a location: search, click the map, or enter valid latitude and longitude.', 'error');
      if (lat === 0 && lng === 0) return toast('Please pick a real location on the map.', 'error');
      if (!(form.radius >= 25 && form.radius <= 5000)) return toast('Radius must be between 25 and 5000 metres.', 'error');
      body = { ...common, ...(form.id ? { shape: 'CIRCLE' } : {}), center_lat: lat, center_lng: lng, radius_m: Math.round(form.radius) };
    }
    setBusy(true);
    try {
      const d = await api(form.id ? `/geofences/${form.id}` : '/geofences', { method: form.id ? 'PATCH' : 'POST', body: JSON.stringify(body) });
      toast(form.id ? 'Geofence updated.' : 'Geofence created.', 'success');
      await load();
      if (d?.geofence) edit(d.geofence);
    } catch (err: any) {
      toast(err.message || 'Could not save geofence.', 'error');
    } finally {
      setBusy(false);
    }
  };

  const remove = async (f: Fence) => {
    if (!window.confirm(`Delete geofence "${f.name}"? This cannot be undone.`)) return;
    setBusy(true);
    try {
      await api(`/geofences/${f.id}`, { method: 'DELETE' });
      toast('Geofence deleted.', 'success');
      if (form.id === f.id) setForm(EMPTY);
      await load();
    } catch (err: any) {
      toast(err.message || 'Could not delete geofence.', 'error');
    } finally {
      setBusy(false);
    }
  };

  const setActive = async (f: Fence, is_active: boolean) => {
    setBusy(true);
    try {
      await api(`/geofences/${f.id}`, { method: 'PATCH', body: JSON.stringify({ is_active }) });
      if (form.id === f.id) setForm((x) => ({ ...x, is_active }));
      await load();
    } catch (err: any) {
      toast(err.message || 'Could not update geofence.', 'error');
    } finally {
      setBusy(false);
    }
  };

  const patchSettings = async (patch: Partial<Pick<Settings, 'geofence_enabled' | 'geofence_enforcement'>>) => {
    setBusy(true);
    try {
      const d = await api('/geofences/settings', { method: 'PATCH', body: JSON.stringify(patch) });
      setSettings(d.settings);
      toast('Geofencing settings saved.', 'success');
    } catch (err: any) {
      toast(err.message || 'Could not save settings.', 'error');
    } finally {
      setBusy(false);
    }
  };

  const toggleEnabled = () => {
    if (!settings) return;
    const next = !settings.geofence_enabled;
    if (next && !window.confirm(
      'Turn geofencing ON?\n\nOnce on (and at least one geofence is active), guards who are outside every active geofence are locked out of the Rakshak apps until they return inside a work zone.'
    )) return;
    patchSettings({ geofence_enabled: next });
  };

  const activeCount = useMemo(() => fences.filter((f) => f.is_active).length, [fences]);

  if (loading) {
    return <div className="page flex items-center gap-2 text-sm text-slate-500"><Loader2 className="h-4 w-4 animate-spin" /> Loading geofencing…</div>;
  }

  const enabled = settings?.geofence_enabled === true;
  const enforced = enabled && activeCount > 0;

  return (
    <div className="page space-y-5">
      {/* ---- master settings ---- */}
      <section className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
        <div className="flex flex-wrap items-start justify-between gap-4">
          <div className="min-w-0">
            <h1 className="flex items-center gap-2 text-lg font-extrabold text-slate-900">
              <ShieldCheck className="h-5 w-5 text-brand-600" /> Geofencing
            </h1>
            <p className="mt-1 max-w-2xl text-sm text-slate-600">
              Limit work in the Rakshak apps to your approved sites. When geofencing is on, guards outside every active geofence cannot check in,
              patrol, scan or report until they enter an approved zone. Enforcement is applied by the Rakshak mobile apps once updated to a geofence-aware version.
            </p>
          </div>
          <div className="flex flex-wrap items-center gap-3">
            <span className={enforced ? 'badge-ok' : enabled ? 'badge-warn' : 'badge-mute'}>
              {enforced ? 'Active' : enabled ? 'On — waiting for an active geofence' : 'Off'}
            </span>
            <button type="button" disabled={busy} onClick={toggleEnabled} className={enabled ? 'btn-ghost' : 'btn-primary'}>
              {enabled ? 'Turn off' : 'Turn on'}
            </button>
          </div>
        </div>

        {enabled && activeCount === 0 && (
          <div className="mt-4 flex items-start gap-2 rounded-xl border border-amber-200 bg-amber-50 p-3 text-xs text-amber-900">
            <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0" />
            Geofencing is on, but there is no active geofence yet, so nothing is restricted. Create and activate at least one geofence below.
          </div>
        )}

        <div className="mt-4 grid gap-3 sm:max-w-md">
          <div>
            <label className="label">When a guard is outside every geofence</label>
            <select
              className="field"
              disabled={busy}
              value={settings?.geofence_enforcement || 'ENFORCE'}
              onChange={(e) => patchSettings({ geofence_enforcement: e.target.value === 'AUDIT' ? 'AUDIT' : 'ENFORCE' })}
            >
              <option value="ENFORCE">Block the app (lock out)</option>
              <option value="AUDIT">Only record it (trial mode, nobody is blocked)</option>
            </select>
          </div>
        </div>
      </section>

      <div className="grid gap-5 lg:grid-cols-[minmax(0,1fr)_380px]">
        {/* ---- map ---- */}
        <section className="rounded-2xl border border-slate-200 bg-white p-4 shadow-xs">
          <form onSubmit={search} className="flex flex-wrap gap-2">
            <input
              className="field min-w-0 flex-1"
              placeholder="Search an address or site name, then press Enter"
              value={q}
              onChange={(e) => setQ(e.target.value)}
            />
            <button type="submit" disabled={searching || q.trim().length < 3} className="btn-soft">
              {searching ? <Loader2 className="h-4 w-4 animate-spin" /> : <Search className="h-4 w-4" />} Search
            </button>
            <button type="button" onClick={useMyLocation} className="btn-ghost" title="Use my current location">
              <Crosshair className="h-4 w-4" /> My location
            </button>
          </form>

          {hits.length > 0 && (
            <ul className="mt-2 max-h-48 divide-y divide-slate-100 overflow-auto rounded-xl border border-slate-200 text-sm">
              {hits.map((h, i) => (
                <li key={i}>
                  <button type="button" onClick={() => pick(h)} className="flex w-full items-start gap-2 px-3 py-2 text-left hover:bg-slate-50">
                    <MapPin className="mt-0.5 h-4 w-4 shrink-0 text-brand-600" /> <span>{h.label}</span>
                  </button>
                </li>
              ))}
            </ul>
          )}

          <div className="relative isolate mt-3 overflow-hidden rounded-xl border border-slate-200">
            <div ref={mapEl} className="h-[420px] w-full" />
            <div className="absolute right-3 top-3 z-[500] flex overflow-hidden rounded-lg border border-slate-300 bg-white text-xs font-bold shadow">
              <button type="button" onClick={() => setLayer('street')} className={`px-3 py-1.5 ${layer === 'street' ? 'bg-brand-600 text-white' : 'text-slate-700'}`}>Map</button>
              <button type="button" onClick={() => setLayer('satellite')} className={`px-3 py-1.5 ${layer === 'satellite' ? 'bg-brand-600 text-white' : 'text-slate-700'}`}>Satellite</button>
            </div>
          </div>
          <p className="mt-2 text-xs text-slate-500">Circle: click the map to place the centre, or drag the blue pin. Boundary: click corners around the site. Green circles are your other active geofences; grey dashed ones are inactive.</p>
        </section>

        {/* ---- form ---- */}
        <section className="rounded-2xl border border-slate-200 bg-white p-4 shadow-xs">
          <div className="mb-3 flex items-center justify-between">
            <h2 className="text-sm font-extrabold text-slate-900">{form.id ? 'Edit geofence' : 'New geofence'}</h2>
            {form.id && (
              <button type="button" className="text-xs font-bold text-brand-700 hover:underline" onClick={() => setForm(EMPTY)}>
                + New instead
              </button>
            )}
          </div>
          <form onSubmit={save} className="space-y-3">
            <div>
              <label className="label">Geofence name *</label>
              <input className="field" maxLength={120} value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} placeholder="e.g. Main gate" />
            </div>
            <div>
              <label className="label">Site / plant name</label>
              <input className="field" maxLength={160} value={form.site_name} onChange={(e) => setForm({ ...form, site_name: e.target.value })} />
            </div>
            <div>
              <label className="label">Address</label>
              <input className="field" maxLength={400} value={form.address} onChange={(e) => setForm({ ...form, address: e.target.value })} />
            </div>
            <div>
              <label className="label">Area type</label>
              <div className="flex overflow-hidden rounded-xl border border-slate-200 text-sm font-bold">
                <button type="button" onClick={() => setForm({ ...form, shape: 'CIRCLE' })} className={`flex-1 px-3 py-2 ${form.shape === 'CIRCLE' ? 'bg-brand-600 text-white' : 'bg-white text-slate-700'}`}>Circle</button>
                <button type="button" onClick={() => setForm({ ...form, shape: 'POLYGON' })} className={`flex-1 px-3 py-2 ${form.shape === 'POLYGON' ? 'bg-brand-600 text-white' : 'bg-white text-slate-700'}`}>Boundary (draw)</button>
              </div>
            </div>
            {form.shape === 'POLYGON' ? (
              <div className="rounded-xl border border-slate-200 bg-slate-50 p-3 text-xs text-slate-600">
                <p className="font-semibold text-slate-800">{form.points.length} corner point{form.points.length === 1 ? '' : 's'}</p>
                <p className="mt-1">Click the map to add corners one after another around the site (in order, like walking its fence). Drag a corner to adjust it; right-click a corner to delete it. Needs at least 3.</p>
                {crosses(form.points) && <p className="mt-2 font-bold text-rose-700">The lines cross each other. Move the corners so they do not cross.</p>}
                <div className="mt-2 flex gap-2">
                  <button type="button" className="btn-ghost !min-h-0 px-3 py-1.5 text-xs" disabled={form.points.length === 0} onClick={() => setForm({ ...form, points: form.points.slice(0, -1) })}>Undo last point</button>
                  <button type="button" className="btn-ghost !min-h-0 px-3 py-1.5 text-xs" disabled={form.points.length === 0} onClick={() => setForm({ ...form, points: [] })}>Clear</button>
                </div>
              </div>
            ) : (
            <>
            <div className="grid grid-cols-2 gap-3">
              <div>
                <label className="label">Latitude *</label>
                <input className="field" inputMode="decimal" value={form.lat} onChange={(e) => setForm({ ...form, lat: e.target.value })} placeholder="22.3072" />
              </div>
              <div>
                <label className="label">Longitude *</label>
                <input className="field" inputMode="decimal" value={form.lng} onChange={(e) => setForm({ ...form, lng: e.target.value })} placeholder="73.1812" />
              </div>
            </div>
            <div>
              <label className="label">Radius: {form.radius} m</label>
              <input type="range" min={25} max={2000} step={5} value={Math.min(form.radius, 2000)} onChange={(e) => setForm({ ...form, radius: Number(e.target.value) })} className="w-full accent-brand-600" />
              <input className="field mt-2" type="number" min={25} max={5000} value={form.radius} onChange={(e) => setForm({ ...form, radius: Number(e.target.value) || 0 })} />
              <p className="mt-1 text-[11px] text-slate-500">25 – 5000 metres. Allow for GPS error: very small circles can wrongly lock people out.</p>
            </div>
            </>
            )}
            <label className="flex cursor-pointer items-center gap-2 text-sm font-semibold text-slate-700">
              <input type="checkbox" className="h-4 w-4 accent-brand-600" checked={form.is_active} onChange={(e) => setForm({ ...form, is_active: e.target.checked })} />
              Active
            </label>
            <button type="submit" disabled={busy} className="btn-primary w-full">
              {busy ? <Loader2 className="h-4 w-4 animate-spin" /> : form.id ? <Save className="h-4 w-4" /> : <Plus className="h-4 w-4" />}
              {form.id ? 'Save changes' : 'Create geofence'}
            </button>
          </form>
        </section>
      </div>

      {/* ---- list ---- */}
      <section className="rounded-2xl border border-slate-200 bg-white shadow-xs">
        <div className="flex items-center justify-between border-b border-slate-100 px-4 py-3">
          <h2 className="text-sm font-extrabold text-slate-900">Your geofences ({fences.length})</h2>
          <span className="text-xs text-slate-500">{activeCount} active</span>
        </div>
        {fences.length === 0 ? (
          <p className="px-4 py-8 text-center text-sm text-slate-500">No geofences yet. Search a site or click the map, then create one.</p>
        ) : (
          <div className="table-wrap rounded-none border-0">
            <table>
              <thead>
                <tr><th>Name</th><th>Site</th><th>Area</th><th>Centre</th><th>Status</th><th></th></tr>
              </thead>
              <tbody>
                {fences.map((f) => (
                  <tr key={f.id} className={form.id === f.id ? 'bg-brand-50/50' : ''}>
                    <td className="font-semibold text-slate-900">{f.name}</td>
                    <td>{f.site_name || '—'}</td>
                    <td>{f.shape === 'POLYGON' ? `Boundary (${f.boundary?.length ?? 0} pts)` : `${f.radius_m} m`}</td>
                    <td className="font-mono text-xs">{f.center_lat.toFixed(5)}, {f.center_lng.toFixed(5)}</td>
                    <td>
                      <label className="inline-flex cursor-pointer items-center gap-2 text-xs font-semibold">
                        <input type="checkbox" className="h-4 w-4 accent-brand-600" checked={f.is_active} disabled={busy} onChange={(e) => setActive(f, e.target.checked)} />
                        {f.is_active ? 'Active' : 'Inactive'}
                      </label>
                    </td>
                    <td className="whitespace-nowrap text-right">
                      <button type="button" className="btn-ghost !min-h-0 px-3 py-1.5 text-xs" onClick={() => edit(f)}>Edit</button>{' '}
                      <button type="button" className="btn-ghost !min-h-0 px-3 py-1.5 text-xs text-rose-700" disabled={busy} onClick={() => remove(f)}>
                        <Trash2 className="h-3.5 w-3.5" />
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </div>
  );
};

export default GeofencingPage;
PAGE_EOF
echo "wrote frontend/src/pages/GeofencingPage.tsx"

echo
echo "NEXT:"
echo "  1) Supabase SQL editor: paste the contents of SQL/015_geofence_boundary.sql and Run (expect 'Success')"
echo "  2) cd backend  && npx tsc --noEmit && cd .."
echo "  3) cd frontend && npm run build   && cd .."
echo "  4) git add backend/src/geofence frontend/src/pages/GeofencingPage.tsx SQL/015_* phase1_step3b_geofence_boundary.sh"
echo "     git commit -m 'phase1: boundary geofences + fix blank map' && git push origin HEAD:dev"
