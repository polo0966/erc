// ERC — 가민 토큰 상태 점검 · 자동 갱신 (본인 전용, verify_jwt=true)
//  · 로그인한 Supabase 사용자의 JWT를 확인한 뒤
//  · 본인의 garmin_connections 만 확인하고, access token 만료가 5분 이내면 refresh_token으로 갱신한다.
//  · 응답에는 토큰 값을 절대 포함하지 않는다(상태·만료 시각만).
//  · 리프레시가 폐기/만료됐으면 status='reconnect_required' 로 기록하고 프런트가 재연동을 안내한다.
import { createClient } from "npm:@supabase/supabase-js@2";
import { refreshGarminConnection } from "../_shared/garmin-token.ts";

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

    // 본인 연결만 점검/갱신 (user.id 는 검증된 JWT의 sub)
    const r = await refreshGarminConnection(admin, user.id);

    return json({
      ok: r.ok,
      connected: r.connected,
      refreshed: r.refreshed,
      status: r.status,
      expires_at: r.expiresAt,
      reason: r.reason ?? null,
    }, r.ok ? 200 : (r.reason === "not_configured" ? 500 : 200));
  } catch (e) {
    console.error("garmin-token-refresh:", e instanceof Error ? e.message : String(e));
    return json({ error: "unexpected_error" }, 500);
  }
});
