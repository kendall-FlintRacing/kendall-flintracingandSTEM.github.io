-- 026 Admins are not teachers (Kendall, Dec 21, 2026). Apply after 025.
-- Kendall manages the teachers. Her participant profile has the Teacher role so she can see the portal
-- ("See it as a teacher"), but admin profiles are left out of the teaching team:
--   - never needed to approve a plan, and can't approve one
--   - don't get the teacher team emails
--   - not listed under "waiting on"
-- Admins still get the "Approved workshop plan, ready to buy materials" email (Teacher workshop plans alert).

-- an admin's own participant profile = a member whose email belongs to an admin login
create or replace function private.member_is_admin(p_member uuid)
returns boolean language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.members m join auth.users u on lower(u.email) = lower(m.email)
                  join public.admins a on a.user_id = u.id where m.id = p_member);
$$;

-- the teaching team: approved members with the Teacher role, admins left out
create or replace function private.plan_teacher_ids()
returns setof uuid language sql stable security definer set search_path to '' as $$
  select m.id from public.members m
   where m.status = 'approved' and 'teacher' = any(m.roles) and not private.member_is_admin(m.id);
$$;

create or replace function private.teacher_plan_ready(p public.teacher_plans)
returns boolean language sql stable security definer set search_path to '' as $$
  select not exists (
    select 1 from private.plan_teacher_ids() t(id)
     where t.id is distinct from p.member_id
       and not exists (select 1 from public.teacher_plan_reviews r where r.plan_id = p.id and r.member_id = t.id and r.version = p.version));
$$;

create or replace function public.teacher_team()
returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
  if not private.has_staff('teacher') then raise exception 'Teachers only'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'name', coalesce(m.display_name, m.username)) order by m.display_name)
    from public.members m where m.id in (select private.plan_teacher_ids())), '[]'::jsonb);
end $$;

create or replace function private.teacher_plan_view(p_plan uuid, p_member uuid)
returns jsonb language sql stable security definer set search_path to '' as $$
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'status', p.status, 'version', p.version,
    'author_name', p.author_name, 'edited_by', p.edited_by, 'edited_at', p.edited_at, 'kids_expected', p.kids_expected,
    'meeting_dates', p.meeting_dates, 'stations', p.stations, 'admin_note', p.admin_note,
    'event', (select jsonb_build_object('title', e.title, 'start_date', e.start_date, 'start_time', d.start_time, 'end_time', d.end_time, 'location', d.location)
              from public.events e left join public.event_details d on d.event_id = e.id where e.id = p.event_id),
    'waiting', coalesce((select jsonb_agg(coalesce(m.display_name, m.username) order by m.display_name) from public.members m
              where m.id in (select private.plan_teacher_ids()) and m.id is distinct from p.member_id
                and not exists (select 1 from public.teacher_plan_reviews r where r.plan_id = p.id and r.member_id = m.id and r.version = p.version)), '[]'::jsonb),
    'signoffs', coalesce((select jsonb_agg(jsonb_build_object('name', r.name, 'version', r.version, 'at', r.approved_at) order by r.approved_at)
              from public.teacher_plan_reviews r where r.plan_id = p.id), '[]'::jsonb),
    'me', (select jsonb_build_object('name', coalesce(m.display_name, m.username), 'approved_version',
              (select r.version from public.teacher_plan_reviews r where r.plan_id = p.id and r.member_id = m.id))
           from public.members m where m.id = p_member))
  from public.teacher_plans p where p.id = p_plan;
$$;

create or replace function private.teacher_plan_signoff(p_plan uuid, p_member uuid, p_version integer)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare p public.teacher_plans; nm text;
begin
  select * into p from public.teacher_plans where id = p_plan for update;
  if p.id is null then raise exception 'That plan isn’t there anymore.'; end if;
  if p.status <> 'submitted' then raise exception 'This plan isn’t waiting for review right now.'; end if;
  if p_version is distinct from p.version then raise exception 'This plan changed since you opened it. Take another look at the newest version.'; end if;
  if p.member_id = p_member then raise exception 'You wrote this plan, so there’s nothing to approve. The rest of the team will review it.'; end if;
  if private.member_is_admin(p_member) then raise exception 'The teachers approve plans. You’ll get an email when they have, ready to buy the materials.'; end if;
  select coalesce(display_name, username) into nm from public.members where id = p_member and id in (select private.plan_teacher_ids());
  if nm is null then raise exception 'Only teachers can approve plans.'; end if;
  insert into public.teacher_plan_reviews(plan_id, member_id, name, version) values (p.id, p_member, nm, p.version)
    on conflict (plan_id, member_id) do update set version = excluded.version, name = excluded.name, approved_at = now();
  if private.teacher_plan_ready(p) then update public.teacher_plans set status = 'approved' where id = p.id; end if;
  return private.teacher_plan_view(p.id, p_member);
end $$;

