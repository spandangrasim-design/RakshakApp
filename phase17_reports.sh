#!/usr/bin/env bash
# phase17_reports.sh   (apply AFTER the phase16 steps)
# Reports:
#  * Daily Consolidated Report (was "Individual Guard Patrol Performance Report"):
#      - a stored scan with guard GPS captured is VERIFIED (fixes "0 verified"); scans over 50 m stay verified but are highlighted
#      - Route Compliance Summary + Route Completion Status merged into one table (guard, route, start-end, start/end location,
#        expected, verified, status, compliance %, remarks); colour-coded status; one colour per guard
#      - "Last Checkpoint Scan Status" replaced by one table per route, in time order, missed stops highlighted
#  * Route Completed report: real status, verified count, compliance %, start/end location, log in time order, missed + over-50 m highlighted
#  * PDF writer: supports cell colours, guard colour dots and tick / cross / warning marks
#  * The existing DAILY report becomes the 'Daily Consolidated Report' and gets all of the above; the old 'Individual Guard Dossier Report'
#    card is hidden on the Daily Reports page (its settings stay saved) and is no longer sent by the scheduler, so nobody gets two copies.
#    The page offers a one-click 'add the old recipients' button on the Daily card.
#  * Compliance progress bars; per-guard colours and START / END labels on the route GPS maps.
# Files: backend/src/index.ts, backend/src/reports/pdf.ts, frontend/src/pages/DailyReportsPage.tsx. No SQL, no app change.
#   bash phase17_reports.sh [--apply|--undo]
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase17_step1"; B="backend/src/index.ts"; P="backend/src/reports/pdf.ts"; F="frontend/src/pages/DailyReportsPage.tsx"
for f in "$B" "$P" "$F"; do [ -f "$f" ] || { echo "Run this from the repo root ($f missing)."; exit 1; }; done
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/pdf.ts" "$P"; cp "$BK/DailyReportsPage.tsx" "$F"; echo "  restored 3 files"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$P" "$F" <<'PY'
import sys, os
mode, bk, B, P, F = sys.argv[1:6]
files = {p: open(p).read() for p in (B, P, F)}
if "PHASE17_REPORTS" in files[B]: print("  [skip] already done"); sys.exit(0)
def stop(msg): print("  [STOP] " + msg + "\n  Nothing changed."); sys.exit(2)
def rep(p, old, new, count=1):
    n = files[p].count(old)
    if n != count: stop("%s: expected %d match(es), found %d for: %s" % (p, count, n, old[:90].replace("\n", " ")))
    files[p] = files[p].replace(old, new)
def between(p, a, b, new, include_b=False):
    s = files[p]; i = s.find(a)
    if i < 0 or s.count(a) != 1: stop("%s: start marker not found once: %s" % (p, a[:80]))
    j = s.find(b, i + len(a))
    if j < 0: stop("%s: end marker not found: %s" % (p, b[:80]))
    files[p] = s[:i] + new + (s[j:] if not include_b else s[j + len(b):])

# ======================= pdf.ts =======================
rep(P, "type Block =", "type RCell = { lines: string[]; span: number; head: boolean; bg?: string; fg?: string; mark?: string; dot?: string };\ntype RRow = { cells: RCell[]; bg?: string };\nconst attrOf = (a: string, n: string): string | undefined => { const m = new RegExp(n + '\\\\s*=\\\\s*\"([^\"]*)\"', 'i').exec(a); return m ? m[1] : undefined; };\nconst hexRgb = (h?: string): string | undefined => { const m = /^#?([0-9a-f]{6})$/i.exec(h || ''); if (!m) return undefined; const n = parseInt(m[1], 16); return [(n >> 16) & 255, (n >> 8) & 255, n & 255].map((v) => (v / 255).toFixed(3)).join(' '); };\n\ntype Block =")
rep(P, "  | { kind: 'table'; rows: { cells: { lines: string[]; span: number; head: boolean }[] }[] };", "  | { kind: 'table'; rows: RRow[] };")
rep(P, "  let rows: { cells: { lines: string[]; span: number; head: boolean }[] }[] = [];\n  let row: { cells: { lines: string[]; span: number; head: boolean }[] } | null = null;\n  let cell: { lines: string[]; span: number; head: boolean } | null = null;",
       "  let rows: RRow[] = [];\n  let row: RRow | null = null;\n  let cell: RCell | null = null;")
rep(P, "      if (tableDepth > 0) { closeRow(); if (!close) row = { cells: [] }; }", "      if (tableDepth > 0) { closeRow(); if (!close) row = { cells: [], bg: attrOf(attrs, 'data-bg') }; }")
rep(P, "          cell = { lines: [], span: sp ? Math.max(1, Math.min(12, +sp[1])) : 1, head: tag === 'th' };",
       "          cell = { lines: [], span: sp ? Math.max(1, Math.min(12, +sp[1])) : 1, head: tag === 'th', bg: attrOf(attrs, 'data-bg') || row.bg, fg: attrOf(attrs, 'data-fg'), mark: attrOf(attrs, 'data-mark'), dot: attrOf(attrs, 'data-dot') };")
rep(P, "          if (!row) row = { cells: [] };\n", "          if (!row) row = { cells: [] };\n")
old_draw = """        const laid: { x: number; w: number; lines: string[] }[] = [];
        let x = M;
        for (const c of r.cells) {
          const w = colW.slice(ci, ci + c.span).reduce((a, v) => a + v, 0);
          const size = isHead || c.head ? 7.8 : 8.2;
          const lines = c.lines.flatMap((l) => wrap(l, w - 8, size, isHead || c.head));
          laid.push({ x, w, lines: lines.length ? lines : [''] });
          x += w;
          ci += c.span;
        }"""
new_draw = """        const laid: { x: number; w: number; lines: string[]; bg?: string; fg?: string; mark?: string; dot?: string; inset: number }[] = [];
        let x = M;
        for (const c of r.cells) {
          const w = colW.slice(ci, ci + c.span).reduce((a, v) => a + v, 0);
          const size = isHead || c.head ? 7.8 : 8.2;
          const inset = c.dot ? 10 : c.mark ? (c.mark === 'warn' ? 22 : 14) : 0;
          const lines = c.lines.flatMap((l) => wrap(l, w - 8 - inset, size, isHead || c.head || !!(c.bg && c.fg)));
          laid.push({ x, w, lines: lines.length ? lines : [''], bg: c.bg, fg: c.fg, mark: c.mark, dot: c.dot, inset });
          x += w;
          ci += c.span;
        }"""
