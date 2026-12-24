# ERC 에코러닝크루 — iOS 앱 (Capacitor 7) 스캐폴드

`erc-site/web/` 의 웹앱을 Capacitor 로 감싼 iOS 앱 프로젝트다.

| 파일 | 역할 |
|---|---|
| `capacitor.config.ts` | `appId: kr.erc.runningclub`, `appName: ERC 에코러닝크루`, `webDir: ../web` |
| `ios-plugin/ERCHealthKitPlugin.swift` | HealthKit 읽기 전용 로컬 플러그인 (`HKWorkoutType` 러닝 거리·시간·심박·칼로리·경로) |
| `ios-plugin/MainViewController.swift` | Capacitor 7 로컬 플러그인 등록 (`bridge?.registerPluginInstance`) |
| `src/healthkit-bridge.js` | 플러그인 JS 래퍼 (`syncHealthKitRunningWorkouts`, `workoutToRunRow`) |
| `src/native-push.js` | `@capacitor/push-notifications` 래퍼 → `native_push_tokens` upsert |
| `ios-setup/BUILD_ON_MAC.md` | Mac에서 `npm install → cap add ios → cap sync → Xcode 서명 → TestFlight` 단계 |
| `ios-setup/Info.plist.additions.md` | `NSHealthShareUsageDescription` 등 |
| `ios-setup/ERC.entitlements` | HealthKit + Push Notifications entitlement |

웹앱(`web/index.html`)에는 이미 Capacitor 네이티브 감지 훅이 들어 있다:
- `ERC_IS_NATIVE = window.Capacitor?.isNativePlatform?.()`
- iOS 앱에서만 `설정 > 운동 자동 연동 > Apple 건강 (HealthKit)` 이 `ERCHealthKit` 플러그인을 호출해 권한 요청 → 러닝 동기화(`runs.source = 'apple_health'`, `external_id = 'apple_health:<uuid>'`).
- iOS 앱에서만 `알림 설정` 마스터 스위치가 `@capacitor/push-notifications` 로 권한 요청·토큰 등록(`native_push_tokens`).
- 웹 브라우저에서는 기존처럼 "앱 연동 예정" 안내를 유지한다.
