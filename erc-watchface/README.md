# ERC (에코러닝크루) 가민 워치페이스 — Connect IQ (Monkey C) · v11

에코러닝크루 공식 팔레트로 만든 **가민 커넥트 IQ 워치페이스** 프로젝트입니다.
포러너 965(454×454 AMOLED)를 기준으로 설계했고, 955·265·265s·255·255s·fenix 7/7 Pro/8 47mm·venu 3에서 같은 레이아웃이 화면 크기에 맞춰 자동 스케일됩니다.

![ERC 워치페이스 v11 미리보기](erc-watchface-preview.png)

> 승인된 v11 시안 원본: `erc-watchface-preview-v11.png` (`erc-watchface-preview.png`와 같은 이미지)

---

## 1. 화면 구성 (v11 — 클린·매트·누메릭)

100% 독자 ERC 디자인입니다. **바깥 테두리 호·틱 눈금·가운데 막대 그래프는 넣지 않았습니다** (저작권 안전).

```
                  (배터리) 71%                        ← 상단 중앙 (y=50)
          12/24 THU              ( 심박 링 )          ← 왼쪽 위 큰 날짜 (x=66, y=108)
          65.5 km  (게이지 사람) 98   (  ♥ 71  )      ← 이번 달 거리 + 바디배터리 (x=44, y=157)
                 13:59                     ⊕ 46       ← 초대형 시간 (time_cx=205, cy=236) + 리커버리
        STEPS     |     VO2     |     TEMP            ← 하단 3칸 (라벨 y=306, 값 y=335)
         2480     |      47     |     17°C
              ( ERC · #12 / 28 )                     ← 맨 아래 배지 (y=396, 212×40)
```

### 공식 팔레트
| 역할 | 색 | HEX |
|---|---|---|
| 배경 (Ink Black) | ■ | `#0A0B10` |
| 기본 포인트 (Dusty Peach) — 날짜 일, km, 바디배터리·리커버리·심박 아이콘, VO2 라벨, 하단 배지 | ■ | `#F2B8A7` |
| 기본 텍스트 (Sail) — 시간, 날짜 월/요일, 배터리 %, 심박수, 값 | ■ | `#F5F1EA` |
| 보조 라벨 (Warm Grey) — `km`, 배터리 테두리, 라벨, AM/PM | ■ | `#999FA6` |
| 구분선·심박 트랙 링 | ■ | `#23252D` |

### 각 숫자의 출처
| 표시 | 출처 | 지원 안 되면 |
|---|---|---|
| `65.5` (이번 달 km) | Supabase Edge Function `watch-summary` (30분 주기 백그라운드 동기화 결과를 앱 저장소에 캐시) | `--` |
| `#12 / 28` (크루 순위) | 위 `watch-summary` 응답의 `rank`, `total_members` | `#-- / --` |
| 배터리 `71%` | `Toybox.System.getSystemStats().battery` | `--%` |
| 날짜 `12/24 THU` | `Toybox.Time.Gregorian.info()` | — |
| 바디배터리 `98` | `Toybox.SensorHistory.getBodyBatteryHistory()` 최신 샘플 (0~100, API 3.3.0+) | `--` |
| 심박 `♥ 71` + 링 | `Toybox.ActivityMonitor.getHeartRateHistory()` → 없으면 `Toybox.SensorHistory.getHeartRateHistory()` (링 호는 190 bpm 기준 비율) | `--` |
| 리커버리 `46` | `Toybox.ActivityMonitor.getInfo().timeToRecovery` (마지막 운동 후 회복 시간, 시간 단위, API 3.3.0+) | `--` |
| 걸음 `2480` | `Toybox.ActivityMonitor.getInfo().steps` | `--` |
| `VO2 47` | `Toybox.UserProfile.getProfile().vo2maxRunning` | `--` |
| 기온 `17°C` | `Toybox.Weather.getCurrentConditions().temperature` → 없으면 `SensorHistory.getTemperatureHistory()` | `--°C` |
| 칼로리 | `Toybox.ActivityMonitor.getInfo().calories` | `--` |
| 주간 거리 | `Toybox.ActivityMonitor.getHistory()` 일별 `distance`(cm) 최근 7일 합산 | `--` |

