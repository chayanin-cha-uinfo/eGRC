-- Finished IT access reviews are filed as evidence on CTL-012 "User access provisioning and review",
-- and also on CTL-013 "Privileged access management" when the review covered admin access
-- (the user chose "both" on 25 Dec 2026).
do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'it.review.closed' and coalesce(s ->> 'review_id', '') <> '' then
      select x.id into sid from egrc_records x where x.path = 'modules/ctl/controls'
        and (x.data ->> 'ref' = 'CTL-012' or x.data ->> 'name' ilike 'User access provisioning and review%')
        order by (x.data ->> 'ref' = 'CTL-012') desc limit 1;
      if sid is null then skipped := skipped + 1; continue; end if;  -- not marked done, so a resend can file it later
      rec := jsonb_build_object(
          'period', left(d ->> 'closed_at', 10),
          'collectedOn', left(d ->> 'closed_at', 10),
          'notes', concat_ws(E'\n',
             'Review ' || coalesce(d ->> 'ref', s ->> 'ref') || ': ' || coalesce(d ->> 'title', ''),
             'Systems: ' || coalesce(d ->> 'system', 'all systems') || ' (' || coalesce(d ->> 'systems', '0') || ')',
             'Access rights checked: ' || coalesce(d ->> 'people', '0') || ', kept: ' || coalesce(d ->> 'kept', '0') || ', removed: ' || coalesce(d ->> 'removed', '0'),
             'Admin access checked: ' || coalesce(d ->> 'admin', '0') || ', kept: ' || coalesce(d ->> 'admin_kept', '0') || ', removed: ' || coalesce(d ->> 'admin_removed', '0'),
             case when coalesce(d ->> 'started_by', '') <> '' then 'Started by ' || (d ->> 'started_by') || ' on ' || left(d ->> 'started_at', 10) end,
             case when coalesce(d ->> 'due_on', '') <> '' then 'Due on ' || (d ->> 'due_on') end,
             'Closed by ' || coalesce(d ->> 'closed_by', '') || ' on ' || left(d ->> 'closed_at', 10),
             'Removals are carried out by IT through access requests in the IT platform',
             'Recorded in the IT platform access reviews'),
          'source', 'IT platform', 'coreRef', coalesce(d ->> 'ref', s ->> 'ref'),
          'createdAt', stamp, 'updatedAt', stamp);
      rid := 'r' || replace(s ->> 'review_id', '-', '');
      if not exists (select 1 from egrc_records x where x.path = 'modules/ctl/evidence' and x.id = rid) then
        insert into egrc_records (path, id, data) values ('modules/ctl/evidence', rid, rec || jsonb_build_object(
          'ref', egrc_next_evd_ref(), 'control', sid,
          'name', 'Access review closed: ' || coalesce(d ->> 'ref', s ->> 'ref') || ' · ' || coalesce(d ->> 'title', '')));
      end if;
      if coalesce((d ->> 'admin')::int, 0) > 0 then
        select x.id into sid from egrc_records x where x.path = 'modules/ctl/controls'
          and (x.data ->> 'ref' = 'CTL-013' or x.data ->> 'name' ilike 'Privileged access management%')
          order by (x.data ->> 'ref' = 'CTL-013') desc limit 1;
        rid := 'p' || replace(s ->> 'review_id', '-', '');
        if sid is not null and not exists (select 1 from egrc_records x where x.path = 'modules/ctl/evidence' and x.id = rid) then
          insert into egrc_records (path, id, data) values ('modules/ctl/evidence', rid, rec || jsonb_build_object(
            'ref', egrc_next_evd_ref(), 'control', sid,
            'name', 'Admin access reviewed: ' || coalesce(d ->> 'ref', s ->> 'ref') || ' · ' || coalesce(d ->> 'title', '')));
        end if;
      end if;
      applied := applied + 1;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('it.review.closed' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;
