// ERC iOS HealthKit 브리지 (Capacitor 로컬 플러그인 ERCHealthKit ↔ JS)
//  · 네이티브: ios-plugin/ERCHealthKitPlugin.swift (jsName = "ERCHealthKit")
//  · 웹 브라우저에서는 아무 것도 하지 않는다 (index.html 의 ERC_IS_NATIVE 게이트 참고).
//
// ※ 웹앱(index.html)은 빌드 도구 없이도 동작하도록 `window.Capacitor.Plugins.ERCHealthKit`
//    (또는 window.ERCHealthKit)을 직접 호출한다. 이 파일은 같은 플러그인을 타입/래퍼 형태로
//    쓰고 싶을 때(번들러 도입 시) 사용하는 동반 모듈이다.

import { Capacitor, registerPlugin } from '@capacitor/core';

export const ERCHealthKit = registerPlugin('ERCHealthKit');

export async function isHealthKitAvailable() {
  if (!Capacitor.isNativePlatform()) return false;
  try {
    const res = await ERCHealthKit.isAvailable();
    return !!(res && res.available);
  } catch (e) {
    return false;
  }
}

export async function requestHealthKitAuthorization() {
  if (!Capacitor.isNativePlatform()) return { granted: false };
  // 읽기 전용 — toShare(쓰기) 권한은 요청하지 않는다.
  return ERCHealthKit.requestAuthorization();
}

export async function syncHealthKitRunningWorkouts({ since, limit = 100 } = {}) {
  if (!Capacitor.isNativePlatform()) return [];
  const res = await ERCHealthKit.syncRunningWorkouts({ since, limit });
  return (res && res.workouts) || [];
}

/** HealthKit 운동 1건 → ERC runs 테이블 행 (index.html 의 매핑과 동일 규칙) */
export function workoutToRunRow(userId, w) {
  const km = Number(w.distanceKm != null ? w.distanceKm : (Number(w.distanceMeters || 0) / 1000));
  const sec = Number(w.durationSec != null ? w.durationSec : (w.duration || 0));
  const uuid = w.uuid || w.id || w.workoutId || '';
  if (!(km > 0) || !(sec > 0) || !uuid) return null;
  const dateStr = String(w.startDate || '').slice(0, 10) || new Date().toISOString().slice(0, 10);
  const hr = Math.round(Number(w.averageHeartRate || w.avgHeartRate || 0));
  return {
    user_id: userId,
    run_date: dateStr,
    distance_km: Math.round(km * 100) / 100,
    duration_sec: Math.round(sec),
    source: 'apple_health',
    external_id: 'apple_health:' + uuid,
    notes: [w.title || w.workoutName || 'Apple 건강 러닝', hr > 0 ? `평균 심박 ${hr}bpm` : '']
      .filter(Boolean).join(' · ').slice(0, 300),
  };
}

if (typeof window !== 'undefined' && Capacitor.isNativePlatform()) {
  window.ERCHealthKit = ERCHealthKit;
}

export default ERCHealthKit;
