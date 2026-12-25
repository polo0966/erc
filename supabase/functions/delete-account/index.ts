// ERC — 회원 탈퇴 (App Store 5.1.1(v) · verify_jwt=true)
//  · 요청자 JWT로 본인(user.id)만 검증한다. 다른 사람 계정은 절대 삭제할 수 없다.
//  · Garmin 연결이 있으면 Garmin 쪽 등록 해지(DELETE registration)를 베스트 에포트로 호출한다.
//  · Strava 연결이 있으면 Strava 쪽 앱 승인 해지(deauthorize)를 베스트 에포트로 호출한다.
//    (실패해도 탈퇴는 계속 진행)
//  · 본인 데이터를 순서대로 삭제한 뒤 마지막에 auth.users 에서 계정을 삭제한다.
//  · 성공 시 200 { deleted: true }
import { createClient } from "npm:@supabase/supabase-js@2";
import { deregisterGarminRemote } from "../_shared/garmin-token.ts";
import { deregisterStravaRemote } from "../_shared/strava-token.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

// 삭제 순서 — 앞의 데이터가 뒤의 데이터를 참조할 수 있으므로 이 순서를 지킨다.
const USER_TABLES = [
  "profile_contacts",
  "push_subscriptions",
  "native_push_tokens",
  "notification_preferences",
  "support_tickets",
  "garmin_connections",
  "strava_connections",
  "oauth_states",
  "runs",
  "regular_run_rsvps",
  "race_interests",
  "gears",
];

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  try {
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "not_authenticated" }, 401);

    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
    const { data: userData, error: userErr } = await admin.auth.getUser(token);
    const user = userData?.user;
    if (userErr || !user) return json({ error: "not_authenticated" }, 401);
    // 검증된 JWT의 본인 id만 사용한다 (요청 본문의 어떤 id도 신뢰하지 않는다)
    const userId = user.id;

    // 1) Garmin 등록 해지 (베스트 에포트 — 실패해도 탈퇴 계속)
    try {
      await deregisterGarminRemote(admin, userId);
    } catch (e) {
      console.error("delete-account garmin deregister skipped:", e instanceof Error ? e.message : String(e));
    }
    try {
      await deregisterStravaRemote(admin, userId);
    } catch (e) {
      console.error("delete-account strava deauthorize skipped:", e instanceof Error ? e.message : String(e));
    }

    // 1-1) 공지·댓글 정리 (author_id 기준 · profiles 삭제 cascade 보다 먼저)
    //      + 내 러닝 기록에 달린 다른 사람의 댓글도 함께 삭제해 고아 댓글을 남기지 않는다
    try {
      const { data: myRuns } = await admin.from("runs").select("id").eq("user_id", userId);
      const runIds = (myRuns ?? []).map((r: { id: string }) => r.id);
      if (runIds.length) {
        const { error } = await admin.from("comments").delete().eq("target_type", "run").in("target_id", runIds);
        if (error) console.error("delete-account comments(on runs) delete:", error.message);
      }
    } catch (e) {
      console.error("delete-account comments(on runs) skipped:", e instanceof Error ? e.message : String(e));
    }
    for (const table of ["comments", "announcements"]) {
      const { error } = await admin.from(table).delete().eq("author_id", userId);
      if (error) console.error(`delete-account ${table} delete:`, error.message);
    }

    // 2) 본인 데이터 순서대로 삭제
    for (const table of USER_TABLES) {
      const { error } = await admin.from(table).delete().eq("user_id", userId);
      if (error) {
        console.error(`delete-account ${table} delete:`, error.message);
        return json({ deleted: false, error: "data_delete_failed", table }, 500);
      }
    }
    const { error: profErr } = await admin.from("profiles").delete().eq("id", userId);
    if (profErr) {
      console.error("delete-account profiles delete:", profErr.message);
      return json({ deleted: false, error: "data_delete_failed", table: "profiles" }, 500);
    }

    // 3) 로그인 계정(auth.users) 삭제
    const { error: authErr } = await admin.auth.admin.deleteUser(userId);
    if (authErr) {
      console.error("delete-account auth deleteUser:", authErr.message);
      return json({ deleted: false, error: "auth_delete_failed" }, 500);
    }

    console.log("delete-account completed for user", userId.slice(0, 8) + "…");
    return json({ deleted: true });
  } catch (e) {
    console.error("delete-account:", e instanceof Error ? e.message : String(e));
    return json({ error: "unexpected_error" }, 500);
  }
});
