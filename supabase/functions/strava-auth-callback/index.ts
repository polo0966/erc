// Strava OAuth 2.0 콜백 (verify_jwt = false)
// · Strava 승인 후 redirect(?code=&state=&scope=)를 받아
// · oauth_states에서 state 검증(1회용) → 토큰 교환 → athlete.id 조회 → strava_connections 저장
// · 마지막에 ERC 웹앱(https://polo0966.github.io/erc/?strava=connected)으로 되돌린다.
// 환경변수(Edge Function Secrets): STRAVA_CLIENT_ID, STRAVA_CLIENT_SECRET
// 선택: STRAVA_REDIRECT_URI, ERC_SITE_URL
// ※ 토큰 값은 로그·응답에 절대 남기지 않는다.
import { createClient } from "npm:@supabase/supabase-js@2";
import { STRAVA_TOKEN_URL } from "../_shared/strava-token.ts";

const DEFAULT_SITE = "https://polo0966.github.io/erc/";

function resolveSite(stored: string | null): string {
  const fallback = Deno.env.get("ERC_SITE_URL") ?? DEFAULT_SITE;
  if (!stored) return fallback;
  try {
    const u = new URL(stored);
    if (u.protocol === "https:" && (u.hostname === "polo0966.github.io" || u.hostname === "localhost" || u.hostname === "127.0.0.1")) {
      if (u.pathname.startsWith("/erc/")) return u.origin + "/erc/";
    }
  } catch (_e) { /* ignore */ }
  return fallback;
}

function redirectTo(site: string, query: string) {
  return new Response(null, { status: 302, headers: { Location: `${site}?${query}`, "Cache-Control": "no-store" } });
}

Deno.serve(async (req) => {
  let site = Deno.env.get("ERC_SITE_URL") ?? DEFAULT_SITE;
  try {
    const url = new URL(req.url);
    const code = url.searchParams.get("code") ?? "";
    const state = url.searchParams.get("state") ?? "";
    const scope = url.searchParams.get("scope") ?? "";
    const oauthError = url.searchParams.get("error");
    if (oauthError) {
      console.error("strava-auth-callback oauth error:", oauthError.slice(0, 80));
      return redirectTo(site, "strava=error&reason=denied");
    }
    if (!code || !state) return redirectTo(site, "strava=error&reason=missing_code");

    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const clientId = Deno.env.get("STRAVA_CLIENT_ID");
    const clientSecret = Deno.env.get("STRAVA_CLIENT_SECRET");
    if (!clientId || !clientSecret) return redirectTo(site, "strava=error&reason=not_configured");

    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });

    // 1) state 검증 (Strava state 만 · 1회용 — 바로 삭제)
    const { data: st, error: stErr } = await admin.from("oauth_states")
      .select("state,user_id,expires_at,redirect_after")
      .eq("state", state).like("state", "strava_%").maybeSingle();
    if (stErr) {
      console.error("strava-auth-callback state select:", stErr.message);
      return redirectTo(site, "strava=error&reason=state");
    }
    if (!st) return redirectTo(site, "strava=error&reason=state");
    await admin.from("oauth_states").delete().eq("state", state);
    if (new Date(st.expires_at).getTime() < Date.now()) return redirectTo(site, "strava=error&reason=expired");
    site = resolveSite(st.redirect_after);

    // 2) authorization code → access/refresh token 교환
    const form = new URLSearchParams({
      client_id: clientId,
      client_secret: clientSecret,
      code,
      grant_type: "authorization_code",
    });
    const tokenRes = await fetch(STRAVA_TOKEN_URL, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json" },
      body: form.toString(),
    });
    if (!tokenRes.ok) {
      const text = (await tokenRes.text()).slice(0, 200);
      console.error("strava token exchange status:", tokenRes.status, text.replace(/[\r\n]/g, " "));
      return redirectTo(site, "strava=error&reason=token");
    }
    const tokens = await tokenRes.json() as Record<string, unknown>;
    const accessToken = typeof tokens.access_token === "string" ? tokens.access_token : "";
    const refreshToken = typeof tokens.refresh_token === "string" ? tokens.refresh_token : "";
    const athlete = (tokens.athlete && typeof tokens.athlete === "object") ? tokens.athlete as Record<string, unknown> : {};
    const athleteId = Number(athlete.id ?? 0);
    const expiresAt = Number(tokens.expires_at ?? 0);
    if (!accessToken || !refreshToken || !(athleteId > 0)) {
      console.error("strava token exchange incomplete fields");
      return redirectTo(site, "strava=error&reason=token");
    }
    const expiresIso = Number.isFinite(expiresAt) && expiresAt > 0
      ? new Date(expiresAt * 1000).toISOString()
      : new Date(Date.now() + Math.max(Number(tokens.expires_in ?? 0) - 600, 60) * 1000).toISOString();
    const grantedScope = scope || (typeof tokens.scope === "string" ? tokens.scope : null);

    // 3) 연결 정보 저장 (user_id PK · athlete_id unique)
    const { error: upErr } = await admin.from("strava_connections").upsert({
      user_id: st.user_id,
      athlete_id: athleteId,
      access_token: accessToken,
      refresh_token: refreshToken,
      expires_at: expiresIso,
      scope: grantedScope,
      status: "active",
      connected_at: new Date().toISOString(),
      last_synced_at: null,
      last_refresh_at: null,
      last_refresh_error: null,
    }, { onConflict: "user_id" });
    if (upErr) {
      console.error("strava connection upsert:", upErr.message);
      return redirectTo(site, "strava=error&reason=save");
    }

    return redirectTo(site, "strava=connected");
  } catch (e) {
    console.error("strava-auth-callback:", e instanceof Error ? e.message : String(e));
    return redirectTo(site, "strava=error&reason=unexpected");
  }
});
