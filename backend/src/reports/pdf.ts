// PHASE16_V2_REPORT_PDF: Native PDF generator supporting PNG & JPEG images,
// Top-Left Client Logo (Grasim), Top-Right App Logo (Rakshak), Bottom-Right Vendor Logo (Spandan IT),
// Route-Separated Maps, Route Checkpoint Photos, and Incident Evidence Photos.

type RCell = { lines: string[]; span: number; head: boolean; bg?: string; fg?: string; mark?: string; dot?: string; bar?: number; barColor?: string };
type RRow = { cells: RCell[]; bg?: string };
const attrOf = (a: string, n: string): string | undefined => { const m = new RegExp(n + '\\s*=\\s*"([^"]*)"', 'i').exec(a); return m ? m[1] : undefined; };
const hexRgb = (h?: string): string | undefined => { const m = /^#?([0-9a-f]{6})$/i.exec(h || ''); if (!m) return undefined; const n = parseInt(m[1], 16); return [(n >> 16) & 255, (n >> 8) & 255, n & 255].map((v) => (v / 255).toFixed(3)).join(' '); };

type Block =
  | { kind: 'h1' | 'h2' | 'h3'; text: string }
  | { kind: 'p'; text: string }
  | { kind: 'img'; src: string }
  | { kind: 'photo_grid'; variant: 'checkpoint' | 'incident'; items: { label: string; sub?: string; img1: string; img1Label: string; img2?: string; img2Label?: string }[] }
  | { kind: 'table'; rows: RRow[] };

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

async function inflateZlib(data: Uint8Array): Promise<Uint8Array> {
  const ds = new DecompressionStream('deflate');
  const writer = ds.writable.getWriter();
  writer.write(data);
  writer.close();
  const ab = await new Response(ds.readable).arrayBuffer();
  return new Uint8Array(ab);
}

async function deflateZlib(data: Uint8Array): Promise<Uint8Array> {
  const cs = new CompressionStream('deflate');
  const writer = cs.writable.getWriter();
  writer.write(data);
  writer.close();
  const ab = await new Response(cs.readable).arrayBuffer();
  return new Uint8Array(ab);
}

function unfilterPngScanlines(raw: Uint8Array, width: number, height: number, bpp: number): Uint8Array {
  const stride = width * bpp;
  const out = new Uint8Array(height * stride);
  let inOff = 0;
  for (let y = 0; y < height; y++) {
    const filter = raw[inOff++];
    const rowOff = y * stride;
    const prevOff = (y - 1) * stride;
    for (let x = 0; x < stride; x++) {
      const val = raw[inOff++] || 0;
      const a = x >= bpp ? out[rowOff + x - bpp] : 0;
      const b = y > 0 ? out[prevOff + x] : 0;
      const c = (x >= bpp && y > 0) ? out[prevOff + x - bpp] : 0;
      let recon = val;
      if (filter === 1) recon = (val + a) & 0xff;
      else if (filter === 2) recon = (val + b) & 0xff;
      else if (filter === 3) recon = (val + ((a + b) >> 1)) & 0xff;
      else if (filter === 4) {
        const p = a + b - c;
        const pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
        const pr = (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c);
        recon = (val + pr) & 0xff;
      }
      out[rowOff + x] = recon;
    }
  }
  return out;
}

/** Parse raw JPEG or PNG bytes (including RGBA transparent PNGs) into PDF-embeddable RGB/Gray assets */
export async function parseImageAsset(bytes: Uint8Array): Promise<PdfImageAsset | null> {
  if (!bytes || bytes.length < 24) return null;
  // 1. JPEG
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

  // 2. PNG (\x89PNG\r\n\x1a\n)
  if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) {
    let pos = 8;
    let width = 0, height = 0, bitDepth = 8, colorType = 2, interlace = 0;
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
        interlace = data[12];
      } else if (type === 'PLTE') {
        palette = data;
      } else if (type === 'IDAT') {
        idatChunks.push(data);
      } else if (type === 'IEND') {
        break;
      }
      pos += 12 + len;
    }

    if (width <= 0 || height <= 0 || bitDepth !== 8 || interlace !== 0 || idatChunks.length === 0) return null;

    const totalLen = idatChunks.reduce((s, c) => s + c.length, 0);
    const idat = new Uint8Array(totalLen);
    let off = 0;
    for (const c of idatChunks) { idat.set(c, off); off += c.length; }

    // Direct RGB (2) or Grayscale (0) without alpha channel
    if (colorType === 2 || colorType === 0) {
      return { bytes, format: 'png', width, height, colorType, idat };
    }

    // RGBA (6), Gray+Alpha (4), or Palette (3) -> flatten onto white background as RGB (2)
    try {
      const inflated = await inflateZlib(idat);
      const bpp = colorType === 6 ? 4 : colorType === 4 ? 2 : 1;
      const pixels = unfilterPngScanlines(inflated, width, height, bpp);
      const rgbWithFilter = new Uint8Array(height * (1 + width * 3));
      let dst = 0;
      for (let y = 0; y < height; y++) {
        rgbWithFilter[dst++] = 0; // Filter type 0 (None)
        const rowStart = y * width * bpp;
        for (let x = 0; x < width; x++) {
          const p = rowStart + x * bpp;
          if (colorType === 6) {
            const a = pixels[p + 3] / 255;
            rgbWithFilter[dst++] = Math.round(pixels[p] * a + 255 * (1 - a));
            rgbWithFilter[dst++] = Math.round(pixels[p + 1] * a + 255 * (1 - a));
            rgbWithFilter[dst++] = Math.round(pixels[p + 2] * a + 255 * (1 - a));
          } else if (colorType === 4) {
            const a = pixels[p + 1] / 255;
            const g = Math.round(pixels[p] * a + 255 * (1 - a));
            rgbWithFilter[dst++] = g;
            rgbWithFilter[dst++] = g;
            rgbWithFilter[dst++] = g;
          } else if (colorType === 3 && palette) {
            const idx = pixels[p] * 3;
            rgbWithFilter[dst++] = palette[idx] ?? 255;
            rgbWithFilter[dst++] = palette[idx + 1] ?? 255;
            rgbWithFilter[dst++] = palette[idx + 2] ?? 255;
          }
        }
      }
      const compressedRgb = await deflateZlib(rgbWithFilter);
      return { bytes, format: 'png', width, height, colorType: 2, idat: compressedRgb };
    } catch (e) {
      console.error('PNG RGBA flatten error:', e);
      return null;
    }
  }
  return null;
}

