// PHASE16_REPORT_PDF: Executive PDF generator with Top-Left Client Logo, Bottom-Left Spandan Logo,
// Route-Separated GPS Maps, and Embedded Guard Selfie + Location Proof Thumbnails.

type Block =
  | { kind: 'h1' | 'h2' | 'h3'; text: string }
  | { kind: 'p'; text: string }
  | { kind: 'img'; src: string; alt?: string }
  | { kind: 'photo_grid'; items: { label: string; time: string; drift: string; selfie: string; location: string }[] }
  | { kind: 'table'; rows: { cells: { lines: string[]; span: number; head: boolean }[] }[] };

const ENT: Record<string, string> = {
  amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ',
  middot: '·', ndash: '–', mdash: '—', rsquo: '’', lsquo: '‘',
  ldquo: '“', rdquo: '”', hellip: '…', bull: '•'
};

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

  // Extract structured photo grids injected per route
  const photoBlockRe = /<div\b[^>]*data-pdf-photos="([^"]*)"[^>]*><\/div>/gi;
  const processedHtml = src.replace(photoBlockRe, (_full, encoded) => {
    return `<pdf-photos data="${encoded}"></pdf-photos>`;
  });

  const re = /<(\/?)(table|tr|th|td|h1|h2|h3|h4|p|li|br|div|thead|tbody|img|pdf-photos)\b([^>]*)>/gi;
  let tableDepth = 0;
  let rows: { cells: { lines: string[]; span: number; head: boolean }[] }[] = [];
  let row: { cells: { lines: string[]; span: number; head: boolean }[] } | null = null;
  let cell: { lines: string[]; span: number; head: boolean } | null = null;
  let buf = '';
  let heading: 'h1' | 'h2' | 'h3' | null = null;

  const flushText = () => {
    const t = clean(buf);
    buf = '';
    if (!t) return;
    if (cell) cell.lines.push(t);
    else if (tableDepth === 0) blocks.push(heading ? { kind: heading, text: t } : { kind: 'p', text: t });
  };
  const closeCell = () => { flushText(); if (cell && row) row.cells.push(cell); cell = null; };
  const closeRow = () => { closeCell(); if (row && row.cells.length) rows.push(row); row = null; };

  let last = 0, m: RegExpExecArray | null;
  while ((m = re.exec(processedHtml))) {
    buf += processedHtml.slice(last, m.index);
    last = m.index + m[0].length;
    const close = m[1] === '/', tag = m[2].toLowerCase(), attrs = m[3] || '';

    if (tag === 'table') {
      if (!close) { if (tableDepth === 0) { flushText(); rows = []; } tableDepth++; }
      else if (tableDepth > 0) {
        closeRow(); tableDepth--;
        if (tableDepth === 0 && rows.length) { blocks.push({ kind: 'table', rows }); rows = []; }
      }
    } else if (tag === 'tr') {
      if (tableDepth > 0) { closeRow(); if (!close) row = { cells: [] }; }
    } else if (tag === 'td' || tag === 'th') {
      if (tableDepth > 0) {
        closeCell();
        if (!close) {
          if (!row) row = { cells: [] };
          const sp = /colspan\s*=\s*"?(\d+)/i.exec(attrs);
          cell = { lines: [], span: sp ? Math.max(1, Math.min(12, +sp[1])) : 1, head: tag === 'th' };
        }
      }
    } else if (/^h[1-4]$/.test(tag)) {
      flushText();
      heading = close ? null : ((tag === 'h1' ? 'h1' : tag === 'h2' ? 'h2' : 'h3') as any);
    } else if (tag === 'img') {
      if (!close && tableDepth === 0) {
        flushText();
        const sm = /src\s*=\s*"([^"]*)"/i.exec(attrs);
        const am = /alt\s*=\s*"([^"]*)"/i.exec(attrs);
        if (sm) blocks.push({ kind: 'img', src: decode(sm[1]), alt: am ? decode(am[1]) : '' });
      }
    } else if (tag === 'pdf-photos') {
      if (!close && tableDepth === 0) {
        flushText();
        const dm = /data\s*=\s*"([^"]*)"/i.exec(attrs);
        if (dm) {
          try {
            const parsed = JSON.parse(decode(dm[1]));
            if (Array.isArray(parsed) && parsed.length) blocks.push({ kind: 'photo_grid', items: parsed });
          } catch {}
        }
      }
    } else if (tag === 'p' || tag === 'li' || tag === 'div' || tag === 'br') {
      flushText();
    }
  }
  buf += processedHtml.slice(last);
  flushText();
  return blocks;
}

