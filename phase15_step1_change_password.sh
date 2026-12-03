#!/usr/bin/env bash
# phase15_step1_change_password.sh
# Every signed-in person (Super Admin, Industry Admin, a supervisor on the web) can change their OWN password:
# click your name (top right) -> "Change password". You must type the current password; the new one needs 8+ characters.
#  * Server: POST /api/v1/auth/change-password. Checks the current password (same hashing as login), blocks after 5 wrong tries
#    for 15 minutes, stores the new password hashed. Guest accounts cannot use it.
#  * Web: a small pop-up (new file) + a menu item in the account menu.
# Note: a password change does not sign out other open sessions (tokens last 12 h); signing in again with the old password stops working immediately.
# No SQL. The mobile app is not changed in this step.
#   bash phase15_step1_change_password.sh            # dry run
#   bash phase15_step1_change_password.sh --apply
#   bash phase15_step1_change_password.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase15_step1"; B="backend/src/index.ts"; S="frontend/src/components/AppShell.tsx"; M="frontend/src/components/ChangePasswordModal.tsx"
for f in "$B" "$S"; do [ -f "$f" ] || { echo "Run this from the repo root ($f missing)."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/AppShell.tsx" "$S"; rm -f "$M"; echo "  restored 2 files, removed the pop-up file"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$S" "$M" <<'PY'
import sys, os
mode, bk, B, S, M = sys.argv[1:6]
MODAL = r'''// PHASE15_CHANGE_PASSWORD: lets any signed-in person change their own password (Super Admin, Industry Admin, supervisor).
import React, { useState } from 'react';
import { X, Lock } from 'lucide-react';
import { API_V1 } from '../lib/api';

interface Props {
  onClose: () => void;
}

const ChangePasswordModal: React.FC<Props> = ({ onClose }) => {
  const [current, setCurrent] = useState('');
  const [next, setNext] = useState('');
  const [again, setAgain] = useState('');
  const [show, setShow] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [done, setDone] = useState(false);

  const submit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError('');
    if (next.length < 8) return setError('The new password must be at least 8 characters.');
    if (next !== again) return setError('The two new passwords do not match.');
    if (next === current) return setError('The new password must be different from the current one.');
    setBusy(true);
    try {
      const token = localStorage.getItem('token') || '';
      const res = await fetch(`${API_V1}/auth/change-password`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
        body: JSON.stringify({ current_password: current, new_password: next }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.success) throw new Error(data.message || 'Could not change the password.');
      setDone(true);
    } catch (err: any) {
      setError(err?.message || 'Could not change the password.');
    } finally {
      setBusy(false);
    }
  };

  const input = 'w-full rounded-lg border border-slate-300 p-2.5 text-sm text-slate-800 outline-none focus:border-blue-500';

  return (
    <div className="fixed inset-0 z-[60] flex items-center justify-center bg-black/60 p-4 backdrop-blur-sm">
      <div className="w-full max-w-md space-y-4 rounded-2xl bg-white p-6 shadow-2xl">
        <div className="flex items-center justify-between border-b pb-3">
          <div className="flex items-center gap-2">
            <Lock className="h-5 w-5 text-blue-600" />
            <h3 className="text-base font-bold text-slate-900">Change password</h3>
          </div>
          <button onClick={onClose} className="text-slate-400 hover:text-slate-600" aria-label="Close">
            <X className="h-5 w-5" />
          </button>
        </div>
        {done ? (
          <div className="space-y-4">
            <p className="rounded-lg bg-emerald-50 p-3 text-sm text-emerald-800">
              Your password was changed. Use the new one the next time you sign in.
            </p>
            <div className="flex justify-end">
              <button onClick={onClose} className="rounded-xl bg-slate-900 px-4 py-2 text-sm font-bold text-white">Done</button>
            </div>
          </div>
        ) : (
          <form onSubmit={submit} className="space-y-3">
            <div>
              <label className="mb-1 block text-xs font-bold text-slate-700">Current password</label>
              <input type={show ? 'text' : 'password'} autoComplete="current-password" value={current} onChange={(e) => setCurrent(e.target.value)} className={input} required />
            </div>
            <div>
              <label className="mb-1 block text-xs font-bold text-slate-700">New password (at least 8 characters)</label>
              <input type={show ? 'text' : 'password'} autoComplete="new-password" value={next} onChange={(e) => setNext(e.target.value)} className={input} required minLength={8} />
            </div>
            <div>
              <label className="mb-1 block text-xs font-bold text-slate-700">New password again</label>
              <input type={show ? 'text' : 'password'} autoComplete="new-password" value={again} onChange={(e) => setAgain(e.target.value)} className={input} required minLength={8} />
            </div>
            <label className="flex items-center gap-2 text-xs text-slate-600">
              <input type="checkbox" checked={show} onChange={(e) => setShow(e.target.checked)} /> Show passwords
            </label>
            {error && <p className="rounded-lg bg-rose-50 p-2.5 text-xs font-semibold text-rose-700">{error}</p>}
            <div className="flex justify-end gap-2 border-t pt-3">
              <button type="button" onClick={onClose} className="rounded-xl border px-4 py-2 text-sm font-semibold text-slate-600 hover:bg-slate-50">Cancel</button>
              <button type="submit" disabled={busy} className="rounded-xl bg-blue-600 px-4 py-2 text-sm font-bold text-white shadow hover:bg-blue-700 disabled:opacity-50">
                {busy ? 'Saving…' : 'Change password'}
              </button>
            </div>
          </form>
        )}
      </div>
    </div>
  );
};

export default ChangePasswordModal;
'''
files = {p: open(p).read() for p in (B, S)}
if "PHASE15_CHANGE_PASSWORD" in files[B]: print("  [skip] already done"); sys.exit(0)
def rep(p, old, new):
    s = files[p]
    if s.count(old) != 1: print("  [STOP] %s: found %d match(es) for: %s\n  Nothing changed." % (p, s.count(old), old[:80].replace("\n"," "))); sys.exit(2)
    files[p] = s.replace(old, new)
rep(B, "app.post('/api/v1/auth/login', async (c) => {", """// PHASE15_CHANGE_PASSWORD: a signed-in person changes their own password (current password required)
app.post('/api/v1/auth/change-password', async (c) => {
  try {
    const a = c.get('auth');
    const supabase = getSupabase(c.env);
    const { current_password, new_password } = z.object({
      current_password: z.string().min(1),
      new_password: z.string().min(8, 'The new password must be at least 8 characters.').max(128),
    }).parse(await c.req.json());
    if (current_password === new_password) return c.json({ success: false, message: 'The new password must be different from the current one.' }, 400);

    const key = `chg:${a.guard_id}`;
    const lockedFor = await isLoginLocked(supabase, key);
    if (lockedFor > 0) {
      c.header('Retry-After', String(lockedFor));
      return c.json({ success: false, message: `Too many wrong attempts. Try again in ${Math.ceil(lockedFor / 60)} minute(s).` }, 429);
    }
    const { data: g } = await supabase.from('guards').select('guard_id, password_hash, is_guest').eq('guard_id', a.guard_id).maybeSingle();
    if (!g || g.is_guest === true) return c.json({ success: false, message: 'Not Found' }, 404);
    const pw = await verifyPassword(current_password, g.password_hash);
    if (!pw.ok) {
      await recordLoginFailure(supabase, key, 5);
      return c.json({ success: false, message: 'The current password is not correct.' }, 400); // 400, not 401: the web app signs out on 401
    }
    await clearLoginFailures(supabase, key);
    const { error } = await supabase.from('guards').update({ password_hash: await hashPassword(new_password) }).eq('guard_id', a.guard_id);
    if (error) throw error;
    return c.json({ success: true, message: 'Password changed.' });
  } catch (error: any) {
    if (error instanceof z.ZodError) return c.json({ success: false, message: error.errors[0]?.message || 'Invalid request.' }, 400);
    return c.json({ success: false, message: 'Could not change the password.' }, 500);
  }
});

app.post('/api/v1/auth/login', async (c) => {""")
rep(S, "  LogOut, ChevronsLeft,", "  LogOut, Lock, ChevronsLeft,")
rep(S, "import { Link, useLocation } from 'react-router-dom';\n", "import { Link, useLocation } from 'react-router-dom';\nimport ChangePasswordModal from './ChangePasswordModal'; // PHASE15_CHANGE_PASSWORD\n")
rep(S, "  const [menu, setMenu] = useState(false);\n", "  const [menu, setMenu] = useState(false);\n  const [pwOpen, setPwOpen] = useState(false);\n")
rep(S, "            <button onClick={onLogout} className=\"flex w-full items-center gap-2 px-4 py-3 text-sm font-semibold text-rose-600 transition hover:bg-rose-50\" role=\"menuitem\">",
       "            <button onClick={() => { setMenu(false); setPwOpen(true); }} className=\"flex w-full items-center gap-2 px-4 py-3 text-sm font-semibold text-slate-700 transition hover:bg-slate-50\" role=\"menuitem\">\n              <Lock className=\"h-4 w-4\" /> Change password\n            </button>\n            <button onClick={onLogout} className=\"flex w-full items-center gap-2 px-4 py-3 text-sm font-semibold text-rose-600 transition hover:bg-rose-50\" role=\"menuitem\">")
rep(S, "              <button onClick={onLogout} className=\"flex min-h-[48px] w-full items-center gap-3 rounded-xl px-3 text-sm font-semibold text-rose-600 hover:bg-rose-50\">",
       "              <button onClick={() => { setMore(false); setPwOpen(true); }} className=\"flex min-h-[48px] w-full items-center gap-3 rounded-xl px-3 text-sm font-semibold text-slate-700 hover:bg-slate-100\">\n                <Lock className={ic} /> Change password\n              </button>\n              <button onClick={onLogout} className=\"flex min-h-[48px] w-full items-center gap-3 rounded-xl px-3 text-sm font-semibold text-rose-600 hover:bg-rose-50\">")
rep(S, "      )}\n    </div>\n  );\n};\n\nexport default AppShell;", "      )}\n      {pwOpen && <ChangePasswordModal onClose={() => setPwOpen(false)} />}\n    </div>\n  );\n};\n\nexport default AppShell;")
for p in files: print("  [ok]   %s" % p)
print("  [ok]   %s (new)" % M)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (B, S): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
    open(M, "w").write(MODAL)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit)
    git add -A backend/src frontend/src phase15_step1_change_password.sh
    git commit -m "feat(auth): everyone can change their own password"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