rep(P, old_draw, new_draw)
old_fill = """        for (const c of laid) {
          rect(c.x, top - h, c.w, h, fillRgb, '0.82 0.86 0.90');
          c.lines.forEach((l, i) =>
            text(l, c.x + 4, top - 10 - i * 10.5, isHeaderRow ? 7.8 : 8.2, isHeaderRow, isHeaderRow ? '0.06 0.09 0.16' : '0.15 0.20 0.27')
          );
        }"""
new_fill = """        for (const c of laid) {
          rect(c.x, top - h, c.w, h, (!isHeaderRow && hexRgb(c.bg)) || fillRgb, '0.82 0.86 0.90');
          const coloured = !isHeaderRow && !!(c.bg && c.fg);
          const txtRgb = (!isHeaderRow && hexRgb(c.fg)) || (isHeaderRow ? '0.06 0.09 0.16' : '0.15 0.20 0.27');
          c.lines.forEach((l, i) =>
            text(l, c.x + 4 + c.inset, top - 10 - i * 10.5, isHeaderRow ? 7.8 : 8.2, isHeaderRow || coloured, txtRgb)
          );
          // PHASE17_REPORTS: guard colour dot and tick / cross / warning marks
          const bx = c.x + 5, by = top - 10;
          if (c.dot && hexRgb(c.dot)) ops().push(`${hexRgb(c.dot)} rg ${bx.toFixed(1)} ${(by - 0.5).toFixed(1)} 5.5 5.5 re f`);
          if (c.mark === 'ok' || c.mark === 'warn') ops().push(`0.086 0.639 0.290 RG 1.6 w ${bx.toFixed(1)} ${(by + 2.5).toFixed(1)} m ${(bx + 2.8).toFixed(1)} ${(by - 0.5).toFixed(1)} l ${(bx + 8.5).toFixed(1)} ${(by + 6.5).toFixed(1)} l S`);
          if (c.mark === 'no') ops().push(`0.863 0.149 0.149 RG 1.6 w ${bx.toFixed(1)} ${(by - 0.5).toFixed(1)} m ${(bx + 7.5).toFixed(1)} ${(by + 6.5).toFixed(1)} l S ${bx.toFixed(1)} ${(by + 6.5).toFixed(1)} m ${(bx + 7.5).toFixed(1)} ${(by - 0.5).toFixed(1)} l S`);
          if (c.mark === 'warn') text('!', bx + 13, by, 9, true, '0.850 0.467 0.024');
        }"""
rep(P, old_fill, new_fill)

rep(P, "const L = Math.max(0, ...c.lines.map((l) => Math.min(l.length, 40)));", "const L = Math.max(0, ...c.lines.map((l) => Math.min(l.length, 32))) + (c.head ? 4 : 0) + (c.dot ? 3 : 0);")

rep(P, "      need(lines.length * 14 + 14);\n      y -= 6;", "      need(lines.length * 14 + 14 + (blocks[bi + 1] && blocks[bi + 1].kind === 'table' ? 64 : 0)); // keep a heading together with the start of its table\n      y -= 6;")
rep(P, "if (need(h) && header && !isHead) drawRow(header, true, 0);", "if (need(h) && header && !isHead && r !== header) drawRow(header, true, 0);")

