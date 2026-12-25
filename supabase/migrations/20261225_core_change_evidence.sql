-- Closed IT changes from the IT platform's change log are filed as evidence on
-- CTL-031 "Secure development and change management" (the user chose CTL-031 on 25 Dec 2026).
do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'it.change.closed' and coalesce(s ->> 'change_id', '') <> '' then
      select x.id into sid from egrc_records x where x.path = 'modules/ctl/controls'
        and (x.data ->> 'ref' = 'CTL-031' or x.data ->> 'name' ilike 'Secure development and change management%')
        order by (x.data ->> 'ref' = 'CTL-031') desc limit 1;
      if sid is null then skipped := skipped + 1; continue; end if;  -- not marked done, so a resend can file it later
      rid := 'g' || replace(s ->> 'change_id', '-', '');
      if not exists (select 1 from egrc_records x where x.path = 'modules/ctl/evidence' and x.id = rid) then
        insert into egrc_records (path, id, data) values ('modules/ctl/evidence', rid, jsonb_build_object(
          'ref', egrc_next_evd_ref(),
          'name', 'IT change closed: ' || (d ->> 'ref') || ' · ' || coalesce(d ->> 'title', ''),
          'control', sid,
          'period', left(d ->> 'closed_at', 10),
          'collectedOn', left(d ->> 'closed_at', 10),
          'notes', concat_ws(E'\n',
             'Change ' || (d ->> 'ref') || ': ' || coalesce(d ->> 'title', ''),
             'Type: ' || coalesce(d ->> 'category', '') || ', risk: ' || coalesce(d ->> 'risk', ''),
             case when coalesce(d ->> 'system', '') <> '' then 'System: ' || (d ->> 'system') end,
             case when coalesce(d ->> 'affects', '') <> '' then 'Affects: ' || (d ->> 'affects') end,
             'Asked by ' || coalesce(d ->> 'requested_by', '') ||
               case when coalesce(d ->> 'approved_by', '') <> '' then ', approved by ' || (d ->> 'approved_by') || ' on ' || left(d ->> 'approved_at', 10)
                    else ', pre-approved (standard change)' end,
             'Carried out by ' || coalesce(d ->> 'done_by', '') || ' from ' || coalesce(d ->> 'actual_start', '?') || ' to ' || coalesce(d ->> 'actual_end', '?'),
             'Result: ' || coalesce(d ->> 'result', '') || case when coalesce(d ->> 'result_note', '') <> '' then ' (' || (d ->> 'result_note') || ')' else '' end,
             'Reviewed and closed by ' || coalesce(d ->> 'closed_by', '') || ' on ' || left(d ->> 'closed_at', 10) ||
               case when coalesce(d ->> 'review_note', '') <> '' then ': ' || (d ->> 'review_note') else '' end,
             'Recorded in the IT platform change log'),
          'source', 'IT platform', 'coreRef', d ->> 'ref',
          'createdAt', stamp, 'updatedAt', stamp));
      end if;
      applied := applied + 1;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('it.change.closed' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;
