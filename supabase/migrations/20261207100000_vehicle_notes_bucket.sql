-- The vehicle notes screen uploads photos to this bucket and shows them with
-- public URLs, like product and brand images. Only the access policies were
-- created before (20260308171000); the bucket itself was never created.
INSERT INTO storage.buckets (
    id,
    name,
    public,
    file_size_limit,
    allowed_mime_types
)
VALUES (
    'vehicle-notes',
    'vehicle-notes',
    true,
    10485760,
    ARRAY['image/*']::TEXT[]
)
ON CONFLICT (id) DO UPDATE
SET public = true,
    file_size_limit = EXCLUDED.file_size_limit,
    allowed_mime_types = EXCLUDED.allowed_mime_types;
