// Strava 연동 해제 (verify_jwt = true · 본인 전용)
// · 요청자 JWT로 본인(user.id)만 확인한다.
// · 저장된 access_token 으로 Strava 앱 승인 해지(deauthorize)를 베스트 에포트로 호출한 뒤
// · strava_connections 행을 삭제한다. (이미 올라온 러닝 기록은 그대로 남는다)
// · 성공 시 200 { ok: true, disconnected: true }
import { createClient } from "npm:@supabase/supabase-js@2";
import { deregisterStravaRemote } from "../_shared/strava-token.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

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
    const userId = user.id;

    // 1) Strava 쪽 앱 승인 해지 (베스트 에포트)
    await deregisterStravaRemote(admin, userId);

    // 2) 연결 행 삭제
    const { error } = await admin.from("strava_connections").delete().eq("user_id", userId);
    if (error) {
      console.error("strava-disconnect delete:", error.message);
      return json({ ok: false, error: "delete_failed" }, 500);
    }
    return json({ ok: true, disconnected: true });
  } catch (e) {
    console.error("strava-disconnect:", e instanceof Error ? e.message : String(e));
    return json({ error: "unexpected_error" }, 500);
  }
});
