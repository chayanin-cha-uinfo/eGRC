-- =====================================================================
-- Field events from the Application Portal (uinmgm-core).
-- * operations.incident.reported / .closed make or update an incident in
--   the Incidents register, numbered INC-### by eGRC like any other
--   incident, with the field report's number kept in fieldRef.
-- * maintenance.work_order.closed sets the site's last maintenance date.
-- Signed with the shared secret core_sync_secret (as egrc_core_sync).
-- Each event id is kept in egrc_core_inbox, so a repeat changes nothing.
-- =====================================================================

create table if not exists public.egrc_core_inbox (
  event_id    uuid primary key,
  type        text not null,
  received_at timestamptz not null default now()
);
alter table public.egrc_core_inbox enable row level security;
revoke all on public.egrc_core_inbox from anon, authenticated;

-- the site's last maintenance date comes from the field app, so it is read only here too
create or replace function public.egrc_core_owned(p text) returns text[]
language sql immutable set search_path = public as $$
  select case p
    when 'units' then array['code', 'name', 'parent', 'email', 'description', 'docCode', 'coreAt']
    when 'modules/fac/sites' then array['ref', 'name', 'stype', 'status', 'unit', 'address', 'province', 'postcode',
                                        'country', 'lat', 'lng', 'coreAt', 'lastMaintenance', 'lastMaintenanceRef']
  end;
$$;

-- Next INC-### number, shared with the app's own numbering (refs/n_INC-~23~).
create or replace function public.egrc_next_inc_ref() returns text
language plpgsql security definer set search_path = public as $$
declare n int; used int;
begin
  insert into egrc_records (path, id, data) values ('refs', 'n_INC-~23~', '{"n":0}') on conflict (path, id) do nothing;
  select coalesce((data ->> 'n')::int, 0) into n from egrc_records where path = 'refs' and id = 'n_INC-~23~' for update;
  select coalesce(max(substring(data ->> 'ref' from '^INC-(\d+)$')::int), 0) into used
    from egrc_records where path = 'modules/inc/incidents';
  n := greatest(n, used) + 1;
  update egrc_records set data = jsonb_build_object('n', n, 'at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
   where path = 'refs' and id = 'n_INC-~23~';
  return 'INC-' || lpad(n::text, 3, '0');
end $$;

create or replace function public.egrc_core_event(p_body text, p_sig text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  secret text; b jsonb; e jsonb; d jsonb; s jsonb; rid text; cur jsonb; site text; day text; rec jsonb;
  applied int := 0; skipped int := 0;
  stamp text := to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
begin
  select x.decrypted_secret into secret from vault.decrypted_secrets x where x.name = 'core_sync_secret';
  if secret is null or length(secret) < 32 then raise exception 'Sync is not set up.' using errcode = '42501'; end if;
  if p_sig is null or encode(hmac(convert_to(p_body, 'UTF8'), convert_to(secret, 'UTF8'), 'sha256'), 'hex') <> lower(p_sig) then
    raise exception 'Bad signature.' using errcode = '42501';
  end if;
  b := p_body::jsonb;
  if abs(extract(epoch from now()) - coalesce((b ->> 'ts')::numeric, 0)) > 300 then
    raise exception 'This message is too old.' using errcode = '42501';
  end if;
  perform set_config('egrc.core_sync', 'on', true);

  for e in select * from jsonb_array_elements(coalesce(b -> 'events', '[]'::jsonb)) loop
    if exists (select 1 from egrc_core_inbox where event_id = (e ->> 'event_id')::uuid) then skipped := skipped + 1; continue; end if;
    d := coalesce(e -> 'data', '{}'::jsonb); s := coalesce(e -> 'subject', '{}'::jsonb);

    if e ->> 'type' in ('operations.incident.reported', 'operations.incident.closed') and coalesce(s ->> 'incident_id', '') <> '' then
      rid := 'c' || replace(s ->> 'incident_id', '-', '');
      select x.data into cur from egrc_records x where x.path = 'modules/inc/incidents' and x.id = rid for update;
      if cur is null then
        rec := jsonb_build_object(
          'ref', egrc_next_inc_ref(),
          'title', d ->> 'title',
          'type', case d ->> 'category' when 'security' then 'Security incident' when 'service' then 'Service outage' else 'Other' end,
          'severity', initcap(coalesce(d ->> 'severity', 'medium')),
          'status', 'Reported',
          'reportedBy', coalesce(d ->> 'reported_by', '') || ' (field app)',
          'reportedAt', d ->> 'reported_at',
          'awareAt', d ->> 'reported_at',
          'description', concat_ws(E'\n\n', d ->> 'description',
             'Field report ' || (s ->> 'incident') || ' · ' || initcap(coalesce(d ->> 'category', '')) ||
             ' · happened ' || to_char((d ->> 'occurred_at')::timestamptz at time zone 'Asia/Bangkok', 'YYYY-MM-DD HH24:MI') ||
             case when (d ->> 'injuries')::boolean then ' · someone was hurt' else '' end),
          'measures', coalesce(d ->> 'immediate_action', ''),
          'sites', case when coalesce(s ->> 'site_egrc_id', '') <> '' then jsonb_build_array(s ->> 'site_egrc_id') else '[]'::jsonb end,
          'fieldRef', s ->> 'incident', 'source', 'Field app',
          'createdAt', stamp, 'updatedAt', stamp);
        insert into egrc_records (path, id, data) values ('modules/inc/incidents', rid, rec);
        cur := rec;
      end if;
      if e ->> 'type' = 'operations.incident.closed' and coalesce(cur ->> 'status', '') <> 'Closed' then
        update egrc_records set data = data || jsonb_build_object('status', 'Closed', 'closedAt', d ->> 'closed_at',
            'measures', concat_ws(E'\n', nullif(data ->> 'measures', ''), 'Closed in the field app: ' || coalesce(d ->> 'close_note', '')),
            'updatedAt', stamp)
         where path = 'modules/inc/incidents' and id = rid;
      end if;
      applied := applied + 1;

    elsif e ->> 'type' = 'maintenance.work_order.closed' and coalesce(s ->> 'site_egrc_id', '') <> '' then
      site := s ->> 'site_egrc_id';
      day := to_char(coalesce((d ->> 'completed_at')::timestamptz, now()) at time zone 'Asia/Bangkok', 'YYYY-MM-DD');
      update egrc_records set data = data || jsonb_build_object('lastMaintenance', day, 'lastMaintenanceRef', s ->> 'work_order', 'updatedAt', stamp)
       where path = 'modules/fac/sites' and id = site and coalesce(data ->> 'lastMaintenance', '') <= day;
      applied := applied + 1;
    else
      skipped := skipped + 1;
    end if;
    insert into egrc_core_inbox (event_id, type) values ((e ->> 'event_id')::uuid, e ->> 'type') on conflict do nothing;
  end loop;
  return jsonb_build_object('applied', applied, 'skipped', skipped);
end $$;

revoke execute on function public.egrc_core_event(text, text) from public;
grant execute on function public.egrc_core_event(text, text) to anon, authenticated;
revoke execute on function public.egrc_next_inc_ref() from public, anon, authenticated;
