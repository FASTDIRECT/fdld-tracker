/*
  FDLD update 013: shifts that were never finished.
  1. When a rider or admin finishes a shift left open from an earlier day, the hours stop at the
     rider's last recorded movement that day, not at the moment someone finally taps Finish.
  2. Admins can start today's shift for a rider.
  3. "Gone quiet" alerts stop for a shift left open overnight. Staff and the rider get one reminder instead.
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/

/* When should this shift's clock stop?
   Live shift (today's job, or started under 16 hours ago): now, or the last GPS point if p_use_last.
   Forgotten shift: the last GPS point or street tick, never later than 16 hours after clocking on. */
create or replace function shift_close_time(p_shift uuid, p_use_last boolean default false) returns timestamptz
language plpgsql stable security definer set search_path = public as $$
declare s shifts; wd date; last_t timestamptz;
begin
  select * into s from shifts where id = p_shift;
  select work_date into wd from jobs where id = s.job_id;
  select greatest((select max(t) from gps_points where shift_id = p_shift and t <= now()),
                  (select max(completed_at) from street_completions where shift_id = p_shift)) into last_t;
  if wd >= (now() at time zone 'Australia/Melbourne')::date or s.started_at > now() - interval '16 hours' then
    return case when p_use_last then greatest(coalesce(last_t, now()), s.started_at) else now() end;
  end if;
  return greatest(s.started_at, least(coalesce(last_t, s.started_at), s.started_at + interval '16 hours'));
end $$;
revoke execute on function shift_close_time(uuid, boolean) from public, anon, authenticated;

/* rider finishes their own shift, including one from an earlier day */
create or replace function end_shift(p_shift uuid, p_stock_left int) returns void
language plpgsql security definer set search_path = public as $$
declare s shifts; loaded int; t_end timestamptz;
begin
  s := my_open_shift(p_shift);
  select coalesce(s.loaded_confirmed, stock_loaded) into loaded from jobs where id = s.job_id;
  if p_stock_left is null or p_stock_left < 0 or p_stock_left > loaded then
    raise exception 'Delivered must be between 0 and % (what you loaded)', loaded;
  end if;
  t_end := shift_close_time(p_shift, false);
  update shifts set
    paused_seconds = paused_seconds + coalesce(greatest(0, extract(epoch from t_end - paused_since))::int, 0),
    paused_since = null, ended_at = t_end, stock_left = p_stock_left
  where id = p_shift;
end $$;

/* admin finishes a shift for a rider, from any day */
create or replace function admin_end_shift(p_shift uuid, p_delivered int) returns void
language plpgsql security definer set search_path = public as $$
declare s shifts; loaded int; t_end timestamptz;
begin
  if not is_staff() then raise exception 'Only admins can do this'; end if;
  select * into s from shifts where id = p_shift and ended_at is null;
  if not found then raise exception 'That shift is already finished'; end if;
  select coalesce(s.loaded_confirmed, stock_loaded) into loaded from jobs where id = s.job_id;
  if p_delivered is null or p_delivered < 0 or p_delivered > loaded then
    raise exception 'Delivered must be between 0 and %', loaded;
  end if;
  t_end := shift_close_time(p_shift, true);
  update shifts set
    paused_seconds = paused_seconds + coalesce(greatest(0, extract(epoch from t_end - paused_since))::int, 0),
    paused_since = null, ended_at = t_end, stock_left = loaded - p_delivered
  where id = p_shift;
end $$;

/* admin starts today's shift for a rider */
create or replace function admin_start_shift(p_job uuid, p_loaded int default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare j jobs; v uuid;
begin
  if not is_staff() then raise exception 'Only admins can do this'; end if;
  select * into j from jobs where id = p_job;
  if not found then raise exception 'Job not found'; end if;
  if j.cancelled_at is not null then raise exception 'This job was cancelled'; end if;
  if j.work_date <> (now() at time zone 'Australia/Melbourne')::date then
    raise exception 'This job is for %, not today', j.work_date;
  end if;
  if p_loaded is not null and (p_loaded < 0 or p_loaded > 100000) then raise exception 'Items loaded must be between 0 and 100,000'; end if;
  if exists (select 1 from shifts where job_id = p_job) then raise exception 'This job has already been started'; end if;
  if exists (select 1 from shifts where rider_id = j.rider_id and ended_at is null) then
    raise exception 'This rider still has a shift running. Finish that one first (Live tab).';
  end if;
  insert into shifts (job_id, rider_id, device, loaded_confirmed)
  values (p_job, j.rider_id, 'Started by the office', coalesce(p_loaded, j.stock_loaded)) returning id into v;
  perform enqueue_notify(array[j.rider_id], 'Your shift has started',
    'The office clocked you on for ' || initcap(j.suburb_id) || '. Open the app so your streets count.', './', 'job-' || p_job, 'job-started', p_job::text);
  return v;
end $$;

revoke execute on function admin_end_shift(uuid, int), admin_start_shift(uuid, int) from public, anon;
grant execute on function end_shift(uuid, int), admin_end_shift(uuid, int), admin_start_shift(uuid, int) to authenticated;

/* quiet rider check: live shifts only. A shift open for over 16 hours gets one reminder, then silence. */
create or replace function check_quiet_riders() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; mins int;
begin
  for r in
    select s.id, s.rider_id, s.started_at, p.full_name, j.work_date,
           (select max(t) from gps_points g where g.shift_id = s.id) as last_t
    from shifts s join profiles p on p.id = s.rider_id join jobs j on j.id = s.job_id
    where s.ended_at is null
  loop
    if r.started_at < now() - interval '16 hours' then
      if not exists (select 1 from notify_queue q where q.kind = 'stale' and q.ref = r.id::text) then
        perform enqueue_notify(staff_ids(), split_part(r.full_name, ' ', 1) || ' did not finish a shift',
          'The shift from ' || to_char(r.work_date, 'Dy DD Mon') || ' is still open. Finish it in the Live tab.', './', 'stale-' || r.id, 'stale', r.id::text);
        perform enqueue_notify(array[r.rider_id], 'You forgot to finish your shift',
          'Open the FDLD app and finish ' || to_char(r.work_date, 'Dy DD Mon') || ' before you start today.', './', 'stale-me', 'stale-rider', r.id::text);
        n := n + 1;
      end if;
      continue;
    end if;
    if exists (select 1 from shifts x where x.id = r.id and x.paused_since is not null) then continue; end if;
    if coalesce(r.last_t, r.started_at) < now() - interval '10 minutes'
       and not exists (select 1 from notify_queue q where q.kind = 'quiet' and q.ref = r.id::text and q.created_at > now() - interval '30 minutes') then
      mins := extract(epoch from now() - coalesce(r.last_t, r.started_at))::int / 60;
      perform enqueue_notify(staff_ids(), split_part(r.full_name, ' ', 1) || ' has gone quiet',
        'No GPS for ' || mins || ' min. Check on them in the Live tab.', './', 'quiet-' || r.id, 'quiet', r.id::text);
      perform enqueue_notify(array[r.rider_id], 'Tracking has stopped',
        'Open the FDLD app and keep the screen on so your streets count.', './', 'quiet-me', 'quiet-rider', r.id::text);
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke execute on function check_quiet_riders() from public, anon;
