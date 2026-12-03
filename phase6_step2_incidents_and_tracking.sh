#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 6 / STEP 2 : clear in/out tracking + redesigned "Geofence incidents" page
#   APPS (both geofence_core.dart): the app now reports CHANGES, not just "I am outside":
#       left the zone (EXIT) | opened the app outside (OPEN) | mode changed while outside (MODE: Trial -> Block, so a lock
#       while the app is open is now recorded) | still outside (STILL, every 10 min) | came back inside (ENTER)
#   SERVER: POST /api/v1/geofence/report stores each kind under its own name (app/zone-exit ...); the "came back
#       inside" event is stored too; GET /geofence/events returns it. Only "still outside" is rate-limited (5 min).
#   PAGE (frontend GeofenceAlertsPage.tsx, replaced): one card per incident = one time a guard was outside:
#       who, when they left, how long outside, "Trial -> Blocked" phases when the mode changed meanwhile,
#       "Back inside 11:20" / "Still outside", what they tried, why, furthest distance, and a Timeline.
#       The map is no longer on the page: "Map" opens a window for that incident (numbered points joined by a line,
#       timeline beside it), and "Show all on map" opens all incidents.
#   Needs phase6_step1_location_reports.sh applied first (it is).
#   bash phase6_step2_incidents_and_tracking.sh [--apply | --undo]
# =============================================================================
set -euo pipefail
MODE="dry"; case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
FILES="backend/src/geofence/enforce.ts backend/src/geofence/routes.ts rakshak_mobile/lib/geofence/geofence_core.dart rakshak_field/lib/geofence/geofence_core.dart frontend/src/pages/GeofenceAlertsPage.tsx"
for f in $FILES; do [ -f "$f" ] || { echo "ERROR: run from the repo root ($f not found)."; exit 1; }; done
BK="_phase0_backup/phase6_step2"
if [ "$MODE" = undo ]; then for f in $FILES; do [ -f "$BK/$f" ] && cp "$BK/$f" "$f" && echo "restored $f"; done; exit 0; fi
grep -q "_reportIfOutside" rakshak_field/lib/geofence/geofence_core.dart || grep -q "_trackZone" rakshak_field/lib/geofence/geofence_core.dart || { echo "ERROR: apply phase6_step1_location_reports.sh first."; exit 1; }