export interface PdfMap {
  w: number; h: number;
  tiles: { x: number; y: number; jpeg: Uint8Array }[];
  rings: { x: number; y: number; r: number }[];
  qrLine: { x: number; y: number }[];
  capLine: { x: number; y: number }[];
  drifts: { x1: number; y1: number; x2: number; y2: number; label: string }[];
  qrMarkers: { x: number; y: number; label: string }[];
  capMarkers: { x: number; y: number; label: string; far: boolean }[];
}

export interface PdfBrandingAssets {
  clientLogoJpeg?: Uint8Array | null;   // Top-Left (Grasim Logo)
  spandanLogoJpeg?: Uint8Array | null;  // Bottom-Left (Spandan IT Logo)
  photosByUrl?: Record<string, Uint8Array>; // Guard Selfies & Location Proofs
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

    const W = 660, H = 260;
    const cLat = all.reduce((a, p) => a + p.lat, 0) / all.length;
    const cLng = all.reduce((a, p) => a + p.lng, 0) / all.length;
    const zoom = Number(u.searchParams.get('z') || 17), n = Math.pow(2, zoom);
    const wx = (lng: number) => ((lng + 180) / 360) * n * 256;
    const wy = (lat: number) => {
      const r = (lat * Math.PI) / 180;
      return ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2) * n * 256;
    };
    const tlx = wx(cLng) - W / 2, tly = wy(cLat) - H / 2;
    const X = (lng: number) => Math.round(wx(lng) - tlx), Y = (lat: number) => Math.round(wy(lat) - tly);

    const tiles: PdfMap['tiles'] = [];
    const jobs: Promise<void>[] = [];
    for (let tx = Math.floor(tlx / 256); tx <= Math.floor((tlx + W) / 256); tx++) {
      for (let ty = Math.floor(tly / 256); ty <= Math.floor((tly + H) / 256); ty++) {
        const dx = Math.round(tx * 256 - tlx), dy = Math.round(ty * 256 - tly);
        jobs.push(
          fetch(`https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/${zoom}/${ty}/${tx}`)
            .then(async (r) => {
              if (!r.ok) return;
              const b = new Uint8Array(await r.arrayBuffer());
              if (b[0] === 0xff && b[1] === 0xd8) tiles.push({ x: dx, y: dy, jpeg: b });
            })
            .catch(() => {})
        );
      }
    }
    await Promise.all(jobs);

    const ringR = Math.max(16, Math.round(50 * (256 / ((40075016.686 * Math.cos((cLat * Math.PI) / 180)) / n))));
    const drifts: PdfMap['drifts'] = [];
    cap.forEach((c, i) => {
      const t = c.qrIdx >= 0 && c.qrIdx < qr.length ? c.qrIdx : i < qr.length ? i : -1;
      if (t < 0) return;
      const d = Math.round(c.drift);
      drifts.push({
        x1: X(qr[t].lng), y1: Y(qr[t].lat),
        x2: X(c.lng), y2: Y(c.lat),
        label: d >= 1000 ? (d / 1000).toFixed(1) + 'km' : d + 'm'
      });
    });

    return {
      w: W, h: H, tiles,
      rings: qr.map((p) => ({ x: X(p.lng), y: Y(p.lat), r: ringR })),
      qrLine: qr.map((p) => ({ x: X(p.lng), y: Y(p.lat) })),
      capLine: cap.map((p) => ({ x: X(p.lng), y: Y(p.lat) })),
      drifts,
      qrMarkers: qr.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'QR #' + (i + 1) })),
      capMarkers: cap.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'Cap #' + (i + 1), far: p.drift > 50 })),
    };
  } catch {
    return null;
  }
}

