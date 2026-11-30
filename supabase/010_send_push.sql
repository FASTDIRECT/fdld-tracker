/*
  FDLD update 010: send notifications straight from the database (replaces the Webhook step).
  Paste into Supabase > SQL Editor > Run, once. Safe to run again.
*/
do $$ begin
  create extension if not exists pg_net;
exception when others then raise notice 'pg_net: %', sqlerrm;
end $$;

create or replace function send_push_now() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://dyggytjjgohcyffrfbui.supabase.co/functions/v1/push',
    body := jsonb_build_object('record', jsonb_build_object('id', new.id)),
    headers := '{"Content-Type": "application/json"}'::jsonb);
  return new;
exception when others then
  return new;   /* never block a chat message or job because a notification failed */
end $$;

drop trigger if exists notify_queue_send on notify_queue;
create trigger notify_queue_send after insert on notify_queue for each row execute function send_push_now();
