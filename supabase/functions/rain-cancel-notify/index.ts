// ERC — 우천 취소 시 참석(going) 크루원 전체 푸시 (verify_jwt = true)
//
//  · 호출자: 로그인한 크루장(owner) · 운영진(admin)만 가능 (profiles.role 검증 · 아니면 403)
//  · 요청: POST { run_id }  (이미 regular_runs.is_rain_cancelled = true 로 저장된 뒤 호출)
//  · 대상: 그 정기런에 status = 'going' 으로 응답한 크루원 전원
//          → 각자 notification_preferences.push_enabled = true && regular_run_reminders = true 인 사람에게만 실제 발송
//  · 응답: { ok, going(참석 인원), attempted, notified(발송된 인원), devices, skipped, failed }
import { createClient } from "npm:@supabase/supabase-js@2";
import { sendPushToUsers, hhmmKst } from "../_shared/push-fanout.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const CATEGORY = "regular_run_reminders";

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, error: "method_not_allowed" }, 405);

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    if (!token) return json({ ok: false, error: "not_authenticated" }, 401);

    const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
    const { data: userData, error: userErr } = await admin.auth.getUser(token);
    const user = userData ? userData.user : null;
    if (userErr || !user) return json({ ok: false, error: "not_authenticated" }, 401);

    // 크루장(owner) · 운영진(admin) 만 우천 취소 푸시를 보낼 수 있다
    const { data: profile, error: profErr } = await admin
      .from("profiles")
      .select("role")
      .eq("id", user.id)
      .maybeSingle();
    if (profErr) return json({ ok: false, error: "profile_query_failed", message: profErr.message }, 500);
    const role = profile ? profile.role : "";
    if (role !== "owner" && role !== "admin") return json({ ok: false, error: "forbidden" }, 403);

    let body = {};
    try {
      body = (await req.json()) || {};
    } catch (_e) {
      body = {};
    }
    const runId = String(body.run_id || "").trim();
    if (!runId) return json({ ok: false, error: "missing_run_id" }, 400);

    const { data: run, error: runErr } = await admin
      .from("regular_runs")
      .select("id,run_at,title,location,distance_km,is_rain_cancelled")
      .eq("id", runId)
      .maybeSingle();
    if (runErr) return json({ ok: false, error: "run_query_failed", message: runErr.message }, 500);
    if (!run) return json({ ok: false, error: "run_not_found" }, 404);
    if (!run.is_rain_cancelled) return json({ ok: false, error: "not_rain_cancelled" }, 409);

    // 참석(going) 응답자 전원
    const { data: rsvps, error: rsvpErr } = await admin
      .from("regular_run_rsvps")
      .select("user_id")
      .eq("run_id", runId)
      .eq("status", "going");
    if (rsvpErr) return json({ ok: false, error: "rsvp_query_failed", message: rsvpErr.message }, 500);
    const goingIds = Array.from(new Set((rsvps || []).map((r) => r.user_id).filter(Boolean)));

    const isLsd = /lsd/i.test(String(run.title || ""));
    const label = isLsd ? "모닝 LSD" : "정기런";
    const timeStr = hhmmKst(run.run_at);
    const location = String(run.location || "수자인 버스정류장");
    const title = `오늘 ${label} 우천 취소 안내`;
    const bodyText = `${timeStr} ${location} · 우천으로 오늘 ${label}은 취소됐어요`;

    if (goingIds.length === 0) {
      return json({ ok: true, run_id: runId, going: 0, attempted: 0, notified: 0, devices: 0, skipped: 0, failed: 0 });
    }

    const fan = await sendPushToUsers(supabaseUrl, serviceKey, goingIds, CATEGORY, {
      title,
      body: bodyText,
      url: "./index.html?open=run",
      tag: `rain-cancel-${run.id}`,
    });

    return json({
      ok: true,
      run_id: runId,
      title,
      body: bodyText,
      going: goingIds.length,
      attempted: fan.attempted,
      notified: fan.notified,
      devices: fan.devices,
      skipped: fan.skipped,
      failed: fan.failed,
    });
  } catch (e) {
    console.error("rain-cancel-notify:", e instanceof Error ? e.message : String(e));
    return json({ ok: false, error: "unexpected_error" }, 500);
  }
});