# ======================= index.ts =======================
HELPERS = r"""// PHASE17_REPORTS: shared helpers for the Daily Consolidated Report and the Route Completed report.
// A scan that is stored (the server already refused forged QR codes and far-away guards) with guard GPS captured counts as VERIFIED.
// Scans more than REPORT_GEOFENCE_M from the QR point stay verified but are highlighted.
const REPORT_GEOFENCE_M = 50;
const REPORT_GUARD_COLORS = ['#2563eb', '#ea580c', '#9333ea', '#0d9488', '#db2777', '#ca8a04', '#475569', '#16a34a', '#dc2626', '#0891b2'];
const reportGuardOrder = (sessions: any[], scans: any[]): string[] => [...new Set([...(sessions || []).map((x: any) => String(x.guard_id)), ...(scans || []).map((x: any) => String(x.guard_id))])].sort();
const REPORT_BAR_COLORS: Record<string, string> = { done: '#16a34a', review: '#d97706', early: '#dc2626', open: '#2563eb' };
const reportBarHtml = (pct: number, color: string) => `<div style="height:5px;background:#e2e8f0;border-radius:3px;margin-top:4px;"><div style="width:${Math.max(0, Math.min(100, Math.round(pct)))}%;height:5px;background:${color};border-radius:3px;"></div></div>`;
const reportGuardColor = (order: string[], guardId: any): string => REPORT_GUARD_COLORS[Math.max(0, order.indexOf(String(guardId))) % REPORT_GUARD_COLORS.length];
function classifyReportScan(sc: any, cp: any): { verified: boolean; far: boolean; drift: number | null; gLat: number | null; gLng: number | null } {
  if (!sc) return { verified: false, far: false, drift: null, gLat: null, gLng: null };
  const latRaw = sc.guard_lat ?? sc.guard_latitude ?? sc.latitude ?? sc.lat;
  const lngRaw = sc.guard_lng ?? sc.guard_longitude ?? sc.longitude ?? sc.lng;
  const gLat = Number(latRaw), gLng = Number(lngRaw);
  const hasGps = latRaw != null && lngRaw != null && Number.isFinite(gLat) && Number.isFinite(gLng) && !(gLat === 0 && gLng === 0);
  let drift: number | null = sc.distance_meters != null && Number.isFinite(Number(sc.distance_meters)) ? Number(sc.distance_meters) : null;
  const cLat = cp ? parseFloat(String(cp.lat)) : NaN, cLng = cp ? parseFloat(String(cp.lng)) : NaN;
  if (drift == null && hasGps && Number.isFinite(cLat) && Number.isFinite(cLng)) drift = distanceMeters(gLat, gLng, cLat, cLng);
  return { verified: hasGps || drift != null, far: (drift ?? 0) > REPORT_GEOFENCE_M, drift, gLat: hasGps ? gLat : null, gLng: hasGps ? gLng : null };
}
// colours: green = completed, yellow = completed but needs a look (some stops over 50 m, or some missed), red = ended early, blue = still running
function reportStatusInfo(raw: string, expected: number, verified: number, far: number): { label: string; bg: string; fg: string; kind: 'done' | 'review' | 'early' | 'open' } {
  const st = String(raw || '').toUpperCase();
  if (st === 'COMPLETED') {
    if (verified >= expected && far === 0) return { label: 'COMPLETED', bg: '#dcfce7', fg: '#166534', kind: 'done' };
    if (verified >= expected) return { label: 'COMPLETED · GPS REVIEW', bg: '#fef3c7', fg: '#92400e', kind: 'review' };
    return { label: 'COMPLETED · CHECK', bg: '#fef3c7', fg: '#92400e', kind: 'review' };
  }
  if (st === 'ACTIVE') return { label: 'IN PROGRESS', bg: '#dbeafe', fg: '#1e40af', kind: 'open' };
  if (st === 'PAUSED') return { label: 'PAUSED', bg: '#dbeafe', fg: '#1e40af', kind: 'open' };
  return { label: 'ENDED EARLY', bg: '#fee2e2', fg: '#991b1b', kind: 'early' };
}
function reportEndReasonText(s: any): string {
  const reason = String(s?.ended_reason || ''), note = String(s?.ended_note || '').trim();
  if (reason === 'AUTO_CLOSED') return 'Not ended by the guard: closed automatically';
  if (/^Handed over to /i.test(note)) return note;
  if (!reason) return 'Not ended in the app';
  const label = (REASON_LABEL as Record<string, string>)[reason] || reason;
  return note ? `${label}: ${note}` : label;
}
const isReportScanVerified = (s: any): boolean => s?.is_verified === true || classifyReportScan(s, null).verified;
const reportMarkText = (m: 'ok' | 'warn' | 'no') => (m === 'ok' ? '✅' : m === 'warn' ? '✅ ⚠' : '❌');

"""
rep(B, "// Runs that were left open for far too long are closed by the scheduler so the board never shows ghosts.", HELPERS + "// Runs that were left open for far too long are closed by the scheduler so the board never shows ghosts.")
rep(B, "    individual: 'Individual Guard Patrol Performance Report',", "    individual: 'Daily Consolidated Report',")
rep(B, "supabase.from('patrol_sessions').select('id, guard_id, round_id, status, completed_route, start_time, end_time, paused_seconds')\n      .eq('tenant_id', tenantId)",
       "supabase.from('patrol_sessions').select('id, guard_id, round_id, status, completed_route, start_time, end_time, paused_seconds, ended_reason, ended_note')\n      .eq('tenant_id', tenantId)")