모든 API 호출은 `has` 검사 후 사용하고, 값이 없거나 기기에서 지원하지 않으면 `--`로 안전하게 표시합니다.
글자가 칸을 넘칠 때는 `dc.getTextWidthInPixels()`로 폭을 재어 한 단계 작은 내장 폰트로 자동 전환합니다.

### 저전력 / AOD (AMOLED 번인 보호)
- `onEnterSleep()`에서 저전력 모드로 전환 → **어두운 팔레트**(시간 `#6E6B66`, 날짜 `#4A4D53`, km는 선택한 포인트 색의 어두운 버전)로 날짜·km·시간만 표시
- 매분 분(`min % 4`)에 따라 **2px 픽셀 시프트**(우 → 우하 → 하 → 좌표)로 번인 방지
- `onPartialUpdate()`는 시간 영역만 `setClip()` 후 다시 그려 전력 소모를 최소화

---

## 2. 사용자 설정 (Garmin Connect 앱 → 워치페이스 설정)

| Setting ID | 타입 | 기본값 | 설명 |
|---|---|---|---|
| `watchApiKey` | string | (빈 값) | ERC 앱에서 발급한 워치 API 키 (32자리 hex) |
| `apiBaseUrl` | string | `https://your-supabase-project.supabase.co/functions/v1/watch-summary` | 배포한 Edge Function 주소로 바꿔서 입력 |
| `monthlyGoalKm` | number | `100` | 월간 목표 km (하단 배지 `월 누적 km / 목표` 모드에 사용) |
| `accentTheme` | list | `0` | 포인트 색: `0`=ERC 피치 `#F2B8A7`, `1`=세일 화이트 `#F5F1EA`, `2`=민트 `#7EE0C3`, `3`=네온 옐로우 `#E9F571` |
| `bottomLeftField` | list | `0` | 하단 왼쪽 항목: `0`=걸음, `1`=VO2, `2`=기온, `3`=바디배터리, `4`=칼로리, `5`=주간 거리(최근 7일) |
| `bottomCenterField` | list | `1` | 하단 가운데 항목 (같은 목록) |
| `bottomRightField` | list | `2` | 하단 오른쪽 항목 (같은 목록) |
| `badgeMode` | list | `0` | 맨 아래 배지: `0`=ERC · 크루 순위(`ERC · #12 / 28`), `1`=ERC만, `2`=월 누적 km / 목표(`65.5 / 100 km`) |
| `use24Hour` | boolean | `true` | `true` = 24시간제(`13:59`), `false` = 12시간제(`1:59`, 리커버리 아래 `PM`) |

- 목록형 설정은 `properties.xml`의 속성이 `number` 타입이어야 합니다(Connect IQ 규칙).
- VO2 항목의 라벨만 포인트 색으로 강조되고, 나머지 라벨은 Warm Grey입니다.
- 배지 문구가 배지 폭을 넘으면 자동으로 공백을 줄인 축약형(`ERC·#12/28`)으로 바뀝니다.
- 글자 크기·간격은 454 기준 좌표에 `u = W / 454`를 곱해 다른 원형 기종에서도 같은 비율로 그려집니다.

---

## 3. 파일 구조

```
erc-watchface/
├── manifest.xml                     # Watch Face 앱, minApiLevel="4.1.0", 10개 기종, 권한 4종
├── monkey.jungle                    # Connect IQ 프로젝트 정의
├── README.md
├── erc-watchface-preview.png        # 900×900 포러너 965 목업 미리보기 (v11, 이 문서 상단 이미지)
├── erc-watchface-preview-v11.png    # 승인된 v11 시안 원본
├── tools/
│   └── generate_preview.py          # 미리보기 PNG 재생성 스크립트 (Python + Pillow)
├── resources/
│   ├── settings/
│   │   ├── properties.xml           # 9개 설정 기본값 (API 키·주소·목표·테마·하단 3칸·배지·24시간제)
│   │   └── settings.xml             # Garmin Connect 앱 설정 UI (목록형·불리언 포함)
│   ├── strings/strings.xml          # 앱 이름·설정 문구 (한국어)
│   └── drawables/
│       ├── drawables.xml
│       └── launcher_icon.png        # 512×512 런처 아이콘 (ERC)
└── source/
    ├── ERCWatchFaceApp.mc           # AppBase: 30분 Temporal Event 등록, onBackgroundData, onSettingsChanged
    ├── ERCBackgroundService.mc      # (:background) ServiceDelegate: watch-summary HTTPS GET → Background.exit
    └── ERCWatchFaceView.mc          # WatchFace: v11 풀 화면 레이아웃 + AOD/부분 업데이트 + 설정 읽기
```

