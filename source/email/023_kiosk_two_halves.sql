-- Kiosk: one screen, two halves (Dec 15, 2026)
-- Sign in  = 4-digit member code OR email/username + password, then today's headcount (+ optional note). Same code again = update or check out.
-- Sign up  = email, name, headcount; always joins the Seasonal workshops list; optional extra lists; optional
--            "email me the link to create my account" (the account_invite pre-approved message).
-- Staff unlock = an admin (email + website password) or a teacher (email + their member password/code).
-- Close out = checks out everyone still here (ends member hours, council service hours as usual) and records the day.
-- Every function needs the tablet's workshop staff sign-in, like the other kiosk functions.

create table if not exists private.kiosk_unlocks(
  token text primary key, kiosk_uid uuid, who text, created_at timestamptz not null default now(), expires_at timestamptz not null);
alter table private.kiosk_unlocks enable row level security;

create table if not exists private.kiosk_days(
  session_date date primary key, event_id uuid, closed_at timestamptz not null default now(), closed_by text);
alter table private.kiosk_days enable row level security;

-- 1) Look up a member: 4-digit code, OR email/username + their Flint Racing password (gives a 10-minute key for step 2).
--    Wrong codes and wrong passwords count toward the same 5-in-2-minutes lockout.
create table if not exists private.kiosk_member_keys(token text primary key, member_id uuid not null, expires_at timestamptz not null);
alter table private.kiosk_member_keys enable row level security;

create or replace function public.kiosk_code_lookup(p_code text, p_email text default null, p_pass text default null)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare m public.members; fails int; s public.workshop_signins; d date := (now() at time zone 'America/Detroit')::date;
  u text := lower(trim(coalesce(p_email,''))); sec private.member_secrets; k text;
begin
  if not private.has_staff('workshop') then raise exception 'The kiosk needs a workshop staff sign-in'; end if;
  delete from public.kiosk_attempts where at < now() - interval '1 day';
  delete from private.kiosk_member_keys where expires_at < now();
  select count(*) into fails from public.kiosk_attempts where user_id = auth.uid() and not ok and at > now() - interval '2 minutes';
  if fails >= 5 then return jsonb_build_object('ok', false, 'locked', true); end if;
  if u <> '' then
    if position('@' in u) > 0 then select * into m from public.members where lower(email) = u and status = 'approved' limit 1;
    else select * into m from public.members where username = u and status = 'approved'; end if;
    if m.id is not null then
      select * into sec from private.member_secrets where member_id = m.id;
      if not (sec.pass_hash is not null and (sec.locked_until is null or sec.locked_until < now())
              and extensions.crypt(coalesce(p_pass,''), sec.pass_hash) = sec.pass_hash) then m := null; end if;
    end if;
  else
    if coalesce(p_code,'') !~ '^\d{4}$' then return jsonb_build_object('ok', false); end if;
    select * into m from public.members where family_code = p_code and status = 'approved';
  end if;
  insert into public.kiosk_attempts(user_id, ok) values (auth.uid(), m.id is not null);
  if m.id is null then if u <> '' then perform pg_sleep(0.4); end if; return jsonb_build_object('ok', false, 'locked', fails + 1 >= 5); end if;
  if u <> '' then
    k := encode(extensions.gen_random_bytes(18), 'hex');
    insert into private.kiosk_member_keys(token, member_id, expires_at) values (k, m.id, now() + interval '10 minutes');
  end if;
  select * into s from public.workshop_signins where member_id = m.id and session_date = d order by created_at desc limit 1;
  return jsonb_build_object('ok', true, 'key', k,
    'first', split_part(trim(m.display_name), ' ', 1),
    'family', case when 'family' = any(m.roles) then regexp_replace(trim(m.display_name), '^.*\s', '') end,
    'kids', (select coalesce(jsonb_agg(x->>'name'), '[]'::jsonb) from jsonb_array_elements(coalesce(m.kids,'[]'::jsonb)) x where coalesce(x->>'name','') <> ''),
    'here', case when s.id is null then null else jsonb_build_object('id', s.id, 'at', s.created_at, 'kids', s.kids, 'adults', s.volunteers,
      'kid_names', coalesce(s.kid_names,'[]'::jsonb), 'out', s.checked_out_at) end);
