-- Per-industry grace window for QR codes printed before a QR_SECRET rotation (Super Admin controlled).
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS qr_legacy_until timestamptz;
