-- Leadership Council: two Co-President seats ('president' = seat 1, 'co_president' = seat 2), same powers.
-- Every President permission goes through private.council_is('president'), which now also matches 'co_president'.
alter table public.council_officers drop constraint council_officers_position_check;
alter table public.council_officers add constraint council_officers_position_check
  check (position = any (array['president','co_president','secretary','treasurer','note_keeper','media_manager']));
insert into public.council_officers(position) values ('co_president') on conflict do nothing;

create or replace function private.council_is(p_pos text) returns boolean
language sql stable security definer set search_path to '' as $$
  select private.has_member_role('council') and exists (
    select 1 from public.council_officers o
    where o.member_id = private.member_id()
      and (o.position = p_pos or (p_pos = 'president' and o.position = 'co_president')));
$$;

-- Error messages: "the President" -> "a Co-President"
do $$
declare r record; d text;
begin
  for r in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('council_confirm','council_hours_confirm','council_hours_task','council_service_submit') loop
    d := pg_get_functiondef(r.oid);
    d := replace(d, 'Only the President, Secretary, Note keeper or an admin', 'Only a Co-President, the Secretary, the Note keeper or an admin');
    d := replace(d, 'Only the President or an admin', 'Only a Co-President or an admin');
    d := replace(d, 'Only the President can', 'Only a Co-President can');
    d := replace(d, 'Ask the President or an admin', 'Ask a Co-President or an admin');
    execute d;
  end loop;
end $$;