INDIVIDUAL = r"""  // PHASE17_REPORTS: Daily Consolidated Report
  const summaryTables: { title: string; headers: string[]; rows: (string | number)[][] }[] = [];
  let summaryHtml = '';
  if (reportType === 'individual' || reportType === 'daily') {
    for (const result of [guardsRes, roundsRes, cpsRes, sessionsRes, scansRes, incRes]) {
      if (result.error) throw new Error('Unable to load patrol summary data');
    }
    const guardOrder = reportGuardOrder(sessions, scans);
    const gName = (id: any) => guardById.get(String(id))?.full_name || 'Guard';
    const dayHM = (ms: number, refMs: number) => (localDate(env, ms) === localDate(env, refMs) ? '' : localDate(env, ms).slice(5) + ' ') + localHM(env, ms);
    const runs = sessions.slice().sort((a: any, b: any) => Date.parse(a.start_time) - Date.parse(b.start_time)).map((run: any) => {
      const cps = checkpoints.filter((cp: any) => String(cp.round_id) === String(run.round_id));
      return { run, cps, expected: new Set(cps.map((cp: any) => String(cp.checkpoint_id))), scans: [] as any[] };
    });
    for (const scan of scans) {
      const time = Date.parse(scan.scan_time);
      const candidates = runs.filter((r: any) => String(r.run.guard_id) === String(scan.guard_id) && r.expected.has(String(scan.checkpoint_id)) && (scan.session_id ? String(scan.session_id) === String(r.run.id) : time >= Date.parse(r.run.start_time) - 120000 && time <= (r.run.end_time ? Date.parse(r.run.end_time) : nowMs)));
      if (candidates.length >= 1) candidates[candidates.length - 1].scans.push(scan);
    }
    const info = runs.map((r: any) => {
      const sorted = r.scans.slice().sort((a: any, b: any) => Date.parse(a.scan_time) - Date.parse(b.scan_time));
      const best = new Map<string, { sc: any; cls: ReturnType<typeof classifyReportScan> }>();
      for (const sc of sorted) {
        const id = String(sc.checkpoint_id); const cls = classifyReportScan(sc, cpById.get(id));
        const cur = best.get(id);
        if (!cur || (!cur.cls.verified && cls.verified)) best.set(id, { sc, cls });
      }
      const verifiedIds = new Set([...best.entries()].filter(([, v]) => v.cls.verified).map(([k]) => k));
      const farNames = r.cps.filter((cp: any) => best.get(String(cp.checkpoint_id))?.cls.verified && best.get(String(cp.checkpoint_id))?.cls.far).map((cp: any) => cp.name);
      const missedNames = r.cps.filter((cp: any) => !verifiedIds.has(String(cp.checkpoint_id))).map((cp: any) => cp.name);
      const status = reportStatusInfo(formatSessionStatus(r.run), r.expected.size, verifiedIds.size, farNames.length);
      const first = sorted[0], last = sorted[sorted.length - 1];
      const startMs = Date.parse(r.run.start_time), endMs = r.run.end_time ? Date.parse(r.run.end_time) : null;
      let remarks = '—';
      if (status.kind === 'early') remarks = `${reportEndReasonText(r.run)} · ${verifiedIds.size}/${r.expected.size} stops done`;
      else if (status.kind === 'open') remarks = `Still open · ${verifiedIds.size}/${r.expected.size} stops done`;
      else if (farNames.length > 0) remarks = `${farNames.length} stop(s) scanned more than ${REPORT_GEOFENCE_M} m from the QR point: ${farNames.join(', ')}`;
      else if (missedNames.length > 0) remarks = `Not scanned: ${missedNames.join(', ')}`;
      return {
        r, status, verified: verifiedIds.size, far: farNames.length, missed: missedNames.length, expected: r.expected.size, remarks,
        guard: gName(r.run.guard_id), route: roundById.get(String(r.run.round_id))?.name || 'Patrol Route',
        color: reportGuardColor(guardOrder, r.run.guard_id),
        span: `${dayHM(startMs, startMs)} – ${endMs ? dayHM(endMs, startMs) : 'open'}`,
        loc: first ? `${cpById.get(String(first.checkpoint_id))?.name || '—'} to ${cpById.get(String(last.checkpoint_id))?.name || '—'}` : 'No scans',
      };
    });
    const expectedTotal = info.reduce((n: number, x: any) => n + x.expected, 0);
    const verifiedTotal = info.reduce((n: number, x: any) => n + x.verified, 0);
    const pct = (v: number, e: number) => (e ? `${(100 * v / e).toFixed(1)}%` : 'N/A');
    const nDone = info.filter((x: any) => x.status.kind === 'done').length;
    const nReview = info.filter((x: any) => x.status.kind === 'review').length;
    const nEarly = info.filter((x: any) => x.status.kind === 'early').length;
    const nOpen = info.filter((x: any) => x.status.kind === 'open').length;
    const th = (t: string) => `<th style="${cellHead}">${esc(t)}</th>`;
    const td = (t: any, extra = '', attrs = '') => `<td ${attrs} style="${cellRow}${extra}">${esc(t)}</td>`;
    const colorCell = (label: string, bg: string, fg: string) => `<td data-bg="${bg}" data-fg="${fg}" style="${cellRow}background:${bg};color:${fg};font-weight:700;">${esc(label)}</td>`;
    const markCell = (m: 'ok' | 'warn' | 'no', bg?: string) => `<td data-mark="${m}"${bg ? ` data-bg="${bg}"` : ''} style="${cellRow}${bg ? 'background:' + bg + ';' : ''}font-weight:700;">${reportMarkText(m)}</td>`;

    summaryTables.push({ title: 'Executive Summary', headers: ['Total Runs', 'Completed', 'Completed (GPS review)', 'Ended Early', 'In Progress', 'Expected CP', 'Verified CP', 'Missed CP', 'Verification %'], rows: [[info.length, nDone, nReview, nEarly, nOpen, expectedTotal, verifiedTotal, expectedTotal - verifiedTotal, pct(verifiedTotal, expectedTotal)]] });
    summaryTables.push({ title: 'Route Compliance & Completion', headers: ['Guard', 'Route', 'Start - End', 'Start / End Location', 'Expected', 'Verified', 'Status', 'Compliance %', 'Remarks'], rows: info.map((x: any) => [x.guard, x.route, x.span, x.loc, x.expected, x.verified, x.status.label, pct(x.verified, x.expected), x.remarks]) });

    summaryHtml += `<h3 style="font-size:14px;color:#23399d;">1. Executive Summary</h3><table style="width:100%;border-collapse:collapse;margin-bottom:16px;"><thead><tr>${['Total Runs', 'Completed', 'GPS Review', 'Ended Early', 'In Progress', 'Expected CP', 'Verified CP', 'Missed CP', 'Verified %'].map(th).join('')}</tr></thead><tbody><tr>${[info.length, nDone, nReview, nEarly, nOpen, expectedTotal, verifiedTotal, expectedTotal - verifiedTotal, pct(verifiedTotal, expectedTotal)].map((v) => td(v)).join('')}</tr></tbody></table>`;
    summaryHtml += `<p style="font-size:11px;color:#475569;margin:0 0 8px;">Status colours: green = completed, yellow = completed but needs a look (a stop scanned more than ${REPORT_GEOFENCE_M} m from its QR point, or a stop missed), red = ended early, blue = still running. Each guard has one colour.</p>`;
    summaryHtml += `<h3 style="font-size:14px;color:#23399d;">2. Route Compliance &amp; Completion</h3><table style="width:100%;border-collapse:collapse;margin-bottom:16px;"><thead><tr>${['Guard', 'Route', 'Start – End', 'Start / End location', 'Expected CP', 'Verified CP', 'Status', 'Comp. %', 'Remarks'].map(th).join('')}</tr></thead><tbody>${info.map((x: any) => `<tr><td data-dot="${x.color}" style="${cellRow}border-left:4px solid ${x.color};font-weight:700;">${esc(x.guard)}</td>${td(x.route)}${td(x.span)}${td(x.loc)}${td(x.expected)}${td(x.verified)}${colorCell(x.status.label, x.status.bg, x.status.fg)}<td data-bar="${x.expected ? Math.round(100 * x.verified / x.expected) : 0}" data-barcolor="${REPORT_BAR_COLORS[x.status.kind]}" style="${cellRow}">${x.expected ? Math.round(100 * x.verified / x.expected) : 0}%${reportBarHtml(x.expected ? 100 * x.verified / x.expected : 0, REPORT_BAR_COLORS[x.status.kind])}</td>${td(x.remarks, 'font-size:11px;')}</tr>`).join('')}</tbody></table>`;

    // one table per route: every scan in time order, then the stops nobody scanned
    const routeIds: string[] = [];
    for (const x of info) { const id = String(x.r.run.round_id); if (!routeIds.includes(id)) routeIds.push(id); }
    const flat: (string | number)[][] = [];
    routeIds.forEach((rid, ri) => {
      const rName = roundById.get(rid)?.name || 'Patrol Route';
      const rCps = checkpoints.filter((cp: any) => String(cp.round_id) === rid);
      const rRuns = info.filter((x: any) => String(x.r.run.round_id) === rid);
      const rScans = rRuns.flatMap((x: any) => x.r.scans).sort((a: any, b: any) => Date.parse(a.scan_time) - Date.parse(b.scan_time));
      const seenOk = new Set<string>();
      const rows: string[] = [];
      rScans.forEach((sc: any, i: number) => {
        const cp = cpById.get(String(sc.checkpoint_id)); const cls = classifyReportScan(sc, cp);
        if (cls.verified) seenOk.add(String(sc.checkpoint_id));
        const m: 'ok' | 'warn' | 'no' = !cls.verified ? 'no' : cls.far ? 'warn' : 'ok';
        const bg = m === 'warn' ? '#fef9c3' : m === 'no' ? '#fee2e2' : undefined;
        const t = Date.parse(sc.scan_time); const col = reportGuardColor(guardOrder, sc.guard_id);
        const driftTxt = cls.drift != null ? `${cls.drift.toFixed(1)} m${cls.far ? ' (over ' + REPORT_GEOFENCE_M + ' m)' : ''}` : 'No GPS';
        rows.push(`<tr${bg ? ` data-bg="${bg}"` : ''}>${td(i + 1)}${td(cp?.name || sc.checkpoint_id, 'font-weight:700;')}${markCell(m, bg)}${td(dayHM(t, Date.parse(startISO)))}<td data-dot="${col}" style="${cellRow}">${esc(gName(sc.guard_id))}</td>${td(driftTxt)}</tr>`);
        flat.push([rName, cp?.name || String(sc.checkpoint_id), cls.verified ? (cls.far ? 'Yes (over 50 m)' : 'Yes') : 'No', new Date(t).toISOString(), gName(sc.guard_id), cls.drift != null ? Number(cls.drift.toFixed(1)) : '']);
      });
      for (const cp of rCps) {
        if (seenOk.has(String(cp.checkpoint_id))) continue;
        rows.push(`<tr data-bg="#fee2e2">${td(rows.length + 1)}${td(cp.name, 'font-weight:700;')}${markCell('no', '#fee2e2')}${td('Missed: no scan in this period')}${td('—')}${td('—')}</tr>`);
        flat.push([rName, cp.name, 'No (missed)', '', '', '']);
      }
      summaryHtml += `<h3 style="font-size:14px;color:#23399d;">${3 + ri}. Route-wise Scan Status: ${esc(rName)}</h3><table style="width:100%;border-collapse:collapse;margin-bottom:16px;"><thead><tr>${['#', 'Checkpoint', 'Verified', 'Scan time', 'Scanned by', 'Drift'].map(th).join('')}</tr></thead><tbody>${rows.join('')}</tbody></table>`;
    });
    summaryTables.push({ title: 'Route-wise Scan Status', headers: ['Route', 'Checkpoint', 'Verified', 'Scan Time (UTC)', 'Scanned By', 'Drift (m)'], rows: flat });
  }
"""
between(B, "  // Phase 23: count each expected checkpoint once per recorded patrol run.", "\n  let sectionHtml = '';", INDIVIDUAL)