end $$;

-- 2) Sign in (or update today's headcount) with a code or the key from a password sign-in. Starts the participation-hours clock.
create or replace function public.kiosk_code_signin(p_code text, p_kids integer, p_adults integer, p_kid_names text[], p_note text, p_event uuid, p_key text default null)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare d date := (now() at time zone 'America/Detroit')::date; m public.members; s public.workshop_signins; v_id uuid; clock boolean := false;
  k int := least(greatest(coalesce(p_kids,0),0),40); a int := least(greatest(coalesce(p_adults,0),0),40);
  n text := nullif(left(trim(regexp_replace(coalesce(p_note,''),'\s+',' ','g')),300),'');
  kn jsonb := (select coalesce(jsonb_agg(left(trim(x),40)), '[]'::jsonb) from unnest(coalesce(p_kid_names,'{}')) x where trim(x) <> '');
begin
  if not private.has_staff('workshop') then raise exception 'The kiosk needs a workshop staff sign-in'; end if;
  if nullif(p_key,'') is not null then
    select mm.* into m from private.kiosk_member_keys km join public.members mm on mm.id = km.member_id
      where km.token = p_key and km.expires_at > now() and mm.status = 'approved';
    if m.id is null then raise exception 'That took too long. Please sign in again'; end if;
  else
    if coalesce(p_code,'') !~ '^\d{4}$' then raise exception 'That code didn’t match'; end if;
    select * into m from public.members where family_code = p_code and status = 'approved';
    if m.id is null then raise exception 'That code didn’t match'; end if;
  end if;
  if k + a < 1 then raise exception 'Count at least one person'; end if;
  select * into s from public.workshop_signins where member_id = m.id and session_date = d order by created_at desc limit 1;
  if s.id is not null then
    update public.workshop_signins set kids = k, volunteers = a, kid_names = case when jsonb_array_length(kn) > 0 then kn else kid_names end,
      notes = coalesce(left(case when n is null then notes when notes is null then n else notes || ' · ' || n end, 300), notes),
      checked_out_at = null, event_id = coalesce(event_id, p_event) where id = s.id;
    v_id := s.id;
  else
    insert into public.workshop_signins(session_date, event_id, last_name, kids, volunteers, created_by, source, guest_email, member_id, kid_names, notes)
      values (d, p_event, left(trim(m.display_name),60), k, a, auth.uid(), 'kiosk', lower(m.email), m.id, case when jsonb_array_length(kn) > 0 then kn end, n)
      returning id into v_id;
  end if;
  if nullif(p_key,'') is not null then delete from private.kiosk_member_keys where token = p_key; end if;
  update public.member_hours set ended_at = started_at, note = coalesce(note || ' · ', '') || 'No clock-out recorded. Ask an admin to fix these hours.'
    where member_id = m.id and ended_at is null and started_at <= now() - interval '16 hours';
  if not exists (select 1 from public.member_hours where member_id = m.id and ended_at is null) then
    insert into public.member_hours(member_id, kind, note, added_by) values (m.id, 'workshop', 'Workshop · kiosk', 'kiosk');
    clock := true;
  end if;
  perform private.log(m.id, m.username, 'clock_in', 'workshop kiosk');
  return jsonb_build_object('ok', true, 'id', v_id, 'first', split_part(trim(m.display_name),' ',1), 'updated', s.id is not null,
    'council', 'council' = any(m.roles), 'clock', clock);
end $$;

-- 3) New sign-up: email + name + headcount. Always on the Seasonal workshops list; extra lists optional.
create or replace function public.kiosk_signup(p_email text, p_name text, p_kids integer, p_adults integer, p_lists text[], p_note text, p_invite boolean, p_event uuid)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare d date := (now() at time zone 'America/Detroit')::date; em text := lower(trim(coalesce(p_email,'')));
  nm text := left(regexp_replace(trim(coalesce(p_name,'')),'\s+',' ','g'),60); sp int; v_id uuid; iq uuid; mem public.members;
  k int := least(greatest(coalesce(p_kids,0),0),40); a int := least(greatest(coalesce(p_adults,0),0),40);
  n text := nullif(left(trim(regexp_replace(coalesce(p_note,''),'\s+',' ','g')),300),'');
  pr text[] := array(select distinct x from unnest(array['workshops'] || private.clean_prefs(p_lists)) x where x <> 'account' and private.list_ok(x));
  names text; v jsonb; invited boolean := false;
