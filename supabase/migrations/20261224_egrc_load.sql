-- Faster opening: the app loaded each of its ~63 lists with its own request, and the
-- requests queued behind each other on the server (up to 1.5 s each). egrc_load returns
-- many lists in one request. It runs as the caller, so the same row-level security
-- (egrc_can_read) decides what each person sees. A list over 5000 rows comes back as
-- null and the app loads that one the old way, page by page.
create or replace function public.egrc_load(p_paths text[])
returns jsonb
language sql stable security invoker set search_path = public as $$
  with r as (
    select path, id, data, row_number() over (partition by path order by id) n
    from egrc_records where path = any(p_paths)
  ), g as (
    select path, case when max(n) > 5000 then null
      else jsonb_agg(jsonb_build_object('id', id, 'data', data) order by id) end rows
    from r group by path
  )
  select coalesce((select jsonb_object_agg(path, rows) from g), '{}'::jsonb)
         || coalesce((select jsonb_object_agg(p, '[]'::jsonb) from unnest(p_paths) p where p not in (select path from g)), '{}'::jsonb);
$$;
revoke execute on function public.egrc_load(text[]) from public, anon;
grant execute on function public.egrc_load(text[]) to authenticated;
