# ERC 에코러닝크루 iOS 앱 — Mac에서 빌드 · TestFlight 제출 가이드

이 저장소의 Linux 작업 환경에서는 Xcode/macOS IPA 빌드가 불가능하므로, **귀국 후 Mac에서 바로 빌드·TestFlight 제출할 수 있는 완성 스캐폴드**만 준비해 두었다.

## 0. 준비물

- macOS + **Xcode 16 이상** (App Store Connect에 앱 업로드)
- **Node.js 20 LTS 이상** (`node -v`)
- CocoaPods (`sudo gem install cocoapods` 또는 `brew install cocoapods`)
- **Apple Developer Program(유료, 연 99달러) 멤버십** — iOS 배포/APNs/HealthKit/Apple 로그인에 필요
- App Store Connect에 앱 레코드 1개 (Bundle ID `kr.erc.runningclub`)

## 1. Capacitor 프로젝트 생성

```bash
cd erc-site/mobile
npm install
npx cap add ios
npx cap sync ios
```

> `capacitor.config.ts` 의 `webDir` 는 `../web` 이라서, `npx cap sync ios` 할 때마다
> `erc-site/web/` (gh-pages 라이브와 동일한 정적 웹앱)이 iOS 번들로 복사된다.
> 웹앱을 수정하고 push 했다면 Mac에서 `npx cap sync ios` → Xcode 빌드만 다시 하면 된다.

## 2. Xcode에서 1회 설정 (ios/App/App.xcodeproj)

### 2-1. Signing & Capabilities — App 타겟

1. `Team`: Apple Developer 팀 선택
2. `Bundle Identifier`: `kr.erc.runningclub`
3. `+ Capability`:
   - **HealthKit**
   - **Push Notifications**
   - **Background Modes** → `Remote notifications` 체크

### 2-2. 로컬 플러그인 파일 추가 (HealthKit)

Xcode 좌측 Project Navigator 의 **App** 그룹(또는 App 폴더)에 아래 두 파일을 우클릭 → *Add Files to "App"…* 로 추가한다 (Copy items if needed 체크, App 타겟 Target Membership 체크):

- `mobile/ios-plugin/ERCHealthKitPlugin.swift` — HealthKit 읽기·경로·심박 조회 로컬 플러그인(`jsName: ERCHealthKit`)
- `mobile/ios-plugin/MainViewController.swift` — Capacitor 7 에서 로컬 플러그인을 등록하는 `CAPBridgeViewController` 서브클래스

### 2-3. Main.storyboard 연결 (중요 — Capacitor 7)

`ios/App/App/Base.lproj/Main.storyboard` 를 텍스트로 열어(또는 Xcode Identity Inspector) Bridge View Controller 의 custom class 를 바꾼다:

- 변경 전: `customClass="CAPBridgeViewController" customModule="Capacitor"` (또는 customClass 없음)
- 변경 후: `customClass="MainViewController" customModule="App"`

```xml
<viewController id="BYZ-38-t0r" customClass="MainViewController" customModule="App" sceneMemberID="viewController"/>
```

> 이 연결이 없으면 앱이 `MainViewController` 를 띄우지 않아 `ERCHealthKitPlugin` 이 "plugin is not implemented on ios" 로 보인다.

### 2-4. Info.plist · Entitlements

- `ios-setup/Info.plist.additions.md` 의 키를 `ios/App/App/Info.plist` 에 추가:
  - `NSHealthShareUsageDescription` (광고·마케팅 미사용 명시 — 그대로 유지할 것)
  - (선택) `UIBackgroundModes` → `remote-notification`
- `ios/App/App/App.entitlements` (Capacitor 가 만들어 둔 파일) 에 `ios-setup/ERC.entitlements` 의 키를 병합:
  - `com.apple.developer.healthkit` = `YES`
  - `com.apple.developer.healthkit.access` = `[]`
  - `aps-environment` = `development` (TestFlight) / App Store Archive 배포 시 `production`

## 3. APNs 키 (네이티브 푸시 발송용)

