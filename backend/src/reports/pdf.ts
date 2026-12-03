// PHASE14_REPORT_PDF: turns the report HTML we generate (headings, paragraphs, tables) into a plain PDF.
// No dependencies, works inside a Cloudflare Worker. Fonts: built-in Helvetica (Latin text; other scripts print as "?").

type Block =
  | { kind: 'h1' | 'h2' | 'h3'; text: string }
  | { kind: 'p'; text: string }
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
  const re = /<(\/?)(table|tr|th|td|h1|h2|h3|h4|p|li|br|div|thead|tbody)\b([^>]*)>/gi;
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
    else if (tag === 'p' || tag === 'li' || tag === 'div' || tag === 'br') { flushText(); }
  }
  buf += src.slice(last); flushText();
  return blocks;
}

// ---- Helvetica metrics (units per 1000) for chars 32..126
const W = [278,278,355,556,556,889,667,191,333,333,389,584,278,333,278,278,556,556,556,556,556,556,556,556,556,556,278,278,584,584,584,556,1015,667,667,722,722,667,611,778,722,278,500,667,556,833,722,778,667,778,722,667,611,722,667,944,667,667,611,278,278,278,469,556,333,556,556,500,556,556,278,556,556,222,222,500,222,833,556,556,556,556,333,500,278,556,500,722,500,500,500,334,260,334,584];
const WIN: Record<number, number> = { 0x2013: 0x96, 0x2014: 0x97, 0x2018: 0x91, 0x2019: 0x92, 0x201c: 0x93, 0x201d: 0x94, 0x2026: 0x85, 0x2022: 0x95, 0x20ac: 0x80 };
function toWin(s: string): string {
  let o = '';
  for (const ch of s) {
    const c = ch.codePointAt(0)!;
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

export function reportHtmlToPdfBase64(html: string, footerText = 'Rakshak'): string {
  const blocks = parseReportHtml(html);
  const PW = 595, PH = 842, M = 40, CWID = PW - 2 * M;
  const pages: string[][] = [[]];
  let y = PH - M;
  const ops = () => pages[pages.length - 1];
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
  objs[1] = '<< /Type /Catalog /Pages 2 0 R >>';
  objs[3] = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>';
  objs[4] = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>';
  let next = 5;
  for (const p of pages) {
    const stream = p.join('\n'); const cid = next++, pid = next++;
    objs[cid] = `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`;
    objs[pid] = `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${PW} ${PH}] /Resources << /Font << /F1 3 0 R /F2 4 0 R >> >> /Contents ${cid} 0 R >>`;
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
