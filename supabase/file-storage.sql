-- =====================================================================
-- eGRC Platform: file storage integration (Google Drive / Nextcloud)
-- Run once in Supabase → SQL Editor. Safe to run again.
-- Credentials for Drive and Nextcloud live here, encrypted by the
-- egrc-files Edge Function. No policy is granted, so with RLS on only the
-- function (service role) can read or write this table: never the browser.
-- =====================================================================
create table if not exists public.egrc_secrets (
  name        text primary key,
  value       text not null,          -- AES-GCM sealed by the function
  updated_at  timestamptz not null default now()
);
alter table public.egrc_secrets enable row level security;
revoke all on public.egrc_secrets from anon, authenticated;

-- The function checks that a file is referenced by an attachment record
-- before it opens or removes it; this keeps that lookup fast.
create index if not exists egrc_records_attach_asset
  on public.egrc_records ((data->>'assetId')) where path = 'attachments';
