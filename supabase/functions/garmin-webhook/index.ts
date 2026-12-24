// Garmin Activity API Push 웹훅
// · Garmin이 보내는 ACTIVITY 요약 push(activities / activityDetails)를 받아
//   garmin_user_id → user_id 로 매칭한 뒤 러닝 활동만 runs에 upsert한다.
// · external_id = "garmin:<activityId>" 로 멱등 upsert(같은 활동이 여러 번 와도 1건).
// · Garmin 규정상 항상 HTTP 200을 빠르게 반환한다(실패 시 재시도 스톰 방지).
// verify_jwt = false 로 배포(config.toml) — Garmin은 Supabase JWT를 보내지 않는다.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function ok(body: unknown = { ok: true }) {
  return new Response(JSON.stringify(body), {
    status: 200,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

type AnyObj = Record<string, unknown>;
const num = (v: unknown) => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};

function activityTypeOf(a: AnyObj): string {
  const raw = a.activityType ?? (a.activityTypeDTO as AnyObj | undefined)?.typeKey ??
    (a.summary as AnyObj | undefined)?.activityType;
  if (typeof raw === "string") return raw.toUpperCase();
  if (raw && typeof raw === "object") {
    const k = (raw as AnyObj).typeKey ?? (raw as AnyObj).typeName;
    if (typeof k === "string") return k.toUpperCase();
  }
  return "";
}

function toRunRow(a: AnyObj, userId: string) {
  const summary = (a.summary && typeof a.summary === "object") ? (a.summary as AnyObj) : a;
  const type = activityTypeOf(a);
  if (!type.includes("RUNNING")) return null; // RUNNING · TREADMILL_RUNNING · TRAIL_RUNNING · TRACK_RUNNING 등

  const distanceMeters = num(summary.distanceInMeters ?? a.distanceInMeters);
  const durationSec = Math.round(num(summary.durationInSeconds ?? a.durationInSeconds));
  if (!(distanceMeters > 0) || !(durationSec > 0)) return null;

  const activityId = a.activityId ?? summary.activityId ?? a.summaryId ?? summary.summaryId;
  const startSec = num(summary.startTimeInSeconds ?? a.startTimeInSeconds);
  const offsetSec = num(summary.startTimeOffsetInSeconds ?? a.startTimeOffsetInSeconds);
  const runDate = startSec > 0
    ? new Date((startSec + offsetSec) * 1000).toISOString().slice(0, 10)
    : new Date().toISOString().slice(0, 10);

  const title = String(a.activityName ?? summary.activityName ?? "").trim();
  const hr = Math.round(num(summary.averageHeartRateInBeatsPerMinute ?? a.averageHeartRateInBeatsPerMinute));
  const notes = [title || "가민 러닝", hr > 0 ? `평균 심박 ${hr}bpm` : ""]
    .filter(Boolean).join(" · ").slice(0, 300);

  return {
    user_id: userId,
    run_date: runDate,
    distance_km: Math.round(distanceMeters / 10) / 100,
    duration_sec: durationSec,
    source: "garmin",
    external_id: `garmin:${activityId ?? `${startSec}:${distanceMeters}`}`,
    notes,
  };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method === "GET") return ok({ ok: true, service: "garmin-webhook" });
  if (req.method !== "POST") return ok();

  try {
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });

    const payload = await req.json().catch(() => ({})) as AnyObj;
    const items: AnyObj[] = [
      ...(Array.isArray(payload.activities) ? payload.activities as AnyObj[] : []),
      ...(Array.isArray(payload.activityDetails) ? payload.activityDetails as AnyObj[] : []),
    ];

    // 1) Garmin 사용자 해지(deregistrations) — 연결 해제 반영
    if (Array.isArray(payload.deregistrations)) {
      for (const d of payload.deregistrations as AnyObj[]) {
        const gid = String(d.userId ?? "");
        if (!gid) continue;
        const { data: c } = await admin.from("garmin_connections")
          .select("user_id").eq("garmin_user_id", gid).maybeSingle();
        if (c?.user_id) {
          await admin.from("garmin_connections").delete().eq("user_id", c.user_id);
          await admin.from("profiles").update({ garmin_connected: false }).eq("id", c.user_id);
        }
      }
    }

    if (items.length === 0) return ok();

    // 2) userId → user_id 매칭 (연결된 크루원만)
    const gids = [...new Set(items.map((a) => String(a.userId ?? "")).filter(Boolean))];
    const map = new Map<string, string>();
    if (gids.length) {
      const { data: conns, error } = await admin.from("garmin_connections")
        .select("user_id,garmin_user_id").in("garmin_user_id", gids);
      if (error) console.error("garmin-webhook connections:", error.message);
      for (const c of conns ?? []) map.set(String(c.garmin_user_id), String(c.user_id));
    }

    // 3) 러닝만 추려 멱등 upsert
    const rows = [];
    const matchedGids = new Set<string>();
    for (const a of items) {
      const gid = String(a.userId ?? "");
      const userId = map.get(gid);
      if (!userId) continue;
      const row = toRunRow(a, userId);
      if (row) { rows.push(row); matchedGids.add(gid); }
    }

    if (rows.length) {
      const { error } = await admin.from("runs").upsert(rows, { onConflict: "external_id" });
      if (error) console.error("garmin-webhook runs upsert:", error.message);
    }
    if (matchedGids.size) {
      await admin.from("garmin_connections").update({ last_synced_at: new Date().toISOString() })
        .in("garmin_user_id", [...matchedGids]);
    }
    console.log(`garmin-webhook: items=${items.length} matched=${map.size} runs=${rows.length}`);
  } catch (e) {
    console.error("garmin-webhook:", e instanceof Error ? e.message : String(e));
  }
  return ok();
});
