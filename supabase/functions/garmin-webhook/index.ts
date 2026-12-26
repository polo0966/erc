// Garmin Activity API Push 웹훅
// · Garmin이 보내는 ACTIVITY 요약 push(activities / activityDetails)를 받아
//   garmin_user_id → user_id 로 매칭한 뒤 러닝 활동만 runs에 upsert한다.
// · external_id = "garmin:<activityId>" 로 멱등 upsert(같은 활동이 여러 번 와도 1건).
// · Garmin 규정상 항상 HTTP 200을 빠르게 반환한다(실패 시 재시도 스톰 방지).
// verify_jwt = false 로 배포(config.toml) — Garmin은 Supabase JWT를 보내지 않는다.
//
// 2026-12-25 추가
//  · 활동이 도착하면 해당 사용자의 가민 토큰 만료를 점검해 임박 시 자동 갱신(_shared/garmin-token.ts)
//  · 신규 러닝이 실제로 새로 반영되면 send-push 로 garmin_sync 웹 푸시 발송(베스트 에포트)
//  · activityDetails 푸시의 samples[].latitudeInDegree/longitudeInDegree 에서 GPS 경로를
//    "정규화 실루엣"([[x,y],...] 0..1 · 북쪽이 위 · 종횡비 보존)으로 뽑아 runs.route_polyline 에,
//    단순화한 실제 좌표([[lat,lng],...] ≤140점 · 소수 5자리)를 runs.route_coords 에 함께 저장.
//    route_coords 는 인증 카드(다크 카드)의 실제 지도 배경 위에 경로를 그리는 용도
//    (크루장 승인 2026-12-25: "러닝은 출발지 노출되어도 돼").
//  · activities(요약, 샘플 없음) 와 activityDetails(샘플 포함) 푸시는 순서 없이 따로 도착한다:
//    샘플이 없는 푸시는 route_polyline·route_coords 컬럼을 payload 에 넣지 않아 기존 경로를 절대 덮어쓰지 않는다.
//
// 2026-12-26 추가 — 오늘운동 피드(기기명 · 운동 유형 · 시작 시각)
//  · runs.device_name   : summary.deviceName ?? a.deviceName (트림 · 공백 정리 · 최대 80자). 없으면 키를 싣지 않고,
//                         upsert 뒤 device_name is null 인 가민 행만 'Garmin' 으로 보완한다(기존 기기명은 절대 덮어쓰지 않음).
//  · runs.activity_type : activityType 정규화 — TREADMILL/INDOOR → '트레드밀', TRAIL → '트레일', TRACK → '트랙', 그 외 → '러닝'.
//  · runs.started_at    : startTimeInSeconds(> 0) → UTC ISO timestamptz. 없으면 키를 싣지 않는다.
//                         경로·기기명·시작시각 유무가 다른 행은 따로 묶어 upsert 해 기존 값을 지우지 않는다.
import { createClient } from "npm:@supabase/supabase-js@2";
import { refreshGarminConnection } from "../_shared/garmin-token.ts";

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

// ---------------------------------------------------------------------
// GPS 경로 → 정규화 실루엣
//   · Garmin Health API activityDetails: samples[].latitudeInDegree / longitudeInDegree
//   · (대체 형태) Garmin Connect 상세: geoPolylineDTO.polyline[].lat/lon
//   · 결과: [[x, y], ...] x,y ∈ [0..1], x=동쪽, y=북쪽이 위 (1 이 북쪽), 종횡비 보존(균등 스케일), 4자리 반올림
//   · GPS 없는 러닝머신/실내 러닝 → null
// ---------------------------------------------------------------------
const MAX_ROUTE_POINTS = 140;

function pointFromSample(s: AnyObj): [number, number] | null {
  const lat = Number(s.latitudeInDegree ?? s.latitude ?? s.lat);
  const lon = Number(s.longitudeInDegree ?? s.longitude ?? s.lon);
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return null;
  if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
  if (lat === 0 && lon === 0) return null; // GPS 없음 센티널
  return [lat, lon];
}

function rawGpsPoints(a: AnyObj): Array<[number, number]> {
  const summary = (a.summary && typeof a.summary === "object") ? (a.summary as AnyObj) : {};
  const out: Array<[number, number]> = [];
  for (const c of [a.samples, summary.samples]) {
    if (!Array.isArray(c)) continue;
    for (const s of c) {
      if (!s || typeof s !== "object") continue;
      const p = pointFromSample(s as AnyObj);
      if (p) out.push(p);
    }
    if (out.length) break;
  }
  if (!out.length) {
    const geo = (a.geoPolylineDTO ?? summary.geoPolylineDTO) as AnyObj | undefined;
    const poly = geo && Array.isArray(geo.polyline) ? (geo.polyline as AnyObj[]) : [];
    for (const s of poly) {
      if (!s || typeof s !== "object") continue;
      const p = pointFromSample(s);
      if (p) out.push(p);
    }
  }
  return out;
}

