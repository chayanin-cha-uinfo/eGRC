-- Leavers' system access from the IT platform (user's "Yes", Dec 24 21:00 Bangkok):
-- it.leaver.access sets, on the leaver's People record, how many systems they can still use
-- (systemAccess) and which (systemAccessList). Read only here; an alert lists leavers above zero.
-- Applied live with apply_migration; egrc_core_event gets one new branch, inserted before its final "else".
create or replace function public.egrc_core_owned(p text) returns text[]
language sql immutable set search_path to 'public' as $function$
  select case p
    when 'units' then array['code', 'name', 'parent', 'email', 'description', 'docCode', 'coreAt']
    when 'modules/fac/sites' then array['ref', 'name', 'stype', 'status', 'unit', 'address', 'province', 'postcode',
                                        'country', 'lat', 'lng', 'coreAt', 'lastMaintenance', 'lastMaintenanceRef',
                                        'maintOverdue', 'maintFailed30', 'maintAt']
    when 'systems' then array['ref', 'name', 'type', 'status', 'criticality', 'holdsPd', 'unit', 'owner', 'techOwner', 'assignedTo',
                              'manufacturer', 'model', 'serial', 'os', 'purchased', 'warrantyEnd', 'eol', 'site', 'siteArea',
                              'classification', 'hosts', 'hosting', 'environment', 'internetFacing', 'location', 'description',
                              'coreGroup', 'coreAt']
    when 'staff' then array['assetsHeld', 'assetsHeldList', 'assetsAt', 'systemAccess', 'systemAccessList', 'systemAccessAt']
  end;
$function$;

do $do$
declare def text := pg_get_functiondef('public.egrc_core_event(text,text)'::regprocedure);
  marker text := E'    else\n      skipped := skipped + 1;\n    end if;';
  branch text := $b$
    elsif e ->> 'type' = 'it.leaver.access' and coalesce(s ->> 'employee_id', '') <> '' then
      sid := egrc_core_staff(jsonb_build_object('core', s ->> 'employee_id', 'email', s ->> 'email', 'eid', d ->> 'employee_no'));
      if sid <> '' then
        update egrc_records set data = data || jsonb_build_object(
            'systemAccess', coalesce((d ->> 'still_open')::int, 0),
            'systemAccessList', coalesce((select string_agg(x ->> 'code' || ' ' || (x ->> 'name') || ' (' || (x ->> 'level') || ')', ', ')
                                            from jsonb_array_elements(coalesce(d -> 'systems', '[]'::jsonb)) x where x ->> 'removed_at' is null), ''),
            'systemAccessAt', d ->> 'computed_at', 'coreEmployee', s ->> 'employee_id', 'updatedAt', stamp)
         where path = 'staff' and id = sid and coalesce(data ->> 'systemAccessAt', '') < (d ->> 'computed_at');
      end if;
      applied := applied + 1;
$b$;
begin
  if position(marker in def) = 0 then raise exception 'egrc_core_event changed; marker not found'; end if;
  if position('it.leaver.access' in def) > 0 then return; end if;
  execute replace(def, marker, branch || marker);
end $do$;
