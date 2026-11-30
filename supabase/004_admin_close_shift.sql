/*
  FDLD update 004: let an admin finish a shift the rider forgot to close.
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/
create or replace function admin_end_shift(p_shift uuid, p_delivered int) returns void
language plpgsql security definer set search_path = public as $$
declare s shifts; loaded int; last_t timestamptz;
begin
  if not is_staff() then raise exception 'Only admins can do this'; end if;
  select * into s from shifts where id = p_shift and ended_at is null;
  if not found then raise exception 'That shift is already finished'; end if;
  select coalesce(s.loaded_confirmed, stock_loaded) into loaded from jobs where id = s.job_id;
  if p_delivered is null or p_delivered < 0 or p_delivered > loaded then
    raise exception 'Delivered must be between 0 and %', loaded;
  end if;
  select max(t) into last_t from gps_points where shift_id = p_shift;
  update shifts set
    paused_seconds = paused_seconds + coalesce(greatest(0, extract(epoch from coalesce(last_t, now()) - paused_since))::int, 0),
    paused_since = null,
    ended_at = greatest(coalesce(last_t, now()), started_at),
    stock_left = loaded - p_delivered
  where id = p_shift;
end $$;
revoke execute on function admin_end_shift(uuid, int) from public, anon;
grant execute on function admin_end_shift(uuid, int) to authenticated;
