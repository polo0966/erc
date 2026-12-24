// ERC 에코러닝크루 — Strava OAuth 2.0 공통 모듈
//  · access token 만료 임박(5분 이내) 시 refresh_token으로 자동 갱신
//  · Strava 는 refresh 시 refresh_token 을 회전(새 값 발급)하지 않는 경우가 대부분이지만
//    응답에 새 refresh_token 이 오면 반드시 그 값으로 저장한다.
//  · 갱신 실패(권한 취소/폐기 등) 시 strava_connections.status = 'reconnect_required' 로 기록한다.
//  · 연동 해제/탈퇴 시 Strava 규정상 POST /oauth/deauthorize 를 베스트 에포트로 호출한다.
// ※ 토큰·시크릿 값은 로그·응답에 절대 남기지 않는다.

// deno-lint-ignore no-explicit-any
type Admin = any;

export const STRAVA_TOKEN_URL = "https://www.strava.com/oauth/token";
export const STRAVA_API_BASE = "https://www.strava.com/api/v3";
export const STRAVA_DEAUTHORIZE_URL = "https://www.strava.com/oauth/deauthorize";
/** 만료까지 이 시간 이하로 남으면 미리 갱신한다. */
export const STRAVA_REFRESH_THRESHOLD_MS = 5 * 60 * 1000;

export type StravaStatus = "active" | "reconnect_required" | "not_connected";

export interface StravaConnectionRow {
  user_id: string;
  athlete_id: number;
  access_token: string;
  refresh_token: string;
  expires_at: string;
  scope: string | null;
  status: string | null;
}

export interface StravaTokenResult {
  ok: boolean;
  connected: boolean;
  refreshed: boolean;
  status: StravaStatus;
  expiresAt: string | null;
  /** 내부(서버 간) 사용 전용 — HTTP 응답에 절대 포함하지 말 것. */
  accessToken?: string;
  reason?: string;
}

function toMs(iso: string | null | undefined): number | null {
  if (!iso) return null;
  const t = new Date(iso).getTime();
  return Number.isFinite(t) ? t : null;
}

export function stravaTokenNeedsRefresh(conn: Pick<StravaConnectionRow, "expires_at">, nowMs = Date.now()): boolean {
  const exp = toMs(conn.expires_at);
  if (exp === null) return true;
  return exp - nowMs <= STRAVA_REFRESH_THRESHOLD_MS;
}

export async function loadStravaConnection(admin: Admin, userId: string): Promise<StravaConnectionRow | null> {
  const { data, error } = await admin.from("strava_connections")
    .select("user_id,athlete_id,access_token,refresh_token,expires_at,scope,status")
    .eq("user_id", userId).maybeSingle();
  if (error) {
    console.error("strava-token load connection:", error.message);
    return null;
  }
  return (data ?? null) as StravaConnectionRow | null;
}

export async function loadStravaConnectionByAthlete(admin: Admin, athleteId: number): Promise<StravaConnectionRow | null> {
  const { data, error } = await admin.from("strava_connections")
    .select("user_id,athlete_id,access_token,refresh_token,expires_at,scope,status")
    .eq("athlete_id", athleteId).maybeSingle();
  if (error) {
    console.error("strava-token load by athlete:", error.message);
    return null;
  }
  return (data ?? null) as StravaConnectionRow | null;
}

async function markReconnectRequired(admin: Admin, userId: string, errorCode: string) {
  const { error } = await admin.from("strava_connections")
    .update({ status: "reconnect_required", last_refresh_error: errorCode.slice(0, 80) })
    .eq("user_id", userId);
  if (error) console.error("strava-token mark reconnect_required:", error.message);
}

/**
 * Strava 연결을 확인하고, access token 만료가 임박했으면 refresh_token으로 갱신한다.
 * 연결이 없으면 status='not_connected' 를 돌려준다(오류 아님).
 */
