-- =====================================================================
-- eGRC Platform: Supabase setup
-- Paste all of this into Supabase → SQL Editor → New query → Run.
-- After this file, run every file in supabase/migrations/ (oldest first).
-- Safe to run again: it only creates what is missing and replaces policies.
-- =====================================================================

-- ---------- 1. Tables ----------
-- Every record of every module lives here, keyed by its collection path
-- (for example 'modules/rsk/risks') and its id. The record itself is JSONB.
create table if not exists public.egrc_records (
  path        text        not null,
  id          text        not null,
  data        jsonb       not null default '{}'::jsonb,
  updated_at  timestamptz not null default now(),
  updated_by  uuid        default auth.uid(),
  primary key (path, id)
);
create index if not exists egrc_records_audit_at
  on public.egrc_records ((data->>'at') desc) where path = 'audit';

-- The platform owner: the first person who signs in and opens the app.
create table if not exists public.egrc_owner (
  singleton  boolean primary key default true check (singleton),
  user_id    uuid not null references auth.users(id) on delete cascade,
  claimed_at timestamptz not null default now()
);

-- Short-lived locks for document check-out.
create table if not exists public.egrc_locks (
  path     text primary key,
  holder   text not null,
  expires  timestamptz not null
);

-- Stamp who changed a record and when (cannot be faked from the browser).
create or replace function public.egrc_stamp() returns trigger
language plpgsql set search_path = public as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;
drop trigger if exists egrc_records_stamp on public.egrc_records;
create trigger egrc_records_stamp before insert or update on public.egrc_records
  for each row execute function public.egrc_stamp();

-- ---------- 2. Role helpers ----------
create or replace function public.egrc_is_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from egrc_owner where user_id = auth.uid());
$$;

create or replace function public.egrc_is_active() returns boolean
language sql stable security definer set search_path = public as $$
  select egrc_is_owner() or exists (
    select 1 from egrc_records
    where path = 'members' and id = auth.uid()::text
      and data->>'status' = 'active');
$$;

create or replace function public.egrc_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select egrc_is_owner() or exists (
    select 1 from egrc_records
    where path = 'members' and id = auth.uid()::text
      and data->>'status' = 'active' and data->>'platformRole' = 'admin');
$$;

-- Called by the app after sign-in. The first caller ever becomes the owner
-- (and the app then makes them platform admin).
create or replace function public.egrc_whoami() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    raise exception 'not signed in';
  end if;
  insert into egrc_owner (singleton, user_id) values (true, auth.uid())
    on conflict (singleton) do nothing;
  return jsonb_build_object(
    'id', auth.uid(),
    'isOwner', egrc_is_owner(),
    'isAdmin', egrc_is_admin(),
    'isActive', egrc_is_active());
end $$;

-- Document check-out lock.
create or replace function public.egrc_acquire(p_path text, p_holder text, p_ttl_ms integer)
returns boolean language plpgsql security definer set search_path = public as $$
declare ok boolean;
begin
  if not egrc_is_active() then return false; end if;
  insert into egrc_locks as l (path, holder, expires)
    values (p_path, p_holder, now() + make_interval(secs => greatest(p_ttl_ms, 1000) / 1000.0))
  on conflict (path) do update
    set holder = excluded.holder, expires = excluded.expires
    where l.expires < now() or l.holder = excluded.holder
  returning true into ok;
  return coalesce(ok, false);
end $$;

-- ---------- 3. Row-level security ----------
alter table public.egrc_records enable row level security;
alter table public.egrc_owner   enable row level security;
alter table public.egrc_locks   enable row level security;

revoke all on public.egrc_records, public.egrc_owner, public.egrc_locks from anon;
grant select, insert, update, delete on public.egrc_records to authenticated;
revoke all on public.egrc_owner, public.egrc_locks from authenticated;
revoke execute on function public.egrc_whoami(), public.egrc_acquire(text, text, integer) from anon, public;
grant execute on function public.egrc_whoami(), public.egrc_acquire(text, text, integer) to authenticated;

-- Paths only platform admins may change.
create or replace function public.egrc_admin_path(p text, i text) returns boolean
language sql immutable set search_path = public as $$
  select p = 'members'
      or (p = 'config' and i in ('org', 'roles', 'integrations', 'security', 'accessreview'));
$$;

drop policy if exists egrc_read   on public.egrc_records;
drop policy if exists egrc_insert on public.egrc_records;
drop policy if exists egrc_update on public.egrc_records;
drop policy if exists egrc_delete on public.egrc_records;

-- Read: active members read everything. Anyone signed in reads only their own
-- member and presence record (enough to see "Request access").
create policy egrc_read on public.egrc_records for select to authenticated using (
  public.egrc_is_active()
  or (path in ('members', 'presence') and id = auth.uid()::text)
);

-- Write rules, shared by insert and update.
create or replace function public.egrc_can_write(p text, i text) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when egrc_admin_path(p, i) then egrc_is_admin()
    when p = 'presence'        then i = auth.uid()::text or egrc_is_admin()
    when p = 'audit'           then egrc_is_active()
    else egrc_is_active()
  end;
$$;

create policy egrc_insert on public.egrc_records for insert to authenticated
  with check (public.egrc_can_write(path, id));

create policy egrc_update on public.egrc_records for update to authenticated
  using (public.egrc_can_write(path, id) and (path <> 'audit' or public.egrc_is_admin()))
  with check (public.egrc_can_write(path, id));

create policy egrc_delete on public.egrc_records for delete to authenticated
  using (case when path = 'audit' then public.egrc_is_admin()
              else public.egrc_can_write(path, id) end);

-- ---------- 4. Live updates ----------
do $$ begin
  alter publication supabase_realtime add table public.egrc_records;
exception when duplicate_object then null;
end $$;

-- ---------- 5. File attachments (Storage) ----------
insert into storage.buckets (id, name, public, file_size_limit)
values ('egrc-files', 'egrc-files', false, 20971520)
on conflict (id) do nothing;

drop policy if exists egrc_files_read   on storage.objects;
drop policy if exists egrc_files_write  on storage.objects;
drop policy if exists egrc_files_delete on storage.objects;
create policy egrc_files_read on storage.objects for select to authenticated
  using (bucket_id = 'egrc-files' and public.egrc_is_active());
create policy egrc_files_write on storage.objects for insert to authenticated
  with check (bucket_id = 'egrc-files' and public.egrc_is_active());
create policy egrc_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'egrc-files' and public.egrc_is_active());

-- ---------- 6. Function access: signed-in users only ----------
revoke execute on function public.egrc_is_owner(), public.egrc_is_active(), public.egrc_is_admin(),
  public.egrc_can_write(text, text), public.egrc_admin_path(text, text) from anon, public;
grant execute on function public.egrc_is_owner(), public.egrc_is_active(), public.egrc_is_admin(),
  public.egrc_can_write(text, text), public.egrc_admin_path(text, text) to authenticated;

-- Done. Check: select * from public.egrc_owner;  (empty until the first sign-in)

-- ---------- File storage integration (Google Drive / Nextcloud) ----------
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
