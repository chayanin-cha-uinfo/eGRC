-- eGRC management reporting (Release 3 item 3). Run once in the Supabase SQL editor BEFORE the new page is published.
-- It is safe to run again. It changes no records.
--  1. A read rule can name one right in a module: "rpt:packs" = only people whose Reports role may read committee packs.
--  2. "packs" is a reading right, so it does not let anyone write.
--  3. A frozen committee pack and an approved appetite statement cannot be changed, and only a holder of the
--     Settings right in All risks (or a platform admin) can approve, return or withdraw a statement.

create or replace function public.egrc_has_role(mods jsonb) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from egrc_records m,
         jsonb_each(case when jsonb_typeof(m.data->'eff') = 'object' then m.data->'eff' else '{}'::jsonb end) e(mod, perms)
    where m.path = 'members' and m.id = auth.uid()::text and m.data->>'status' = 'active'
      and jsonb_typeof(e.perms) = 'array' and jsonb_array_length(e.perms) > 0
      and (mods ? e.mod
           or exists (select 1 from jsonb_array_elements_text(e.perms) p(perm) where mods ? (e.mod || ':' || p.perm))));
$$;

create or replace function public.egrc_has_write(mods jsonb) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from egrc_records m,
         jsonb_each(case when jsonb_typeof(m.data->'eff') = 'object' then m.data->'eff' else '{}'::jsonb end) e(mod, perms),
         jsonb_array_elements_text(case when jsonb_typeof(e.perms) = 'array' then e.perms else '[]'::jsonb end) p(perm)
    where m.path = 'members' and m.id = auth.uid()::text and m.data->>'status' = 'active'
      and p.perm not in ('view', 'export', 'log', 'research', 'packs')
      and (mods is null
           or mods ? e.mod
           or (mods ? (e.mod || '+') and p.perm in ('create', 'edit', 'assess', 'conduct', 'map', 'treat', 'update'))));
$$;

create or replace function public.egrc_reporting_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  -- the SQL editor and server jobs have no signed-in user; they are not limited here
  who uuid := auth.uid();
  adm boolean := who is null or egrc_is_admin();
  o jsonb := case when tg_op = 'INSERT' then '{}'::jsonb else old.data end;
  n jsonb := case when tg_op = 'DELETE' then '{}'::jsonb else new.data end;
  os text := coalesce(o->>'status', ''); ns text := coalesce(n->>'status', '');
  decided text[] := array['Approved', 'Superseded', 'Withdrawn'];
  bad text;
begin
  if tg_op = 'UPDATE' and (new.path, new.id) is distinct from (old.path, old.id) then
    raise exception 'A record cannot be moved.';
  end if;
  if coalesce(new.path, old.path) = 'modules/rpt/packs' then
    if tg_op = 'DELETE' then
      if os = 'Frozen' and not adm then raise exception 'A frozen pack cannot be deleted.'; end if;
      return old;
    end if;
    if ns = 'Frozen' and os <> 'Frozen' and not (adm or egrc_has_role('["rpt:freeze"]'::jsonb)) then
      raise exception 'You may not freeze packs.';
    end if;
    -- a restored backup writes the same content back, which passes
    if os = 'Frozen' then
      select k into bad from (select jsonb_object_keys(o) k union select jsonb_object_keys(n)) x
        where k not in ('updatedAt', 'updatedBy') and (o->k) is distinct from (n->k) limit 1;
      if bad is not null then raise exception 'A frozen pack cannot be changed (%).', bad; end if;
    end if;
    return new;
  end if;
  -- appetite statements
  if tg_op = 'DELETE' then
    if os = any(decided) and not adm then raise exception 'A decided appetite statement cannot be deleted.'; end if;
    return old;
  end if;
  if ns is distinct from os and (ns = any(decided) or os = any(decided) or (os = 'Submitted' and ns = 'Draft'))
     and not (adm or egrc_has_role('["rsk:settings"]'::jsonb)) then
    raise exception 'Only a holder of the Settings right in All risks may decide an appetite statement.';
  end if;
  if os = any(decided) then
    if ns in ('Draft', 'Submitted', '') then raise exception 'A decided appetite statement cannot go back to draft.'; end if;
    select k into bad from unnest(array['scope', 'category', 'statement', 'stance', 'appetite', 'tolerance', 'body', 'bodyOther', 'meetingOn', 'minutesRef', 'approvedAt', 'approvedBy', 'kriLimits']) k
      where (o->k) is distinct from (n->k) limit 1;
    if bad is not null then raise exception 'A decided appetite statement cannot be changed (%). Make a new version.', bad; end if;
  end if;
  return new;
end $$;
drop trigger if exists egrc_records_reporting on public.egrc_records;
drop trigger if exists egrc_records_reporting_ins on public.egrc_records;
drop trigger if exists egrc_records_reporting_del on public.egrc_records;
create trigger egrc_records_reporting before update on public.egrc_records for each row
  when (old.path in ('modules/rpt/packs', 'modules/rsk/appetite') or new.path in ('modules/rpt/packs', 'modules/rsk/appetite'))
  execute function public.egrc_reporting_guard();
create trigger egrc_records_reporting_ins before insert on public.egrc_records for each row
  when (new.path in ('modules/rpt/packs', 'modules/rsk/appetite')) execute function public.egrc_reporting_guard();
create trigger egrc_records_reporting_del before delete on public.egrc_records for each row
  when (old.path in ('modules/rpt/packs', 'modules/rsk/appetite')) execute function public.egrc_reporting_guard();
revoke execute on function public.egrc_reporting_guard() from anon, authenticated, public;
