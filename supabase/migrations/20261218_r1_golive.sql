-- =====================================================================
-- eGRC Platform: Release 1 "go-live ready" (18 Dec 2026)
-- Run after setup.sql. Safe to run again.
--
--  1. Module roles enforced by the database (not only the app)
--  2. Multi-factor sign-in required for every data call (aal2)
--  3. Tamper-proof audit trail (append-only, hash-chained, server-stamped)
--  4. Activity log entries can be added but never changed or removed
--  5. File storage: uploads need a write role; delete only by uploader/admin
--  6. Check-out locks capped at 8 hours
--  7. Nightly in-database snapshots (last 7 kept)
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- 1. Module roles ----------
-- The app keeps two things in sync whenever a platform admin has it open:
--   config/rolecat  {paths: {<collection path>: {w: [modules] | "any" | "active", r?: [modules]}}}
--   members/<uid>.eff  {<module>: [permissions]}   (effective permissions per module)
-- Both live on admin-only paths, so nobody can raise their own rights.

create or replace function public.egrc_admin_path(p text, i text) returns boolean
language sql immutable set search_path = public as $$
  select p = 'members'
      or (p = 'config' and i in ('org', 'roles', 'integrations', 'security', 'accessreview', 'rolecat'));
$$;

-- Multi-factor: every data call must come from a session that passed MFA.
create or replace function public.egrc_mfa_ok() returns boolean
language sql stable set search_path = public as $$
  select coalesce(auth.jwt()->>'aal', '') = 'aal2';
$$;

create or replace function public.egrc_is_active() returns boolean
language sql stable security definer set search_path = public as $$
  select egrc_mfa_ok() and (egrc_is_owner() or exists (
    select 1 from egrc_records
    where path = 'members' and id = auth.uid()::text
      and data->>'status' = 'active'));
$$;

create or replace function public.egrc_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select egrc_mfa_ok() and (egrc_is_owner() or exists (
    select 1 from egrc_records
    where path = 'members' and id = auth.uid()::text
      and data->>'status' = 'active' and data->>'platformRole' = 'admin'));
$$;

-- The rule for a collection path, from config/rolecat.
create or replace function public.egrc_rule(p text) returns jsonb
language sql stable security definer set search_path = public as $$
  select data->'paths'->p from egrc_records where path = 'config' and id = 'rolecat';
$$;

-- Does the caller hold a permission that changes data (anything but view/export/log/research)
-- in one of these modules (mods = jsonb array), or in any module (mods = null)?
create or replace function public.egrc_has_write(mods jsonb) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from egrc_records m,
         jsonb_each(case when jsonb_typeof(m.data->'eff') = 'object' then m.data->'eff' else '{}'::jsonb end) e(mod, perms),
         jsonb_array_elements_text(case when jsonb_typeof(e.perms) = 'array' then e.perms else '[]'::jsonb end) p(perm)
    where m.path = 'members' and m.id = auth.uid()::text and m.data->>'status' = 'active'
      and p.perm not in ('view', 'export', 'log', 'research')
      and (mods is null
           or mods ? e.mod
           -- "mod+" : another module that may also write here, with a working right in it
           or (mods ? (e.mod || '+') and p.perm in ('create', 'edit', 'assess', 'conduct', 'map', 'treat', 'update'))));
$$;

-- Does the caller hold any role at all in one of these modules?
create or replace function public.egrc_has_role(mods jsonb) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from egrc_records m,
         jsonb_each(case when jsonb_typeof(m.data->'eff') = 'object' then m.data->'eff' else '{}'::jsonb end) e(mod, perms)
    where m.path = 'members' and m.id = auth.uid()::text and m.data->>'status' = 'active'
      and mods ? e.mod and jsonb_typeof(e.perms) = 'array' and jsonb_array_length(e.perms) > 0);
$$;

