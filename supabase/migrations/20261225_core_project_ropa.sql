-- Customer projects from the Project Management platform: when a project starts and its staff will handle
-- personal data (security questions pd or spd answered yes), eGRC adds a draft processing activity
-- to the data inventory (Data Privacy > Processing activities), for the privacy team to complete
-- (lawful basis, data categories, retention). The user chose this on 25 Dec 2026.

-- Next PA-### number, shared with the app's own numbering (refs/n_<prefix>-~23~); the prefix follows ROPA settings.
create or replace function public.egrc_next_pa_ref() returns text
language plpgsql security definer set search_path = public as $$
declare n int; used int; pfx text; rid text;
begin
  select coalesce(nullif(data ->> 'pfxPA', ''), 'PA') into pfx from egrc_records where path = 'config' and id = 'ropa';
  pfx := coalesce(pfx, 'PA'); rid := 'n_' || pfx || '-~23~';
  insert into egrc_records (path, id, data) values ('refs', rid, '{"n":0}') on conflict (path, id) do nothing;
  select coalesce((data ->> 'n')::int, 0) into n from egrc_records where path = 'refs' and id = rid for update;
  select coalesce(max(substring(data ->> 'ref' from '^' || pfx || '-(\d+)$')::int), 0) into used from egrc_records where path = 'activities';
  n := greatest(n, used) + 1;
  update egrc_records set data = jsonb_build_object('n', n, 'at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')) where path = 'refs' and id = rid;
  return pfx || '-' || lpad(n::text, 3, '0');
end $$;
revoke all on function public.egrc_next_pa_ref() from public, anon, authenticated;

do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'projects.project.commenced' and coalesce(s ->> 'project_id', '') <> '' then
      if coalesce((d ->> 'personal_data')::boolean, false) then
        rid := 'g' || left(md5('project/' || (s ->> 'project_id')), 20);
        if exists (select 1 from egrc_records x where x.path = 'activities' and x.id = rid) then
          update egrc_records x set data = x.data || jsonb_build_object(
            'riskLevel', initcap(coalesce(d ->> 'risk_level', '')), 'sensitive', case when (d ->> 'sensitive_data')::boolean then 'Yes' else coalesce(x.data ->> 'sensitive', 'No') end,
            'security', (select string_agg(q ->> 'q' || ': ' || coalesce(nullif(q ->> 'a', ''), '-') || coalesce(' (' || nullif(q ->> 'note', '') || ')', ''), E'\n') from jsonb_array_elements(coalesce(d -> 'security', '[]')) q),
            'updatedAt', stamp)
           where x.path = 'activities' and x.id = rid;
        else
          insert into egrc_records (path, id, data) values ('activities', rid, jsonb_build_object(
            'ref', egrc_next_pa_ref(),
            'name', 'Customer project ' || coalesce(d ->> 'code', '') || ': ' || coalesce(d ->> 'name', '') || ' (' || coalesce(d ->> 'customer', '') || ')',
            'purpose', 'Our staff work for ' || coalesce(d ->> 'customer', 'the customer') || ' under project ' || coalesce(d ->> 'code', '') ||
               ' and handle personal data as part of that service. Started ' || coalesce(d ->> 'commenced_on', '') ||
               case when coalesce(d ->> 'contract_end', '') <> '' then ', contract until ' || (d ->> 'contract_end') else '' end || '.',
            'role', 'Processor',
            'status', 'Draft',
            'subjects', '[]'::jsonb, 'categories', '[]'::jsonb,
            'sensitive', case when (d ->> 'sensitive_data')::boolean then 'Yes' else 'No' end,
            'recipientsOther', 'Customer: ' || coalesce(d ->> 'customer', ''),
            'crossBorder', 'No',
            'retention', '',
            'security', (select string_agg(q ->> 'q' || ': ' || coalesce(nullif(q ->> 'a', ''), '-') || coalesce(' (' || nullif(q ->> 'note', '') || ')', ''), E'\n') from jsonb_array_elements(coalesce(d -> 'security', '[]')) q),
            'riskLevel', initcap(coalesce(d ->> 'risk_level', '')),
            'source', 'Project Management platform', 'coreRef', d ->> 'code', 'coreDoc', d ->> 'doc_no',
            'createdAt', stamp, 'updatedAt', stamp));
        end if;
      end if;
      applied := applied + 1;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('projects.project.commenced' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;
