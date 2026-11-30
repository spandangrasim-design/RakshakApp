import React, { useState, useEffect, useCallback, useRef } from 'react';
import {
  Building2,
  Plus,
  Edit2,
  Trash2,
  Power,
  CheckCircle2,
  AlertCircle,
  Users,
  X,
  Save,
  Bell,
  BellOff
} from 'lucide-react';

import { API_V1 as API_BASE } from '../lib/api';

export interface PlantRecord {
  id: string;
  name: string;
  plant_code?: string | null;
  assigned_guard_ids?: string[];
  email_notifications_enabled?: boolean;
  is_active: boolean;
  // RAKSHAK_PLANT_GEOFENCE_UI_V1
  geofence_enabled?: boolean;
  geofence_mode?: 'POLYGON' | 'RADIUS' | string | null;
  geofence_polygon?: any;
  geofence_center_lat?: number | null;
  geofence_center_lng?: number | null;
  geofence_radius_m?: number | null;
}

export interface PlantGuardOption {
  guard_id: string;
  full_name: string;
  employee_code: string;
  email?: string | null;
  is_active?: boolean;
}

interface Props {
  guards: PlantGuardOption[];
  authHeaders: Record<string, string>;
  onPlantsChanged?: (plants: PlantRecord[]) => void;
}

