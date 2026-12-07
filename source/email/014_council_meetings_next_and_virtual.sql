-- Dec 7, 2026: one place to schedule council meetings, "next meeting" set from Meeting mode, optional online (video call) meetings.
-- Applied as migration council_meetings_next_and_virtual.

-- 1. Online meetings: a flag plus the video call link (Zoom, Google Meet, Teams…). Council members only can read meetings (cmt_read).
alter table public.council_meetings
  add column if not exists virtual boolean not null default false,
  add column if not exists join_url text;
alter table public.council_meetings drop constraint if exists council_meetings_join_url_ok;
alter table public.council_meetings add constraint council_meetings_join_url_ok
  check (join_url is null or (char_length(join_url) <= 500 and join_url ~* '^https://[^[:space:]]+$'));

-- "Friday, December 18 from 4:30 PM to 6:30 PM at the garage" / "... online (video call)"
create or replace function private.council_meeting_when(m public.council_meetings)
 returns text language sql stable set search_path to ''
as $function$
  select to_char(m.meeting_date, 'FMDay, FMMonth FMDD')
    || coalesce(case when m.end_time is not null then ', from ' || private.fmt_hm(m.start_time) || ' to ' || private.fmt_hm(m.end_time)
                     else ' at ' || private.fmt_hm(m.start_time) end, '')
    || case when m.virtual then ', online (video call)' else coalesce(' at ' || nullif(trim(m.location), ''), '') end
$function$;

-- Students get the join link; parents are told it's online.
create or replace function private.council_meeting_join(m public.council_meetings, p_who text)
 returns text language sql stable set search_path to ''
as $function$
  select case when not m.virtual then ''
    when p_who = 'parent' then E'\n\n' || 'This meeting is online. Students get the video call link by email and in the portal.'
    when m.join_url is not null then E'\n\n' || 'Join the video call: ' || m.join_url
    else E'\n\n' || 'This meeting is online. The video call link will be in the portal before it starts.' end
$function$;

create or replace function private.council_meeting_mail(p_id uuid, p_kind text, p_change text default null)
 returns integer language plpgsql security definer set search_path to ''
as $function$
declare m public.council_meetings; r record; n int := 0; v_batch uuid := gen_random_uuid(); subj text; body text; first text; v_when text; main text;
begin
  select * into m from public.council_meetings where id = p_id;
  if m.id is null then return 0; end if;
  v_when := private.council_meeting_when(m);
  subj := case p_kind
    when 'cancel' then 'Cancelled: Leadership Council meeting on ' || to_char(m.meeting_date, 'FMDy, FMMon FMDD')
    when 'update' then 'Updated: Leadership Council meeting on ' || to_char(m.meeting_date, 'FMDy, FMMon FMDD')
    when 'remind' then 'Reminder: Leadership Council meets tomorrow'
    else 'Leadership Council meeting: ' || to_char(m.meeting_date, 'FMDy, FMMon FMDD') end;
  main := case p_kind
        when 'cancel' then 'The Leadership Council meeting on ' || v_when || ' is cancelled.'
        when 'update' then 'The Leadership Council meeting has changed.' || coalesce(E'\n\n' || p_change, '') || E'\n\n' || 'Now: ' || v_when || '.'
        when 'remind' then 'A reminder that Leadership Council meets tomorrow, ' || v_when || '.'
        else 'Leadership Council meets ' || v_when || '.' end;
  for r in select * from private.council_mail_audience(m.notify_parents) loop
    first := split_part(trim(coalesce(r.name, '')), ' ', 1);
    body := 'Hi' || case when first <> '' then ' ' || first else '' end || ',' || E'\n\n' ||
      case when r.who = 'parent' then 'You’re receiving this as a parent or guardian of a Flint Racing Student Leadership Council member.' || E'\n\n' else '' end ||
      main ||
      case when p_kind <> 'cancel' then private.council_meeting_join(m, r.who) else '' end ||
      case when p_kind <> 'cancel' and r.who = 'student' then E'\n\n' || 'If you’re available, we’d love to see you there. No need to reply to this email.' else '' end ||
      case when p_kind <> 'cancel' and nullif(trim(coalesce(m.notes, '')), '') is not null then E'\n\n' || trim(m.notes) else '' end ||
      case when r.who = 'parent' then E'\n\n' || 'Questions? Reply to this email.'
           else E'\n\n' || 'All of our scheduled meetings are in the Leadership Council portal: https://flintracing.org/#council/meeting' end ||
      E'\n\n' || 'Warm regards,' || E'\n' || 'The Flint Racing and STEM Team';
    if private.email_queue('update', r.email, r.name, subj, body, null, 'council_meetings', m.id, 'council_meeting_' || p_kind, auth.uid(), v_batch, null) is not null then n := n + 1; end if;
  end loop;
  return n;
