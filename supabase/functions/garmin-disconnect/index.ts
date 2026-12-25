// Garmin Connect 연동 해제
// · 로그인한 Supabase 사용자의 JWT 확인
// · Garmin 규정상 해제 시 반드시 DELETE /wellness-api/rest/user/registration 호출(베스트 에포트)
//   → access token 만료가 임박했으면 자동 갱신 후 호출 (공통 모듈 _shared/garmin-token.ts)
// · garmin_connections 행 삭제 + profiles.garmin_connected=false
import { createClient } from "npm:@supabase/supabase-js@2";
import { deregisterGarminRemote } from "../_shared/garmin-token.ts";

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

    // Garmin 쪽 등록 해지 (실패해도 우리 쪽 연결은 해제한다)
    await deregisterGarminRemote(admin, user.id);

    const { error: delErr } = await admin.from("garmin_connections").delete().eq("user_id", user.id);
    if (delErr) {
      console.error("garmin_connections delete:", delErr.message);
      return json({ error: "delete_failed" }, 500);
    }
    await admin.from("profiles").update({ garmin_connected: false }).eq("id", user.id);
    // 경로 데이터(지도 배경 좌표 route_coords · 실루엣 route_polyline)는 가민 연결이 유지되는 동안에만 보관
    // — 연결 해제 시 이 사용자의 러닝에서 함께 지운다(기록·거리·시간은 유지).
    const { error: routeErr } = await admin.from("runs")
      .update({ route_coords: null, route_polyline: null })
      .eq("user_id", user.id);
    if (routeErr) console.error("garmin-disconnect runs route clear:", routeErr.message);
    return json({ ok: true });
  } catch (e) {
    console.error("garmin-disconnect:", e instanceof Error ? e.message : String(e));
    return json({ error: "unexpected_error" }, 500);
  }
});
