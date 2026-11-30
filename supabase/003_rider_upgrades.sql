/*
  FDLD update 003: rider confirms items loaded, both sides of main roads, jobs covering several suburbs.
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/

/* ---------- new columns ---------- */
alter table streets add column if not exists road_class text;
alter table jobs add column if not exists extra_suburbs text[] not null default '{}';
alter table shifts add column if not exists loaded_confirmed int check (loaded_confirmed >= 0);
alter table street_completions add column if not exists sides text not null default 'both' check (sides in ('one','both'));
alter table street_completions add column if not exists both_event_id uuid unique;

/* the same street name can exist in two suburbs of one job */
alter table street_completions drop constraint if exists street_completions_job_id_street_key_key;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'street_completions_job_suburb_street') then
    alter table street_completions add constraint street_completions_job_suburb_street unique (job_id, suburb_id, street_key);
  end if;
end $$;

/* ---------- start: rider confirms what is actually on the bike ---------- */
drop function if exists start_shift(uuid, text);
create or replace function start_shift(p_job uuid, p_device text default null, p_loaded int default null) returns uuid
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
  insert into shifts (job_id, rider_id, device, loaded_confirmed) values (p_job, auth.uid(), p_device, p_loaded) returning id into v;
  return v;
end $$;

create or replace function end_shift(p_shift uuid, p_stock_left int) returns void
language plpgsql security definer set search_path = public as $$
declare s shifts; loaded int;
begin
  s := my_open_shift(p_shift);
  select coalesce(s.loaded_confirmed, stock_loaded) into loaded from jobs where id = s.job_id;
  if p_stock_left is null or p_stock_left < 0 or p_stock_left > loaded then
    raise exception 'Delivered must be between 0 and % (what you loaded)', loaded;
  end if;
  update shifts set
    paused_seconds = paused_seconds + coalesce(extract(epoch from now() - paused_since)::int, 0),
    paused_since = null, ended_at = now(), stock_left = p_stock_left
  where id = p_shift;
end $$;

create or replace function stock_on_shift_end() returns trigger
language plpgsql security definer set search_path = public as $$
declare j jobs; c uuid; d int;
begin
  if new.ended_at is not null and old.ended_at is null and new.stock_left is not null then
    select * into j from jobs where id = new.job_id;
    select id into c from clients where name = j.client;
    if c is null then insert into clients (name) values (j.client) returning id into c; end if;
    d := coalesce(new.loaded_confirmed, j.stock_loaded) - new.stock_left;
    if d > 0 then
      insert into stock_moves (client_id, kind, qty, move_date, job_id, note, created_by)
      values (c, 'delivered', -d, j.work_date, j.id, 'Delivered in ' || initcap(j.suburb_id), new.rider_id)
      on conflict (job_id) do nothing;
    end if;
  end if;
  return new;
end $$;

/* ---------- completing a street, with sides for main roads ---------- */
drop function if exists complete_street(uuid, uuid, text);
create or replace function complete_street(p_shift uuid, p_event uuid, p_street text, p_suburb text default null, p_sides text default 'both')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s shifts; j jobs; sub text; st streets; is_main boolean; ex street_completions;
        total int; hit int; fwd int; bwd int; cov numeric; cf numeric; cb numeric; ok boolean;
