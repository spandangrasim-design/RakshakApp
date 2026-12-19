import { useEffect, useRef, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import L from 'leaflet';
import { API_V1 } from '../lib/api';

type Incident = { case_number?: number; client_incident_id?: string; incident_id?: string; title?: string; plant_name?: string; priority?: string; status?: string; reported_at: string; gps_latitude?: number; gps_longitude?: number; gps_accuracy_m?: number; gps_status?: string; photo_sources?: string[]; gps_source?: string };
const valid = (i: Incident) => typeof i.gps_latitude === 'number' && Math.abs(i.gps_latitude) <= 85.0511 && typeof i.gps_longitude === 'number' && Math.abs(i.gps_longitude) <= 180;
const today = () => new Date(Date.now() + 19800000).toISOString().slice(0,10);
const label = (i: Incident) => i.case_number == null ? 'Incident' : `RKS-${String(i.case_number).padStart(6,'0')}`;
const color = (i: Incident) => /^P1\b/i.test(i.priority || '') ? '#dc2626' : /^P2\b/i.test(i.priority || '') ? '#ea580c' : /^P3\b/i.test(i.priority || '') ? '#ca8a04' : '#2563eb';
export default function IncidentGIS({onBack}: {onBack: () => void}) {
  const navigate = useNavigate();
  const [from,setFrom] = useState(today), [to,setTo] = useState(today);
  const [priority,setPriority] = useState('ALL'), [status,setStatus] = useState('ALL'), [plant,setPlant] = useState('ALL');
  const [rows,setRows] = useState<Incident[]>([]), [error,setError] = useState(''), [busy,setBusy] = useState(false), [total,setTotal] = useState(0);
  const [style,setStyle] = useState('satellite'), [enabled,setEnabled] = useState(false), [refresh,setRefresh] = useState(0);
  const host = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const abort = new AbortController();
    setRows([]); setTotal(0); setError(''); setBusy(true);
    async function load() {
      try {
        const start = new Date(`${from}T00:00:00+05:30`), end = new Date(new Date(`${to}T00:00:00+05:30`).getTime()+86400000);
        if (!(end.getTime()>start.getTime()) || end.getTime()-start.getTime()>32*86400000) throw new Error('Choose a valid date range of up to 32 days.');
        const token = localStorage.getItem('token'); if (!token) throw new Error('Please sign in again.');
        const all: Incident[] = []; let count = 0;
        for (let page=1; page<=5; page++) {
          const q = new URLSearchParams({page:String(page),limit:'200',reported_from:start.toISOString(),reported_to:end.toISOString(),priority,status});
          const r = await fetch(`${API_V1}/incidents?${q}`, {headers:{Authorization:`Bearer ${token}`},signal:abort.signal});
          if (!r.ok) throw new Error(`Incident request failed (${r.status})`);
          const d = await r.json(); if (!d.success || !Array.isArray(d.incidents)) throw new Error('Invalid incident response');
          all.push(...d.incidents); count = d.pagination.total;
          if (page>=d.pagination.total_pages) break;
        }
        if (!abort.signal.aborted) {setRows(all);setTotal(count);setPlant('ALL');}
      } catch(e) {if (!abort.signal.aborted) setError(e instanceof Error ? e.message : 'Unable to load incidents');}
      finally {if (!abort.signal.aborted) setBusy(false);}
    }
    void load(); return () => abort.abort();
  },[from,to,priority,status,refresh]);
  const filtered = rows.filter(i=>plant==='ALL'||i.plant_name===plant);
  const mapped = filtered.filter(valid);
  useEffect(()=>{
    if (!enabled || !host.current) return;
    const map = L.map(host.current).setView([0,0],2);
    const tile = style==='satellite' ? L.tileLayer('https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}',{maxZoom:18,attribution:'Tiles © Esri — imagery providers'}) : L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png',{maxZoom:18,attribution:'© OpenStreetMap contributors'});
    tile.addTo(map);
    const points: L.LatLngTuple[] = [];
    const groups = new Map<string,Incident[]>();
    for(const i of mapped){const key=`${i.gps_latitude},${i.gps_longitude}`; groups.set(key,[...(groups.get(key)||[]),i]);}
    for(const items of groups.values()) {
      const i=items[0], point: L.LatLngTuple=[i.gps_latitude!,i.gps_longitude!]; points.push(point);
      const manual=i.gps_source==='MAP_PIN'; /* PHASE20_PIN: dashed ring = pinned by hand */ const marker=L.circleMarker(point,{radius:items.length>1?12:8,color:manual?color(i):'#fff',weight:manual?3:2,dashArray:manual?'4':undefined,fillColor:color(i),fillOpacity:manual?0.3:0.95}).addTo(map);
      const popup=document.createElement('div');
      for(const item of items){const line=document.createElement('p');line.textContent=`${label(item)} · ${item.title||''} · ${item.priority||'Unspecified'} · ${item.gps_source==='MAP_PIN' ? 'MANUAL PIN' : 'GPS ±'+(item.gps_accuracy_m ?? 'unknown')+' m'}`;popup.appendChild(line);}
      marker.bindPopup(popup); if(items.length>1) marker.bindTooltip(String(items.length),{permanent:true,direction:'center'});
    }
    if(points.length) map.fitBounds(L.latLngBounds(points),{padding:[35,35],maxZoom:18});
    return ()=>{map.remove();};
  },[rows,plant,style,enabled]);
  // PHASE20_POLISH: same look as the Incident Queue page
  const labelCls = 'text-[11px] font-bold uppercase tracking-wide text-slate-500';
  const inputCls = 'mt-1 block rounded-xl border border-slate-200 bg-white px-3 py-2 text-xs font-semibold text-slate-800 outline-none focus:border-blue-500';
  const prioCls = (p?: string) => /^P1\b/i.test(p || '') ? 'border-red-200 bg-red-50 text-red-700' : /^P2\b/i.test(p || '') ? 'border-orange-200 bg-orange-50 text-orange-700' : /^P3\b/i.test(p || '') ? 'border-amber-200 bg-amber-50 text-amber-700' : 'border-slate-200 bg-slate-50 text-slate-600';
  const statusCls = (s?: string) => /RESOLVED|CLOSED/i.test(s || '') ? 'border-emerald-200 bg-emerald-50 text-emerald-700' : 'border-amber-200 bg-amber-50 text-amber-700';
  const gpsText = (i: Incident) => valid(i)
    ? (i.gps_source === 'MAP_PIN' ? 'Manual pin on map' : (typeof i.gps_accuracy_m === 'number' ? `±${Math.round(i.gps_accuracy_m * 10) / 10} m` : '±unknown') + (Array.isArray(i.photo_sources) && i.photo_sources.length > 0 && i.photo_sources.every((x) => x === 'gallery') ? ' · gallery photo' : ''))
    : (Array.isArray(i.photo_sources) && i.photo_sources.length > 0 && i.photo_sources.every((x) => x === 'gallery') ? 'Gallery photo · no location' : 'Unavailable');
  const kpis: [string, number][] = [
    ['Loaded incidents', filtered.length],
    ['P1 critical', filtered.filter((i) => /^P1\b/i.test(i.priority || '')).length],
    ['Mapped', mapped.length],
    ['Not mappable', filtered.length - mapped.length],
  ];
  return (
    <div className="min-h-screen bg-[#f8fafc] p-4 md:p-6 font-sans text-xs text-slate-800">
      <div className="mx-auto max-w-[1600px] space-y-5">
        <div className="flex flex-wrap items-center justify-between gap-4 rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
          <div>
            <h1 className="text-xl font-extrabold tracking-tight text-slate-900">Security GIS Map</h1>
            <p className="mt-0.5 text-xs text-slate-500">Where incidents were reported. Only incidents with a live GPS pin are drawn on the map.</p>
          </div>
          <button type="button" className="inline-flex items-center gap-1.5 rounded-xl border border-slate-200 bg-white px-3.5 py-2 text-xs font-bold text-slate-700 transition hover:bg-slate-50" onClick={onBack}>Back to incident queue</button>
        </div>

        <div className="flex flex-wrap items-end gap-4 rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
          <label className={labelCls}>From (IST)<input className={inputCls} type="date" value={from} onChange={(e) => setFrom(e.target.value)} /></label>
          <label className={labelCls}>To (IST)<input className={inputCls} type="date" value={to} onChange={(e) => setTo(e.target.value)} /></label>
          <label className={labelCls}>Plant<select className={inputCls} value={plant} onChange={(e) => setPlant(e.target.value)}><option value="ALL">All loaded plants</option>{Array.from(new Set(rows.map((i) => i.plant_name).filter(Boolean))).sort().map((p) => <option key={p} value={p}>{p}</option>)}</select></label>
          <label className={labelCls}>Priority<select className={inputCls} value={priority} onChange={(e) => setPriority(e.target.value)}>{['ALL', 'P1', 'P2', 'P3', 'P4'].map((p) => <option key={p}>{p}</option>)}</select></label>
          <label className={labelCls}>Status<select className={inputCls} value={status} onChange={(e) => setStatus(e.target.value)}>{['ALL', 'OPEN', 'RESOLVED'].map((p) => <option key={p}>{p}</option>)}</select></label>
          <button type="button" className="rounded-xl bg-blue-700 px-4 py-2 text-xs font-bold text-white transition hover:bg-blue-800" onClick={() => setRefresh((n) => n + 1)}>Refresh</button>
        </div>

        {busy && <p role="status" className="text-xs font-semibold text-slate-500">Loading incidents…</p>}
        {error && <p role="alert" className="rounded-xl border border-red-200 bg-red-50 px-4 py-3 text-xs font-bold text-red-700">{error}</p>}
        {total > rows.length && !busy && <p className="rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-xs font-bold text-amber-800">Showing {rows.length} of {total} matching records. Narrow the date range for complete coverage.</p>}

        <div className="grid grid-cols-2 gap-4 md:grid-cols-4">
          {kpis.map(([k, v]) => (
            <div key={k} className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
              <div className={labelCls}>{k}</div>
              <div className="mt-1 text-3xl font-extrabold text-slate-900">{v}</div>
            </div>
          ))}
        </div>

        <div className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs">
          <div className="mb-3 flex flex-wrap items-center gap-3">
            <label className="flex items-center gap-2 text-xs font-bold text-slate-700"><input type="checkbox" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} /> Enable external basemap (shares map area with provider)</label>
            <select className={inputCls + ' mt-0'} value={style} onChange={(e) => setStyle(e.target.value)}><option value="satellite">Satellite</option><option value="street">Street</option></select>
          </div>
          {enabled
            ? <div ref={host} className="overflow-hidden rounded-xl border border-slate-200" style={{ height: 440, zIndex: 0 }} />
            : <p className="rounded-xl border border-dashed border-slate-300 bg-slate-50 p-10 text-center text-xs font-semibold text-slate-500">Enable imagery only if approved for your plant.</p>}
          <p className="mt-3 text-[11px] text-slate-500">Red: P1 · Orange: P2 · Amber: P3 · Blue: other. Identical coordinates are grouped. Dashed ring = location pinned by hand (gallery photo).</p>
        </div>

        <div className="overflow-x-auto rounded-2xl border border-slate-200 bg-white shadow-xs">
          <table className="w-full text-left text-xs">
            <thead className="bg-slate-50">
              <tr>{['Case ID', 'Incident summary', 'Plant', 'Severity', 'Status', 'GPS'].map((h) => <th className="px-4 py-3 text-[11px] font-bold uppercase tracking-wide text-slate-500" key={h}>{h}</th>)}</tr>
            </thead>
            <tbody>
              {filtered.length === 0 && !busy && <tr><td colSpan={6} className="px-4 py-8 text-center font-semibold text-slate-500">No incidents in this period.</td></tr>}
              {filtered.map((i, n) => (
                <tr key={i.client_incident_id || i.incident_id || n} className="border-t border-slate-100 transition hover:bg-slate-50">
                  <td className="px-4 py-3"><button type="button" className="font-mono font-bold text-blue-700 hover:underline disabled:text-slate-400" disabled={!i.client_incident_id && !i.incident_id} onClick={() => navigate(`/incidents/${encodeURIComponent(i.client_incident_id || i.incident_id || '')}`)}>{label(i)}</button></td>
                  <td className="px-4 py-3 font-semibold text-slate-800">{i.title}</td>
                  <td className="px-4 py-3 text-slate-600">{i.plant_name}</td>
                  <td className="px-4 py-3"><span className={`rounded-full border px-2.5 py-1 text-[11px] font-bold ${prioCls(i.priority)}`}>{i.priority || '—'}</span></td>
                  <td className="px-4 py-3"><span className={`rounded-full border px-2.5 py-1 text-[11px] font-bold ${statusCls(i.status)}`}>{i.status}</span></td>
                  <td className="px-4 py-3 text-slate-600">{gpsText(i)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  );
}
// PHASE20_POLISH