// Remove evidence-only wrappers before stripping comments (the closing marker is a comment).
export function stripReportEvidencePhotos(html: string): string {
  return html
    .replace(/<div\b[^>]*data-html-only="1"[^>]*>[\s\S]*?<\/div><!--end-html-only-->/gi, '')
    .replace(/<div\b[^>]*data-pdf-photos="[^"]*"[^>]*>\s*<\/div>/gi, '')
    .replace(/<h3\b[^>]*>\s*Incident Evidence Photographs\s*\(\d+\)\s*<\/h3>/gi, '')
    .replace(/<p\b[^>]*>No checkpoint photos captured for this route in the selected window\.<\/p>/gi, '')
    .replace(/GPS Map &amp; Checkpoint Visual Proofs/g, 'GPS Map');
}

export function parseReportHtml(html: string): Block[] {
  html = stripReportEvidencePhotos(html);
  const src = html.replace(/<!--[\s\S]*?-->/g, '').replace(/<(script|style|head)[\s\S]*?<\/\1>/gi, '');
  const blocks: Block[] = [];

  // Strip visual-only HTML photo wrappers so their text labels aren't duplicated as raw paragraphs
  let processedHtml = src.replace(/<div\b[^>]*data-html-only="1"[^>]*>[\s\S]*?<\/div><!--end-html-only-->/gi, '');
  processedHtml = processedHtml.replace(/<div\b([^>]*\bdata-pdf-photos="[^"]*"[^>]*)><\/div>/gi, (_f, attrs) => {
    const dm = /data-pdf-photos="([^"]*)"/i.exec(attrs);
    const vm = /data-variant="([^"]*)"/i.exec(attrs);
    return `<pdf-photos variant="${vm ? vm[1] : 'checkpoint'}" data="${dm ? dm[1] : ''}"></pdf-photos>`;
  });

  const re = /<(\/?)(table|tr|th|td|h1|h2|h3|h4|p|li|br|div|thead|tbody|img|pdf-photos)\b([^>]*)>/gi;
  let tableDepth = 0;
  let rows: RRow[] = [];
  let row: RRow | null = null;
  let cell: RCell | null = null;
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
      if (tableDepth > 0) { closeRow(); if (!close) row = { cells: [], bg: attrOf(attrs, 'data-bg') }; }
    } else if (tag === 'td' || tag === 'th') {
      if (tableDepth > 0) {
        closeCell();
        if (!close) {
          if (!row) row = { cells: [] };
          const sp = /colspan\s*=\s*"?(\d+)/i.exec(attrs);
          cell = { lines: [], span: sp ? Math.max(1, Math.min(12, +sp[1])) : 1, head: tag === 'th', bg: attrOf(attrs, 'data-bg') || row.bg, fg: attrOf(attrs, 'data-fg'), mark: attrOf(attrs, 'data-mark'), dot: attrOf(attrs, 'data-dot'), bar: attrOf(attrs, 'data-bar') != null ? Number(attrOf(attrs, 'data-bar')) : undefined, barColor: attrOf(attrs, 'data-barcolor') };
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

const MAX_NEW_MAPS = 60; // maps drawn in one report (PHASE33_MAPS, was 12); satellite pictures are limited separately

export interface PdfMap {
  w: number; h: number;
  incidentMap?: boolean;
  mapNote?: string;
  tiles: { x: number; y: number; jpeg: Uint8Array; key?: string }[]; // key = which satellite picture (PHASE33_MAPS)
  rings: { x: number; y: number; r: number }[];
  qrLine: { x: number; y: number }[];
  capLine: { x: number; y: number }[];
  drifts: { x1: number; y1: number; x2: number; y2: number; label: string }[];
  qrMarkers: { x: number; y: number; label: string }[];
  capMarkers: { x: number; y: number; label: string; far: boolean; color?: string }[];
  capLines?: { rgb: string; pts: { x: number; y: number }[] }[];
  trailLines?: { rgb: string; pts: { x: number; y: number }[] }[]; // PHASE26_PDFMAP: walked path
  trailEnds?: { start: { x: number; y: number }; end: { x: number; y: number } };
  gapLines?: { x1: number; y1: number; x2: number; y2: number }[]; // PHASE28_GAPS: no GPS signal for more than 5 minutes
}

// PHASE27_TILES: one budget for the whole report. A tile that was already downloaded for an earlier map is reused (costs nothing).
export interface TileCtx { cache: Map<string, Promise<Uint8Array | null>>; left: number; mapsLeft: number; }

export async function loadRouteMapSpec(src: string, noTiles = false, ctx?: TileCtx): Promise<PdfMap | null> {
  try {
    const u = new URL(src);
    if (u.searchParams.has('incident')) {
      const pts = (u.searchParams.get('incident') || '').split(';').map(v => v.split(',').map(Number)).filter(v => v.length === 3 && v.every(Number.isFinite) && Math.abs(v[0]) <= 90 && Math.abs(v[1]) <= 180);
      if (!pts.length) return null;
      const w = 660, h = 320;
      const merc = (lat: number) => {
        const r = Math.max(-85.05112878, Math.min(85.05112878, lat)) * Math.PI / 180;
        return (1 - Math.asinh(Math.tan(r)) / Math.PI) / 2;
      };
      const anchor = pts[0][1];
      const coords = pts.map(p => ({ x: (anchor + ((((p[1] - anchor + 180) % 360) + 360) % 360) - 180 + 180) / 360, y: merc(p[0]), pin: p[2] }));
      const minX = Math.min(...coords.map(p => p.x)), maxX = Math.max(...coords.map(p => p.x));
      const minY = Math.min(...coords.map(p => p.y)), maxY = Math.max(...coords.map(p => p.y));
      let zoom = 18;
      while (zoom > 0 && ((maxX-minX)*256*2**zoom > w-100 || (maxY-minY)*256*2**zoom > h-100)) zoom--;
      const n = 2**zoom, size = n*256;
      const left = (minX+maxX)/2*size-w/2, top = (minY+maxY)/2*size-h/2;
      const tiles: PdfMap['tiles'] = [];
      const jobs: Promise<void>[] = [];
      for (let tx=Math.floor(left/256); tx<Math.ceil((left+w)/256); tx++) {
        for (let ty=Math.floor(top/256); ty<Math.ceil((top+h)/256); ty++) {
          if (ty<0 || ty>=n) continue;
          const wrapped = ((tx%n)+n)%n;
          jobs.push((async () => {
            try {
              const r = await fetch(`https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/${zoom}/${ty}/${wrapped}`, { signal: AbortSignal.timeout(5000) });
              if (!r.ok) return;
              const bytes = new Uint8Array(await r.arrayBuffer());
              if (bytes.length <= 512*1024 && bytes[0]===255 && bytes[1]===216) tiles.push({x: Math.round(tx*256-left), y: Math.round(ty*256-top), jpeg: bytes});
            } catch { /* coordinate fallback */ }
          })());
        }
      }
      await Promise.all(jobs);
      const complete = jobs.length > 0 && tiles.length === jobs.length;
      return { w, h, incidentMap: true, mapNote: complete ? 'Imagery: Esri and imagery contributors' : 'Basemap unavailable or incomplete - GPS coordinate plot', tiles: complete ? tiles : [], rings: [], qrLine: [], capLine: [], drifts: [], qrMarkers: [], capMarkers: coords.map(p => ({x:p.x*size-left,y:p.y*size-top,label:'Pin '+p.pin,far:true})) };
    }

    const parse = (raw: string | null) => String(raw || '').split(';').map((i) => i.trim()).filter(Boolean).map((i) => {
      const [la, ln, dr, qi, cl] = i.split(',');
      return { lat: Number(la), lng: Number(ln), drift: dr != null ? Number(dr) : 0, qrIdx: qi != null ? Number(qi) : -1, color: /^[0-9a-f]{6}$/i.test(cl || '') ? '#' + cl : '' };
    }).filter((p) => Number.isFinite(p.lat) && Number.isFinite(p.lng) && p.lat !== 0 && p.lng !== 0);

    const qr = parse(u.searchParams.get('qr')), cap = parse(u.searchParams.get('cap'));
    // PHASE26_PDFMAP: walked path, and a frame that fits every point (same rules as the web map)
    const trailAll = String(u.searchParams.get('trail') || '').split('|').filter(Boolean).map((g) => {
      const cut = g.indexOf(':');
      const col = cut > 0 ? g.slice(0, cut) : '';
      const pts = (cut > 0 ? g.slice(cut + 1) : g).split(';').map((it) => it.split(',').map(Number))
        .filter((a) => a.length === 2 && Number.isFinite(a[0]) && Number.isFinite(a[1]) && a[0] !== 0 && a[1] !== 0)
        .map((a) => ({ lat: a[0], lng: a[1] }));
      return { color: /^[0-9a-f]{6}$/i.test(col) ? '#' + col : '#2563eb', pts, gap: col === 'gap' };
    }).filter((g) => g.pts.length > 1);
    const trailGroups = trailAll.filter((g) => !g.gap).slice(0, 40); // PHASE28_GAPS
    const gapGroups = trailAll.filter((g) => g.gap).slice(0, 20);
    const all = [...qr, ...cap, ...trailGroups.flatMap((g) => g.pts), ...gapGroups.flatMap((g) => g.pts)];
    if (all.length === 0) return null;

    const W = 660;
    const bMinLat = Math.min(...all.map((p) => p.lat)), bMaxLat = Math.max(...all.map((p) => p.lat));
    const bMinLng = Math.min(...all.map((p) => p.lng)), bMaxLng = Math.max(...all.map((p) => p.lng));
    const cLat = (bMinLat + bMaxLat) / 2;
    const cLng = (bMinLng + bMaxLng) / 2;
    const PAD_X = 34, PAD_TOP = 46, PAD_BOT = 46; // room for the stop labels above a point and the drift badge + caption bar below
    const wxz = (lng: number, zz: number) => ((lng + 180) / 360) * Math.pow(2, zz) * 256;
    const wyz = (lat: number, zz: number) => { const r = (lat * Math.PI) / 180; return ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2) * Math.pow(2, zz) * 256; };
    const zFit = Math.min(19, Math.max(8, Number(u.searchParams.get('z') || 17)));
    const layout = (zStart: number) => {
      let zoom = zStart;
      const H = Math.min(440, Math.max(300, Math.ceil(wyz(bMinLat, zoom) - wyz(bMaxLat, zoom)) + PAD_TOP + PAD_BOT));
      while (zoom > 8 && ((wxz(bMaxLng, zoom) - wxz(bMinLng, zoom)) > W - 2 * PAD_X || (wyz(bMinLat, zoom) - wyz(bMaxLat, zoom)) > H - PAD_TOP - PAD_BOT)) zoom--;
      const n = Math.pow(2, zoom);
      const wx = (lng: number) => ((lng + 180) / 360) * n * 256;
      const wy = (lat: number) => {
        const r = (lat * Math.PI) / 180;
        return ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2) * n * 256;
      };
      const tlx = wx(cLng) - W / 2, tly = wy(cLat) - (PAD_TOP + (H - PAD_BOT)) / 2;
      const tileList: { tx: number; ty: number }[] = [];
      for (let tx = Math.floor(tlx / 256); tx <= Math.floor((tlx + W) / 256); tx++) for (let ty = Math.floor(tly / 256); ty <= Math.floor((tly + H) / 256); ty++) tileList.push({ tx, ty });
      return { zoom, H, n, wx, wy, tlx, tly, tileList };
    };
    let service = u.searchParams.get('style') === 'street' ? 'World_Street_Map' : 'World_Imagery';
    let L = layout(zFit);
    let skipTiles = noTiles;
    if (ctx && !noTiles) {
      // choose the sharpest zoom whose NEW downloads fit this map's share of the budget; zoom out (at most 1 level - PHASE27B_BACK) to need fewer tiles
      const fresh = (l: ReturnType<typeof layout>) => l.tileList.filter((t) => !ctx.cache.has(`${service}/${l.zoom}/${t.tx}/${t.ty}`)).length;
      const share = Math.max(6, Math.ceil(ctx.left / Math.max(1, ctx.mapsLeft)));
      let best = L, bestFresh = fresh(L);
      for (let k = 0; k < 1 && bestFresh > share; k++) {
        const l2 = layout(Math.max(8, L.zoom - 1));
        if (l2.zoom === L.zoom) break;
        L = l2; const f = fresh(L);
        if (f < bestFresh) { best = L; bestFresh = f; }
      }
      L = best;
      if (bestFresh > ctx.left) skipTiles = true;
    }
    const { zoom, H, n, wx, wy, tlx, tly } = L;
    const X = (lng: number) => Math.round(wx(lng) - tlx), Y = (lat: number) => Math.round(wy(lat) - tly);

    const fetchTiles = async (service: string) => {
    const tiles: PdfMap['tiles'] = [];
    const jobs: Promise<void>[] = [];
    for (const { tx, ty } of L.tileList) {
        const dx = Math.round(tx * 256 - tlx), dy = Math.round(ty * 256 - tly);
        const key = `${service}/${zoom}/${tx}/${ty}`;
        let p = ctx ? ctx.cache.get(key) : undefined;
        if (!p) {
          if (ctx) ctx.left--;
          p = fetch(`https://server.arcgisonline.com/ArcGIS/rest/services/${service}/MapServer/tile/${zoom}/${ty}/${tx}`, { signal: AbortSignal.timeout(5000) })
            .then(async (r) => {
              if (!r.ok) return null;
              const b = new Uint8Array(await r.arrayBuffer());
              return b.length <= 524288 && b[0] === 0xff && b[1] === 0xd8 ? b : null;
            })
            .catch(() => null);
          if (ctx) ctx.cache.set(key, p);
        }
        jobs.push(p.then((b) => { if (b) tiles.push({ x: dx, y: dy, jpeg: b, key }); }));
    }
    await Promise.all(jobs);
    return tiles.length === jobs.length ? tiles : [];
    };
    let tiles: PdfMap['tiles'] = skipTiles ? [] : await fetchTiles(service); // PHASE27_TILES: skipTiles = no downloads (budget used up)
    if (!ctx && !skipTiles && !tiles.length && service === 'World_Imagery') { service = 'World_Street_Map'; tiles = await fetchTiles(service); }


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
      mapNote: skipTiles ? 'Route plot without satellite background (download limit of this report reached)' : tiles.length ? (service === 'World_Imagery' ? 'Satellite imagery: Esri World Imagery' : 'Street map: Esri World Street Map') : 'Basemap unavailable - coordinate overlay only',
      rings: qr.map((p) => ({ x: X(p.lng), y: Y(p.lat), r: ringR })),
      qrLine: qr.map((p) => ({ x: X(p.lng), y: Y(p.lat) })),
      capLine: cap.map((p) => ({ x: X(p.lng), y: Y(p.lat) })),
      drifts,
      gapLines: gapGroups.map((g) => ({ x1: X(g.pts[0].lng), y1: Y(g.pts[0].lat), x2: X(g.pts[g.pts.length - 1].lng), y2: Y(g.pts[g.pts.length - 1].lat) })),
      trailLines: trailGroups.map((g) => ({ rgb: g.color, pts: g.pts.map((p) => ({ x: X(p.lng), y: Y(p.lat) })) })),
      trailEnds: trailGroups.length ? { start: { x: X(trailGroups[0].pts[0].lng), y: Y(trailGroups[0].pts[0].lat) }, end: { x: X(trailGroups[trailGroups.length - 1].pts[trailGroups[trailGroups.length - 1].pts.length - 1].lng), y: Y(trailGroups[trailGroups.length - 1].pts[trailGroups[trailGroups.length - 1].pts.length - 1].lat) } } : undefined,
      qrMarkers: qr.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'QR #' + (i + 1) })),
      capLines: (() => { const g = new Map<string, { x: number; y: number }[]>(); cap.forEach((p) => { const k = p.color || '#2563eb'; g.set(k, [...(g.get(k) || []), { x: X(p.lng), y: Y(p.lat) }]); }); return [...g.entries()].map(([k, pts]) => ({ rgb: hexRgb(k) || '0.15 0.39 0.92', pts })); })(),
      capMarkers: cap.map((p, i) => ({ x: X(p.lng), y: Y(p.lat), label: 'Cap #' + (i + 1) + (cap.length > 1 && i === 0 ? ' START' : cap.length > 1 && i === cap.length - 1 ? ' END' : '') + (p.color && p.drift > 50 ? ' !' : ''), far: p.drift > 50, color: p.color || undefined })),
    };
  } catch {
    return null;
  }
}

