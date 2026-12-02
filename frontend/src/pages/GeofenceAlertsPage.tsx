import React, { useCallback, useEffect, useRef, useState } from 'react';
import L from 'leaflet';
import 'leaflet/dist/leaflet.css';
import { AlertTriangle, Loader2, MapPin, RefreshCw } from 'lucide-react';
import { API_V1 } from '../lib/api';
import { useAuth } from '../context/AuthContext';
import { toast } from '../components/ui/Toast';

/**
 * Industry Admin: where and when guards were blocked (or WOULD have been blocked in trial mode) by the geofence.
 * Data: GET /api/v1/geofence/events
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

type ResultFilter = 'ALL' | 'BLOCK' | 'AUDIT_BLOCK' | 'MOCK';

const DEFAULT_CENTER: [number, number] = [22.3072, 73.1812];
const TILE_STREET = (import.meta as any).env?.VITE_MAP_TILE_URL || 'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png';
const TILE_SAT = 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';

const esc = (s: string) => s.replace(/[&<>"']/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[ch] as string));
const fmtTime = (iso: string) => new Date(iso).toLocaleString('en-IN', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' });
const fmtDist = (m: number | null) => (m === null || m === undefined ? '-' : m >= 1000 ? `${(m / 1000).toFixed(1)} km` : `${Math.round(m)} m`);
const opLabel = (op: string) => {
  const t = op.replace(/:id/g, '').replace(/[/_-]+/g, ' ').trim();
  return t ? t.charAt(0).toUpperCase() + t.slice(1) : 'Action';
};
const codeLabel = (c: string | null) =>
  c === 'OUTSIDE_GEOFENCE' ? 'Outside work zone'
    : c === 'GEOFENCE_MOCK_LOCATION' ? 'Fake GPS detected'
    : c === 'GEOFENCE_MISSING_GPS' ? 'No GPS signal'
    : c ? c.replace(/_/g, ' ').toLowerCase() : 'Outside work zone';

const dot = (ev: Ev) => {
  const color = ev.decision === 'BLOCK' ? '#dc2626' : '#f59e0b';
  const ring = ev.is_mocked ? '#7c3aed' : '#fff';
  return L.divIcon({
    className: '',
    iconSize: [20, 20],
    iconAnchor: [10, 10],
    html: `<div style="width:20px;height:20px;border-radius:50%;background:${color};border:3px solid ${ring};box-shadow:0 1px 6px rgba(0,0,0,.5)"></div>`,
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

  const mapEl = useRef<HTMLDivElement | null>(null);
  const map = useRef<L.Map | null>(null);
  const street = useRef<L.TileLayer | null>(null);
  const sat = useRef<L.TileLayer | null>(null);
  const group = useRef<L.LayerGroup | null>(null);
  const markers = useRef<Map<number, L.Marker>>(new Map());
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

  const events = (data?.events || []).filter((e) =>
    filter === 'ALL' ? true : filter === 'MOCK' ? e.is_mocked : e.decision === filter);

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

  /* ---- zones + one dot per alert ---- */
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
    for (const ev of events) {
      if (ev.lat === null || ev.lng === null) continue;
      const mk = L.marker([ev.lat, ev.lng], { icon: dot(ev) }).addTo(g);
      mk.bindPopup(
        `<b>${esc(ev.guard_name || 'Guard')}</b>${ev.employee_code ? ` (${esc(ev.employee_code)})` : ''}<br/>` +
        `${esc(fmtTime(ev.at))}<br/>${esc(opLabel(ev.op))}: ${esc(codeLabel(ev.code))}<br/>` +
        `${ev.decision === 'BLOCK' ? 'Blocked' : 'Trial (not blocked)'}${ev.distance_m != null ? ` &middot; ${esc(fmtDist(ev.distance_m))} outside` : ''}` +
        `${ev.is_mocked ? '<br/><b style="color:#7c3aed">Fake GPS suspected</b>' : ''}`
      );
      markers.current.set(ev.id, mk);
      bounds.push(L.latLng(ev.lat, ev.lng));
    }
    const key = `${days}|${filter}|${data.events.length}|${data.fences.length}`;
    if (bounds.length && fitKey.current !== key) {
      fitKey.current = key;
      m.fitBounds(L.latLngBounds(bounds), { padding: [40, 40], maxZoom: 17 });
    }
  }, [data, events.length, filter, days, mapReady]); // eslint-disable-line react-hooks/exhaustive-deps

  const focus = (ev: Ev) => {
    const mk = markers.current.get(ev.id);
    if (!mk || !map.current) return;
    map.current.flyTo(mk.getLatLng(), Math.max(map.current.getZoom(), 17));
    mk.openPopup();
    mapEl.current?.scrollIntoView({ behavior: 'smooth', block: 'center' });
  };

  if (loading) {
    return <div className="page flex items-center gap-2 text-sm text-slate-500"><Loader2 className="h-4 w-4 animate-spin" /> Loading geofence alerts…</div>;
  }

  const all = data?.events || [];
  const blocked = all.filter((e) => e.decision === 'BLOCK').length;
  const trial = all.filter((e) => e.decision === 'AUDIT_BLOCK').length;
  const fake = all.filter((e) => e.is_mocked).length;
  const guards = new Set(all.map((e) => e.guard_id || e.guard_name)).size;
  const withoutPlace = all.filter((e) => e.lat === null || e.lng === null).length;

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
              Every time a guard tried to work outside your approved zones: who, where and when. In trial mode ("Only record it") nobody is blocked,
              but the attempts are listed here so you can check your zones before switching to blocking.
            </p>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <select className="field" value={days} onChange={(e) => { setDays(Number(e.target.value)); }}>
              <option value={1}>Last 24 hours</option>
              <option value={7}>Last 7 days</option>
              <option value={30}>Last 30 days</option>
            </select>
            <select className="field" value={filter} onChange={(e) => setFilter(e.target.value as ResultFilter)}>
              <option value="ALL">All alerts</option>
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
          {tile('Blocked', blocked, 'text-rose-600')}
          {tile('Trial (not blocked)', trial, 'text-amber-600')}
          {tile('Guards involved', guards, 'text-slate-900')}
          {tile('Fake GPS suspected', fake, 'text-violet-600')}
        </div>

        {data && !data.has_location && (
          <div className="mt-4 rounded-xl border border-amber-200 bg-amber-50 p-3 text-xs text-amber-900">
            Locations are not being saved yet (database update 016 has not been run). Alerts are listed below but cannot be placed on the map.
          </div>
        )}
        {data && data.has_location && withoutPlace > 0 && (
          <div className="mt-4 rounded-xl border border-slate-200 bg-slate-50 p-3 text-xs text-slate-600">
            {withoutPlace} older alert{withoutPlace > 1 ? 's were' : ' was'} recorded before locations were saved: listed below, not shown on the map.
          </div>
        )}
        {data?.truncated && (
          <div className="mt-3 text-xs text-slate-500">Showing the latest 500 alerts. Choose a shorter period to see fewer.</div>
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
        <h2 className="text-sm font-extrabold text-slate-900">Alerts ({events.length})</h2>
        {events.length === 0 ? (
          <p className="mt-3 text-sm text-slate-500">No alerts in this period.</p>
        ) : (
          <div className="mt-3 overflow-x-auto">
            <table>
              <thead>
                <tr><th>When</th><th>Guard</th><th>Tried to</th><th>Reason</th><th>Outside by</th><th>Result</th><th></th></tr>
              </thead>
              <tbody>
                {events.map((ev) => (
                  <tr key={ev.id}>
                    <td className="whitespace-nowrap">{fmtTime(ev.at)}</td>
                    <td>{ev.guard_name || 'Guard'}{ev.employee_code ? <span className="text-slate-400"> ({ev.employee_code})</span> : null}</td>
                    <td>{opLabel(ev.op)}</td>
                    <td>{codeLabel(ev.code)}{ev.is_mocked ? <span className="badge-danger ml-1">fake GPS</span> : null}</td>
                    <td>{fmtDist(ev.distance_m)}</td>
                    <td><span className={ev.decision === 'BLOCK' ? 'badge-danger' : 'badge-warn'}>{ev.decision === 'BLOCK' ? 'Blocked' : 'Trial'}</span></td>
                    <td>
                      {ev.lat !== null && ev.lng !== null ? (
                        <button type="button" className="btn-ghost" onClick={() => focus(ev)}>Show on map</button>
                      ) : null}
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

export default GeofenceAlertsPage;