PAGE=$(cat <<'TSX'
import React, { useCallback, useEffect, useRef, useState } from 'react';
import L from 'leaflet';
import 'leaflet/dist/leaflet.css';
import { AlertTriangle, ArrowRight, Loader2, MapPin, RefreshCw, X } from 'lucide-react';
import { API_V1 } from '../lib/api';
import { useAuth } from '../context/AuthContext';
import { toast } from '../components/ui/Toast';

/**
 * Industry Admin: geofence incidents. One incident = one time a guard was outside the work zone:
 * when they left, what they tried, whether it was a trial or a block, and when they came back.
 * Data: GET /api/v1/geofence/events.  The map opens in a window per incident (or for all incidents).
 */

interface Ev {
  id: number;
  at: string;
  guard_id: string | null;
  guard_name: string;
  employee_code: string;
  op: string;
  decision: 'BLOCK' | 'AUDIT_BLOCK' | 'ALLOW';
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
type Phase = 'TRIAL' | 'BLOCK';
interface Incident {
  key: string;
  guard_id: string | null;
  guard_name: string;
  employee_code: string;
  start: string;
  end: string;
  returnedAt: string | null; // the guard came back inside
  ongoing: boolean; // not back yet and seen in the last 30 minutes
  phases: Phase[]; // e.g. ['TRIAL', 'BLOCK'] = it started as a trial and later became a block
  tried: string[];
  reasons: string[];
  mocked: boolean;
  maxDist: number | null;
  events: Ev[];
}
type ResultFilter = 'ALL' | 'BLOCK' | 'TRIAL' | 'ONGOING' | 'MOCK';

const GAP_MS = 30 * 60 * 1000; // quiet for longer than this = a new incident
const DEFAULT_CENTER: [number, number] = [22.3072, 73.1812];
const TILE_STREET = (import.meta as any).env?.VITE_MAP_TILE_URL || 'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png';
const TILE_SAT = 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';

const esc = (s: string) => s.replace(/[&<>"']/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[ch] as string));
const fmtTime = (iso: string) => new Date(iso).toLocaleString('en-IN', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' });
const fmtClock = (iso: string) => new Date(iso).toLocaleTimeString('en-IN', { hour: '2-digit', minute: '2-digit', second: '2-digit' });
const fmtDist = (m: number | null) => (m === null || m === undefined ? '-' : m >= 1000 ? `${(m / 1000).toFixed(1)} km` : `${Math.round(m)} m`);
const fmtDur = (ms: number) => {
  const min = Math.round(ms / 60000);
  if (min < 1) return 'under 1 min';
  if (min < 60) return `${min} min`;
  const h = Math.floor(min / 60), r = min % 60;
  return r ? `${h} h ${r} min` : `${h} h`;
};
const initials = (n: string) => (n.trim().split(/\s+/).map((w) => w[0]).slice(0, 2).join('') || 'G').toUpperCase();
const isPing = (op: string) => /ping/i.test(op);
const isZoneOp = (op: string) => /^app\//i.test(op);
const isEnter = (e: Ev) => e.op === 'app/zone-enter' && e.decision === 'ALLOW';
const opLabel = (op: string) => {
  const t = op.replace(/:id/g, '').replace(/[/_-]+/g, ' ').trim();
  return t ? t.charAt(0).toUpperCase() + t.slice(1) : 'Action';
};
const evLabel = (e: Ev) => {
  const op = e.op;
  if (op === 'app/zone-enter') return e.decision === 'ALLOW' ? 'Came back inside the zone' : 'Reported from outside the zone';
  if (op === 'app/zone-exit') return 'Left the work zone';
  if (op === 'app/zone-open') return 'Opened the app outside the zone';
  if (op === 'app/zone-mode') return 'Mode changed, still outside';
  if (op === 'app/zone-still') return 'Still outside the zone';
  if (op === 'app/location') return 'Was in the app outside the zone';
  if (isPing(op)) return 'Background location update';
  return `${opLabel(op)} attempt`;
};
const codeLabel = (c: string | null) =>
  c === 'OUTSIDE_GEOFENCE' ? 'Outside work zone'
    : c === 'GEOFENCE_MOCK_LOCATION' ? 'Fake GPS detected'
    : c === 'GEOFENCE_MISSING_GPS' ? 'No GPS signal'
    : c ? c.replace(/_/g, ' ').toLowerCase() : 'Outside work zone';

function buildIncidents(evs: Ev[], nowMs: number): Incident[] {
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
    let lastT = 0;
    for (const e of list) {
      const t = +new Date(e.at);
      if (isEnter(e)) {
        if (cur && !cur.returnedAt) { cur.events.push(e); cur.end = e.at; cur.returnedAt = e.at; }
        continue; // a "came back" with no incident in this period is not interesting
      }
      if (!cur || cur.returnedAt || t - lastT > GAP_MS) {
        cur = { key: `${k}|${e.id}`, guard_id: e.guard_id, guard_name: e.guard_name, employee_code: e.employee_code, start: e.at, end: e.at, returnedAt: null, ongoing: false, phases: [], tried: [], reasons: [], mocked: false, maxDist: null, events: [] };
        out.push(cur);
      }
      lastT = t;
      cur.end = e.at;
      cur.events.push(e);
      const ph: Phase = e.decision === 'BLOCK' ? 'BLOCK' : 'TRIAL';
      if (cur.phases[cur.phases.length - 1] !== ph) cur.phases.push(ph);
      if (e.is_mocked) cur.mocked = true;
      if (e.distance_m !== null && (cur.maxDist === null || e.distance_m > cur.maxDist)) cur.maxDist = e.distance_m;
      if (!isPing(e.op) && !isZoneOp(e.op)) { const l = opLabel(e.op); if (!cur.tried.includes(l)) cur.tried.push(l); }
      const r = codeLabel(e.code);
      if (!cur.reasons.includes(r)) cur.reasons.push(r);
    }
  });
  for (const i of out) i.ongoing = !i.returnedAt && nowMs - +new Date(i.end) < GAP_MS;
  out.sort((a, b) => +new Date(b.start) - +new Date(a.start));
  return out;
}

const withPlace = (e: Ev) => e.lat !== null && e.lng !== null;
const phaseColor = (i: Incident) => (i.phases.includes('BLOCK') ? '#dc2626' : '#f59e0b');

const PhaseChips: React.FC<{ phases: Phase[] }> = ({ phases }) => (
  <span className="inline-flex flex-wrap items-center gap-1">
    {phases.map((p, idx) => (
      <React.Fragment key={idx}>
        {idx > 0 && <ArrowRight className="h-3 w-3 text-slate-400" />}
        <span className={p === 'BLOCK' ? 'badge-danger' : 'badge-warn'}>{p === 'BLOCK' ? 'Blocked' : 'Trial'}</span>
      </React.Fragment>
    ))}
  </span>
);

const Timeline: React.FC<{ events: Ev[]; onPick?: (e: Ev) => void }> = ({ events, onPick }) => (
  <ol className="space-y-1.5">
    {events.map((e, idx) => {
      const enter = isEnter(e);
      return (
        <li key={e.id} className={`flex items-start gap-3 rounded-lg px-2 py-1.5 text-sm ${onPick && withPlace(e) ? 'cursor-pointer hover:bg-slate-50' : ''}`} onClick={() => onPick && withPlace(e) && onPick(e)}>
          <span className={`mt-0.5 inline-flex h-6 w-6 shrink-0 items-center justify-center rounded-full text-xs font-bold text-white ${enter ? 'bg-emerald-600' : e.decision === 'BLOCK' ? 'bg-rose-600' : 'bg-amber-500'}`}>{idx + 1}</span>
          <div className="min-w-0 flex-1">
            <div className="font-semibold text-slate-800">{evLabel(e)}</div>
            <div className="text-xs text-slate-500">
              {fmtClock(e.at)}
              {!enter && e.distance_m !== null ? ` · ${fmtDist(e.distance_m)} outside` : ''}
              {!enter && e.code && e.code !== 'OUTSIDE_GEOFENCE' ? ` · ${codeLabel(e.code)}` : ''}
              {!enter ? ` · ${e.decision === 'BLOCK' ? 'Blocked' : 'Trial'}` : ''}
              {withPlace(e) ? '' : ' · no location'}
            </div>
          </div>
        </li>
      );
    })}
  </ol>
);

/* ---------------------------------------------------------------- map window */
const MapModal: React.FC<{ title: string; incidents: Incident[]; fences: FenceShape[]; onClose: () => void }> = ({ title, incidents, fences, onClose }) => {
  const el = useRef<HTMLDivElement | null>(null);
  const map = useRef<L.Map | null>(null);
  const marks = useRef<Map<number, L.Marker>>(new Map());
  const [layer, setLayer] = useState<'street' | 'satellite'>('street');
  const street = useRef<L.TileLayer | null>(null);
  const sat = useRef<L.TileLayer | null>(null);
  const single = incidents.length === 1 ? incidents[0] : null;

  useEffect(() => {
    const onKey = (ev: KeyboardEvent) => { if (ev.key === 'Escape') onClose(); };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [onClose]);

  useEffect(() => {
    if (!el.current) return;
    const m = L.map(el.current).setView(DEFAULT_CENTER, 14);
    street.current = L.tileLayer(TILE_STREET, { attribution: '&copy; OpenStreetMap', maxZoom: 19 }).addTo(m);
    sat.current = L.tileLayer(TILE_SAT, { attribution: 'Tiles &copy; Esri', maxZoom: 19 });
    map.current = m;
    const bounds: L.LatLng[] = [];
    for (const f of fences) {
      const st = { color: f.is_active ? '#2563eb' : '#94a3b8', weight: 2, fillOpacity: 0.12, dashArray: f.is_active ? undefined : '6 6' };
      const shape = f.shape === 'POLYGON' && f.boundary && f.boundary.length >= 3
        ? L.polygon(f.boundary, st)
        : L.circle([f.center_lat, f.center_lng], { radius: f.radius_m, ...st });
      shape.bindTooltip(esc(f.name), { sticky: true }).addTo(m);
      const b = (shape as any).getBounds?.();
      if (b) bounds.push(b.getSouthWest(), b.getNorthEast());
    }
    if (single) {
      const pts: [number, number][] = [];
      single.events.forEach((e, idx) => {
        if (e.lat === null || e.lng === null) return;
        pts.push([e.lat, e.lng]);
        const color = isEnter(e) ? '#16a34a' : e.decision === 'BLOCK' ? '#dc2626' : '#f59e0b';
        const icon = L.divIcon({
          className: '', iconSize: [26, 26], iconAnchor: [13, 13],
          html: `<div style="width:26px;height:26px;border-radius:50%;background:${color};border:3px solid ${e.is_mocked ? '#7c3aed' : '#fff'};color:#fff;font:700 12px/20px system-ui;text-align:center;box-shadow:0 1px 6px rgba(0,0,0,.5)">${idx + 1}</div>`,
        });
        const mk = L.marker([e.lat, e.lng], { icon }).addTo(m);
        mk.bindTooltip(`${idx + 1}. ${esc(evLabel(e))}<br/>${esc(fmtClock(e.at))}`);
        marks.current.set(e.id, mk);
        bounds.push(L.latLng(e.lat, e.lng));
      });
      if (pts.length > 1) L.polyline(pts, { color: '#64748b', weight: 2, dashArray: '4 6' }).addTo(m);
    } else {
      for (const inc of incidents) {
        const e = inc.events.find(withPlace);
        if (!e || e.lat === null || e.lng === null) continue;
        const icon = L.divIcon({
          className: '', iconSize: [22, 22], iconAnchor: [11, 11],
          html: `<div style="width:22px;height:22px;border-radius:50%;background:${phaseColor(inc)};border:3px solid ${inc.mocked ? '#7c3aed' : '#fff'};box-shadow:0 1px 6px rgba(0,0,0,.5)"></div>`,
        });
        L.marker([e.lat, e.lng], { icon }).addTo(m).bindTooltip(`${esc(inc.guard_name || 'Guard')}<br/>${esc(fmtTime(inc.start))}`);
        bounds.push(L.latLng(e.lat, e.lng));
      }
    }
    if (bounds.length) m.fitBounds(L.latLngBounds(bounds), { padding: [40, 40], maxZoom: 17 });
    setTimeout(() => m.invalidateSize(), 50);
    return () => { m.remove(); map.current = null; marks.current.clear(); };
  }, [incidents, fences, single]);

  useEffect(() => {
    const m = map.current;
    if (!m || !street.current || !sat.current) return;
    if (layer === 'satellite') { m.removeLayer(street.current); sat.current.addTo(m); }
    else { m.removeLayer(sat.current); street.current.addTo(m); }
  }, [layer]);

  const pick = (e: Ev) => {
    const mk = marks.current.get(e.id);
    if (mk && map.current) { map.current.flyTo(mk.getLatLng(), Math.max(map.current.getZoom(), 17)); }
  };

  return (
    <div className="fixed inset-0 z-[1000] flex items-center justify-center bg-slate-900/60 p-3" onClick={onClose}>
      <div className="flex max-h-[94vh] w-full max-w-6xl flex-col overflow-hidden rounded-2xl bg-white shadow-2xl" onClick={(e) => e.stopPropagation()}>
        <div className="flex items-center justify-between border-b border-slate-200 px-5 py-3">
          <h2 className="flex items-center gap-2 text-base font-extrabold text-slate-900"><MapPin className="h-4 w-4 text-brand-600" /> {title}</h2>
          <button type="button" className="btn-ghost" onClick={onClose} aria-label="Close"><X className="h-4 w-4" /></button>
        </div>
        <div className={`grid min-h-0 flex-1 gap-0 ${single ? 'md:grid-cols-[1fr_340px]' : ''}`}>
          <div className="relative isolate min-h-[360px]">
            <div ref={el} className="h-full min-h-[360px] w-full" />
            <div className="absolute right-3 top-3 z-[500] flex overflow-hidden rounded-lg border border-slate-300 bg-white text-xs font-bold shadow">
              <button type="button" onClick={() => setLayer('street')} className={`px-3 py-1.5 ${layer === 'street' ? 'bg-brand-600 text-white' : 'text-slate-700'}`}>Map</button>
              <button type="button" onClick={() => setLayer('satellite')} className={`px-3 py-1.5 ${layer === 'satellite' ? 'bg-brand-600 text-white' : 'text-slate-700'}`}>Satellite</button>
            </div>
          </div>
          {single && (
            <div className="overflow-y-auto border-t border-slate-200 p-4 md:border-l md:border-t-0">
              <div className="mb-3 text-sm font-bold text-slate-900">{single.guard_name || 'Guard'}{single.employee_code ? <span className="font-normal text-slate-400"> ({single.employee_code})</span> : null}</div>
              <Timeline events={single.events} onPick={pick} />
              <p className="mt-3 text-xs text-slate-500">Numbers on the map match the list. Click an item to zoom to it.</p>
            </div>
          )}
        </div>
        {!single && (
          <div className="flex flex-wrap items-center gap-4 border-t border-slate-200 px-5 py-2 text-xs text-slate-600">
            <span className="flex items-center gap-1"><span className="inline-block h-3 w-3 rounded-full bg-rose-600" /> Blocked</span>
            <span className="flex items-center gap-1"><span className="inline-block h-3 w-3 rounded-full bg-amber-500" /> Trial</span>
            <span className="flex items-center gap-1"><span className="inline-block h-3 w-3 rounded-full border-2 border-violet-600 bg-white" /> Fake GPS</span>
          </div>
        )}
      </div>
    </div>
  );
};

/* ---------------------------------------------------------------- page */
const GeofenceAlertsPage: React.FC = () => {
  const { token } = useAuth();
  const [days, setDays] = useState(7);
  const [filter, setFilter] = useState<ResultFilter>('ALL');
  const [data, setData] = useState<Payload | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [open, setOpen] = useState<string | null>(null);
  const [mapFor, setMapFor] = useState<Incident[] | null>(null);
  const [mapTitle, setMapTitle] = useState('');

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

  if (loading) {
    return <div className="page flex items-center gap-2 text-sm text-slate-500"><Loader2 className="h-4 w-4 animate-spin" /> Loading geofence incidents…</div>;
  }

  const now = Date.now();
  const all = data ? buildIncidents(data.events, now) : [];
  const incidents = all.filter((i) =>
    filter === 'ALL' ? true
      : filter === 'BLOCK' ? i.phases.includes('BLOCK')
      : filter === 'TRIAL' ? !i.phases.includes('BLOCK')
      : filter === 'ONGOING' ? i.ongoing
      : i.mocked);

  const blocked = all.filter((i) => i.phases.includes('BLOCK')).length;
  const trialOnly = all.length - blocked;
  const ongoing = all.filter((i) => i.ongoing).length;
  const fake = all.filter((i) => i.mocked).length;
  const fences = data?.fences || [];

  const showMap = (list: Incident[], title: string) => { setMapFor(list); setMapTitle(title); };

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
              <AlertTriangle className="h-5 w-5 text-amber-600" /> Geofence incidents
            </h1>
            <p className="mt-1 max-w-2xl text-sm text-slate-600">
              Every time a guard was outside your approved zones: when they left, what they tried, whether it was only recorded (trial) or blocked, and when they came back.
            </p>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <select className="field" value={days} onChange={(e) => setDays(Number(e.target.value))}>
              <option value={1}>Last 24 hours</option>
              <option value={7}>Last 7 days</option>
              <option value={30}>Last 30 days</option>
            </select>
            <select className="field" value={filter} onChange={(e) => setFilter(e.target.value as ResultFilter)}>
              <option value="ALL">All incidents</option>
              <option value="BLOCK">Blocked</option>
              <option value="TRIAL">Trial only</option>
              <option value="ONGOING">Still outside</option>
              <option value="MOCK">Fake GPS</option>
            </select>
            <button type="button" className="btn-ghost" onClick={() => load(true)} disabled={refreshing} title="Refresh">
              <RefreshCw className={`h-4 w-4 ${refreshing ? 'animate-spin' : ''}`} />
            </button>
          </div>
        </div>
        <div className="mt-4 grid grid-cols-2 gap-3 sm:grid-cols-5">
          {tile('Incidents', all.length, 'text-slate-900')}
          {tile('Blocked', blocked, 'text-rose-600')}
          {tile('Trial only', trialOnly, 'text-amber-600')}
          {tile('Still outside now', ongoing, 'text-sky-600')}
          {tile('Fake GPS', fake, 'text-violet-600')}
        </div>
        {data && !data.has_location && (
          <div className="mt-4 rounded-xl border border-amber-200 bg-amber-50 p-3 text-xs text-amber-900">
            Locations are not being saved yet (database update 016 has not been run), so the map cannot be shown.
          </div>
        )}
        {data?.truncated && <div className="mt-3 text-xs text-slate-500">Showing the latest 500 events. Choose a shorter period to see fewer.</div>}
      </section>

      <section className="space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h2 className="text-sm font-extrabold text-slate-900">Incidents ({incidents.length})</h2>
          {incidents.some((i) => i.events.some(withPlace)) && (
            <button type="button" className="btn-soft" onClick={() => showMap(incidents, `All incidents on the map (${incidents.length})`)}>
              <MapPin className="mr-1 inline h-4 w-4" /> Show all on map
            </button>
          )}
        </div>

        {incidents.length === 0 ? (
          <div className="rounded-2xl border border-slate-200 bg-white p-8 text-center text-sm text-slate-500">No incidents in this period.</div>
        ) : (
          incidents.map((inc) => {
            const dur = (inc.returnedAt ? +new Date(inc.returnedAt) : +new Date(inc.end)) - +new Date(inc.start);
            const hasPlace = inc.events.some(withPlace);
            const expanded = open === inc.key;
            return (
              <article key={inc.key} className="rounded-2xl border border-slate-200 bg-white p-4 shadow-xs">
                <div className="grid items-center gap-3 md:grid-cols-[minmax(0,1.2fr)_minmax(0,1fr)_minmax(0,1fr)_auto]">
                  <div className="flex min-w-0 items-center gap-3">
                    <span className="inline-flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-slate-100 text-sm font-extrabold text-slate-600">{initials(inc.guard_name || 'Guard')}</span>
                    <div className="min-w-0">
                      <div className="truncate font-bold text-slate-900">{inc.guard_name || 'Guard'}</div>
                      <div className="truncate text-xs text-slate-500">{inc.employee_code || ''}</div>
                    </div>
                  </div>
                  <div>
                    <div className="text-sm font-semibold text-slate-800">{fmtTime(inc.start)}</div>
                    <div className="text-xs text-slate-500">
                      {inc.returnedAt ? `Outside for ${fmtDur(dur)}` : inc.ongoing ? `Outside for ${fmtDur(now - +new Date(inc.start))} so far` : `Last seen ${fmtClock(inc.end)}`}
                    </div>
                  </div>
                  <div className="flex flex-wrap items-center gap-2">
                    <PhaseChips phases={inc.phases} />
                    {inc.returnedAt
                      ? <span className="badge-ok">Back inside {fmtClock(inc.returnedAt)}</span>
                      : inc.ongoing
                        ? <span className="badge-warn">Still outside</span>
                        : <span className="badge-mute">No return seen</span>}
                  </div>
                  <div className="flex flex-wrap items-center gap-2 md:justify-end">
                    {hasPlace && <button type="button" className="btn-soft" onClick={() => showMap([inc], `${inc.guard_name || 'Guard'} · ${fmtTime(inc.start)}`)}>Map</button>}
                    <button type="button" className="btn-ghost" onClick={() => setOpen(expanded ? null : inc.key)}>{expanded ? 'Hide timeline' : 'Timeline'}</button>
                  </div>
                </div>
                <div className="mt-3 flex flex-wrap gap-x-5 gap-y-1 border-t border-slate-100 pt-3 text-xs text-slate-600">
                  <span><b className="text-slate-700">What:</b> {inc.tried.length ? `Tried to ${inc.tried.join(', ').toLowerCase()}` : 'Opened or stayed in the app'}</span>
                  <span><b className="text-slate-700">Why:</b> {inc.reasons.join(', ')}{inc.mocked ? ' (fake GPS suspected)' : ''}</span>
                  <span><b className="text-slate-700">Furthest:</b> {fmtDist(inc.maxDist)} outside</span>
                  <span><b className="text-slate-700">Events:</b> {inc.events.length}</span>
                </div>
                {expanded && (
                  <div className="mt-3 rounded-xl bg-slate-50 p-3">
                    <Timeline events={inc.events} />
                  </div>
                )}
              </article>
            );
          })
        )}
      </section>

      {mapFor && <MapModal title={mapTitle} incidents={mapFor} fences={fences} onClose={() => setMapFor(null)} />}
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
def between(s, start, end, new, label):
    global bad
    if new.strip() in s: print(f"  [skip] {label} (already done)"); return s
    i = s.find(start); j = s.find(end, i + 1) if i >= 0 else -1
    if i < 0 or j < 0 or s.count(start) != 1: print(f"  [ERROR] {label}: markers not found"); bad = True; return s
    print(f"  [ok] {label}"); return s[:i] + new + s[j:]

# ---------------- backend: enforce.ts
p = "backend/src/geofence/enforce.ts"; print(p); crlf, s = load(p)
s = once(s, "/(\\/session\\/ping|^app\\/location)$/", "/(\\/session\\/ping|^app\\/location|^app\\/zone-still)$/", "only 'still outside' is rate-limited / hidden when inside")
if apply and not bad: save(p, s, crlf)

# ---------------- backend: routes.ts
p = "backend/src/geofence/routes.ts"; print("\n" + p); crlf, s = load(p)
s = once(s, "const MAX_FENCES_PER_TENANT = 50\n", "const MAX_FENCES_PER_TENANT = 50\n// what the app says happened -> how it is stored (the server decides Blocked / Trial / allowed itself)\nconst REPORT_OPS: Record<string, string> = { EXIT: 'app/zone-exit', OPEN: 'app/zone-open', MODE: 'app/zone-mode', STILL: 'app/zone-still', ENTER: 'app/zone-enter' }\n", "report kinds")
s = once(s, "      const fix = fixFromBody(await c.req.json().catch(() => null)) // null = the app had no GPS: recorded as \"No GPS signal\"\n      const r = await geofenceDecide(c, getSupabase(c.env), a, fix, 'app/location')\n",
"      const body = await c.req.json().catch(() => null)\n      const fix = fixFromBody(body) // null = the app had no GPS: recorded as \"No GPS signal\"\n      const op = REPORT_OPS[String(body?.kind || '').toUpperCase()] || 'app/zone-still'\n      const r = await geofenceDecide(c, getSupabase(c.env), a, fix, op)\n", "store each kind separately")
s = once(s, ".in('decision', ['BLOCK', 'AUDIT_BLOCK'])", ".or('decision.in.(BLOCK,AUDIT_BLOCK),op.eq.app/zone-enter')", "events list also returns 'came back inside'")
if apply and not bad: save(p, s, crlf)

# ---------------- apps: geofence_core.dart
TRACK = """  String _zoneState = 'unknown'; // 'unknown' | 'inside' | 'outside'
  String? _modeReported;
  int _lastReportMs = 0;

  /// Tells the server what CHANGED, so the admin can see when a guard left, what mode applied, and when they came back:
  /// EXIT (left the zone), OPEN (app opened while outside), MODE (Trial <-> Block changed while outside),
  /// STILL (every 10 min while outside), ENTER (came back inside). The server re-checks the position itself.
  void _trackZone() {
    final p = _policy;
    if (!_started || p == null || !p.enforced) {
      _zoneState = 'unknown';
      return;
    }
    final pos = _last;
    Position? fix;
    String now;
    if (_gpsProblem) {
      now = 'outside';
    } else if (pos == null) {
      return;
    } else if (pos.isMocked) {
      now = 'outside';
      fix = pos;
    } else if (pos.accuracy > 100) {
      return;
    } else {
      now = distanceOutsideAllZones(p, pos.latitude, pos.longitude, pos.accuracy) == null ? 'inside' : 'outside';
      fix = pos;
    }
    final prev = _zoneState;
    _zoneState = now;
    final t = DateTime.now().millisecondsSinceEpoch;
    if (now == 'outside') {
      final first = prev != 'outside';
      if (first && prev == 'unknown' && t - _lastReportMs < 120000) {
        _modeReported = p.mode; // the app only came back to the front a moment after the last report
        return;
      }
      final modeChanged = !first && _modeReported != null && _modeReported != p.mode;
      final keepAlive = !first && t - _lastReportMs > 600000;
      if (first || modeChanged || keepAlive) {
        _modeReported = p.mode;
        _lastReportMs = t;
        unawaited(_sendReport(fix, first ? (prev == 'inside' ? 'EXIT' : 'OPEN') : (modeChanged ? 'MODE' : 'STILL')));
      }
    } else {
      if (prev == 'outside') unawaited(_sendReport(fix, 'ENTER'));
      _modeReported = null;
    }
  }

  Future<void> _sendReport(Position? pos, String kind) async {
    final tokenProvider = _token;
    if (tokenProvider == null) return;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final token = await tokenProvider();
        if (token == null || token.isEmpty) return;
        final res = await http
            .post(
              Uri.parse('$_apiBase/geofence/report'),
              headers: {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'},
              body: jsonEncode({
                'kind': kind,
                if (pos != null) ...{'lat': pos.latitude, 'lng': pos.longitude, 'accuracy': pos.accuracy, 'is_mocked': pos.isMocked},
              }),
            )
            .timeout(const Duration(seconds: 10));
        if (res.statusCode < 500) return;
      } catch (_) {}
      await Future.delayed(const Duration(seconds: 30)); // offline or server busy: try again
    }
  }

"""
for app in ("rakshak_mobile", "rakshak_field"):
    p = f"{app}/lib/geofence/geofence_core.dart"; print("\n" + p); crlf, s = load(p)
    s = between(s, "  int _lastReportMs = 0;\n", "  void _updateZone() {", TRACK, "zone tracking (exit / open / mode / still / enter)")
    s = once(s, "    _reportIfOutside();\n", "    _trackZone();\n", "call it on every evaluation")
    s = once(s, "    if (state == AppLifecycleState.resumed && _started) {\n      recheck();", "    if (state == AppLifecycleState.resumed && _started) {\n      _zoneState = 'unknown'; // coming back to the app outside the zone counts as \"opened the app\"\n      recheck();", "resume counts as opening")
    s = once(s, "    _gpsProblem = false;\n    lock.value = null;\n    WidgetsBinding.instance.removeObserver(this);", "    _gpsProblem = false;\n    _zoneState = 'unknown';\n    _modeReported = null;\n    lock.value = null;\n    WidgetsBinding.instance.removeObserver(this);", "reset on logout")
    if apply and not bad: save(p, s, crlf)

# ---------------- frontend page
p = "frontend/src/pages/GeofenceAlertsPage.tsx"; print("\n" + p); crlf, cur = load(p); new = os.environ['PAGE']
if cur.strip() == new.strip(): print("  [skip] page (already done)")
elif "/geofence/events" not in cur: print("  [ERROR] this does not look like the alerts page."); bad = True
else:
    print("  [ok] page replaced (incident cards, timeline, map window)")
    if apply and not bad: save(p, new + "\n", crlf)
if bad: print("\n[ERROR] pattern mismatch - nothing more changed; send me the message above."); sys.exit(2)
if not apply: print("\nDRY RUN ONLY - re-run with --apply.")
PY
[ "$MODE" = apply ] && cat <<'MSG' || true

NEXT:
  cd backend && npx tsc --noEmit && cd ../frontend && npx tsc --noEmit && cd ..
  git add backend/src frontend/src rakshak_mobile rakshak_field phase6_step2_incidents_and_tracking.sh
  git commit -m "feat(geofence): exit/enter/mode tracking from the apps; redesigned incidents page with map window"
  git push origin HEAD:dev
MSG