function dpSimplify(pts: number[][], tol: number): number[][] {
  if (pts.length <= 2) return pts.slice();
  const keep = new Uint8Array(pts.length);
  keep[0] = 1; keep[pts.length - 1] = 1;
  const stack: Array<[number, number]> = [[0, pts.length - 1]];
  while (stack.length) {
    const [s, e] = stack.pop()!;
    const ax = pts[s][0], ay = pts[s][1], bx = pts[e][0], by = pts[e][1];
    const dx = bx - ax, dy = by - ay;
    const den = Math.hypot(dx, dy);
    let maxD = -1, idx = -1;
    for (let i = s + 1; i < e; i++) {
      const px = pts[i][0], py = pts[i][1];
      const d = den > 0
        ? Math.abs(dx * (ay - py) - dy * (ax - px)) / den
        : Math.hypot(px - ax, py - ay);
      if (d > maxD) { maxD = d; idx = i; }
    }
    if (idx >= 0 && maxD > tol) {
      keep[idx] = 1;
      stack.push([s, idx], [idx, e]);
    }
  }
  const res: number[][] = [];
  for (let i = 0; i < pts.length; i++) if (keep[i]) res.push(pts[i]);
  return res;
}

export function extractNormalizedRoute(a: AnyObj): Array<[number, number]> | null {
  const raw = rawGpsPoints(a);
  if (raw.length < 2) return null;

  // 연속 중복점 제거 (정지 구간)
  const dedup: Array<[number, number]> = [raw[0]];
  for (let i = 1; i < raw.length; i++) {
    const p = raw[i], q = dedup[dedup.length - 1];
    if (Math.abs(p[0] - q[0]) > 1e-7 || Math.abs(p[1] - q[1]) > 1e-7) dedup.push(p);
  }
  if (dedup.length < 2) return null;

  // 경도에 cos(평균 위도) 를 곱해 실제 거리 비율로 스케일 (코스가 가로로 늘어나지 않게)
  let meanLat = 0;
  for (const p of dedup) meanLat += p[0];
  meanLat /= dedup.length;
  const kx = Math.cos(meanLat * Math.PI / 180);
  let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
  for (const p of dedup) {
    const x = p[1] * kx, y = p[0];
    minX = Math.min(minX, x); maxX = Math.max(maxX, x);
    minY = Math.min(minY, y); maxY = Math.max(maxY, y);
  }
  const spanX = maxX - minX, spanY = maxY - minY;
  const span = Math.max(spanX, spanY);
  if (!(span > 5e-5)) return null; // 약 5 m 미만 = GPS 없음/노이즈

  // 균등 스케일로 단위 정사각형 중앙 정렬 · 북쪽이 위 (y = 1 - lat 비율)
  const offX = (span - spanX) / 2, offY = (span - spanY) / 2;
  let pts: number[][] = dedup.map((p) => [
    (p[1] * kx - minX + offX) / span,
    1 - (p[0] - minY + offY) / span,
  ]);

  // 140점 이하로 단순화 (Douglas-Peucker · 허용 오차를 키워가며) — 시작·끝점은 항상 보존
  if (pts.length > MAX_ROUTE_POINTS) {
    let tol = 0.0015;
    let simp = dpSimplify(pts, tol);
    while (simp.length > MAX_ROUTE_POINTS && tol < 0.2) {
      tol *= 1.6;
      simp = dpSimplify(pts, tol);
    }
    if (simp.length > MAX_ROUTE_POINTS) {
      const step = Math.ceil(simp.length / MAX_ROUTE_POINTS);
      const picked: number[][] = [];
      for (let i = 0; i < simp.length; i += step) picked.push(simp[i]);
      if (picked[picked.length - 1] !== simp[simp.length - 1]) picked.push(simp[simp.length - 1]);
      simp = picked;
    }
    pts = simp;
  }
  if (pts.length < 2) return null;

  const round = (v: number) => Math.round(Math.max(0, Math.min(1, v)) * 10000) / 10000;
  return pts.map((p) => [round(p[0]), round(p[1])] as [number, number]);
}

// ---------------------------------------------------------------------
// GPS 경로 → 단순화 실제 좌표 (지도 배경용)
//   · 같은 raw GPS 점에서 출발해 연속 중복점 제거 → 위도 보정 로컬 평면에서
//     Douglas-Peucker 로 ≤140점 단순화 → 원래 lat/lng 로 되돌려 소수 5자리(≈1m) 반올림
//   · 결과: [[lat, lng], ...] · lat ∈ [-90,90], lng ∈ [-180,180]
//   · 5m 미만 스팬(노이즈)·GPS 없는 러닝머신/실내 러닝 → null
// ---------------------------------------------------------------------
const MAX_ROUTE_COORDS = 140;
const round5 = (v: number) => Math.round(v * 1e5) / 1e5;

