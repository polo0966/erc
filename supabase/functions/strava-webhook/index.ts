// Strava Webhook (verify_jwt = false)
// · GET  : Strava 구독 검증 (hub.mode=subscribe → hub.challenge 반환, hub.verify_token 검증)
// · POST : activity create 이벤트를 받아
//          owner_id(athlete_id) → strava_connections 매칭 → 활동 상세 조회
//          → 러닝 종목(Run / TrailRun / VirtualRun)만 runs 에 멱등 upsert
//            (source='strava', external_id='strava:<activity_id>')
//          → 신규 반영이면 send-push 로 알림(베스트 에포트)
//          delete 이벤트는 해당 러닝 기록 삭제, update 는 무시.
// 환경변수(Edge Function Secrets): STRAVA_CLIENT_ID, STRAVA_CLIENT_SECRET, STRAVA_VERIFY_TOKEN
// · 시크릿이 없으면 검증 GET 에 503 { error: "strava_not_configured" } 로 안전 응답한다.
import { createClient } from "npm:@supabase/supabase-js@2";
import { refreshStravaConnection, STRAVA_API_BASE } from "../_shared/strava-token.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

const RUN_TYPES = new Set(["Run", "TrailRun", "VirtualRun", "TreadmillRun"]);
const num = (v: unknown) => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};

// deno-lint-ignore no-explicit-any
type AnyObj = Record<string, any>;

function toRunRow(a: AnyObj, userId: string) {
  const type = String(a.sport_type || a.type || "");
  if (!RUN_TYPES.has(type)) return null;
  const distanceMeters = num(a.distance);
  const movingSec = Math.round(num(a.moving_time || a.elapsed_time));
  if (!(distanceMeters > 0) || !(movingSec > 0)) return null;

  const startLocal = String(a.start_date_local || a.start_date || "");
  const runDate = /^\d{4}-\d{2}-\d{2}/.test(startLocal)
    ? startLocal.slice(0, 10)
    : new Date().toISOString().slice(0, 10);

  const title = String(a.name ?? "").trim();
  const hr = Math.round(num(a.average_heartrate));
  const notes = [title || "Strava 러닝", hr > 0 ? `평균 심박 ${hr}bpm` : ""]
    .filter(Boolean).join(" · ").slice(0, 300);

  return {
    user_id: userId,
    run_date: runDate,
    distance_km: Math.round(distanceMeters / 10) / 100,
    duration_sec: movingSec,
    source: "strava",
    external_id: `strava:${a.id}`,
    notes,
  };
}

/** 신규 러닝 반영 푸시 발송 (send-push 호출, 베스트 에포트 — 실패해도 웹훅 응답에 영향 없음)
 *  · 문구: "ERC · 러닝 기록 도착" / "${km}km 러닝이 반영됐어요. 어떤 신발에 추가할까요?"
 *  · 딥링크: /?assign_gear=<run_id> — 앱의 신발 선택 시트로 이어진다 */
async function notifyStravaSynced(
  supabaseUrl: string,
  serviceKey: string,
  userId: string,
  km: number,
  runId?: string | null,
) {
  try {
    const url = runId ? `/?assign_gear=${encodeURIComponent(runId)}` : "./index.html?assign_gear=latest";
    const res = await fetch(`${supabaseUrl}/functions/v1/send-push`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Authorization": `Bearer ${serviceKey}`,
        "apikey": serviceKey,
      },
      body: JSON.stringify({
        user_id: userId,
        category: "garmin_sync", // 자동 연동 알림 카테고리(가민·Strava 공용)
        title: "ERC · 러닝 기록 도착",
        body: `${km}km 러닝이 반영됐어요. 어떤 신발에 추가할까요?`,
        url,
        tag: "garmin_sync",
      }),
      signal: AbortSignal.timeout(8000),
    });
    if (!res.ok) console.error("strava-webhook send-push status:", res.status);
  } catch (e) {
    console.error("strava-webhook send-push failed:", e instanceof Error ? e.message : String(e));
  }
}

