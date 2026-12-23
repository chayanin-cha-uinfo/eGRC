-- eGRC compliance workflows (Release 3 item 4). Run once in the Supabase SQL editor BEFORE the new page is published.
-- It is safe to run again. It changes no records.
-- The page already hides steps a person may not take. These rules make the database refuse them as well:
--  1. Regulatory changes: only a holder of the review right in Laws & regulations decides an assessment, not the person
--     who submitted it. An approved assessment cannot be edited without reopening it.
--  2. Waivers from policies, standards, procedures and processes: any member may ask. Only a waiver approver decides, not the requester or the owner. Critical and
--     high risk, and a third waiver in a row, need a Policy module admin. A decided waiver cannot be rewritten.
--  3. Attestations: only the campaign team runs campaigns. The statement, documents and people are fixed at launch.
--     A person can answer only for themselves; the campaign team can record a signed copy, and cannot change an answer.
--  4. Asset handovers: only the person who holds the asset confirms, or the asset team records a signed copy.
--  5. QR confirmation: two functions that people WITHOUT an account may call with the key from a QR code. See the end.

-- true when the signed-in user is the platform account of this person in the staff directory
create or replace function public.egrc_is_staff(staff_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(staff_id, '') <> '' and exists (
    select 1 from egrc_records s where s.path = 'staff' and s.id = staff_id and s.data->>'uid' = auth.uid()::text);
$$;

-- how many approved waivers came before this one in the same chain
create or replace function public.egrc_waiver_chain(first_id text) returns integer
language sql stable security definer set search_path = public as $$
  with recursive c(id, prev, st, n) as (
    select id, data->>'renews', data->>'status', 1 from egrc_records where path = 'modules/pol/waivers' and id = first_id
    union all
    select r.id, r.data->>'renews', r.data->>'status', c.n + 1 from egrc_records r join c on r.id = c.prev
    where r.path = 'modules/pol/waivers' and c.n < 50)
  select count(*)::int from c where st in ('Approved', 'Ended');
$$;

-- the first of these fields that differs between two versions of a record, or null
create or replace function public.egrc_changed(o jsonb, n jsonb, fields text[]) returns text
language sql immutable set search_path = public as $$
  select k from unnest(fields) k
  where coalesce(nullif(nullif(o->k, '""'::jsonb), '[]'::jsonb), 'null'::jsonb)
     is distinct from coalesce(nullif(nullif(n->k, '""'::jsonb), '[]'::jsonb), 'null'::jsonb) limit 1;
$$;

create or replace function public.egrc_workflow_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  -- the SQL editor and server jobs have no signed-in user; they are not limited here
  who text := auth.uid()::text;
  adm boolean := auth.uid() is null or egrc_is_admin();
  p text := coalesce(new.path, old.path);
  o jsonb := case when tg_op = 'INSERT' then '{}'::jsonb else old.data end;
  n jsonb := case when tg_op = 'DELETE' then '{}'::jsonb else new.data end;
  os text := coalesce(o->>'status', ''); ns text := coalesce(n->>'status', '');
  sod boolean; mine boolean; bad text; camp jsonb;
begin
  if tg_op = 'UPDATE' and (new.path, new.id) is distinct from (old.path, old.id) then
    raise exception 'A record cannot be moved.';
  end if;
  -- "insert or replace" on a record that exists: the update rules decide
  if tg_op = 'INSERT' and exists (select 1 from egrc_records r where r.path = new.path and r.id = new.id) then
    return new;
  end if;
  -- separation of duties can be waived in the platform settings, for very small teams
  sod := auth.uid() is not null
    and not coalesce((select r.data->>'sodWaive' = 'true' from egrc_records r where r.path = 'config' and r.id = 'security'), false);

  if p = 'modules/lrc/changes' then
    if tg_op = 'DELETE' then
      if os not in ('New', 'In assessment') and not adm then raise exception 'A submitted or decided change cannot be deleted.'; end if;
      return old;
    end if;
    if tg_op = 'INSERT' then
      if ns not in ('New', 'In assessment') and not adm then raise exception 'A change starts with an assessment.'; end if;
      return new;
    end if;
    if ns is distinct from os then
      if os = 'Submitted' then
        if not (adm or egrc_has_role('["lrc:review"]'::jsonb)) then raise exception 'You may not decide a change assessment.'; end if;
        if sod and o->>'submittedBy' = who then raise exception 'You submitted this assessment, so you cannot decide it.'; end if;
        if ns not in ('In progress', 'Monitoring', 'No action needed', 'In assessment') then raise exception 'This step is not possible.'; end if;
      elsif ns = 'Submitted' then
        if os not in ('New', 'In assessment') then raise exception 'This step is not possible.'; end if;
        if auth.uid() is not null and n->>'submittedBy' is distinct from who then raise exception 'Submit the assessment under your own name.'; end if;
      elsif not (ns = 'In assessment' or (os = 'In progress' and ns = 'Closed')) then
        raise exception 'This step needs an approved assessment.';
      end if;
    end if;
    if os not in ('New', 'In assessment') then
      bad := egrc_changed(o, n, array['applies', 'impact', 'impactNote', 'obligations', 'controls', 'docs', 'units']);
      if bad is not null then raise exception 'The assessment is fixed (%). Reopen it to change it.', bad; end if;
      if ns <> 'In assessment' then
        bad := egrc_changed(o, n, array['submittedBy']);
        if bad is null and os <> 'Submitted' then bad := egrc_changed(o, n, array['reviewedBy', 'reviewedAt']); end if;
        if bad is not null then raise exception 'The approval cannot be changed (%).', bad; end if;
      end if;
    end if;
    return new;
  end if;

  if p = 'modules/pol/waivers' then
    mine := coalesce(o->>'createdBy' = who, false) or egrc_is_staff(o->>'owner');
    if tg_op = 'DELETE' then
      if not (adm or (os = 'Draft' and (mine or egrc_has_role('["pol:delete"]'::jsonb)))) then raise exception 'Only a draft waiver can be deleted, by its requester.'; end if;
      return old;
    end if;
    if tg_op = 'INSERT' then
      if not adm and (ns <> 'Draft' or n->>'createdBy' is distinct from who) then raise exception 'A waiver starts as a draft under your own name.'; end if;
      return new;
    end if;
    if os = 'Draft' then
      if not (adm or mine or egrc_has_role('["pol:edit"]'::jsonb)) then raise exception 'This is not your waiver request.'; end if;
      if ns not in ('Draft', 'Submitted') then raise exception 'A waiver must be submitted before it is decided.'; end if;
      if ns = 'Submitted' and auth.uid() is not null and n->>'submittedBy' is distinct from who then raise exception 'Submit the request under your own name.'; end if;
      if egrc_changed(o, n, array['createdBy', 'renews']) is not null then raise exception 'The requester of a waiver cannot be changed.'; end if;
      return new;
    end if;
    bad := egrc_changed(o, n, array['title', 'docs', 'processes', 'obligations', 'controls', 'scope', 'reason', 'risk', 'riskNote', 'comp', 'from', 'until', 'createdBy', 'renews']);
    if bad is null and ns <> 'Draft' then bad := egrc_changed(o, n, array['submittedBy']); end if;
    if bad is null and os <> 'Submitted' then bad := egrc_changed(o, n, array['conditions', 'decidedBy', 'decidedAt', 'decideNote']); end if;
    if bad is not null then raise exception 'A submitted or decided waiver cannot be changed (%). Renew it instead.', bad; end if;
    if os = 'Submitted' and ns <> os then
      if ns not in ('Approved', 'Rejected', 'Draft') then raise exception 'This step is not possible.'; end if;
      if not (adm or egrc_has_role('["pol:approve"]'::jsonb)) then raise exception 'You may not decide waivers.'; end if;
      if not adm and (o->>'risk' in ('Critical', 'High') or egrc_waiver_chain(o->>'renews') >= 2) and not egrc_has_role('["pol:delete"]'::jsonb) then
        raise exception 'This waiver needs a Policy module admin or a platform admin.';
      end if;
      if sod and (mine or o->>'submittedBy' = who) then raise exception 'You asked for this waiver or own it, so you cannot decide it.'; end if;
      if ns <> 'Draft' and auth.uid() is not null and n->>'decidedBy' is distinct from who then raise exception 'Decide under your own name.'; end if;
      return new;
    end if;
    if ns <> os and not (os = 'Approved' and ns = 'Ended') then raise exception 'A decided waiver cannot go back. Renew it instead.'; end if;
    if not (adm or mine or egrc_has_role('["pol:edit", "pol:approve"]'::jsonb)) then raise exception 'This is not your waiver.'; end if;
    return new;
  end if;

  if p = 'modules/pol/campaigns' then
    if not (adm or egrc_has_role('["pol:campaign"]'::jsonb)) then raise exception 'You may not run attestation campaigns.'; end if;
    if tg_op = 'DELETE' then
      if os <> 'Draft' and not adm then raise exception 'A launched campaign cannot be deleted.'; end if;
      return old;
    end if;
    if tg_op = 'INSERT' then
      if ns <> 'Draft' and not adm then raise exception 'A campaign starts as a draft.'; end if;
      return new;
    end if;
    if os = 'Draft' then
      if ns not in ('Draft', 'Open', 'Cancelled') then raise exception 'This step is not possible.'; end if;
      return new;
    end if;
    bad := egrc_changed(o, n, array['statement', 'statementTh', 'docs', 'versions', 'launchedAt', 'launchedBy']);
    if bad is null and os <> 'Open' then bad := egrc_changed(o, n, array['status', 'people', 'result', 'closedAt', 'closedBy']); end if;
    if bad is not null then raise exception 'A launched campaign cannot be changed (%).', bad; end if;
    if ns not in ('Open', 'Closed', 'Cancelled') then raise exception 'This step is not possible.'; end if;
    if exists (select 1 from jsonb_array_elements(coalesce(o->'people', '[]'::jsonb)) x
               where not exists (select 1 from jsonb_array_elements(coalesce(n->'people', '[]'::jsonb)) y where y->>'id' = x->>'id')) then
      raise exception 'People cannot be taken off a launched campaign.';
    end if;
    return new;
  end if;

  if p = 'modules/ast/handovers' then
    if auth.uid() is null then return coalesce(new, old); end if;
    -- the asset team: whoever may change the asset register
    mine := egrc_can_write('systems', '');
    if tg_op = 'DELETE' then
      if not adm then raise exception 'A handover cannot be deleted.'; end if;
      return old;
    end if;
    if tg_op = 'INSERT' then
      if adm then return new; end if;
      if not mine or ns <> 'Waiting' or n->>'givenBy' is distinct from who then raise exception 'You may not hand over assets.'; end if;
      return new;
    end if;
    if o = n then return new; end if;
    bad := egrc_changed(o, n, array['ref', 'asset', 'assetName', 'assetRef', 'tag', 'serial', 'staff', 'person', 'statement', 'statementTh', 'versions', 'givenOn', 'givenBy']);
    if bad is not null then raise exception 'A handover cannot be changed (%).', bad; end if;
    bad := egrc_changed(o, n, array['how', 'uid', 'by', 'at', 'typed', 'proof', 'signedOn', 'comment', 'batch']);
    if ns = os then
      if not mine then raise exception 'You may not change handovers.'; end if;
      if bad is not null then raise exception 'The answer cannot be changed (%).', bad; end if;
      return new;
    end if;
    if os in ('Waiting', 'Cannot confirm') and coalesce(o->>'endedOn', '') = '' then
      if ns = 'Cancelled' and mine and bad is null then return new; end if;
      if ns in ('Confirmed', 'Cannot confirm') and n->>'by' = who then
        if n->>'how' = 'App' and n->>'uid' = who and egrc_is_staff(n->>'staff') then return new; end if;
        if n->>'how' = 'Signed copy' and ns = 'Confirmed' and mine and coalesce(n->>'proof', '') <> '' then return new; end if;
      end if;
    elsif os = 'Confirmed' and o->>'how' = 'QR' and ns = 'Waiting' and mine and coalesce(o->>'endedOn', '') = '' then
      -- an answer by QR code is set aside: it leaves no answer behind
      if coalesce(n->>'how', '') || coalesce(n->>'typed', '') || coalesce(n->>'at', '') || coalesce(n->>'by', '') = '' then return new; end if;
    end if;
    raise exception 'This step is not possible for you.';
  end if;

  -- attestations: one answer of one person in one campaign
  if tg_op = 'DELETE' then
    -- the campaign team may set aside an answer by QR code while the campaign is open
    if not adm and not (o->>'how' = 'QR' and egrc_has_role('["pol:campaign"]'::jsonb)
        and exists (select 1 from egrc_records r where r.path = 'modules/pol/campaigns' and r.id = o->>'camp' and r.data->>'status' = 'Open')) then
      raise exception 'An answer cannot be deleted.';
    end if;
    return old;
  end if;
  if auth.uid() is null then return new; end if;
  -- writing back exactly what is stored (a restored backup) passes
  if tg_op = 'UPDATE' and o = n then return new; end if;
  -- an admin may put back answers from a backup when there is no answer; everybody else follows the rules below
  select r.data into camp from egrc_records r where r.path = 'modules/pol/campaigns' and r.id = n->>'camp';
  if tg_op = 'INSERT' and adm and (camp is null or camp->>'status' <> 'Open') then return new; end if;
  if camp is null or camp->>'status' <> 'Open' then raise exception 'This campaign is closed.'; end if;
  if new.id <> (n->>'camp') || '__' || (n->>'staff')
     or not exists (select 1 from jsonb_array_elements(coalesce(camp->'people', '[]'::jsonb)) x where x->>'id' = n->>'staff') then
    raise exception 'This person is not in the campaign.';
  end if;
  if coalesce(n->>'answer', '') not in ('Confirmed', 'Cannot confirm') then raise exception 'Unknown answer.'; end if;
  if tg_op = 'UPDATE' and egrc_changed(o, n, array['camp', 'staff', 'uid', 'answer', 'comment', 'how', 'typed', 'proof', 'signedOn', 'at', 'by']) is null then
    -- only the follow-up changed
    if not (adm or egrc_has_role('["pol:campaign"]'::jsonb)) then raise exception 'You may not follow up answers.'; end if;
    return new;
  end if;
  if tg_op = 'UPDATE' and o->>'answer' = 'Confirmed' then raise exception 'A confirmation cannot be changed.'; end if;
  if n->>'how' = 'App' then
    if not egrc_is_staff(n->>'staff') or n->>'uid' is distinct from who or n->>'by' is distinct from who then raise exception 'You can answer only for yourself.'; end if;
    if coalesce(n->>'fuNote', '') <> '' then raise exception 'You may not follow up answers.'; end if;
    return new;
  end if;
  if tg_op = 'UPDATE' then raise exception 'The answer of another person cannot be changed.'; end if;
  if not (adm or egrc_has_role('["pol:campaign"]'::jsonb)) then raise exception 'You may not record answers for other people.'; end if;
  if n->>'how' is distinct from 'Signed copy' or n->>'answer' <> 'Confirmed' or coalesce(n->>'proof', '') = '' or n->>'by' is distinct from who then
    raise exception 'A signed answer needs the place where the signed copy is kept.';
  end if;
  return new;
end $$;

drop trigger if exists egrc_records_workflow on public.egrc_records;
drop trigger if exists egrc_records_workflow_ins on public.egrc_records;
drop trigger if exists egrc_records_workflow_del on public.egrc_records;
create trigger egrc_records_workflow before update on public.egrc_records for each row
  when (old.path in ('modules/lrc/changes', 'modules/pol/waivers', 'modules/pol/campaigns', 'modules/pol/attestations', 'modules/ast/handovers')
     or new.path in ('modules/lrc/changes', 'modules/pol/waivers', 'modules/pol/campaigns', 'modules/pol/attestations', 'modules/ast/handovers'))
  execute function public.egrc_workflow_guard();
create trigger egrc_records_workflow_ins before insert on public.egrc_records for each row
  when (new.path in ('modules/lrc/changes', 'modules/pol/waivers', 'modules/pol/campaigns', 'modules/pol/attestations', 'modules/ast/handovers'))
  execute function public.egrc_workflow_guard();
create trigger egrc_records_workflow_del before delete on public.egrc_records for each row
  when (old.path in ('modules/lrc/changes', 'modules/pol/waivers', 'modules/pol/campaigns', 'modules/pol/attestations', 'modules/ast/handovers'))
  execute function public.egrc_workflow_guard();
revoke execute on function public.egrc_workflow_guard(), public.egrc_is_staff(text), public.egrc_waiver_chain(text), public.egrc_changed(jsonb, jsonb, text[]) from anon, authenticated, public;

-- ---------- Confirmation by QR code, for people without an account ----------
-- The page confirm.html is public. Without a valid key these functions tell nothing. With one, they give the statement
-- and the document names of that campaign or handover. No function returns a name, a list of people or any other record.
-- Every refused try is counted; after too many in 15 minutes the key stops answering for a while.
create table if not exists public.egrc_qr_tries (
  tok text        not null,
  at  timestamptz not null default now()
);
create index if not exists egrc_qr_tries_tok on public.egrc_qr_tries (tok, at);
alter table public.egrc_qr_tries enable row level security;
revoke all on public.egrc_qr_tries from anon, authenticated, public;

create or replace function public.egrc_plain(t text) returns text
language sql immutable set search_path = public as $$
  select lower(btrim(regexp_replace(normalize(coalesce(t, ''), NFC), '\s+', ' ', 'g')));
$$;

-- One handover form: the asset of this key and everything else that waits for the same person under the same terms.
create or replace function public.egrc_hand_form(first_id text) returns setof public.egrc_records
language sql stable security definer set search_path = public as $$
  select h.* from egrc_records f join egrc_records h on h.path = f.path
  where f.path = 'modules/ast/handovers' and f.id = first_id
    and (h.id = f.id or (h.data->>'status' = 'Waiting' and coalesce(h.data->>'endedOn', '') = ''
      and h.data->>'staff' = f.data->>'staff' and coalesce(h.data->>'statement', '') = coalesce(f.data->>'statement', '')
      and coalesce(h.data->>'statementTh', '') = coalesce(f.data->>'statementTh', '')
      and coalesce(h.data->'versions', '[]'::jsonb) = coalesce(f.data->'versions', '[]'::jsonb)))
  order by h.data->>'ref';
$$;

create or replace function public.egrc_qr_open(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r record; d jsonb; camp boolean;
begin
  if p_token is null or p_token !~ '^[a-z0-9]{24}$' then return jsonb_build_object('error', 'invalid'); end if;
  select * into r from egrc_records where path in ('modules/pol/campaigns', 'modules/ast/handovers') and data->'qr'->>'t' = p_token limit 1;
  if not found then return jsonb_build_object('error', 'invalid'); end if;
  d := r.data; camp := r.path = 'modules/pol/campaigns';
  if (camp and d->>'status' is distinct from 'Open') or (not camp and (d->>'status' = 'Cancelled' or coalesce(d->>'endedOn', '') <> '')) then
    return jsonb_build_object('error', 'closed');
  end if;
  if not camp and d->>'status' = 'Confirmed' then return jsonb_build_object('error', 'done'); end if;
  return jsonb_build_object(
    'kind', case when camp then 'camp' else 'asset' end,
    'org', coalesce((select x.data->>'name' from egrc_records x where x.path = 'config' and x.id = 'org'), ''),
    'title', case when camp then d->>'title' else d->>'assetName' end,
    'assetNo', case when camp then '' else coalesce(d->>'assetRef', '') end,
    'docs', coalesce((select jsonb_agg(jsonb_build_object('ref', v->>'ref', 'title', v->>'title', 'version', v->>'version'))
                      from jsonb_array_elements(case when jsonb_typeof(d->'versions') = 'array' then d->'versions' else '[]'::jsonb end) v), '[]'::jsonb),
    'items', case when camp then '[]'::jsonb else (select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'name', h.data->>'assetName', 'no', h.data->>'assetRef')), '[]'::jsonb) from egrc_hand_form(r.id) h) end,
    'st', d->>'statement', 'stTh', coalesce(d->>'statementTh', ''), 'due', d->>'due',
    'needId', camp or coalesce((select x.data->>'eid' from egrc_records x where x.path = 'staff' and x.id = d->>'staff'), '') <> '');
