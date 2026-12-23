-- Private media bucket for Track Biker / Track Manager.
-- This bucket is intentionally private. Only the backend's server-side
-- Supabase secret key may create signed URLs; never put that key in a mobile app.

begin;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'track-media',
  'track-media',
  false,
  15728640,
  array[
    'image/jpeg',
    'image/png',
    'image/webp',
    'audio/mpeg',
    'audio/mp4',
    'audio/aac',
    'audio/ogg',
    'audio/wav',
    'audio/webm'
  ]::text[]
)
on conflict (id) do update
set
  name = excluded.name,
  public = false,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

commit;
