#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 1 / STEP 2 : geofence backend (Level 1 flag + admin API + policy API)
#
# ADDS (nothing existing is removed or changed in behaviour):
#   backend/src/geofence/policy.ts   rules: L1 + L2 + active fence => enforced
#   backend/src/geofence/routes.ts   GET /geofence/policy, CRUD /geofences, PATCH /geofences/settings
#   backend/src/index.ts             2 tiny edits: one import line, one mount line
#
# SAFE BY DEFAULT: no existing endpoint starts blocking anything. The new endpoints
# answer 404 to Industry Admins until Super Admin sets features.module_geofencing.enabled = true.
# The policy endpoint returns enforced:false for everyone until L1 + L2 + a fence all exist.
#
# Usage from the repo ROOT:
#   bash phase1_step2_geofence_backend.sh          -> DRY RUN
#   bash phase1_step2_geofence_backend.sh --apply  -> install (backup kept)
#   bash phase1_step2_geofence_backend.sh --undo   -> remove the new files, restore index.ts
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac

IDX="backend/src/index.ts"
DIR="backend/src/geofence"
BK="_phase0_backup/phase1_step2/$IDX"
[ -f "$IDX" ] || { echo "ERROR: run from the repo root ($IDX not found)."; exit 1; }

if [ "$MODE" = undo ]; then
  [ -f "$BK" ] && cp "$BK" "$IDX" && echo "restored $IDX"
  rm -f "$DIR/policy.ts" "$DIR/routes.ts"
  rmdir "$DIR" 2>/dev/null || true
  echo "removed $DIR"
  exit 0
fi

python3 - "$MODE" "$IDX" "$BK" <<'PY'
import sys, os, shutil
mode, path, bk = sys.argv[1:4]
raw = open(path, encoding='utf-8', newline='').read()
crlf = '\r\n' in raw
s = raw.replace('\r\n', '\n')

IMP_ANCHOR = "import { createClient } from '@supabase/supabase-js'\n"
IMP_NEW    = IMP_ANCHOR + "import { registerGeofenceRoutes } from './geofence/routes'\n"
MNT_ANCHOR = "const incidentsMod = requireModule('module_incidents')\n"
MNT_NEW    = MNT_ANCHOR + "\n// PHASE1: geofence admin + policy API (must stay AFTER the global requireAuth middleware above)\nregisterGeofenceRoutes(app, { getSupabase, adminOnly: adminTiers })\n"

if 'registerGeofenceRoutes' in s:
    print("[skip] index.ts already patched"); sys.exit(0)
for name, a in (("import anchor", IMP_ANCHOR), ("mount anchor", MNT_ANCHOR)):
    if s.count(a) != 1:
        print(f"[ERROR] {name}: expected exactly 1 match, found {s.count(a)}. NOT patching (file differs from what I audited)."); sys.exit(2)
if s.index(MNT_ANCHOR) < s.index("app.use('/api/v1/*'"):
    print("[ERROR] mount point is before the auth middleware. NOT patching."); sys.exit(2)

out = s.replace(IMP_ANCHOR, IMP_NEW).replace(MNT_ANCHOR, MNT_NEW)
print("  index.ts: add 1 import line + 1 mount line")
if mode == "apply":
    os.makedirs(os.path.dirname(bk), exist_ok=True)
    if not os.path.exists(bk): shutil.copy2(path, bk)
    if crlf: out = out.replace('\n', '\r\n')
    open(path, 'w', encoding='utf-8', newline='').write(out)
    print(f"patched {path}   (backup: {bk})")
PY

echo "  new file: $DIR/policy.ts"
echo "  new file: $DIR/routes.ts"
if [ "$MODE" = dry ]; then echo; echo "DRY RUN ONLY - nothing changed. Re-run with --apply."; exit 0; fi

mkdir -p "$DIR"
cat > "$DIR/policy.ts" <<'GEOFENCEEOF'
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
GEOFENCEEOF
cat > "$DIR/routes.ts" <<'GEOFENCEEOF'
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
import { isLevel1Enabled, loadPolicy, GeofenceUnavailable } from './policy'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const MAX_FENCES_PER_TENANT = 50
const FENCE_COLS = 'id, tenant_id, plant_id, name, site_name, address, center_lat, center_lng, radius_m, is_active, created_by, updated_by, created_at, updated_at'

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
const patchSchema = createSchema.partial()
const settingsSchema = z.object({
  geofence_enabled: z.boolean().optional(),
  geofence_enforcement: z.enum(['AUDIT', 'ENFORCE']).optional(),
})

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
      const parsed = createSchema.safeParse(await c.req.json().catch(() => null))
      if (!parsed.success) return fail(c, 400, 'Invalid geofence: ' + parsed.error.issues.map((i) => i.path.join('.') || 'body').join(', '))
      const b = parsed.data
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
      const b = parsed.data
      if (Object.keys(b).length === 0) return fail(c, 400, 'Nothing to update.')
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
GEOFENCEEOF

echo
echo "DONE. Verify:"
echo "  cd backend && npm install && npx tsc --noEmit      (no NEW errors)"
echo "Undo:  bash phase1_step2_geofence_backend.sh --undo"