end $function$;

create or replace function private.council_team_mail(p_id uuid, p_kind text, p_change text default null)
 returns integer language plpgsql security definer set search_path to ''
as $function$
declare m public.council_meetings; r record; n int := 0; v_batch uuid := gen_random_uuid(); subj text; body text; first text; v_when text; pj text;
begin
  select * into m from public.council_meetings where id = p_id and kind = 'team';
  if m.id is null then return 0; end if;
  v_when := private.council_meeting_when(m);
  select title into pj from public.council_projects where id = m.project_id;
  subj := case p_kind when 'cancel' then 'Cancelled: ' || m.title || ' on ' || to_char(m.meeting_date, 'FMDy, FMMon FMDD')
                      when 'update' then 'Updated: ' || m.title || ' on ' || to_char(m.meeting_date, 'FMDy, FMMon FMDD')
                      else 'Team meeting: ' || m.title || ' on ' || to_char(m.meeting_date, 'FMDy, FMMon FMDD') end;
  for r in select distinct on (lower(mm.email)) mm.email, mm.display_name from public.members mm
           where mm.status = 'approved' and 'council' = any(mm.roles) and private.email_ok(lower(trim(coalesce(mm.email, ''))))
             and (cardinality(m.invited) = 0 or mm.id = any(m.invited)) loop
    first := split_part(trim(coalesce(r.display_name, '')), ' ', 1);
    body := 'Hi' || case when first <> '' then ' ' || first else '' end || ',' || E'\n\n' ||
      case p_kind when 'cancel' then 'The team meeting "' || m.title || '" on ' || v_when || ' is cancelled.'
        when 'update' then 'The team meeting "' || m.title || '" has changed.' || coalesce(E'\n\n' || p_change, '') || E'\n\n' || 'Now: ' || v_when || '.'
        else 'Your Co-Presidents scheduled a team meeting: ' || m.title || coalesce(' (' || pj || ')', '') || ', ' || v_when || '.' end ||
      case when p_kind <> 'cancel' then private.council_meeting_join(m, 'student') else '' end ||
      case when p_kind <> 'cancel' and nullif(trim(coalesce(m.notes, '')), '') is not null then E'\n\n' || 'The plan: ' || trim(m.notes) else '' end ||
      E'\n\n' || 'It counts toward your service hours once Kendall approves it. See it in your portal: https://flintracing.org/#council/meeting' ||
      E'\n\n' || 'Flint Racing & STEM';
    if private.email_queue('update', r.email, r.display_name, subj, body, null, 'council_meetings', m.id, 'council_team_' || p_kind, auth.uid(), v_batch, null) is not null then n := n + 1; end if;
  end loop;
  return n;
end $function$;

