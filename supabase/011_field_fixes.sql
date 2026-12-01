/*
  FDLD update 011: first field-day fixes.
    - Arrived-in-area time (separate from clocking on at the depot)
    - Streets ridden by GPS but not ticked
    - Admin can edit a job (client, date, stock, rider) and fix the client on finished jobs
    - Reports show travel time and real delivering time
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/
alter table shifts add column if not exists delivering_at timestamptz;

/* arrived: set by the app when GPS reaches the job streets, or on the first street ticked / No Junk Mail */
create or replace function mark_delivering(p_shift uuid) returns timestamptz
language plpgsql security definer set search_path = public as $$
declare v timestamptz;
begin
  update shifts set delivering_at = coalesce(delivering_at, now())
  where id = p_shift and rider_id = auth.uid() and ended_at is null
  returning delivering_at into v;
  return v;
end $$;

create or replace function set_delivering_from_activity() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update shifts set delivering_at = coalesce(delivering_at, now()) where id = new.shift_id and delivering_at is null;
  return new;
end $$;
drop trigger if exists done_sets_delivering on street_completions;
create trigger done_sets_delivering after insert on street_completions for each row execute function set_delivering_from_activity();
drop trigger if exists njm_sets_delivering on no_junk_mail;
create trigger njm_sets_delivering after insert on no_junk_mail for each row execute function set_delivering_from_activity();

/* streets the rider's GPS covered (60%+) in this shift that are not ticked yet */
create or replace function streets_ridden(p_shift uuid, p_min numeric default 0.6)
returns table (suburb_id text, key text, name text, road_class text, coverage numeric)
language plpgsql stable security definer set search_path = public as $$
declare s shifts; j jobs; la1 float8; la2 float8; lo1 float8; lo2 float8;
begin
  select * into s from shifts where id = p_shift;
  if not found or not (s.rider_id = auth.uid() or is_staff()) then return; end if;
  select * into j from jobs where id = s.job_id;
  select min(lat) - 0.0005, max(lat) + 0.0005, min(lon) - 0.0006, max(lon) + 0.0006 into la1, la2, lo1, lo2
  from gps_points where shift_id = p_shift;
  if la1 is null then return; end if;
  return query
  with v as (
    select st.suburb_id, st.key, st.name, st.road_class, (pt->>0)::float8 as lat, (pt->>1)::float8 as lon
    from streets st, jsonb_array_elements(st.lines) ln, jsonb_array_elements(ln) pt
    where st.suburb_id = any (array[j.suburb_id] || j.extra_suburbs)
      and not exists (select 1 from street_completions c where c.job_id = j.id and c.suburb_id = st.suburb_id
                      and c.street_key = st.key and c.sides = 'both')
  ), h as (
    select v.suburb_id, v.key, v.name, v.road_class,
           count(*) as total,
           count(*) filter (where v.lat between la1 and la2 and v.lon between lo1 and lo2 and exists (
             select 1 from gps_points g where g.shift_id = p_shift
               and g.lat between v.lat - 0.0003 and v.lat + 0.0003
               and g.lon between v.lon - 0.0004 and v.lon + 0.0004
               and dist_m(g.lat, g.lon, v.lat, v.lon) <= 30)) as hit
    from v group by 1, 2, 3, 4
  )
  select h.suburb_id, h.key, h.name, h.road_class, round(h.hit::numeric / h.total, 2)
  from h where h.hit::numeric / h.total >= p_min
  order by 5 desc;
end $$;

/* admin edits a job. Before it starts: client, date, stock, rider. After it starts: client only
   (moves the job's streets and stock movement to the right client too). */
create or replace function admin_edit_job(p_job uuid, p_client text, p_work_date date default null,
                                          p_stock int default null, p_rider uuid default null) returns void
language plpgsql security definer set search_path = public as $$
declare j jobs; started boolean; cid uuid;
begin
  if not is_staff() then raise exception 'Only admins can edit jobs'; end if;
  select * into j from jobs where id = p_job;
  if not found then raise exception 'Job not found'; end if;
  started := exists (select 1 from shifts where job_id = p_job);
  if started and ((p_work_date is not null and p_work_date <> j.work_date) or (p_stock is not null and p_stock <> j.stock_loaded)
                  or (p_rider is not null and p_rider <> j.rider_id)) then
    raise exception 'This job has started. Only the client can be changed now.';
  end if;
  if p_stock is not null and p_stock < 0 then raise exception 'Stock cannot be negative'; end if;
  update jobs set client = coalesce(nullif(trim(p_client), ''), client),
                  work_date = coalesce(p_work_date, work_date),
                  stock_loaded = coalesce(p_stock, stock_loaded),
                  rider_id = coalesce(p_rider, rider_id)
  where id = p_job;
  if p_client is not null and trim(p_client) <> j.client then
    update street_completions set client = trim(p_client) where job_id = p_job;
    select id into cid from clients where name = trim(p_client);
    if cid is null then insert into clients (name) values (trim(p_client)) returning id into cid; end if;
    update stock_moves set client_id = cid where job_id = p_job;
  end if;
end $$;

/* reports: clocked on, arrived, travel and delivering time */
drop view if exists shift_report;
create view shift_report with (security_invoker = true) as
select sh.id as shift_id,
       j.work_date,
       p.full_name as rider,
       j.client,
       array_to_string(array[j.suburb_id] || j.extra_suburbs, ', ') as suburb_id,
       sh.started_at,
       sh.delivering_at,
       sh.ended_at,
       round(((extract(epoch from coalesce(sh.ended_at, now()) - sh.started_at)
             - sh.paused_seconds
             - coalesce(extract(epoch from now() - sh.paused_since), 0)) / 3600)::numeric, 2) as hours_worked,
       round((extract(epoch from coalesce(sh.delivering_at, sh.started_at) - sh.started_at) / 60)::numeric) as travel_minutes,
       case when sh.delivering_at is null then 0 else
         round(((extract(epoch from coalesce(sh.ended_at, now()) - sh.delivering_at)
               - least(sh.paused_seconds, extract(epoch from coalesce(sh.ended_at, now()) - sh.delivering_at))) / 3600)::numeric, 2) end as delivering_hours,
       j.stock_loaded as assigned,
       coalesce(sh.loaded_confirmed, j.stock_loaded) as stock_loaded,
       sh.stock_left,
       coalesce(sh.loaded_confirmed, j.stock_loaded) - sh.stock_left as delivered,
       (select count(*) from street_completions c where c.shift_id = sh.id) as streets_done,
       (select count(*) from street_completions c where c.shift_id = sh.id and (c.verified or c.approved_by is not null)) as streets_verified,
       (select count(*) from street_completions c where c.shift_id = sh.id and c.sides = 'one') as one_side_only,
       (select count(*) from no_junk_mail n where n.shift_id = sh.id and n.status = 'active') as no_junk_mail,
       (select round((coalesce(sum(d), 0) / 1000)::numeric, 1) from (
          select dist_m(lat, lon, lag(lat) over w, lag(lon) over w) as d
          from gps_points g where g.shift_id = sh.id window w as (order by t)) x) as km_ridden
from shifts sh
join jobs j on j.id = sh.job_id
join profiles p on p.id = sh.rider_id;
grant select on shift_report to authenticated;

revoke execute on function mark_delivering(uuid), streets_ridden(uuid, numeric), admin_edit_job(uuid, text, date, int, uuid) from public, anon;
grant execute on function mark_delivering(uuid), streets_ridden(uuid, numeric), admin_edit_job(uuid, text, date, int, uuid) to authenticated;
