-- =====================================================================
-- ERC (에코러닝크루) — 2026-12-25
--   1) Garmin OAuth 토큰 자동 갱신 상태 기록 (status / last_refresh_at / last_refresh_error)
--   2) 안전 상태 뷰(garmin_connection_status)에 상태·만료 시각 노출 (토큰 제외)
--   3) 회원 탈퇴(delete-account Edge Function, service_role)용 삭제 권한 보강
--   4) 네이티브 앱(Capacitor @capacitor/push-notifications) 푸시 토큰 테이블
-- idempotent — 여러 번 실행해도 안전
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) garmin_connections : 갱신 상태
-- ---------------------------------------------------------------------
alter table public.garmin_connections
  add column if not exists status text not null default 'active',
  add column if not exists last_refresh_at timestamptz,
  add column if not exists last_refresh_error text;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'garmin_connections_status_check'
      and conrelid = 'public.garmin_connections'::regclass
  ) then
    alter table public.garmin_connections
      add constraint garmin_connections_status_check
      check (status in ('active', 'reconnect_required'));
  end if;
end
$$;

-- ---------------------------------------------------------------------
-- 2) UI용 안전 상태 뷰 확장 (토큰 컬럼은 절대 포함하지 않는다)
--    ※ CREATE OR REPLACE VIEW 는 기존 컬럼 뒤에 새 컬럼을 추가하는 것만 허용
-- ---------------------------------------------------------------------
create or replace view public.garmin_connection_status as
select
  user_id,
  connected_at,
  last_synced_at,
  status,
  expires_at,
  refresh_token_expires_at,
  last_refresh_at
from public.garmin_connections
where user_id = auth.uid();

revoke all on public.garmin_connection_status from anon, authenticated;
grant select on public.garmin_connection_status to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 3) delete-account(service_role) — 탈퇴 시 본인 데이터 삭제 권한
-- ---------------------------------------------------------------------
grant select, insert, update, delete on public.runs to service_role;
grant select, update, delete on public.profiles to service_role;
grant select, delete on public.regular_run_rsvps, public.race_interests, public.gears to service_role;
grant select, delete on public.support_tickets to service_role;

-- ---------------------------------------------------------------------
-- 4) native_push_tokens : iOS/Android 네이티브 푸시 토큰 (Capacitor)
-- ---------------------------------------------------------------------
create table if not exists public.native_push_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  platform text not null check (platform in ('ios', 'android')),
  token text not null unique,
  device_info jsonb not null default '{}'::jsonb,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_native_push_tokens_user on public.native_push_tokens (user_id);

drop trigger if exists native_push_tokens_touch_updated_at on public.native_push_tokens;
create trigger native_push_tokens_touch_updated_at
  before update on public.native_push_tokens
  for each row execute function public.touch_updated_at();

alter table public.native_push_tokens enable row level security;

drop policy if exists "native_push_tokens_own_select" on public.native_push_tokens;
create policy "native_push_tokens_own_select" on public.native_push_tokens
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "native_push_tokens_own_insert" on public.native_push_tokens;
create policy "native_push_tokens_own_insert" on public.native_push_tokens
  for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "native_push_tokens_own_update" on public.native_push_tokens;
create policy "native_push_tokens_own_update" on public.native_push_tokens
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "native_push_tokens_own_delete" on public.native_push_tokens;
create policy "native_push_tokens_own_delete" on public.native_push_tokens
  for delete to authenticated using (user_id = auth.uid());

revoke all on public.native_push_tokens from anon;
grant select, insert, update, delete on public.native_push_tokens to authenticated;
grant select, insert, update, delete on public.native_push_tokens to service_role;
