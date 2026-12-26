-- Documents from the core Document Center: the register now lives there (the user chose this on 26 Dec 2026).
-- Each issued document arrives here as event documents.document.saved and is shown in Document control read only;
-- links to compliance obligations stay editable here. The one document eGRC had (CP-MAD-01) was copied to core and
-- keeps its eGRC id, so it is updated in place. People are matched to eGRC staff by email; where core names nobody,
-- the person already set here is kept.

do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'documents.document.saved' and coalesce(s ->> 'document_id', '') <> '' then
      rid := coalesce(nullif(d ->> 'egrc_id', ''), 'g' || left(md5('document/' || (s ->> 'document_id')), 20));
      select x.data into cur from egrc_records x where x.path = 'modules/dcc/docs' and x.id = rid for update;
      rec := jsonb_build_object(
        'ref', coalesce(d ->> 'no', ''), 'title', coalesce(d ->> 'title', ''), 'titleTh', coalesce(d ->> 'title_th', ''),
        'type', coalesce(d ->> 'type', ''), 'classification', coalesce(d ->> 'classification', 'Internal'), 'unit', coalesce(d ->> 'unit', ''),
        'owner', case when d ->> 'owner_email' is null then coalesce(cur ->> 'owner', '') else coalesce((select x.id from egrc_records x where x.path = 'staff' and lower(x.data ->> 'email') = lower(d ->> 'owner_email') limit 1), '') end,
        'checker', case when d ->> 'checker_email' is null then coalesce(cur ->> 'checker', '') else coalesce((select x.id from egrc_records x where x.path = 'staff' and lower(x.data ->> 'email') = lower(d ->> 'checker_email') limit 1), '') end,
        'approver', case when d ->> 'approver_email' is null then coalesce(cur ->> 'approver', '') else coalesce((select x.id from egrc_records x where x.path = 'staff' and lower(x.data ->> 'email') = lower(d ->> 'approver_email') limit 1), '') end,
        'coreOwner', coalesce(d ->> 'owner_name', ''), 'coreChecker', coalesce(d ->> 'checker_name', ''), 'coreApprover', coalesce(d ->> 'approver_name', ''),
        'reviewCycle', coalesce(d ->> 'review_cycle', '12'), 'readAck', case when (d ->> 'read_ack')::boolean then 'Yes' else 'No' end,
        'scope', coalesce(d ->> 'scope', ''), 'status', coalesce(d ->> 'status', ''), 'version', coalesce(d ->> 'version', ''),
        'effectiveDate', coalesce(d ->> 'effective_on', ''), 'nextReview', coalesce(d ->> 'next_review', ''),
        'masterLink', 'https://uinmgmapp.github.io/documents/#register',
        'coreId', s ->> 'document_id', 'source', 'Document Center', 'updatedAt', stamp);
      if cur is null then
        insert into egrc_records (path, id, data) values ('modules/dcc/docs', rid, rec || jsonb_build_object('relatedObligations', '[]'::jsonb, 'createdAt', stamp));
      else
        update egrc_records x set data = x.data || rec where x.path = 'modules/dcc/docs' and x.id = rid;
      end if;
      applied := applied + 1;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('documents.document.saved' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;
