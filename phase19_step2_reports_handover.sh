#!/usr/bin/env bash
# =============================================================================
# RAKSHAK - PHASE 19 / STEP 2 : handover in the Route Completed and Daily Consolidated reports
#
# WHAT:
#   Route Completed report (the instant e-mail, the card Preview/PDF and the Excel):
#     * follows the handover chain back, so when guard B finishes a route that A started the
#       report covers BOTH: "Guard: A + B", the whole time window, every stop, every incident.
#     * new "Work by guard" table: who was on the route when, stops each guard completed, share
#       of the route (with a bar), the handover time, and the idle gap before the next guard started.
#     * the checkpoint log gets a "Scanned by" column (guard colour dot).
#     * Excel: "Scanned By" column + a "Work by Guard" sheet.
#   Daily Consolidated Report:
#     * a handed-over route is ONE row ("A + B", combined verified stops and compliance, remarks
#       "Handed over: A 6 + B 5 stops") instead of an "ended early" row plus a second row.
#     * new "Work by guard" table (same columns) for every handed-over route; also in the Excel.
#   Reports without a handover look exactly as before.
#
# Usage from the repo ROOT:  bash phase19_step2_reports_handover.sh [--apply|--undo]
# =============================================================================
set -euo pipefail
MODE="dry"
case "${1:-}" in --apply) MODE=apply;; --undo) MODE=undo;; "") ;; *) echo "use --apply or --undo"; exit 1;; esac
F="backend/src/index.ts"; BK="_phase0_backup/phase19_step2/$F"
[ -f "$F" ] || { echo "ERROR: run from the repo root ($F not found)."; exit 1; }
if [ "$MODE" = undo ]; then [ -f "$BK" ] && cp "$BK" "$F" && echo "restored $F" || echo "no backup found"; exit 0; fi
python3 - "$MODE" "$F" "$BK" <<'PY'
import sys, os, shutil
mode, p, bk = sys.argv[1:4]
raw = open(p, encoding='utf-8', newline='').read(); crlf = '\r\n' in raw; s = raw.replace('\r\n', '\n')
if 'PHASE19_HANDOVER_REPORT' in s: print("already patched"); sys.exit(0)
if 'PHASE18_MANUAL_REPORT' not in s or 'PHASE17_RC_PREVIEW' not in s: print("STOP: phase17 / phase18 step 3 must be applied first."); sys.exit(2)
def rep(old, new, label):
    global s
    n = s.count(old)
    if n != 1: print(f"STOP: anchor '{label}' found {n} times (expected 1). Nothing changed."); sys.exit(2)
    s = s.replace(old, new)

