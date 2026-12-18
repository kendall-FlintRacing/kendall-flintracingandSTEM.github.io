-- 024 Teacher portal rework (Dec 18, 2026)
-- Plans now belong to a calendar workshop and hold stations (activity, materials, volunteer roles).
-- Plans are tied to the teacher's member profile (not the browser's sign-in id), so they follow the teacher to any device.
-- Adds a shared teacher files library and one call that gives teachers the upcoming calendar with RSVP counts.

alter table public.teacher_plans
  add column if not exists event_id uuid references public.events(id) on delete set null,
  add column if not exists kids_expected integer check (kids_expected is null or kids_expected between 0 and 2000),
  add column if not exists stations jsonb not null default '[]'::jsonb,
  add column if not exists member_id uuid references public.members(id) on delete set null,
  add column if not exists author_name text,
  add column if not exists submitted_at timestamptz;

alter table public.teacher_plans drop constraint if exists teacher_plans_stations_size;
alter table public.teacher_plans add constraint teacher_plans_stations_size
  check (jsonb_typeof(stations) = 'array' and jsonb_array_length(stations) <= 20 and pg_column_size(stations) < 200000);

create index if not exists teacher_plans_member_idx on public.teacher_plans(member_id);
create index if not exists teacher_plans_event_idx on public.teacher_plans(event_id);

-- who owns a plan: the signed-in member profile, or (for admin email accounts) the auth user
create or replace function private.teacher_owns(p_member uuid, p_user uuid)
returns boolean language sql stable security definer set search_path to '' as $$
  select (p_member is not null and p_member = private.member_id()) or (p_member is null and p_user = (select auth.uid()));
$$;

-- fill in owner details and the sent time on the server
create or replace function private.tg_teacher_plan()
returns trigger language plpgsql security definer set search_path to '' as $$
declare m uuid := private.member_id(); nm text;
begin
  if tg_op = 'INSERT' then
    new.created_by := (select auth.uid());
    if m is not null then new.member_id := m; select coalesce(display_name, username) into nm from public.members where id = m; new.author_name := nm;
    else new.member_id := null; end if;
  else
    new.member_id := old.member_id; new.created_by := old.created_by; new.author_name := coalesce(old.author_name, new.author_name);
  end if;
  if new.status = 'submitted' and (tg_op = 'INSERT' or old.status is distinct from 'submitted') then
    new.submitted_at := now();
    begin
      perform private.email_alert('teacher_plan',
        'New workshop plan: ' || coalesce(new.title, 'Untitled') || coalesce(' · ' || new.author_name, ''),
        coalesce(new.author_name, 'A teacher') || ' sent a workshop plan with ' || jsonb_array_length(new.stations) || ' station(s).' || E'\n\n' ||
        'Review it, print the station sheets and the shopping list in Admin → Reviews: ' ||
        coalesce(nullif(private.setting('email_site'), ''), 'https://flintracing.org') || '/#admin',
        null, 'teacher_plans', new.id);
    exception when others then null; end;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists teacher_plan_fill on public.teacher_plans;
create trigger teacher_plan_fill before insert or update on public.teacher_plans for each row execute function private.tg_teacher_plan();

drop policy if exists "teachers read own plans, admins all" on public.teacher_plans;
drop policy if exists "teachers create plans" on public.teacher_plans;
drop policy if exists "teachers edit own open plans, admins review" on public.teacher_plans;
drop policy if exists "delete own draft plans or admin" on public.teacher_plans;

create policy "teachers read own plans, admins all" on public.teacher_plans for select
  using ((select private.is_admin()) or ((select private.has_staff('teacher')) and private.teacher_owns(member_id, created_by)));
create policy "teachers create plans" on public.teacher_plans for insert
  with check ((select private.has_staff('teacher')) and status in ('draft','submitted'));
create policy "teachers edit own open plans, admins review" on public.teacher_plans for update
  using ((select private.is_admin()) or (private.teacher_owns(member_id, created_by) and status in ('draft','returned','submitted')))
  with check ((select private.is_admin()) or (private.teacher_owns(member_id, created_by) and status in ('draft','submitted')));
create policy "delete own draft plans or admin" on public.teacher_plans for delete
  using ((select private.is_admin()) or (private.teacher_owns(member_id, created_by) and status in ('draft','returned')));

-- ---------- Shared teacher files library ----------
create table if not exists public.teacher_files (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(title) between 1 and 160),
  notes text check (notes is null or char_length(notes) <= 500),
  path text,
  url text check (url is null or url ~* '^https://'),
  mime text, size bigint,
  member_id uuid references public.members(id) on delete set null,
  created_by uuid default auth.uid(),
  author_name text,
  created_at timestamptz not null default now(),
  check (path is not null or url is not null)
);
alter table public.teacher_files enable row level security;

create or replace function private.tg_teacher_file()
returns trigger language plpgsql security definer set search_path to '' as $$
declare m uuid := private.member_id(); nm text;
begin
  new.created_by := (select auth.uid()); new.member_id := m;
  if m is not null then select coalesce(display_name, username) into nm from public.members where id = m;
  elsif private.is_admin() then nm := 'Flint Racing'; end if;
  new.author_name := nm; new.created_at := now();
  return new;
end $$;
drop trigger if exists teacher_file_fill on public.teacher_files;
create trigger teacher_file_fill before insert on public.teacher_files for each row execute function private.tg_teacher_file();