# ---- Route Completed report ----
ROUTE = r"""    // PHASE17_REPORTS: Route Completed report
    const rcRows = checkpoints.map((cp: any) => {
      const matches = scans.filter((sc: any) => String(sc.checkpoint_id) === String(cp.checkpoint_id) && (!sc.session_id || String(sc.session_id) === String(session.id)));
      const classed = matches.map((sc: any) => ({ sc, cls: classifyReportScan(sc, cp) }));
      const pick = classed.find((x: any) => x.cls.verified) || classed[0] || null;
      return { cp, sc: pick ? pick.sc : null, cls: pick ? pick.cls : classifyReportScan(null, cp) };
    });
    const rcScanned = rcRows.filter((x: any) => x.sc).sort((a: any, b: any) => Date.parse(a.sc.scan_time) - Date.parse(b.sc.scan_time));
    const rcMissed = rcRows.filter((x: any) => !x.sc);
    const verifiedCheckpointCount = rcRows.filter((x: any) => x.cls.verified).length;
    const farCount = rcRows.filter((x: any) => x.cls.verified && x.cls.far).length;
    const rcStatus = reportStatusInfo('COMPLETED', checkpoints.length, verifiedCheckpointCount, farCount);
    const rcPct = checkpoints.length ? `${(100 * verifiedCheckpointCount / checkpoints.length).toFixed(1)}%` : 'N/A';
    const rcStartCp = rcScanned[0]?.cp, rcEndCp = rcScanned[rcScanned.length - 1]?.cp;
    const rcLoc = (cp: any) => cp ? `${cp.name || ''}${cp.lat ? ` (${Number(cp.lat).toFixed(5)}, ${Number(cp.lng).toFixed(5)})` : ''}` : '—';
    const rcTd = (t: any, extra = '', attrs = '') => `<td ${attrs} style="${cellRow}${extra}">${esc(t)}</td>`;
    const rcTh = (t: string) => `<th style="${cellHead}">${esc(t)}</th>`;
    const rcMark = (m: 'ok' | 'warn' | 'no', bg?: string) => `<td data-mark="${m}"${bg ? ` data-bg="${bg}"` : ''} style="${cellRow}${bg ? 'background:' + bg + ';' : ''}font-weight:700;">${reportMarkText(m)}</td>`;
    const rcDetailHtml = `<table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:16px;"><thead><tr>${['Guard name', 'Patrol route', 'Patrol start – end', 'Start location', 'End location', 'Expected CP', 'Verified CP', 'Comp. %'].map(rcTh).join('')}</tr></thead><tbody><tr>${rcTd(guardDisplay)}${rcTd(roundName)}${rcTd(`${startHM} – ${endHM}`)}${rcTd(rcLoc(rcStartCp))}${rcTd(rcLoc(rcEndCp))}${rcTd(checkpoints.length)}${rcTd(verifiedCheckpointCount)}${rcTd(rcPct)}</tr></tbody></table>`;
    const rcLogRow = (x: any) => {
      const { cp, sc, cls } = x;
      const m: 'ok' | 'warn' | 'no' = !sc || !cls.verified ? 'no' : cls.far ? 'warn' : 'ok';
      const bg = !sc ? '#fee2e2' : m === 'warn' ? '#fef9c3' : m === 'no' ? '#fee2e2' : undefined;
      const qrLink = cp.lat ? `https://www.google.com/maps?q=${cp.lat},${cp.lng}` : '#';
      const capLink = cls.gLat != null ? `https://www.google.com/maps?q=${cls.gLat},${cls.gLng}` : qrLink;
      const geo = !sc ? 'Missed: no scan' : cls.drift == null ? 'No GPS data' : cls.far ? `⚠ OVER ${REPORT_GEOFENCE_M} m` : `ON-SITE (${REPORT_GEOFENCE_M} m or less)`;
      return `<tr${bg ? ` data-bg="${bg}"` : ''}>
        <td style="${cellRow}font-size:11px;">${sc?.scan_time ? esc(localHM(env, new Date(sc.scan_time).getTime())) : '—'}</td>
        <td style="${cellRow}font-weight:700;">${esc(cp.name || cp.checkpoint_id)}</td>
        ${rcMark(m, bg)}
        <td style="${cellRow}font-family:monospace;font-size:11px;">${cp.lat ? `<a href="${qrLink}" target="_blank" style="color:#059669;text-decoration:none;">${Number(cp.lat).toFixed(5)}, ${Number(cp.lng).toFixed(5)} ↗</a>` : '—'}</td>
        <td style="${cellRow}font-family:monospace;font-size:11px;">${cls.gLat != null ? `<a href="${capLink}" target="_blank" style="color:#2563eb;text-decoration:none;">${Number(cls.gLat).toFixed(5)}, ${Number(cls.gLng).toFixed(5)} ↗</a>` : '—'}</td>
        <td style="${cellRow}font-weight:700;">${cls.drift != null ? cls.drift.toFixed(1) + ' m' : '—'}</td>
        <td style="${cellRow}font-weight:700;color:${!sc ? '#991b1b' : cls.far ? '#92400e' : '#166534'};">${esc(geo)}</td>
      </tr>`;
    };
    const rcLogHtml = `<h3 style="margin:0 0 8px;font-size:14px;color:#0f172a;">Checkpoint GPS Verification &amp; Geofence Log</h3>
          <table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:16px;">
            <thead><tr>${['Time', 'Checkpoint', 'Verified', 'Expected QR GPS', 'Guard capture GPS', 'Drift', 'Geofence'].map(rcTh).join('')}</tr></thead>
            <tbody>${[...rcScanned, ...rcMissed].map(rcLogRow).join('')}</tbody>
          </table>
          <p style="font-size:11px;color:#475569;margin:0 0 14px;">Verified = valid QR scan with the guard's GPS captured. Stops scanned more than ${REPORT_GEOFENCE_M} m from the QR point stay verified but are highlighted yellow. Stops with no scan are highlighted red.</p>`;
"""
between(B, "    const scanForCheckpoint = (id: any) => {", "    const subject = `[${plantName}] Route Completed:", ROUTE)
rep(B, """              <td style="padding:12px;background:#f0fdf4;border:1px solid #bbf7d0;text-align:center;width:25%;">
                <div style="font-size:10px;color:#166534;font-weight:700;text-transform:uppercase;">Route Status</div>
                <div style="font-size:16px;font-weight:800;color:#15803d;margin-top:2px;">COMPLETED</div>""",
"""              <td data-bg="${rcStatus.bg}" data-fg="${rcStatus.fg}" style="padding:12px;background:${rcStatus.bg};border:1px solid #e2e8f0;text-align:center;width:25%;">
                <div style="font-size:10px;color:${rcStatus.fg};font-weight:700;text-transform:uppercase;">Route Status</div>
                <div style="font-size:16px;font-weight:800;color:${rcStatus.fg};margin-top:2px;">${esc(rcStatus.label)}</div>""")
