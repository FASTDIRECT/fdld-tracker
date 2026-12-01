/*
  FDLD update 012: bookings and insights.
    1. Move a job (rain day) or cancel it, with a record of why
    2. Repeat booking: book many days in one go, one notification to the rider
    3. Pause log: every pause and resume is recorded
    4. Weekly summary: email (once the email key is added) and a phone notification to admins
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/

/* ---------- 1. move or cancel a job ---------- */
alter table jobs add column if not exists cancelled_at timestamptz;
alter table jobs add column if not exists cancel_reason text;

create table if not exists job_changes (
  id bigint generated always as identity primary key,
  job_id uuid not null references jobs on delete cascade,
  kind text not null check (kind in ('moved','cancelled')),
  from_date date,
  to_date date,
  reason text not null,
  changed_by uuid default auth.uid(),
  changed_at timestamptz not null default now()
);
create index if not exists job_changes_job on job_changes (job_id, changed_at);
alter table job_changes enable row level security;
drop policy if exists p_job_changes_read on job_changes;
create policy p_job_changes_read on job_changes for select
  using (is_staff() or exists (select 1 from jobs j where j.id = job_id and j.rider_id = auth.uid()));
grant select on job_changes to authenticated;

create or replace function move_job(p_job uuid, p_date date, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare j jobs;
begin
  if not is_staff() then raise exception 'Only admins can move jobs'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Please give a reason'; end if;
  select * into j from jobs where id = p_job;
  if not found then raise exception 'Job not found'; end if;
  if exists (select 1 from shifts where job_id = p_job) then raise exception 'This job has already been started, so it cannot be moved'; end if;
  if p_date is null or p_date < (now() at time zone 'Australia/Melbourne')::date then raise exception 'Pick today or a future date'; end if;
  insert into job_changes (job_id, kind, from_date, to_date, reason) values (p_job, 'moved', j.work_date, p_date, trim(p_reason));
  update jobs set work_date = p_date, cancelled_at = null, cancel_reason = null where id = p_job;
  perform enqueue_notify(array[j.rider_id], 'Job moved to ' || to_char(p_date, 'Dy DD Mon'),
    initcap(j.suburb_id) || ' for ' || j.client || ' (was ' || to_char(j.work_date, 'Dy DD Mon') || '). ' || trim(p_reason),
    './', 'job-' || p_job, 'job-moved', p_job::text);
end $$;

create or replace function cancel_job(p_job uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare j jobs;
begin
  if not is_staff() then raise exception 'Only admins can cancel jobs'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Please give a reason'; end if;
  select * into j from jobs where id = p_job;
  if not found then raise exception 'Job not found'; end if;
  if exists (select 1 from shifts where job_id = p_job) then raise exception 'This job has already been started, so it cannot be cancelled'; end if;
  if j.cancelled_at is not null then return; end if;
  insert into job_changes (job_id, kind, from_date, reason) values (p_job, 'cancelled', j.work_date, trim(p_reason));
  update jobs set cancelled_at = now(), cancel_reason = trim(p_reason) where id = p_job;
  perform enqueue_notify(array[j.rider_id], 'Job cancelled ' || to_char(j.work_date, 'Dy DD Mon'),
    initcap(j.suburb_id) || ' for ' || j.client || '. ' || trim(p_reason), './', 'job-' || p_job, 'job-cancelled', p_job::text);
end $$;

/* a cancelled job can never be started */
create or replace function block_cancelled_start() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from jobs where id = new.job_id and cancelled_at is not null) then
    raise exception 'This job was cancelled. Check with the office.';
  end if;
  return new;
end $$;
drop trigger if exists shifts_block_cancelled on shifts;
create trigger shifts_block_cancelled before insert on shifts for each row execute function block_cancelled_start();

/* cancelled jobs are not stock on the bikes */
drop view if exists client_inventory;
create view client_inventory with (security_invoker = true) as
select c.id, c.name, c.active, c.low_stock_alert,
       coalesce(sum(m.qty) filter (where m.kind = 'received'), 0) as received,
       -coalesce(sum(m.qty) filter (where m.kind = 'delivered'), 0) as delivered,
       coalesce(sum(m.qty) filter (where m.kind = 'adjustment'), 0) as adjusted,
       coalesce(sum(m.qty), 0) as balance,
       (select coalesce(sum(coalesce(s.loaded_confirmed, j.stock_loaded)), 0) from jobs j left join shifts s on s.job_id = j.id
         where j.client = c.name and j.work_date = (now() at time zone 'Australia/Melbourne')::date and j.cancelled_at is null
           and (s.id is null or s.ended_at is null)) as on_bikes_today,
       (select round(-coalesce(sum(m2.qty), 0) / 14.0) from stock_moves m2
         where m2.client_id = c.id and m2.kind = 'delivered'
           and m2.move_date > (now() at time zone 'Australia/Melbourne')::date - 14) as avg_daily_14d,
       max(m.move_date) filter (where m.kind = 'delivered') as last_delivered
from clients c
left join stock_moves m on m.client_id = c.id
group by c.id;
grant select on client_inventory to authenticated;

/* ---------- 2. repeat booking ---------- */
create or replace function notify_job() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('fdld.batch', true), '') = '1' then return new; end if;   /* book_jobs sends one summary instead */
  if new.rider_id is distinct from new.created_by then
    perform enqueue_notify(array[new.rider_id],
      'New job ' || to_char(new.work_date, 'Dy DD Mon'),
      initcap(array_to_string(array[new.suburb_id] || new.extra_suburbs, ' + ')) || ' for ' || new.client || ' · ' || new.stock_loaded || ' items',
      './', 'job-' || new.id, 'job', new.id::text);
  end if;
  return new;
