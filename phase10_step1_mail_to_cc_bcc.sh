#!/usr/bin/env bash
# phase10_step1_mail_to_cc_bcc.sh
# To / CC / BCC on every report + incident alert, and reusable mail groups per Plant.
#   * SQL/018_plant_mail_lists.sql      plants.to_emails / plants.cc_emails (additive, empty by default)
#   * backend/src/index.ts              one resolver (industry lists + plant groups, no duplicates: To > CC > BCC),
#                                       Cc/Bcc support for SMTP and Gmail, wired into all 6 send points,
#                                       plant update/delete are now limited to the caller's own industry
#   * frontend DailyReportsPage.tsx     To / CC / BCC + "add plant group" on every report card, CC/BCC for incident alerts
#   * frontend PlantManagementPanel.tsx To / CC mail IDs on each plant (no login needed)
# Nothing is sent to anyone new until somebody fills a list in.   Dry run by default.
#   bash phase10_step1_mail_to_cc_bcc.sh            # dry run
#   bash phase10_step1_mail_to_cc_bcc.sh --apply
#   bash phase10_step1_mail_to_cc_bcc.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase10_step1"
FILES="backend/src/index.ts frontend/src/pages/DailyReportsPage.tsx frontend/src/components/PlantManagementPanel.tsx"
[ -d backend/src ] && [ -d frontend/src ] && [ -d SQL ] || { echo "Run this from the repo root."; exit 1; }
if [ "$MODE" = "--undo" ]; then
  [ -d "$BK" ] || { echo "No backup found."; exit 1; }
  for f in $FILES; do cp "$BK/$(echo $f | tr / _)" "$f"; echo "  restored $f"; done
  rm -f SQL/018_plant_mail_lists.sql SQL/018_rollback.sql; echo "  removed SQL/018 files"; exit 0
fi
python3 - "$MODE" "$BK" <<'PY'
import sys, os, re
mode, bk = sys.argv[1], sys.argv[2]
MARK = "PHASE10_MAIL_GROUPS"
def edit(path, ops):
    s = open(path).read()
    if MARK in s:
        print("  [skip] %s (already done)" % path); return
    o = s
    for label, old, new, cnt in ops:
        c = s.count(old)
        if c != cnt:
            print("  [STOP] %s: '%s' expected %d place(s), found %d. Nothing was changed." % (path, label, cnt, c)); sys.exit(2)
        s = s.replace(old, new)
    print("  [ok]   %s (%d edits)" % (path, len(ops)))
    if mode == "--apply":
        os.makedirs(bk, exist_ok=True)
        open(os.path.join(bk, path.replace("/", "_")), "w").write(o)
        open(path, "w").write(s)

