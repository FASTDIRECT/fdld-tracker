// FDLD "push" Edge Function: sends phone notifications from the notify_queue outbox.
// Called by the database (update 010) whenever a notification is queued.
// Needs two secrets: VAPID_PUBLIC_KEY and VAPID_PRIVATE_KEY (Edge Functions > Secrets).
// Connects to the database directly (SUPABASE_DB_URL is provided by Supabase), so no API key is needed.
import webpush from "npm:web-push@3.6.7";
import postgres from "npm:postgres@3.4.4";

const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });
webpush.setVapidDetails(
  "mailto:theplumber2026@outlook.com",
  Deno.env.get("VAPID_PUBLIC_KEY") ?? "",
  Deno.env.get("VAPID_PRIVATE_KEY") ?? "",
);

const reply = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  let id: number | null = null;
  try { id = Number((await req.json())?.record?.id) || null; } catch (_) { /* ignore */ }
  if (!id) return reply({ error: "no id" }, 400);

  try {
    // Re-read the row ourselves so a fake request can never send made-up text.
    const rows = await sql`select * from public.notify_queue where id = ${id} and sent_at is null`;
    const n = rows[0];
    if (!n) return reply({ skipped: `notification ${id} already sent or not found` });

    const subs = await sql`select * from public.push_subscriptions where user_id = any(${n.user_ids})`;
    let sent = 0;
    const errors: string[] = [];
    for (const s of subs) {
      try {
        await webpush.sendNotification(
          { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
          JSON.stringify({ title: n.title, body: n.body, url: n.url, tag: n.tag }),
          { TTL: 3600 },
        );
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        errors.push(`${code ?? ""} ${(e as Error).message ?? e}`.trim().slice(0, 120));
        if (code === 404 || code === 410) await sql`delete from public.push_subscriptions where id = ${s.id}`;
      }
    }
    await sql`update public.notify_queue set sent_at = now(), sent_count = ${sent} where id = ${id}`;
    return reply({ id, phones: subs.length, sent, errors });
  } catch (e) {
    return reply({ error: String((e as Error).message ?? e).slice(0, 300) }, 500);
  }
});
