#!/usr/bin/env bash
# phase14_step1b_pdf_map.sh   (run AFTER phase14_step1_report_pdf.sh)
# The patrol route map now appears inside the report PDF (map tiles, expected QR points with their 50 m ring, guard capture points,
# drift lines and labels) - same picture as the HTML e-mail. Also: the map-title emoji and the arrow signs no longer print as "?".
# Backend only, no SQL. Replaces backend/src/reports/pdf.ts and changes 3 lines in index.ts.
#   bash phase14_step1b_pdf_map.sh            # dry run
#   bash phase14_step1b_pdf_map.sh --apply
#   bash phase14_step1b_pdf_map.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase14_step1b"; B="backend/src/index.ts"; P="backend/src/reports/pdf.ts"
[ -f "$B" ] && [ -f "$P" ] || { echo "Run this from the repo root, after phase14_step1_report_pdf.sh."; exit 1; }
if [ "$MODE" = "--undo" ]; then [ -f "$BK/index.ts" ] || { echo "No backup."; exit 1; }; cp "$BK/index.ts" "$B"; cp "$BK/pdf.ts" "$P"; echo "  restored 2 files"; exit 0; fi
python3 - "$MODE" "$BK" "$B" "$P" <<'PY'
import sys, os
mode, bk, B, P = sys.argv[1:5]
PDF_SRC = r'''// PHASE14_REPORT_PDF: turns the report HTML we generate (headings, paragraphs, tables) into a plain PDF.
// No dependencies, works inside a Cloudflare Worker. Fonts: built-in Helvetica (Latin text; other scripts print as "?").

type Block =
  | { kind: 'h1' | 'h2' | 'h3'; text: string }
  | { kind: 'p'; text: string }
  | { kind: 'img'; src: string }
  | { kind: 'table'; rows: { cells: { lines: string[]; span: number; head: boolean }[] }[] };

const ENT: Record<string, string> = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', middot: '·', ndash: '–', mdash: '—', rsquo: '’', lsquo: '‘', ldquo: '“', rdquo: '”', hellip: '…', bull: '•' };
function decode(s: string): string {
  return s.replace(/&(#x?[0-9a-f]+|[a-z]+);/gi, (m, g: string) => {
    if (g[0] === '#') {
      const n = g[1].toLowerCase() === 'x' ? parseInt(g.slice(2), 16) : parseInt(g.slice(1), 10);
      return Number.isFinite(n) ? String.fromCodePoint(n) : m;
    }
    return ENT[g.toLowerCase()] ?? m;
  });
}
const clean = (s: string) => decode(s.replace(/<[^>]*>/g, ' ')).replace(/\s+/g, ' ').trim();

export function parseReportHtml(html: string): Block[] {
  const src = html.replace(/<!--[\s\S]*?-->/g, '').replace(/<(script|style|head)[\s\S]*?<\/\1>/gi, '');
  const blocks: Block[] = [];
  const re = /<(\/?)(table|tr|th|td|h1|h2|h3|h4|p|li|br|div|thead|tbody|img)\b([^>]*)>/gi;
  let tableDepth = 0;
  let rows: { cells: { lines: string[]; span: number; head: boolean }[] }[] = [];
  let row: { cells: { lines: string[]; span: number; head: boolean }[] } | null = null;
  let cell: { lines: string[]; span: number; head: boolean } | null = null;
  let buf = '';
  let heading: 'h1' | 'h2' | 'h3' | null = null;
  const flushText = () => {
    const t = clean(buf); buf = '';
    if (!t) return;
    if (cell) cell.lines.push(t);
    else if (tableDepth === 0) blocks.push(heading ? { kind: heading, text: t } : { kind: 'p', text: t });
  };
  const closeCell = () => { flushText(); if (cell && row) row.cells.push(cell); cell = null; };
  const closeRow = () => { closeCell(); if (row && row.cells.length) rows.push(row); row = null; };
  let last = 0, m: RegExpExecArray | null;
  while ((m = re.exec(src))) {
    buf += src.slice(last, m.index); last = m.index + m[0].length;
    const close = m[1] === '/', tag = m[2].toLowerCase(), attrs = m[3] || '';
    if (tag === 'table') {
      if (!close) { if (tableDepth === 0) { flushText(); rows = []; } tableDepth++; }
      else if (tableDepth > 0) { closeRow(); tableDepth--; if (tableDepth === 0 && rows.length) { blocks.push({ kind: 'table', rows }); rows = []; } }
    } else if (tag === 'tr') { if (tableDepth > 0) { closeRow(); if (!close) row = { cells: [] }; } }
    else if (tag === 'td' || tag === 'th') {
      if (tableDepth > 0) {
        closeCell();
        if (!close) { if (!row) row = { cells: [] }; const sp = /colspan\s*=\s*"?(\d+)/i.exec(attrs); cell = { lines: [], span: sp ? Math.max(1, Math.min(12, +sp[1])) : 1, head: tag === 'th' }; }
      }
    } else if (/^h[1-4]$/.test(tag)) { flushText(); heading = close ? null : ((tag === 'h1' ? 'h1' : tag === 'h2' ? 'h2' : 'h3') as any); }
    else if (tag === 'img') {
      if (!close && tableDepth === 0) { flushText(); const sm = /src\s*=\s*"([^"]*)"/i.exec(attrs); if (sm) blocks.push({ kind: 'img', src: decode(sm[1]) }); }
    }
    else if (tag === 'p' || tag === 'li' || tag === 'div' || tag === 'br') { flushText(); }
  }
  buf += src.slice(last); flushText();
  return blocks;
}


// ---- patrol route map (same picture the HTML mail shows, drawn natively so the PDF has it too)
export interface PdfMap {
  w: number; h: number;
  tiles: { x: number; y: number; jpeg: Uint8Array }[];
  rings: { x: number; y: number; r: number }[];
  qrLine: { x: number; y: number }[]; capLine: { x: number; y: number }[];
  drifts: { x1: number; y1: number; x2: number; y2: number; label: string }[];
  qrMarkers: { x: number; y: number; label: string }[];
  capMarkers: { x: number; y: number; label: string; far: boolean }[];
}

export async function loadRouteMapSpec(src: string): Promise<PdfMap | null> {
  try {
    const u = new URL(src);
    const parse = (raw: string | null) => String(raw || '').split(';').map((i) => i.trim()).filter(Boolean).map((i) => {
      const [la, ln, dr, qi] = i.split(',');
      return { lat: Number(la), lng: Number(ln), drift: dr != null ? Number(dr) : 0, qrIdx: qi != null ? Number(qi) : -1 };
    }).filter((p) => Number.isFinite(p.lat) && Number.isFinite(p.lng) && p.lat !== 0 && p.lng !== 0);
    const qr = parse(u.searchParams.get('qr')), cap = parse(u.searchParams.get('cap'));
    const all = [...qr, ...cap];
    if (all.length === 0) return null;
    const W = 660, H = 300;
    const cLat = all.reduce((a, p) => a + p.lat, 0) / all.length, cLng = all.reduce((a, p) => a + p.lng, 0) / all.length;
    const zoom = Number(u.searchParams.get('z') || 17), n = Math.pow(2, zoom);
    const wx = (lng: number) => ((lng + 180) / 360) * n * 256;
    const wy = (lat: number) => { const r = (lat * Math.PI) / 180; return ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2) * n * 256; };
    const tlx = wx(cLng) - W / 2, tly = wy(cLat) - H / 2;
    const X = (lng: number) => Math.round(wx(lng) - tlx), Y = (lat: number) => Math.round(wy(lat) - tly);
    const tiles: PdfMap['tiles'] = [];
    const jobs: Promise<void>[] = [];
    for (let tx = Math.floor(tlx / 256); tx <= Math.floor((tlx + W) / 256); tx++) {
      for (let ty = Math.floor(tly / 256); ty <= Math.floor((tly + H) / 256); ty++) {
        const dx = Math.round(tx * 256 - tlx), dy = Math.round(ty * 256 - tly);
        jobs.push(fetch(`https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/${zoom}/${ty}/${tx}`)
          .then(async (r) => { if (!r.ok) return; const b = new Uint8Array(await r.arrayBuffer()); if (b[0] === 0xff && b[1] === 0xd8) tiles.push({ x: dx, y: dy, jpeg: b }); })
          .catch(() => {}));
      }
    }
    await Promise.all(jobs);
    const ringR = Math.max(16, Math.round(50 * (256 / ((40075016.686 * Math.cos((cLat * Math.PI) / 180)) / n))));
    const drifts: PdfMap['drifts'] = [];
    cap.forEach((c, i) => {
      const t = c.qrIdx >= 0 && c.qrIdx < qr.length ? c.qrIdx : i < qr.length ? i : -1;
      if (t < 0) return;
      const d = Math.round(c.drift);
      drifts.push({ x1: X(qr[t].lng), y1: Y(qr[t].lat), x2: X(c.lng), y2: Y(c.lat), label: d >= 1000 ? (d / 1000).toFixed(1) + 'km' : d + 'm' });
    });
    return {
      w: W, h: H, tiles,
      rings: qr.map((p) => ({ x: X(p.lng), y: Y(p.lat), r: ringR })),
      qrLine: qr.map((p) => ({ x: X(p.lng), y: Y(p.lat) })), capLine: cap.map((p) => ({ x: X(p.lng), y: Y(p.lat) })),
      drifts,
      qrMarkers: qr.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'QR #' + (i + 1) })),
      capMarkers: cap.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'Cap #' + (i + 1), far: p.drift > 50 })),
    };
  } catch { return null; }
}

/** Finds every route-map picture in the report HTML and loads it (max 3), keyed by the same src the parser returns. */
export async function collectReportMaps(html: string): Promise<Record<string, PdfMap>> {
  const out: Record<string, PdfMap> = {};
  const re = /<img\b[^>]*\bsrc\s*=\s*"([^"]*route-map\.svg[^"]*)"/gi;
  let m: RegExpExecArray | null, n = 0;
  while ((m = re.exec(html)) && n < 3) {
    const src = decode(m[1]);
    if (out[src]) continue;
    const spec = await loadRouteMapSpec(src);
    if (spec) { out[src] = spec; n++; }
  }
  return out;
}

// ---- Helvetica metrics (units per 1000) for chars 32..126
const W = [278,278,355,556,556,889,667,191,333,333,389,584,278,333,278,278,556,556,556,556,556,556,556,556,556,556,278,278,584,584,584,556,1015,667,667,722,722,667,611,778,722,278,500,667,556,833,722,778,667,778,722,667,611,722,667,944,667,667,611,278,278,278,469,556,333,556,556,500,556,556,278,556,556,222,222,500,222,833,556,556,556,556,333,500,278,556,500,722,500,500,500,334,260,334,584];
const WIN: Record<number, number> = { 0x2013: 0x96, 0x2014: 0x97, 0x2018: 0x91, 0x2019: 0x92, 0x201c: 0x93, 0x201d: 0x94, 0x2026: 0x85, 0x2022: 0x95, 0x20ac: 0x80 };
function toWin(s: string): string {
  let o = '';
  for (const ch of s) {
    const c = ch.codePointAt(0)!;
    if (c >= 0x1f000 || c === 0xfe0f || c === 0x200d || c === 0x2197 || (c >= 0x2190 && c <= 0x21ff) || (c >= 0x2600 && c <= 0x27bf)) continue;
    if (c === 9 || c === 10 || c === 13) o += ' ';
    else if (c >= 32 && c < 127) o += ch;
    else if (c >= 0xa0 && c <= 0xff) o += String.fromCharCode(c);
    else if (WIN[c]) o += String.fromCharCode(WIN[c]);
    else o += '?';
  }
  return o;
}
const cw = (c: string, bold: boolean) => { const k = c.charCodeAt(0); const w = k >= 32 && k <= 126 ? W[k - 32] : 556; return bold ? w * 1.04 : w; };
const tw = (s: string, size: number, bold: boolean) => { let t = 0; for (const c of s) t += cw(c, bold); return (t * size) / 1000; };
function wrap(s: string, width: number, size: number, bold: boolean): string[] {
  const out: string[] = []; let line = '';
  for (const word of s.split(' ')) {
    let w = word;
    while (tw(w, size, bold) > width && w.length > 1) { // very long word: hard split
      let n = w.length; while (n > 1 && tw(w.slice(0, n), size, bold) > width) n--;
      if (line) { out.push(line); line = ''; }
      out.push(w.slice(0, n)); w = w.slice(n);
    }
    const trial = line ? line + ' ' + w : w;
    if (line && tw(trial, size, bold) > width) { out.push(line); line = w; } else line = trial;
  }
  if (line) out.push(line);
  return out.length ? out : [''];
}
const esc = (s: string) => s.replace(/\\/g, '\\\\').replace(/\(/g, '\\(').replace(/\)/g, '\\)');

export function reportHtmlToPdfBase64(html: string, footerText = 'Rakshak', maps: Record<string, PdfMap> = {}): string {
  const blocks = parseReportHtml(html);
  const PW = 595, PH = 842, M = 40, CWID = PW - 2 * M;
  const pages: string[][] = [[]];
  let y = PH - M;
  const ops = () => pages[pages.length - 1];
  const images: Uint8Array[] = []; // JPEG map tiles (XObjects /Im1..), shared by all pages
  const newPage = () => { pages.push([]); y = PH - M; };
  const need = (h: number) => { if (y - h < M + 14) { newPage(); return true; } return false; };
  const text = (s: string, x: number, yy: number, size: number, bold: boolean, gray = 0.1) =>
    ops().push(`BT /${bold ? 'F2' : 'F1'} ${size} Tf ${gray} g ${x.toFixed(1)} ${yy.toFixed(1)} Td (${esc(toWin(s))}) Tj ET`);
  const rect = (x: number, yy: number, w: number, h: number, fill?: number, stroke?: number) => {
    if (fill !== undefined) ops().push(`${fill} g ${x.toFixed(1)} ${yy.toFixed(1)} ${w.toFixed(1)} ${h.toFixed(1)} re f`);
    if (stroke !== undefined) ops().push(`${stroke} G 0.5 w ${x.toFixed(1)} ${yy.toFixed(1)} ${w.toFixed(1)} ${h.toFixed(1)} re S`);
  };

  for (const b of blocks) {
    if (b.kind === 'h1' || b.kind === 'h2') {
      const size = b.kind === 'h1' ? 17 : 15;
      const lines = wrap(b.text, CWID, size, true); need(lines.length * (size + 4) + 8);
      for (const l of lines) { y -= size + 2; text(l, M, y, size, true, 0.05); y -= 2; }
      y -= 4;
    } else if (b.kind === 'h3') {
      const lines = wrap(b.text, CWID, 11, true); need(lines.length * 15 + 16); y -= 8;
      for (const l of lines) { y -= 13; text(l, M, y, 11, true, 0.1); }
      y -= 4;
    } else if (b.kind === 'p') {
      const lines = wrap(b.text, CWID, 9, false);
      for (const l of lines) { need(13); y -= 12; text(l, M, y, 9, false, 0.3); }
      y -= 4;
    } else if (b.kind === 'img') {
      const mp = maps[b.src];
      if (!mp) continue;
      const sc = Math.min(1, CWID / mp.w), hh = mp.h * sc;
      need(hh + 10);
      const x0 = M, yb = y - hh;
      const px = (v: number) => (x0 + v * sc).toFixed(2), py = (v: number) => (yb + (mp.h - v) * sc).toFixed(2);
      const o = ops();
      const circle = (cx: number, cy: number, rr: number) => {
        const k = rr * 0.5523, f = (v: number) => v.toFixed(2);
        return `${f(cx + rr)} ${f(cy)} m ${f(cx + rr)} ${f(cy + k)} ${f(cx + k)} ${f(cy + rr)} ${f(cx)} ${f(cy + rr)} c ${f(cx - k)} ${f(cy + rr)} ${f(cx - rr)} ${f(cy + k)} ${f(cx - rr)} ${f(cy)} c ${f(cx - rr)} ${f(cy - k)} ${f(cx - k)} ${f(cy - rr)} ${f(cx)} ${f(cy - rr)} c ${f(cx + k)} ${f(cy - rr)} ${f(cx + rr)} ${f(cy - k)} ${f(cx + rr)} ${f(cy)} c`;
      };
      o.push(`q 0.945 g ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re f ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re W n`);
      for (const t of mp.tiles) {
        images.push(t.jpeg);
        o.push(`q ${(256 * sc).toFixed(3)} 0 0 ${(256 * sc).toFixed(3)} ${px(t.x)} ${py(t.y + 256)} cm /Im${images.length} Do Q`);
      }
      for (const r of mp.rings) o.push(`0.02 0.59 0.41 RG 1.2 w [4 3] 0 d ${circle(x0 + r.x * sc, yb + (mp.h - r.y) * sc, r.r * sc)} S [] 0 d`);
      const poly = (pts: { x: number; y: number }[], rgb: string, dash: boolean, w: number) => {
        if (pts.length < 2) return;
        o.push(`${rgb} RG ${w} w ${dash ? '[6 4] 0 d' : '[] 0 d'} ${px(pts[0].x)} ${py(pts[0].y)} m ` + pts.slice(1).map((p) => `${px(p.x)} ${py(p.y)} l`).join(' ') + ' S [] 0 d');
      };
      poly(mp.qrLine, '0.02 0.59 0.41', true, 1.6);
      poly(mp.capLine, '0.15 0.39 0.92', false, 1.6);
      for (const d of mp.drifts) poly([{ x: d.x1, y: d.y1 }, { x: d.x2, y: d.y2 }], '0.86 0.15 0.15', true, 1.4);
      const label = (cx: number, cy: number, w: number, h: number, txt: string, rgb: string, fs: number) => {
        const bx = x0 + (cx - w / 2) * sc, by = yb + (mp.h - cy - h / 2) * sc;
        o.push(`${rgb} rg 1 G 0.8 w ${bx.toFixed(2)} ${by.toFixed(2)} ${(w * sc).toFixed(2)} ${(h * sc).toFixed(2)} re B`);
        const twd = tw(toWin(txt), fs * sc, true);
        o.push(`BT /F2 ${(fs * sc).toFixed(2)} Tf 1 g ${(bx + (w * sc - twd) / 2).toFixed(2)} ${(by + (h * sc) / 2 - fs * sc * 0.35).toFixed(2)} Td (${esc(toWin(txt))}) Tj ET`);
      };
      for (const d of mp.drifts) label((d.x1 + d.x2) / 2, (d.y1 + d.y2) / 2 + 14, Math.max(34, d.label.length * 6.5 + 10), 14, d.label, '0.57 0.25 0.05', 8.5);
      for (const m of mp.qrMarkers) label(m.x, m.y, 44, 18, m.label, '0.02 0.59 0.41', 8.5);
      for (const m of mp.capMarkers) {
        const col = m.far ? '0.86 0.15 0.15' : '0.15 0.39 0.92';
        label(m.x, m.y - 24, 46, 16, m.label, col, 8.5);
        o.push(`${col} rg 1 G 0.8 w ${circle(x0 + m.x * sc, yb + (mp.h - m.y) * sc, 4 * sc)} B`);
      }
      o.push('Q');
      o.push(`0.7 G 0.5 w ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re S`);
      y = yb - 10;
    } else {
      const tb = b as Extract<Block, { kind: 'table' }>;
      const ncol = Math.max(1, ...tb.rows.map((r) => r.cells.reduce((a, c) => a + c.span, 0)));
      // column widths follow the longest content in each column (min share keeps narrow columns readable)
      const need_w = new Array(ncol).fill(0);
      for (const r of tb.rows) { let ci = 0; for (const c of r.cells) { if (c.span === 1) { const L = Math.max(0, ...c.lines.map((l) => Math.min(l.length, 40))); need_w[ci] = Math.max(need_w[ci], L); } ci += c.span; } }
      const weights = need_w.map((n) => Math.max(6, n));
      const tot = weights.reduce((a, c) => a + c, 0);
      const colW = weights.map((w) => (w / tot) * CWID);
      const header = tb.rows[0] && tb.rows[0].cells.every((c) => c.head) ? tb.rows[0] : null;
      const drawRow = (r: typeof tb.rows[number], isHead: boolean) => {
        let ci = 0; const laid: { x: number; w: number; lines: string[] }[] = []; let x = M;
        for (const c of r.cells) {
          const w = colW.slice(ci, ci + c.span).reduce((a, v) => a + v, 0);
          const size = isHead || c.head ? 8 : 8.5;
          const lines = c.lines.flatMap((l) => wrap(l, w - 8, size, isHead || c.head));
          laid.push({ x, w, lines: lines.length ? lines : [''] }); x += w; ci += c.span;
        }
        const h = Math.max(...laid.map((c) => c.lines.length)) * 10.5 + 7;
        if (need(h) && header && !isHead) drawRow(header, true);
        const top = y; const fill = isHead || r.cells.every((c) => c.head) ? 0.94 : undefined;
        for (const c of laid) {
          rect(c.x, top - h, c.w, h, fill, 0.8);
          c.lines.forEach((l, i) => text(l, c.x + 4, top - 10 - i * 10.5, isHead || r.cells.every((cc) => cc.head) ? 8 : 8.5, isHead || r.cells.every((cc) => cc.head), 0.1));
        }
        y = top - h;
      };
      for (const r of tb.rows) drawRow(r, false);
      y -= 10;
    }
  }
  // footers
  const n = pages.length;
  pages.forEach((p, i) => p.push(`BT /F1 7.5 Tf 0.5 g ${M} 24 Td (${esc(toWin(`${footerText}  -  Page ${i + 1} of ${n}`))}) Tj ET`));

  // assemble PDF (latin1 string so offsets == byte counts)
  const objs: string[] = [];
  const pageIds: number[] = [];
  const bin = (u: Uint8Array) => { let t = ''; for (let i = 0; i < u.length; i += 8192) t += String.fromCharCode(...u.subarray(i, i + 8192)); return t; };
  const jpegInfo = (j: Uint8Array) => {
    for (let p = 2; p + 10 < j.length;) {
      if (j[p] !== 0xff) { p++; continue; }
      const mk = j[p + 1];
      if (mk >= 0xc0 && mk <= 0xc3) return { h: (j[p + 5] << 8) | j[p + 6], w: (j[p + 7] << 8) | j[p + 8], c: j[p + 9] };
      p += 2 + ((j[p + 2] << 8) | j[p + 3]);
    }
    return { w: 256, h: 256, c: 3 };
  };
  objs[1] = '<< /Type /Catalog /Pages 2 0 R >>';
  objs[3] = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>';
  objs[4] = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>';
  const imgBase = 5;
  images.forEach((j, i) => {
    const info = jpegInfo(j); // JPEG tiles go in untouched (DCTDecode)
    objs[imgBase + i] = `<< /Type /XObject /Subtype /Image /Width ${info.w} /Height ${info.h} /ColorSpace ${info.c === 1 ? '/DeviceGray' : '/DeviceRGB'} /BitsPerComponent 8 /Filter /DCTDecode /Length ${j.length} >>\nstream\n${bin(j)}\nendstream`;
  });
  const xobj = images.length ? ` /XObject << ${images.map((_, i) => `/Im${i + 1} ${imgBase + i} 0 R`).join(' ')} >>` : '';
  let next = imgBase + images.length;
  for (const p of pages) {
    const stream = p.join('\n'); const cid = next++, pid = next++;
    objs[cid] = `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`;
    objs[pid] = `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${PW} ${PH}] /Resources << /Font << /F1 3 0 R /F2 4 0 R >>${xobj} >> /Contents ${cid} 0 R >>`;
    pageIds.push(pid);
  }
  objs[2] = `<< /Type /Pages /Kids [${pageIds.map((i) => i + ' 0 R').join(' ')}] /Count ${pageIds.length} >>`;
  let out = '%PDF-1.4\n'; const off: number[] = [];
  for (let i = 1; i < objs.length; i++) { off[i] = out.length; out += `${i} 0 obj\n${objs[i]}\nendobj\n`; }
  const xr = out.length;
  out += `xref\n0 ${objs.length}\n0000000000 65535 f \n` + off.slice(1).map((o) => String(o).padStart(10, '0') + ' 00000 n \n').join('');
  out += `trailer\n<< /Size ${objs.length} /Root 1 0 R >>\nstartxref\n${xr}\n%%EOF`;
  return btoa(out);
}

/** The short text that goes in the e-mail itself: the report title, its sub-line and the headline numbers. */
export function reportMailSummary(html: string): { title: string; sub: string; kpis: string[] } {
  const blocks = parseReportHtml(html);
  const ti = blocks.findIndex((b) => b.kind === 'h1' || b.kind === 'h2');
  const title = ti >= 0 ? (blocks[ti] as any).text : '';
  const sub = (blocks.slice(ti + 1).find((b) => b.kind === 'p') as any)?.text || '';
  const kpis: string[] = [];
  const t = blocks.find((b) => b.kind === 'table' && (b as any).rows.length === 1 && (b as any).rows[0].cells.length >= 2 && (b as any).rows[0].cells.length <= 8 && (b as any).rows[0].cells.every((c: any) => !c.head && c.lines.length >= 2 && c.lines.length <= 3)) as any;
  if (t) for (const c of t.rows[0].cells) {
    const num = c.lines.find((l: string) => /^[\d\s\/.,%-]+$/.test(l));
    const label = c.lines.find((l: string) => l !== num);
    if (num && label) kpis.push(`${label}: ${num}`);
  }
  return { title, sub, kpis };
}
'''
s = open(B).read()
if "collectReportMaps" in s: print("  [skip] already done"); sys.exit(0)
def rep(old, new):
    global s
    if s.count(old) != 1: print("  [STOP] found %d match(es) for: %s\n  Nothing changed." % (s.count(old), old[:80])); sys.exit(2)
    s = s.replace(old, new)
rep("import { reportHtmlToPdfBase64, reportMailSummary } from './reports/pdf'", "import { reportHtmlToPdfBase64, reportMailSummary, collectReportMaps } from './reports/pdf'")
rep("    const sum = reportMailSummary(html);\n", "    const sum = reportMailSummary(html);\n    const maps = await collectReportMaps(html); // the patrol route map picture, drawn into the PDF\n")
rep("contentBase64: reportHtmlToPdfBase64(html, 'Rakshak Security Patrol'),", "contentBase64: reportHtmlToPdfBase64(html, 'Rakshak Security Patrol', maps),")
print("  [ok]   %s\n  [ok]   %s (replaced)" % (B, P))
if mode == "--apply":
    os.makedirs(bk, exist_ok=True)
    open(os.path.join(bk, "index.ts"), "w").write(open(B).read()); open(os.path.join(bk, "pdf.ts"), "w").write(open(P).read())
    open(B, "w").write(s); open(P, "w").write(PDF_SRC)
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. Check and push:
    (cd backend && npx tsc --noEmit)
    git add -A backend/src phase14_step1b_pdf_map.sh
    git commit -m "feat(reports): patrol route map is drawn into the report PDF"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
