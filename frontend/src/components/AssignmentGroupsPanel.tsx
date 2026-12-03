// PHASE12_INCIDENT_GROUPS_WEB: manage assignment groups (name, members, To / CC mail IDs) for incident alerts.
import React, { useState, useEffect, useCallback, useMemo } from 'react';
import { Users, Plus, Edit2, Trash2, X, Save, Search, Power } from 'lucide-react';
import { API_V1 as API_BASE } from '../lib/api';

export interface AssignmentGroup {
  id: string;
  name: string;
  description?: string | null;
  to_emails?: string;
  cc_emails?: string;
  member_ids?: string[];
  members?: { guard_id: string; full_name: string }[];
  is_active?: boolean;
}

interface PersonOption { guard_id: string; full_name: string; employee_code?: string; email?: string | null; is_active?: boolean }

interface Props {
  open: boolean;
  onClose: () => void;
  onChanged: () => void;
  guards: PersonOption[];
  authHeaders: Record<string, string>;
}

const emptyForm = { name: '', description: '', to_emails: '', cc_emails: '', member_ids: [] as string[], is_active: true };

export const AssignmentGroupsPanel: React.FC<Props> = ({ open, onClose, onChanged, guards, authHeaders }) => {
  const [groups, setGroups] = useState<AssignmentGroup[]>([]);
  const [loading, setLoading] = useState(false);
  const [editingId, setEditingId] = useState<string | 'new' | null>(null);
  const [form, setForm] = useState({ ...emptyForm });
  const [search, setSearch] = useState('');
  const [saving, setSaving] = useState(false);
  const [msg, setMsg] = useState<{ type: 'ok' | 'err'; text: string } | null>(null);

  const load = useCallback(async () => {
    setLoading(true);
    try {
      const res = await fetch(`${API_BASE}/assignment-groups`, { headers: authHeaders });
      const d = await res.json();
      setGroups(Array.isArray(d.groups) ? d.groups : []);
      if (d.setup_needed) setMsg({ type: 'err', text: d.setup_needed });
    } catch {
      setMsg({ type: 'err', text: 'Could not load groups.' });
    } finally {
      setLoading(false);
    }
  }, [authHeaders]);

  useEffect(() => { if (open) { load(); setEditingId(null); setMsg(null); } }, [open, load]);

  const people = useMemo(() => {
    const q = search.trim().toLowerCase();
    return guards
      .filter((g) => g.is_active !== false)
      .filter((g) => !q || g.full_name.toLowerCase().includes(q) || String(g.employee_code || '').toLowerCase().includes(q));
  }, [guards, search]);

  if (!open) return null;

  const startNew = () => { setForm({ ...emptyForm }); setEditingId('new'); setMsg(null); };
  const startEdit = (g: AssignmentGroup) => {
    setForm({ name: g.name, description: g.description || '', to_emails: g.to_emails || '', cc_emails: g.cc_emails || '', member_ids: (g.member_ids || []).map(String), is_active: g.is_active !== false });
    setEditingId(g.id); setMsg(null);
  };
  const toggleMember = (id: string) =>
    setForm((f) => ({ ...f, member_ids: f.member_ids.includes(id) ? f.member_ids.filter((x) => x !== id) : [...f.member_ids, id] }));

  const save = async () => {
    if (!form.name.trim()) { setMsg({ type: 'err', text: 'Group name is required.' }); return; }
    setSaving(true); setMsg(null);
    try {
      const isNew = editingId === 'new';
      const res = await fetch(`${API_BASE}/assignment-groups${isNew ? '' : `/${editingId}`}`, {
        method: isNew ? 'POST' : 'PATCH',
        headers: { 'Content-Type': 'application/json', ...authHeaders },
        body: JSON.stringify(form),
      });
      const d = await res.json();
      if (d.success) { setEditingId(null); await load(); onChanged(); setMsg({ type: 'ok', text: isNew ? 'Group created.' : 'Group saved.' }); }
      else setMsg({ type: 'err', text: d.message || 'Could not save group.' });
    } catch { setMsg({ type: 'err', text: 'Network error while saving.' }); }
    finally { setSaving(false); }
  };

  const remove = async (g: AssignmentGroup) => {
    if (!window.confirm(`Delete group "${g.name}"?`)) return;
    try {
      const res = await fetch(`${API_BASE}/assignment-groups/${g.id}`, { method: 'DELETE', headers: authHeaders });
      const d = await res.json();
      if (d.success) { await load(); onChanged(); setMsg({ type: 'ok', text: 'Group deleted.' }); }
      else setMsg({ type: 'err', text: d.message || 'Could not delete group.' });
    } catch { setMsg({ type: 'err', text: 'Network error while deleting.' }); }
  };

  const toggleActive = async (g: AssignmentGroup) => {
    try {
      await fetch(`${API_BASE}/assignment-groups/${g.id}`, {
        method: 'PATCH', headers: { 'Content-Type': 'application/json', ...authHeaders },
        body: JSON.stringify({ is_active: g.is_active === false }),
      });
      await load(); onChanged();
    } catch { setMsg({ type: 'err', text: 'Network error.' }); }
  };

  const inputCls = 'w-full rounded-xl border border-slate-200 bg-slate-50 px-3 py-2 text-xs font-semibold outline-none focus:border-brand-500 focus:bg-white';

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/60 p-4 backdrop-blur-xs">
      <div className="max-h-[92vh] w-full max-w-3xl overflow-y-auto rounded-2xl bg-white shadow-2xl">
        <div className="flex items-center justify-between border-b border-slate-100 px-5 py-4">
          <div>
            <h2 className="flex items-center gap-2 text-base font-extrabold text-slate-900"><Users className="h-4 w-4 text-indigo-600" /> Assignment Groups</h2>
            <p className="text-[11px] text-slate-500">A group is a team with its own members and mail IDs. Incidents sent to a group alert its members and its To / CC mail IDs.</p>
          </div>
          <button type="button" onClick={onClose} className="rounded-lg p-1.5 text-slate-400 hover:bg-slate-100 hover:text-slate-700"><X className="h-5 w-5" /></button>
        </div>

        <div className="space-y-4 p-5">
          {msg && (
            <div className={`rounded-xl border px-3 py-2 text-xs font-bold ${msg.type === 'ok' ? 'border-emerald-200 bg-emerald-50 text-emerald-900' : 'border-rose-200 bg-rose-50 text-rose-900'}`}>{msg.text}</div>
          )}

          {editingId === null ? (
            <>
              <div className="flex justify-end">
                <button type="button" onClick={startNew} className="inline-flex items-center gap-1.5 rounded-xl bg-slate-900 px-4 py-2 text-xs font-bold text-white hover:bg-slate-800"><Plus className="h-4 w-4 text-emerald-400" /> New group</button>
              </div>
              {loading ? <div className="h-16 animate-pulse rounded-xl bg-slate-100" /> : groups.length === 0 ? (
                <div className="rounded-xl border border-dashed border-slate-300 p-8 text-center text-xs text-slate-500">No groups yet. Create one, for example "Security Control Room".</div>
              ) : (
                <div className="divide-y divide-slate-100 rounded-xl border border-slate-200">
                  {groups.map((g) => (
                    <div key={g.id} className="flex flex-wrap items-center justify-between gap-3 px-4 py-3">
                      <div className="min-w-0">
                        <div className="flex items-center gap-2 text-sm font-extrabold text-slate-900">
                          {g.name}
                          {g.is_active === false && <span className="rounded-full bg-slate-100 px-2 py-0.5 text-[10px] font-bold uppercase text-slate-500">Off</span>}
                        </div>
                        <div className="mt-0.5 text-[11px] text-slate-500">
                          {(g.members || []).length} member(s){g.to_emails ? ` · To: ${g.to_emails}` : ''}{g.cc_emails ? ` · CC: ${g.cc_emails}` : ''}
                        </div>
                      </div>
                      <div className="flex items-center gap-1.5">
                        <button type="button" title={g.is_active === false ? 'Switch on' : 'Switch off'} onClick={() => toggleActive(g)} className="rounded-lg border border-slate-200 p-2 text-slate-600 hover:bg-slate-50"><Power className="h-3.5 w-3.5" /></button>
                        <button type="button" title="Edit" onClick={() => startEdit(g)} className="rounded-lg border border-slate-200 p-2 text-slate-600 hover:bg-slate-50"><Edit2 className="h-3.5 w-3.5" /></button>
                        <button type="button" title="Delete" onClick={() => remove(g)} className="rounded-lg border border-rose-200 p-2 text-rose-600 hover:bg-rose-50"><Trash2 className="h-3.5 w-3.5" /></button>
                      </div>
                    </div>
                  ))}
                </div>
              )}
            </>
          ) : (
            <div className="space-y-3.5">
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">Group name *</label>
                  <input className={inputCls} value={form.name} maxLength={80} onChange={(e) => setForm({ ...form, name: e.target.value })} placeholder="e.g. Security Control Room" />
                </div>
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">Description</label>
                  <input className={inputCls} value={form.description} maxLength={300} onChange={(e) => setForm({ ...form, description: e.target.value })} placeholder="Optional" />
                </div>
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">To mail IDs (no login needed)</label>
                  <input className={inputCls} value={form.to_emails} onChange={(e) => setForm({ ...form, to_emails: e.target.value })} placeholder="control@company.com, head@company.com" />
                </div>
                <div>
                  <label className="mb-1 block text-[11px] font-bold text-slate-700">CC mail IDs</label>
                  <input className={inputCls} value={form.cc_emails} onChange={(e) => setForm({ ...form, cc_emails: e.target.value })} placeholder="manager@company.com" />
                </div>
              </div>

              <div>
                <div className="mb-1 flex items-center justify-between">
                  <label className="text-[11px] font-bold text-slate-700">Members ({form.member_ids.length} selected) — they get the alert and can be made responder</label>
                  <div className="flex items-center gap-1 rounded-lg border border-slate-200 bg-slate-50 px-2 py-1"><Search className="h-3 w-3 text-slate-400" /><input value={search} onChange={(e) => setSearch(e.target.value)} placeholder="Search" className="w-28 bg-transparent text-[11px] outline-none" /></div>
                </div>
                <div className="max-h-52 divide-y divide-slate-100 overflow-y-auto rounded-xl border border-slate-200">
                  {people.length === 0 ? <div className="p-3 text-center text-[11px] text-slate-400">No users found.</div> : people.map((g) => (
                    <label key={g.guard_id} className="flex cursor-pointer items-center gap-2.5 px-3 py-2 text-xs hover:bg-slate-50">
                      <input type="checkbox" className="h-3.5 w-3.5 accent-indigo-600" checked={form.member_ids.includes(g.guard_id)} onChange={() => toggleMember(g.guard_id)} />
                      <span className="font-semibold text-slate-800">{g.full_name}</span>
                      <span className="text-slate-400">{g.employee_code}</span>
                      {!g.email && <span className="ml-auto text-[10px] text-amber-600">no email</span>}
                    </label>
                  ))}
                </div>
              </div>

              <label className="flex items-center gap-2 text-xs font-bold text-slate-700">
                <input type="checkbox" className="h-3.5 w-3.5 accent-indigo-600" checked={form.is_active} onChange={(e) => setForm({ ...form, is_active: e.target.checked })} /> Group is active
              </label>

              <div className="flex items-center justify-end gap-2 border-t border-slate-100 pt-3">
                <button type="button" onClick={() => setEditingId(null)} className="rounded-xl border border-slate-200 px-4 py-2 text-xs font-bold text-slate-600 hover:bg-slate-50">Back</button>
                <button type="button" disabled={saving} onClick={save} className="inline-flex items-center gap-1.5 rounded-xl bg-slate-900 px-5 py-2 text-xs font-bold text-white hover:bg-slate-800 disabled:opacity-50"><Save className="h-3.5 w-3.5" /> {saving ? 'Saving...' : 'Save group'}</button>
              </div>
            </div>
          )}
        </div>
      </div>
    </div>
  );
};

export default AssignmentGroupsPanel;
