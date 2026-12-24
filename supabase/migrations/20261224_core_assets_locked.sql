-- Assets are managed only in the Assets platform (user's "Yes, set it up", Dec 24).
-- eGRC receives, read only:
--   * risk groups -> Asset groups (modules/ast/groups), with counts per group;
--   * only assets marked critical or holding personal data -> Asset register (systems);
--     an asset that stops qualifying is removed here;
--   * for leavers, how many assets they still hold -> staff.assetsHeld / assetsHeldList.
-- Nobody adds, changes or deletes assets or asset groups in eGRC any more.

create or replace function public.egrc_core_owned(p text)
returns text[] language sql immutable set search_path = 'public' as $$
  select case p
    when 'units' then array['code', 'name', 'parent', 'email', 'description', 'docCode', 'coreAt']
    when 'modules/fac/sites' then array['ref', 'name', 'stype', 'status', 'unit', 'address', 'province', 'postcode',
                                        'country', 'lat', 'lng', 'coreAt', 'lastMaintenance', 'lastMaintenanceRef',
                                        'maintOverdue', 'maintFailed30', 'maintAt']
    when 'systems' then array['ref', 'name', 'type', 'status', 'criticality', 'holdsPd', 'unit', 'owner', 'techOwner', 'assignedTo',
                              'manufacturer', 'model', 'serial', 'os', 'purchased', 'warrantyEnd', 'eol', 'site', 'siteArea',
                              'classification', 'hosts', 'hosting', 'environment', 'internetFacing', 'location', 'description',
                              'coreGroup', 'coreAt']
    when 'modules/ast/groups' then array['ref', 'name', 'description', 'unit', 'owner', 'coreGroup', 'coreTypes', 'assetCount',
                                         'critCount', 'highCount', 'pdCount', 'assets', 'coreAt']
    when 'staff' then array['assetsHeld', 'assetsHeldList', 'assetsAt']
  end;
$$;

create or replace function public.egrc_core_guard()
returns trigger language plpgsql set search_path = 'public' as $$
declare k text; n jsonb;
begin
  if current_setting('egrc.core_sync', true) = 'on' or auth.uid() is null then return coalesce(new, old); end if;
  if coalesce(new.path, old.path) in ('systems', 'modules/ast/groups') then
    raise exception 'Assets and asset groups are managed in the Assets platform. Make this change there.';
  end if;
  if tg_op = 'DELETE' then
    raise exception 'Units and sites are managed in the Application Portal (Admin). Make this change there.';
  end if;
  if tg_op = 'INSERT' then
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

drop trigger if exists egrc_records_core on public.egrc_records;
drop trigger if exists egrc_records_core_del on public.egrc_records;
create trigger egrc_records_core before insert or update on public.egrc_records for each row
  when (new.path = any (array['units', 'modules/fac/sites', 'systems', 'modules/ast/groups'])) execute function egrc_core_guard();
create trigger egrc_records_core_del before delete on public.egrc_records for each row
  when (old.path = any (array['units', 'modules/fac/sites', 'systems', 'modules/ast/groups'])) execute function egrc_core_guard();

create or replace function public.egrc_core_staff(p jsonb)
returns text language sql stable set search_path = 'public' as $$
  select coalesce((select s.id from egrc_records s where s.path = 'staff'
     and ((p ->> 'core') is not null and s.data ->> 'coreEmployee' = p ->> 'core'
          or coalesce(p ->> 'email', '') <> '' and lower(s.data ->> 'email') = lower(p ->> 'email')
          or coalesce(p ->> 'eid', '') <> '' and s.data ->> 'eid' = p ->> 'eid')
     order by (s.data ->> 'coreEmployee' = p ->> 'core') desc nulls last limit 1), '');
$$;

create or replace function public.egrc_core_sync(p_body text, p_sig text)
returns jsonb language plpgsql security definer set search_path = 'public', 'extensions' as $$
declare
  secret text; b jsonb; r jsonb; f jsonb; p text; cur jsonb; oldname text; k text; rid text; ppl jsonb;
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
    p := case r ->> 'kind' when 'unit' then 'units' when 'site' then 'modules/fac/sites' when 'asset' then 'systems'
                           when 'agroup' then 'modules/ast/groups' when 'holding' then 'staff' end;
    if p is null or coalesce(r ->> 'id', '') = '' or coalesce(r ->> 'core_at', '') = '' then continue; end if;
    rid := r ->> 'id';
    ppl := coalesce(r -> 'people', '{}'::jsonb);
    if p = 'staff' then
      rid := nullif(egrc_core_staff(ppl -> 'who'), '');
      if rid is null then skipped := skipped + 1; continue; end if;
    end if;

    select x.data into cur from egrc_records x where x.path = p and x.id = rid for update;
    if cur is not null and coalesce(cur ->> (case when p = 'staff' then 'assetsAt' else 'coreAt' end), '') >= (r ->> 'core_at') then
      skipped := skipped + 1; continue;
    end if;

    if coalesce((r ->> 'remove')::boolean, false) then
      if cur is not null and cur ? 'coreAt' and p in ('systems', 'modules/ast/groups') then
        delete from egrc_records where path = p and id = rid;
        applied := applied + 1;
      else
        skipped := skipped + 1;
      end if;
      continue;
    end if;

    select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb) into f
      from jsonb_each(coalesce(r -> 'fields', '{}'::jsonb)) e where e.key = any(egrc_core_owned(p));
    for k in select key from jsonb_each(ppl) where key <> 'who' loop
      if k = any(egrc_core_owned(p)) then f := f || jsonb_build_object(k, egrc_core_staff(ppl -> k)); end if;
    end loop;

    if p = 'staff' then
      update egrc_records set data = data || f || jsonb_build_object('assetsAt', r ->> 'core_at', 'updatedAt', stamp)
       where path = 'staff' and id = rid;
      applied := applied + 1; continue;
    end if;

    f := f || jsonb_build_object('coreAt', r ->> 'core_at');
    if cur is null then
      insert into egrc_records (path, id, data) values (p, rid, f || jsonb_build_object('createdAt', stamp, 'updatedAt', stamp));
    else
      oldname := cur ->> 'name';
      update egrc_records set data = cur || f || jsonb_build_object('updatedAt', stamp) where path = p and id = rid;
      if p = 'units' and f ? 'name' and oldname is distinct from (f ->> 'name') and coalesce(oldname, '') <> '' then
        update egrc_records set data = jsonb_set(data, '{unit}', to_jsonb(f ->> 'name'))
         where path = 'modules/fac/sites' and data ->> 'unit' = oldname;
      end if;
    end if;
    applied := applied + 1;
  end loop;
  return jsonb_build_object('applied', applied, 'skipped', skipped);
end $$;
revoke execute on function public.egrc_core_staff(jsonb) from public, anon, authenticated;
