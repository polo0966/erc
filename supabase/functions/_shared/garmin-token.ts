// ERC 에코러닝크루 — Garmin Connect OAuth 2.0 공통 모듈
//  · access token 만료 임박(5분 이내) 시 refresh_token으로 자동 갱신
//  · refresh token은 Garmin 스펙상 "갱신할 때마다 새로 발급(회전)"되므로 반드시 새 값을 저장한다.
//  · 갱신 실패(리프레시 만료/폐기 등) 시 garmin_connections.status = 'reconnect_required' 로 기록한다.
//  · 연동 해제/탈퇴 시 Garmin 규정상 DELETE /wellness-api/rest/user/registration 를 베스트 에포트로 호출한다.
// ※ 토큰·시크릿 값은 로그·응답에 절대 남기지 않는다.

// deno-lint-ignore no-explicit-any
type Admin = any;

export const GARMIN_TOKEN_ENDPOINTS = [
  Deno.env.get("GARMIN_TOKEN_URL") ?? "https://diauth.garmin.com/di-oauth2-service/oauth/token",
  "https://connectapi.garmin.com/di-oauth2-service/oauth/token",
];
export const GARMIN_REGISTRATION_URL = "https://apis.garmin.com/wellness-api/rest/user/registration";

/** 만료까지 이 시간 이하로 남으면 미리 갱신한다. */
export const REFRESH_THRESHOLD_MS = 5 * 60 * 1000;
/** 갱신 응답의 expires_in 에서 안전 여유를 뺀다(문서 권장: 600초 이상). */
const EXPIRES_SAFETY_SEC = 600;

export type GarminStatus = "active" | "reconnect_required" | "not_connected";

export interface GarminConnectionRow {
  user_id: string;
  garmin_user_id: string;
  access_token: string;
  refresh_token: string | null;
  expires_at: string | null;
  refresh_token_expires_at: string | null;
  scope: string | null;
  status: string | null;
  last_refresh_at: string | null;
}