/** Loads all route-specific maps in the HTML report (up to 12 routes). */
export async function collectReportMaps(html: string): Promise<Record<string, PdfMap>> {
  const out: Record<string, PdfMap> = {};
  const re = /<img\b[^>]*\bsrc\s*=\s*"([^"]*route-map\.svg[^"]*)"/gi;
  let m: RegExpExecArray | null, n = 0;
  while ((m = re.exec(html)) && n < 12) {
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
    while (tw(w, size, bold) > width && w.length > 1) {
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

export function reportHtmlToPdfBase64(
  html: string,
  footerText = 'Rakshak Security Patrol',
  maps: Record<string, PdfMap> = {},
  assets: PdfBrandingAssets = {}
): string {
  const blocks = parseReportHtml(html);
  const PW = 595, PH = 842, M = 36, CWID = PW - 2 * M;
  const pages: string[][] = [[]];
  const images: Uint8Array[] = [];

  const registerImage = (jpeg?: Uint8Array | null): string | null => {
    if (!jpeg || jpeg.length < 16 || jpeg[0] !== 0xff || jpeg[1] !== 0xd8) return null;
    images.push(jpeg);
    return `/Im${images.length}`;
  };

  const clientLogoId = registerImage(assets.clientLogoJpeg);
  const spandanLogoId = registerImage(assets.spandanLogoJpeg);

  // Executive Page-1 Header Banner with Top-Left Client Logo (Grasim)
  let y = PH - M;
  const drawPage1Banner = () => {
    const bannerH = 58;
    const by = PH - M - bannerH;
    const o = pages[0];
    // Deep Navy Executive Header (#0F172A) with Sky Accent Stripe (#0284C7)
    o.push(`0.06 0.09 0.16 rg ${M} ${by} ${CWID} ${bannerH} re f`);
    o.push(`0.01 0.52 0.78 rg ${M} ${by} ${CWID} 3.5 re f`);

    let textStartX = M + 14;
    if (clientLogoId) {
      // White pill container on Top-Left for Grasim Logo
      const boxW = 46, boxH = 42, bx = M + 10, bby = by + 9;
      o.push(`1 1 1 rg ${bx} ${bby} ${boxW} ${boxH} re f`);
      o.push(`q ${boxW - 4} 0 0 ${boxH - 4} ${bx + 2} ${bby + 2} cm ${clientLogoId} Do Q`);
      textStartX = bx + boxW + 12;
    }

    o.push(`BT /F2 8.5 Tf 0.22 0.74 0.97 rg ${textStartX} ${by + 40} Td (${esc(toWin('ENTERPRISE SECURITY & PATROL COMPLIANCE DIGEST'))}) Tj ET`);
    o.push(`BT /F2 13 Tf 1 1 1 rg ${textStartX} ${by + 23} Td (${esc(toWin('RAKSHAK SMART PATROL MONITORING SYSTEM'))}) Tj ET`);
    o.push(`BT /F1 8 Tf 0.78 0.83 0.90 rg ${textStartX} ${by + 10} Td (${esc(toWin('Multi-Factor QR Verification  |  Route-Wise GPS Audit  |  Photographic Proof'))}) Tj ET`);
    y = by - 14;
  };

  drawPage1Banner();

  const ops = () => pages[pages.length - 1];
  const newPage = () => { pages.push([]); y = PH - M; };
  const need = (h: number) => { if (y - h < M + 34) { newPage(); return true; } return false; };

  const text = (s: string, x: number, yy: number, size: number, bold: boolean, rgb = '0.1 0.12 0.16') =>
    ops().push(`BT /${bold ? 'F2' : 'F1'} ${size} Tf ${rgb} rg ${x.toFixed(1)} ${yy.toFixed(1)} Td (${esc(toWin(s))}) Tj ET`);

  const rect = (x: number, yy: number, w: number, h: number, fillRgb?: string, strokeRgb?: string) => {
    if (fillRgb) ops().push(`${fillRgb} rg ${x.toFixed(1)} ${yy.toFixed(1)} ${w.toFixed(1)} ${h.toFixed(1)} re f`);
    if (strokeRgb) ops().push(`${strokeRgb} RG 0.5 w ${x.toFixed(1)} ${yy.toFixed(1)} ${w.toFixed(1)} ${h.toFixed(1)} re S`);
  };

  for (let bi = 0; bi < blocks.length; bi++) {
    const b = blocks[bi];
    // Skip redundant top title text if already rendered in banner
    if (bi === 0 && b.kind === 'p' && /Spandan IT Professionals/i.test(b.text)) continue;

    if (b.kind === 'h1' || b.kind === 'h2') {
      const size = b.kind === 'h1' ? 14.5 : 13;
      const lines = wrap(b.text, CWID, size, true);
      need(lines.length * (size + 4) + 8);
      for (const l of lines) { y -= size + 2; text(l, M, y, size, true, '0.06 0.09 0.16'); y -= 2; }
      y -= 4;
    } else if (b.kind === 'h3') {
      const lines = wrap(b.text, CWID, 10.5, true);
      need(lines.length * 14 + 14);
      y -= 6;
      // Accent bar before section header
      rect(M, y - 11, 3, 12, '0.01 0.52 0.78');
      for (const l of lines) { y -= 12; text(l, M + 8, y, 10.5, true, '0.06 0.09 0.16'); }
      y -= 5;
    } else if (b.kind === 'p') {
      const lines = wrap(b.text, CWID, 8.8, false);
      for (const l of lines) { need(12); y -= 11.5; text(l, M, y, 8.8, false, '0.28 0.33 0.41'); }
      y -= 4;
    } else if (b.kind === 'img') {
      const mp = maps[b.src];
      if (!mp) continue;
      const sc = Math.min(1, CWID / mp.w), hh = mp.h * sc;
      need(hh + 14);
      const x0 = M, yb = y - hh;
      const px = (v: number) => (x0 + v * sc).toFixed(2), py = (v: number) => (yb + (mp.h - v) * sc).toFixed(2);
      const o = ops();
      const circle = (cx: number, cy: number, rr: number) => {
        const k = rr * 0.5523, f = (v: number) => v.toFixed(2);
        return `${f(cx + rr)} ${f(cy)} m ${f(cx + rr)} ${f(cy + k)} ${f(cx + k)} ${f(cy + rr)} ${f(cx)} ${f(cy + rr)} c ${f(cx - k)} ${f(cy + rr)} ${f(cx - rr)} ${f(cy + k)} ${f(cx - rr)} ${f(cy)} c ${f(cx - rr)} ${f(cy - k)} ${f(cx - k)} ${f(cy - rr)} ${f(cx)} ${f(cy - rr)} c ${f(cx + k)} ${f(cy - rr)} ${f(cx + rr)} ${f(cy - k)} ${f(cx + rr)} ${f(cy)} c`;
      };
      o.push(`q 0.95 0.96 0.98 rg ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re f ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re W n`);
      for (const t of mp.tiles) {
        const tid = registerImage(t.jpeg);
        if (tid) o.push(`q ${(256 * sc).toFixed(3)} 0 0 ${(256 * sc).toFixed(3)} ${px(t.x)} ${py(t.y + 256)} cm ${tid} Do Q`);
      }
      for (const r of mp.rings) o.push(`0.02 0.59 0.41 RG 1.2 w [4 3] 0 d ${circle(x0 + r.x * sc, yb + (mp.h - r.y) * sc, r.r * sc)} S [] 0 d`);
      const poly = (pts: { x: number; y: number }[], rgb: string, dash: boolean, w: number) => {
        if (pts.length < 2) return;
        o.push(`${rgb} RG ${w} w ${dash ? '[6 4] 0 d' : '[] 0 d'} ${px(pts[0].x)} ${py(pts[0].y)} m ` + pts.slice(1).map((p) => `${px(p.x)} ${py(p.y)} l`).join(' ') + ' S [] 0 d');
      };
      poly(mp.qrLine, '0.02 0.59 0.41', true, 1.6);
      poly(mp.capLine, '0.15 0.39 0.92', false, 1.8);
      for (const d of mp.drifts) poly([{ x: d.x1, y: d.y1 }, { x: d.x2, y: d.y2 }], '0.86 0.15 0.15', true, 1.3);
      const label = (cx: number, cy: number, w: number, h: number, txt: string, rgb: string, fs: number) => {
        const bx = x0 + (cx - w / 2) * sc, by = yb + (mp.h - cy - h / 2) * sc;
        o.push(`${rgb} rg 1 G 0.8 w ${bx.toFixed(2)} ${by.toFixed(2)} ${(w * sc).toFixed(2)} ${(h * sc).toFixed(2)} re B`);
        const twd = tw(toWin(txt), fs * sc, true);
        o.push(`BT /F2 ${(fs * sc).toFixed(2)} Tf 1 g ${(bx + (w * sc - twd) / 2).toFixed(2)} ${(by + (h * sc) / 2 - fs * sc * 0.35).toFixed(2)} Td (${esc(toWin(txt))}) Tj ET`);
      };
      for (const d of mp.drifts) label((d.x1 + d.x2) / 2, (d.y1 + d.y2) / 2 + 13, Math.max(32, d.label.length * 6.2 + 8), 13, d.label, '0.57 0.25 0.05', 8);
      for (const m of mp.qrMarkers) label(m.x, m.y, 42, 16, m.label, '0.02 0.59 0.41', 8);
      for (const m of mp.capMarkers) {
        const col = m.far ? '0.86 0.15 0.15' : '0.15 0.39 0.92';
        label(m.x, m.y - 22, 44, 15, m.label, col, 8);
        o.push(`${col} rg 1 G 0.8 w ${circle(x0 + m.x * sc, yb + (mp.h - m.y) * sc, 4 * sc)} B`);
      }
      o.push('Q');
      o.push(`0.75 0.80 0.86 RG 0.8 w ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re S`);
      y = yb - 10;
    } else if (b.kind === 'photo_grid') {
      // Compact 3-cards-per-row grid showing Guard Selfie + Location Proof side-by-side inside each route section
      const cols = 3;
      const gap = 8;
      const cardW = (CWID - gap * (cols - 1)) / cols;
      const cardH = 88;
      const imgSize = 52;

      for (let i = 0; i < b.items.length; i += cols) {
        need(cardH + 8);
        const rowItems = b.items.slice(i, i + cols);
        rowItems.forEach((item, cIdx) => {
          const cx = M + cIdx * (cardW + gap);
          const cy = y - cardH;
          rect(cx, cy, cardW, cardH, '0.98 0.99 1.0', '0.82 0.86 0.91');
          // Header strip inside card
          rect(cx, cy + cardH - 16, cardW, 16, '0.93 0.95 0.98');
          const title = item.label.length > 24 ? item.label.slice(0, 22) + '..' : item.label;
          text(title, cx + 5, cy + cardH - 11, 7.2, true, '0.06 0.09 0.16');

          const sId = registerImage(assets.photosByUrl?.[item.selfie]);
          const lId = registerImage(assets.photosByUrl?.[item.location]);
          const imgY = cy + 16;

          // Left box: Guard Selfie
          const sx = cx + 8;
          rect(sx, imgY, imgSize, imgSize, '0.92 0.94 0.96', '0.78 0.82 0.87');
          if (sId) ops().push(`q ${imgSize} 0 0 ${imgSize} ${sx} ${imgY} cm ${sId} Do Q`);
          else text('No Selfie', sx + 9, imgY + 24, 6.5, false, '0.5 0.55 0.6');
          text('1. Guard Selfie', sx + 2, cy + 6, 6.3, true, '0.15 0.39 0.92');

          // Right box: Location Proof
          const lx = sx + imgSize + 10;
          rect(lx, imgY, imgSize, imgSize, '0.92 0.94 0.96', '0.78 0.82 0.87');
          if (lId) ops().push(`q ${imgSize} 0 0 ${imgSize} ${lx} ${imgY} cm ${lId} Do Q`);
          else text('No Photo', lx + 11, imgY + 24, 6.5, false, '0.5 0.55 0.6');
          text('2. Location Proof', lx, cy + 6, 6.3, true, '0.02 0.59 0.41');
        });
        y -= cardH + 8;
      }
      y -= 4;
    } else {
      const tb = b as Extract<Block, { kind: 'table' }>;
      const ncol = Math.max(1, ...tb.rows.map((r) => r.cells.reduce((a, c) => a + c.span, 0)));
      const need_w = new Array(ncol).fill(0);
      for (const r of tb.rows) {
        let ci = 0;
        for (const c of r.cells) {
          if (c.span === 1) {
            const L = Math.max(0, ...c.lines.map((l) => Math.min(l.length, 40)));
            need_w[ci] = Math.max(need_w[ci], L);
          }
          ci += c.span;
        }
      }
      const weights = need_w.map((n) => Math.max(6, n));
      const tot = weights.reduce((a, c) => a + c, 0);
      const colW = weights.map((w) => (w / tot) * CWID);
      const header = tb.rows[0] && tb.rows[0].cells.every((c) => c.head) ? tb.rows[0] : null;

      const drawRow = (r: typeof tb.rows[number], isHead: boolean, rowIdx: number) => {
        let ci = 0;
        const laid: { x: number; w: number; lines: string[] }[] = [];
        let x = M;
        for (const c of r.cells) {
          const w = colW.slice(ci, ci + c.span).reduce((a, v) => a + v, 0);
          const size = isHead || c.head ? 7.8 : 8.2;
          const lines = c.lines.flatMap((l) => wrap(l, w - 8, size, isHead || c.head));
          laid.push({ x, w, lines: lines.length ? lines : [''] });
          x += w;
          ci += c.span;
        }
        const h = Math.max(...laid.map((c) => c.lines.length)) * 10.5 + 7;
        if (need(h) && header && !isHead) drawRow(header, true, 0);
        const top = y;
        const isHeaderRow = isHead || r.cells.every((c) => c.head);
        const fillRgb = isHeaderRow ? '0.92 0.95 0.98' : (rowIdx % 2 === 1 ? '0.985 0.99 0.995' : '1 1 1');
        for (const c of laid) {
          rect(c.x, top - h, c.w, h, fillRgb, '0.82 0.86 0.90');
          c.lines.forEach((l, i) =>
            text(l, c.x + 4, top - 10 - i * 10.5, isHeaderRow ? 7.8 : 8.2, isHeaderRow, isHeaderRow ? '0.06 0.09 0.16' : '0.15 0.20 0.27')
          );
        }
        y = top - h;
      };
      tb.rows.forEach((r, idx) => drawRow(r, false, idx));
      y -= 10;
    }
  }

  // Bottom Footer with Bottom-Left Spandan IT Logo on every page
  const totalPages = pages.length;
  pages.forEach((p, i) => {
    p.push(`0.82 0.86 0.90 RG 0.6 w ${M} 34 m ${PW - M} 34 l S`);
    let footerTextX = M;
    if (spandanLogoId) {
      p.push(`q 22 0 0 18 ${M} 11 cm ${spandanLogoId} Do Q`);
      footerTextX = M + 28;
    }
    p.push(`BT /F2 7.5 Tf 0.20 0.25 0.33 rg ${footerTextX} 21 Td (${esc(toWin('Spandan IT Peripherals  |  ' + footerText))}) Tj ET`);
    p.push(`BT /F1 7.0 Tf 0.45 0.50 0.58 rg ${footerTextX} 12 Td (${esc(toWin('https://spandanitperipherals.github.io/   •   Page ' + (i + 1) + ' of ' + totalPages))}) Tj ET`);
  });

  // Assemble PDF binary stream
  const objs: string[] = [];
  const pageIds: number[] = [];
  const bin = (u: Uint8Array) => {
    let t = '';
    for (let i = 0; i < u.length; i += 8192) t += String.fromCharCode(...u.subarray(i, i + 8192));
    return t;
  };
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
    const info = jpegInfo(j);
    objs[imgBase + i] = `<< /Type /XObject /Subtype /Image /Width ${info.w} /Height ${info.h} /ColorSpace ${info.c === 1 ? '/DeviceGray' : '/DeviceRGB'} /BitsPerComponent 8 /Filter /DCTDecode /Length ${j.length} >>\nstream\n${bin(j)}\nendstream`;
  });

  const xobj = images.length ? ` /XObject << ${images.map((_, i) => `/Im${i + 1} ${imgBase + i} 0 R`).join(' ')} >>` : '';
  let next = imgBase + images.length;
  for (const p of pages) {
    const stream = p.join('\n');
    const cid = next++, pid = next++;
    objs[cid] = `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`;
    objs[pid] = `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${PW} ${PH}] /Resources << /Font << /F1 3 0 R /F2 4 0 R >>${xobj} >> /Contents ${cid} 0 R >>`;
    pageIds.push(pid);
  }
  objs[2] = `<< /Type /Pages /Kids [${pageIds.map((i) => i + ' 0 R').join(' ')}] /Count ${pageIds.length} >>`;

  let out = '%PDF-1.4\n';
  const off: number[] = [];
  for (let i = 1; i < objs.length; i++) {
    off[i] = out.length;
    out += `${i} 0 obj\n${objs[i]}\nendobj\n`;
  }
  const xr = out.length;
  out += `xref\n0 ${objs.length}\n0000000000 65535 f \n` + off.slice(1).map((o) => String(o).padStart(10, '0') + ' 00000 n \n').join('');
  out += `trailer\n<< /Size ${objs.length} /Root 1 0 R >>\nstartxref\n${xr}\n%%EOF`;
  return btoa(out);
}

export function reportMailSummary(html: string): { title: string; sub: string; kpis: string[] } {
  const blocks = parseReportHtml(html);
  const ti = blocks.findIndex((b) => b.kind === 'h1' || b.kind === 'h2');
  const title = ti >= 0 ? (blocks[ti] as any).text : '';
  const sub = (blocks.slice(ti + 1).find((b) => b.kind === 'p') as any)?.text || '';
  const kpis: string[] = [];
  const t = blocks.find((b) => b.kind === 'table' && (b as any).rows.length === 1 && (b as any).rows[0].cells.length >= 2 && (b as any).rows[0].cells.length <= 8) as any;
  if (t) for (const c of t.rows[0].cells) {
    const num = c.lines.find((l: string) => /^[\d\s\/.,%-]+$/.test(l));
    const label = c.lines.find((l: string) => l !== num);
    if (num && label) kpis.push(`${label}: ${num}`);
  }
  return { title, sub, kpis };
}
