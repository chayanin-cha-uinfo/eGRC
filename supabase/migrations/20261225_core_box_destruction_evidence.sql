-- Archive box destruction records from the Facility platform are filed as evidence on the records-retention control
-- (CTL-007 "Retention and secure disposal"; the user chose the retention control on 25 Dec 2026).
create or replace function public.egrc_next_evd_ref()
returns text language plpgsql security definer set search_path to 'public' as $$
declare n int; used int;
begin
  insert into egrc_records (path, id, data) values ('refs', 'n_EVD-~23~', '{"n":0}') on conflict (path, id) do nothing;
  select coalesce((data ->> 'n')::int, 0) into n from egrc_records where path = 'refs' and id = 'n_EVD-~23~' for update;
  select coalesce(max(substring(data ->> 'ref' from '^EVD-(\d+)$')::int), 0) into used from egrc_records where path = 'modules/ctl/evidence';
  n := greatest(n, used) + 1;
  update egrc_records set data = jsonb_build_object('n', n, 'at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
   where path = 'refs' and id = 'n_EVD-~23~';
  return 'EVD-' || lpad(n::text, 3, '0');
end $$;
revoke execute on function public.egrc_next_evd_ref() from public, anon, authenticated;

do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'facility.box.destroyed' and coalesce(s ->> 'box_id', '') <> '' then
      select x.id into sid from egrc_records x where x.path = 'modules/ctl/controls'
        and (x.data ->> 'ref' = 'CTL-007' or x.data ->> 'name' ilike 'Retention and secure disposal%')
        order by (x.data ->> 'ref' = 'CTL-007') desc limit 1;
      if sid is null then skipped := skipped + 1; continue; end if;  -- not marked done, so a resend can file it later
      rid := 'c' || replace(s ->> 'box_id', '-', '');
      if not exists (select 1 from egrc_records x where x.path = 'modules/ctl/evidence' and x.id = rid) then
        insert into egrc_records (path, id, data) values ('modules/ctl/evidence', rid, jsonb_build_object(
          'ref', egrc_next_evd_ref(),
          'name', 'Archive box destroyed: ' || (d ->> 'code') || ' · ' || coalesce(d ->> 'title', ''),
          'control', sid,
          'period', d ->> 'destroyed_on',
          'collectedOn', d ->> 'destroyed_on',
          'notes', concat_ws(E'\n',
             'Box ' || (d ->> 'code') || ': ' || coalesce(d ->> 'title', ''),
             case when coalesce(d ->> 'unit', '') <> '' then 'Owner unit: ' || (d ->> 'unit') end,
             case when coalesce(d ->> 'site', '') <> '' then 'Kept at: ' || (d ->> 'site') end,
             case when coalesce(d ->> 'doc_from', '') <> '' or coalesce(d ->> 'doc_to', '') <> '' then 'Documents dated: ' || coalesce(d ->> 'doc_from', '?') || ' to ' || coalesce(d ->> 'doc_to', '?') end,
             case when coalesce(d ->> 'destroy_after', '') <> '' then 'Keep until: ' || (d ->> 'destroy_after') end,
             case when coalesce(d ->> 'contents', '') <> '' then 'Contents: ' || (d ->> 'contents') end,
             'Reason: ' || coalesce(d ->> 'reason', ''),
             'Asked by ' || coalesce(d ->> 'requested_by', '') || ', approved by ' || coalesce(d ->> 'approved_by', ''),
             'Destroyed on ' || (d ->> 'destroyed_on') || ' by: ' || coalesce(d ->> 'method', '') ||
               case when coalesce(d ->> 'witness', '') <> '' then ' (witness: ' || (d ->> 'witness') || ')' else '' end,
             'Recorded in the Facility platform by ' || coalesce(d ->> 'recorded_by', '')),
          'source', 'Facility platform', 'coreRef', d ->> 'code',
          'createdAt', stamp, 'updatedAt', stamp));
      end if;
      applied := applied + 1;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('facility.box.destroyed' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;
