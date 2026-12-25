// ERC — 크루 공지 등록 시 전 크루원 푸시 (verify_jwt = true)
//
//  · 호출자: 로그인한 크루장(owner) · 운영진(admin)만 가능 (profiles.role 검증 · 아니면 403)
//  · 요청: POST { announcement_id }  — 공지 저장 직후, '푸시 알림 보내기' 를 체크했을 때만 호출
//  · 대상: 전체 알림 ON + 크루 공지/댓글(crew_social) ON 인 크루원 전원
//  · 문구: "[공지] <제목>" / 본문 첫 120자 (한 줄)
//  · 응답: { ok, announcement_id, recipients, attempted, notified, devices, skipped, failed }
import { createClient } from "npm:@supabase/supabase-js@2";
import { sendPushToUsers, truncateText } from "../_shared/push-fanout.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const CATEGORY = "crew_social";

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
    const announcementId = String(body.announcement_id || "").trim();
    if (!announcementId) return json({ ok: false, error: "missing_announcement_id" }, 400);
    const dryRun = body.dry_run === true;

    const { data: ann, error: annErr } = await admin
      .from("announcements")
      .select("id,author_id,title,body,pinned,created_at")
      .eq("id", announcementId)
      .maybeSingle();
    if (annErr) return json({ ok: false, error: "announcement_query_failed", message: annErr.message }, 500);
    if (!ann) return json({ ok: false, error: "announcement_not_found" }, 404);

    // 수신 대상: 전체 알림 ON + 크루 공지/댓글(crew_social) ON
    const { data: prefs, error: prefErr } = await admin
      .from("notification_preferences")
      .select("user_id")
      .eq("push_enabled", true)
      .eq("crew_social", true);
    if (prefErr) return json({ ok: false, error: "preferences_query_failed", message: prefErr.message }, 500);
    const userIds = (prefs || []).map((p) => p.user_id);

    const title = `[공지] ${truncateText(ann.title, 60)}`;
    const bodyText = truncateText(ann.body, 120);

    if (dryRun) {
      return json({
        ok: true,
        dry_run: true,
        announcement_id: ann.id,
        title,
        body: bodyText,
        recipients: userIds.length,
      });
    }

    const fan = await sendPushToUsers(supabaseUrl, serviceKey, userIds, CATEGORY, {
      title,
      body: bodyText,
      url: "./index.html?open=notice",
      tag: `announcement-${ann.id}`,
    });

    return json({
      ok: true,
      announcement_id: ann.id,
      title,
      body: bodyText,
      recipients: userIds.length,
      attempted: fan.attempted,
      notified: fan.notified,
      devices: fan.devices,
      skipped: fan.skipped,
      failed: fan.failed,
    });
  } catch (e) {
    console.error("announcement-notify:", e instanceof Error ? e.message : String(e));
    return json({ ok: false, error: "unexpected_error" }, 500);
  }
});
