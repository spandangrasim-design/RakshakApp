#!/usr/bin/env bash
# phase13_step3_define_shifts.sh   (run after phase13 step 1, 2 and 2b)
# Industry Admins can define their own shifts inside People & access: a "Manage shifts" button
# (shown only when the Super Admin switched "Shift for each person" on) opens a small pop-up to add, rename,
# re-time or remove shifts (name + start + end, up to 6). Same list that Daily Reports uses, so there is ONE list.
# A person now stores just the shift NAME, so changing a shift's times never leaves anyone with an old time.
# Old values like "Morning (06:00 - 14:00)" are understood automatically.
# Backend: one line (an industry with the shift switch but without Daily Reports may now save its shift list).
#   bash phase13_step3_define_shifts.sh            # dry run
#   bash phase13_step3_define_shifts.sh --apply
#   bash phase13_step3_define_shifts.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase13_step3"; B="backend/src/index.ts"; G="frontend/src/components/GuardsView.tsx"
for f in "$B" "$G"; do [ -f "$f" ] || { echo "Run this from the repo root."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/GuardsView.tsx" "$G"; echo "  restored 2 files"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$G" <<'PY'
import sys, os, re
mode, bk, B, G = sys.argv[1:5]
files = {p: open(p).read() for p in (B, G)}
if "PHASE13_SHIFT_DEFINE" in files[G]: print("  [skip] already done"); sys.exit(0)
for need in ("PHASE13_SHIFT_SWITCH", "PHASE13_SHIFT_FLAG_FIX"):
    if need not in files[G]: print("  [STOP] run phase13 step 1, 2 and 2b first (missing %s). Nothing changed." % need); sys.exit(2)
def rep(p, old, new):
    s = files[p]
    if s.count(old) != 1: print("  [STOP] %s: found %d match(es) for: %s\n  Nothing changed." % (p, s.count(old), old[:70].replace("\n"," "))); sys.exit(2)
    files[p] = s.replace(old, new)

# backend: shift list may be saved by an industry that has the shift switch
rep(B, "  if (key.startsWith('DAILY_REPORT_')) return f.module_patrol.allow_daily_reports\n",
       "  if (key === 'DAILY_REPORT_SHIFTS') return f.module_patrol.allow_daily_reports || f.module_patrol.allow_shift_timing // PHASE13_SHIFT_DEFINE\n  if (key.startsWith('DAILY_REPORT_')) return f.module_patrol.allow_daily_reports\n")

# frontend: shift definitions instead of plain names
rep(G, "  const [shiftNames, setShiftNames] = useState<string[]>([]);",
       "  const [shiftDefs, setShiftDefs] = useState<{ name: string; start: string; end: string }[]>([]); // PHASE13_SHIFT_DEFINE\n  const [showShiftModal, setShowShiftModal] = useState(false);\n  const [shiftDraft, setShiftDraft] = useState<{ name: string; start: string; end: string }[]>([]);\n  const [savingShifts, setSavingShifts] = useState(false);")
rep(G, "        setShiftNames(\n          (Array.isArray(list) ? list : [])\n            .filter((x: any) => x && x.name && x.start && x.end)\n            .map((x: any) => `${x.name} (${x.start} - ${x.end})`)\n        );",
       "        setShiftDefs(\n          (Array.isArray(list) ? list : [])\n            .filter((x: any) => x && x.name && x.start && x.end)\n            .map((x: any) => ({ name: String(x.name), start: String(x.start), end: String(x.end) }))\n        );")
old_helper = s_old = None
s = files[G]
m = re.search(r"  const shiftChoices = \(current: string\): string\[\] => \{.*?\n  \};\n", s, re.S)
if not m: print("  [STOP] shiftChoices not found. Nothing changed."); sys.exit(2)
new_helper = '''  const DEFAULT_SHIFTS = [
    { name: 'Morning', start: '06:00', end: '14:00' },
    { name: 'Evening', start: '14:00', end: '22:00' },
    { name: 'Night', start: '22:00', end: '06:00' },
  ];
  // a person stores just the shift name; older values like "Morning (06:00 - 14:00)" are reduced to "Morning"
  const shiftNameOf = (v: string) => String(v || '').replace(/\\s*\\(.*\\)\\s*$/, '').trim();
  const shiftOptions = (current: string): { value: string; label: string }[] => {
    const defs = shiftDefs.length ? shiftDefs : DEFAULT_SHIFTS;
    const opts = defs.map((d) => ({ value: d.name, label: `${d.name} (${d.start} - ${d.end})` }));
    const cur = shiftNameOf(current);
    return cur && !opts.some((o) => o.value === cur) ? [{ value: cur, label: `${cur} (not in the list now)` }, ...opts] : opts;
  };
  const openShiftModal = () => {
    setShiftDraft((shiftDefs.length ? shiftDefs : DEFAULT_SHIFTS).map((d) => ({ ...d })));
    setShowShiftModal(true);
  };
  const saveShifts = async () => {
    const clean = shiftDraft.map((d) => ({ name: d.name.trim(), start: d.start, end: d.end }));
    if (clean.some((d) => !d.name || !/^\\d{2}:\\d{2}$/.test(d.start) || !/^\\d{2}:\\d{2}$/.test(d.end))) {
      alert('Every shift needs a name, a start time and an end time.');
      return;
    }
    if (new Set(clean.map((d) => d.name.toLowerCase())).size !== clean.length) {
      alert('Two shifts have the same name.');
      return;
    }
    setSavingShifts(true);
    try {
      const token = authToken || localStorage.getItem('token') || '';
      const res = await fetch(`${API_BASE_URL}/admin/configs`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
        body: JSON.stringify([{ key_name: 'DAILY_REPORT_SHIFTS', key_value: JSON.stringify(clean) }]),
      });
      const data = await res.json();
      if (!data.success) throw new Error(data.message || 'Could not save shifts.');
      setShiftDefs(clean);
      setShowShiftModal(false);
    } catch (err: any) {
      alert(err?.message || 'Could not save shifts.');
    } finally {
      setSavingShifts(false);
    }
  };
'''
s = s[:m.start()] + new_helper + s[m.end():]
files[G] = s

# select options: value = name
s = files[G]
s, k = re.subn(r"value=\{(editForm|newGuard)\.shift_timing\}", lambda m: "value={shiftNameOf(%s.shift_timing)}" % m.group(1), s)
if k != 2: print("  [STOP] expected 2 shift selects, found %d. Nothing changed." % k); sys.exit(2)
files[G] = s
s = files[G]
n = s.count("{shiftChoices(")
if n != 2: print("  [STOP] expected 2 shift option lists, found %d. Nothing changed." % n); sys.exit(2)
s = re.sub(r"\{shiftChoices\((editForm|newGuard)\.shift_timing\)\.map\(\(n\) => \(\n(\s*)<option key=\{n\} value=\{n\}>\{n\}</option>",
           lambda m: "{shiftOptions(%s.shift_timing).map((o) => (\n%s<option key={o.value} value={o.value}>{o.label}</option>" % (m.group(1), m.group(2)), s)
files[G] = s

# "Manage shifts" button next to Manage Plants (industry admins only)
rep(G, "            <button\n              type=\"button\"\n              onClick={fetchData}\n",
       "            {shiftsOn && !isSuper && (\n              <button\n                type=\"button\"\n                onClick={openShiftModal}\n                className=\"inline-flex items-center gap-1.5 rounded-xl border border-indigo-200 bg-indigo-50 px-3.5 py-2 text-xs font-bold text-indigo-800 transition hover:bg-indigo-100\"\n              >\n                Manage shifts ({shiftDefs.length || 3})\n              </button>\n            )}\n            <button\n              type=\"button\"\n              onClick={fetchData}\n")

modal = '''      {/* PHASE13_SHIFT_DEFINE: shift editor */}
      {showShiftModal && (
        <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/60 p-4 backdrop-blur-sm">
          <div className="bg-white rounded-2xl max-w-lg w-full p-6 shadow-2xl space-y-4 max-h-[90vh] overflow-y-auto">
            <div className="flex justify-between items-center border-b pb-3">
              <h3 className="text-base font-bold text-slate-900">Shifts</h3>
              <button onClick={() => setShowShiftModal(false)} className="text-slate-400 hover:text-slate-600">
                <X className="w-5 h-5" />
              </button>
            </div>
            <p className="text-xs text-slate-600">
              Define the shifts your people work. Changing the times of a shift updates everyone on it. If you rename a shift, people on the old name keep it until you edit them. The same list is used for Daily Reports.
            </p>
            <div className="space-y-2">
              {shiftDraft.map((d, i) => (
                <div key={i} className="grid grid-cols-[1fr_auto_auto_auto] items-center gap-2">
                  <input
                    type="text"
                    placeholder="Shift name"
                    maxLength={30}
                    value={d.name}
                    onChange={(e) => setShiftDraft(shiftDraft.map((x, j) => (j === i ? { ...x, name: e.target.value } : x)))}
                    className="border border-slate-300 rounded-lg p-2 text-xs outline-none focus:border-blue-500 text-slate-800"
                  />
                  <input
                    type="time"
                    value={d.start}
                    onChange={(e) => setShiftDraft(shiftDraft.map((x, j) => (j === i ? { ...x, start: e.target.value } : x)))}
                    className="border border-slate-300 rounded-lg p-2 text-xs outline-none text-slate-800"
                  />
                  <input
                    type="time"
                    value={d.end}
                    onChange={(e) => setShiftDraft(shiftDraft.map((x, j) => (j === i ? { ...x, end: e.target.value } : x)))}
                    className="border border-slate-300 rounded-lg p-2 text-xs outline-none text-slate-800"
                  />
                  <button
                    type="button"
                    onClick={() => setShiftDraft(shiftDraft.filter((_, j) => j !== i))}
                    className="text-xs font-bold text-red-600 hover:text-red-700 px-1"
                  >
                    Remove
                  </button>
                </div>
              ))}
              {shiftDraft.length === 0 && <p className="text-xs text-slate-500">No shifts. Add one below.</p>}
            </div>
            <button
              type="button"
              disabled={shiftDraft.length >= 6}
              onClick={() => setShiftDraft([...shiftDraft, { name: '', start: '09:00', end: '17:00' }])}
              className="text-xs font-bold text-indigo-700 hover:text-indigo-900 disabled:opacity-40"
            >
              + Add shift {shiftDraft.length >= 6 ? '(up to 6)' : ''}
            </button>
            <div className="flex justify-end gap-2 pt-3 border-t">
              <button type="button" onClick={() => setShowShiftModal(false)} className="px-4 py-2 border rounded-xl text-xs font-semibold text-slate-600 hover:bg-slate-50">
                Cancel
              </button>
              <button
                type="button"
                disabled={savingShifts}
                onClick={saveShifts}
                className="px-4 py-2 bg-blue-600 hover:bg-blue-700 rounded-xl text-xs font-bold text-white shadow disabled:opacity-50"
              >
                {savingShifts ? 'Saving…' : 'Save shifts'}
              </button>
            </div>
          </div>
        </div>
      )}

'''
rep(G, "      {/* MODAL 2: Multi-Route Assignment Modal */}", modal + "      {/* MODAL 2: Multi-Route Assignment Modal */}")
# payloads send the shift NAME; a new person whose default is not in the industry's list gets the first shift
rep(G, "...(shiftsOn ? { shift_timing: newGuard.shift_timing } : {}),",
       "...(shiftsOn ? { shift_timing: (() => { const defs = shiftDefs.length ? shiftDefs : DEFAULT_SHIFTS; const nm = shiftNameOf(newGuard.shift_timing); return defs.some((d) => d.name === nm) ? nm : defs[0].name; })() } : {}),")
rep(G, "...(shiftsOn ? { shift_timing: editForm.shift_timing } : {}),",
       "...(shiftsOn ? { shift_timing: shiftNameOf(editForm.shift_timing) } : {}),")
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (B, G): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit)
    git add -A backend/src frontend/src phase13_step3_define_shifts.sh
    git commit -m "feat(people): industry admins define their own shifts; person stores shift name"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
