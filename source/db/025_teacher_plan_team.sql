-- 025 Teacher plans are shared with the teaching team (Dec 18, 2026). Apply after 024.
-- When a teacher sends a plan, every other approved teacher gets an email with two buttons:
--   "Approve this plan" (a personal link, #plan-review/<token>: no sign-in needed) and "Open and edit" (#teacher/plan/<id>).
-- Any teacher can edit a sent plan. Saving it is a "resubmit": the version goes up and the whole team
-- (other teachers + admins with the Teacher workshop plans alert) is emailed the update.
-- The TEACHERS approve plans (Kendall, Dec 18): a plan is approved once every other approved teacher has approved
-- its current version (right away if the writer is the only teacher). Then Kendall gets the "ready to buy
-- materials" email, buys them and marks "Materials bought" in Admin → Reviews. Admins can still send a plan back.
-- Email buttons: a line written as [[Label|https://flintracing.org/...]] becomes a button (send-email function).

alter table public.teacher_plans
  add column if not exists version integer not null default 1,
  add column if not exists edited_by text,
  add column if not exists edited_at timestamptz,
  add column if not exists approved_at timestamptz,
  add column if not exists materials_bought_at timestamptz,
  add column if not exists materials_bought_by text;

create table if not exists public.teacher_plan_reviews (
  plan_id uuid not null references public.teacher_plans(id) on delete cascade,
  member_id uuid not null references public.members(id) on delete cascade,
  name text,
  version integer not null,
  approved_at timestamptz not null default now(),
  primary key (plan_id, member_id)
);
alter table public.teacher_plan_reviews enable row level security;
drop policy if exists "teachers read sign-offs" on public.teacher_plan_reviews;
create policy "teachers read sign-offs" on public.teacher_plan_reviews for select using ((select private.has_staff('teacher')));
-- written only through the functions below

create table if not exists private.plan_links (
  token text primary key,
  plan_id uuid not null references public.teacher_plans(id) on delete cascade,
  member_id uuid not null references public.members(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '60 days'
);
alter table private.plan_links enable row level security;

-- ---------- who can see and change plans ----------
-- Drafts stay private to their writer. Once sent, every teacher can read it, and edit it while it's sent or sent back.
drop policy if exists "teachers read own plans, admins all" on public.teacher_plans;
drop policy if exists "teachers edit own open plans, admins review" on public.teacher_plans;
create policy "teachers read own plans, admins all" on public.teacher_plans for select
  using ((select private.is_admin()) or ((select private.has_staff('teacher')) and (private.teacher_owns(member_id, created_by) or status <> 'draft')));
create policy "teachers edit own open plans, admins review" on public.teacher_plans for update
  using ((select private.is_admin())
    or (private.teacher_owns(member_id, created_by) and status in ('draft','returned','submitted'))
    or ((select private.has_staff('teacher')) and status in ('submitted','returned')))
  with check ((select private.is_admin())
    or (private.teacher_owns(member_id, created_by) and status in ('draft','submitted'))
    or ((select private.has_staff('teacher')) and status = 'submitted'));

-- ---------- the team email ----------
create or replace function private.teacher_actor()
returns text language sql stable security definer set search_path to '' as $$
  select coalesce((select coalesce(m.display_name, m.username) from public.members m where m.id = private.member_id()),
                  case when private.is_admin() then 'Flint Racing' end, 'A teacher');
$$;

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
     where status = 'approved' and 'teacher' = any(roles) and private.email_ok(lower(trim(coalesce(email, ''))))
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
  -- admins (Teacher workshop plans alert) hear only when the teachers have approved a plan: time to buy materials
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

-- approved = every other approved teacher has signed off on the current version
create or replace function private.teacher_plan_ready(p public.teacher_plans)
returns boolean language sql stable security definer set search_path to '' as $$
  select not exists (
    select 1 from public.members m
     where m.status = 'approved' and 'teacher' = any(m.roles) and m.id is distinct from p.member_id
       and not exists (select 1 from public.teacher_plan_reviews r where r.plan_id = p.id and r.member_id = m.id and r.version = p.version));
$$;

-- replaces 024's trigger function: owner details, versions, and who gets told
create or replace function private.tg_teacher_plan()
returns trigger language plpgsql security definer set search_path to '' as $$
declare m uuid := private.member_id(); nm text; changed boolean; kind text;
begin
  if tg_op = 'INSERT' then
    new.created_by := (select auth.uid()); new.version := 1;
    if m is not null then new.member_id := m; select coalesce(display_name, username) into nm from public.members where id = m; new.author_name := nm;
    else new.member_id := null; end if;
  else
    new.member_id := old.member_id; new.created_by := old.created_by; new.author_name := coalesce(old.author_name, new.author_name);
    new.version := old.version;
    changed := (new.title, new.description, new.stations, new.kids_expected, new.meeting_dates, new.event_id)
      is distinct from (old.title, old.description, old.stations, old.kids_expected, old.meeting_dates, old.event_id);
    if changed and old.status <> 'draft' then
      new.version := old.version + 1; new.edited_by := private.teacher_actor(); new.edited_at := now();
    end if;
  end if;
  if new.status = 'submitted' and (tg_op = 'INSERT' or old.status in ('draft','returned')) then new.submitted_at := now(); end if;
  if new.status = 'approved' and (tg_op = 'INSERT' or old.status is distinct from 'approved') then new.approved_at := now(); end if;
  new.updated_at := now();
  -- who gets told happens in the AFTER step below, so the email carries the saved version
  return new;
end $$;

create or replace function private.tg_teacher_plan_after()
returns trigger language plpgsql security definer set search_path to '' as $$
declare kind text; m uuid := private.member_id();
begin
  if new.status = 'submitted' and (tg_op = 'INSERT' or old.status in ('draft','returned')) then kind := 'new';
  elsif tg_op = 'UPDATE' and new.status = 'submitted' and old.status = 'submitted' and new.version > old.version then kind := 'update';
  elsif tg_op = 'UPDATE' and new.status = 'approved' and old.status is distinct from 'approved' then kind := 'approved';
  elsif tg_op = 'UPDATE' and new.status = 'returned' and old.status is distinct from 'returned' then kind := 'returned';
  end if;
  if kind is not null then
    begin
      -- no other teachers to approve it: it's approved as soon as it's sent
      if kind in ('new','update') and private.teacher_plan_ready(new) then
        update public.teacher_plans set status = 'approved', approved_at = now() where id = new.id;
        new.status := 'approved'; kind := 'approved';
      end if;
      -- approved / sent back: everyone on the team hears it, the writer included
      perform private.teacher_plan_share(new, kind, case when kind in ('new','update') then m end, private.teacher_actor());
    exception when others then raise warning 'teacher plan email: %', sqlerrm; end;
  end if;
  return null;
end $$;

drop trigger if exists teacher_plan_fill on public.teacher_plans;
create trigger teacher_plan_fill before insert or update on public.teacher_plans for each row execute function private.tg_teacher_plan();
drop trigger if exists teacher_plan_tell on public.teacher_plans;
create trigger teacher_plan_tell after insert or update of status, version on public.teacher_plans
  for each row when (pg_trigger_depth() < 2) execute function private.tg_teacher_plan_after();

-- ---------- sign-offs ----------
create or replace function private.teacher_plan_view(p_plan uuid, p_member uuid)
returns jsonb language sql stable security definer set search_path to '' as $$
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'status', p.status, 'version', p.version,
    'author_name', p.author_name, 'edited_by', p.edited_by, 'edited_at', p.edited_at, 'kids_expected', p.kids_expected,
    'meeting_dates', p.meeting_dates, 'stations', p.stations, 'admin_note', p.admin_note,
    'event', (select jsonb_build_object('title', e.title, 'start_date', e.start_date, 'start_time', d.start_time, 'end_time', d.end_time, 'location', d.location)
              from public.events e left join public.event_details d on d.event_id = e.id where e.id = p.event_id),
    'waiting', coalesce((select jsonb_agg(coalesce(m.display_name, m.username) order by m.display_name) from public.members m
              where m.status = 'approved' and 'teacher' = any(m.roles) and m.id is distinct from p.member_id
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
  select coalesce(display_name, username) into nm from public.members where id = p_member and status = 'approved' and 'teacher' = any(roles);
  if nm is null then raise exception 'Only teachers can approve plans.'; end if;
  insert into public.teacher_plan_reviews(plan_id, member_id, name, version) values (p.id, p_member, nm, p.version)
    on conflict (plan_id, member_id) do update set version = excluded.version, name = excluded.name, approved_at = now();
  -- the last teacher to approve makes it approved (the trigger emails the team and Flint Racing)
  if private.teacher_plan_ready(p) then update public.teacher_plans set status = 'approved' where id = p.id; end if;
  return private.teacher_plan_view(p.id, p_member);
end $$;

-- from the email: no sign-in, the personal link is the key
create or replace function public.plan_review_get(p_token text)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare l private.plan_links;
begin
  if p_token !~ '^[0-9a-f]{48}$' then return null; end if;
  select * into l from private.plan_links where token = p_token and expires_at > now();
  if l.token is null or not exists (select 1 from public.members where id = l.member_id and status = 'approved' and 'teacher' = any(roles)) then return null; end if;
  return private.teacher_plan_view(l.plan_id, l.member_id);
end $$;
create or replace function public.plan_review_approve(p_token text, p_version integer)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare l private.plan_links;
begin
  if p_token !~ '^[0-9a-f]{48}$' then raise exception 'That link didn’t work.'; end if;
  select * into l from private.plan_links where token = p_token and expires_at > now();
  if l.token is null then raise exception 'That link has expired. Sign in to the Teacher portal to approve the plan.'; end if;
  return private.teacher_plan_signoff(l.plan_id, l.member_id, p_version);
end $$;
-- from the Teacher portal (signed in)
create or replace function public.teacher_plan_approve(p_plan uuid, p_version integer)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare m uuid := private.member_id();
begin
  if m is null then raise exception 'Sign in with your teacher account to approve plans.'; end if;
  return private.teacher_plan_signoff(p_plan, m, p_version);
end $$;

revoke all on function public.plan_review_get(text) from public;
revoke all on function public.plan_review_approve(text, integer) from public;
revoke all on function public.teacher_plan_approve(uuid, integer) from public, anon;
grant execute on function public.plan_review_get(text) to anon, authenticated;
grant execute on function public.plan_review_approve(text, integer) to anon, authenticated;
grant execute on function public.teacher_plan_approve(uuid, integer) to authenticated;

-- the teaching team (names only), so pages can show who still needs to approve
create or replace function public.teacher_team()
returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
  if not private.has_staff('teacher') then raise exception 'Teachers only'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'name', coalesce(m.display_name, m.username)) order by m.display_name)
    from public.members m where m.status = 'approved' and 'teacher' = any(m.roles)), '[]'::jsonb);
end $$;
revoke all on function public.teacher_team() from public, anon;
grant execute on function public.teacher_team() to authenticated;