between(B, """          <h3 style="margin:0 0 8px;font-size:14px;color:#0f172a;">Checkpoint GPS Verification &amp; Geofence Log</h3>""", "\n          ${mapHtml}", "          ${rcDetailHtml}\n          ${rcLogHtml}")

# ---- Excel of the Route Completed report + other places that counted only is_verified ----
rep(B, "      const sc = scanForCheckpoint(cp.checkpoint_id);\n      const gLat = sc ? (sc.guard_lat", "      const rcRow = rcRows.find((x: any) => String(x.cp.checkpoint_id) === String(cp.checkpoint_id));\n      const sc = rcRow ? rcRow.sc : null;\n      const gLat = sc ? (sc.guard_lat")
rep(B, "        'Verified': sc?.is_verified === true ? 'Yes' : '',\n        'Not Verified': sc?.is_verified === true ? '' : 'Yes',", "        'Verified': rcRow?.cls.verified ? (rcRow.cls.far ? 'Yes (over 50 m)' : 'Yes') : '',\n        'Not Verified': rcRow?.cls.verified ? '' : 'Yes',")
rep(B, "    const verified = gScans.filter((s) => s.is_verified).length;", "    const verified = gScans.filter((s) => isReportScanVerified(s)).length;")
rep(B, "new Set(rScans.filter((s) => s.is_verified).map((s) => s.checkpoint_id)).size", "new Set(rScans.filter((s) => isReportScanVerified(s)).map((s) => s.checkpoint_id)).size")
rep(B, "const totalVerifiedScans = scansList.filter((s) => s.is_verified).length;", "const totalVerifiedScans = scansList.filter((s) => isReportScanVerified(s)).length;")
rep(B, "        'Verified': s.is_verified ? 'Yes' : 'No',", "        'Verified': isReportScanVerified(s) ? 'Yes' : 'No',")

# ---- daily report becomes the Daily Consolidated Report ----
rep(B, "    daily: 'Daily Consolidated Security & Patrol Digest',", "    daily: 'Daily Consolidated Report',")
rep(B, "const typesToCheck: ReportCategory[] = ['individual', 'incident', 'daily', 'shift']; // heaviest last", "const typesToCheck: ReportCategory[] = ['incident', 'daily', 'shift']; // heaviest last. 'individual' was merged into 'daily' (PHASE17_REPORTS)")

