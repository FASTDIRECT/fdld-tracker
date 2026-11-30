/*
  FDLD update 009: phone notifications.
    1. New chat message      -> everyone in that chat (not the sender)
    2. Job assigned          -> the rider
    3. Rider gone quiet      -> admins, and the rider ("open the app"), when GPS stops 10+ min mid-shift
    4. Client stock low      -> admins, the moment a client drops below its alert level
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/

/* ---------- phones that can receive notifications ---------- */
create table if not exists push_subscriptions (
  id bigint generated always as identity primary key,
  user_id uuid not null references profiles on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  user_agent text,
  created_at timestamptz not null default now()
);
alter table push_subscriptions enable row level security;
drop policy if exists p_push_own on push_subscriptions;
create policy p_push_own on push_subscriptions for select using (user_id = auth.uid());
grant select on push_subscriptions to authenticated;

create or replace function save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_ua text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_active_user() then raise exception 'Your login is not active'; end if;
  delete from push_subscriptions where endpoint = p_endpoint;   /* a shared phone moves to the new user */
  insert into push_subscriptions (user_id, endpoint, p256dh, auth, user_agent) values (auth.uid(), p_endpoint, p_p256dh, p_auth, left(p_ua, 200));
end $$;

create or replace function remove_push_subscription(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from push_subscriptions where endpoint = p_endpoint and user_id = auth.uid();
$$;

/* ---------- outbox: every notification is written here, then sent by the Edge Function ---------- */
create table if not exists notify_queue (
  id bigint generated always as identity primary key,
  user_ids uuid[] not null,
  title text not null,
  body text not null,
  url text not null default './',
  tag text,
  kind text not null,
  ref text,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  sent_count int
);
create index if not exists notify_kind_ref on notify_queue (kind, ref, created_at);
alter table notify_queue enable row level security;
drop policy if exists p_notify_staff on notify_queue;
create policy p_notify_staff on notify_queue for select using (is_staff());
grant select on notify_queue to authenticated;

create or replace function enqueue_notify(p_users uuid[], p_title text, p_body text, p_url text, p_tag text, p_kind text, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_users is null or coalesce(array_length(p_users, 1), 0) = 0 then return; end if;
  insert into notify_queue (user_ids, title, body, url, tag, kind, ref) values (p_users, p_title, left(p_body, 180), p_url, p_tag, p_kind, p_ref);
end $$;

create or replace function staff_ids(p_except uuid default null) returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from profiles where role in ('owner','admin') and id is distinct from p_except;
$$;
create or replace function active_ids(p_except uuid default null) returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from profiles where role in ('owner','admin','rider') and id is distinct from p_except;
$$;

/* 1. chat */
create or replace function notify_message() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform enqueue_notify(
    case when new.channel = 'admin' then staff_ids(new.sender_id) else active_ids(new.sender_id) end,
    coalesce(new.sender_name, 'New message') || case when new.channel = 'admin' then ' · Admin chat' else ' · Team chat' end,
    new.body, './#chat', 'chat-' || new.channel, 'chat', new.id::text);
  return new;
end $$;
drop trigger if exists messages_notify on messages;
create trigger messages_notify after insert on messages for each row execute function notify_message();

/* 2. job assigned */
create or replace function notify_job() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.rider_id is distinct from new.created_by then
    perform enqueue_notify(array[new.rider_id],
      'New job ' || to_char(new.work_date, 'Dy DD Mon'),
      initcap(array_to_string(array[new.suburb_id] || new.extra_suburbs, ' + ')) || ' for ' || new.client || ' · ' || new.stock_loaded || ' items',
      './', 'job-' || new.id, 'job', new.id::text);
  end if;
  return new;
end $$;
drop trigger if exists jobs_notify on jobs;
create trigger jobs_notify after insert on jobs for each row execute function notify_job();

/* 4. stock low: fires once, at the moment a client's balance crosses below its alert level */
create or replace function notify_stock() returns trigger
language plpgsql security definer set search_path = public as $$
declare bal int; alert int; nm text;
begin
  if new.qty >= 0 then return new; end if;
  select coalesce(sum(qty), 0) into bal from stock_moves where client_id = new.client_id;
  select low_stock_alert, name into alert, nm from clients where id = new.client_id;
  if bal < alert and bal - new.qty >= alert then
    perform enqueue_notify(staff_ids(), 'Stock low: ' || nm, to_char(bal, 'FM999,999,999') || ' left. Time to reorder.', './', 'stock-' || new.client_id, 'stock', new.client_id::text);
  end if;
  return new;
end $$;
drop trigger if exists stock_notify on stock_moves;
create trigger stock_notify after insert on stock_moves for each row execute function notify_stock();

/* 3. rider gone quiet: run every 5 minutes by pg_cron */
create or replace function check_quiet_riders() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; mins int;
begin
  for r in
    select s.id, s.rider_id, s.started_at, p.full_name,
           (select max(t) from gps_points g where g.shift_id = s.id) as last_t
    from shifts s join profiles p on p.id = s.rider_id
    where s.ended_at is null and s.paused_since is null
  loop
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

do $$ begin
  create extension if not exists pg_cron;
  perform cron.schedule('fdld-quiet-riders', '*/5 * * * *', 'select public.check_quiet_riders()');
exception when others then
  raise notice 'pg_cron not available here (%). Turn it on in Database > Extensions, then run this file again.', sqlerrm;
end $$;

revoke execute on function save_push_subscription(text, text, text, text), remove_push_subscription(text),
  enqueue_notify(uuid[], text, text, text, text, text, text), staff_ids(uuid), active_ids(uuid), check_quiet_riders() from public, anon;
grant execute on function save_push_subscription(text, text, text, text), remove_push_subscription(text) to authenticated;
