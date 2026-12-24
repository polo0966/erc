// Garmin Connect OAuth 2.0 + PKCE 콜백
// · Garmin 승인 후 redirect(?code=&state=)를 받아
// · oauth_states에서 code_verifier를 꺼내 토큰 교환 → user id 조회 → garmin_connections 저장
// · 마지막에 ERC 웹앱(https://polo0966.github.io/erc/?garmin=connected)으로 되돌린다.
// 환경변수(Edge Function Secrets): GARMIN_CONSUMER_KEY, GARMIN_CONSUMER_SECRET
// 선택: GARMIN_REDIRECT_URI, ERC_SITE_URL, GARMIN_TOKEN_URL
// ※ 토큰 값은 로그·응답에 절대 남기지 않는다.
import { createClient } from "npm:@supabase/supabase-js@2";

const DEFAULT_SITE = "https://polo0966.github.io/erc/";
const TOKEN_ENDPOINTS = [
  Deno.env.get("GARMIN_TOKEN_URL") ?? "https://diauth.garmin.com/di-oauth2-service/oauth/token",
  "https://connectapi.garmin.com/di-oauth2-service/oauth/token",
];
const USER_ID_URL = "https://apis.garmin.com/wellness-api/rest/user/id";

function redirectTo(site: string, query: string) {
  return new Response(null, { status: 302, headers: { Location: `${site}?${query}`, "Cache-Control": "no-store" } });
}

Deno.serve(async (req) => {
  const site = Deno.env.get("ERC_SITE_URL") ?? DEFAULT_SITE;
  try {
    const url = new URL(req.url);
    const code = url.searchParams.get("code") ?? "";
    const state = url.searchParams.get("state") ?? "";
    const oauthError = url.searchParams.get("error");
    if (oauthError) {
      console.error("garmin-auth-callback oauth error:", oauthError.slice(0, 80));
      return redirectTo(site, "garmin=error&reason=denied");
    }
    if (!code || !state) return redirectTo(site, "garmin=error&reason=missing_code");

    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const clientId = Deno.env.get("GARMIN_CONSUMER_KEY");
    const clientSecret = Deno.env.get("GARMIN_CONSUMER_SECRET");
    if (!clientId || !clientSecret) return redirectTo(site, "garmin=error&reason=not_configured");
    const redirectUri = Deno.env.get("GARMIN_REDIRECT_URI") ??
      `${SUPABASE_URL}/functions/v1/garmin-auth-callback`;

    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });

    // 1) state 검증 + code_verifier 조회 (1회용 — 바로 삭제)
    const { data: st, error: stErr } = await admin.from("oauth_states")
      .select("state,user_id,code_verifier,expires_at,redirect_after")
      .eq("state", state).maybeSingle();
    if (stErr) {
      console.error("garmin-auth-callback state select:", stErr.message);
      return redirectTo(site, "garmin=error&reason=state");
    }
    if (!st) return redirectTo(site, "garmin=error&reason=state");
    await admin.from("oauth_states").delete().eq("state", state);
    if (new Date(st.expires_at).getTime() < Date.now()) return redirectTo(site, "garmin=error&reason=expired");

    // 2) authorization code → access/refresh token 교환 (공식 스펙: diauth.garmin.com 우선, 구 호스트 폴백)
    const form = new URLSearchParams({
      grant_type: "authorization_code",
      client_id: clientId,
      client_secret: clientSecret,
      code,
      code_verifier: st.code_verifier,
      redirect_uri: redirectUri,
    });
    let tokens: Record<string, unknown> | null = null;
    for (const endpoint of TOKEN_ENDPOINTS) {
      try {
        const res = await fetch(endpoint, {
          method: "POST",
          headers: { "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json" },
          body: form.toString(),
        });
        if (res.ok) {
          tokens = await res.json();
          break;
        }
        const text = (await res.text()).slice(0, 300);
        console.error(`garmin token exchange ${endpoint} -> ${res.status}: ${text}`);
      } catch (e) {
        console.error(`garmin token exchange ${endpoint} failed:`, e instanceof Error ? e.message : String(e));
      }
    }
    if (!tokens || typeof tokens.access_token !== "string") return redirectTo(site, "garmin=error&reason=token");

    // 3) Garmin API User ID 조회 (푸시 알림 매칭 키)
    let garminUserId = "";
    try {
      const idRes = await fetch(USER_ID_URL, {
        headers: { Authorization: `Bearer ${tokens.access_token}`, Accept: "application/json" },
      });
      if (idRes.ok) {
        const idJson = await idRes.json();
        garminUserId = String(idJson?.userId ?? "");
      } else {
        console.error("garmin user/id status:", idRes.status);
      }
    } catch (e) {
      console.error("garmin user/id fetch failed:", e instanceof Error ? e.message : String(e));
    }
    if (!garminUserId) return redirectTo(site, "garmin=error&reason=user_id");

    // 4) 연결 정보 저장 (user_id PK, garmin_user_id unique)
    const now = Date.now();
    const expiresIn = Number(tokens.expires_in ?? 0);
    const refreshExpiresIn = Number(tokens.refresh_token_expires_in ?? 0);
    const { error: upErr } = await admin.from("garmin_connections").upsert({
      user_id: st.user_id,
      garmin_user_id: garminUserId,
      access_token: tokens.access_token,
      refresh_token: typeof tokens.refresh_token === "string" ? tokens.refresh_token : null,
      expires_at: expiresIn > 0 ? new Date(now + Math.max(expiresIn - 600, 60) * 1000).toISOString() : null,
      refresh_token_expires_at: refreshExpiresIn > 0 ? new Date(now + refreshExpiresIn * 1000).toISOString() : null,
      scope: typeof tokens.scope === "string" ? tokens.scope : null,
      connected_at: new Date(now).toISOString(),
      last_synced_at: null,
      // 재연동 시 갱신 상태 초기화 (2026-12-25 추가)
      status: "active",
      last_refresh_at: null,
      last_refresh_error: null,
    }, { onConflict: "user_id" });
    if (upErr) {
      console.error("garmin connection upsert:", upErr.message);
      return redirectTo(site, "garmin=error&reason=save");
    }

    // 5) 프로필 플래그 갱신 (UI 표시용)
    await admin.from("profiles").update({ garmin_connected: true }).eq("id", st.user_id);

    return redirectTo(site, "garmin=connected");
  } catch (e) {
    console.error("garmin-auth-callback:", e instanceof Error ? e.message : String(e));
    return redirectTo(site, "garmin=error&reason=unexpected");
  }
});
