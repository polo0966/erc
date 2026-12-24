-- =====================================================================
-- ERC (에코러닝크루) — 2026-12-25
--   Strava OAuth 2.0 + 웹훅 자동 연동
--   1) strava_connections : 토큰은 Edge Function(service_role)만 읽고 쓴다.
--      anon / authenticated 에는 테이블 권한을 전혀 주지 않는다 (가민과 동일한 보안 구조).
--   2) strava_connection_status 안전 뷰 : 토큰 제외 · 로그인한 본인 행만 조회
--   3) runs 호환 : source='strava', external_id='strava:<activity_id>' 멱등 upsert
--      (기존 runs_external_id_key unique index 재사용 — 스키마 변경 없음)
--   4) delete-account(service_role) 삭제 권한
-- idempotent — 여러 번 실행해도 안전
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1) strava_connections
-- ---------------------------------------------------------------------
create table if not exists public.strava_connections (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  athlete_id bigint not null unique,
  access_token text not null,
  refresh_token text not null,
  expires_at timestamptz not null,
  scope text,
  status text not null default 'active'
    check (status in ('active', 'reconnect_required')),
  connected_at timestamptz not null default now(),
  last_synced_at timestamptz,
  last_refresh_at timestamptz,
  last_refresh_error text,
  updated_at timestamptz not null default now()
);
create index if not exists idx_strava_connections_athlete on public.strava_connections (athlete_id);

drop trigger if exists strava_connections_touch_updated_at on public.strava_connections;
create trigger strava_connections_touch_updated_at
  before update on public.strava_connections
  for each row execute function public.touch_updated_at();

alter table public.strava_connections enable row level security;

-- 토큰 테이블: 클라이언트(anon/authenticated) 직접 접근 전면 차단
revoke all on public.strava_connections from anon, authenticated, public;
grant select, insert, update, delete on public.strava_connections to service_role;

-- ---------------------------------------------------------------------
-- 2) 안전 상태 뷰 (토큰 컬럼 제외 · 본인 행만)
-- ---------------------------------------------------------------------
create or replace view public.strava_connection_status as
select
  user_id,
  connected_at,
  last_synced_at,
  status,
  expires_at,
  scope
from public.strava_connections
where user_id = auth.uid();

revoke all on public.strava_connection_status from anon, public;
grant select on public.strava_connection_status to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 3) runs 호환 (source='strava' · external_id='strava:<activity_id>')
--    · source text 는 CHECK 제약이 없어 'strava' 값을 그대로 저장할 수 있다.
--    · external_id unique index(runs_external_id_key)는 11b에서 이미 생성됨.
-- ---------------------------------------------------------------------
create unique index if not exists runs_external_id_key on public.runs (external_id);
create index if not exists idx_runs_source on public.runs (source);

-- ---------------------------------------------------------------------
-- 4) delete-account(service_role) — 탈퇴 시 본인 데이터 삭제 권한
-- ---------------------------------------------------------------------
grant select, insert, update, delete on public.runs to service_role;
grant select, delete on public.strava_connections, public.oauth_states to service_role;
grant select on public.strava_connection_status to service_role;

comment on table public.strava_connections is
  'ERC Strava OAuth 연결 (토큰은 service_role 전용 · 클라이언트 직접 조회 불가)';