# ============================== BACKEND ==============================
HELPERS = r'''// ---------- PHASE10_MAIL_GROUPS: To / CC / BCC groups (industry lists + plant groups) ----------
// One place decides who gets a mail. Same address is sent once only: To wins over CC, CC wins over BCC.
type MailRule = { enabled?: boolean; emails?: string; cc?: string; bcc?: string; plants_to?: string[]; plants_cc?: string[]; plants_bcc?: string[] }
type MailGroups = { to: string[]; cc: string[]; bcc: string[] }

function splitEmails(raw: any): string[] {
  const out: string[] = []
  for (const e of String(raw || '').split(/[,;\s]+/)) { const ok = safeEmail(e); if (ok) out.push(ok) }
  return out
}

function dedupeMailGroups(g: MailGroups): MailGroups {
  const seen = new Set<string>()
  const take = (list: string[]) => {
    const out: string[] = []
    for (const e of list || []) {
      const k = String(e).trim().toLowerCase()
      if (!k || seen.has(k)) continue
      seen.add(k); out.push(String(e).trim())
    }
    return out
  }
  let to = take(g.to), cc = take(g.cc), bcc = take(g.bcc)
  if (to.length === 0 && cc.length > 0) { to = cc; cc = [] }          // a mail needs at least one visible recipient
  if (to.length === 0 && bcc.length > 0) { to = bcc; bcc = [] }
  return { to, cc, bcc }
}

function mailHeaderLines(to: string[], cc?: string[], bcc?: string[], includeBcc = false): string[] {
  const lines = [`To: ${to.join(', ')}`]
  if (cc && cc.length) lines.push(`Cc: ${cc.join(', ')}`)
  if (includeBcc && bcc && bcc.length) lines.push(`Bcc: ${bcc.join(', ')}`)   // SMTP never writes Bcc into the header
  return lines
}

function mailLogText(m: MailGroups): string {
  return [...m.to, ...m.cc.map((e) => `cc:${e}`), ...m.bcc.map((e) => `bcc:${e}`)].join(', ')
}

type PlantPeople = { name: string; users: string[]; to: string[]; cc: string[] }

/** Everyone who belongs to a plant: assigned users that have an email address + the plant's own To/CC mail IDs. */
async function loadPlantPeople(supabase: any, tenantId: string, plantIds: string[]): Promise<Map<string, PlantPeople>> {
  const out = new Map<string, PlantPeople>()
  const ids = [...new Set((plantIds || []).map((x) => String(x)).filter(Boolean))]
  if (ids.length === 0) return out
  let plantsRes: any = await supabase.from('plants').select('id, name, assigned_guard_ids, to_emails, cc_emails').eq('tenant_id', tenantId).in('id', ids)
  if (plantsRes.error) plantsRes = await supabase.from('plants').select('id, name, assigned_guard_ids').eq('tenant_id', tenantId).in('id', ids)   // mail columns not created yet
  const [guardsRes, blobRes] = await Promise.all([
    supabase.from('guards').select('guard_id, email, assigned_plants, is_active').eq('tenant_id', tenantId),
    supabase.from('admin_configurations').select('key_value').eq('key_name', 'GUARD_EXTENDED_PROFILES').maybeSingle(),
  ])
  let ext: Record<string, any> = {}
  try { if (blobRes?.data?.key_value) ext = JSON.parse(blobRes.data.key_value) } catch (_) {}
  for (const p of plantsRes.data || []) {
    const wantedName = String(p.name || '').trim().toLowerCase()
    const members = new Set((Array.isArray(p.assigned_guard_ids) ? p.assigned_guard_ids : []).map((x: any) => String(x)))
    const users: string[] = []
    for (const g of guardsRes.data || []) {
      if (g.is_active === false) continue
      const e = ext[g.guard_id] || {}
      const names: string[] = Array.isArray(g.assigned_plants) && g.assigned_plants.length > 0 ? g.assigned_plants : (Array.isArray(e.assigned_plants) ? e.assigned_plants : [])
      const inPlant = members.has(String(g.guard_id)) || names.some((n) => String(n || '').trim().toLowerCase() === wantedName)
      const mail = safeEmail(g.email || e.email || '')
      if (inPlant && mail) users.push(mail)
    }
    out.set(String(p.id), { name: String(p.name || ''), users, to: splitEmails(p.to_emails), cc: splitEmails(p.cc_emails) })
  }
  return out
}

/** Final To / CC / BCC for one report: typed mail IDs + whole plant groups, duplicates removed. */
async function resolveMailGroups(supabase: any, tenantId: string, rule: MailRule | undefined | null, extraTo: string[] = []): Promise<MailGroups> {
  const r: MailRule = rule || {}
  const wanted = [...(r.plants_to || []), ...(r.plants_cc || []), ...(r.plants_bcc || [])]
  const people = await loadPlantPeople(supabase, tenantId, wanted)
  const fromPlants = (ids?: string[]) => (ids || []).flatMap((id) => { const p = people.get(String(id)); return p ? [...p.users, ...p.to, ...p.cc] : [] })
  return dedupeMailGroups({
    to: [...extraTo, ...splitEmails(r.emails), ...fromPlants(r.plants_to)],
    cc: [...splitEmails(r.cc), ...fromPlants(r.plants_cc)],
    bcc: [...splitEmails(r.bcc), ...fromPlants(r.plants_bcc)],
  })
}

async function sendTenantEmailTo(env: Bindings, tenantId: string, m: MailGroups, subject: string, html: string, attachment?: EmailAttachment) {
  return sendTenantEmail(env, tenantId, m.to, subject, html, attachment, { cc: m.cc, bcc: m.bcc })
}

'''