> **참고 표기:** Connect IQ 매니페스트 스키마에서 최소 SDK 속성 이름은 `minSdkVersion`이 아니라 **`minApiLevel`** 입니다. 그래서 `manifest.xml`에는 `minApiLevel="4.1.0"`(Connect IQ SDK 4.1.0 이상)으로 적었습니다.

### 권한 (`manifest.xml`)
| 권한 | 용도 |
|---|---|
| `Background` | 30분 주기 temporal 이벤트로 `watch-summary` 동기화 |
| `Communications` | 백그라운드 서비스에서 Supabase Edge Function HTTPS GET |
| `SensorHistory` | 바디배터리 히스토리, 체온(기온 폴백)·심박 폴백 샘플 읽기 |
| `UserProfile` | 러닝 VO2max 읽기 |

> `ActivityMonitor`(걸음·칼로리·리커버리·주간 거리·심박 캐시)와 `Weather`(기온)는 별도 권한이 필요 없습니다.

---

## 4. 개발 환경 준비 (무료)

1. **VS Code** 설치 → 확장 탭에서 **Connect IQ (Monkey C)** 확장 설치 (`garmin.monkey-c`)
2. **Connect IQ SDK Manager** 설치 → SDK **4.1.0 이상**(최신 8.x 권장) 다운로드 후 "Set as current SDK"
3. SDK Manager에서 기기 프로필 다운로드(최소 `Forerunner 965`, 테스트할 기종 추가)
4. VS Code 명령 팔레트(`Ctrl+Shift+P` / `Cmd+Shift+P`) → **`Monkey C: Verify Installation`** 으로 환경 확인

---

## 5. 시뮬레이터에서 실행·테스트

1. VS Code에서 `erc-watchface/` 폴더를 프로젝트로 열기
2. 명령 팔레트 → **`Monkey C: Run`** (또는 `F5`) → **Forerunner 965** 선택
3. 시뮬레이터에서 워치페이스가 뜨면:
   - **설정값 넣기:** 시뮬레이터 메뉴 **`File → Edit Persistent Storage → Edit Application Properties data`** (`Ctrl+P`)에서 `watchApiKey`, `apiBaseUrl` 입력 → 저장
   - **설정 UI 테스트:** `Settings → Edit Settings` (또는 Connect IQ 앱)에서 포인트 색·하단 3칸·배지 모드·24시간제를 바꿔 보기 → `onSettingsChanged()`가 즉시 다시 그림
   - **백그라운드 동기화 즉시 실행:** 시뮬레이터 메뉴 **`Simulation → Background Events → Temporal Event`**
   - 통신 결과는 VS Code **DEBUG CONSOLE** 로그로 확인(실패 시 `Background.exit(-1~-4)` 또는 HTTP 코드가 돌아옵니다)
4. 시간·날짜·배터리·걸음 수·바디배터리·리커버리는 시뮬레이터의 `Simulation` 메뉴(Activity Data / Time / Sensor Data)에서 바꿔 가며 확인
5. AOD 확인: 시뮬레이터에서 저전력 전환(화면 꺼짐/손목 들기) 동작 시 어두운 팔레트와 픽셀 시프트가 보입니다

> 실제 워치에서의 백그라운드 실행은 **현재 선택된(활성) 워치페이스일 때만** 30분 주기로 돌아갑니다. 워치페이스를 바꾸거나 앱 설정을 바꾸면 `onSettingsChanged()`에서 다시 예약합니다.
>
> 일부 기기(예: fr255·fenix 7 등 구형 펌웨어)는 바디배터리 히스토리나 리커버리 값을 제공하지 않을 수 있습니다. 이때는 해당 숫자만 `--`로 표시됩니다.

---

