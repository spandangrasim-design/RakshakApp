#!/usr/bin/env python3
from pathlib import Path
import re, sys, shutil, datetime
root=Path(sys.argv[1] if len(sys.argv)>1 else '.')
a=root/'backend/src/index.ts'; b=root/'backend/src/reports/pdf.ts'
x=a.read_text(); y=b.read_text()
def once(s, old, new):
    if s.count(old)!=1: raise SystemExit('Unexpected source version; no files changed: '+old[:100])
    return s.replace(old,new,1)
start='  const photosByUrl: Record<string, PdfImageAsset> = {};'
end='  return { clientLogo, appLogo, spandanLogo, photosByUrl };'
if x.count(start)!=1 or x.count(end)!=1 or x.index(start)>x.index(end): raise SystemExit('Unexpected collector; no files changed')
x=x[:x.index(start)]+'''  // Report attachments deliberately omit all patrol and incident evidence photos.
  console.info('report photo summary', { requested: 0, loaded: 0, disabled: true });
  return { clientLogo, appLogo, spandanLogo };'''+x[x.index(end)+len(end):]
x=once(x,'  tenantId: string,\n  html: string,\n  directPhotoUrls: string[] = []\n): Promise<PdfBrandingAssets>', '  tenantId: string\n): Promise<PdfBrandingAssets>')
x=once(x,'collectReportBrandingAndPhotos(env, getSupabase(env), tenantId, html)','collectReportBrandingAndPhotos(env, getSupabase(env), tenantId)')
x=once(x,'import { reportHtmlToPdfBase64, reportMailSummary,','import { stripReportEvidencePhotos, reportHtmlToPdfBase64, reportMailSummary,')
x=once(x,'  prebuiltPdfFilename?: string\n) {\n  try {','  prebuiltPdfFilename?: string\n) {\n  html = stripReportEvidencePhotos(html);\n  try {')
# Ignore externally prebuilt PDFs for this report policy, as they may include evidence.
x=once(x,'    let pdfContentBase64 = prebuiltPdfBase64;\n    if (!pdfContentBase64) {\n      pdfContentBase64 = await buildServerReportPdf(env, tenantId, html);\n    }','    const pdfContentBase64 = await buildServerReportPdf(env, tenantId, html);')
x=once(x,'  const maps = await collectReportMaps(html);','  html = stripReportEvidencePhotos(html);\n  const maps = await collectReportMaps(html);')
marker='export function parseReportHtml(html: string): Block[] {'
helper=r'''// Remove evidence-only wrappers before stripping comments (the closing marker is a comment).
export function stripReportEvidencePhotos(html: string): string {
  return html
    .replace(/<div\b[^>]*data-html-only="1"[^>]*>[\s\S]*?<\/div><!--end-html-only-->/gi, '')
    .replace(/<div\b[^>]*data-pdf-photos="[^"]*"[^>]*>\s*<\/div>/gi, '')
    .replace(/<h3\b[^>]*>\s*Incident Evidence Photographs\s*\(\d+\)\s*<\/h3>/gi, '')
    .replace(/<p\b[^>]*>No checkpoint photos captured for this route in the selected window\.<\/p>/gi, '')
    .replace(/GPS Map &amp; Checkpoint Visual Proofs/g, 'GPS Map');
}

'''
y=once(y,marker,helper+marker+'\n  html = stripReportEvidencePhotos(html);')
y=once(y,'Route-Wise GPS Audit  |  Photographic Proofs  |  Incident Log','Route-Wise GPS Audit  |  Incident Log')
# No writes until all expected anchors have been validated.
stamp=datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f'); backup=root/'phase18-no-photos-backup'/stamp; backup.mkdir(parents=True)
shutil.copy2(a,backup/'index.ts'); shutil.copy2(b,backup/'pdf.ts')
a.write_text(x); b.write_text(y)
print('Updated:',a,b,sep='\n'); print('Backups:',backup)