backend = [
 ("helpers", "async function sendTenantEmail(\n  env: Bindings,", HELPERS + "async function sendTenantEmail(\n  env: Bindings,", 1),
 # ---- SMTP + Gmail plumbing
 ("smtp params", "    attachment?: EmailAttachment;\n  }\n): Promise<{ ok: boolean; error?: string }> {\n  const host = String(cfg['SMTP_HOST'] || '').trim();",
                 "    attachment?: EmailAttachment;\n    cc?: string[];\n    bcc?: string[];\n  }\n): Promise<{ ok: boolean; error?: string }> {\n  const host = String(cfg['SMTP_HOST'] || '').trim();", 1),
 ("smtp To header", "      `To: ${params.to.join(', ')}`,\n", "      ...mailHeaderLines(params.to, params.cc, params.bcc, false),\n", 2),
 ("smtp rcpt", "    for (const rcpt of params.to) {", "    for (const rcpt of [...params.to, ...(params.cc || []), ...(params.bcc || [])]) {", 1),
 ("sendTenantEmail signature", "  attachment?: EmailAttachment\n): Promise<{ ok: boolean; error?: string }> {\n  const supabase = getSupabase(env);\n  const cfg = await loadTenantConfig(supabase, tenantId);",
                              "  attachment?: EmailAttachment,\n  extra?: { cc?: string[]; bcc?: string[] }\n): Promise<{ ok: boolean; error?: string }> {\n  const supabase = getSupabase(env);\n  const cfg = await loadTenantConfig(supabase, tenantId);", 1),
 ("smtp call in sendTenantEmail", "      attachment,\n    });\n  }\n  const tokenResult = await getValidGmailAccessToken(supabase, cfg, `t:${tenantId}:`);",
                                 "      attachment,\n      cc: extra?.cc,\n      bcc: extra?.bcc,\n    });\n  }\n  const tokenResult = await getValidGmailAccessToken(supabase, cfg, `t:${tenantId}:`);", 1),
 ("gmail To header (2 reports + incident)", "      `To: ${recipients.join(', ')}`,\n", "      ...mailHeaderLines(recipients, extra?.cc, extra?.bcc, true),\n", 3),
 # ---- send point 1: route completion
 ("route completion recipients", "    const recipients = [...recipSet];\n    if (recipients.length === 0) return;",
  "    const mail = await resolveMailGroups(supabase, tenantId, schedules.route_completion as MailRule, [...recipSet]);\n    const recipients = mail.to;\n    if (recipients.length === 0) return;", 1),
 ("route completion send", "    const res = await sendTenantEmail(env, tenantId, recipients, subject, html, {", "    const res = await sendTenantEmailTo(env, tenantId, mail, subject, html, {", 1),
 ("route completion log", "      recipients: recipients.join(', '),\n      sent_at: res.ok ? new Date().toISOString() : null,\n    });", "      recipients: mailLogText(mail),\n      sent_at: res.ok ? new Date().toISOString() : null,\n    });", 1),
 # ---- send point 2: per-guard shift report
 ("shift recipients", "        const recipients = await reportRecipients(supabase, cfg, g);\n        if (recipients.length === 0) {",
  "        let shiftRule: MailRule | undefined; try { shiftRule = JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}').shift } catch (_) {}\n        const mail = await resolveMailGroups(supabase, t.id, { ...(shiftRule || {}), emails: '' }, await reportRecipients(supabase, cfg, g));\n        const recipients = mail.to;\n        if (recipients.length === 0) {", 1),
 ("shift send", "        const sent = await sendTenantEmail(env, t.id, recipients, report.subject, report.html);", "        const sent = await sendTenantEmailTo(env, t.id, mail, report.subject, report.html);", 1),
 ("shift log", "recipients: recipients.join(', '), sent_at: sent.ok ?", "recipients: mailLogText(mail), sent_at: sent.ok ?", 1),
 # ---- send point 3: scheduled report engine
 ("engine recipients", "        const rule = schedules[rType];\n        if (!rule || !rule.enabled || !rule.emails?.trim()) continue;\n        const recips = rule.emails.split(/[,;\\s]+/).map((e) => safeEmail(e)).filter(Boolean) as string[];\n        if (recips.length === 0) continue;",
  "        const rule = schedules[rType] as MailRule;\n        if (!rule || !rule.enabled) continue;\n        const mail = await resolveMailGroups(supabase, t.id, rule);\n        const recips = mail.to;\n        if (recips.length === 0) continue;", 1),
 ("engine send", "        const res = await sendTenantEmail(env, t.id, recips, built.subject, built.html, {", "        const res = await sendTenantEmailTo(env, t.id, mail, built.subject, built.html, {", 1),
 ("engine log", "          recipients: recips.join(', '),\n          sent_at: res.ok ? new Date().toISOString() : null,\n        }).match(logKey);", "          recipients: mailLogText(mail),\n          sent_at: res.ok ? new Date().toISOString() : null,\n        }).match(logKey);", 1),
 # ---- send point 4: manual send of a typed report
 ("manual recipients", "      const recips = String(rawEmails).split(/[,;\\s]+/).map((e) => safeEmail(e)).filter(Boolean) as string[];\n      if (recips.length === 0) {",
  "      const manualRule: MailRule = { ...(schedules[rType] || {}), emails: String(rawEmails) };\n      if (typeof body?.cc === 'string') manualRule.cc = body.cc;\n      if (typeof body?.bcc === 'string') manualRule.bcc = body.bcc;\n      for (const k of ['plants_to', 'plants_cc', 'plants_bcc'] as const) if (Array.isArray(body?.[k])) (manualRule as any)[k] = body[k].map((x: any) => String(x));\n      const mail = await resolveMailGroups(supabase, tenantId, manualRule);\n      const recips = mail.to;\n      if (recips.length === 0) {", 1),
 ("manual send", "      const res = await sendTenantEmail(c.env, tenantId, recips, built.subject, built.html, {", "      const res = await sendTenantEmailTo(c.env, tenantId, mail, built.subject, built.html, {", 1),
 ("manual log", "          recipients: recips.join(', '),\n          sent_at: new Date().toISOString(),\n        });", "          recipients: mailLogText(mail),\n          sent_at: new Date().toISOString(),\n        });", 1),
 # ---- send point 5: consolidated day digest
 ("digest recipients", "    const recipients = [...recipientsSet];\n    if (recipients.length === 0) {\n      return c.json({ success: false, message: 'No recipient email addresses configured in Daily Report settings.' }, 400);",
  "    let dailyRule: MailRule | undefined; try { dailyRule = JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}').daily } catch (_) {}\n    const mail = await resolveMailGroups(supabase, tenantId, { ...(dailyRule || {}), emails: '' }, [...recipientsSet]);\n    const recipients = mail.to;\n    if (recipients.length === 0) {\n      return c.json({ success: false, message: 'No recipient email addresses configured in Daily Report settings.' }, 400);", 1),
 ("digest send", "    const res = await sendTenantEmail(c.env, tenantId, recipients, subject, html, {\n      filename,", "    const res = await sendTenantEmailTo(c.env, tenantId, mail, subject, html, {\n      filename,", 1),
 ("digest log", "        recipients: recipients.join(', '),\n        sent_at: new Date().toISOString()\n      });", "        recipients: mailLogText(mail),\n        sent_at: new Date().toISOString()\n      });", 1),
 # ---- send point 6: incident alert
 ("incident plants select",
  "    const { data: plantRows } = await supabase\n      .from('plants')\n      .select('name, plant_code, assigned_guard_ids, email_notifications_enabled')\n      .eq('tenant_id', params.tenantId);",
  "    let plantQ: any = await supabase\n      .from('plants')\n      .select('name, plant_code, assigned_guard_ids, email_notifications_enabled, to_emails, cc_emails')\n      .eq('tenant_id', params.tenantId);\n    if (plantQ.error) plantQ = await supabase.from('plants').select('name, plant_code, assigned_guard_ids, email_notifications_enabled').eq('tenant_id', params.tenantId);   // mail columns not created yet\n    const plantRows = plantQ.data;", 1),
 ("incident plant vars", "  let matchedPlantCode = '';\n", "  let matchedPlantCode = '';\n  let plantToEmails: string[] = [];\n  let plantCcEmails: string[] = [];\n", 1),
 ("incident plant capture", "      matchedPlantCode = matchedPlant.plant_code || '';\n", "      matchedPlantCode = matchedPlant.plant_code || '';\n      plantToEmails = splitEmails(matchedPlant.to_emails);\n      plantCcEmails = splitEmails(matchedPlant.cc_emails);\n", 1),
 ("incident recipients", "  const recipients = Array.from(recipientSet);\n",
  "  for (const e of plantToEmails) recipientSet.add(e);   // the plant's own To mail IDs (no login needed)\n  const mailGroups = dedupeMailGroups({\n    to: Array.from(recipientSet),\n    cc: [...plantCcEmails, ...splitEmails(configMap['INCIDENT_ALERT_CC'])],\n    bcc: splitEmails(configMap['INCIDENT_ALERT_BCC']),\n  });\n  const recipients = mailGroups.to;\n  const extra = { cc: mailGroups.cc, bcc: mailGroups.bcc };\n", 1),
 ("incident smtp", "      html: htmlBody,\n      senderName: configMap['GMAIL_SENDER_NAME'],", "      html: htmlBody,\n      cc: extra.cc,\n      bcc: extra.bcc,\n      senderName: configMap['GMAIL_SENDER_NAME'],", 1),
 # ---- plants: mail lists + stay inside own industry
 ("plant create", "    const is_active = body.is_active !== false;\n\n    const { data, error } = await supabase\n      .from('plants')\n      .insert([{ tenant_id: tenantId, name, plant_code, assigned_guard_ids, email_notifications_enabled, is_active }])",
  "    const is_active = body.is_active !== false;\n    const mailLists: Record<string, string> = {};\n    if (body.to_emails !== undefined) mailLists.to_emails = splitEmails(body.to_emails).join(', ');\n    if (body.cc_emails !== undefined) mailLists.cc_emails = splitEmails(body.cc_emails).join(', ');\n\n    const { data, error } = await supabase\n      .from('plants')\n      .insert([{ tenant_id: tenantId, name, plant_code, assigned_guard_ids, email_notifications_enabled, is_active, ...mailLists }])", 1),
 ("plant patch head", "app.patch('/api/v1/plants/:id', async (c) => {\n  try {\n    const supabase = getSupabase(c.env);\n    const body = await c.req.json();",
  "app.patch('/api/v1/plants/:id', async (c) => {\n  try {\n    const supabase = getSupabase(c.env);\n    const tenantId = await resolveAdminTenantId(c, supabase);\n    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);\n    const body = await c.req.json();", 1),
 ("plant patch mail", "    if (body.is_active !== undefined) updates.is_active = Boolean(body.is_active);\n\n    const { data, error } = await supabase\n      .from('plants')", "    if (body.is_active !== undefined) updates.is_active = Boolean(body.is_active);\n    if (body.to_emails !== undefined) updates.to_emails = splitEmails(body.to_emails).join(', ');\n    if (body.cc_emails !== undefined) updates.cc_emails = splitEmails(body.cc_emails).join(', ');\n\n    const { data, error } = await supabase\n      .from('plants')", 1),
 ("plant patch scope", "      .update(updates)\n      .eq('id', c.req.param('id'))\n      .select('*')\n      .single();\n\n    if (error) throw error;\n    return c.json({ success: true, plant: data });",
  "      .update(updates)\n      .eq('id', c.req.param('id'))\n      .eq('tenant_id', tenantId)\n      .select('*')\n      .single();\n\n    if (error) throw error;\n    return c.json({ success: true, plant: data });", 1),
 ("plant delete", "    const supabase = getSupabase(c.env);\n    const { error } = await supabase.from('plants').delete().eq('id', c.req.param('id'));",
  "    const supabase = getSupabase(c.env);\n    const tenantId = await resolveAdminTenantId(c, supabase);\n    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);\n    const { error } = await supabase.from('plants').delete().eq('id', c.req.param('id')).eq('tenant_id', tenantId);", 1),
]
edit("backend/src/index.ts", backend)

