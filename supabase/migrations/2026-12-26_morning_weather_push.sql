-- =====================================================================
-- ERC — 아침 날씨 푸시 (매일 08:00 KST · 부산 강서구 에코델타시티) 옵트인 (2026-12-26 · v1.14)
-- =====================================================================
-- · 기존 알림 카테고리 컬럼 규칙(notification_preferences · regular_run_reminders / crew_social /
--   inquiry_replies / garmin_sync)과 동일하게 morning_weather boolean 컬럼을 추가한다.
-- · 기본값 false (아무도 자동으로 받지 않는다) — 설정 → 앱 설정 '아침 날씨 알림' 을 직접 켠 사람만.
-- · RLS: authenticated 는 본인 행(user_id = auth.uid())만 select / insert / update.
--   anon 은 어떤 권한도 없다 (revoke all).
-- · 발송 대상 판정(morning-weather-notify Edge Function · service_role):
--     notification_preferences.morning_weather = true
--     and notification_preferences.push_enabled = true
--     and push_subscriptions.is_active = true (구독 1개 이상)
-- · 스케줄러: supabase/migrations/2026-12-26_morning_weather_push_cron.sql
--     pg_cron 'erc-morning-weather-notify' — 매일 08:00 KST (23:00 UTC)
-- =====================================================================

-- 1) 옵트인 컬럼 -------------------------------------------------------------
alter table public.notification_preferences
  add column if not exists morning_weather boolean not null default false;

comment on column public.notification_preferences.morning_weather is
  '아침 날씨 푸시(매일 08:00 KST · 에코델타시티 기온·강수·미세먼지) 수신 여부 — 기본 OFF. 본인 행만 수정 가능.';

-- 2) RLS · 권한 확인·보강 (본인 행만 · anon 차단) ------------------------------
alter table public.notification_preferences enable row level security;

drop policy if exists "notification_preferences_own_select" on public.notification_preferences;
create policy "notification_preferences_own_select" on public.notification_preferences
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "notification_preferences_own_insert" on public.notification_preferences;
create policy "notification_preferences_own_insert" on public.notification_preferences
  for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "notification_preferences_own_update" on public.notification_preferences;
create policy "notification_preferences_own_update" on public.notification_preferences
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

revoke all on public.notification_preferences from anon;
revoke truncate, references, trigger on public.notification_preferences from anon, authenticated;
grant select, insert, update on public.notification_preferences to authenticated;
grant select, insert, update, delete on public.notification_preferences to service_role;

notify pgrst, 'reload schema';
