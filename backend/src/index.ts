import { connect } from 'cloudflare:sockets';
import * as XLSX from 'xlsx';
import { Hono } from 'hono'
import { cors } from 'hono/cors'
import { sign, verify } from 'hono/jwt' 
import { createClient } from '@supabase/supabase-js'
import { registerGeofenceRoutes } from './geofence/routes'
import { registerGroupRoutes } from './groups/routes'
import { stripReportEvidencePhotos, reportHtmlToPdfBase64, reportMailSummary, collectReportMaps, loadRouteMapSpec, encodeSavedMap, decodeSavedMap, PdfMap, PdfImageAsset, parseImageAsset, PdfBrandingAssets } from './reports/pdf' // PHASE14_REPORT_PDF
import { REPORT_LOGO_RAKSHAK, REPORT_LOGO_GRASIM, REPORT_LOGO_SPANDAN } from './reports/logos' // PHASE30_LIGHT
import { geofenceGate, geofenceDecide } from './geofence/enforce'
import { loadPolicy as geoLoadPolicy, evaluate as geoEvaluate } from './geofence/policy' // PHASE20_PIN
import { z } from 'zod'
import CryptoJS from 'crypto-js'
import {
  AppPermissions, AuthContext, PERMISSION_KEYS, INCIDENT_FORM_FIELDS,
  buildAuthContext, clampToTenant, makeRequireAuth, normalizeTenantFeatures, resolveAccess,
  applyTenant, scopeTenant, requireModule, requirePermission, requireTenantFlag, requireTier, uiModules, tierFrom,
} from './rbac'

type Bindings = {
  SUPABASE_URL: string
  SUPABASE_SERVICE_ROLE_KEY: string
  JWT_SECRET: string
  QR_SECRET: string 
  QR_SECRET_OLD?: string // optional: the secret QR codes were printed with before a rotation (used only while an industry's grace window is on)
  R2_BUCKET: R2Bucket
  ALLOWED_ORIGINS?: string   // comma separated; defaults below
  SITE_TZ_OFFSET_MIN?: string // minutes ahead of UTC for "today" (default 330 = India)
  GEOFENCE_RADIUS_M?: string // max guard-to-checkpoint distance in metres (default 250)
}

type Variables = {
  auth: AuthContext
}

const app = new Hono<{ Bindings: Bindings; Variables: Variables }>()

// Only the admin console may call this API from a browser. Native apps send no Origin header, so they are unaffected.
const DEFAULT_ORIGINS = [
  'https://rakshak.sitp.in',
  'https://rakshakapp.pages.dev',
  'https://dev.rakshakapp.pages.dev',
  'http://localhost:3000',
  'http://localhost:5173'
]
app.use('/*', cors({
  origin: (origin: string, c: any) => {
    const allowed = (c.env?.ALLOWED_ORIGINS ? String(c.env.ALLOWED_ORIGINS).split(',').map((x: string) => x.trim()) : DEFAULT_ORIGINS)
    if (allowed.includes(origin)) return origin
    if (/^https:\/\/[a-z0-9-]+\.rakshakapp\.pages\.dev$/.test(origin)) return origin // Pages preview deployments
    return ''
  },
  allowHeaders: ['Content-Type', 'Authorization'],
  allowMethods: ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS'],
  maxAge: 600,
}))

// Never leak internals (table names, SQL errors) to clients.
app.onError((err, c) => {
  console.error('Unhandled error:', err)
  return c.json({ success: false, message: 'Internal server error.' }, 500)
})

function utf8ToBase64(str: string): string {
  const bytes = new TextEncoder().encode(str);
  // PHASE30_LIGHT: blocks of 8 KB instead of one letter at a time (same result, far less time and memory for a report mail)
  const parts: string[] = [];
  for (let i = 0; i < bytes.byteLength; i += 8192) parts.push(String.fromCharCode(...bytes.subarray(i, i + 8192)));
  return btoa(parts.join(''));
}

// Role baselines (explicit values only; a missing key means OFF).
export const DEFAULT_GUARD_PERMISSIONS: AppPermissions = {
  patrol_route: true,
  report_incident: true,
  incident_tickets: true,
  activity_log: true,
  sync_queue: true,
  incident_option_1_severity: false,
  incident_option_2_category: false,
  incident_option_4_title: true,
  incident_option_5_description: true,
  incident_option_6_photo: true,
}

export const DEFAULT_SUPERVISOR_PERMISSIONS: AppPermissions = {
  patrol_route: true,
  report_incident: true,
  incident_tickets: true,
  activity_log: true,
  sync_queue: true,
  incident_option_1_severity: true,
  incident_option_2_category: true,
  incident_option_4_title: true,
  incident_option_5_description: true,
  incident_option_6_photo: true,
}

// --- SCHEMAS ---
const sanitizeUuid = z
  .string()
  .optional()
  .nullable()
  .transform((v) => (!v || v.trim() === '' ? null : v.trim()));

const sanitizeUuidArray = z
  .array(z.string())
  .optional()
  .nullable()
  .transform((arr) =>
    Array.isArray(arr)
      ? arr.map((id) => id.trim()).filter((id) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id))
      : undefined
  );

const sanitizeStringArray = z
  .array(z.string())
  .optional()
  .nullable()
  .transform((arr) =>
    Array.isArray(arr) ? arr.map((s) => s.trim()).filter(Boolean) : undefined
  );

const loginSchema = z.object({
  employee_code: z.string().min(1),
  password: z.string().min(6),
  device_id: z.string().optional()
})

const scanSchema = z.object({
  client_scan_id: z.string(),
  checkpoint_id: z.string(),
  qr_lat: z.string(),
  qr_lng: z.string(),
  signature: z.string(),
  guard_lat: z.number(),
  guard_lng: z.number(),
  uptime_seconds: z.number().optional(), 
  selfie_url: z.string().optional(),
  location_photo_url: z.string().optional(),
  photo_url: z.string().optional(),
  manual_reason: z.enum(['DAMAGED', 'MISSING', 'UNREADABLE', 'OTHER']).optional(), // PHASE18_MANUAL
  manual_note: z.string().max(300).optional(),
  queued_for_seconds: z.number().min(0).max(172800).optional() // offline scans: how long the phone held it (the phone's own measurement, so its clock cannot fake the time)
})

const roundSaveSchema = z.object({
  id: z.string().uuid().optional(),
  name: z.string().min(1),
  checkpoints: z.array(
    z.object({
      id: z.string().min(1),
      name: z.string().min(1),
      lat: z.string().min(1),
      lng: z.string().min(1)
    })
  )
})

const createGuardSchema = z.object({
  full_name: z.string().min(1, 'Full name is required'),
  employee_code: z.string().min(1, 'Employee code is required'),
  email: z.string().optional().nullable(),
  phone: z.string().optional().nullable(),
  password: z.string().min(8, 'Password must be at least 8 characters'),
  role: z.string().optional().default('Guard'),
  site_location: z.string().optional().default('Main Plant & Gate 1'),
  shift_timing: z.string().optional().default('Morning (06:00 - 14:00)'),
  assigned_plants: sanitizeStringArray,
  assigned_round_id: sanitizeUuid,
  assigned_round_ids: sanitizeUuidArray,
  reporting_to: sanitizeUuid,
  app_permissions: z.record(z.boolean()).optional().nullable(),
  limit_to_plants: z.boolean().optional(), // PHASE13_SUPERVISOR_SCOPE
  web_console: z.boolean().optional(), // PHASE13_SUPERVISOR_WEB
  tenant_id: sanitizeUuid,
  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional()
})

const updateGuardSchema = z.object({
  full_name: z.string().optional(),
  email: z.string().optional().nullable(),
  phone: z.string().optional().nullable(),
  password: z.string().min(8, 'Password must be at least 8 characters').optional().or(z.literal('')),
  is_active: z.boolean().optional(),
  role: z.string().optional(),
  site_location: z.string().optional(),
  shift_timing: z.string().optional(),
  assigned_plants: sanitizeStringArray,
  assigned_round_id: sanitizeUuid,
  assigned_round_ids: sanitizeUuidArray,
  reporting_to: sanitizeUuid,
  app_permissions: z.record(z.boolean()).optional().nullable(),
  limit_to_plants: z.boolean().optional(),
  web_console: z.boolean().optional(),
  tier: z.enum(['INDUSTRY_ADMIN', 'USER']).optional(),   // Super Admin only
  tenant_id: sanitizeUuid                                // Super Admin only
})

// PHASE32_CALLS: `calls` counts the database calls of a scheduled run (Cloudflare Free allows 50 outside calls per run)
interface RunCalls { n: number }
const getSupabase = (env: Bindings, calls?: RunCalls) =>
  createClient(env.SUPABASE_URL, env.SUPABASE_SERVICE_ROLE_KEY, { 
    auth: { persistSession: false },
    global: { fetch: (...args) => { if (calls) calls.n++; return fetch(...args); } } 
  });

// --- HELPER: Extended profile storage ---
interface GuardExtendedProfile {
  selfie_url?: string | null;
  email?: string | null;
  phone?: string | null;
  assigned_plants?: string[];
  app_permissions?: Record<string, boolean> | null;
  limit_to_plants?: boolean;
  web_console?: boolean;
}

async function getGuardExtendedProfilesMap(supabase: any): Promise<Record<string, GuardExtendedProfile>> {
  const { data } = await supabase
    .from('admin_configurations')
    .select('key_value')
    .eq('key_name', 'GUARD_EXTENDED_PROFILES')
    .maybeSingle();

  if (data?.key_value) {
    try {
      return JSON.parse(data.key_value);
    } catch (_) {}
  }
  return {};
}

async function saveGuardExtendedProfile(
  supabase: any,
  guardId: string,
  updates: Partial<GuardExtendedProfile>
) {
  const currentMap = await getGuardExtendedProfilesMap(supabase);
  const existing = currentMap[guardId] || {};
  currentMap[guardId] = {
    ...existing,
    ...(updates.email !== undefined ? { email: updates.email } : {}),
    ...(updates.phone !== undefined ? { phone: updates.phone } : {}),
    ...(updates.assigned_plants !== undefined ? { assigned_plants: updates.assigned_plants } : {}),
    ...(updates.app_permissions !== undefined ? { app_permissions: updates.app_permissions } : {}),
    ...(updates.limit_to_plants !== undefined ? { limit_to_plants: updates.limit_to_plants } : {}),
    ...(updates.web_console !== undefined ? { web_console: updates.web_console } : {}),
  };

  await supabase
    .from('admin_configurations')
    .upsert(
      [{ key_name: 'GUARD_EXTENDED_PROFILES', key_value: JSON.stringify(currentMap) }],
      { onConflict: 'key_name' }
    );
}

// --- OPTION C HYBRID ENGINE RESOLVER ---
async function resolveEffectivePermissions(
  supabase: any,
  roleName: string,
  guardOverride: Record<string, boolean> | null | undefined
): Promise<{ permissions: AppPermissions; is_custom_override: boolean; role_defaults: AppPermissions }> {
  let roleBaseline: AppPermissions = ['Shift Supervisor', 'Security Manager', 'Chief Security Officer', 'Admin'].includes(roleName)
    ? { ...DEFAULT_SUPERVISOR_PERMISSIONS }
    : { ...DEFAULT_GUARD_PERMISSIONS };

  const { data: roleRow } = await supabase
    .from('app_role_permissions')
    .select('permissions')
    .eq('role_name', roleName)
    .maybeSingle();

  if (roleRow?.permissions && typeof roleRow.permissions === 'object') {
    roleBaseline = { ...roleBaseline, ...roleRow.permissions };
  }

  const hasOverride = guardOverride !== null && guardOverride !== undefined && Object.keys(guardOverride).length > 0;
  const effective: AppPermissions = hasOverride
    ? { ...roleBaseline, ...guardOverride }
    : { ...roleBaseline };

  return {
    permissions: effective,
    is_custom_override: hasOverride,
    role_defaults: roleBaseline
  };
}

// ---------- password hashing (PBKDF2-SHA256; Workers caps iterations at 100k) ----------
const PBKDF2_ITER = 100000
const b64 = (u: Uint8Array) => btoa(String.fromCharCode(...u))
const unb64 = (t: string) => Uint8Array.from(atob(t), (ch) => ch.charCodeAt(0))
async function pbkdf2(pw: string, salt: Uint8Array, iter: number) {
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(pw), 'PBKDF2', false, ['deriveBits'])
  return new Uint8Array(await crypto.subtle.deriveBits({ name: 'PBKDF2', hash: 'SHA-256', salt, iterations: iter }, key, 256))
}
async function hashPassword(pw: string): Promise<string> {
  const salt = crypto.getRandomValues(new Uint8Array(16))
  return `pbkdf2$${PBKDF2_ITER}$${b64(salt)}$${b64(await pbkdf2(pw, salt, PBKDF2_ITER))}`
}
function safeEqual(a: string, b: string) {
  if (a.length !== b.length) return false
  let r = 0
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i)
  return r === 0
}
// Accepts legacy plaintext rows too and flags them for upgrade on next successful login.
async function verifyPassword(pw: string, stored: string | null): Promise<{ ok: boolean; needsUpgrade: boolean }> {
  if (!stored) return { ok: false, needsUpgrade: false }
  if (stored.startsWith('pbkdf2$')) {
    const [, iter, salt, hash] = stored.split('$')
    const got = b64(await pbkdf2(pw, unb64(salt), parseInt(iter, 10)))
    return { ok: safeEqual(got, hash), needsUpgrade: false }
  }
  return { ok: safeEqual(pw, stored), needsUpgrade: true }
}

// ---------- tier 2/3 loader used by the shared auth builder ----------
async function loadUserPerms(supabase: any, guard: any): Promise<Partial<AppPermissions>> {
  const { permissions } = await resolveEffectivePermissions(supabase, guard.role || 'Guard', guard.app_permissions ?? null)
  return permissions
}

async function rawTenantFeatures(supabase: any, tenantId: string | null | undefined): Promise<any> {
  if (!tenantId) return null
  const { data } = await supabase.from('tenants').select('features').eq('id', tenantId).maybeSingle()
  return data?.features ?? null
}

// ---------- output safety ----------
function esc(v: any): string {
  return String(v ?? '').replace(/[&<>"']/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' } as any)[ch])
}
function safeEmail(v: any): string | null {
  const e = String(v ?? '').trim()
  return /^[^\s@<>,;"'\\]+@[^\s@<>,;"'\\]+\.[^\s@<>,;"'\\]+$/.test(e) ? e : null // also blocks CR/LF header injection
}
/** Log the real error server-side, return a generic message to the client. */
function errMsg(e: any, fallback = 'Request failed. Please try again.'): string {
  console.error('API error:', e?.message || e)
  return fallback
}

// ---------- images: size + type validated, unguessable keys ----------
const MAX_IMAGE_BYTES = 8 * 1024 * 1024
function decodeImage(b64?: string | null): { bytes: Uint8Array; type: string; ext: string } | null {
  if (!b64 || typeof b64 !== 'string') return null
  const clean = b64.replace(/^data:image\/\w+;base64,/, '')
  if (clean.length > Math.ceil((MAX_IMAGE_BYTES * 4) / 3) + 8) return null
  let bytes: Uint8Array
  try { bytes = Uint8Array.from(atob(clean), (ch) => ch.charCodeAt(0)) } catch { return null }
  if (bytes.length < 16 || bytes.length > MAX_IMAGE_BYTES) return null
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return { bytes, type: 'image/jpeg', ext: 'jpg' }
  if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return { bytes, type: 'image/png', ext: 'png' }
  return null // anything that is not really a JPEG/PNG is rejected
}
/** Stores an image under a random key (capability URL). Returns null if the payload is not a valid image. */

// ---------- Industry Logo: SVG / PNG / JPG up to 5MB ----------
const MAX_LOGO_BYTES = 5 * 1024 * 1024;

function decodeBrandLogo(input?: string | null): { bytes: Uint8Array; type: string; ext: string } | null {
  if (!input || typeof input !== 'string') return null;
  const isSvgData = input.startsWith('data:image/svg+xml;base64,');
  const clean = input.replace(/^data:image\/[a-zA-Z0-9+.-]+;base64,/, '');
  if (clean.length > Math.ceil((MAX_LOGO_BYTES * 4) / 3) + 16) return null;
  let bytes: Uint8Array;
  try { bytes = Uint8Array.from(atob(clean), (ch) => ch.charCodeAt(0)); } catch { return null; }
  if (bytes.length < 16 || bytes.length > MAX_LOGO_BYTES) return null;
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return { bytes, type: 'image/jpeg', ext: 'jpg' };
  if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return { bytes, type: 'image/png', ext: 'png' };
  const sample = new TextDecoder().decode(bytes.slice(0, 2048));
  if (isSvgData || sample.includes('<svg')) {
    const fullSvg = new TextDecoder().decode(bytes);
    if (/<script[\s>]|onload=|onerror=|javascript:/i.test(fullSvg)) return null;
    return { bytes, type: 'image/svg+xml', ext: 'svg' };
  }
  return null;
}

async function storeBrandLogo(
  bucket: R2Bucket,
  origin: string,
  tenantId: string,
  input?: string | null
): Promise<string | null> {
  if (!input) return null;
  if (input.startsWith(`${origin}/api/v1/media/`)) return input;
  const parsed = decodeBrandLogo(input);
  if (!parsed) return null;
  const key = `logos/tenant_${tenantId}_${crypto.randomUUID()}.${parsed.ext}`;
  await bucket.put(key, parsed.bytes, { httpMetadata: { contentType: parsed.type } });
  return `${origin}/api/v1/media/${key}`;
}

async function storeImage(bucket: R2Bucket, origin: string, folder: string, prefix: string, input?: string | null): Promise<string | null> {
  if (!input) return null
  if (input.startsWith(`${origin}/api/v1/media/`)) return input // already one of ours
  const img = decodeImage(input)
  if (!img) return null
  const key = `${folder}/${prefix}_${crypto.randomUUID()}.${img.ext}`
  await bucket.put(key, img.bytes, { httpMetadata: { contentType: img.type } })
  return `${origin}/api/v1/media/${key}`
}

// ---------- geofence ----------
function distanceMeters(lat1: number, lng1: number, lat2: number, lng2: number): number {
  const R = 6371000, rad = (d: number) => (d * Math.PI) / 180
  const dLat = rad(lat2 - lat1), dLng = rad(lng2 - lng1)
  const a = Math.sin(dLat / 2) ** 2 + Math.cos(rad(lat1)) * Math.cos(rad(lat2)) * Math.sin(dLng / 2) ** 2
  return 2 * R * Math.asin(Math.min(1, Math.sqrt(a)))
}

// ---------- login brute-force protection (table: login_attempts, see SQL/003) ----------
const LOGIN_WINDOW_MS = 15 * 60 * 1000
async function isLoginLocked(supabase: any, key: string): Promise<number> {
  try {
    const { data } = await supabase.from('login_attempts').select('locked_until').eq('attempt_key', key).maybeSingle()
    const until = data?.locked_until ? new Date(data.locked_until).getTime() : 0
    return until > Date.now() ? Math.ceil((until - Date.now()) / 1000) : 0
  } catch { return 0 } // if the table is missing, do not block logins
}
async function recordLoginFailure(supabase: any, key: string, max: number) {
  try {
    const { data } = await supabase.from('login_attempts').select('fail_count, window_start').eq('attempt_key', key).maybeSingle()
    const now = Date.now()
    const fresh = !data || now - new Date(data.window_start).getTime() > LOGIN_WINDOW_MS
    const count = fresh ? 1 : (data.fail_count || 0) + 1
    await supabase.from('login_attempts').upsert({
      attempt_key: key,
      fail_count: count,
      window_start: fresh ? new Date(now).toISOString() : data.window_start,
      locked_until: count >= max ? new Date(now + LOGIN_WINDOW_MS).toISOString() : null,
    }, { onConflict: 'attempt_key' })
  } catch {}
}
async function clearLoginFailures(supabase: any, key: string) {
  try { await supabase.from('login_attempts').delete().eq('attempt_key', key) } catch {}
}

// ---------- per-tenant configuration (admin_configurations rows are stored as "t:<tenantId>:<KEY>") ----------
const cfgKey = (tenantId: string, key: string) => `t:${tenantId}:${key}`
const SECRET_KEYS = new Set(['GMAIL_CLIENT_SECRET', 'GMAIL_REFRESH_TOKEN', 'GMAIL_ACCESS_TOKEN', 'SMTP_PASS', 'WHATSAPP_API_TOKEN', 'TELEGRAM_BOT_TOKEN'])
const MASK = '********'

/** Which keys may this tenant even see or write? Unpurchased channel keys do not exist for them. */
function configKeyAllowed(key: string, f: ReturnType<typeof normalizeTenantFeatures>): boolean {
  if (key === 'GUARD_EXTENDED_PROFILES') return false // legacy global blob, never exposed
  if (key === 'DAILY_REPORT_SHIFTS') return f.module_patrol.allow_daily_reports || f.module_patrol.allow_shift_timing // PHASE13_SHIFT_DEFINE
  if (key.startsWith('DAILY_REPORT_')) return f.module_patrol.allow_daily_reports
  if (key === 'RENEW_ON_NEW_GUARD') return f.module_patrol.allow_guest_enrollment
  const ch = f.module_integrations.channels
  if (key.startsWith('GMAIL_') || key === 'ENABLE_GMAIL') return ch.gmail_oauth
  if (key.startsWith('SMTP_') || key === 'ENABLE_SMTP' || key === 'EMAIL_PROVIDER') return ch.smtp_email || ch.gmail_oauth
  if (key === 'MANAGER_EMAIL') return ch.gmail_oauth || ch.smtp_email
  if (key.startsWith('WHATSAPP_') || key === 'ENABLE_WHATSAPP' || key === 'MANAGER_PHONE') return ch.whatsapp_api
  if (key.startsWith('TELEGRAM_') || key === 'ENABLE_TELEGRAM') return ch.telegram_bot
  return true // non-integration settings
}

async function loadTenantConfig(supabase: any, tenantId: string): Promise<Record<string, string>> {
  const prefix = `t:${tenantId}:`
  const { data } = await supabase.from('admin_configurations').select('key_name, key_value').like('key_name', `${prefix}%`)
  const out: Record<string, string> = {}
  for (const r of data || []) out[String(r.key_name).slice(prefix.length)] = r.key_value
  return out
}

async function tenantFeaturesFor(supabase: any, tenantId: string | null | undefined) {
  return normalizeTenantFeatures(await rawTenantFeatures(supabase, tenantId))
}

// ---------- gates ----------
const requireAuth = makeRequireAuth(getSupabase, loadUserPerms)
const adminTiers = requireTier('SUPER_ADMIN', 'INDUSTRY_ADMIN')
const superOnly = requireTier('SUPER_ADMIN')

// PHASE13_SUPERVISOR_WEB: a supervisor with "web console" ticked may use the Incidents page; everything else stays admin-only.
async function webSupervisorOk(supabase: any, a: any): Promise<boolean> {
  if (a.tier !== 'USER') return false
  const scope = await incidentScopeFor(supabase, a)
  if (scope.kind === 'own') return false // guards (and anyone who is not a supervisor) never
  const ext = (await getGuardExtendedProfilesMap(supabase))[a.guard_id] || {}
  return ext.web_console === true
}
async function adminOrWebSupervisor(c: any, next: () => Promise<void>) {
  const a = c.get('auth')
  if (a.tier === 'SUPER_ADMIN' || a.tier === 'INDUSTRY_ADMIN') return next()
  if (await webSupervisorOk(getSupabase(c.env), a)) return next()
  return c.json({ success: false, message: 'Not Found' }, 404)
}
// same, and for a USER the incident itself must be inside their scope
async function adminOrWebSupervisorOnIncident(c: any, next: () => Promise<void>) {
  const a = c.get('auth')
  if (a.tier !== 'USER') return adminOrWebSupervisor(c, next)
  const supabase = getSupabase(c.env)
  if (!(await webSupervisorOk(supabase, a))) return c.json({ success: false, message: 'Not Found' }, 404)
  const inc = await resolveIncidentRecord(supabase, c.req.param('id'), scopeTenant(c))
  if (!inc || !(await isMyIncident(supabase, a, inc))) return c.json({ success: false, message: 'Not Found' }, 404)
  await next()
}

/** Row must belong to the caller's tenant, otherwise it "does not exist" (404). */
function ownedRow(table: string, column: string, param: string) {
  return async (c: any, next: () => Promise<void>) => {
    const a = c.get('auth') as AuthContext
    if (a.tier === 'SUPER_ADMIN') return next()
    const { data } = await getSupabase(c.env).from(table).select('tenant_id').eq(column, c.req.param(param)).maybeSingle()
    if (!data || data.tenant_id !== a.tenant_id) return c.json({ success: false, message: 'Not Found' }, 404)
    await next()
  }
}

function extractGuardCoordsFromScan(scan: any): { lat: number; lng: number } {
  const directLat = Number(scan.guard_lat ?? scan.lat ?? 0);
  const directLng = Number(scan.guard_lng ?? scan.lng ?? 0);
  if (directLat !== 0 && directLng !== 0 && !isNaN(directLat) && !isNaN(directLng)) {
    return { lat: directLat, lng: directLng };
  }

  for (const val of Object.values(scan)) {
    if (typeof val === 'string') {
      const clean = val.trim();
      const hasSrid = clean.toUpperCase().startsWith('0101000020');
      const noSrid = clean.toUpperCase().startsWith('0101000000');
      if ((hasSrid || noSrid) && clean.length >= (hasSrid ? 50 : 42)) {
        try {
          const offset = hasSrid ? 18 : 10;
          const bytes = new Uint8Array(16);
          for (let i = 0; i < 16; i++) {
            bytes[i] = parseInt(clean.slice(offset + i * 2, offset + i * 2 + 2), 16);
          }
          const view = new DataView(bytes.buffer);
          const lng = view.getFloat64(0, true);
          const lat = view.getFloat64(8, true);
          if (!isNaN(lat) && !isNaN(lng) && Math.abs(lat) <= 90 && Math.abs(lng) <= 180 && lat !== 0) {
            return { lat, lng };
          }
        } catch (_) {}
      }
      const ptMatch = clean.match(/POINT\s*\(\s*([-\d.]+)\s+([-\d.]+)\s*\)/i);
      if (ptMatch) {
        return { lat: parseFloat(ptMatch[2]), lng: parseFloat(ptMatch[1]) };
      }
    } else if (val && typeof val === 'object' && Array.isArray((val as any).coordinates)) {
      const [lng, lat] = (val as any).coordinates;
      if (lat && lng) return { lat: Number(lat), lng: Number(lng) };
    }
  }

  return { lat: 0, lng: 0 };
}

// ==========================================
// AUTH + STRICT FEATURE CASCADE (runs BEFORE every handler below)
//   no token              -> 401
//   tenant didn't buy it  -> 404  (endpoint "does not exist" for this tenant)
//   bought, not allocated -> 403
// ==========================================

// Public static map composite renderer: embeds Esri World Street Map tiles ({z}/{ty}/{tx}) + QR/Capture pins in one image
app.get('/api/v1/public/route-map.svg', async (c) => {
  const parsePts = (raw: string | undefined) =>
    String(raw || '')
      .split(';')
      .map((item) => item.trim())
      .filter(Boolean)
      .map((item) => {
        const [latS, lngS, driftS, qrIdxS, colS] = item.split(',');
        return {
          lat: Number(latS),
          lng: Number(lngS),
          drift: driftS != null ? Number(driftS) : 0,
          qrIdx: qrIdxS != null ? Number(qrIdxS) : -1,
          color: /^[0-9a-f]{6}$/i.test(colS || '') ? '#' + colS : '',
        };
      })
      .filter((p) => !Number.isNaN(p.lat) && !Number.isNaN(p.lng) && p.lat !== 0 && p.lng !== 0);

  const qrPts = parsePts(c.req.query('qr'));
  const capPts = parsePts(c.req.query('cap'));
  // PHASE24_TRAIL: walked path. Format: <colour>:lat,lng;lat,lng|<colour>:lat,lng;...
  const trailAll = String(c.req.query('trail') || '').split('|').filter(Boolean).map((g) => {
    const cut = g.indexOf(':');
    const col = cut > 0 ? g.slice(0, cut) : '';
    const pts = (cut > 0 ? g.slice(cut + 1) : g).split(';').map((it) => it.split(',').map(Number))
      .filter((a) => a.length === 2 && Number.isFinite(a[0]) && Number.isFinite(a[1]) && a[0] !== 0 && a[1] !== 0)
      .map((a) => ({ lat: a[0], lng: a[1] }));
    return { color: /^[0-9a-f]{6}$/i.test(col) ? '#' + col : '#2563eb', pts, gap: col === 'gap' };
  }).filter((g) => g.pts.length > 1);
  const trailGroups = trailAll.filter((g) => !g.gap).slice(0, 40); // PHASE28_GAPS: 'gap' groups are dotted lines (no GPS signal)
  const gapGroups = trailAll.filter((g) => g.gap).slice(0, 20);
  const all = [...qrPts, ...capPts, ...trailGroups.flatMap((g) => g.pts), ...gapGroups.flatMap((g) => g.pts)];

  const W = 660;
  let H = 300; // PHASE24C_FIT: grows (up to 440) for tall routes
  if (all.length === 0) {
    const emptySvg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}"><rect width="100%" height="100%" fill="#f8fafc"/></svg>`;
    return new Response(emptySvg, { headers: { 'Content-Type': 'image/svg+xml; charset=utf-8', 'Cache-Control': 'public, max-age=86400' } });
  }

  // PHASE24C_FIT: zoom out until every point (and the labels around it) fits in the picture; centre on the middle of the route
  const bMinLat = Math.min(...all.map((p) => p.lat)), bMaxLat = Math.max(...all.map((p) => p.lat));
  const bMinLng = Math.min(...all.map((p) => p.lng)), bMaxLng = Math.max(...all.map((p) => p.lng));
  const centerLat = (bMinLat + bMaxLat) / 2;
  const centerLng = (bMinLng + bMaxLng) / 2;
  const PAD_X = 34, PAD_TOP = 46, PAD_BOT = 46; // room for the stop labels (above the point) and the drift badge + caption bar (below) PHASE26_PDFMAP
  const worldX = (lng: number, zz: number) => ((lng + 180) / 360) * Math.pow(2, zz) * 256;
  const worldY = (lat: number, zz: number) => { const r = (lat * Math.PI) / 180; return ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2) * Math.pow(2, zz) * 256; };
  let zoom = Math.min(19, Math.max(8, Number(c.req.query('z') || 17)));
  H = Math.min(440, Math.max(300, Math.ceil(worldY(bMinLat, zoom) - worldY(bMaxLat, zoom)) + PAD_TOP + PAD_BOT));
  while (zoom > 8 && ((worldX(bMaxLng, zoom) - worldX(bMinLng, zoom)) > W - 2 * PAD_X || (worldY(bMinLat, zoom) - worldY(bMaxLat, zoom)) > H - PAD_TOP - PAD_BOT)) zoom--;
  const n = Math.pow(2, zoom);
  const lngToWorldX = (lng: number) => ((lng + 180) / 360) * n * 256;
  const latToWorldY = (lat: number) => {
    const rad = (lat * Math.PI) / 180;
    return ((1 - Math.log(Math.tan(rad) + 1 / Math.cos(rad)) / Math.PI) / 2) * n * 256;
  };

  const cWorldX = lngToWorldX(centerLng);
  const cWorldY = latToWorldY(centerLat);
  const topLeftWorldX = cWorldX - W / 2;
  const topLeftWorldY = cWorldY - (PAD_TOP + (H - PAD_BOT)) / 2; // PHASE24C_FIT: the route sits in the free area between the label margins

  const toX = (lng: number) => Math.round(lngToWorldX(lng) - topLeftWorldX);
  const toY = (lat: number) => Math.round(latToWorldY(lat) - topLeftWorldY);

  // Fetch surrounding Esri World_Street_Map tiles (note Esri tile URL order: /tile/{zoom}/{ty}/{tx})
  const minTileX = Math.floor(topLeftWorldX / 256);
  const maxTileX = Math.floor((topLeftWorldX + W) / 256);
  const minTileY = Math.floor(topLeftWorldY / 256);
  const maxTileY = Math.floor((topLeftWorldY + H) / 256);

  const fetchTiles = async (service: string) => {
  const tilePromises: Promise<string>[] = [];
  for (let tx = minTileX; tx <= maxTileX; tx++) {
    for (let ty = minTileY; ty <= maxTileY; ty++) {
      const drawX = Math.round(tx * 256 - topLeftWorldX);
      const drawY = Math.round(ty * 256 - topLeftWorldY);
      const tileUrl = `https://server.arcgisonline.com/ArcGIS/rest/services/${service}/MapServer/tile/${zoom}/${ty}/${tx}`;
      tilePromises.push(
        fetch(tileUrl, { signal: AbortSignal.timeout(5000) })
          .then(async (res) => {
            if (!res.ok) return '';
            const buf = await res.arrayBuffer();
            const bytes = new Uint8Array(buf);
            if (bytes.length > 524288 || bytes[0] !== 0xff || bytes[1] !== 0xd8) return '';
            let bin = '';
            for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
            const b64 = btoa(bin);
            return `<image href="data:image/jpeg;base64,${b64}" xlink:href="data:image/jpeg;base64,${b64}" x="${drawX}" y="${drawY}" width="256" height="256" />`;
          })
          .catch(() => '')
      );
    }
  }
  const results = await Promise.all(tilePromises);
  return results.every(Boolean) ? results.join('') : '';
  };
  let service = c.req.query('style') === 'street' ? 'World_Street_Map' : 'World_Imagery';
  let tileImages = await fetchTiles(service);
  if (!tileImages && service === 'World_Imagery') { service = 'World_Street_Map'; tileImages = await fetchTiles(service); }
  const mapNote = tileImages ? (service === 'World_Imagery' ? 'Satellite: Esri World Imagery' : 'Street: Esri World Street Map') : 'Basemap unavailable';

  const radC = (centerLat * Math.PI) / 180;
  const metersPerTile = (40075016.686 * Math.cos(radC)) / n;
  const pxPerMeter = 256 / metersPerTile;
  const ringRadiusPx = Math.max(16, Math.round(50 * pxPerMeter));

  const geofenceRings = qrPts.map((p) => {
    const x = toX(p.lng), y = toY(p.lat);
    return `<circle cx="${x}" cy="${y}" r="${ringRadiusPx}" fill="rgba(16,185,129,0.14)" stroke="#059669" stroke-width="1.5" stroke-dasharray="4,3"/>`;
  }).join('');

  const qrPolyline = qrPts.map((p) => `${toX(p.lng)},${toY(p.lat)}`).join(' ');
  const capPolyline = capPts.map((p) => `${toX(p.lng)},${toY(p.lat)}`).join(' ');

  const driftLines: string[] = [];
  const driftBadges: string[] = [];
  capPts.forEach((cp, idx) => {
    const targetIdx = cp.qrIdx >= 0 && cp.qrIdx < qrPts.length ? cp.qrIdx : (idx < qrPts.length ? idx : -1);
    if (targetIdx < 0) return;
    const qp = qrPts[targetIdx];
    const x1 = toX(qp.lng), y1 = toY(qp.lat);
    const x2 = toX(cp.lng), y2 = toY(cp.lat);
    const distM = Math.round(cp.drift);
    const midX = Math.round((x1 + x2) / 2);
    const midY = Math.round((y1 + y2) / 2) + 22;
    const labelStr = distM >= 1000 ? `${(distM / 1000).toFixed(1)}km` : `${distM}m`;
    const badgeW = Math.max(38, labelStr.length * 7 + 10);
    driftLines.push(`<line x1="${x1}" y1="${y1}" x2="${x2}" y2="${y2}" stroke="#dc2626" stroke-width="2.2" stroke-dasharray="4,3" />`);
    driftBadges.push(`
      <rect x="${midX - badgeW / 2}" y="${midY - 10}" width="${badgeW}" height="15" rx="4" fill="#fef3c7" stroke="#d97706" stroke-width="1"/>
      <text x="${midX}" y="${midY + 1}" text-anchor="middle" fill="#92400e" font-family="Arial,sans-serif" font-size="9" font-weight="bold">${labelStr}</text>
    `);
  });

  const qrMarkers = qrPts.map((p, idx) => {
    const x = toX(p.lng), y = toY(p.lat);
    return `<g transform="translate(${x},${y})">
      <rect x="-22" y="-11" width="44" height="20" rx="5" fill="#059669" stroke="#ffffff" stroke-width="2"/>
      <text y="3" text-anchor="middle" fill="#ffffff" font-family="Arial,sans-serif" font-size="9.5" font-weight="bold">QR #${idx + 1}</text>
    </g>`;
  }).join('');

  const capMarkers = capPts.map((p, idx) => {
    const x = toX(p.lng), y = toY(p.lat);
    const far = p.drift > 50;
    const fill = p.color || (far ? '#dc2626' : '#2563eb');
    const tag = capPts.length > 1 && idx === 0 ? ' START' : capPts.length > 1 && idx === capPts.length - 1 ? ' END' : '';
    const labelTxt = `Cap #${idx + 1}${tag}${p.color && far ? ' !' : ''}`;
    const lw = Math.max(46, labelTxt.length * 5.4 + 10);
    return `<g transform="translate(${x},${y})">
      <rect x="${-lw / 2}" y="-33" width="${lw}" height="18" rx="5" fill="${fill}" stroke="${p.color && far ? '#f59e0b' : '#ffffff'}" stroke-width="2"/>
      <text y="-21" text-anchor="middle" fill="#ffffff" font-family="Arial,sans-serif" font-size="9" font-weight="bold">${labelTxt}</text>
    </g>`;
  }).join('');
  const capDots = capPts.map((p) => `<circle cx="${toX(p.lng)}" cy="${toY(p.lat)}" r="5" fill="${p.color || (p.drift > 50 ? '#dc2626' : '#2563eb')}" stroke="#ffffff" stroke-width="2"/>`).join('');

  // PHASE29_LINES: a capture line next to the walked path looked like a second path: it is only drawn when there is no walked path
  const trailSvg = trailGroups.map((g) => {
    const line = g.pts.map((p) => `${toX(p.lng)},${toY(p.lat)}`).join(' ');
    return `<polyline fill="none" stroke="#ffffff" stroke-width="5.5" stroke-linejoin="round" stroke-linecap="round" opacity="0.85" points="${line}" /><polyline fill="none" stroke="${g.color}" stroke-width="3" stroke-linejoin="round" stroke-linecap="round" points="${line}" />`;
  }).join('') + (trailGroups.length > 0 ? (() => {
    const a = trailGroups[0].pts[0], z = trailGroups[trailGroups.length - 1].pts[trailGroups[trailGroups.length - 1].pts.length - 1];
    return `<circle cx="${toX(a.lng)}" cy="${toY(a.lat)}" r="6" fill="#16a34a" stroke="#ffffff" stroke-width="2.5"/><circle cx="${toX(z.lng)}" cy="${toY(z.lat)}" r="6" fill="#dc2626" stroke="#ffffff" stroke-width="2.5"/>`;
  })() : '');

  const gapSvg = gapGroups.map((g) => { const line = g.pts.map((p) => `${toX(p.lng)},${toY(p.lat)}`).join(' '); return `<polyline fill="none" stroke="#ffffff" stroke-width="4.5" opacity="0.85" points="${line}" /><polyline fill="none" stroke="#334155" stroke-width="2.4" stroke-linecap="round" stroke-dasharray="1,6" points="${line}" />`; }).join('');
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
    <rect width="${W}" height="${H}" fill="#f1f5f9"/>
    ${tileImages}
    ${geofenceRings}
    ${trailSvg}
    ${gapSvg}
    ${qrPts.length > 1 ? `<polyline fill="none" stroke="#059669" stroke-width="2.5" stroke-dasharray="6,4" points="${qrPolyline}" />` : ''}
    ${trailGroups.length > 0 ? '' : (() => { const g = new Map<string, string[]>(); capPts.forEach((p) => { const k = p.color || '#2563eb'; g.set(k, [...(g.get(k) || []), `${toX(p.lng)},${toY(p.lat)}`]); }); return [...g.entries()].filter(([, pts]) => pts.length > 1).map(([k, pts]) => `<polyline fill="none" stroke="${k}" stroke-width="2.5" points="${pts.join(' ')}" />`).join(''); })()}
    ${driftLines.join('')}
    ${capDots}
    ${qrMarkers}
    ${capMarkers}
    ${driftBadges.join('')}
    <rect x="8" y="${H - 22}" width="430" height="16" rx="4" fill="rgba(15,23,42,0.82)"/>
    <text x="14" y="${H - 11}" fill="#ffffff" font-family="Arial,sans-serif" font-size="9.5" font-weight="bold">Center: ${centerLat.toFixed(5)}, ${centerLng.toFixed(5)} · ${mapNote}</text>
  </svg>`;

  return new Response(svg, {
    headers: {
      'Content-Type': 'image/svg+xml; charset=utf-8',
      'Cache-Control': 'public, max-age=86400',
    },
  });
});

app.use('/api/v1/*', async (c, next) => {
  const p = new URL(c.req.url).pathname
  if (p === '/api/v1/auth/login' || p.startsWith('/api/v1/media/') || p.startsWith('/api/v1/guest/')) return next()
  return requireAuth(c, next)
})

const incidentsMod = requireModule('module_incidents')

// PHASE1: geofence admin + policy API (must stay AFTER the global requireAuth middleware above)
registerGeofenceRoutes(app, { getSupabase, adminOnly: adminTiers })
// PHASE12_INCIDENT_GROUPS: assignment groups (404 unless the Super Admin switched them on for the industry)
registerGroupRoutes(app, { getSupabase, adminOnly: adminTiers, gate: requireTenantFlag((f) => f.module_incidents.allow_assignment_groups), incidentsMod, splitEmails })
// PHASE2: server-side geofence enforcement for guard actions (AUDIT = record only, ENFORCE = block). Off unless L1+L2+active fence.
app.use('/api/v1/*', geofenceGate({ getSupabase }))

app.on('POST',   '/api/v1/scans', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('GET',    '/api/v1/scans', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('GET',    '/api/v1/rounds/:id/scans', adminTiers, requireModule('module_patrol'), ownedRow('rounds', 'id', 'id'))
app.on('POST',   '/api/v1/patrols/session/start', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/patrols/session/ping', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/patrols/sync', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('GET',    '/api/v1/patrols/handover-guards', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/patrols/handover', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('GET',    '/api/v1/patrols/handovers', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('GET',    '/api/v1/rounds/:id/live-trail', adminTiers, requireModule('module_patrol'), ownedRow('rounds', 'id', 'id'))
app.on('GET',    '/api/v1/shifts/active', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/shifts/start', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/shifts/end', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('GET',    '/api/v1/rounds', requireModule('module_patrol'))
app.on('POST',   '/api/v1/rounds', adminTiers, requireModule('module_patrol'))
app.on('DELETE', '/api/v1/rounds/:id', adminTiers, requireModule('module_patrol'), ownedRow('rounds', 'id', 'id'))
app.on('GET',    '/api/v1/guards/my-assigned-route', requireModule('module_patrol'), requirePermission('patrol_route'), requireTenantFlag((f) => f.module_patrol.allow_route_assignment))
app.on('GET',    '/api/v1/dashboard/summary', adminTiers)
app.on('POST',   '/api/v1/field/runs/:id/pause', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/field/runs/:id/resume', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/field/runs/:id/end', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('PATCH',  '/api/v1/rounds/:id/renewal', adminTiers, requireModule('module_patrol'), ownedRow('rounds', 'id', 'id'))
app.on('POST',   '/api/v1/rounds/:id/renew', adminTiers, requireModule('module_patrol'), ownedRow('rounds', 'id', 'id'))
app.on('POST',   '/api/v1/rounds/renew-all', adminTiers, requireModule('module_patrol'))
app.on('POST',   '/api/v1/daily-reports/send-now', adminTiers, requireModule('module_patrol'), requireTenantFlag((f) => f.module_patrol.allow_daily_reports))
app.on('GET',    '/api/v1/daily-reports/log', adminTiers, requireModule('module_patrol'), requireTenantFlag((f) => f.module_patrol.allow_daily_reports))
app.on('GET',    '/api/v1/daily-reports/route-report', adminTiers, requireModule('module_patrol'), requireTenantFlag((f) => f.module_patrol.allow_daily_reports)) // PHASE33_MAPS
app.on('GET',    '/api/v1/field/routes', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/field/runs/start', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('POST',   '/api/v1/field/runs/:id/complete', requireModule('module_patrol'), requirePermission('patrol_route'))
app.on('GET',    '/api/v1/checkpoints/:id/qr', adminTiers, requireModule('module_qr_generator'), ownedRow('checkpoints', 'checkpoint_id', 'id'))
app.on('GET',    '/api/v1/guards', adminOrWebSupervisor)
app.on('POST',   '/api/v1/guards', adminTiers)
app.on('PATCH',  '/api/v1/guards/:id', adminTiers)
app.on('POST',   '/api/v1/plants', adminTiers, requireTenantFlag((f) => f.module_patrol.allow_plant_management))
app.on('PATCH',  '/api/v1/plants/:id', adminTiers, requireTenantFlag((f) => f.module_patrol.allow_plant_management), ownedRow('plants', 'id', 'id'))
app.on('DELETE', '/api/v1/plants/:id', adminTiers, requireTenantFlag((f) => f.module_patrol.allow_plant_management), ownedRow('plants', 'id', 'id'))

app.on('POST',   '/api/v1/incidents', incidentsMod, requirePermission('report_incident'))
app.on('GET',    '/api/v1/incidents', incidentsMod, requirePermission('incident_tickets'))
app.on('GET',    '/api/v1/incidents/:id', incidentsMod, requirePermission('incident_tickets'))
app.on('POST',   '/api/v1/incidents/:id/updates', incidentsMod, requirePermission('incident_tickets'))
app.on('PATCH',  '/api/v1/incidents/:id', adminOrWebSupervisorOnIncident, incidentsMod)
app.on('PATCH',  '/api/v1/incidents/:id/resolve', adminOrWebSupervisorOnIncident, incidentsMod)
app.on('DELETE', '/api/v1/incidents/:id', adminTiers, incidentsMod)

app.on(['GET', 'POST'], '/api/v1/admin/configs', adminTiers)
app.on('POST', '/api/v1/admin/test-smtp', adminTiers, requireModule('module_integrations'))

app.on('POST',   '/api/v1/admin/test-gmail', adminTiers, requireModule('module_integrations'),
       requireTenantFlag((f) => f.module_integrations.channels.gmail_oauth))
app.on('GET',    '/api/v1/access-control/roles', adminTiers)
app.on('PUT',    '/api/v1/access-control/roles/:role', superOnly)
app.on('PATCH',  '/api/v1/access-control/guards/:id', adminTiers)
app.on(['GET', 'POST', 'PATCH'], '/api/v1/super-admin/*', superOnly)

// ==========================================
// R2 MEDIA STREAMING ROUTE
// ==========================================
app.get('/api/v1/media/*', async (c) => {
  try {
    const url = new URL(c.req.url);
    const fileKey = decodeURIComponent(url.pathname.replace('/api/v1/media/', ''));

    // PHASE33_MAPS: this address needs no login, so saved reports and maps (and system files) are never served here
    if (/^\/*(reports|_system)(\/|$)/i.test(fileKey)) return c.json({ error_code: 'NOT_FOUND', message: 'Image not found in storage.' }, 404);
    if (!fileKey || fileKey.includes('..') || fileKey.startsWith('/') || !/^[A-Za-z0-9_\-./]+$/.test(fileKey)) {
      return c.json({ error_code: 'BAD_REQUEST', message: 'Invalid file key.' }, 400);
    }

    const object = await c.env.R2_BUCKET.get(fileKey);
    if (!object) {
      return c.json({ error_code: 'NOT_FOUND', message: 'Image not found in storage.' }, 404);
    }

    const headers = new Headers();
    object.writeHttpMetadata(headers);
    headers.set('etag', object.httpEtag);
    const ct = object.httpMetadata?.contentType;
    headers.set('Content-Type', ct === 'image/png' ? 'image/png' : ct === 'image/svg+xml' ? 'image/svg+xml' : 'image/jpeg');
    headers.set('Access-Control-Allow-Origin', '*');
    headers.set('X-Content-Type-Options', 'nosniff');
    headers.set('Content-Security-Policy', "default-src 'none'; sandbox");
    headers.set('Cache-Control', 'private, max-age=86400');
    headers.set('Cross-Origin-Resource-Policy', 'cross-origin'); // lets the admin console show <img>

    return new Response(object.body, { status: 200, headers });
  } catch (error: any) {
    return c.json({ error_code: 'SERVER_ERROR', message: errMsg(error, 'Failed to stream media.') }, 500);
  }
});

// ==========================================
// 1. AUTH ROUTES (WITH DUAL-LAYER FEATURE INJECTION)
// ==========================================
// PHASE15_CHANGE_PASSWORD: a signed-in person changes their own password (current password required)
app.post('/api/v1/auth/change-password', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const { current_password, new_password } = z.object({
      current_password: z.string().min(1),
      new_password: z.string().min(8, 'The new password must be at least 8 characters.').max(128),
    }).parse(await c.req.json());
    if (current_password === new_password) return c.json({ success: false, message: 'The new password must be different from the current one.' }, 400);

    const key = `chg:${a.guard_id}`;
    const lockedFor = await isLoginLocked(supabase, key);
    if (lockedFor > 0) {
      c.header('Retry-After', String(lockedFor));
      return c.json({ success: false, message: `Too many wrong attempts. Try again in ${Math.ceil(lockedFor / 60)} minute(s).` }, 429);
    }
    const { data: g } = await supabase.from('guards').select('guard_id, password_hash, is_guest').eq('guard_id', a.guard_id).maybeSingle();
    if (!g || g.is_guest === true) return c.json({ success: false, message: 'Not Found' }, 404);
    const pw = await verifyPassword(current_password, g.password_hash);
    if (!pw.ok) {
      await recordLoginFailure(supabase, key, 5);
      return c.json({ success: false, message: 'The current password is not correct.' }, 400); // 400, not 401: the web app signs out on 401
    }
    await clearLoginFailures(supabase, key);
    const { error } = await supabase.from('guards').update({ password_hash: await hashPassword(new_password) }).eq('guard_id', a.guard_id);
    if (error) throw error;
    return c.json({ success: true, message: 'Password changed.' });
  } catch (error: any) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: error.errors[0]?.message || 'Invalid request.' }, 400);
    return c.json({ success: false, message: 'Could not change the password.' }, 500);
  }
});

app.post('/api/v1/auth/login', async (c) => {
  try {
    const { employee_code, password, device_id } = loginSchema.parse(await c.req.json())
    const supabase = getSupabase(c.env)

    const acctKey = `acct:${employee_code.trim().toLowerCase()}`
    const ipKey = `ip:${c.req.header('CF-Connecting-IP') || 'unknown'}`
    const lockedFor = Math.max(await isLoginLocked(supabase, acctKey), await isLoginLocked(supabase, ipKey))
    if (lockedFor > 0) {
      c.header('Retry-After', String(lockedFor))
      return c.json({ error_code: 'TOO_MANY_ATTEMPTS', message: `Too many failed attempts. Try again in ${Math.ceil(lockedFor / 60)} minute(s).` }, 429)
    }

    let { data: guard } = await supabase.from('guards').select('*').eq('employee_code', employee_code).maybeSingle()
    if (!guard) {
      // Not found exactly: allow a different letter case ("g-101" for "G-101"). Wildcard characters are escaped.
      const like = employee_code.trim().replace(/[\\%_]/g, (ch) => '\\' + ch)
      const { data: ci } = await supabase.from('guards').select('*').ilike('employee_code', like).limit(2)
      if (ci && ci.length === 1) guard = ci[0] // two codes that differ only by case: stay ambiguous, refuse
    }
    // Always run a hash so response time doesn't reveal whether the account exists.
    const pw = await verifyPassword(password, guard?.password_hash ?? 'pbkdf2$100000$AAAAAAAAAAAAAAAAAAAAAA==$AAAA')
    if (!guard || guard.is_active === false || guard.is_guest === true || !pw.ok) {
      await recordLoginFailure(supabase, acctKey, 5)
      await recordLoginFailure(supabase, ipKey, 30)
      return c.json({ error_code: 'INVALID_CREDENTIALS', message: 'Invalid Login.' }, 401)
    }
    await clearLoginFailures(supabase, acctKey)
    if (pw.needsUpgrade) {
      await supabase.from('guards').update({ password_hash: await hashPassword(password) }).eq('guard_id', guard.guard_id)
    }

    const ctx = await buildAuthContext(supabase, guard, loadUserPerms)
    const webConsole = ctx.tier === 'USER' ? await webSupervisorOk(supabase, { tier: 'USER', guard_id: guard.guard_id }) : false // PHASE13_SUPERVISOR_WEB
    if (ctx.tier !== 'SUPER_ADMIN' && !ctx.tenant_active) {
      return c.json({ error_code: 'TENANT_INACTIVE', message: 'Your organization is not active.' }, 403)
    }

    // Token carries identity only. Entitlements are re-read from the DB on every request.
    const access_token = await sign({
      sub: guard.guard_id,
      tier: ctx.tier,
      role: ctx.role,
      employee_code: guard.employee_code,
      tenant_id: ctx.tenant_id || '',
      device_id: device_id || 'unknown',
      exp: Math.floor(Date.now() / 1000) + 12 * 60 * 60,
    }, c.env.JWT_SECRET, 'HS256')

    return c.json({
      access_token,
      refresh_token: 'dummy_refresh_token_for_now',
      server_time_ms: Date.now(),
      guard: {
        guard_id: guard.guard_id,
        full_name: guard.full_name,
        employee_code: guard.employee_code,
        role: ctx.role,
        tier: ctx.tier,
        tenant_id: ctx.tenant_id,
        is_platform_super_admin: ctx.tier === 'SUPER_ADMIN',
        is_super_admin: ctx.tier !== 'USER', // legacy flag kept for older clients: "can use admin console"
        web_console: webConsole,
        site_location: guard.site_location || 'Main Plant',
        assigned_round_id: guard.assigned_round_id || null,
        assigned_round_ids: guard.assigned_round_ids || [],
      },
      app_permissions: ctx.access.active_permissions,
      visible_modules: uiModules(ctx),
      incident_form_fields: ctx.access.incident_form_fields,
      active_shift: null,
    }, 200)
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ error_code: 'BAD_REQUEST', message: 'Invalid fields.' }, 400)
    return c.json({ error_code: 'SERVER_ERROR', message: 'Server error.' }, 500)
  }
})

// ==========================================
// 2. PATROL SCANS API
// ==========================================
interface CheckpointRow { checkpoint_id: string; lat: any; lng: any; qr_payload: string | null; tenant_id: string | null; round_id?: string | null }

/** The checkpoint must exist AND belong to the caller's organization. */
async function loadCheckpointForScan(supabase: any, auth: AuthContext, checkpointId: string): Promise<CheckpointRow | null> {
  const { data: cp } = await supabase
    .from('checkpoints')
    .select('checkpoint_id, lat, lng, qr_payload, tenant_id, round_id')
    .eq('checkpoint_id', checkpointId)
    .maybeSingle()
  if (!cp) return null
  if (auth.tier !== 'SUPER_ADMIN' && cp.tenant_id !== auth.tenant_id) return null
  return cp as CheckpointRow
}

/**
 * Strict: the signature must be a real HMAC made with QR_SECRET (or the signature stored when the
 * checkpoint was created). There is NO coordinate-proximity fallback anymore.
 */
function isValidCheckpointSignature(qrSecret: string, cp: CheckpointRow, signature: string, qrLat: string, qrLng: string): boolean {
  const sig = String(signature || '').trim().toLowerCase()
  if (!sig) return false
  const hmac = (data: string) => CryptoJS.HmacSHA256(data, qrSecret).toString(CryptoJS.enc.Hex)

  if (safeEqual(sig, hmac(`${cp.checkpoint_id}|${cp.lat}|${cp.lng}`))) return true
  if (safeEqual(sig, hmac(`${cp.checkpoint_id}|${qrLat}|${qrLng}`))) return true // legacy QR codes printed with other number formatting

  if (cp.qr_payload) {
    const parts = cp.qr_payload.split('|')
    if (parts.length >= 4 && safeEqual(sig, parts[3].trim().toLowerCase())) return true
  }
  return false
}

/**
 * Grace window for QR codes printed BEFORE the secret was rotated. Per industry, switched on/off ONLY by the Super Admin
 * (tenants.qr_legacy_until). Asked only when the normal check has already failed, so normal scans pay nothing.
 *   - QR_SECRET_OLD set  -> the old code must carry a real signature made with the old secret (fully verified);
 *   - QR_SECRET_OLD not set -> accepted for a real checkpoint of THIS industry with a 64-hex signature (the guard must
 *     still be within range of the checkpoint, checked right after).
 * The window ends by itself; after that only codes signed with the current secret work.
 */
async function legacyQrAccepted(supabase: any, env: Bindings, tenantId: string | null | undefined, cp: CheckpointRow, signature: string, qrLat: string, qrLng: string): Promise<boolean> {
  try {
    const sig = String(signature || '').trim().toLowerCase()
    if (!tenantId || !cp || cp.tenant_id !== tenantId || !/^[0-9a-f]{64}$/.test(sig)) return false
    const { data } = await supabase.from('tenants').select('qr_legacy_until').eq('id', tenantId).maybeSingle()
    const until = data?.qr_legacy_until ? Date.parse(data.qr_legacy_until) : 0
    if (!(until > Date.now())) return false
    if (env.QR_SECRET_OLD) {
      const hmac = (d: string) => CryptoJS.HmacSHA256(d, env.QR_SECRET_OLD as string).toString(CryptoJS.enc.Hex)
      return safeEqual(sig, hmac(`${cp.checkpoint_id}|${cp.lat}|${cp.lng}`)) || safeEqual(sig, hmac(`${cp.checkpoint_id}|${qrLat}|${qrLng}`))
    }
    return true
  } catch {
    return false
  }
}

/** Server-side geofence: the guard must be physically near the checkpoint (client GPS is only trusted within a radius). */
function isGuardNearCheckpoint(env: Bindings, cp: CheckpointRow, guardLat: any, guardLng: any): boolean {
  const gLat = Number(guardLat), gLng = Number(guardLng), cLat = parseFloat(String(cp.lat)), cLng = parseFloat(String(cp.lng))
  if (![gLat, gLng, cLat, cLng].every(Number.isFinite)) return false
  if (Math.abs(gLat) > 90 || Math.abs(gLng) > 180) return false
  const radius = Number(env.GEOFENCE_RADIUS_M) > 0 ? Number(env.GEOFENCE_RADIUS_M) : 250
  return distanceMeters(gLat, gLng, cLat, cLng) <= radius
}

app.post('/api/v1/scans', async (c) => {
  try {
    const auth = c.get('auth');
    const guard_id = auth.guard_id;

    const body = await c.req.json();
    const {
      client_scan_id, checkpoint_id, qr_lat, qr_lng, signature,
      guard_lat, guard_lng, uptime_seconds, selfie_url, location_photo_url, photo_url, queued_for_seconds, manual_reason, manual_note
    } = scanSchema.parse(body);

    const supabase = getSupabase(c.env);

    const cp = await loadCheckpointForScan(supabase, auth, checkpoint_id);
    if (!cp) return c.json({ success: false, message: 'Checkpoint not found.' }, 404);

    // PHASE18_MANUAL: a manual (QR damaged) stop needs a photo of the damaged QR; its signature cannot be checked.
    if (manual_reason && !(location_photo_url || selfie_url || photo_url)) {
      return c.json({ success: false, message: 'Take a photo of the damaged QR code first.' }, 400);
    }
    if (!manual_reason && !isValidCheckpointSignature(c.env.QR_SECRET, cp, signature, qr_lat, qr_lng) && !(await legacyQrAccepted(supabase, c.env, auth.tenant_id, cp, signature, qr_lat, qr_lng))) {
      return c.json({ success: false, message: 'Invalid or forged QR Code detected.' }, 403);
    }
    if (!isGuardNearCheckpoint(c.env, cp, guard_lat, guard_lng)) {
      return c.json({ success: false, message: 'You are too far from this checkpoint to record a scan.' }, 403);
    }

    // PHASE14_DUP_SCAN: the same guard scanning the same checkpoint again within 2 minutes is one visit, not two.
    if (!(queued_for_seconds && queued_for_seconds > 30)) {
      const { data: recentSame } = await supabase.from('scans').select('*')
        .eq('guard_id', guard_id).eq('checkpoint_id', cp.checkpoint_id)
        .gte('scan_time', new Date(Date.now() - 120000).toISOString())
        .neq('client_scan_id', client_scan_id)
        .order('scan_time', { ascending: false }).limit(1);
      if (recentSame && recentSame.length > 0) {
        return c.json({ success: true, duplicate: true, verification: recentSame[0], route_completed: false });
      }
    }

    // PHASE18_ORDER: a route set to "scan in order" accepts only its next unscanned stop.
    // Fails open: any problem in this check never blocks a normal scan. Offline-queued scans are never refused.
    if (cp.round_id && !(queued_for_seconds && queued_for_seconds > 30)) {
      try {
        const { data: ordRound, error: ordErr } = await supabase.from('rounds').select('require_order').eq('id', cp.round_id).maybeSingle();
        if (!ordErr && (ordRound as any)?.require_order === true) {
          const ordBoard = await computeRouteBoard(supabase, c.env, cp.tenant_id || auth.tenant_id, guard_id, cp.round_id);
          const ordStops: any[] = (ordBoard[0] as any)?.checkpoints || [];
          const nextStop = ordStops.find((x: any) => !x.scanned);
          const thisStop = ordStops.find((x: any) => x.id === cp.checkpoint_id);
          if (nextStop && thisStop && !thisStop.scanned && nextStop.id !== thisStop.id) {
            return c.json({ success: false, message: `Please scan in order. Next stop: ${nextStop.name} (stop ${nextStop.sequence_order}).`, next_checkpoint_id: nextStop.id }, 409);
          }
        }
      } catch (ordCheckErr: any) {
        console.error('scan-order check skipped:', String(ordCheckErr?.message || ordCheckErr).slice(0, 200));
      }
    }

    const origin = new URL(c.req.url).origin;
    const finalSelfieUrl = await storeImage(c.env.R2_BUCKET, origin, 'scans', 'selfie', selfie_url || photo_url);
    const finalLocationUrl = (await storeImage(c.env.R2_BUCKET, origin, 'scans', 'location', location_photo_url)) || finalSelfieUrl;

    // Expected coordinates come from OUR database, never from the client.
    const { data, error } = await supabase.rpc('log_patrol_scan', {
      p_client_scan_id: client_scan_id,
      p_checkpoint_id: cp.checkpoint_id,
      p_guard_id: guard_id,
      p_guard_lat: guard_lat,
      p_guard_lng: guard_lng,
      p_expected_lat: parseFloat(String(cp.lat)),
      p_expected_lng: parseFloat(String(cp.lng)),
      p_uptime_seconds: uptime_seconds || 0,
      p_photo_url: finalLocationUrl || ''
    });

    if (error) {
      console.error('log_patrol_scan failed:', error);
      return c.json({ success: false, message: 'Could not record scan.' }, 500);
    }

    await supabase
      .from('scans')
      .update({
        round_id: (cp as any).round_id ?? c.req.param('round_id') ?? null,
        selfie_url: finalSelfieUrl,
        location_photo_url: finalLocationUrl,
        guard_lat: guard_lat,
        guard_lng: guard_lng,
        tenant_id: cp.tenant_id,
        ...(queued_for_seconds && queued_for_seconds > 30 ? { scan_time: new Date(Date.now() - queued_for_seconds * 1000).toISOString() } : {})
      })
      .eq('client_scan_id', client_scan_id)
      .eq('guard_id', guard_id); // can only touch your own scan

    if (manual_reason) {
      try {
        const nowIso = new Date().toISOString();
        const r1 = await supabase.from('scans').update({ is_manual: true, manual_reason, manual_note: manual_note || null })
          .eq('client_scan_id', client_scan_id).eq('guard_id', guard_id);
        const r2 = await supabase.from('checkpoints').update({
          qr_issue_at: nowIso, qr_issue_reason: manual_reason, qr_issue_note: manual_note || null,
          qr_issue_by: guard_id, qr_issue_photo: finalLocationUrl || finalSelfieUrl || null,
        }).eq('checkpoint_id', cp.checkpoint_id);
        if (r1.error || r2.error) console.error('manual stop tag failed (run SQL/023_qr_manual.sql):', String((r1.error || r2.error)?.message || '').slice(0, 200));
      } catch (manErr: any) {
        console.error('manual stop tag failed:', String(manErr?.message || manErr).slice(0, 200));
      }
    }

    let routeCompleted = false;
    let autoCompleteError: string | null = null;
    try {
    if (cp.round_id) {
      const rb = await computeRouteBoard(supabase, c.env, cp.tenant_id || auth.tenant_id, guard_id, cp.round_id);
      const rItem = rb[0];
      const missingCount = Array.isArray(rItem?.checkpoints) ? rItem.checkpoints.filter((x: any) => !x.scanned).length : 1;
      if (rItem && rItem.progress && rItem.progress.total > 0 && missingCount === 0) {
        const doneAt = new Date().toISOString();
        const { data: openSess } = await supabase.from('patrol_sessions')
          .select('id, round_id, guard_id, start_time, paused_seconds, paused_at')
          .eq('round_id', cp.round_id)
          .eq('guard_id', guard_id)
          .in('status', ['ACTIVE', 'PAUSED']);
        for (const s of openSess || []) {
          await supabase.from('patrol_sessions').update({
            status: 'COMPLETED',
            completed_route: true,
            end_time: doneAt,
            paused_at: null,
            paused_seconds: (s.paused_seconds || 0) + pausedExtraSeconds(s),
          }).eq('id', s.id);
          if (cp.tenant_id || auth.tenant_id) {
            c.executionCtx.waitUntil(dispatchRouteCompletionReport(c.env, (cp.tenant_id || auth.tenant_id) as string, guard_id, s, doneAt));
          }
          routeCompleted = true;
        }
      }
    }
    } catch (acErr: any) {
      // The scan is ALREADY saved. A problem in this optional extra step must not turn a good scan into an error.
      autoCompleteError = String(acErr?.message || acErr?.code || JSON.stringify(acErr) || 'unknown').slice(0, 300);
      console.error('route auto-complete failed (scan was saved):', autoCompleteError);
    }
    const showDetail = (c.env as any).ENVIRONMENT !== 'production';
    return c.json({ success: true, verification: data, route_completed: routeCompleted, ...(autoCompleteError && showDetail ? { auto_complete_error: autoCompleteError } : {}) });

  } catch (error: any) {
    if (error instanceof z.ZodError) {
      return c.json({ success: false, message: 'Invalid data format' }, 400);
    }
    const detail = String(error?.message || error?.code || (typeof error === 'string' ? error : '') || '').slice(0, 200);
    const showDetail = (c.env as any).ENVIRONMENT !== 'production';
    return c.json({ success: false, message: errMsg(error, 'Server error') + (showDetail && detail ? ` [${detail}]` : '') }, 500);
  }
});

app.get('/api/v1/scans', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    if (!authHeader || !authHeader.startsWith('Bearer ')) {
      return c.json({ success: false, message: 'Missing token' }, 401);
    }

    const token = authHeader.split(' ')[1];
    let payload;
    try {
      payload = await verify(token, c.env.JWT_SECRET, 'HS256');
    } catch (e) {
      return c.json({ success: false, message: 'Invalid or expired token' }, 401);
    }
    const guard_id = payload.sub as string;

    const supabase = getSupabase(c.env);

    const { data, error } = await supabase
      .from('scans')
      .select('*')
      .eq('guard_id', guard_id)
      .order('scan_time', { ascending: false })
      .limit(50);

    if (error) {
      return c.json({ success: false, message: errMsg(error) }, 500);
    }

    return c.json({ success: true, scans: data || [] });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});

app.get('/api/v1/rounds/:id/scans', async (c) => {
  try {
    const roundId = c.req.param('id');
    const supabase = getSupabase(c.env);

    const [cpRes, guardsRes] = await Promise.all([
      supabase.from('checkpoints').select('checkpoint_id, name, lat, lng').eq('round_id', roundId),
      applyTenant(supabase.from('guards').select('guard_id, full_name, employee_code'), scopeTenant(c))
    ]);

    if (cpRes.error) throw cpRes.error;
    const checkpoints = cpRes.data || [];
    const guardsMap = new Map((guardsRes.data || []).map((g: any) => [g.guard_id, g]));

    const checkpointIds = checkpoints.map((cp) => cp.checkpoint_id);

    const targetRoundId = c.req.param('id');
    let scans: any[] = [];
    if (targetRoundId || checkpointIds.length > 0) {
      let scanQuery = supabase.from('scans').select('*');
      if (targetRoundId && checkpointIds.length > 0) {
        scanQuery = scanQuery.or(`round_id.eq.${targetRoundId},checkpoint_id.in.(${checkpointIds.join(',')})`);
      } else if (targetRoundId) {
        scanQuery = scanQuery.eq('round_id', targetRoundId);
      } else {
        scanQuery = scanQuery.in('checkpoint_id', checkpointIds);
      }
      const { data: scanRecords, error: scanError } = await scanQuery
        .order('scan_time', { ascending: true });

      if (!scanError && scanRecords) {
        scans = scanRecords.map((s) => {
          const matchCp = checkpoints.find((cp) => cp.checkpoint_id === s.checkpoint_id);
          const matchGuard = s.guard_id ? guardsMap.get(s.guard_id) : null;
          const coords = extractGuardCoordsFromScan(s);

          return {
            ...s,
            guard_lat: coords.lat,
            guard_lng: coords.lng,
            checkpoint_name: matchCp?.name || s.checkpoint_id,
            expected_lat: matchCp?.lat,
            expected_lng: matchCp?.lng,
            guard_name: matchGuard?.full_name || 'Assigned Guard',
            guard_code: matchGuard?.employee_code || ''
          };
        });
      }
    }

    return c.json({ success: true, scans, checkpoints });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Failed to fetch round scans') }, 500);
  }
});

// ==========================================
// LIVE PATROL TRACKING
// ==========================================
app.post('/api/v1/patrols/session/start', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    if (!authHeader) return c.json({ success: false, message: 'Unauthorized' }, 401);
    const token = authHeader.split(' ')[1];
    const payload = await verify(token, c.env.JWT_SECRET, 'HS256');
    const guard_id = payload.sub as string;

    const { round_id, lat, lng } = await c.req.json();
    const supabase = getSupabase(c.env);

    const tenantId = c.get('auth').tenant_id;

    // PHASE16_HANDOVER: blocked only while the other guard is active; after 60 idle minutes the route is handed over
    const lock = await resolveRouteLockForStart(supabase, tenantId, round_id, guard_id);
    if (lock.blocked) return c.json({ success: false, message: lock.message }, 409);

    // Reuse existing ACTIVE/PAUSED session for this guard + route so back/reopen never creates duplicates
    const { data: myOpenSessions } = await supabase
      .from('patrol_sessions')
      .select('*')
      .eq('guard_id', guard_id)
      .eq('round_id', round_id)
      .in('status', ['ACTIVE', 'PAUSED'])
      .or('completed_route.is.null,completed_route.eq.false')
      .order('start_time', { ascending: false });

    let session = myOpenSessions?.[0] || null;
    if (session?.id) {
      if ((myOpenSessions?.length || 0) > 1) {
        const extraIds = (myOpenSessions || []).slice(1).map((s: any) => s.id);
        await supabase
          .from('patrol_sessions')
          .update({ status: 'ENDED_EARLY', end_time: new Date().toISOString(), ended_reason: 'OTHER', ended_note: 'Consolidated duplicate open session' })
          .in('id', extraIds);
      }
      const { data: updatedSession } = await supabase
        .from('patrol_sessions')
        .update({
          status: 'ACTIVE',
          paused_at: null,
          last_lat: lat ?? session.last_lat,
          last_lng: lng ?? session.last_lng,
          last_ping_at: new Date().toISOString()
        })
        .eq('id', session.id)
        .select()
        .single();
      if (updatedSession) session = updatedSession;
    } else {
      const { data: insertedSession, error: insertError } = await supabase
        .from('patrol_sessions')
        .insert([{
          round_id,
          guard_id,
          tenant_id: tenantId,
          status: 'ACTIVE',
          completed_route: false,
          start_time: new Date().toISOString(),
          last_lat: lat,
          last_lng: lng,
          last_ping_at: new Date().toISOString()
        }])
        .select()
        .single();
      if (insertError) throw insertError;
      session = insertedSession;
    }


    if (lat && lng) {
      await supabase.from('patrol_breadcrumbs').insert([{
        session_id: session.id,
        round_id,
        guard_id,
        lat,
        lng
      }]);
    }

    return c.json({ success: true, session });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Failed to start session') }, 500);
  }
});

app.post('/api/v1/patrols/session/ping', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    if (!authHeader) return c.json({ success: false, message: 'Unauthorized' }, 401);
    const token = authHeader.split(' ')[1];
    const payload = await verify(token, c.env.JWT_SECRET, 'HS256');
    const guard_id = payload.sub as string;

    const { session_id, round_id, lat, lng, is_final_stop, accuracy } = await c.req.json();
    const supabase = getSupabase(c.env);
    const auth = c.get('auth');
    const tenantId = auth?.tenant_id;
    const authenticatedGuardId = auth?.guard_id || guard_id;
    if (!session_id || !round_id || !tenantId || !authenticatedGuardId) {
      return c.json({ success: false, message: 'Invalid patrol tracking session.' }, 400);
    }
    const { data: ownedSession, error: sessionError } = await supabase
      .from('patrol_sessions')
      .select('id, guard_id, tenant_id, round_id, status, ended_reason, ended_note')
      .eq('id', session_id)
      .eq('guard_id', authenticatedGuardId)
      .eq('tenant_id', tenantId)
      .eq('round_id', round_id)
      .maybeSingle();
    if (sessionError) throw sessionError;
    if (!ownedSession) return c.json({ success: false, message: 'Patrol session not found.' }, 404);
    if (ownedSession.status !== 'ACTIVE' && !is_final_stop) {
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
    }
    const validCoordinates = Number.isFinite(lat) && Number.isFinite(lng) && Math.abs(lat) <= 90 && Math.abs(lng) <= 180;
    if (!validCoordinates) return c.json({ success: false, message: 'Invalid GPS coordinates.' }, 400);
    const now = new Date().toISOString();
    // PHASE18_BG: store the GPS accuracy (metres) when the app sends it; works even before the SQL column exists
    const crumbRow: Record<string, any> = { session_id, round_id, guard_id: authenticatedGuardId, lat, lng };
    const accNum = Number(accuracy);
    let { error: crumbError } = await supabase.from('patrol_breadcrumbs').insert([
      Number.isFinite(accNum) && accNum >= 0 && accNum < 100000 ? { ...crumbRow, accuracy: accNum } : crumbRow,
    ]);
    if (crumbError && /accuracy/i.test(String((crumbError as any).message || ''))) {
      ({ error: crumbError } = await supabase.from('patrol_breadcrumbs').insert([crumbRow]));
    }
    if (crumbError) throw crumbError;
    const updates: Record<string, any> = { last_lat: lat, last_lng: lng, last_ping_at: now };
    if (is_final_stop) { updates.status = 'COMPLETED'; updates.end_time = now; }
    const { data: session, error: updateError } = await supabase
      .from('patrol_sessions').update(updates).eq('id', session_id)
      .eq('guard_id', authenticatedGuardId).eq('tenant_id', tenantId).select().maybeSingle();
    if (updateError) throw updateError;
    return c.json({ success: true, session });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Ping failed') }, 500);
  }
});

// PHASE18_HANDOVER: colleagues a guard can hand the route to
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

app.get('/api/v1/rounds/:id/live-trail', async (c) => {
  try {
    const roundId = c.req.param('id');
    const sessionId = (c.req.query('session_id') || '').trim();
    const supabase = getSupabase(c.env);
    // PHASE28_TRAIL: a run that has no real session id (built from scans) is found by guard + time window, so the map shows THAT
    // run's walked path and not the newest session of the route.
    const qGuard = (c.req.query('guard_id') || '').trim();
    const qFrom = Date.parse(c.req.query('from') || '');
    const qTo = Date.parse(c.req.query('to') || '');
    let picked: any[] = [];
    if (!sessionId && qGuard && Number.isFinite(qFrom)) {
      const toMs = Number.isFinite(qTo) ? qTo : Date.now();
      const { data: cand } = await supabase.from('patrol_sessions').select('*')
        .eq('round_id', roundId).eq('guard_id', qGuard)
        .lte('start_time', new Date(toMs + 5 * 60000).toISOString())
        .order('start_time', { ascending: true }).limit(50);
      picked = (cand || []).filter((x: any) => (x.end_time ? Date.parse(x.end_time) : Number.MAX_SAFE_INTEGER) >= qFrom - 5 * 60000);
    } else {
      let sessionQuery = supabase.from('patrol_sessions').select('*').eq('round_id', roundId);
      if (sessionId) sessionQuery = sessionQuery.eq('id', sessionId);
      const { data: one } = await sessionQuery.order('start_time', { ascending: false }).limit(1).maybeSingle();
      if (one) picked = [one];
    }
    const session: any = picked.length > 0 ? picked[picked.length - 1] : null;

    if (!session) {
      return c.json({ success: true, has_session: false, breadcrumbs: [] });
    }

    const { data: breadcrumbs } = await supabase
      .from('patrol_breadcrumbs')
      .select('lat, lng, recorded_at, session_id')
      .in('session_id', picked.map((x: any) => x.id))
      .order('recorded_at', { ascending: true })
      .limit(5000);

    const { data: guard } = await supabase
      .from('guards')
      .select('full_name, employee_code')
      .eq('guard_id', session.guard_id)
      .maybeSingle();

    return c.json({
      success: true,
      has_session: true,
      session: {
        ...session,
        guard_name: guard?.full_name || 'Assigned Guard',
        guard_code: guard?.employee_code || ''
      },
      breadcrumbs: breadcrumbs || []
    });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

app.post('/api/v1/patrols/sync', async (c) => {
  try {
    const auth = c.get('auth');
    const guard_id = auth.guard_id;
    const origin = new URL(c.req.url).origin;
    const body = await c.req.json();

    if (!Array.isArray(body.scans) || body.scans.length > 50) {
      return c.json({ success: false, message: 'Send between 1 and 50 scans per sync.' }, 400);
    }
    const results: any[] = [];
    const supabase = getSupabase(c.env);

    for (const scan of body.scans) {
      const clientScanId = String(scan?.client_scan_id || '');
      if (!clientScanId || !scan?.checkpoint_id) {
        results.push({ client_scan_id: clientScanId, status: 'failed', reason: 'Malformed scan' });
        continue;
      }

      const cp = await loadCheckpointForScan(supabase, auth, String(scan.checkpoint_id));
      if (!cp || !(isValidCheckpointSignature(c.env.QR_SECRET, cp, String(scan.signature || ''), String(scan.qr_lat), String(scan.qr_lng)) || await legacyQrAccepted(supabase, c.env, auth.tenant_id, cp, String(scan.signature || ''), String(scan.qr_lat), String(scan.qr_lng)))) {
        results.push({ client_scan_id: clientScanId, status: 'failed', reason: 'Invalid Signature' });
        continue;
      }
      if (!isGuardNearCheckpoint(c.env, cp, scan.guard_lat, scan.guard_lng)) {
        results.push({ client_scan_id: clientScanId, status: 'failed', reason: 'Outside checkpoint range' });
        continue;
      }
      // PHASE2: work-zone policy for queued (offline) scans, judged by where the scan was taken.
      const syncZone = await geofenceDecide(c, supabase, auth, (Number.isFinite(Number(scan.guard_lat)) && Number.isFinite(Number(scan.guard_lng))) ? { lat: Number(scan.guard_lat), lng: Number(scan.guard_lng), is_mocked: scan.is_mocked === true } : null, 'patrols/sync');
      if (syncZone.block) {
        results.push({ client_scan_id: clientScanId, status: 'failed', reason: syncZone.decision.message || 'Outside work zone' });
        continue;
      }

      const selfieUrl = (await storeImage(c.env.R2_BUCKET, origin, 'scans', 'selfie', scan.selfie_url)) || '';
      const locationUrl = (await storeImage(c.env.R2_BUCKET, origin, 'scans', 'location', scan.location_photo_url)) || '';

      const { data, error } = await supabase.rpc('log_patrol_scan', {
        p_client_scan_id: clientScanId,
        p_checkpoint_id: cp.checkpoint_id,
        p_guard_id: guard_id,
        p_guard_lat: scan.guard_lat,
        p_guard_lng: scan.guard_lng,
        p_expected_lat: parseFloat(String(cp.lat)),
        p_expected_lng: parseFloat(String(cp.lng)),
        p_uptime_seconds: scan.uptime_seconds || 0,
        p_photo_url: locationUrl || selfieUrl
      });

      if (error) {
        console.error('log_patrol_scan failed:', error);
        results.push({ client_scan_id: clientScanId, status: 'failed', reason: 'DB Error' });
        continue;
      }

      await supabase
        .from('scans')
        .update({
          round_id: (cp as any).round_id ?? c.req.param('round_id') ?? null,
          selfie_url: selfieUrl,
          location_photo_url: locationUrl,
          guard_lat: scan.guard_lat,
          guard_lng: scan.guard_lng,
          tenant_id: cp.tenant_id
        })
        .eq('client_scan_id', clientScanId)
        .eq('guard_id', guard_id);

      results.push({ client_scan_id: clientScanId, status: data.status, verification: data });
    }

    return c.json({ success: true, synced_items: results });

  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Sync failed') }, 500);
  }
});

// ==========================================
// 3. SHIFT TRACKING API
// ==========================================
app.get('/api/v1/shifts/active', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    if (!authHeader || !authHeader.startsWith('Bearer ')) {
      return c.json({ success: false, message: 'Missing token' }, 401);
    }

    const token = authHeader.split(' ')[1];
    const payload = await verify(token, c.env.JWT_SECRET, 'HS256');
    const guard_id = payload.sub as string;

    const supabase = getSupabase(c.env);

    const { data: activeShift, error } = await supabase
      .from('shifts')
      .select('*')
      .eq('guard_id', guard_id)
      .eq('status', 'ACTIVE')
      .order('start_time', { ascending: false })
      .limit(1)
      .maybeSingle();

    if (error) return c.json({ success: false, message: errMsg(error) }, 500);

    return c.json({
      success: true,
      is_active: !!activeShift,
      shift: activeShift || null
    });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});

app.post('/api/v1/shifts/start', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    if (!authHeader || !authHeader.startsWith('Bearer ')) {
      return c.json({ success: false, message: 'Missing token' }, 401);
    }

    const token = authHeader.split(' ')[1];
    const payload = await verify(token, c.env.JWT_SECRET, 'HS256');
    const guard_id = payload.sub as string;

    const supabase = getSupabase(c.env);

    const { data: existingShift } = await supabase
      .from('shifts')
      .select('id')
      .eq('guard_id', guard_id)
      .eq('status', 'ACTIVE')
      .maybeSingle();

    if (existingShift) {
      return c.json({ success: true, message: 'Shift already active', shift: existingShift });
    }

    const { data: newShift, error } = await supabase
      .from('shifts')
      .insert([{
        guard_id,
        tenant_id: c.get('auth').tenant_id,
        status: 'ACTIVE',
        start_time: new Date().toISOString()
      }])
      .select()
      .single();

    if (error) return c.json({ success: false, message: errMsg(error) }, 500);

    return c.json({ success: true, message: 'Shift started', shift: newShift }, 201);
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});

app.post('/api/v1/shifts/end', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    if (!authHeader || !authHeader.startsWith('Bearer ')) {
      return c.json({ success: false, message: 'Missing token' }, 401);
    }

    const token = authHeader.split(' ')[1];
    const payload = await verify(token, c.env.JWT_SECRET, 'HS256');
    const guard_id = payload.sub as string;

    const supabase = getSupabase(c.env);

    const { data: updatedShifts, error } = await supabase
      .from('shifts')
      .update({
        status: 'COMPLETED',
        end_time: new Date().toISOString()
      })
      .eq('guard_id', guard_id)
      .eq('status', 'ACTIVE')
      .select();

    if (error) return c.json({ success: false, message: errMsg(error) }, 500);

    return c.json({
      success: true,
      message: 'Shift ended',
      shifts_closed: updatedShifts?.length || 0
    });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});

// ==========================================
// 4. ROUNDS & CHECKPOINTS CRUD API
// ==========================================
app.get('/api/v1/rounds', async (c) => {
  try {
    const supabase = getSupabase(c.env);

    const [roundsRes, cpRes, guardsRes, sessionsRes] = await Promise.all([
      applyTenant(supabase.from('rounds').select('*'), scopeTenant(c)).order('created_at', { ascending: false }),
      applyTenant(supabase.from('checkpoints').select('checkpoint_id, round_id, name, lat, lng, qr_payload, sequence_order'), scopeTenant(c)).order('sequence_order', { ascending: true }).order('name', { ascending: true }),
      applyTenant(supabase.from('guards').select('*'), scopeTenant(c)),
      supabase.from('patrol_sessions').select('id, round_id, guard_id, status, start_time, end_time, completed_route, ended_reason, ended_note, last_lat, last_lng, last_ping_at').or('status.in.(ACTIVE,PAUSED,COMPLETED,ENDED,ENDED_EARLY),completed_route.eq.true').order('start_time', { ascending: false }).limit(500)
    ]);

    if (roundsRes.error) return c.json({ success: false, message: errMsg(roundsRes.error) }, 500);
    if (cpRes.error) return c.json({ success: false, message: errMsg(cpRes.error) }, 500);

    const rounds = roundsRes.data || [];
    const checkpoints = cpRes.data || [];
    const guards = guardsRes.data || [];
    const allSessions = sessionsRes.data || [];
    const activeSessions = allSessions.filter((s: any) => (s.status === 'ACTIVE' || s.status === 'PAUSED') && !s.completed_route);
    const completedSessions = allSessions.filter((s: any) => s.completed_route === true || s.status === 'COMPLETED' || s.status === 'ENDED' || s.status === 'ENDED_EARLY');
    const guardById = new Map(guards.map((g: any) => [g.guard_id || g.id, g]));

    const roundsWithCheckpoints = rounds.map((round) => {
      const assignedGuards = guards.filter((g: any) => {
        const ids: string[] = Array.isArray(g.assigned_round_ids) ? g.assigned_round_ids : [];
        return g.assigned_round_id === round.id || ids.includes(round.id);
      }).map((g: any) => ({
        guard_id: g.guard_id,
        full_name: g.full_name,
        employee_code: g.employee_code
      }));

      const viewer = c.get('auth');
      return {
        ...round,
        // Field users never need colleagues' details. No-login guests also never get QR signatures:
        // they must scan the real QR code (the existing logged-in app still reads qr_payload, so it is kept for them).
        assigned_guards: viewer.tier === 'USER' ? [] : assignedGuards,
        checkpoints: checkpoints
          .filter((cp) => cp.round_id === round.id)
          .map((cp) => ({
            id: cp.checkpoint_id,
            name: cp.name,
            lat: cp.lat,
            lng: cp.lng,
            sequence_order: cp.sequence_order ?? 0,
            ...(viewer.is_guest ? {} : { qr_payload: cp.qr_payload })
          }))
      };
    });

    const enrichedRounds = roundsWithCheckpoints.map((r: any) => {
      const s = activeSessions.find((sess: any) => sess.round_id === r.id);
      const g: any = s ? guardById.get(s.guard_id) : null;
      const doneList = completedSessions
        .filter((cs: any) => cs.round_id === r.id)
        .map((cs: any) => {
          const cg: any = guardById.get(cs.guard_id);
          return {
            id: cs.id,
            guard_id: cs.guard_id,
            guard_name: cg?.full_name || cg?.name || 'Assigned Guard',
            guard_code: cg?.employee_code || '',
            status: cs.status,
            start_time: cs.start_time,
            end_time: cs.end_time || cs.last_ping_at || cs.start_time,
            completed_route: cs.completed_route === true || cs.status === 'COMPLETED',
            ended_reason: cs.ended_reason || null,
            ended_note: cs.ended_note || null,
          };
        });
      return {
        ...r,
        completed_sessions: doneList,
        active_session: s ? {
          ...s,
          guard_name: g?.full_name || g?.name || 'Active Guard',
          guard_code: g?.employee_code || '',
        } : null,
      };
    });
    return c.json({ success: true, rounds: enrichedRounds });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});

app.post('/api/v1/rounds', async (c) => {
  try {
    const body = await c.req.json();
    const { id, name, checkpoints } = roundSaveSchema.parse(body);
    const supabase = getSupabase(c.env);

    let activeRoundId = id;
    const authCtx = c.get('auth');
    const roundTenant = authCtx.tenant_id;
    if (!roundTenant) return c.json({ success: false, message: 'Select a tenant before creating routes.' }, 400);

    if (activeRoundId) {
      const { data: existingRound } = await supabase.from('rounds').select('tenant_id').eq('id', activeRoundId).maybeSingle();
      if (!existingRound || (authCtx.tier !== 'SUPER_ADMIN' && existingRound.tenant_id !== roundTenant)) {
        return c.json({ success: false, message: 'Not Found' }, 404);
      }
      const { error: updateError } = await supabase
        .from('rounds')
        .update({ name })
        .eq('id', activeRoundId);

      if (updateError) return c.json({ success: false, message: errMsg(updateError) }, 500);

      await supabase.from('checkpoints').delete().eq('round_id', activeRoundId);
    } else {
      const { data: newRound, error: insertError } = await supabase
        .from('rounds')
        .insert([{ name, tenant_id: roundTenant }])
        .select()
        .single();

      if (insertError) return c.json({ success: false, message: errMsg(insertError) }, 500);
      activeRoundId = newRound.id;
    }

    if (checkpoints.length > 0) {
      const rows = checkpoints.map((cp, idx) => {
        const isValidUUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(cp.id);
        const checkpointUuid = isValidUUID ? cp.id : crypto.randomUUID();

        const dataToSign = `${checkpointUuid}|${cp.lat}|${cp.lng}`;
        const signature = CryptoJS.HmacSHA256(dataToSign, c.env.QR_SECRET).toString(CryptoJS.enc.Hex);
        const signedPayload = `${dataToSign}|${signature}`;

        return {
          checkpoint_id: checkpointUuid,
          round_id: activeRoundId,
          name: cp.name,
          lat: cp.lat.toString(),
          lng: cp.lng.toString(),
          qr_payload: signedPayload,
          tenant_id: roundTenant,
          sequence_order: idx + 1,
          location: `SRID=4326;POINT(${cp.lng} ${cp.lat})`
        };
      });

      const { error: cpInsertError } = await supabase.from('checkpoints').insert(rows);
      if (cpInsertError) {
        return c.json({ success: false, message: errMsg(cpInsertError) }, 500);
      }
    }

    return c.json({ success: true, round_id: activeRoundId });
  } catch (error: any) {
    if (error instanceof z.ZodError) {
      return c.json({ success: false, message: 'Invalid payload', errors: error.errors }, 400);
    }
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});

app.delete('/api/v1/rounds/:id', async (c) => {
  try {
    const roundId = c.req.param('id');
    const supabase = getSupabase(c.env);

    const { data: doomed } = await supabase.from('rounds').select('tenant_id').eq('id', roundId).maybeSingle();

    const { error } = await supabase.from('rounds').delete().eq('id', roundId);
    if (error) return c.json({ success: false, message: errMsg(error) }, 500);

    // Take the deleted route off every guard that still had it assigned.
    if (doomed?.tenant_id) {
      const { data: members } = await supabase.from('guards').select('guard_id, assigned_round_id, assigned_round_ids').eq('tenant_id', doomed.tenant_id);
      for (const g of members || []) {
        const ids: string[] = Array.isArray(g.assigned_round_ids) ? g.assigned_round_ids : [];
        if (g.assigned_round_id === roundId || ids.includes(roundId)) {
          const keep = ids.filter((x) => x !== roundId);
          await supabase.from('guards').update({
            assigned_round_ids: keep,
            assigned_round_id: g.assigned_round_id === roundId ? keep[0] ?? null : g.assigned_round_id,
          }).eq('guard_id', g.guard_id);
        }
      }
    }

    return c.json({ success: true, message: 'Round deleted' });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});

// ==========================================
// 5. GUARD MANAGEMENT & HYBRID ACCESS CONTROL
// ==========================================
app.get('/api/v1/guards', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    if (c.get('auth').tier === 'USER') {
      // PHASE13_SUPERVISOR_WEB: a web supervisor only gets who can be chosen as a responder (no emails, phones, permissions)
      const [gr, extMap] = await Promise.all([
        applyTenant(supabase.from('guards').select('guard_id, full_name, role, assigned_plants, is_active, tenant_id'), scopeTenant(c)).eq('tier', 'USER'),
        getGuardExtendedProfilesMap(supabase),
      ]);
      const slim = (gr.data || []).filter((g: any) => g.is_active !== false).map((g: any) => ({
        guard_id: g.guard_id, full_name: g.full_name, role: g.role, tenant_id: g.tenant_id, is_active: true, tier: 'USER',
        assigned_plants: Array.isArray(g.assigned_plants) && g.assigned_plants.length > 0 ? g.assigned_plants : (extMap[g.guard_id]?.assigned_plants || []),
      }));
      return c.json({ success: true, guards: slim, tenants: [] });
    }
    
    const [guardsRes, roundsRes, extProfilesMap] = await Promise.all([
      (() => {
        const a = c.get('auth');
        let q: any = applyTenant(supabase.from('guards').select('*'), scopeTenant(c));
        if (a.tier !== 'SUPER_ADMIN') q = q.eq('tier', 'USER'); // plant admins manage users only
        return q.order('created_at', { ascending: false });
      })(),
      applyTenant(supabase.from('rounds').select('id, name'), scopeTenant(c)),
      getGuardExtendedProfilesMap(supabase)
    ]);
    const callerAuth = c.get('auth');
    const { data: tenantRows } = await supabase.from('tenants').select('id, name, code');
    const tenantNames = new Map<string, string>((tenantRows || []).map((t: any) => [t.id, t.name]));
    const ceiling = callerAuth.tier === 'SUPER_ADMIN'
      ? PERMISSION_KEYS
      : PERMISSION_KEYS.filter((k) => resolveAccess(callerAuth.tenant_features, Object.fromEntries(PERMISSION_KEYS.map((p) => [p, true]))).active_permissions[k]);

    if (guardsRes.error) throw guardsRes.error;

    const roundsMap = new Map((roundsRes.data || []).map((r: any) => [r.id, r]));

    const guardsWithRounds = await Promise.all((guardsRes.data || []).map(async (g: any) => {
      const ext = extProfilesMap[g.guard_id] || {};

      const rawRoundIds: string[] = Array.isArray(g.assigned_round_ids) && g.assigned_round_ids.length > 0
        ? g.assigned_round_ids
        : (g.assigned_round_id ? [g.assigned_round_id] : []);

      const uniqueRoundIds = Array.from(new Set(rawRoundIds.filter(Boolean)));
      const assignedRounds = uniqueRoundIds
        .map((id) => roundsMap.get(id))
        .filter(Boolean);

      // An explicitly stored empty array means the person has no plant assignments.
      // Do not resurrect stale values from GUARD_EXTENDED_PROFILES in that case.
      const rawPlants: string[] = Array.isArray(g.assigned_plants)
        ? g.assigned_plants
        : Array.isArray(ext.assigned_plants)
        ? ext.assigned_plants
        : [];
      const uniquePlants = Array.from(new Set(rawPlants.filter(Boolean)));
      const resolvedEmail = g.email || ext.email || null;
      const resolvedPhone = g.phone || ext.phone || null;

      const rawOverrides = g.app_permissions ?? ext.app_permissions ?? null;
      const hybrid = await resolveEffectivePermissions(supabase, g.role || 'Guard', rawOverrides);

      return {
        guard_id: g.guard_id,
        full_name: g.full_name,
        employee_code: g.employee_code,
        email: resolvedEmail,
        phone: resolvedPhone,
        role: g.role,
        tenant_id: g.tenant_id,
        site_location: g.site_location,
        shift_timing: g.shift_timing,
        is_active: g.is_active,
        created_at: g.created_at,
        reporting_to: g.reporting_to,
        assigned_plants: uniquePlants,
        limit_to_plants: ext.limit_to_plants === true,
        web_console: ext.web_console === true,
        assigned_round_id: uniqueRoundIds[0] || null,
        assigned_round_ids: uniqueRoundIds.filter((id) => roundsMap.has(id)), // never report deleted routes
        rounds: assignedRounds[0] || null,
        assigned_rounds: assignedRounds,
        tier: g.tier,
        is_guest: g.is_guest === true,
        selfie_url: g.selfie_url || ext.selfie_url || null,
        tenant_name: tenantNames.get(g.tenant_id) || null,
        app_permissions: callerAuth.tier === 'SUPER_ADMIN' ? hybrid.permissions : resolveAccess(callerAuth.tenant_features, hybrid.permissions).active_permissions,
        app_permissions_override: rawOverrides,
        is_custom_override: hybrid.is_custom_override,
        role_defaults: hybrid.role_defaults
      };
    }));

    return c.json({ success: true, guards: guardsWithRounds, tenants: callerAuth.tier === 'SUPER_ADMIN' ? (tenantRows || []) : [], licensed_permission_keys: ceiling, incident_form_fields_all: INCIDENT_FORM_FIELDS.map((f) => f.id) });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Failed to fetch guards') }, 500);
  }
});

// Mobile/Web: the caller's current, fully-resolved access (what the UI may render).
app.get('/api/v1/guards/my-permissions', async (c) => {
  const a = c.get('auth')
  return c.json({
    success: true,
    guard_id: a.guard_id,
    role: a.role,
    tier: a.tier,
    tenant_id: a.tenant_id,
    is_super_admin: a.tier !== 'USER',
    app_permissions: a.access.active_permissions,
    visible_modules: uiModules(a),
    incident_form_fields: a.access.incident_form_fields,
  })
})

// ==========================================
// ACCESS CONTROL ADMIN ENDPOINTS (SUPER ADMIN ONLY)
// ==========================================

// 1. Get All Role Default Templates
app.get('/api/v1/access-control/roles', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data, error } = await supabase.from('app_role_permissions').select('*');
    if (error) throw error;
    return c.json({ success: true, roles: data || [] });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// 2. Update a Role Baseline Template
app.put('/api/v1/access-control/roles/:role', async (c) => {
  try {
    const roleName = decodeURIComponent(c.req.param('role'));
    const body = await c.req.json();
    const permissions = body.permissions;

    if (!permissions || typeof permissions !== 'object') {
      return c.json({ success: false, message: 'Invalid permissions payload' }, 400);
    }

    const supabase = getSupabase(c.env);
    const { data, error } = await supabase
      .from('app_role_permissions')
      .upsert({
        role_name: roleName,
        permissions: permissions,
        updated_at: new Date().toISOString()
      }, { onConflict: 'role_name' })
      .select()
      .single();

    if (error) throw error;
    return c.json({ success: true, role: data });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// 3. Industry Admin allocates features to ONE user (clamped to what the tenant bought)
app.patch('/api/v1/access-control/guards/:id', async (c) => {
  try {
    const a = c.get('auth')
    const supabase = getSupabase(c.env)
    // RAKSHAK_DELEGATED_ACCESS_SAVE_V1
    const rawBody = await c.req.json().catch(() => ({}));
    const { data: target } = await supabase.from('guards').select('guard_id, full_name, role, tier, tenant_id').eq('guard_id', c.req.param('id')).maybeSingle()
    if (!target || (a.tier !== 'SUPER_ADMIN' && (target.tenant_id !== a.tenant_id || target.tier !== 'USER'))) {
      return c.json({ success: false, message: 'Not Found' }, 404)
    }
    const body = await c.req.json()
    const requested = body.overrides !== undefined ? body.overrides : body.app_permissions
    const overrides = requested ? clampToTenant(await rawTenantFeatures(supabase, target.tenant_id), requested) : null

    await saveGuardExtendedProfile(supabase, target.guard_id, { app_permissions: overrides })
    const { error } = await supabase.from('guards').update({ app_permissions: overrides }).eq('guard_id', target.guard_id)
    if (error) throw error

    const hybrid = await resolveEffectivePermissions(supabase, target.role || 'Guard', overrides)
    const final = resolveAccess(await rawTenantFeatures(supabase, target.tenant_id), hybrid.permissions)
    const extraGuardUpdates: Record<string, any> = {};
    if (rawBody && typeof rawBody.module_access === 'object' && rawBody.module_access !== null) {
      extraGuardUpdates.module_access = rawBody.module_access;
    }
    if (a.tier === 'SUPER_ADMIN' && Array.isArray(rawBody?.delegated_admin_modules)) {
      extraGuardUpdates.delegated_admin_modules = rawBody.delegated_admin_modules.map(String);
    }
    if (Object.keys(extraGuardUpdates).length > 0) {
      await supabase.from('guards').update(extraGuardUpdates).eq('guard_id', target.guard_id);
    }
    return c.json({
      success: true,
      guard_id: target.guard_id,
      full_name: target.full_name,
      role: target.role,
      app_permissions: final.active_permissions,
      is_custom_override: hybrid.is_custom_override,
    })
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500)
  }
})

// ==========================================
// PLATFORM SUPER ADMIN ONLY: tenants + what each industry bought
// (Industry admins get 404 on every /super-admin route; see gate block.)
// ==========================================
// =====================================================================
// FIELD APP (no password login): guests join an industry with a site code, name, phone and selfie.
// They receive a normal limited token (tier USER), so every existing licence/permission gate still applies.
// =====================================================================
function siteOffsetMinutes(env: Bindings): number {
  return env.SITE_TZ_OFFSET_MIN && Number.isFinite(Number(env.SITE_TZ_OFFSET_MIN)) ? Number(env.SITE_TZ_OFFSET_MIN) : 330;
}
function startOfSiteDayISO(env: Bindings): string {
  const offsetMin = siteOffsetMinutes(env);
  const local = new Date(Date.now() + offsetMin * 60000);
  local.setUTCHours(0, 0, 0, 0);
  return new Date(local.getTime() - offsetMin * 60000).toISOString();
}

app.get('/api/v1/guest/industries', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data } = await supabase.from('tenants').select('id, name, logo_url, address, features, status, guest_join_code');
    const list = (data || [])
      .filter((t: any) => (t.status || 'ACTIVE') === 'ACTIVE' && t.guest_join_code && normalizeTenantFeatures(t.features).module_patrol.allow_guest_enrollment)
      .map((t: any) => ({ id: t.id, name: t.name, logo_url: t.logo_url || null, address: t.address || null }));
    return c.json({ success: true, industries: list });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

app.post('/api/v1/guest/register', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const ip = c.req.header('CF-Connecting-IP') || 'unknown';

    // Throttle by IP (every attempt counts) so this open door cannot be hammered.
    const regKey = `reg:${ip}`;
    const lockedFor = await isLoginLocked(supabase, regKey);
    if (lockedFor > 0) {
      c.header('Retry-After', String(lockedFor));
      return c.json({ success: false, message: 'Too many attempts. Please try again later.' }, 429);
    }
    await recordLoginFailure(supabase, regKey, 30);

    const input = z.object({
      tenant_id: z.string().uuid(),
      join_code: z.string().min(4).max(32),
      full_name: z.string().trim().min(2).max(60),
      phone: z.string().trim().min(8).max(20),
      device_id: z.string().max(120).optional(),
      selfie: z.string().min(100),
    }).parse(await c.req.json());

    const phone = input.phone.replace(/[^\d+]/g, '').replace(/^\+/, '');
    if (!/^\d{8,15}$/.test(phone)) return c.json({ success: false, message: 'Enter a valid mobile number.' }, 400);

    const { data: tenant } = await supabase.from('tenants').select('id, name, logo_url, address, features, status, guest_join_code').eq('id', input.tenant_id).maybeSingle();
    const open = tenant && (tenant.status || 'ACTIVE') === 'ACTIVE' && tenant.guest_join_code && normalizeTenantFeatures(tenant.features).module_patrol.allow_guest_enrollment;
    if (!open) return c.json({ success: false, message: 'This industry is not accepting field guards.' }, 404);

    const codeKey = `code:${ip}:${tenant.id}`;
    if ((await isLoginLocked(supabase, codeKey)) > 0) return c.json({ success: false, message: 'Too many wrong codes. Try again later.' }, 429);
    if (!safeEqual(input.join_code.trim().toUpperCase(), String(tenant.guest_join_code).trim().toUpperCase())) {
      await recordLoginFailure(supabase, codeKey, 8);
      return c.json({ success: false, message: 'Unable to complete registration. Please contact your site administrator.' }, 403);
    }

    const origin = new URL(c.req.url).origin;
    const selfieUrl = await storeImage(c.env.R2_BUCKET, origin, 'guests', 'selfie', input.selfie);
    if (!selfieUrl) return c.json({ success: false, message: 'A clear selfie photo is required.' }, 400);

    const cols = 'guard_id, full_name, employee_code, role, tier, tenant_id, is_active, is_guest';
    const existing = await supabase.from('guards').select(cols).eq('tenant_id', tenant.id).eq('phone', phone).eq('is_guest', true).maybeSingle();
    let guard: any = existing.data;

    if (guard) {
      if (guard.is_active === false) return c.json({ success: false, message: 'Unable to complete registration. Please contact your site administrator.' }, 403);
      await supabase.from('guards').update({ full_name: input.full_name, selfie_url: selfieUrl, last_device_id: input.device_id || null }).eq('guard_id', guard.guard_id);
    } else {
      const base: Record<string, any> = {
        full_name: input.full_name,
        employee_code: `GST-${phone.slice(-10)}-${tenant.id.slice(0, 4)}`,
        password_hash: `!${crypto.randomUUID()}${crypto.randomUUID()}`, // unusable: guests can never password-login
        role: 'Guard',
        tier: 'USER',
        tenant_id: tenant.id,
        is_active: true,
        phone,
        is_guest: true,
        selfie_url: selfieUrl,
        last_device_id: input.device_id || null,
      };
      let ins: any = await supabase.from('guards')
        .insert([{ ...base, site_location: 'Main Plant & Gate 1', shift_timing: 'Morning (06:00 - 14:00)' }])
        .select(cols).single();
      if (ins.error) ins = await supabase.from('guards').insert([base]).select(cols).single();
      if (ins.error) throw ins.error;
      guard = ins.data;
      // Optional per-industry setting: a brand-new guard starts with freshly renewed routes.
      const joinCfg = await loadTenantConfig(supabase, tenant.id);
      if (joinCfg['RENEW_ON_NEW_GUARD'] === 'true') {
        await supabase.from('rounds').update({ renewed_at: new Date().toISOString() }).eq('tenant_id', tenant.id);
      }
    }

    const full = await supabase.from('guards').select('guard_id, employee_code, role, tier, is_active, tenant_id, app_permissions, is_guest').eq('guard_id', guard.guard_id).single();
    const ctx = await buildAuthContext(supabase, full.data, loadUserPerms);

    const token = await sign({
      sub: guard.guard_id,
      tier: 'USER',
      role: 'Guard',
      employee_code: guard.employee_code,
      tenant_id: tenant.id,
      guest: true,
      device_id: input.device_id || 'unknown',
      exp: Math.floor(Date.now() / 1000) + 30 * 24 * 60 * 60,
    }, c.env.JWT_SECRET, 'HS256');

    return c.json({
      success: true,
      access_token: token,
      guard: { guard_id: guard.guard_id, full_name: input.full_name, phone, tenant_id: tenant.id, tenant_name: tenant.name, tenant_logo_url: tenant.logo_url || null },
      app_permissions: ctx.access.active_permissions,
      incident_form_fields: ctx.access.incident_form_fields,
    }, 201);
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: 'Please fill name, mobile number, site code and selfie.' }, 400);
    return c.json({ success: false, message: errMsg(error, 'Could not join. Please try again.') }, 500);
  }
});

// =====================================================================
// ROUTE CYCLES, SHARED BOARD, PAUSE / END, RENEWAL
//
// A route is worked in "cycles". A cycle starts at the later of:
//   - the last automatic boundary (midnight, or every N minutes if the route repeats), and
//   - the moment an admin pressed "Renew now".
// Checkpoints scanned by ANY guard during the cycle count towards the route, so when a guard
// has to leave, the next guard simply continues the checkpoints that are still open.
// =====================================================================
const MIN_MS = 60000;

function cycleStartMs(env: Bindings, round: { renew_every_minutes?: number | null; renewed_at?: string | null }, nowMs = Date.now()): number {
  const dayStart = new Date(startOfSiteDayISO(env)).getTime();
  const every = Number(round.renew_every_minutes) > 0 ? Number(round.renew_every_minutes) : 0;
  let start = dayStart;
  if (every > 0) start = dayStart + Math.floor((nowMs - dayStart) / (every * MIN_MS)) * every * MIN_MS;
  const manual = round.renewed_at ? new Date(round.renewed_at).getTime() : 0;
  return Math.max(start, manual);
}

function nextRenewalMs(env: Bindings, round: { renew_every_minutes?: number | null }, nowMs = Date.now()): number {
  const dayStart = new Date(startOfSiteDayISO(env)).getTime();
  const every = Number(round.renew_every_minutes) > 0 ? Number(round.renew_every_minutes) : 24 * 60;
  return dayStart + (Math.floor((nowMs - dayStart) / (every * MIN_MS)) + 1) * every * MIN_MS;
}

// ---------- shifts (configured per industry on the web) ----------
interface ShiftDef { name: string; start: string; end: string }
interface ShiftWindow { name: string; startMs: number; endMs: number }

function parseShifts(raw?: string): ShiftDef[] {
  try {
    const v = JSON.parse(raw || '[]');
    if (!Array.isArray(v)) return [];
    return v
      .filter((s: any) => s && typeof s.name === 'string' && s.name.trim() && /^\d{2}:\d{2}$/.test(String(s.start)) && /^\d{2}:\d{2}$/.test(String(s.end)))
      .slice(0, 6)
      .map((s: any) => ({ name: String(s.name).trim().slice(0, 30), start: s.start, end: s.end }));
  } catch { return []; }
}

function shiftWindows(env: Bindings, shifts: ShiftDef[], _nowMs = Date.now()): ShiftWindow[] {
  const day0 = new Date(startOfSiteDayISO(env)).getTime();
  const out: ShiftWindow[] = [];
  for (const s of shifts) {
    const [sh, sm] = s.start.split(':').map(Number);
    const [eh, em] = s.end.split(':').map(Number);
    for (const d of [-1, 0, 1]) {
      const startMs = day0 + d * 86400000 + (sh * 60 + sm) * MIN_MS;
      let endMs = day0 + d * 86400000 + (eh * 60 + em) * MIN_MS;
      if (endMs <= startMs) endMs += 86400000; // night shift that crosses midnight
      out.push({ name: s.name, startMs, endMs });
    }
  }
  return out;
}

function currentShift(env: Bindings, shifts: ShiftDef[], nowMs = Date.now()): ShiftWindow | null {
  return shiftWindows(env, shifts).find((w) => w.startMs <= nowMs && nowMs < w.endMs) || null;
}

const SESSION_COLS = 'id, round_id, guard_id, status, completed_route, start_time, end_time, ended_reason, paused_at, pause_reason, last_ping_at';

// PHASE16_HANDOVER: who has done stops in this cycle (several guards can share one route)
function routeContributors(scanned: Map<string, { guard_id: string }>, nm: (id: string) => string): { name: string; stops: number }[] {
  const byGuard = new Map<string, number>();
  for (const v of scanned.values()) byGuard.set(v.guard_id, (byGuard.get(v.guard_id) || 0) + 1);
  return [...byGuard.entries()].sort((x, y) => y[1] - x[1]).map(([id, n]) => ({ name: nm(id), stops: n }));
}

// PHASE16_HANDOVER: another guard's open walk blocks the route only while it is alive. After TAKEOVER_IDLE_MS without a scan or ping,
// the next guard may start; the old walk is closed as "Handed over to <name>" (reason OTHER keeps the existing database values).
const TAKEOVER_IDLE_MS = 60 * 60000;
async function resolveRouteLockForStart(supabase: any, tenantId: string | null | undefined, roundId: string, newGuardId: string): Promise<{ blocked: boolean; message?: string }> {
  let q = supabase.from('patrol_sessions').select('id, guard_id, status, start_time, last_ping_at')
    .eq('round_id', roundId).in('status', ['ACTIVE', 'PAUSED']).or('completed_route.is.null,completed_route.eq.false').neq('guard_id', newGuardId);
  if (tenantId) q = q.eq('tenant_id', tenantId);
  const { data: others } = await q;
  if (!others || others.length === 0) return { blocked: false };

  const t = (v: any) => (v ? new Date(v).getTime() : 0);
  const nowMs = Date.now();
  const { data: cps } = await supabase.from('checkpoints').select('checkpoint_id').eq('round_id', roundId);
  const cpIds = (cps || []).map((x: any) => x.checkpoint_id).filter(Boolean);
  const lastScan = new Map<string, number>();
  if (cpIds.length > 0) {
    const since = new Date(Math.min(...others.map((o: any) => t(o.start_time)))).toISOString();
    const { data: sc } = await supabase.from('scans').select('guard_id, scan_time')
      .in('guard_id', [...new Set(others.map((o: any) => o.guard_id))]).in('checkpoint_id', cpIds).gte('scan_time', since);
    for (const s of sc || []) { const x = t(s.scan_time); if (x > (lastScan.get(s.guard_id) || 0)) lastScan.set(s.guard_id, x); }
  }
  const lastActivity = (o: any) => Math.max(t(o.last_ping_at), t(o.start_time), lastScan.get(o.guard_id) || 0);
  const busy = others.filter((o: any) => nowMs - lastActivity(o) < TAKEOVER_IDLE_MS);

  const names = new Map<string, string>();
  const ids = [...new Set([newGuardId, ...others.map((o: any) => o.guard_id)])];
  const { data: gs } = await supabase.from('guards').select('guard_id, full_name').in('guard_id', ids);
  for (const g of gs || []) names.set(g.guard_id, g.full_name);

  if (busy.length > 0) {
    const o = busy.sort((x: any, y: any) => lastActivity(y) - lastActivity(x))[0];
    const mins = Math.max(1, Math.round((nowMs - lastActivity(o)) / 60000));
    return { blocked: true, message: `${names.get(o.guard_id) || 'Another guard'} is on this route (last activity ${mins} min ago). You can take it over after 60 minutes without activity.` };
  }
  const iso = new Date(nowMs).toISOString();
  await supabase.from('patrol_sessions').update({
    status: 'ENDED_EARLY', end_time: iso, ended_reason: 'OTHER', ended_note: `Handed over to ${names.get(newGuardId) || 'next guard'}`, paused_at: null,
  }).in('id', others.map((o: any) => o.id));
  return { blocked: false };
}

async function computeRouteBoard(supabase: any, env: Bindings, tenant: string | null | undefined, viewerGuardId: string | null, onlyRoundId?: string) {
  const nowMs = Date.now();
  const dayStartIso = startOfSiteDayISO(env);

  let roundsQ: any = applyTenant(supabase.from('rounds').select('id, name, renew_every_minutes, renewed_at'), tenant).order('name');
  if (onlyRoundId) roundsQ = roundsQ.eq('id', onlyRoundId);
  const roundsRes = await roundsQ;
  if (roundsRes.error) throw roundsRes.error;
  const rounds: any[] = roundsRes.data || [];
  if (rounds.length === 0) return [];
  const roundIds = rounds.map((r) => r.id);

  const [cpsRes, todayRes, openRes] = await Promise.all([
    supabase.from('checkpoints').select('checkpoint_id, round_id, name, sequence_order').in('round_id', roundIds).order('sequence_order', { ascending: true }).order('name', { ascending: true }),
    supabase.from('patrol_sessions').select(SESSION_COLS).in('round_id', roundIds).gte('start_time', dayStartIso),
    // Runs that started before midnight (night shift) but are still open must stay on the board.
    supabase.from('patrol_sessions').select(SESSION_COLS).in('round_id', roundIds).in('status', ['ACTIVE', 'PAUSED']),
  ]);
  if (cpsRes.error) throw cpsRes.error;
  if (todayRes.error) throw todayRes.error;
  const cps: any[] = cpsRes.data || [];
  const sessionMap = new Map<string, any>();
  for (const s of [...(todayRes.data || []), ...(openRes.data || [])]) sessionMap.set(s.id, s);
  const sessions = [...sessionMap.values()];

  const cycleStarts = new Map<string, number>(rounds.map((r) => [r.id, cycleStartMs(env, r, nowMs)] as [string, number]));
  const minCycle = Math.min(...cycleStarts.values());
  // PHASE14_RUN_PINS_CYCLE: a walk that began before the current cycle keeps its own scans, so look back to where open runs began
  const openStarts = (openRes.data || []).map((x: any) => new Date(x.start_time).getTime()).filter((n: number) => Number.isFinite(n));
  const scanFrom = Math.min(minCycle, ...openStarts);
  let scans: any[] = [];
  if (cps.length > 0) {
    const { data } = await supabase.from('scans').select('checkpoint_id, guard_id, scan_time')
      .in('checkpoint_id', cps.map((x) => x.checkpoint_id)).gte('scan_time', new Date(scanFrom).toISOString()).limit(5000);
    scans = data || [];
  }

  const guardIds = [...new Set([...sessions.map((s) => s.guard_id), ...scans.map((s) => s.guard_id)].filter(Boolean))];
  const nameOf = new Map<string, string>();
  if (guardIds.length > 0) {
    const { data: gs } = await supabase.from('guards').select('guard_id, full_name').in('guard_id', guardIds);
    for (const g of gs || []) nameOf.set(g.guard_id, g.full_name);
  }
  const nm = (id: string) => nameOf.get(id) || 'A guard';
  const ms = (iso: any) => (iso ? new Date(iso).getTime() : 0);

  return rounds.map((r) => {
    const cStart = cycleStarts.get(r.id) as number;
    const rCps = cps.filter((x) => x.round_id === r.id);
    const cpIds = new Set(rCps.map((x) => x.checkpoint_id));

    const rSess = sessions.filter((s) => s.round_id === r.id);

    // PHASE14_RUN_PINS_CYCLE: where does "this cycle's" counting start?
    //  1) a walk that began in an earlier cycle and ended inside this one used up the scans up to its end -> start after it
    //  2) a walk that began in an earlier cycle and is STILL going keeps its own scans -> start where it began
    let effStart = cStart;
    for (const s of rSess) {
      if ((s.completed_route || s.status === 'ENDED_EARLY') && ms(s.start_time) < cStart && ms(s.end_time) >= cStart) effStart = Math.max(effStart, ms(s.end_time));
    }
    const RUN_ALIVE_MS = 90 * MIN_MS;
    for (const s of rSess) {
      if (s.completed_route || ms(s.start_time) >= effStart) continue;
      let alive = s.status === 'PAUSED';
      if (!alive && s.status === 'ACTIVE') {
        let last = Math.max(ms(s.last_ping_at), ms(s.start_time));
        for (const x of scans) if (x.guard_id === s.guard_id && cpIds.has(x.checkpoint_id)) { const t = ms(x.scan_time); if (t >= ms(s.start_time) && t > last) last = t; }
        alive = last >= nowMs - RUN_ALIVE_MS;
      }
      if (alive) effStart = Math.min(effStart, ms(s.start_time));
    }

    // Latest scan of each checkpoint inside THIS cycle, by anyone.
    const scanned = new Map<string, { guard_id: string; at: string }>();
    for (const s of scans) {
      if (!cpIds.has(s.checkpoint_id) || ms(s.scan_time) < effStart) continue;
      const prev = scanned.get(s.checkpoint_id);
      if (!prev || s.scan_time > prev.at) scanned.set(s.checkpoint_id, { guard_id: s.guard_id, at: s.scan_time });
    }
    const total = rCps.length;
    const progress = scanned.size;
    const contributors = routeContributors(scanned, nm);

    const doneSession = rSess.filter((s) => s.completed_route && ms(s.end_time) >= cStart && ms(s.start_time) >= cStart).sort((x, y) => String(y.end_time).localeCompare(String(x.end_time)))[0];
    const active = rSess.filter((s) => s.status === 'ACTIVE' && !s.completed_route);
    const paused = rSess.filter((s) => s.status === 'PAUSED');
    const ended = rSess.filter((s) => s.status === 'ENDED_EARLY' && ms(s.end_time) >= cStart).sort((x, y) => String(y.end_time).localeCompare(String(x.end_time)))[0];

    // Every checkpoint scanned in the cycle means the route is done, even if nobody pressed "Finish".
    const allScanned = total > 0 && progress >= total;
    const lastScan = [...scanned.values()].sort((x, y) => String(y.at).localeCompare(String(x.at)))[0];

    const status: 'DONE' | 'IN_PROGRESS' | 'PAUSED' | 'PARTIAL' | 'PENDING' =
      doneSession || allScanned ? 'DONE' : active.length > 0 ? 'IN_PROGRESS' : paused.length > 0 ? 'PAUSED' : progress > 0 ? 'PARTIAL' : 'PENDING';

    const mine = viewerGuardId ? rSess.find((s) => s.guard_id === viewerGuardId && (s.status === 'ACTIVE' || s.status === 'PAUSED') && !s.completed_route) : undefined;

    return {
      id: r.id,
      name: r.name,
      status,
      checkpoints: rCps.map((x, idx) => {
        const sc = scanned.get(x.checkpoint_id);
        return { id: x.checkpoint_id, name: x.name, sequence_order: x.sequence_order || idx + 1, scanned: !!sc, scanned_by: sc ? nm(sc.guard_id) : null, scanned_at: sc ? sc.at : null };
      }),
      progress: { scanned: progress, total },
      done_by: status === 'DONE' ? (contributors.length > 1 ? contributors.map((x) => x.name).join(' + ') : doneSession ? nm(doneSession.guard_id) : lastScan ? nm(lastScan.guard_id) : null) : null,
      contributors,
      done_at: status === 'DONE' ? (doneSession ? doneSession.end_time : lastScan ? lastScan.at : null) : null,
      on_it: [...new Set(active.map((s) => nm(s.guard_id)))],
      paused_by: [...new Set(paused.map((s) => nm(s.guard_id)))],
      last_ended: ended ? { by: nm(ended.guard_id), reason: ended.ended_reason, at: ended.end_time } : null,
      my_run: mine ? { session_id: mine.id, status: mine.status, paused_at: mine.paused_at } : null,
      renew: {
        every_minutes: r.renew_every_minutes ?? null,
        renewed_at: r.renewed_at ?? null,
        cycle_started_at: new Date(cStart).toISOString(),
        next_renewal_at: new Date(nextRenewalMs(env, r, nowMs)).toISOString(),
      },
    };
  });
}

// All routes of the caller's industry, with the shared status of the current cycle.
app.get('/api/v1/field/routes', async (c) => {
  try {
    const a = c.get('auth');
    if (!a.tenant_id) return c.json({ success: false, message: 'Not Found' }, 404);
    const supabase = getSupabase(c.env);
    const [board, cfg] = await Promise.all([
      computeRouteBoard(supabase, c.env, a.tenant_id, a.guard_id),
      loadTenantConfig(supabase, a.tenant_id),
    ]);
    const shift = currentShift(c.env, parseShifts(cfg['DAILY_REPORT_SHIFTS']));
    // PHASE12_INCIDENT_APPS: only this industry's real plants, and none at all when plant routing is switched off
    let plants: string[] = [];
    if (incidentRouting(a).plants) {
      try {
        const plantRows = await ensureTenantPlants(supabase, a.tenant_id);
        plants = plantRows.filter((p: any) => p.is_active !== false).map((p: any) => p.name);
      } catch {}
    }
    return c.json({
      success: true,
      routes: board,
      plants,
      shift: shift ? { name: shift.name, start_at: new Date(shift.startMs).toISOString(), end_at: new Date(shift.endMs).toISOString() } : null,
      app_permissions: a.access.active_permissions,
      incident_form_fields: a.access.incident_form_fields,
    });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Could not load routes') }, 500);
  }
});

app.post('/api/v1/field/runs/start', async (c) => {
  try {
    const a = c.get('auth');
    const { round_id, lat, lng } = z.object({ round_id: z.string().uuid(), lat: z.number().optional(), lng: z.number().optional() }).parse(await c.req.json());
    const supabase = getSupabase(c.env);

    const board = await computeRouteBoard(supabase, c.env, a.tenant_id, a.guard_id, round_id);
    const route = board[0];
    if (!route) return c.json({ success: false, message: 'Not Found' }, 404);
    if (route.status === 'DONE') {
      return c.json({ success: false, message: 'This route is already completed for the current round. An admin can renew it.' }, 409);
    }
    if (route.my_run) {
      return c.json({ success: true, session_id: route.my_run.session_id, status: route.my_run.status, resumed: true });
    }

    // PHASE16_HANDOVER: blocked only while the other guard is active; after 60 idle minutes the route is handed over
    const lock = await resolveRouteLockForStart(supabase, a.tenant_id, round_id, a.guard_id);
    if (lock.blocked) return c.json({ success: false, message: lock.message }, 409);

    const { data: existingSessions } = await supabase
      .from('patrol_sessions')
      .select('id, status')
      .eq('tenant_id', a.tenant_id)
      .eq('round_id', round_id)
      .eq('guard_id', a.guard_id)
      .in('status', ['ACTIVE', 'PAUSED'])
      .or('completed_route.is.null,completed_route.eq.false')
      .order('start_time', { ascending: false });

    const existingSession = existingSessions?.[0] || null;
    if (existingSession?.id) {
      if ((existingSessions?.length || 0) > 1) {
        const extraIds = (existingSessions || []).slice(1).map((s: any) => s.id);
        await supabase
          .from('patrol_sessions')
          .update({ status: 'ENDED_EARLY', end_time: new Date().toISOString(), ended_reason: 'OTHER', ended_note: 'Consolidated duplicate open session' })
          .in('id', extraIds);
      }
      return c.json({ success: true, session_id: existingSession.id, status: existingSession.status, resumed: true });
    }

    const { data: session, error } = await supabase.from('patrol_sessions').insert([{
      round_id, guard_id: a.guard_id, tenant_id: a.tenant_id, status: 'ACTIVE', completed_route: false,
      start_time: new Date().toISOString(), last_lat: lat ?? null, last_lng: lng ?? null, last_ping_at: new Date().toISOString(),
    }]).select('id').single();
    if (error) throw error;
    return c.json({ success: true, session_id: session.id, status: 'ACTIVE', resumed: false }, 201);
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: 'Invalid request' }, 400);
    return c.json({ success: false, message: errMsg(error, 'Could not start route') }, 500);
  }
});

async function loadMySession(supabase: any, a: AuthContext, id: string) {
  const { data } = await supabase.from('patrol_sessions')
    .select('id, round_id, guard_id, tenant_id, status, start_time, end_time, paused_at, paused_seconds, completed_route').eq('id', id).maybeSingle();
  if (!data || data.guard_id !== a.guard_id || data.tenant_id !== a.tenant_id) return null;
  return data;
}

const pausedExtraSeconds = (s: any) => (s.paused_at ? Math.max(0, Math.round((Date.now() - new Date(s.paused_at).getTime()) / 1000)) : 0);

app.post('/api/v1/field/runs/:id/pause', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const body = await c.req.json().catch(() => ({}));
    const session = await loadMySession(supabase, a, c.req.param('id'));
    if (!session) return c.json({ success: false, message: 'Not Found' }, 404);
    if (session.status === 'PAUSED') return c.json({ success: true, status: 'PAUSED' });
    if (session.status !== 'ACTIVE') return c.json({ success: false, message: 'This run is not active.' }, 409);
    const { error } = await supabase.from('patrol_sessions').update({
      status: 'PAUSED', paused_at: new Date().toISOString(), pause_reason: body?.reason ? String(body.reason).slice(0, 200) : null,
    }).eq('id', session.id);
    if (error) throw error;
    return c.json({ success: true, status: 'PAUSED' });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Could not pause') }, 500);
  }
});

app.post('/api/v1/field/runs/:id/resume', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const session = await loadMySession(supabase, a, c.req.param('id'));
    if (!session) return c.json({ success: false, message: 'Not Found' }, 404);
    if (session.status === 'ACTIVE') return c.json({ success: true, status: 'ACTIVE' });
    if (session.status !== 'PAUSED') return c.json({ success: false, message: 'This run has already ended.' }, 409);
    const { error } = await supabase.from('patrol_sessions').update({
      status: 'ACTIVE', paused_at: null, paused_seconds: (session.paused_seconds || 0) + pausedExtraSeconds(session),
    }).eq('id', session.id);
    if (error) throw error;
    return c.json({ success: true, status: 'ACTIVE' });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Could not resume') }, 500);
  }
});

const END_REASONS = ['SHIFT_ENDING', 'OTHER_WORK', 'EMERGENCY', 'ROUTE_BLOCKED', 'OTHER'] as const;

// The guard stops before finishing. Progress is kept, so the next guard continues what is left.
app.post('/api/v1/field/runs/:id/end', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const { reason, note } = z.object({ reason: z.enum(END_REASONS), note: z.string().max(300).optional() }).parse(await c.req.json());
    const session = await loadMySession(supabase, a, c.req.param('id'));
    if (!session) return c.json({ success: false, message: 'Not Found' }, 404);
    if (session.status !== 'ACTIVE' && session.status !== 'PAUSED') return c.json({ success: true, completed: !!session.completed_route });

    const board = await computeRouteBoard(supabase, c.env, a.tenant_id, a.guard_id, session.round_id);
    const route = board[0];
    const endedAt = new Date().toISOString();
    const pausedSeconds = (session.paused_seconds || 0) + pausedExtraSeconds(session);

    // Everything was already scanned: this is a normal completion, not an early end.
    if (route && route.progress.total > 0 && route.progress.scanned >= route.progress.total) {
      await supabase.from('patrol_sessions').update({ status: 'COMPLETED', completed_route: true, end_time: endedAt, paused_at: null, paused_seconds: pausedSeconds }).eq('id', session.id);
      return c.json({ success: true, completed: true, done_at: endedAt });
    }

    const { error } = await supabase.from('patrol_sessions').update({
      status: 'ENDED_EARLY', end_time: endedAt, ended_reason: reason, ended_note: note || null, paused_at: null, paused_seconds: pausedSeconds,
    }).eq('id', session.id);
    if (error) throw error;
    return c.json({ success: true, completed: false, scanned: route?.progress.scanned ?? 0, total: route?.progress.total ?? 0 });
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: 'Choose a reason.' }, 400);
    return c.json({ success: false, message: errMsg(error, 'Could not end the route') }, 500);
  }
});

// The server decides whether the route is complete: every checkpoint must be scanned in the current cycle.

async function dispatchRouteCompletionReport(
  env: Bindings,
  tenantId: string,
  guardId: string,
  session: any,
  doneAt: string,
  previewOnly = false, // PHASE17_RC_PREVIEW: true = build the report and return it, send nothing, skip the send checks
  tries = 1 // PHASE33_MAPS: which try this is (the 2-minute timer tries again)
): Promise<any> {
  try {
    const supabase = getSupabase(env);
    const { data: tenant } = await supabase.from('tenants').select('id, name, features, status').eq('id', tenantId).maybeSingle();
    if (!tenant || (!previewOnly && (tenant.status || 'ACTIVE') !== 'ACTIVE')) return;
    const f = normalizeTenantFeatures(tenant.features);
    if (!previewOnly && (!f.module_patrol.allow_daily_reports || !f.module_integrations.channels.gmail_oauth)) return;

    const cfg = await loadTenantConfig(supabase, tenantId);
    if (!previewOnly && cfg['DAILY_REPORT_ENABLED'] === 'false') return;

    const [guardRes, roundRes, cpsRes] = await Promise.all([
      supabase.from('guards').select('*').eq('guard_id', guardId).maybeSingle(),
      supabase.from('rounds').select('id, name').eq('id', session.round_id).maybeSingle(),
      supabase.from('checkpoints').select('checkpoint_id, round_id, name, lat, lng').eq('round_id', session.round_id),
    ]);

    const guard = guardRes.data;
    if (!guard) return;

    // PHASE19_HANDOVER_REPORT: follow "Handed over to <name>" backwards, so the report covers everyone who worked on this route run
    const chainSessions: any[] = [session];
    const chainGuardRows = new Map<string, any>([[String(guardId), guard]]);
    {
      let cur: any = session;
      let curName = String(guard.full_name || '');
      for (let hop = 0; hop < 5 && curName; hop++) {
        const curStartMs = Date.parse(cur.start_time);
        const { data: prevs } = await supabase.from('patrol_sessions')
          .select('id, guard_id, round_id, start_time, end_time, status, ended_reason, ended_note, completed_route')
          .eq('tenant_id', tenantId).eq('round_id', session.round_id)
          .eq('ended_note', `Handed over to ${curName}`)
          .gte('end_time', new Date(curStartMs - 8 * 3600000).toISOString())
          .lte('end_time', new Date(curStartMs + 120000).toISOString())
          .order('end_time', { ascending: false }).limit(1);
        const prev: any = prevs && prevs[0];
        if (!prev || chainSessions.some((x: any) => String(x.id) === String(prev.id))) break;
        const { data: pg } = await supabase.from('guards').select('*').eq('guard_id', prev.guard_id).maybeSingle();
        chainSessions.unshift(prev);
        chainGuardRows.set(String(prev.guard_id), pg || { guard_id: prev.guard_id, full_name: 'Guard' });
        cur = prev;
        curName = String(pg?.full_name || '');
      }
    }
    const chainMode = chainSessions.length > 1;
    const chainGuardIds = [...new Set(chainSessions.map((x: any) => String(x.guard_id)))];
    const chainIds = new Set(chainSessions.map((x: any) => String(x.id)));
    const gnameOf = (id: any) => String(chainGuardRows.get(String(id))?.full_name || 'Guard');
    const guardNames = [...new Set(chainSessions.map((x: any) => gnameOf(x.guard_id)))].join(' + ');
    const roundName = roundRes.data?.name || 'Patrol Route';
    const checkpoints: any[] = cpsRes.data || [];
    const cpIds = checkpoints.map((c) => c.checkpoint_id).filter(Boolean);
    const cpById = new Map<string, any>(checkpoints.map((c) => [String(c.checkpoint_id), c]));

    // Allow a 2-minute buffer before session.start_time so the first scan that initiated the run is never missed
    const windowStartISO = new Date(new Date(chainSessions[0].start_time).getTime() - 2 * 60000).toISOString();

    const [scansRes, incRes, trailRes] = await Promise.all([
      cpIds.length > 0
        ? supabase.from('scans').select('*')
            .in('guard_id', chainGuardIds)
            .in('checkpoint_id', cpIds)
            .gte('scan_time', windowStartISO)
            .lte('scan_time', doneAt)
            .order('scan_time', { ascending: true })
        : Promise.resolve({ data: [] }),
      // STRICT ISOLATION: only incidents logged by THIS guard during THIS route window
      supabase.from('incidents').select('*')
        .eq('tenant_id', tenantId)
        .in('guard_id', chainGuardIds)
        .gte('reported_at', windowStartISO)
        .lte('reported_at', doneAt)
        .order('reported_at', { ascending: true }),
      // PHASE24_TRAIL: the guard's walked path for this route run
      loadRunCrumbs(supabase, chainSessions.map((x: any) => String(x.id)), 3).then((data) => ({ data }), () => ({ data: [] as any[] })),
    ]);

    const scans: any[] = scansRes.data || [];
    const incidents: any[] = incRes.data || [];
    const crumbs: any[] = (trailRes && (trailRes as any).data) || [];
    const trailOrder = reportGuardOrder(chainSessions, scans);
    const perSessionCap = Math.max(40, Math.floor(150 / chainSessions.length));
    const trails: { color: string; pts: { lat: number; lng: number }[] }[] = [];
    for (const cs of chainSessions) {
      const rows = crumbs.filter((b: any) => String(b.session_id) === String(cs.id) && Number.isFinite(Number(b.lat)) && Number.isFinite(Number(b.lng)) && Number(b.lat) !== 0 && Number(b.lng) !== 0);
      const gcol = reportGuardColor(trailOrder, cs.guard_id);
      const split = splitTrailRows(rows, perSessionCap); // PHASE28_GAPS
      for (const sg of split.segs) if (sg.length > 1) trails.push({ color: gcol, pts: sg });
      for (const g of split.gaps.slice(0, 10)) trails.push({ color: 'gap', pts: [g.a, g.b] });
    }

    // Collect recipients exclusively from dedicated 'route_completion' card + optional per-route override + supervisor
    let schedules: Record<string, { enabled: boolean; emails: string }> = {};
    let routeEmailsMap: Record<string, string> = {};
    try { schedules = JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}'); } catch {}
    try { routeEmailsMap = JSON.parse(cfg['ROUTE_COMPLETION_EMAILS_JSON'] || '{}'); } catch {}

    if (!previewOnly && schedules.route_completion && schedules.route_completion.enabled === false) return;

    const recipSet = new Set<string>(await reportRecipients(supabase, cfg, guard));
    const dedicatedEmails = schedules.route_completion?.emails || '';
    const perRouteEmails = routeEmailsMap[String(session.round_id)] || '';
    const fallbackChain = dedicatedEmails || perRouteEmails ? [dedicatedEmails, perRouteEmails] : [schedules.shift?.emails, schedules.daily?.emails];
    for (const raw of fallbackChain) {
      for (const e of String(raw || '').split(/[,;\s]+/)) {
        const ok = safeEmail(e);
        if (ok) recipSet.add(ok);
      }
    }
    const mail = await resolveMailGroups(supabase, tenantId, schedules.route_completion as MailRule, [...recipSet]);
    const recipients = mail.to;
    if (!previewOnly && recipients.length === 0) return;
    if (!previewOnly) await putPending(env, tenantId, String(session.id), tries); // on the waiting list first, so a stopped worker never loses it

    // Reverse-geocode the route center coordinate via OpenStreetMap Nominatim so the report displays the real street/area name
    let areaAddress = '';
    const firstCoordCp = checkpoints.find((c) => Number(c.lat) && Number(c.lng));
    if (firstCoordCp) {
      try {
        const geoRes = await fetch(
          `https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=${Number(firstCoordCp.lat)}&lon=${Number(firstCoordCp.lng)}`,
          { headers: { 'User-Agent': 'RakshakPatrolReport/1.0 (spandanit.com)' } }
        );
        if (geoRes.ok) {
          const geoJson: any = await geoRes.json();
          areaAddress = String(geoJson?.display_name || '');
        }
      } catch {}
    }

    const validDrifts = scans.map((s) => Number(s.distance_meters)).filter((d) => !Number.isNaN(d));
    const avgDriftStr = validDrifts.length > 0
      ? (validDrifts.reduce((a, c) => a + c, 0) / validDrifts.length).toFixed(1) + ' m'
      : '—';

    const mapHtml = buildStaticRouteMapSvg(checkpoints, scans, [{ id: session.round_id, name: roundName }], chainSessions, cpById, chainGuardRows, undefined, trails); // PHASE24_TRAIL: also fixes the map that was not drawn
    const startMs = new Date(chainSessions[0].start_time).getTime();
    const endMs = new Date(doneAt).getTime();
    const startHM = localHM(env, startMs);
    const endHM = localHM(env, endMs);
    const durationMin = Math.max(1, Math.round((endMs - startMs) / 60000));
    const dateStr = localDate(env, endMs);
    const plantName = tenant.name || 'Enterprise Security Site';
    const guardDisplayOne = `${guard.full_name || 'Security Officer'}${guard.employee_code ? ` (${guard.employee_code})` : ''}`;
    const guardDisplay = chainMode ? guardNames : guardDisplayOne;

    const cellHead = 'padding:8px 10px;background:#f8fafc;font-size:11px;font-weight:700;color:#475569;text-transform:uppercase;border-bottom:1px solid #e2e8f0;text-align:left;';
    const cellRow = 'padding:8px 10px;font-size:12px;color:#1e293b;border-bottom:1px solid #f1f5f9;vertical-align:middle;';

    // PHASE17_REPORTS: Route Completed report
    const rcRows = checkpoints.map((cp: any) => {
      const matches = scans.filter((sc: any) => String(sc.checkpoint_id) === String(cp.checkpoint_id) && (!sc.session_id || chainIds.has(String(sc.session_id))));
      const classed = matches.map((sc: any) => ({ sc, cls: classifyReportScan(sc, cp) }));
      const pick = classed.find((x: any) => x.cls.verified) || classed[0] || null;
      return { cp, sc: pick ? pick.sc : null, cls: pick ? pick.cls : classifyReportScan(null, cp) };
    });
    const rcScanned = rcRows.filter((x: any) => x.sc).sort((a: any, b: any) => Date.parse(a.sc.scan_time) - Date.parse(b.sc.scan_time));
    const rcMissed = rcRows.filter((x: any) => !x.sc);
    const verifiedCheckpointCount = rcRows.filter((x: any) => x.cls.verified).length;
    const farCount = rcRows.filter((x: any) => x.cls.verified && x.cls.far).length;
    const rcStatus = reportStatusInfo('COMPLETED', checkpoints.length, verifiedCheckpointCount, farCount);
    const rcPct = checkpoints.length ? `${(100 * verifiedCheckpointCount / checkpoints.length).toFixed(1)}%` : 'N/A';
    const rcStartCp = rcScanned[0]?.cp, rcEndCp = rcScanned[rcScanned.length - 1]?.cp;
    const rcLoc = (cp: any) => cp ? `${cp.name || ''}${cp.lat ? ` (${Number(cp.lat).toFixed(5)}, ${Number(cp.lng).toFixed(5)})` : ''}` : '—';
    const rcTd = (t: any, extra = '', attrs = '') => `<td ${attrs} style="${cellRow}${extra}">${esc(t)}</td>`;
    const rcTh = (t: string) => `<th style="${cellHead}">${esc(t)}</th>`;
    const rcMark = (m: 'ok' | 'warn' | 'no', bg?: string) => `<td data-mark="${m}"${bg ? ` data-bg="${bg}"` : ''} style="${cellRow}${bg ? 'background:' + bg + ';' : ''}font-weight:700;">${reportMarkText(m)}</td>`;
    const rcDetailHtml = `<table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:16px;"><thead><tr>${['Guard name', 'Patrol route', 'Patrol start – end', 'Start location', 'End location', 'Expected CP', 'Verified CP', 'Comp. %'].map(rcTh).join('')}</tr></thead><tbody><tr>${rcTd(guardDisplay)}${rcTd(roundName)}${rcTd(`${startHM} – ${endHM}`)}${rcTd(rcLoc(rcStartCp))}${rcTd(rcLoc(rcEndCp))}${rcTd(checkpoints.length)}${rcTd(verifiedCheckpointCount)}${rcTd(rcPct)}</tr></tbody></table>`;
    const rcLogRow = (x: any) => {
      const { cp, sc, cls } = x;
      const m: 'ok' | 'warn' | 'no' = !sc || !cls.verified ? 'no' : cls.far ? 'warn' : 'ok';
      const bg = !sc ? '#fee2e2' : m === 'warn' ? '#fef9c3' : m === 'no' ? '#fee2e2' : undefined;
      const qrLink = cp.lat ? `https://www.google.com/maps?q=${cp.lat},${cp.lng}` : '#';
      const capLink = cls.gLat != null ? `https://www.google.com/maps?q=${cls.gLat},${cls.gLng}` : qrLink;
      const geo = !sc ? 'Missed: no scan' : cls.drift == null ? 'No GPS data' : cls.far ? `⚠ OVER ${REPORT_GEOFENCE_M} m` : `ON-SITE (${REPORT_GEOFENCE_M} m or less)`;
      return `<tr${bg ? ` data-bg="${bg}"` : ''}>
        <td style="${cellRow}font-size:11px;">${sc?.scan_time ? esc(localHM(env, new Date(sc.scan_time).getTime())) : '—'}</td>
        <td style="${cellRow}font-weight:700;">${esc((cp.name || cp.checkpoint_id) + reportManualTag(sc))}</td>
        ${rcMark(m, bg)}
        ${chainMode ? `<td${sc ? ` data-dot="${reportGuardColor(rcOrder, sc.guard_id)}"` : ''} style="${cellRow}font-size:11px;">${esc(sc ? gnameOf(sc.guard_id) : '—')}</td>` : ''}
        <td style="${cellRow}font-family:monospace;font-size:11px;">${cp.lat ? `<a href="${qrLink}" target="_blank" style="color:#059669;text-decoration:none;">${Number(cp.lat).toFixed(5)}, ${Number(cp.lng).toFixed(5)} ↗</a>` : '—'}</td>
        <td style="${cellRow}font-family:monospace;font-size:11px;">${cls.gLat != null ? `<a href="${capLink}" target="_blank" style="color:#2563eb;text-decoration:none;">${Number(cls.gLat).toFixed(5)}, ${Number(cls.gLng).toFixed(5)} ↗</a>` : '—'}</td>
        <td style="${cellRow}font-weight:700;">${cls.drift != null ? cls.drift.toFixed(1) + ' m' : '—'}</td>
        <td style="${cellRow}font-weight:700;color:${!sc ? '#991b1b' : cls.far ? '#92400e' : '#166534'};">${esc(geo)}</td>
      </tr>`;
    };
    const rcLogHtml = `<h3 style="margin:0 0 8px;font-size:14px;color:#0f172a;">Checkpoint GPS Verification &amp; Geofence Log</h3>
          <table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:16px;">
            <thead><tr>${['Time', 'Checkpoint', 'Verified', ...(chainMode ? ['Scanned by'] : []), 'Expected QR GPS', 'Guard capture GPS', 'Drift', 'Geofence'].map(rcTh).join('')}</tr></thead>
            <tbody>${[...rcScanned, ...rcMissed].map(rcLogRow).join('')}</tbody>
          </table>
          <p style="font-size:11px;color:#475569;margin:0 0 14px;">Verified = valid QR scan with the guard's GPS captured. Stops scanned more than ${REPORT_GEOFENCE_M} m from the QR point stay verified but are highlighted yellow. Stops with no scan are highlighted red.</p>`;
    // PHASE19_HANDOVER_REPORT: who did how much (only when the route was handed over)
    const rcOrder = reportGuardOrder(chainSessions, scans);
    const rcWorkRows = chainMode
      ? reportWorkRows(chainSessions.map((x: any, k: number) => (k === chainSessions.length - 1 ? { ...x, end_time: x.end_time || doneAt, status: 'COMPLETED', completed_route: true } : x)), scans, cpById, checkpoints.length, gnameOf, Date.now(), (ms: number) => localHM(env, ms))
      : [];
    const rcWorkHtml = chainMode
      ? `<h3 style="margin:0 0 8px;font-size:14px;color:#0f172a;">Work by Guard (route handed over)</h3>${reportWorkTableHtml(rcWorkRows, checkpoints.length, rcOrder, cellHead, cellRow)}`
      : '';
    const subject = `[${plantName}] Route Completed: ${roundName} · ${guardDisplay} · ${dateStr}`;
    const html = `
      <div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Arial,sans-serif;max-width:760px;margin:0 auto;padding:20px;background:#f1f5f9;color:#0f172a;">
        <div style="background:#0f172a;color:#ffffff;padding:20px 24px;border-radius:12px 12px 0 0;">
          <div style="font-size:11px;font-weight:700;color:#38bdf8;text-transform:uppercase;letter-spacing:1px;">Spandan IT Professionals · Instant Patrol Completion Alert</div>
          <h2 style="margin:6px 0 0;font-size:20px;font-weight:800;">Route Completed: ${esc(roundName)}</h2>
          <p style="margin:6px 0 0;font-size:12px;color:#cbd5e1;">
            Guard: <strong>${esc(guardDisplay)}</strong> ${guard.phone ? `· Tel: <strong>${esc(guard.phone)}</strong>` : ''}
          </p>
          <p style="margin:3px 0 0;font-size:12px;color:#94a3b8;">
            Patrol Window: <strong>${esc(startHM)} – ${esc(endHM)}</strong> (${durationMin} min) | Date: <strong>${esc(dateStr)}</strong>
          </p>
          ${areaAddress ? `<p style="margin:6px 0 0;font-size:11px;color:#38bdf8;">📍 Site Location: ${esc(areaAddress)}</p>` : ''}
        </div>
        <div style="background:#ffffff;padding:22px 24px;border:1px solid #e2e8f0;border-top:none;border-radius:0 0 12px 12px;">
          <table style="width:100%;border-collapse:collapse;margin-bottom:18px;">
            <tr>
              <td data-bg="${rcStatus.bg}" data-fg="${rcStatus.fg}" style="padding:12px;background:${rcStatus.bg};border:1px solid #e2e8f0;text-align:center;width:25%;">
                <div style="font-size:10px;color:${rcStatus.fg};font-weight:700;text-transform:uppercase;">Route Status</div>
                <div style="font-size:16px;font-weight:800;color:${rcStatus.fg};margin-top:2px;">${esc(rcStatus.label)}</div>
              </td>
              <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
                <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Checkpoints</div>
                <div style="font-size:16px;font-weight:800;color:#2563eb;margin-top:2px;">${verifiedCheckpointCount} / ${checkpoints.length}</div>
              </td>
              <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
                <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Avg GPS Drift</div>
                <div style="font-size:16px;font-weight:800;color:#0f172a;margin-top:2px;">${esc(avgDriftStr)}</div>
              </td>
              <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
                <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Incidents by Guard</div>
                <div style="font-size:16px;font-weight:800;color:${incidents.length > 0 ? '#dc2626' : '#16a34a'};margin-top:2px;">${incidents.length}</div>
              </td>
            </tr>
          </table>

          ${rcDetailHtml}
          ${rcWorkHtml}
          ${rcLogHtml}
          ${mapHtml}

          <h3 style="margin:18px 0 8px;font-size:14px;color:#0f172a;">Incidents Reported During This Route (${esc(guardNames)})</h3>
          ${incidents.length === 0 ? `
            <div style="padding:12px 14px;background:#f0fdf4;border:1px solid #bbf7d0;border-radius:8px;font-size:12px;color:#166534;font-weight:600;">
              ✔ No incidents reported by ${esc(guardNames)} during this route.
            </div>
          ` : `
            <table style="width:100%;border-collapse:collapse;border:1px solid #fed7aa;">
              <thead><tr style="background:#fff7ed;">
                <th style="${cellHead}color:#9a3412;">Case #</th>
                <th style="${cellHead}color:#9a3412;">Time</th>
                <th style="${cellHead}color:#9a3412;">Priority</th>
                <th style="${cellHead}color:#9a3412;">Title &amp; Details</th>
                <th style="${cellHead}color:#9a3412;">Status</th>
              </tr></thead>
              <tbody>
                ${incidents.map((i) => `<tr>
                  <td style="${cellRow}font-family:monospace;font-weight:700;color:#c2410c;">${i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—'}</td>
                  <td style="${cellRow}font-size:11px;">${i.reported_at ? esc(localHM(env, new Date(i.reported_at).getTime())) : '—'}</td>
                  <td style="${cellRow}"><strong>${esc(i.priority || 'P3')}</strong></td>
                  <td style="${cellRow}"><strong>${esc(i.title || 'Incident')}</strong><div style="font-size:11px;color:#64748b;">${esc(i.description || '')}</div></td>
                  <td style="${cellRow}">${esc(i.status || 'OPEN')}</td>
                </tr>`).join('')}
              </tbody>
            </table>
          `}

          <div style="margin-top:20px;padding-top:12px;border-top:1px solid #e2e8f0;font-size:11px;color:#64748b;">
            Instant Route Completion Report · <strong>Spandan IT Professionals</strong> &nbsp;|&nbsp;
            <a href="https://sitp.in/" style="color:#2563eb;text-decoration:none;font-weight:700;">https://sitp.in/</a>
          </div>
        </div>
      </div>
    `;

    // Build 3-sheet Excel workbook (never empty!)
    const wb = XLSX.utils.book_new();
    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet([{
      'Site': plantName,
      'Route Name': roundName,
      'Guard Name': chainMode ? guardNames : (guard.full_name || '—'),
      'Employee Code': guard.employee_code || '—',
      'Date': dateStr,
      'Start Time': startHM,
      'End Time': endHM,
      'Duration (Min)': durationMin,
      'Status': 'COMPLETED',
      'Checkpoints Scanned': `${verifiedCheckpointCount} / ${checkpoints.length}`,
      'Incidents Reported': incidents.length,
    }]), 'Route Summary');

    const checkpointSheetRows = checkpoints.map((cp, idx) => {
      const rcRow = rcRows.find((x: any) => String(x.cp.checkpoint_id) === String(cp.checkpoint_id));
      const sc = rcRow ? rcRow.sc : null;
      const gLat = sc ? (sc.guard_lat ?? sc.guard_latitude ?? sc.latitude ?? sc.lat) : null;
      const gLng = sc ? (sc.guard_lng ?? sc.guard_longitude ?? sc.longitude ?? sc.lng) : null;
      return {
        '#': idx + 1,
        'Checkpoint': cp.name || cp.checkpoint_id,
        ...(chainMode ? { 'Scanned By': sc ? gnameOf(sc.guard_id) : '' } : {}),
        'Verified': rcRow?.cls.verified ? (rcRow.cls.far ? 'Yes (over 50 m)' : 'Yes') : '',
        'Not Verified': rcRow?.cls.verified ? '' : 'Yes',
        'Scan Time': sc?.scan_time ? new Date(sc.scan_time).toLocaleString() : 'Not scanned',
        'Expected Lat': cp.lat ?? '—',
        'Expected Lng': cp.lng ?? '—',
        'Guard Capture Lat': gLat ?? '—',
        'Guard Capture Lng': gLng ?? '—',
        'GPS Drift (m)': sc?.distance_meters != null ? Number(sc.distance_meters).toFixed(1) : '—',
        'Google Maps Link': gLat != null ? `https://www.google.com/maps?q=${gLat},${gLng}` : (cp.lat ? `https://www.google.com/maps?q=${cp.lat},${cp.lng}` : '—'),
      };
    });
    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(checkpointSheetRows.length > 0 ? checkpointSheetRows : [{ Notice: 'No checkpoints configured on route' }]), 'Checkpoint GPS Log');
    if (chainMode) {
      XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(rcWorkRows.map((w: any) => ({ 'Guard': w.name, 'On route': w.window, 'Stops done': w.stops, 'Route stops': checkpoints.length, 'Share': `${Math.round(w.share)}%`, 'Handover': w.note }))), 'Work by Guard');
    }

    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(incidents.length > 0 ? incidents.map((i) => ({
      'Case #': i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—',
      'Time': i.reported_at ? new Date(i.reported_at).toLocaleString() : '—',
      'Guard': guard.full_name,
      'Priority': i.priority || 'P3',
      'Title': i.title || '—',
      'Description': i.description || '—',
      'Status': i.status || 'OPEN',
    })) : [{ Notice: `No incidents reported by ${guard.full_name} during this route` }]), 'Guard Incidents');

    if (crumbs.length > 0) {
      const prevT = new Map<string, number>();
      const gOfSession = (sid: any) => { const cs = chainSessions.find((x: any) => String(x.id) === String(sid)); return cs ? gnameOf(cs.guard_id) : 'Guard'; };
      XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(crumbs.slice(0, 3000).map((b: any) => {
        const tms = Date.parse(b.recorded_at);
        const before = prevT.get(String(b.session_id));
        prevT.set(String(b.session_id), tms);
        const note = before != null && Number.isFinite(tms) && tms - before > TRAIL_GAP_MS ? `No GPS for ${Math.round((tms - before) / 60000)} min before this point` : ''; // PHASE28_GAPS
        return { 'Guard': gOfSession(b.session_id), 'Date & Time': Number.isNaN(tms) ? '—' : `${localDate(env, tms)} ${localHM(env, tms)}`, 'Latitude': Number(b.lat), 'Longitude': Number(b.lng), 'Note': note };
      })), 'GPS Trail');
    }

    const excelBase64 = XLSX.write(wb, { type: 'base64', bookType: 'xlsx' });
    const filename = `Route_Completed_${roundName.replace(/[^a-zA-Z0-9]/g, '_')}_${(guard.full_name || 'Guard').replace(/[^a-zA-Z0-9]/g, '_')}_${dateStr}.xlsx`;

    if (previewOnly) return { subject, html, filename, excelBase64 };

    const ready = await prepareReportMail(env, tenantId, subject, html, {
      filename,
      contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      contentBase64: excelBase64,
    });
    const saved: SavedRouteMail = { subject, html: ready.html, attachment: ready.attachment, mail, log: { guard_id: guardId, shift_name: `Route Completed: ${roundName} (${localHM(env, endMs)})`, report_date: dateStr } };
    try { if (env.R2_BUCKET) await env.R2_BUCKET.put(routeMailKey(tenantId, String(session.id)), JSON.stringify(saved), { httpMetadata: { contentType: 'application/json' } }); } catch (e) { console.error('route report not saved', e); }
    await sendSavedRouteMail(env, supabase, tenantId, String(session.id), saved, tries);
  } catch (err) {
    console.error('dispatchRouteCompletionReport error:', err);
  }
}

app.post('/api/v1/field/runs/:id/complete', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const session = await loadMySession(supabase, a, c.req.param('id'));
    if (!session) return c.json({ success: false, message: 'Not Found' }, 404);
    if (session.completed_route) return c.json({ success: true, done_at: session.end_time });

    const route = (await computeRouteBoard(supabase, c.env, a.tenant_id, a.guard_id, session.round_id))[0];
    if (!route || route.progress.total === 0) return c.json({ success: false, message: 'This route has no checkpoints.' }, 400);
    const missing = route.checkpoints.filter((x: any) => !x.scanned).map((x: any) => x.name);
    if (missing.length > 0) return c.json({ success: false, message: `${missing.length} checkpoint(s) still to scan.`, missing }, 400);

    const doneAt = new Date().toISOString();
    const { error } = await supabase.from('patrol_sessions').update({
      status: 'COMPLETED', end_time: doneAt, completed_route: true, paused_at: null, paused_seconds: (session.paused_seconds || 0) + pausedExtraSeconds(session),
    }).eq('id', session.id);
    if (error) throw error;
    if (a.tenant_id && a.guard_id) {
      c.executionCtx.waitUntil(dispatchRouteCompletionReport(c.env, a.tenant_id, a.guard_id, session, doneAt));
    }
    return c.json({ success: true, done_at: doneAt });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Could not complete route') }, 500);
  }
});

// PHASE18_MANUAL: stops whose QR needed a manual (photo) scan and have not been fixed yet.
app.get('/api/v1/qr-issues', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data, error } = await applyTenant(
      supabase.from('checkpoints').select('checkpoint_id, name, round_id, qr_issue_at, qr_issue_reason, qr_issue_note, qr_issue_by, qr_issue_photo').not('qr_issue_at', 'is', null),
      scopeTenant(c)
    ).order('qr_issue_at', { ascending: false });
    if (error) {
      if (/qr_issue/i.test(String((error as any).message || ''))) return c.json({ success: true, issues: [] });
      throw error;
    }
    const rows: any[] = data || [];
    const roundIds = [...new Set(rows.map((r) => r.round_id).filter(Boolean))];
    const guardIds = [...new Set(rows.map((r) => r.qr_issue_by).filter(Boolean))];
    const [rr, gg] = await Promise.all([
      roundIds.length ? supabase.from('rounds').select('id, name').in('id', roundIds) : Promise.resolve({ data: [] as any[] }),
      guardIds.length ? supabase.from('guards').select('guard_id, full_name').in('guard_id', guardIds) : Promise.resolve({ data: [] as any[] }),
    ]);
    const rn = new Map<string, string>(((rr as any).data || []).map((x: any) => [x.id, x.name]));
    const gn = new Map<string, string>(((gg as any).data || []).map((x: any) => [x.guard_id, x.full_name]));
    return c.json({
      success: true,
      issues: rows.map((r) => ({
        checkpoint_id: r.checkpoint_id, stop: r.name, route: rn.get(r.round_id) || '', reason: r.qr_issue_reason,
        note: r.qr_issue_note, reported_at: r.qr_issue_at, reported_by: gn.get(r.qr_issue_by) || '', photo: r.qr_issue_photo,
      })),
    });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

app.post('/api/v1/qr-issues/:id/fixed', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data: found } = await applyTenant(supabase.from('checkpoints').select('checkpoint_id'), scopeTenant(c)).eq('checkpoint_id', c.req.param('id')).maybeSingle();
    if (!found) return c.json({ success: false, message: 'Stop not found.' }, 404);
    const { error } = await supabase.from('checkpoints').update({ qr_issue_at: null, qr_issue_reason: null, qr_issue_note: null, qr_issue_by: null, qr_issue_photo: null }).eq('checkpoint_id', c.req.param('id'));
    if (error) throw error;
    return c.json({ success: true });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// PHASE18_ORDER: switch "scan in order" on or off for one route.
app.patch('/api/v1/rounds/:id/order', async (c) => {
  try {
    const { require_order } = z.object({ require_order: z.boolean() }).parse(await c.req.json());
    const { error } = await getSupabase(c.env).from('rounds').update({ require_order }).eq('id', c.req.param('id'));
    if (error) {
      if (/require_order/i.test(String((error as any).message || ''))) {
        return c.json({ success: false, message: 'Run SQL/022_route_order.sql in Supabase first, then try again.' }, 500);
      }
      throw error;
    }
    return c.json({ success: true, require_order });
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: 'Invalid value.' }, 400);
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// ---------- renewal (admins) ----------
app.patch('/api/v1/rounds/:id/renewal', async (c) => {
  try {
    const { renew_every_minutes } = z.object({ renew_every_minutes: z.number().int().min(30).max(1440).nullable() }).parse(await c.req.json());
    const { error } = await getSupabase(c.env).from('rounds').update({ renew_every_minutes }).eq('id', c.req.param('id'));
    if (error) throw error;
    return c.json({ success: true, renew_every_minutes });
  } catch (error) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: 'Repeat must be between 30 minutes and 24 hours.' }, 400);
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// "Renew now": a fresh cycle starts immediately (for example when a new guard joins).
app.post('/api/v1/rounds/:id/renew', async (c) => {
  try {
    const now = new Date().toISOString();
    const { error } = await getSupabase(c.env).from('rounds').update({ renewed_at: now }).eq('id', c.req.param('id'));
    if (error) throw error;
    return c.json({ success: true, renewed_at: now });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

app.post('/api/v1/rounds/renew-all', async (c) => {
  try {
    const a = c.get('auth');
    const tenantId = a.tier === 'SUPER_ADMIN' ? c.req.query('tenant_id') : a.tenant_id;
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    const now = new Date().toISOString();
    const { error } = await getSupabase(c.env).from('rounds').update({ renewed_at: now }).eq('tenant_id', tenantId);
    if (error) throw error;
    return c.json({ success: true, renewed_at: now });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// PHASE17_REPORTS: shared helpers for the Daily Consolidated Report and the Route Completed report.
// A scan that is stored (the server already refused forged QR codes and far-away guards) with guard GPS captured counts as VERIFIED.
// Scans more than REPORT_GEOFENCE_M from the QR point stay verified but are highlighted.
const REPORT_GEOFENCE_M = 50;
const REPORT_GUARD_COLORS = ['#2563eb', '#ea580c', '#9333ea', '#0d9488', '#db2777', '#ca8a04', '#475569', '#16a34a', '#dc2626', '#0891b2'];
const reportGuardOrder = (sessions: any[], scans: any[]): string[] => [...new Set([...(sessions || []).map((x: any) => String(x.guard_id)), ...(scans || []).map((x: any) => String(x.guard_id))])].sort();
const REPORT_BAR_COLORS: Record<string, string> = { done: '#16a34a', review: '#d97706', early: '#dc2626', open: '#2563eb' };
const reportBarHtml = (pct: number, color: string) => `<div style="height:5px;background:#e2e8f0;border-radius:3px;margin-top:4px;"><div style="width:${Math.max(0, Math.min(100, Math.round(pct)))}%;height:5px;background:${color};border-radius:3px;"></div></div>`;
const reportGuardColor = (order: string[], guardId: any): string => REPORT_GUARD_COLORS[Math.max(0, order.indexOf(String(guardId))) % REPORT_GUARD_COLORS.length];
function classifyReportScan(sc: any, cp: any): { verified: boolean; far: boolean; drift: number | null; gLat: number | null; gLng: number | null } {
  if (!sc) return { verified: false, far: false, drift: null, gLat: null, gLng: null };
  const latRaw = sc.guard_lat ?? sc.guard_latitude ?? sc.latitude ?? sc.lat;
  const lngRaw = sc.guard_lng ?? sc.guard_longitude ?? sc.longitude ?? sc.lng;
  const gLat = Number(latRaw), gLng = Number(lngRaw);
  const hasGps = latRaw != null && lngRaw != null && Number.isFinite(gLat) && Number.isFinite(gLng) && !(gLat === 0 && gLng === 0);
  let drift: number | null = sc.distance_meters != null && Number.isFinite(Number(sc.distance_meters)) ? Number(sc.distance_meters) : null;
  const cLat = cp ? parseFloat(String(cp.lat)) : NaN, cLng = cp ? parseFloat(String(cp.lng)) : NaN;
  if (drift == null && hasGps && Number.isFinite(cLat) && Number.isFinite(cLng)) drift = distanceMeters(gLat, gLng, cLat, cLng);
  return { verified: hasGps || drift != null, far: (drift ?? 0) > REPORT_GEOFENCE_M, drift, gLat: hasGps ? gLat : null, gLng: hasGps ? gLng : null };
}
// colours: green = completed, yellow = completed but needs a look (some stops over 50 m, or some missed), red = ended early, blue = still running
function reportStatusInfo(raw: string, expected: number, verified: number, far: number): { label: string; bg: string; fg: string; kind: 'done' | 'review' | 'early' | 'open' } {
  const st = String(raw || '').toUpperCase();
  if (st === 'COMPLETED') {
    if (verified >= expected && far === 0) return { label: 'COMPLETED', bg: '#dcfce7', fg: '#166534', kind: 'done' };
    if (verified >= expected) return { label: 'COMPLETED · GPS REVIEW', bg: '#fef3c7', fg: '#92400e', kind: 'review' };
    return { label: 'COMPLETED · CHECK', bg: '#fef3c7', fg: '#92400e', kind: 'review' };
  }
  if (st === 'ACTIVE') return { label: 'IN PROGRESS', bg: '#dbeafe', fg: '#1e40af', kind: 'open' };
  if (st === 'PAUSED') return { label: 'PAUSED', bg: '#dbeafe', fg: '#1e40af', kind: 'open' };
  return { label: 'ENDED EARLY', bg: '#fee2e2', fg: '#991b1b', kind: 'early' };
}
function reportEndReasonText(s: any): string {
  const reason = String(s?.ended_reason || ''), note = String(s?.ended_note || '').trim();
  if (reason === 'AUTO_CLOSED') return 'Not ended by the guard: closed automatically';
  if (/^Handed over to /i.test(note)) return note;
  if (!reason) return 'Not ended in the app';
  const label = (REASON_LABEL as Record<string, string>)[reason] || reason;
  return note ? `${label}: ${note}` : label;
}
const isReportScanVerified = (s: any): boolean => s?.is_verified === true || classifyReportScan(s, null).verified;
// PHASE18_MANUAL_REPORT: label for a stop that was scanned by hand because its QR was damaged
const reportManualTag = (sc: any): string => (sc && sc.is_manual === true ? ' · MANUAL (QR ' + (String(sc.manual_reason || 'damaged').toLowerCase() === 'missing' ? 'missing' : String(sc.manual_reason || 'damaged').toLowerCase()) + ')' : '');
// PHASE19_HANDOVER_REPORT: handover chains (A "Handed over to B" -> B ...) and the "Work by guard" table.
function reportHandoverGroups(sessions: any[], nameOf: (id: any) => string): any[][] {
  const sorted = (sessions || []).slice().sort((a: any, b: any) => Date.parse(a.start_time) - Date.parse(b.start_time));
  const used = new Set<number>();
  const groups: any[][] = [];
  sorted.forEach((head: any, i: number) => {
    if (used.has(i)) return;
    used.add(i);
    const chain = [head];
    let cur = head;
    for (let hop = 0; hop < 8; hop++) {
      const m = /^Handed over to (.+)$/i.exec(String(cur.ended_note || '').trim());
      if (!m || !cur.end_time) break;
      const who = m[1].trim();
      const endMs = Date.parse(cur.end_time);
      const j = sorted.findIndex((x: any, k: number) => !used.has(k) && String(x.round_id) === String(cur.round_id) && String(x.guard_id) !== String(cur.guard_id) && nameOf(x.guard_id) === who && Date.parse(x.start_time) >= endMs - 120000);
      if (j < 0) break;
      used.add(j);
      chain.push(sorted[j]);
      cur = sorted[j];
    }
    groups.push(chain);
  });
  return groups;
}
// parts = the chain's sessions in time order; scans = every scan of the chain. A stop is credited to the guard
// whose scan verified it first. Returns one row per part.
function reportWorkRows(parts: any[], scans: any[], cpById: Map<string, any>, expected: number, nameOf: (id: any) => string, nowMs: number, hm: (ms: number) => string): { guardId: string; name: string; window: string; stops: number; share: number; note: string }[] {
  const sorted = (scans || []).slice().sort((a: any, b: any) => Date.parse(a.scan_time) - Date.parse(b.scan_time));
  const credit = new Map<string, any>();
  for (const sc of sorted) {
    const id = String(sc.checkpoint_id);
    if (!credit.has(id) && classifyReportScan(sc, cpById.get(id)).verified) credit.set(id, sc);
  }
  const ownerOf = (sc: any): number => {
    const t = Date.parse(sc.scan_time);
    let k = sc.session_id ? parts.findIndex((p: any) => String(p.id) === String(sc.session_id)) : -1;
    if (k < 0) k = parts.findIndex((p: any) => String(p.guard_id) === String(sc.guard_id) && t >= Date.parse(p.start_time) - 120000 && t <= (p.end_time ? Date.parse(p.end_time) + 120000 : nowMs));
    if (k < 0) k = parts.findIndex((p: any) => String(p.guard_id) === String(sc.guard_id));
    return k;
  };
  const counts = parts.map(() => 0);
  credit.forEach((sc) => { const k = ownerOf(sc); if (k >= 0) counts[k]++; });
  return parts.map((p: any, i: number) => {
    const startMs = Date.parse(p.start_time), endMs = p.end_time ? Date.parse(p.end_time) : null;
    let note: string;
    if (i < parts.length - 1) {
      const nx = parts[i + 1];
      const gap = endMs != null ? Math.round((Date.parse(nx.start_time) - endMs) / 60000) : 0;
      note = `Handed over to ${nameOf(nx.guard_id)}${endMs != null ? ' at ' + hm(endMs) : ''}${gap >= 2 ? ` · route had nobody on it for ${gap} min` : ''}`;
    } else if (p.completed_route || String(p.status || '').toUpperCase() === 'COMPLETED') {
      note = `Completed the route${endMs != null ? ' at ' + hm(endMs) : ''}`;
    } else if (['ACTIVE', 'PAUSED'].includes(String(p.status || '').toUpperCase())) {
      note = 'Still on the route';
    } else {
      note = reportEndReasonText(p);
    }
    return { guardId: String(p.guard_id), name: nameOf(p.guard_id), window: `${hm(startMs)} – ${endMs != null ? hm(endMs) : 'open'}`, stops: counts[i], share: expected ? (100 * counts[i]) / expected : 0, note };
  });
}
function reportWorkTableHtml(rows: { guardId: string; name: string; window: string; stops: number; share: number; note: string }[], expected: number, order: string[], cellHead: string, cellRow: string): string {
  const th = (t: string) => `<th style="${cellHead}">${esc(t)}</th>`;
  const body = rows.map((w) => {
    const col = reportGuardColor(order, w.guardId);
    const pct = Math.round(w.share);
    return `<tr><td data-dot="${col}" style="${cellRow}border-left:4px solid ${col};font-weight:700;">${esc(w.name)}</td><td style="${cellRow}">${esc(w.window)}</td><td style="${cellRow}font-weight:700;">${w.stops} of ${expected}</td><td data-bar="${pct}" data-barcolor="${col}" style="${cellRow}">${pct}%${reportBarHtml(w.share, col)}</td><td style="${cellRow}font-size:11px;">${esc(w.note)}</td></tr>`;
  }).join('');
  return `<table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:16px;"><thead><tr>${['Guard', 'On route', 'Stops done', 'Share of route', 'Handover'].map(th).join('')}</tr></thead><tbody>${body}</tbody></table>`;
}
// PHASE28_GAPS: a walked path is cut where the phone sent no GPS for more than 5 minutes (drawn dotted, never as a solid line)
const TRAIL_GAP_MS = 5 * 60000;
function splitTrailRows(rows: any[], capPts: number): { segs: { lat: number; lng: number }[][]; gaps: { a: { lat: number; lng: number }; b: { lat: number; lng: number }; fromMs: number; toMs: number }[] } {
  const raw: any[][] = [];
  const gaps: { a: { lat: number; lng: number }; b: { lat: number; lng: number }; fromMs: number; toMs: number }[] = [];
  let cur: any[] = [];
  for (const r of rows) {
    const prev = cur[cur.length - 1];
    if (prev) {
      const pt = Date.parse(prev.recorded_at), t = Date.parse(r.recorded_at);
      if (Number.isFinite(pt) && Number.isFinite(t) && t - pt > TRAIL_GAP_MS) {
        gaps.push({ a: { lat: Number(prev.lat), lng: Number(prev.lng) }, b: { lat: Number(r.lat), lng: Number(r.lng) }, fromMs: pt, toMs: t });
        raw.push(cur); cur = [];
      }
    }
    cur.push(r);
  }
  if (cur.length) raw.push(cur);
  const total = Math.max(1, rows.length);
  const segs = raw.map((seg) => {
    const cap = Math.max(2, Math.round((capPts * seg.length) / total));
    const step = Math.max(1, Math.ceil(seg.length / cap));
    return seg.filter((_: any, i: number) => i % step === 0 || i === seg.length - 1).map((b: any) => ({ lat: Number(b.lat), lng: Number(b.lng) }));
  });
  return { segs, gaps };
}
const reportMarkText = (m: 'ok' | 'warn' | 'no') => (m === 'ok' ? '✅' : m === 'warn' ? '✅ ⚠' : '❌');

// Runs that were left open for far too long are closed by the scheduler so the board never shows ghosts.
// PHASE21_SCAN_ONLY: closed 8 hours after the LAST SCAN (or 8 hours after the start if there is no scan). App pings do NOT count.
// Hard stop: 24 hours after the start, whatever the phone is doing.
const IDLE_AUTOCLOSE_MS = 8 * 3600000;
const HARD_AUTOCLOSE_MS = 24 * 3600000;
async function closeStaleRuns(env: Bindings) {
  const supabase = getSupabase(env);
  const nowMs = Date.now();
  const startedBefore = new Date(nowMs - IDLE_AUTOCLOSE_MS).toISOString();
  const { data: cands } = await supabase.from('patrol_sessions')
    .select('id, round_id, guard_id, start_time, last_ping_at')
    .in('status', ['ACTIVE', 'PAUSED']).lt('start_time', startedBefore).limit(25);
  const t = (v: any) => (v ? new Date(v).getTime() : 0);
  const toClose: string[] = [];
  for (const s of cands || []) {
    const startMs = t(s.start_time);
    if (nowMs - startMs >= HARD_AUTOCLOSE_MS) { toClose.push(s.id); continue; }
    let last = startMs; // PHASE21_SCAN_ONLY: pings no longer keep a run open
    const { data: cps } = await supabase.from('checkpoints').select('checkpoint_id').eq('round_id', s.round_id);
    const ids = (cps || []).map((x: any) => x.checkpoint_id).filter(Boolean);
    if (ids.length > 0) {
      const { data: sc } = await supabase.from('scans').select('scan_time').eq('guard_id', s.guard_id)
        .in('checkpoint_id', ids).gte('scan_time', s.start_time).order('scan_time', { ascending: false }).limit(1);
      if (sc && sc[0]) last = Math.max(last, t(sc[0].scan_time));
    }
    if (nowMs - last >= IDLE_AUTOCLOSE_MS) toClose.push(s.id);
  }
  if (toClose.length > 0) {
    await supabase.from('patrol_sessions')
      .update({ status: 'ENDED_EARLY', end_time: new Date().toISOString(), ended_reason: 'AUTO_CLOSED', paused_at: null })
      .in('id', toClose).in('status', ['ACTIVE', 'PAUSED']);
  }
}

// =====================================================================
// DAILY SHIFT REPORTS
// =====================================================================
const REASON_LABEL: Record<string, string> = {
  SHIFT_ENDING: 'Shift ending', OTHER_WORK: 'Other work', EMERGENCY: 'Emergency', ROUTE_BLOCKED: 'Route blocked', OTHER: 'Other', AUTO_CLOSED: 'Closed automatically',
};
const localHM = (env: Bindings, ms: number) => new Date(ms + siteOffsetMinutes(env) * MIN_MS).toISOString().slice(11, 16);
const localDate = (env: Bindings, ms: number) => new Date(ms + siteOffsetMinutes(env) * MIN_MS).toISOString().slice(0, 10);
const durationText = (sec: number) => {
  const m = Math.max(0, Math.round(sec / 60));
  return m >= 60 ? `${Math.floor(m / 60)}h ${m % 60}m` : `${m}m`;
};

async function reportRecipients(supabase: any, cfg: Record<string, string>, guard: any): Promise<string[]> {
  const out = new Set<string>();
  for (const e of String(cfg['DAILY_REPORT_EMAILS'] || '').split(/[,;\s]+/)) {
    const ok = safeEmail(e);
    if (ok) out.add(ok);
  }
  if (cfg['DAILY_REPORT_TO_SUPERVISOR'] === 'true' && guard.reporting_to) {
    const { data: sup } = await supabase.from('guards').select('*').eq('guard_id', guard.reporting_to).maybeSingle();
    let email = safeEmail(sup?.email);
    if (!email) {
      const blob = await getGuardExtendedProfilesMap(supabase);
      email = safeEmail(blob?.[guard.reporting_to]?.email);
    }
    if (email) out.add(email);
  }
  return [...out];
}

interface EmailAttachment {
  filename: string;
  contentType: string;
  contentBase64: string;
  also?: EmailAttachment[]; // more files in the same mail (PHASE14_REPORT_PDF)
}

function attachmentParts(boundary: string, att: EmailAttachment): string[] {
  const out: string[] = [];
  for (const a of [att, ...(att.also || [])]) {
    out.push(`--${boundary}`, `Content-Type: ${a.contentType}; name="${a.filename}"`, 'Content-Transfer-Encoding: base64', `Content-Disposition: attachment; filename="${a.filename}"`, '', chunkBase64(a.contentBase64), '');
  }
  return out;
}

function chunkBase64(str: string, size = 76): string {
  const chunks: string[] = [];
  for (let i = 0; i < str.length; i += size) {
    chunks.push(str.slice(i, i + size));
  }
  return chunks.join('\r\n');
}



function resolveEmailProvider(
  cfg: Record<string, string>,
  forceProvider?: 'M365_GRAPH' | 'SMTP' | 'GMAIL_OAUTH'
): 'M365_GRAPH' | 'SMTP' | 'GMAIL_OAUTH' | 'NONE' {
  if (forceProvider) return forceProvider;

  const explicit = String(cfg['EMAIL_PROVIDER'] || '').trim().toUpperCase();
  if ((explicit === 'M365_GRAPH' || explicit === 'GRAPH' || explicit === 'MICROSOFT_GRAPH') && cfg['ENABLE_M365_GRAPH'] !== 'false') return 'M365_GRAPH';
  if ((explicit === 'SMTP' || explicit === 'OFFICE365' || explicit === 'CUSTOM_SMTP') && cfg['ENABLE_SMTP'] === 'true') return 'SMTP';
  if ((explicit === 'GMAIL_OAUTH' || explicit === 'OAUTH') && cfg['ENABLE_GMAIL'] !== 'false') return 'GMAIL_OAUTH';

  // Priority based strictly on what is actively ENABLED in Integrations UI
  if (cfg['ENABLE_M365_GRAPH'] === 'true' && String(cfg['M365_TENANT_ID'] || '').trim()) return 'M365_GRAPH';
  if (cfg['ENABLE_SMTP'] === 'true' && String(cfg['SMTP_HOST'] || '').trim()) return 'SMTP';
  if (cfg['ENABLE_GMAIL'] !== 'false' && (String(cfg['GMAIL_REFRESH_TOKEN'] || '').trim() || String(cfg['GMAIL_ACCESS_TOKEN'] || '').trim())) {
    return 'GMAIL_OAUTH';
  }
  if (cfg['ENABLE_GMAIL'] !== 'false') return 'GMAIL_OAUTH';
  return 'NONE';
}

async function sendViaMicrosoftGraph(
  cfg: Record<string, string>,
  params: {
    to: string[];
    cc?: string[];
    bcc?: string[];
    subject: string;
    html: string;
    senderEmail?: string;
    attachment?: EmailAttachment;
  }
): Promise<{ ok: boolean; error?: string }> {
  const tenantId = String(cfg['M365_TENANT_ID'] || '').trim();
  const clientId = String(cfg['M365_CLIENT_ID'] || '').trim();
  const clientSecret = String(cfg['M365_CLIENT_SECRET'] || '').trim();
  const senderEmail = String(params.senderEmail || cfg['M365_SENDER_EMAIL'] || cfg['SMTP_FROM_EMAIL'] || cfg['SMTP_USER'] || '').trim();

  if (!tenantId || !clientId || !clientSecret || !senderEmail) {
    return { ok: false, error: 'Missing Microsoft Graph OAuth2 settings (Tenant ID, Client ID, Client Secret, or Sender Email).' };
  }
  if (!params.to || params.to.length === 0) {
    return { ok: false, error: 'No recipient email addresses provided.' };
  }

  try {
    // 1. Obtain OAuth2 Client Credentials access token from Microsoft Entra ID
    const tokenUrl = `https://login.microsoftonline.com/${encodeURIComponent(tenantId)}/oauth2/v2.0/token`;
    const tokenRes = await fetch(tokenUrl, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        client_id: clientId,
        client_secret: clientSecret,
        scope: 'https://graph.microsoft.com/.default',
        grant_type: 'client_credentials',
      }).toString(),
    });

    const tokenJson: any = await tokenRes.json().catch(() => ({}));
    if (!tokenRes.ok || !tokenJson.access_token) {
      return {
        ok: false,
        error: `Entra ID Token Error (${tokenRes.status}): ${tokenJson.error_description || tokenJson.error || 'Invalid credentials'}`,
      };
    }

    // 2. Build Graph API sendMail payload (supports PDF + Excel attachments up to 3MB each)
    const attachmentsList: any[] = [];
    if (params.attachment) {
      const allAtts: EmailAttachment[] = [params.attachment, ...(params.attachment.also || [])];
      for (const att of allAtts) {
        attachmentsList.push({
          '@odata.type': '#microsoft.graph.fileAttachment',
          name: att.filename,
          contentType: att.contentType,
          contentBytes: att.contentBase64,
        });
      }
    }

    const toRecipients = [...new Set(params.to.filter(Boolean))].map((address) => ({ emailAddress: { address } }));
    const ccRecipients = [...new Set((params.cc || []).filter(Boolean))].map((address) => ({ emailAddress: { address } }));
    const bccRecipients = [...new Set((params.bcc || []).filter(Boolean))].map((address) => ({ emailAddress: { address } }));

    const mailPayload: any = {
      message: {
        subject: params.subject,
        body: {
          contentType: 'HTML',
          content: params.html,
        },
        toRecipients,
        ...(ccRecipients.length ? { ccRecipients } : {}),
        ...(bccRecipients.length ? { bccRecipients } : {}),
        ...(attachmentsList.length ? { attachments: attachmentsList } : {}),
      },
      saveToSentItems: true,
    };

    const sendUrl = `https://graph.microsoft.com/v1.0/users/${encodeURIComponent(senderEmail)}/sendMail`;
    const sendRes = await fetch(sendUrl, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${tokenJson.access_token}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify(mailPayload),
    });

    if (!sendRes.ok) {
      const errJson: any = await sendRes.json().catch(() => ({}));
      const msg = errJson?.error?.message || `HTTP ${sendRes.status}`;
      return { ok: false, error: `Microsoft Graph sendMail Error: ${msg}` };
    }

    return { ok: true };
  } catch (err: any) {
    return { ok: false, error: err?.message || 'Network error calling Microsoft Graph API.' };
  }
}

async function sendViaSmtp(
  cfg: Record<string, string>,
  opts: {
    to: string[];
    cc?: string[];
    bcc?: string[];
    subject: string;
    html: string;
    senderName?: string;
    senderEmail?: string;
    attachment?: EmailAttachment;
  }
): Promise<{ ok: boolean; error?: string }> {
  const host = String(cfg['SMTP_HOST'] || '').trim();
  const port = Number(cfg['SMTP_PORT'] || 587) || 587;
  const secureMode = String(cfg['SMTP_SECURE'] || (port === 465 ? 'ssl' : 'starttls')).trim().toLowerCase();
  const user = String(cfg['SMTP_USER'] || '').trim();
  const pass = String(cfg['SMTP_PASS'] || '').trim();
  const fromEmail = String(opts.senderEmail || cfg['SMTP_FROM_EMAIL'] || user).trim();
  const fromName = String(opts.senderName || cfg['GMAIL_SENDER_NAME'] || 'Rakshak Security Patrol').trim();

  if (!host || !user || !pass || !fromEmail) {
    return { ok: false, error: 'Missing SMTP configuration (Host, Username, Password, or From Email).' };
  }

  let socket: any;
  try {
    const useImplicitTls = secureMode === 'ssl' || secureMode === 'true' || port === 465;
    socket = connect(
      { hostname: host, port },
      useImplicitTls ? { secureTransport: 'on', allowHalfOpen: false } : { secureTransport: 'starttls', allowHalfOpen: false }
    );

    let reader = socket.readable.getReader();
    let writer = socket.writable.getWriter();
    const encoder = new TextEncoder();
    const decoder = new TextDecoder();
    let buf = '';

    const readResponse = async (): Promise<{ code: number; text: string }> => {
      while (true) {
        const lines = buf.split('\r\n');
        for (let i = 0; i < lines.length - 1; i++) {
          const line = lines[i];
          if (/^\d{3} /.test(line)) {
            const consumed = lines.slice(0, i + 1).join('\r\n') + '\r\n';
            buf = buf.slice(consumed.length);
            return { code: Number(line.slice(0, 3)), text: lines.slice(0, i + 1).join(' | ') };
          }
        }
        const { value, done } = await reader.read();
        if (done) throw new Error('SMTP connection closed unexpectedly: ' + buf);
        buf += decoder.decode(value, { stream: true });
      }
    };

    const sendLine = async (cmd: string, expectedCode?: number) => {
      await writer.write(encoder.encode(cmd + '\r\n'));
      if (expectedCode !== undefined) {
        const res = await readResponse();
        if (res.code !== expectedCode) {
          throw new Error(`SMTP unexpected response (${res.code}): ${res.text}`);
        }
        return res;
      }
      return { code: 0, text: '' };
    };

    const toB64 = (s: string) => btoa(unescape(encodeURIComponent(s)));

    // 1. Server greeting
    const greet = await readResponse();
    if (greet.code !== 220) throw new Error(`SMTP greeting failed (${greet.code}): ${greet.text}`);

    // 2. Initial EHLO
    await sendLine('EHLO rakshak-patrol.local', 250);

    // 3. Upgrade to TLS via STARTTLS if not using implicit SSL (port 587 for Office 365)
    if (!useImplicitTls) {
      await sendLine('STARTTLS', 220);
      reader.releaseLock();
      writer.releaseLock();
      socket = socket.startTls();
      reader = socket.readable.getReader();
      writer = socket.writable.getWriter();
      buf = '';
      await sendLine('EHLO rakshak-patrol.local', 250);
    }

    // 4. Authenticate using 3-step AUTH LOGIN (required by Microsoft Office 365)
    await sendLine('AUTH LOGIN', 334);
    await sendLine(toB64(user), 334);
    await sendLine(toB64(pass), 235);

    // 5. Envelope MAIL FROM & RCPT TO
    await sendLine(`MAIL FROM:<${fromEmail}>`, 250);
    const allRecipients = [...new Set([...(opts.to || []), ...(opts.cc || []), ...(opts.bcc || [])].filter(Boolean))];
    for (const rcpt of allRecipients) {
      await sendLine(`RCPT TO:<${rcpt}>`, 250);
    }

    // 6. DATA payload (MIME multipart/mixed if attachments exist, else HTML)
    await sendLine('DATA', 354);

    const boundary = '----RakshakBoundary_' + Date.now().toString(36);
    const attachments: EmailAttachment[] = [];
    if (opts.attachment) {
      attachments.push(opts.attachment);
      if (Array.isArray(opts.attachment.also)) attachments.push(...opts.attachment.also);
    }

    const headers = [
      `From: "${fromName.replace(/"/g, '')}" <${fromEmail}>`,
      `To: ${(opts.to || []).join(', ')}`,
      ...(opts.cc && opts.cc.length ? [`Cc: ${opts.cc.join(', ')}`] : []),
      `Subject: ${opts.subject}`,
      `Date: ${new Date().toUTCString()}`,
      'MIME-Version: 1.0',
    ];

    let mimeBody = '';
    if (attachments.length === 0) {
      headers.push('Content-Type: text/html; charset=UTF-8');
      mimeBody = opts.html;
    } else {
      headers.push(`Content-Type: multipart/mixed; boundary="${boundary}"`);
      const parts: string[] = [
        `--${boundary}\r\nContent-Type: text/html; charset=UTF-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n${opts.html}`,
      ];
      for (const att of attachments) {
        const wrappedB64 = att.contentBase64.replace(/(.{76})/g, '$1\r\n');
        parts.push(
          `--${boundary}\r\nContent-Type: ${att.contentType}; name="${att.filename}"\r\nContent-Disposition: attachment; filename="${att.filename}"\r\nContent-Transfer-Encoding: base64\r\n\r\n${wrappedB64}`
        );
      }
      parts.push(`--${boundary}--`);
      mimeBody = parts.join('\r\n');
    }

    // Dot-stuff lines starting with '.' per RFC 5321
    const fullMessage = (headers.join('\r\n') + '\r\n\r\n' + mimeBody).replace(/^\./gm, '..');
    await writer.write(encoder.encode(fullMessage + '\r\n.\r\n'));

    const dataRes = await readResponse();
    if (dataRes.code !== 250) {
      throw new Error(`SMTP DATA rejected (${dataRes.code}): ${dataRes.text}`);
    }

    await sendLine('QUIT').catch(() => {});
    try { await socket.close(); } catch {}
    return { ok: true };
  } catch (err: any) {
    try { if (socket) await socket.close(); } catch {}
    return { ok: false, error: err?.message || 'SMTP transmission failed.' };
  }
}

function buildFromHeader(senderName?: string, senderEmail?: string): string[] {
  const name = String(senderName || "").trim();
  const email = String(senderEmail || "").trim();
  if (!name || !email) return [];
  return [`From: =?utf-8?B?${utf8ToBase64(name)}?= <${email}>`];
}

// ---------- PHASE10_MAIL_GROUPS: To / CC / BCC groups (industry lists + plant groups) ----------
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

async function sendTenantEmailTo(env: Bindings, tenantId: string, m: MailGroups, subject: string, html: string, attachment?: EmailAttachment, run?: ScheduledRun) {
  return sendTenantEmail(env, tenantId, m.to, subject, html, attachment, { cc: m.cc, bcc: m.bcc }, run)
}

// PHASE14_REPORT_PDF: report mails = short message + PDF (+ the Excel that used to be attached). Falls back to the old HTML mail on any problem.

function extractR2StorageKey(rawUrl?: string | null): string | null {
  if (!rawUrl || typeof rawUrl !== 'string') return null;
  const trimmed = rawUrl.trim();
  if (!trimmed || trimmed === 'null' || trimmed === 'undefined' || trimmed.length < 4) return null;
  if (trimmed.startsWith('data:image/')) return null;

  try {
    if (trimmed.includes('/api/v1/media/')) {
      return decodeURIComponent(trimmed.split('/api/v1/media/')[1].split('?')[0]).replace(/^\/+/, '');
    }
    if (trimmed.includes('.r2.dev/')) {
      return decodeURIComponent(trimmed.split('.r2.dev/')[1].split('?')[0]).replace(/^\/+/, '');
    }
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      return decodeURIComponent(trimmed.split('?')[0]).replace(/^\/+/, '');
    }
  } catch {
    return trimmed.replace(/^\/+/, '').split('?')[0];
  }
  return null;
}

async function loadImageAssetFromR2OrUrl(
  env: Bindings,
  rawUrl?: string | null,
  fetchBudget?: { remaining: number }
): Promise<PdfImageAsset | null> {
  if (!rawUrl || typeof rawUrl !== 'string') return null;
  const trimmed = rawUrl.trim();
  if (!trimmed || trimmed === 'null' || trimmed === 'undefined') return null;

  try {
    // 1. Inline Base64 data URI (0 subrequests)
    if (trimmed.startsWith('data:image/')) {
      const b64 = trimmed.split(',')[1];
      if (!b64) return null;
      const binStr = atob(b64);
      const bytes = new Uint8Array(binStr.length);
      for (let i = 0; i < binStr.length; i++) bytes[i] = binStr.charCodeAt(i);
      return await parseImageAsset(bytes);
    }

    // 2. Direct R2 bucket binding read (0 fetch subrequests — ideal for background cron)
    const r2Key = extractR2StorageKey(trimmed);
    if (r2Key && env.R2_BUCKET) {
      const candidates = Array.from(new Set([
        r2Key,
        r2Key.replace(/^rakshak-images\//, ''),
        `rakshak-images/${r2Key.replace(/^rakshak-images\//, '')}`,
      ])).filter(Boolean);
      for (const k of candidates) {
        const obj = await env.R2_BUCKET.get(k);
        if (obj) {
          const bytes = new Uint8Array(await obj.arrayBuffer());
          const parsed = await parseImageAsset(bytes);
          if (parsed) return parsed;
        }
      }
    }

    // 3. Single HTTP fallback (for static branding PNGs on Pages or cross-bucket media)
    if (fetchBudget && fetchBudget.remaining <= 0) return null;

    const targetUrl = (trimmed.startsWith('http://') || trimmed.startsWith('https://'))
      ? trimmed
      : r2Key
        ? `https://rakshak-api.spandangrasim.workers.dev/api/v1/media/${r2Key}`
        : null;

    if (!targetUrl) {
      console.warn("PDF photo skipped (no targetUrl or R2 hit):", trimmed.slice(0, 120));
      return null;
    }
    if (fetchBudget) fetchBudget.remaining--;

    const res = await fetch(targetUrl, {
      signal: AbortSignal.timeout(8000),
      headers: {
        'User-Agent': 'Rakshak-Cron-PDF-Engine/1.0',
        'Accept': 'image/jpeg,image/png,image/*,*/*',
      },
    });
    if (!res.ok) return null;
    const bytes = new Uint8Array(await res.arrayBuffer());
    return await parseImageAsset(bytes);
  } catch (err) {
    console.error('Cron R2/URL asset load error:', trimmed.slice(0, 64), err);
    return null;
  }
}

async function collectReportBrandingAndPhotos(
  env: Bindings,
  supabase: any,
  tenantId: string,
  run?: ScheduledRun
): Promise<PdfBrandingAssets> {
  // Bound HTTP fallbacks; R2 and map operations also consume platform resources.
  const fetchBudget = { remaining: 12 };
  const tenant: any = run ? { logo_url: run.logoUrl } : (await supabase.from('tenants').select('logo_url').eq('id', tenantId).maybeSingle()).data;
  // PHASE30_LIGHT: small built-in logos (a logo saved for the organisation is still used)

  // Top-Left: Grasim Logo
  const clientLogo = tenant?.logo_url
    ? await loadImageAssetFromR2OrUrl(env, tenant.logo_url, fetchBudget)
    : await loadImageAssetFromR2OrUrl(env, REPORT_LOGO_GRASIM, fetchBudget);

  // Top-Right: Rakshak App Logo
  const appLogo = await loadImageAssetFromR2OrUrl(env, REPORT_LOGO_RAKSHAK, fetchBudget);

  // Bottom-Right: Spandan IT Logo
  const spandanLogo = await loadImageAssetFromR2OrUrl(env, REPORT_LOGO_SPANDAN, fetchBudget);

  // Report attachments deliberately omit all patrol and incident evidence photos.
  console.info('report photo summary', { requested: 0, loaded: 0, disabled: true });
  return { clientLogo, appLogo, spandanLogo };
}

// PHASE32_CALLS: what a scheduled run hands to the mail code, so nothing is loaded twice and the calls can be counted
interface ScheduledRun { calls: RunCalls; cfg: Record<string, string>; logoUrl?: string | null }
const MAP_TILE_LIMIT = 36, RUN_CALL_LIMIT = 50, CALLS_KEPT_FOR_MAIL = 5; // logo, token, send, log + 1 spare

async function buildServerReportPdf(env: Bindings, tenantId: string, html: string, run?: ScheduledRun, savedMaps: Record<string, PdfMap> = {}): Promise<string> {
  const assets = await collectReportBrandingAndPhotos(env, getSupabase(env), tenantId, run);
  html = stripReportEvidencePhotos(html);
  // the mail and its log entry come first: maps may use up to 36 calls, but never the ones kept for the mail
  const maps = await collectReportMaps(html, run ? Math.max(0, Math.min(MAP_TILE_LIMIT, RUN_CALL_LIMIT - CALLS_KEPT_FOR_MAIL - run.calls.n)) : MAP_TILE_LIMIT, savedMaps);
  return reportHtmlToPdfBase64(html, 'Rakshak Security Patrol', maps, assets);
}

/** The mail text + PDF (+ Excel) of a report. If the PDF cannot be built, the report itself is the mail text, as before. */
async function prepareReportMail(
  env: Bindings,
  tenantId: string,
  subject: string,
  html: string,
  attachment?: EmailAttachment,
  prebuiltPdfFilename?: string,
  run?: ScheduledRun, // PHASE32_CALLS
  savedMaps?: Record<string, PdfMap> // PHASE33_MAPS
): Promise<{ html: string; attachment?: EmailAttachment }> {
  html = stripReportEvidencePhotos(html);
  try {
    const cfg = run?.cfg || await loadTenantConfig(getSupabase(env), tenantId);
    if (String(cfg['REPORT_EMAIL_FORMAT'] || '').trim().toLowerCase() === 'html') return { html, attachment };
    const sum = reportMailSummary(html);
    const e = (s: string) => String(s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    const body = `<p>Hello,</p><p>${e(sum.title || subject)}${sum.sub ? '<br>' + e(sum.sub) : ''}</p>` +
      (sum.kpis.length ? `<p>${sum.kpis.map(e).join('<br>')}</p>` : '') +
      `<p>The full report is attached as a PDF${attachment ? ' (and as an Excel file)' : ''}.</p><p>Rakshak Security Patrol</p>`;

    const pdfContentBase64 = await buildServerReportPdf(env, tenantId, html, run, savedMaps);

    const fname = subject.replace(/[^A-Za-z0-9._-]+/g, '_').replace(/^_+|_+$/g, '').slice(0, 80) || 'Rakshak_Report';
    const rawPdfName = prebuiltPdfFilename || (fname + '.pdf');
    const safePdfName = rawPdfName.replace(/\.xlsx$/i, '.pdf').endsWith('.pdf')
      ? rawPdfName.replace(/\.xlsx$/i, '.pdf')
      : rawPdfName + '.pdf';
    const safeXlsxAttachment = attachment
      ? {
          ...attachment,
          filename: attachment.filename.endsWith('.xlsx')
            ? attachment.filename
            : (fname + '.xlsx'),
          contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        }
      : undefined;
    const pdf: EmailAttachment = {
      filename: safePdfName,
      contentType: 'application/pdf',
      contentBase64: pdfContentBase64,
      ...(safeXlsxAttachment ? { also: [safeXlsxAttachment] } : {}),
    };
    return { html: body, attachment: pdf };
  } catch (err) {
    console.error('report PDF failed, sending HTML mail instead:', err);
    return { html, attachment };
  }
}

async function sendReportEmail(
  env: Bindings,
  tenantId: string,
  m: MailGroups,
  subject: string,
  html: string,
  attachment?: EmailAttachment,
  prebuiltPdfBase64?: string,
  prebuiltPdfFilename?: string,
  run?: ScheduledRun, // PHASE32_CALLS
  savedMaps?: Record<string, PdfMap> // PHASE33_MAPS
) {
  const ready = await prepareReportMail(env, tenantId, subject, html, attachment, prebuiltPdfFilename, run, savedMaps);
  try {
    return await sendTenantEmailTo(env, tenantId, m, subject, ready.html, ready.attachment, run);
  } catch (err) {
    console.error('report mail failed, sending it once more without the PDF:', err);
    return sendTenantEmailTo(env, tenantId, m, subject, stripReportEvidencePhotos(html), attachment, run);
  }
}

async function sendTenantEmail(
  env: Bindings,
  tenantId: string,
  recipients: string[],
  subject: string,
  html: string,
  attachment?: EmailAttachment,
  extra?: { cc?: string[]; bcc?: string[] },
  run?: ScheduledRun
): Promise<{ ok: boolean; error?: string }> {
  const supabase = getSupabase(env, run?.calls);
  const cfg = run?.cfg || await loadTenantConfig(supabase, tenantId);
  if (resolveEmailProvider(cfg) === 'M365_GRAPH') {
    return sendViaMicrosoftGraph(cfg, {
      to: recipients,
      subject,
      html,
      senderEmail: cfg['M365_SENDER_EMAIL'] || cfg['SMTP_FROM_EMAIL'] || cfg['SMTP_USER'],
      attachment,
      cc: extra?.cc,
      bcc: extra?.bcc,
    });
  }
  if (resolveEmailProvider(cfg) === 'SMTP') {
    return sendViaSmtp(cfg, {
      to: recipients,
      subject,
      html,
      senderName: cfg['GMAIL_SENDER_NAME'],
      senderEmail: cfg['SMTP_FROM_EMAIL'] || cfg['SMTP_USER'] || cfg['GMAIL_SENDER_EMAIL'] || cfg['MANAGER_EMAIL'],
      attachment,
      cc: extra?.cc,
      bcc: extra?.bcc,
    });
  }
  const tokenResult = await getValidGmailAccessToken(supabase, cfg, `t:${tenantId}:`, !run);
  if (!tokenResult.token) return { ok: false, error: tokenResult.error || 'Gmail is not connected for this industry.' };
  const fromHeaders = buildFromHeader(cfg['GMAIL_SENDER_NAME'], cfg['GMAIL_SENDER_EMAIL'] || cfg['MANAGER_EMAIL']);

  let mimeRaw = '';
  if (attachment) {
    const boundary = '----=_Part_' + Date.now().toString(36) + '_' + Math.random().toString(36).slice(2);
    const htmlBase64 = chunkBase64(utf8ToBase64(html));

    mimeRaw = [
      ...fromHeaders,
      ...mailHeaderLines(recipients, extra?.cc, extra?.bcc, true),
      `Subject: =?utf-8?B?${utf8ToBase64(subject)}?=`,
      'MIME-Version: 1.0',
      `Content-Type: multipart/mixed; boundary="${boundary}"`,
      '',
      `--${boundary}`,
      'Content-Type: text/html; charset=utf-8',
      'Content-Transfer-Encoding: base64',
      '',
      htmlBase64,
      '',
      ...attachmentParts(boundary, attachment),
      `--${boundary}--`,
      ''
    ].join('\r\n');
  } else {
    mimeRaw = [
      ...fromHeaders,
      ...mailHeaderLines(recipients, extra?.cc, extra?.bcc, true),
      `Subject: =?utf-8?B?${utf8ToBase64(subject)}?=`,
      'MIME-Version: 1.0',
      'Content-Type: text/html; charset=utf-8',
      '',
      html,
    ].join('\r\n');
  }

  const raw = utf8ToBase64(mimeRaw).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

  try {
    const res = await fetch('https://gmail.googleapis.com/gmail/v1/users/me/messages/send', {
      method: 'POST',
      headers: { Authorization: `Bearer ${tokenResult.token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ raw }),
    });
    if (!res.ok) {
      const body: any = await res.json().catch(() => ({}));
      return { ok: false, error: body?.error?.message || `HTTP ${res.status}` };
    }
    return { ok: true };
  } catch (e: any) {
    return { ok: false, error: e?.message || 'Network error calling Gmail' };
  }
}

async function guardsActiveBetween(supabase: any, tenantId: string, wStart: string, wEnd: string): Promise<any[]> {
  const [s1, s2, s3] = await Promise.all([
    supabase.from('patrol_sessions').select('guard_id').eq('tenant_id', tenantId).lt('start_time', wEnd).or(`end_time.is.null,end_time.gte.${wStart}`).limit(500),
    supabase.from('scans').select('guard_id').eq('tenant_id', tenantId).gte('scan_time', wStart).lt('scan_time', wEnd).limit(2000),
    supabase.from('incidents').select('guard_id').eq('tenant_id', tenantId).gte('reported_at', wStart).lt('reported_at', wEnd).limit(500),
  ]);
  const ids = [...new Set([...(s1.data || []), ...(s2.data || []), ...(s3.data || [])].map((r: any) => r.guard_id).filter(Boolean))];
  if (ids.length === 0) return [];
  const { data } = await supabase.from('guards').select('*').in('guard_id', ids);
  return data || [];
}

/** Scheduler: after each configured shift ends, send one report per guard who worked it. */

// =====================================================================
// MULTI-REPORT AUTOMATION ENGINE (INDIVIDUAL, SHIFT+MAP, DAILY, WEEKLY, MONTHLY, INCIDENT)
// =====================================================================
type ReportCategory = 'route_completion' | 'individual' | 'shift' | 'daily' | 'weekly' | 'monthly' | 'incident';

interface MapPts { qrPts: { lat: number; lng: number; id: string; name: string }[]; scanPts: { lat: number; lng: number; drift?: number; qrIdx: number; color: string }[]; sortedScans: any[] }
/** PHASE33_MAPS: the points of a route map: its QR points and where the guard stood at every scan (in time order). */
function routeMapPoints(checkpoints: any[], scans: any[], colorOf: (scan: any) => string): MapPts {
  const qrPts: MapPts['qrPts'] = [];
  const scanPts: MapPts['scanPts'] = [];

  checkpoints.forEach((cp, idx) => {
    const lat = Number(cp.lat ?? cp.latitude);
    const lng = Number(cp.lng ?? cp.longitude);
    if (!Number.isNaN(lat) && !Number.isNaN(lng) && lat !== 0 && lng !== 0) {
      qrPts.push({ lat, lng, id: String(cp.checkpoint_id || ''), name: String(cp.name || `Checkpoint #${idx + 1}`) });
    }
  });

  const qrIndexById = new Map<string, number>(qrPts.map((q, idx) => [q.id, idx]));

  // Sort scans chronologically for route progression
  const sortedScans = [...scans].sort((a, b) => new Date(a.scan_time || 0).getTime() - new Date(b.scan_time || 0).getTime());

  sortedScans.forEach((sc) => {
    const lat = Number(sc.guard_lat ?? sc.guard_latitude ?? sc.latitude ?? sc.lat);
    const lng = Number(sc.guard_lng ?? sc.guard_longitude ?? sc.longitude ?? sc.lng);
    if (!Number.isNaN(lat) && !Number.isNaN(lng) && lat !== 0 && lng !== 0) {
      const matchedIdx = qrIndexById.has(String(sc.checkpoint_id)) ? qrIndexById.get(String(sc.checkpoint_id))! : -1;
      scanPts.push({
        lat,
        lng,
        drift: sc.distance_meters != null ? Number(sc.distance_meters) : undefined,
        qrIdx: matchedIdx,
        color: colorOf(sc),
      });
    }
  });
  return { qrPts, scanPts, sortedScans };
}

/** The address of the map picture (the web preview loads it, the PDF code draws from it). */
function routeMapUrl(qrPts: MapPts['qrPts'], scanPts: MapPts['scanPts'], trails: { color: string; pts: { lat: number; lng: number }[] }[], maxPts = 30, apiOrigin = 'https://rakshak-api.spandangrasim.workers.dev'): { url: string; centerLat: number; centerLng: number } {
  const allPts = [...qrPts, ...scanPts, ...trails.flatMap((t) => t.pts)];
  const minLat = Math.min(...allPts.map((p) => p.lat));
  const maxLat = Math.max(...allPts.map((p) => p.lat));
  const minLng = Math.min(...allPts.map((p) => p.lng));
  const maxLng = Math.max(...allPts.map((p) => p.lng));
  const centerLat = (minLat + maxLat) / 2;
  const centerLng = (minLng + maxLng) / 2;

  const spanDeg = Math.max(maxLat - minLat, maxLng - minLng);
  let zoom = 17;
  if (spanDeg > 0.08) zoom = 12;
  else if (spanDeg > 0.04) zoom = 13;
  else if (spanDeg > 0.02) zoom = 14;
  else if (spanDeg > 0.009) zoom = 15;
  else if (spanDeg > 0.004) zoom = 16;

  const qrParam = qrPts.slice(0, maxPts).map((p) => `${p.lat.toFixed(6)},${p.lng.toFixed(6)}`).join(';');
  const capParam = scanPts.slice(0, maxPts).map((p) => `${p.lat.toFixed(6)},${p.lng.toFixed(6)},${Math.round(p.drift ?? 0)},${p.qrIdx},${p.color.replace('#', '')}`).join(';');
  const trailParam = trails.length > 0 ? '&trail=' + encodeURIComponent(trails.map((t) => `${t.color.replace('#', '')}:${t.pts.map((p) => `${p.lat.toFixed(5)},${p.lng.toFixed(5)}`).join(';')}`).join('|')) : '';
  return { url: `${apiOrigin}/api/v1/public/route-map.svg?qr=${encodeURIComponent(qrParam)}&cap=${encodeURIComponent(capParam)}&z=${zoom}${trailParam}`, centerLat, centerLng };
}

function buildSingleRouteSectionHtml(
  routeIndex: number,
  routeName: string,
  checkpoints: any[],
  scans: any[],
  cpById: Map<string, any>,
  guardById: Map<string, any>,
  apiOrigin = 'https://rakshak-api.spandangrasim.workers.dev',
  guardOrder: string[] = [],
  trails: { color: string; pts: { lat: number; lng: number }[] }[] = [], // PHASE24_TRAIL
  opts?: { heading: string; caption: string; src?: string } // PHASE33_MAPS: map of ONE run (src = address of its saved map)
): string {
  const { qrPts, scanPts, sortedScans } = routeMapPoints(checkpoints, scans, (sc) => reportGuardColor(guardOrder, sc.guard_id));
  let mapImgHtml = '';
  let gmapsRouteUrl = 'https://www.google.com/maps';

  if (qrPts.length + scanPts.length + trails.length > 0) {
    const m = routeMapUrl(qrPts, scanPts, trails, opts ? 60 : 30, apiOrigin);
    gmapsRouteUrl = `https://www.google.com/maps/search/?api=1&query=${m.centerLat.toFixed(6)},${m.centerLng.toFixed(6)}`;
    mapImgHtml = `<img src="${opts?.src || m.url}" width="660" height="250" alt="Route Map - ${esc(routeName)}" style="width:100%;max-width:660px;height:auto;border-radius:8px;border:1px solid #cbd5e1;display:block;margin:0 auto;" />`;
  }

  // Build route-wise checkpoint photos (1. Guard Selfie + 2. Location Proof)
  const photoItems = sortedScans
    .filter((s) => s.selfie_url || s.location_photo_url || s.photo_url)
    .slice(0, opts ? 4 : 12)
    .map((s, idx) => {
      const cp = cpById.get(String(s.checkpoint_id));
      const g = guardById.get(String(s.guard_id));
      return {
        label: `#${idx + 1} ${cp?.name || 'Checkpoint'} (${g?.full_name || 'Guard'})`,
        img1: s.selfie_url || s.photo_url || '',
        img1Label: '1. Guard Selfie',
        img2: s.location_photo_url || s.photo_url || '',
        img2Label: '2. Location Proof',
      };
    });

  const encodedPhotos = JSON.stringify(photoItems).replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

  const htmlPhotoCards = photoItems.length > 0 ? `
    <div data-html-only="1" style="margin-top:10px;display:grid;grid-template-columns:repeat(3,1fr);gap:8px;text-align:left;">
      ${photoItems.map((p) => `
        <div style="background:#fff;border:1px solid #cbd5e1;border-radius:8px;padding:6px;">
          <div style="font-size:10px;font-weight:700;color:#0f172a;margin-bottom:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;">${esc(p.label)}</div>
          <div style="display:flex;gap:6px;">
            <div style="flex:1;text-align:center;">
              ${p.img1 ? `<img src="${esc(p.img1)}" style="width:100%;height:56px;object-fit:cover;border-radius:4px;" />` : ''}
              <div style="font-size:9px;color:#2563eb;font-weight:700;">1. Guard Selfie</div>
            </div>
            <div style="flex:1;text-align:center;">
              ${p.img2 ? `<img src="${esc(p.img2)}" style="width:100%;height:56px;object-fit:cover;border-radius:4px;" />` : ''}
              <div style="font-size:9px;color:#059669;font-weight:700;">2. Location Proof</div>
            </div>
          </div>
        </div>
      `).join('')}
    </div><!--end-html-only-->
    <div data-pdf-photos="${encodedPhotos}" data-variant="checkpoint"></div>
  ` : '<p style="font-size:11px;color:#64748b;">No checkpoint photos captured for this route in the selected window.</p>';

  return `
    <h3 style="margin:18px 0 8px;font-size:13px;color:#0f172a;">${opts ? esc(opts.heading) : `Route #${routeIndex}: ${esc(routeName)} — GPS Map &amp; Checkpoint Visual Proofs`}</h3>
    <p style="margin:0 0 8px;font-size:11px;color:#475569;">${opts ? esc(opts.caption) : `Expected Checkpoints: ${qrPts.length}  |  Guard Captures: ${scanPts.length}`}  |  <a href="${gmapsRouteUrl}" target="_blank">Open Pins in Google Maps</a>${!opts && trails.length > 0 ? '  |  Line = path walked by the guard (green dot = start, red dot = end)' + (trails.some((t) => t.color === 'gap') ? ', dotted = no GPS signal for more than 5 minutes' : '') : ''}</p>
    ${mapImgHtml}
    ${htmlPhotoCards}
  `;
}

function buildStaticRouteMapSvg(
  checkpoints: any[],
  scans: any[],
  rounds: any[] = [],
  sessions: any[] = [],
  cpById: Map<string, any> = new Map(),
  guardById: Map<string, any> = new Map(),
  apiOrigin = 'https://rakshak-api.spandangrasim.workers.dev',
  trails: { color: string; pts: { lat: number; lng: number }[] }[] = [] // PHASE24_TRAIL
): string {
  // strictly build separate maps in the exact order of routes shown in Shift & Patrol Execution Summary
  const orderedRouteIds: string[] = [];
  for (const s of sessions) {
    const rid = String(s.round_id || '');
    if (rid && !orderedRouteIds.includes(rid)) orderedRouteIds.push(rid);
  }
  // Fallback if no sessions had round_id
  if (orderedRouteIds.length === 0) {
    for (const r of rounds) {
      const rid = String(r.id || '');
      if (rid && !orderedRouteIds.includes(rid)) orderedRouteIds.push(rid);
    }
  }

  const roundMap = new Map<string, any>(rounds.map((r) => [String(r.id), r]));
  const sections: string[] = [];

  orderedRouteIds.forEach((rId, idx) => {
    const rObj = roundMap.get(rId);
    const rName = rObj?.name || `Route #${idx + 1}`;
    // Strictly filter checkpoints belonging ONLY to this route_id
    const rCps = checkpoints.filter((c) => String(c.round_id) === rId);
    const rCpIds = new Set(rCps.map((c) => String(c.checkpoint_id)));
    // Strictly filter scans belonging to this route's sessions or checkpoints
    const rSessionIds = new Set(sessions.filter((s) => String(s.round_id) === rId).map((s) => String(s.id)));
    const rScans = scans.filter((sc) =>
      String(sc.round_id) === rId ||
      (sc.session_id && rSessionIds.has(String(sc.session_id))) ||
      (!sc.round_id && rCpIds.has(String(sc.checkpoint_id)))
    );

    if (rCps.length > 0 || rScans.length > 0) {
      sections.push(buildSingleRouteSectionHtml(idx + 1, rName, rCps, rScans, cpById, guardById, apiOrigin, reportGuardOrder(sessions, scans), trails));
    }
  });

  if (sections.length > 0) return sections.join('\n');
  return '<p style="font-size:11px;color:#64748b;">No route GPS coordinates recorded in this window.</p>';
}
// PHASE11_DAILY_WINDOW
/** The period a SCHEDULED report covers, counted back from its send time (site time zone).
 *  Send 09:00 -> 09:00 yesterday .. 08:59:59 today.  Send 14:00 -> 14:00 yesterday .. 13:59:59 today.
 *  Weekly counts back 7 days and monthly 30 days from the same moment. Start is included, end is the last millisecond before the send time. */
function scheduledReportWindow(env: Bindings, sendTime: string, kind: ReportCategory, nowMs: number): { startMs: number; endMs: number; label: string } {
  const [h, m] = String(sendTime || '20:00').split(':').map((n) => parseInt(n, 10) || 0)
  const off = siteOffsetMinutes(env) * MIN_MS
  const dayStartLocal = Math.floor((nowMs + off) / 86400000) * 86400000
  const targetMs = dayStartLocal + (h * 60 + m) * MIN_MS - off
  const days = kind === 'weekly' ? 7 : kind === 'monthly' ? 30 : 1
  const startMs = targetMs - days * 86400000
  const endMs = targetMs - 1
  const mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']
  const two = (n: number) => String(n).padStart(2, '0')
  const fmt = (ms: number) => { const d = new Date(ms + off); return `${two(d.getUTCDate())} ${mon[d.getUTCMonth()]} ${two(d.getUTCHours())}:${two(d.getUTCMinutes())}` }
  return { startMs, endMs, label: `${fmt(startMs)} to ${fmt(endMs)}` }
}

// PHASE23_CUTOFF
/** The period a MANUAL Daily / Incident report covers, counted from the Daily Digest Cutoff (site time zone), exactly like the scheduled email.
 *  Date D chosen: (D-1) at cutoff .. D at cutoff minus 1 ms.  Range From..To: (From-1) at cutoff .. To at cutoff minus 1 ms.
 *  No date: the latest finished cutoff period. */
function cutoffWindowForDates(env: Bindings, sendTime: string, dateFrom: string | undefined, dateTo: string | undefined, nowMs: number): { startMs: number; endMs: number; label: string } {
  const [h, m] = String(sendTime || '20:00').split(':').map((n) => parseInt(n, 10) || 0)
  const off = siteOffsetMinutes(env) * MIN_MS
  const cut = (h * 60 + m) * MIN_MS
  const dayMs = (d: string | undefined) => (d ? new Date(`${String(d).slice(0, 10)}T00:00:00.000Z`).getTime() : NaN)
  let from = dayMs(dateFrom)
  let to = dayMs(dateTo)
  if (Number.isNaN(from) && Number.isNaN(to)) {
    const todayLocal = Math.floor((nowMs + off) / 86400000) * 86400000
    to = (nowMs + off) >= todayLocal + cut ? todayLocal : todayLocal - 86400000
    from = to
  } else if (Number.isNaN(from)) { from = to }
  else if (Number.isNaN(to)) { to = from }
  if (to < from) { const x = from; from = to; to = x }
  const startMs = from - 86400000 + cut - off
  let endMs = to + cut - off - 1
  const mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']
  const two = (n: number) => String(n).padStart(2, '0')
  const fmt = (ms: number) => { const d = new Date(ms + off); return `${two(d.getUTCDate())} ${mon[d.getUTCMonth()]} ${two(d.getUTCHours())}:${two(d.getUTCMinutes())}` }
  let label = `${fmt(startMs)} to ${fmt(endMs)}`
  if (endMs > nowMs) { endMs = nowMs; label += ' (so far)' }
  return { startMs, endMs, label }
}

async function generateTypedReport(
  supabase: any,
  env: Bindings,
  tenantId: string,
  tenantName: string,
  reportType: ReportCategory,
  customStartMs?: number,
  customEndMs?: number,
  shiftLabel?: string,
  filterGuardId?: string,
  windowLabel?: string
) {
  const nowMs = customEndMs || Date.now();
  const last24hMs = nowMs - 24 * 60 * 60 * 1000;
  let startMs = customStartMs ?? (reportType === 'daily' ? last24hMs : last24hMs);
  if (!customStartMs) {
    if (reportType === 'weekly') startMs = nowMs - 7 * 86400000;
    else if (reportType === 'monthly') startMs = nowMs - 30 * 86400000;
  }

  const startISO = new Date(startMs).toISOString();
  const endISO = new Date(nowMs).toISOString();
  const dateLabel = windowLabel || `${localDate(env, startMs)}${localDate(env, startMs) !== localDate(env, nowMs) ? ' to ' + localDate(env, nowMs) : ''}`;

  // PHASE22_INCIDENT: the Daily Consolidated Report does not carry incidents (they have their own report) - less to load and build
  const skipIncidents = reportType === 'daily' || reportType === 'individual';
  const [guardsRes, roundsRes, cpsRes, sessionsRes, scansRes, incRes, plantsRes] = await Promise.all([
    supabase.from('guards').select('*').eq('tenant_id', tenantId),
    supabase.from('rounds').select('id, name').eq('tenant_id', tenantId),
    supabase.from('checkpoints').select('checkpoint_id, round_id, name, lat, lng, sequence_order').eq('tenant_id', tenantId).order('sequence_order', { ascending: true }),
    supabase.from('patrol_sessions').select('id, guard_id, round_id, status, completed_route, start_time, end_time, paused_seconds, ended_reason, ended_note')
      .eq('tenant_id', tenantId)
      .in('status', ['ACTIVE', 'PAUSED', 'COMPLETED', 'ENDED', 'ENDED_EARLY'])
      .gte('start_time', startISO).lte('start_time', endISO)
      .order('start_time', { ascending: false }).limit(2000),
    loadAllRows((a, b) => supabase.from('scans').select('*')
      .eq('tenant_id', tenantId).gte('scan_time', startISO).lte('scan_time', endISO).order('scan_time', { ascending: false }).order('checkpoint_id').range(a, b), 10)
      .then((data) => ({ data, error: null as any }), (error) => ({ data: null as any, error })), // PHASE33_MAPS: more than 1000 scans were cut off before
    skipIncidents ? Promise.resolve({ data: [] } as any) : supabase.from('incidents').select('*')
      .eq('tenant_id', tenantId).gte('reported_at', startISO).lte('reported_at', endISO).order('reported_at', { ascending: false }).limit(1000), // PHASE23_CUTOFF: lte = last millisecond included
    reportType === 'incident' ? supabase.from('plants').select('id, name, plant_code').eq('tenant_id', tenantId) : Promise.resolve({ data: [] } as any),
  ]);

  const allGuards: any[] = guardsRes.data || [];
  const rounds: any[] = roundsRes.data || [];
  const checkpoints: any[] = cpsRes.data || [];
  let sessions: any[] = sessionsRes.data || [];
  let scans: any[] = scansRes.data || [];
  let incidents: any[] = incRes.data || [];
  // PHASE22_INCIDENT: plant code + name for the incident report (falls back to the plant name when there is no code)
  const plantRows: any[] = (plantsRes && (plantsRes as any).data) || [];
  const plantInfo = (i: any): { code: string; name: string } => {
    const hit = plantRows.find((p) => String(p.id) === String(i.plant_id || ''))
      || plantRows.find((p) => String(p.name || '').trim().toLowerCase() === String(i.plant_name || '').trim().toLowerCase());
    return { code: String(hit?.plant_code || '').trim(), name: String(hit?.name || i.plant_name || '').trim() };
  };
  const plantText = (i: any) => { const p = plantInfo(i); return p.name || p.code || '—'; }; // PHASE24_OBS: plant name only (code only if there is no name)

  if (filterGuardId) {
    sessions = sessions.filter((s) => String(s.guard_id) === String(filterGuardId));
    scans = scans.filter((s) => String(s.guard_id) === String(filterGuardId));
    incidents = incidents.filter((i) => String(i.guard_id) === String(filterGuardId));
  }

  const guardById = new Map<string, any>(allGuards.map((g) => [String(g.guard_id), g]));
  const roundById = new Map<string, any>(rounds.map((r) => [String(r.id), r]));
  const cpById = new Map<string, any>(checkpoints.map((c) => [String(c.checkpoint_id), c]));

  const TITLES: Record<ReportCategory, string> = {
    route_completion: 'Route Completion & Guard-Isolated Incident Report',
    individual: 'Daily Consolidated Report',
    shift: `Shift-Wise Patrol & Route Map Report${shiftLabel ? ' (' + shiftLabel + ')' : ''}`,
    daily: 'Daily Consolidated Report',
    weekly: 'Weekly Executive Security & Compliance Summary',
    monthly: 'Monthly Security Operations & Audit Report',
    incident: 'Security and Safety Observations Report', // PHASE24_OBS
  };

  const cellHead = 'padding:9px 11px;background:#f8fafc;font-size:11px;font-weight:700;color:#475569;text-transform:uppercase;border-bottom:1px solid #e2e8f0;text-align:left;';
  const cellRow = 'padding:9px 11px;font-size:12px;color:#1e293b;border-bottom:1px solid #f1f5f9;vertical-align:middle;';

  const guardStats = allGuards.map((g) => {
    const gId = String(g.guard_id);
    const gSessions = sessions.filter((s) => String(s.guard_id) === gId);
    const gScans = scans.filter((s) => String(s.guard_id) === gId);
    const gInc = incidents.filter((i) => String(i.guard_id) === gId);
    const completed = gSessions.filter((s) => s.completed_route || s.status === 'COMPLETED').length;
    const verified = gScans.filter((s) => isReportScanVerified(s)).length;
    const avgDrift = gScans.length > 0
      ? (gScans.reduce((acc, x) => acc + (Number(x.distance_meters) || 0), 0) / gScans.length).toFixed(1)
      : '0.0';
    return {
      guardId: gId,
      name: g.full_name,
      code: g.employee_code || '—',
      phone: g.phone || '—',
      runsTotal: gSessions.length,
      runsCompleted: completed,
      scansTotal: gScans.length,
      scansVerified: verified,
      avgDriftM: avgDrift,
      incidentsCount: gInc.length,
    };
  }).filter((gs) => filterGuardId ? gs.guardId === String(filterGuardId) : (gs.runsTotal > 0 || gs.scansTotal > 0 || gs.incidentsCount > 0));

  // Build separate Route Maps & Checkpoint Photos in exact sequence of routes in Shift & Patrol Execution Summary
  // PHASE33_MAPS: Daily = one map per run (built below); Weekly / Monthly = tables only; the other reports as before
  const runMapsReport = reportType === 'daily' || reportType === 'individual';
  const savedMaps: Record<string, PdfMap> = {};
  let routeSectionsHtml = runMapsReport ? '' : reportType === 'weekly' || reportType === 'monthly'
    ? '<p style="font-size:11px;color:#64748b;">Route maps are in the Daily Consolidated Report.</p>'
    : buildStaticRouteMapSvg(checkpoints, scans, rounds, sessions, cpById, guardById);

  // Build Incident Evidence Photos block for incidents listed in Incidents & Exceptions Reported table
  const incidentPhotoItems = incidents
    .filter((i) => i.photo_url)
    .map((i) => ({
      label: `${i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : 'Incident'}: ${i.title || 'Evidence'}`,
      img1: i.photo_url,
      img1Label: `Evidence (${i.priority || 'P3'})`,
    }));

  const incidentPhotosHtml = incidentPhotoItems.length > 0 ? `
    <h3 style="margin:16px 0 8px;font-size:13px;color:#9a3412;">Incident Evidence Photographs (${incidentPhotoItems.length})</h3>
    <div data-html-only="1" style="display:grid;grid-template-columns:repeat(3,1fr);gap:8px;">
      ${incidentPhotoItems.map((p) => `
        <div style="border:1px solid #fed7aa;border-radius:8px;padding:6px;background:#fff7ed;">
          <div style="font-size:10px;font-weight:700;color:#9a3412;margin-bottom:4px;">${esc(p.label)}</div>
          <img src="${esc(p.img1)}" style="width:100%;height:80px;object-fit:cover;border-radius:4px;" />
        </div>
      `).join('')}
    </div><!--end-html-only-->
    <div data-pdf-photos="${JSON.stringify(incidentPhotoItems).replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;')}" data-variant="incident"></div>
  ` : '';

  const formatSessionStatus = (s: any) => {
    if (s.completed_route || s.status === 'COMPLETED') return 'COMPLETED';
    return String(s.status || 'ACTIVE').toUpperCase();
  };

  // PHASE17_REPORTS: Daily Consolidated Report
  const summaryTables: { title: string; headers: string[]; rows: (string | number)[][] }[] = [];
  let summaryHtml = '';
  if (reportType === 'individual' || reportType === 'daily') {
    for (const result of [guardsRes, roundsRes, cpsRes, sessionsRes, scansRes, incRes]) {
      if (result.error) throw new Error('Unable to load patrol summary data');
    }
    const guardOrder = reportGuardOrder(sessions, scans);
    const gName = (id: any) => guardById.get(String(id))?.full_name || 'Guard';
    const dayHM = (ms: number, refMs: number) => (localDate(env, ms) === localDate(env, refMs) ? '' : localDate(env, ms).slice(5) + ' ') + localHM(env, ms);
    const runs = sessions.slice().sort((a: any, b: any) => Date.parse(a.start_time) - Date.parse(b.start_time)).map((run: any) => {
      const cps = checkpoints.filter((cp: any) => String(cp.round_id) === String(run.round_id));
      return { run, cps, expected: new Set(cps.map((cp: any) => String(cp.checkpoint_id))), scans: [] as any[] };
    });
    for (const scan of scans) {
      const time = Date.parse(scan.scan_time);
      const candidates = runs.filter((r: any) => String(r.run.guard_id) === String(scan.guard_id) && r.expected.has(String(scan.checkpoint_id)) && (scan.session_id ? String(scan.session_id) === String(r.run.id) : time >= Date.parse(r.run.start_time) - 120000 && time <= (r.run.end_time ? Date.parse(r.run.end_time) : nowMs)));
      if (candidates.length >= 1) candidates[candidates.length - 1].scans.push(scan);
    }
    // PHASE19_HANDOVER_REPORT: a handed-over route is ONE unit (A + B) with the combined scans
    const runById = new Map<string, any>(runs.map((r: any) => [String(r.run.id), r]));
    const units: any[] = reportHandoverGroups(sessions, gName).map((g: any[]) => {
      const ps = g.map((x: any) => runById.get(String(x.id))).filter(Boolean);
      if (ps.length <= 1) return ps[0];
      const head = ps[0], tail = ps[ps.length - 1];
      return { run: { ...tail.run, start_time: head.run.start_time, guard_id: head.run.guard_id }, cps: head.cps, expected: head.expected, scans: ps.flatMap((x: any) => x.scans), parts: ps.map((x: any) => x.run) };
    }).filter(Boolean);
    const info = units.map((r: any) => {
      const sorted = r.scans.slice().sort((a: any, b: any) => Date.parse(a.scan_time) - Date.parse(b.scan_time));
      const best = new Map<string, { sc: any; cls: ReturnType<typeof classifyReportScan> }>();
      for (const sc of sorted) {
        const id = String(sc.checkpoint_id); const cls = classifyReportScan(sc, cpById.get(id));
        const cur = best.get(id);
        if (!cur || (!cur.cls.verified && cls.verified)) best.set(id, { sc, cls });
      }
      const verifiedIds = new Set([...best.entries()].filter(([, v]) => v.cls.verified).map(([k]) => k));
      const farNames = r.cps.filter((cp: any) => best.get(String(cp.checkpoint_id))?.cls.verified && best.get(String(cp.checkpoint_id))?.cls.far).map((cp: any) => cp.name);
      const missedNames = r.cps.filter((cp: any) => !verifiedIds.has(String(cp.checkpoint_id))).map((cp: any) => cp.name);
      const status = reportStatusInfo(formatSessionStatus(r.run), r.expected.size, verifiedIds.size, farNames.length);
      const first = sorted[0], last = sorted[sorted.length - 1];
      const startMs = Date.parse(r.run.start_time), endMs = r.run.end_time ? Date.parse(r.run.end_time) : null;
      let remarks = '—';
      if (status.kind === 'early') remarks = `${reportEndReasonText(r.run)} · ${verifiedIds.size}/${r.expected.size} stops done`;
      else if (status.kind === 'open') remarks = `Still open · ${verifiedIds.size}/${r.expected.size} stops done`;
      else if (farNames.length > 0) remarks = `${farNames.length} stop(s) scanned more than ${REPORT_GEOFENCE_M} m from the QR point: ${farNames.join(', ')}`;
      else if (missedNames.length > 0) remarks = `Not scanned: ${missedNames.join(', ')}`;
      if (r.parts) {
        const wr = reportWorkRows(r.parts, r.scans, cpById, r.expected.size, gName, nowMs, (ms: number) => localHM(env, ms));
        remarks = `Handed over: ${wr.map((w: any) => `${w.name} ${w.stops}`).join(' + ')} stops` + (remarks !== '—' ? ' · ' + remarks : '');
      }
      return {
        r, status, verified: verifiedIds.size, far: farNames.length, missed: missedNames.length, expected: r.expected.size, remarks,
        guard: r.parts ? [...new Set(r.parts.map((p: any) => gName(p.guard_id)))].join(' + ') : gName(r.run.guard_id), route: roundById.get(String(r.run.round_id))?.name || 'Patrol Route',
        color: reportGuardColor(guardOrder, r.run.guard_id),
        span: `${dayHM(startMs, startMs)} – ${endMs ? dayHM(endMs, startMs) : 'open'}`,
        loc: first ? `${cpById.get(String(first.checkpoint_id))?.name || '—'} to ${cpById.get(String(last.checkpoint_id))?.name || '—'}` : 'No scans',
      };
    });
    const expectedTotal = info.reduce((n: number, x: any) => n + x.expected, 0);
    const verifiedTotal = info.reduce((n: number, x: any) => n + x.verified, 0);
    const pct = (v: number, e: number) => (e ? `${(100 * v / e).toFixed(1)}%` : 'N/A');
    const nDone = info.filter((x: any) => x.status.kind === 'done').length;
    const nReview = info.filter((x: any) => x.status.kind === 'review').length;
    const nEarly = info.filter((x: any) => x.status.kind === 'early').length;
    const nOpen = info.filter((x: any) => x.status.kind === 'open').length;
    const th = (t: string) => `<th style="${cellHead}">${esc(t)}</th>`;
    const td = (t: any, extra = '', attrs = '') => `<td ${attrs} style="${cellRow}${extra}">${esc(t)}</td>`;
    const colorCell = (label: string, bg: string, fg: string) => `<td data-bg="${bg}" data-fg="${fg}" style="${cellRow}background:${bg};color:${fg};font-weight:700;">${esc(label)}</td>`;
    const markCell = (m: 'ok' | 'warn' | 'no', bg?: string) => `<td data-mark="${m}"${bg ? ` data-bg="${bg}"` : ''} style="${cellRow}${bg ? 'background:' + bg + ';' : ''}font-weight:700;">${reportMarkText(m)}</td>`;

    summaryTables.push({ title: 'Executive Summary', headers: ['Total Runs', 'Completed', 'Completed (GPS review)', 'Ended Early', 'In Progress', 'Expected CP', 'Verified CP', 'Missed CP', 'Verification %'], rows: [[info.length, nDone, nReview, nEarly, nOpen, expectedTotal, verifiedTotal, expectedTotal - verifiedTotal, pct(verifiedTotal, expectedTotal)]] });
    summaryTables.push({ title: 'Route Compliance & Completion', headers: ['Guard', 'Route', 'Start - End', 'Start / End Location', 'Expected', 'Verified', 'Status', 'Compliance %', 'Remarks'], rows: info.map((x: any) => [x.guard, x.route, x.span, x.loc, x.expected, x.verified, x.status.label, pct(x.verified, x.expected), x.remarks]) });

    summaryHtml += `<h3 style="font-size:14px;color:#23399d;">1. Executive Summary</h3><table style="width:100%;border-collapse:collapse;margin-bottom:16px;"><thead><tr>${['Total Runs', 'Completed', 'GPS Review', 'Ended Early', 'In Progress', 'Expected CP', 'Verified CP', 'Missed CP', 'Verified %'].map(th).join('')}</tr></thead><tbody><tr>${[info.length, nDone, nReview, nEarly, nOpen, expectedTotal, verifiedTotal, expectedTotal - verifiedTotal, pct(verifiedTotal, expectedTotal)].map((v) => td(v)).join('')}</tr></tbody></table>`;
    summaryHtml += `<p style="font-size:11px;color:#475569;margin:0 0 8px;">Status colours: green = completed, yellow = completed but needs a look (a stop scanned more than ${REPORT_GEOFENCE_M} m from its QR point, or a stop missed), red = ended early, blue = still running. Each guard has one colour.</p>`;
    summaryHtml += `<h3 style="font-size:14px;color:#23399d;">2. Route Compliance &amp; Completion</h3><table style="width:100%;border-collapse:collapse;margin-bottom:16px;"><thead><tr>${['Guard', 'Route', 'Start – End', 'Start / End location', 'Expected CP', 'Verified CP', 'Status', 'Comp. %', 'Remarks'].map(th).join('')}</tr></thead><tbody>${info.map((x: any) => `<tr><td data-dot="${x.color}" style="${cellRow}border-left:4px solid ${x.color};font-weight:700;">${esc(x.guard)}</td>${td(x.route)}${td(x.span)}${td(x.loc)}${td(x.expected)}${td(x.verified)}${colorCell(x.status.label, x.status.bg, x.status.fg)}<td data-bar="${x.expected ? Math.round(100 * x.verified / x.expected) : 0}" data-barcolor="${REPORT_BAR_COLORS[x.status.kind]}" style="${cellRow}">${x.expected ? Math.round(100 * x.verified / x.expected) : 0}%${reportBarHtml(x.expected ? 100 * x.verified / x.expected : 0, REPORT_BAR_COLORS[x.status.kind])}</td>${td(x.remarks, 'font-size:11px;')}</tr>`).join('')}</tbody></table>`;

    // PHASE19_HANDOVER_REPORT: who did how much on each handed-over route
    const chainUnits = info.filter((x: any) => x.r.parts);
    if (chainUnits.length > 0) {
      const wFlat: (string | number)[][] = [];
      summaryHtml += `<h3 style="font-size:14px;color:#23399d;">3. Work by Guard (handed-over routes)</h3>`;
      for (const x of chainUnits) {
        const wr = reportWorkRows(x.r.parts, x.r.scans, cpById, x.expected, gName, nowMs, (ms: number) => localHM(env, ms));
        summaryHtml += `<p style="font-size:12px;font-weight:700;color:#0f172a;margin:6px 0 4px;">${esc(x.route)}</p>` + reportWorkTableHtml(wr, x.expected, guardOrder, cellHead, cellRow);
        for (const w of wr) wFlat.push([x.route, w.name, w.window, w.stops, x.expected, `${Math.round(w.share)}%`, w.note]);
      }
      summaryTables.push({ title: 'Work by Guard', headers: ['Route', 'Guard', 'On route', 'Stops done', 'Route stops', 'Share', 'Handover'], rows: wFlat });
    }

    // one table per route: every scan in time order, then the stops nobody scanned
    const routeIds: string[] = [];
    for (const x of info) { const id = String(x.r.run.round_id); if (!routeIds.includes(id)) routeIds.push(id); }
    const flat: (string | number)[][] = [];
    routeIds.forEach((rid, ri) => {
      const rName = roundById.get(rid)?.name || 'Patrol Route';
      const rCps = checkpoints.filter((cp: any) => String(cp.round_id) === rid);
      const rRuns = info.filter((x: any) => String(x.r.run.round_id) === rid);
      const rScans = rRuns.flatMap((x: any) => x.r.scans).sort((a: any, b: any) => Date.parse(a.scan_time) - Date.parse(b.scan_time));
      const seenOk = new Set<string>();
      const rows: string[] = [];
      rScans.forEach((sc: any, i: number) => {
        const cp = cpById.get(String(sc.checkpoint_id)); const cls = classifyReportScan(sc, cp);
        if (cls.verified) seenOk.add(String(sc.checkpoint_id));
        const m: 'ok' | 'warn' | 'no' = !cls.verified ? 'no' : cls.far ? 'warn' : 'ok';
        const bg = m === 'warn' ? '#fef9c3' : m === 'no' ? '#fee2e2' : undefined;
        const t = Date.parse(sc.scan_time); const col = reportGuardColor(guardOrder, sc.guard_id);
        const driftTxt = cls.drift != null ? `${cls.drift.toFixed(1)} m${cls.far ? ' (over ' + REPORT_GEOFENCE_M + ' m)' : ''}` : 'No GPS';
        rows.push(`<tr${bg ? ` data-bg="${bg}"` : ''}>${td(i + 1)}${td((cp?.name || sc.checkpoint_id) + reportManualTag(sc), 'font-weight:700;')}${markCell(m, bg)}${td(dayHM(t, Date.parse(startISO)))}<td data-dot="${col}" style="${cellRow}">${esc(gName(sc.guard_id))}</td>${td(driftTxt)}</tr>`);
        flat.push([rName, (cp?.name || String(sc.checkpoint_id)) + reportManualTag(sc), cls.verified ? (cls.far ? 'Yes (over 50 m)' : 'Yes') : 'No', new Date(t).toISOString(), gName(sc.guard_id), cls.drift != null ? Number(cls.drift.toFixed(1)) : '']);
      });
      for (const cp of rCps) {
        if (seenOk.has(String(cp.checkpoint_id))) continue;
        rows.push(`<tr data-bg="#fee2e2">${td(rows.length + 1)}${td(cp.name, 'font-weight:700;')}${markCell('no', '#fee2e2')}${td('Missed: no scan in this period')}${td('—')}${td('—')}</tr>`);
        flat.push([rName, cp.name, 'No (missed)', '', '', '']);
      }
      summaryHtml += `<h3 style="font-size:14px;color:#23399d;">${3 + ri + (chainUnits.length > 0 ? 1 : 0)}. Route-wise Scan Status: ${esc(rName)}</h3><table style="width:100%;border-collapse:collapse;margin-bottom:16px;"><thead><tr>${['#', 'Checkpoint', 'Verified', 'Scan time', 'Scanned by', 'Drift'].map(th).join('')}</tr></thead><tbody>${rows.join('')}</tbody></table>`;
    });
    // PHASE33_MAPS: one map per run. Finished runs use their saved map; only a run without a usable saved map is drawn new.
    const numbered = routeIds.flatMap((rid) => { const l = runs.filter((r: any) => String(r.run.round_id) === rid); return l.map((r: any, i: number) => ({ r, no: i + 1, of: l.length, route: roundById.get(rid)?.name || 'Patrol Route' })); });
    const allMapped = numbered.filter((x) => x.r.scans.length > 0);
    const mapped = allMapped.slice(0, MAX_RUN_MAPS);
    const colorOfRun = (x: any) => reportGuardColor(guardOrder, x.r.run.guard_id);
    const savedOf = await loadSavedRunMaps(env, tenantId, mapped.map((x) => ({ id: String(x.r.run.id), round: String(x.r.run.round_id), guard: String(x.r.run.guard_id), scans: x.r.scans.length, color: colorOfRun(x) })));
    const toBuild = mapped.filter((x) => !savedOf.has(String(x.r.run.id)));
    let crumbs: any[] = [];
    try { crumbs = await loadRunCrumbs(supabase, toBuild.map((x) => String(x.r.run.id)), 3); } catch (e) { console.error('walked line not loaded', e); }
    routeSectionsHtml = mapped.map((x) => {
      const run = x.r.run, sm = savedOf.get(String(run.id)), startMs = Date.parse(run.start_time);
      if (sm) savedMaps[sm.src] = sm.map;
      const note = String(run.ended_note || '').trim();
      const state = run.completed_route || run.status === 'COMPLETED' ? 'Completed' : /^Handed over to /.test(note) ? note
        : run.status === 'ENDED_EARLY' ? `Ended early: ${REASON_LABEL[run.ended_reason] || 'Other'}` : run.status === 'PAUSED' ? 'Paused' : run.end_time ? 'Closed' : 'In progress';
      const stops = new Set(x.r.scans.map((sc: any) => String(sc.checkpoint_id))).size;
      const trails = sm ? [] : trailOfRun(crumbs, String(run.id), colorOfRun(x));
      return buildSingleRouteSectionHtml(0, x.route, x.r.cps, x.r.scans, cpById, guardById, undefined, guardOrder, trails, {
        heading: `${x.route}: run ${x.no} of ${x.of} - ${gName(run.guard_id)}`,
        caption: `${dayHM(startMs, Date.parse(startISO))} - ${run.end_time ? dayHM(Date.parse(run.end_time), Date.parse(startISO)) : 'open'}  |  ${stops} of ${x.r.expected.size} stops  |  ${state}`,
        src: sm?.src,
      });
    }).join('\n');
    if (mapped.length > 0) routeSectionsHtml = `<p style="font-size:11px;color:#475569;">Maps: one map per run, in the colour of the guard. The line is the path the guard walked (green dot = start, red dot = end); dotted = no GPS signal for more than 5 minutes.</p>` + routeSectionsHtml;
    if (allMapped.length > mapped.length) routeSectionsHtml += `<p style="font-size:11px;color:#64748b;">Maps of the first ${mapped.length} runs are shown (${allMapped.length} runs had scans). All runs are in the table above.</p>`;
    const noScan = numbered.filter((x) => x.r.scans.length === 0).map((x) => `${x.route} (${gName(x.r.run.guard_id)}, ${dayHM(Date.parse(x.r.run.start_time), Date.parse(startISO))})`);
    const notStarted = rounds.filter((r: any) => !routeIds.includes(String(r.id))).map((r: any) => String(r.name));
    if (noScan.length > 0) routeSectionsHtml += `<p style="font-size:12px;color:#475569;">Started without any scan, so no map: ${esc(noScan.join('; '))}</p>`;
    if (notStarted.length > 0) routeSectionsHtml += `<p style="font-size:12px;color:#475569;">Not started in this period: ${esc(notStarted.join(', '))}</p>`;
    summaryTables.push({ title: 'Route-wise Scan Status', headers: ['Route', 'Checkpoint', 'Verified', 'Scan Time (UTC)', 'Scanned By', 'Drift (m)'], rows: flat });
  }

  let sectionHtml = '';
  if (reportType === 'incident') {
    sectionHtml = `
      <h3 style="margin:0 0 10px;font-size:14px;color:#0f172a;">Security and Safety Observations (${incidents.length})</h3><!-- PHASE24B_HEADING -->
      <table style="width:100%;border-collapse:collapse;border:1px solid #fed7aa;">
        <thead><tr>
          <th style="${cellHead}">Case #</th>
          <th style="${cellHead}">Time</th>
          <th style="${cellHead}">Plant</th>
          <th style="${cellHead}">Title &amp; Details</th>
          <th style="${cellHead}">Reported By</th>
        </tr></thead>
        <tbody>
          ${incidents.length === 0 ? `<tr><td colspan="5" style="${cellRow}text-align:center;color:#16a34a;font-weight:600;">No incidents reported during this period.</td></tr>` : incidents.map((i) => `
            <tr>
              <td style="${cellRow}font-family:monospace;font-weight:700;color:#c2410c;">${i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—'}</td>
              <td style="${cellRow}font-size:11px;">${i.reported_at ? esc(localHM(env, new Date(i.reported_at).getTime())) : '—'}</td>
              <td style="${cellRow}"><strong>${esc(plantText(i))}</strong></td>
              <td style="${cellRow}"><strong>${esc(i.title || 'Incident')}</strong><div style="font-size:11px;color:#64748b;">${esc(incidentText(i.description).description)}</div>${incidentText(i.description).location !== 'Not recorded' ? `<div style="font-size:11px;color:#475569;">Location: ${esc(incidentText(i.description).location)}</div>` : ''}</td>
              <td style="${cellRow}">${esc(guardById.get(String(i.guard_id))?.full_name || 'Field Guard')}</td>
            </tr>`).join('')}
        </tbody>
      </table>
      ${incidentPhotosHtml}
    `;
  } else {
    // 1. Shift & Patrol Execution Summary (COMPLETED, ENDED_EARLY, ACTIVE)
    // 2. Route-by-Route Maps & Route-Wise Checkpoint Photos (1st Route, 2nd Route, 3rd Route...)
    // 3. Incidents & Exceptions Reported Table + Incident Evidence Photos
    sectionHtml = `
      <h3 style="margin:0 0 10px;font-size:14px;color:#0f172a;">Shift &amp; Patrol Execution Summary</h3>
      <table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:18px;">
        <thead><tr>
          <th style="${cellHead}">Guard</th>
          <th style="${cellHead}">Route</th>
          <th style="${cellHead}">Start – End</th>
          <th style="${cellHead}">Status</th>
        </tr></thead>
        <tbody>
          ${sessions.length === 0 ? `<tr><td colspan="4" style="${cellRow}text-align:center;color:#64748b;">No patrol sessions logged in this window.</td></tr>` : sessions.slice(0, 80).map((s) => `
            <tr>
              <td style="${cellRow}font-weight:600;">${esc(guardById.get(String(s.guard_id))?.full_name || 'Guard')}</td>
              <td style="${cellRow}">${esc(roundById.get(String(s.round_id))?.name || 'Patrol Route')}</td>
              <td style="${cellRow}font-size:11px;">${s.start_time ? esc(localHM(env, new Date(s.start_time).getTime())) : '—'} – ${s.end_time ? esc(localHM(env, new Date(s.end_time).getTime())) : 'Active'}</td>
              <td style="${cellRow}">${formatSessionStatus(s)}</td>
            </tr>`).join('')}
        </tbody>
      </table>

      ${routeSectionsHtml}

      ${skipIncidents ? '<p style="margin:18px 0 0;font-size:12px;color:#64748b;">Incidents are not listed here. They are sent separately in the Security and Safety Observations Report.</p>' : `
      <h3 style="margin:20px 0 10px;font-size:14px;color:#0f172a;">Incidents &amp; Exceptions Reported (${incidents.length})</h3>
      <table style="width:100%;border-collapse:collapse;border:1px solid #fed7aa;">
        <thead><tr style="background:#fff7ed;">
          <th style="${cellHead}color:#9a3412;">Case #</th>
          <th style="${cellHead}color:#9a3412;">Time</th>
          <th style="${cellHead}color:#9a3412;">Priority</th>
          <th style="${cellHead}color:#9a3412;">Title &amp; Description</th>
          <th style="${cellHead}color:#9a3412;">Location / GPS</th>
          <th style="${cellHead}color:#9a3412;">Reported By</th>
          <th style="${cellHead}color:#9a3412;">Status</th>
        </tr></thead>
        <tbody>
          ${incidents.length === 0 ? `<tr><td colspan="7" style="${cellRow}text-align:center;color:#16a34a;font-weight:600;">No incidents reported during this period.</td></tr>` : incidents.map((i, idx) => `
            <tr>
              <td style="${cellRow}font-family:monospace;font-weight:700;color:#c2410c;">${i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—'}</td>
              <td style="${cellRow}font-size:11px;">${i.reported_at ? esc(localHM(env, new Date(i.reported_at).getTime())) : '—'}</td>
              <td style="${cellRow}"><strong>${esc(i.priority || 'P3')}</strong></td>
              <td style="${cellRow}"><strong>${esc(i.title || 'Incident')}</strong><div style="font-size:11px;color:#64748b;">${esc(incidentText(i.description).description)}</div></td>
              <td style="${cellRow}">${esc(i.plant_name || '')} / ${esc(incidentText(i.description).location)}<div>${hasIncidentGps(i) ? `Pin ${idx + 1}: ${i.gps_latitude.toFixed(6)}, ${i.gps_longitude.toFixed(6)} (${i.gps_source === 'MAP_PIN' ? 'manual pin on map' : i.gps_accuracy_m + ' m'})${incidentGpsNote(i)}` : (incidentGalleryOnly(i) ? 'Gallery photo - location not verified' : 'GPS unavailable')}</div></td>
              <td style="${cellRow}">${esc(guardById.get(String(i.guard_id))?.full_name || 'Field Guard')}</td>
              <td style="${cellRow}">${esc(i.status || 'OPEN')}</td>
            </tr>`).join('')}
        </tbody>
      </table>
      ${(reportType as string) === 'daily' && incidents.some(hasIncidentGps) ? `<h3>Consolidated Incident Location Map</h3><p>Numbered pins match the incident table. Satellite basemap when available; GPS coordinate plot otherwise.</p><img src="https://internal.invalid/route-map.svg?incident=${encodeURIComponent(incidents.map((i, idx) => hasIncidentGps(i) ? `${i.gps_latitude},${i.gps_longitude},${idx + 1}` : '').filter(Boolean).join(';'))}" />` : ''}
      ${incidentPhotosHtml}
    `}
    `;
  }

  const completedRunsCount = sessions.filter((s) => s.completed_route || s.status === 'COMPLETED').length;
  const subject = `[${tenantName}] ${TITLES[reportType]} · ${dateLabel}`;
  const html = `
    <div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Arial,sans-serif;max-width:780px;margin:0 auto;padding:20px;background:#f1f5f9;color:#0f172a;">
      <div style="background:#0f172a;color:#ffffff;padding:22px 24px;border-radius:12px 12px 0 0;">
        <h2 style="margin:0;font-size:20px;font-weight:800;">${esc(TITLES[reportType])}</h2>
        <p style="margin:4px 0 0;font-size:12px;color:#94a3b8;">Site: <strong>${esc(tenantName)}</strong> | Period: <strong>${esc(dateLabel)}</strong></p>
      </div>
      <div style="background:#ffffff;padding:22px 24px;border:1px solid #e2e8f0;border-top:none;border-radius:0 0 12px 12px;">
        <table style="width:100%;border-collapse:collapse;margin-bottom:20px;">
          <tr>
            <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Guards Active</div>
              <div style="font-size:22px;font-weight:800;color:#0f172a;">${guardStats.length}</div>
            </td>
            <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Patrol Runs</div>
              <div style="font-size:22px;font-weight:800;color:#16a34a;">${completedRunsCount} / ${sessions.length}</div>
            </td>
            <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">QR Scans</div>
              <div style="font-size:22px;font-weight:800;color:#2563eb;">${scans.length}</div>
            </td>
            ${skipIncidents ? '' : `<td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Incidents</div>
              <div style="font-size:22px;font-weight:800;color:${incidents.length > 0 ? '#dc2626' : '#16a34a'};">${incidents.length}</div>
            </td>`}
          </tr>
        </table>
        ${summaryHtml}
        ${sectionHtml}
      </div>
    </div>
  `;

  const wb = XLSX.utils.book_new();
  if (reportType === 'incident') {
    // PHASE22_INCIDENT: the Excel carries the same incidents as the PDF table
    const incRows: (string | number)[][] = incidents.map((i) => {
      const p = plantInfo(i);
      const tms = i.reported_at ? new Date(i.reported_at).getTime() : 0;
      return [
        i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—',
        tms ? `${localDate(env, tms)} ${localHM(env, tms)}` : '—',
        p.name || p.code || '—',
        incidentText(i.description).location === 'Not recorded' ? '—' : incidentText(i.description).location,
        String(i.title || 'Incident'),
        incidentText(i.description).description,
        String(guardById.get(String(i.guard_id))?.full_name || 'Field Guard'),
      ];
    });
    XLSX.utils.book_append_sheet(
      wb,
      XLSX.utils.aoa_to_sheet([
        ['Case #', 'Date & Time', 'Plant Name', 'Location', 'Title', 'Details', 'Reported By'],
        ...(incRows.length > 0 ? incRows : [['No incidents reported during this period.']]),
      ]),
      'Incidents'
    );
  }
  if (reportType !== 'incident') XLSX.utils.book_append_sheet(
    wb,
    XLSX.utils.json_to_sheet(guardStats.length > 0 ? guardStats.map((g) => ({
      'Guard Name': g.name,
      'Employee Code': g.code,
      'Phone': g.phone,
      'Completed Runs': g.runsCompleted,
      'Total Runs': g.runsTotal,
      'Verified Scans': g.scansVerified,
      'Total Scans': g.scansTotal,
      'Avg GPS Drift (m)': g.avgDriftM,
      ...(skipIncidents ? {} : { 'Incidents': g.incidentsCount }),
    })) : [{ Notice: 'No guard records in period' }]),
    'Individual Guard Summary'
  );

  for (const table of (reportType === 'incident' ? [] : summaryTables)) {
    XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet([table.headers, ...table.rows]), table.title.slice(0,31));
  }
  const excelBase64 = XLSX.write(wb, { type: 'base64', bookType: 'xlsx' });
  const filename = `${tenantName.replace(/[^a-zA-Z0-9]/g, '_')}_${reportType === 'incident' ? 'Security_Safety_Observations' : reportType.toUpperCase()}_Report_${localDate(env, nowMs)}.xlsx`; // PHASE24_OBS

  
  // Structured payload for instant frontend @react-pdf/renderer PDF download
  const orderedRouteIds: string[] = [];
  for (const s of sessions) {
    const rid = String(s.round_id || '');
    if (rid && !orderedRouteIds.includes(rid)) orderedRouteIds.push(rid);
  }
  if (orderedRouteIds.length === 0) {
    for (const r of rounds) {
      const rid = String(r.id || '');
      if (rid && !orderedRouteIds.includes(rid)) orderedRouteIds.push(rid);
    }
  }

  const structuredRoutes = orderedRouteIds.map((rId, idx) => {
    const rObj = roundById.get(rId);
    const rName = rObj?.name || `Route #${idx + 1}`;
    const rCps = checkpoints.filter((c) => String(c.round_id) === rId);
    const rCpIds = new Set(rCps.map((c) => String(c.checkpoint_id)));
    const rSessionIds = new Set(sessions.filter((s) => String(s.round_id) === rId).map((s) => String(s.id)));
    const rScans = scans
      .filter((sc) =>
        String(sc.round_id) === rId ||
        (sc.session_id && rSessionIds.has(String(sc.session_id))) ||
        (!sc.round_id && rCpIds.has(String(sc.checkpoint_id)))
      )
      .sort((a, b) => new Date(a.scan_time || 0).getTime() - new Date(b.scan_time || 0).getTime());

    const qrPts = rCps
      .map((cp) => ({ lat: Number(cp.lat ?? cp.latitude), lng: Number(cp.lng ?? cp.longitude), id: String(cp.checkpoint_id || '') }))
      .filter((p) => !Number.isNaN(p.lat) && !Number.isNaN(p.lng) && p.lat !== 0 && p.lng !== 0);
    const qrIndexById = new Map(qrPts.map((q, i) => [q.id, i]));
    const scanPts = rScans
      .map((sc) => ({
        lat: Number(sc.guard_lat ?? sc.guard_latitude ?? sc.latitude ?? sc.lat),
        lng: Number(sc.guard_lng ?? sc.guard_longitude ?? sc.longitude ?? sc.lng),
        drift: sc.distance_meters != null ? Number(sc.distance_meters) : 0,
        qrIdx: qrIndexById.has(String(sc.checkpoint_id)) ? qrIndexById.get(String(sc.checkpoint_id))! : -1,
      }))
      .filter((p) => !Number.isNaN(p.lat) && !Number.isNaN(p.lng) && p.lat !== 0 && p.lng !== 0);

    const allPts = [...qrPts, ...scanPts];
    let mapSvgUrl: string | null = null;
    if (allPts.length > 0) {
      const spanDeg = Math.max(
        Math.max(...allPts.map((p) => p.lat)) - Math.min(...allPts.map((p) => p.lat)),
        Math.max(...allPts.map((p) => p.lng)) - Math.min(...allPts.map((p) => p.lng))
      );
      let zoom = 17;
      if (spanDeg > 0.08) zoom = 12;
      else if (spanDeg > 0.04) zoom = 13;
      else if (spanDeg > 0.02) zoom = 14;
      else if (spanDeg > 0.009) zoom = 15;
      else if (spanDeg > 0.004) zoom = 16;
      const qrParam = qrPts.slice(0, 30).map((p) => `${p.lat.toFixed(6)},${p.lng.toFixed(6)}`).join(';');
      const capParam = scanPts.slice(0, 30).map((p) => `${p.lat.toFixed(6)},${p.lng.toFixed(6)},${Math.round(p.drift)},${p.qrIdx}`).join(';');
      mapSvgUrl = `https://rakshak-api.spandangrasim.workers.dev/api/v1/public/route-map.svg?qr=${encodeURIComponent(qrParam)}&cap=${encodeURIComponent(capParam)}&z=${zoom}`;
    }

    const photos = rScans
      .filter((s) => s.selfie_url || s.location_photo_url || s.photo_url)
      .slice(0, 18)
      .map((s, i) => ({
        label: `#${i + 1} ${cpById.get(String(s.checkpoint_id))?.name || 'Checkpoint'} (${guardById.get(String(s.guard_id))?.full_name || 'Guard'})`,
        img1: s.selfie_url || s.photo_url || '',
        img2: s.location_photo_url || s.photo_url || '',
      }));

    return {
      routeIndex: idx + 1,
      routeName: rName,
      expectedCount: qrPts.length,
      capturedCount: scanPts.length,
      mapSvgUrl,
      photos,
    };
  }).filter((r) => r.expectedCount > 0 || r.capturedCount > 0);

  const reportData = {
    title: TITLES[reportType],
    siteName: tenantName,
    dateLabel,
    kpis: {
      guardsActive: guardStats.length,
      runsCompleted: completedRunsCount,
      runsTotal: sessions.length,
      scansTotal: scans.length,
      incidentsTotal: incidents.length,
    },
    sessions: sessions.slice(0, 80).map((s) => ({
      guard_name: guardById.get(String(s.guard_id))?.full_name || 'Guard',
      route_name: roundById.get(String(s.round_id))?.name || 'Patrol Route',
      start_hm: s.start_time ? localHM(env, new Date(s.start_time).getTime()) : '—',
      end_hm: s.end_time ? localHM(env, new Date(s.end_time).getTime()) : 'Active',
      status: formatSessionStatus(s),
    })),
    routes: structuredRoutes,
    incidents: incidents.map((i) => ({
      case_number: i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—',
      time_hm: i.reported_at ? localHM(env, new Date(i.reported_at).getTime()) : '—',
      priority: i.priority || 'P3',
      title: i.title || 'Incident',
      description: i.description || '',
      reported_by: guardById.get(String(i.guard_id))?.full_name || 'Field Guard',
      status: i.status || 'OPEN',
      photo_url: i.photo_url || '',
    })),
  };

  return { subject, html, excelBase64, filename, savedMaps, reportData, counts: { guards: guardStats.length, scans: scans.length, incidents: incidents.length } };
}

// PHASE22_SCHED: returns true when it started building a report, so the scheduler can skip housekeeping on that run
// =====================================================================
// PHASE33_MAPS: finished route maps are kept for a short time (private storage folder reports/, deleted by a storage rule after 2 days)
//   reports/maps/<organisation>/<run id>     one finished map per run (one guard), written by the 2-minute timer after the run ended
//   reports/routes/<organisation>/<run id>   the Route Completed mail (PDF + Excel) as it was built
//   reports/pending/<organisation>/<run id>  a Route Completed mail that is not sent yet (removed when it is sent)
// Nothing here deletes scans, photos, GPS points or any other data.
// =====================================================================
const SAVED_MAP_COLOR = '#2563eb'; // stored colour; every report repaints the map in the guard's colour of that report
const MAX_RUN_MAPS = 60;
const mapKey = (tenantId: string, runId: string) => `reports/maps/${tenantId}/${runId}`;

function scanBelongsToRun(scan: any, run: any, cpIds: Set<string>, nowMs: number): boolean {
  if (String(run.guard_id) !== String(scan.guard_id) || !cpIds.has(String(scan.checkpoint_id))) return false;
  if (scan.session_id) return String(scan.session_id) === String(run.id);
  const t = Date.parse(scan.scan_time);
  return t >= Date.parse(run.start_time) - 120000 && t <= (run.end_time ? Date.parse(run.end_time) : nowMs);
}

async function loadRunCrumbs(supabase: any, runIds: string[], maxPages: number): Promise<any[]> {
  if (runIds.length === 0) return [];
  return loadAllRows((a, b) => supabase.from('patrol_breadcrumbs').select('session_id, lat, lng, recorded_at')
    .in('session_id', runIds).order('recorded_at', { ascending: true }).range(a, b), maxPages);
}

function trailOfRun(crumbs: any[], runId: string, color: string): { color: string; pts: { lat: number; lng: number }[] }[] {
  const rows = crumbs.filter((b: any) => String(b.session_id) === String(runId) && Number(b.lat) && Number(b.lng));
  const out: { color: string; pts: { lat: number; lng: number }[] }[] = [];
  const split = splitTrailRows(rows, 150);
  for (const sg of split.segs) if (sg.length > 1) out.push({ color, pts: sg });
  for (const g of split.gaps.slice(0, 10)) out.push({ color: 'gap', pts: [g.a, g.b] });
  return out;
}

/** Saved maps of these runs. A map is used only when route, guard and number of scans still match the database. */
async function loadSavedRunMaps(env: Bindings, tenantId: string, wanted: { id: string; round: string; guard: string; scans: number; color: string }[]): Promise<Map<string, { map: PdfMap; src: string }>> {
  const out = new Map<string, { map: PdfMap; src: string }>();
  if (!env.R2_BUCKET) return out;
  const tiles = new Map<string, Uint8Array>(); // the same satellite picture is kept once
  for (let i = 0; i < wanted.length; i += 5) {
    await Promise.all(wanted.slice(i, i + 5).map(async (w) => {
      try {
        const obj = await env.R2_BUCKET.get(mapKey(tenantId, w.id));
        if (!obj) return;
        const m = obj.customMetadata || {};
        if (m.round !== w.round || m.guard !== w.guard || Number(m.scans) !== w.scans) return;
        const dec = decodeSavedMap(new Uint8Array(await obj.arrayBuffer()), w.color, tiles);
        if (dec) out.set(w.id, dec);
      } catch (e) { console.error('saved map not readable', w.id, e); }
    }));
  }
  return out;
}

/** 2-minute timer: saves the map of runs that ended and have none yet, and renews it when late scans arrived. */
async function saveEndedRunMaps(env: Bindings, supabase: any, tenantId: string, run: ScheduledRun, nowMs: number): Promise<void> {
  if (!env.R2_BUCKET) return;
  const { data: ended, error } = await supabase.from('patrol_sessions').select('id, guard_id, round_id, start_time, end_time')
    .eq('tenant_id', tenantId).gte('end_time', new Date(nowMs - 26 * 3600000).toISOString()).order('end_time').limit(1000);
  if (error || !ended || ended.length === 0) return;

  const have = new Map<string, number>();
  let cursor: string | undefined;
  for (let p = 0; p < 5; p++) {
    const l: any = await env.R2_BUCKET.list({ prefix: mapKey(tenantId, ''), include: ['customMetadata'], cursor } as any);
    for (const o of l.objects) have.set(String(o.key).split('/').pop() as string, Number(o.customMetadata?.scans) || 0);
    if (!l.truncated) break;
    cursor = l.cursor;
  }
  const cpRows = async (rounds: string[]) => loadAllRows((a, b) => supabase.from('checkpoints').select('checkpoint_id, round_id, name, lat, lng, sequence_order')
    .eq('tenant_id', tenantId).in('round_id', rounds).order('sequence_order', { ascending: true }).order('checkpoint_id').range(a, b), 3);
  const scanRows = async (runs: any[]) => loadAllRows((a, b) => supabase.from('scans').select('*').eq('tenant_id', tenantId)
    .in('guard_id', [...new Set(runs.map((s) => String(s.guard_id)))])
    .gte('scan_time', new Date(Math.min(...runs.map((s) => Date.parse(s.start_time))) - 120000).toISOString())
    .lte('scan_time', new Date(Math.max(...runs.map((s) => Date.parse(s.end_time)))).toISOString()).order('scan_time').order('checkpoint_id').range(a, b));
  const group = (cps: any[], rid: string) => cps.filter((c) => String(c.round_id) === String(rid));
  const idsOf = (cps: any[]) => new Set<string>(cps.map((c) => String(c.checkpoint_id)));

  let todo = ended.filter((s: any) => !have.has(String(s.id)));
  if (todo.length === 0) {
    // every half hour: did a phone without signal send more scans after the map was saved?
    if (Math.floor(nowMs / 120000) % 15 !== 0) return;
    const [cps, scans] = await Promise.all([cpRows([...new Set<string>(ended.map((s: any) => String(s.round_id)))]), scanRows(ended)]);
    todo = ended.filter((s: any) => { const ids = idsOf(group(cps, s.round_id)); return scans.filter((x) => scanBelongsToRun(x, s, ids, nowMs)).length > (have.get(String(s.id)) || 0); });
    if (todo.length === 0) return;
  }
  // a few runs at a time; the start moves on, so one map that cannot be made never blocks the others
  const from = todo.length > 4 ? (Math.floor(nowMs / 120000) * 4) % todo.length : 0;
  const batch = [...todo.slice(from), ...todo.slice(0, from)].slice(0, 4);
  const [cps, scans] = await Promise.all([cpRows([...new Set<string>(batch.map((s: any) => String(s.round_id)))]), scanRows(batch)]);
  const ctx = { cache: new Map<string, Promise<Uint8Array | null>>(), left: 0, mapsLeft: 1 };
  let usedTiles = 0;
  for (const s of batch) {
    const rCps = group(cps, s.round_id), ids = idsOf(rCps);
    const mine = scans.filter((x) => scanBelongsToRun(x, s, ids, nowMs));
    const meta = { scans: String(mine.length), round: String(s.round_id), guard: String(s.guard_id) };
    if (mine.length === 0) { await env.R2_BUCKET.put(mapKey(tenantId, s.id), new Uint8Array(0), { customMetadata: meta }); continue; } // no scans = no map
    const room = RUN_CALL_LIMIT - 3 - run.calls.n - usedTiles - 2; // 2 = GPS points of this run
    if (room < 12) break;
    const crumbs = await loadRunCrumbs(supabase, [String(s.id)], 2);
    const p = routeMapPoints(rCps, mine, () => SAVED_MAP_COLOR);
    if (p.qrPts.length + p.scanPts.length === 0) { await env.R2_BUCKET.put(mapKey(tenantId, s.id), new Uint8Array(0), { customMetadata: { ...meta } }); continue; }
    const src = routeMapUrl(p.qrPts, p.scanPts, trailOfRun(crumbs, s.id, SAVED_MAP_COLOR), 60).url;
    ctx.left = room; ctx.mapsLeft = 1;
    const map = await loadRouteMapSpec(src, false, ctx);
    usedTiles += room - ctx.left;
    if (!map || map.tiles.length === 0) continue; // no satellite picture right now: tried again in a later run
    await env.R2_BUCKET.put(mapKey(tenantId, s.id), encodeSavedMap(map, src), { customMetadata: meta, httpMetadata: { contentType: 'application/octet-stream' } });
  }
}

// ---- Route Completed mails: saved, tried again, downloadable
interface SavedRouteMail { subject: string; html: string; attachment?: EmailAttachment; mail: MailGroups; log: { guard_id: string; shift_name: string; report_date: string } }
const routeMailKey = (tenantId: string, runId: string) => `reports/routes/${tenantId}/${runId}`;
const pendingKey = (tenantId: string, runId: string) => `reports/pending/${tenantId}/${runId}`;
const ROUTE_MAIL_TRIES = 6;

async function putPending(env: Bindings, tenantId: string, runId: string, tries: number, error = ''): Promise<void> {
  try { if (env.R2_BUCKET) await env.R2_BUCKET.put(pendingKey(tenantId, runId), JSON.stringify({ tries, last: Date.now(), error: error.slice(0, 300) })); } catch (e) { console.error('waiting list not written', e); }
}

async function logRouteMail(supabase: any, tenantId: string, s: SavedRouteMail, ok: boolean, tries: number, error: string, final: boolean): Promise<void> {
  const key = { tenant_id: tenantId, ...s.log };
  const row = ok ? { status: 'SENT', error: null, recipients: mailLogText(s.mail), sent_at: new Date().toISOString() }
    : { status: final ? 'FAILED' : 'PENDING', error: final ? `Not sent after ${tries} tries. ${error}` : `attempt ${tries} failed, will be tried again: ${error}`, recipients: mailLogText(s.mail), sent_at: null };
  const { data: upd } = await supabase.from('daily_report_log').update(row).match(key).select('guard_id');
  if (!upd || upd.length === 0) await supabase.from('daily_report_log').insert({ ...key, ...row });
}

async function sendSavedRouteMail(env: Bindings, supabase: any, tenantId: string, runId: string, s: SavedRouteMail, tries: number, run?: ScheduledRun): Promise<{ ok: boolean; error?: string }> {
  let res: { ok: boolean; error?: string };
  try { res = await sendTenantEmailTo(env, tenantId, s.mail, s.subject, s.html, s.attachment, run); } catch (e: any) { res = { ok: false, error: String(e?.message || e) }; }
  const final = !res.ok && tries >= ROUTE_MAIL_TRIES;
  if (res.ok || final) { try { await env.R2_BUCKET?.delete(pendingKey(tenantId, runId)); } catch (e) { console.error('waiting list', e); } }
  else await putPending(env, tenantId, runId, tries, res.error || '');
  await logRouteMail(supabase, tenantId, s, res.ok, tries, res.error || 'mail not sent', final);
  return res;
}

/** 2-minute timer: sends ONE waiting Route Completed mail. true = something was tried in this run. */
async function retryRouteMail(env: Bindings, supabase: any, tenantId: string, run: ScheduledRun, nowMs: number): Promise<boolean> {
  if (!env.R2_BUCKET) return false;
  const l = await env.R2_BUCKET.list({ prefix: pendingKey(tenantId, ''), limit: 50 });
  for (const o of l.objects) {
    const obj = await env.R2_BUCKET.get(o.key);
    if (!obj) continue;
    const p: any = await obj.json().catch(() => null);
    const runId = o.key.split('/').pop() as string;
    const tries = Number(p?.tries) || 1;
    if (nowMs - (Number(p?.last) || 0) < 3 * MIN_MS) continue; // may still be on its way
    const saved = await env.R2_BUCKET.get(routeMailKey(tenantId, runId));
    if (tries >= ROUTE_MAIL_TRIES) { // stopped on every try
      await env.R2_BUCKET.delete(o.key);
      if (saved) await logRouteMail(supabase, tenantId, await saved.json() as SavedRouteMail, false, tries, String(p?.error || 'the worker was stopped'), true);
      else console.error('Route Completed mail given up', runId);
      continue;
    }
    await putPending(env, tenantId, runId, tries + 1, String(p?.error || ''));
    if (saved) { await sendSavedRouteMail(env, supabase, tenantId, runId, await saved.json() as SavedRouteMail, tries + 1, run); return true; }
    const { data: s } = await supabase.from('patrol_sessions').select('*').eq('tenant_id', tenantId).eq('id', runId).maybeSingle();
    if (!s || !s.end_time) { await env.R2_BUCKET.delete(o.key); continue; }
    await dispatchRouteCompletionReport(env, tenantId, String(s.guard_id), s, String(s.end_time), false, tries + 1);
    return true;
  }
  return false;
}

async function findCompletedRun(supabase: any, env: Bindings, tenantId: string, q: { run_id?: string; round_id?: string; guard_id?: string; at?: string; route?: string; date?: string; hm?: string }): Promise<any | null> {
  let sq = supabase.from('patrol_sessions').select('*').eq('tenant_id', tenantId).eq('status', 'COMPLETED');
  if (q.run_id) { const { data } = await sq.eq('id', q.run_id).maybeSingle(); return data || null; }
  if (q.guard_id) sq = sq.eq('guard_id', q.guard_id);
  if (q.round_id && q.at && Number.isFinite(Date.parse(q.at))) {
    const at = Date.parse(q.at);
    const { data } = await sq.eq('round_id', q.round_id).gte('end_time', new Date(at - 2 * MIN_MS).toISOString()).lte('end_time', new Date(at + 60 * MIN_MS).toISOString()).order('end_time').limit(1);
    return data?.[0] || null;
  }
  if (q.date && Number.isFinite(Date.parse(q.date + 'T00:00:00Z'))) {
    const d0 = Date.parse(q.date + 'T00:00:00Z') - siteOffsetMinutes(env) * MIN_MS;
    const [{ data }, { data: rounds }] = await Promise.all([
      sq.gte('end_time', new Date(d0).toISOString()).lt('end_time', new Date(d0 + 86400000).toISOString()).order('end_time', { ascending: false }).limit(100),
      supabase.from('rounds').select('id, name').eq('tenant_id', tenantId),
    ]);
    const nameOf = new Map((rounds || []).map((r: any) => [String(r.id), String(r.name)]));
    return (data || []).find((s: any) => nameOf.get(String(s.round_id)) === q.route && (!q.hm || localHM(env, Date.parse(s.end_time)) === q.hm)) || null;
  }
  return null;
}

app.get('/api/v1/daily-reports/route-report', async (c) => {
  try {
    const tenantId = reportTenant(c);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    const supabase = getSupabase(c.env);
    const s = await findCompletedRun(supabase, c.env, tenantId, { run_id: c.req.query('run_id') || undefined, round_id: c.req.query('round_id') || undefined, guard_id: c.req.query('guard_id') || undefined, at: c.req.query('at') || undefined });
    if (!s) return c.json({ success: false, message: 'No completed route found for this row.' }, 404);
    const obj = c.env.R2_BUCKET ? await c.env.R2_BUCKET.get(routeMailKey(tenantId, String(s.id))) : null;
    if (obj) {
      const m = await obj.json().catch(() => null) as SavedRouteMail | null;
      if (m?.attachment?.contentType === 'application/pdf') return c.json({ success: true, saved: true, filename: m.attachment.filename, pdfBase64: m.attachment.contentBase64 });
    }
    const rc: any = await dispatchRouteCompletionReport(c.env, tenantId, String(s.guard_id), s, String(s.end_time), true);
    if (!rc) return c.json({ success: false, message: 'Could not build the report for this route.' }, 500);
    return c.json({ success: true, saved: false, filename: String(rc.filename).replace(/\.xlsx$/i, '.pdf'), pdfBase64: await buildServerReportPdf(c.env, tenantId, rc.html) });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// =====================================================================
// PHASE32_SHIFT: ONE report per shift with every guard who worked in it (was: one mail per guard)
// =====================================================================
async function loadAllRows(make: (from: number, to: number) => any, maxPages = 6): Promise<any[]> {
  const out: any[] = [];
  for (let p = 0; p < maxPages; p++) { // the database returns at most 1000 rows per call
    const { data, error } = await make(p * 1000, p * 1000 + 999);
    if (error) throw new Error(`Unable to load shift data: ${error.message || error}`);
    out.push(...(data || []));
    if (!data || data.length < 1000) break;
  }
  return out;
}

async function buildCombinedShiftReport(supabase: any, env: Bindings, tenantId: string, tenantName: string, shiftName: string, startMs: number, endMs: number) {
  const s0 = new Date(startMs).toISOString(), e0 = new Date(endMs).toISOString();
  const [sessions, scans, incidents] = await Promise.all([
    loadAllRows((a, b) => supabase.from('patrol_sessions').select('id, guard_id, round_id, status, completed_route, start_time, end_time, ended_reason, ended_note, pause_reason, paused_seconds')
      .eq('tenant_id', tenantId).lt('start_time', e0).or(`end_time.is.null,end_time.gte.${s0}`).order('start_time').order('id').range(a, b), 2),
    loadAllRows((a, b) => supabase.from('scans').select('guard_id, checkpoint_id, scan_time')
      .eq('tenant_id', tenantId).gte('scan_time', s0).lt('scan_time', e0).order('scan_time').order('checkpoint_id').range(a, b)),
    loadAllRows((a, b) => supabase.from('incidents').select('guard_id, case_number, title, priority, status, reported_at')
      .eq('tenant_id', tenantId).gte('reported_at', s0).lt('reported_at', e0).order('reported_at').order('case_number').range(a, b), 1),
  ]);
  const ids = new Set<string>([...sessions, ...scans, ...incidents].map((x: any) => String(x.guard_id || '')).filter(Boolean));
  if (ids.size === 0) return null;
  const [guardsRes, roundsRes, cpsAll] = await Promise.all([
    supabase.from('guards').select('*').eq('tenant_id', tenantId),
    supabase.from('rounds').select('id, name').eq('tenant_id', tenantId),
    loadAllRows((a, b) => supabase.from('checkpoints').select('checkpoint_id, round_id, name').eq('tenant_id', tenantId).order('name').order('checkpoint_id').range(a, b), 3),
  ]);
  if (guardsRes.error || roundsRes.error) throw new Error('Unable to load guards or routes');
  const allGuards: any[] = guardsRes.data || [];
  const roundName = new Map<string, string>((roundsRes.data || []).map((r: any) => [String(r.id), String(r.name)]));
  const group = (rows: any[], key: string) => { const m = new Map<string, any[]>(); for (const r of rows) { const k = String(r[key] || ''); const l = m.get(k); if (l) l.push(r); else m.set(k, [r]); } return m; };
  const cpsOf = group(cpsAll, 'round_id'), sesOf = group(sessions, 'guard_id'), scanOf = group(scans, 'guard_id'), incOf = group(incidents, 'guard_id');
  const worked = allGuards.filter((g) => ids.has(String(g.guard_id))).sort((a, b) => String(a.full_name || '').localeCompare(String(b.full_name || '')));
  if (worked.length === 0) return null;

  const hm = (iso: string) => localHM(env, Date.parse(iso));
  const perGuard = worked.map((g) => {
    const gid = String(g.guard_id), myScans = scanOf.get(gid) || [], inc = incOf.get(gid) || [];
    const runs = (sesOf.get(gid) || []).map((s) => {
      const from = Date.parse(s.start_time), to = s.end_time ? Date.parse(s.end_time) : Date.now();
      const cps = cpsOf.get(String(s.round_id)) || [];
      const got = new Set(myScans.filter((x) => { const t = Date.parse(x.scan_time); return t >= from && t <= to; }).map((x) => String(x.checkpoint_id)));
      const missed = cps.filter((c) => !got.has(String(c.checkpoint_id)));
      const crosses = from < startMs || !s.end_time || to >= endMs; // part of this run belongs to another shift
      const completed = !!s.completed_route || s.status === 'COMPLETED';
      const note = String(s.ended_note || '').trim();
      const handed = !completed && /^Handed over to /.test(note);
      const early = !completed && !handed && s.status === 'ENDED_EARLY';
      const status = completed ? 'Completed' : handed ? note : early ? `Ended early: ${REASON_LABEL[s.ended_reason] || 'Other'}`
        : s.status === 'PAUSED' ? 'Paused' : s.end_time ? 'Closed' : 'Still open';
      return { name: roundName.get(String(s.round_id)) || 'Route', time: `${hm(s.start_time)} - ${s.end_time ? hm(s.end_time) : 'open'}`,
        done: cps.length - missed.length, total: cps.length, missed: completed || crosses || handed ? [] : missed.map((c) => String(c.name)),
        status: status + (note && !handed ? ` (${note})` : ''), crosses, completed, early };
    });
    return { g, runs, inc, scans: myScans.length, completed: runs.filter((r) => r.completed).length, early: runs.filter((r) => r.early).length };
  });
  const sum = (f: (x: any) => number) => perGuard.reduce((n, x) => n + f(x), 0);
  const th = 'padding:7px 9px;border:1px solid #e2e8f0;background:#f1f5f9;font-size:11px;text-align:left;color:#475569;';
  const td = 'padding:7px 9px;border:1px solid #e2e8f0;font-size:12px;vertical-align:top;';
  const kpi = (n: number, l: string) => `<td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;"><div style="font-size:10px;color:#64748b;font-weight:700;">${l}</div><div style="font-size:22px;font-weight:800;color:#0f172a;">${n}</div></td>`;
  const table = (heads: string[], rows: string[][]) => `<table style="width:100%;border-collapse:collapse;"><thead><tr>${heads.map((h) => `<th style="${th}">${h}</th>`).join('')}</tr></thead><tbody>${rows.map((r) => `<tr>${r.map((c) => `<td style="${td}">${c}</td>`).join('')}</tr>`).join('')}</tbody></table>`;
  const dateText = localDate(env, startMs), period = `${dateText} ${localHM(env, startMs)} to ${localDate(env, endMs) === dateText ? '' : localDate(env, endMs) + ' '}${localHM(env, endMs)}`;
  const subject = `[${tenantName}] Shift Report · ${shiftName} · ${dateText}`;
  const html = `
  <div style="font-family:Arial,sans-serif;max-width:780px;margin:0 auto;">
    <div style="background:#0f172a;color:#fff;padding:18px 22px;"><h2 style="margin:0;font-size:20px;">Shift Report: ${esc(shiftName)}</h2>
      <p style="margin:4px 0 0;font-size:12px;color:#94a3b8;">Site: ${esc(tenantName)} | Period: ${esc(period)}</p></div>
    <div style="padding:18px 22px;">
      <table style="width:100%;border-collapse:collapse;margin-bottom:16px;"><tr>${kpi(worked.length, 'Guards worked')}${kpi(sum((x) => x.completed), 'Routes completed')}${kpi(scans.length, 'Stops scanned')}${kpi(incidents.length, 'Observations')}</tr></table>
      <h3>All guards in this shift (${worked.length})</h3>
      ${table(['Guard', 'Routes completed', 'Ended early', 'Stops scanned', 'Observations'], perGuard.map((x) => [`<strong>${esc(x.g.full_name || 'Guard')}</strong>`, String(x.completed), String(x.early), String(x.scans), String(x.inc.length)]))}
      ${perGuard.map((x) => `
      <h3>${esc(x.g.full_name || 'Guard')}</h3>
      ${x.runs.length === 0 ? '<p>No route was walked in this shift.</p>' : table(['Route', 'Time', 'Stops', 'Status', 'Not scanned'], x.runs.map((r: any) => [`<strong>${esc(r.name)}</strong>`, esc(r.time), `${r.done} of ${r.total}`, esc(r.status), r.crosses && !r.completed ? 'Part of this run is in another shift' : r.missed.length ? esc(r.missed.join(', ')) : '-']))}
      ${x.inc.length === 0 ? '' : table(['Case', 'Time', 'Observation', 'Status'], x.inc.map((i: any) => [i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '-', esc(hm(i.reported_at)), esc(i.title || 'Observation'), esc(i.status || 'OPEN')]))}`).join('')}
      <p style="font-size:11px;color:#64748b;">Guards who walked a route, scanned a stop or reported an observation in this shift. Sent automatically by Rakshak.</p>
    </div>
  </div>`;
  return { subject, html, allGuards, worked };
}

/** Shift card recipients + default addresses + (when switched on) the supervisors of the guards who worked. */
async function shiftMailGroups(supabase: any, tenantId: string, cfg: Record<string, string>, allGuards: any[], worked: any[]): Promise<MailGroups> {
  const extra = new Set<string>(splitEmails(cfg['DAILY_REPORT_EMAILS'] || ''));
  if (cfg['DAILY_REPORT_TO_SUPERVISOR'] === 'true') {
    const byId = new Map<string, any>(allGuards.map((g) => [String(g.guard_id), g]));
    const sups = [...new Set(worked.map((g) => String(g.reporting_to || '')).filter(Boolean))];
    const noMail: string[] = [];
    for (const id of sups) { const e = safeEmail(byId.get(id)?.email); if (e) extra.add(e); else noMail.push(id); }
    if (noMail.length > 0) { const blob = await getGuardExtendedProfilesMap(supabase); for (const id of noMail) { const e = safeEmail(blob?.[id]?.email); if (e) extra.add(e); } }
  }
  let rule: MailRule | undefined; try { rule = JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}').shift } catch (_) {}
  return resolveMailGroups(supabase, tenantId, { ...(rule || {}), emails: '' }, [...extra]);
}

/** Sends the report of ONE shift that ended recently. true = a mail was built in this run. Tried up to 5 times, then marked FAILED. */
async function sendDueShiftReport(supabase: any, env: Bindings, t: any, cfg: Record<string, string>, shifts: ShiftDef[], nowMs: number, run: ScheduledRun): Promise<boolean> {
  const delayMs = (Number(cfg['DAILY_REPORT_DELAY_MIN']) > 0 ? Number(cfg['DAILY_REPORT_DELAY_MIN']) : 15) * MIN_MS;
  const due = shiftWindows(env, shifts).filter((w) => nowMs >= w.endMs + delayMs && nowMs < w.endMs + delayMs + 3 * 3600000);
  for (const w of due) {
    const key = { tenant_id: t.id, guard_id: 'AUTO_SHIFT', shift_name: `Shift report: ${w.name}`, report_date: localDate(env, w.startMs) };
    const { data: row, error: rowErr } = await supabase.from('daily_report_log').select('status, error, created_at').match(key).maybeSingle();
    if (rowErr) return false;
    let attempt = 1;
    if (row) {
      if (row.status !== 'PENDING') continue; // sent, skipped or given up
      const sentence = String(row.error || ''), tried = parseInt((sentence.match(/^attempt (\d+)/) || [])[1], 10) || 1;
      if (!/^attempt \d+ failed/.test(sentence) && nowMs - Date.parse(row.created_at) < (5 + (tried - 1) * 4) * MIN_MS) continue; // may still be running
      if (tried >= 5) { await supabase.from('daily_report_log').update({ status: 'FAILED', error: `Not sent after ${tried} tries. ${sentence.replace(/^attempt \d+( failed: )?/, '')}`.trim() }).match(key); continue; }
      attempt = tried + 1;
      // take the row only if nobody else changed it meanwhile
      const { data: mine } = await supabase.from('daily_report_log').update({ error: `attempt ${attempt}` }).match({ ...key, status: 'PENDING', error: row.error }).select('guard_id');
      if (!mine || mine.length === 0) continue;
    }
    const rep = await buildCombinedShiftReport(supabase, env, t.id, t.name, w.name, w.startMs, w.endMs);
    if (!rep) continue; // nobody worked (or not synced yet): no mail, checked again until the 3 hours are over
    if (!row) {
      const claim = await supabase.from('daily_report_log').insert([{ ...key, status: 'PENDING', error: 'attempt 1' }]);
      if (claim.error) continue; // another run was faster
    }
    const mail = await shiftMailGroups(supabase, t.id, cfg, rep.allGuards, rep.worked);
    if (mail.to.length === 0) {
      await supabase.from('daily_report_log').update({ status: 'SKIPPED', error: 'No recipient saved for the Shift report. Add an email or plant and press Save.' }).match(key);
      continue;
    }
    const sent = await sendReportEmail(env, t.id, mail, rep.subject, rep.html, undefined, undefined, undefined, run);
    await supabase.from('daily_report_log').update(sent.ok
      ? { status: 'SENT', error: null, recipients: mailLogText(mail), sent_at: new Date().toISOString() }
      : { status: 'PENDING', error: `attempt ${attempt} failed: ${String(sent.error || 'mail not sent').slice(0, 300)}`, recipients: mailLogText(mail) }).match(key);
    return true;
  }
  return false;
}

async function runDailyReports(env: Bindings, shiftOnly = false): Promise<boolean> {
  const calls: RunCalls = { n: 0 };
  const supabase = getSupabase(env, calls);
  const { data: tenants } = await supabase.from('tenants').select('id, name, features, status, logo_url');
  const nowMs = Date.now();
  let budget = 40; // reports per run, keeps each scheduled run short

  for (const t of tenants || []) {
    if (budget < 40) break; // PHASE32_CALLS: one report per run for all organisations together
    const f = normalizeTenantFeatures(t.features);
    if ((t.status || 'ACTIVE') !== 'ACTIVE' || !f.module_patrol.allow_daily_reports || !f.module_integrations.channels.gmail_oauth) continue;

    const cfg = await loadTenantConfig(supabase, t.id);
    const shifts = parseShifts(cfg['DAILY_REPORT_SHIFTS']);
    const run: ScheduledRun = { calls, cfg, logoUrl: t.logo_url };
    if (shiftOnly) {
      // one job per run: shift report, else a waiting Route Completed mail, else maps of runs that ended (PHASE33_MAPS)
      const on = cfg['DAILY_REPORT_ENABLED'];
      try { if (on === 'true' && shifts.length > 0 && await sendDueShiftReport(supabase, env, t, cfg, shifts, nowMs, run)) { budget--; continue; } } catch (e) { console.error('shift report failed', e); budget--; continue; }
      try { if (on !== 'false' && await retryRouteMail(env, supabase, t.id, run, nowMs)) { budget--; continue; } } catch (e) { console.error('Route Completed mail not repeated', e); budget--; continue; }
      try { if (on === 'true') await saveEndedRunMaps(env, supabase, t.id, run, nowMs); } catch (e) { console.error('maps not saved', e); }
      continue;
    }
    if (cfg['DAILY_REPORT_ENABLED'] !== 'true') continue;
    if (shifts.length === 0) continue;

    // Custom Daily Send Time Scheduler (defaults to 20:00 site local time)
    const sendTime = (cfg['DAILY_REPORT_SEND_TIME'] || '20:00').trim();
    // PHASE25_OWN_TIME: every scheduled report has its own send time (rule.send_time); the old single time is the default.
    //   Weekly: rule.weekday (0 = Sunday .. 6). Monthly: rule.month_day (1 .. 28).
    const offMs = siteOffsetMinutes(env) * MIN_MS;
    const curLocal = new Date(nowMs + offMs);
    const curMinutes = curLocal.getUTCHours() * 60 + curLocal.getUTCMinutes();
    let schedules: Record<string, any> = {};
    try { schedules = JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}'); } catch {}
    const timeOf = (rule: any): string => { const v = String((rule && rule.send_time) || '').trim(); return /^\d{1,2}:\d{2}$/.test(v) ? v : sendTime; };
    const numOr = (v: any, lo: number, hi: number, dflt: number): number => { const n = Number(v); return v !== '' && v != null && Number.isInteger(n) && n >= lo && n <= hi ? n : dflt; };

    // PHASE16_SCHEDULER_SAFE: each report has a 60-minute window after its own time = six 10-minute runs, one report per run (its period is anchored to its own time).
    {
      const typesToCheck: ReportCategory[] = ['incident', 'daily', 'weekly', 'monthly']; // heaviest last. 'individual' was merged into 'daily' (PHASE17_REPORTS). The timed Shift report was removed: shift reports go when a shift ends.

      // PHASE30_LIGHT: a report that is alone in its hour gets 4 tries; when reports share the hour each keeps 2, so none blocks the others
      const dueNow = typesToCheck.filter((k) => {
        const r = schedules[k]; if (!r || !r.enabled) return false;
        const [h, m] = timeOf(r).split(':').map((n) => parseInt(n, 10) || 0);
        const own = h * 60 + m;
        if ((curMinutes - own + 1440) % 1440 >= 60) return false;
        const d = new Date((curMinutes < own ? nowMs - 86400000 : nowMs) + offMs);
        if (k === 'weekly') return d.getUTCDay() === numOr(r.weekday, 0, 6, 0);
        if (k === 'monthly') return d.getUTCDate() === numOr(r.month_day, 1, 28, 1);
        return true;
      }).length;
      const maxTries = dueNow > 1 ? 2 : 4;

      for (const rType of typesToCheck) {
        if (budget <= 0) break;
        const rule = schedules[rType] as MailRule;
        if (!rule || !rule.enabled) continue;
        const own = timeOf(rule);
        const [oh, om] = own.split(':').map((n) => parseInt(n, 10) || 0);
        const ownMinutes = oh * 60 + om;
        if ((curMinutes - ownMinutes + 1440) % 1440 >= 60) continue; // not within the hour after this report's own time
        const sendMs = curMinutes < ownMinutes ? nowMs - 86400000 : nowMs; // after midnight: the run still belongs to the send day
        const sendLocal = new Date(sendMs + offMs);
        if (rType === 'weekly' && sendLocal.getUTCDay() !== numOr((rule as any).weekday, 0, 6, 0)) continue;
        if (rType === 'monthly' && sendLocal.getUTCDate() !== numOr((rule as any).month_day, 1, 28, 1)) continue;
        const dayStr = localDate(env, sendMs);
        const mail = await resolveMailGroups(supabase, t.id, rule);
        const recips = mail.to;
        const logKey = { tenant_id: t.id, guard_id: `AUTO_${rType.toUpperCase()}`, shift_name: `Scheduled ${rType.toUpperCase()} (${own})`, report_date: dayStr };
        // one scheduled send per report per day, even if its time was edited after the first row was written
        const { data: prior } = await supabase.from('daily_report_log').select('shift_name').eq('tenant_id', t.id).eq('guard_id', logKey.guard_id).eq('report_date', dayStr).limit(1).maybeSingle();
        if (prior && prior.shift_name) logKey.shift_name = String(prior.shift_name);
        if (recips.length === 0) {
          // Switched on but nobody to send to: say so in the log (the insert is ignored if today's row already exists).
          try { await supabase.from('daily_report_log').insert([{ ...logKey, status: 'SKIPPED', error: 'No recipient saved for this report. Add an email or plant and press Save.' }]); } catch (_) {}
          continue;
        }
        const claim = await supabase.from('daily_report_log').insert([{ ...logKey, status: 'PENDING', error: 'attempt 1', recipients: mailLogText(mail) }]);
        if (claim.error) {
          const { data: existing } = await supabase.from('daily_report_log').select('status, created_at, error').match(logKey).maybeSingle();
          const stalePending = existing?.status === 'PENDING' && existing?.created_at && (nowMs - new Date(existing.created_at).getTime() > 5 * MIN_MS);
          if (!existing) continue;
          if (existing.status === 'FAILED' && /^Timed out/.test(String(existing.error || ''))) continue; // already given up on today
          if (existing.status !== 'FAILED' && !stalePending) continue;
          const attempts = existing.status === 'PENDING' ? (parseInt((String(existing.error || '').match(/^attempt (\d+)/) || [])[1], 10) || 1) : 0;
          if (attempts >= maxTries) {
            // Stopped on every try while building/sending: give up for today so it cannot block the other reports.
            await supabase.from('daily_report_log').update({ status: 'FAILED', error: `Timed out ${attempts} times: the worker was stopped while building this report. Use Send Now, or ask support to lighten the report.` }).match(logKey);
            continue;
          }
          await supabase.from('daily_report_log').update({ status: 'PENDING', error: `attempt ${attempts + 1}`, recipients: mailLogText(mail) }).match(logKey);
        }
        budget--;

        try {
          const win = scheduledReportWindow(env, own, rType, sendMs);
          const built = await generateTypedReport(supabase, env, t.id, t.name, rType, win.startMs, win.endMs, undefined, undefined, win.label);
          const res = await sendReportEmail(env, t.id, mail, built.subject, built.html, {
            filename: built.filename,
            contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
            contentBase64: built.excelBase64,
          }, undefined, undefined, run, built.savedMaps);
          await supabase.from('daily_report_log').update({
            status: res.ok ? 'SENT' : 'FAILED',
            error: res.error || null,
            recipients: mailLogText(mail),
            sent_at: res.ok ? new Date().toISOString() : null,
          }).match(logKey);
        } catch (err: any) {
          console.error(`Scheduled ${rType} report failed:`, err);
          await supabase.from('daily_report_log').update({
            status: 'FAILED',
            error: String(err?.message || err || 'Unknown scheduler error').slice(0, 500),
            recipients: mailLogText(mail),
          }).match(logKey);
        }
        break; // one report per run: the next report is picked up by the next 10-minute run
      }
    }
  }
  return budget < 40;
}

function reportTenant(c: any): string | null {
  const a = c.get('auth') as AuthContext;
  return a.tier === 'SUPER_ADMIN' ? c.req.query('tenant_id') || null : a.tenant_id;
}

// Admins: preview or send today's report so far (also the quickest way to test the email setup).
app.post('/api/v1/daily-reports/send-now', async (c) => {
  const esc = (s: any) => String(s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  try {
    const tenantId = reportTenant(c);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    const supabase = getSupabase(c.env);
    const body = await c.req.json().catch(() => ({}));
    const { data: tenant } = await supabase.from('tenants').select('name').eq('id', tenantId).maybeSingle();
    const cfg = await loadTenantConfig(supabase, tenantId);

    // PHASE33_MAPS: Resend of a Route Completed row = exactly that report (saved copy, or built again)
    if (body?.route_report && body?.guard_id && body?.date_from) {
      const m = String(body.route_report).match(/^Route Completed: (.*?)(?: \((\d\d:\d\d)\))?$/);
      const s = m ? await findCompletedRun(supabase, c.env, tenantId, { guard_id: String(body.guard_id), date: String(body.date_from).slice(0, 10), route: m[1], hm: m[2] }) : null;
      if (!s) return c.json({ success: false, message: 'This completed route was not found.' }, 404);
      const obj = c.env.R2_BUCKET ? await c.env.R2_BUCKET.get(routeMailKey(tenantId, String(s.id))) : null;
      if (obj) {
        const r = await sendSavedRouteMail(c.env, supabase, tenantId, String(s.id), await obj.json() as SavedRouteMail, 1);
        return r.ok ? c.json({ success: true, sent: 1, message: 'Route Completed report sent again.' }) : c.json({ success: false, message: `${r.error || 'Email send failed'}. It will be tried again automatically.` }, 500);
      }
      c.executionCtx.waitUntil(dispatchRouteCompletionReport(c.env, tenantId, String(s.guard_id), s, String(s.end_time)));
      return c.json({ success: true, sent: 1, message: 'The report is being built and sent.' });
    }

    // PHASE32_SHIFT: Resend of a shift report = the same report again, for the same shift and date
    if (body?.shift_report && body?.date_from) {
      const off = siteOffsetMinutes(c.env) * MIN_MS;
      const def = parseShifts(cfg['DAILY_REPORT_SHIFTS']).find((s) => s.name === body.shift_report);
      const day = Date.parse(`${String(body.date_from).slice(0, 10)}T00:00:00.000Z`);
      if (!def || Number.isNaN(day)) return c.json({ success: false, message: 'This shift no longer exists in the settings.' }, 404);
      const [sh, sm] = def.start.split(':').map(Number), [eh, em] = def.end.split(':').map(Number);
      const s0 = day - off + (sh * 60 + sm) * MIN_MS; let e0 = day - off + (eh * 60 + em) * MIN_MS; if (e0 <= s0) e0 += 86400000;
      const rep = await buildCombinedShiftReport(supabase, c.env, tenantId, tenant?.name || 'Site', def.name, s0, e0);
      if (!rep) return c.json({ success: false, message: 'No guard worked in this shift.' }, 404);
      const mail = await shiftMailGroups(supabase, tenantId, cfg, rep.allGuards, rep.worked);
      if (mail.to.length === 0) return c.json({ success: false, message: 'No recipient configured for the Shift report.' }, 400);
      const res = await sendReportEmail(c.env, tenantId, mail, rep.subject, rep.html);
      if (!res.ok) return c.json({ success: false, message: res.error || 'Email send failed' }, 500);
      await supabase.from('daily_report_log').insert([{ tenant_id: tenantId, guard_id: 'MANUAL_SHIFT', shift_name: `Shift report: ${def.name} (resent ${localHM(c.env, Date.now())})`, report_date: String(body.date_from).slice(0, 10), status: 'SENT', recipients: mailLogText(mail), sent_at: new Date().toISOString() }]);
      return c.json({ success: true, sent: 1, message: `Shift report sent to ${mail.to.join(', ')}` });
    }

    // Handle typed report requests (individual, shift, daily, weekly, monthly, incident)
    if (body?.report_type) {
      const rType = body.report_type as ReportCategory;
      const plantName = tenant?.name || 'Enterprise Security Site';
      const offMs = siteOffsetMinutes(c.env) * MIN_MS;
      let customStartMs: number | undefined;
      let customEndMs: number | undefined;

      if (body?.date_from) {
        const dFrom = new Date(`${body.date_from}T00:00:00.000Z`).getTime() - offMs;
        if (!Number.isNaN(dFrom)) customStartMs = dFrom;
      }
      if (body?.date_to) {
        const dTo = new Date(`${body.date_to}T23:59:59.999Z`).getTime() - offMs;
        if (!Number.isNaN(dTo)) customEndMs = dTo;
      }

      // If a specific shift is chosen on a date, narrow start/end to that shift window
      if (body?.shift_name && body?.date_from) {
        const shifts = parseShifts(cfg['DAILY_REPORT_SHIFTS']);
        const matched = shifts.find((s) => s.name === body.shift_name);
        if (matched) {
          const [sh, sm] = matched.start.split(':').map(Number);
          const [eh, em] = matched.end.split(':').map(Number);
          const baseStart = new Date(`${body.date_from}T00:00:00.000Z`).getTime() - offMs;
          customStartMs = baseStart + (sh * 60 + sm) * MIN_MS;
          const endOffsetDays = matched.end <= matched.start ? 1 : 0;
          customEndMs = baseStart + endOffsetDays * 86400000 + (eh * 60 + em) * MIN_MS;
        }
      }

      // PHASE23_CUTOFF: Daily / Incident follow the Daily Digest Cutoff, same period as the scheduled email (a named shift keeps its own hours)
      let cutoffLabel: string | undefined;
      const shiftNarrowed = !!(body?.shift_name && body?.date_from && parseShifts(cfg['DAILY_REPORT_SHIFTS']).some((s) => s.name === body.shift_name));
      if ((rType === 'daily' || rType === 'incident') && !shiftNarrowed) {
        let ownTime = (cfg['DAILY_REPORT_SEND_TIME'] || '20:00').trim();
        try { const v = String(((JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}') as any)[rType] || {}).send_time || '').trim(); if (/^\d{1,2}:\d{2}$/.test(v)) ownTime = v; } catch (_) { /* old single time */ } // PHASE25_OWN_TIME
        const cw = cutoffWindowForDates(c.env, ownTime, body?.date_from, body?.date_to, Date.now());
        customStartMs = cw.startMs; customEndMs = cw.endMs; cutoffLabel = cw.label;
      }
      const filterGuardId = body?.guard_id ? String(body.guard_id) : undefined;
      const shiftLabel = body?.shift_name ? String(body.shift_name) : undefined;
      let built: any;
      if (rType === 'route_completion') {
        // PHASE17_RC_PREVIEW: this card now builds the same "Route Completed" report that is emailed when a guard finishes a route
        const toMs = customEndMs ?? Date.now();
        const fromMs = customStartMs ?? (toMs - 24 * 3600000);
        let sq = supabase.from('patrol_sessions').select('id, round_id, guard_id, start_time, end_time, completed_route, status, paused_seconds')
          .eq('tenant_id', tenantId).eq('status', 'COMPLETED')
          .gte('end_time', new Date(fromMs).toISOString()).lte('end_time', new Date(toMs).toISOString());
        if (filterGuardId) sq = sq.eq('guard_id', filterGuardId);
        if (body?.round_id) sq = sq.eq('round_id', String(body.round_id));
        const { data: doneRuns } = await sq.order('end_time', { ascending: false }).limit(1);
        const run: any = doneRuns && doneRuns[0];
        if (!run) return c.json({ success: false, message: 'No completed route found in the selected dates. Choose dates (and a guard) that have a completed route.' }, 404);
        const rc: any = await dispatchRouteCompletionReport(c.env, tenantId, String(run.guard_id), run, String(run.end_time), true);
        if (!rc) return c.json({ success: false, message: 'Could not build the Route Completed report for that run.' }, 500);
        built = { subject: rc.subject, html: rc.html, filename: rc.filename, excelBase64: rc.excelBase64, reportData: undefined };
      } else {
        built = await generateTypedReport(supabase, c.env, tenantId, plantName, rType, customStartMs, customEndMs, shiftLabel, filterGuardId, cutoffLabel);
      }
      if (body?.pdf === true) {
        const pdfBase64 = await buildServerReportPdf(c.env, tenantId, built.html, undefined, built.savedMaps);
        return c.json({ success: true, filename: built.filename, pdfBase64 });
      }
      if (body?.preview || body?.download) {
        return c.json({
          success: true,
          subject: built.subject,
          html: built.html,
          filename: built.filename,
          excelBase64: built.excelBase64,
          reportData: built.reportData,
        });
      }
      let schedules: Record<string, { enabled: boolean; emails: string }> = {};
      try { schedules = JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}'); } catch {}
      const rawEmails = body?.recipients || schedules[rType]?.emails || cfg['DAILY_REPORT_EMAILS'] || '';
      const manualRule: MailRule = { ...(schedules[rType] || {}), emails: String(rawEmails) };
      if (typeof body?.cc === 'string') manualRule.cc = body.cc;
      if (typeof body?.bcc === 'string') manualRule.bcc = body.bcc;
      for (const k of ['plants_to', 'plants_cc', 'plants_bcc'] as const) if (Array.isArray(body?.[k])) (manualRule as any)[k] = body[k].map((x: any) => String(x));
      const mail = await resolveMailGroups(supabase, tenantId, manualRule);
      const recips = mail.to;
      if (recips.length === 0) {
        return c.json({ success: false, message: `No recipient email configured for ${rType} report.` }, 400);
      }
      const res = await sendReportEmail(
        c.env,
        tenantId,
        mail,
        built.subject,
        built.html,
        {
          filename: built.filename,
          contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          contentBase64: built.excelBase64,
        },
        typeof body?.pdfBase64 === 'string' && body.pdfBase64.length > 100 ? body.pdfBase64 : undefined,
        typeof body?.pdfFilename === 'string' && body.pdfFilename.trim() ? body.pdfFilename.trim() : undefined,
        undefined,
        built.savedMaps
      );
      if (!res.ok) return c.json({ success: false, message: res.error || 'Email send failed' }, 500);
      try {
        await supabase.from('daily_report_log').insert({
          tenant_id: tenantId,
          guard_id: `MANUAL_${rType.toUpperCase()}`,
          shift_name: `${rType.toUpperCase()} Report`,
          report_date: localDate(c.env, Date.now()),
          status: 'SENT',
          recipients: mailLogText(mail),
          sent_at: new Date().toISOString(),
        });
      } catch (_) {}
      return c.json({ success: true, sent: 1, message: `${rType.toUpperCase()} report sent to ${recips.join(', ')}` });
    }

    const wStartMs = new Date(startOfSiteDayISO(c.env)).getTime(), wEndMs = Date.now();
    const wStartISO = new Date(wStartMs).toISOString();
    const wEndISO = new Date(wEndMs).toISOString();

    let guards = await guardsActiveBetween(supabase, tenantId, wStartISO, wEndISO);
    if (body?.guard_id) guards = guards.filter((g) => g.guard_id === body.guard_id);
    if (guards.length === 0) return c.json({ success: true, empty: true, message: 'No guard has any activity today yet.' });

    // Recipients
    const recipientsSet = new Set<string>();
    for (const e of String(cfg['DAILY_REPORT_EMAILS'] || '').split(/[,;\s]+/)) {
      const ok = safeEmail(e);
      if (ok) recipientsSet.add(ok);
    }
    let dailyRule: MailRule | undefined; try { dailyRule = JSON.parse(cfg['REPORT_SCHEDULES_JSON'] || '{}').daily } catch (_) {}
    const mail = await resolveMailGroups(supabase, tenantId, { ...(dailyRule || {}), emails: '' }, [...recipientsSet]);
    const recipients = mail.to;
    if (recipients.length === 0) {
      return c.json({ success: false, message: 'No recipient email addresses configured in Daily Report settings.' }, 400);
    }

    // Parallel query: rounds, scans, and incidents
    const [roundsRes, scansRes, incListRes] = await Promise.all([
      supabase.from('rounds')
        .select('id, name, checkpoints, assigned_guards')
        .eq('tenant_id', tenantId),
      supabase.from('scans')
        .select('checkpoint_id, guard_id, round_id, scan_time, is_verified, distance_meters')
        .eq('tenant_id', tenantId)
        .gte('scan_time', wStartISO)
        .order('scan_time', { ascending: false })
        .limit(2000),
      supabase.from('incidents')
        .select('case_number, title, priority, status, reported_at, guard_id')
        .eq('tenant_id', tenantId)
        .gte('reported_at', wStartISO)
        .order('reported_at', { ascending: false })
        .limit(500)
    ]);

    const roundsList: any[] = roundsRes.data || [];
    const scansList: any[] = scansRes.data || [];
    const incList: any[] = incListRes.data || [];

    const guardMap = new Map<string, any>();
    for (const g of guards) guardMap.set(g.guard_id, g);

    // Group scans by round_id to compute route completion
    const scansByRound = new Map<string, any[]>();
    for (const s of scansList) {
      const rId = s.round_id || 'unknown';
      if (!scansByRound.has(rId)) scansByRound.set(rId, []);
      scansByRound.get(rId)!.push(s);
    }

    let completedRoutesCount = 0;
    const routeStats = roundsList.map((rnd) => {
      const rScans = scansByRound.get(rnd.id) || [];
      const totalCheckpoints = Array.isArray(rnd.checkpoints) ? rnd.checkpoints.length : 0;
      
      const scannedUnique = new Set(rScans.filter((s) => isReportScanVerified(s)).map((s) => s.checkpoint_id)).size;
      const isCompleted = totalCheckpoints > 0 && scannedUnique >= totalCheckpoints;
      if (isCompleted) completedRoutesCount++;

      const latestScan = rScans[0];
      const guardName = latestScan ? (guardMap.get(latestScan.guard_id)?.full_name || 'Assigned Guard') : (rnd.assigned_guards?.[0]?.full_name || 'Unassigned');

      return {
        id: rnd.id,
        name: rnd.name,
        guardName,
        scannedUnique,
        totalCheckpoints,
        scansCount: rScans.length,
        isCompleted,
        lastScanTime: latestScan?.scan_time ? new Date(latestScan.scan_time).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : '—'
      };
    });

    const totalVerifiedScans = scansList.filter((s) => isReportScanVerified(s)).length;
    const reportDateStr = localDate(c.env, wStartMs);
    const plantName = tenant?.name || 'Example Industrial Plant';
    const subject = `[Daily Digest] Security & Patrol Briefing - ${plantName} - ${reportDateStr}`;

    const cellHead = "padding:10px 12px;background:#f8fafc;font-size:11px;font-weight:700;color:#475569;text-transform:uppercase;letter-spacing:0.5px;border-bottom:1px solid #e2e8f0;text-align:left;";
    const cellRow = "padding:10px 12px;font-size:12px;color:#1e293b;border-bottom:1px solid #f1f5f9;vertical-align:middle;";

    const html = `
      <div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;max-width:760px;margin:0 auto;padding:24px;background:#f1f5f9;color:#0f172a;">
        <div style="background:#0f172a;color:#ffffff;padding:24px;border-radius:12px 12px 0 0;">
          <div style="font-size:11px;font-weight:bold;color:#38bdf8;text-transform:uppercase;letter-spacing:1px;margin-bottom:4px;">Rakshak Security Intelligence</div>
          <h2 style="margin:0;font-size:22px;font-weight:bold;color:#ffffff;">${esc(plantName)} - Daily Patrol Digest</h2>
          <p style="margin:6px 0 0;font-size:13px;color:#94a3b8;">Shift Date: <strong>${esc(reportDateStr)}</strong> | Automated Consolidated Briefing</p>
        </div>

        <div style="background:#ffffff;padding:24px;border:1px solid #e2e8f0;border-top:none;border-radius:0 0 12px 12px;">
          <!-- KPI Executive Summary -->
          <table style="width:100%;border-collapse:collapse;margin-bottom:28px;">
            <tr>
              <td style="padding:14px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:10px;text-align:center;width:24%;">
                <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Active Personnel</div>
                <div style="font-size:24px;font-weight:800;color:#0f172a;margin-top:4px;">${guards.length}</div>
              </td>
              <td style="width:2%;"></td>
              <td style="padding:14px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:10px;text-align:center;width:24%;">
                <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Routes Done</div>
                <div style="font-size:24px;font-weight:800;color:${completedRoutesCount > 0 ? '#16a34a' : '#0f172a'};margin-top:4px;">${completedRoutesCount} / ${roundsList.length}</div>
              </td>
              <td style="width:2%;"></td>
              <td style="padding:14px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:10px;text-align:center;width:24%;">
                <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">QR Stops Verified</div>
                <div style="font-size:24px;font-weight:800;color:#2563eb;margin-top:4px;">${totalVerifiedScans}</div>
              </td>
              <td style="width:2%;"></td>
              <td style="padding:14px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:10px;text-align:center;width:24%;">
                <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Incidents</div>
                <div style="font-size:24px;font-weight:800;color:${incList.length > 0 ? '#dc2626' : '#16a34a'};margin-top:4px;">${incList.length}</div>
              </td>
            </tr>
          </table>

          <!-- Patrol Routes Completed Section -->
          <div style="margin-bottom:28px;">
            <h3 style="margin:0 0 10px;font-size:14px;font-weight:bold;color:#0f172a;text-transform:uppercase;letter-spacing:0.5px;">
              Route Completion & Checkpoint Progress
            </h3>
            <table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;border-radius:8px;overflow:hidden;">
              <thead>
                <tr>
                  <th style="${cellHead}">Route / Beat</th>
                  <th style="${cellHead}">Active Guard</th>
                  <th style="${cellHead}">Checkpoints</th>
                  <th style="${cellHead}">Last Activity</th>
                  <th style="${cellHead}">Status</th>
                </tr>
              </thead>
              <tbody>
                ${routeStats.length === 0 ? `
                  <tr><td colspan="5" style="${cellRow}text-align:center;color:#64748b;">No patrol routes registered.</td></tr>
                ` : routeStats.map((r) => `
                  <tr>
                    <td style="${cellRow}font-weight:600;color:#0f172a;">${esc(r.name)}</td>
                    <td style="${cellRow}color:#475569;">${esc(r.guardName)}</td>
                    <td style="${cellRow}">
                      <strong>${r.scannedUnique}</strong> of ${r.totalCheckpoints} stops
                    </td>
                    <td style="${cellRow}font-family:monospace;color:#64748b;">${esc(r.lastScanTime)}</td>
                    <td style="${cellRow}">
                      ${r.isCompleted ? `
                        <span style="display:inline-block;padding:2px 8px;border-radius:999px;background:#dcfce7;color:#15803d;font-size:11px;font-weight:700;">Completed</span>
                      ` : r.scannedUnique > 0 ? `
                        <span style="display:inline-block;padding:2px 8px;border-radius:999px;background:#fef3c7;color:#b45309;font-size:11px;font-weight:700;">In Progress</span>
                      ` : `
                        <span style="display:inline-block;padding:2px 8px;border-radius:999px;background:#f1f5f9;color:#64748b;font-size:11px;font-weight:700;">Pending</span>
                      `}
                    </td>
                  </tr>
                `).join('')}
              </tbody>
            </table>
          </div>

          <!-- Incidents Section -->
          <div style="margin-bottom:28px;">
            <h3 style="margin:0 0 10px;font-size:14px;font-weight:bold;color:#0f172a;text-transform:uppercase;letter-spacing:0.5px;">
              Incident & Exception Log
            </h3>
            ${incList.length === 0 ? `
              <div style="background:#f0fdf4;border:1px solid #bbf7d0;padding:14px 18px;border-radius:8px;">
                <span style="color:#16a34a;font-weight:bold;font-size:13px;">✔ No security, safety, or breach incidents logged during this shift.</span>
              </div>
            ` : `
              <table style="width:100%;border-collapse:collapse;border:1px solid #fed7aa;border-radius:8px;overflow:hidden;">
                <thead>
                  <tr style="background:#fff7ed;">
                    <th style="${cellHead}color:#9a3412;">Case #</th>
                    <th style="${cellHead}color:#9a3412;">Time</th>
                    <th style="${cellHead}color:#9a3412;">Severity</th>
                    <th style="${cellHead}color:#9a3412;">Incident Title</th>
                    <th style="${cellHead}color:#9a3412;">Status</th>
                  </tr>
                </thead>
                <tbody>
                  ${incList.map((inc: any) => `
                    <tr>
                      <td style="${cellRow}font-family:monospace;font-weight:bold;color:#c2410c;">${inc.case_number ? 'RKS-' + String(inc.case_number).padStart(6, '0') : '—'}</td>
                      <td style="${cellRow}font-family:monospace;color:#64748b;">${inc.reported_at ? new Date(inc.reported_at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : '—'}</td>
                      <td style="${cellRow}">
                        <span style="display:inline-block;padding:2px 7px;border-radius:4px;font-size:10px;font-weight:bold;background:${inc.priority === 'CRITICAL' || inc.priority === 'HIGH' ? '#fee2e2;color:#991b1b;' : '#fef3c7;color:#92400e;'}">
                          ${esc(inc.priority || 'NORMAL')}
                        </span>
                      </td>
                      <td style="${cellRow}font-weight:600;color:#0f172a;">${esc(inc.title)}</td>
                      <td style="${cellRow}font-weight:600;color:#475569;">${esc(inc.status || 'OPEN')}</td>
                    </tr>
                  `).join('')}
                </tbody>
              </table>
            `}
          </div>

          <!-- Guards On Duty Section -->
          <div style="margin-bottom:20px;">
            <h3 style="margin:0 0 10px;font-size:14px;font-weight:bold;color:#0f172a;text-transform:uppercase;letter-spacing:0.5px;">
              Active Personnel Roster
            </h3>
            <table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;border-radius:8px;overflow:hidden;">
              <thead>
                <tr>
                  <th style="${cellHead}">Guard Name</th>
                  <th style="${cellHead}">Employee Code</th>
                  <th style="${cellHead}">Contact</th>
                  <th style="${cellHead}">Shift Status</th>
                </tr>
              </thead>
              <tbody>
                ${guards.map((g) => `
                  <tr>
                    <td style="${cellRow}font-weight:bold;color:#0f172a;">${esc(g.full_name)}</td>
                    <td style="${cellRow}font-family:monospace;color:#64748b;">${esc(g.employee_code || '—')}</td>
                    <td style="${cellRow}color:#475569;">${esc(g.phone || '—')}</td>
                    <td style="${cellRow}"><span style="display:inline-block;padding:2px 8px;border-radius:999px;background:#dcfce7;color:#15803d;font-size:11px;font-weight:700;">Active On Duty</span></td>
                  </tr>
                `).join('')}
              </tbody>
            </table>
          </div>

          <!-- Attachment Notice -->
          <div style="margin-top:24px;padding:14px;background:#f0fdf4;border-radius:8px;border:1px solid #bbf7d0;font-size:12px;color:#166534;">
            📎 <strong>Excel Report Attached:</strong> <code>Daily_Patrol_Report_${esc(reportDateStr)}.xlsx</code> contains individual checkpoint GPS timestamps, distance verifications, and complete logs.
          </div>
        </div>
      </div>
    `;

    if (body?.preview) {
      return c.json({ success: true, subject, html, guards: guards.length });
    }

    // Build the Excel workbook
    const guardSummaryRows = guards.map((g) => ({
      'Guard Name': g.full_name,
      'Employee Code': g.employee_code || '—',
      'Phone': g.phone || '—',
      'Status': 'Active On Duty',
      'Date': reportDateStr
    }));

    const scanRows = scansList.map((s: any, idx: number) => {
      const g = guardMap.get(s.guard_id);
      return {
        'Index': idx + 1,
        'Scan Time': s.scan_time ? new Date(s.scan_time).toLocaleString() : '—',
        'Guard Name': g?.full_name || s.guard_id,
        'Employee Code': g?.employee_code || '—',
        'Checkpoint ID': s.checkpoint_id,
        'Verified': isReportScanVerified(s) ? 'Yes' : 'No',
        'Distance (m)': s.distance_meters != null ? Number(s.distance_meters).toFixed(1) : '—'
      };
    });

    const incidentRows = incList.map((i: any) => {
      const g = guardMap.get(i.guard_id);
      return {
        'Case #': i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—',
        'Reported Time': i.reported_at ? new Date(i.reported_at).toLocaleString() : '—',
        'Reported By': g?.full_name || '—',
        'Severity': i.priority || 'NORMAL',
        'Title': i.title || '—',
        'Status': i.status || 'OPEN'
      };
    });

    const wb = XLSX.utils.book_new();
    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(guardSummaryRows), 'Guards Summary');
    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(scanRows.length > 0 ? scanRows : [{ 'Notice': 'No scans recorded today' }]), 'Checkpoint Scans');
    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(incidentRows.length > 0 ? incidentRows : [{ 'Notice': 'No incidents logged today' }]), 'Incidents');

    const excelBase64 = XLSX.write(wb, { type: 'base64', bookType: 'xlsx' });
    const filename = `Daily_Patrol_Report_${reportDateStr}.xlsx`;

    const res = await sendReportEmail(c.env, tenantId, mail, subject, html, {
      filename,
      contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      contentBase64: excelBase64
    });

    if (!res.ok) {
      return c.json({ success: false, message: res.error || 'Failed to send consolidated email' }, 500);
    }

    try {
      await supabase.from('daily_report_log').insert({
        tenant_id: tenantId,
        guard_id: guards[0].guard_id,
        shift_name: 'Consolidated Day Digest',
        report_date: reportDateStr,
        status: 'SENT',
        recipients: mailLogText(mail),
        sent_at: new Date().toISOString()
      });
    } catch (_) {}

    return c.json({ success: true, sent: 1, guards: guards.length, message: `Consolidated briefing sent to ${recipients.length} recipient(s) with Excel attachment.` });
  } catch (error: any) {
    console.error('send-now error:', error);
    return c.json({ success: false, message: error?.message || 'Could not send consolidated report' }, 500);
  }
});

app.get('/api/v1/daily-reports/log', async (c) => {
  try {
    const tenantId = reportTenant(c);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    const supabase = getSupabase(c.env);
    const { data } = await supabase.from('daily_report_log').select('guard_id, shift_name, report_date, status, recipients, error, sent_at, created_at')
      .eq('tenant_id', tenantId).order('created_at', { ascending: false }).limit(40);
    const rows: any[] = data || [];
    const names = new Map<string, string>();
    const ids = [...new Set(rows.map((r) => r.guard_id))];
    if (ids.length > 0) {
      const { data: gs } = await supabase.from('guards').select('guard_id, full_name').in('guard_id', ids);
      for (const g of gs || []) names.set(g.guard_id, g.full_name);
    }
    return c.json({ success: true, log: rows.map((r) => ({ ...r, guard_name: names.get(r.guard_id) || (String(r.guard_id || '').startsWith('AUTO_') ? 'Automated Schedule' : String(r.guard_id || '').startsWith('MANUAL_') ? 'Manual Dispatch' : 'Consolidated Report') })) });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// =====================================================================
// DASHBOARD SUMMARY (admins): one call that feeds the Overview page.
// A block is null when the industry did not buy that module, so the UI never shows it.
// =====================================================================
app.get('/api/v1/dashboard/summary', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const tenant = scopeTenant(c);
    const isSuper = a.tier === 'SUPER_ADMIN';
    const wantPatrol = isSuper || a.access.visible_modules.module_patrol === true;
    const wantIncidents = isSuper || a.access.visible_modules.module_incidents === true;

    const offsetMin = siteOffsetMinutes(c.env);
    const dayStart = startOfSiteDayISO(c.env);
    const dateKey = (ts: number) => new Date(ts + offsetMin * 60000).toISOString().slice(0, 10);

    const out: any = { success: true, generated_at: new Date().toISOString(), guards: null, patrol: null, incidents: null };

    // ---- people ----
    const { data: people } = await applyTenant(supabase.from('guards').select('guard_id, is_active, is_guest, tier'), tenant);
    const field = (people || []).filter((g: any) => g.tier === 'USER');
    out.guards = { total: field.length, active: field.filter((g: any) => g.is_active !== false).length, guests: field.filter((g: any) => g.is_guest === true).length };

    // ---- patrol ----
    if (wantPatrol) {
      const [board, scansRes, activeRes, completedSessionsRes] = await Promise.all([
        computeRouteBoard(supabase, c.env, tenant, null),
        applyTenant(supabase.from('scans').select('*', { count: 'exact', head: true }), tenant).gte('scan_time', dayStart),
        applyTenant(supabase.from('patrol_sessions').select('guard_id'), tenant).eq('status', 'ACTIVE'),
        applyTenant(supabase.from('patrol_sessions').select('round_id, completed_route, end_time, start_time, status'), tenant)
          .or('completed_route.eq.true,status.eq.COMPLETED')
          .gte('start_time', dayStart),
      ]);

      // Collect round/route IDs that completed at least one run today
      const routesDoneTodayIds = new Set(
        (completedSessionsRes.data || []).map((s: any) => s.round_id).filter(Boolean)
      );

      // Route is counted completed today if marked DONE on board OR completed earlier today
      const uniqueDoneRoutes = new Set([
        ...board.filter((r: any) => r.status === 'DONE').map((r: any) => r.id),
        ...Array.from(routesDoneTodayIds)
      ]);

      const count = (st: string) => board.filter((r: any) => r.status === st).length;
      out.patrol = {
        routes_total: board.length,
        routes_done: uniqueDoneRoutes.size,
        routes_in_progress: count('IN_PROGRESS'),
        routes_paused: count('PAUSED'),
        routes_partial: count('PARTIAL'),
        routes_pending: count('PENDING'),
        active_guards: new Set((activeRes.data || []).map((x: any) => x.guard_id)).size,
        scans_today: scansRes.count ?? 0,
        routes: board.slice(0, 20).map((r: any) => ({
          id: r.id, name: r.name, status: r.status, done_by: r.done_by, done_at: r.done_at,
          on_it: r.on_it, paused_by: r.paused_by, progress: r.progress,
        })),
      };
    }

    // ---- incidents ----
    if (wantIncidents) {
      const sevenDaysAgo = new Date(Date.now() - 8 * 86400000).toISOString();
      const [totalRes, resolvedRes, openRes, weekRes, recentRes] = await Promise.all([
        applyTenant(supabase.from('incidents').select('*', { count: 'exact', head: true }), tenant),
        applyTenant(supabase.from('incidents').select('*', { count: 'exact', head: true }), tenant).in('status', ['RESOLVED', 'CLOSED']),
        applyTenant(supabase.from('incidents').select('priority, plant_name'), tenant).not('status', 'in', '(RESOLVED,CLOSED)').limit(2000),
        applyTenant(supabase.from('incidents').select('reported_at'), tenant).gte('reported_at', sevenDaysAgo).limit(3000),
        applyTenant(supabase.from('incidents').select('client_incident_id, case_number, title, priority, status, reported_at, guard_id'), tenant).order('reported_at', { ascending: false }).limit(6),
      ]);

      const byPriority: Record<string, number> = { P1: 0, P2: 0, P3: 0, P4: 0 };
      const byPlantMap = new Map<string, number>();
      if (tenant) {
        try {
          const pRows = await ensureTenantPlants(supabase, tenant);
          for (const p of pRows || []) {
            if (p.is_active !== false && p.name) byPlantMap.set(String(p.name).trim(), 0);
          }
        } catch {}
      }
      for (const r of openRes.data || []) {
        const p = String(r.priority || 'P3').slice(0, 2);
        byPriority[p] = (byPriority[p] || 0) + 1;
        const pName = String(r.plant_name || '').trim() || 'Unassigned Plant';
        byPlantMap.set(pName, (byPlantMap.get(pName) || 0) + 1);
      }
      const openByPlant = [...byPlantMap.entries()]
        .map(([plant_name, count]) => ({ plant_name, count }))
        .sort((a, b) => b.count - a.count || a.plant_name.localeCompare(b.plant_name));

      const buckets = new Map<string, number>();
      for (let i = 6; i >= 0; i--) buckets.set(dateKey(Date.now() - i * 86400000), 0);
      for (const r of weekRes.data || []) {
        const k = dateKey(new Date(r.reported_at).getTime());
        if (buckets.has(k)) buckets.set(k, (buckets.get(k) || 0) + 1);
      }

      const recent: any[] = recentRes.data || [];
      const gids = [...new Set(recent.map((r) => r.guard_id).filter(Boolean))];
      const reporter = new Map<string, string>();
      if (gids.length > 0) {
        const { data: gs } = await supabase.from('guards').select('guard_id, full_name').in('guard_id', gids);
        for (const g of gs || []) reporter.set(g.guard_id, g.full_name);
      }

      const total = totalRes.count ?? 0, resolved = resolvedRes.count ?? 0;
      out.incidents = {
        total,
        resolved,
        open: Math.max(0, total - resolved),
        open_by_priority: byPriority,
        open_by_plant: openByPlant,
        last7: [...buckets.entries()].map(([date, count]) => ({ date, count })),
        recent: recent.map((r) => ({
          id: r.client_incident_id,
          case_number: r.case_number ?? null,
          title: r.title,
          priority: r.priority,
          status: r.status,
          reported_at: r.reported_at,
          reporter: r.guard_id ? reporter.get(r.guard_id) || null : null,
        })),
      };
    }

    return c.json(out);
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Could not load the overview') }, 500);
  }
});

// Super Admin only: lightweight Supabase keepalive ping & heartbeat status (404 for all other tiers)
async function pingSupabaseKeepalive(env: Bindings, trigger: 'CRON' | 'MANUAL') {
  const supabase = getSupabase(env);
  const started = Date.now();
  const { count, error } = await supabase.from('tenants').select('id', { count: 'exact', head: true });
  if (error) throw error;
  const record = {
    ok: true,
    trigger,
    last_ping_at: new Date().toISOString(),
    latency_ms: Date.now() - started,
    tenants_checked: count ?? 0,
    schedule: 'Every 2 days (06:00 UTC)',
  };
  if (env.R2_BUCKET) {
    await env.R2_BUCKET.put('_system/supabase-keepalive.json', JSON.stringify(record), {
      httpMetadata: { contentType: 'application/json' },
    });
  }
  return record;
}

app.get('/api/v1/super-admin/keepalive', async (c) => {
  try {
    const obj = c.env.R2_BUCKET ? await c.env.R2_BUCKET.get('_system/supabase-keepalive.json') : null;
    if (!obj) {
      return c.json({
        success: true,
        status: null,
        schedule: 'Every 2 days (06:00 UTC)',
      });
    }
    const status = await obj.json();
    return c.json({ success: true, status });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

app.post('/api/v1/super-admin/keepalive', async (c) => {
  try {
    const status = await pingSupabaseKeepalive(c.env, 'MANUAL');
    return c.json({ success: true, status });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// Reports WHAT KIND of database key the Worker is using. Never returns the key or any part of it.
app.get('/api/v1/super-admin/diagnostics', async (c) => {
  const key = String(c.env.SUPABASE_SERVICE_ROLE_KEY || '').trim();
  let kind = 'unknown';
  if (key.startsWith('sb_secret_')) kind = 'sb_secret';
  else if (key.startsWith('sb_publishable_')) kind = 'sb_publishable';
  else if (key.split('.').length === 3) {
    try {
      const payload = JSON.parse(atob(key.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')));
      kind = payload.role === 'service_role' ? 'service_role' : payload.role === 'anon' ? 'anon' : 'unknown';
    } catch {}
  }
  const bypassesRls = kind === 'service_role' || kind === 'sb_secret';
  return c.json({
    success: true,
    key_kind: kind,
    bypasses_rls: bypassesRls,
    message: bypassesRls
      ? 'OK: the server uses a key that bypasses row-level security.'
      : 'The server is using a PUBLIC database key. Replace SUPABASE_SERVICE_ROLE_KEY with the service_role key.',
  });
});

// Converts any remaining plain-text passwords to PBKDF2 hashes, a few per call (hashing is CPU heavy).
app.get('/api/v1/super-admin/password-hashing', async (c) => {
  const supabase = getSupabase(c.env);
  const { count } = await supabase.from('guards').select('guard_id', { count: 'exact', head: true }).not('password_hash', 'like', 'pbkdf2$%');
  return c.json({ success: true, plaintext_remaining: count ?? 0 });
});
app.post('/api/v1/super-admin/password-hashing', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data: rows } = await supabase.from('guards').select('guard_id, password_hash').not('password_hash', 'like', 'pbkdf2$%').limit(5);
    for (const r of rows || []) {
      if (!r.password_hash) continue;
      await supabase.from('guards').update({ password_hash: await hashPassword(String(r.password_hash)) }).eq('guard_id', r.guard_id);
    }
    const { count } = await supabase.from('guards').select('guard_id', { count: 'exact', head: true }).not('password_hash', 'like', 'pbkdf2$%');
    return c.json({ success: true, hashed: (rows || []).length, plaintext_remaining: count ?? 0 });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// The QR secret never leaves the server: the console asks us for the signed QR link of a checkpoint.
app.get('/api/v1/checkpoints/:id/qr', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data: cp } = await supabase.from('checkpoints').select('checkpoint_id, lat, lng').eq('checkpoint_id', c.req.param('id')).maybeSingle();
    if (!cp) return c.json({ success: false, message: 'Not Found' }, 404);
    const data = `${cp.checkpoint_id}|${cp.lat}|${cp.lng}`;
    const signature = CryptoJS.HmacSHA256(data, c.env.QR_SECRET).toString(CryptoJS.enc.Hex);
    await supabase.from('checkpoints').update({ qr_payload: `${data}|${signature}` }).eq('checkpoint_id', cp.checkpoint_id);
    return c.json({ success: true, payload: `rakshak://cp?id=${cp.checkpoint_id}&lat=${cp.lat}&lng=${cp.lng}&s=${signature}` });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

// Run after rotating QR_SECRET: re-signs every checkpoint so QR codes made with the old secret stop working.
app.post('/api/v1/super-admin/resign-checkpoints', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const { data: cps, error } = await supabase.from('checkpoints').select('checkpoint_id, lat, lng').range(0, 999);
    if (error) throw error;
    const list = cps || [];
    for (let i = 0; i < list.length; i += 25) {
      await Promise.all(list.slice(i, i + 25).map((cp: any) => {
        const data = `${cp.checkpoint_id}|${cp.lat}|${cp.lng}`;
        const signature = CryptoJS.HmacSHA256(data, c.env.QR_SECRET).toString(CryptoJS.enc.Hex);
        return supabase.from('checkpoints').update({ qr_payload: `${data}|${signature}` }).eq('checkpoint_id', cp.checkpoint_id);
      }));
    }
    return c.json({ success: true, resigned: list.length, more_may_exist: list.length === 1000 });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error) }, 500);
  }
});

app.get('/api/v1/super-admin/tenants', async (c) => {
  try {
    const supabase = getSupabase(c.env)
    const { data, error } = await supabase.from('tenants').select('*').order('created_at', { ascending: false })
    if (error) throw error
    return c.json({ success: true, tenants: data || [] })
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500)
  }
})

app.post('/api/v1/super-admin/tenants', async (c) => {
  try {
    const body = await c.req.json()
    const name = String(body.name || '').trim()
    if (!name) return c.json({ success: false, message: 'Tenant name is required.' }, 400)
    const supabase = getSupabase(c.env)
    const { data, error } = await supabase
      .from('tenants')
      .insert([{
        name,
        // tenants.code is NOT NULL + unique in this database: derive a short readable one from the name.
        code: (name.toUpperCase().replace(/[^A-Z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 20) || 'TENANT') + '-' + crypto.randomUUID().slice(0, 4).toUpperCase(),
        status: 'ACTIVE',
        features: normalizeTenantFeatures(body.features),
      }])
      .select().single()
    if (error) throw error
    return c.json({ success: true, tenant: data }, 201)
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500)
  }
})

app.patch('/api/v1/super-admin/tenants/:id', async (c) => {
  try {
    const body = await c.req.json()
    const supabase = getSupabase(c.env)
    const patch: Record<string, any> = { updated_at: new Date().toISOString() }
    if (body.features !== undefined) patch.features = normalizeTenantFeatures(body.features)
    if (body.status !== undefined) {
      if (!['ACTIVE', 'SUSPENDED'].includes(body.status)) return c.json({ success: false, message: 'Invalid status.' }, 400)
      patch.status = body.status
    }
    if (body.name !== undefined) patch.name = String(body.name).trim()
    if (body.qr_legacy_days !== undefined) { // Super Admin: accept this industry's OLD QR codes for N days (0 = off)
      const days = Number(body.qr_legacy_days)
      if (!Number.isFinite(days) || days < 0 || days > 90) return c.json({ success: false, message: 'Choose 0 to 90 days.' }, 400)
      patch.qr_legacy_until = days > 0 ? new Date(Date.now() + days * 86400000).toISOString() : null
    }
    if (body.address !== undefined) patch.address = body.address ? String(body.address).trim() : null
    if (body.logo_base64 !== undefined) {
      if (!body.logo_base64) {
        patch.logo_url = null
      } else {
        const origin = new URL(c.req.url).origin
        let uploaded = null;
        if (c.env.R2_BUCKET) {
          uploaded = await storeBrandLogo(c.env.R2_BUCKET, origin, c.req.param('id'), body.logo_base64);
        }
        if (!uploaded) return c.json({ success: false, message: 'Invalid logo. Use PNG, JPG, or SVG under 5MB.' }, 400)
        patch.logo_url = uploaded
      }
    } else if (body.logo_url !== undefined) {
      patch.logo_url = body.logo_url ? String(body.logo_url).trim() : null
    }
    if (body.guest_join_code !== undefined) {
      const code = String(body.guest_join_code || '').trim()
      if (code && !/^[A-Za-z0-9]{6,12}$/.test(code)) {
        return c.json({ success: false, message: 'Site code must be 6-12 letters or digits.' }, 400)
      }
      patch.guest_join_code = code || null
    }
    const { data, error } = await supabase.from('tenants').update(patch).eq('id', c.req.param('id')).select('*').single()
    if (error) throw error

    // Downgrade cascade: strip revoked features from every guard override in this tenant.
    if (body.features !== undefined) {
      const { data: members } = await supabase.from('guards').select('guard_id, app_permissions').eq('tenant_id', c.req.param('id')).not('app_permissions', 'is', null)
      for (const m of members || []) {
        await supabase.from('guards').update({ app_permissions: clampToTenant(patch.features, m.app_permissions) }).eq('guard_id', m.guard_id)
      }
    }
    return c.json({ success: true, tenant: data })
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500)
  }
})

// Create the Industry Admin (CSO / plant head) for a tenant
app.post('/api/v1/super-admin/tenants/:id/admins', async (c) => {
  try {
    const b = await c.req.json()
    if (!b.employee_code || !b.full_name || !b.password || String(b.password).length < 8) {
      return c.json({ success: false, message: 'employee_code, full_name and a password of 8+ characters are required.' }, 400)
    }
    const supabase = getSupabase(c.env)
    const { data: dup } = await supabase.from('guards').select('guard_id').eq('employee_code', String(b.employee_code).trim()).maybeSingle()
    if (dup) return c.json({ success: false, message: 'Employee code already exists.' }, 400)
    const { data, error } = await supabase.from('guards').insert([{
      full_name: String(b.full_name).trim(),
      employee_code: String(b.employee_code).trim(),
      password_hash: await hashPassword(String(b.password)),
      role: b.role || 'Chief Security Officer',
      tier: 'INDUSTRY_ADMIN',
      tenant_id: c.req.param('id'),
      is_active: true,
    }]).select('guard_id, full_name, employee_code, role, tier, tenant_id').single()
    if (error) throw error
    return c.json({ success: true, admin: data }, 201)
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error) }, 500)
  }
})

app.post('/api/v1/guards', async (c) => {
  try {
    const body = await c.req.json();
    const parsed = createGuardSchema.parse(body);
    const supabase = getSupabase(c.env);
    const caller = c.get('auth');

    // Tenant comes from the caller, never from the request body (except for the platform owner).
    const newTenantId = caller.tier === 'SUPER_ADMIN' ? (parsed.tenant_id || null) : caller.tenant_id;
    if (!newTenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    // Only the platform owner can mint admins, and only via /super-admin/tenants/:id/admins. Everything here is a USER.
    const newTier = caller.tier === 'SUPER_ADMIN' && parsed.tier === 'INDUSTRY_ADMIN' ? 'INDUSTRY_ADMIN' : 'USER'; // only the platform owner can mint admins
    const tenantRaw = await rawTenantFeatures(supabase, newTenantId);
    const clampedPerms = parsed.app_permissions ? clampToTenant(tenantRaw, parsed.app_permissions) : null;

    const { data: existing } = await supabase
      .from('guards')
      .select('guard_id')
      .eq('employee_code', parsed.employee_code.trim())
      .maybeSingle();

    if (existing) {
      return c.json({ success: false, message: 'A guard with this employee code already exists.' }, 400);
    }

    const roundIds = parsed.assigned_round_ids !== undefined
      ? parsed.assigned_round_ids
      : (parsed.assigned_round_id ? [parsed.assigned_round_id] : []);
    const primaryRoundId = roundIds[0] || null;

    const cleanEmail = parsed.email ? parsed.email.trim() : null;
    const cleanPhone = parsed.phone ? parsed.phone.trim() : null;

    const insertPayload: Record<string, any> = {
      full_name: parsed.full_name.trim(),
      employee_code: parsed.employee_code.trim(),
      email: cleanEmail,
      phone: cleanPhone,
      password_hash: await hashPassword(parsed.password),
      tier: newTier,
      role: parsed.role,
      site_location: parsed.site_location,
      shift_timing: parsed.shift_timing,
      assigned_plants: parsed.assigned_plants || [],
      assigned_round_id: primaryRoundId,
      assigned_round_ids: roundIds,
      reporting_to: parsed.reporting_to,
      is_active: true,
      tenant_id: newTenantId,
      app_permissions: clampedPerms
    };

    let { data: newGuard, error } = await supabase
      .from('guards')
      .insert([insertPayload])
      .select()
      .single();

    if (error) {
      const basePayload: Record<string, any> = {
        full_name: parsed.full_name.trim(),
        employee_code: parsed.employee_code.trim(),
        password_hash: insertPayload.password_hash,
        tier: newTier,
        tenant_id: newTenantId,
        role: parsed.role,
        site_location: parsed.site_location,
        shift_timing: parsed.shift_timing,
        assigned_round_id: primaryRoundId,
        reporting_to: parsed.reporting_to,
        is_active: true,
      };
      const retry = await supabase.from('guards').insert([basePayload]).select().single();
      if (retry.error) throw retry.error;
      newGuard = retry.data;
    }

    if (newGuard?.guard_id) {
      await saveGuardExtendedProfile(supabase, newGuard.guard_id, {
        email: cleanEmail,
        phone: cleanPhone,
        assigned_plants: parsed.assigned_plants || [],
        app_permissions: clampedPerms,
        limit_to_plants: parsed.limit_to_plants === true,
        web_console: parsed.web_console === true
      });
    }

    const hybrid = await resolveEffectivePermissions(supabase, newGuard.role || 'Guard', clampedPerms);

    return c.json({
      success: true,
      guard: {
        ...newGuard,
        email: cleanEmail,
        phone: cleanPhone,
        password_hash: undefined,
        app_permissions: resolveAccess(tenantRaw, hybrid.permissions).active_permissions,
        is_custom_override: hybrid.is_custom_override
      },
    }, 201);
  } catch (error: any) {
    if (error instanceof z.ZodError) {
      return c.json({ success: false, message: error.errors[0]?.message || 'Invalid format' }, 400);
    }
    return c.json({ success: false, message: errMsg(error, 'Failed to create guard') }, 500);
  }
});

app.patch('/api/v1/guards/:id', async (c) => {
  try {
    const guardId = c.req.param('id');
    const body = await c.req.json();
    const parsed = updateGuardSchema.parse(body);
    const supabase = getSupabase(c.env);
    const caller = c.get('auth');

    const { data: targetRow } = await supabase.from('guards').select('guard_id, tier, tenant_id').eq('guard_id', guardId).maybeSingle();
    if (!targetRow || (caller.tier !== 'SUPER_ADMIN' && (targetRow.tenant_id !== caller.tenant_id || targetRow.tier !== 'USER'))) {
      return c.json({ success: false, message: 'Not Found' }, 404);
    }
    if (parsed.app_permissions) {
      parsed.app_permissions = clampToTenant(await rawTenantFeatures(supabase, targetRow.tenant_id), parsed.app_permissions) as any;
    }

    const updates: Record<string, any> = {};

    // Access level (tier) and industry can only be changed by the platform Super Admin.
    let effectiveTenant: string | null = targetRow.tenant_id;
    if (parsed.tier !== undefined || (parsed.tenant_id && parsed.tenant_id !== targetRow.tenant_id)) {
      if (caller.tier !== 'SUPER_ADMIN') {
        return c.json({ success: false, message: 'Only the platform super admin can change access level or industry.' }, 403);
      }
      if (targetRow.tier === 'SUPER_ADMIN') {
        return c.json({ success: false, message: 'The platform super admin account cannot be changed here.' }, 400);
      }
    }
    if (parsed.tier !== undefined) updates.tier = parsed.tier;
    if (parsed.tenant_id && parsed.tenant_id !== targetRow.tenant_id) {
      const { data: newTenant } = await supabase.from('tenants').select('id').eq('id', parsed.tenant_id).maybeSingle();
      if (!newTenant) return c.json({ success: false, message: 'Industry not found.' }, 404);
      updates.tenant_id = parsed.tenant_id;
      updates.assigned_round_id = null;     // routes belong to the old industry
      updates.assigned_round_ids = [];
      updates.app_permissions = null;       // allocations were made against the old industry's licence
      effectiveTenant = parsed.tenant_id;
    }

    // Assigned routes must belong to the person's own industry.
    const wantedRoundIds = parsed.assigned_round_ids ?? (parsed.assigned_round_id ? [parsed.assigned_round_id] : []);
    if (wantedRoundIds.length > 0) {
      const { data: found } = await supabase.from('rounds').select('id, tenant_id').in('id', wantedRoundIds);
      // A route that belongs to ANOTHER industry is refused. A route that no longer exists (deleted) is simply dropped.
      if ((found || []).some((r: any) => r.tenant_id !== effectiveTenant)) {
        return c.json({ success: false, message: 'One or more routes belong to another industry.' }, 400);
      }
      const valid = (found || []).map((r: any) => r.id);
      if (parsed.assigned_round_ids !== undefined) parsed.assigned_round_ids = valid as any;
      parsed.assigned_round_id = valid[0] ?? null;
    }
    const extUpdates: Partial<GuardExtendedProfile> = {};
    let plantsForAssignmentSync: any[] | null = null;
    let normalizedRequestedPlants: Set<string> | null = null;
    if (parsed.assigned_plants !== undefined) {
      const requestedNames = Array.from(new Set(parsed.assigned_plants.map((name: string) => String(name || '').trim()).filter(Boolean)));
      const tenantIdForPlants = effectiveTenant || targetRow.tenant_id;
      let plantsQuery = supabase.from('plants').select('id, name, assigned_guard_ids, tenant_id');
      if (tenantIdForPlants) {
        plantsQuery = plantsQuery.eq('tenant_id', tenantIdForPlants);
      }
      const { data: tenantPlants, error: plantsError } = await plantsQuery;
      if (plantsError) throw plantsError;

      const matchedNames = new Set(
        (tenantPlants || []).map((plant: any) => String(plant.name || '').trim().toLocaleLowerCase())
      );

      // Also include any plants saved under CUSTOM_PLANTS config if present
      const { data: customPlantCfg } = await supabase
        .from('admin_configs')
        .select('config_value')
        .eq('config_key', 'CUSTOM_PLANTS')
        .maybeSingle();
      if (customPlantCfg?.config_value) {
        try {
          const parsedCustom = JSON.parse(customPlantCfg.config_value);
          if (Array.isArray(parsedCustom)) {
            parsedCustom.forEach((p: any) => {
              if (typeof p === 'string' && p.trim()) {
                matchedNames.add(p.trim().toLocaleLowerCase());
              }
            });
          }
        } catch {}
      }

      // Allow both DB plants and custom plant names; sync matching DB plant rows below.
      plantsForAssignmentSync = tenantPlants || [];
      normalizedRequestedPlants = new Set(requestedNames.map((name: string) => name.toLocaleLowerCase()));
      parsed.assigned_plants = requestedNames as any;
    }

    if (parsed.full_name !== undefined) updates.full_name = parsed.full_name.trim();
    if (parsed.email !== undefined) {
      const cleanEmail = parsed.email ? parsed.email.trim() : null;
      updates.email = cleanEmail;
      extUpdates.email = cleanEmail;
    }
    if (parsed.phone !== undefined) {
      const cleanPhone = parsed.phone ? parsed.phone.trim() : null;
      updates.phone = cleanPhone;
      extUpdates.phone = cleanPhone;
    }
    if (parsed.password !== undefined && parsed.password.trim() !== '') updates.password_hash = await hashPassword(parsed.password);
    if (parsed.is_active !== undefined) updates.is_active = parsed.is_active;
    if (parsed.role !== undefined) updates.role = parsed.role;
    if (parsed.site_location !== undefined) updates.site_location = parsed.site_location;
    if (parsed.shift_timing !== undefined) updates.shift_timing = parsed.shift_timing;
    if (parsed.reporting_to !== undefined) updates.reporting_to = parsed.reporting_to;

    if (parsed.assigned_plants !== undefined) {
      updates.assigned_plants = parsed.assigned_plants;
      extUpdates.assigned_plants = parsed.assigned_plants;
    }
    if (parsed.limit_to_plants !== undefined) extUpdates.limit_to_plants = parsed.limit_to_plants;
    if (parsed.web_console !== undefined) extUpdates.web_console = parsed.web_console;

    if (parsed.app_permissions !== undefined) {
      updates.app_permissions = parsed.app_permissions;
      extUpdates.app_permissions = parsed.app_permissions;
    }

    if (parsed.assigned_round_ids !== undefined) {
      updates.assigned_round_ids = parsed.assigned_round_ids;
      updates.assigned_round_id = parsed.assigned_round_ids[0] || null;
    } else if (parsed.assigned_round_id !== undefined) {
      updates.assigned_round_id = parsed.assigned_round_id;
      updates.assigned_round_ids = parsed.assigned_round_id ? [parsed.assigned_round_id] : [];
    }

    if (Object.keys(updates).length === 0 && Object.keys(extUpdates).length === 0) {
      return c.json({ success: false, message: 'No fields provided to update.' }, 400);
    }

    if (Object.keys(extUpdates).length > 0) {
      await saveGuardExtendedProfile(supabase, guardId, extUpdates);
    }

    let { data: updatedGuard, error } = await supabase
      .from('guards')
      .update(updates)
      .eq('guard_id', guardId)
      .select()
      .maybeSingle();

    if (error) {
      const safeUpdates = { ...updates };
      delete safeUpdates.email;
      delete safeUpdates.phone;
      delete safeUpdates.assigned_plants;
      delete safeUpdates.assigned_round_ids;
      delete safeUpdates.app_permissions;

      if (Object.keys(safeUpdates).length > 0) {
        const retry = await supabase
          .from('guards')
          .update(safeUpdates)
          .eq('guard_id', guardId)
          .select()
          .maybeSingle();
        if (retry.error) throw retry.error;
        updatedGuard = retry.data;
      } else {
        const { data: existing } = await supabase
          .from('guards')
          .select('*')
          .eq('guard_id', guardId)
          .maybeSingle();
        updatedGuard = existing;
      }
    }

    // Keep the legacy plant-side assigned_guard_ids list synchronized, but treat
    // guards.assigned_plants as the authoritative assignment source.
    if (parsed.assigned_plants !== undefined && updatedGuard && plantsForAssignmentSync && normalizedRequestedPlants) {
      for (const plant of plantsForAssignmentSync) {
        const existingIds = Array.isArray(plant.assigned_guard_ids) ? plant.assigned_guard_ids.map(String) : [];
        const shouldAssign = normalizedRequestedPlants.has(String(plant.name || '').trim().toLocaleLowerCase());
        const nextIds = existingIds.filter((id: string) => id !== String(guardId));
        if (shouldAssign && !nextIds.includes(String(guardId))) nextIds.push(String(guardId));
        if (nextIds.length !== existingIds.length || nextIds.some((id: string, index: number) => id !== existingIds[index])) {
          const { error: syncError } = await supabase.from('plants').update({ assigned_guard_ids: nextIds }).eq('id', plant.id).eq('tenant_id', effectiveTenant || targetRow.tenant_id);
          if (syncError) throw syncError;
        }
      }
    }

    return c.json({
      success: true,
      guard: {
        ...updatedGuard,
        ...extUpdates,
        password_hash: undefined,
      },
    });
  } catch (error: any) {
    if (error instanceof z.ZodError) {
      return c.json({ success: false, message: error.errors[0]?.message || 'Invalid format' }, 400);
    }
    return c.json({ success: false, message: errMsg(error, 'Failed to update guard') }, 500);
  }
});

app.get('/api/v1/guards/my-assigned-route', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    if (!authHeader || !authHeader.startsWith('Bearer ')) {
      return c.json({ success: false, message: 'Unauthorized' }, 401);
    }
    const token = authHeader.split(' ')[1];
    const payload = await verify(token, c.env.JWT_SECRET, 'HS256');
    const guard_id = payload.sub as string;

    const supabase = getSupabase(c.env);

    const { data: guard, error: gError } = await supabase
      .from('guards')
      .select('*')
      .eq('guard_id', guard_id)
      .maybeSingle();

    if (gError || !guard) {
      return c.json({ success: true, has_route: false, routes: [], message: 'Guard profile not found.' });
    }

    const roundIds: string[] = Array.isArray(guard.assigned_round_ids) && guard.assigned_round_ids.length > 0
      ? guard.assigned_round_ids
      : (guard.assigned_round_id ? [guard.assigned_round_id] : []);

    const uniqueIds = Array.from(new Set(roundIds.filter(Boolean)));

    if (uniqueIds.length === 0) {
      return c.json({ success: true, has_route: false, routes: [], message: 'No patrol route currently assigned to you.' });
    }

    const [roundsRes, cpRes] = await Promise.all([
      supabase.from('rounds').select('id, name').in('id', uniqueIds),
      supabase.from('checkpoints').select('checkpoint_id, round_id, name, lat, lng, qr_payload').in('round_id', uniqueIds)
    ]);

    const roundsList = roundsRes.data || [];
    const allCheckpoints = cpRes.data || [];

    const routes = uniqueIds
      .map((id) => {
        const r = roundsList.find((item: any) => item.id === id);
        if (!r) return null;
        const cps = allCheckpoints.filter((cp: any) => cp.round_id === r.id);
        return {
          id: r.id,
          name: r.name,
          total_checkpoints: cps.length,
          checkpoints: cps
        };
      })
      .filter(Boolean);

    if (routes.length === 0) {
      return c.json({ success: true, has_route: false, routes: [], message: 'Assigned routes not found.' });
    }

    return c.json({
      success: true,
      has_route: true,
      route: routes[0], 
      routes            
    });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Server error') }, 500);
  }
});


// ==========================================
// 5B. PLANT MANAGEMENT CRUD API
// ==========================================
const DEFAULT_PLANT_SEEDS = [
  { name: 'Test Plant', plant_code: 'P1' },
  { name: 'Warehouse', plant_code: 'Q1' },
  { name: 'Factory', plant_code: 'P2' },
];

async function ensureTenantPlants(supabase: any, tenantId: string) {
  const { data } = await supabase
    .from('plants')
    .select('*')
    .eq('tenant_id', tenantId)
    .order('name', { ascending: true });
  return data || [];

  const rows = DEFAULT_PLANT_SEEDS.map((p) => ({
    tenant_id: tenantId,
    name: p.name,
    plant_code: p.plant_code,
    assigned_guard_ids: [],
    email_notifications_enabled: true,
    is_active: true,
  }));
  const { data: seeded } = await supabase.from('plants').insert(rows).select('*');
  return seeded || [];
}

app.get('/api/v1/plants', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const tenantId = await resolveAdminTenantId(c, supabase);
    if (!tenantId) return c.json({ success: true, plants: [] });

    let plants = await ensureTenantPlants(supabase, tenantId);
    if (c.req.query('active_only') === 'true') {
      plants = plants.filter((p: any) => p.is_active !== false);
    }
    return c.json({ success: true, plants });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to load plants') }, 500);
  }
});

// ==========================================
// INCIDENT CATEGORY MANAGEMENT (Super Admin controlled per tenant)
// ==========================================
async function getTenantMaxCategories(supabase: any, tenantId: string): Promise<number> {
  const { data } = await supabase
    .from('tenant_configs')
    .select('config_value')
    .eq('tenant_id', tenantId)
    .eq('config_key', 'MAX_INCIDENT_CATEGORIES')
    .maybeSingle();
  const parsed = Number(data?.config_value);
  return Number.isFinite(parsed) && parsed >= 0 ? Math.floor(parsed) : 10;
}

app.get('/api/v1/incident-categories', requireModule('module_incidents'), async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const auth = c.get('auth');
    const isSuperAdmin = auth.tier === 'SUPER_ADMIN';
    const tenantId = isSuperAdmin
      ? (c.req.query('tenant_id') || await resolveAdminTenantId(c, supabase))
      : auth.tenant_id;
    if (!tenantId) return c.json({ success: true, categories: [], max_allowed: 10 });

    const maxAllowed = await getTenantMaxCategories(supabase, tenantId);
    let query = supabase
      .from('incident_categories')
      .select('id, tenant_id, name, is_active, created_at, updated_at')
      .eq('tenant_id', tenantId)
      .order('created_at', { ascending: true })
      .order('name', { ascending: true });

    if (!isSuperAdmin || c.req.query('include_inactive') !== 'true') {
      query = query.eq('is_active', true);
    }
    const { data, error } = await query;
    if (error) throw error;

    let rows = data || [];
    // Enforce Super Admin's allowed category count for regular admins and field guards
    if (!isSuperAdmin) {
      rows = rows.slice(0, maxAllowed);
    }
    return c.json({ success: true, categories: rows, max_allowed: maxAllowed });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to load categories') }, 500);
  }
});

app.put('/api/v1/super-admin/tenants/:tenantId/incident-categories/limit', async (c) => {
  try {
    const auth = c.get('auth');
    if (auth?.tier !== 'SUPER_ADMIN') return c.json({ success: false, message: 'Super Admin access required.' }, 403);
    const supabase = getSupabase(c.env);
    const tenantId = c.req.param('tenantId');
    const body = await c.req.json();
    const maxAllowed = Math.max(0, Math.min(100, Math.floor(Number(body.max_allowed ?? 10))));

    const { error } = await supabase
      .from('tenant_configs')
      .upsert(
        { tenant_id: tenantId, config_key: 'MAX_INCIDENT_CATEGORIES', config_value: String(maxAllowed) },
        { onConflict: 'tenant_id,config_key' }
      );
    if (error) throw error;
    return c.json({ success: true, max_allowed: maxAllowed });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to update category limit') }, 500);
  }
});

app.post('/api/v1/incident-categories', async (c) => {
  try {
    const auth = c.get('auth');
    if (auth?.tier !== 'SUPER_ADMIN') {
      return c.json({ success: false, message: 'Only Super Admin can add incident categories.' }, 403);
    }
    const supabase = getSupabase(c.env);
    const body = await c.req.json();
    const tenantId = String(body.tenant_id || c.req.query('tenant_id') || '').trim();
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);

    const name = String(body.name || '').trim().replace(/\s+/g, ' ');
    if (!name || name.length > 80) return c.json({ success: false, message: 'Category name must contain 1–80 characters.' }, 400);

    const maxAllowed = await getTenantMaxCategories(supabase, tenantId);
    const { count: activeCount } = await supabase
      .from('incident_categories')
      .select('id', { count: 'exact', head: true })
      .eq('tenant_id', tenantId)
      .eq('is_active', true);

    const shouldActivate = (activeCount ?? 0) < maxAllowed;

    const { data, error } = await supabase
      .from('incident_categories')
      .insert({ tenant_id: tenantId, name, is_active: shouldActivate })
      .select('id, tenant_id, name, is_active, created_at, updated_at')
      .single();
    if (error) return c.json({ success: false, message: 'A category with this name may already exist.' }, 409);
    return c.json({ success: true, category: data }, 201);
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to create category') }, 500);
  }
});

app.patch('/api/v1/incident-categories/:id', async (c) => {
  try {
    const auth = c.get('auth');
    if (auth?.tier !== 'SUPER_ADMIN') {
      return c.json({ success: false, message: 'Only Super Admin can modify incident categories.' }, 403);
    }
    const supabase = getSupabase(c.env);
    const body = await c.req.json();
    const tenantId = String(body.tenant_id || c.req.query('tenant_id') || '').trim();
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);

    const updates: Record<string, any> = { updated_at: new Date().toISOString() };
    if (body.name !== undefined) {
      const name = String(body.name || '').trim().replace(/\s+/g, ' ');
      if (!name || name.length > 80) return c.json({ success: false, message: 'Category name must contain 1–80 characters.' }, 400);
      const { data: previous } = await supabase.from('incident_categories').select('name').eq('id', c.req.param('id')).eq('tenant_id', tenantId).maybeSingle();
      const { data: duplicate } = await supabase.from('incident_categories').select('id').eq('tenant_id', tenantId).eq('name', name).neq('id', c.req.param('id')).maybeSingle();
      if (duplicate) return c.json({ success: false, message: 'A category with this name already exists.' }, 409);
      if (previous?.name && previous.name !== name) {
        const { error: historyError } = await supabase.from('incidents').update({ category: name }).eq('tenant_id', tenantId).eq('category', previous.name);
        if (historyError) throw historyError;
      }
      updates.name = name;
    }
    if (body.is_active !== undefined) {
      if (body.is_active === true) {
        const maxAllowed = await getTenantMaxCategories(supabase, tenantId);
        const { count: activeCount } = await supabase
          .from('incident_categories')
          .select('id', { count: 'exact', head: true })
          .eq('tenant_id', tenantId)
          .eq('is_active', true);
        if ((activeCount ?? 0) >= maxAllowed) {
          return c.json(
            { success: false, message: `Limit reached: only ${maxAllowed} active category(s) allowed for this tenant. Increase the limit or deactivate another category first.` },
            400
          );
        }
      }
      updates.is_active = body.is_active === true;
    }

    const { data, error } = await supabase
      .from('incident_categories')
      .update(updates)
      .eq('id', c.req.param('id'))
      .eq('tenant_id', tenantId)
      .select('id, tenant_id, name, is_active, created_at, updated_at')
      .single();
    if (error || !data) return c.json({ success: false, message: 'Category not found or update rejected.' }, 404);
    return c.json({ success: true, category: data });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to update category') }, 500);
  }
});

// PHASE10_PLANT_SYNC: a user's plant list (guards.assigned_plants, by name) and a plant's user list (plants.assigned_guard_ids)
// are two views of one fact. Every plant change updates both, so Integrations / People & access / incidents always agree.
//   memberIds === null  -> only rename / remove: users keep (or lose) the plant as it was
//   memberIds = [...]   -> exactly these users belong to the plant
async function syncPlantMembersToGuards(supabase: any, tenantId: string, oldName: string | null, newName: string | null, memberIds: string[] | null): Promise<void> {
  const lc = (v: any) => String(v ?? '').trim().toLowerCase()
  const { data: rows, error } = await supabase.from('guards').select('guard_id, assigned_plants').eq('tenant_id', tenantId)
  if (error) throw error
  const members = memberIds ? new Set(memberIds.map((x) => String(x))) : null
  for (const g of rows || []) {
    const cur: string[] = Array.isArray(g.assigned_plants) ? g.assigned_plants : []
    const had = cur.some((n) => lc(n) === lc(oldName))
    const next = cur.filter((n) => lc(n) !== lc(oldName) && (newName === null || lc(n) !== lc(newName)))
    if (newName !== null) {
      const belongs = members ? members.has(String(g.guard_id)) : had
      if (belongs) next.push(newName)
    }
    const same = next.length === cur.length && next.every((n, i) => n === cur[i])
    if (same) continue
    const { error: upErr } = await supabase.from('guards').update({ assigned_plants: next }).eq('guard_id', g.guard_id).eq('tenant_id', tenantId)
    if (upErr) throw upErr
  }
}

app.post('/api/v1/plants', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const tenantId = await resolveAdminTenantId(c, supabase);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);

    const body = await c.req.json();
    const name = String(body.name || '').trim();
    if (!name) return c.json({ success: false, message: 'Plant Name is required.' }, 400);

    const plant_code = String(body.plant_code || '').trim();
    if (!plant_code) return c.json({ success: false, message: 'Plant Code is required.' }, 400);
    const assigned_guard_ids = Array.isArray(body.assigned_guard_ids)
      ? body.assigned_guard_ids.map((id: any) => String(id).trim()).filter(Boolean)
      : [];
    const email_notifications_enabled = body.email_notifications_enabled !== false;
    const is_active = body.is_active !== false;
    const mailLists: Record<string, string> = {};
    if (body.to_emails !== undefined) mailLists.to_emails = splitEmails(body.to_emails).join(', ');
    if (body.cc_emails !== undefined) mailLists.cc_emails = splitEmails(body.cc_emails).join(', ');

    const { data, error } = await supabase
      .from('plants')
      .insert([{ tenant_id: tenantId, name, plant_code, assigned_guard_ids, email_notifications_enabled, is_active, ...mailLists }])
      .select('*')
      .single();

    if (error) return c.json({ success: false, message: 'A plant with this name may already exist.' }, 400);
    if (assigned_guard_ids.length > 0) {
      try { await syncPlantMembersToGuards(supabase, tenantId, null, name, assigned_guard_ids) } catch (e) { console.error('plant -> user sync failed', e) }
    }
    return c.json({ success: true, plant: data }, 201);
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to create plant') }, 500);
  }
});

app.patch('/api/v1/plants/:id', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const tenantId = await resolveAdminTenantId(c, supabase);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    const body = await c.req.json();
    const { data: before } = await supabase.from('plants').select('name').eq('id', c.req.param('id')).eq('tenant_id', tenantId).maybeSingle();
    if (!before) return c.json({ success: false, message: 'Plant not found.' }, 404);
    const updates: Record<string, any> = { updated_at: new Date().toISOString() };

    if (body.name !== undefined) {
      const n = String(body.name).trim();
      if (!n) return c.json({ success: false, message: 'Plant Name cannot be empty.' }, 400);
      updates.name = n;
    }
    if (body.plant_code !== undefined) {
      const pc = String(body.plant_code || '').trim();
      if (!pc) return c.json({ success: false, message: 'Plant Code cannot be empty.' }, 400);
      updates.plant_code = pc;
    }
    if (body.assigned_guard_ids !== undefined) {
      updates.assigned_guard_ids = Array.isArray(body.assigned_guard_ids)
        ? body.assigned_guard_ids.map((id: any) => String(id).trim()).filter(Boolean)
        : [];
    }
    if (body.email_notifications_enabled !== undefined) {
      updates.email_notifications_enabled = Boolean(body.email_notifications_enabled);
    }
    if (body.is_active !== undefined) updates.is_active = Boolean(body.is_active);
    if (body.to_emails !== undefined) updates.to_emails = splitEmails(body.to_emails).join(', ');
    if (body.cc_emails !== undefined) updates.cc_emails = splitEmails(body.cc_emails).join(', ');

    const { data, error } = await supabase
      .from('plants')
      .update(updates)
      .eq('id', c.req.param('id'))
      .eq('tenant_id', tenantId)
      .select('*')
      .single();

    if (error) throw error;
    try {
      const nameChanged = String(before.name || '').trim() !== String(data.name || '').trim();
      if (body.assigned_guard_ids !== undefined) await syncPlantMembersToGuards(supabase, tenantId, before.name, data.name, (Array.isArray(data.assigned_guard_ids) ? data.assigned_guard_ids : []).map((x: any) => String(x)));
      else if (nameChanged) await syncPlantMembersToGuards(supabase, tenantId, before.name, data.name, null);
    } catch (e) { console.error('plant -> user sync failed', e) }
    return c.json({ success: true, plant: data });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to update plant') }, 500);
  }
});

app.delete('/api/v1/plants/:id', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const tenantId = await resolveAdminTenantId(c, supabase);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    const { data: gone } = await supabase.from('plants').select('name').eq('id', c.req.param('id')).eq('tenant_id', tenantId).maybeSingle();
    const { error } = await supabase.from('plants').delete().eq('id', c.req.param('id')).eq('tenant_id', tenantId);
    if (error) throw error;
    if (gone?.name) { try { await syncPlantMembersToGuards(supabase, tenantId, gone.name, null, null) } catch (e) { console.error('plant -> user sync failed', e) } }
    return c.json({ success: true, message: 'Plant deleted' });
  } catch (error) {
    return c.json({ success: false, message: errMsg(error, 'Failed to delete plant') }, 500);
  }
});

// ==========================================
// 6. TICKETING & INCIDENT COMMAND (WITH DUAL-LAYER GATING ENFORCEMENT)
// ==========================================
function incidentText(raw: unknown) {
  const text = typeof raw === 'string' ? raw.trim() : '';
  const m = text.match(/^\[([^\]\r\n]+)\]\s*/);
  return { location: m?.[1]?.trim() || 'Not recorded', description: m?.[1]?.trim() ? text.slice(m[0].length).trim() : text };
}
function incidentGps(body: any): Record<string, any> {
  const lat = body.gps_latitude, lng = body.gps_longitude, acc = body.gps_accuracy_m;
  const stamp = typeof body.gps_captured_at === 'string' ? Date.parse(body.gps_captured_at) : NaN;
  if (typeof lat === 'number' && Number.isFinite(lat) && Math.abs(lat) <= 90 && typeof lng === 'number' && Number.isFinite(lng) && Math.abs(lng) <= 180 && typeof acc === 'number' && Number.isFinite(acc) && acc >= 0 && Number.isFinite(stamp) && stamp <= Date.now() + 300000) {
    return { gps_latitude: lat, gps_longitude: lng, gps_accuracy_m: acc, gps_captured_at: new Date(stamp).toISOString(), gps_status: acc > 50 ? 'LOW_ACCURACY' : 'CAPTURED' };
  }
  return { gps_status: ['LOCATION_DISABLED','PERMISSION_DENIED','TIMEOUT','UNAVAILABLE'].includes(body.gps_status) ? body.gps_status : 'UNAVAILABLE' };
}
// PHASE20_GALLERY: an incident whose photos are ALL from the phone gallery has no verified location
function incidentGalleryOnly(i: any): boolean {
  const s = i && i.photo_sources;
  return Array.isArray(s) && s.length > 0 && s.every((x: any) => x === 'gallery');
}
// PHASE20_PIN: a gallery-photo incident may carry a location the guard pinned on a map.
// Organisations with geofencing: the pin must be inside the work zone, otherwise it is ignored (live location is used).
async function resolveIncidentPin(env: any, supabase: any, tenantId: string | null, body: any): Promise<{ lat: number; lng: number } | null> {
  const lat = body?.pin_latitude, lng = body?.pin_longitude;
  if (body?.location_source !== 'MAP_PIN' || typeof lat !== 'number' || typeof lng !== 'number') return null;
  if (!Number.isFinite(lat) || !Number.isFinite(lng) || Math.abs(lat) > 85 || Math.abs(lng) > 180) return null;
  try {
    const policy: any = await geoLoadPolicy(supabase, tenantId, env?.GEOFENCE_KILL_SWITCH);
    if (policy && policy.enforced) {
      const d = geoEvaluate(policy, { lat, lng, accuracy_m: 0, captured_at: Date.now() });
      if (!d.allowed) return null;
    }
  } catch (_) { return null; } // cannot check the zone: do not trust the pin
  return { lat, lng };
}
function incidentGpsNote(i: any): string {
  if (!i || i.gps_source === 'MAP_PIN') return '';
  return incidentGalleryOnly(i) ? ' - gallery photo: location is where the guard was when reporting' : '';
}
function hasIncidentGps(i: any): boolean {
  return typeof i.gps_latitude === 'number' && Math.abs(i.gps_latitude) <= 90 && typeof i.gps_longitude === 'number' && Math.abs(i.gps_longitude) <= 180;
}
app.post('/api/v1/incidents', async (c) => {
  try {
    const authHeader = c.req.header('Authorization');
    let callerTokenGuardId: string | null = null;
    let callerTenantId: string | null = null;
    let callerRole: string = 'Guard';

    if (authHeader && authHeader.startsWith('Bearer ')) {
      try {
        const token = authHeader.split(' ')[1];
        const payload = await verify(token, c.env.JWT_SECRET, 'HS256');
        callerTokenGuardId = payload.sub as string;
        callerTenantId = payload.tenant_id as string;
        callerRole = (payload.role || 'Guard').toString();
      } catch (_) {}
    }

    const url = new URL(c.req.url);
    const body = await c.req.json();
    const supabase = getSupabase(c.env);

    // Gates 1 and 2 (tenant licence + user allocation) already ran in middleware.
    // Here we only scrub fields the caller isn't entitled to set, using the same cascade result.
    const authCtx = c.get('auth');
    const tenantFeatures = authCtx.tenant_features;
    const allowed = authCtx.access.active_permissions;
    if (authCtx.tier !== 'SUPER_ADMIN') {
      if (!allowed.incident_option_1_severity) body.priority = 'P3';
      if (!allowed.incident_option_2_category) body.category = 'Security / Patrol';
      if (!allowed.incident_option_4_title) body.title = undefined;
      if (!allowed.incident_option_5_description) body.description = undefined;
      if (!allowed.incident_option_6_photo) { body.photo_url = undefined; body.photo_urls = undefined; }
    }
    callerTokenGuardId = authCtx.guard_id;

    const {
      client_incident_id,
      guard_id,
      title,
      description,
      priority,
      plant_id,
      plant_name,
      plant_code,
      category,
      impact,
      urgency,
      photo_url,
      reported_at,
      assigned_to,
    } = body;

    const resolvedGuardId = callerTokenGuardId; // never trust a guard_id from the body
    const isValidUUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(client_incident_id || '');
    const incidentUuid = isValidUUID ? client_incident_id : crypto.randomUUID();

    const requestedCategory = String(category || 'Security / Patrol').trim();
    const { data: activeCategory } = await supabase.from('incident_categories')
      .select('id').eq('tenant_id', authCtx.tenant_id).eq('name', requestedCategory).eq('is_active', true).maybeSingle();
    let resolvedCategoryName = requestedCategory;
    if (!activeCategory) {
      const { data: anyActiveCategories } = await supabase.from('incident_categories')
        .select('id, name')
        .eq('tenant_id', authCtx.tenant_id)
        .eq('is_active', true)
        .order('created_at', { ascending: true });
      if (anyActiveCategories && anyActiveCategories.length > 0) {
        if (!category || !allowed.incident_option_2_category) {
          resolvedCategoryName = anyActiveCategories[0].name;
        } else {
          return c.json({ success: false, message: 'Please select an active incident category.' }, 400);
        }
      }
    }

    const rawPhotos: string[] = [];
    if (Array.isArray(body.photo_urls)) {
      for (const item of body.photo_urls.slice(0, 5)) {
        if (typeof item === 'string' && item.trim()) rawPhotos.push(item.trim());
      }
    }
    if (rawPhotos.length === 0 && typeof photo_url === 'string' && photo_url.trim()) {
      rawPhotos.push(photo_url.trim());
    }
    const storedPhotoUrls: string[] = [];
    const storedPhotoSources: string[] = [];
    const photoSourcesIn: any[] = Array.isArray(body.photo_sources) ? body.photo_sources : [];
    for (let pi = 0; pi < rawPhotos.length; pi++) {
      const up = await storeImage(c.env.R2_BUCKET, url.origin, 'incidents', 'photo', rawPhotos[pi]);
      if (up) { storedPhotoUrls.push(up); storedPhotoSources.push(photoSourcesIn[pi] === 'gallery' ? 'gallery' : 'camera'); }
    }
    const finalPhotoUrl = storedPhotoUrls[0] || null;
    // PHASE20_GALLERY / PHASE20_PIN: only gallery photos -> a hand-placed map pin may replace the live location
    const galleryOnly = storedPhotoSources.length > 0 && storedPhotoSources.every((x) => x === 'gallery');
    const mapPin = galleryOnly ? await resolveIncidentPin(c.env, supabase, authCtx.tenant_id, body) : null;
    const gpsBody: any = mapPin ? { gps_latitude: mapPin.lat, gps_longitude: mapPin.lng, gps_accuracy_m: 0, gps_captured_at: new Date().toISOString() } : body;

    // PHASE12_INCIDENT_GROUPS: the alert goes to the plant (if plant routing is on) and/or the assignment group (if groups are on).
    const routing = incidentRouting(authCtx);
    const pickedPlant = routing.plants
      ? await resolveIncidentPlant(supabase, authCtx.tenant_id, authCtx.guard_id, plant_id, plant_name)
      : { id: null as string | null, name: '', code: null as string | null };
    const targetPlant = pickedPlant.name;
    const targetPlantCode = String(plant_code || '').trim() || pickedPlant.code || null;
    const pickedGroup = routing.groups ? await loadActiveGroup(supabase, authCtx.tenant_id, body.assignment_group_id) : null;
    if (routing.groups && body.assignment_group_id && !pickedGroup) return c.json({ success: false, message: 'Select a valid active assignment group.' }, 400);
    const targetAssignee = assigned_to ? String(assigned_to).trim() : '';
    if (targetAssignee) {
      const bad = await checkAssignee(supabase, authCtx.tenant_id, targetAssignee, { id: pickedPlant.id, name: targetPlant }, pickedGroup, routing);
      if (bad) return c.json({ success: false, message: bad.message }, bad.status);
    }

    const insertRecord: Record<string, any> = {
      ...incidentGps(gpsBody),
      client_incident_id: incidentUuid,
      guard_id: resolvedGuardId,
      title: title || (description ? description.substring(0, 40) : 'Security Incident'),
      description: description || title || 'Security Incident',
      plant_id: pickedPlant.id || null,
      plant_name: targetPlant,
      plant_code: targetPlantCode,
      priority: priority || null,
      category: resolvedCategoryName,
      impact: impact || '2 - Medium',
      urgency: urgency || '2 - Medium',
      photo_url: finalPhotoUrl,
      photo_urls: storedPhotoUrls,
      status: 'OPEN',
      assigned_to: targetAssignee || null,
      tenant_id: authCtx.tenant_id,
      ...(pickedGroup ? { assignment_group_id: pickedGroup.id, assignment_group: pickedGroup.name } : {}),
      reported_at: reported_at || new Date().toISOString()
    };

    // A retry of the same incident keeps its number; a clash with ANOTHER industry's incident is refused.
    const { data: already } = await supabase.from('incidents').select('tenant_id, case_number').eq('client_incident_id', incidentUuid).maybeSingle();
    if (already && already.tenant_id !== authCtx.tenant_id) {
      return c.json({ success: false, message: 'Incident id already in use.' }, 409);
    }
    if (already?.case_number) {
      insertRecord.case_number = already.case_number;
    } else if (authCtx.tenant_id) {
      const { data: nextNo } = await supabase.rpc('next_case_number', { p_tenant: authCtx.tenant_id });
      if (typeof nextNo === 'number') insertRecord.case_number = nextNo;
    }

    let { data, error } = await supabase
      .from('incidents')
      .upsert(insertRecord, { onConflict: 'client_incident_id' })
      .select()
      .single();

    if (error) {
      const basicRecord = {
        ...incidentGps(gpsBody),
        client_incident_id: incidentUuid,
        guard_id: resolvedGuardId,
        title: insertRecord.title,
        description: insertRecord.description,
        plant_name: targetPlant,
        priority: insertRecord.priority,
        photo_url: finalPhotoUrl,
        status: 'OPEN',
        assigned_to: targetAssignee || null,
        category: requestedCategory,
        tenant_id: authCtx.tenant_id,
        case_number: insertRecord.case_number ?? null,
        reported_at: insertRecord.reported_at
      };
      const retry = await supabase
        .from('incidents')
        .upsert(basicRecord, { onConflict: 'client_incident_id' })
        .select()
        .single();
      if (retry.error) return c.json({ success: false, message: 'Database error', error: retry.error }, 500);
      data = retry.data;
    }

    // PHASE20_GALLERY: remember which photos came from the gallery (separate update: works even if SQL/026 was not run)
    if (storedPhotoSources.length > 0) {
      try {
        const srcUpd = await supabase.from('incidents').update({ photo_sources: storedPhotoSources }).eq('client_incident_id', incidentUuid);
        if (srcUpd.error) console.warn('photo_sources not saved (run SQL/026_gallery_photos.sql):', srcUpd.error.message);
      } catch (_) {}
    }

    // PHASE20_PIN: remember that the location is a hand-placed pin (separate update, works even if SQL/027 was not run)
    if (mapPin) {
      try {
        const pinUpd = await supabase.from('incidents').update({ gps_source: 'MAP_PIN' }).eq('client_incident_id', incidentUuid);
        if (pinUpd.error) console.warn('gps_source not saved (run SQL/027_gps_source.sql):', pinUpd.error.message);
      } catch (_) {}
    }

    // Only dispatch Gmail if licensed to this tenant
    let emailResult: { ok: boolean; recipients: string[]; error?: string } = { ok: false, recipients: [], error: 'Module not licensed' };
    if (tenantFeatures.module_integrations?.channels?.gmail_oauth || tenantFeatures.module_integrations?.channels?.smtp_email) {
      emailResult = await sendPlantIncidentEmail(c.env, {
        incidentId: incidentUuid,
        priority: body.priority || '',
        plantName: targetPlant,
        plantCode: targetPlantCode || '',
        description: description || title || 'Security Incident',
        photoUrl: finalPhotoUrl,
        photoUrls: storedPhotoUrls,
        assignedTo: targetAssignee || 'Unassigned (waiting for assignment)',
        status: 'OPEN',
        tenantId: authCtx.tenant_id,
        groupId: pickedGroup?.id || null,
        groupName: pickedGroup?.name || '',
        includeManagerFallback: !targetPlant && !pickedGroup,
        caseNumber: data?.case_number ?? insertRecord.case_number ?? null,
      });
    }

    const emailLogLine = emailResult.ok
      ? `Incident created for ${routeText(targetPlant, pickedGroup?.name || '')} & Auto-Email Dispatched to (${emailResult.recipients.join(', ')})`
      : `Incident created. Auto-Email Notice: ${emailResult.error}`;

    await supabase.from('incident_updates').insert([{
      incident_id: incidentUuid,
      sender_type: 'admin',
      sender_name: 'SOC Dispatch System',
      message: emailLogLine,
      photo_url: null
    }]);

    return c.json({
      success: true,
      incident: data,
      email_dispatched: emailResult.ok,
      email_recipients: emailResult.recipients,
      email_error: emailResult.error
    }, 201);

  } catch (error) {
    return c.json({ success: false, message: 'Internal Server Error' }, 500);
  }
});

app.get('/api/v1/incidents', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const a = c.get('auth');
    const tenant = scopeTenant(c);

    const pageParam = c.req.query('page');
    const limitParam = c.req.query('limit');
    const isPaginated = pageParam !== undefined || limitParam !== undefined;
    const page = Math.max(1, parseInt(pageParam || '1', 10) || 1);
    const limit = Math.min(200, Math.max(1, parseInt(limitParam || '25', 10) || 25));

    const statusFilter = (c.req.query('status') || '').trim().toUpperCase();
    const priorityFilter = (c.req.query('priority') || '').trim().toUpperCase();
    const plantFilter = (c.req.query('plant_name') || '').trim();
    const groupFilter = (c.req.query('assignment_group_id') || '').trim();
    const unassignedFilter = c.req.query('unassigned') === '1';
    const qRaw = (c.req.query('q') || '').trim();
    const searchField = (c.req.query('search_field') || 'all').trim();

    const guardsRes = await applyTenant(
      supabase.from('guards').select('guard_id, full_name, employee_code'),
      tenant
    );
    const guardsList = guardsRes.data || [];
    const guardsMap = new Map(guardsList.map((g: any) => [g.guard_id, g]));
    const myName = a.tier === 'USER' ? String((guardsMap.get(a.guard_id) as any)?.full_name || '') : '';
    const scopeOr = a.tier === 'USER' ? scopeOrFilter(await incidentScopeFor(supabase, a), a.guard_id, myName) : null;

    // Lightweight aggregate status/priority counts across all matching tenant incidents
    let summaryQuery: any = applyTenant(supabase.from('incidents').select('status, priority'), tenant);
    if (scopeOr) summaryQuery = summaryQuery.or(scopeOr);
    const summaryRes = await summaryQuery;
    const allRows = summaryRes.data || [];
    const counts = {
      total: allRows.length,
      open: allRows.filter((r: any) => (r.status || 'OPEN').toUpperCase() !== 'RESOLVED').length,
      resolved: allRows.filter((r: any) => (r.status || '').toUpperCase() === 'RESOLVED').length,
      critical: allRows.filter((r: any) => {
        const p = (r.priority || '').toUpperCase();
        return p.includes('1') || p === 'P1' || p.includes('2') || p === 'P2';
      }).length,
    };

    let incQuery: any = applyTenant(
      supabase.from('incidents').select('*', { count: 'exact' }),
      tenant
    );
    if (scopeOr) incQuery = incQuery.or(scopeOr);

    // GIS date window: ISO timestamps, inclusive start and exclusive end.
    const fromDate = c.req.query('reported_from');
    const toDate = c.req.query('reported_to');
    if (fromDate || toDate) {
      const start = Date.parse(fromDate || '');
      const end = Date.parse(toDate || '');
      if (!Number.isFinite(start) || !Number.isFinite(end) || end <= start || end - start > 32 * 86400000) {
        return c.json({ success: false, message: 'Invalid reporting window (maximum 32 days)' }, 400);
      }
      incQuery = incQuery.gte('reported_at', new Date(start).toISOString()).lt('reported_at', new Date(end).toISOString());
    }

    if (statusFilter === 'OPEN') {
      incQuery = incQuery.neq('status', 'RESOLVED');
    } else if (statusFilter === 'RESOLVED') {
      incQuery = incQuery.eq('status', 'RESOLVED');
    } else if (statusFilter && statusFilter !== 'ALL') {
      incQuery = incQuery.eq('status', statusFilter);
    }

    if (priorityFilter && priorityFilter !== 'ALL') {
      incQuery = incQuery.ilike('priority', `${priorityFilter}%`);
    }
    if (plantFilter && plantFilter !== 'ALL') {
      incQuery = incQuery.eq('plant_name', plantFilter);
    }
    if (/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(groupFilter)) incQuery = incQuery.eq('assignment_group_id', groupFilter);
    if (unassignedFilter) incQuery = incQuery.is('assigned_to', null);

    if (qRaw) {
      const safeQ = qRaw.replace(/[,%()]/g, '');
      if (searchField === 'number') {
        const digits = safeQ.replace(/[^0-9]/g, '');
        if (digits) {
          const numVal = parseInt(digits, 10);
          incQuery = incQuery.or(`case_number.eq.${numVal},client_incident_id.ilike.%${safeQ}%`);
        } else {
          incQuery = incQuery.ilike('client_incident_id', `%${safeQ}%`);
        }
      } else if (searchField === 'short_description') {
        incQuery = incQuery.or(`description.ilike.%${safeQ}%,title.ilike.%${safeQ}%`);
      } else if (searchField === 'caller') {
        const matchingGuardIds = guardsList
          .filter((g: any) =>
            `${g.full_name || ''} ${g.employee_code || ''}`.toLowerCase().includes(safeQ.toLowerCase())
          )
          .map((g: any) => g.guard_id);
        if (matchingGuardIds.length === 0) {
          return c.json({
            success: true,
            incidents: [],
            counts,
            pagination: { page, limit, total: 0, total_pages: 1 },
          });
        }
        incQuery = incQuery.in('guard_id', matchingGuardIds);
      } else {
        incQuery = incQuery.or(`description.ilike.%${safeQ}%,title.ilike.%${safeQ}%,client_incident_id.ilike.%${safeQ}%`);
      }
    }

    incQuery = incQuery.order('reported_at', { ascending: false });
    if (isPaginated) {
      const from = (page - 1) * limit;
      const to = from + limit - 1;
      incQuery = incQuery.range(from, to);
    }

    const incRes = await incQuery;
    if (incRes.error) throw incRes.error;

    const enriched = (incRes.data || []).map((inc: any) => {
      const g = inc.guard_id ? guardsMap.get(inc.guard_id) : null;
      return {
        ...inc,
        guards: g ? { full_name: g.full_name, employee_code: g.employee_code } : null,
      };
    });

    const filteredTotal = incRes.count ?? enriched.length;
    const totalPages = Math.max(1, Math.ceil(filteredTotal / limit));

    return c.json({
      success: true,
      incidents: enriched,
      counts,
      pagination: {
        page,
        limit,
        total: filteredTotal,
        total_pages: totalPages,
      },
    });
  } catch (error) {
    return c.json({ success: false, message: 'Failed to fetch incidents' }, 500);
  }
});

async function resolveIncidentRecord(supabase: any, rawParam: string, tenant?: string | null) {
  const target = decodeURIComponent(rawParam).trim().toLowerCase();

  let { data: match } = await applyTenant(
    supabase.from('incidents').select('*').eq('client_incident_id', rawParam),
    tenant
  ).maybeSingle();

  if (match) return match;

  const { data: all } = await applyTenant(supabase.from('incidents').select('*'), tenant).limit(100);

  if (all && all.length > 0) {
    match = all.find((inc: any) => {
      const cId = (inc.client_incident_id || '').toLowerCase();
      if (cId === target) return true;
      if (inc.incident_id && String(inc.incident_id).toLowerCase() === target) return true;
      const formatted = `inc${cId.replace(/[^0-9]/g, '').padEnd(7, '0').slice(0, 7)}`;
      return formatted === target;
    });
  }

  return match || null;
}

app.get('/api/v1/incidents/:id', async (c) => {
  try {
    const rawParam = c.req.param('id');
    const supabase = getSupabase(c.env);

    const incident = await resolveIncidentRecord(supabase, rawParam, scopeTenant(c));
    if (!incident || (c.get('auth').tier === 'USER' && !(await isMyIncident(supabase, c.get('auth'), incident)))) {
      return c.json({ success: false, message: 'Incident record not found.' }, 404);
    }

    const targetId = incident.client_incident_id;

    const { data: updates, error: updatesError } = await supabase
      .from('incident_updates')
      .select('*')
      .eq('incident_id', targetId)
      .order('created_at', { ascending: false });

    if (updatesError) throw updatesError;
    return c.json({ success: true, incident, updates: updates || [] });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Failed to fetch incident details') }, 500);
  }
});

app.post('/api/v1/incidents/:id/updates', async (c) => {
  try {
    const rawParam = c.req.param('id');
    const url = new URL(c.req.url);
    const body = await c.req.json();
    const { sender_type, sender_name, message, photo_base64 } = body;
    const supabase = getSupabase(c.env);

    const incident = await resolveIncidentRecord(supabase, rawParam, scopeTenant(c));
    if (!incident || (c.get('auth').tier === 'USER' && !(await isMyIncident(supabase, c.get('auth'), incident)))) {
      return c.json({ success: false, message: 'Incident record not found.' }, 404);
    }
    const incidentId = incident.client_incident_id;

    const finalPhotoUrl = photo_base64
      ? await storeImage(c.env.R2_BUCKET, url.origin, 'incident_updates', 'photo', photo_base64)
      : null;

    const { data, error } = await supabase
      .from('incident_updates')
      .insert([{
        incident_id: incidentId,
        sender_type,
        sender_name,
        message,
        photo_url: finalPhotoUrl
      }])
      .select()
      .single();
      
    if (error) throw error;
    return c.json({ success: true, update: data });
  } catch (error) {
    return c.json({ success: false, message: 'Failed to post update' }, 500);
  }
});

app.patch('/api/v1/incidents/:id', async (c) => {
  try {
    const rawParam = c.req.param('id');
    const body = await c.req.json();
    const supabase = getSupabase(c.env);

    const current = await resolveIncidentRecord(supabase, rawParam, scopeTenant(c));
    if (!current) {
      return c.json({ success: false, message: 'Incident not found.' }, 404);
    }
    const incidentId = current.client_incident_id;

    const normalizedNewAssignee =
      body.assigned_to !== undefined
        ? (body.assigned_to && String(body.assigned_to).trim() !== '' ? String(body.assigned_to).trim() : null)
        : undefined;

    // PHASE12_INCIDENT_GROUPS: a responder must belong to the chosen group or plant (server rule; the dropdown is only a convenience).
    const routing = incidentRouting(c.get('auth'));
    let newGroup: IncidentGroup | null | undefined = undefined;   // undefined = not touched, null = cleared
    if (routing.groups && body.assignment_group_id !== undefined) {
      if (!body.assignment_group_id) newGroup = null;
      else {
        newGroup = await loadActiveGroup(supabase, current.tenant_id, body.assignment_group_id);
        if (!newGroup) return c.json({ success: false, message: 'Select a valid active assignment group.' }, 400);
      }
    }
    const effectiveGroup: IncidentGroup | null = !routing.groups ? null
      : (newGroup !== undefined ? newGroup : (current.assignment_group_id ? await loadActiveGroup(supabase, current.tenant_id, current.assignment_group_id) : null));
    const effectivePlantId = routing.plants ? (body.plant_id !== undefined ? body.plant_id : current.plant_id) : null;
    const effectivePlantName = routing.plants ? (body.plant_name !== undefined ? String(body.plant_name) : String(current.plant_name || '')) : '';
    if (normalizedNewAssignee) {
      const bad = await checkAssignee(supabase, current.tenant_id, normalizedNewAssignee, { id: effectivePlantId || null, name: effectivePlantName }, effectiveGroup, routing);
      if (bad) return c.json({ success: false, message: bad.message }, bad.status);
    }

    if (body.category !== undefined && String(body.category) !== String(current.category || '')) {
      const { data: activeCategory } = await supabase.from('incident_categories').select('id')
        .eq('tenant_id', current.tenant_id).eq('name', String(body.category).trim()).eq('is_active', true).maybeSingle();
      if (!activeCategory) return c.json({ success: false, message: 'Please select an active incident category.' }, 400);
    }

    const updates: Record<string, any> = {};
    if (body.description !== undefined) updates.description = body.description;
    if (body.title !== undefined) updates.title = body.title;
    if (body.priority !== undefined) updates.priority = body.priority;
    if (body.plant_id !== undefined) updates.plant_id = body.plant_id;
    if (body.plant_name !== undefined) updates.plant_name = body.plant_name;
    if (body.plant_code !== undefined) updates.plant_code = body.plant_code;
    if (body.status !== undefined) updates.status = body.status;
    if (body.category !== undefined) updates.category = body.category;
    if (body.impact !== undefined) updates.impact = body.impact;
    if (body.urgency !== undefined) updates.urgency = body.urgency;
    if (normalizedNewAssignee !== undefined) updates.assigned_to = normalizedNewAssignee;
    if (body.guard_id !== undefined) updates.guard_id = body.guard_id;
    if (newGroup !== undefined) { updates.assignment_group_id = newGroup ? newGroup.id : null; updates.assignment_group = newGroup ? newGroup.name : null; }

    let { data: updatedIncident, error: updateErr } = await supabase
      .from('incidents')
      .update(updates)
      .eq('client_incident_id', incidentId)
      .select()
      .maybeSingle();

    if (updateErr) {
      const basicUpdates: Record<string, any> = {};
      if (body.description !== undefined) basicUpdates.description = body.description;
      if (body.priority !== undefined) basicUpdates.priority = body.priority;
      if (body.status !== undefined) basicUpdates.status = body.status;

      const fallback = await supabase
        .from('incidents')
        .update(basicUpdates)
        .eq('client_incident_id', incidentId)
        .select()
        .maybeSingle();

      updatedIncident = fallback.data;
    }

    const changes: string[] = [];
    if (body.priority && body.priority !== current.priority) {
      changes.push(`Priority changed from ${current.priority} to ${body.priority}`);
    }
    if (body.impact && body.impact !== current.impact) {
      changes.push(`Impact changed from "${current.impact || 'None'}" to "${body.impact}"`);
    }
    if (body.urgency && body.urgency !== current.urgency) {
      changes.push(`Urgency changed from "${current.urgency || 'None'}" to "${body.urgency}"`);
    }
    if (body.status && body.status !== current.status) {
      changes.push(`State changed from ${current.status} to ${body.status}`);
    }

    const groupChanged = newGroup !== undefined && (newGroup ? newGroup.id : null) !== (current.assignment_group_id || null);
    if (groupChanged) {
      changes.push(newGroup ? `Assignment group changed from "${current.assignment_group || 'None'}" to "${newGroup.name}"` : `Assignment group cleared (waiting for assignment)`);
    }
    const plantChanged =
      routing.plants &&
      body.plant_name !== undefined &&
      body.plant_name !== (current.plant_name || '');
    if (plantChanged) {
      changes.push(`Plant Name changed from "${current.plant_name || 'None'}" to "${body.plant_name}"`);
    }

    const currentAssigneeClean = (current.assigned_to || '').trim();
    const newAssigneeClean = (normalizedNewAssignee || '').trim();
    const assigneeChanged =
      normalizedNewAssignee !== undefined &&
      newAssigneeClean !== currentAssigneeClean;

    if (assigneeChanged) {
      changes.push(
        newAssigneeClean
          ? `Assigned to "${newAssigneeClean}"`
          : `Assigned to cleared (Unassigned)`
      );
    }

    let emailTriggered = false;
    let emailDispatchResult: { ok: boolean; recipients: string[]; error?: string } = {
      ok: false,
      recipients: [],
    };
    let emailLogLine = '';

    if (plantChanged || groupChanged || (assigneeChanged && newAssigneeClean !== '')) {
      emailTriggered = true;
      const targetPlant = routing.plants ? String(body.plant_name || current.plant_name || '') : '';
      const targetAssignee = newAssigneeClean || currentAssigneeClean || 'Unassigned (waiting for assignment)';

      emailDispatchResult = await sendPlantIncidentEmail(c.env, {
        incidentId,
        priority: body.priority || current.priority || '',
        plantName: targetPlant,
        plantCode: body.plant_code || current.plant_code || '',
        description: body.description || current.description || 'Security Incident',
        photoUrl: current.photo_url || null,
        photoUrls: current.photo_urls,
        assignedTo: targetAssignee,
        status: body.status || current.status || 'OPEN',
        workNote: body.work_note,
        tenantId: current.tenant_id,
        caseNumber: current.case_number ?? null,
        groupId: effectiveGroup?.id || null,
        groupName: effectiveGroup?.name || '',
        includeManagerFallback: !targetPlant && !effectiveGroup,
      });

      emailLogLine = emailDispatchResult.ok
        ? `Auto-Email Dispatched for ${routeText(targetPlant, effectiveGroup?.name || '')} to (${emailDispatchResult.recipients.join(', ')})`
        : `Auto-Email Notice for ${routeText(targetPlant, effectiveGroup?.name || '')}: ${emailDispatchResult.error}`;
    }

    let createdActivity = null;
    const combinedMessage = [
      body.work_note ? body.work_note.trim() : '',
      changes.length > 0 ? `Field Changes: ${changes.join(', ')}` : '',
      emailLogLine
    ].filter(Boolean).join('\n\n');

    if (combinedMessage) {
      const { data: logData } = await supabase
        .from('incident_updates')
        .insert([{
          incident_id: incidentId,
          sender_type: 'admin',
          sender_name: body.updated_by || 'System Administrator',
          message: combinedMessage,
          photo_url: null
        }])
        .select()
        .single();

      createdActivity = logData;
    }

    return c.json({ 
      success: true, 
      incident: updatedIncident, 
      activity: createdActivity,
      email_triggered: emailTriggered,
      email_dispatched: emailDispatchResult.ok,
      email_recipients: emailDispatchResult.recipients,
      email_error: emailDispatchResult.error
    });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Failed to update incident') }, 500);
  }
});

app.patch('/api/v1/incidents/:id/resolve', async (c) => {
  try {
    const rawParam = c.req.param('id');
    const body = await c.req.json();
    const supabase = getSupabase(c.env);

    const current = await resolveIncidentRecord(supabase, rawParam, scopeTenant(c));
    const incidentId = current?.client_incident_id || rawParam;

    const resolutionCode = body.resolution_code || 'Solved (Permanently)';
    const resolutionNotes = body.resolution_notes;
    const resolvedBy = body.resolved_by || 'System Administrator';

    if (!resolutionNotes || resolutionNotes.trim() === '') {
      return c.json({ 
        success: false, 
        message: 'Resolution notes are mandatory to resolve this incident.' 
      }, 400);
    }

    let { data: resolvedIncident, error: incError } = await supabase
      .from('incidents')
      .update({ 
        status: 'RESOLVED',
        resolution_code: resolutionCode,
        resolution_notes: resolutionNotes.trim(),
        resolved_by: resolvedBy,
        resolved_at: new Date().toISOString()
      })
      .eq('client_incident_id', incidentId)
      .select()
      .maybeSingle();

    if (incError) {
      const fallback = await supabase
        .from('incidents')
        .update({ status: 'RESOLVED' })
        .eq('client_incident_id', incidentId)
        .select()
        .maybeSingle();
      resolvedIncident = fallback.data;
    }

    const activityMessage = `INCIDENT RESOLVED\nResolution Code: ${resolutionCode}\nResolution Notes: ${resolutionNotes.trim()}`;

    const { data: newUpdate } = await supabase
      .from('incident_updates')
      .insert([{
        incident_id: incidentId,
        sender_type: 'admin',
        sender_name: resolvedBy,
        message: activityMessage,
        photo_url: null
      }])
      .select()
      .single();

    return c.json({ 
      success: true, 
      incident: resolvedIncident || { status: 'RESOLVED' }, 
      activity: newUpdate 
    });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Failed to resolve incident') }, 500);
  }
});

app.delete('/api/v1/incidents/:id', async (c) => {
  try {
    const rawParam = c.req.param('id');
    const supabase = getSupabase(c.env);

    const current = await resolveIncidentRecord(supabase, rawParam, scopeTenant(c));
    const incidentId = current?.client_incident_id || rawParam;

    const { error } = await supabase
      .from('incidents')
      .delete()
      .eq('client_incident_id', incidentId);

    if (error) return c.json({ success: false, message: errMsg(error) }, 500);
    return c.json({ success: true, message: 'Incident deleted successfully' });
  } catch (error: any) {
    return c.json({ success: false, message: errMsg(error, 'Failed to delete incident') }, 500);
  }
});

// ==========================================
// 7. ADMIN CONFIGS & GOOGLE OAUTH2 REFRESH TOKEN DISPATCH
// ==========================================
async function resolveAdminTenantId(c: any, supabase: any): Promise<string | null> {
  const a = c.get('auth') as AuthContext;
  const queryTenant = c.req.query('tenant_id');
  if (a.tier === 'SUPER_ADMIN') {
    if (queryTenant) return queryTenant;
    if (a.tenant_id) return a.tenant_id;
    const { data: firstTenant } = await supabase
      .from('tenants')
      .select('id')
      .order('created_at', { ascending: true })
      .limit(1)
      .maybeSingle();
    return firstTenant?.id || null;
  }
  return a.tenant_id || null;
}

app.get('/api/v1/admin/configs', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const tenantId = await resolveAdminTenantId(c, supabase);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);

    const features = await tenantFeaturesFor(supabase, tenantId);
    const cfg = await loadTenantConfig(supabase, tenantId);

    const configs = Object.entries(cfg)
      .filter(([k]) => a.tier === 'SUPER_ADMIN' || configKeyAllowed(k, features))
      .map(([k, v]) => ({ key_name: k, key_value: SECRET_KEYS.has(k) && v ? MASK : v }));
    return c.json({ success: true, configs });
  } catch (error) {
    return c.json({ success: false, message: 'Failed to load configs' }, 500);
  }
});

app.post('/api/v1/admin/configs', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const tenantId = await resolveAdminTenantId(c, supabase);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);

    const body = await c.req.json();
    const rows: any[] = Array.isArray(body) ? body : [body];
    const features = await tenantFeaturesFor(supabase, tenantId);

    const toWrite: { key_name: string; key_value: any }[] = [];
    for (const r of rows) {
      const key = String(r?.key_name || '');
      if (!key) continue;
      // Skip keys for unpurchased channels instead of failing the entire save batch
      if (a.tier !== 'SUPER_ADMIN' && !configKeyAllowed(key, features)) {
        continue;
      }
      if (r.key_value === MASK) continue; // unchanged secret echoed back by the form
      toWrite.push({ key_name: cfgKey(tenantId, key), key_value: r.key_value });
    }
    if (toWrite.length > 0) {
      const { error } = await supabase.from('admin_configurations').upsert(toWrite, { onConflict: 'key_name' });
      if (error) throw error;
    }
    return c.json({ success: true, message: 'Configurations updated' });
  } catch (error) {
    return c.json({ success: false, message: 'Failed to save configs' }, 500);
  }
});

app.post('/api/v1/admin/test-smtp', async (c) => {
  try {
    const supabase = getSupabase(c.env);
    const tenantId = await resolveAdminTenantId(c, supabase);
    if (!tenantId) return c.json({ success: false, message: 'tenant_id is required.' }, 400);
    const body = await c.req.json().catch(() => ({}));
    const cfg = await loadTenantConfig(supabase, tenantId);

    const customRecipient = String(body?.to || '').trim();
    const fallbackRecipient = String(cfg['SMTP_FROM_EMAIL'] || cfg['SMTP_USER'] || cfg['MANAGER_EMAIL'] || '').trim();
    const recipients = customRecipient
      ? customRecipient.split(/[;,\s]+/).filter((e) => e.includes('@'))
      : fallbackRecipient
        ? [fallbackRecipient]
        : [];

    if (recipients.length === 0) {
      return c.json({ success: false, message: 'Enter a test recipient email address or set From / Sender Email first.' }, 400);
    }

    const smtpHost = String(cfg['SMTP_HOST'] || '').trim();
    if (resolveEmailProvider(cfg) !== 'M365_GRAPH' && !smtpHost) {
      return c.json({ success: false, message: 'SMTP Host is empty. Select Microsoft Graph API or click "Office 365 Preset" and save first.' }, 400);
    }

    const useGraph = resolveEmailProvider(cfg) === 'M365_GRAPH';
    const res = useGraph
      ? await sendViaMicrosoftGraph(cfg, {
          to: recipients,
          subject: '[Rakshak Patrol] Microsoft 365 Graph API Configuration Test',
          html: '<div style="font-family:Arial,sans-serif;padding:16px;border:1px solid #e2e8f0;border-radius:8px;"><h3 style="margin:0 0 8px;color:#0f172a;">Microsoft 365 Graph API Connected</h3><p style="margin:0;color:#334155;">This test email confirms that Rakshak Security Patrol is sending emails via Microsoft Graph API OAuth2.</p></div>',
          senderEmail: cfg['M365_SENDER_EMAIL'] || cfg['SMTP_FROM_EMAIL'] || cfg['SMTP_USER'],
        })
      : await sendViaSmtp(cfg, {
      to: recipients,
      subject: '[Rakshak Patrol] Office 365 / SMTP Configuration Test',
      html: '<div style="font-family:Arial,sans-serif;padding:16px;border:1px solid #e2e8f0;border-radius:8px;"><h3 style="margin:0 0 8px;color:#0f172a;">Office 365 / SMTP Connection Verified</h3><p style="margin:0;color:#334155;">This test email confirms that your Microsoft Office 365 SMTP gateway is configured and delivering emails from Rakshak Security Patrol.</p></div>',
      senderName: cfg['GMAIL_SENDER_NAME'] || 'Rakshak Security Patrol',
      senderEmail: cfg['SMTP_FROM_EMAIL'] || cfg['SMTP_USER'],
    });

    if (!res.ok) {
      return c.json({ success: false, message: res.error || 'Office 365 SMTP delivery failed.' }, 400);
    }
    return c.json({ success: true, recipients });
  } catch (err: any) {
    return c.json({ success: false, message: err?.message || 'Unexpected error testing SMTP.' }, 500);
  }
});

app.post('/api/v1/admin/test-gmail', async (c) => {
  const supabase = getSupabase(c.env);
  const tenantId = await resolveAdminTenantId(c, supabase);

  const result = await sendPlantIncidentEmail(c.env, {
    incidentId: '100999',
    priority: 'P2 - High',
    description: 'This is a live verification email from Rakshak Patrol using your Google OAuth2 credentials.',
    photoUrl: null,
    assignedTo: 'System Test',
    status: 'ACTIVE',
    includeManagerFallback: true,
    tenantId,
    forceProvider: 'GMAIL_OAUTH',
  });


  if (!result.ok) {
    return c.json({ success: false, message: result.error }, 400);
  }
  return c.json({ success: true, recipients: result.recipients });
});

async function getValidGmailAccessToken(
  supabase: any,
  configMap: Record<string, string>,
  keyPrefix: string = '',
  saveToken = true // PHASE32_CALLS: a scheduled run does not store the short-lived token (saves a call; a new one is fetched every time anyway)
): Promise<{ token: string | null; error?: string }> {
  const clientId = (configMap['GMAIL_CLIENT_ID'] || '').trim();
  const clientSecret = (configMap['GMAIL_CLIENT_SECRET'] || '').trim();
  const refreshToken = (configMap['GMAIL_REFRESH_TOKEN'] || '').trim();

  if (clientId && refreshToken) {
    try {
      const params: Record<string, string> = {
        client_id: clientId,
        refresh_token: refreshToken,
        grant_type: 'refresh_token',
      };
      if (clientSecret) {
        params.client_secret = clientSecret;
      }

      const res = await fetch('https://oauth2.googleapis.com/token', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams(params).toString(),
      });

      const data: any = await res.json().catch(() => ({}));
      if (res.ok && data.access_token) {
        if (saveToken) await supabase
          .from('admin_configurations')
          .upsert([{ key_name: `${keyPrefix}GMAIL_ACCESS_TOKEN`, key_value: data.access_token }], {
            onConflict: 'key_name',
          });
        return { token: data.access_token };
      } else {
        return {
          token: null,
          error: `OAuth2 Refresh Token exchange failed: ${data.error_description || data.error || res.status}`,
        };
      }
    } catch (e: any) {
      return { token: null, error: e.message || 'Network error refreshing OAuth2 token' };
    }
  }

  const directToken = (configMap['GMAIL_ACCESS_TOKEN'] || '').trim();
  if (directToken) {
    return { token: directToken };
  }

  return {
    token: null,
    error: 'Missing OAuth2 Refresh Token in API Integrations.',
  };
}

// ---------- PHASE12_INCIDENT_GROUPS: where an incident alert goes ----------
// Two independent routes, each switched on or off per industry by the Super Admin:
//   Plant routing   -> the plant's users + the plant's own To/CC mail IDs
//   Assignment group-> the group's members + the group's own To/CC mail IDs
// If both are on and only one is chosen on the incident, only that one gets the alert. Both chosen = both, each person once.
// Neither chosen = "waiting for assignment": the alert goes to the manager so nothing is lost.
type IncidentRouting = { groups: boolean; plants: boolean }
type IncidentGroup = { id: string; name: string; member_ids: string[] }

function incidentRouting(a: any): IncidentRouting {
  if (a?.tier === 'SUPER_ADMIN') return { groups: true, plants: true }
  const i = a?.tenant_features?.module_incidents || {}
  return { groups: i.allow_assignment_groups === true, plants: i.allow_plant_routing === true }
}

function routeText(plant: string, group: string): string {
  const parts: string[] = []
  if (plant) parts.push(`Plant [${plant}]`)
  if (group) parts.push(`Group [${group}]`)
  return parts.length ? parts.join(' + ') : 'no plant or group - waiting for assignment (sent to the manager)'
}

async function loadActiveGroup(supabase: any, tenantId: string | null, groupId: any): Promise<IncidentGroup | null> {
  const id = String(groupId || '').trim()
  if (!id || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id)) return null
  const r = await supabase.from('assignment_groups').select('id, name, member_ids, is_active').eq('tenant_id', tenantId).eq('id', id).maybeSingle()
  if (r.error || !r.data || r.data.is_active === false) return null
  return { id: String(r.data.id), name: String(r.data.name), member_ids: (Array.isArray(r.data.member_ids) ? r.data.member_ids : []).map((x: any) => String(x)) }
}

/** The incident's plant. Chosen plant wins; otherwise the guard's own plant; otherwise the industry's only plant; otherwise none. */
async function resolveIncidentPlant(supabase: any, tenantId: string | null, guardId: string | null, plantId: any, plantName: any): Promise<{ id: string | null; name: string; code: string | null }> {
  const none = { id: null as string | null, name: '', code: null as string | null }
  const wantId = String(plantId || '').trim()
  const wantName = String(plantName || '').trim()
  const res = await supabase.from('plants').select('id, name, plant_code, is_active').eq('tenant_id', tenantId)
  const plants = (res.data || []).filter((p: any) => p.is_active !== false)
  const pick = (p: any) => ({ id: String(p.id), name: String(p.name), code: p.plant_code ? String(p.plant_code) : null })
  if (wantId) { const p = plants.find((x: any) => String(x.id) === wantId); if (p) return pick(p) }
  if (wantName) {
    const p = plants.find((x: any) => String(x.name || '').trim().toLowerCase() === wantName.toLowerCase())
    if (p) return pick(p)   // a name that is not one of this industry's plants (old app default, typo) is ignored, never routed
  }
  if (guardId) {
    const [g, blob] = await Promise.all([
      supabase.from('guards').select('guard_id, assigned_plants').eq('tenant_id', tenantId).eq('guard_id', guardId).maybeSingle(),
      supabase.from('admin_configurations').select('key_value').eq('key_name', 'GUARD_EXTENDED_PROFILES').maybeSingle(),
    ])
    let ext: Record<string, any> = {}
    try { if (blob?.data?.key_value) ext = JSON.parse(blob.data.key_value) } catch (_) {}
    const mineNames: string[] = (Array.isArray(g?.data?.assigned_plants) && g.data.assigned_plants.length > 0
      ? g.data.assigned_plants : (Array.isArray(ext[guardId]?.assigned_plants) ? ext[guardId].assigned_plants : [])).map((n: any) => String(n).trim().toLowerCase())
    const mine = plants.filter((p: any) => mineNames.includes(String(p.name || '').trim().toLowerCase()))
    if (mine.length === 1) return pick(mine[0])
    if (mine.length > 1) return none
  }
  if (plants.length === 1) return pick(plants[0])
  return none
}

/** May this person be made the responder? Member of the chosen group, or assigned to the chosen plant. null = fine. */
async function checkAssignee(
  supabase: any, tenantId: string | null, assignee: string,
  plant: { id: string | null; name: string }, group: IncidentGroup | null, routing: IncidentRouting
): Promise<null | { status: 400 | 403; message: string }> {
  const [cand, profileRow] = await Promise.all([
    supabase.from('guards').select('guard_id, full_name, assigned_plants, is_active').eq('tenant_id', tenantId).eq('full_name', assignee),
    supabase.from('admin_configurations').select('key_value').eq('key_name', 'GUARD_EXTENDED_PROFILES').maybeSingle(),
  ])
  const active = (cand.data || []).filter((g: any) => g.is_active !== false)
  if (!routing.plants && !routing.groups) {
    return active.length ? null : { status: 403, message: 'The selected responder is not an active user of this industry.' }
  }
  let plantOk = false
  if (routing.plants && plant.name) {
    let q = supabase.from('plants').select('id, name, is_active').eq('tenant_id', tenantId)
    q = plant.id ? q.eq('id', plant.id) : q.eq('name', plant.name)
    const { data: p } = await q.maybeSingle()
    plantOk = !!p && p.is_active !== false
  }
  if (!plantOk && !group) {
    return { status: 400, message: routing.groups ? 'Choose an assignment group before assigning a responder.' : 'Select a valid active plant before assigning a responder.' }
  }
  let profileMap: Record<string, any> = {}
  try { profileMap = profileRow?.data?.key_value ? JSON.parse(profileRow.data.key_value) : {} } catch (_) {}
  const eligible = active.some((g: any) => {
    if (group && group.member_ids.includes(String(g.guard_id))) return true
    if (!plantOk) return false
    const plants = Array.isArray(g.assigned_plants) ? g.assigned_plants : (Array.isArray(profileMap[g.guard_id]?.assigned_plants) ? profileMap[g.guard_id].assigned_plants : [])
    return plants.some((p: string) => String(p).trim().toLowerCase() === plant.name.trim().toLowerCase())
  })
  if (eligible) return null
  return { status: 403, message: group && plantOk ? 'The selected responder is not in this group or plant.' : group ? 'The selected responder is not a member of this assignment group.' : 'The selected responder is not assigned to this plant.' }
}

// PHASE12_INCIDENT_APPS: an app user sees the incidents they reported AND the ones assigned to them
function mineFilter(guardId: string, name: string): string {
  const parts = [`guard_id.eq.${guardId}`];
  if (name) parts.push(`assigned_to.eq."${name.replace(/[\\"]/g, '\\$&')}"`);
  return parts.join(',');
}

// PHASE13_SUPERVISOR_SCOPE: which incidents an app user may see.
//   guard -> own (reported by / assigned to them); supervisor -> whole industry, or only their ticked plants when limited.
const SUPERVISOR_ROLES = ['shift supervisor', 'security manager'];
type IncidentScope = { kind: 'own' } | { kind: 'all' } | { kind: 'plants'; plants: string[] };

async function incidentScopeFor(supabase: any, a: any): Promise<IncidentScope> {
  if (a.tier !== 'USER') return { kind: 'all' };
  const { data: g } = await supabase.from('guards').select('role, assigned_plants').eq('guard_id', a.guard_id).maybeSingle();
  if (!g || !SUPERVISOR_ROLES.includes(String(g.role || '').trim().toLowerCase())) return { kind: 'own' };
  const ext = (await getGuardExtendedProfilesMap(supabase))[a.guard_id] || {};
  if (ext.limit_to_plants !== true) return { kind: 'all' };
  const raw: string[] = Array.isArray(g.assigned_plants) && g.assigned_plants.length > 0 ? g.assigned_plants : (Array.isArray(ext.assigned_plants) ? ext.assigned_plants : []);
  return { kind: 'plants', plants: Array.from(new Set<string>(raw.map((n: any) => String(n).trim()).filter(Boolean))) };
}

// PostgREST .or() filter for the scope, or null when nothing needs filtering
function scopeOrFilter(scope: IncidentScope, guardId: string, name: string): string | null {
  if (scope.kind === 'all') return null;
  let f = mineFilter(guardId, name);
  if (scope.kind === 'plants' && scope.plants.length > 0) {
    f += `,plant_name.in.(${scope.plants.map((p) => `"${p.replace(/[\\"]/g, '\\$&')}"`).join(',')})`;
  }
  return f;
}

async function isMyIncident(supabase: any, a: any, inc: any): Promise<boolean> {
  if (inc.guard_id === a.guard_id) return true;
  const scope = await incidentScopeFor(supabase, a);
  if (scope.kind === 'all') return true;
  if (scope.kind === 'plants') {
    const pn = String(inc.plant_name || '').trim().toLowerCase();
    if (pn && scope.plants.some((p) => p.toLowerCase() === pn)) return true;
  }
  const assigned = String(inc.assigned_to || '').trim().toLowerCase();
  if (!assigned) return false;
  const { data } = await supabase.from('guards').select('full_name').eq('tenant_id', inc.tenant_id).eq('guard_id', a.guard_id).maybeSingle();
  return String(data?.full_name || '').trim().toLowerCase() === assigned;
}

async function sendPlantIncidentEmail(
  env: Bindings,
  params: {
    incidentId: string;
    priority: string;
    plantName?: string;
    plantCode?: string;
    description: string;
    photoUrl: string | null;
    photoUrls?: string[];
    assignedTo: string;
    status: string;
    workNote?: string;
    includeManagerFallback?: boolean;
    tenantId?: string | null;
    caseNumber?: number | null;
    groupId?: string | null;
    groupName?: string;
    forceProvider?: 'M365_GRAPH' | 'SMTP' | 'GMAIL_OAUTH';
  }
): Promise<{ ok: boolean; recipients: string[]; error?: string }> {
  const supabase = getSupabase(env);
  if (!params.tenantId) return { ok: false, recipients: [], error: 'No tenant context for email dispatch' };

  const [configMap, guardsRes, blobRes] = await Promise.all([
    loadTenantConfig(supabase, params.tenantId),
    supabase.from('guards').select('*').eq('tenant_id', params.tenantId), // never email another tenant's staff
    supabase.from('admin_configurations').select('key_value').eq('key_name', 'GUARD_EXTENDED_PROFILES').maybeSingle()
  ]);
  if (blobRes.data?.key_value) configMap['GUARD_EXTENDED_PROFILES'] = blobRes.data.key_value;

  const selectedProvider = resolveEmailProvider(configMap, params.forceProvider);
  if (selectedProvider === 'NONE') {
    return { ok: false, recipients: [], error: 'All email gateways (Gmail OAuth2 / Office 365 / SMTP) are disabled in Integrations.' };
  }

  let extProfilesMap: Record<string, GuardExtendedProfile> = {};
  if (configMap['GUARD_EXTENDED_PROFILES']) {
    try {
      extProfilesMap = JSON.parse(configMap['GUARD_EXTENDED_PROFILES']);
    } catch (_) {}
  }

  const targetPlantClean = (params.plantName || '').trim().toLowerCase();
  const recipientSet = new Set<string>();

  let plantGuardIds = new Set<string>();
  let matchedPlantCode = '';
  let plantToEmails: string[] = [];
  let plantCcEmails: string[] = [];
  let plantMuted = false;
  if (targetPlantClean) {
    let plantQ: any = await supabase
      .from('plants')
      .select('name, plant_code, assigned_guard_ids, email_notifications_enabled, to_emails, cc_emails')
      .eq('tenant_id', params.tenantId);
    if (plantQ.error) plantQ = await supabase.from('plants').select('name, plant_code, assigned_guard_ids, email_notifications_enabled').eq('tenant_id', params.tenantId);   // mail columns not created yet
    const plantRows = plantQ.data;
    const matchedPlant = (plantRows || []).find(
      (p: any) => String(p.name || '').trim().toLowerCase() === targetPlantClean
    );
    if (matchedPlant) {
      matchedPlantCode = matchedPlant.plant_code || '';
      if (matchedPlant.email_notifications_enabled === false) {
        if (!params.groupId) return { ok: false, recipients: [], error: `Email notifications are disabled for plant "${matchedPlant.name}".` };
        plantMuted = true;   // the plant is muted, the assignment group still gets its alert
      } else {
        plantToEmails = splitEmails(matchedPlant.to_emails);
        plantCcEmails = splitEmails(matchedPlant.cc_emails);
        if (Array.isArray(matchedPlant.assigned_guard_ids)) {
          plantGuardIds = new Set(matchedPlant.assigned_guard_ids.map((id: any) => String(id)));
        }
      }
    }
  }

  (guardsRes.data || []).forEach((g: any) => {
    if (g.is_active === false) return;
    const ext = extProfilesMap[g.guard_id] || {};
    const gPlants: string[] =
      Array.isArray(g.assigned_plants) && g.assigned_plants.length > 0
        ? g.assigned_plants
        : Array.isArray(ext.assigned_plants)
        ? ext.assigned_plants
        : [];

    const assignedInPlantTable = plantGuardIds.has(String(g.guard_id));
    const assignedInGuardProfile =
      targetPlantClean !== '' && !plantMuted &&
      gPlants.some((p) => (p || '').trim().toLowerCase() === targetPlantClean);

    const memberEmail = safeEmail(g.email || ext.email || '');
    if ((assignedInPlantTable || assignedInGuardProfile) && memberEmail) {
      recipientSet.add(memberEmail);
    }
  });

  // PHASE12_INCIDENT_GROUPS: the assignment group's members + its own To / CC mail IDs
  let groupCcEmails: string[] = [];
  let groupLabel = (params.groupName || '').trim();
  if (params.groupId) {
    const gq: any = await supabase.from('assignment_groups').select('name, member_ids, to_emails, cc_emails, is_active').eq('tenant_id', params.tenantId).eq('id', params.groupId).maybeSingle();
    const grp = gq?.data;
    if (grp && grp.is_active !== false) {
      groupLabel = String(grp.name || groupLabel);
      const memberIds = new Set((Array.isArray(grp.member_ids) ? grp.member_ids : []).map((x: any) => String(x)));
      (guardsRes.data || []).forEach((g: any) => {
        if (g.is_active === false || !memberIds.has(String(g.guard_id))) return;
        const gExt = extProfilesMap[g.guard_id] || {};
        const em = safeEmail(g.email || gExt.email || '');
        if (em) recipientSet.add(em);
      });
      for (const e of splitEmails(grp.to_emails)) recipientSet.add(e);
      groupCcEmails = splitEmails(grp.cc_emails);
    }
  }

  if (params.includeManagerFallback) {
    const managerEmail = safeEmail(configMap['MANAGER_EMAIL'] || '');
    if (managerEmail) {
      recipientSet.add(managerEmail);
    }
  }

  for (const e of plantToEmails) recipientSet.add(e);   // the plant's own To mail IDs (no login needed)
  const mailGroups = dedupeMailGroups({
    to: Array.from(recipientSet),
    cc: [...plantCcEmails, ...groupCcEmails, ...splitEmails(configMap['INCIDENT_ALERT_CC'])],
    bcc: splitEmails(configMap['INCIDENT_ALERT_BCC']),
  });
  const recipients = mailGroups.to;
  const extra = { cc: mailGroups.cc, bcc: mailGroups.bcc };
  if (recipients.length === 0) {
    return {
      ok: false,
      recipients: [],
      error: `No email address is configured for ${params.plantName ? `plant "${params.plantName}"` : groupLabel ? `group "${groupLabel}"` : 'this incident (set a manager email in Integrations)'}.`,
    };
  }

  const caseNumber = params.caseNumber
    ? `RKS-${String(params.caseNumber).padStart(6, '0')}`
    : `RKS-${params.incidentId.replace(/[^0-9]/g, '').padEnd(6, '0').slice(0, 6)}`;
  const finalPlantCode = (params.plantCode || matchedPlantCode || '').trim();
  const routeName = params.plantName || groupLabel || 'Awaiting assignment';
  const plantLabel = params.plantName
    ? `${params.plantName}${finalPlantCode ? ` (${finalPlantCode})` : ''}`
    : routeName;
  const incidentResult = await supabase.from('incidents').select('*')
    .eq('tenant_id', params.tenantId).eq('client_incident_id', params.incidentId).maybeSingle();
  const incident = incidentResult.data;
  const observation = String(incident?.title || params.description || 'Security Incident').replace(/[\r\n]+/g, ' ').slice(0, 180);
  const reporter = (guardsRes.data || []).find((g: any) => String(g.guard_id) === String(incident?.guard_id));
  const reportedMs = Date.parse(incident?.reported_at || '');
  const reportedOn = Number.isFinite(reportedMs) ? `${localDate(env, reportedMs)} ${localHM(env, reportedMs)}` : 'Not recorded';
  const subjectText = `[Security Observation] Case No. ${caseNumber} – ${observation}`;
  const encodedSubject = `=?utf-8?B?${utf8ToBase64(subjectText)}?=`;

  // Incident attachments only; never fetch arbitrary external URLs.
  const photoUrls = [...new Set([...(Array.isArray(params.photoUrls) ? params.photoUrls : []), params.photoUrl]
    .filter((u): u is string => typeof u === 'string' && /^https:\/\//.test(u)))].slice(0, 5);
  const files: EmailAttachment[] = [];
  let remaining = 1024 * 1024; // conservative aggregate raw-byte budget for Workers Free
  for (const [i, u] of photoUrls.entries()) {
    try {
      const key = extractR2StorageKey(u);
      if (!key || !/^incidents\/photo_[a-f0-9-]+\.(jpg|jpeg|png|webp|gif)$/i.test(key)) continue;
      const meta = await env.R2_BUCKET.head(key);
      if (!meta || meta.size > remaining) continue;
      const obj = await env.R2_BUCKET.get(key);
      if (!obj || obj.size > remaining) continue;
      const type = obj.httpMetadata?.contentType || '';
      const ext = ({ 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp', 'image/gif': 'gif' } as Record<string, string>)[type];
      if (!ext) continue;
      const bytes = new Uint8Array(await obj.arrayBuffer());
      // Native encoding avoids per-byte JS loops on Workers Free.
      const native = bytes as Uint8Array & { toBase64?: () => string };
      if (typeof native.toBase64 !== 'function') continue;
      files.push({ filename: `${caseNumber}_Evidence_${String(i + 1).padStart(2, '0')}.${ext}`, contentType: type, contentBase64: native.toBase64() });
      remaining -= bytes.length;
    } catch { console.warn('incident evidence attachment unavailable', { caseNumber, index: i + 1 }); }
  }
  const attachment = files.length ? { ...files[0], also: files.slice(1) } : undefined;
  console.info('incident attachment summary', { caseNumber, requested: photoUrls.length, attached: files.length });
  const observationRows = [
    ['Plant Name', params.plantName || 'Not assigned'],
    ['Location', incidentText(incident?.description || params.description).location],
    ['Observation', observation], ['Description', incidentText(incident?.description || params.description).description],
    // PHASE20_EMAIL: no GPS row in the incident e-mail (the location stays in the portal, GIS map and reports)
    ['Reported On', reportedOn], ['Reported By', reporter?.full_name || 'Not recorded'],
    ['Evidence', files.length ? `${files.length} photo(s) attached${files.length < photoUrls.length ? ` of ${photoUrls.length}` : ''}` : photoUrls.length ? 'Photo recorded; attachment unavailable' : 'No photo attached'],
    ...(groupLabel ? [['Assignment Group', groupLabel]] : []),
    ...(params.status !== 'OPEN' ? [['Status', params.status]] : []),
    ...(params.workNote ? [['Instructions', params.workNote]] : []),
  ];
  const htmlBody = `<div style="font-family:Arial,sans-serif;max-width:650px;">
    <h2 style="background:#e32620;color:#fff;text-align:center;padding:14px;margin:0;">Security Observation</h2>
    <p>Case No. ${esc(caseNumber)}</p>
    <table style="width:100%;border-collapse:collapse;">${observationRows.map(([label,value]) => `<tr><td style="width:30%;padding:12px;border:1px solid #64748b;background:#d9e2f3;font-weight:bold;">${esc(label)}</td><td style="padding:12px;border:1px solid #64748b;background:#d9e2f3;">${esc(value)}</td></tr>`).join('')}</table>
    <p style="font-size:11px;color:#64748b;">Rakshak Smart QR Patrol</p></div>`;

  if (selectedProvider === 'M365_GRAPH') {
    const graphRes = await sendViaMicrosoftGraph(configMap, {
      to: recipients,
      cc: extra.cc,
      bcc: extra.bcc,
      subject: subjectText,
      html: htmlBody,
      attachment,
      senderEmail: configMap['M365_SENDER_EMAIL'] || configMap['GMAIL_SENDER_EMAIL'] || configMap['MANAGER_EMAIL'],
    });
    return { ok: graphRes.ok, recipients, error: graphRes.error };
  }

  if (selectedProvider === 'SMTP') {
    const smtpRes = await sendViaSmtp(configMap, {
      to: recipients,
      subject: subjectText,
      html: htmlBody,
      attachment,
      cc: extra.cc,
      bcc: extra.bcc,
      senderName: configMap['GMAIL_SENDER_NAME'],
      senderEmail: configMap['SMTP_FROM_EMAIL'] || configMap['SMTP_USER'] || configMap['GMAIL_SENDER_EMAIL'] || configMap['MANAGER_EMAIL'],
    });
    return { ok: smtpRes.ok, recipients, error: smtpRes.error };
  }

  const tokenResult = await getValidGmailAccessToken(supabase, configMap, `t:${params.tenantId}:`);
  if (!tokenResult.token) {
    return { ok: false, recipients, error: tokenResult.error };
  }
  const incidentFromHeaders = buildFromHeader(configMap['GMAIL_SENDER_NAME'], configMap['GMAIL_SENDER_EMAIL'] || configMap['MANAGER_EMAIL']);

  const headers = [...incidentFromHeaders, ...mailHeaderLines(recipients, extra?.cc, extra?.bcc, true), `Subject: ${encodedSubject}`, 'MIME-Version: 1.0'];
  const boundary = `rakshak_${crypto.randomUUID()}`;
  const emailLines = attachment ? [
    ...headers, `Content-Type: multipart/mixed; boundary="${boundary}"`, '',
    `--${boundary}`, 'Content-Type: text/html; charset=utf-8', 'Content-Transfer-Encoding: base64', '',
    chunkBase64(utf8ToBase64(htmlBody)), '', ...attachmentParts(boundary, attachment), `--${boundary}--`, ''
  ] : [...headers, 'Content-Type: text/html; charset=utf-8', '', htmlBody];
  const rawBytes = new TextEncoder().encode(emailLines.join('\r\n')) as Uint8Array & { toBase64?: () => string };
  const base64EncodedEmail = (typeof rawBytes.toBase64 === 'function' ? rawBytes.toBase64() : utf8ToBase64(emailLines.join('\r\n')))
    .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

  try {
    const response = await fetch('https://gmail.googleapis.com/gmail/v1/users/me/messages/send', {
      method: 'POST',
      headers: {
        'Authorization': `Bearer ${tokenResult.token}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ raw: base64EncodedEmail })
    });

    if (!response.ok) {
      const errBody: any = await response.json().catch(() => ({}));
      const msg = errBody?.error?.message || `HTTP ${response.status}`;
      return {
        ok: false,
        recipients,
        error: `${msg}`,
      };
    }

    return { ok: true, recipients };
  } catch (err: any) {
    return { ok: false, recipients, error: err.message || 'Network error calling Gmail API' };
  }
}

async function sendWhatsAppAlert(env: Bindings, tenantId: string, incidentId: string, priority: string, description: string) {
  const supabase = getSupabase(env);
  const configMap = await loadTenantConfig(supabase, tenantId);
  if (configMap['ENABLE_WHATSAPP'] !== 'true') return false;

  const token = configMap['WHATSAPP_API_TOKEN'];
  const phoneId = configMap['WHATSAPP_PHONE_ID']; 
  const managerPhone = configMap['MANAGER_PHONE']; 

  if (!token || !managerPhone || !phoneId) return false;

  const payload = {
    messaging_product: "whatsapp",
    to: managerPhone,
    type: "text",
    text: {
      body: `*CRITICAL ALERT: ${priority} INCIDENT*\n\nAn incident has been open for 10 minutes and requires immediate attention.\n\n*ID:* ${incidentId}\n*Details:* ${description}\n\nPlease check the admin dashboard immediately.`
    }
  };

  try {
    const response = await fetch(`https://graph.facebook.com/v17.0/${phoneId}/messages`, {
      method: 'POST',
      headers: {
        'Authorization': `Bearer ${token}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify(payload)
    });
    return response.ok;
  } catch (err) {
    return false;
  }
}

async function sendGoogleEmergencyEmail(env: Bindings, tenantId: string, incidentId: string, priority: string, description: string, photoUrl: string | null, caseNumber?: number | null, photoUrls?: string[]) {
  const res = await sendPlantIncidentEmail(env, {
    incidentId,
    priority,
    description,
    photoUrl,
    photoUrls,
    assignedTo: 'SLA Escalation',
    status: 'ESCALATED',
    includeManagerFallback: true,
    tenantId,
    caseNumber,
  });
  return res.ok;
}

// --- WORKER EXPORT ---
export default {
  fetch: async (request: Request, env: Bindings, ctx: ExecutionContext) => {
    return app.fetch(request, env, ctx)
  },
  
  scheduled: async (event: ScheduledEvent, env: Bindings, ctx: ExecutionContext) => {
    // Every-2-days Supabase keepalive cron ("0 6 */2 * *")
    if (event.cron === '0 6 */2 * *') {
      try { await pingSupabaseKeepalive(env, 'CRON'); } catch (e) { console.error('pingSupabaseKeepalive failed', e); }
      return;
    }

    // PHASE32_SHIFT: shift reports have their own timer, so they never use up the calls of the scheduled report
    if (event.cron === '*/2 * * * *') {
      try { await runDailyReports(env, true); } catch (e) { console.error('shift reports failed', e); }
      return;
    }

    // Housekeeping first, each guarded so one failure never blocks incident escalation below.
    // PHASE22_SCHED: the report goes FIRST (clean run, like Send Now). Closing stale runs only on runs where no report was built.
    let builtReport = false;
    try { builtReport = await runDailyReports(env); } catch (e) { console.error('runDailyReports failed', e); }
    if (!builtReport) { try { await closeStaleRuns(env); } catch (e) { console.error('closeStaleRuns failed', e); } }

    const supabase = getSupabase(env);
    const tenMinutesAgo = new Date(Date.now() - 10 * 60000).toISOString();
    
    const { data: incidents, error } = await supabase
      .from('incidents')
      .select('*')
      .in('priority', ['P1', 'P2'])
      .eq('status', 'OPEN')
      .lte('reported_at', tenMinutesAgo);

    if (error || !incidents || incidents.length === 0) return;

    // Each tenant is escalated only through channels THEY bought, with THEIR credentials.
    const { data: tenantRows } = await supabase.from('tenants').select('id, features, status');
    const tenants = new Map<string, { f: ReturnType<typeof normalizeTenantFeatures>; active: boolean }>(
      (tenantRows || []).map((t: any) => [t.id, { f: normalizeTenantFeatures(t.features), active: (t.status || 'ACTIVE') === 'ACTIVE' }])
    );

    for (const incident of incidents) {
      const t = incident.tenant_id ? tenants.get(incident.tenant_id) : undefined;
      if (!t || !t.active || !t.f.module_incidents.enabled) continue; // no licence => no escalation, no notifications

      const jobs: Promise<any>[] = [];
      if (t.f.module_integrations.channels.gmail_oauth) {
        jobs.push(sendGoogleEmergencyEmail(env, incident.tenant_id, incident.client_incident_id, incident.priority, incident.description, incident.photo_url, incident.case_number, incident.photo_urls));
      }
      if (t.f.module_integrations.channels.whatsapp_api) {
        jobs.push(sendWhatsAppAlert(env, incident.tenant_id, incident.client_incident_id, incident.priority, incident.description));
      }
      await Promise.all(jobs);

      await supabase
        .from('incidents')
        .update({ status: 'ESCALATED' })
        .eq('client_incident_id', incident.client_incident_id);
    }
  }
}
