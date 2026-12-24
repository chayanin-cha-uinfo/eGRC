-- =====================================================================
-- More events from the Application Portal (phase 2 leftovers):
-- * maintenance.site_status sets, on each site, open maintenance jobs past
--   due (maintOverdue) and checklist items marked Not OK in jobs closed in
--   the last 30 days (maintFailed30). Both read only here; an alert lists
--   the sites where either is above zero.
-- * people.employee.joined adds the person to People (or links the record
--   with the same email or employee ID); people.employee.left sets leftOn.
--   An alert lists leavers who still have an active eGRC account.
--   An incident deleted in eGRC is not brought back by a later event.
-- =====================================================================

create or replace function public.egrc_core_owned(p text) returns text[]
language sql immutable set search_path = public as $$
  select case p
    when 'units' then array['code', 'name', 'parent', 'email', 'description', 'docCode', 'coreAt']
    when 'modules/fac/sites' then array['ref', 'name', 'stype', 'status', 'unit', 'address', 'province', 'postcode',
                                        'country', 'lat', 'lng', 'coreAt', 'lastMaintenance', 'lastMaintenanceRef',
                                        'maintOverdue', 'maintFailed30', 'maintAt']
  end;
$$;

create or replace function public.egrc_core_event(p_body text, p_sig text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  secret text; b jsonb; e jsonb; d jsonb; s jsonb; rid text; cur jsonb; site text; day text; rec jsonb; st jsonb; sid text;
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
    d := coalesce(e -> 'data', '{}'::jsonb); s := coalesce(e -> 'subject', '{}'::jsonb); sid := null;

    if e ->> 'type' in ('operations.incident.reported', 'operations.incident.closed') and coalesce(s ->> 'incident_id', '') <> '' then
      rid := 'c' || replace(s ->> 'incident_id', '-', '');
      select x.data into cur from egrc_records x where x.path = 'modules/inc/incidents' and x.id = rid for update;
      -- someone deleted it here on purpose: don't bring it back
      if cur is null and exists (select 1 from egrc_audit_trail t where t.path = 'modules/inc/incidents' and t.rid = 'c' || replace(s ->> 'incident_id', '-', '') and t.op = 'DELETE') then
        insert into egrc_core_inbox (event_id, type) values ((e ->> 'event_id')::uuid, e ->> 'type') on conflict do nothing;
        skipped := skipped + 1; continue;
      end if;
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
    elsif e ->> 'type' = 'maintenance.site_status' then
      for st in select * from jsonb_array_elements(coalesce(d -> 'sites', '[]'::jsonb)) loop
        update egrc_records set data = data || jsonb_build_object('maintOverdue', coalesce((st ->> 'overdue')::int, 0),
            'maintFailed30', coalesce((st ->> 'failed_30d')::int, 0), 'maintAt', d ->> 'computed_at', 'updatedAt', stamp)
         where path = 'modules/fac/sites' and id = st ->> 'site_egrc_id' and coalesce(data ->> 'maintAt', '') < (d ->> 'computed_at')
           and ((data ->> 'maintOverdue') is distinct from (st ->> 'overdue') or (data ->> 'maintFailed30') is distinct from (st ->> 'failed_30d')
                or data ->> 'maintAt' is null);
      end loop;
      applied := applied + 1;

    elsif e ->> 'type' in ('people.employee.joined', 'people.employee.left') and coalesce(s ->> 'employee_id', '') <> '' then
      -- the eGRC person record: linked before, or the same email, or the same employee ID
      select x.id into sid from egrc_records x where x.path = 'staff' and (
          x.data ->> 'coreEmployee' = s ->> 'employee_id'
          or (coalesce(s ->> 'email', '') <> '' and lower(x.data ->> 'email') = lower(s ->> 'email'))
          or (coalesce(d ->> 'employee_no', '') <> '' and x.data ->> 'eid' = d ->> 'employee_no'))
        order by (x.data ->> 'coreEmployee' = s ->> 'employee_id') desc nulls last limit 1;
      if e ->> 'type' = 'people.employee.joined' then
        if sid is null then
          insert into egrc_records (path, id, data) values ('staff', 'c' || replace(s ->> 'employee_id', '-', ''),
            jsonb_strip_nulls(jsonb_build_object('name', d ->> 'full_name', 'email', s ->> 'email', 'eid', coalesce(d ->> 'employee_no', ''),
              'position', coalesce(d ->> 'position', ''), 'unit', coalesce(d ->> 'unit', ''), 'coreEmployee', s ->> 'employee_id',
              'source', 'Application Portal', 'createdAt', stamp, 'updatedAt', stamp)))
          on conflict (path, id) do nothing;
        else
          update egrc_records set data = (data - 'leftOn') || jsonb_build_object('coreEmployee', s ->> 'employee_id', 'updatedAt', stamp)
           where path = 'staff' and id = sid;
        end if;
      elsif sid is not null then
        update egrc_records set data = data || jsonb_build_object('leftOn', d ->> 'left_on', 'coreEmployee', s ->> 'employee_id', 'updatedAt', stamp)
         where path = 'staff' and id = sid;
      end if;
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