begin
  if not private.has_staff('workshop') then raise exception 'The kiosk needs a workshop staff sign-in'; end if;
  if not private.email_ok(em) then raise exception 'That email doesn’t look right'; end if;
  if char_length(nm) < 2 then raise exception 'Add your name'; end if;
  if k + a < 1 then raise exception 'Count at least one person'; end if;
  if (select count(*) from public.workshop_signins where source = 'signup' and created_at > now() - interval '5 minutes') >= 40 then
    raise exception 'Please ask a staff member to sign you in'; end if;
  select * into mem from public.members where lower(email) = em and status = 'approved' limit 1;
  insert into public.workshop_signins(session_date, event_id, last_name, kids, volunteers, created_by, source, guest_email, wants_account, notes, member_id)
    values (d, p_event, nm, k, a, auth.uid(), 'signup', em, coalesce(p_invite,false) and mem.id is null, n, null)
    returning id into v_id;
  names := array_to_string(array(select l.name from private.email_lists l where l.key = any(pr) order by l.sort, l.name), ', ');
  sp := nullif(position(' ' in reverse(nm)),0);
  insert into public.inquiries(first_name,last_name,role,interests,youth_count,message,email,contact_by,best_time,email_updates,status)
    values (case when sp is null then nm else left(nm, char_length(nm)-sp) end, case when sp is null then '' else right(nm, sp-1) end,
      'Workshop guest', 'Email updates: '||coalesce(nullif(names,''),'Seasonal workshops'), k,
      'Signed up at the workshop kiosk on '||to_char(d,'FMMonth FMDD, YYYY')||'.'||case when coalesce(p_invite,false) then ' Asked for the link to create an account.' else '' end,
      em, 'Email', 'Any time', true, 'new')
    returning id into iq;
  -- lists the inquiry text can't express (lists an admin made): add by hand, unless they unsubscribed
  insert into private.list_people(email, topic, name, status, source, note)
    select em, x, nm, 'on', 'added', 'Kiosk sign-up '||to_char(d,'FMMon FMDD')
      from unnest(pr) x where x not in ('workshops','building','volunteers','council')
        and not exists (select 1 from private.email_optout o where o.email = em)
        and not exists (select 1 from private.list_people p where p.email = em and p.topic = x and p.status = 'off' and p.source = 'unsubscribed')
    on conflict (email, topic) do nothing;
  if coalesce(p_invite,false) and mem.id is null
     and not exists (select 1 from private.email_outbox where template_key = 'account_invite' and to_email = em and created_at > now() - interval '24 hours') then
    v := private.email_vars('inquiries', iq);
    if v is not null then
      perform private.email_queue('auto', em, v->>'to_name', private.email_fill(t.subject, v), private.email_fill(t.body, v), null, 'inquiries', iq, t.key, null, null, null)
        from private.email_templates t where t.key = 'account_invite';
      perform private.email_kick();
      invited := true;
    end if;
  end if;
  return jsonb_build_object('ok', true, 'id', v_id, 'first', split_part(nm,' ',1), 'member', mem.id is not null, 'invited', invited, 'lists', names);
end $$;