export async function refreshStravaConnection(
  admin: Admin,
  conn: StravaConnectionRow,
  opts: { force?: boolean } = {},
): Promise<StravaTokenResult> {
  const status: StravaStatus = conn.status === "reconnect_required" ? "reconnect_required" : "active";
  if (status === "reconnect_required") {
    return { ok: true, connected: true, refreshed: false, status, expiresAt: conn.expires_at, reason: "reconnect_required" };
  }
  const nowMs = Date.now();
  if (!opts.force && !stravaTokenNeedsRefresh(conn, nowMs)) {
    return { ok: true, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, accessToken: conn.access_token };
  }

  const clientId = Deno.env.get("STRAVA_CLIENT_ID");
  const clientSecret = Deno.env.get("STRAVA_CLIENT_SECRET");
  if (!clientId || !clientSecret) {
    return { ok: false, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, reason: "not_configured" };
  }
  if (!conn.refresh_token) {
    await markReconnectRequired(admin, conn.user_id, "missing_refresh_token");
    return { ok: false, connected: true, refreshed: false, status: "reconnect_required", expiresAt: conn.expires_at, reason: "missing_refresh_token" };
  }

  try {
    const form = new URLSearchParams({
      client_id: clientId,
      client_secret: clientSecret,
      grant_type: "refresh_token",
      refresh_token: conn.refresh_token,
    });
    const res = await fetch(STRAVA_TOKEN_URL, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json" },
      body: form.toString(),
    });
    const bodyText = await res.text();
    if (!res.ok) {
      const fatal = res.status === 400 || res.status === 401 || res.status === 403 ||
        /invalid_grant|invalid_token|invalid_client|unauthorized|revoked/i.test(bodyText);
      if (fatal) {
        await markReconnectRequired(admin, conn.user_id, `refresh_${res.status}`);
        return { ok: false, connected: true, refreshed: false, status: "reconnect_required", expiresAt: conn.expires_at, reason: `refresh_${res.status}` };
      }
      await admin.from("strava_connections").update({ last_refresh_error: `refresh_${res.status}` }).eq("user_id", conn.user_id);
      return { ok: false, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, reason: `refresh_${res.status}` };
    }
    const tokens = JSON.parse(bodyText) as Record<string, unknown>;
    const accessToken = typeof tokens.access_token === "string" ? tokens.access_token : "";
    if (!accessToken) {
      return { ok: false, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, reason: "bad_refresh_response" };
    }
    const expiresAtEpoch = Number(tokens.expires_at);
    const expiresAtIso = Number.isFinite(expiresAtEpoch) && expiresAtEpoch > 0
      ? new Date(expiresAtEpoch * 1000).toISOString()
      : new Date(nowMs + Math.max(Number(tokens.expires_in ?? 0) - 600, 60) * 1000).toISOString();
    const nextRefresh = typeof tokens.refresh_token === "string" && tokens.refresh_token
      ? tokens.refresh_token
      : conn.refresh_token;
    const { error } = await admin.from("strava_connections").update({
      access_token: accessToken,
      refresh_token: nextRefresh,
      expires_at: expiresAtIso,
      last_refresh_at: new Date(nowMs).toISOString(),
      last_refresh_error: null,
      status: "active",
    }).eq("user_id", conn.user_id);
    if (error) {
      console.error("strava-token save refreshed:", error.message);
      return { ok: false, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, reason: "save_failed" };
    }
    return { ok: true, connected: true, refreshed: true, status: "active", expiresAt: expiresAtIso, accessToken };
  } catch (e) {
    console.error("strava-token refresh failed:", e instanceof Error ? e.message : String(e));
    return { ok: false, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, reason: "network" };
  }
}

/** 연동 해제/탈퇴 시 Strava 앱 승인 해지 (베스트 에포트 — 실패해도 계속 진행). */
export async function deregisterStravaRemote(admin: Admin, userId: string): Promise<void> {
  try {
    const conn = await loadStravaConnection(admin, userId);
    if (!conn?.access_token) return;
    const form = new URLSearchParams({ access_token: conn.access_token });
    const res = await fetch(STRAVA_DEAUTHORIZE_URL, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json" },
      body: form.toString(),
      signal: AbortSignal.timeout(6000),
    });
    if (!res.ok) console.error("strava deauthorize status:", res.status);
  } catch (e) {
    console.error("strava deauthorize failed:", e instanceof Error ? e.message : String(e));
  }
}
