// =============================================================================
// Assignment groups (PHASE12_INCIDENT_GROUPS)
//   A group is a named team (e.g. "Security Control Room") with members and its own To / CC mail IDs.
//   An incident can be sent to a group; the alert mail goes to the group's members + mail IDs.
//
//   GET    /api/v1/assignment-groups       incident users (names only) / admins (full detail)
//   POST   /api/v1/assignment-groups       admin tiers
//   PATCH  /api/v1/assignment-groups/:id   admin tiers
//   DELETE /api/v1/assignment-groups/:id   admin tiers (refused while open incidents still use it)
//
// All of it answers 404 unless the Super Admin switched "Assignment groups" on for the industry.
// =============================================================================
import { z } from 'zod'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const MAX_GROUPS_PER_TENANT = 100
const MAX_MEMBERS = 200

type Deps = {
  getSupabase: (env: any) => any
  adminOnly: any
  gate: any                       // tenant switch: Assignment groups
  incidentsMod: any               // tenant owns the incident module
  splitEmails: (raw: any) => string[]
}

const bodySchema = z.object({
  name: z.string().trim().min(1).max(80),
  description: z.string().trim().max(300).optional().nullable(),
  to_emails: z.string().max(2000).optional().nullable(),
  cc_emails: z.string().max(2000).optional().nullable(),
  member_ids: z.array(z.string().regex(UUID)).max(MAX_MEMBERS).optional(),
  is_active: z.boolean().optional(),
})