# ---- compliance bar + map colours in the PDF writer ----
rep(P, "type RCell = { lines: string[]; span: number; head: boolean; bg?: string; fg?: string; mark?: string; dot?: string };", "type RCell = { lines: string[]; span: number; head: boolean; bg?: string; fg?: string; mark?: string; dot?: string; bar?: number; barColor?: string };")
rep(P, "mark: attrOf(attrs, 'data-mark'), dot: attrOf(attrs, 'data-dot') };", "mark: attrOf(attrs, 'data-mark'), dot: attrOf(attrs, 'data-dot'), bar: attrOf(attrs, 'data-bar') != null ? Number(attrOf(attrs, 'data-bar')) : undefined, barColor: attrOf(attrs, 'data-barcolor') };")
rep(P, "const laid: { x: number; w: number; lines: string[]; bg?: string; fg?: string; mark?: string; dot?: string; inset: number }[] = [];", "const laid: { x: number; w: number; lines: string[]; bg?: string; fg?: string; mark?: string; dot?: string; bar?: number; barColor?: string; inset: number }[] = [];")
rep(P, "laid.push({ x, w, lines: lines.length ? lines : [''], bg: c.bg, fg: c.fg, mark: c.mark, dot: c.dot, inset });", "laid.push({ x, w, lines: lines.length ? lines : [''], bg: c.bg, fg: c.fg, mark: c.mark, dot: c.dot, bar: c.bar, barColor: c.barColor, inset });")
rep(P, "          if (c.mark === 'warn') text('!', bx + 13, by, 9, true, '0.850 0.467 0.024');", "          if (c.mark === 'warn') text('!', bx + 13, by, 9, true, '0.850 0.467 0.024');\n          if (c.bar != null && Number.isFinite(c.bar)) {\n            const bw = c.w - 8, pct = Math.max(0, Math.min(100, c.bar));\n            ops().push(`0.886 0.910 0.941 rg ${(c.x + 4).toFixed(1)} ${(top - h + 2).toFixed(1)} ${bw.toFixed(1)} 2.6 re f`);\n            if (pct > 0) ops().push(`${hexRgb(c.barColor) || '0.15 0.39 0.92'} rg ${(c.x + 4).toFixed(1)} ${(top - h + 2).toFixed(1)} ${(bw * pct / 100).toFixed(1)} 2.6 re f`);\n          }")
rep(P, "  capMarkers: { x: number; y: number; label: string; far: boolean }[];", "  capMarkers: { x: number; y: number; label: string; far: boolean; color?: string }[];\n  capLines?: { rgb: string; pts: { x: number; y: number }[] }[];")
rep(P, "      const [la, ln, dr, qi] = i.split(',');\n      return { lat: Number(la), lng: Number(ln), drift: dr != null ? Number(dr) : 0, qrIdx: qi != null ? Number(qi) : -1 };", "      const [la, ln, dr, qi, cl] = i.split(',');\n      return { lat: Number(la), lng: Number(ln), drift: dr != null ? Number(dr) : 0, qrIdx: qi != null ? Number(qi) : -1, color: /^[0-9a-f]{6}$/i.test(cl || '') ? '#' + cl : '' };")
rep(P, "      capMarkers: cap.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'Cap #' + (i + 1), far: p.drift > 50 })),", "      capLines: (() => { const g = new Map<string, { x: number; y: number }[]>(); cap.forEach((p) => { const k = p.color || '#2563eb'; g.set(k, [...(g.get(k) || []), { x: X(p.lng), y: Y(p.lat) }]); }); return [...g.entries()].map(([k, pts]) => ({ rgb: hexRgb(k) || '0.15 0.39 0.92', pts })); })(),\n      capMarkers: cap.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'Cap #' + (i + 1) + (cap.length > 1 && i === 0 ? ' START' : cap.length > 1 && i === cap.length - 1 ? ' END' : '') + (p.color && p.drift > 50 ? ' !' : ''), far: p.drift > 50, color: p.color || undefined })),")
rep(P, "      poly(mp.capLine, '0.15 0.39 0.92', false, 1.8);", "      if (mp.capLines && mp.capLines.length) { for (const g of mp.capLines) poly(g.pts, g.rgb, false, 1.8); } else poly(mp.capLine, '0.15 0.39 0.92', false, 1.8);")
rep(P, "        const col = m.far ? '0.86 0.15 0.15' : '0.15 0.39 0.92';", "        const col = (m.color && hexRgb(m.color)) || (m.far ? '0.86 0.15 0.15' : '0.15 0.39 0.92');")
rep(P, "        } else label(m.x, m.y - 22, 44, 15, m.label, col, 8);", "        } else label(m.x, m.y - 22, Math.max(44, m.label.length * 5.2 + 10), 15, m.label, col, 8);")

# ---- map colours: backend ----
rep(B, "  guardById: Map<string, any>,\n  apiOrigin = 'https://rakshak-api.spandangrasim.workers.dev'\n): string {\n  const qrPts: { lat: number; lng: number; id: string; name: string }[] = [];\n  const scanPts: { lat: number; lng: number; drift?: number; qrIdx: number }[] = [];",
       "  guardById: Map<string, any>,\n  apiOrigin = 'https://rakshak-api.spandangrasim.workers.dev',\n  guardOrder: string[] = []\n): string {\n  const qrPts: { lat: number; lng: number; id: string; name: string }[] = [];\n  const scanPts: { lat: number; lng: number; drift?: number; qrIdx: number; color: string }[] = [];")