create or replace function public.egrc_can_write(p text, i text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare w jsonb;
begin
  if egrc_admin_path(p, i) then return egrc_is_admin(); end if;
  if p = 'presence' then return egrc_mfa_ok() and (i = auth.uid()::text or egrc_is_admin()); end if;
  if not egrc_is_active() then return false; end if;
  if p = 'audit' or egrc_is_admin() then return true; end if;
  w := egrc_rule(p)->'w';
  if w is null or w = '"any"'::jsonb then return egrc_has_write(null); end if;
  if w = '"active"'::jsonb then return true; end if;
  return egrc_has_write(w);
end $$;

create or replace function public.egrc_can_read(p text, i text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  if p in ('members', 'presence') and i = auth.uid()::text then return true; end if;
  if not egrc_is_active() then return false; end if;
  r := egrc_rule(p)->'r';
  if r is null or egrc_is_admin() then return true; end if;
  return egrc_has_role(r);
end $$;

drop policy if exists egrc_read   on public.egrc_records;
drop policy if exists egrc_insert on public.egrc_records;
drop policy if exists egrc_update on public.egrc_records;
drop policy if exists egrc_delete on public.egrc_records;

create policy egrc_read on public.egrc_records for select to authenticated
  using (public.egrc_can_read(path, id));
create policy egrc_insert on public.egrc_records for insert to authenticated
  with check (public.egrc_can_write(path, id));
-- The activity log is append-only: no one changes or removes an entry.
create policy egrc_update on public.egrc_records for update to authenticated
  using (path <> 'audit' and public.egrc_can_write(path, id))
  with check (path <> 'audit' and public.egrc_can_write(path, id));
create policy egrc_delete on public.egrc_records for delete to authenticated
  using (path <> 'audit' and public.egrc_can_write(path, id));

-- whoami also reports MFA, so the app can explain a refusal.
create or replace function public.egrc_whoami() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if egrc_mfa_ok() then
    insert into egrc_owner (singleton, user_id) values (true, auth.uid())
      on conflict (singleton) do nothing;
  end if;
  return jsonb_build_object(
    'id', auth.uid(),
    'mfa', egrc_mfa_ok(),
    'isOwner', egrc_is_owner(),
    'isAdmin', egrc_is_admin(),
    'isActive', egrc_is_active());
end $$;

-- ---------- 3. Tamper-proof audit trail ----------
create table if not exists public.egrc_audit_trail (
  seq       bigserial primary key,
  at        timestamptz not null default now(),
  actor     uuid,
  op        text not null,
  path      text not null,
  rid       text not null,
  changed   jsonb,          -- {field: {old, new}} for updates; the whole record for insert/delete
  prev_hash text,
  hash      text not null
);
alter table public.egrc_audit_trail enable row level security;
revoke all on public.egrc_audit_trail from anon, authenticated;
grant select on public.egrc_audit_trail to authenticated;
drop policy if exists egrc_trail_read on public.egrc_audit_trail;
create policy egrc_trail_read on public.egrc_audit_trail for select to authenticated
  using (public.egrc_is_admin());

create or replace function public.egrc_trail() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  p text; i text; ch jsonb; prev text; h text; nowt timestamptz := clock_timestamp();
begin
  p := coalesce(new.path, old.path); i := coalesce(new.id, old.id);
  if p in ('audit', 'presence') then return null; end if;
  if tg_op = 'UPDATE' then
    select coalesce(jsonb_object_agg(k, jsonb_build_object('old', old.data->k, 'new', new.data->k)), '{}'::jsonb)
      into ch
      from (select jsonb_object_keys(old.data) k union select jsonb_object_keys(new.data)) ks
     where (old.data->k) is distinct from (new.data->k) and k not in ('updatedAt', 'updatedBy');
    if ch = '{}'::jsonb then return null; end if;
  elsif tg_op = 'INSERT' then ch := new.data;
  else ch := old.data;
  end if;
  perform pg_advisory_xact_lock(7342001);
  select hash into prev from egrc_audit_trail order by seq desc limit 1;
  h := encode(digest(coalesce(prev, '') || '|' || nowt::text || '|' || coalesce(auth.uid()::text, '') || '|' ||
                     tg_op || '|' || p || '|' || i || '|' || ch::text, 'sha256'), 'hex');
  insert into egrc_audit_trail (at, actor, op, path, rid, changed, prev_hash, hash)
    values (nowt, auth.uid(), tg_op, p, i, ch, prev, h);
  return null;
end $$;
drop trigger if exists egrc_records_trail on public.egrc_records;
create trigger egrc_records_trail after insert or update or delete on public.egrc_records
  for each row execute function public.egrc_trail();

-- Nobody, admins included, may change or remove trail rows.
create or replace function public.egrc_trail_lock() returns trigger
language plpgsql set search_path = public as $$ begin raise exception 'The audit trail cannot be changed.'; end $$;
drop trigger if exists egrc_trail_lock on public.egrc_audit_trail;
create trigger egrc_trail_lock before update or delete on public.egrc_audit_trail
  for each row execute function public.egrc_trail_lock();
drop trigger if exists egrc_trail_lock_tr on public.egrc_audit_trail;
create trigger egrc_trail_lock_tr before truncate on public.egrc_audit_trail
  for each statement execute function public.egrc_trail_lock();

-- Check the chain: returns the first broken sequence number, or null when intact.
create or replace function public.egrc_trail_verify() returns bigint
language plpgsql stable security definer set search_path = public, extensions as $$
declare r record; prev text := null; h text;
begin
  if not egrc_is_admin() then raise exception 'Platform admins only.'; end if;
  for r in select * from egrc_audit_trail order by seq loop
    h := encode(digest(coalesce(prev, '') || '|' || r.at::text || '|' || coalesce(r.actor::text, '') || '|' ||
                       r.op || '|' || r.path || '|' || r.rid || '|' || r.changed::text, 'sha256'), 'hex');
    if h <> r.hash or r.prev_hash is distinct from prev then return r.seq; end if;
    prev := r.hash;
  end loop;
  return null;
end $$;

-- ---------- 4. Activity log entries: stamped by the server ----------
create or replace function public.egrc_audit_stamp() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.path = 'audit' then
    new.data := new.data || jsonb_build_object('by', coalesce(auth.uid()::text, new.data->>'by', ''), 'at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'));
  end if;
  return new;
end $$;
drop trigger if exists egrc_records_audit_stamp on public.egrc_records;
create trigger egrc_records_audit_stamp before insert on public.egrc_records
  for each row execute function public.egrc_audit_stamp();

-- ---------- 5. File storage ----------
drop policy if exists egrc_files_read   on storage.objects;
drop policy if exists egrc_files_write  on storage.objects;
drop policy if exists egrc_files_delete on storage.objects;
create policy egrc_files_read on storage.objects for select to authenticated
  using (bucket_id = 'egrc-files' and public.egrc_is_active());
create policy egrc_files_write on storage.objects for insert to authenticated
  with check (bucket_id = 'egrc-files' and public.egrc_is_active() and (public.egrc_is_admin() or public.egrc_has_write(null)));
create policy egrc_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'egrc-files' and public.egrc_is_active() and (owner_id = auth.uid()::text or public.egrc_is_admin()));