export function registerGroupRoutes(app: any, { getSupabase, adminOnly, gate, incidentsMod, splitEmails }: Deps) {
  const fail = (c: any, status: number, message: string) => c.json({ success: false, message }, status)
  const isAdmin = (a: any) => a.tier === 'SUPER_ADMIN' || a.tier === 'INDUSTRY_ADMIN'

  function targetTenant(c: any): string | null {
    const a = c.get('auth')
    if (a.tier === 'SUPER_ADMIN') {
      const q = String(c.req.query('tenant_id') || '')
      return UUID.test(q) ? q : (a.tenant_id || null)
    }
    return a.tenant_id || null
  }
  const missingTable = (e: any) => /assignment_groups/.test(String(e?.message || '')) && /(does not exist|schema cache|find the table)/i.test(String(e?.message || ''))
  const cleanMails = (raw: any) => splitEmails(raw).join(', ')

  // users of this industry that may be put in a group
  async function validMembers(sb: any, tenantId: string, ids: string[]): Promise<string[]> {
    if (ids.length === 0) return []
    const r = await sb.from('guards').select('guard_id').eq('tenant_id', tenantId).in('guard_id', ids)
    const ok = new Set((r.data || []).map((g: any) => String(g.guard_id)))
    return ids.filter((i) => ok.has(i))
  }

  app.on('GET', '/api/v1/assignment-groups', incidentsMod, gate)
  app.on('POST', '/api/v1/assignment-groups', adminOnly, incidentsMod, gate)
  app.on('PATCH', '/api/v1/assignment-groups/:id', adminOnly, incidentsMod, gate)
  app.on('DELETE', '/api/v1/assignment-groups/:id', adminOnly, incidentsMod, gate)

  app.get('/api/v1/assignment-groups', async (c: any) => {
    const a = c.get('auth')
    const tenantId = targetTenant(c)
    if (!tenantId) return c.json({ success: true, groups: [] })
    const sb = getSupabase(c.env)
    const r = await sb.from('assignment_groups')
      .select('id, name, description, to_emails, cc_emails, member_ids, is_active, created_at')
      .eq('tenant_id', tenantId).order('name', { ascending: true })
    if (r.error) {
      if (missingTable(r.error)) return c.json({ success: true, groups: [], setup_needed: 'Run SQL/020_assignment_groups.sql' })
      return fail(c, 500, 'Could not load groups.')
    }
    const rows = r.data || []
    if (!isAdmin(a)) {
      return c.json({ success: true, groups: rows.filter((g: any) => g.is_active !== false).map((g: any) => ({ id: g.id, name: g.name })) })
    }
    // admins also see the member names
    const gu = await sb.from('guards').select('guard_id, full_name').eq('tenant_id', tenantId)
    const names = new Map((gu.data || []).map((g: any) => [String(g.guard_id), g.full_name]))
    return c.json({
      success: true,
      groups: rows.map((g: any) => ({
        ...g,
        member_ids: (g.member_ids || []).map(String),
        members: (g.member_ids || []).map((id: any) => ({ guard_id: String(id), full_name: names.get(String(id)) || 'Unknown user' })),
      })),
    })
  })

  app.post('/api/v1/assignment-groups', async (c: any) => {
    const tenantId = targetTenant(c)
    if (!tenantId) return fail(c, 400, 'Choose an industry first.')
    const parsed = bodySchema.safeParse(await c.req.json().catch(() => ({})))
    if (!parsed.success) return fail(c, 400, 'Group name is required (max 80 characters).')
    const b = parsed.data
    const sb = getSupabase(c.env)
    const existing = await sb.from('assignment_groups').select('id, name').eq('tenant_id', tenantId)
    if (existing.error) return fail(c, missingTable(existing.error) ? 503 : 500, missingTable(existing.error) ? 'Run SQL/020_assignment_groups.sql first.' : 'Could not save group.')
    const rows = existing.data || []
    if (rows.length >= MAX_GROUPS_PER_TENANT) return fail(c, 400, `Limit of ${MAX_GROUPS_PER_TENANT} groups reached.`)
    if (rows.some((g: any) => String(g.name).trim().toLowerCase() === b.name.toLowerCase())) return fail(c, 409, 'A group with this name already exists.')
    const ins = await sb.from('assignment_groups').insert([{
      tenant_id: tenantId,
      name: b.name,
      description: b.description || null,
      to_emails: cleanMails(b.to_emails),
      cc_emails: cleanMails(b.cc_emails),
      member_ids: await validMembers(sb, tenantId, [...new Set<string>(b.member_ids || [])]),
      is_active: b.is_active !== false,
    }]).select().single()
    if (ins.error) return fail(c, 500, 'Could not save group.')
    return c.json({ success: true, group: ins.data }, 201)
  })

  app.patch('/api/v1/assignment-groups/:id', async (c: any) => {
    const tenantId = targetTenant(c)
    const id = String(c.req.param('id') || '')
    if (!tenantId || !UUID.test(id)) return fail(c, 404, 'Not Found')
    const parsed = bodySchema.partial().safeParse(await c.req.json().catch(() => ({})))
    if (!parsed.success) return fail(c, 400, 'Invalid group details.')
    const b = parsed.data
    const sb = getSupabase(c.env)
    const cur = await sb.from('assignment_groups').select('id, name').eq('tenant_id', tenantId).eq('id', id).maybeSingle()
    if (!cur.data) return fail(c, 404, 'Group not found.')
    const oldName = String(cur.data.name)
    const up: Record<string, any> = { updated_at: new Date().toISOString() }
    if (b.name !== undefined) {
      const clash = await sb.from('assignment_groups').select('id, name').eq('tenant_id', tenantId)
      if ((clash.data || []).some((g: any) => String(g.id) !== id && String(g.name).trim().toLowerCase() === b.name!.toLowerCase())) return fail(c, 409, 'A group with this name already exists.')
      up.name = b.name
    }
    if (b.description !== undefined) up.description = b.description || null
    if (b.to_emails !== undefined) up.to_emails = cleanMails(b.to_emails)
    if (b.cc_emails !== undefined) up.cc_emails = cleanMails(b.cc_emails)
    if (b.is_active !== undefined) up.is_active = b.is_active
    if (b.member_ids !== undefined) up.member_ids = await validMembers(sb, tenantId, [...new Set<string>(b.member_ids)])
    const upd = await sb.from('assignment_groups').update(up).eq('tenant_id', tenantId).eq('id', id).select().maybeSingle()
    if (upd.error) return fail(c, 500, 'Could not save group.')
    // a renamed group is renamed on its incidents too (they keep the id, the name is only for display)
    if (up.name && up.name !== oldName) {
      await sb.from('incidents').update({ assignment_group: up.name }).eq('tenant_id', tenantId).eq('assignment_group_id', id)
    }
    return c.json({ success: true, group: upd.data })
  })

  app.delete('/api/v1/assignment-groups/:id', async (c: any) => {
    const tenantId = targetTenant(c)
    const id = String(c.req.param('id') || '')
    if (!tenantId || !UUID.test(id)) return fail(c, 404, 'Not Found')
    const sb = getSupabase(c.env)
    const open = await sb.from('incidents').select('client_incident_id', { count: 'exact', head: true })
      .eq('tenant_id', tenantId).eq('assignment_group_id', id).neq('status', 'RESOLVED')
    if ((open.count || 0) > 0) return fail(c, 409, `${open.count} open incident(s) still use this group. Switch it off instead, or move those incidents first.`)
    const del = await sb.from('assignment_groups').delete().eq('tenant_id', tenantId).eq('id', id)
    if (del.error) return fail(c, 500, 'Could not delete group.')
    return c.json({ success: true })
  })
}