# ============================== FRONTEND ==============================
CHIPS = r'''{/* PHASE10_MAIL_GROUPS */}
const PlantChips: React.FC<{ plants: PlantOption[]; selected: string[]; onChange: (ids: string[]) => void }> = ({ plants, selected, onChange }) => {
  if (plants.length === 0) return null;
  return (
    <div className="mt-1.5 flex flex-wrap items-center gap-1.5">
      <span className="text-[11px] font-bold uppercase tracking-wide text-slate-400">Plant groups</span>
      {plants.map((p) => {
        const on = selected.includes(p.id);
        return (
          <button
            key={p.id}
            type="button"
            aria-pressed={on}
            onClick={() => onChange(on ? selected.filter((x) => x !== p.id) : [...selected, p.id])}
            className={`min-h-[28px] rounded-full border px-2.5 py-0.5 text-[11px] font-bold transition ${
              on ? 'border-brand-300 bg-brand-50 text-brand-700' : 'border-slate-200 bg-white text-slate-500 hover:bg-slate-50'
            }`}
          >
            {on ? '✓ ' : '+ '}
            {p.plant_code ? `${p.name} (${p.plant_code})` : p.name}
          </button>
        );
      })}
    </div>
  );
};

const MailExtras: React.FC<{ rule: ScheduleRule; plants: PlantOption[]; onChange: (patch: Partial<ScheduleRule>) => void }> = ({ rule, plants, onChange }) => (
  <div className="mt-3 grid grid-cols-1 gap-3 border-t border-slate-100 pt-3 lg:grid-cols-3">
    <div>
      <div className="mb-1 text-[11px] font-bold uppercase tracking-wide text-slate-500">To: add whole plants</div>
      <PlantChips plants={plants} selected={rule.plants_to || []} onChange={(ids) => onChange({ plants_to: ids })} />
      {plants.length === 0 && <div className="text-[11px] text-slate-400">Type mail IDs in the box above.</div>}
    </div>
    <div>
      <div className="mb-1 text-[11px] font-bold uppercase tracking-wide text-slate-500">CC</div>
      <EmailTagInput value={rule.cc || ''} onChange={(val) => onChange({ cc: val })} placeholder="CC mail ID & press Enter..." />
      <PlantChips plants={plants} selected={rule.plants_cc || []} onChange={(ids) => onChange({ plants_cc: ids })} />
    </div>
    <div>
      <div className="mb-1 text-[11px] font-bold uppercase tracking-wide text-slate-500">BCC (hidden from others)</div>
      <EmailTagInput value={rule.bcc || ''} onChange={(val) => onChange({ bcc: val })} placeholder="BCC mail ID & press Enter..." />
      <PlantChips plants={plants} selected={rule.plants_bcc || []} onChange={(ids) => onChange({ plants_bcc: ids })} />
    </div>
  </div>
);

'''.replace("{/* PHASE10_MAIL_GROUPS */}\n", "// PHASE10_MAIL_GROUPS: To / CC / BCC + plant groups on every report card\n")

