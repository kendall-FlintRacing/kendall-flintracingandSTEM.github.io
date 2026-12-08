-- "Report an issue" (Dec 8, 2026): visitors send a note plus a picture of the page they were on.
-- Saves to public.site_issues; pictures go to the PRIVATE storage bucket issue-shots (only admins can open them).
-- Admins who turned on the "issue" alert get an email for each report.

create table public.site_issues (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  note text not null check (char_length(note) between 3 and 4000),
  name text check (name is null or char_length(name) <= 120),
  email text check (email is null or (char_length(email) <= 200 and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')),
  page text check (page is null or char_length(page) <= 300),
  page_title text check (page_title is null or char_length(page_title) <= 200),
  url text check (url is null or char_length(url) <= 1000),
  screen text check (screen is null or char_length(screen) <= 60),
  browser text check (browser is null or char_length(browser) <= 400),
  shot_path text check (shot_path is null or shot_path ~ '^shots/[A-Za-z0-9._-]{6,80}\.(jpg|png|webp)$'),
  user_id uuid default auth.uid(),
  status text not null default 'new' check (status in ('new','in progress','done')),
  admin_note text check (admin_note is null or char_length(admin_note) <= 2000),
  closed_at timestamptz
);
create index site_issues_created on public.site_issues (created_at desc);
alter table public.site_issues enable row level security;

create policy "anyone can report an issue" on public.site_issues for insert to anon, authenticated
  with check (status = 'new' and admin_note is null and closed_at is null and (user_id is null or user_id = (select auth.uid())));
create policy "admins read issues" on public.site_issues for select to authenticated using ((select private.is_admin()));
create policy "admins update issues" on public.site_issues for update to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admins delete issues" on public.site_issues for delete to authenticated using ((select private.is_admin()));
grant insert on public.site_issues to anon, authenticated;
grant select, update, delete on public.site_issues to authenticated;

create trigger site_issues_closed before insert or update of status on public.site_issues
  for each row execute function private.tg_closed_at('done');

-- keep a flood of reports from filling the inbox and storage
create or replace function private.tg_issue_guard() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if (select count(*) from public.site_issues where created_at > now() - interval '10 minutes') >= 30 then
    raise exception 'We’re getting a lot of reports right now. Please try again in a few minutes, or email info@flintracing.org.';
  end if;
  return new;
end $$;
create trigger site_issues_guard before insert on public.site_issues for each row execute function private.tg_issue_guard();

-- email alert to admins who turned on "issue" (Admin → Email → Alerts)
create or replace function private.tg_email_issue() returns trigger language plpgsql security definer set search_path to '' as $$
declare site text;
begin
  begin
    site := coalesce(nullif(private.setting('email_site'), ''), 'https://flintracing.org');
    perform private.email_alert('issue', 'Site problem reported: ' || left(coalesce(nullif(new.page_title, ''), new.page, 'a page'), 60),
      'Someone reported a problem with the website.' || E'\n\n' ||
      'Page: ' || coalesce(nullif(new.page_title, ''), '') || coalesce(' (' || nullif(new.page, '') || ')', '') || E'\n' ||
      coalesce('From: ' || nullif(trim(coalesce(new.name, '') || ' ' || coalesce('<' || new.email || '>', '')), '') || E'\n', '') ||
      coalesce('Screen: ' || nullif(new.screen, '') || E'\n', '') ||
      E'\n' || 'What they said:' || E'\n' || new.note || E'\n\n' ||
      case when new.shot_path is not null then 'They included a picture of the page. ' else 'No picture was included. ' end ||
      'See it in Admin → Website → Site problems: ' || site || '/#admin',
      new.email, 'site_issues', new.id);
  exception when others then
    raise warning 'email (issue): %', sqlerrm;
  end;
  return null;
end $$;
create trigger email_on_issue after insert on public.site_issues for each row execute function private.tg_email_issue();

-- private folder for the page pictures: visitors can add, only admins can open or remove
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('issue-shots', 'issue-shots', false, 4194304, array['image/jpeg','image/png','image/webp']);
create policy "anyone uploads issue pictures" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'issue-shots' and (storage.foldername(name))[1] = 'shots');
create policy "admins view issue pictures" on storage.objects for select to authenticated
  using (bucket_id = 'issue-shots' and (select private.is_admin()));
create policy "admins remove issue pictures" on storage.objects for delete to authenticated
  using (bucket_id = 'issue-shots' and (select private.is_admin()));

-- the admin(s) who already get every alert also get these
update private.admin_notify set events = array_append(events, 'issue'), updated_at = now()
  where not ('issue' = any(events)) and events @> array['inquiry','profile','registration','volunteer'];
