-- =====================================================================
-- Org units and sites are managed centrally in the Application Portal
-- (uinmgm-core, Admin page) and sent here on every change.
--
-- * egrc_core_sync(p_body, p_sig) receives the changes. It is callable with
--   the public key, so it trusts only a body signed with the shared secret
--   kept in Vault as core_sync_secret (HMAC-SHA256), at most 5 minutes old.
--   A record older than the one stored is skipped, so a late or repeated
--   send never undoes a newer change.
-- * egrc_core_guard keeps the core-owned fields as they are when anyone
--   saves a unit or site here, and stops units and sites being added or
--   deleted here. eGRC's own fields (unit head, site criticality, lease,
--   contacts and the rest) stay editable as before.
-- =====================================================================

create or replace function public.egrc_core_owned(p text) returns text[]
language sql immutable set search_path = public as $$
  select case p
    when 'units' then array['code', 'name', 'parent', 'email', 'description', 'docCode', 'coreAt']
    when 'modules/fac/sites' then array['ref', 'name', 'stype', 'status', 'unit', 'address', 'province', 'postcode',
                                        'country', 'lat', 'lng', 'coreAt']
  end;
$$;

create or replace function public.egrc_core_guard() returns trigger
language plpgsql set search_path = public as $$
declare k text; n jsonb;
begin
  -- the sync itself, and the SQL editor and server jobs (no signed-in user), are not limited here
  if current_setting('egrc.core_sync', true) = 'on' or auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    raise exception 'Units and sites are managed in the Application Portal (Admin). Make this change there.';
  end if;
  if tg_op = 'INSERT' then
    -- "insert or replace" on a record that exists: the update rule below decides
    if exists (select 1 from egrc_records r where r.path = new.path and r.id = new.id) then return new; end if;
    raise exception 'Units and sites are added in the Application Portal (Admin). They appear here within seconds.';
  end if;
  if (new.path, new.id) is distinct from (old.path, old.id) then raise exception 'A record cannot be moved.'; end if;
  n := new.data;
  foreach k in array egrc_core_owned(new.path) loop
    n := case when old.data ? k then jsonb_set(n, array[k], old.data -> k) else n - k end;
  end loop;
  new.data := n;
  return new;
end $$;

create trigger egrc_records_core before insert or update on public.egrc_records for each row
  when (new.path in ('units', 'modules/fac/sites')) execute function egrc_core_guard();
create trigger egrc_records_core_del before delete on public.egrc_records for each row
  when (old.path in ('units', 'modules/fac/sites')) execute function egrc_core_guard();

create or replace function public.egrc_core_sync(p_body text, p_sig text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  secret text; b jsonb; r jsonb; f jsonb; p text; cur jsonb; oldname text;
  applied int := 0; skipped int := 0;
  stamp text := to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
begin
  select s.decrypted_secret into secret from vault.decrypted_secrets s where s.name = 'core_sync_secret';
  if secret is null or length(secret) < 32 then raise exception 'Sync is not set up.' using errcode = '42501'; end if;
  if p_sig is null or encode(hmac(convert_to(p_body, 'UTF8'), convert_to(secret, 'UTF8'), 'sha256'), 'hex') <> lower(p_sig) then
    raise exception 'Bad signature.' using errcode = '42501';
  end if;
  b := p_body::jsonb;
  if abs(extract(epoch from now()) - coalesce((b ->> 'ts')::numeric, 0)) > 300 then
    raise exception 'This message is too old.' using errcode = '42501';
  end if;
  perform set_config('egrc.core_sync', 'on', true);

  for r in select * from jsonb_array_elements(coalesce(b -> 'records', '[]'::jsonb)) loop
    p := case r ->> 'kind' when 'unit' then 'units' when 'site' then 'modules/fac/sites' end;
    if p is null or coalesce(r ->> 'id', '') = '' or coalesce(r ->> 'core_at', '') = '' then continue; end if;
    select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb) into f
      from jsonb_each(coalesce(r -> 'fields', '{}'::jsonb)) e where e.key = any(egrc_core_owned(p));
    f := f || jsonb_build_object('coreAt', r ->> 'core_at');

    select x.data into cur from egrc_records x where x.path = p and x.id = r ->> 'id' for update;
    if cur is not null and coalesce(cur ->> 'coreAt', '') >= (r ->> 'core_at') then
      skipped := skipped + 1; continue;
    end if;
    if cur is null then
      insert into egrc_records (path, id, data)
      values (p, r ->> 'id', f || jsonb_build_object('createdAt', stamp, 'updatedAt', stamp));
    else
      oldname := cur ->> 'name';
      update egrc_records set data = cur || f || jsonb_build_object('updatedAt', stamp)
       where path = p and id = r ->> 'id';
      -- sites name their unit, so a renamed unit is renamed on its sites too
      if p = 'units' and f ? 'name' and oldname is distinct from (f ->> 'name') and coalesce(oldname, '') <> '' then
        update egrc_records set data = jsonb_set(data, '{unit}', to_jsonb(f ->> 'name'))
         where path = 'modules/fac/sites' and data ->> 'unit' = oldname;
      end if;
    end if;
    applied := applied + 1;
  end loop;
  return jsonb_build_object('applied', applied, 'skipped', skipped);
end $$;

revoke execute on function public.egrc_core_sync(text, text) from public;
grant execute on function public.egrc_core_sync(text, text) to anon, authenticated;
revoke execute on function public.egrc_core_guard(), public.egrc_core_owned(text) from public, anon;
grant execute on function public.egrc_core_owned(text) to authenticated;
