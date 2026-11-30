/*
  FDLD update 002: clients, inventory and planned suburbs.
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.

  How inventory works:
    received    stock dropped off by the client (+)
    delivered   written automatically when a rider clocks off: loaded minus left (-)
    adjustment  damaged, returned or recount (+ or -)
    balance     received - delivered + adjustments
  The ledger cannot be edited or deleted. Mistakes are fixed with an adjustment.
*/

create table if not exists clients (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  contact text,
  notes text,
  active boolean not null default true,
  low_stock_alert int not null default 5000 check (low_stock_alert >= 0),
  created_at timestamptz not null default now()
);
insert into clients (name) values ('Fast Direct Plumbing'), ('Glen Iris Plumbing'), ('Camberwell Plumbing')
on conflict (name) do nothing;
insert into clients (name) select distinct client from jobs on conflict (name) do nothing;

create table if not exists stock_moves (
  id bigint generated always as identity primary key,
  client_id uuid not null references clients on delete cascade,
  kind text not null check (kind in ('received','delivered','adjustment')),
  qty int not null check ((kind = 'received' and qty > 0) or (kind = 'delivered' and qty < 0) or (kind = 'adjustment' and qty <> 0)),
  move_date date not null default (now() at time zone 'Australia/Melbourne')::date,
  job_id uuid unique references jobs on delete set null,
  note text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists stock_moves_client on stock_moves (client_id, move_date);

create table if not exists client_plans (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references clients on delete cascade,
  suburb_name text not null,
  target_date date,
  quantity int check (quantity is null or quantity >= 0),
  notes text,
  status text not null default 'planned' check (status in ('planned','in_progress','done')),
  created_at timestamptz not null default now()
);

/* rider clocks off -> delivered quantity comes off that client's inventory */
create or replace function stock_on_shift_end() returns trigger
language plpgsql security definer set search_path = public as $$
declare j jobs; c uuid; d int;
begin
  if new.ended_at is not null and old.ended_at is null and new.stock_left is not null then
    select * into j from jobs where id = new.job_id;
    select id into c from clients where name = j.client;
    if c is null then insert into clients (name) values (j.client) returning id into c; end if;
    d := j.stock_loaded - new.stock_left;
    if d > 0 then
      insert into stock_moves (client_id, kind, qty, move_date, job_id, note, created_by)
      values (c, 'delivered', -d, j.work_date, j.id, 'Delivered in ' || initcap(j.suburb_id), new.rider_id)
      on conflict (job_id) do nothing;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists shifts_stock on shifts;
create trigger shifts_stock after update on shifts for each row execute function stock_on_shift_end();

create or replace view client_inventory with (security_invoker = true) as
select c.id, c.name, c.active, c.low_stock_alert,
       coalesce(sum(m.qty) filter (where m.kind = 'received'), 0) as received,
       -coalesce(sum(m.qty) filter (where m.kind = 'delivered'), 0) as delivered,
       coalesce(sum(m.qty) filter (where m.kind = 'adjustment'), 0) as adjusted,
       coalesce(sum(m.qty), 0) as balance,
       (select coalesce(sum(j.stock_loaded), 0) from jobs j left join shifts s on s.job_id = j.id
         where j.client = c.name and j.work_date = (now() at time zone 'Australia/Melbourne')::date
           and (s.id is null or s.ended_at is null)) as on_bikes_today,
       (select round(-coalesce(sum(m2.qty), 0) / 14.0) from stock_moves m2
         where m2.client_id = c.id and m2.kind = 'delivered'
           and m2.move_date > (now() at time zone 'Australia/Melbourne')::date - 14) as avg_daily_14d,
       max(m.move_date) filter (where m.kind = 'delivered') as last_delivered
from clients c
left join stock_moves m on m.client_id = c.id
group by c.id;

alter table clients enable row level security;
alter table stock_moves enable row level security;
alter table client_plans enable row level security;

drop policy if exists p_clients_staff on clients;
create policy p_clients_staff on clients for all using (is_staff()) with check (is_staff());
drop policy if exists p_moves_read on stock_moves;
create policy p_moves_read on stock_moves for select using (is_staff());
drop policy if exists p_moves_add on stock_moves;
create policy p_moves_add on stock_moves for insert with check (is_staff() and kind in ('received','adjustment'));
drop policy if exists p_plans_staff on client_plans;
create policy p_plans_staff on client_plans for all using (is_staff()) with check (is_staff());

grant select, insert, update, delete on clients, client_plans to authenticated;
grant select, insert on stock_moves to authenticated;
grant select on client_inventory to authenticated;
grant usage, select on all sequences in schema public to authenticated;