export interface RefreshResult {
  ok: boolean;
  connected: boolean;
  refreshed: boolean;
  status: GarminStatus;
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

export function tokenNeedsRefresh(conn: Pick<GarminConnectionRow, "expires_at">, nowMs = Date.now()): boolean {
  const exp = toMs(conn.expires_at);
  if (exp === null) return false; // 만료 시각을 모르면 건드리지 않는다
  return exp - nowMs <= REFRESH_THRESHOLD_MS;
}

async function loadConnection(admin: Admin, userId: string): Promise<GarminConnectionRow | null> {
  const { data, error } = await admin.from("garmin_connections")
    .select("user_id,garmin_user_id,access_token,refresh_token,expires_at,refresh_token_expires_at,scope,status,last_refresh_at")
    .eq("user_id", userId).maybeSingle();
  if (error) {
    console.error("garmin-token load connection:", error.message);
    return null;
  }
  return (data ?? null) as GarminConnectionRow | null;
}

async function markReconnectRequired(admin: Admin, userId: string, errorCode: string) {
  const { error } = await admin.from("garmin_connections")
    .update({ status: "reconnect_required", last_refresh_error: errorCode.slice(0, 80) })
    .eq("user_id", userId);
  if (error) console.error("garmin-token mark reconnect_required:", error.message);
}

async function recordTransientError(admin: Admin, userId: string, errorCode: string) {
  const { error } = await admin.from("garmin_connections")
    .update({ last_refresh_error: errorCode.slice(0, 80) })
    .eq("user_id", userId);
  if (error) console.error("garmin-token record error:", error.message);
}

function isFatalTokenError(status: number, body: string): boolean {
  if (status === 400 || status === 401 || status === 403) return true;
  return /invalid_grant|invalid_token|invalid_client|unauthorized|expired/i.test(body);
}

/**
 * 가민 연결을 확인하고, access token 만료가 임박했으면 refresh_token으로 갱신한다.
 * 연결이 없으면 status='not_connected' 를 돌려준다(오류 아님).
 */
export async function refreshGarminConnection(
  admin: Admin,
  userId: string,
  opts: { force?: boolean } = {},
): Promise<RefreshResult> {
  const conn = await loadConnection(admin, userId);
  if (!conn) {
    return { ok: true, connected: false, refreshed: false, status: "not_connected", expiresAt: null };
  }

  const status: GarminStatus = conn.status === "reconnect_required" ? "reconnect_required" : "active";

  if (status === "reconnect_required") {
    return { ok: true, connected: true, refreshed: false, status, expiresAt: conn.expires_at, reason: "reconnect_required" };
  }

  const nowMs = Date.now();
  if (!opts.force && !tokenNeedsRefresh(conn, nowMs)) {
    return { ok: true, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, accessToken: conn.access_token };
  }

  // 리프레시 토큰 자체가 없거나 만료된 경우 → 재연동 필요
  if (!conn.refresh_token) {
    await markReconnectRequired(admin, userId, "missing_refresh_token");
    return { ok: false, connected: true, refreshed: false, status: "reconnect_required", expiresAt: conn.expires_at, reason: "missing_refresh_token" };
  }
  const refreshExp = toMs(conn.refresh_token_expires_at);
  if (refreshExp !== null && refreshExp <= nowMs) {
    await markReconnectRequired(admin, userId, "refresh_token_expired");
    return { ok: false, connected: true, refreshed: false, status: "reconnect_required", expiresAt: conn.expires_at, reason: "refresh_token_expired" };
  }

  const clientId = Deno.env.get("GARMIN_CONSUMER_KEY");
  const clientSecret = Deno.env.get("GARMIN_CONSUMER_SECRET");
  if (!clientId || !clientSecret) {
    return { ok: false, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, reason: "not_configured" };
  }

  const form = new URLSearchParams({
    grant_type: "refresh_token",
    client_id: clientId,
    client_secret: clientSecret,
    refresh_token: conn.refresh_token,
  });

  let tokens: Record<string, unknown> | null = null;
  let fatal = false;
  let lastCode = "network";

  for (const endpoint of GARMIN_TOKEN_ENDPOINTS) {
    try {
      const res = await fetch(endpoint, {
        method: "POST",
        headers: { "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json" },
        body: form.toString(),
      });
      if (res.ok) {
        tokens = await res.json();
        break;
      }
      const text = (await res.text()).slice(0, 300);
      // 본문에 토큰이 들어오지 않지만, 혹시 모를 노출을 막기 위해 길이만 제한해 기록
      console.error(`garmin token refresh ${endpoint} -> ${res.status}`);
      lastCode = `http_${res.status}`;
      if (isFatalTokenError(res.status, text)) {
        fatal = true;
        break; // 같은 자격증명으로 다른 호스트를 다시 시도해도 결과가 같다
      }
    } catch (e) {
      console.error(`garmin token refresh ${endpoint} failed:`, e instanceof Error ? e.message : String(e));
      lastCode = "network";
    }
  }

  if (!tokens || typeof tokens.access_token !== "string") {
    if (fatal) {
      await markReconnectRequired(admin, userId, lastCode);
      return { ok: false, connected: true, refreshed: false, status: "reconnect_required", expiresAt: conn.expires_at, reason: "reconnect_required" };
    }
    // 일시적 오류: 토큰이 아직 살아 있으면 그대로 쓸 수 있게 반환한다.
    await recordTransientError(admin, userId, lastCode);
    const stillValid = (toMs(conn.expires_at) ?? 0) > nowMs;
    return {
      ok: false,
      connected: true,
      refreshed: false,
      status: "active",
      expiresAt: conn.expires_at,
      accessToken: stillValid ? conn.access_token : undefined,
      reason: lastCode,
    };
  }

  // 성공: 회전된 refresh_token 포함해 저장
  const ts = Date.now();
  const expiresIn = Number(tokens.expires_in ?? 0);
  const refreshExpiresIn = Number(tokens.refresh_token_expires_in ?? 0);
  const newAccessToken = tokens.access_token;
  const newRefreshToken = typeof tokens.refresh_token === "string" && tokens.refresh_token.length > 0
    ? tokens.refresh_token
    : conn.refresh_token;
  const newExpiresAt = expiresIn > 0
    ? new Date(ts + Math.max(expiresIn - EXPIRES_SAFETY_SEC, 60) * 1000).toISOString()
    : conn.expires_at;
  const newRefreshExpiresAt = refreshExpiresIn > 0
    ? new Date(ts + refreshExpiresIn * 1000).toISOString()
    : conn.refresh_token_expires_at;

  const { error: upErr } = await admin.from("garmin_connections").update({
    access_token: newAccessToken,
    refresh_token: newRefreshToken,
    expires_at: newExpiresAt,
    refresh_token_expires_at: newRefreshExpiresAt,
    scope: typeof tokens.scope === "string" ? tokens.scope : conn.scope,
    status: "active",
    last_refresh_at: new Date(ts).toISOString(),
    last_refresh_error: null,
  }).eq("user_id", userId);

  if (upErr) {
    console.error("garmin-token save refreshed tokens:", upErr.message);
    return { ok: false, connected: true, refreshed: false, status: "active", expiresAt: conn.expires_at, reason: "save_failed" };
  }

  return { ok: true, connected: true, refreshed: true, status: "active", expiresAt: newExpiresAt, accessToken: newAccessToken };
}

/**
 * API 호출 직전에 쓸 수 있는 유효한 access token을 돌려준다(필요 시 자동 갱신).
 * 실패하면 null.
 */
export async function getFreshGarminAccessToken(admin: Admin, userId: string): Promise<string | null> {
  const r = await refreshGarminConnection(admin, userId);
  if (r.connected && r.accessToken) return r.accessToken;
  return null;
}

/**
 * Garmin 쪽 앱 등록 해지(DELETE registration) 베스트 에포트.
 * 실패해도 예외를 던지지 않는다. 반환값은 성공 여부.
 */
export async function deregisterGarminRemote(admin: Admin, userId: string): Promise<boolean> {
  try {
    const token = await getFreshGarminAccessToken(admin, userId);
    if (!token) return false;
    const res = await fetch(GARMIN_REGISTRATION_URL, {
      method: "DELETE",
      headers: { Authorization: `Bearer ${token}` },
    });
    if (!res.ok && res.status !== 404) {
      console.error("garmin deregister status:", res.status);
      return false;
    }
    return true;
  } catch (e) {
    console.error("garmin deregister failed:", e instanceof Error ? e.message : String(e));
    return false;
  }
}
