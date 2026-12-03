// PHASE12_PLANT_UI: same look as Assignment Groups (list + pop-up with searchable member picker)
import React, { useState, useEffect, useCallback, useRef, useMemo } from 'react';
import {
  Building2,
  Plus,
  Edit2,
  Trash2,
  Power,
  CheckCircle2,
  AlertCircle,
  X,
  Save,
  Bell,
  BellOff,
  Search
} from 'lucide-react';

import { API_V1 as API_BASE } from '../lib/api';

export interface PlantRecord {
  id: string;
  name: string;
  plant_code?: string | null;
  assigned_guard_ids?: string[];
  email_notifications_enabled?: boolean;
  to_emails?: string | null; // PHASE10_MAIL_GROUPS
  cc_emails?: string | null;
  is_active: boolean;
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
  const [showForm, setShowForm] = useState(false);
  const [memberSearch, setMemberSearch] = useState('');
  const [name, setName] = useState('');
  const [plantCode, setPlantCode] = useState('');
  const [emailNotificationsEnabled, setEmailNotificationsEnabled] = useState(true);
  const [selectedGuardIds, setSelectedGuardIds] = useState<string[]>([]);
  const [toEmails, setToEmails] = useState('');
  const [ccEmails, setCcEmails] = useState('');

  // Keep callback ref stable to prevent infinite re-fetch loops
  const onPlantsChangedRef = useRef(onPlantsChanged);
  onPlantsChangedRef.current = onPlantsChanged;

