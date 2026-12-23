// Sends friend notifications (chat messages, live battle challenges, plan chat) as web push.
//
// Called only by the database, the moment a message or challenge is written (migration
// 0087_social_push.sql, public.social_push), with the header `x-cron-secret: <CRON_SECRET>` and
// { recipients: uuid[], title, body, url, tag }. The database has already left out the sender,
// muted and blocked people, and anyone with Fico open.
//
// Secrets (same as bill-reminders): VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT, CRON_SECRET.
import webpush from "npm:web-push@3";
import { corsHeaders, jsonResponse } from "../_shared/cors.ts";
import { supabaseAdmin } from "../_shared/supabase-admin.ts";

webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT") ?? "mailto:admin@example.com",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);

const text = (v: unknown, max: number, fallback = "") => (typeof v === "string" && v.trim() ? v.trim().slice(0, max) : fallback);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.headers.get("x-cron-secret") !== Deno.env.get("CRON_SECRET")) {
    return jsonResponse({ error: "Forbidden" }, 403);
  }

  const body = await req.json().catch(() => ({}));
  const recipients: string[] = Array.isArray(body?.recipients) ? body.recipients.filter((r: unknown) => typeof r === "string").slice(0, 50) : [];
  if (!recipients.length) return jsonResponse({ sent: 0 });
  const url = text(body.url, 200, "/pet/friends");
  const tag = text(body.tag, 80, "fico-friends");
  const payload = JSON.stringify({
    title: text(body.title, 80, "Fico"),
    body: text(body.body, 160),
    // Only paths inside the app.
    url: url.startsWith("/") && !url.startsWith("//") ? url : "/pet/friends",
    tag,
  });

  const db = supabaseAdmin();
  const { data: subs, error } = await db.from("push_subscriptions").select("*").in("owner_id", recipients);
  if (error) return jsonResponse({ error: error.message }, 500);

  let sent = 0;
  await Promise.all(
    (subs ?? []).map(async (sub) => {
      try {
        await webpush.sendNotification(
          { endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth } },
          payload,
          { TTL: tag.startsWith("pvp-") ? 120 : 86_400, urgency: "high" },
        );
        sent++;
      } catch (err) {
        const status = (err as { statusCode?: number }).statusCode;
        // 404/410: the device unsubscribed or the app was removed.
        if (status === 404 || status === 410) await db.from("push_subscriptions").delete().eq("id", sub.id);
      }
    }),
  );
  return jsonResponse({ sent });
});
