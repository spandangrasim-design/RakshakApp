#!/usr/bin/env bash
set -euo pipefail

echo "=== Phase 16 Step 2: Exact Layout, PNG/JPEG Logo Support, Per-Route Maps & Incident Photos ==="

if [ ! -f "backend/src/reports/pdf.ts" ] || [ ! -f "backend/src/index.ts" ]; then
  echo "Error: Run this script from the root directory of RakshakApp-main."
  exit 1
fi

# Restore clean backups if present from Step 1, then create fresh backups
[ -f "backend/src/reports/pdf.ts.bak" ] && cp backend/src/reports/pdf.ts.bak backend/src/reports/pdf.ts
[ -f "backend/src/index.ts.bak" ] && cp backend/src/index.ts.bak backend/src/index.ts

cp backend/src/reports/pdf.ts backend/src/reports/pdf.ts.v2.bak
cp backend/src/index.ts backend/src/index.ts.v2.bak

# 1. Write upgraded backend/src/reports/pdf.ts with:
#    - Native PNG (IHDR + IDAT FlateDecode) AND JPEG (DCTDecode) image decoder
#    - Top-Left: Grasim Logo | Top-Right: Rakshak App Logo | Bottom-Right: Spandan IT Logo
#    - Clean KPI strip + Shift & Patrol Execution Summary
#    - Sequential per-route blocks: Route Map -> Guard Selfie + Location Proof cards
#    - Incidents & Exceptions Reported table -> Incident Evidence Photos cards
cat << 'EOF' > backend/src/reports/pdf.ts
// PHASE16_V2_REPORT_PDF: Native PDF generator supporting PNG & JPEG images,
// Top-Left Client Logo (Grasim), Top-Right App Logo (Rakshak), Bottom-Right Vendor Logo (Spandan IT),
// Route-Separated Maps, Route Checkpoint Photos, and Incident Evidence Photos.

type Block =
  | { kind: 'h1' | 'h2' | 'h3'; text: string }
  | { kind: 'p'; text: string }
  | { kind: 'img'; src: string }
  | { kind: 'photo_grid'; variant: 'checkpoint' | 'incident'; items: { label: string; sub?: string; img1: string; img1Label: string; img2?: string; img2Label?: string }[] }
  | { kind: 'table'; rows: { cells: { lines: string[]; span: number; head: boolean }[] }[] };

export interface PdfImageAsset {
  bytes: Uint8Array;
  format: 'jpeg' | 'png';
  width: number;
  height: number;
  colorType: number; // 2=RGB, 6=RGBA, 0=Gray, 3=Palette
  idat?: Uint8Array; // Compressed zlib stream for PNG
  palette?: Uint8Array;
}

export interface PdfBrandingAssets {
  clientLogo?: PdfImageAsset | null;   // Top-Left: frontend/public/branding/grasim.png
  appLogo?: PdfImageAsset | null;      // Top-Right: frontend/public/branding/rakshak-logo.png
  spandanLogo?: PdfImageAsset | null;  // Bottom-Right: frontend/public/branding/spandan-it-logo.png
  photosByUrl?: Record<string, PdfImageAsset>;
}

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

/** Parse raw JPEG or PNG bytes into PDF-embeddable metadata without external libraries */
export function parseImageAsset(bytes: Uint8Array): PdfImageAsset | null {
  if (!bytes || bytes.length < 24) return null;
  // JPEG
  if (bytes[0] === 0xff && bytes[1] === 0xd8) {
    for (let p = 2; p + 10 < bytes.length;) {
      if (bytes[p] !== 0xff) { p++; continue; }
      const mk = bytes[p + 1];
      if (mk >= 0xc0 && mk <= 0xc3) {
        return {
          bytes,
          format: 'jpeg',
          height: (bytes[p + 5] << 8) | bytes[p + 6],
          width: (bytes[p + 7] << 8) | bytes[p + 8],
          colorType: bytes[p + 9] === 1 ? 0 : 2,
        };
      }
      p += 2 + ((bytes[p + 2] << 8) | bytes[p + 3]);
    }
    return { bytes, format: 'jpeg', width: 256, height: 256, colorType: 2 };
  }
  // PNG (\x89PNG\r\n\x1a\n)
  if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) {
    let pos = 8;
    let width = 0, height = 0, bitDepth = 8, colorType = 2;
    const idatChunks: Uint8Array[] = [];
    let palette: Uint8Array | undefined;
    while (pos + 12 <= bytes.length) {
      const len = ((bytes[pos] << 24) | (bytes[pos + 1] << 16) | (bytes[pos + 2] << 8) | bytes[pos + 3]) >>> 0;
      const type = String.fromCharCode(bytes[pos + 4], bytes[pos + 5], bytes[pos + 6], bytes[pos + 7]);
      const data = bytes.subarray(pos + 8, pos + 8 + len);
      if (type === 'IHDR' && data.length >= 13) {
        width = ((data[0] << 24) | (data[1] << 16) | (data[2] << 8) | data[3]) >>> 0;
        height = ((data[4] << 24) | (data[5] << 16) | (data[6] << 8) | data[7]) >>> 0;
        bitDepth = data[8];
        colorType = data[9];
      } else if (type === 'PLTE') {
        palette = data;
      } else if (type === 'IDAT') {
        idatChunks.push(data);
      } else if (type === 'IEND') {
        break;
      }
      pos += 12 + len;
    }
    // Only 8-bit non-alpha RGB (colorType 2), Grayscale (0), or Indexed (3) map directly to PDF FlateDecode without alpha separation
    if (width > 0 && height > 0 && bitDepth === 8 && (colorType === 2 || colorType === 0 || colorType === 3) && idatChunks.length > 0) {
      const totalLen = idatChunks.reduce((s, c) => s + c.length, 0);
      const idat = new Uint8Array(totalLen);
      let off = 0;
      for (const c of idatChunks) { idat.set(c, off); off += c.length; }
      return { bytes, format: 'png', width, height, colorType, idat, palette };
    }
  }
  return null;
}