# ---------------- shared helpers ----------------
helpers = r"""// PHASE19_HANDOVER_REPORT: handover chains (A "Handed over to B" -> B ...) and the "Work by guard" table.
function reportHandoverGroups(sessions: any[], nameOf: (id: any) => string): any[][] {
  const sorted = (sessions || []).slice().sort((a: any, b: any) => Date.parse(a.start_time) - Date.parse(b.start_time));
  const used = new Set<number>();
  const groups: any[][] = [];
  sorted.forEach((head: any, i: number) => {
    if (used.has(i)) return;
    used.add(i);
    const chain = [head];
    let cur = head;
    for (let hop = 0; hop < 8; hop++) {
      const m = /^Handed over to (.+)$/i.exec(String(cur.ended_note || '').trim());
      if (!m || !cur.end_time) break;
      const who = m[1].trim();
      const endMs = Date.parse(cur.end_time);
      const j = sorted.findIndex((x: any, k: number) => !used.has(k) && String(x.round_id) === String(cur.round_id) && String(x.guard_id) !== String(cur.guard_id) && nameOf(x.guard_id) === who && Date.parse(x.start_time) >= endMs - 120000);
      if (j < 0) break;
      used.add(j);
      chain.push(sorted[j]);
      cur = sorted[j];
    }
    groups.push(chain);
  });
  return groups;
}
// parts = the chain's sessions in time order; scans = every scan of the chain. A stop is credited to the guard
// whose scan verified it first. Returns one row per part.
function reportWorkRows(parts: any[], scans: any[], cpById: Map<string, any>, expected: number, nameOf: (id: any) => string, nowMs: number, hm: (ms: number) => string): { guardId: string; name: string; window: string; stops: number; share: number; note: string }[] {
  const sorted = (scans || []).slice().sort((a: any, b: any) => Date.parse(a.scan_time) - Date.parse(b.scan_time));
  const credit = new Map<string, any>();
  for (const sc of sorted) {
    const id = String(sc.checkpoint_id);
    if (!credit.has(id) && classifyReportScan(sc, cpById.get(id)).verified) credit.set(id, sc);
  }
  const ownerOf = (sc: any): number => {
    const t = Date.parse(sc.scan_time);
    let k = sc.session_id ? parts.findIndex((p: any) => String(p.id) === String(sc.session_id)) : -1;
    if (k < 0) k = parts.findIndex((p: any) => String(p.guard_id) === String(sc.guard_id) && t >= Date.parse(p.start_time) - 120000 && t <= (p.end_time ? Date.parse(p.end_time) + 120000 : nowMs));
    if (k < 0) k = parts.findIndex((p: any) => String(p.guard_id) === String(sc.guard_id));
    return k;
  };
  const counts = parts.map(() => 0);
  credit.forEach((sc) => { const k = ownerOf(sc); if (k >= 0) counts[k]++; });
  return parts.map((p: any, i: number) => {
    const startMs = Date.parse(p.start_time), endMs = p.end_time ? Date.parse(p.end_time) : null;
    let note: string;
    if (i < parts.length - 1) {
      const nx = parts[i + 1];
      const gap = endMs != null ? Math.round((Date.parse(nx.start_time) - endMs) / 60000) : 0;
      note = `Handed over to ${nameOf(nx.guard_id)}${endMs != null ? ' at ' + hm(endMs) : ''}${gap >= 2 ? ` · route had nobody on it for ${gap} min` : ''}`;
    } else if (p.completed_route || String(p.status || '').toUpperCase() === 'COMPLETED') {
      note = `Completed the route${endMs != null ? ' at ' + hm(endMs) : ''}`;
    } else if (['ACTIVE', 'PAUSED'].includes(String(p.status || '').toUpperCase())) {
      note = 'Still on the route';
    } else {
      note = reportEndReasonText(p);
    }
    return { guardId: String(p.guard_id), name: nameOf(p.guard_id), window: `${hm(startMs)} – ${endMs != null ? hm(endMs) : 'open'}`, stops: counts[i], share: expected ? (100 * counts[i]) / expected : 0, note };
  });
}
function reportWorkTableHtml(rows: { guardId: string; name: string; window: string; stops: number; share: number; note: string }[], expected: number, order: string[], cellHead: string, cellRow: string): string {
  const th = (t: string) => `<th style="${cellHead}">${esc(t)}</th>`;
  const body = rows.map((w) => {
    const col = reportGuardColor(order, w.guardId);
    const pct = Math.round(w.share);
    return `<tr><td data-dot="${col}" style="${cellRow}border-left:4px solid ${col};font-weight:700;">${esc(w.name)}</td><td style="${cellRow}">${esc(w.window)}</td><td style="${cellRow}font-weight:700;">${w.stops} of ${expected}</td><td data-bar="${pct}" data-barcolor="${col}" style="${cellRow}">${pct}%${reportBarHtml(w.share, col)}</td><td style="${cellRow}font-size:11px;">${esc(w.note)}</td></tr>`;
  }).join('');
  return `<table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:16px;"><thead><tr>${['Guard', 'On route', 'Stops done', 'Share of route', 'Handover'].map(th).join('')}</tr></thead><tbody>${body}</tbody></table>`;
}
"""
rep("const reportMarkText = ", helpers + "const reportMarkText = ", 'helpers')

# ---------------- Daily Consolidated Report ----------------
rep("    const info = runs.map((r: any) => {\n",
"""    // PHASE19_HANDOVER_REPORT: a handed-over route is ONE unit (A + B) with the combined scans
    const runById = new Map<string, any>(runs.map((r: any) => [String(r.run.id), r]));
    const units: any[] = reportHandoverGroups(sessions, gName).map((g: any[]) => {
      const ps = g.map((x: any) => runById.get(String(x.id))).filter(Boolean);
      if (ps.length <= 1) return ps[0];
      const head = ps[0], tail = ps[ps.length - 1];
      return { run: { ...tail.run, start_time: head.run.start_time, guard_id: head.run.guard_id }, cps: head.cps, expected: head.expected, scans: ps.flatMap((x: any) => x.scans), parts: ps.map((x: any) => x.run) };
    }).filter(Boolean);
    const info = units.map((r: any) => {
""", 'info map')
rep("      return {\n        r, status, verified: verifiedIds.size,",
"""      if (r.parts) {
        const wr = reportWorkRows(r.parts, r.scans, cpById, r.expected.size, gName, nowMs, (ms: number) => localHM(env, ms));
        remarks = `Handed over: ${wr.map((w: any) => `${w.name} ${w.stops}`).join(' + ')} stops` + (remarks !== '—' ? ' · ' + remarks : '');
      }
      return {
        r, status, verified: verifiedIds.size,""", 'info return')
