// Strava OAuth 2.0 시작점 (verify_jwt = true)
// · 로그인한 Supabase 사용자의 JWT를 확인하고
// · state 를 oauth_states 에 저장(15분 유효 · 1회용)한 뒤
// · Strava 승인 URL(https://www.strava.com/oauth/authorize)을 돌려준다.
// 시크릿: STRAVA_CLIENT_ID, STRAVA_CLIENT_SECRET
// 선택  : STRAVA_REDIRECT_URI (기본값: https://<project>.supabase.co/functions/v1/strava-auth-callback)
// · 시크릿이 없으면 503 { error: "strava_not_configured" } 로 안전 응답한다.
import { createClient } from "npm:@supabase/supabase-js@2";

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

function b64url(bytes: Uint8Array) {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  try {
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

    const authHeader = req.headers.get("Authorization") ?? "";
    const token = authHeader.replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "not_authenticated" }, 401);

    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
    const { data: userData, error: userErr } = await admin.auth.getUser(token);
    const user = userData?.user;
    if (userErr || !user) return json({ error: "not_authenticated" }, 401);

    const clientId = Deno.env.get("STRAVA_CLIENT_ID");
    const clientSecret = Deno.env.get("STRAVA_CLIENT_SECRET");
    if (!clientId || !clientSecret) return json({ error: "strava_not_configured" }, 503);

    const redirectUri = Deno.env.get("STRAVA_REDIRECT_URI") ??
      `${SUPABASE_URL}/functions/v1/strava-auth-callback`;
    const body = await req.json().catch(() => ({}));
    const redirectAfter = typeof body?.redirect_after === "string"
      ? body.redirect_after.slice(0, 300)
      : null;

    // 같은 사용자의 이전 Strava 미사용 state 정리 후 새 state 저장(15분 유효)
    const state = "strava_" + b64url(crypto.getRandomValues(new Uint8Array(24)));
    await admin.from("oauth_states").delete().eq("user_id", user.id).like("state", "strava_%");
    const { error: insErr } = await admin.from("oauth_states").insert({
      state,
      user_id: user.id,
      code_verifier: "", // Strava 는 PKCE 미사용 (NOT NULL 컬럼 호환용 빈 값)
      redirect_after: redirectAfter,
      expires_at: new Date(Date.now() + 15 * 60 * 1000).toISOString(),
    });
    if (insErr) {
      console.error("strava-auth-start oauth_states insert:", insErr.message);
      return json({ error: "state_save_failed" }, 500);
    }

    const params = new URLSearchParams({
      client_id: clientId,
      response_type: "code",
      redirect_uri: redirectUri,
      approval_prompt: "auto",
      scope: "read,activity:read_all",
      state,
    });
    return json({ url: `https://www.strava.com/oauth/authorize?${params.toString()}` });
  } catch (e) {
    console.error("strava-auth-start:", e instanceof Error ? e.message : String(e));
    return json({ error: "unexpected_error" }, 500);
  }
});