export function extractRouteCoords(a: AnyObj): Array<[number, number]> | null {
  const raw = rawGpsPoints(a);
  if (raw.length < 2) return null;

  // 연속 중복점 제거 (정지 구간)
  const dedup: Array<[number, number]> = [raw[0]];
  for (let i = 1; i < raw.length; i++) {
    const p = raw[i], q = dedup[dedup.length - 1];
    if (Math.abs(p[0] - q[0]) > 1e-7 || Math.abs(p[1] - q[1]) > 1e-7) dedup.push(p);
  }
  if (dedup.length < 2) return null;

  // 위도 보정 로컬 평면 (x = 경도·cos(평균위도), y = 위도 · 도 단위) — 실제 거리 비율로 단순화
  let meanLat = 0;
  for (const p of dedup) meanLat += p[0];
  meanLat /= dedup.length;
  const kx = Math.cos(meanLat * Math.PI / 180) || 1;
  const local: number[][] = dedup.map((p) => [p[1] * kx, p[0]]);
  let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
  for (const p of local) {
    minX = Math.min(minX, p[0]); maxX = Math.max(maxX, p[0]);
    minY = Math.min(minY, p[1]); maxY = Math.max(maxY, p[1]);
  }
  if (!(Math.max(maxX - minX, maxY - minY) > 5e-5)) return null; // 약 5m 미만 = GPS 없음/노이즈

  let pts = local;
  if (pts.length > MAX_ROUTE_COORDS) {
    let lo = 0;               // 이 허용오차 이하면 > max
    let tol = 1e-5;           // ≈ 1.1m
    let simp = dpSimplify(pts, tol);
    while (simp.length > MAX_ROUTE_COORDS && tol < 0.05) {
      lo = tol;
      tol *= 1.6;
      simp = dpSimplify(pts, tol);
    }
    // 처음 ≤ max 가 된 구간 [lo, tol] 에서 3번 더 이분 탐색 → 모양 디테일을 최대한 보존
    if (simp.length <= MAX_ROUTE_COORDS && lo > 0) {
      for (let k = 0; k < 3; k++) {
        const mid = (lo + tol) / 2;
        const s = dpSimplify(pts, mid);
        if (s.length <= MAX_ROUTE_COORDS) { simp = s; tol = mid; } else { lo = mid; }
      }
    }
    if (simp.length > MAX_ROUTE_COORDS) {
      const step = Math.ceil(simp.length / MAX_ROUTE_COORDS);
      const picked: number[][] = [];
      for (let i = 0; i < simp.length; i += step) picked.push(simp[i]);
      if (picked[picked.length - 1] !== simp[simp.length - 1]) picked.push(simp[simp.length - 1]);
      simp = picked;
    }
    pts = simp;
  }

  // 로컬 좌표 → 원래 lat/lng 로 되돌려 5자리 반올림, 반올림 후 연속 중복 제거
  const out: Array<[number, number]> = [];
  for (const p of pts) {
    const lat = round5(p[1]);
    const lng = round5(p[0] / kx);
    if (!Number.isFinite(lat) || !Number.isFinite(lng)) continue;
    if (lat < -90 || lat > 90 || lng < -180 || lng > 180) continue;
    const q = out[out.length - 1];
    if (q && q[0] === lat && q[1] === lng) continue;
    out.push([lat, lng]);
  }
  return out.length >= 2 ? out : null;
}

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

// 가민 activityType → 화면용 한국어 태그 ('러닝' | '트레드밀' | '트레일' | '트랙')
export function normalizeActivityType(type: string): string {
  const t = String(type || "").toUpperCase();
  if (t.includes("TREADMILL") || t.includes("INDOOR")) return "트레드밀";
  if (t.includes("TRAIL")) return "트레일";
  if (t.includes("TRACK")) return "트랙";
  return "러닝";
}

// 기기명 정리 — 트림 · 연속 공백 정리 · 최대 80자 (빈 값이면 null)
export function cleanDeviceName(raw: unknown): string | null {
  if (raw == null) return null;
  const s = String(raw).replace(/\s+/g, " ").trim().slice(0, 80).trim();
  return s || null;
}