end $$;

create or replace function book_jobs(p_rows jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare n int; r record;
begin
  if not is_staff() then raise exception 'Only admins can book jobs'; end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then raise exception 'Nothing to book'; end if;
  if jsonb_array_length(p_rows) > 60 then raise exception 'Too many days at once (60 max)'; end if;
  perform set_config('fdld.batch', '1', true);
  insert into jobs (rider_id, suburb_id, extra_suburbs, client, work_date, stock_loaded)
  select x.rider_id, x.suburb_id, coalesce(x.extra_suburbs, '{}'), x.client, x.work_date, x.stock_loaded
  from jsonb_to_recordset(p_rows) as x(rider_id uuid, suburb_id text, extra_suburbs text[], client text, work_date date, stock_loaded int);
  get diagnostics n = row_count;
  perform set_config('fdld.batch', '', true);
  for r in select x.rider_id, count(*) as c, min(x.work_date) as d1, max(x.work_date) as d2,
                  string_agg(distinct initcap(x.suburb_id), ', ') as subs, string_agg(distinct x.client, ', ') as clients
           from jsonb_to_recordset(p_rows) as x(rider_id uuid, suburb_id text, client text, work_date date)
           group by x.rider_id loop
    if r.rider_id is distinct from auth.uid() then
      perform enqueue_notify(array[r.rider_id], r.c || ' new jobs booked',
        to_char(r.d1, 'Dy DD Mon') || ' to ' || to_char(r.d2, 'Dy DD Mon') || ' · ' || r.subs || ' for ' || r.clients,
        './', 'jobs-batch', 'job', null);
    end if;
  end loop;
  return n;
end $$;

/* ---------- 3. pause log ---------- */
create table if not exists shift_pauses (
  id bigint generated always as identity primary key,
  shift_id uuid not null references shifts on delete cascade,
  started_at timestamptz not null,
  ended_at timestamptz
);
create index if not exists shift_pauses_shift on shift_pauses (shift_id, started_at);
alter table shift_pauses enable row level security;
drop policy if exists p_pauses_read on shift_pauses;
create policy p_pauses_read on shift_pauses for select
  using (is_staff() or exists (select 1 from shifts s where s.id = shift_id and s.rider_id = auth.uid()));
grant select on shift_pauses to authenticated;

create or replace function log_pause() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.paused_since is null and new.paused_since is not null then
    insert into shift_pauses (shift_id, started_at) values (new.id, new.paused_since);
  elsif old.paused_since is not null and new.paused_since is null then
    update shift_pauses set ended_at = coalesce(new.ended_at, now()) where shift_id = new.id and ended_at is null;
    if not found then insert into shift_pauses (shift_id, started_at, ended_at) values (new.id, old.paused_since, coalesce(new.ended_at, now())); end if;
  end if;
  return new;
end $$;
drop trigger if exists shifts_log_pause on shifts;
create trigger shifts_log_pause after update of paused_since on shifts for each row execute function log_pause();

/* ---------- 4. weekly summary ---------- */
insert into app_settings values ('weekly_emails', '["theplumber2026@outlook.com"]') on conflict (key) do nothing;
insert into app_settings values ('weekly_from', '"FDLD <onboarding@resend.dev>"') on conflict (key) do nothing;

create or replace function html_esc(t text) returns text language sql immutable as $$
  select replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;');
$$;

create or replace function weekly_summary(p_end date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d2 date := coalesce(p_end, (now() at time zone 'Australia/Melbourne')::date - 1);
  d1 date := d2 - 6;
  tot record; h text; clients_html text; riders_html text; subs_html text; nxt int; changed int;
  td text := '<td style="padding:6px 10px;border-bottom:1px solid #eee">';
  tdr text := '<td style="padding:6px 10px;border-bottom:1px solid #eee;text-align:right">';
  th text := '<th style="padding:6px 10px;text-align:left;background:#0B2545;color:#fff">';
begin
  select count(*) as jobs, coalesce(sum(delivered), 0) as delivered, coalesce(sum(delivering_hours), 0) as dh,
         coalesce(sum(hours_worked), 0) as hw, coalesce(sum(streets_done), 0) as streets, coalesce(sum(no_junk_mail), 0) as njm,
         coalesce(sum(km_ridden), 0) as km
    into tot from shift_report where work_date between d1 and d2 and ended_at is not null;

  select string_agg('<tr>' || td || html_esc(client) || '</td>' || tdr || to_char(dl, 'FM999,999') || '</td>' || tdr || jb || '</td>' || tdr
           || coalesce((select to_char(balance, 'FM999,999') from client_inventory ci where ci.name = x.client), '') || '</td></tr>', '' order by dl desc)
    into clients_html
    from (select client, sum(delivered) as dl, count(*) as jb from shift_report where work_date between d1 and d2 and ended_at is not null group by client) x;

  select string_agg('<tr>' || td || html_esc(rider) || '</td>' || tdr || to_char(dl, 'FM999,999') || '</td>' || tdr || to_char(dh, 'FM990.0') || '</td>' || tdr
           || case when dh > 0 then to_char(dl / dh, 'FM999,999') else '' end || '</td></tr>', '' order by dl desc)
    into riders_html
    from (select rider, sum(delivered) as dl, sum(delivering_hours) as dh from shift_report where work_date between d1 and d2 and ended_at is not null group by rider) x;

  select string_agg('<tr>' || td || html_esc(initcap(suburb_id)) || '</td>' || tdr || to_char(dl, 'FM999,999') || '</td>' || tdr
           || case when dh > 0 then to_char(dl / dh, 'FM999,999') else '' end || '</td>' || tdr || njm || '</td></tr>', '' order by dl desc)
    into subs_html
    from (select suburb_id, sum(delivered) as dl, sum(delivering_hours) as dh, sum(no_junk_mail) as njm from shift_report where work_date between d1 and d2 and ended_at is not null group by suburb_id) x;

  select count(*) into nxt from jobs where cancelled_at is null and work_date between d2 + 1 and d2 + 7;
  select count(*) into changed from job_changes where changed_at::date between d1 and d2;

  h := '<div style="font-family:-apple-system,Segoe UI,Roboto,sans-serif;color:#14202B;max-width:640px">'
    || '<h2 style="color:#0B2545;margin:0 0 4px">FDLD weekly summary</h2>'
    || '<p style="color:#5D6B78;margin:0 0 16px">' || to_char(d1, 'Dy DD Mon') || ' to ' || to_char(d2, 'Dy DD Mon YYYY') || '</p>'
    || '<table style="border-collapse:collapse;width:100%;margin-bottom:18px"><tr>'
    || td || '<b style="font-size:22px">' || to_char(tot.delivered, 'FM999,999') || '</b><br>delivered</td>'
    || td || '<b style="font-size:22px">' || tot.jobs || '</b><br>jobs done</td>'
    || td || '<b style="font-size:22px">' || case when tot.dh > 0 then to_char(tot.delivered / tot.dh, 'FM999,999') else '0' end || '</b><br>items per hour</td>'
    || td || '<b style="font-size:22px">' || tot.njm || '</b><br>No Junk Mail</td></tr></table>'
    || '<p>' || to_char(tot.dh, 'FM990.0') || ' h delivering, ' || to_char(tot.hw, 'FM990.0') || ' h total, ' || tot.streets || ' streets, ' || to_char(tot.km, 'FM990.0') || ' km.</p>'
    || '<h3 style="color:#0B2545">By client</h3><table style="border-collapse:collapse;width:100%"><tr>' || th || 'Client</th>' || th || 'Delivered</th>' || th || 'Jobs</th>' || th || 'Stock left</th></tr>'
    || coalesce(clients_html, '<tr>' || td || 'No finished jobs</td></tr>') || '</table>'
    || '<h3 style="color:#0B2545">By rider</h3><table style="border-collapse:collapse;width:100%"><tr>' || th || 'Rider</th>' || th || 'Delivered</th>' || th || 'Hours</th>' || th || 'Items/h</th></tr>'
    || coalesce(riders_html, '<tr>' || td || 'No finished jobs</td></tr>') || '</table>'
    || '<h3 style="color:#0B2545">By suburb</h3><table style="border-collapse:collapse;width:100%"><tr>' || th || 'Suburb</th>' || th || 'Delivered</th>' || th || 'Items/h</th>' || th || 'NJM</th></tr>'
    || coalesce(subs_html, '<tr>' || td || 'No finished jobs</td></tr>') || '</table>'
    || '<p style="margin-top:18px"><b>' || nxt || '</b> jobs booked for the next 7 days. ' || changed || ' jobs moved or cancelled this week.</p>'
    || '<p style="color:#5D6B78;font-size:13px">Sent automatically by FDLD every Monday morning.</p></div>';

  return jsonb_build_object('from', d1, 'to', d2, 'html', h,
    'subject', 'FDLD week ' || to_char(d1, 'DD Mon') || ' to ' || to_char(d2, 'DD Mon') || ': ' || to_char(tot.delivered, 'FM999,999') || ' delivered',
    'short', to_char(tot.delivered, 'FM999,999') || ' delivered · ' || tot.jobs || ' jobs · '
      || case when tot.dh > 0 then to_char(tot.delivered / tot.dh, 'FM999,999') else '0' end || ' items/h · ' || nxt || ' booked next week');
end $$;

create or replace function send_weekly_summary() returns text
language plpgsql security definer set search_path = public as $$
declare s jsonb; k text; rcpt jsonb; frm text; res text := 'Phone notification sent.';
begin
  if auth.uid() is not null and not is_staff() then raise exception 'Only admins can send the summary'; end if;
  s := weekly_summary();
  perform enqueue_notify(staff_ids(), 'Weekly summary', s->>'short', './', 'weekly', 'weekly', s->>'to');
  begin
    select decrypted_secret into k from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  exception when others then k := null;
  end;
  if k is null then return res || ' Email not set up yet (no email key saved).'; end if;
  select value into rcpt from app_settings where key = 'weekly_emails';
  select value #>> '{}' into frm from app_settings where key = 'weekly_from';
  if rcpt is null or jsonb_array_length(rcpt) = 0 then return res || ' No email addresses saved.'; end if;
  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object('from', coalesce(frm, 'FDLD <onboarding@resend.dev>'), 'to', rcpt, 'subject', s->>'subject', 'html', s->>'html'));
  return res || ' Email sent to ' || (select string_agg(x, ', ') from jsonb_array_elements_text(rcpt) x) || '.';
end $$;

do $$ begin
  create extension if not exists pg_cron;
  /* Sunday 20:00 UTC = Monday 7am Melbourne in summer (6am in winter) */
  perform cron.schedule('fdld-weekly-summary', '0 20 * * 0', 'select public.send_weekly_summary()');
exception when others then
  raise notice 'pg_cron not available here (%). Turn it on in Database > Extensions, then run this file again.', sqlerrm;
end $$;

revoke execute on function move_job(uuid, date, text), cancel_job(uuid, text), book_jobs(jsonb),
  weekly_summary(date), send_weekly_summary() from public, anon;
grant execute on function move_job(uuid, date, text), cancel_job(uuid, text), book_jobs(jsonb), send_weekly_summary() to authenticated;
revoke execute on function weekly_summary(date) from authenticated;
grant execute on function html_esc(text) to authenticated;
