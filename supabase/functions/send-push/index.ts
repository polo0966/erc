// ERC 에코러닝크루 — 웹 푸시 발송 Edge Function (템플릿)
//
// ※ 현재는 VAPID 키가 등록되지 않아 실제 발송이 꺼져 있다.
//    Supabase Edge Function Secrets에 아래 3개를 등록하면 바로 발송할 수 있다.
//      VAPID_PUBLIC_KEY   : 웹 푸시 공개키 (예: `npx web-push generate-vapid-keys`)
//      VAPID_PRIVATE_KEY  : 웹 푸시 비밀키
//      VAPID_SUBJECT      : mailto:polo0966@naver.com
//    그리고 웹앱 index.html의 ERC_VAPID_PUBLIC_KEY 에도 공개키를 같은 값으로 넣는다.
//    iOS 홈 화면(PWA)은 iOS 16.4+ 에서 Web Push(APNs 경유)를 지원한다. 네이티브 앱 푸시는 별도로 APNs/FCM 설정이 필요하다.
//
// 호출 예 (service_role 키 또는 ERC_PUSH_SECRET 으로만 호출 허용):
//   POST /functions/v1/send-push
//   Authorization: Bearer <SUPABASE_SERVICE_ROLE_KEY>
//   { "user_id": "<uuid>", "category": "garmin_sync", "title": "가민 러닝 반영",
//     "body": "5.02km 러닝이 랭킹에 반영됐어요.", "url": "./index.html" }
//
// category: garmin_sync | regular_run_reminders | crew_social | inquiry_replies | morning_weather
//            (notification_preferences 의 같은 이름 컬럼이 true 이고 push_enabled=true 인 사용자에게만 발송)

import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-erc-push-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const CATEGORIES = ["garmin_sync", "regular_run_reminders", "crew_social", "inquiry_replies", "morning_weather"] as const;
type Category = typeof CATEGORIES[number];

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, error: "method_not_allowed" }, 405);

  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
  const auth = req.headers.get("authorization") || "";
  const secret = req.headers.get("x-erc-push-secret") || "";
  const configuredSecret = Deno.env.get("ERC_PUSH_SECRET") || "";
  const authorized = (serviceKey && auth === `Bearer ${serviceKey}`) || (configuredSecret && secret === configuredSecret);
  if (!authorized) return json({ ok: false, error: "unauthorized" }, 401);

  const vapidPublic = Deno.env.get("VAPID_PUBLIC_KEY") || "";
  const vapidPrivate = Deno.env.get("VAPID_PRIVATE_KEY") || "";
  const vapidSubject = Deno.env.get("VAPID_SUBJECT") || "mailto:polo0966@naver.com";
  if (!vapidPublic || !vapidPrivate) {
    return json({
      ok: false,
      error: "push_not_configured",
      message: "VAPID_PUBLIC_KEY / VAPID_PRIVATE_KEY 시크릿을 등록하면 웹 푸시 발송이 시작됩니다.",
    }, 503);
  }

  let payload: {
    user_id?: string;
    category?: string;
    title?: string;
    body?: string;
    url?: string;
    tag?: string;
  };
  try {
    payload = await req.json();
  } catch (_e) {
    return json({ ok: false, error: "invalid_json" }, 400);
  }

  const userId = payload.user_id;
  const category = payload.category as Category;
  const title = payload.title || "ERC 에코러닝크루";
  const body = payload.body || "";
  if (!userId) return json({ ok: false, error: "missing_user_id" }, 400);
  if (!CATEGORIES.includes(category)) return json({ ok: false, error: "invalid_category" }, 400);

  webpush.setVapidDetails(vapidSubject, vapidPublic, vapidPrivate);

  const supabase = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });

  // 1) 알림 설정 확인 (전체 스위치 + 해당 종류)
  const { data: pref, error: prefError } = await supabase
    .from("notification_preferences")
    .select("push_enabled, garmin_sync, regular_run_reminders, crew_social, inquiry_replies, morning_weather")
    .eq("user_id", userId)
    .maybeSingle();
  if (prefError) return json({ ok: false, error: "preferences_query_failed", message: prefError.message }, 500);
  if (!pref || !pref.push_enabled || !(pref as Record<string, boolean>)[category]) {
    return json({ ok: true, sent: 0, skipped: "disabled_by_preferences" });
  }

  // 2) 활성 구독 조회
  const { data: subs, error: subError } = await supabase
    .from("push_subscriptions")
    .select("id, endpoint, p256dh, auth")
    .eq("user_id", userId)
    .eq("is_active", true);
  if (subError) return json({ ok: false, error: "subscriptions_query_failed", message: subError.message }, 500);
  if (!subs || subs.length === 0) return json({ ok: true, sent: 0, skipped: "no_subscriptions" });

  const message = JSON.stringify({
    title,
    body,
    url: payload.url || "./index.html",
    category,
    tag: payload.tag || category,
  });

  let sent = 0;
  const failed: string[] = [];
  const staleIds: string[] = [];
  for (const sub of subs) {
    try {
      await webpush.sendNotification(
        { endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth } },
        message,
        { TTL: 3600, urgency: category === "inquiry_replies" ? "high" : "normal" },
      );
      sent += 1;
    } catch (e) {
      const status = (e as { statusCode?: number }).statusCode;
      if (status === 404 || status === 410) staleIds.push(sub.id);
      else failed.push(`${sub.id}:${status || "error"}`);
    }
  }
  // 3) 만료된 구독 정리
  if (staleIds.length > 0) {
    await supabase.from("push_subscriptions").update({ is_active: false }).in("id", staleIds);
  }

  return json({ ok: true, sent, failed, deactivated: staleIds.length });
});