-- 4) Staff unlock: an admin (website password) or a teacher (their member password). Gives a 15-minute token.
create or replace function public.kiosk_staff_unlock(p_email text, p_pass text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare em text := lower(trim(coalesce(p_email,''))); fails int; who text; u auth.users; m public.members; s private.member_secrets; tok text;
begin
  if not private.has_staff('workshop') then raise exception 'The kiosk needs a workshop staff sign-in'; end if;
  select count(*) into fails from public.kiosk_attempts where user_id = auth.uid() and not ok and at > now() - interval '2 minutes';
  if fails >= 5 then return jsonb_build_object('ok', false, 'locked', true); end if;
  select * into u from auth.users where lower(email) = em and exists (select 1 from public.admins a where a.user_id = auth.users.id) limit 1;
  if u.id is not null and u.encrypted_password is not null and coalesce(p_pass,'') <> ''
     and extensions.crypt(p_pass, u.encrypted_password) = u.encrypted_password then
    who := coalesce(nullif(u.raw_user_meta_data->>'full_name',''), split_part(u.email::text,'@',1));
  else
    select * into m from public.members where lower(email) = em and status = 'approved' and 'teacher' = any(roles) limit 1;
    if m.id is not null then select * into s from private.member_secrets where member_id = m.id; end if;
    if s.pass_hash is not null and (s.locked_until is null or s.locked_until < now())
       and extensions.crypt(coalesce(p_pass,''), s.pass_hash) = s.pass_hash then who := m.display_name; end if;
  end if;
  insert into public.kiosk_attempts(user_id, ok) values (auth.uid(), who is not null);
  if who is null then perform pg_sleep(0.5); return jsonb_build_object('ok', false, 'locked', fails + 1 >= 5); end if;
  delete from private.kiosk_unlocks where expires_at < now();
  tok := encode(extensions.gen_random_bytes(18), 'hex');
  insert into private.kiosk_unlocks(token, kiosk_uid, who, expires_at) values (tok, auth.uid(), left(who,80), now() + interval '15 minutes');
  return jsonb_build_object('ok', true, 'who', who, 'token', tok);
end $$;

-- 5) Everything about one day, for the close-out screen and Workshop sign-in.
create or replace function public.kiosk_day_summary(p_date date default null)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare d date := coalesce(p_date, (now() at time zone 'America/Detroit')::date); kd private.kiosk_days;
begin
  if not private.has_staff('workshop') then raise exception 'Workshop staff only'; end if;
  select * into kd from private.kiosk_days where session_date = d;
  return jsonb_build_object('date', d,
    'closed', case when kd.session_date is null then null else jsonb_build_object('at', kd.closed_at, 'by', kd.closed_by) end,
    'groups', (select count(*) from public.workshop_signins where session_date = d),
    'kids', (select coalesce(sum(kids),0) from public.workshop_signins where session_date = d),
    'adults', (select coalesce(sum(volunteers),0) from public.workshop_signins where session_date = d),
    'signins', (select coalesce(jsonb_agg(jsonb_build_object('name', last_name, 'kids', kids, 'adults', volunteers, 'kid_names', kid_names,
        'at', created_at, 'out', checked_out_at, 'source', source, 'member', member_id is not null) order by created_at), '[]'::jsonb)
        from public.workshop_signins where session_date = d and source <> 'signup'),
    'signups', (select coalesce(jsonb_agg(jsonb_build_object('name', last_name, 'email', guest_email, 'kids', kids, 'adults', volunteers,
        'at', created_at, 'account', wants_account) order by created_at), '[]'::jsonb)
        from public.workshop_signins where session_date = d and source = 'signup'),
    'notes', (select coalesce(jsonb_agg(jsonb_build_object('name', last_name, 'note', notes, 'review', review, 'rating', rating, 'at', created_at) order by created_at), '[]'::jsonb)
        from public.workshop_signins where session_date = d and (notes is not null or review is not null or rating is not null)));
end $$;

-- 6) Close out the day: everyone still here is checked out (hours end), then the day is marked closed.
create or replace function public.kiosk_close_day(p_token text, p_event uuid)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare d date := (now() at time zone 'America/Detroit')::date; un private.kiosk_unlocks; r record;
begin
  if not private.has_staff('workshop') then raise exception 'The kiosk needs a workshop staff sign-in'; end if;
  select * into un from private.kiosk_unlocks where token = p_token and expires_at > now();
  if un.token is null then raise exception 'Staff sign-in expired. Sign in again to close out'; end if;
  for r in select id from public.workshop_signins where session_date = d and checked_out_at is null and member_id is not null and source in ('seasonal','kiosk') loop
    perform public.kiosk_seasonal_checkout(r.id, null, null);
  end loop;
  update public.workshop_signins set checked_out_at = now() where session_date = d and checked_out_at is null and source <> 'desk';
  insert into private.kiosk_days(session_date, event_id, closed_at, closed_by) values (d, p_event, now(), un.who)
    on conflict (session_date) do update set closed_at = now(), closed_by = excluded.closed_by, event_id = coalesce(excluded.event_id, private.kiosk_days.event_id);
  return public.kiosk_day_summary(d);
