-- Security awareness results from the Training platform are filed as evidence on
-- CTL-014 "Security awareness training" (the user said on 25 Dec 2026 that eGRC only needs the results).
-- One evidence record per course and year; each later send (by the Training Team, or the monthly update)
-- replaces its numbers, so eGRC always shows the latest completion summary. No names of learners are sent.
-- The evidence text: totals first, then each unit.
create or replace function public.egrc_awareness_notes(d jsonb) returns text
language sql immutable set search_path = '' as $$
  select concat_ws(E'\n',
    'Course ' || coalesce(d ->> 'code', '') || ': ' || coalesce(d ->> 'title', '') || ', year ' || coalesce(d ->> 'year', ''),
    'Completed: ' || coalesce(d ->> 'completed', '0') || ' of ' || coalesce(d ->> 'expected', '0') || ' people (' || coalesce(d ->> 'rate', '0') || '%)',
    'On time: ' || coalesce(d ->> 'on_time', '0') || ', overdue: ' || coalesce(d ->> 'overdue', '0') || ', not yet due: ' || coalesce(d ->> 'not_yet_due', '0'),
    case when d ->> 'avg_score' is not null then 'Average score: ' || (d ->> 'avg_score') || '%' ||
      case when d ->> 'pass_mark' is not null then ' (pass mark ' || (d ->> 'pass_mark') || '%)' else '' end end,
    'By unit:',
    (select string_agg('- ' || (u ->> 'unit') || ': ' || (u ->> 'completed') || ' of ' || (u ->> 'expected'), E'\n' order by u ->> 'unit')
       from jsonb_array_elements(coalesce(d -> 'by_unit', '[]')) u),
    'Figures as of ' || coalesce(d ->> 'as_of', '') || ', sent by ' || coalesce(d ->> 'sent_by', '') || ' from the Training platform');
$$;
revoke all on function public.egrc_awareness_notes(jsonb) from public, anon, authenticated;

do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'training.awareness.summary' and coalesce(s ->> 'course_id', '') <> '' and coalesce(s ->> 'year', '') <> '' then
      select x.id into sid from egrc_records x where x.path = 'modules/ctl/controls'
        and (x.data ->> 'ref' = 'CTL-014' or x.data ->> 'name' ilike 'Security awareness training%')
        order by (x.data ->> 'ref' = 'CTL-014') desc limit 1;
      if sid is null then skipped := skipped + 1; continue; end if;  -- not marked done, so a resend can file it later
      rid := 'g' || left(md5((s ->> 'course_id') || '/' || (s ->> 'year')), 20);
      if exists (select 1 from egrc_records x where x.path = 'modules/ctl/evidence' and x.id = rid) then
        update egrc_records x set data = x.data || jsonb_build_object(
          'name', 'Security awareness training ' || (d ->> 'year') || ': ' || coalesce(d ->> 'code', '') || ' · ' || coalesce(d ->> 'title', ''),
          'collectedOn', d ->> 'as_of',
          'notes', egrc_awareness_notes(d), 'updatedAt', stamp)
         where x.path = 'modules/ctl/evidence' and x.id = rid;
      else
        insert into egrc_records (path, id, data) values ('modules/ctl/evidence', rid, jsonb_build_object(
          'ref', egrc_next_evd_ref(),
          'name', 'Security awareness training ' || (d ->> 'year') || ': ' || coalesce(d ->> 'code', '') || ' · ' || coalesce(d ->> 'title', ''),
          'control', sid,
          'period', d ->> 'year',
          'collectedOn', d ->> 'as_of',
          'notes', egrc_awareness_notes(d),
          'source', 'Training platform', 'coreRef', d ->> 'code',
          'createdAt', stamp, 'updatedAt', stamp));
      end if;
      applied := applied + 1;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('training.awareness.summary' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;