// ---------------------------------------------------------------------
// v1.16) 다종목(비러닝) 활동 → public.cross_training_logs
//   · RUNNING 계열은 위 toRunRow 가 그대로 public.runs 로 보낸다(기존 로직 불변).
//   · 비러닝 활동은 버리지 않고 cross_training_logs 에 external_id='garmin:<activityId>' 로 멱등 upsert.
//   · 환산 계수는 erc-site/web/index.html 의 SPORTS_14 와 정확히 일치:
//       거리 종목(km): eq_km = distance_km × factor
//       시간 종목(분): eq_km = (duration_min × factor) / 10   (10분 기준)
//   · 비러닝 활동에는 신발 선택 푸시(assign_gear)를 절대 보내지 않는다.
// ---------------------------------------------------------------------
export type CrossSportDef = { id: string; label: string; factor: number; unit: "km" | "min" };
export const CROSS_SPORTS: Record<string, CrossSportDef> = {
  walk: { id: "walk", label: "걷기", factor: 0.5, unit: "km" },
  hike: { id: "hike", label: "등산", factor: 0.8, unit: "km" },
  cycle: { id: "cycle", label: "사이클", factor: 0.35, unit: "km" },
  indoor_cycle: { id: "indoor_cycle", label: "실내 사이클", factor: 0.3, unit: "km" },
  swim: { id: "swim", label: "수영", factor: 4.0, unit: "km" },
  stairs: { id: "stairs", label: "계단", factor: 0.6, unit: "min" },
  elliptical: { id: "elliptical", label: "일립티컬", factor: 0.5, unit: "km" },
  row: { id: "row", label: "로잉", factor: 0.4, unit: "km" },
  strength: { id: "strength", label: "근력", factor: 0.15, unit: "min" },
  yoga: { id: "yoga", label: "요가·필라테스", factor: 0.15, unit: "min" },
  racket: { id: "racket", label: "테니스·배드민턴", factor: 0.4, unit: "min" },
  ball: { id: "ball", label: "축구·농구", factor: 0.7, unit: "min" },
  hiit: { id: "hiit", label: "크로스핏·HIIT", factor: 0.25, unit: "min" },
  other: { id: "other", label: "기타 유산소", factor: 0.25, unit: "min" },
};

// 가민 activityType → 다종목 sport_id. 러닝(contains RUNNING)·빈 값은 null(러닝 상세 푸시 오분류 방지).
export function mapCrossSport(type: string): CrossSportDef | null {
  const t = String(type || "").toUpperCase().trim();
  if (!t || t.includes("RUNNING")) return null;
  const has = (...ks: string[]) => ks.some((k) => t.includes(k));
  if (has("WALK")) return CROSS_SPORTS.walk;
  if (has("HIK")) return CROSS_SPORTS.hike;
  if (has("SWIM")) return CROSS_SPORTS.swim;
  if (has("STAIR", "FLOOR_CLIMB", "CLIMB")) return CROSS_SPORTS.stairs;
  if (has("ROW")) return CROSS_SPORTS.row;
  if (has("ELLIPTICAL", "CROSS_TRAINER")) return CROSS_SPORTS.elliptical;
  if (has("YOGA", "PILATES")) return CROSS_SPORTS.yoga;
  if (has("STRENGTH", "WEIGHT")) return CROSS_SPORTS.strength;
  if (has("TENNIS", "BADMINTON", "PICKLEBALL", "SQUASH", "RACQUET", "RACKET")) return CROSS_SPORTS.racket;
  if (has("SOCCER", "BASKETBALL", "FOOTBALL", "BASEBALL", "VOLLEYBALL", "RUGBY", "HOCKEY", "HANDBALL")) return CROSS_SPORTS.ball;
  if (has("HIIT", "CROSSFIT")) return CROSS_SPORTS.hiit;
  if (has("CYCLE", "CYCLING", "CYCLO", "BIKE", "BIKING", "VIRTUAL_RIDE", "SPIN")) {
    if (has("INDOOR", "VIRTUAL", "SPIN")) return CROSS_SPORTS.indoor_cycle;
    return CROSS_SPORTS.cycle;
  }
  return CROSS_SPORTS.other; // 알 수 없는 비러닝 활동도 버리지 않고 기타 유산소로
}

export function crossEqKm(sp: CrossSportDef, distanceKm: number, durationSec: number): number {
  const raw = sp.unit === "min" ? ((durationSec / 60) * sp.factor) / 10 : distanceKm * sp.factor;
  return Math.round(Math.max(0, Number.isFinite(raw) ? raw : 0) * 10) / 10;
}

export type GarminCrossRow = {
  user_id: string;
  activity_date: string;
  sport_id: string;
  sport_label: string;
  distance_km: number;
  duration_sec: number;
  eq_km: number;
  source: string;
  external_id: string;
  notes: string;
  started_at?: string;
  device_name?: string;
  floors?: number;
};

function floorsOf(summary: AnyObj, a: AnyObj): number {
  for (const v of [summary.floorsClimbed, a.floorsClimbed, summary.totalFloorsClimbed, a.totalFloorsClimbed, summary.floorsClimbedInSteps, a.floorsClimbedInSteps, summary.floors]) {
    const n = Math.round(num(v));
    if (n > 0) return n;
  }
  return 0;
}