INCIDENT_CARD = r'''
            <div className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
              <div className="flex items-start gap-3">
                <div className="mt-0.5 flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-rose-50 text-rose-600">
                  <ShieldAlert className="h-5 w-5" />
                </div>
                <div>
                  <h2 className="text-sm font-extrabold text-slate-900">Instant Incident Alert Email</h2>
                  <p className="mt-0.5 text-xs text-slate-500">
                    Sent the moment an incident is raised. <strong>To</strong> is automatic: the plant&apos;s assigned users and the plant&apos;s own To mail IDs.
                    The plant&apos;s CC list goes in CC. Add industry-wide CC / BCC here (Plants page: set each plant&apos;s To / CC).
                  </p>
                </div>
              </div>
              <div className="mt-3 grid grid-cols-1 gap-3 border-t border-slate-100 pt-3 sm:grid-cols-2">
                <div>
                  <div className="mb-1 text-[11px] font-bold uppercase tracking-wide text-slate-500">CC (all incident alerts)</div>
                  <EmailTagInput value={incidentCc} onChange={(val) => { setIncidentCc(val); setDirty(true); }} placeholder="CC mail ID & press Enter..." />
                </div>
                <div>
                  <div className="mb-1 text-[11px] font-bold uppercase tracking-wide text-slate-500">BCC (hidden from others)</div>
                  <EmailTagInput value={incidentBcc} onChange={(val) => { setIncidentBcc(val); setDirty(true); }} placeholder="BCC mail ID & press Enter..." />
                </div>
              </div>
            </div>
'''

