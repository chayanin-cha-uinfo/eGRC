-- eGRC asset counts and custody verification. Run once in the Supabase SQL editor AFTER 20261222_compliance_workflows.sql
-- and BEFORE the new page is published. It is safe to run again. It changes no records.
-- The page already hides steps a person may not take. These rules make the database refuse them as well:
--  1. Only holders of the right "Run asset counts" start, close or cancel a count. The list is fixed when the count starts,
--     and nothing can be recorded once it is closed.
--  2. A holder answers only for assets that are recorded with them. The count team can record a signed form.
--  3. Only the count team records checks, and nobody checks an asset that they hold themselves (unless self-approval is
--     allowed in the security settings).
--  4. Only holders of the right decide what happens with a difference.
create or replace function public.egrc_count_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  who text := auth.uid()::text;
  adm boolean := egrc_is_admin();
  run boolean; team boolean; sod boolean;
  p text := coalesce(new.path, old.path);
  o jsonb := case when tg_op = 'INSERT' then '{}'::jsonb else old.data end;
  n jsonb := case when tg_op = 'DELETE' then '{}'::jsonb else new.data end;
  os text := coalesce(o->>'status', ''); ns text := coalesce(n->>'status', '');
  c jsonb; l jsonb; k text; bad text;
begin
  -- the SQL editor and server jobs have no signed-in user; they are not limited here
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'UPDATE' and (new.path, new.id) is distinct from (old.path, old.id) then raise exception 'A record cannot be moved.'; end if;
  -- "insert or replace" on a record that exists: the update rules decide
  if tg_op = 'INSERT' and exists (select 1 from egrc_records r where r.path = new.path and r.id = new.id) then return new; end if;
  -- writing back exactly what is stored (a restored backup) passes
  if tg_op = 'UPDATE' and o = n then return new; end if;
  run := adm or egrc_has_role('["ast:count"]'::jsonb);

  if p = 'modules/ast/counts' then
    if not run then raise exception 'You may not run asset counts.'; end if;
    if tg_op = 'DELETE' then
      if os <> 'Draft' and not adm then raise exception 'A count that was started cannot be deleted.'; end if;
      return old;
    end if;
    if tg_op = 'INSERT' then
      if ns <> 'Draft' and not adm then raise exception 'A count starts as a draft.'; end if;
      return new;
    end if;
    if os = 'Draft' then
      if ns not in ('Draft', 'Open', 'Cancelled') then raise exception 'This step is not possible.'; end if;
      if ns = 'Open' and (jsonb_typeof(n->'lines') is distinct from 'array' or n->>'launchedBy' is distinct from who) then raise exception 'Start the count under your own name, with a list.'; end if;
      return new;
    end if;
    bad := egrc_changed(o, n, array['lines', 'method', 'scope', 'unitIds', 'siteIds', 'types', 'people', 'launchedAt', 'launchedBy']);
    if bad is null and os <> 'Open' then bad := egrc_changed(o, n, array['status', 'result', 'closedAt', 'closedBy', 'closeNote', 'counters']); end if;
    if bad is not null then raise exception 'A count that was started cannot be changed (%).', bad; end if;
    if ns not in ('Open', 'Closed', 'Cancelled') then raise exception 'This step is not possible.'; end if;
    if ns = 'Closed' and os = 'Open' and n->>'closedBy' is distinct from who then raise exception 'Close the count under your own name.'; end if;
    return new;
  end if;

  -- lines: one answer (h), check (c), decision (d) or extra asset (x)
  if tg_op = 'DELETE' then
    if not adm then raise exception 'A count entry cannot be deleted.'; end if;
    return old;
  end if;
  -- the count stays locked while an entry is written, so nothing slips in while it is being closed
  select r.data into c from egrc_records r where r.path = 'modules/ast/counts' and r.id = n->>'count' for share;
  -- an admin may put back entries from a backup
  if tg_op = 'INSERT' and adm and (c is null or c->>'status' <> 'Open') then return new; end if;
  if c is null or c->>'status' <> 'Open' then raise exception 'This count is closed.'; end if;
  k := n->>'kind';
  if coalesce(k, '') not in ('h', 'c', 'd', 'x') or new.id is distinct from (n->>'count') || '__' || (n->>'key') || '__' || k then raise exception 'Unknown count entry.'; end if;
  if n->>'by' is distinct from who then raise exception 'Record under your own name.'; end if;
  select x into l from jsonb_array_elements(c->'lines') x where x->>'id' = n->>'key' limit 1;
  if k in ('h', 'c') and l is null then raise exception 'This asset is not on the list.'; end if;

  if k = 'h' then
    if coalesce(l->>'holder', '') = '' or n->>'staff' is distinct from l->>'holder' then raise exception 'This asset is recorded with someone else.'; end if;
    if coalesce(n->>'has', '') not in ('Yes', 'No') then raise exception 'Unknown answer.'; end if;
    if n->>'how' = 'App' and n->>'uid' = who and egrc_is_staff(l->>'holder') then return new; end if;
    if n->>'how' = 'Signed copy' and run and coalesce(n->>'proof', '') <> '' and coalesce(n->>'uid', '') = '' then
      if tg_op = 'UPDATE' and o->>'how' = 'App' then raise exception 'The holder has answered already.'; end if;
      return new;
    end if;
    raise exception 'You can answer only for the assets you hold.';
  end if;
  if k = 'd' then
    if not run then raise exception 'You may not decide differences.'; end if;
    if coalesce(n->>'what', '') = '' then raise exception 'A decision is missing.'; end if;
    return new;
  end if;

  team := run or exists (select 1 from jsonb_array_elements_text(case when jsonb_typeof(c->'counters') = 'array' then c->'counters' else '[]'::jsonb end) t(s) where egrc_is_staff(t.s));
  if not team then raise exception 'You are not on the team of this count.'; end if;
  if k = 'x' then
    if l is not null then raise exception 'This asset is on the list.'; end if;
    return new;
  end if;
  sod := not coalesce((select r.data->>'sodWaive' = 'true' from egrc_records r where r.path = 'config' and r.id = 'security'), false);
  if sod and egrc_is_staff(l->>'holder') then raise exception 'You hold this asset, so someone else checks it.'; end if;
  if coalesce(n->>'found', '') not in ('Yes', 'No') then raise exception 'Unknown result.'; end if;
  return new;
end $$;

drop trigger if exists egrc_records_count on public.egrc_records;
drop trigger if exists egrc_records_count_ins on public.egrc_records;
drop trigger if exists egrc_records_count_del on public.egrc_records;
create trigger egrc_records_count before update on public.egrc_records for each row
  when (old.path in ('modules/ast/counts', 'modules/ast/countlines') or new.path in ('modules/ast/counts', 'modules/ast/countlines'))
  execute function public.egrc_count_guard();
create trigger egrc_records_count_ins before insert on public.egrc_records for each row
  when (new.path in ('modules/ast/counts', 'modules/ast/countlines')) execute function public.egrc_count_guard();
create trigger egrc_records_count_del before delete on public.egrc_records for each row
  when (old.path in ('modules/ast/counts', 'modules/ast/countlines')) execute function public.egrc_count_guard();
revoke execute on function public.egrc_count_guard() from anon, authenticated, public;