export const PlantManagementPanel: React.FC<Props> = ({
  guards,
  authHeaders,
  onPlantsChanged,
}) => {
  const [plants, setPlants] = useState<PlantRecord[]>([]);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [banner, setBanner] = useState<{ type: 'ok' | 'err'; text: string } | null>(null);

  // Add / Edit Form State
  const [editingId, setEditingId] = useState<string | null>(null);
  const [name, setName] = useState('');
  const [plantCode, setPlantCode] = useState('');
  const [emailNotificationsEnabled, setEmailNotificationsEnabled] = useState(true);
  const [selectedGuardIds, setSelectedGuardIds] = useState<string[]>([]);
  const [geofenceEnabled, setGeofenceEnabled] = useState(false);
  const [geofenceMode, setGeofenceMode] = useState<'POLYGON' | 'RADIUS'>('RADIUS');
  const [geofenceCenterLat, setGeofenceCenterLat] = useState('');
  const [geofenceCenterLng, setGeofenceCenterLng] = useState('');
  const [geofenceRadiusM, setGeofenceRadiusM] = useState('250');
  const [geofencePolygonJson, setGeofencePolygonJson] = useState('');

  // Keep callback ref stable to prevent infinite re-fetch loops
  const onPlantsChangedRef = useRef(onPlantsChanged);
  onPlantsChangedRef.current = onPlantsChanged;

  const activeGuards = guards.filter((g) => g.is_active !== false);

  const authKey = JSON.stringify(authHeaders || {});
  const loadPlants = useCallback(async () => {
    setLoading(true);
    try {
      const parsedHeaders = JSON.parse(authKey) as Record<string, string>;
      const storedToken = typeof localStorage !== 'undefined' ? localStorage.getItem('token') : null;
      const headers: Record<string, string> = {
        ...(storedToken && !parsedHeaders.Authorization ? { Authorization: `Bearer ${storedToken}` } : {}),
        ...parsedHeaders,
      };
      const res = await fetch(`${API_BASE}/plants`, { headers });
      const data = await res.json();
      if (data.success && Array.isArray(data.plants)) {
        setPlants(data.plants);
        onPlantsChangedRef.current?.(data.plants);
      } else {
        setBanner({ type: 'err', text: data.message || 'Failed to load plants.' });
      }
    } catch {
      setBanner({ type: 'err', text: 'Network error while loading plants.' });
    } finally {
      setLoading(false);
    }
  }, [authKey]);

  useEffect(() => {
    loadPlants();
  }, [loadPlants]);

  const resetForm = () => {
    setEditingId(null);
    setName('');
    setPlantCode('');
    setEmailNotificationsEnabled(true);
    setSelectedGuardIds([]);
    setGeofenceEnabled(false);
    setGeofenceMode('RADIUS');
    setGeofenceCenterLat('');
    setGeofenceCenterLng('');
    setGeofenceRadiusM('250');
    setGeofencePolygonJson('');
  };

  const startEdit = (plant: PlantRecord) => {
    setEditingId(plant.id);
    setName(plant.name);
    setPlantCode(plant.plant_code || '');
    setEmailNotificationsEnabled(plant.email_notifications_enabled !== false);
    setSelectedGuardIds(Array.isArray(plant.assigned_guard_ids) ? plant.assigned_guard_ids : []);
    setGeofenceEnabled(Boolean(plant.geofence_enabled));
    setGeofenceMode(String(plant.geofence_mode || 'RADIUS').toUpperCase() === 'POLYGON' ? 'POLYGON' : 'RADIUS');
    setGeofenceCenterLat(plant.geofence_center_lat != null ? String(plant.geofence_center_lat) : '');
    setGeofenceCenterLng(plant.geofence_center_lng != null ? String(plant.geofence_center_lng) : '');
    setGeofenceRadiusM(plant.geofence_radius_m != null ? String(plant.geofence_radius_m) : '250');
    setGeofencePolygonJson(plant.geofence_polygon ? JSON.stringify(plant.geofence_polygon) : '');
    setBanner(null);
  };

  const toggleGuard = (guardId: string) => {
    setSelectedGuardIds((prev) =>
      prev.includes(guardId) ? prev.filter((id) => id !== guardId) : [...prev, guardId]
    );
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!name.trim() || !plantCode.trim()) return;

    setSaving(true);
    setBanner(null);
    try {
      const url = editingId ? `${API_BASE}/plants/${editingId}` : `${API_BASE}/plants`;
      const method = editingId ? 'PATCH' : 'POST';

      if (geofenceEnabled && geofenceMode === 'POLYGON' && geofencePolygonJson.trim()) {
        try {
          JSON.parse(geofencePolygonJson.trim());
        } catch {
          setBanner({ type: 'err', text: 'Invalid polygon JSON. Provide an array of [lat, lng] or {lat, lng} points.' });
          setSaving(false);
          return;
        }
      }
      const res = await fetch(url, {
        method,
        headers: { 'Content-Type': 'application/json', ...authHeaders },
        body: JSON.stringify((() => {
          let parsedPolygon: any = null;
          if (geofenceEnabled && geofenceMode === 'POLYGON' && geofencePolygonJson.trim()) {
            try {
              parsedPolygon = JSON.parse(geofencePolygonJson.trim());
            } catch {
              parsedPolygon = '__INVALID_POLYGON__';
            }
          }
          return {
            name: name.trim(),
          plant_code: plantCode.trim(),
          assigned_guard_ids: selectedGuardIds,
          email_notifications_enabled: emailNotificationsEnabled,
            geofence_enabled: geofenceEnabled,
            geofence_mode: geofenceMode,
            geofence_center_lat: geofenceCenterLat.trim() ? Number(geofenceCenterLat) : null,
            geofence_center_lng: geofenceCenterLng.trim() ? Number(geofenceCenterLng) : null,
            geofence_radius_m: geofenceRadiusM.trim() ? Number(geofenceRadiusM) : null,
            geofence_polygon: parsedPolygon,
          };
        })()),
      });
      const data = await res.json();
      if (!res.ok || !data.success) {
        setBanner({ type: 'err', text: data.message || 'Could not save plant.' });
      } else {
        setBanner({
          type: 'ok',
          text: editingId
            ? `Updated "${name.trim()} (${plantCode.trim()})".`
            : `Added "${name.trim()} (${plantCode.trim()})".`,
        });
        resetForm();
        await loadPlants();
      }
    } catch {
      setBanner({ type: 'err', text: 'Network error while saving plant.' });
    } finally {
      setSaving(false);
    }
  };

  const handleToggleActive = async (plant: PlantRecord) => {
    setBanner(null);
    try {
      const res = await fetch(`${API_BASE}/plants/${plant.id}`, {
        method: 'PATCH',
        headers: { 'Content-Type': 'application/json', ...authHeaders },
        body: JSON.stringify({ is_active: !plant.is_active }),
      });
      const data = await res.json();
      if (res.ok && data.success) {
        setBanner({
          type: 'ok',
          text: `"${plant.name}" is now ${!plant.is_active ? 'Active' : 'Inactive'}. Historical incidents remain intact.`,
        });
        await loadPlants();
      }
    } catch {
      setBanner({ type: 'err', text: 'Could not update plant status.' });
    }
  };

  const handleToggleNotifications = async (plant: PlantRecord) => {
    setBanner(null);
    const nextVal = plant.email_notifications_enabled === false;
    try {
      const res = await fetch(`${API_BASE}/plants/${plant.id}`, {
        method: 'PATCH',
        headers: { 'Content-Type': 'application/json', ...authHeaders },
        body: JSON.stringify({ email_notifications_enabled: nextVal }),
      });
      const data = await res.json();
      if (res.ok && data.success) {
        await loadPlants();
      }
    } catch {
      setBanner({ type: 'err', text: 'Could not update notification setting.' });
    }
  };

  const handleDelete = async (plant: PlantRecord) => {
    if (
      !window.confirm(
        `Delete plant "${plant.name}"? Historical incidents will keep their plant record, but new incidents will no longer see this plant.`
      )
    ) {
      return;
    }
    setBanner(null);
    try {
      const res = await fetch(`${API_BASE}/plants/${plant.id}`, {
        method: 'DELETE',
        headers: authHeaders,
      });
      const data = await res.json();
      if (res.ok && data.success) {
        if (editingId === plant.id) resetForm();
        setBanner({ type: 'ok', text: `Deleted plant "${plant.name}".` });
        await loadPlants();
      }
    } catch {
      setBanner({ type: 'err', text: 'Could not delete plant.' });
    }
  };

  return (
    <div className="space-y-5">
      {banner && (
        <div
          className={`flex items-center justify-between rounded-2xl border px-4 py-3 text-xs font-bold ${
            banner.type === 'ok'
              ? 'border-emerald-200 bg-emerald-50 text-emerald-900'
              : 'border-rose-200 bg-rose-50 text-rose-900'
          }`}
        >
          <span className="inline-flex items-center gap-2">
            {banner.type === 'ok' ? (
              <CheckCircle2 className="h-4 w-4 text-emerald-600" />
            ) : (
              <AlertCircle className="h-4 w-4 text-rose-600" />
            )}
            {banner.text}
          </span>
          <button type="button" onClick={() => setBanner(null)} className="rounded p-1 hover:bg-black/5">
            <X className="h-4 w-4" />
          </button>
        </div>
      )}

      {/* Add / Edit Plant Form */}
      <form
        onSubmit={handleSubmit}
        className="rounded-2xl border border-slate-200 bg-white p-5 shadow-xs space-y-4"
      >
        <div className="flex items-center justify-between border-b border-slate-100 pb-3">
          <div className="flex items-center gap-2">
            <Building2 className="h-4 w-4 text-indigo-600" />
            <h2 className="text-sm font-extrabold text-slate-900">
              {editingId ? `Edit Plant: ${name}` : 'Add New Plant'}
            </h2>
          </div>
          {editingId && (
            <button
              type="button"
              onClick={resetForm}
              className="rounded-lg border border-slate-200 px-2.5 py-1 text-[11px] font-bold text-slate-600 hover:bg-slate-50"
            >
              Cancel Edit
            </button>
          )}
        </div>

        <div className="grid grid-cols-1 gap-4 md:grid-cols-3">
          <div>
            <label className="mb-1 block text-[11px] font-bold uppercase text-slate-600">
              Plant Name *
            </label>
            <input
              type="text"
              required
              value={name}
              onChange={(e) => setName(e.target.value)}
              placeholder="e.g. Test Plant, Warehouse, Factory"
              className="w-full rounded-xl border border-slate-200 bg-slate-50 px-3.5 py-2 text-xs font-semibold outline-none focus:border-indigo-500 focus:bg-white"
            />
          </div>

          <div>
            <label className="mb-1 block text-[11px] font-bold uppercase text-slate-600">
              Plant Code *
            </label>
            <input
              type="text"
              required
              value={plantCode}
              onChange={(e) => setPlantCode(e.target.value)}
              placeholder="e.g. P1, P2, Q1, WH-01, SITE-A"
              className="w-full rounded-xl border border-slate-200 bg-slate-50 px-3.5 py-2 font-mono text-xs font-bold outline-none focus:border-indigo-500 focus:bg-white"
            />
          </div>

          <div className="flex items-end">
            <label className="flex w-full cursor-pointer items-center justify-between rounded-xl border border-slate-200 bg-slate-50 px-3.5 py-2 text-xs font-bold text-slate-700">
              <span className="inline-flex items-center gap-1.5">
                <Bell className="h-3.5 w-3.5 text-indigo-600" />
                Auto Email Alerts
              </span>
              <input
                type="checkbox"
                checked={emailNotificationsEnabled}
                onChange={(e) => setEmailNotificationsEnabled(e.target.checked)}
                className="h-4 w-4 accent-indigo-600"
              />
            </label>
          </div>
        </div>

        <div>
          <label className="mb-1.5 flex items-center gap-1.5 text-[11px] font-bold uppercase text-slate-600">
            <Users className="h-3.5 w-3.5 text-indigo-600" />
            Assigned Users ({selectedGuardIds.length} selected)
          </label>
          <div className="grid max-h-44 grid-cols-1 gap-2 overflow-y-auto rounded-xl border border-slate-200 bg-slate-50/70 p-3 sm:grid-cols-2 lg:grid-cols-3">
            {activeGuards.map((g) => {
              const checked = selectedGuardIds.includes(g.guard_id);
              return (
                <label
                  key={g.guard_id}
                  className={`flex cursor-pointer items-center gap-2 rounded-lg border px-2.5 py-1.5 text-xs transition ${
                    checked
                      ? 'border-indigo-300 bg-indigo-50 text-indigo-950 font-bold'
                      : 'border-slate-200 bg-white text-slate-700 hover:bg-slate-50'
                  }`}
                >
                  <input
                    type="checkbox"
                    checked={checked}
                    onChange={() => toggleGuard(g.guard_id)}
                    className="h-3.5 w-3.5 accent-indigo-600"
                  />
                  <div className="min-w-0 flex-1">
                    <div className="truncate">{g.full_name}</div>
                    <div className="truncate text-[10px] font-normal text-slate-400">
                      {g.email || 'No email configured'}
                    </div>
                  </div>
                </label>
              );
            })}
          </div>
        </div>

        <div className="mt-4 rounded-xl border border-slate-200 bg-slate-50/80 p-3.5">
          <div className="flex items-center justify-between gap-3">
            <div>
              <p className="text-xs font-bold text-slate-800">Plant Geofence Boundary</p>
              <p className="text-[11px] text-slate-500">Disabled by default. When enabled, field actions outside the boundary are blocked.</p>
            </div>
            <label className="inline-flex cursor-pointer items-center gap-2 text-xs font-semibold text-slate-700">
              <input
                type="checkbox"
                checked={geofenceEnabled}
                onChange={(e) => setGeofenceEnabled(e.target.checked)}
                className="h-4 w-4 rounded border-slate-300 text-indigo-600"
              />
              <span>{geofenceEnabled ? 'Enabled' : 'Disabled'}</span>
            </label>
          </div>

          {geofenceEnabled && (
            <div className="mt-3 grid grid-cols-1 gap-3 sm:grid-cols-4">
              <div>
                <label className="block text-[11px] font-semibold text-slate-600">Mode</label>
                <select
                  value={geofenceMode}
                  onChange={(e) => setGeofenceMode(e.target.value === 'POLYGON' ? 'POLYGON' : 'RADIUS')}
                  className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 text-xs"
                >
                  <option value="RADIUS">Radius (Meters)</option>
                  <option value="POLYGON">Polygon (JSON)</option>
                </select>
              </div>
              {geofenceMode === 'RADIUS' ? (
                <>
                  <div>
                    <label className="block text-[11px] font-semibold text-slate-600">Center Lat</label>
                    <input
                      type="text"
                      value={geofenceCenterLat}
                      onChange={(e) => setGeofenceCenterLat(e.target.value)}
                      placeholder="22.3072"
                      className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 text-xs"
                    />
                  </div>
                  <div>
                    <label className="block text-[11px] font-semibold text-slate-600">Center Lng</label>
                    <input
                      type="text"
                      value={geofenceCenterLng}
                      onChange={(e) => setGeofenceCenterLng(e.target.value)}
                      placeholder="73.1812"
                      className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 text-xs"
                    />
                  </div>
                  <div>
                    <label className="block text-[11px] font-semibold text-slate-600">Radius (m)</label>
                    <input
                      type="number"
                      min={10}
                      value={geofenceRadiusM}
                      onChange={(e) => setGeofenceRadiusM(e.target.value)}
                      placeholder="250"
                      className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 text-xs"
                    />
                  </div>
                </>
              ) : (
                <div className="sm:col-span-3">
                  <label className="block text-[11px] font-semibold text-slate-600">Polygon Coordinates JSON</label>
                  <input
                    type="text"
                    value={geofencePolygonJson}
                    onChange={(e) => setGeofencePolygonJson(e.target.value)}
                    placeholder='[[22.307,73.181],[22.308,73.181],[22.308,73.182]]'
                    className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 font-mono text-xs"
                  />
                </div>
              )}
            </div>
          )}
        </div>

        <div className="flex justify-end">
          <button
            type="submit"
            disabled={saving}
            className="inline-flex items-center gap-1.5 rounded-xl bg-slate-900 px-5 py-2 text-xs font-bold text-white shadow-xs transition hover:bg-slate-800 disabled:opacity-50"
          >
            {editingId ? <Save className="h-3.5 w-3.5 text-emerald-400" /> : <Plus className="h-3.5 w-3.5 text-emerald-400" />}
            {saving ? 'Saving...' : editingId ? 'Save Plant Changes' : 'Add Plant'}
          </button>
        </div>
      </form>

      {/* Existing Plants Table */}
      <div className="overflow-hidden rounded-2xl border border-slate-200 bg-white shadow-xs">
        <div className="overflow-x-auto">
          <table className="w-full min-w-[820px] border-collapse text-left text-xs">
            <thead>
              <tr className="border-b border-slate-200 bg-slate-50/90 text-[11px] font-extrabold uppercase tracking-wider text-slate-500">
                <th className="py-3 pl-5 pr-3">Plant Name</th>
                <th className="w-[130px] px-3 py-3">Plant Code</th>
                <th className="px-3 py-3">Assigned Users</th>
                <th className="w-[130px] px-3 py-3">Notifications</th>
                <th className="w-[100px] px-3 py-3">Status</th>
                <th className="w-[220px] py-3 pl-3 pr-5 text-right">Actions</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-100">
              {loading ? (
                <tr>
                  <td colSpan={6} className="px-5 py-8 text-center text-slate-400">
                    Loading plants...
                  </td>
                </tr>
              ) : plants.length === 0 ? (
                <tr>
                  <td colSpan={6} className="px-5 py-8 text-center text-slate-400">
                    No plants configured yet. Add one above.
                  </td>
                </tr>
              ) : (
                plants.map((plant) => {
                  const ids = Array.isArray(plant.assigned_guard_ids) ? plant.assigned_guard_ids : [];
                  const assignedNames = ids
                    .map((id) => guards.find((g) => g.guard_id === id)?.full_name)
                    .filter(Boolean);
                  const notifOn = plant.email_notifications_enabled !== false;

                  return (
                    <tr key={plant.id} className="hover:bg-slate-50/80">
                      <td className="py-3 pl-5 pr-3 font-bold text-slate-900">
                        <span className="inline-flex items-center gap-1.5">
                          <Building2 className="h-3.5 w-3.5 text-indigo-600" />
                          {plant.name}
                        </span>
                      </td>
                      <td className="px-3 py-3">
                        <span className="inline-flex rounded-md border border-indigo-200 bg-indigo-50 px-2 py-0.5 font-mono text-[11px] font-extrabold text-indigo-800">
                          {plant.plant_code || '—'}
                        </span>
                      </td>
                      <td className="px-3 py-3 text-slate-600">
                        {assignedNames.length > 0 ? (
                          <div className="flex flex-wrap gap-1">
                            {assignedNames.map((n, i) => (
                              <span
                                key={i}
                                className="rounded-md border border-slate-200 bg-slate-50 px-2 py-0.5 text-[11px] font-medium"
                              >
                                {n}
                              </span>
                            ))}
                          </div>
                        ) : (
                          <span className="text-amber-600 font-semibold">No users assigned</span>
                        )}
                      </td>
                      <td className="px-3 py-3">
                        <button
                          type="button"
                          onClick={() => handleToggleNotifications(plant)}
                          className={`inline-flex items-center gap-1 rounded-full border px-2.5 py-0.5 text-[10px] font-extrabold uppercase transition ${
                            notifOn
                              ? 'border-blue-200 bg-blue-50 text-blue-700 hover:bg-blue-100'
                              : 'border-slate-200 bg-slate-100 text-slate-500 hover:bg-slate-200'
                          }`}
                        >
                          {notifOn ? <Bell className="h-3 w-3" /> : <BellOff className="h-3 w-3" />}
                          {notifOn ? 'Email On' : 'Muted'}
                        </button>
                      </td>
                      <td className="px-3 py-3">
                        <span
                          className={`inline-flex rounded-full border px-2.5 py-0.5 text-[10px] font-extrabold uppercase ${
                            plant.is_active
                              ? 'border-emerald-200 bg-emerald-50 text-emerald-700'
                              : 'border-slate-200 bg-slate-100 text-slate-500'
                          }`}
                        >
                          {plant.is_active ? 'Active' : 'Inactive'}
                        </span>
                      </td>
                      <td className="whitespace-nowrap py-3 pl-3 pr-5 text-right">
                        <div className="inline-flex items-center gap-1.5">
                          <button
                            type="button"
                            onClick={() => startEdit(plant)}
                            className="inline-flex items-center gap-1 rounded-lg border border-amber-200 bg-amber-50 px-2.5 py-1 text-[11px] font-bold text-amber-800 hover:bg-amber-100"
                          >
                            <Edit2 className="h-3 w-3" /> Edit
                          </button>
                          <button
                            type="button"
                            onClick={() => handleToggleActive(plant)}
                            className="inline-flex items-center gap-1 rounded-lg border border-slate-200 bg-white px-2.5 py-1 text-[11px] font-bold text-slate-700 hover:bg-slate-100"
                          >
                            <Power className="h-3 w-3" /> {plant.is_active ? 'Deactivate' : 'Activate'}
                          </button>
                          <button
                            type="button"
                            onClick={() => handleDelete(plant)}
                            className="inline-flex items-center gap-1 rounded-lg border border-rose-200 bg-rose-50 px-2 py-1 text-[11px] font-bold text-rose-700 hover:bg-rose-100"
                            title="Delete plant"
                          >
                            <Trash2 className="h-3 w-3" />
                          </button>
                        </div>
                      </td>
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  );
};

export default PlantManagementPanel;