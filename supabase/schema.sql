/*
  FDLD Street Tracker: database setup (paste into Supabase > SQL Editor > Run, once).

  Who can do what (enforced by the database, not the app):
    owner     everything, the only role that can make or remove admins
    admin     assign jobs, load suburbs, see every rider, pin, street and report
    rider     see only their own jobs; clock on/off; complete streets; drop No Junk Mail pins
    pending   new login, no access until an owner or admin sets a role
    disabled  login switched off

  Anti-cheat rules:
    - Riders can never edit or delete GPS, completed streets or pins (only a 2 minute undo for mis-taps).
    - A street is only VERIFIED if the rider's own GPS passed within 30 m of at least 60% of it.
      Unverified streets are still recorded but flagged orange for the admin.
    - GPS is only accepted during the rider's own open, unpaused shift; future timestamps are rejected.
    - Server clock stamps every completion and pin, not the phone clock.
    - Magnets delivered = magnets loaded - magnets left at clock off (cannot exceed loaded).
*/

/* ---------------- roles ---------------- */
create table if not exists profiles (
  id uuid primary key references auth.users on delete cascade,
  email text,
  full_name text,
  role text not null default 'pending' check (role in ('owner','admin','rider','pending','disabled')),
  created_at timestamptz not null default now()
);

create or replace function is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role in ('owner','admin'));
$$;

create or replace function is_active_user() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role in ('owner','admin','rider'));
$$;

create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, email, full_name)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'full_name', split_part(new.email, '@', 1)))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function handle_new_user();

create or replace function guard_role_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.role is distinct from old.role and auth.uid() is not null then
    if old.id = auth.uid() then
      raise exception 'You cannot change your own role';
    end if;
    if (new.role in ('owner','admin') or old.role in ('owner','admin'))
       and not exists (select 1 from profiles where id = auth.uid() and role = 'owner') then
      raise exception 'Only the owner can grant or remove admin access';
    end if;
  end if;
  return new;
end $$;

drop trigger if exists profiles_guard on profiles;
create trigger profiles_guard before update on profiles
  for each row execute function guard_role_change();

/* ---------------- map data ---------------- */
create table if not exists suburbs (
  id text primary key,                       /* upper case name, e.g. WILLIAMSTOWN */
  name text not null,
  outline jsonb not null,                    /* [[ [lat,lon], ... ], ...] */
  loaded_at timestamptz not null default now(),
  loaded_by uuid default auth.uid()
);

create table if not exists streets (
  suburb_id text not null references suburbs on delete cascade,
  key text not null,                         /* upper case street name */
  name text not null,
  len_m numeric not null,
  lines jsonb not null,                      /* densified to <= 40 m between points */
  primary key (suburb_id, key)
);