-- team emails: only to the teaching team (admins hear through their own alert)
create or replace function private.teacher_plan_share(p public.teacher_plans, p_kind text, p_actor uuid, p_actor_name text)
returns integer language plpgsql security definer set search_path to '' as $$
declare site text := coalesce(nullif(private.setting('email_site'), ''), 'https://flintracing.org');
  e record; m record; tok text; n int := 0; what text; subj text; summ text;
  st int := jsonb_array_length(coalesce(p.stations, '[]'::jsonb));
  mats int := (select count(*) from jsonb_array_elements(coalesce(p.stations, '[]'::jsonb)) s, jsonb_array_elements(coalesce(s->'materials', '[]'::jsonb)));
  vols int := (select coalesce(sum(greatest(1, coalesce((r->>'count')::int, 1))), 0) from jsonb_array_elements(coalesce(p.stations, '[]'::jsonb)) s, jsonb_array_elements(coalesce(s->'roles', '[]'::jsonb)) r);
begin
  select ev.title, ev.start_date into e from public.events ev where ev.id = p.event_id;
  summ := 'Theme: ' || coalesce(p.title, 'Untitled') || E'\n' ||
    'Workshop: ' || coalesce(e.title || ', ' || to_char(e.start_date, 'FMDay, FMMonth FMDD'), 'not picked yet') || E'\n' ||
    st || ' station' || case when st = 1 then '' else 's' end || ' · ' || mats || ' material' || case when mats = 1 then '' else 's' end ||
    ' · ' || vols || ' volunteer' || case when vols = 1 then '' else 's' end || ' needed';
  if p_kind = 'new' then
    subj := 'Workshop plan to review: ' || coalesce(p.title, 'Untitled');
    what := coalesce(p_actor_name, 'A teacher') || ' sent a workshop plan to the teaching team. Once every teacher approves it, it goes to Flint Racing to buy the materials.';
  elsif p_kind = 'update' then
    subj := 'Workshop plan updated: ' || coalesce(p.title, 'Untitled');
    what := coalesce(p_actor_name, 'A teacher') || ' made changes and resubmitted this plan (version ' || p.version || ').';
  elsif p_kind = 'approved' then
    subj := 'Workshop plan approved: ' || coalesce(p.title, 'Untitled');
    what := 'Every teacher approved this plan, so it went to Flint Racing to buy the materials. Thank you!';
  else
    subj := 'Workshop plan sent back: ' || coalesce(p.title, 'Untitled');
    what := 'Flint Racing sent this plan back with a question or change.' || coalesce(E'\n\nNote: ' || nullif(p.admin_note, ''), '');
  end if;
  for m in select id, email, coalesce(display_name, username) nm from public.members
     where id in (select private.plan_teacher_ids()) and private.email_ok(lower(trim(coalesce(email, ''))))
       and id is distinct from p_actor loop
    tok := encode(extensions.gen_random_bytes(24), 'hex');
    insert into private.plan_links(token, plan_id, member_id) values (tok, p.id, m.id);
    perform private.email_queue('auto', m.email, m.nm, subj,
      'Hi ' || split_part(trim(m.nm), ' ', 1) || ',' || E'\n\n' || what || E'\n\n' || summ || E'\n\n' ||
      case when p_kind in ('new','update') then
        'Take a look. If it looks good, approve it. If something needs to change, open it, make your edits and resubmit. Everyone on the team gets the update.' || E'\n\n' ||
        '[[Approve this plan|' || site || '/#plan-review/' || tok || ']]' || E'\n' ||
        '[[Open and edit|' || site || '/#teacher/plan/' || p.id || ']]'
      when p_kind = 'returned' then
        'Open it, make the changes and resubmit.' || E'\n\n' || '[[Open and edit|' || site || '/#teacher/plan/' || p.id || ']]'
      else '[[See the plan|' || site || '/#plan-review/' || tok || ']]' end ||
      E'\n\n' || 'Flint Racing and STEM',
      null, 'teacher_plans', p.id, 'teacher_plan_team', null, null, null);
    n := n + 1;
  end loop;
  if p_kind = 'approved' then
    perform private.email_alert('teacher_plan',
      'Approved workshop plan, ready to buy materials: ' || coalesce(p.title, 'Untitled'),
      'The teachers approved this plan' || coalesce(' (written by ' || p.author_name || ')', '') || '.' || E'\n\n' || summ || E'\n\n' ||
      'Print the shopping list and the station sheets in Admin → Reviews, then mark the materials bought.' || E'\n\n' ||
      '[[Open in Admin|' || site || '/#admin]]', null, 'teacher_plans', p.id);
  end if;
  delete from private.plan_links where expires_at < now();
  return n;
end $$;

-- links already emailed to an admin profile stop working for approvals
create or replace function public.plan_review_get(p_token text)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare l private.plan_links;
begin
  if p_token !~ '^[0-9a-f]{48}$' then return null; end if;
  select * into l from private.plan_links where token = p_token and expires_at > now();
  if l.token is null or l.member_id not in (select private.plan_teacher_ids()) then return null; end if;
  return private.teacher_plan_view(l.plan_id, l.member_id);
end $$;