export function toCrossRow(a: AnyObj, userId: string): GarminCrossRow | null {
  const summary = (a.summary && typeof a.summary === "object") ? (a.summary as AnyObj) : a;
  const type = activityTypeOf(a);
  if (type.includes("RUNNING")) return null; // 러닝 계열은 runs 담당
  const sp = mapCrossSport(type);
  if (!sp) return null;

  const distanceMeters = num(summary.distanceInMeters ?? a.distanceInMeters);
  let durationSec = Math.round(num(summary.durationInSeconds ?? a.durationInSeconds));
  const floors = floorsOf(summary, a);
  if (!(durationSec > 0) && sp.id === "stairs" && floors > 0) durationSec = floors * 15; // 층수만 있으면 층당 15초로 추정
  if (!(durationSec > 0)) return null;

  const rawId = a.activityId ?? summary.activityId ?? a.summaryId ?? summary.summaryId;
  const activityId = rawId == null ? "" : String(rawId).replace(/-detail$/i, "");
  const startSec = num(summary.startTimeInSeconds ?? a.startTimeInSeconds);
  const offsetSec = num(summary.startTimeOffsetInSeconds ?? a.startTimeOffsetInSeconds);
  const dateStr = startSec > 0
    ? new Date((startSec + offsetSec) * 1000).toISOString().slice(0, 10)
    : new Date().toISOString().slice(0, 10);

  const distanceKm = Math.round(distanceMeters / 10) / 100;
  const title = String(a.activityName ?? summary.activityName ?? "").trim();
  const hr = Math.round(num(summary.averageHeartRateInBeatsPerMinute ?? a.averageHeartRateInBeatsPerMinute));
  const notes = [title || `가민 ${sp.label}`, hr > 0 ? `평균 심박 ${hr}bpm` : ""]
    .filter(Boolean).join(" · ").slice(0, 300);

  const row: GarminCrossRow = {
    user_id: userId,
    activity_date: dateStr,
    sport_id: sp.id,
    sport_label: sp.label,
    distance_km: distanceKm,
    duration_sec: durationSec,
    eq_km: crossEqKm(sp, distanceKm, durationSec),
    source: "garmin",
    external_id: `garmin:${activityId || `${startSec}:${distanceMeters}`}`,
    notes,
  };
  if (floors > 0) row.floors = floors;
  const deviceName = cleanDeviceName(summary.deviceName ?? a.deviceName ?? "");
  if (deviceName) row.device_name = deviceName;
  if (startSec > 0) row.started_at = new Date(startSec * 1000).toISOString();
  return row;
}

const hasCrossDevice = (r: GarminCrossRow) => typeof r.device_name === "string" && r.device_name.length > 0;
const hasCrossStarted = (r: GarminCrossRow) => typeof r.started_at === "string" && r.started_at.length > 0;
const hasCrossFloors = (r: GarminCrossRow) => typeof r.floors === "number" && r.floors > 0;
function mergeCrossRow(a: GarminCrossRow, b: GarminCrossRow): GarminCrossRow {
  const primary = (hasCrossFloors(b) && !hasCrossFloors(a)) ? b : a;
  const other = primary === a ? b : a;
  const out: GarminCrossRow = { ...primary };
  if (!hasCrossFloors(out) && hasCrossFloors(other)) out.floors = other.floors;
  if (!hasCrossDevice(out) && hasCrossDevice(other)) out.device_name = other.device_name;
  if (!hasCrossStarted(out) && hasCrossStarted(other)) out.started_at = other.started_at;
  if (other.distance_km > out.distance_km) out.distance_km = other.distance_km;
  if (other.duration_sec > out.duration_sec) out.duration_sec = other.duration_sec;
  const sp = CROSS_SPORTS[out.sport_id] ?? CROSS_SPORTS.other;
  out.eq_km = Math.max(out.eq_km, other.eq_km, crossEqKm(sp, out.distance_km, out.duration_sec));
  return out;
}

export type GarminRunRow = {
  user_id: string;
  run_date: string;
  distance_km: number;
  duration_sec: number;
  source: string;
  external_id: string;
  notes: string;
  activity_type: string;
  device_name?: string;
  started_at?: string;
  route_polyline?: Array<[number, number]>;
  route_coords?: Array<[number, number]>;
};

