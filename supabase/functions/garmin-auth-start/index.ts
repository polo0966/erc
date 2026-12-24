// Garmin Connect OAuth 2.0 + PKCE(S256) 시작점
// · 로그인한 Supabase 사용자의 JWT를 확인하고
// · state · code_verifier(S256 challenge)를 oauth_states에 저장한 뒤
// · Garmin 승인 URL(https://connect.garmin.com/oauth2Confirm)을 돌려준다.
// 환경변수(Edge Function Secrets): GARMIN_CONSUMER_KEY (Garmin Consumer Key / Client ID)
// 선택: GARMIN_REDIRECT_URI (기본값: https://<project>.supabase.co/functions/v1/garmin-auth-callback)
import { createClient } from "npm:@supabase/supabase-js@2";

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
    const clientId = Deno.env.get("GARMIN_CONSUMER_KEY");
    if (!clientId) return json({ error: "garmin_not_configured" }, 500);

    const authHeader = req.headers.get("Authorization") ?? "";
    const token = authHeader.replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "not_authenticated" }, 401);

    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
    const { data: userData, error: userErr } = await admin.auth.getUser(token);
    const user = userData?.user;
    if (userErr || !user) return json({ error: "not_authenticated" }, 401);

    const redirectUri = Deno.env.get("GARMIN_REDIRECT_URI") ??
      `${SUPABASE_URL}/functions/v1/garmin-auth-callback`;
    const body = await req.json().catch(() => ({}));
    const redirectAfter = typeof body?.redirect_after === "string"
      ? body.redirect_after.slice(0, 300)
      : null;

    // PKCE: code_verifier(43~128자, base64url 64자) + S256 code_challenge
    const state = b64url(crypto.getRandomValues(new Uint8Array(32)));
    const codeVerifier = b64url(crypto.getRandomValues(new Uint8Array(48)));
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(codeVerifier));
    const codeChallenge = b64url(new Uint8Array(digest));

    // 같은 사용자의 이전 미사용 state 정리 후 새 state 저장(15분 유효)
    await admin.from("oauth_states").delete().eq("user_id", user.id);
    const { error: insErr } = await admin.from("oauth_states").insert({
      state,
      user_id: user.id,
      code_verifier: codeVerifier,
      redirect_after: redirectAfter,
      expires_at: new Date(Date.now() + 15 * 60 * 1000).toISOString(),
    });
    if (insErr) {
      console.error("garmin-auth-start oauth_states insert:", insErr.message);
      return json({ error: "state_save_failed" }, 500);
    }

    const params = new URLSearchParams({
      response_type: "code",
      client_id: clientId,
      code_challenge: codeChallenge,
      code_challenge_method: "S256",
      redirect_uri: redirectUri,
      state,
    });
    return json({ url: `https://connect.garmin.com/oauth2Confirm?${params.toString()}` });
  } catch (e) {
    console.error("garmin-auth-start:", e instanceof Error ? e.message : String(e));
    return json({ error: "unexpected_error" }, 500);
  }
});