// PHASE33_MAPS: a finished map as one file: [length][JSON of the drawing][satellite pictures]
export function encodeSavedMap(map: PdfMap, src: string): Uint8Array {
  const head = new TextEncoder().encode(JSON.stringify({ v: 1, src, map: { ...map, tiles: map.tiles.map((t) => ({ x: t.x, y: t.y, key: t.key, len: t.jpeg.length })) } }));
  const out = new Uint8Array(4 + head.length + map.tiles.reduce((n, t) => n + t.jpeg.length, 0));
  new DataView(out.buffer).setUint32(0, head.length);
  out.set(head, 4);
  let at = 4 + head.length;
  for (const t of map.tiles) { out.set(t.jpeg, at); at += t.jpeg.length; }
  return out;
}

/** Reads a saved map and paints it in `color` (the guard's colour of this report). `shared` keeps every satellite picture once. */
export function decodeSavedMap(buf: Uint8Array, color: string, shared: Map<string, Uint8Array>): { map: PdfMap; src: string } | null {
  if (buf.length < 8) return null;
  const n = new DataView(buf.buffer, buf.byteOffset, buf.byteLength).getUint32(0);
  if (n < 2 || 4 + n > buf.length) return null;
  const h = JSON.parse(new TextDecoder().decode(buf.subarray(4, 4 + n)));
  if (h.v !== 1 || !h.map || !Array.isArray(h.map.tiles)) return null;
  let at = 4 + n;
  const tiles: PdfMap['tiles'] = [];
  for (const t of h.map.tiles) {
    const end = at + Number(t.len);
    if (!(end <= buf.length)) return null; // incomplete file
    let jpeg = t.key ? shared.get(t.key) : undefined;
    if (!jpeg) { jpeg = buf.slice(at, end); if (t.key) shared.set(t.key, jpeg); }
    tiles.push({ x: t.x, y: t.y, key: t.key, jpeg });
    at = end;
  }
  const map: PdfMap = { ...h.map, tiles };
  const rgb = hexRgb(color);
  for (const m of map.capMarkers) m.color = color;
  for (const l of map.capLines || []) if (rgb) l.rgb = rgb;
  for (const l of map.trailLines || []) l.rgb = color;
  return { map, src: String(h.src).split('2563eb').join(color.replace('#', '')) };
}