daily = [
 ("interface", "interface ScheduleRule { enabled: boolean; emails: string }",
  "interface ScheduleRule { enabled: boolean; emails: string; cc?: string; bcc?: string; plants_to?: string[]; plants_cc?: string[]; plants_bcc?: string[] }\ninterface PlantOption { id: string; name: string; plant_code?: string | null }", 1),
 ("components", "export const DailyReportsPage: React.FC = () => {", CHIPS + "export const DailyReportsPage: React.FC = () => {", 1),
 ("state", "  const [routesList, setRoutesList] = useState<RouteOption[]>([]);\n",
  "  const [routesList, setRoutesList] = useState<RouteOption[]>([]);\n  const [plantsList, setPlantsList] = useState<PlantOption[]>([]);\n  const [incidentCc, setIncidentCc] = useState('');\n  const [incidentBcc, setIncidentBcc] = useState('');\n", 1),
 ("load fetch", "      fetch(`${API}/rounds`, { headers: authHeaders }).then((r) => r.json()).catch(() => ({ rounds: [] })),\n    ])\n      .then(([d, gRes, rRes]) => {",
  "      fetch(`${API}/rounds`, { headers: authHeaders }).then((r) => r.json()).catch(() => ({ rounds: [] })),\n      fetch(`${API}/plants?active_only=true`, { headers: authHeaders }).then((r) => r.json()).catch(() => ({ plants: [] })),\n    ])\n      .then(([d, gRes, rRes, pRes]) => {", 1),
 ("load set", "        setRoutesList(rRes.rounds || rRes.routes || rRes.data || []);\n",
  "        setRoutesList(rRes.rounds || rRes.routes || rRes.data || []);\n        setPlantsList(Array.isArray(pRes?.plants) ? pRes.plants : []);\n        setIncidentCc(cfg.INCIDENT_ALERT_CC || '');\n        setIncidentBcc(cfg.INCIDENT_ALERT_BCC || '');\n", 1),
 ("save", "        { key_name: 'ROUTE_COMPLETION_EMAILS_JSON', key_value: JSON.stringify(routeEmailsMap) },\n",
  "        { key_name: 'ROUTE_COMPLETION_EMAILS_JSON', key_value: JSON.stringify(routeEmailsMap) },\n        { key_name: 'INCIDENT_ALERT_CC', key_value: incidentCc.trim() },\n        { key_name: 'INCIDENT_ALERT_BCC', key_value: incidentBcc.trim() },\n", 1),
 ("send check", "      const recipients = schedules[reportType]?.emails?.trim() || emails.trim();\n      if (mode === 'send' && !recipients) {",
  "      const rule = schedules[reportType];\n      const recipients = rule?.emails?.trim() || emails.trim();\n      if (mode === 'send' && !recipients && !(rule?.plants_to && rule.plants_to.length > 0)) {", 1),
 ("send body", "        recipients,\n        date_from: dateFrom || undefined,",
  "        recipients,\n        cc: rule?.cc || '',\n        bcc: rule?.bcc || '',\n        plants_to: rule?.plants_to || [],\n        plants_cc: rule?.plants_cc || [],\n        plants_bcc: rule?.plants_bcc || [],\n        date_from: dateFrom || undefined,", 1),
 ("card extras", "                    {/* Optional Per-Route Override Drawer inside Route Completion Card */}",
  "                    <MailExtras rule={rule} plants={plantsList} onChange={(patch) => updateSchedule(rt.key, patch)} />\n\n                    {/* Optional Per-Route Override Drawer inside Route Completion Card */}", 1),
 ("incident card", "            </div>\n          </div>\n        )}\n\n        {/* VIEW 2: SHIFT WINDOWS & GLOBAL DELIVERY SETTINGS */}",
  "            </div>\n" + INCIDENT_CARD + "          </div>\n        )}\n\n        {/* VIEW 2: SHIFT WINDOWS & GLOBAL DELIVERY SETTINGS */}", 1),
]
edit("frontend/src/pages/DailyReportsPage.tsx", daily)

