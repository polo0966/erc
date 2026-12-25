-- =====================================================================
-- 오늘운동 피드 — 기기명 · 운동 유형 · 시작 시각 (2026-12-26)
-- =====================================================================
-- · runs.device_name   : 가민 activityDetails/summary 푸시의 deviceName (예: 'Garmin Forerunner 965')
--                        · 없으면 웹훅이 source='garmin' 인 행에 한해 'Garmin' 으로 보완
--                        · 수동 입력 기록은 NULL → 앱 '오늘운동' 에서 '직접 입력' 으로 표시
-- · runs.activity_type : 가민 activityType 정규화 한국어 태그 ('러닝' | '트레드밀' | '트레일' | '트랙')
--                        · 수동 기록은 NULL → 앱에서 '러닝' 으로 표시
-- · runs.started_at    : 활동 시작 시각 (UTC timestamptz · 가민 startTimeInSeconds)
--                        · 앱 '오늘운동' 에서 KST HH:MM 표시. 없으면 NULL → 시각 표시 생략
-- · 세 컬럼 모두 nullable · 기존 행 무변경 · 요약 전용 푸시는 키를 싣지 않아 기존 값 보존.
-- =====================================================================

alter table public.runs add column if not exists device_name text;
alter table public.runs add column if not exists activity_type text;
alter table public.runs add column if not exists started_at timestamptz;

alter table public.runs drop constraint if exists runs_device_name_len;
alter table public.runs
  add constraint runs_device_name_len
  check (device_name is null or char_length(device_name) between 1 and 80);

alter table public.runs drop constraint if exists runs_activity_type_check;
alter table public.runs
  add constraint runs_activity_type_check
  check (activity_type is null or activity_type in ('러닝', '트레드밀', '트레일', '트랙'));

comment on column public.runs.device_name is
  '러닝 기기명 (예: Garmin Forerunner 965 · Apple Watch · Garmin). 수동 기록 NULL → 앱에서 직접 입력으로 표시';
comment on column public.runs.activity_type is
  '정규화 운동 유형 (러닝 | 트레드밀 | 트레일 | 트랙). 수동 기록 NULL → 앱에서 러닝으로 표시';
comment on column public.runs.started_at is
  '활동 시작 시각 (UTC timestamptz). 오늘운동 피드의 KST HH:MM 표시용';

create index if not exists idx_runs_run_date_created on public.runs (run_date, created_at);
