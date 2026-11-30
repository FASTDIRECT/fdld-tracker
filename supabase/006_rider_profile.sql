/*
  FDLD update 006: rider profile (photo, nickname, bio) and the team board.
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.

  Riders can edit ONLY their own photo, nickname and bio. Never their name, email or role.
  The team board shows first name, nickname, photo and verified streets. Nothing else.
*/
alter table profiles add column if not exists nickname text check (char_length(nickname) <= 30);
alter table profiles add column if not exists bio text check (char_length(bio) <= 200);
alter table profiles add column if not exists avatar text check (char_length(avatar) <= 80000);   /* small jpeg as data URL */

create or replace function guard_role_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  if old.id = auth.uid() and not is_staff() then
    new.email := old.email; new.full_name := old.full_name;
    if new.role is distinct from old.role then raise exception 'You cannot change your own role'; end if;
    return new;
  end if;
  if new.role is distinct from old.role then
    if old.id = auth.uid() then raise exception 'You cannot change your own role'; end if;
    if (new.role in ('owner','admin') or old.role in ('owner','admin'))
       and not exists (select 1 from profiles where id = auth.uid() and role = 'owner') then
      raise exception 'Only the owner can grant or remove admin access';
    end if;
  end if;
  return new;
end $$;

drop policy if exists p_profiles_self on profiles;
create policy p_profiles_self on profiles for update using (id = auth.uid()) with check (id = auth.uid());

create table if not exists app_settings (
  key text primary key,
  value jsonb not null
);
insert into app_settings values ('team_board', 'false') on conflict (key) do nothing;
alter table app_settings enable row level security;
drop policy if exists p_settings_read on app_settings;
create policy p_settings_read on app_settings for select using (is_active_user());
drop policy if exists p_settings_staff on app_settings;
create policy p_settings_staff on app_settings for all using (is_staff()) with check (is_staff());
grant select, insert, update on app_settings to authenticated;

/* last 7 days, verified streets only, ranked by verified streets per hour worked */
create or replace function team_board() returns table (first_name text, nickname text, avatar text, verified bigint, hours numeric, per_hour numeric, is_me boolean)
language sql stable security definer set search_path = public as $$
  select split_part(p.full_name, ' ', 1), p.nickname, p.avatar,
         count(c.id) filter (where c.verified or c.approved_by is not null),
         round(coalesce(max(h.hrs), 0), 1),
         round(count(c.id) filter (where c.verified or c.approved_by is not null) / greatest(coalesce(max(h.hrs), 0), 0.5), 1),
         p.id = auth.uid()
  from profiles p
  left join street_completions c on c.rider_id = p.id and c.completed_at > now() - interval '7 days'
  left join lateral (
    select sum((extract(epoch from coalesce(s.ended_at, now()) - s.started_at) - s.paused_seconds) / 3600.0) as hrs
    from shifts s where s.rider_id = p.id and s.started_at > now() - interval '7 days'
  ) h on true
  where p.role = 'rider'
    and is_active_user()
    and (select (value)::text = 'true' from app_settings where key = 'team_board')
  group by p.id
  having count(c.id) > 0
  order by 6 desc, 4 desc;
$$;
revoke execute on function team_board() from public, anon;
grant execute on function team_board() to authenticated;
