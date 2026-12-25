-- Facility (core) owns the site details from 25 Dec 2026: criticality, site manager, description, ownership,
-- lease end, premises, security measures, drills, emergency contacts and notes come from core and are read-only here.
-- eGRC keeps landlord (third-party link), business processes and the IS risk shown on the site map.
create or replace function public.egrc_core_owned(p text)
returns text[] language sql immutable set search_path to 'public' as $$
  select case p
    when 'units' then array['code', 'name', 'parent', 'email', 'description', 'docCode', 'coreAt']
    when 'modules/fac/sites' then array['ref', 'name', 'stype', 'status', 'unit', 'address', 'province', 'postcode',
                                        'country', 'lat', 'lng', 'coreAt', 'lastMaintenance', 'lastMaintenanceRef',
                                        'maintOverdue', 'maintFailed30', 'maintAt',
                                        'criticality', 'manager', 'description', 'ownership', 'leaseEnd', 'area', 'floors',
                                        'people', 'hours', 'measures', 'lastDrill', 'lastInspection', 'contacts', 'notes']
    when 'systems' then array['ref', 'name', 'type', 'status', 'criticality', 'holdsPd', 'unit', 'owner', 'techOwner', 'assignedTo',
                              'manufacturer', 'model', 'serial', 'os', 'purchased', 'warrantyEnd', 'eol', 'site', 'siteArea',
                              'classification', 'hosts', 'hosting', 'environment', 'internetFacing', 'location', 'description',
                              'coreGroup', 'coreAt']
    when 'staff' then array['assetsHeld', 'assetsHeldList', 'assetsAt', 'systemAccess', 'systemAccessList', 'systemAccessAt']
  end;
$$;
