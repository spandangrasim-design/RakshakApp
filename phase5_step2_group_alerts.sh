#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 5 / STEP 2 : fewer, clearer alerts (one incident per guard instead of one row per tap)
#   1. Geofence alerts page: attempts by the same guard within 10 minutes are combined into ONE incident:
#        - one row + one dot on the map per incident (first known location)
#        - shows the time window, how many attempts, what they tried, the biggest distance, Blocked/Trial
#        - "Details" opens the individual attempts
#        - tiles / filters count incidents; a note says how many attempts were combined
#   2. backend enforce.ts: the background location pings (every few seconds) of a guard who is outside the zone
#      are stored at most once every 5 minutes per guard, so the table no longer fills up with them.
#      (Real actions - start route, scan, complete - are still all stored.)
#   Needs phase5_step1_violations_map.sh applied first (it is).
#   bash phase5_step2_group_alerts.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="frontend/src/pages/GeofenceAlertsPage.tsx backend/src/geofence/enforce.ts"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found). Is phase5_step1 applied?"; exit 1; }; done
BK="_phase0_backup/phase5_step2"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi

PAGE=$(cat <<'TSX'
import React, { useCallback, useEffect, useRef, useState } from 'react';
import L from 'leaflet';
import 'leaflet/dist/leaflet.css';
import { AlertTriangle, Loader2, MapPin, RefreshCw } from 'lucide-react';
import { API_V1 } from '../lib/api';
import { useAuth } from '../context/AuthContext';
import { toast } from '../components/ui/Toast';

/**
 * Industry Admin: where and when guards were blocked (or WOULD have been blocked in trial mode) by the geofence.
 * Data: GET /api/v1/geofence/events. Attempts by one guard within 10 minutes are shown as ONE incident.
 */

interface Ev {
  id: number;
  at: string;
  guard_id: string | null;
  guard_name: string;
  employee_code: string;
  op: string;
  decision: 'BLOCK' | 'AUDIT_BLOCK';
  code: string | null;
  distance_m: number | null;
  accuracy_m: number | null;
  is_mocked: boolean;
  lat: number | null;
  lng: number | null;
}
interface FenceShape {
  id: string;
  name: string;
  shape?: 'CIRCLE' | 'POLYGON';
  center_lat: number;
  center_lng: number;
  radius_m: number;
  boundary?: [number, number][] | null;
  is_active: boolean;
}
interface Payload { days: number; has_location: boolean; truncated: boolean; events: Ev[]; fences: FenceShape[] }
interface Incident {
  key: string;
  guard_id: string | null;
  guard_name: string;
  employee_code: string;
  start: string;
  end: string;
  count: number;
  tried: string[];
  code: string | null;
  blocked: boolean;
  mocked: boolean;
  maxDist: number | null;
  lat: number | null;
  lng: number | null;
  events: Ev[];
}

type ResultFilter = 'ALL' | 'BLOCK' | 'AUDIT_BLOCK' | 'MOCK';

const GAP_MS = 10 * 60 * 1000; // attempts closer together than this belong to the same incident
const DEFAULT_CENTER: [number, number] = [22.3072, 73.1812];
const TILE_STREET = (import.meta as any).env?.VITE_MAP_TILE_URL || 'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png';
const TILE_SAT = 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';

const esc = (s: string) => s.replace(/[&<>"']/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[ch] as string));
const fmtTime = (iso: string) => new Date(iso).toLocaleString('en-IN', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' });
const fmtClock = (iso: string) => new Date(iso).toLocaleTimeString('en-IN', { hour: '2-digit', minute: '2-digit' });
const fmtRange = (a: string, b: string) => (Math.abs(+new Date(b) - +new Date(a)) < 60000 ? fmtTime(a) : `${fmtTime(a)} - ${fmtClock(b)}`);
const fmtDist = (m: number | null) => (m === null || m === undefined ? '-' : m >= 1000 ? `${(m / 1000).toFixed(1)} km` : `${Math.round(m)} m`);
const isPing = (op: string) => /ping/i.test(op);
const opLabel = (op: string) => {
  const t = op.replace(/:id/g, '').replace(/[/_-]+/g, ' ').trim();
  return t ? t.charAt(0).toUpperCase() + t.slice(1) : 'Action';
};
const codeLabel = (c: string | null) =>
  c === 'OUTSIDE_GEOFENCE' ? 'Outside work zone'
    : c === 'GEOFENCE_MOCK_LOCATION' ? 'Fake GPS detected'
    : c === 'GEOFENCE_MISSING_GPS' ? 'No GPS signal'
    : c ? c.replace(/_/g, ' ').toLowerCase() : 'Outside work zone';

function buildIncidents(evs: Ev[]): Incident[] {
  const byGuard = new Map<string, Ev[]>();
  for (const e of evs) {
    const k = e.guard_id || e.guard_name || 'unknown';
    const list = byGuard.get(k);
    if (list) list.push(e); else byGuard.set(k, [e]);
  }
  const out: Incident[] = [];
  byGuard.forEach((list, k) => {
    list.sort((a, b) => +new Date(a.at) - +new Date(b.at));
    let cur: Incident | null = null;
    let last = 0;
    const codeCount = new Map<string, number>();
    const finish = () => {
      if (!cur) return;
      let best: string | null = null, n = 0;
      codeCount.forEach((v, c) => { if (v > n) { n = v; best = c; } });
      cur.code = best;
      codeCount.clear();
    };
    for (const e of list) {
      const t = +new Date(e.at);
      if (!cur || t - last > GAP_MS) {
        finish();
        cur = { key: `${k}|${e.id}`, guard_id: e.guard_id, guard_name: e.guard_name, employee_code: e.employee_code, start: e.at, end: e.at, count: 0, tried: [], code: null, blocked: false, mocked: false, maxDist: null, lat: null, lng: null, events: [] };
        out.push(cur);
      }
      last = t;
      cur.end = e.at;
      cur.count += 1;
      cur.events.push(e);
      if (e.decision === 'BLOCK') cur.blocked = true;
      if (e.is_mocked) cur.mocked = true;
      if (e.distance_m !== null && (cur.maxDist === null || e.distance_m > cur.maxDist)) cur.maxDist = e.distance_m;
      if (cur.lat === null && e.lat !== null && e.lng !== null) { cur.lat = e.lat; cur.lng = e.lng; }
      if (!isPing(e.op)) { const l = opLabel(e.op); if (!cur.tried.includes(l)) cur.tried.push(l); }
      const cc = e.code || 'OUTSIDE_GEOFENCE';
      codeCount.set(cc, (codeCount.get(cc) || 0) + 1);
    }
    finish();
  });
  out.sort((a, b) => +new Date(b.end) - +new Date(a.end));
  return out;
}
const triedText = (i: Incident) => (i.tried.length ? i.tried.join(', ') : 'Background location updates');

const dot = (i: Incident) => {
  const color = i.blocked ? '#dc2626' : '#f59e0b';
  const ring = i.mocked ? '#7c3aed' : '#fff';
  return L.divIcon({
    className: '',
    iconSize: [22, 22],
    iconAnchor: [11, 11],
    html: `<div style="width:22px;height:22px;border-radius:50%;background:${color};border:3px solid ${ring};box-shadow:0 1px 6px rgba(0,0,0,.5)"></div>`,
  });
};

const GeofenceAlertsPage: React.FC = () => {
  const { token } = useAuth();
  const [days, setDays] = useState(7);
  const [filter, setFilter] = useState<ResultFilter>('ALL');
  const [data, setData] = useState<Payload | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [layer, setLayer] = useState<'street' | 'satellite'>('street');
  const [mapReady, setMapReady] = useState(false);
  const [open, setOpen] = useState<string | null>(null);

  const mapEl = useRef<HTMLDivElement | null>(null);
  const map = useRef<L.Map | null>(null);
  const street = useRef<L.TileLayer | null>(null);
  const sat = useRef<L.TileLayer | null>(null);
  const group = useRef<L.LayerGroup | null>(null);
  const markers = useRef<Map<string, L.Marker>>(new Map());
  const fitKey = useRef('');

  const load = useCallback(async (quiet = false) => {
    if (quiet) setRefreshing(true);
    try {
      const res = await fetch(`${API_V1}/geofence/events?days=${days}`, { headers: { Authorization: `Bearer ${token}` } });
      const d = await res.json().catch(() => ({}));
      if (!res.ok || d?.success === false) throw new Error(d?.message || `Request failed (${res.status})`);
      setData(d as Payload);
    } catch (e: any) {
      toast(e.message || 'Could not load geofence alerts.', 'error');
    } finally {
      setLoading(false);
      setRefreshing(false);
    }
  }, [days, token]);

  useEffect(() => { load(); }, [load]);

  const all = data ? buildIncidents(data.events) : [];
  const incidents = all.filter((i) =>
    filter === 'ALL' ? true : filter === 'MOCK' ? i.mocked : filter === 'BLOCK' ? i.blocked : !i.blocked);

  /* ---- map (created once the container exists, i.e. after the first load) ---- */
  useEffect(() => {
    if (loading || !mapEl.current || map.current) return;
    const m = L.map(mapEl.current).setView(DEFAULT_CENTER, 14);
    street.current = L.tileLayer(TILE_STREET, { attribution: '&copy; OpenStreetMap', maxZoom: 19 }).addTo(m);
    sat.current = L.tileLayer(TILE_SAT, { attribution: 'Tiles &copy; Esri', maxZoom: 19 });
    group.current = L.layerGroup().addTo(m);
    map.current = m;
    setTimeout(() => m.invalidateSize(), 0);
    setMapReady(true);
    return () => { m.remove(); map.current = null; group.current = null; setMapReady(false); };
  }, [loading]);

  useEffect(() => {
    const m = map.current;
    if (!m || !street.current || !sat.current) return;
    if (layer === 'satellite') { m.removeLayer(street.current); sat.current.addTo(m); }
    else { m.removeLayer(sat.current); street.current.addTo(m); }
  }, [layer, mapReady]);

  /* ---- zones + one dot per incident ---- */
  useEffect(() => {
    const m = map.current, g = group.current;
    if (!m || !g || !data) return;
    g.clearLayers();
    markers.current.clear();
    const bounds: L.LatLng[] = [];
    for (const f of data.fences) {
      const st = { color: f.is_active ? '#2563eb' : '#94a3b8', weight: 2, fillOpacity: 0.12, dashArray: f.is_active ? undefined : '6 6' };
      const shape = f.shape === 'POLYGON' && f.boundary && f.boundary.length >= 3
        ? L.polygon(f.boundary, st)
        : L.circle([f.center_lat, f.center_lng], { radius: f.radius_m, ...st });
      shape.bindTooltip(esc(f.name), { sticky: true }).addTo(g);
      const b = (shape as any).getBounds?.();
      if (b) { bounds.push(b.getSouthWest(), b.getNorthEast()); }
    }
    for (const inc of incidents) {
      if (inc.lat === null || inc.lng === null) continue;
      const mk = L.marker([inc.lat, inc.lng], { icon: dot(inc) }).addTo(g);
      mk.bindPopup(
        `<b>${esc(inc.guard_name || 'Guard')}</b>${inc.employee_code ? ` (${esc(inc.employee_code)})` : ''}<br/>` +
        `${esc(fmtRange(inc.start, inc.end))}<br/>${esc(triedText(inc))}<br/>` +
        `${inc.count} attempt${inc.count > 1 ? 's' : ''} &middot; ${inc.blocked ? 'Blocked' : 'Trial (not blocked)'}` +
        `${inc.maxDist != null ? ` &middot; up to ${esc(fmtDist(inc.maxDist))} outside` : ''}` +
        `${inc.mocked ? '<br/><b style="color:#7c3aed">Fake GPS suspected</b>' : ''}`
      );
      markers.current.set(inc.key, mk);
      bounds.push(L.latLng(inc.lat, inc.lng));
    }
    const key = `${days}|${filter}|${data.events.length}|${data.fences.length}`;
    if (bounds.length && fitKey.current !== key) {
      fitKey.current = key;
      m.fitBounds(L.latLngBounds(bounds), { padding: [40, 40], maxZoom: 17 });
    }
  }, [data, incidents.length, filter, days, mapReady]); // eslint-disable-line react-hooks/exhaustive-deps

  const focus = (inc: Incident) => {
    const mk = markers.current.get(inc.key);
    if (!mk || !map.current) return;
    map.current.flyTo(mk.getLatLng(), Math.max(map.current.getZoom(), 17));
    mk.openPopup();
    mapEl.current?.scrollIntoView({ behavior: 'smooth', block: 'center' });
  };

  if (loading) {
    return <div className="page flex items-center gap-2 text-sm text-slate-500"><Loader2 className="h-4 w-4 animate-spin" /> Loading geofence alerts…</div>;
  }

  const blocked = all.filter((i) => i.blocked).length;
  const trial = all.length - blocked;
  const fake = all.filter((i) => i.mocked).length;
  const guards = new Set(all.map((i) => i.guard_id || i.guard_name)).size;
  const attempts = data?.events.length || 0;
  const withoutPlace = all.filter((i) => i.lat === null).length;

  const tile = (label: string, value: number, tone: string) => (
    <div className="rounded-xl border border-slate-200 bg-white p-4 shadow-xs">
      <div className={`text-2xl font-extrabold ${tone}`}>{value}</div>
      <div className="mt-0.5 text-xs font-semibold text-slate-500">{label}</div>
    </div>
  );

  return (
    <div className="page space-y-5">
      <section className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
        <div className="flex flex-wrap items-start justify-between gap-4">
          <div className="min-w-0">
            <h1 className="flex items-center gap-2 text-lg font-extrabold text-slate-900">
              <AlertTriangle className="h-5 w-5 text-amber-600" /> Geofence alerts
            </h1>
            <p className="mt-1 max-w-2xl text-sm text-slate-600">
              Each row is one incident: a guard who tried to work outside your approved zones. Attempts by the same guard within 10 minutes are combined.
              In trial mode ("Only record it") nobody is blocked, but the incidents are listed here so you can check your zones before switching to blocking.
            </p>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <select className="field" value={days} onChange={(e) => { setDays(Number(e.target.value)); }}>
              <option value={1}>Last 24 hours</option>
              <option value={7}>Last 7 days</option>
              <option value={30}>Last 30 days</option>
            </select>
            <select className="field" value={filter} onChange={(e) => setFilter(e.target.value as ResultFilter)}>
              <option value="ALL">All incidents</option>
              <option value="BLOCK">Blocked only</option>
              <option value="AUDIT_BLOCK">Trial only</option>
              <option value="MOCK">Fake GPS only</option>
            </select>
            <button type="button" className="btn-ghost" onClick={() => load(true)} disabled={refreshing} title="Refresh">
              <RefreshCw className={`h-4 w-4 ${refreshing ? 'animate-spin' : ''}`} />
            </button>
          </div>
        </div>

        <div className="mt-4 grid grid-cols-2 gap-3 sm:grid-cols-4">
          {tile('Blocked incidents', blocked, 'text-rose-600')}
          {tile('Trial incidents (not blocked)', trial, 'text-amber-600')}
          {tile('Guards involved', guards, 'text-slate-900')}
          {tile('Fake GPS suspected', fake, 'text-violet-600')}
        </div>
        <div className="mt-3 text-xs text-slate-500">{attempts} individual attempt{attempts === 1 ? '' : 's'} combined into {all.length} incident{all.length === 1 ? '' : 's'}.</div>

        {data && !data.has_location && (
          <div className="mt-4 rounded-xl border border-amber-200 bg-amber-50 p-3 text-xs text-amber-900">
            Locations are not being saved yet (database update 016 has not been run). Incidents are listed below but cannot be placed on the map.
          </div>
        )}
        {data && data.has_location && withoutPlace > 0 && (
          <div className="mt-3 rounded-xl border border-slate-200 bg-slate-50 p-3 text-xs text-slate-600">
            {withoutPlace} older incident{withoutPlace > 1 ? 's were' : ' was'} recorded before locations were saved: listed below, not shown on the map.
          </div>
        )}
        {data?.truncated && (
          <div className="mt-3 text-xs text-slate-500">Showing the latest 500 attempts. Choose a shorter period to see fewer.</div>
        )}
      </section>

      <section className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h2 className="flex items-center gap-2 text-sm font-extrabold text-slate-900"><MapPin className="h-4 w-4 text-brand-600" /> Map</h2>
          <div className="flex items-center gap-3 text-xs text-slate-600">
            <span className="flex items-center gap-1"><span className="inline-block h-3 w-3 rounded-full bg-rose-600" /> Blocked</span>
            <span className="flex items-center gap-1"><span className="inline-block h-3 w-3 rounded-full bg-amber-500" /> Trial</span>
            <span className="flex items-center gap-1"><span className="inline-block h-3 w-3 rounded-full border-2 border-violet-600 bg-white" /> Fake GPS</span>
          </div>
        </div>
        <div className="relative isolate mt-3 overflow-hidden rounded-xl border border-slate-200">
          <div ref={mapEl} className="h-[440px] w-full" />
          <div className="absolute right-3 top-3 z-[500] flex overflow-hidden rounded-lg border border-slate-300 bg-white text-xs font-bold shadow">
            <button type="button" onClick={() => setLayer('street')} className={`px-3 py-1.5 ${layer === 'street' ? 'bg-brand-600 text-white' : 'text-slate-700'}`}>Map</button>
            <button type="button" onClick={() => setLayer('satellite')} className={`px-3 py-1.5 ${layer === 'satellite' ? 'bg-brand-600 text-white' : 'text-slate-700'}`}>Satellite</button>
          </div>
        </div>
      </section>

      <section className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
        <h2 className="text-sm font-extrabold text-slate-900">Incidents ({incidents.length})</h2>
        {incidents.length === 0 ? (
          <p className="mt-3 text-sm text-slate-500">No incidents in this period.</p>
        ) : (
          <div className="mt-3 overflow-x-auto">
            <table>
              <thead>
                <tr><th>When</th><th>Guard</th><th>Tried to</th><th>Attempts</th><th>Reason</th><th>Outside by</th><th>Result</th><th></th></tr>
              </thead>
              <tbody>
                {incidents.map((inc) => (
                  <React.Fragment key={inc.key}>
                    <tr>
                      <td className="whitespace-nowrap">{fmtRange(inc.start, inc.end)}</td>
                      <td>{inc.guard_name || 'Guard'}{inc.employee_code ? <span className="text-slate-400"> ({inc.employee_code})</span> : null}</td>
                      <td>{triedText(inc)}</td>
                      <td>{inc.count}</td>
                      <td>{codeLabel(inc.code)}{inc.mocked ? <span className="badge-danger ml-1">fake GPS</span> : null}</td>
                      <td>{fmtDist(inc.maxDist)}</td>
                      <td><span className={inc.blocked ? 'badge-danger' : 'badge-warn'}>{inc.blocked ? 'Blocked' : 'Trial'}</span></td>
                      <td className="whitespace-nowrap">
                        {inc.lat !== null ? <button type="button" className="btn-ghost" onClick={() => focus(inc)}>Show on map</button> : null}
                        {inc.count > 1 ? <button type="button" className="btn-ghost" onClick={() => setOpen(open === inc.key ? null : inc.key)}>{open === inc.key ? 'Hide details' : 'Details'}</button> : null}
                      </td>
                    </tr>
                    {open === inc.key && (
                      <tr>
                        <td colSpan={8} className="bg-slate-50 text-xs text-slate-600">
                          {inc.events.map((e) => (
                            <div key={e.id} className="py-0.5">
                              {fmtClock(e.at)} &middot; {opLabel(e.op)} &middot; {codeLabel(e.code)}{e.distance_m !== null ? ` &middot; ${fmtDist(e.distance_m)} outside` : ''} &middot; {e.decision === 'BLOCK' ? 'Blocked' : 'Trial'}
                            </div>
                          ))}
                        </td>
                      </tr>
                    )}
                  </React.Fragment>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </div>
  );
};

export default GeofenceAlertsPage;
TSX
)
export PAGE
python3 - "$MODE" "$BK" <<'PY'
import sys, os, shutil
mode, bk = sys.argv[1:3]; apply = mode == "apply"; bad = False
def load(p):
    s = open(p, encoding='utf-8', newline='').read(); return ('\r\n' in s), s.replace('\r\n', '\n')
def save(p, s, crlf):
    os.makedirs(os.path.dirname(os.path.join(bk, p)), exist_ok=True)
    if not os.path.exists(os.path.join(bk, p)): shutil.copy2(p, os.path.join(bk, p))
    open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
def once(s, old, new, label):
    global bad
    if new in s: print(f"  [skip] {label} (already done)"); return s
    if s.count(old) != 1: print(f"  [ERROR] {label}: expected 1 match, found {s.count(old)}"); bad = True; return s
    print(f"  [ok] {label}"); return s.replace(old, new, 1)

p = "frontend/src/pages/GeofenceAlertsPage.tsx"; print(p)
crlf, cur = load(p); new = os.environ['PAGE']
if cur.strip() == new.strip(): print("  [skip] page (already done)")
elif "Geofence alerts" not in cur or "/geofence/events" not in cur: print("  [ERROR] this does not look like the page from phase5_step1."); bad = True
else:
    print("  [ok] page replaced (grouped incidents)")
    if apply: save(p, new + "\n", crlf)

p = "backend/src/geofence/enforce.ts"; print("\n" + p); crlf, s = load(p)
s = once(s, "  if (decision !== 'ALLOW' || !NO_ALLOW_LOG.test(op)) {\n    const row = {", """  // A guard standing outside the zone sends a background ping every few seconds: keep one such event per 5 minutes.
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
    const row = {""", "throttle background-ping events")
s = once(s, "const NO_ALLOW_LOG = /\\/session\\/ping$/ // pings are frequent; only record their blocks\n", "const NO_ALLOW_LOG = /\\/session\\/ping$/ // pings are frequent; only record their blocks\nconst lastPingEvent = new Map<string, number>() // guard -> time of the last stored ping event (per server instance)\n", "ping memory")
if apply and not bad: save(p, s, crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing more changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  cd backend && npx tsc --noEmit && cd ../frontend && npx tsc --noEmit && cd ..
  git add backend/src frontend/src phase5_step2_group_alerts.sh
  git commit -m "feat(geofence): group alerts into incidents; throttle ping events"
  git push origin HEAD:dev
MSG
