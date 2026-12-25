// ERC — 수요일 정기런 1시간 전 자동 푸시 (pg_cron → pg_net 호출 · verify_jwt=false)
//
//  · 호출 권한: Authorization: Bearer <SUPABASE_SERVICE_ROLE_KEY>
//              또는 x-erc-cron-secret: <ERC_CRON_SECRET> (Vault 'erc_cron_secret' 과 같은 값)
//  · 절대 규칙: 제목에 'LSD' 가 들어간 주말 LSD 행은 자동 푸시에서 무조건 제외한다
//               (SQL 필터 + 코드 필터 이중 차단 · LSD 행의 reminder_sent_at 은 항상 NULL 로 남긴다)
//  · 대상: is_rain_cancelled = false · reminder_sent_at IS NULL · KST 수요일
//          · run_at 이 지금부터 50~62분 뒤 (5분 cron 이라 보통 55~60분 전에 발송)
//  · 발송 전 reminder_sent_at 을 먼저 점유(claim) → 같은 정기런은 최대 1회만 발송
//  · 알림 받는 사람: notification_preferences.push_enabled = true && regular_run_reminders = true
//  · 푸시 예: "수요일 정기런 1시간 전이에요" / "오늘 20:00 · 수자인 버스정류장 · 6km"
import { createClient } from "npm:@supabase/supabase-js@2";
import { sendPushToUsers, kstParts, hhmmKst } from "../_shared/push-fanout.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-erc-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const CATEGORY = "regular_run_reminders";
const WINDOW_MIN = 50;
const WINDOW_MAX = 62;

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

function safeEqual(a, b) {
  const x = String(a || "");
  const y = String(b || "");
  if (!x || !y || x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x.charCodeAt(i) ^ y.charCodeAt(i);
  return diff === 0;
}

// 주말 LSD 는 어떤 경우에도 자동 푸시하지 않는다
function isLsdTitle(title) {
  return /lsd/i.test(String(title || ""));
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, error: "method_not_allowed" }, 405);

  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
  const cronSecret = Deno.env.get("ERC_CRON_SECRET") || "";
  const auth = req.headers.get("authorization") || "";
  const headerSecret = req.headers.get("x-erc-cron-secret") || "";
  // 인증: pg_cron 이 보내는 x-erc-cron-secret(ERC_CRON_SECRET) 또는 Authorization 서비스 키
  const authorized =
    (!!cronSecret && safeEqual(headerSecret, cronSecret)) ||
    (!!serviceKey && auth === `Bearer ${serviceKey}`);
  if (!authorized) return json({ ok: false, error: "unauthorized" }, 401);

  let body = {};
  try {
    body = (await req.json()) || {};
  } catch (_e) {
    body = {};
  }
  const dryRun = body && body.dry_run === true;
  // 검증용 기준 시각 override — 서비스 키·cron 시크릿으로 인증된 호출에서만 허용된다
  const overrideMs = body && body.now_iso ? Date.parse(String(body.now_iso)) : NaN;
  const now = Number.isFinite(overrideMs) ? overrideMs : Date.now();

  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  const fromIso = new Date(now + WINDOW_MIN * 60 * 1000).toISOString();
  const toIso = new Date(now + WINDOW_MAX * 60 * 1000).toISOString();

  const { data: runs, error } = await admin
    .from("regular_runs")
    .select("id,run_at,title,location,distance_km,is_rain_cancelled,reminder_sent_at")
    .eq("is_rain_cancelled", false)
    .is("reminder_sent_at", null)
    .gte("run_at", fromIso)
    .lte("run_at", toIso)
    .order("run_at", { ascending: true });

  if (error) return json({ ok: false, error: "query_failed", message: error.message }, 500);

  // 이중 차단: LSD · 우천취소 · 기발송 · 수요일 아님 · 창 밖 → 모두 제외
  const eligible = (runs || []).filter((r) => {
    if (isLsdTitle(r.title)) return false;
    if (r.is_rain_cancelled) return false;
    if (r.reminder_sent_at) return false;
    const kp = kstParts(r.run_at);
    if (!kp || kp.dow !== 3) return false; // KST 수요일만
    const diffMin = (Date.parse(r.run_at) - now) / 60000;
    return diffMin >= WINDOW_MIN && diffMin <= WINDOW_MAX;
  });

  if (dryRun) {
    return json({
      ok: true,
      dry_run: true,
      window_min: WINDOW_MIN,
      window_max: WINDOW_MAX,
      candidates: (runs || []).map((r) => ({
        id: r.id,
        title: r.title,
        run_at: r.run_at,
        kst_hhmm: hhmmKst(r.run_at),
        is_rain_cancelled: r.is_rain_cancelled,
        reminder_sent_at: r.reminder_sent_at,
      })),
      eligible: eligible.map((r) => ({ id: r.id, title: r.title, run_at: r.run_at, kst_hhmm: hhmmKst(r.run_at) })),
    });
  }

  if (eligible.length === 0) {
    return json({ ok: true, checked: (runs || []).length, eligible: 0, results: [] });
  }

  // 수신 대상: 전체 알림 ON + 정기런 리마인더 ON
  const { data: prefs, error: prefError } = await admin
    .from("notification_preferences")
    .select("user_id")
    .eq("push_enabled", true)
    .eq("regular_run_reminders", true);
  if (prefError) return json({ ok: false, error: "preferences_query_failed", message: prefError.message }, 500);
  const userIds = (prefs || []).map((p) => p.user_id);

  const results = [];
  for (const run of eligible) {
    // 먼저 점유(claim): reminder_sent_at IS NULL 인 행만 갱신되므로 동시 실행에서도 1회만 발송
    const { data: claimed, error: claimError } = await admin
      .from("regular_runs")
      .update({ reminder_sent_at: new Date().toISOString() })
      .eq("id", run.id)
      .is("reminder_sent_at", null)
      .select("id");
    if (claimError || !claimed || claimed.length === 0) continue;

    const timeStr = hhmmKst(run.run_at);
    const location = String(run.location || "수자인 버스정류장");
    const km = Number(run.distance_km);
    const bodyBits = [`오늘 ${timeStr}`, location];
    if (Number.isFinite(km) && km > 0) bodyBits.push(`${Math.round(km * 10) / 10}km`);

    const fan = await sendPushToUsers(supabaseUrl, serviceKey, userIds, CATEGORY, {
      title: "수요일 정기런 1시간 전이에요",
      body: bodyBits.join(" · "),
      url: "./index.html?open=run",
      tag: `regular-run-reminder-${run.id}`,
    });

    // 호출 자체가 전부 실패(HTTP 오류 등)하면 다음 실행에서 재시도할 수 있게 점유를 되돌린다
    const allFailed = fan.attempted > 0 && fan.notified === 0 && fan.failed >= fan.attempted;
    if (allFailed) {
      await admin.from("regular_runs").update({ reminder_sent_at: null }).eq("id", run.id);
    }

    results.push({
      run_id: run.id,
      title: run.title,
      run_at: run.run_at,
      attempted: fan.attempted,
      notified: fan.notified,
      devices: fan.devices,
      skipped: fan.skipped,
      failed: fan.failed,
      reverted: allFailed,
    });
  }

  return json({ ok: true, checked: (runs || []).length, eligible: eligible.length, results });
});