  const activeGuards = guards.filter((g) => g.is_active !== false);
  const visibleGuards = useMemo(() => {
    const q = memberSearch.trim().toLowerCase();
    return activeGuards.filter((g) => !q || g.full_name.toLowerCase().includes(q) || String(g.employee_code || '').toLowerCase().includes(q));
  }, [activeGuards, memberSearch]);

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
    setToEmails('');
    setCcEmails('');
    setMemberSearch('');
    setShowForm(false);
  };

  const startNew = () => {
    setEditingId(null);
    setName('');
    setPlantCode('');
    setEmailNotificationsEnabled(true);
    setSelectedGuardIds([]);
    setToEmails('');
    setCcEmails('');
    setMemberSearch('');
    setBanner(null);
    setShowForm(true);
  };

  const startEdit = (plant: PlantRecord) => {
    setEditingId(plant.id);
    setName(plant.name);
    setPlantCode(plant.plant_code || '');
    setEmailNotificationsEnabled(plant.email_notifications_enabled !== false);
    setSelectedGuardIds(Array.isArray(plant.assigned_guard_ids) ? plant.assigned_guard_ids : []);
    setToEmails(plant.to_emails || '');
    setCcEmails(plant.cc_emails || '');
    setMemberSearch('');
    setBanner(null);
    setShowForm(true);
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

      const res = await fetch(url, {
        method,
        headers: { 'Content-Type': 'application/json', ...authHeaders },
        body: JSON.stringify({
          name: name.trim(),
          plant_code: plantCode.trim(),
          assigned_guard_ids: selectedGuardIds,
          email_notifications_enabled: emailNotificationsEnabled,
          to_emails: toEmails,
          cc_emails: ccEmails,
        }),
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

  const inputCls = 'w-full rounded-xl border border-slate-200 bg-slate-50 px-3 py-2 text-xs font-semibold outline-none focus:border-indigo-500 focus:bg-white';

  return (
    <div className="space-y-4">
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

      <div className="rounded-2xl border border-slate-200 bg-white shadow-xs">
        <div className="flex flex-wrap items-center justify-between gap-3 border-b border-slate-100 px-5 py-4">
          <div>
            <h2 className="flex items-center gap-2 text-sm font-extrabold text-slate-900">
              <Building2 className="h-4 w-4 text-indigo-600" /> Plants
            </h2>
            <p className="text-[11px] text-slate-500">A plant is a site with its own users and mail IDs. Incidents sent to a plant alert its users and its To / CC mail IDs.</p>
          </div>
          <button type="button" onClick={startNew} className="inline-flex items-center gap-1.5 rounded-xl bg-slate-900 px-4 py-2 text-xs font-bold text-white hover:bg-slate-800">
            <Plus className="h-4 w-4 text-emerald-400" /> New plant
          </button>
        </div>

        {loading ? (
          <div className="m-5 h-16 animate-pulse rounded-xl bg-slate-100" />
        ) : plants.length === 0 ? (
          <div className="m-5 rounded-xl border border-dashed border-slate-300 p-8 text-center text-xs text-slate-500">
            No plants yet. Create one, for example "Plant 1".
          </div>
        ) : (
          <div className="divide-y divide-slate-100">
            {plants.map((plant) => {
              const ids = Array.isArray(plant.assigned_guard_ids) ? plant.assigned_guard_ids : [];
              const assignedNames = ids
                .map((id) => guards.find((g) => g.guard_id === id)?.full_name)
                .filter(Boolean) as string[];
              const notifOn = plant.email_notifications_enabled !== false;
              return (
                <div key={plant.id} className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
                  <div className="min-w-0">
                    <div className="flex items-center gap-2 text-sm font-extrabold text-slate-900">
                      {plant.name}
                      <span className="rounded-md border border-indigo-200 bg-indigo-50 px-2 py-0.5 font-mono text-[11px] font-extrabold text-indigo-800">{plant.plant_code || '—'}</span>
                      {!plant.is_active && <span className="rounded-full bg-slate-100 px-2 py-0.5 text-[10px] font-bold uppercase text-slate-500">Off</span>}
                    </div>
                    <div className="mt-0.5 text-[11px] text-slate-500">
                      {assignedNames.length > 0 ? `${assignedNames.length} user(s): ${assignedNames.slice(0, 4).join(', ')}${assignedNames.length > 4 ? '…' : ''}` : <span className="font-semibold text-amber-600">No users assigned</span>}
                      {plant.to_emails ? ` · To: ${plant.to_emails}` : ''}{plant.cc_emails ? ` · CC: ${plant.cc_emails}` : ''}
                    </div>
                  </div>
                  <div className="flex items-center gap-1.5">
                    <button
                      type="button"
                      title={notifOn ? 'Email alerts on (click to mute)' : 'Muted (click to turn on)'}
                      onClick={() => handleToggleNotifications(plant)}
                      className={`rounded-lg border p-2 ${notifOn ? 'border-blue-200 bg-blue-50 text-blue-700 hover:bg-blue-100' : 'border-slate-200 bg-slate-100 text-slate-500 hover:bg-slate-200'}`}
                    >
                      {notifOn ? <Bell className="h-3.5 w-3.5" /> : <BellOff className="h-3.5 w-3.5" />}
                    </button>
                    <button type="button" title={plant.is_active ? 'Switch off' : 'Switch on'} onClick={() => handleToggleActive(plant)} className="rounded-lg border border-slate-200 p-2 text-slate-600 hover:bg-slate-50"><Power className="h-3.5 w-3.5" /></button>
                    <button type="button" title="Edit" onClick={() => startEdit(plant)} className="rounded-lg border border-slate-200 p-2 text-slate-600 hover:bg-slate-50"><Edit2 className="h-3.5 w-3.5" /></button>
                    <button type="button" title="Delete" onClick={() => handleDelete(plant)} className="rounded-lg border border-rose-200 p-2 text-rose-600 hover:bg-rose-50"><Trash2 className="h-3.5 w-3.5" /></button>
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </div>

      {showForm && (
        <div className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/60 p-4 backdrop-blur-xs">
          <form onSubmit={handleSubmit} className="max-h-[92vh] w-full max-w-3xl overflow-y-auto rounded-2xl bg-white shadow-2xl">
            <div className="flex items-center justify-between border-b border-slate-100 px-5 py-4">
              <div>
                <h2 className="flex items-center gap-2 text-base font-extrabold text-slate-900"><Building2 className="h-4 w-4 text-indigo-600" /> {editingId ? `Edit plant: ${name}` : 'New plant'}</h2>
                <p className="text-[11px] text-slate-500">Users here get this plant's incident alerts and can be made responder.</p>
              </div>
              <button type="button" onClick={resetForm} className="rounded-lg p-1.5 text-slate-400 hover:bg-slate-100 hover:text-slate-700"><X className="h-5 w-5" /></button>
            </div>

            <div className="space-y-3.5 p-5">
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">Plant name *</label>
                  <input className={inputCls} required value={name} onChange={(e) => setName(e.target.value)} placeholder="e.g. Plant 1, Warehouse, Factory" />
                </div>
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">Plant code *</label>
                  <input className={`${inputCls} font-mono`} required value={plantCode} onChange={(e) => setPlantCode(e.target.value)} placeholder="e.g. P1, WH-01, SITE-A" />
                </div>
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">To mail IDs (no login needed)</label>
                  <input className={inputCls} value={toEmails} onChange={(e) => setToEmails(e.target.value)} placeholder="manager@site.com, security@site.com" />
                </div>
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">CC mail IDs</label>
                  <input className={inputCls} value={ccEmails} onChange={(e) => setCcEmails(e.target.value)} placeholder="head@site.com" />
                </div>
              </div>

              <div>
                <div className="mb-1 flex items-center justify-between">
                  <label className="text-[11px] font-bold text-slate-700">Users ({selectedGuardIds.length} selected) — they get the alert and can be made responder</label>
                  <div className="flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-50 px-2 py-1"><Search className="h-3 w-3 text-slate-400" /><input value={memberSearch} onChange={(e) => setMemberSearch(e.target.value)} placeholder="Search" className="w-28 bg-transparent text-[11px] outline-none" /></div>
                </div>
                <div className="max-h-52 divide-y divide-slate-100 overflow-y-auto rounded-xl border border-slate-200">
                  {visibleGuards.length === 0 ? <div className="p-3 text-center text-[11px] text-slate-400">No users found.</div> : visibleGuards.map((g) => (
                    <label key={g.guard_id} className="flex cursor-pointer items-center gap-2.5 px-3 py-2 text-xs hover:bg-slate-50">
                      <input type="checkbox" className="h-3.5 w-3.5 accent-indigo-600" checked={selectedGuardIds.includes(g.guard_id)} onChange={() => toggleGuard(g.guard_id)} />
                      <span className="font-semibold text-slate-800">{g.full_name}</span>
                      <span className="text-slate-400">{g.employee_code}</span>
                      {!g.email && <span className="ml-auto text-[10px] text-amber-600">no email</span>}
                    </label>
                  ))}
                </div>
              </div>

              <label className="flex items-center gap-2 text-xs font-bold text-slate-700">
                <input type="checkbox" className="h-3.5 w-3.5 accent-indigo-600" checked={emailNotificationsEnabled} onChange={(e) => setEmailNotificationsEnabled(e.target.checked)} /> Auto email alerts for this plant
              </label>

              <div className="flex items-center justify-end gap-2 border-t border-slate-100 pt-3">
                <button type="button" onClick={resetForm} className="rounded-xl border border-slate-200 px-4 py-2 text-xs font-bold text-slate-600 hover:bg-slate-50">Back</button>
                <button type="submit" disabled={saving} className="inline-flex items-center gap-1.5 rounded-xl bg-slate-900 px-5 py-2 text-xs font-bold text-white hover:bg-slate-800 disabled:opacity-50">
                  <Save className="h-3.5 w-3.5" /> {saving ? 'Saving...' : editingId ? 'Save plant' : 'Add plant'}
                </button>
              </div>
            </div>
          </form>
        </div>
      )}
    </div>
  );
};

export default PlantManagementPanel;
