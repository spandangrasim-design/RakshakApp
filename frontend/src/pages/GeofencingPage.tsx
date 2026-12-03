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
// Gujarat bounding box: west, south, east, north
const GJ = { w: 68.1, s: 20.1, e: 74.5, n: 24.75 };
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
    const m = L.map(mapEl.current, { minZoom: 7, maxBounds: [[GJ.s - 0.4, GJ.w - 0.4], [GJ.n + 0.4, GJ.e + 0.4]], maxBoundsViscosity: 0.9 }).setView(DEFAULT_CENTER, 15);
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
        `https://nominatim.openstreetmap.org/search?${new URLSearchParams({ format: 'jsonv2', q: text, limit: '8', countrycodes: 'in', viewbox: `${GJ.w},${GJ.n},${GJ.e},${GJ.s}`, bounded: '1', addressdetails: '1', 'accept-language': 'en' })}`,
        { headers: { Accept: 'application/json' } }
      );
      if (nr.ok) {
        const j = await nr.json();
        out = (Array.isArray(j) ? j : []).filter((r: any) => !r.address?.state || r.address.state === 'Gujarat').map((r: any) => ({ label: r.display_name, lat: Number(r.lat), lng: Number(r.lon) }));
      }
      if (out.length === 0) {
        const pr = await fetch(`https://photon.komoot.io/api/?${new URLSearchParams({ q: text, limit: '8', lang: 'en', bbox: `${GJ.w},${GJ.s},${GJ.e},${GJ.n}` })}`);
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
      await api(form.id ? `/geofences/${form.id}` : '/geofences', { method: form.id ? 'PATCH' : 'POST', body: JSON.stringify(body) });
      toast(form.id ? 'Geofence updated.' : 'Geofence created.', 'success');
      await load();
      setForm(EMPTY);
      setHits([]);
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
              placeholder="Search an address or site name in Gujarat, then press Enter"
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
