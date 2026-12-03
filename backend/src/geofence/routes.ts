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
import { geofenceDecide, fixFromBody } from './enforce'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const MAX_FENCES_PER_TENANT = 50
// what the app says happened -> how it is stored (the server decides Blocked / Trial / allowed itself)
const REPORT_OPS: Record<string, string> = { EXIT: 'app/zone-exit', OPEN: 'app/zone-open', MODE: 'app/zone-mode', STILL: 'app/zone-still', ENTER: 'app/zone-enter' }
// The SERVER decides when an incident ends: when a guard is verified INSIDE the zone and their latest zone event is an
// "outside" one (last 24 h), store ONE "came back inside". Nothing depends on what the phone remembers (logout, app closed,
// phone data cleared) and a duplicate can never be stored.
async function closeOpenIncident(sb: any, a: any, fix: any, build: string | undefined) {
  const since = new Date(Date.now() - 24 * 3600_000).toISOString()
  const q = await sb.from('geofence_events').select('id, op').eq('tenant_id', a.tenant_id).eq('guard_id', a.guard_id)
    .gte('created_at', since).or('decision.in.(BLOCK,AUDIT_BLOCK),op.eq.app/zone-enter').order('created_at', { ascending: false }).limit(1)
  const last = q?.data?.[0]
  if (q?.error || !last || last.op === 'app/zone-enter') return
  const row: any = {
    tenant_id: a.tenant_id, guard_id: a.guard_id, op: 'app/zone-enter', decision: 'ALLOW', code: null, fence_id: null,
    distance_m: null, accuracy_m: fix?.accuracy_m ?? null, is_mocked: false, app_build: String(build || '').slice(0, 40) || null,
    lat: fix?.lat ?? null, lng: fix?.lng ?? null,
  }
  let r: any = await sb.from('geofence_events').insert([row])
  if (r?.error && /\b(lat|lng)\b/.test(String(r.error.message || ''))) { delete row.lat; delete row.lng; r = await sb.from('geofence_events').insert([row]) }
  if (r?.error) console.error('geofence close incident:', r.error.message)
}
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

  // ---- the apps report where they are when OUTSIDE the zone (so Block-mode locks and "app opened outside" are seen) ----
  // The server re-checks the position with its own rules; the app only says where the phone is. Never fails the app.
  app.post('/api/v1/geofence/report', async (c: any) => {
    try {
      const a = c.get('auth')
      const body = await c.req.json().catch(() => null)
      const fix = fixFromBody(body) // null = the app had no GPS: recorded as "No GPS signal"
      const kind = String(body?.kind || '').toUpperCase()
      // ENTER / HELLO only say "I am inside": the server verifies it itself and records the return (below), nothing else.
      const op = kind === 'ENTER' || kind === 'HELLO' ? 'app/zone-still' : (REPORT_OPS[kind] || 'app/zone-still')
      const sb = getSupabase(c.env)
      const r = await geofenceDecide(c, sb, a, fix, op)
      const inside = r.decision.allowed === true
      if (inside && r.mode && fix && a.guard_id && (kind === 'ENTER' || kind === 'HELLO' || kind === 'STILL' || kind === '')) {
        await closeOpenIncident(sb, a, fix, c.req?.header?.('X-App-Build'))
      }
      return c.json({ success: true, inside })
    } catch (e: any) {
      if (!(e instanceof GeofenceUnavailable)) console.error('geofence report:', e?.message || e)
      return c.json({ success: true, recorded: false })
    }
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

  // ---- admin: recent violations for the "Geofence alerts" page -------------------------
  app.get('/api/v1/geofence/events', adminOnly, async (c: any) => {
    try {
      const tenantId = targetTenant(c)
      if (!tenantId) return fail(c, 400, 'tenant_id is required.')
      const supabase = getSupabase(c.env)
      const g = await gate(c, supabase, tenantId)
      if (g.res) return g.res
      const days = Math.min(90, Math.max(1, parseInt(String(c.req.query('days') || '7'), 10) || 7))
      const since = new Date(Date.now() - days * 86400000).toISOString()
      const base = 'id, guard_id, op, decision, code, distance_m, accuracy_m, is_mocked, created_at'
      const run = (cols: string) => supabase.from('geofence_events').select(cols)
        .eq('tenant_id', tenantId).or('decision.in.(BLOCK,AUDIT_BLOCK),op.eq.app/zone-enter').gte('created_at', since)
        .order('created_at', { ascending: false }).limit(500)
      let hasLocation = true
      let q: any = await run(`${base}, lat, lng`)
      if (q.error) { hasLocation = false; q = await run(base) } // SQL 016 not run yet
      if (q.error) throw q.error
      const rows: any[] = q.data || []
      const ids = [...new Set(rows.map((r) => r.guard_id).filter(Boolean))] as string[]
      const names = new Map<string, { name: string; code: string }>()
      if (ids.length) {
        const gr = await supabase.from('guards').select('guard_id, full_name, employee_code').eq('tenant_id', tenantId).in('guard_id', ids)
        for (const x of gr.data || []) names.set(String(x.guard_id), { name: x.full_name || '', code: x.employee_code || '' })
      }
      const fr = await supabase.from('geofences').select('id, name, center_lat, center_lng, radius_m, shape, boundary, is_active').eq('tenant_id', tenantId)
      const events = rows.map((r) => ({
        id: r.id,
        at: r.created_at,
        guard_id: r.guard_id,
        guard_name: names.get(String(r.guard_id))?.name || '',
        employee_code: names.get(String(r.guard_id))?.code || '',
        op: r.op,
        decision: r.decision,
        code: r.code,
        distance_m: r.distance_m,
        accuracy_m: r.accuracy_m,
        is_mocked: r.is_mocked === true,
        lat: hasLocation ? r.lat ?? null : null,
        lng: hasLocation ? r.lng ?? null : null,
      }))
      return c.json({ success: true, days, has_location: hasLocation, truncated: rows.length >= 500, events, fences: fr.data || [] })
    } catch (e: any) {
      console.error('geofence events:', e?.message || e)
      return fail(c, 500, 'Internal server error.')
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