export function parseReportHtml(html: string): Block[] {
  const src = html.replace(/<!--[\s\S]*?-->/g, '').replace(/<(script|style|head)[\s\S]*?<\/\1>/gi, '');
  const blocks: Block[] = [];

  // Strip visual-only HTML photo wrappers so their text labels aren't duplicated as raw paragraphs
  let processedHtml = src.replace(/<div\b[^>]*data-html-only="1"[^>]*>[\s\S]*?<\/div><!--end-html-only-->/gi, '');
  processedHtml = processedHtml.replace(/<div\b[^>]*data-pdf-photos="([^"]*)"[^>]*data-variant="([^"]*)"[^>]*><\/div>/gi, (_f, encoded, variant) => {
    return `<pdf-photos variant="${variant}" data="${encoded}"></pdf-photos>`;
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
        if (sm && sm[1].includes('route-map.svg')) blocks.push({ kind: 'img', src: decode(sm[1]) });
      }
    } else if (tag === 'pdf-photos') {
      if (!close && tableDepth === 0) {
        flushText();
        const dm = /data\s*=\s*"([^"]*)"/i.exec(attrs);
        const vm = /variant\s*=\s*"([^"]*)"/i.exec(attrs);
        if (dm) {
          try {
            const parsed = JSON.parse(decode(dm[1]));
            if (Array.isArray(parsed) && parsed.length) {
              blocks.push({ kind: 'photo_grid', variant: (vm?.[1] === 'incident' ? 'incident' : 'checkpoint'), items: parsed });
            }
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

    const W = 660, H = 250;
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

export async function collectReportMaps(html: string): Promise<Record<string, PdfMap>> {
  const out: Record<string, PdfMap> = {};
  const re = /<img\b[^>]*\bsrc\s*=\s*"([^"]*route-map\.svg[^"]*)"/gi;
  let m: RegExpExecArray | null, n = 0;
  while ((m = re.exec(html)) && n < 15) {
    const src = decode(m[1]);
    if (out[src]) continue;
    const spec = await loadRouteMapSpec(src);
    if (spec) { out[src] = spec; n++; }
  }
  return out;
}

// ---- Helvetica font metrics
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
  const images: PdfImageAsset[] = [];

  const registerAsset = (asset?: PdfImageAsset | null): string | null => {
    if (!asset) return null;
    images.push(asset);
    return `/Im${images.length}`;
  };

  const clientLogoId = registerAsset(assets.clientLogo);   // Grasim Logo (Top-Left)
  const appLogoId = registerAsset(assets.appLogo);         // Rakshak Logo (Top-Right)
  const spandanLogoId = registerAsset(assets.spandanLogo); // Spandan Logo (Bottom-Right)

  let y = PH - M;

  // Top Header: Grasim Logo on TOP-LEFT, Title in Center, Rakshak App Logo on TOP-RIGHT
  const drawPage1Header = () => {
    const bannerH = 62;
    const by = PH - M - bannerH;
    const o = pages[0];

    // Executive Slate Header Card with Sky Blue bottom border
    o.push(`0.06 0.09 0.16 rg ${M} ${by} ${CWID} ${bannerH} re f`);
    o.push(`0.01 0.52 0.78 rg ${M} ${by} ${CWID} 3.5 re f`);

    // TOP-LEFT: Client Logo (Grasim)
    let leftOffset = M + 12;
    if (clientLogoId) {
      const boxW = 48, boxH = 44, bx = M + 10, bby = by + 10;
      o.push(`1 1 1 rg ${bx} ${bby} ${boxW} ${boxH} re f`);
      o.push(`q ${boxW - 4} 0 0 ${boxH - 4} ${bx + 2} ${bby + 2} cm ${clientLogoId} Do Q`);
      leftOffset = bx + boxW + 12;
    }

    // TOP-RIGHT: Rakshak App Logo
    if (appLogoId) {
      const boxW = 48, boxH = 44, rx = PW - M - boxW - 10, rby = by + 10;
      o.push(`1 1 1 rg ${rx} ${rby} ${boxW} ${boxH} re f`);
      o.push(`q ${boxW - 4} 0 0 ${boxH - 4} ${rx + 2} ${rby + 2} cm ${appLogoId} Do Q`);
    }

    o.push(`BT /F2 8 Tf 0.22 0.74 0.97 rg ${leftOffset} ${by + 42} Td (${esc(toWin('ENTERPRISE SECURITY & PATROL COMPLIANCE'))}) Tj ET`);
    o.push(`BT /F2 12.5 Tf 1 1 1 rg ${leftOffset} ${by + 26} Td (${esc(toWin('RAKSHAK SMART PATROL SYSTEM'))}) Tj ET`);
    o.push(`BT /F1 7.8 Tf 0.78 0.83 0.90 rg ${leftOffset} ${by + 12} Td (${esc(toWin('Route-Wise GPS Audit  |  Photographic Proofs  |  Incident Log'))}) Tj ET`);
    y = by - 14;
  };

  drawPage1Header();

  const ops = () => pages[pages.length - 1];
  const newPage = () => { pages.push([]); y = PH - M; };
  const need = (h: number) => { if (y - h < M + 36) { newPage(); return true; } return false; };

  const text = (s: string, x: number, yy: number, size: number, bold: boolean, rgb = '0.1 0.12 0.16') =>
    ops().push(`BT /${bold ? 'F2' : 'F1'} ${size} Tf ${rgb} rg ${x.toFixed(1)} ${yy.toFixed(1)} Td (${esc(toWin(s))}) Tj ET`);

  const rect = (x: number, yy: number, w: number, h: number, fillRgb?: string, strokeRgb?: string) => {
    if (fillRgb) ops().push(`${fillRgb} rg ${x.toFixed(1)} ${yy.toFixed(1)} ${w.toFixed(1)} ${h.toFixed(1)} re f`);
    if (strokeRgb) ops().push(`${strokeRgb} RG 0.5 w ${x.toFixed(1)} ${yy.toFixed(1)} ${w.toFixed(1)} ${h.toFixed(1)} re S`);
  };

  for (let bi = 0; bi < blocks.length; bi++) {
    const b = blocks[bi];
    if (bi === 0 && b.kind === 'p' && /Spandan IT/i.test(b.text)) continue;

    if (b.kind === 'h1' || b.kind === 'h2') {
      const size = b.kind === 'h1' ? 14 : 12.5;
      const lines = wrap(b.text, CWID, size, true);
      need(lines.length * (size + 4) + 6);
      for (const l of lines) { y -= size + 2; text(l, M, y, size, true, '0.06 0.09 0.16'); y -= 2; }
      y -= 3;
    } else if (b.kind === 'h3') {
      const lines = wrap(b.text, CWID, 10.5, true);
      need(lines.length * 14 + 14);
      y -= 6;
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
      need(hh + 12);
      const x0 = M, yb = y - hh;
      const px = (v: number) => (x0 + v * sc).toFixed(2), py = (v: number) => (yb + (mp.h - v) * sc).toFixed(2);
      const o = ops();
      const circle = (cx: number, cy: number, rr: number) => {
        const k = rr * 0.5523, f = (v: number) => v.toFixed(2);
        return `${f(cx + rr)} ${f(cy)} m ${f(cx + rr)} ${f(cy + k)} ${f(cx + k)} ${f(cy + rr)} ${f(cx)} ${f(cy + rr)} c ${f(cx - k)} ${f(cy + rr)} ${f(cx - rr)} ${f(cy + k)} ${f(cx - rr)} ${f(cy)} c ${f(cx - rr)} ${f(cy - k)} ${f(cx - k)} ${f(cy - rr)} ${f(cx)} ${f(cy - rr)} c ${f(cx + k)} ${f(cy - rr)} ${f(cx + rr)} ${f(cy - k)} ${f(cx + rr)} ${f(cy)} c`;
      };
      o.push(`q 0.95 0.96 0.98 rg ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re f ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re W n`);
      for (const t of mp.tiles) {
        const tid = registerAsset({ bytes: t.jpeg, format: 'jpeg', width: 256, height: 256, colorType: 2 });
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
      y = yb - 8;
    } else if (b.kind === 'photo_grid') {
      const cols = 3;
      const gap = 8;
      const cardW = (CWID - gap * (cols - 1)) / cols;
      const cardH = b.variant === 'incident' ? 112 : 90;
      const imgSize = b.variant === 'incident' ? 76 : 54;

      for (let i = 0; i < b.items.length; i += cols) {
        need(cardH + 8);
        const rowItems = b.items.slice(i, i + cols);
        rowItems.forEach((item, cIdx) => {
          const cx = M + cIdx * (cardW + gap);
          const cy = y - cardH;
          const borderRgb = b.variant === 'incident' ? '0.98 0.75 0.55' : '0.82 0.86 0.91';
          const hdrRgb = b.variant === 'incident' ? '1.0 0.96 0.92' : '0.93 0.95 0.98';
          rect(cx, cy, cardW, cardH, '0.99 0.995 1.0', borderRgb);
          rect(cx, cy + cardH - 16, cardW, 16, hdrRgb);
          const title = item.label.length > 26 ? item.label.slice(0, 24) + '..' : item.label;
          text(title, cx + 5, cy + cardH - 11, 7.2, true, '0.06 0.09 0.16');

          const id1 = registerAsset(assets.photosByUrl?.[item.img1]);
          const imgY = cy + 16;

          if (b.variant === 'incident') {
            const ix = cx + (cardW - imgSize) / 2;
            rect(ix, imgY, imgSize, imgSize, '0.94 0.95 0.97', '0.80 0.84 0.88');
            if (id1) ops().push(`q ${imgSize} 0 0 ${imgSize} ${ix} ${imgY} cm ${id1} Do Q`);
            else text('No Photo Attached', ix + 10, imgY + 34, 6.5, false, '0.5 0.55 0.6');
            text(item.img1Label || 'Incident Evidence', cx + 8, cy + 6, 6.5, true, '0.76 0.25 0.05');
          } else {
            const id2 = registerAsset(item.img2 ? assets.photosByUrl?.[item.img2] : null);
            const sx = cx + 8;
            rect(sx, imgY, imgSize, imgSize, '0.92 0.94 0.96', '0.78 0.82 0.87');
            if (id1) ops().push(`q ${imgSize} 0 0 ${imgSize} ${sx} ${imgY} cm ${id1} Do Q`);
            else text('No Selfie', sx + 9, imgY + 24, 6.5, false, '0.5 0.55 0.6');
            text(item.img1Label || '1. Guard Selfie', sx + 2, cy + 6, 6.3, true, '0.15 0.39 0.92');

            const lx = sx + imgSize + 10;
            rect(lx, imgY, imgSize, imgSize, '0.92 0.94 0.96', '0.78 0.82 0.87');
            if (id2) ops().push(`q ${imgSize} 0 0 ${imgSize} ${lx} ${imgY} cm ${id2} Do Q`);
            else text('No Photo', lx + 11, imgY + 24, 6.5, false, '0.5 0.55 0.6');
            text(item.img2Label || '2. Location Proof', lx, cy + 6, 6.3, true, '0.02 0.59 0.41');
          }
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

  // Footer with Spandan IT Logo at BOTTOM-RIGHT corner on every page
  const totalPages = pages.length;
  pages.forEach((p, i) => {
    p.push(`0.82 0.86 0.90 RG 0.6 w ${M} 36 m ${PW - M} 36 l S`);
    p.push(`BT /F2 7.5 Tf 0.20 0.25 0.33 rg ${M} 22 Td (${esc(toWin(footerText))}) Tj ET`);
    p.push(`BT /F1 7.0 Tf 0.45 0.50 0.58 rg ${M} 12 Td (${esc(toWin('Page ' + (i + 1) + ' of ' + totalPages + '   •   https://spandanitperipherals.github.io/'))}) Tj ET`);

    // BOTTOM-RIGHT: Spandan IT Peripherals Logo
    if (spandanLogoId) {
      const logoW = 54, logoH = 22;
      const lx = PW - M - logoW;
      p.push(`q ${logoW} 0 0 ${logoH} ${lx} 10 cm ${spandanLogoId} Do Q`);
    }
  });

  // Assemble PDF binary stream
  const objs: string[] = [];
  const pageIds: number[] = [];
  const bin = (u: Uint8Array) => {
    let t = '';
    for (let i = 0; i < u.length; i += 8192) t += String.fromCharCode(...u.subarray(i, i + 8192));
    return t;
  };

  objs[1] = '<< /Type /Catalog /Pages 2 0 R >>';
  objs[3] = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>';
  objs[4] = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>';
  const imgBase = 5;

  images.forEach((asset, i) => {
    if (asset.format === 'png' && asset.idat) {
      const cs = asset.colorType === 0 ? '/DeviceGray' : asset.colorType === 3 ? '/DeviceRGB' : '/DeviceRGB';
      const colors = asset.colorType === 0 ? 1 : 3;
      const decodeParms = `/DecodeParms << /Predictor 15 /Colors ${colors} /BitsPerComponent 8 /Columns ${asset.width} >>`;
      objs[imgBase + i] = `<< /Type /XObject /Subtype /Image /Width ${asset.width} /Height ${asset.height} /ColorSpace ${cs} /BitsPerComponent 8 /Filter /FlateDecode ${decodeParms} /Length ${asset.idat.length} >>\nstream\n${bin(asset.idat)}\nendstream`;
    } else {
      const cs = asset.colorType === 0 ? '/DeviceGray' : '/DeviceRGB';
      objs[imgBase + i] = `<< /Type /XObject /Subtype /Image /Width ${asset.width} /Height ${asset.height} /ColorSpace ${cs} /BitsPerComponent 8 /Filter /DCTDecode /Length ${asset.bytes.length} >>\nstream\n${bin(asset.bytes)}\nendstream`;
    }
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
EOF
echo "[1/3] Updated backend/src/reports/pdf.ts"

# 2. Patch backend/src/index.ts to implement the exact report flow & logos
node << 'NODE_PATCH'
const fs = require('fs');
let code = fs.readFileSync('backend/src/index.ts', 'utf8');

// Inject asset & logo loader (supports PNG + JPEG from frontend/public/branding/ and R2)
const assetLoaderHelper = `
async function loadImageAssetFromR2OrUrl(env: Bindings, url?: string | null): Promise<import('./reports/pdf').PdfImageAsset | null> {
  if (!url) return null;
  const { parseImageAsset } = await import('./reports/pdf');
  try {
    const mediaIdx = url.indexOf('/api/v1/media/');
    if (mediaIdx !== -1 && env.R2_BUCKET) {
      const key = url.slice(mediaIdx + '/api/v1/media/'.length);
      const obj = await env.R2_BUCKET.get(key);
      if (obj) {
        const bytes = new Uint8Array(await obj.arrayBuffer());
        const parsed = parseImageAsset(bytes);
        if (parsed) return parsed;
      }
    }
    const res = await fetch(url);
    if (!res.ok) return null;
    const bytes = new Uint8Array(await res.arrayBuffer());
    return parseImageAsset(bytes);
  } catch {
    return null;
  }
}

async function collectReportBrandingAndPhotos(env: Bindings, supabase: any, tenantId: string, html: string): Promise<import('./reports/pdf').PdfBrandingAssets> {
  const { data: tenant } = await supabase.from('tenants').select('logo_url').eq('id', tenantId).maybeSingle();
  const basePagesUrl = 'https://rakshakapp.pages.dev';

  // Top-Left: Grasim Logo (tenant logo_url or frontend/public/branding/grasim.png)
  const clientLogo = (await loadImageAssetFromR2OrUrl(env, tenant?.logo_url))
    || (await loadImageAssetFromR2OrUrl(env, \`\${basePagesUrl}/branding/grasim.png\`));

  // Top-Right: Rakshak App Logo (frontend/public/branding/rakshak-logo.png)
  const appLogo = await loadImageAssetFromR2OrUrl(env, \`\${basePagesUrl}/branding/rakshak-logo.png\`);

  // Bottom-Right: Spandan IT Logo (frontend/public/branding/spandan-it-logo.png)
  const spandanLogo = await loadImageAssetFromR2OrUrl(env, \`\${basePagesUrl}/branding/spandan-it-logo.png\`);

  const photosByUrl: Record<string, import('./reports/pdf').PdfImageAsset> = {};
  const urls = new Set<string>();
  const re = /data-pdf-photos="([^"]*)"/gi;
  let m: RegExpExecArray | null;
  while ((m = re.exec(html))) {
    try {
      const decoded = m[1].replace(/&quot;/g, '"').replace(/&amp;/g, '&');
      const arr = JSON.parse(decoded);
      for (const item of arr) {
        if (item.img1) urls.add(item.img1);
        if (item.img2) urls.add(item.img2);
      }
    } catch {}
  }

  const targetUrls = [...urls].slice(0, 42);
  await Promise.all(
    targetUrls.map(async (u) => {
      const asset = await loadImageAssetFromR2OrUrl(env, u);
      if (asset) photosByUrl[u] = asset;
    })
  );

  return { clientLogo, appLogo, spandanLogo, photosByUrl };
}
`;

code = code.replace(
  'async function sendReportEmail(',
  assetLoaderHelper + '\nasync function sendReportEmail('
);

code = code.replace(
  'const maps = await collectReportMaps(html); // the patrol route map picture, drawn into the PDF',
  `const maps = await collectReportMaps(html);
    const pdfAssets = await collectReportBrandingAndPhotos(env, getSupabase(env), tenantId, html);`
);

code = code.replace(
  "contentBase64: reportHtmlToPdfBase64(html, 'Rakshak Security Patrol', maps),",
  "contentBase64: reportHtmlToPdfBase64(html, 'Rakshak Security Patrol', maps, pdfAssets),"
);

// Replace buildStaticRouteMapSvg + generateTypedReport section layout
const mapFnStart = code.indexOf('function buildStaticRouteMapSvg(');
const windowFnStart = code.indexOf('// PHASE11_DAILY_WINDOW');

if (mapFnStart !== -1 && windowFnStart !== -1) {
  const newRouteMapBuilder = `function buildSingleRouteSectionHtml(
  routeIndex: number,
  routeName: string,
  checkpoints: any[],
  scans: any[],
  cpById: Map<string, any>,
  guardById: Map<string, any>,
  apiOrigin = 'https://rakshak-api.spandangrasim.workers.dev'
): string {
  const qrPts: { lat: number; lng: number; id: string; name: string }[] = [];
  const scanPts: { lat: number; lng: number; drift?: number; qrIdx: number }[] = [];

  checkpoints.forEach((cp, idx) => {
    const lat = Number(cp.lat ?? cp.latitude);
    const lng = Number(cp.lng ?? cp.longitude);
    if (!Number.isNaN(lat) && !Number.isNaN(lng) && lat !== 0 && lng !== 0) {
      qrPts.push({ lat, lng, id: String(cp.checkpoint_id || ''), name: String(cp.name || \`Checkpoint #\${idx + 1}\`) });
    }
  });

  const qrIndexById = new Map<string, number>(qrPts.map((q, idx) => [q.id, idx]));

  // Sort scans chronologically for route progression
  const sortedScans = [...scans].sort((a, b) => new Date(a.scan_time || 0).getTime() - new Date(b.scan_time || 0).getTime());

  sortedScans.forEach((sc) => {
    const lat = Number(sc.guard_lat ?? sc.guard_latitude ?? sc.latitude ?? sc.lat);
    const lng = Number(sc.guard_lng ?? sc.guard_longitude ?? sc.longitude ?? sc.lng);
    if (!Number.isNaN(lat) && !Number.isNaN(lng) && lat !== 0 && lng !== 0) {
      const matchedIdx = qrIndexById.has(String(sc.checkpoint_id)) ? qrIndexById.get(String(sc.checkpoint_id))! : -1;
      scanPts.push({
        lat,
        lng,
        drift: sc.distance_meters != null ? Number(sc.distance_meters) : undefined,
        qrIdx: matchedIdx,
      });
    }
  });

  const allPts = [...qrPts, ...scanPts];
  let mapImgHtml = '';
  let gmapsRouteUrl = 'https://www.google.com/maps';

  if (allPts.length > 0) {
    const minLat = Math.min(...allPts.map((p) => p.lat));
    const maxLat = Math.max(...allPts.map((p) => p.lat));
    const minLng = Math.min(...allPts.map((p) => p.lng));
    const maxLng = Math.max(...allPts.map((p) => p.lng));
    const centerLat = (minLat + maxLat) / 2;
    const centerLng = (minLng + maxLng) / 2;

    const spanDeg = Math.max(maxLat - minLat, maxLng - minLng);
    let zoom = 17;
    if (spanDeg > 0.08) zoom = 12;
    else if (spanDeg > 0.04) zoom = 13;
    else if (spanDeg > 0.02) zoom = 14;
    else if (spanDeg > 0.009) zoom = 15;
    else if (spanDeg > 0.004) zoom = 16;

    const qrParam = qrPts.slice(0, 30).map((p) => \`\${p.lat.toFixed(6)},\${p.lng.toFixed(6)}\`).join(';');
    const capParam = scanPts.slice(0, 30).map((p) => \`\${p.lat.toFixed(6)},\${p.lng.toFixed(6)},\${Math.round(p.drift ?? 0)},\${p.qrIdx}\`).join(';');
    const compositeMapUrl = \`\${apiOrigin}/api/v1/public/route-map.svg?qr=\${encodeURIComponent(qrParam)}&cap=\${encodeURIComponent(capParam)}&z=\${zoom}\`;
    gmapsRouteUrl = \`https://www.google.com/maps/search/?api=1&query=\${centerLat.toFixed(6)},\${centerLng.toFixed(6)}\`;
    mapImgHtml = \`<img src="\${compositeMapUrl}" width="660" height="250" alt="Route Map - \${esc(routeName)}" style="width:100%;max-width:660px;height:auto;border-radius:8px;border:1px solid #cbd5e1;display:block;margin:0 auto;" />\`;
  }

  // Build route-wise checkpoint photos (1. Guard Selfie + 2. Location Proof)
  const photoItems = sortedScans
    .filter((s) => s.selfie_url || s.location_photo_url || s.photo_url)
    .slice(0, 12)
    .map((s, idx) => {
      const cp = cpById.get(String(s.checkpoint_id));
      const g = guardById.get(String(s.guard_id));
      return {
        label: \`#\${idx + 1} \${cp?.name || 'Checkpoint'} (\${g?.full_name || 'Guard'})\`,
        img1: s.selfie_url || s.photo_url || '',
        img1Label: '1. Guard Selfie',
        img2: s.location_photo_url || s.photo_url || '',
        img2Label: '2. Location Proof',
      };
    });

  const encodedPhotos = esc(JSON.stringify(photoItems));

  const htmlPhotoCards = photoItems.length > 0 ? \`
    <div data-html-only="1" style="margin-top:10px;display:grid;grid-template-columns:repeat(3,1fr);gap:8px;text-align:left;">
      \${photoItems.map((p) => \`
        <div style="background:#fff;border:1px solid #cbd5e1;border-radius:8px;padding:6px;">
          <div style="font-size:10px;font-weight:700;color:#0f172a;margin-bottom:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;">\${esc(p.label)}</div>
          <div style="display:flex;gap:6px;">
            <div style="flex:1;text-align:center;">
              \${p.img1 ? \`<img src="\${esc(p.img1)}" style="width:100%;height:56px;object-fit:cover;border-radius:4px;" />\` : ''}
              <div style="font-size:9px;color:#2563eb;font-weight:700;">1. Guard Selfie</div>
            </div>
            <div style="flex:1;text-align:center;">
              \${p.img2 ? \`<img src="\${esc(p.img2)}" style="width:100%;height:56px;object-fit:cover;border-radius:4px;" />\` : ''}
              <div style="font-size:9px;color:#059669;font-weight:700;">2. Location Proof</div>
            </div>
          </div>
        </div>
      \`).join('')}
    </div><!--end-html-only-->
    <div data-pdf-photos="\${encodedPhotos}" data-variant="checkpoint"></div>
  \` : '<p style="font-size:11px;color:#64748b;">No checkpoint photos captured for this route in the selected window.</p>';

  return \`
    <h3 style="margin:18px 0 8px;font-size:13px;color:#0f172a;">Route #\${routeIndex}: \${esc(routeName)} — GPS Map &amp; Checkpoint Visual Proofs</h3>
    <p style="margin:0 0 8px;font-size:11px;color:#475569;">Expected Checkpoints: \${qrPts.length}  |  Guard Captures: \${scanPts.length}  |  <a href="\${gmapsRouteUrl}" target="_blank">Open Pins in Google Maps</a></p>
    \${mapImgHtml}
    \${htmlPhotoCards}
  \`;
}

function buildStaticRouteMapSvg(
  checkpoints: any[],
  scans: any[],
  rounds: any[] = [],
  sessions: any[] = [],
  cpById: Map<string, any> = new Map(),
  guardById: Map<string, any> = new Map(),
  apiOrigin = 'https://rakshak-api.spandangrasim.workers.dev'
): string {
  // strictly build separate maps in the exact order of routes shown in Shift & Patrol Execution Summary
  const orderedRouteIds: string[] = [];
  for (const s of sessions) {
    const rid = String(s.round_id || '');
    if (rid && !orderedRouteIds.includes(rid)) orderedRouteIds.push(rid);
  }
  // Fallback if no sessions had round_id
  if (orderedRouteIds.length === 0) {
    for (const r of rounds) {
      const rid = String(r.id || '');
      if (rid && !orderedRouteIds.includes(rid)) orderedRouteIds.push(rid);
    }
  }

  const roundMap = new Map<string, any>(rounds.map((r) => [String(r.id), r]));
  const sections: string[] = [];

  orderedRouteIds.forEach((rId, idx) => {
    const rObj = roundMap.get(rId);
    const rName = rObj?.name || \`Route #\${idx + 1}\`;
    // Strictly filter checkpoints belonging ONLY to this route_id
    const rCps = checkpoints.filter((c) => String(c.round_id) === rId);
    const rCpIds = new Set(rCps.map((c) => String(c.checkpoint_id)));
    // Strictly filter scans belonging to this route's sessions or checkpoints
    const rSessionIds = new Set(sessions.filter((s) => String(s.round_id) === rId).map((s) => String(s.id)));
    const rScans = scans.filter((sc) =>
      String(sc.round_id) === rId ||
      (sc.session_id && rSessionIds.has(String(sc.session_id))) ||
      (!sc.round_id && rCpIds.has(String(sc.checkpoint_id)))
    );

    if (rCps.length > 0 || rScans.length > 0) {
      sections.push(buildSingleRouteSectionHtml(idx + 1, rName, rCps, rScans, cpById, guardById, apiOrigin));
    }
  });

  if (sections.length > 0) return sections.join('\\n');
  return '<p style="font-size:11px;color:#64748b;">No route GPS coordinates recorded in this window.</p>';
}
`;

  code = code.slice(0, mapFnStart) + newRouteMapBuilder + code.slice(windowFnStart);
}

// 3. Update generateTypedReport to:
//    - Query checkpoints ordered by sequence_order
//    - Remove "Checkpoint Scans & GPS Coordinates" table
//    - Render: KPIs -> Shift & Patrol Execution Summary (ACTIVE, COMPLETED, ENDED_EARLY) -> Route-by-Route Maps & Photos -> Incidents Table -> Incident Evidence Photos
const genStart = code.indexOf('async function generateTypedReport(');
const genEnd = code.indexOf('async function runDailyReports(');

if (genStart !== -1 && genEnd !== -1) {
  const newGenReport = `async function generateTypedReport(
  supabase: any,
  env: Bindings,
  tenantId: string,
  tenantName: string,
  reportType: ReportCategory,
  customStartMs?: number,
  customEndMs?: number,
  shiftLabel?: string,
  filterGuardId?: string,
  windowLabel?: string
) {
  const nowMs = customEndMs || Date.now();
  const siteDayStartMs = new Date(startOfSiteDayISO(env)).getTime();
  let startMs = customStartMs ?? siteDayStartMs;
  if (!customStartMs) {
    if (reportType === 'weekly') startMs = nowMs - 7 * 86400000;
    else if (reportType === 'monthly') startMs = nowMs - 30 * 86400000;
  }

  const startISO = new Date(startMs).toISOString();
  const endISO = new Date(nowMs).toISOString();
  const dateLabel = windowLabel || \`\${localDate(env, startMs)}\${localDate(env, startMs) !== localDate(env, nowMs) ? ' to ' + localDate(env, nowMs) : ''}\`;

  const [guardsRes, roundsRes, cpsRes, sessionsRes, scansRes, incRes] = await Promise.all([
    supabase.from('guards').select('*').eq('tenant_id', tenantId),
    supabase.from('rounds').select('id, name').eq('tenant_id', tenantId),
    supabase.from('checkpoints').select('checkpoint_id, round_id, name, lat, lng, sequence_order').eq('tenant_id', tenantId).order('sequence_order', { ascending: true }),
    supabase.from('patrol_sessions').select('id, guard_id, round_id, status, completed_route, start_time, end_time, paused_seconds')
      .eq('tenant_id', tenantId)
      .in('status', ['ACTIVE', 'PAUSED', 'COMPLETED', 'ENDED', 'ENDED_EARLY'])
      .gte('start_time', startISO).lte('start_time', endISO)
      .order('start_time', { ascending: false }).limit(2000),
    supabase.from('scans').select('*')
      .eq('tenant_id', tenantId).gte('scan_time', startISO).lte('scan_time', endISO).order('scan_time', { ascending: false }).limit(3000),
    supabase.from('incidents').select('*')
      .eq('tenant_id', tenantId).gte('reported_at', startISO).lte('reported_at', endISO).order('reported_at', { ascending: false }).limit(1000),
  ]);

  const allGuards: any[] = guardsRes.data || [];
  const rounds: any[] = roundsRes.data || [];
  const checkpoints: any[] = cpsRes.data || [];
  let sessions: any[] = sessionsRes.data || [];
  let scans: any[] = scansRes.data || [];
  let incidents: any[] = incRes.data || [];

  if (filterGuardId) {
    sessions = sessions.filter((s) => String(s.guard_id) === String(filterGuardId));
    scans = scans.filter((s) => String(s.guard_id) === String(filterGuardId));
    incidents = incidents.filter((i) => String(i.guard_id) === String(filterGuardId));
  }

  const guardById = new Map<string, any>(allGuards.map((g) => [String(g.guard_id), g]));
  const roundById = new Map<string, any>(rounds.map((r) => [String(r.id), r]));
  const cpById = new Map<string, any>(checkpoints.map((c) => [String(c.checkpoint_id), c]));

  const TITLES: Record<ReportCategory, string> = {
    route_completion: 'Route Completion & Guard-Isolated Incident Report',
    individual: 'Individual Guard Patrol Performance Report',
    shift: \`Shift-Wise Patrol & Route Map Report\${shiftLabel ? ' (' + shiftLabel + ')' : ''}\`,
    daily: 'Daily Consolidated Security & Patrol Digest',
    weekly: 'Weekly Executive Security & Compliance Summary',
    monthly: 'Monthly Security Operations & Audit Report',
    incident: 'Security & Safety Incident Exception Report',
  };

  const cellHead = 'padding:9px 11px;background:#f8fafc;font-size:11px;font-weight:700;color:#475569;text-transform:uppercase;border-bottom:1px solid #e2e8f0;text-align:left;';
  const cellRow = 'padding:9px 11px;font-size:12px;color:#1e293b;border-bottom:1px solid #f1f5f9;vertical-align:middle;';

  const guardStats = allGuards.map((g) => {
    const gId = String(g.guard_id);
    const gSessions = sessions.filter((s) => String(s.guard_id) === gId);
    const gScans = scans.filter((s) => String(s.guard_id) === gId);
    const gInc = incidents.filter((i) => String(i.guard_id) === gId);
    const completed = gSessions.filter((s) => s.completed_route || s.status === 'COMPLETED').length;
    const verified = gScans.filter((s) => s.is_verified).length;
    const avgDrift = gScans.length > 0
      ? (gScans.reduce((acc, x) => acc + (Number(x.distance_meters) || 0), 0) / gScans.length).toFixed(1)
      : '0.0';
    return {
      guardId: gId,
      name: g.full_name,
      code: g.employee_code || '—',
      phone: g.phone || '—',
      runsTotal: gSessions.length,
      runsCompleted: completed,
      scansTotal: gScans.length,
      scansVerified: verified,
      avgDriftM: avgDrift,
      incidentsCount: gInc.length,
    };
  }).filter((gs) => filterGuardId ? gs.guardId === String(filterGuardId) : (gs.runsTotal > 0 || gs.scansTotal > 0 || gs.incidentsCount > 0));

  // Build separate Route Maps & Checkpoint Photos in exact sequence of routes in Shift & Patrol Execution Summary
  const routeSectionsHtml = buildStaticRouteMapSvg(checkpoints, scans, rounds, sessions, cpById, guardById);

  // Build Incident Evidence Photos block for incidents listed in Incidents & Exceptions Reported table
  const incidentPhotoItems = incidents
    .filter((i) => i.photo_url)
    .map((i) => ({
      label: \`\${i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : 'Incident'}: \${i.title || 'Evidence'}\`,
      img1: i.photo_url,
      img1Label: \`Evidence (\${i.priority || 'P3'})\`,
    }));

  const incidentPhotosHtml = incidentPhotoItems.length > 0 ? \`
    <h3 style="margin:16px 0 8px;font-size:13px;color:#9a3412;">Incident Evidence Photographs (\${incidentPhotoItems.length})</h3>
    <div data-html-only="1" style="display:grid;grid-template-columns:repeat(3,1fr);gap:8px;">
      \${incidentPhotoItems.map((p) => \`
        <div style="border:1px solid #fed7aa;border-radius:8px;padding:6px;background:#fff7ed;">
          <div style="font-size:10px;font-weight:700;color:#9a3412;margin-bottom:4px;">\${esc(p.label)}</div>
          <img src="\${esc(p.img1)}" style="width:100%;height:80px;object-fit:cover;border-radius:4px;" />
        </div>
      \`).join('')}
    </div><!--end-html-only-->
    <div data-pdf-photos="\${esc(JSON.stringify(incidentPhotoItems))}" data-variant="incident"></div>
  \` : '';

  const formatSessionStatus = (s: any) => {
    if (s.completed_route || s.status === 'COMPLETED') return 'COMPLETED';
    return String(s.status || 'ACTIVE').toUpperCase();
  };

  let sectionHtml = '';
  if (reportType === 'incident') {
    sectionHtml = \`
      <h3 style="margin:0 0 10px;font-size:14px;color:#0f172a;">Incidents &amp; Exceptions Reported (\${incidents.length})</h3>
      <table style="width:100%;border-collapse:collapse;border:1px solid #fed7aa;">
        <thead><tr>
          <th style="\${cellHead}">Case #</th>
          <th style="\${cellHead}">Time</th>
          <th style="\${cellHead}">Priority</th>
          <th style="\${cellHead}">Title &amp; Details</th>
          <th style="\${cellHead}">Reported By</th>
          <th style="\${cellHead}">Status</th>
        </tr></thead>
        <tbody>
          \${incidents.length === 0 ? \`<tr><td colspan="6" style="\${cellRow}text-align:center;color:#16a34a;font-weight:600;">No incidents reported during this period.</td></tr>\` : incidents.map((i) => \`
            <tr>
              <td style="\${cellRow}font-family:monospace;font-weight:700;color:#c2410c;">\${i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—'}</td>
              <td style="\${cellRow}font-size:11px;">\${i.reported_at ? esc(localHM(env, new Date(i.reported_at).getTime())) : '—'}</td>
              <td style="\${cellRow}"><strong>\${esc(i.priority || 'P3')}</strong></td>
              <td style="\${cellRow}"><strong>\${esc(i.title || 'Incident')}</strong><div style="font-size:11px;color:#64748b;">\${esc(i.description || '')}</div></td>
              <td style="\${cellRow}">\${esc(guardById.get(String(i.guard_id))?.full_name || 'Field Guard')}</td>
              <td style="\${cellRow}">\${esc(i.status || 'OPEN')}</td>
            </tr>\`).join('')}
        </tbody>
      </table>
      \${incidentPhotosHtml}
    \`;
  } else {
    // 1. Shift & Patrol Execution Summary (COMPLETED, ENDED_EARLY, ACTIVE)
    // 2. Route-by-Route Maps & Route-Wise Checkpoint Photos (1st Route, 2nd Route, 3rd Route...)
    // 3. Incidents & Exceptions Reported Table + Incident Evidence Photos
    sectionHtml = \`
      <h3 style="margin:0 0 10px;font-size:14px;color:#0f172a;">Shift &amp; Patrol Execution Summary</h3>
      <table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;margin-bottom:18px;">
        <thead><tr>
          <th style="\${cellHead}">Guard</th>
          <th style="\${cellHead}">Route</th>
          <th style="\${cellHead}">Start – End</th>
          <th style="\${cellHead}">Status</th>
        </tr></thead>
        <tbody>
          \${sessions.length === 0 ? \`<tr><td colspan="4" style="\${cellRow}text-align:center;color:#64748b;">No patrol sessions logged in this window.</td></tr>\` : sessions.slice(0, 80).map((s) => \`
            <tr>
              <td style="\${cellRow}font-weight:600;">\${esc(guardById.get(String(s.guard_id))?.full_name || 'Guard')}</td>
              <td style="\${cellRow}">\${esc(roundById.get(String(s.round_id))?.name || 'Patrol Route')}</td>
              <td style="\${cellRow}font-size:11px;">\${s.start_time ? esc(localHM(env, new Date(s.start_time).getTime())) : '—'} – \${s.end_time ? esc(localHM(env, new Date(s.end_time).getTime())) : 'Active'}</td>
              <td style="\${cellRow}">\${formatSessionStatus(s)}</td>
            </tr>\`).join('')}
        </tbody>
      </table>

      \${routeSectionsHtml}

      <h3 style="margin:20px 0 10px;font-size:14px;color:#0f172a;">Incidents &amp; Exceptions Reported (\${incidents.length})</h3>
      <table style="width:100%;border-collapse:collapse;border:1px solid #fed7aa;">
        <thead><tr style="background:#fff7ed;">
          <th style="\${cellHead}color:#9a3412;">Case #</th>
          <th style="\${cellHead}color:#9a3412;">Time</th>
          <th style="\${cellHead}color:#9a3412;">Priority</th>
          <th style="\${cellHead}color:#9a3412;">Title &amp; Description</th>
          <th style="\${cellHead}color:#9a3412;">Reported By</th>
          <th style="\${cellHead}color:#9a3412;">Status</th>
        </tr></thead>
        <tbody>
          \${incidents.length === 0 ? \`<tr><td colspan="6" style="\${cellRow}text-align:center;color:#16a34a;font-weight:600;">No incidents reported during this period.</td></tr>\` : incidents.map((i) => \`
            <tr>
              <td style="\${cellRow}font-family:monospace;font-weight:700;color:#c2410c;">\${i.case_number ? 'RKS-' + String(i.case_number).padStart(6, '0') : '—'}</td>
              <td style="\${cellRow}font-size:11px;">\${i.reported_at ? esc(localHM(env, new Date(i.reported_at).getTime())) : '—'}</td>
              <td style="\${cellRow}"><strong>\${esc(i.priority || 'P3')}</strong></td>
              <td style="\${cellRow}"><strong>\${esc(i.title || 'Incident')}</strong><div style="font-size:11px;color:#64748b;">\${esc(i.description || '')}</div></td>
              <td style="\${cellRow}">\${esc(guardById.get(String(i.guard_id))?.full_name || 'Field Guard')}</td>
              <td style="\${cellRow}">\${esc(i.status || 'OPEN')}</td>
            </tr>\`).join('')}
        </tbody>
      </table>
      \${incidentPhotosHtml}
    \`;
  }

  const completedRunsCount = sessions.filter((s) => s.completed_route || s.status === 'COMPLETED').length;
  const subject = \`[\${tenantName}] \${TITLES[reportType]} · \${dateLabel}\`;
  const html = \`
    <div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Arial,sans-serif;max-width:780px;margin:0 auto;padding:20px;background:#f1f5f9;color:#0f172a;">
      <div style="background:#0f172a;color:#ffffff;padding:22px 24px;border-radius:12px 12px 0 0;">
        <h2 style="margin:0;font-size:20px;font-weight:800;">\${esc(TITLES[reportType])}</h2>
        <p style="margin:4px 0 0;font-size:12px;color:#94a3b8;">Site: <strong>\${esc(tenantName)}</strong> | Period: <strong>\${esc(dateLabel)}</strong></p>
      </div>
      <div style="background:#ffffff;padding:22px 24px;border:1px solid #e2e8f0;border-top:none;border-radius:0 0 12px 12px;">
        <table style="width:100%;border-collapse:collapse;margin-bottom:20px;">
          <tr>
            <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Guards Active</div>
              <div style="font-size:22px;font-weight:800;color:#0f172a;">\${guardStats.length}</div>
            </td>
            <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Patrol Runs</div>
              <div style="font-size:22px;font-weight:800;color:#16a34a;">\${completedRunsCount} / \${sessions.length}</div>
            </td>
            <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">QR Scans</div>
              <div style="font-size:22px;font-weight:800;color:#2563eb;">\${scans.length}</div>
            </td>
            <td style="padding:12px;background:#f8fafc;border:1px solid #e2e8f0;text-align:center;width:25%;">
              <div style="font-size:10px;color:#64748b;font-weight:700;text-transform:uppercase;">Incidents</div>
              <div style="font-size:22px;font-weight:800;color:\${incidents.length > 0 ? '#dc2626' : '#16a34a'};">\${incidents.length}</div>
            </td>
          </tr>
        </table>
        \${sectionHtml}
      </div>
    </div>
  \`;

  const wb = XLSX.utils.book_new();
  XLSX.utils.book_append_sheet(
    wb,
    XLSX.utils.json_to_sheet(guardStats.length > 0 ? guardStats.map((g) => ({
      'Guard Name': g.name,
      'Employee Code': g.code,
      'Phone': g.phone,
      'Completed Runs': g.runsCompleted,
      'Total Runs': g.runsTotal,
      'Verified Scans': g.scansVerified,
      'Total Scans': g.scansTotal,
      'Avg GPS Drift (m)': g.avgDriftM,
      'Incidents': g.incidentsCount,
    })) : [{ Notice: 'No guard records in period' }]),
    'Individual Guard Summary'
  );

  const excelBase64 = XLSX.write(wb, { type: 'base64', bookType: 'xlsx' });
  const filename = \`\${tenantName.replace(/[^a-zA-Z0-9]/g, '_')}_\${reportType.toUpperCase()}_Report_\${localDate(env, nowMs)}.xlsx\`;

  return { subject, html, excelBase64, filename, counts: { guards: guardStats.length, scans: scans.length, incidents: incidents.length } };
}

`;
  code = code.slice(0, genStart) + newGenReport + code.slice(genEnd);
}

fs.writeFileSync('backend/src/index.ts', code, 'utf8');
console.log('[2/3] Updated backend/src/index.ts');
NODE_PATCH

echo "[3/3] Done! Commit and push to deploy:"
echo "      git add . && git commit -m \"Route-wise maps, PNG/JPEG logos & incident evidence photos in PDF\" && git push"