PLANT_FORM = r'''        <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
          {/* PHASE10_MAIL_GROUPS */}
          <div>
            <label className="mb-1.5 flex items-center gap-1.5 text-[11px] font-bold uppercase text-slate-600">
              <Bell className="h-3.5 w-3.5 text-indigo-600" />
              Alert &amp; report mail IDs: To
            </label>
            <input
              type="text"
              value={toEmails}
              onChange={(e) => setToEmails(e.target.value)}
              placeholder="manager@site.com, security@site.com"
              className="w-full rounded-xl border border-slate-200 bg-slate-50 px-3.5 py-2 text-xs outline-none focus:border-indigo-500 focus:bg-white"
            />
            <p className="mt-1 text-[11px] text-slate-400">No login needed. Separate several with commas.</p>
          </div>
          <div>
            <label className="mb-1.5 flex items-center gap-1.5 text-[11px] font-bold uppercase text-slate-600">
              <Bell className="h-3.5 w-3.5 text-indigo-600" />
              Alert &amp; report mail IDs: CC
            </label>
            <input
              type="text"
              value={ccEmails}
              onChange={(e) => setCcEmails(e.target.value)}
              placeholder="head@site.com"
              className="w-full rounded-xl border border-slate-200 bg-slate-50 px-3.5 py-2 text-xs outline-none focus:border-indigo-500 focus:bg-white"
            />
            <p className="mt-1 text-[11px] text-slate-400">Incident alerts for this plant are copied here.</p>
          </div>
        </div>

'''.replace("          {/* PHASE10_MAIL_GROUPS */}\n","")
plant = [
 ("interface", "  email_notifications_enabled?: boolean;\n  is_active: boolean;\n}", "  email_notifications_enabled?: boolean;\n  to_emails?: string | null; // PHASE10_MAIL_GROUPS\n  cc_emails?: string | null;\n  is_active: boolean;\n}", 1),
 ("state", "  const [selectedGuardIds, setSelectedGuardIds] = useState<string[]>([]);\n", "  const [selectedGuardIds, setSelectedGuardIds] = useState<string[]>([]);\n  const [toEmails, setToEmails] = useState('');\n  const [ccEmails, setCcEmails] = useState('');\n", 1),
 ("reset", "    setEmailNotificationsEnabled(true);\n    setSelectedGuardIds([]);\n  };", "    setEmailNotificationsEnabled(true);\n    setSelectedGuardIds([]);\n    setToEmails('');\n    setCcEmails('');\n  };", 1),
 ("edit", "    setSelectedGuardIds(Array.isArray(plant.assigned_guard_ids) ? plant.assigned_guard_ids : []);\n", "    setSelectedGuardIds(Array.isArray(plant.assigned_guard_ids) ? plant.assigned_guard_ids : []);\n    setToEmails(plant.to_emails || '');\n    setCcEmails(plant.cc_emails || '');\n", 1),
 ("payload", "          email_notifications_enabled: emailNotificationsEnabled,\n        }),", "          email_notifications_enabled: emailNotificationsEnabled,\n          to_emails: toEmails,\n          cc_emails: ccEmails,\n        }),", 1),
 ("form", "        <div>\n          <label className=\"mb-1.5 flex items-center gap-1.5 text-[11px] font-bold uppercase text-slate-600\">\n            <Users className=\"h-3.5 w-3.5 text-indigo-600\" />",
          PLANT_FORM + "        <div>\n          <label className=\"mb-1.5 flex items-center gap-1.5 text-[11px] font-bold uppercase text-slate-600\">\n            <Users className=\"h-3.5 w-3.5 text-indigo-600\" />", 1),
 ("row", "                          <span className=\"text-amber-600 font-semibold\">No users assigned</span>\n                        )}\n                      </td>",
  "                          <span className=\"text-amber-600 font-semibold\">No users assigned</span>\n                        )}\n                        {(plant.to_emails || plant.cc_emails) && (\n                          <div className=\"mt-1 space-y-0.5 text-[11px] text-slate-500\">\n                            {plant.to_emails && <div>To: {plant.to_emails}</div>}\n                            {plant.cc_emails && <div>CC: {plant.cc_emails}</div>}\n                          </div>\n                        )}\n                      </td>", 1),
]
edit("frontend/src/components/PlantManagementPanel.tsx", plant)

