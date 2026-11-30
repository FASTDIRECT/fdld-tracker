/*
  FDLD update 008: names and profile photos for the chat.
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
  Shares only: display name (nickname or first name) and profile photo. Never emails, roles' details or data.
*/
create or replace function chat_people() returns table (id uuid, name text, avatar text, role text)
language sql stable security definer set search_path = public as $$
  select p.id, coalesce(nullif(p.nickname, ''), split_part(p.full_name, ' ', 1)), p.avatar, p.role
  from profiles p
  where p.role in ('owner','admin','rider') and is_active_user();
$$;
revoke execute on function chat_people() from public, anon;
grant execute on function chat_people() to authenticated;