export function toRunRow(a: AnyObj, userId: string): GarminRunRow | null {
  const summary = (a.summary && typeof a.summary === "object") ? (a.summary as AnyObj) : a;
  const type = activityTypeOf(a);
  if (!type.includes("RUNNING")) return null; // RUNNING · TREADMILL_RUNNING · TRAIL_RUNNING · TRACK_RUNNING 등

  const distanceMeters = num(summary.distanceInMeters ?? a.distanceInMeters);
  const durationSec = Math.round(num(summary.durationInSeconds ?? a.durationInSeconds));
  if (!(distanceMeters > 0) || !(durationSec > 0)) return null;

  // activityDetails 푸시의 summaryId 는 "<activityId>-detail" 형태일 수 있다 → activities 푸시와 같은 키로 합친다
  const rawId = a.activityId ?? summary.activityId ?? a.summaryId ?? summary.summaryId;
  const activityId = rawId == null ? "" : String(rawId).replace(/-detail$/i, "");
  const startSec = num(summary.startTimeInSeconds ?? a.startTimeInSeconds);
  const offsetSec = num(summary.startTimeOffsetInSeconds ?? a.startTimeOffsetInSeconds);
  const runDate = startSec > 0
    ? new Date((startSec + offsetSec) * 1000).toISOString().slice(0, 10)
    : new Date().toISOString().slice(0, 10);

  const title = String(a.activityName ?? summary.activityName ?? "").trim();
  const hr = Math.round(num(summary.averageHeartRateInBeatsPerMinute ?? a.averageHeartRateInBeatsPerMinute));
  const notes = [title || "가민 러닝", hr > 0 ? `평균 심박 ${hr}bpm` : ""]
    .filter(Boolean).join(" · ").slice(0, 300);

  const deviceName = cleanDeviceName(summary.deviceName ?? a.deviceName ?? "");
  const startedAt = startSec > 0 ? new Date(startSec * 1000).toISOString() : null;

  const row: GarminRunRow = {
    user_id: userId,
    run_date: runDate,
    distance_km: Math.round(distanceMeters / 10) / 100,
    duration_sec: durationSec,
    source: "garmin",
    external_id: `garmin:${activityId || `${startSec}:${distanceMeters}`}`,
    notes,
    activity_type: normalizeActivityType(type),
  };
  // 기기명·시작 시각은 값이 있을 때만 키를 넣는다 — 없으면 upsert ON CONFLICT DO UPDATE 가
  // 그 컬럼을 건드리지 않아 기존에 저장된 기기명·시각이 보존된다.
  if (deviceName) row.device_name = deviceName;
  if (startedAt) row.started_at = startedAt;
  // 샘플이 있는 activityDetails 푸시에서만 route_polyline·route_coords 키를 넣는다.
  // (키가 없으면 upsert 의 ON CONFLICT DO UPDATE 가 그 컬럼을 건드리지 않아 기존 경로가 보존된다)
  // 두 값은 같은 raw 점에서 나오므로 항상 짝으로 넣는다(한쪽만 있으면 빠진 키가 null 로 채워질 위험).
  try {
    const route = extractNormalizedRoute(a);
    const coords = extractRouteCoords(a);
    if (route && coords) {
      row.route_polyline = route;
      row.route_coords = coords;
    }
  } catch (e) {
    console.error("garmin-webhook route extract:", e instanceof Error ? e.message : String(e));
  }
  return row;
}

/** 신규 러닝 반영 푸시 발송 (send-push 호출, 베스트 에포트 — 실패해도 웹훅 응답에 영향 없음)
 *  · 문구: "ERC · 러닝 기록 도착" / "${km}km 러닝이 반영됐어요. 어떤 신발에 추가할까요?"
 *  · 딥링크: /?assign_gear=<run_id> — 앱이 열리면 '어떤 신발에 추가할까요?' 신발 선택 시트가 열린다 */