end $$;

-- Check out now also accepts member-code sign-ins (source 'kiosk'); unchanged otherwise.
create or replace function public.kiosk_seasonal_checkout(p_id uuid, p_rating integer, p_note text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare d date := (now() at time zone 'America/Detroit')::date; s public.workshop_signins; m public.members; o public.member_hours;
  r smallint := case when p_rating between 1 and 5 then p_rating end; n text := nullif(left(trim(coalesce(p_note,'')),600),'');
  h numeric := null; clocked numeric; ca public.council_attendance; svc boolean := false; t text;
begin
  if not private.has_staff('workshop') then raise exception 'The kiosk needs a workshop staff sign-in'; end if;
  select * into s from public.workshop_signins where id = p_id and session_date = d and source in ('seasonal','kiosk');
  if s.id is null then raise exception 'We couldn’t find today’s sign-in'; end if;
  update public.workshop_signins set checked_out_at = coalesce(checked_out_at, now()),
    rating = coalesce(r, rating), review = coalesce(n, review), reviewed_at = case when r is not null or n is not null then now() else reviewed_at end
    where id = s.id;
  if s.member_id is not null and s.checked_out_at is null then
    select * into m from public.members where id = s.member_id;
    select * into o from public.member_hours where member_id = s.member_id and ended_at is null order by started_at desc limit 1;
    if o.id is not null then
      update public.member_hours set ended_at = now() where id = o.id;
      h := round(extract(epoch from (now() - o.started_at))::numeric / 3600, 2);
      perform private.log(m.id, m.username, 'clock_out', 'workshop kiosk');
    end if;
    if 'council' = any(coalesce(m.roles,'{}')) and s.event_id is not null then
      select coalesce(sum(extract(epoch from (ended_at - started_at)) / 3600), 0) into clocked from public.member_hours
        where member_id = m.id and ended_at is not null and (started_at at time zone 'America/Detroit')::date = d;
      select * into ca from public.council_attendance where member_id = m.id and source = 'site_event' and ref_id = s.event_id;
      if clocked >= 0.25 and not (ca.id is not null and (ca.status = 'verified' or (ca.status = 'pending' and ca.confirmed_by is not null))) then
        select title into t from public.events where id = s.event_id;
        insert into public.council_attendance(member_id, source, ref_id, kind, session_date, title, hours, status, verified_by)
          values (m.id, 'site_event', s.event_id, 'seasonal', d, left(coalesce(t,'Seasonal Workshop'),140), least(round(clocked,2),12), 'pending', 'Kiosk check-in')
          on conflict (member_id, source, ref_id) do update set kind = excluded.kind, session_date = excluded.session_date, title = excluded.title,
            hours = excluded.hours, status = 'pending', verified_by = excluded.verified_by, verified_at = null, confirmed_by = null;
        svc := true;
      end if;
    end if;
  end if;
  return jsonb_build_object('ok',true,'hours',h,'service',svc);
end $$;

revoke all on function public.kiosk_code_lookup(text,text,text), public.kiosk_code_signin(text,integer,integer,text[],text,uuid,text),
  public.kiosk_signup(text,text,integer,integer,text[],text,boolean,uuid), public.kiosk_staff_unlock(text,text),
  public.kiosk_day_summary(date), public.kiosk_close_day(text,uuid) from public, anon;
grant execute on function public.kiosk_code_lookup(text,text,text), public.kiosk_code_signin(text,integer,integer,text[],text,uuid,text),
  public.kiosk_signup(text,text,integer,integer,text[],text,boolean,uuid), public.kiosk_staff_unlock(text,text),
  public.kiosk_day_summary(date), public.kiosk_close_day(text,uuid) to authenticated;