end $$;

-- p_items: the handovers the person saw and left ticked, so nothing is confirmed that was not on the screen
create or replace function public.egrc_qr_confirm(p_token text, p_eid text, p_name text, p_items jsonb default null) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r record; d jsonb; camp boolean; s record; n integer; nm text; nowt text; a jsonb; h record; hit integer := 0;
begin
  if p_token is null or p_token !~ '^[a-z0-9]{24}$' then return jsonb_build_object('error', 'invalid'); end if;
  nm := left(btrim(regexp_replace(coalesce(p_name, ''), '[[:cntrl:]]+', ' ', 'g')), 120);
  if length(nm) < 2 or length(coalesce(p_eid, '')) > 120 then return jsonb_build_object('error', 'fail'); end if;
  -- two codes of one person never run at the same moment
  select data->>'staff' into nowt from egrc_records where path = 'modules/ast/handovers' and data->'qr'->>'t' = p_token limit 1;
  if nowt is not null then perform pg_advisory_xact_lock(hashtext('egrc-handover ' || nowt)); end if;
  -- the row is locked, so an answer cannot slip in while the campaign is being closed
  select * into r from egrc_records where path in ('modules/pol/campaigns', 'modules/ast/handovers') and data->'qr'->>'t' = p_token limit 1 for update;
  if not found or r.data->'qr'->>'t' is distinct from p_token then return jsonb_build_object('error', 'invalid'); end if;
  d := r.data; camp := r.path = 'modules/pol/campaigns';
  if (camp and d->>'status' is distinct from 'Open') or (not camp and (d->>'status' = 'Cancelled' or coalesce(d->>'endedOn', '') <> '')) then
    return jsonb_build_object('error', 'closed');
  end if;
  if not camp and d->>'status' = 'Confirmed' then return jsonb_build_object('error', 'done'); end if;
  delete from egrc_qr_tries where at < now() - interval '1 day';
  select count(*) into n from egrc_qr_tries where tok = p_token and at > now() - interval '15 minutes';
  if n >= (case when camp then 60 else 10 end) then return jsonb_build_object('error', 'slow'); end if;

  if camp then
    select x.id, x.data into s from egrc_records x
     where x.path = 'staff' and egrc_plain(p_eid) <> '' and egrc_plain(x.data->>'eid') = egrc_plain(p_eid)
       and exists (select 1 from jsonb_array_elements(coalesce(d->'people', '[]'::jsonb)) q where q->>'id' = x.id) limit 1;
  else
    select x.id, x.data into s from egrc_records x
     where x.path = 'staff' and x.id = d->>'staff' and (egrc_plain(x.data->>'eid') = '' or egrc_plain(x.data->>'eid') = egrc_plain(p_eid));
  end if;
  if not found then insert into egrc_qr_tries (tok) values (p_token); return jsonb_build_object('error', 'notfound'); end if;
  if coalesce(s.data->>'uid', '') <> '' then insert into egrc_qr_tries (tok) values (p_token); return jsonb_build_object('error', 'account'); end if;

  nowt := to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  a := jsonb_build_object('how', 'QR', 'typed', nm, 'uid', '', 'by', '', 'at', nowt, 'comment', '', 'proof', '');
  if camp then
    insert into egrc_records (path, id, data)
      values ('modules/pol/attestations', r.id || '__' || s.id,
              a || jsonb_build_object('camp', r.id, 'staff', s.id, 'answer', 'Confirmed', 'fuAt', '', 'fuBy', '', 'fuNote', ''))
      on conflict (path, id) do nothing;
    if not found then insert into egrc_qr_tries (tok) values (p_token); return jsonb_build_object('error', 'done'); end if;
  else
    a := a || jsonb_build_object('batch', replace(gen_random_uuid()::text, '-', ''));
    for h in select x.id, x.data from egrc_hand_form(r.id) x where jsonb_typeof(p_items) = 'array' and p_items ? x.id loop
      -- a row that changed in the meantime is left alone
      update egrc_records set data = data || a || jsonb_build_object('status', 'Confirmed', 'updatedAt', nowt, 'updatedBy', '')
       where path = 'modules/ast/handovers' and id = h.id and data->>'status' in ('Waiting', 'Cannot confirm') and coalesce(data->>'endedOn', '') = '';
      if found then
        hit := hit + 1;
        insert into egrc_records (path, id, data)
          values ('audit', replace(gen_random_uuid()::text, '-', ''), jsonb_build_object('at', nowt, 'by', '', 'area', 'ast', 'action', 'confirmed by QR code', 'col', 'hands',
            'rid', h.id, 'ref', coalesce(h.data->>'ref', ''), 'rec', left(coalesce(h.data->>'title', ''), 120), 'detail', left(coalesce(s.data->>'name', '') || ' · typed: ' || nm, 400)));
      end if;
    end loop;
    if hit = 0 then return jsonb_build_object('error', 'fail'); end if;
    return jsonb_build_object('ok', true);
  end if;
  insert into egrc_records (path, id, data)
    values ('audit', replace(gen_random_uuid()::text, '-', ''), jsonb_build_object('at', nowt, 'by', '', 'area', 'pol', 'action', 'attestation confirmed by QR code', 'col', 'camps',
      'rid', r.id, 'ref', coalesce(d->>'ref', ''), 'rec', left(coalesce(d->>'title', ''), 120), 'detail', left(coalesce(s.data->>'name', '') || ' · typed: ' || nm, 400)));
  return jsonb_build_object('ok', true);
end $$;

revoke execute on function public.egrc_plain(text), public.egrc_stamp(), public.egrc_hand_form(text) from anon, authenticated, public;
revoke execute on function public.egrc_qr_open(text), public.egrc_qr_confirm(text, text, text, jsonb) from authenticated, public;
grant usage on schema public to anon;
grant execute on function public.egrc_qr_open(text), public.egrc_qr_confirm(text, text, text, jsonb) to anon;
