/*
  FDLD update 007: in-app chat.
    admin  chat: owner and admins only (Daniel, Ray, Kathryn)
    team   chat: everyone with an active login, riders included
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/
create table if not exists messages (
  id bigint generated always as identity primary key,
  channel text not null check (channel in ('admin','team')),
  sender_id uuid not null default auth.uid() references profiles,
  sender_name text,
  sender_role text,
  body text not null check (char_length(trim(body)) between 1 and 1000),
  created_at timestamptz not null default now()
);
create index if not exists messages_channel_time on messages (channel, created_at desc);

/* the server stamps who sent it, so nobody can post as someone else */
create or replace function stamp_message() returns trigger
language plpgsql security definer set search_path = public as $$
declare p profiles;
begin
  select * into p from profiles where id = auth.uid();
  new.sender_id := auth.uid();
  new.sender_name := coalesce(nullif(p.nickname, ''), split_part(p.full_name, ' ', 1), 'Unknown');
  new.sender_role := p.role;
  new.created_at := now();
  new.body := trim(new.body);
  return new;
end $$;
drop trigger if exists messages_stamp on messages;
create trigger messages_stamp before insert on messages for each row execute function stamp_message();

alter table messages enable row level security;
drop policy if exists p_msg_read on messages;
create policy p_msg_read on messages for select
  using ((channel = 'team' and is_active_user()) or (channel = 'admin' and is_staff()));
drop policy if exists p_msg_send on messages;
create policy p_msg_send on messages for insert
  with check ((channel = 'team' and is_active_user()) or (channel = 'admin' and is_staff()));

grant select, insert on messages to authenticated;
grant usage, select on all sequences in schema public to authenticated;
