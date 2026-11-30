/*
  FDLD update 005: record the street a rider starts on.
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/
alter table shifts add column if not exists start_street text;
alter table shifts add column if not exists start_suburb text;

drop function if exists start_shift(uuid, text, int);
create or replace function start_shift(p_job uuid, p_device text default null, p_loaded int default null,
                                       p_start_street text default null, p_start_suburb text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare j jobs; v uuid;
begin
  if not is_active_user() then raise exception 'Your login is not active yet'; end if;
  select * into j from jobs where id = p_job and rider_id = auth.uid();
  if not found then raise exception 'This job is not assigned to you'; end if;
  if j.work_date <> (now() at time zone 'Australia/Melbourne')::date then
    raise exception 'This job is for %, not today', j.work_date;
  end if;
  if p_loaded is not null and (p_loaded < 0 or p_loaded > 100000) then raise exception 'Items loaded must be between 0 and 100,000'; end if;
  if exists (select 1 from shifts where job_id = p_job) then raise exception 'This job has already been started'; end if;
  if exists (select 1 from shifts where rider_id = auth.uid() and ended_at is null) then raise exception 'You already have a shift running'; end if;
  insert into shifts (job_id, rider_id, device, loaded_confirmed, start_street, start_suburb)
  values (p_job, auth.uid(), p_device, p_loaded,
          (select name from streets where key = p_start_street and suburb_id = coalesce(p_start_suburb, j.suburb_id)),
          coalesce(p_start_suburb, j.suburb_id))
  returning id into v;
  return v;
end $$;
revoke execute on function start_shift(uuid, text, int, text, text) from public, anon;
grant execute on function start_shift(uuid, text, int, text, text) to authenticated;
