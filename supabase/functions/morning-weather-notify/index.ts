// ERC — 아침 날씨 푸시 (매일 08:00 KST · 부산 강서구 에코델타시티) — pg_cron → pg_net 호출 · verify_jwt=false
//
//  · 호출 권한: Authorization: Bearer <SUPABASE_SERVICE_ROLE_KEY>
//              또는 x-erc-cron-secret: <ERC_CRON_SECRET> (Vault 'erc_cron_secret' 과 같은 값)
//  · 대상: notification_preferences.morning_weather = true && push_enabled = true
//          && push_subscriptions.is_active = true 인 사람만 (아침 날씨 알림을 직접 켠 사람만)
//  · 날씨/대기질: Open-Meteo (무료 · API 키 없음) — 에코델타시티(35.1393, 128.9167)
//  · 본문에는 항상 강수확률 · 강수량(mm, 비·눈 포함)·미세먼지 등급을 넣는다
//  · ?dry_run=1 (또는 body.dry_run=true) 이면 실제 푸시를 보내지 않고 날씨·문구·대상 수만 반환
import { createClient } from "npm:@supabase/supabase-js@2";
import { sendPushToUsers } from "../_shared/push-fanout.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-erc-cron-secret",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

const CATEGORY = "morning_weather";
const TITLE = "에코델타시티 아침 러닝 날씨";
const LAT = 35.1393;
const LON = 128.9167;

const WEATHER_URL =
  `https://api.open-meteo.com/v1/forecast?latitude=${LAT}&longitude=${LON}` +
  `&current=temperature_2m,apparent_temperature,wind_speed_10m,precipitation,weather_code` +
  `&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max,precipitation_sum` +
  `&wind_speed_unit=ms&timezone=Asia%2FSeoul&forecast_days=1`;
const AIR_URL =
  `https://air-quality-api.open-meteo.com/v1/air-quality?latitude=${LAT}&longitude=${LON}` +
  `&current=pm10,pm2_5&timezone=Asia%2FSeoul`;

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

function safeEqual(a: string, b: string) {
  const x = String(a || "");
  const y = String(b || "");
  if (!x || !y || x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x.charCodeAt(i) ^ y.charCodeAt(i);
  return diff === 0;
}

// WMO weather code → 짧은 한국어 표현
function weatherLabel(code: unknown) {
  const c = Number(code);
  if (!Number.isFinite(c)) return "";
  if (c === 0) return "맑음";
  if (c === 1) return "대체로 맑음";
  if (c === 2) return "구름 조금";
  if (c === 3) return "흐림";
  if (c === 45 || c === 48) return "안개";
  if (c >= 51 && c <= 57) return "이슬비";
  if (c >= 61 && c <= 67) return "비";
  if (c >= 71 && c <= 77) return "눈";
  if (c >= 80 && c <= 82) return "소나기";
  if (c === 85 || c === 86) return "눈 소나기";
  if (c >= 95) return "뇌우";
  return "";
}

// 대한민국 환경부 PM10/PM2.5 등급 (좋음/보통/나쁨/매우나쁨) — 둘 중 더 나쁜 등급 채택
function pmGrade(pm10: number, pm25: number): string | null {
  const has10 = Number.isFinite(pm10);
  const has25 = Number.isFinite(pm25);
  if (!has10 && !has25) return null;
  const g10 = !has10 ? -1 : pm10 <= 30 ? 0 : pm10 <= 80 ? 1 : pm10 <= 150 ? 2 : 3;
  const g25 = !has25 ? -1 : pm25 <= 15 ? 0 : pm25 <= 35 ? 1 : pm25 <= 75 ? 2 : 3;
  const g = Math.max(g10, g25);
  return ["좋음", "보통", "나쁨", "매우나쁨"][g];
}

async function fetchJson(url: string, timeoutMs = 8000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      headers: { "Accept": "application/json", "User-Agent": "ERC-morning-weather-notify/1.0" },
      signal: ctrl.signal,
    });
    if (!res.ok) throw new Error(`http_${res.status}`);
    return await res.json();
  } finally {
    clearTimeout(timer);
  }
}

function round1(v: unknown) {
  const n = Number(v);
  return Number.isFinite(n) ? Math.round(n * 10) / 10 : null;
}