async function handleEvent(admin: AnyObj, supabaseUrl: string, serviceKey: string, ev: AnyObj) {
  const objectType = String(ev.object_type || "");
  const aspect = String(ev.aspect_type || "");
  const objectId = Number(ev.object_id || 0);
  const ownerId = Number(ev.owner_id || 0);
  if (objectType !== "activity" || !(objectId > 0) || !(ownerId > 0)) return;

  const { data: conn, error } = await admin.from("strava_connections")
    .select("user_id,athlete_id,access_token,refresh_token,expires_at,scope,status")
    .eq("athlete_id", ownerId).maybeSingle();
  if (error) {
    console.error("strava-webhook connection lookup:", error.message);
    return;
  }
  if (!conn) return; // 이 크루 앱에 연결하지 않은 Strava 계정
  const userId = String(conn.user_id);
  const externalId = `strava:${objectId}`;

  if (aspect === "delete") {
    const { error: delErr } = await admin.from("runs").delete().eq("user_id", userId).eq("external_id", externalId);
    if (delErr) console.error("strava-webhook delete run:", delErr.message);
    return;
  }
  if (aspect !== "create") return;

  const tok = await refreshStravaConnection(admin, conn);
  if (!tok.accessToken) {
    console.error(`strava-webhook no access token user=${userId.slice(0, 8)}… reason=${tok.reason ?? "unknown"}`);
    return;
  }

  const actRes = await fetch(`${STRAVA_API_BASE}/activities/${objectId}`, {
    headers: { "Authorization": `Bearer ${tok.accessToken}`, "Accept": "application/json" },
    signal: AbortSignal.timeout(8000),
  });
  if (!actRes.ok) {
    console.error("strava-webhook activity fetch status:", actRes.status);
    if (actRes.status === 401 || actRes.status === 403) {
      await admin.from("strava_connections")
        .update({ status: "reconnect_required", last_refresh_error: `activity_${actRes.status}` })
        .eq("user_id", userId);
    }
    return;
  }
  const activity = await actRes.json() as AnyObj;
  const row = toRunRow(activity, userId);
  if (!row) return; // 러닝 외 종목

  // 이미 있던 external_id 인지 확인 → "신규 반영"만 푸시 알림 대상
  const { data: existing, error: exErr } = await admin.from("runs")
    .select("external_id").eq("external_id", row.external_id).maybeSingle();
  if (exErr) console.error("strava-webhook existing run:", exErr.message);
  const isNew = !existing;

  const { error: upErr } = await admin.from("runs").upsert([row], { onConflict: "external_id" });
  if (upErr) {
    console.error("strava-webhook runs upsert:", upErr.message);
    return;
  }
  await admin.from("strava_connections").update({ last_synced_at: new Date().toISOString() }).eq("user_id", userId);

  let savedRunId: string | null = null;
  if (isNew) {
    const { data: saved } = await admin.from("runs").select("id").eq("external_id", row.external_id).maybeSingle();
    savedRunId = saved?.id ?? null;
    await notifyStravaSynced(supabaseUrl, serviceKey, userId, row.distance_km, savedRunId);
  }
  console.log(`strava-webhook: run ${isNew ? "new" : "updated"} user=${userId.slice(0, 8)}… km=${row.distance_km}`);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });

  const verifyToken = Deno.env.get("STRAVA_VERIFY_TOKEN") ?? "";

  // 1) Strava 구독 검증 (hub.challenge)
  if (req.method === "GET") {
    if (!verifyToken) return json({ error: "strava_not_configured" }, 503);
    const url = new URL(req.url);
    const mode = url.searchParams.get("hub.mode") ?? "";
    const token = url.searchParams.get("hub.verify_token") ?? "";
    const challenge = url.searchParams.get("hub.challenge") ?? "";
    if (mode === "subscribe" && token && token === verifyToken) {
      return new Response(challenge, { status: 200, headers: { ...CORS, "Content-Type": "text/plain" } });
    }
    return json({ error: "forbidden" }, 403);
  }

  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  // 2) 이벤트 수신 — Strava 는 2초 내 200 응답을 기대하므로 처리 후 즉시 200
  try {
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
    const ev = await req.json().catch(() => ({})) as AnyObj;

    const task = handleEvent(admin, SUPABASE_URL, SERVICE_KEY, ev).catch((e) => {
      console.error("strava-webhook event:", e instanceof Error ? e.message : String(e));
    });
    // Supabase Edge Runtime 은 응답 후에도 waitUntil 작업을 계속 실행한다.
    // deno-lint-ignore no-explicit-any
    const er = (globalThis as any).EdgeRuntime;
    if (er && typeof er.waitUntil === "function") er.waitUntil(task);
    else await task;
  } catch (e) {
    console.error("strava-webhook:", e instanceof Error ? e.message : String(e));
  }
  return json({ ok: true });
});