begin
  s := my_open_shift(p_shift);
  if s.paused_since is not null then raise exception 'Shift is paused. Resume first.'; end if;
  if p_sides not in ('one','both') then raise exception 'Sides must be one or both'; end if;
  select * into j from jobs where id = s.job_id;
  sub := coalesce(p_suburb, j.suburb_id);
  if not (sub = j.suburb_id or sub = any (j.extra_suburbs)) then raise exception 'That street is not in this job''s suburbs'; end if;
  select * into st from streets where suburb_id = sub and key = p_street;
  if not found then raise exception 'Street % is not in %', p_street, sub; end if;
  is_main := coalesce(st.road_class, '') in ('primary','secondary','tertiary','trunk');
  if not is_main then p_sides := 'both'; end if;

  select * into ex from street_completions where job_id = j.id and suburb_id = sub and street_key = p_street;
  if found and (ex.sides = 'both' or p_sides = 'one') then
    return jsonb_build_object('coverage', ex.coverage, 'verified', ex.verified, 'sides', ex.sides, 'main', is_main, 'already', true);
  end if;

  /* GPS coverage overall, and per direction of travel along the street */
  with pts as (
    select lat, lon, lat - lag(lat) over w as dlat, lon - lag(lon) over w as dlon
    from gps_points where shift_id = p_shift window w as (order by t)
  ), v as (
    select ln.o as lno, pt.o as i, (pt.v->>0)::float8 as lat, (pt.v->>1)::float8 as lon
    from jsonb_array_elements(st.lines) with ordinality ln(v, o),
         jsonb_array_elements(ln.v) with ordinality pt(v, o)
  ), vs as (
    select v.*, coalesce(lead(lat) over w - lat, lat - lag(lat) over w) as sx,
                coalesce(lead(lon) over w - lon, lon - lag(lon) over w) as sy
    from v window w as (partition by lno order by i)
  ), near as (
    select vs.lno, vs.i, p.dlat, p.dlon, vs.sx, vs.sy
    from vs join pts p
      on p.lat between vs.lat - 0.0003 and vs.lat + 0.0003
     and p.lon between vs.lon - 0.0004 and vs.lon + 0.0004
     and dist_m(p.lat, p.lon, vs.lat, vs.lon) <= 30
  ), hits as (
    select vs.lno, vs.i,
      exists (select 1 from near n where n.lno = vs.lno and n.i = vs.i) as any_hit,
      exists (select 1 from near n where n.lno = vs.lno and n.i = vs.i and n.dlat is not null
              and (n.dlat * n.sx + n.dlon * n.sy * 0.62) > 0
              and sqrt(power(n.dlat * 110540, 2) + power(n.dlon * 88000, 2)) >= 2) as f_hit,
      exists (select 1 from near n where n.lno = vs.lno and n.i = vs.i and n.dlat is not null
              and (n.dlat * n.sx + n.dlon * n.sy * 0.62) < 0
              and sqrt(power(n.dlat * 110540, 2) + power(n.dlon * 88000, 2)) >= 2) as b_hit
    from vs
  )
  select count(*), count(*) filter (where any_hit), count(*) filter (where f_hit), count(*) filter (where b_hit)
  into total, hit, fwd, bwd from hits;

  cov := round(hit::numeric / greatest(total, 1), 2);
  cf := round(fwd::numeric / greatest(total, 1), 2);
  cb := round(bwd::numeric / greatest(total, 1), 2);
  ok := case when is_main and p_sides = 'both' then cf >= 0.6 and cb >= 0.6 else cov >= 0.6 end;

  if ex.id is not null then
    update street_completions set sides = 'both', both_event_id = p_event, coverage = cov, verified = ok, completed_at = now()
    where id = ex.id;
  else
    insert into street_completions (client_event_id, shift_id, job_id, rider_id, suburb_id, street_key, client, coverage, verified, sides)
    values (p_event, p_shift, j.id, auth.uid(), sub, p_street, j.client, cov, ok, p_sides)
    on conflict (client_event_id) do nothing;
  end if;

  return jsonb_build_object('coverage', cov, 'verified', ok, 'sides', p_sides, 'main', is_main,
                            'forward', cf, 'back', cb, 'already', false);
end $$;

