-- Suppliers from the core Suppliers app: a supplier that handles personal data, provides a critical service, or gets
-- site or system access is added to Third parties (as a Vendor / supplier, status Onboarding) for the GRC team to tier
-- and assess. Later saves update the core-owned details only (name, contact, services); tier, status and assessments
-- stay with eGRC. A third party the team deleted is not brought back. The user chose this on 25 Dec 2026.
-- eGRC answers core's signed question "what is the review result for these suppliers?" (egrc_supplier_reviews),
-- because eGRC cannot make web calls itself; core asks every 30 minutes and checks eGRC's signed answer.

-- Next TP-### number, shared with the app's own numbering; the prefix follows ROPA settings (pfxTP).
create or replace function public.egrc_next_tp_ref() returns text
language plpgsql security definer set search_path = public as $$
declare n int; used int; pfx text; rid text;
begin
  select coalesce(nullif(data ->> 'pfxTP', ''), 'TP') into pfx from egrc_records where path = 'config' and id = 'ropa';
  pfx := coalesce(pfx, 'TP'); rid := 'n_' || pfx || '-~23~';
  insert into egrc_records (path, id, data) values ('refs', rid, '{"n":0}') on conflict (path, id) do nothing;
  select coalesce((data ->> 'n')::int, 0) into n from egrc_records where path = 'refs' and id = rid for update;
  select coalesce(max(substring(data ->> 'ref' from '^' || pfx || '-(\d+)$')::int), 0) into used from egrc_records where path = 'parties';
  n := greatest(n, used) + 1;
  update egrc_records set data = jsonb_build_object('n', n, 'at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')) where path = 'refs' and id = rid;
  return pfx || '-' || lpad(n::text, 3, '0');
end $$;
revoke all on function public.egrc_next_tp_ref() from public, anon, authenticated;

do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'suppliers.supplier.saved' and coalesce(s ->> 'supplier_id', '') <> '' then
      rid := 'g' || left(md5('supplier/' || (s ->> 'supplier_id')), 20);
      select x.data into cur from egrc_records x where x.path = 'parties' and x.id = rid for update;
      if cur is null and exists (select 1 from egrc_audit_trail t where t.path = 'parties' and t.rid = 'g' || left(md5('supplier/' || (s ->> 'supplier_id')), 20) and t.op = 'DELETE') then
        skipped := skipped + 1;
      else
        rec := jsonb_build_object(
          'name', coalesce(d ->> 'name', ''),
          'services', coalesce(nullif(d ->> 'supplies', ''), ''),
          'contactName', coalesce(d ->> 'contact_name', ''), 'contactEmail', coalesce(d ->> 'contact_email', ''), 'contactPhone', coalesce(d ->> 'contact_phone', ''),
          'coreId', s ->> 'supplier_id', 'coreRef', d ->> 'code', 'coreRegNo', coalesce(d ->> 'reg_no', ''), 'coreStatus', d ->> 'status',
          'coreFlags', concat_ws(', ',
             case when (d ->> 'handles_pd')::boolean then 'handles our personal data' end,
             case when (d ->> 'critical')::boolean then 'critical service' end,
             case when (d ->> 'site_access')::boolean then 'works at our sites' end,
             case when (d ->> 'system_access')::boolean then 'has accounts on our systems' end),
          'source', 'Suppliers app', 'updatedAt', stamp);
        if cur is null then
          insert into egrc_records (path, id, data) values ('parties', rid, rec || jsonb_build_object(
            'ref', egrc_next_tp_ref(), 'ptype', jsonb_build_array('Vendor / supplier'), 'status', 'Onboarding', 'country', 'Thailand',
            'role', case when (d ->> 'handles_pd')::boolean then 'Processor' else '' end,
            'notes', 'Added from the Suppliers app (' || coalesce(d ->> 'code', '') || '). ' || coalesce(nullif(d ->> 'address', ''), ''),
            'createdAt', stamp));
        else
          update egrc_records x set data = x.data || rec where x.path = 'parties' and x.id = rid;
        end if;
        applied := applied + 1;
      end if;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('suppliers.supplier.saved' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;

-- Core asks for the review result of its suppliers. Signed both ways with core_sync_secret.
create or replace function public.egrc_supplier_reviews(p_body text, p_sig text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare secret text; b jsonb; items jsonb := '[]'; p record; a jsonb; body text;
  today date := (now() at time zone 'Asia/Bangkok')::date;
begin
  select x.decrypted_secret into secret from vault.decrypted_secrets x where x.name = 'core_sync_secret';
  if secret is null or length(secret) < 32 then raise exception 'Sync is not set up.' using errcode = '42501'; end if;
  if p_sig is null or encode(hmac(convert_to(p_body, 'UTF8'), convert_to(secret, 'UTF8'), 'sha256'), 'hex') <> lower(p_sig) then
    raise exception 'Bad signature.' using errcode = '42501'; end if;
  b := p_body::jsonb;
  if abs(extract(epoch from now()) - coalesce((b ->> 'ts')::numeric, 0)) > 300 then raise exception 'This message is too old.' using errcode = '42501'; end if;
  for p in select x.id, x.data from egrc_records x where x.path = 'parties' and x.data ->> 'coreId' in (select jsonb_array_elements_text(coalesce(b -> 'ids', '[]'))) loop
    -- latest completed assessment of this third party, and whether one is in progress
    select t.data into a from egrc_records t where t.path = 'modules/tpm/assessments' and t.data ->> 'vendor' = p.id and t.data ->> 'status' = 'Completed'
      order by coalesce(t.data ->> 'completedOn', '') desc limit 1;
    items := items || jsonb_build_object('core_id', p.data ->> 'coreId', 'party_id', p.id, 'ref', p.data ->> 'ref', 'tier', coalesce(p.data ->> 'tier', ''),
      'status', p.data ->> 'status',
      'rating', coalesce(a ->> 'rating', ''), 'completed_on', coalesce(a ->> 'completedOn', ''),
      'valid_until', coalesce(nullif(a ->> 'validUntil', ''),
         case when a ->> 'completedOn' is not null and p.data ->> 'tier' in ('Critical', 'High', 'Medium', 'Low')
              then to_char((a ->> 'completedOn')::date + make_interval(months => case p.data ->> 'tier' when 'Low' then 36 when 'Medium' then 24 else 12 end), 'YYYY-MM-DD') end, ''),
      'in_progress', exists (select 1 from egrc_records t where t.path = 'modules/tpm/assessments' and t.data ->> 'vendor' = p.id and t.data ->> 'status' = 'In progress'));
  end loop;
  body := jsonb_build_object('ts', floor(extract(epoch from now()))::bigint, 'items', items)::text;
  return jsonb_build_object('body', body, 'sig', encode(hmac(convert_to(body, 'UTF8'), convert_to(secret, 'UTF8'), 'sha256'), 'hex'));
end $$;
revoke all on function public.egrc_supplier_reviews(text, text) from public;
grant execute on function public.egrc_supplier_reviews(text, text) to anon, authenticated;