## 6. Developer Key 생성 → `.prg` / `.iq` 빌드 → Connect IQ Store 업로드

### 6.1 Developer Key (RSA 4096)
- VS Code 명령 팔레트 → **`Monkey C: Generate Developer Key`**
- 생성된 `.der` 키는 **절대 잃어버리지 마세요.** 스토어 앱 업데이트 서명에 같은 키가 필요합니다.
- CLI로 만들려면:
  ```bash
  openssl genrsa -out developer_key.pem 4096
  openssl pkcs8 -topk8 -inform PEM -outform DER -in developer_key.pem -out developer_key.der -nocrypt
  ```

### 6.2 빌드
- **스토어 업로드용 `.iq`:** 명령 팔레트 → **`Monkey C: Export Project`** → 저장 위치 선택 → `erc-watchface.iq` 생성
- **실기기 직접 설치용 `.prg`:** 명령 팔레트 → **`Monkey C: Build for Device`** → 기종별 `.prg` 생성
  - 워치를 USB(대용량 저장소)로 연결 → `GARMIN/APPS/` 폴더에 `.prg` 복사 → 워치에서 워치페이스 선택
- CLI 예시:
  ```bash
  monkeyc -f monkey.jungle -o ERCWatchFace-fr965.prg -d fr965 -y developer_key.der -r
  ```

