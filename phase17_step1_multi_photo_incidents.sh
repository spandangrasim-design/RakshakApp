#!/usr/bin/env bash
set -euo pipefail

echo "=== Phase 17 Step 1: Multi-Photo Support for Incident Reporting ==="

# 1. Create SQL migration
cat << 'EOF' > SQL/021_incident_multi_photos.sql
ALTER TABLE incidents
  ADD COLUMN IF NOT EXISTS photo_urls jsonb NOT NULL DEFAULT '[]'::jsonb;

UPDATE incidents
SET photo_urls = jsonb_build_array(photo_url)
WHERE photo_url IS NOT NULL
  AND photo_url <> ''
  AND (photo_urls IS NULL OR jsonb_array_length(photo_urls) = 0);
EOF
echo "[1/4] Created SQL/021_incident_multi_photos.sql"

# 2. Patch backend/src/index.ts to store & return photo_urls (up to 5 photos per incident)
node << 'NODE_BE'
const fs = require('fs');
let code = fs.readFileSync('backend/src/index.ts', 'utf8');

code = code.replace(
  'if (!allowed.incident_option_6_photo) body.photo_url = undefined;',
  'if (!allowed.incident_option_6_photo) { body.photo_url = undefined; body.photo_urls = undefined; }'
);

const oldStore = `const finalPhotoUrl = photo_url
      ? await storeImage(c.env.R2_BUCKET, url.origin, 'incidents', 'photo', photo_url)
      : null;`;

const newStore = `const rawPhotos: string[] = [];
    if (Array.isArray(body.photo_urls)) {
      for (const item of body.photo_urls.slice(0, 5)) {
        if (typeof item === 'string' && item.trim()) rawPhotos.push(item.trim());
      }
    }
    if (rawPhotos.length === 0 && typeof photo_url === 'string' && photo_url.trim()) {
      rawPhotos.push(photo_url.trim());
    }
    const storedPhotoUrls: string[] = [];
    for (const p of rawPhotos) {
      const up = await storeImage(c.env.R2_BUCKET, url.origin, 'incidents', 'photo', p);
      if (up) storedPhotoUrls.push(up);
    }
    const finalPhotoUrl = storedPhotoUrls[0] || null;`;

if (code.includes(oldStore)) {
  code = code.replace(oldStore, newStore);
}

code = code.replace(
  'photo_url: finalPhotoUrl,',
  'photo_url: finalPhotoUrl,\n      photo_urls: storedPhotoUrls,'
);

fs.writeFileSync('backend/src/index.ts', code, 'utf8');
console.log('[2/4] Patched backend/src/index.ts for multi-photo R2 uploads.');
NODE_BE

# 3. Patch rakshak_field/lib/screens/incident_screen.dart for multi-photo capture
node << 'NODE_FIELD'
const fs = require('fs');
const fpath = 'rakshak_field/lib/screens/incident_screen.dart';
if (fs.existsSync(fpath)) {
  let dart = fs.readFileSync(fpath, 'utf8');
  dart = dart.replace('Uint8List? _photo;', 'final List<Uint8List> _photos = [];');
  dart = dart.replace(
    `Future<void> _takePhoto() async {
    final bytes = await captureImage(context, title: 'Photo of the incident', startFront: false);
    if (bytes == null || !mounted) return;
    setState(() => _photo = bytes);
  }`,
    `Future<void> _takePhoto() async {
    if (_photos.length >= 5) {
      _toast('Maximum 5 photos allowed.');
      return;
    }
    final bytes = await captureImage(context, title: 'Photo \${_photos.length + 1} of the incident', startFront: false);
    if (bytes == null || !mounted) return;
    setState(() => _photos.add(bytes));
  }`
  );
  dart = dart.replace(
    /if \(_fields\.contains\('photo'\) && _photo != null\) \{\s*payload\['photo_url'\] = 'data:image\/jpeg;base64,\$\{base64Encode\(_photo!\)\}';\s*\}/,
    `if (_fields.contains('photo') && _photos.isNotEmpty) {
      final encodedList = _photos.map((b) => 'data:image/jpeg;base64,\${base64Encode(b)}').toList();
      payload['photo_url'] = encodedList.first;
      payload['photo_urls'] = encodedList;
    }`
  );
  fs.writeFileSync(fpath, dart, 'utf8');
  console.log('[3/4] Patched rakshak_field/lib/screens/incident_screen.dart');
}
NODE_FIELD

echo "[4/4] Run SQL/021_incident_multi_photos.sql in Supabase SQL Editor, then commit & push."