-- Files uploaded to Google Drive / Nextcloud through the egrc-files function.
-- Only files in this register can be opened or removed through the function.
create table if not exists public.egrc_files (
  id          text primary key,
  uploaded_by uuid,
  created_at  timestamptz not null default now()
);
alter table public.egrc_files enable row level security;
revoke all on public.egrc_files from anon, authenticated;

-- ---------- 6. Check-out locks: at most 8 hours ----------
create or replace function public.egrc_acquire(p_path text, p_holder text, p_ttl_ms integer)
returns boolean language plpgsql security definer set search_path = public as $$
declare ok boolean;
begin
  if not egrc_is_active() then return false; end if;
  insert into egrc_locks as l (path, holder, expires)
    values (p_path, left(p_holder, 200), now() + make_interval(secs => least(greatest(p_ttl_ms, 1000), 8 * 3600 * 1000) / 1000.0))
  on conflict (path) do update
    set holder = excluded.holder, expires = excluded.expires
    where l.expires < now() or l.holder = excluded.holder
  returning true into ok;
  return coalesce(ok, false);
end $$;

-- ---------- 7. Nightly snapshots (in-database, last 7 kept) ----------
-- The free plan has no automatic backups. This keeps a compressed copy of every
-- record each night, so an accidental bulk change or delete can be undone.
-- It is not an off-site backup: also download the JSON backup monthly.
create table if not exists public.egrc_snapshots (
  taken_at timestamptz primary key default now(),
  records  bigint not null,
  data     jsonb not null
);
alter table public.egrc_snapshots enable row level security;
revoke all on public.egrc_snapshots from anon, authenticated;

create or replace function public.egrc_snapshot() returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into egrc_snapshots (taken_at, records, data)
  select now(), count(*), coalesce(jsonb_agg(jsonb_build_object('path', path, 'id', id, 'data', data, 'updated_at', updated_at, 'updated_by', updated_by)), '[]'::jsonb)
    from egrc_records where path <> 'presence';
  delete from egrc_snapshots where taken_at not in (select taken_at from egrc_snapshots order by taken_at desc limit 7);
end $$;
revoke execute on function public.egrc_snapshot() from anon, authenticated, public;

create extension if not exists pg_cron;
do $$ begin
  perform cron.unschedule('egrc-nightly-snapshot');
exception when others then null;
end $$;
select cron.schedule('egrc-nightly-snapshot', '0 19 * * *', 'select public.egrc_snapshot()'); -- 02:00 Bangkok

-- ---------- Function access ----------
revoke execute on function public.egrc_mfa_ok(), public.egrc_rule(text), public.egrc_has_write(jsonb),
  public.egrc_has_role(jsonb), public.egrc_can_read(text, text), public.egrc_trail_verify() from anon, public;
grant execute on function public.egrc_mfa_ok(), public.egrc_rule(text), public.egrc_has_write(jsonb),
  public.egrc_has_role(jsonb), public.egrc_can_read(text, text), public.egrc_trail_verify() to authenticated;
revoke execute on function public.egrc_trail(), public.egrc_trail_lock(), public.egrc_audit_stamp() from anon, authenticated, public;
