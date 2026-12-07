-- Dec 7, 2026: admin edits and approves service hours line by line (Admin tools → Service hours).
-- Applied in Supabase as migration council_hours_admin_edit_approve.
-- p_items: [{"k":"att"|"proj","id":"<uuid>","h":<new hours, optional>,"x":true to decline}]
-- p_approve: true = approve the listed lines (pending/confirmed → verified) so they count toward the student's total.
-- A submitted monthly report flips to approved once nothing in that month is waiting.

create or replace function public.council_hours_admin(p_items jsonb, p_approve boolean default false)
returns integer language plpgsql security definer set search_path to '' as $f$
declare it jsonb; k text; lid uuid; h numeric; dec boolean; who text := private.council_actor(); n int := 0; months date[] := '{}'; d date; st text;
begin
  if not private.is_admin() then raise exception 'Only an admin can change or approve service hours.'; end if;
  if jsonb_typeof(p_items) <> 'array' then raise exception 'Nothing to save.'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    k := it->>'k'; lid := (it->>'id')::uuid;
    h := case when it ? 'h' and it->>'h' is not null then (it->>'h')::numeric end;
    dec := coalesce((it->>'x')::boolean, false);
    if k = 'att' then
      select status, session_date into st, d from public.council_attendance where id = lid;
      if st is null then continue; end if;
      update public.council_attendance set
        hours = case when h is null then hours else least(greatest(h, 0), 24) end,
        status = case when dec then 'rejected' when p_approve and status = 'pending' then 'verified' else status end,
        confirmed_by = case when (dec or p_approve) and status = 'pending' then coalesce(confirmed_by, who) else confirmed_by end,
        verified_by = case when p_approve and not dec and status = 'pending' then who else verified_by end,
        verified_at = case when p_approve and not dec and status = 'pending' then now() else verified_at end
      where id = lid;
    elsif k = 'proj' then
      select status, week_of into st, d from public.council_task_hours where id = lid;
      if st is null then continue; end if;
      if h is not null and h <= 0 then dec := true; h := null; end if;
      update public.council_task_hours set
        hours = case when h is null then hours else least(greatest(h, 0.25), 40) end,
        status = case when dec then 'rejected' when p_approve and status in ('pending','confirmed') then 'verified' else status end,
        confirmed_by = case when (dec or p_approve) and status in ('pending','confirmed') then coalesce(confirmed_by, who) else confirmed_by end,
        verified_by = case when p_approve and not dec and status in ('pending','confirmed') then who else verified_by end,
        verified_at = case when p_approve and not dec and status in ('pending','confirmed') then now() else verified_at end,
        updated_at = now()
      where id = lid;
    else continue; end if;
    n := n + 1; months := array_append(months, date_trunc('month', d)::date);
  end loop;
  update public.council_hours_reports r set status = 'approved', review_note = null, reviewed_by = who, reviewed_at = now()
   where r.status = 'submitted' and r.month = any(months)
     and not exists (select 1 from public.council_attendance a where a.status = 'pending' and a.session_date >= r.month and a.session_date < (r.month + interval '1 month'))
     and not exists (select 1 from public.council_task_hours t where t.status in ('pending','confirmed') and t.week_of >= r.month and t.week_of < (r.month + interval '1 month'));
  return n;
end $f$;
revoke all on function public.council_hours_admin(jsonb, boolean) from public, anon;
grant execute on function public.council_hours_admin(jsonb, boolean) to authenticated;