drop function if exists mark_no_junk(uuid, uuid, float8, float8, real, text);
create or replace function mark_no_junk(p_shift uuid, p_event uuid, p_lat float8, p_lon float8, p_acc real, p_street text, p_suburb text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare s shifts; j jobs; sub text; v uuid;
begin
  s := my_open_shift(p_shift);
  select * into j from jobs where id = s.job_id;
  sub := case when p_suburb = j.suburb_id or p_suburb = any (j.extra_suburbs) then p_suburb else j.suburb_id end;
  if p_lat not between -39.3 and -33.9 or p_lon not between 140.9 and 150.1 then
    raise exception 'GPS position is not in Victoria';
  end if;
  insert into no_junk_mail (client_event_id, shift_id, rider_id, suburb_id, street_key, lat, lon, acc)
  values (p_event, p_shift, auth.uid(), sub,
          case when exists (select 1 from streets where suburb_id = sub and key = p_street) then p_street end,
          p_lat, p_lon, p_acc)
  on conflict (client_event_id) do nothing
  returning id into v;
  return v;
end $$;

create or replace function undo_recent(p_kind text, p_event uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if p_kind = 'street' then
    update street_completions set sides = 'one', both_event_id = null
      where both_event_id = p_event and rider_id = auth.uid() and completed_at > now() - interval '2 minutes';
    get diagnostics n = row_count;
    if n > 0 then return true; end if;
    delete from street_completions where client_event_id = p_event and rider_id = auth.uid()
      and completed_at > now() - interval '2 minutes';
  elsif p_kind = 'njm' then
    delete from no_junk_mail where client_event_id = p_event and rider_id = auth.uid()
      and created_at > now() - interval '2 minutes';
  else
    raise exception 'Unknown kind';
  end if;
  get diagnostics n = row_count;
  return n > 0;
end $$;

/* ---------- reports ---------- */
drop view if exists shift_report;
create view shift_report with (security_invoker = true) as
select sh.id as shift_id,
       j.work_date,
       p.full_name as rider,
       j.client,
       array_to_string(array[j.suburb_id] || j.extra_suburbs, ', ') as suburb_id,
       sh.started_at,
       sh.ended_at,
       round(((extract(epoch from coalesce(sh.ended_at, now()) - sh.started_at)
             - sh.paused_seconds
             - coalesce(extract(epoch from now() - sh.paused_since), 0)) / 3600)::numeric, 2) as hours_worked,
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

drop view if exists client_inventory;
create view client_inventory with (security_invoker = true) as
select c.id, c.name, c.active, c.low_stock_alert,
       coalesce(sum(m.qty) filter (where m.kind = 'received'), 0) as received,
       -coalesce(sum(m.qty) filter (where m.kind = 'delivered'), 0) as delivered,
       coalesce(sum(m.qty) filter (where m.kind = 'adjustment'), 0) as adjusted,
       coalesce(sum(m.qty), 0) as balance,
       (select coalesce(sum(coalesce(s.loaded_confirmed, j.stock_loaded)), 0) from jobs j left join shifts s on s.job_id = j.id
         where j.client = c.name and j.work_date = (now() at time zone 'Australia/Melbourne')::date
           and (s.id is null or s.ended_at is null)) as on_bikes_today,
       (select round(-coalesce(sum(m2.qty), 0) / 14.0) from stock_moves m2
         where m2.client_id = c.id and m2.kind = 'delivered'
           and m2.move_date > (now() at time zone 'Australia/Melbourne')::date - 14) as avg_daily_14d,
       max(m.move_date) filter (where m.kind = 'delivered') as last_delivered
from clients c
left join stock_moves m on m.client_id = c.id
group by c.id;

grant select on shift_report, client_inventory to authenticated;
revoke execute on function start_shift(uuid, text, int), complete_street(uuid, uuid, text, text, text),
  mark_no_junk(uuid, uuid, float8, float8, real, text, text) from public, anon;
grant execute on function start_shift(uuid, text, int), end_shift(uuid, int), complete_street(uuid, uuid, text, text, text),
  mark_no_junk(uuid, uuid, float8, float8, real, text, text), undo_recent(text, uuid) to authenticated;