drop policy if exists "teachers read files" on public.teacher_files;
drop policy if exists "teachers add files" on public.teacher_files;
drop policy if exists "remove own files or admin" on public.teacher_files;
create policy "teachers read files" on public.teacher_files for select using ((select private.has_staff('teacher')));
create policy "teachers add files" on public.teacher_files for insert with check ((select private.has_staff('teacher')));
create policy "remove own files or admin" on public.teacher_files for delete
  using ((select private.is_admin()) or ((select private.has_staff('teacher')) and private.teacher_owns(member_id, created_by)));

insert into storage.buckets (id, name, public, file_size_limit)
values ('teacher-files', 'teacher-files', false, 26214400)
on conflict (id) do update set public = false, file_size_limit = 26214400;

drop policy if exists "teachers read teacher files" on storage.objects;
drop policy if exists "teachers upload teacher files" on storage.objects;
drop policy if exists "teachers remove teacher files" on storage.objects;
create policy "teachers read teacher files" on storage.objects for select
  using (bucket_id = 'teacher-files' and (select private.has_staff('teacher')));
create policy "teachers upload teacher files" on storage.objects for insert
  with check (bucket_id = 'teacher-files' and (select private.has_staff('teacher')));
create policy "teachers remove teacher files" on storage.objects for delete
  using (bucket_id = 'teacher-files' and ((select private.is_admin()) or owner_id = (select auth.uid())::text));

-- ---------- Calendar for teachers: upcoming events, time and place, RSVP guests and volunteers ----------
-- Guests = family RSVPs (kids + grown-ups). Volunteers = council students who said Going, plus crew members (not families) who RSVP'd.
-- Names only: no emails or phone numbers.
create or replace function public.teacher_events(p_months integer default 6)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare today date := (now() at time zone 'America/Detroit')::date;
begin
  if not private.has_staff('teacher') then raise exception 'Teachers only'; end if;
  return coalesce((select jsonb_agg(x order by x->>'start_date') from (
    select jsonb_build_object(
      'id', e.id, 'start_date', e.start_date, 'end_date', e.end_date, 'title', e.title, 'program', e.program, 'etype', e.etype,
      'tbc', e.to_be_confirmed, 'description', e.description,
      'start_time', d.start_time, 'end_time', d.end_time, 'location', d.location, 'notes', d.notes,
      'plannable', e.program = 'programs',
      'families', (select count(*) from public.event_rsvps r join public.members m on m.id = r.member_id where r.event_id = e.id and 'family' = any(m.roles)),
      'kids', (select coalesce(sum(coalesce(array_length(r.kids,1),0)),0) from public.event_rsvps r join public.members m on m.id = r.member_id where r.event_id = e.id and 'family' = any(m.roles)),
      'adults', (select coalesce(sum(r.adults),0) from public.event_rsvps r join public.members m on m.id = r.member_id where r.event_id = e.id and 'family' = any(m.roles)),
      'volunteers', coalesce((select jsonb_agg(jsonb_build_object('name', v.name, 'kind', v.kind) order by v.name) from (
          select distinct on (m.id) coalesce(m.display_name, m.username) as name,
                 case when 'council' = any(m.roles) then 'Student leader' else 'Volunteer' end as kind
          from public.members m
          where m.status = 'approved' and (
            exists (select 1 from public.council_rsvps c where c.member_id = m.id and c.source = 'site_event' and c.ref_id = e.id and c.answer = 'going')
            or (exists (select 1 from public.event_rsvps r where r.member_id = m.id and r.event_id = e.id) and not ('family' = any(m.roles)))
          )) v), '[]'::jsonb)
    ) x
    from public.events e left join public.event_details d on d.event_id = e.id
    where e.published and coalesce(e.end_date, e.start_date) >= today
      and e.start_date <= today + make_interval(months => greatest(1, least(coalesce(p_months,6), 12)))
  ) s), '[]'::jsonb);
end $$;
revoke all on function public.teacher_events(integer) from public, anon;
grant execute on function public.teacher_events(integer) to authenticated;

-- ---------- Email alert for new teacher plans ----------
-- Turned on for every admin who already gets website problem reports (same as earlier alerts).
update private.admin_notify set events = array_append(events, 'teacher_plan'), updated_at = now()
  where 'issue' = any(events) and not ('teacher_plan' = any(events));

-- Admin → Email saves the alert choices through this. It only kept the first five alert types, so saving
-- dropped the newer ones (problem reports, council permission and council file alerts). Now it keeps all of them.
create or replace function public.admin_email_notify(p_events text[], p_send_to text)
returns void language plpgsql security definer set search_path to '' as $$
declare st text := lower(trim(coalesce(p_send_to, '')));
  ev text[] := coalesce((select array_agg(distinct x order by x) from unnest(coalesce(p_events, '{}')) x
    where x in ('inquiry','profile','kiosk','registration','volunteer','issue','council_permission','council_file_delete','teacher_plan')), '{}');
begin
  if not private.is_admin() then raise exception 'Admins only'; end if;
  if st <> '' and not private.email_ok(st) then raise exception 'That email address doesn’t look right.'; end if;
  insert into private.admin_notify(user_id, events, send_to) values (auth.uid(), ev, nullif(st, ''))
    on conflict (user_id) do update set events = excluded.events, send_to = excluded.send_to, updated_at = now();
end $$;