# ============================== SQL ==============================
sql = """-- 018: mail lists on each Plant (no login needed). Additive; empty by default.
ALTER TABLE plants ADD COLUMN IF NOT EXISTS to_emails TEXT NOT NULL DEFAULT '';
ALTER TABLE plants ADD COLUMN IF NOT EXISTS cc_emails TEXT NOT NULL DEFAULT '';
"""
rb = """-- 018 rollback (only if you really want to drop the plant mail lists)
ALTER TABLE plants DROP COLUMN IF EXISTS to_emails;
ALTER TABLE plants DROP COLUMN IF EXISTS cc_emails;
"""
for p, t in (("SQL/018_plant_mail_lists.sql", sql), ("SQL/018_rollback.sql", rb)):
    if os.path.exists(p): print("  [skip] %s (exists)" % p)
    else:
        print("  [ok]   %s" % p)
        if mode == "--apply": open(p, "w").write(t)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done.
STEP A - run once in the Supabase SQL editor (dev and production share one database):
    SQL/018_plant_mail_lists.sql     (adds two empty columns; safe to run twice)
STEP B - commit and push:
    git add -A backend/src frontend/src SQL phase10_step1_mail_to_cc_bcc.sh
    git commit -m "feat(mail): To / CC / BCC on all reports and incident alerts, plant mail groups"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