/* ---------------- daily jobs and shifts ---------------- */
create table if not exists jobs (
  id uuid primary key default gen_random_uuid(),
  rider_id uuid not null references profiles,
  suburb_id text not null references suburbs,
  client text not null,
  work_date date not null default (now() at time zone 'Australia/Melbourne')::date,
  stock_loaded int not null check (stock_loaded >= 0),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists shifts (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null unique references jobs on delete cascade,   /* one shift per job; breaks use pause */
  rider_id uuid not null references profiles,
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  paused_seconds int not null default 0,
  paused_since timestamptz,
  stock_left int check (stock_left >= 0),
  device text
);

create table if not exists gps_points (
  id bigint generated always as identity primary key,
  client_event_id uuid not null unique,
  shift_id uuid not null references shifts on delete cascade,
  rider_id uuid not null references profiles,
  t timestamptz not null,
  received_at timestamptz not null default now(),
  lat float8 not null,
  lon float8 not null,
  acc real
);
create index if not exists gps_shift_t on gps_points (shift_id, t);
create index if not exists gps_shift_latlon on gps_points (shift_id, lat, lon);

create table if not exists street_completions (
  id uuid primary key default gen_random_uuid(),
  client_event_id uuid not null unique,
  shift_id uuid not null references shifts on delete cascade,
  job_id uuid not null references jobs on delete cascade,
  rider_id uuid not null references profiles,
  suburb_id text not null,
  street_key text not null,
  client text not null,
  completed_at timestamptz not null default now(),
  coverage numeric not null,
  verified boolean not null,
  approved_by uuid,                          /* admin can approve an unverified street */
  foreign key (suburb_id, street_key) references streets on delete cascade,
  unique (job_id, street_key)
);

create table if not exists no_junk_mail (
  id uuid primary key default gen_random_uuid(),
  client_event_id uuid not null unique,
  shift_id uuid not null references shifts on delete cascade,
  rider_id uuid not null references profiles,
  suburb_id text not null references suburbs on delete cascade,
  street_key text,                           /* nearest street at the moment of the tap */
  lat float8 not null,
  lon float8 not null,
  acc real,
  created_at timestamptz not null default now(),
  status text not null default 'active' check (status in ('active','removed'))
);
create index if not exists njm_suburb on no_junk_mail (suburb_id, street_key);

/* ---------------- helpers ---------------- */
create or replace function dist_m(lat1 float8, lon1 float8, lat2 float8, lon2 float8) returns float8
language sql immutable as $$
  select sqrt(power((lon2 - lon1) * cos(radians((lat1 + lat2) / 2)) * 111320, 2)
            + power((lat2 - lat1) * 110540, 2));
$$;

create or replace function my_open_shift(p_shift uuid) returns shifts
language plpgsql stable security definer set search_path = public as $$
declare s shifts;
begin
  select * into s from shifts where id = p_shift and rider_id = auth.uid() and ended_at is null;
  if not found then raise exception 'No open shift. Tap Start work first.'; end if;
  return s;
end $$;

/* ---------------- rider actions ---------------- */
create or replace function start_shift(p_job uuid, p_device text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare j jobs; v uuid;
begin
  if not is_active_user() then raise exception 'Your login is not active yet'; end if;
  select * into j from jobs where id = p_job and rider_id = auth.uid();
  if not found then raise exception 'This job is not assigned to you'; end if;
  if j.work_date <> (now() at time zone 'Australia/Melbourne')::date then
    raise exception 'This job is for %, not today', j.work_date;
  end if;
  if exists (select 1 from shifts where job_id = p_job) then raise exception 'This job has already been started'; end if;
  if exists (select 1 from shifts where rider_id = auth.uid() and ended_at is null) then
    raise exception 'You already have a shift running';
  end if;
  insert into shifts (job_id, rider_id, device) values (p_job, auth.uid(), p_device) returning id into v;
  return v;
end $$;

create or replace function pause_shift(p_shift uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform my_open_shift(p_shift);
  update shifts set paused_since = now() where id = p_shift and paused_since is null;
end $$;

create or replace function resume_shift(p_shift uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform my_open_shift(p_shift);
  update shifts set paused_seconds = paused_seconds + extract(epoch from now() - paused_since)::int,
                    paused_since = null
  where id = p_shift and paused_since is not null;
end $$;

create or replace function end_shift(p_shift uuid, p_stock_left int) returns void
language plpgsql security definer set search_path = public as $$
declare s shifts; loaded int;
begin
  s := my_open_shift(p_shift);
  select stock_loaded into loaded from jobs where id = s.job_id;
  if p_stock_left is null or p_stock_left < 0 or p_stock_left > loaded then
    raise exception 'Magnets left must be between 0 and % (what you were loaded with)', loaded;
  end if;
  update shifts set
    paused_seconds = paused_seconds + coalesce(extract(epoch from now() - paused_since)::int, 0),
    paused_since = null, ended_at = now(), stock_left = p_stock_left
  where id = p_shift;
end $$;

/* p_points: [{"id":uuid,"t":iso,"lat":n,"lon":n,"acc":n}, ...]; returns new points stored */
create or replace function add_gps(p_shift uuid, p_points jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare s shifts; n int;
begin
  s := my_open_shift(p_shift);
  if s.paused_since is not null then return 0; end if;
  insert into gps_points (client_event_id, shift_id, rider_id, t, lat, lon, acc)
  select (p->>'id')::uuid, p_shift, auth.uid(), (p->>'t')::timestamptz,
         (p->>'lat')::float8, (p->>'lon')::float8, (p->>'acc')::real
  from jsonb_array_elements(p_points) p
  where (p->>'t')::timestamptz between s.started_at and now() + interval '2 minutes'
    and coalesce((p->>'acc')::real, 0) <= 100
    and (p->>'lat')::float8 between -39.3 and -33.9
    and (p->>'lon')::float8 between 140.9 and 150.1
  on conflict (client_event_id) do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function complete_street(p_shift uuid, p_event uuid, p_street text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s shifts; j jobs; total int; hit int; cov numeric; existing street_completions;
begin
  s := my_open_shift(p_shift);
  if s.paused_since is not null then raise exception 'Shift is paused. Resume first.'; end if;
  select * into j from jobs where id = s.job_id;

  select * into existing from street_completions where job_id = j.id and street_key = p_street;
  if found then
    return jsonb_build_object('coverage', existing.coverage, 'verified', existing.verified, 'already', true);
  end if;

  with v as (
    select (pt->>0)::float8 as lat, (pt->>1)::float8 as lon
    from streets st, jsonb_array_elements(st.lines) ln, jsonb_array_elements(ln) pt
    where st.suburb_id = j.suburb_id and st.key = p_street
  )
  select count(*),
         count(*) filter (where exists (
           select 1 from gps_points g
           where g.shift_id = p_shift
             and g.lat between v.lat - 0.0003 and v.lat + 0.0003
             and g.lon between v.lon - 0.0004 and v.lon + 0.0004
             and dist_m(g.lat, g.lon, v.lat, v.lon) <= 30))
  into total, hit from v;

  if total = 0 then raise exception 'Street % is not in %', p_street, j.suburb_id; end if;
  cov := round(hit::numeric / total, 2);

  insert into street_completions (client_event_id, shift_id, job_id, rider_id, suburb_id, street_key, client, coverage, verified)
  values (p_event, p_shift, j.id, auth.uid(), j.suburb_id, p_street, j.client, cov, cov >= 0.6)
  on conflict (client_event_id) do nothing;

  return jsonb_build_object('coverage', cov, 'verified', cov >= 0.6, 'already', false);
end $$;

create or replace function mark_no_junk(p_shift uuid, p_event uuid, p_lat float8, p_lon float8, p_acc real, p_street text)
returns uuid language plpgsql security definer set search_path = public as $$
declare s shifts; j jobs; v uuid;
begin
  s := my_open_shift(p_shift);
  select * into j from jobs where id = s.job_id;
  if p_lat not between -39.3 and -33.9 or p_lon not between 140.9 and 150.1 then
    raise exception 'GPS position is not in Victoria';
  end if;
  insert into no_junk_mail (client_event_id, shift_id, rider_id, suburb_id, street_key, lat, lon, acc)
  values (p_event, p_shift, auth.uid(), j.suburb_id,
          case when exists (select 1 from streets where suburb_id = j.suburb_id and key = p_street) then p_street end,
          p_lat, p_lon, p_acc)
  on conflict (client_event_id) do nothing
  returning id into v;
  return v;
end $$;

/* Mis-tap protection: a rider can undo their own completion or pin within 2 minutes, never later. */
create or replace function undo_recent(p_kind text, p_event uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if p_kind = 'street' then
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

/* ---------------- reports ---------------- */
create or replace view shift_report with (security_invoker = true) as
select sh.id as shift_id,
       j.work_date,
       p.full_name as rider,
       j.client,
       j.suburb_id,
       sh.started_at,
       sh.ended_at,
       round(((extract(epoch from coalesce(sh.ended_at, now()) - sh.started_at)
             - sh.paused_seconds
             - coalesce(extract(epoch from now() - sh.paused_since), 0)) / 3600)::numeric, 2) as hours_worked,
       j.stock_loaded,
       sh.stock_left,
       j.stock_loaded - sh.stock_left as delivered,
       (select count(*) from street_completions c where c.shift_id = sh.id) as streets_done,
       (select count(*) from street_completions c where c.shift_id = sh.id and (c.verified or c.approved_by is not null)) as streets_verified,
       (select count(*) from no_junk_mail n where n.shift_id = sh.id and n.status = 'active') as no_junk_mail,
       (select round((coalesce(sum(d), 0) / 1000)::numeric, 1) from (
          select dist_m(lat, lon, lag(lat) over w, lag(lon) over w) as d
          from gps_points g where g.shift_id = sh.id window w as (order by t)) x) as km_ridden
from shifts sh
join jobs j on j.id = sh.job_id
join profiles p on p.id = sh.rider_id;

create or replace view street_summary with (security_invoker = true) as
select s.suburb_id, s.key, s.name, round(s.len_m) as len_m,
       (select max(c.completed_at) from street_completions c where c.suburb_id = s.suburb_id and c.street_key = s.key) as last_done,
       (select count(*) from no_junk_mail n where n.suburb_id = s.suburb_id and n.street_key = s.key and n.status = 'active') as no_junk_mail
from streets s;

/* ---------------- row level security ---------------- */
alter table profiles enable row level security;
alter table suburbs enable row level security;
alter table streets enable row level security;
alter table jobs enable row level security;
alter table shifts enable row level security;
alter table gps_points enable row level security;
alter table street_completions enable row level security;
alter table no_junk_mail enable row level security;

drop policy if exists p_profiles_read on profiles;
create policy p_profiles_read on profiles for select using (id = auth.uid() or is_staff());
drop policy if exists p_profiles_staff on profiles;
create policy p_profiles_staff on profiles for update using (is_staff()) with check (is_staff());

drop policy if exists p_suburbs_read on suburbs;
create policy p_suburbs_read on suburbs for select using (is_active_user());
drop policy if exists p_suburbs_staff on suburbs;
create policy p_suburbs_staff on suburbs for all using (is_staff()) with check (is_staff());

drop policy if exists p_streets_read on streets;
create policy p_streets_read on streets for select using (is_active_user());
drop policy if exists p_streets_staff on streets;
create policy p_streets_staff on streets for all using (is_staff()) with check (is_staff());

drop policy if exists p_jobs_read on jobs;
create policy p_jobs_read on jobs for select using (rider_id = auth.uid() or is_staff());
drop policy if exists p_jobs_staff on jobs;
create policy p_jobs_staff on jobs for all using (is_staff()) with check (is_staff());

drop policy if exists p_shifts_read on shifts;
create policy p_shifts_read on shifts for select using (rider_id = auth.uid() or is_staff());

drop policy if exists p_gps_read on gps_points;
create policy p_gps_read on gps_points for select using (rider_id = auth.uid() or is_staff());

drop policy if exists p_done_read on street_completions;
create policy p_done_read on street_completions for select using (is_active_user());
drop policy if exists p_done_staff on street_completions;
create policy p_done_staff on street_completions for update using (is_staff()) with check (is_staff());

drop policy if exists p_njm_read on no_junk_mail;
create policy p_njm_read on no_junk_mail for select using (is_active_user());
drop policy if exists p_njm_staff on no_junk_mail;
create policy p_njm_staff on no_junk_mail for update using (is_staff()) with check (is_staff());

/* riders change data ONLY through the functions above */
revoke execute on all functions in schema public from public, anon;
grant execute on function start_shift(uuid, text), pause_shift(uuid), resume_shift(uuid), end_shift(uuid, int),
  add_gps(uuid, jsonb), complete_street(uuid, uuid, text), mark_no_junk(uuid, uuid, float8, float8, real, text),
  undo_recent(text, uuid), is_staff(), is_active_user(), dist_m(float8, float8, float8, float8) to authenticated;

/* explicit table access for logged-in users (rows are still filtered by the policies above) */
grant usage on schema public to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;
