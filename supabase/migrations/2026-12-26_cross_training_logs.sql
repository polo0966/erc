-- =====================================================================
-- ERC · 다종목(비러닝) 운동 기록 — public.cross_training_logs (2026-12-26 · v1.16)
--   · 순수 러닝(public.runs)과 완전 분리 — 러닝 순위표(monthly_rankings · weekly_rankings)
--     · 러닝화(gear_id) 매칭 · CTL/ATL/TSB 계산에 절대 섞이지 않는다.
--   · Garmin 웹훅(garmin-webhook)이 비러닝 활동을 external_id = 'garmin:<activityId>' 로 멱등 upsert.
--   · 수동 추가(source='manual')는 본인이 직접 추가·삭제.
--   · SELECT: 로그인 크루원 전체(오늘운동 피드) · INSERT/UPDATE/DELETE: 본인 행만 · anon 차단.
-- =====================================================================
create table if not exists public.cross_training_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  activity_date date not null,
  started_at timestamptz,
  sport_id text not null check (sport_id in (
    'walk', 'hike', 'cycle', 'indoor_cycle', 'swim', 'stairs', 'elliptical', 'row',
    'strength', 'yoga', 'racket', 'ball', 'hiit', 'other'
  )),
  sport_label text not null,
  distance_km numeric(7,2) default 0 check (distance_km is null or distance_km >= 0),
  duration_sec int not null default 0 check (duration_sec >= 0),
  floors int check (floors is null or floors >= 0),
  eq_km numeric(6,2) not null default 0 check (eq_km >= 0),
  source text not null default 'garmin' check (source in ('garmin', 'manual')),
  external_id text unique,
  device_name text,
  notes text,
  created_at timestamptz not null default now()
);
create index if not exists idx_cross_training_logs_user_date on public.cross_training_logs (user_id, activity_date desc);
create index if not exists idx_cross_training_logs_date on public.cross_training_logs (activity_date desc);

alter table public.cross_training_logs enable row level security;

drop policy if exists "cross_training_logs_select_crew" on public.cross_training_logs;
create policy "cross_training_logs_select_crew" on public.cross_training_logs
  for select to authenticated using (true);

drop policy if exists "cross_training_logs_insert_own" on public.cross_training_logs;
create policy "cross_training_logs_insert_own" on public.cross_training_logs
  for insert to authenticated with check (user_id = auth.uid());

drop policy if exists "cross_training_logs_update_own" on public.cross_training_logs;
create policy "cross_training_logs_update_own" on public.cross_training_logs
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "cross_training_logs_delete_own" on public.cross_training_logs;
create policy "cross_training_logs_delete_own" on public.cross_training_logs
  for delete to authenticated using (user_id = auth.uid());

revoke all on public.cross_training_logs from anon;
revoke truncate, references, trigger on public.cross_training_logs from authenticated;
grant select, insert, update, delete on public.cross_training_logs to authenticated;
grant select, insert, update, delete on public.cross_training_logs to service_role;

comment on table public.cross_training_logs is '다종목(비러닝) 운동 기록 — 순수 러닝(runs·러닝 순위표)과 완전 분리 · Garmin 자동 수집 + 수동 추가 (2026-12-26 · v1.16)';