async function notifyGarminSynced(
  supabaseUrl: string,
  serviceKey: string,
  userId: string,
  runs: Array<{ distance_km: number }>,
  assignRunId?: string | null,
) {
  try {
    const km = Math.round(runs.reduce((s, r) => s + Number(r.distance_km || 0), 0) * 100) / 100;
    const body = runs.length > 1
      ? `${runs.length}건(${km}km) 러닝이 반영됐어요. 어떤 신발에 추가할까요?`
      : `${km}km 러닝이 반영됐어요. 어떤 신발에 추가할까요?`;
    const url = assignRunId ? `/?assign_gear=${encodeURIComponent(assignRunId)}` : "./index.html?assign_gear=latest";
    const res = await fetch(`${supabaseUrl}/functions/v1/send-push`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Authorization": `Bearer ${serviceKey}`,
        "apikey": serviceKey,
      },
      body: JSON.stringify({
        user_id: userId,
        category: "garmin_sync",
        title: "ERC · 러닝 기록 도착",
        body,
        url,
        tag: "garmin_sync",
      }),
      signal: AbortSignal.timeout(8000),
    });
    if (!res.ok) console.error("garmin-webhook send-push status:", res.status);
  } catch (e) {
    console.error("garmin-webhook send-push failed:", e instanceof Error ? e.message : String(e));
  }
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
          // 연결 해제 시 경로 데이터(지도 배경 좌표 · 실루엣)도 함께 삭제
          await admin.from("runs")
            .update({ route_coords: null, route_polyline: null })
            .eq("user_id", c.user_id);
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

    // 3) 러닝만 추려 멱등 upsert (같은 external_id 가 한 payload 에 두 번 오면 GPS 가 있는 쪽을 남기고
    //    기기명 · 시작 시각 · 운동 유형은 빈 쪽을 다른 쪽 값으로 채운다)
    type RunRow = GarminRunRow;
    const hasRoute = (r: RunRow) =>
      Array.isArray(r.route_polyline) && r.route_polyline!.length >= 2 &&
      Array.isArray(r.route_coords) && r.route_coords!.length >= 2;
    const hasDevice = (r: RunRow) => typeof r.device_name === "string" && r.device_name.length > 0;
    const hasStarted = (r: RunRow) => typeof r.started_at === "string" && r.started_at.length > 0;
    const mergeRunRow = (a: RunRow, b: RunRow): RunRow => {
      const primary = (hasRoute(b) && !hasRoute(a)) ? b : a;
      const other = primary === a ? b : a;
      const out: RunRow = { ...primary };
      if (!hasRoute(out) && hasRoute(other)) {
        out.route_polyline = other.route_polyline;
        out.route_coords = other.route_coords;
      }
      if (!hasDevice(out) && hasDevice(other)) out.device_name = other.device_name;
      if (!hasStarted(out) && hasStarted(other)) out.started_at = other.started_at;
      if (!out.activity_type && other.activity_type) out.activity_type = other.activity_type;
      if ((!out.notes || !out.notes.trim()) && other.notes) out.notes = other.notes;
      return out;
    };
    const byExt = new Map<string, RunRow>();
    const matchedGids = new Set<string>();
    for (const a of items) {
      const gid = String(a.userId ?? "");
      const userId = map.get(gid);
      if (!userId) continue;
      matchedGids.add(gid);
      const row = toRunRow(a, userId);
      if (!row) continue;
      const prev = byExt.get(row.external_id);
      byExt.set(row.external_id, prev ? mergeRunRow(prev, row) : row);
    }
    const rows = [...byExt.values()];

    // 3-1) 이미 있던 external_id 를 먼저 확인 → "신규 반영"만 푸시 알림 대상
    let newRows: typeof rows = [];
    let newRunRefs: Array<{ user_id: string; distance_km: number; id: string | null; at: string }> = [];
    if (rows.length) {
      const ids = rows.map((r) => r.external_id);
      const { data: existing, error: exErr } = await admin.from("runs")
        .select("external_id").in("external_id", ids);
      if (exErr) console.error("garmin-webhook existing runs:", exErr.message);
      const have = new Set((existing ?? []).map((r: { external_id: string }) => String(r.external_id)));
      newRows = rows.filter((r) => !have.has(r.external_id));

      // 중요: 경로(route_polyline·route_coords) · 기기명(device_name) · 시작시각(started_at) 유무가
      //   다른 행은 배열을 나눠 upsert 한다. 한 배열에 서로 다른 키를 섞으면 PostgREST 가 빠진 키를
      //   null 로 채워, 요약 전용 activities 푸시가 이미 저장된 경로·기기명을 지울 수 있다.
      const buckets = new Map<string, RunRow[]>();
      for (const r of rows) {
        const sig = `${hasRoute(r) ? 1 : 0}${hasDevice(r) ? 1 : 0}${hasStarted(r) ? 1 : 0}`;
        const arr = buckets.get(sig) ?? [];
        arr.push(r);
        buckets.set(sig, arr);
      }
      let failed = false;
      for (const batch of buckets.values()) {
        const { error } = await admin.from("runs").upsert(batch, { onConflict: "external_id" });
        if (error) {
          console.error("garmin-webhook runs upsert:", error.message);
          failed = true;
        }
      }
      if (failed) newRows = [];

      // 기기명이 없는 가민 푸시(예: 요약 전용)는 기기명이 비어 있는 행만 'Garmin' 으로 보완한다.
      //   device_name is null 조건이라 이미 저장된 실제 모델명은 절대 덮어쓰지 않는다.
      const noDeviceIds = rows.filter((r) => !hasDevice(r)).map((r) => r.external_id);
      if (noDeviceIds.length) {
        const { error: devErr } = await admin.from("runs")
          .update({ device_name: "Garmin" })
          .in("external_id", noDeviceIds)
          .eq("source", "garmin")
          .is("device_name", null);
        if (devErr) console.error("garmin-webhook device fallback:", devErr.message);
      }

      // 신규 반영된 러닝의 DB id 확보 → 푸시 딥링크 ?assign_gear=<run_id> 에 사용
      if (newRows.length) {
        const newExtIds = newRows.map((r) => r.external_id);
        const { data: saved, error: savedErr } = await admin.from("runs")
          .select("id,external_id").in("external_id", newExtIds);
        if (savedErr) console.error("garmin-webhook saved run ids:", savedErr.message);
        const idByExt = new Map((saved ?? []).map((x: { id: string; external_id: string }) => [String(x.external_id), String(x.id)]));
        newRunRefs = newRows.map((r) => ({
          user_id: r.user_id,
          distance_km: r.distance_km,
          id: idByExt.get(r.external_id) ?? null,
          at: r.started_at ?? "",
        }));
      }
    }
    // 3-2) v1.16) 비러닝 활동 → cross_training_logs 멱등 upsert (러닝 순위표·러닝화 선택 푸시와 무관)
    const crossByExt = new Map<string, GarminCrossRow>();
    for (const a of items) {
      const gid = String(a.userId ?? "");
      const userId = map.get(gid);
      if (!userId) continue;
      const row = toCrossRow(a, userId);
      if (!row) continue;
      const prev = crossByExt.get(row.external_id);
      crossByExt.set(row.external_id, prev ? mergeCrossRow(prev, row) : row);
    }
    const crossRows = [...crossByExt.values()];
    if (crossRows.length) {
      // 키 유무가 다른 행(요약 푸시 ↔ 상세 푸시)은 배열을 나눠 upsert — 빠진 키가 null 로 덮어쓰지 않게
      const crossBuckets = new Map<string, GarminCrossRow[]>();
      for (const r of crossRows) {
        const sig = `${hasCrossFloors(r) ? 1 : 0}${hasCrossDevice(r) ? 1 : 0}${hasCrossStarted(r) ? 1 : 0}`;
        const arr = crossBuckets.get(sig) ?? [];
        arr.push(r);
        crossBuckets.set(sig, arr);
      }
      for (const batch of crossBuckets.values()) {
        const { error } = await admin.from("cross_training_logs").upsert(batch, { onConflict: "external_id" });
        if (error) console.error("garmin-webhook cross_training_logs upsert:", error.message);
      }
      const noDevCross = crossRows.filter((r) => !hasCrossDevice(r)).map((r) => r.external_id);
      if (noDevCross.length) {
        const { error: cdevErr } = await admin.from("cross_training_logs")
          .update({ device_name: "Garmin" })
          .in("external_id", noDevCross)
          .eq("source", "garmin")
          .is("device_name", null);
        if (cdevErr) console.error("garmin-webhook cross device fallback:", cdevErr.message);
      }
      console.log(`garmin-webhook cross: rows=${crossRows.length} sports=${crossRows.map((r) => r.sport_id).join(",")}`);
    }

    if (matchedGids.size) {
      await admin.from("garmin_connections").update({ last_synced_at: new Date().toISOString() })
        .in("garmin_user_id", [...matchedGids]);
    }

    // 4) 후속 작업(토큰 자동 갱신 점검 + 신규 러닝 푸시) — 응답을 막지 않게 백그라운드로
    const matchedUserIds = [...new Set([...map.values()])];
    const followUp = (async () => {
      for (const userId of matchedUserIds) {
        try {
          const r = await refreshGarminConnection(admin, userId);
          if (r.refreshed) console.log(`garmin-webhook token refreshed user=${userId.slice(0, 8)}…`);
          else if (r.status === "reconnect_required") console.log(`garmin-webhook reconnect_required user=${userId.slice(0, 8)}…`);
        } catch (e) {
          console.error("garmin-webhook token refresh failed:", e instanceof Error ? e.message : String(e));
        }
      }
      const byUser = new Map<string, Array<{ distance_km: number; id: string | null; at: string }>>();
      for (const r of newRunRefs) {
        const arr = byUser.get(r.user_id) ?? [];
        arr.push(r);
        byUser.set(r.user_id, arr);
      }
      for (const [userId, list] of byUser) {
        // 여러 건이면 가장 최근 기록으로 딥링크 (앱의 신발 선택 시트가 그 기록을 배정)
        const sorted = list.slice().sort((a, b) => String(a.at || "").localeCompare(String(b.at || "")));
        const latest = sorted[sorted.length - 1];
        await notifyGarminSynced(SUPABASE_URL, SERVICE_KEY, userId, list, latest ? latest.id : null);
      }
    })();

    // Supabase Edge Runtime 은 응답 후에도 waitUntil 작업을 계속 실행한다.
    // deno-lint-ignore no-explicit-any
    const er = (globalThis as any).EdgeRuntime;
    if (er && typeof er.waitUntil === "function") er.waitUntil(followUp);
    else await followUp;

    console.log(`garmin-webhook: items=${items.length} matched=${map.size} runs=${rows.length} new=${newRows.length} cross=${crossRows.length} route=${rows.filter((r) => r.route_polyline).length} coords=${rows.filter((r) => r.route_coords).length} device=${rows.filter((r) => r.device_name).length} started=${rows.filter((r) => r.started_at).length}`);
  } catch (e) {
    console.error("garmin-webhook:", e instanceof Error ? e.message : String(e));
  }
  return ok();
});