rep("        guard: gName(r.run.guard_id), route:", "        guard: r.parts ? [...new Set(r.parts.map((p: any) => gName(p.guard_id)))].join(' + ') : gName(r.run.guard_id), route:", 'guard label')
rep("    // one table per route: every scan in time order, then the stops nobody scanned\n",
"""    // PHASE19_HANDOVER_REPORT: who did how much on each handed-over route
    const chainUnits = info.filter((x: any) => x.r.parts);
    if (chainUnits.length > 0) {
      const wFlat: (string | number)[][] = [];
      summaryHtml += `<h3 style="font-size:14px;color:#23399d;">3. Work by Guard (handed-over routes)</h3>`;
      for (const x of chainUnits) {
        const wr = reportWorkRows(x.r.parts, x.r.scans, cpById, x.expected, gName, nowMs, (ms: number) => localHM(env, ms));
        summaryHtml += `<p style="font-size:12px;font-weight:700;color:#0f172a;margin:6px 0 4px;">${esc(x.route)}</p>` + reportWorkTableHtml(wr, x.expected, guardOrder, cellHead, cellRow);
        for (const w of wr) wFlat.push([x.route, w.name, w.window, w.stops, x.expected, `${Math.round(w.share)}%`, w.note]);
      }
      summaryTables.push({ title: 'Work by Guard', headers: ['Route', 'Guard', 'On route', 'Stops done', 'Route stops', 'Share', 'Handover'], rows: wFlat });
    }

    // one table per route: every scan in time order, then the stops nobody scanned
""", 'work table')
rep("${3 + ri}. Route-wise", "${3 + ri + (chainUnits.length > 0 ? 1 : 0)}. Route-wise", 'numbering')

# ---------------- Route Completed report ----------------
rep("    const guard = guardRes.data;\n    if (!guard) return;\n",
"""    const guard = guardRes.data;
    if (!guard) return;

    // PHASE19_HANDOVER_REPORT: follow "Handed over to <name>" backwards, so the report covers everyone who worked on this route run
    const chainSessions: any[] = [session];
    const chainGuardRows = new Map<string, any>([[String(guardId), guard]]);
    {
      let cur: any = session;
      let curName = String(guard.full_name || '');
      for (let hop = 0; hop < 5 && curName; hop++) {
        const curStartMs = Date.parse(cur.start_time);
        const { data: prevs } = await supabase.from('patrol_sessions')
          .select('id, guard_id, round_id, start_time, end_time, status, ended_reason, ended_note, completed_route')
          .eq('tenant_id', tenantId).eq('round_id', session.round_id)
          .eq('ended_note', `Handed over to ${curName}`)
          .gte('end_time', new Date(curStartMs - 8 * 3600000).toISOString())
          .lte('end_time', new Date(curStartMs + 120000).toISOString())
          .order('end_time', { ascending: false }).limit(1);
        const prev: any = prevs && prevs[0];
        if (!prev || chainSessions.some((x: any) => String(x.id) === String(prev.id))) break;
        const { data: pg } = await supabase.from('guards').select('*').eq('guard_id', prev.guard_id).maybeSingle();
        chainSessions.unshift(prev);
        chainGuardRows.set(String(prev.guard_id), pg || { guard_id: prev.guard_id, full_name: 'Guard' });
        cur = prev;
        curName = String(pg?.full_name || '');
      }
    }
    const chainMode = chainSessions.length > 1;
    const chainGuardIds = [...new Set(chainSessions.map((x: any) => String(x.guard_id)))];
    const chainIds = new Set(chainSessions.map((x: any) => String(x.id)));
    const gnameOf = (id: any) => String(chainGuardRows.get(String(id))?.full_name || 'Guard');
    const guardNames = [...new Set(chainSessions.map((x: any) => gnameOf(x.guard_id)))].join(' + ');
""", 'chain')
rep("const windowStartISO = new Date(new Date(session.start_time).getTime() - 2 * 60000).toISOString();",
    "const windowStartISO = new Date(new Date(chainSessions[0].start_time).getTime() - 2 * 60000).toISOString();", 'window')
