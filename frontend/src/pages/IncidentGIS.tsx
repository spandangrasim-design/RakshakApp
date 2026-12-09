import { useEffect, useRef, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import L from 'leaflet';
import { API_V1 } from '../lib/api';

type Incident = { case_number?: number; client_incident_id?: string; incident_id?: string; title?: string; plant_name?: string; priority?: string; status?: string; reported_at: string; gps_latitude?: number; gps_longitude?: number; gps_accuracy_m?: number; gps_status?: string };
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
      const marker=L.circleMarker(point,{radius:items.length>1?12:8,color:'#fff',weight:2,fillColor:color(i),fillOpacity:0.95}).addTo(map);
      const popup=document.createElement('div');
      for(const item of items){const line=document.createElement('p');line.textContent=`${label(item)} · ${item.title||''} · ${item.priority||'Unspecified'} · GPS ±${item.gps_accuracy_m ?? 'unknown'} m`;popup.appendChild(line);}
      marker.bindPopup(popup); if(items.length>1) marker.bindTooltip(String(items.length),{permanent:true,direction:'center'});
    }
    if(points.length) map.fitBounds(L.latLngBounds(points),{padding:[35,35],maxZoom:18});
    return ()=>{map.remove();};
  },[rows,plant,style,enabled]);
  return <div className="space-y-4 p-4 text-slate-800">
    <div className="flex flex-wrap items-center justify-between gap-2"><h1 className="text-xl font-bold">Security GIS Dashboard</h1><button className="rounded border px-3 py-2" onClick={onBack}>Back to incident queue</button></div>
    <div className="flex flex-wrap gap-3 rounded-xl border bg-white p-4">
      <label>From (IST)<input className="block rounded border p-2" type="date" value={from} onChange={e=>setFrom(e.target.value)}/></label>
      <label>To (IST)<input className="block rounded border p-2" type="date" value={to} onChange={e=>setTo(e.target.value)}/></label>
      <label>Plant<select className="block rounded border p-2" value={plant} onChange={e=>setPlant(e.target.value)}><option value="ALL">All loaded plants</option>{Array.from(new Set(rows.map(i=>i.plant_name).filter(Boolean))).sort().map(p=><option key={p} value={p}>{p}</option>)}</select></label>
      <label>Priority<select className="block rounded border p-2" value={priority} onChange={e=>setPriority(e.target.value)}>{['ALL','P1','P2','P3','P4'].map(p=><option key={p}>{p}</option>)}</select></label>
      <label>Status<select className="block rounded border p-2" value={status} onChange={e=>setStatus(e.target.value)}>{['ALL','OPEN','RESOLVED'].map(p=><option key={p}>{p}</option>)}</select></label>
      <button className="rounded bg-blue-700 px-4 text-white" onClick={()=>setRefresh(n=>n+1)}>Refresh</button>
    </div>
    {busy && <p role="status">Loading incidents…</p>}{error && <p role="alert" className="text-red-700">{error}</p>}
    {total>rows.length && !busy && <p className="text-amber-800">Showing {rows.length} of {total} matching records. Narrow the date range for complete coverage.</p>}
    <div className="grid grid-cols-2 gap-2 md:grid-cols-4">{[['Loaded incidents',filtered.length],['P1 critical',filtered.filter(i=>/^P1\b/i.test(i.priority||'')).length],['Mapped',mapped.length],['Not mappable',filtered.length-mapped.length]].map(([k,v])=><div key={k} className="rounded-xl border bg-white p-4">{k}<div className="text-2xl font-bold">{v}</div></div>)}</div>
    <div className="rounded-xl border bg-white p-3"><div className="mb-2 flex flex-wrap gap-3"><label><input type="checkbox" checked={enabled} onChange={e=>setEnabled(e.target.checked)}/> Enable external basemap (shares map area with provider)</label><select value={style} onChange={e=>setStyle(e.target.value)}><option value="satellite">Satellite</option><option value="street">Street</option></select></div>{enabled ? <div ref={host} style={{height:440,zIndex:0}}/> : <p className="p-8 text-center">Enable imagery only if approved for your plant.</p>}<p className="text-xs">Red: P1 · Orange: P2 · Amber: P3 · Blue: other. Identical coordinates are grouped.</p></div>
    <div className="overflow-x-auto rounded-xl border bg-white"><table className="w-full text-left text-sm"><thead><tr>{['Case','Observation','Plant','Priority','Status','GPS'].map(h=><th className="p-3" key={h}>{h}</th>)}</tr></thead><tbody>{filtered.map((i,n)=><tr key={i.client_incident_id||i.incident_id||n} className="border-t"><td className="p-3"><button className="text-blue-700 underline" disabled={!i.client_incident_id&&!i.incident_id} onClick={()=>navigate(`/incidents/${encodeURIComponent(i.client_incident_id||i.incident_id||'')}`)}>{label(i)}</button></td><td className="p-3">{i.title}</td><td className="p-3">{i.plant_name}</td><td className="p-3">{i.priority}</td><td className="p-3">{i.status}</td><td className="p-3">{valid(i)?`±${i.gps_accuracy_m??'unknown'} m`:'Unavailable / invalid'}</td></tr>)}</tbody></table></div>
  </div>;
}