### 6.3 Connect IQ Store (무료) 업로드
1. [Garmin Developer Dashboard](https://developer.garmin.com/) 로그인 → **Upload an App**
2. `.iq` 파일 업로드 → 앱 이름/설명/스크린샷(`erc-watchface-preview.png` 사용 가능)/가격 **무료** 설정
3. **Beta**로 먼저 올리면 심사 전에도 본인·크루원이 먼저 설치해 볼 수 있습니다
4. 심사 승인(보통 1~3일) 후 Connect IQ 앱에서 설치

> 업로드 전 참고: 개인정보 처리방침 링크는 이미 등록한 `https://polo0966.github.io/erc/privacy.html`를 그대로 쓸 수 있습니다.

---

## 7. Supabase Edge Function `watch-summary` 연동

### 7.1 워치가 보내는 요청 / 받는 응답
```
GET {apiBaseUrl}?key={watchApiKey}
Accept: application/json
```
응답(200, JSON):
```json
{ "monthly_km": 65.5, "rank": 12, "total_members": 28, "name": "현준" }
```
- `watchApiKey`는 `erc-app/supabase/schema.sql`의 `public.watch_api_keys.api_key`(기본값: 32자리 hex)입니다.
- 실패 시: 키 없음/미설정 `-1`, 요청 예외 `-2`, JSON 아님 `-3`, 필드 없음 `-4`, HTTP 오류는 상태 코드(예: `401`, `404`)를 `Background.exit()`로 돌려보내고, 워치페이스는 **마지막 캐시 값을 유지**합니다.

### 7.2 Edge Function 예시 (Deno, `supabase/functions/watch-summary/index.ts`)
```ts
import { createClient } from "npm:@supabase/supabase-js@2";

const jsonHeaders = { "content-type": "application/json", "cache-control": "no-store" };

Deno.serve(async (req) => {
  const key = new URL(req.url).searchParams.get("key");
  if (!key) return new Response(JSON.stringify({ error: "missing key" }), { status: 400, headers: jsonHeaders });

  // service_role 키: RLS를 우회해 api_key → user_id를 찾고 크루 전체를 집계합니다.
  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );

  const { data: keyRow, error: keyErr } = await supabase
    .from("watch_api_keys").select("user_id").eq("api_key", key).maybeSingle();
  if (keyErr) return new Response(JSON.stringify({ error: keyErr.message }), { status: 500, headers: jsonHeaders });
  if (!keyRow) return new Response(JSON.stringify({ error: "invalid key" }), { status: 401, headers: jsonHeaders });

  // 이번 달 시작(한국 시간 기준)을 UTC ISO 문자열로 변환
  const kst = new Date(Date.now() + 9 * 3600 * 1000);
  const monthStart = new Date(Date.UTC(kst.getUTCFullYear(), kst.getUTCMonth(), 1) - 9 * 3600 * 1000).toISOString();

  const { data: member } = await supabase
    .from("club_members").select("club_id, club_nickname")
    .eq("user_id", keyRow.user_id).limit(1).maybeSingle();

  if (!member?.club_id) {
    return new Response(JSON.stringify({ monthly_km: 0, rank: null, total_members: 0, name: null }), { headers: jsonHeaders });
  }

  const { data: monthly } = await supabase
    .from("activities").select("user_id, converted_km")
    .eq("club_id", member.club_id).gte("started_at", monthStart);

  const totals = new Map<string, number>();
  for (const row of monthly ?? []) {
    totals.set(row.user_id, (totals.get(row.user_id) ?? 0) + Number(row.converted_km || 0));
  }

  const { count: totalMembers } = await supabase
    .from("club_members").select("*", { count: "exact", head: true }).eq("club_id", member.club_id);

  const myKm = totals.get(keyRow.user_id) ?? 0;
  let rank = 1;
  for (const [uid, km] of totals) if (uid !== keyRow.user_id && km > myKm) rank++;

  const { data: profile } = await supabase
    .from("profiles").select("display_name").eq("id", keyRow.user_id).maybeSingle();

  return new Response(JSON.stringify({
    monthly_km: Number(myKm.toFixed(1)),
    rank,
    total_members: totalMembers ?? totals.size,
    name: member.club_nickname ?? profile?.display_name ?? null,
  }), { headers: jsonHeaders });
});
```
배포:
```bash
supabase functions deploy watch-summary --no-verify-jwt
```
> `--no-verify-jwt`가 필요합니다. 워치는 Supabase JWT 대신 `?key=`만 보내기 때문입니다. (키 검증은 함수 안에서 `watch_api_keys` 조회로 합니다.)

### 7.3 설정 파일 요약
- 기본값: `resources/settings/properties.xml`
- 설정 화면: `resources/settings/settings.xml` + 문구 `resources/strings/strings.xml`
- 자세한 항목 표는 위 **2. 사용자 설정** 참고

실제 배포 후에는 `properties.xml`의 `apiBaseUrl` 기본값을 본인 Supabase 프로젝트 주소로 바꿔 두면 사용자가 따로 입력하지 않아도 됩니다.

---

## 8. 미리보기 이미지 재생성
```bash
cd erc-watchface
python3 tools/generate_preview.py     # → erc-watchface-preview.png (900×900)
```
- Python 3 + Pillow 필요, Linux 기본 폰트(`LiberationSans-Bold.ttf`, `LiberationSans-Regular.ttf`) 사용
- 값(시간·날짜·km·순위·배터리·심박·바디배터리·리커버리·걸음·기온·VO2max)은 스크립트 `draw_face()` 안에서 바꿀 수 있습니다.

## 9. 문제 해결
| 증상 | 확인 |
|---|---|
| km·순위·배지가 `--` | 시뮬레이터에서 `Application Properties`의 `watchApiKey`/`apiBaseUrl` 입력 여부, Edge Function 배포(`--no-verify-jwt`) 확인 |
| HTTP 401 | `watch_api_keys`에 해당 키가 있는지 확인 (ERC 앱 → 워치 연동) |
| HTTP 404 | `apiBaseUrl` 끝에 `/watch-summary`가 있는지 확인 |
| 심박 `--` | 손목 착용 중인지, 시뮬레이터 Activity Data의 Heart Rate 값 확인 |
| 바디배터리 `--` | 기기가 `SensorHistory.getBodyBatteryHistory`를 지원하는지, 시뮬레이터 Sensor Data에 Body Battery 값이 있는지 확인 |
| 리커버리 `--` | 최근 운동 기록이 있어야 `timeToRecovery` 값이 생깁니다(기기 펌웨어 지원 필요) |
| 기온 `--` | 워치가 폰과 연결돼 날씨 캐시가 있는지 확인(시뮬레이터는 Weather 설정에서 입력) |
| 설정 항목이 안 보임 | `settings.xml`의 `@Properties.*`·`@Strings.*` 철자와 `properties.xml`의 id 일치 확인 |
| 빌드 오류 `Permission ... required` | `manifest.xml`의 `<iq:permissions>` 4개(Background/Communications/SensorHistory/UserProfile)가 그대로 있는지 확인 |