rep("            .eq('guard_id', guardId)\n            .in('checkpoint_id', cpIds)", "            .in('guard_id', chainGuardIds)\n            .in('checkpoint_id', cpIds)", 'scans guards')
rep("        .eq('guard_id', guardId)\n        .gte('reported_at', windowStartISO)", "        .in('guard_id', chainGuardIds)\n        .gte('reported_at', windowStartISO)", 'incidents guards')
rep("(!sc.session_id || String(sc.session_id) === String(session.id))", "(!sc.session_id || chainIds.has(String(sc.session_id)))", 'session filter')
rep("const startMs = new Date(session.start_time).getTime();", "const startMs = new Date(chainSessions[0].start_time).getTime();", 'startMs')
# guardDisplay
i = s.index("const guardDisplay = ")
j = s.index(";\n", i)
orig = s[i:j]
s = s[:i] + "const guardDisplayOne = " + orig[len("const guardDisplay = "):] + ";\n    const guardDisplay = chainMode ? guardNames : guardDisplayOne" + s[j:]
rep("Incidents Reported During This Route (${esc(guard.full_name)})", "Incidents Reported During This Route (${esc(guardNames)})", 'inc head')
rep("No incidents reported by ${esc(guard.full_name)} during this route", "No incidents reported by ${esc(guardNames)} during this route", 'inc none')
rep("    const subject = `[${plantName}] Route Completed:",
"""    // PHASE19_HANDOVER_REPORT: who did how much (only when the route was handed over)
    const rcOrder = reportGuardOrder(chainSessions, scans);
    const rcWorkRows = chainMode
      ? reportWorkRows(chainSessions.map((x: any, k: number) => (k === chainSessions.length - 1 ? { ...x, end_time: x.end_time || doneAt, status: 'COMPLETED', completed_route: true } : x)), scans, cpById, checkpoints.length, gnameOf, Date.now(), (ms: number) => localHM(env, ms))
      : [];
    const rcWorkHtml = chainMode
      ? `<h3 style="margin:0 0 8px;font-size:14px;color:#0f172a;">Work by Guard (route handed over)</h3>${reportWorkTableHtml(rcWorkRows, checkpoints.length, rcOrder, cellHead, cellRow)}`
      : '';
    const subject = `[${plantName}] Route Completed:""", 'subject anchor')
rep("${rcDetailHtml}", "${rcDetailHtml}\n          ${rcWorkHtml}", 'detail')
rep("['Time', 'Checkpoint', 'Verified', 'Expected QR GPS'", "['Time', 'Checkpoint', 'Verified', ...(chainMode ? ['Scanned by'] : []), 'Expected QR GPS'", 'log head')
rep("        ${rcMark(m, bg)}\n        <td style=\"${cellRow}font-family:monospace;font-size:11px;\">${cp.lat ?",
    "        ${rcMark(m, bg)}\n        ${chainMode ? `<td${sc ? ` data-dot=\"${reportGuardColor(rcOrder, sc.guard_id)}\"` : ''} style=\"${cellRow}font-size:11px;\">${esc(sc ? gnameOf(sc.guard_id) : '—')}</td>` : ''}\n        <td style=\"${cellRow}font-family:monospace;font-size:11px;\">${cp.lat ?", 'log row')
rep("'Guard Name': guard.full_name || '—',", "'Guard Name': chainMode ? guardNames : (guard.full_name || '—'),", 'excel guard')
rep("        'Verified': rcRow?.cls.verified ? (rcRow.cls.far ? 'Yes (over 50 m)' : 'Yes') : '',\n",
    "        ...(chainMode ? { 'Scanned By': sc ? gnameOf(sc.guard_id) : '' } : {}),\n        'Verified': rcRow?.cls.verified ? (rcRow.cls.far ? 'Yes (over 50 m)' : 'Yes') : '',\n", 'excel scanned by')
rep("    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(checkpointSheetRows.length > 0 ? checkpointSheetRows : [{ Notice: 'No checkpoints configured on route' }]), 'Checkpoint GPS Log');\n",
    "    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(checkpointSheetRows.length > 0 ? checkpointSheetRows : [{ Notice: 'No checkpoints configured on route' }]), 'Checkpoint GPS Log');\n    if (chainMode) {\n      XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(rcWorkRows.map((w: any) => ({ 'Guard': w.name, 'On route': w.window, 'Stops done': w.stops, 'Route stops': checkpoints.length, 'Share': `${Math.round(w.share)}%`, 'Handover': w.note }))), 'Work by Guard');\n    }\n", 'excel sheet')

if mode == 'dry': print("would patch", p, "\nDRY RUN: nothing changed. Run again with --apply."); sys.exit(0)
os.makedirs(os.path.dirname(bk), exist_ok=True)
if not os.path.exists(bk): shutil.copy(p, bk)
open(p, 'w', encoding='utf-8', newline='').write(s.replace('\n', '\r\n') if crlf else s)
print("patched", p, "\nDONE. Next: (cd backend && npx tsc --noEmit)")
PY