export async function collectReportMaps(html: string, tileLimit = 36, ready: Record<string, PdfMap> = {}): Promise<Record<string, PdfMap>> {
  const out: Record<string, PdfMap> = {};
  const re = /<img\b[^>]*\bsrc\s*=\s*"([^"]*route-map\.svg[^"]*)"/gi;
  let m: RegExpExecArray | null, n = 0;
  const seen = new Set<string>();
  while ((m = re.exec(html))) { const s0 = decode(m[1]); if (!s0.includes("?incident=") && !ready[s0]) seen.add(s0); }
  // PHASE27_TILES: all route maps (max 12) share ONE download budget of 36 tiles (Free plan: 50 outside requests per run); tiles are reused between maps
  const ctx: TileCtx = { cache: new Map(), left: tileLimit, mapsLeft: Math.min(MAX_NEW_MAPS, seen.size) };
  while ((m = re.exec(html))) {
    const src = decode(m[1]);
    const isIncident = src.includes("?incident=");
    if (!out[src] && ready[src]) { out[src] = ready[src]; continue; } // PHASE33_MAPS: saved map, nothing to download
    if (out[src] || (n >= MAX_NEW_MAPS && !isIncident)) continue;
    const spec = await loadRouteMapSpec(src, false, isIncident ? undefined : ctx);
    if (!isIncident) ctx.mapsLeft = Math.max(0, ctx.mapsLeft - 1);
    if (spec) { out[src] = spec; if (!isIncident) n++; }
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

  const tileIds = new Map<Uint8Array, string | null>(); // PHASE27_TILES: a tile used by several maps is embedded once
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
    o.push(`BT /F1 7.8 Tf 0.78 0.83 0.90 rg ${leftOffset} ${by + 12} Td (${esc(toWin('Route-Wise GPS Audit  |  Incident Log'))}) Tj ET`);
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
      // keep a heading together with the start of its table, or with its caption line + map (PHASE26B_KEEP)
      const nb: any = blocks[bi + 1], nb2: any = blocks[bi + 2];
      const mapOf: any = nb && nb.kind === 'p' && nb2 && nb2.kind === 'img' ? maps[nb2.src] : nb && nb.kind === 'img' ? maps[nb.src] : null;
      const keep = nb && nb.kind === 'table' ? 64 : mapOf ? (nb.kind === 'p' ? 18 : 0) + Math.min(1, CWID / mapOf.w) * mapOf.h + 12 : 0;
      need(lines.length * 14 + 14 + keep);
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
        let tid = tileIds.get(t.jpeg);
        if (tid === undefined) { tid = registerAsset({ bytes: t.jpeg, format: 'jpeg', width: 256, height: 256, colorType: 2 }); tileIds.set(t.jpeg, tid); }
        if (tid) o.push(`q ${(256 * sc).toFixed(3)} 0 0 ${(256 * sc).toFixed(3)} ${px(t.x)} ${py(t.y + 256)} cm ${tid} Do Q`);
      }
      for (const r of mp.rings) o.push(`0.02 0.59 0.41 RG 1.2 w [4 3] 0 d ${circle(x0 + r.x * sc, yb + (mp.h - r.y) * sc, r.r * sc)} S [] 0 d`);
      const poly = (pts: { x: number; y: number }[], rgb: string, dash: boolean, w: number) => {
        if (pts.length < 2) return;
        o.push(`${rgb} RG ${w} w ${dash ? '[6 4] 0 d' : '[] 0 d'} ${px(pts[0].x)} ${py(pts[0].y)} m ` + pts.slice(1).map((p) => `${px(p.x)} ${py(p.y)} l`).join(' ') + ' S [] 0 d');
      };
      for (const g of mp.trailLines || []) { poly(g.pts, '1 1 1', false, 5.2); poly(g.pts, hexRgb(g.rgb) || '0.15 0.39 0.92', false, 2.6); } // PHASE26_PDFMAP: walked path
      for (const g of mp.gapLines || []) { // PHASE28_GAPS: dotted = the phone sent no GPS here
        o.push(`1 1 1 RG 4.2 w [] 0 d ${px(g.x1)} ${py(g.y1)} m ${px(g.x2)} ${py(g.y2)} l S`);
        o.push(`0.2 0.25 0.33 RG 2.2 w 1 J [0.1 5] 0 d ${px(g.x1)} ${py(g.y1)} m ${px(g.x2)} ${py(g.y2)} l S [] 0 d 0 J`);
      }
      if (mp.trailEnds) {
        o.push(`0.09 0.64 0.29 rg 1 G 1.2 w ${circle(x0 + mp.trailEnds.start.x * sc, yb + (mp.h - mp.trailEnds.start.y) * sc, 5 * sc)} B`);
        o.push(`0.86 0.15 0.15 rg 1 G 1.2 w ${circle(x0 + mp.trailEnds.end.x * sc, yb + (mp.h - mp.trailEnds.end.y) * sc, 5 * sc)} B`);
      }
      poly(mp.qrLine, '0.02 0.59 0.41', true, 1.6);
      if (!(mp.trailLines && mp.trailLines.length)) { // PHASE29_LINES: with a walked path the capture line is not drawn (it looked like a second path)
        if (mp.capLines && mp.capLines.length) { for (const g of mp.capLines) poly(g.pts, g.rgb, false, 1.8); } else poly(mp.capLine, '0.15 0.39 0.92', false, 1.8);
      }
      for (const d of mp.drifts) poly([{ x: d.x1, y: d.y1 }, { x: d.x2, y: d.y2 }], '0.86 0.15 0.15', true, 1.3);
      const label = (cx: number, cy: number, w: number, h: number, txt: string, rgb: string, fs: number) => {
        const bx = x0 + (cx - w / 2) * sc, by = yb + (mp.h - cy - h / 2) * sc;
        o.push(`${rgb} rg 1 G 0.8 w ${bx.toFixed(2)} ${by.toFixed(2)} ${(w * sc).toFixed(2)} ${(h * sc).toFixed(2)} re B`);
        const twd = tw(toWin(txt), fs * sc, true);
        o.push(`BT /F2 ${(fs * sc).toFixed(2)} Tf 1 g ${(bx + (w * sc - twd) / 2).toFixed(2)} ${(by + (h * sc) / 2 - fs * sc * 0.35).toFixed(2)} Td (${esc(toWin(txt))}) Tj ET`);
      };
      for (const m of mp.capMarkers) { // PHASE29_LINES: capture dots first, so a dot never covers the text of a label
        const dcol = (m.color && hexRgb(m.color)) || (m.far ? '0.86 0.15 0.15' : '0.15 0.39 0.92');
        o.push(`${dcol} rg 1 G 0.8 w ${circle(x0 + m.x * sc, yb + (mp.h - m.y) * sc, 4 * sc)} B`);
      }
      // PHASE27B_BACK: labels sit where they always did (on / just above their point); the map and the lines stay readable
      for (const d of mp.drifts) label((d.x1 + d.x2) / 2, (d.y1 + d.y2) / 2 + 13, Math.max(32, d.label.length * 6.2 + 8), 13, d.label, '0.57 0.25 0.05', 8);
      for (const m of mp.qrMarkers) label(m.x, m.y, 42, 16, m.label, '0.02 0.59 0.41', 8);
      const occupied: {x:number;y:number}[] = [];
      for (const m of mp.capMarkers) {
        const col = (m.color && hexRgb(m.color)) || (m.far ? '0.86 0.15 0.15' : '0.15 0.39 0.92');
        if (mp.incidentMap) {
          let lx=m.x, ly=m.y-22;
          outer: for (let ring=0;ring<8;ring++) {
            for (let k=0;k<8;k++) {
              const x=Math.max(25,Math.min(mp.w-25,m.x+ring*48*Math.cos(k*Math.PI/4)));
              const yy=Math.max(12,Math.min(mp.h-30,m.y-22+ring*22*Math.sin(k*Math.PI/4)));
              if (!occupied.some(p=>Math.abs(p.x-x)<46 && Math.abs(p.y-yy)<17)) {lx=x;ly=yy;break outer;}
            }
          }
          occupied.push({x:lx,y:ly});
          poly([{x:m.x,y:m.y},{x:lx,y:ly}], '0.86 0.15 0.15', false, 0.8);
          label(lx,ly,44,15,m.label,col,8);
        } else label(m.x, m.y - 22, Math.max(44, m.label.length * 5.2 + 10), 15, m.label, col, 8);
      }
      if (mp.mapNote) label(mp.w/2, mp.h-10, mp.w-4, 16, mp.mapNote, '0.15 0.20 0.27', 9);
      o.push('Q');
      o.push(`0.75 0.80 0.86 RG 0.8 w ${x0} ${yb.toFixed(2)} ${(mp.w * sc).toFixed(2)} ${hh.toFixed(2)} re S`);
      y = yb - 8;
    } else if (b.kind === 'photo_grid') {
      const cols = 3;
      const gap = 8;
      const cardW = (CWID - gap * (cols - 1)) / cols;
      const cardH = b.variant === 'incident' ? 112 : 90;
      const imgSize = b.variant === 'incident' ? 76 : 54;

      const lookupPhotoAsset = (photosByUrl: Record<string, PdfImageAsset> | undefined, src?: unknown): PdfImageAsset | null => {
        if (!photosByUrl || typeof src !== 'string' || !src) return null;
        const candidates = [src];
        try {
          const decoded = decodeURIComponent(src);
          if (decoded !== src) candidates.push(decoded);
        } catch {}
        for (const candidate of candidates) {
          if (photosByUrl[candidate]) return photosByUrl[candidate];
          try {
            const u = new URL(candidate, 'https://rakshak.local');
            if (photosByUrl[u.href]) return photosByUrl[u.href];
            if (photosByUrl[u.pathname]) return photosByUrl[u.pathname];
          } catch {}
        }
        return null;
      };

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

          const id1 = registerAsset(lookupPhotoAsset(assets.photosByUrl, item.img1 || (item as any).selfie));
          const imgY = cy + 16;

          if (b.variant === 'incident') {
            const ix = cx + (cardW - imgSize) / 2;
            rect(ix, imgY, imgSize, imgSize, '0.94 0.95 0.97', '0.80 0.84 0.88');
            if (id1) ops().push(`q ${imgSize} 0 0 ${imgSize} ${ix} ${imgY} cm ${id1} Do Q`);
            else text('No Photo Attached', ix + 10, imgY + 34, 6.5, false, '0.5 0.55 0.6');
            text(item.img1Label || 'Incident Evidence', cx + 8, cy + 6, 6.5, true, '0.76 0.25 0.05');
          } else {
            const id2 = registerAsset((item.img2 || (item as any).location) ? lookupPhotoAsset(assets.photosByUrl, item.img2 || (item as any).location) : null);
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
            const L = Math.max(0, ...c.lines.map((l) => Math.min(l.length, 32))) + (c.head ? 4 : 0) + (c.dot ? 3 : 0);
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
        const laid: { x: number; w: number; lines: string[]; bg?: string; fg?: string; mark?: string; dot?: string; bar?: number; barColor?: string; inset: number }[] = [];
        let x = M;
        for (const c of r.cells) {
          const w = colW.slice(ci, ci + c.span).reduce((a, v) => a + v, 0);
          const size = isHead || c.head ? 7.8 : 8.2;
          const inset = c.dot ? 10 : c.mark ? (c.mark === 'warn' ? 22 : 14) : 0;
          const lines = c.lines.flatMap((l) => wrap(l, w - 8 - inset, size, isHead || c.head || !!(c.bg && c.fg)));
          laid.push({ x, w, lines: lines.length ? lines : [''], bg: c.bg, fg: c.fg, mark: c.mark, dot: c.dot, bar: c.bar, barColor: c.barColor, inset });
          x += w;
          ci += c.span;
        }
        const h = Math.max(...laid.map((c) => c.lines.length)) * 10.5 + 7;
        if (need(h) && header && !isHead && r !== header) drawRow(header, true, 0);
        const top = y;
        const isHeaderRow = isHead || r.cells.every((c) => c.head);
        const fillRgb = isHeaderRow ? '0.92 0.95 0.98' : (rowIdx % 2 === 1 ? '0.985 0.99 0.995' : '1 1 1');
        for (const c of laid) {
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
          if (c.bar != null && Number.isFinite(c.bar)) {
            const bw = c.w - 8, pct = Math.max(0, Math.min(100, c.bar));
            ops().push(`0.886 0.910 0.941 rg ${(c.x + 4).toFixed(1)} ${(top - h + 2).toFixed(1)} ${bw.toFixed(1)} 2.6 re f`);
            if (pct > 0) ops().push(`${hexRgb(c.barColor) || '0.15 0.39 0.92'} rg ${(c.x + 4).toFixed(1)} ${(top - h + 2).toFixed(1)} ${(bw * pct / 100).toFixed(1)} 2.6 re f`);
          }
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
    p.push(`BT /F1 7.0 Tf 0.45 0.50 0.58 rg ${M} 12 Td (${esc(toWin('Page ' + (i + 1) + ' of ' + totalPages + '   •   https://sitp.in/'))}) Tj ET`);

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
