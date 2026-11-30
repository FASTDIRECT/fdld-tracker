// FDLD "push" Edge Function: sends phone notifications from the notify_queue outbox.
// Triggered by a Database Webhook on INSERT into public.notify_queue.
// Needs two secrets: VAPID_PUBLIC_KEY and VAPID_PRIVATE_KEY (Edge Functions > Secrets).
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const supabase = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
webpush.setVapidDetails(
  "mailto:theplumber2026@outlook.com",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);

Deno.serve(async (req) => {
  let id: number | null = null;
  try { id = (await req.json())?.record?.id ?? null; } catch (_) { /* ignore */ }
  if (!id) return new Response("no id", { status: 400 });

  // Re-read the row ourselves so a fake request can never send made-up text.
  const { data: n } = await supabase.from("notify_queue").select("*").eq("id", id).is("sent_at", null).maybeSingle();
  if (!n) return new Response("already sent or unknown");

  const { data: subs } = await supabase.from("push_subscriptions").select("*").in("user_id", n.user_ids);
  let sent = 0;
  for (const s of subs ?? []) {
    try {
      await webpush.sendNotification(
        { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
        JSON.stringify({ title: n.title, body: n.body, url: n.url, tag: n.tag }),
        { TTL: 3600 },
      );
      sent++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) await supabase.from("push_subscriptions").delete().eq("id", s.id); // phone unsubscribed
    }
  }
  await supabase.from("notify_queue").update({ sent_at: new Date().toISOString(), sent_count: sent }).eq("id", id);
  return new Response(JSON.stringify({ sent }), { headers: { "Content-Type": "application/json" } });
});