rep(B, "        drift: sc.distance_meters != null ? Number(sc.distance_meters) : undefined,\n        qrIdx: matchedIdx,\n      });", "        drift: sc.distance_meters != null ? Number(sc.distance_meters) : undefined,\n        qrIdx: matchedIdx,\n        color: reportGuardColor(guardOrder, sc.guard_id),\n      });")
rep(B, "${Math.round(p.drift ?? 0)},${p.qrIdx}`).join(';');", "${Math.round(p.drift ?? 0)},${p.qrIdx},${p.color.replace('#', '')}`).join(';');")
rep(B, "      sections.push(buildSingleRouteSectionHtml(idx + 1, rName, rCps, rScans, cpById, guardById, apiOrigin));", "      sections.push(buildSingleRouteSectionHtml(idx + 1, rName, rCps, rScans, cpById, guardById, apiOrigin, reportGuardOrder(sessions, scans)));")
rep(B, "        const [latS, lngS, driftS, qrIdxS] = item.split(',');\n        return {\n          lat: Number(latS),\n          lng: Number(lngS),\n          drift: driftS != null ? Number(driftS) : 0,\n          qrIdx: qrIdxS != null ? Number(qrIdxS) : -1,\n        };", "        const [latS, lngS, driftS, qrIdxS, colS] = item.split(',');\n        return {\n          lat: Number(latS),\n          lng: Number(lngS),\n          drift: driftS != null ? Number(driftS) : 0,\n          qrIdx: qrIdxS != null ? Number(qrIdxS) : -1,\n          color: /^[0-9a-f]{6}$/i.test(colS || '') ? '#' + colS : '',\n        };")
rep(B, "    const far = p.drift > 50;\n    const fill = far ? '#dc2626' : '#2563eb';\n    return `<g transform=\"translate(${x},${y})\">\n      <rect x=\"-23\" y=\"-33\" width=\"46\" height=\"18\" rx=\"5\" fill=\"${fill}\" stroke=\"#ffffff\" stroke-width=\"2\"/>\n      <text y=\"-21\" text-anchor=\"middle\" fill=\"#ffffff\" font-family=\"Arial,sans-serif\" font-size=\"9\" font-weight=\"bold\">Cap #${idx + 1}</text>",
       "    const far = p.drift > 50;\n    const fill = p.color || (far ? '#dc2626' : '#2563eb');\n    const tag = capPts.length > 1 && idx === 0 ? ' START' : capPts.length > 1 && idx === capPts.length - 1 ? ' END' : '';\n    const labelTxt = `Cap #${idx + 1}${tag}${p.color && far ? ' !' : ''}`;\n    const lw = Math.max(46, labelTxt.length * 5.4 + 10);\n    return `<g transform=\"translate(${x},${y})\">\n      <rect x=\"${-lw / 2}\" y=\"-33\" width=\"${lw}\" height=\"18\" rx=\"5\" fill=\"${fill}\" stroke=\"${p.color && far ? '#f59e0b' : '#ffffff'}\" stroke-width=\"2\"/>\n      <text y=\"-21\" text-anchor=\"middle\" fill=\"#ffffff\" font-family=\"Arial,sans-serif\" font-size=\"9\" font-weight=\"bold\">${labelTxt}</text>")
rep(B, "    ${capPts.length > 1 ? `<polyline fill=\"none\" stroke=\"#2563eb\" stroke-width=\"2.5\" points=\"${capPolyline}\" />` : ''}", "    ${(() => { const g = new Map<string, string[]>(); capPts.forEach((p) => { const k = p.color || '#2563eb'; g.set(k, [...(g.get(k) || []), `${toX(p.lng)},${toY(p.lat)}`]); }); return [...g.entries()].filter(([, pts]) => pts.length > 1).map(([k, pts]) => `<polyline fill=\"none\" stroke=\"${k}\" stroke-width=\"2.5\" points=\"${pts.join(' ')}\" />`).join(''); })()}")

# ---- Daily Reports page ----
rep(F, """  {
    key: 'individual',
    title: 'Individual Guard Dossier Report',
    subtitle: 'All patrol runs, verified QR GPS coordinates, route map, and incidents for the selected guard.',
    frequency: 'Daily at the send time (previous 24 hours) or On-Demand',
    icon: Users,
  },
  {
    key: 'daily',
    title: 'Daily Consolidated Digest',
    subtitle: 'Complete 24-hour site overview with KPIs, route completion, GPS logs, and Excel workbook.',
    frequency: 'Once daily at the send time: covers the 24 hours before it',
    icon: Calendar,
  },""", """  {
    key: 'daily',
    title: 'Daily Consolidated Report',
    subtitle: 'Complete 24-hour site report: executive summary, route compliance and completion in one table (colour-coded, one colour per guard), route-wise scan tables with verified / not-verified marks, GPS maps, incidents, and an Excel workbook. Pick a guard below to get the same report for one guard.',
    frequency: 'Once daily at the send time: covers the 24 hours before it',
    badge: 'Replaces Individual Guard Dossier',
    icon: Calendar,
  },""")
rep(F, "  const activeRuleCount = Object.values(schedules).filter((r) => r?.enabled).length;", "  const activeRuleCount = REPORT_TYPES.filter((rt) => schedules[rt.key]?.enabled).length;")
rep(F, """                    <div className="mt-4 flex flex-col gap-3 border-t border-slate-100 pt-4 sm:flex-row sm:items-center">""", """                    {rt.key === 'daily' && (() => {
                      const old = String(schedules.individual?.emails || '').split(/[,;\\s]+/).map((e) => e.trim()).filter(Boolean);
                      const have = String(rule.emails || '').toLowerCase();
                      const missing = old.filter((e) => !have.includes(e.toLowerCase()));
                      if (missing.length === 0) return null;
                      return (
                        <div className="mt-4 rounded-xl border border-amber-200 bg-amber-50 p-3 text-xs text-amber-900">
                          <strong>The old Individual Guard Dossier Report is now part of this report.</strong>{' '}
                          Its saved recipients were not moved automatically: {missing.join(', ')}.
                          <button
                            type="button"
                            onClick={() => {
                              const merged = [...new Set([...String(rule.emails || '').split(/[,;\\s]+/).map((e) => e.trim()).filter(Boolean), ...missing])].join(', ');
                              updateSchedule('daily', { emails: merged });
                              updateSchedule('individual', { enabled: false });
                            }}
                            className="ml-2 rounded-lg border border-amber-300 bg-white px-2.5 py-1 font-bold text-amber-800 hover:bg-amber-100"
                          >
                            Add these recipients here
                          </button>
                          <span className="ml-2 opacity-80">Then press Save.</span>
                        </div>
                      );
                    })()}
                    <div className="mt-4 flex flex-col gap-3 border-t border-slate-100 pt-4 sm:flex-row sm:items-center">""")
for p in files: print("  [ok]   %s" % p)
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    for p in (B, P, F): open(os.path.join(bk, os.path.basename(p)), "w").write(open(p).read())
    for p, c in files.items(): open(p, "w").write(c)
PY
if [ "$MODE" = "--apply" ]; then cat <<X

Done. Check and push to dev:
    (cd backend && npx tsc --noEmit) && (cd frontend && npx tsc --noEmit) && echo TSC_OK
    git add -A backend/src frontend/src phase17_reports.sh
    git commit -m "feat(reports): Daily Consolidated Report, merged compliance table, route-wise scan tables, verified/over-50m marks, colours"
    git push origin HEAD:dev
X
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