function composeBody(w: Record<string, any>, a: Record<string, any> | null) {
  const cur = (w && w.current) || {};
  const daily = (w && w.daily) || {};
  const num = (v: unknown) => {
    const n = Number(v);
    return v === null || v === undefined || !Number.isFinite(n) ? null : n;
  };
  const curTempN = num(cur.temperature_2m);
  const feelsN = num(cur.apparent_temperature);
  const tmaxN = num(Array.isArray(daily.temperature_2m_max) ? daily.temperature_2m_max[0] : null);
  const tminN = num(Array.isArray(daily.temperature_2m_min) ? daily.temperature_2m_min[0] : null);
  const wind = round1(cur.wind_speed_10m);
  const popRaw = num(Array.isArray(daily.precipitation_probability_max) ? daily.precipitation_probability_max[0] : null);
  const pop = popRaw === null ? null : Math.round(popRaw);
  const psum = round1(Array.isArray(daily.precipitation_sum) ? daily.precipitation_sum[0] : null);
  const cond = weatherLabel(cur.weather_code);
  // 기온은 정수(°C)로 반올림해 짧게, 바람·강수량은 소수 첫째 자리까지
  const curTemp = curTempN === null ? null : Math.round(curTempN);
  const feels = feelsN === null ? null : Math.round(feelsN);
  const tmax = tmaxN === null ? null : Math.round(tmaxN);
  const tmin = tminN === null ? null : Math.round(tminN);

  const bits: string[] = [];
  if (curTemp !== null) bits.push(`현재 ${curTemp}°C${cond ? `(${cond})` : ""}`);
  if (tmin !== null && tmax !== null) bits.push(`최저 ${tmin} / 최고 ${tmax}°C`);
  if (feels !== null) bits.push(`체감 ${feels}°C`);
  if (wind !== null) bits.push(`바람 ${wind.toFixed(1)}m/s`);
  if (pop !== null || psum !== null) {
    const parts: string[] = [];
    if (pop !== null) parts.push(`강수확률 ${pop}%`);
    if (psum !== null) parts.push(`강수량 ${psum.toFixed(1)}mm`);
    bits.push(parts.join(" · "));
  }

  let dust: string | null = null;
  if (a && a.current) {
    const pm10 = Number(a.current.pm10);
    const pm25 = Number(a.current.pm2_5);
    const grade = pmGrade(pm10, pm25);
    if (grade) {
      const nums: string[] = [];
      if (Number.isFinite(pm10)) nums.push(`PM10 ${Math.round(pm10)}`);
      if (Number.isFinite(pm25)) nums.push(`PM2.5 ${Math.round(pm25)}`);
      dust = `미세먼지 ${grade}(${nums.join(" · ")})`;
      bits.push(dust);
    }
  }
  return { body: bits.join(" · "), dust, condition: cond };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST" && req.method !== "GET") return json({ ok: false, error: "method_not_allowed" }, 405);

  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
  const cronSecret = Deno.env.get("ERC_CRON_SECRET") || "";
  const auth = req.headers.get("authorization") || "";
  const headerSecret = req.headers.get("x-erc-cron-secret") || "";
  // 인증: pg_cron 이 보내는 x-erc-cron-secret(ERC_CRON_SECRET) 또는 Authorization 서비스 키
  const authorized =
    (!!cronSecret && safeEqual(headerSecret, cronSecret)) ||
    (!!serviceKey && auth === `Bearer ${serviceKey}`);
  if (!authorized) return json({ ok: false, error: "unauthorized" }, 401);

  let body: Record<string, unknown> = {};
  if (req.method === "POST") {
    try {
      body = (await req.json()) || {};
    } catch (_e) {
      body = {};
    }
  }
  const reqUrl = new URL(req.url);
  const dryParam = reqUrl.searchParams.get("dry_run");
  const dryRun = dryParam === "1" || dryParam === "true" || (body && body.dry_run === true);
  if (req.method === "GET" && !dryRun) return json({ ok: false, error: "method_not_allowed" }, 405);

  // 1) 날씨 + 대기질 (Open-Meteo · API 키 없음)
  const [wRes, aRes] = await Promise.allSettled([
    fetchJson(WEATHER_URL),
    fetchJson(AIR_URL),
  ]);
  if (wRes.status === "rejected") {
    return json({
      ok: false,
      error: "weather_fetch_failed",
      message: wRes.reason instanceof Error ? wRes.reason.message : String(wRes.reason),
    }, 502);
  }
  const weather = wRes.value as Record<string, any>;
  const air = aRes.status === "fulfilled" ? (aRes.value as Record<string, any>) : null;
  const airError = aRes.status === "rejected"
    ? (aRes.reason instanceof Error ? aRes.reason.message : String(aRes.reason))
    : null;

  const msg = composeBody(weather, air);
  if (!msg.body) return json({ ok: false, error: "weather_empty" }, 502);

  const payload = {
    title: TITLE,
    body: msg.body,
    url: "./index.html",
    tag: "morning-weather",
  };

  // 2) 수신 대상: 아침 날씨 알림 ON + 푸시 ON + 활성 구독 보유
  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  const { data: prefs, error: prefError } = await admin
    .from("notification_preferences")
    .select("user_id")
    .eq("morning_weather", true)
    .eq("push_enabled", true);
  if (prefError) return json({ ok: false, error: "preferences_query_failed", message: prefError.message }, 500);

  const optedInIds: string[] = (prefs || []).map((p: { user_id: string }) => p.user_id);
  let targetUserIds: string[] = [];
  if (optedInIds.length > 0) {
    const { data: subs, error: subError } = await admin
      .from("push_subscriptions")
      .select("user_id")
      .eq("is_active", true)
      .in("user_id", optedInIds);
    if (subError) return json({ ok: false, error: "subscriptions_query_failed", message: subError.message }, 500);
    const hasSub = new Set((subs || []).map((s: { user_id: string }) => s.user_id));
    targetUserIds = optedInIds.filter((id) => hasSub.has(id));
  }

  const weatherOut = {
    observed_at: weather.current && weather.current.time ? weather.current.time : null,
    temperature_c: round1(weather.current && weather.current.temperature_2m),
    apparent_c: round1(weather.current && weather.current.apparent_temperature),
    condition: msg.condition,
    tmin_c: round1(weather.daily && weather.daily.temperature_2m_min && weather.daily.temperature_2m_min[0]),
    tmax_c: round1(weather.daily && weather.daily.temperature_2m_max && weather.daily.temperature_2m_max[0]),
    wind_ms: round1(weather.current && weather.current.wind_speed_10m),
    precipitation_now_mm: round1(weather.current && weather.current.precipitation),
    precipitation_probability_max: weather.daily && weather.daily.precipitation_probability_max
      ? weather.daily.precipitation_probability_max[0] : null,
    precipitation_sum_mm: round1(weather.daily && weather.daily.precipitation_sum ? weather.daily.precipitation_sum[0] : null),
  };
  const airOut = air && air.current
    ? {
      observed_at: air.current.time || null,
      pm10: round1(air.current.pm10),
      pm2_5: round1(air.current.pm2_5),
      grade: msg.dust,
    }
    : null;

  if (dryRun) {
    return json({
      ok: true,
      dry_run: true,
      location: "부산 강서구 에코델타시티",
      coordinates: { latitude: LAT, longitude: LON },
      weather: weatherOut,
      air_quality: airOut,
      air_error: airError,
      message: payload,
      opted_in: optedInIds.length,
      active_subscribers: targetUserIds.length,
    });
  }

  if (targetUserIds.length === 0) {
    return json({
      ok: true,
      skipped: "no_opted_in_subscribers",
      message: payload,
      weather: weatherOut,
      air_quality: airOut,
      opted_in: optedInIds.length,
      active_subscribers: 0,
      attempted: 0,
      notified: 0,
      devices: 0,
    });
  }

  const fan = await sendPushToUsers(supabaseUrl, serviceKey, targetUserIds, CATEGORY, payload);
  return json({
    ok: true,
    message: payload,
    weather: weatherOut,
    air_quality: airOut,
    opted_in: optedInIds.length,
    active_subscribers: targetUserIds.length,
    attempted: fan.attempted,
    notified: fan.notified,
    devices: fan.devices,
    skipped: fan.skipped,
    failed: fan.failed,
  });
});