`@capacitor/push-notifications` 는 iOS 에서 **APNs 디바이스 토큰**을 받아 `native_push_tokens` 테이블에 저장한다.
실제 푸시 "발송"은 아직 서버가 없으므로(아래 참고) APNs 키를 발급만 해 둔다:

1. Apple Developer → Certificates, Identifiers & Profiles → **Keys** → `+`
2. 이름 `ERC Push Key`, **Apple Push Notifications service (APNs)** 체크 → `.p8` 파일 1회 다운로드 (Key ID 기억, Team ID 확인)
3. Supabase Edge Function Secrets 에 추가할 예정(아직 미구현): `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_BUNDLE_ID=kr.erc.runningclub`, `APNS_PRIVATE_KEY`(p8 내용)
   - 웹 푸시(VAPID, `send-push` 함수)는 **지금 바로 동작**한다. iOS 앱 푸시는 APNs 발송 Edge Function 을 추가로 붙여야 한다(스캐폴드 범위 밖).

## 4. 빌드 · TestFlight 업로드

```bash
cd erc-site/mobile
npx cap sync ios
npx cap open ios
```

1. Xcode 상단에서 **Any iOS Device (arm64)** 선택
2. 실기기(서명된 iPhone)에서 먼저 Run — HealthKit 권한 팝업에서 **모두 켜기**, 설정 > 운동 자동 연동 > `Apple 건강 (HealthKit)` → `연동하기 ›` → 러닝이 랭킹에 반영되는지 확인
3. **Product → Archive** → Organizer → **Distribute App → App Store Connect → Upload**
4. App Store Connect → TestFlight → 빌드 처리 후 심사용/내부 테스트 초대

## 5. App Store 심사 대비 체크

- **4.2 Minimum Functionality(웹 껍데기 금지)**: 네이티브 HealthKit 동기화(Apple 건강 읽기) + 네이티브 푸시 권한/토큰 등록 + 회원 탈퇴가 네이티브 앱에 포함되어 단순 웹 래퍼가 아니다.
- **5.1.1(v) 계정 삭제**: 설정 > 계정 > **회원 탈퇴** → `"탈퇴"` 입력 → `영구 탈퇴하기` → `delete-account` Edge Function 이 본인 데이터와 `auth.users` 계정을 완전 삭제.
- **5.1.3 HealthKit**: `NSHealthShareUsageDescription` 에 광고·마케팅 미사용 명시. HealthKit 데이터는 랭킹 반영에만 사용.
- **4.8 Sign in with Apple**: 앱에 카카오·Google 같은 제3자 소셜 로그인이 있으므로 Apple 로그인 버튼을 함께 제공해야 한다.
  - 웹앱에 Apple 로그인 버튼과 Supabase `apple` provider 코드는 이미 있다.
  - 활성화에는 **Apple Developer Program 가입 후** Services ID·Team ID·Key ID·`.p8` 키 생성 → Supabase Auth → Providers → Apple 활성화(return URL `https://kmkokevukiwckbyrtcjw.supabase.co/auth/v1/callback`)가 필요하다.
  - iOS 에서 Apple 로그인을 네이티브로 쓰려면 `@capacitor/social-login` 등 대신 웹 OAuth 리디렉트(`ASWebAuthenticationSession`) 방식을 쓰거나, 후속으로 네이티브 Apple Sign-In 플러그인을 추가한다.
- **계정 심사 메모 예시**: "테스트 계정: Apple로 로그인 / 또는 운영진이 제공한 카카오 테스트 계정" — 심사용 계정을 준비한다.

## 6. 알려진 범위 한계

- Android(Health Connect)는 이 스캐폴드에 없다 (`package.json` 의 `@capacitor/ios` 만 포함).
- iOS 네이티브 푸시 **발송**(APNs) Edge Function 은 APNs `.p8` 키 발급 후 별도 작업이 필요하다.
- Apple 로그인 활성화는 Apple Developer Program(유료) 가입 전까지 보류 상태다.
- HealthKit 경로(route)는 `runs` 테이블에 별도 컬럼이 없어 현재는 반환값에만 포함된다(거리·시간·심박·칼로리·날짜·메모가 기록됨).