-- 2. Council meeting save: Kendall (Admin → Events) any time; Co-Presidents may set the NEXT meeting from Meeting mode
--    (a new future meeting, or change one they set themselves). Cancel/remove stays admin-only (council_meeting_remove).
drop function if exists public.admin_council_meeting_save(uuid, date, text, text, text, text, text, boolean, boolean, boolean);
create function public.admin_council_meeting_save(p_id uuid, p_date date, p_start text, p_end text, p_location text, p_title text, p_notes text,
    p_notify boolean default true, p_remind boolean default true, p_parents boolean default null, p_virtual boolean default null, p_join_url text default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare old public.council_meetings; v_id uuid; v_title text := left(coalesce(nullif(trim(p_title), ''), 'Leadership Council meeting'), 120);
  v_start text := nullif(trim(coalesce(p_start, '')), ''); v_end text := nullif(trim(coalesce(p_end, '')), ''); chg text[] := '{}'; sent int := 0; v_new public.council_meetings;
  v_adm boolean := private.is_admin(); v_url text := nullif(trim(coalesce(p_join_url, '')), ''); v_virt boolean;
begin
  if not (v_adm or private.council_lead()) then raise exception 'Only Kendall or a Co-President can set a council meeting.'; end if;
  if p_date is null then raise exception 'Pick a date.'; end if;
  if not v_adm and p_date < (now() at time zone 'America/Detroit')::date then raise exception 'The next meeting has to be today or later.'; end if;
  if v_start is not null and v_start !~ '^\d{2}:\d{2}$' then raise exception 'Start time doesn’t look right.'; end if;
  if v_end is not null and v_end !~ '^\d{2}:\d{2}$' then raise exception 'End time doesn’t look right.'; end if;
  if v_start is not null and v_end is not null and v_end <= v_start then raise exception 'The meeting has to end after it starts.'; end if;
  if v_url is not null and (char_length(v_url) > 500 or v_url !~* '^https://[^[:space:]]+$') then raise exception 'The video call link should start with https://'; end if;
  if p_id is null then
    v_virt := coalesce(p_virtual, false);
    insert into public.council_meetings(meeting_date, title, hours, start_time, end_time, location, notes, remind, notify_parents, virtual, join_url, created_by_user, created_by_member, author_name, updated_at)
      values (p_date, v_title, 2, v_start, v_end, nullif(left(trim(coalesce(p_location, '')), 160), ''), nullif(left(trim(coalesce(p_notes, '')), 1000), ''),
              coalesce(p_remind, true), coalesce(p_parents, true), v_virt, case when v_virt then v_url end, auth.uid(), private.member_id(),
              case when v_adm then 'Admin' else private.council_actor() end, now())
      returning id into v_id;
    if coalesce(p_notify, true) then sent := private.council_meeting_mail(v_id, 'new'); end if;
    return jsonb_build_object('id', v_id, 'sent', sent, 'changed', false);
  end if;
  select * into old from public.council_meetings where id = p_id and kind = 'council';
  if old.id is null then raise exception 'That meeting wasn’t found.'; end if;
  if not v_adm and (old.created_by_user is distinct from auth.uid() or old.meeting_date < (now() at time zone 'America/Detroit')::date) then
    raise exception 'Only Kendall can change this meeting. Ask her to reschedule it.'; end if;
  v_virt := coalesce(p_virtual, old.virtual);
  update public.council_meetings set meeting_date = p_date, title = v_title, start_time = v_start, end_time = v_end,
      location = nullif(left(trim(coalesce(p_location, '')), 160), ''), notes = nullif(left(trim(coalesce(p_notes, '')), 1000), ''),
      remind = coalesce(p_remind, true), notify_parents = coalesce(p_parents, old.notify_parents), cancelled_at = null, updated_at = now(),
      virtual = v_virt, join_url = case when not v_virt then null when p_virtual is null and p_join_url is null then old.join_url else v_url end,
      reminded_at = case when p_date <> old.meeting_date or v_start is distinct from old.start_time then null else old.reminded_at end
    where id = p_id returning * into v_new;
  if old.cancelled_at is not null then chg := chg || 'This meeting is back on (it was cancelled).'::text; end if;
  if p_date <> old.meeting_date or v_start is distinct from old.start_time or v_end is distinct from old.end_time then
    chg := chg || ('Rescheduled. It was ' || private.council_meeting_when(old) || '.')::text;
  end if;
  if v_new.virtual and not old.virtual then chg := chg || 'This meeting is now online (video call).'::text;
  elsif old.virtual and not v_new.virtual then chg := chg || ('This meeting is back in person' || coalesce(' at ' || v_new.location, '') || '.')::text;
  elsif v_new.virtual and v_new.join_url is distinct from old.join_url and v_new.join_url is not null then chg := chg || 'There’s a new video call link.'::text;
  elsif coalesce(v_new.location, '') <> coalesce(old.location, '') then chg := chg || ('New place: ' || coalesce(v_new.location, 'to be announced') || '.')::text; end if;
  if coalesce(v_new.notes, '') <> coalesce(old.notes, '') and v_new.notes is not null then chg := chg || 'The meeting details were updated.'::text; end if;
  if coalesce(p_notify, true) then sent := private.council_meeting_mail(p_id, 'update', nullif(array_to_string(chg, E'\n'), '')); end if;
  return jsonb_build_object('id', p_id, 'sent', sent, 'changed', cardinality(chg) > 0);
end $function$;
revoke all on function public.admin_council_meeting_save(uuid, date, text, text, text, text, text, boolean, boolean, boolean, boolean, text) from public, anon;
grant execute on function public.admin_council_meeting_save(uuid, date, text, text, text, text, text, boolean, boolean, boolean, boolean, text) to authenticated;

-- 3. Team meetings (Co-Presidents, from Meeting mode): same, plus online option.
drop function if exists public.council_team_meeting_save(uuid, date, text, text, text, text, text, uuid[], uuid, boolean);
create function public.council_team_meeting_save(p_id uuid, p_date date, p_start text, p_end text, p_location text, p_title text, p_notes text,
    p_invited uuid[] default '{}'::uuid[], p_project uuid default null, p_notify boolean default true, p_virtual boolean default null, p_join_url text default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare old public.council_meetings; v_id uuid; v_hours numeric; sent int := 0; chg text[] := '{}'; v_virt boolean; v_url text := nullif(trim(coalesce(p_join_url, '')), '');
  v_title text := left(coalesce(nullif(trim(p_title), ''), 'Team meeting'), 120);
  v_start text := nullif(trim(coalesce(p_start, '')), ''); v_end text := nullif(trim(coalesce(p_end, '')), '');
begin
  if not private.council_lead() then raise exception 'Only a Co-President can schedule a team meeting.'; end if;
  if p_date is null then raise exception 'Pick a date.'; end if;
  if v_start is not null and v_start !~ '^\d{2}:\d{2}$' then raise exception 'Start time doesn’t look right.'; end if;
  if v_end is not null and v_end !~ '^\d{2}:\d{2}$' then raise exception 'End time doesn’t look right.'; end if;
  if v_start is not null and v_end is not null and v_end <= v_start then raise exception 'The meeting has to end after it starts.'; end if;
  if v_url is not null and (char_length(v_url) > 500 or v_url !~* '^https://[^[:space:]]+$') then raise exception 'The video call link should start with https://'; end if;
  v_hours := case when v_start is not null and v_end is not null
    then least(12, greatest(0.25, round((extract(epoch from (v_end::time - v_start::time)) / 3600)::numeric * 4) / 4)) else 1 end;
  if p_id is null then
    v_virt := coalesce(p_virtual, false);
    insert into public.council_meetings(kind, meeting_date, title, hours, start_time, end_time, location, notes, remind, invited, project_id, virtual, join_url, created_by_user, created_by_member, author_name, updated_at)
      values ('team', p_date, v_title, v_hours, v_start, v_end, nullif(left(trim(coalesce(p_location, '')), 160), ''), nullif(left(trim(coalesce(p_notes, '')), 1000), ''),
              false, coalesce(p_invited, '{}'), p_project, v_virt, case when v_virt then v_url end, auth.uid(), private.member_id(), private.council_actor(), now())
      returning id into v_id;
    if coalesce(p_notify, true) then sent := private.council_team_mail(v_id, 'new'); end if;
    return jsonb_build_object('id', v_id, 'sent', sent);
  end if;
  select * into old from public.council_meetings where id = p_id and kind = 'team';
  if old.id is null then raise exception 'That team meeting wasn’t found.'; end if;
  v_virt := coalesce(p_virtual, old.virtual);
  update public.council_meetings set meeting_date = p_date, title = v_title, hours = v_hours, start_time = v_start, end_time = v_end,
      location = nullif(left(trim(coalesce(p_location, '')), 160), ''), notes = nullif(left(trim(coalesce(p_notes, '')), 1000), ''),
      invited = coalesce(p_invited, old.invited), project_id = coalesce(p_project, old.project_id), cancelled_at = null, updated_at = now(),
      virtual = v_virt, join_url = case when not v_virt then null when p_virtual is null and p_join_url is null then old.join_url else v_url end
    where id = p_id;
  if p_date <> old.meeting_date or v_start is distinct from old.start_time or v_end is distinct from old.end_time then
    chg := chg || ('Rescheduled. It was ' || private.council_meeting_when(old) || '.')::text; end if;
  if v_virt and not old.virtual then chg := chg || 'This meeting is now online (video call).'::text;
  elsif old.virtual and not v_virt then chg := chg || 'This meeting is back in person.'::text;
  elsif coalesce(nullif(trim(p_location), ''), '') <> coalesce(old.location, '') then chg := chg || ('New place: ' || coalesce(nullif(trim(p_location), ''), 'to be announced') || '.')::text; end if;
  if coalesce(p_notify, true) then sent := private.council_team_mail(p_id, 'update', nullif(array_to_string(chg, E'\n'), '')); end if;
  return jsonb_build_object('id', p_id, 'sent', sent);
end $function$;
revoke all on function public.council_team_meeting_save(uuid, date, text, text, text, text, text, uuid[], uuid, boolean, boolean, text) from public, anon;
grant execute on function public.council_team_meeting_save(uuid, date, text, text, text, text, text, uuid[], uuid, boolean, boolean, text) to authenticated;
