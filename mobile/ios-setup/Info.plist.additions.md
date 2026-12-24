# Info.plist 추가 키 (Xcode → App → Info)

`npx cap add ios` 로 만든 `ios/App/App/Info.plist` 에 아래 키를 추가하거나 병합한다.
(Xcode: App 타겟 → Info 탭 → Custom iOS Target Properties)

## 필수 — HealthKit

| Key | Type | Value |
|---|---|---|
| `NSHealthShareUsageDescription` | String | `ERC 에코러닝크루가 Apple 건강의 러닝 운동 기록(거리·시간·심박·칼로리·경로)을 읽어 크루 랭킹에 반영하기 위해 사용합니다. 건강 데이터는 광고·마케팅에 절대 사용하지 않으며, 제3자에게 판매하거나 공유하지 않습니다.` |

> 읽기(`NSHealthShareUsageDescription`)만 요청한다. 쓰기 권한은 요청하지 않으므로 `NSHealthUpdateUsageDescription` 은 필요 없다.
> Apple 심사(5.1.3 HealthKit) 대응: "광고·마케팅 미사용" 문구를 반드시 유지할 것.

## 푸시 (APNs)

| Key | Type | Value |
|---|---|---|
| `UIBackgroundModes` | Array | `remote-notification` (선택 — 알림 수신만이면 없어도 동작) |

## 기존 키 확인 (Capacitor 가 기본 생성)

- `CFBundleDisplayName` = `ERC 에코러닝크루` (capacitor.config.ts `appName` 으로 생성됨)
- `NSAppTransportSecurity` — 웹앱이 HTTPS(Supabase·GitHub Pages)만 호출하므로 ATS 예외 불필요
- `NSCameraUsageDescription` 등 — 웹앱의 GPX 파일 선택은 파일 선택기(document picker)라 권한 문구 불필요

## XML 스니펫 (직접 편집 시)

```xml
<key>NSHealthShareUsageDescription</key>
<string>ERC 에코러닝크루가 Apple 건강의 러닝 운동 기록(거리·시간·심박·칼로리·경로)을 읽어 크루 랭킹에 반영하기 위해 사용합니다. 건강 데이터는 광고·마케팅에 절대 사용하지 않으며, 제3자에게 판매하거나 공유하지 않습니다.</string>
<key>UIBackgroundModes</key>
<array>
  <string>remote-notification</string>
</array>
```
