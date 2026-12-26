-- =====================================================================
-- ERC 멀티 크루 SaaS — 1단계 기반 마이그레이션 (확정본 · 2026-12-26 라이브 적용)
-- =====================================================================
-- 파일   : erc-saas/migrations/2026-12-26_multi_crew_foundation.sql
--          (미러: erc-site/supabase/migrations/2026-12-26_multi_crew_foundation.sql)
-- 상태   : ✅ 확정 — 2026-12-26 15:5x KST 라이브 DB(kmkokevukiwckbyrtcjw)에
--          Part 1~3 만 한 트랜잭션으로 적용 완료. Part 4 는 주석 그대로 유지(미실행).
--          초안: DRAFT_2026-12-26_multi_crew_foundation.sql (본문 동일)
-- 기준   : erc-site/supabase/schema.sql (2026-12-26 14:02, 1281줄)
--          + erc-site/supabase/migrations/*.sql (22개, 2026-12-25 ~ 12-26)
-- 검증   : 임베디드 PostgreSQL 16.2 테스트 DB에 위 기존 스키마·마이그레이션 22개를
--          그대로 올린 뒤(전부 rc=0) 이 초안을 적용 — 문법·실행·재실행(idempotent)·
--          RLS 격리 시나리오 181건 전부 통과 (2026-12-26, 모의 auth.uid() 기준).
--          라이브 적용 전 스냅샷: backup_snapshot_2026-12-26_pre.{json,log}
--          라이브 적용 후 스냅샷: backup_snapshot_2026-12-26_post.{json,log}
--          ※ schema.sql 665행의 `drop constraint if exists ... on public.profile_contacts;`
--            한 줄은 alter table 이 빠진 채 들어 있어 그대로는 실행되지 않는다(기존 파일
--            오류, 이 초안과 무관 — 테스트에서만 보정). 실제 기준은 migrations/ 가 우선.
--
-- 설계 문서: erc-saas/ARCHITECTURE.md (표 소유 기준표 · RLS 원칙 · Pro 게이트)
-- ---------------------------------------------------------------------
-- 이 마이그레이션이 하는 일 (한 트랜잭션)
--   Part 1  새 테이블(crews · crew_settings · crew_destinations · crew_memberships ·
--           crew_subscriptions · crew_ai_usage · platform_admins) + 헬퍼 함수 +
--           1호 크루 'erc' 백필 + 크루 소유 테이블에 crew_id 컬럼(전환용 기본값 = ERC)
--   Part 2  기존 함수·뷰를 크루 스코프로 교체(ensure_upcoming_regular_runs,
--           monthly_rankings, weekly_rankings, crew_birthdays, admin_* …) +
--           RLS 정책을 is_crew_member / is_crew_admin / shares_crew_with 로 전환
--           → 기존 ERC 앱(v1.18/1.19)은 그대로 동작(무중단)
--   Part 3  v2(멀티 크루) 클라이언트용 RPC(create_crew · join_crew_by_invite_code ·
--           preview_crew_by_invite_code · regenerate_invite_code) +
--           가드 트리거(요금·브랜딩·정원·역할) + Pro 게이트 함수 + AI 검증 결과 반영 RPC
--   Part 4  (주석 전용) v2 클라이언트 배포 뒤에만 실행하는 정리 단계 — 자동 실행 안 함
-- ---------------------------------------------------------------------
-- 롤백 개요(수동, 검토용): 이 파일이 만든 객체만 드롭하면 원상복구 가능
--   drop view my_crews; drop table crew_ai_usage, crew_subscriptions, crew_destinations,
--   crew_settings, crew_memberships, crews, platform_admins;
--   alter table regular_runs/announcements/comments drop column crew_id;
--   (기존 함수·정책은 schema.sql + migrations 재실행으로 되돌림)
-- =====================================================================

begin;

-- =====================================================================
-- PART 1 — 기반 테이블 · 헬퍼 · ERC 백필
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1-1. crews : 크루(테넌트) 마스터
-- ---------------------------------------------------------------------
create table if not exists public.crews (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique
    check (slug ~ '^[a-z0-9][a-z0-9-]{1,39}$'),
  name text not null
    check (char_length(btrim(name)) between 1 and 40),
  region text,
  logo_url text check (logo_url is null or char_length(logo_url) <= 300),
  pattern_url text check (pattern_url is null or char_length(pattern_url) <= 300),
  accent_color text not null default '#FF5A2A'
    check (accent_color ~ '^#[0-9A-Fa-f]{6}$'),
  invite_code text not null unique
    check (invite_code ~ '^[A-Z0-9]{6,10}$'),
  owner_id uuid not null references public.profiles(id) on delete restrict,
  plan_tier text not null default 'free' check (plan_tier in ('free', 'pro')),
  plan_expires_at timestamptz,
  max_members int not null default 50 check (max_members between 1 and 100000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
comment on table public.crews is
  '크루(테넌트) 마스터 — 1호 크루는 slug=''erc''(에코러닝크루). 요금·소유자·슬러그는 crews_guard_fields 트리거가 클라이언트 수정을 막는다.';
comment on column public.crews.plan_tier is
  '요금제 free | pro (크루장 Pro 월 24,900원). crew_is_pro() 는 plan_tier=''pro'' 이고 plan_expires_at 이 null(무기한) 또는 미래일 때만 true';
comment on column public.crews.max_members is
  '하드 상한. 무료 = 50, Pro = 100000(실질 무제한). 유효 정원은 crew_member_limit() = Pro면 max_members, 아니면 least(max_members, 50)';

-- ---------------------------------------------------------------------
-- 1-2. crew_settings : 크루별 운영 설정 (기존 하드코딩 값이 이리로 이동)
-- ---------------------------------------------------------------------
create table if not exists public.crew_settings (
  crew_id uuid primary key references public.crews(id) on delete cascade,
  -- 정기런 (에코러닝크루: 수 20:00 · 7.0km · 수자인 버스정류장)
  regular_run_enabled boolean not null default true,
  regular_run_dow smallint not null default 3
    check (regular_run_dow between 0 and 6),               -- 0=일 … 3=수 … 6=토
  regular_run_time time not null default '20:00',
  regular_run_distance_km numeric(5,1) not null default 7.0
    check (regular_run_distance_km > 0),
  regular_run_title text not null default '정기런'
    check (char_length(btrim(regular_run_title)) between 1 and 40),
  regular_run_location text not null default ''
    check (char_length(regular_run_location) <= 80),
  regular_run_lat double precision
    check (regular_run_lat is null or regular_run_lat between -90 and 90),
  regular_run_lng double precision
    check (regular_run_lng is null or regular_run_lng between -180 and 180),
  -- 주말 LSD (에코러닝크루: 토 06:00 · 15.0km · 수자인 버스정류장)
  lsd_enabled boolean not null default true,
  lsd_dow smallint not null default 6
    check (lsd_dow between 0 and 6),
  lsd_time time not null default '06:00',
  lsd_distance_km numeric(5,1) not null default 15.0
    check (lsd_distance_km > 0),
  lsd_title text not null default '주말 LSD'
    check (char_length(btrim(lsd_title)) between 1 and 40),
  lsd_location text not null default ''
    check (char_length(lsd_location) <= 80),
  lsd_lat double precision
    check (lsd_lat is null or lsd_lat between -90 and 90),
  lsd_lng double precision
    check (lsd_lng is null or lsd_lng between -180 and 180),
  -- 푸시 정책 (정기런 1시간 전 자동 푸시 · LSD 푸시 · 우천취소)
  push_regular_run_reminder boolean not null default true,
  push_lsd_reminder boolean not null default false,
  push_rain_cancel boolean not null default true,
  updated_at timestamptz not null default now()
);
comment on table public.crew_settings is
  '크루별 운영 설정 — 정기런/LSD 요일·시간·기본거리·집결지(이름+좌표), 푸시 정책. 목표 여행지 코스는 crew_destinations.';
comment on column public.crew_settings.push_regular_run_reminder is
  'true 면 regular-run-reminder(5분 cron)가 이 크루의 정기런 1시간 전에 이 크루원에게만 푸시(엣지 함수 Phase 2 수정 필요)';

-- ---------------------------------------------------------------------
-- 1-3. crew_destinations : 목표 여행지 코스 (기존 index.html DESTINATIONS 5개)
-- ---------------------------------------------------------------------
create table if not exists public.crew_destinations (
  id uuid primary key default gen_random_uuid(),
  crew_id uuid not null references public.crews(id) on delete cascade,
  slug text not null check (slug ~ '^[a-z0-9-]{2,30}$'),
  from_place text not null check (char_length(btrim(from_place)) between 1 and 40),
  to_place text not null check (char_length(btrim(to_place)) between 1 and 40),
  km numeric(7,1) not null check (km > 0),
  is_default boolean not null default false,
  sort_order smallint not null default 0,
  created_at timestamptz not null default now(),
  unique (crew_id, slug)
);
create unique index if not exists crew_destinations_one_default
  on public.crew_destinations (crew_id) where is_default;
comment on table public.crew_destinations is
  '크루 목표 여행지 코스(예: 부산→도쿄 1020km) — index.html DESTINATIONS 하드코딩을 크루 설정으로 이동';

-- ---------------------------------------------------------------------
-- 1-4. crew_memberships : 크루 소속·역할 (한 사람이 여러 크루 가능)
-- ---------------------------------------------------------------------
create table if not exists public.crew_memberships (
  crew_id uuid not null references public.crews(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null default 'member' check (role in ('owner', 'admin', 'member')),
  joined_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (crew_id, user_id)
);
create index if not exists idx_crew_memberships_user on public.crew_memberships (user_id);
create index if not exists idx_crew_memberships_crew_role on public.crew_memberships (crew_id, role);
create unique index if not exists crew_memberships_one_owner
  on public.crew_memberships (crew_id) where role = 'owner';
comment on table public.crew_memberships is
  '크루 소속 + 역할(owner/admin/member). profiles.role(전역)을 대체한다. 한 사람이 여러 크루에 동시 소속 가능.';

-- ---------------------------------------------------------------------
-- 1-5. crew_subscriptions : Google Play 정기결제(크루장 Pro 월 24,900원) 상태
-- ---------------------------------------------------------------------
create table if not exists public.crew_subscriptions (
  id uuid primary key default gen_random_uuid(),
  crew_id uuid not null references public.crews(id) on delete cascade,
  provider text not null check (provider in ('google_play', 'web')),
  product_id text not null,
  purchase_token text,
  order_id text,
  status text not null default 'active'
    check (status in ('active', 'grace', 'on_hold', 'canceled', 'expired')),
  auto_renewing boolean not null default true,
  current_period_end timestamptz,
  raw jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (provider, purchase_token)
);
create index if not exists idx_crew_subscriptions_crew on public.crew_subscriptions (crew_id, status);
comment on table public.crew_subscriptions is
  '크루장 Pro 결제 상태 — Google Play Billing purchaseToken/RTDN 검증은 Edge Function(service_role)만 쓴다. 클라이언트 읽기는 크루장·운영진만';

-- ---------------------------------------------------------------------
-- 1-6. crew_ai_usage : AI 인증샷 자동 검증 월별 사용량 (원가 가드)
-- ---------------------------------------------------------------------
create table if not exists public.crew_ai_usage (
  crew_id uuid not null references public.crews(id) on delete cascade,
  month text not null check (month ~ '^[0-9]{4}-[0-9]{2}$'),
  verify_count integer not null default 0 check (verify_count >= 0),
  updated_at timestamptz not null default now(),
  primary key (crew_id, month)
);
comment on table public.crew_ai_usage is
  'AI 수동 인증샷 자동 검증 월별 호출 수 (KST YYYY-MM) — Pro 크루 공정사용 상한·원가 추적용';

-- ---------------------------------------------------------------------
-- 1-7. platform_admins : 앱 운영자(플랫폼 관리자) — shoe_catalog·support_tickets 관리
-- ---------------------------------------------------------------------
create table if not exists public.platform_admins (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
comment on table public.platform_admins is
  '플랫폼 운영자(이현준) — 크루와 무관한 전역 관리(신발 카탈로그·문의 응대). ERC 크루 owner 를 백필로 넣는다.';

-- updated_at 자동 갱신 (기존 touch_updated_at 재사용)
drop trigger if exists crews_touch_updated_at on public.crews;
create trigger crews_touch_updated_at
  before update on public.crews
  for each row execute function public.touch_updated_at();

drop trigger if exists crew_settings_touch_updated_at on public.crew_settings;
create trigger crew_settings_touch_updated_at
  before update on public.crew_settings
  for each row execute function public.touch_updated_at();

drop trigger if exists crew_memberships_touch_updated_at on public.crew_memberships;
create trigger crew_memberships_touch_updated_at
  before update on public.crew_memberships
  for each row execute function public.touch_updated_at();

drop trigger if exists crew_subscriptions_touch_updated_at on public.crew_subscriptions;
create trigger crew_subscriptions_touch_updated_at
  before update on public.crew_subscriptions
  for each row execute function public.touch_updated_at();

drop trigger if exists crew_ai_usage_touch_updated_at on public.crew_ai_usage;
create trigger crew_ai_usage_touch_updated_at
  before update on public.crew_ai_usage
  for each row execute function public.touch_updated_at();

-- ---------------------------------------------------------------------
-- 1-8. 헬퍼 함수 (모두 SECURITY DEFINER + search_path 고정 → RLS 재귀 방지)
-- ---------------------------------------------------------------------
create or replace function public.is_crew_member(p_crew_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.crew_memberships m
     where m.crew_id = p_crew_id and m.user_id = auth.uid()
  );
$$;

create or replace function public.is_crew_admin(p_crew_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.crew_memberships m
     where m.crew_id = p_crew_id and m.user_id = auth.uid()
       and m.role in ('owner', 'admin')
  );
$$;

create or replace function public.is_crew_owner(p_crew_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.crew_memberships m
     where m.crew_id = p_crew_id and m.user_id = auth.uid() and m.role = 'owner'
  );
$$;

create or replace function public.is_platform_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.platform_admins a where a.user_id = auth.uid()
  );
$$;

-- 나와 같은 크루가 하나라도 있는 사람인가 (본인 포함) — 개인 소유 데이터(runs 등)의 읽기 범위
create or replace function public.shares_crew_with(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select p_user_id = auth.uid()
      or exists (
        select 1
          from public.crew_memberships me
          join public.crew_memberships other on other.crew_id = me.crew_id
         where me.user_id = auth.uid()
           and other.user_id = p_user_id
      );
$$;

-- 이 러닝 기록을 볼 수 있는가 (기록 주인과 같은 크루)
create or replace function public.can_view_run(p_run_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.runs r
     where r.id = p_run_id
       and public.shares_crew_with(r.user_id)
  );
$$;

-- 이 사람의 러닝 인증을 검토할 수 있는가 (그 사람이 속한 크루의 owner/admin)
create or replace function public.can_review_user_runs(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
      from public.crew_memberships target
      join public.crew_memberships me on me.crew_id = target.crew_id
     where target.user_id = p_user_id
       and me.user_id = auth.uid()
       and me.role in ('owner', 'admin')
  );
$$;

-- 크루장 Pro 활성 여부 (plan_expires_at null = 무기한, ERC 1호 크루)
create or replace function public.crew_is_pro(p_crew_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.crews c
     where c.id = p_crew_id
       and c.plan_tier = 'pro'
       and (c.plan_expires_at is null or c.plan_expires_at > now())
  );
$$;

-- 유효 정원: Pro = max_members(100000), 무료/만료 = least(max_members, 50)
create or replace function public.crew_member_limit(p_crew_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select case when public.crew_is_pro(c.id) then c.max_members else least(c.max_members, 50) end
    from public.crews c
   where c.id = p_crew_id;
$$;

create or replace function public.crew_member_count(p_crew_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::int from public.crew_memberships where crew_id = p_crew_id;
$$;

revoke all on function public.is_crew_member(uuid) from public, anon;
revoke all on function public.is_crew_admin(uuid) from public, anon;
revoke all on function public.is_crew_owner(uuid) from public, anon;
revoke all on function public.is_platform_admin() from public, anon;
revoke all on function public.shares_crew_with(uuid) from public, anon;
revoke all on function public.can_view_run(uuid) from public, anon;
revoke all on function public.can_review_user_runs(uuid) from public, anon;
revoke all on function public.crew_is_pro(uuid) from public, anon;
revoke all on function public.crew_member_limit(uuid) from public, anon;
revoke all on function public.crew_member_count(uuid) from public, anon;
grant execute on function public.is_crew_member(uuid) to authenticated, service_role;
grant execute on function public.is_crew_admin(uuid) to authenticated, service_role;
grant execute on function public.is_crew_owner(uuid) to authenticated, service_role;
grant execute on function public.is_platform_admin() to authenticated, service_role;
grant execute on function public.shares_crew_with(uuid) to authenticated, service_role;
grant execute on function public.can_view_run(uuid) to authenticated, service_role;
grant execute on function public.can_review_user_runs(uuid) to authenticated, service_role;
grant execute on function public.crew_is_pro(uuid) to authenticated, service_role;
grant execute on function public.crew_member_limit(uuid) to authenticated, service_role;
grant execute on function public.crew_member_count(uuid) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 1-9. 크루 소유 테이블에 crew_id 추가 (전환 기간에는 기본값 = ERC → 기존 앱 무중단)
--      · regular_runs · announcements · comments 3개만 직접 crew_id
--      · regular_run_rsvps · run_cheers 는 부모 행(regular_runs/runs) 경유로 격리
--      · runs · cross_training_logs · gears · notification_preferences 등은 개인 소유 유지
--      (기준표: ARCHITECTURE.md 3장)
-- ---------------------------------------------------------------------
alter table public.regular_runs add column if not exists crew_id uuid references public.crews(id) on delete cascade;
alter table public.announcements add column if not exists crew_id uuid references public.crews(id) on delete cascade;
alter table public.comments add column if not exists crew_id uuid references public.crews(id) on delete cascade;

-- AI 인증샷 자동 검증 결과 저장 컬럼 (verify-run-proof Edge Function 이 채움)
alter table public.runs add column if not exists ai_verification jsonb;
alter table public.runs add column if not exists ai_checked_at timestamptz;
comment on column public.runs.ai_verification is
  'AI 인증샷 검증 결과 원문(jsonb) — {model, confidence, decision, extracted:{distance_km,duration_sec,date}, reason, checked_at}. 서버(Edge Function)만 기록';
comment on column public.runs.ai_checked_at is 'AI 검증을 시도한 시각 (재시도 루프 방지용)';

-- ---------------------------------------------------------------------
-- 1-10. 1호 크루 'erc' 백필 — 기존 크루원·기록·설정 100% 보존
-- ---------------------------------------------------------------------
do $$
declare
  v_erc     uuid;
  v_owner   uuid;
  v_created boolean := false;
begin
  if not exists (select 1 from public.profiles) then
    raise notice 'profiles 가 비어 있어 ERC 백필을 건너뜁니다 (새 프로젝트용).';
    return;
  end if;

  -- 크루장: 기존 profiles.role = 'owner' (2026-12-25 부트스트랩에서 가장 먼저 가입한 계정)
  select p.id into v_owner
    from public.profiles p
   where p.role = 'owner'
   order by p.created_at asc nulls last, p.id
   limit 1;
  if v_owner is null then
    select p.id into v_owner from public.profiles p order by p.created_at asc nulls last, p.id limit 1;
  end if;

  select c.id into v_erc from public.crews c where c.slug = 'erc';
  if v_erc is null then
    -- 1호 크루: 에코러닝크루 · 운영자 크루라 평생 Pro(plan_expires_at null = 무기한)
    --   invite_code 'ECORUN26' 은 초안 값 — 현준님이 정하거나 앱에서 재발급(regenerate_invite_code)
    insert into public.crews
      (slug, name, region, logo_url, pattern_url, accent_color, invite_code,
       owner_id, plan_tier, plan_expires_at, max_members)
    values
      ('erc', '에코러닝크루', '부산 강서구 에코델타시티',
       './erc-logo-white.png', './assets/erc-jersey-pattern.jpg', '#FF5A2A',
       'ECORUN26', v_owner, 'pro', null, 100000)
    returning id into v_erc;
    v_created := true;
    raise notice 'ERC 크루 생성: %', v_erc;
  end if;

  -- 설정: 지금 ensure_upcoming_regular_runs()·index.html 이 하드코딩한 값 그대로
  --   좌표는 앱 상수(에코델타시티 35.1393, 128.9167) 근사값 — 실제 '수자인 버스정류장' 좌표는 지도에서 확인 후 확정
  insert into public.crew_settings
    (crew_id, regular_run_enabled, regular_run_dow, regular_run_time, regular_run_distance_km,
     regular_run_title, regular_run_location, regular_run_lat, regular_run_lng,
     lsd_enabled, lsd_dow, lsd_time, lsd_distance_km, lsd_title, lsd_location, lsd_lat, lsd_lng,
     push_regular_run_reminder, push_lsd_reminder, push_rain_cancel)
  values
    (v_erc, true, 3, '20:00', 7.0,
     '정기런', '수자인 버스정류장', 35.1393, 128.9167,
     true, 6, '06:00', 15.0, '주말 LSD', '수자인 버스정류장', 35.1393, 128.9167,
     true, false, true)
  on conflict (crew_id) do nothing;

  -- 목표 여행지 코스: index.html DESTINATIONS 5개(기본 선택 = 방콕, 코드 기본값과 동일)
  insert into public.crew_destinations (crew_id, slug, from_place, to_place, km, is_default, sort_order)
  select v_erc, d.slug, d.from_place, d.to_place, d.km, d.is_default, d.sort_order
    from (values
      ('jeju',    '부산', '제주',     280.0::numeric, false, 1),
      ('osaka',   '부산', '오사카',   600.0::numeric, false, 2),
      ('tokyo',   '부산', '도쿄',    1020.0::numeric, false, 3),
      ('taipei',  '부산', '타이베이', 1350.0::numeric, false, 4),
      ('bangkok', '부산', '방콕',    3550.0::numeric, true,  5)
    ) as d(slug, from_place, to_place, km, is_default, sort_order)
   where not exists (select 1 from public.crew_destinations cd where cd.crew_id = v_erc);

  -- 기존 profiles 전원을 ERC 크루원으로 (역할 승계: owner 1명, 나머지 owner/admin → admin)
  --   ※ 재실행(idempotent) 안전장치: ERC 크루가 새로 만들어졌거나 아직 멤버가 0명일 때만 백필한다.
  --     (이후 추가된 다른 크루 전용 사용자를 ERC 로 끌어들이지 않기 위함)
  if v_created or not exists (select 1 from public.crew_memberships cm where cm.crew_id = v_erc) then
    insert into public.crew_memberships (crew_id, user_id, role, joined_at)
    select v_erc,
           p.id,
           case when p.id = v_owner then 'owner'
                when p.role in ('owner', 'admin') then 'admin'
                else 'member' end,
           coalesce(p.created_at, now())
      from public.profiles p
    on conflict (crew_id, user_id) do nothing;
  end if;

  -- 플랫폼 운영자 = ERC 크루 owner (이현준) — 크루를 새로 만들었거나 플랫폼 관리자가 아직 없을 때만
  if v_created or not exists (select 1 from public.platform_admins) then
    insert into public.platform_admins (user_id) values (v_owner)
    on conflict (user_id) do nothing;
  end if;

  -- 기존 행 backfill (모두 ERC 소유)
  update public.regular_runs set crew_id = v_erc where crew_id is null;
  update public.announcements set crew_id = v_erc where crew_id is null;
  update public.comments set crew_id = v_erc where crew_id is null;

  -- [전환 한정] 기존 앱(v1.18/1.19)은 crew_id 를 보내지 않는다 → 기본값을 ERC 로 (Part 4 에서 제거)
  execute format('alter table public.regular_runs  alter column crew_id set default %L', v_erc);
  execute format('alter table public.announcements alter column crew_id set default %L', v_erc);
  execute format('alter table public.comments      alter column crew_id set default %L', v_erc);
end
$$;

-- unique (title, run_at) → unique (crew_id, title, run_at) : 크루마다 같은 시각에 '정기런' 행 허용
alter table public.regular_runs drop constraint if exists regular_runs_title_run_at_key;
alter table public.regular_runs drop constraint if exists regular_runs_crew_title_run_at_key;
alter table public.regular_runs
  add constraint regular_runs_crew_title_run_at_key unique (crew_id, title, run_at);

create index if not exists idx_regular_runs_crew_at on public.regular_runs (crew_id, run_at);
create index if not exists idx_announcements_crew_pinned on public.announcements (crew_id, pinned desc, created_at desc);
create index if not exists idx_comments_crew_target on public.comments (crew_id, target_type, target_id, created_at);
create index if not exists idx_crews_owner on public.crews (owner_id);
create index if not exists idx_crews_invite_code on public.crews (invite_code);

-- =====================================================================
-- PART 2 — 기존 함수 · 뷰 · RLS 를 크루 스코프로 전환 (기존 ERC 앱 무중단)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 2-1. handle_new_user() : 프로필 생성 + [전환 한정] ERC 자동 가입
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_name text;
  v_avatar text;
  v_kakao text;
begin
  v_name := coalesce(
    nullif(meta->>'name', ''),
    nullif(meta->>'full_name', ''),
    nullif(meta->>'nickname', ''),
    nullif(meta->>'preferred_username', ''),
    nullif(split_part(coalesce(new.email, ''), '@', 1), ''),
    '크루원'
  );
  v_avatar := coalesce(nullif(meta->>'avatar_url', ''), nullif(meta->>'picture', ''));
  v_kakao := coalesce(nullif(meta->>'provider_id', ''), nullif(meta->>'sub', ''));

  insert into public.profiles (id, display_name, nickname, avatar_url, kakao_id)
  values (new.id, v_name, v_name, v_avatar, v_kakao)
  on conflict (id) do nothing;

  -- [전환 기간 한정] v1.18/1.19(ERC 전용 앱)의 신규 가입자는 1호 크루 ERC 에 자동 가입.
  --   v2(멀티 크루) 클라이언트 배포 후 PART 4 에서 이 블록을 제거한다.
  insert into public.crew_memberships (crew_id, user_id, role, joined_at)
  select c.id, new.id, 'member', now()
    from public.crews c
   where c.slug = 'erc'
  on conflict (crew_id, user_id) do nothing;

  return new;
end;
$$;

-- ---------------------------------------------------------------------
-- 2-2. 정기런 · 주말 LSD 자동 생성 — 크루별 crew_settings 를 따라 2주치
--      (기존: 수 20:00 정기런 7km · 토 06:00 주말 LSD 15km · 수자인 버스정류장 하드코딩)
-- ---------------------------------------------------------------------
create or replace function public.ensure_upcoming_regular_runs()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now      timestamptz := now();
  v_kst      timestamp := (v_now at time zone 'Asia/Seoul');
  v_mon      date := date_trunc('week', (v_now at time zone 'Asia/Seoul'))::date;  -- 이번 주 월요일(KST)
  v_c        record;
  v_spec     record;
  v_i        integer;
  v_off      integer;
  v_d        date;
  v_cand     timestamptz;
  v_wk_start timestamptz;
  v_wk_end   timestamptz;
  v_exists   boolean;
  v_found    integer;
  v_added    integer := 0;
begin
  -- 동시 실행(cron · 수동 호출) 직렬화 — 겹쳐도 중복 INSERT 없음
  perform pg_advisory_xact_lock(hashtextextended('public.ensure_upcoming_regular_runs', 0));

  for v_c in
    select s.crew_id,
           s.regular_run_enabled, s.regular_run_dow, s.regular_run_time,
           s.regular_run_title, s.regular_run_distance_km, s.regular_run_location,
           s.lsd_enabled, s.lsd_dow, s.lsd_time,
           s.lsd_title, s.lsd_distance_km, s.lsd_location
      from public.crew_settings s
      join public.crews c on c.id = s.crew_id
  loop
    for v_spec in
      select * from (values
        (v_c.regular_run_enabled, v_c.regular_run_dow, v_c.regular_run_time,
         v_c.regular_run_title, v_c.regular_run_distance_km, v_c.regular_run_location, false),
        (v_c.lsd_enabled,         v_c.lsd_dow,         v_c.lsd_time,
         v_c.lsd_title,         v_c.lsd_distance_km,         v_c.lsd_location,         true)
      ) as t(enabled, dow, at_time, title, km, location, is_lsd)
      where t.enabled
    loop
      v_off := (v_spec.dow + 6) % 7;   -- 월요일 기준 오프셋 (수=2, 토=5)
      v_found := 0;
      for v_i in 0..2 loop
        exit when v_found >= 2;

        v_d    := v_mon + v_off + (v_i * 7);
        v_cand := (v_d + v_spec.at_time) at time zone 'Asia/Seoul';
        continue when v_cand <= v_now;     -- 이미 지난 회차는 건너뛴다

        v_found := v_found + 1;

        -- 같은 ISO 주(월~일 · KST) 안에 같은 종류의 행이 (이 크루에) 있으면 건너뛴다
        v_wk_start := (date_trunc('week', v_d)::date)::timestamp at time zone 'Asia/Seoul';
        v_wk_end   := ((date_trunc('week', v_d)::date) + 7)::timestamp at time zone 'Asia/Seoul';

        select exists (
          select 1
            from public.regular_runs r
           where r.crew_id = v_c.crew_id
             and r.run_at >= v_wk_start
             and r.run_at <  v_wk_end
             and (case when v_spec.is_lsd
                       then r.title ilike '%LSD%'
                       else r.title not ilike '%LSD%' end)
        ) into v_exists;

        continue when v_exists;

        insert into public.regular_runs (crew_id, run_at, title, location, distance_km)
        values (v_c.crew_id, v_cand, v_spec.title, v_spec.location, v_spec.km)
        on conflict (crew_id, title, run_at) do nothing;

        if found then
          v_added := v_added + 1;
        end if;
      end loop;
    end loop;
  end loop;

  return v_added;
end;
$$;

revoke all on function public.ensure_upcoming_regular_runs() from public, anon, authenticated;
grant execute on function public.ensure_upcoming_regular_runs() to service_role;

comment on function public.ensure_upcoming_regular_runs() is
  '크루별 crew_settings 를 따라 다음 2주 정기런·주말 LSD 를 같은 주에 같은 종류 행이 없을 때만 만든다(ERC: 수 20:00 7km · 토 06:00 15km · 수자인 버스정류장). pg_cron erc-ensure-upcoming-runs 가 매일 00:05 KST 호출';

-- ---------------------------------------------------------------------
-- 2-3. 랭킹 뷰 — crew_id 추가, 크루원 기준 집계 (한 사람이 여러 크루면 각 크루 랭킹에 반영)
--      security_invoker=true → 조회자 RLS(runs_select_crew · profiles_select_crew) 적용
-- ---------------------------------------------------------------------
drop view if exists public.monthly_rankings;
create view public.monthly_rankings
with (security_invoker = true) as
select
  m.crew_id,
  r.user_id,
  p.display_name,
  p.avatar_url,
  date_trunc('month', r.run_date)::date as month,
  round(sum(r.distance_km), 2) as total_km,
  count(*)::int as run_count,
  sum(r.duration_sec)::bigint as total_duration_sec,
  round(sum(r.duration_sec)::numeric / nullif(sum(r.distance_km), 0))::int as avg_pace_sec_per_km,
  max(r.created_at) as last_run_at
from public.runs r
join public.profiles p on p.id = r.user_id
join public.crew_memberships m on m.user_id = r.user_id
where r.verify_status <> 'rejected'
group by m.crew_id, r.user_id, p.display_name, p.avatar_url, date_trunc('month', r.run_date);

drop view if exists public.weekly_rankings;
create view public.weekly_rankings
with (security_invoker = true) as
select
  m.crew_id,
  r.user_id,
  p.display_name,
  p.avatar_url,
  date_trunc('week', r.run_date)::date as week_start,
  round(sum(r.distance_km), 2) as total_km,
  count(*)::int as run_count,
  sum(r.duration_sec)::bigint as total_duration_sec,
  round(sum(r.duration_sec)::numeric / nullif(sum(r.distance_km), 0))::int as avg_pace_sec_per_km,
  max(r.created_at) as last_run_at
from public.runs r
join public.profiles p on p.id = r.user_id
join public.crew_memberships m on m.user_id = r.user_id
where r.verify_status <> 'rejected'
group by m.crew_id, r.user_id, p.display_name, p.avatar_url, date_trunc('week', r.run_date);

revoke all on public.monthly_rankings from anon, public;
revoke all on public.weekly_rankings from anon, public;
grant select on public.monthly_rankings to authenticated, service_role;
grant select on public.weekly_rankings to authenticated, service_role;

-- 생일 뷰 — crew_id 추가, 같은 크루원만
drop view if exists public.crew_birthdays;
create view public.crew_birthdays as
select m.crew_id, p.id as user_id, p.display_name, p.birth_month, p.birth_day
from public.profiles p
join public.crew_memberships m on m.user_id = p.id
where p.birthday_public = true
  and p.birth_month is not null
  and p.birth_day is not null
  and public.is_crew_member(m.crew_id);
revoke all on public.crew_birthdays from anon, public;
grant select on public.crew_birthdays to authenticated, service_role;

-- 내 크루 목록 (v2 크루 선택 화면 · 크루 설정 · Pro 여부)
create or replace view public.my_crews
with (security_invoker = true) as
select
  m.crew_id,
  m.user_id,
  m.role,
  m.joined_at,
  c.slug,
  c.name,
  c.region,
  c.logo_url,
  c.pattern_url,
  c.accent_color,
  c.owner_id,
  c.plan_tier,
  c.plan_expires_at,
  c.max_members,
  c.created_at,
  public.crew_is_pro(c.id) as is_pro,
  public.crew_member_count(c.id) as member_count
from public.crew_memberships m
join public.crews c on c.id = m.crew_id
where m.user_id = auth.uid();
revoke all on public.my_crews from anon, public;
grant select on public.my_crews to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 2-4. 운영진 RPC 를 크루 스코프로 교체
--      · 0-인자/기존 시그니처는 그대로 유지(기존 ERC 앱 무중단)
--      · v2 클라이언트용: p_crew_id 를 받는 오버로드(기본값 없음 → PostgREST 이름 해석 모호성 없음)
-- ---------------------------------------------------------------------

-- (a) 검토 대기 목록 — 기존 0-인자: 내가 owner/admin 인 크루들의 크루원 기록만
create or replace function public.admin_flagged_runs()
returns table (
  id uuid,
  user_id uuid,
  display_name text,
  avatar_url text,
  run_date date,
  distance_km numeric,
  duration_sec integer,
  pace_sec_per_km integer,
  activity_type text,
  notes text,
  proof_photo_url text,
  verify_status text,
  verify_note text,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not exists (
    select 1 from public.crew_memberships m
     where m.user_id = auth.uid() and m.role in ('owner', 'admin')
  ) then
    raise exception '운영진만 확인할 수 있어요.' using errcode = '42501';
  end if;

  return query
  select r.id,
         r.user_id,
         coalesce(nullif(btrim(p.nickname), ''), p.display_name, '크루원')::text as display_name,
         p.avatar_url,
         r.run_date,
         r.distance_km,
         r.duration_sec,
         r.pace_sec_per_km,
         r.activity_type,
         r.notes,
         r.proof_photo_url,
         r.verify_status,
         r.verify_note,
         r.created_at
    from public.runs r
    left join public.profiles p on p.id = r.user_id
   where r.verify_status in ('flagged', 'pending')
     and public.can_review_user_runs(r.user_id)
   order by case when r.verify_status = 'flagged' then 0 else 1 end,
            r.created_at desc
   limit 300;
end;
$$;
revoke all on function public.admin_flagged_runs() from public, anon;
grant execute on function public.admin_flagged_runs() to authenticated;

-- (b) 검토 대기 목록 — 크루 지정 (v2)
create or replace function public.admin_flagged_runs(p_crew_id uuid)
returns table (
  id uuid,
  user_id uuid,
  display_name text,
  avatar_url text,
  run_date date,
  distance_km numeric,
  duration_sec integer,
  pace_sec_per_km integer,
  activity_type text,
  notes text,
  proof_photo_url text,
  verify_status text,
  verify_note text,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_crew_admin(p_crew_id) then
    raise exception '운영진만 확인할 수 있어요.' using errcode = '42501';
  end if;

  return query
  select r.id,
         r.user_id,
         coalesce(nullif(btrim(p.nickname), ''), p.display_name, '크루원')::text as display_name,
         p.avatar_url,
         r.run_date,
         r.distance_km,
         r.duration_sec,
         r.pace_sec_per_km,
         r.activity_type,
         r.notes,
         r.proof_photo_url,
         r.verify_status,
         r.verify_note,
         r.created_at
    from public.runs r
    left join public.profiles p on p.id = r.user_id
   where r.verify_status in ('flagged', 'pending')
     and exists (
       select 1 from public.crew_memberships cm
        where cm.crew_id = p_crew_id and cm.user_id = r.user_id
     )
   order by case when r.verify_status = 'flagged' then 0 else 1 end,
            r.created_at desc
   limit 300;
end;
$$;
revoke all on function public.admin_flagged_runs(uuid) from public, anon;
grant execute on function public.admin_flagged_runs(uuid) to authenticated;

-- (c) 검토 승인/반려 — 시그니처 동일, 권한만 "그 크루원이 속한 크루의 owner/admin" 으로
create or replace function public.admin_review_run(p_run_id uuid, p_decision text, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row      public.runs%rowtype;
  v_decision text := lower(btrim(coalesce(p_decision, '')));
  v_note     text := nullif(btrim(coalesce(p_note, '')), '');
begin
  select * into v_row from public.runs where id = p_run_id;
  if v_row.id is null then
    raise exception '해당 기록을 찾을 수 없어요.' using errcode = 'P0002';
  end if;
  if not public.can_review_user_runs(v_row.user_id) then
    raise exception '운영진만 처리할 수 있어요.' using errcode = '42501';
  end if;
  if v_decision not in ('verified', 'rejected') then
    raise exception '승인(verified) 또는 반려(rejected)만 처리할 수 있어요.' using errcode = '22023';
  end if;
  if v_note is not null and char_length(v_note) > 200 then
    raise exception '사유는 200자까지 쓸 수 있어요.' using errcode = '22023';
  end if;

  update public.runs
     set verify_status = v_decision,
         verify_note   = v_note,
         verified_at   = now(),
         verified_by   = auth.uid()
   where id = p_run_id
   returning * into v_row;

  return jsonb_build_object(
    'id', v_row.id,
    'user_id', v_row.user_id,
    'verify_status', v_row.verify_status,
    'verify_note', v_row.verify_note,
    'verified_at', v_row.verified_at,
    'verified_by', v_row.verified_by
  );
end;
$$;
revoke all on function public.admin_review_run(uuid, text, text) from public, anon;
grant execute on function public.admin_review_run(uuid, text, text) to authenticated;

-- (d) 의심 표시 — 서비스(AI 검증) 또는 그 크루원이 속한 크루의 owner/admin
create or replace function public.admin_flag_run(p_run_id uuid, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row  public.runs%rowtype;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_is_service boolean := coalesce(auth.role(), '') = 'service_role';
begin
  if not v_is_service then
    select * into v_row from public.runs where id = p_run_id;
    if v_row.id is null then
      raise exception '해당 기록을 찾을 수 없어요.' using errcode = 'P0002';
    end if;
    if not public.can_review_user_runs(v_row.user_id) then
      raise exception '운영진만 표시할 수 있어요.' using errcode = '42501';
    end if;
  end if;
  if v_note is null then
    raise exception '의심 사유를 적어 주세요.' using errcode = '22023';
  end if;
  if char_length(v_note) > 200 then
    raise exception '사유는 200자까지 쓸 수 있어요.' using errcode = '22023';
  end if;

  update public.runs
     set verify_status = 'flagged',
         verify_note   = v_note,
         verified_at   = now(),
         verified_by   = case when v_is_service then null else auth.uid() end
   where id = p_run_id
     and verify_status in ('pending', 'flagged')
   returning * into v_row;

  if v_row.id is null then
    raise exception '검토 대기 중인 기록만 의심 표시할 수 있어요.' using errcode = 'P0002';
  end if;

  return jsonb_build_object(
    'id', v_row.id,
    'verify_status', v_row.verify_status,
    'verify_note', v_row.verify_note
  );
end;
$$;
revoke all on function public.admin_flag_run(uuid, text) from public, anon;
grant execute on function public.admin_flag_run(uuid, text) to authenticated, service_role;

-- (e) 검증 필드 보호 트리거 — 관리자 판별을 크루 스코프로
create or replace function public.runs_verify_guard_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- 운영진(그 기록 주인의 크루 owner/admin) · service_role · 직접 SQL(postgres) 은 통과
  if coalesce(auth.role(), '') not in ('anon', 'authenticated')
     or public.can_review_user_runs(old.user_id) then
    return new;
  end if;
  -- 일반 크루원은 본인 기록의 검증 필드를 직접 바꿀 수 없다 (운영진 RPC · AI 검증 RPC 로만)
  new.verify_status := old.verify_status;
  new.verify_note := old.verify_note;
  new.verified_at := old.verified_at;
  new.verified_by := old.verified_by;
  new.proof_photo_url := old.proof_photo_url;
  new.ai_verification := old.ai_verification;
  new.ai_checked_at := old.ai_checked_at;
  return new;
end;
$$;

-- (e-2) INSERT 시 상태 트리거 — Android Health Connect 자동 연동 source('health_connect')를 'auto' 로 인정
--      (기존: garmin · strava · apple_health 만 auto — GOOGLE_PLAY_LAUNCH.md 2장)
create or replace function public.runs_verify_before_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.source in ('garmin', 'strava', 'apple_health', 'health_connect') then
    -- 워치·헬스 자동 연동 기록은 인증 사진이 필요 없다
    new.verify_status := 'auto';
  else
    -- 수동 기록: 인증 사진이 있을 때만 검토 대기(pending), 없으면 기존처럼 verified
    if coalesce(btrim(new.proof_photo_url), '') = '' then
      new.verify_status := 'verified';
      new.proof_photo_url := null;
    else
      new.verify_status := 'pending';
    end if;
  end if;
  new.verify_note := null;
  new.verified_at := null;
  new.verified_by := null;
  return new;
end;
$$;

-- (f) 크루원 목록 — 기존 0-인자(내가 운영진인 크루들의 합집합, 기존 ERC 앱용)
create or replace function public.admin_list_members()
returns table (
  user_id uuid,
  display_name text,
  nickname text,
  avatar_url text,
  role text,
  created_at timestamptz,
  garmin_connected boolean,
  run_count int,
  last_run_date date
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not exists (
    select 1 from public.crew_memberships m
     where m.user_id = auth.uid() and m.role in ('owner', 'admin')
  ) then
    raise exception '운영진만 볼 수 있어요.' using errcode = '42501';
  end if;

  return query
  select p.id as user_id,
         coalesce(nullif(btrim(p.display_name), ''), nullif(btrim(p.nickname), ''), '크루원')::text as display_name,
         p.nickname,
         p.avatar_url,
         (select m2.role
            from public.crew_memberships m2
           where m2.user_id = p.id
             and exists (
               select 1 from public.crew_memberships me
                where me.crew_id = m2.crew_id and me.user_id = auth.uid()
                  and me.role in ('owner', 'admin')
             )
           order by case m2.role when 'owner' then 0 when 'admin' then 1 else 2 end
           limit 1)::text as role,
         p.created_at,
         coalesce(p.garmin_connected, false) as garmin_connected,
         coalesce(r.run_count, 0)::int as run_count,
         r.last_run_date
    from public.profiles p
    left join lateral (
      select count(*)::int as run_count,
             max(ru.run_date) as last_run_date
        from public.runs ru
       where ru.user_id = p.id
         and ru.verify_status <> 'rejected'
    ) r on true
   where exists (
     select 1
       from public.crew_memberships target
       join public.crew_memberships me on me.crew_id = target.crew_id
      where target.user_id = p.id
        and me.user_id = auth.uid()
        and me.role in ('owner', 'admin')
   )
   order by case
              when exists (
                select 1 from public.crew_memberships mo
                 where mo.user_id = p.id and mo.role = 'owner'
                   and exists (select 1 from public.crew_memberships me2 where me2.crew_id = mo.crew_id and me2.user_id = auth.uid() and me2.role in ('owner','admin'))
              ) then 0
              when exists (
                select 1 from public.crew_memberships ma
                 where ma.user_id = p.id and ma.role = 'admin'
                   and exists (select 1 from public.crew_memberships me2 where me2.crew_id = ma.crew_id and me2.user_id = auth.uid() and me2.role in ('owner','admin'))
              ) then 1
              else 2
            end,
            p.created_at asc nulls last,
            p.display_name asc;
end;
$$;
revoke all on function public.admin_list_members() from public, anon;
grant execute on function public.admin_list_members() to authenticated;

-- (g) 크루원 목록 — 크루 지정 (v2)
create or replace function public.admin_list_members(p_crew_id uuid)
returns table (
  user_id uuid,
  display_name text,
  nickname text,
  avatar_url text,
  role text,
  created_at timestamptz,
  garmin_connected boolean,
  run_count int,
  last_run_date date
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_crew_admin(p_crew_id) then
    raise exception '운영진만 볼 수 있어요.' using errcode = '42501';
  end if;

  return query
  select p.id as user_id,
         coalesce(nullif(btrim(p.display_name), ''), nullif(btrim(p.nickname), ''), '크루원')::text as display_name,
         p.nickname,
         p.avatar_url,
         cm.role::text as role,
         cm.joined_at as created_at,
         coalesce(p.garmin_connected, false) as garmin_connected,
         coalesce(r.run_count, 0)::int as run_count,
         r.last_run_date
    from public.crew_memberships cm
    join public.profiles p on p.id = cm.user_id
    left join lateral (
      select count(*)::int as run_count,
             max(ru.run_date) as last_run_date
        from public.runs ru
       where ru.user_id = p.id
         and ru.verify_status <> 'rejected'
    ) r on true
   where cm.crew_id = p_crew_id
   order by case cm.role when 'owner' then 0 when 'admin' then 1 else 2 end,
            cm.joined_at asc nulls last,
            p.display_name asc;
end;
$$;
revoke all on function public.admin_list_members(uuid) from public, anon;
grant execute on function public.admin_list_members(uuid) to authenticated;

-- (h) 운영진 지정/해제 — 새 시그니처(크루 지정, v2)
create or replace function public.admin_set_member_role(p_crew_id uuid, target_user_id uuid, new_role text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_new         text := lower(btrim(coalesce(new_role, '')));
  v_target_role text;
begin
  if not public.is_crew_owner(p_crew_id) then
    raise exception '크루장만 운영진을 지정·해제할 수 있어요.' using errcode = '42501';
  end if;

  if v_new not in ('admin', 'member') then
    raise exception '운영진(admin) 또는 크루원(member)만 지정할 수 있어요.' using errcode = '22023';
  end if;

  if target_user_id is null then
    raise exception '대상 크루원을 찾을 수 없어요.' using errcode = '22023';
  end if;

  select cm.role into v_target_role
    from public.crew_memberships cm
   where cm.crew_id = p_crew_id and cm.user_id = target_user_id
   for update;

  if v_target_role is null then
    raise exception '해당 크루원을 찾을 수 없어요.' using errcode = 'P0002';
  end if;

  if v_target_role = 'owner' or target_user_id = auth.uid() then
    raise exception '크루장 자신의 역할은 바꿀 수 없어요.' using errcode = '22023';
  end if;

  if v_target_role = v_new then
    return jsonb_build_object('ok', true, 'user_id', target_user_id, 'role', v_new, 'changed', false);
  end if;

  update public.crew_memberships
     set role = v_new
   where crew_id = p_crew_id and user_id = target_user_id;

  return jsonb_build_object(
    'ok', true,
    'user_id', target_user_id,
    'role', v_new,
    'changed', true,
    'previous_role', v_target_role
  );
end;
$$;
revoke all on function public.admin_set_member_role(uuid, uuid, text) from public, anon;
grant execute on function public.admin_set_member_role(uuid, uuid, text) to authenticated;

-- (i) 운영진 지정/해제 — 기존 시그니처(크루는 내가 owner 인 크루로 자동 해석, 기존 ERC 앱용)
create or replace function public.admin_set_member_role(target_user_id uuid, new_role text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_crew uuid;
begin
  select cm.crew_id into v_crew
    from public.crew_memberships cm
   where cm.user_id = target_user_id
     and exists (
       select 1 from public.crew_memberships me
        where me.crew_id = cm.crew_id and me.user_id = auth.uid() and me.role = 'owner'
     )
   order by cm.joined_at asc
   limit 1;

  if v_crew is null then
    raise exception '크루장만 운영진을 지정·해제할 수 있어요.' using errcode = '42501';
  end if;

  return public.admin_set_member_role(v_crew, target_user_id, new_role);
end;
$$;
revoke all on function public.admin_set_member_role(uuid, text) from public, anon;
grant execute on function public.admin_set_member_role(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- 2-5. RLS 정책 전환 — 크루 간 데이터 완전 격리
--      · 크루 소유(regular_runs · announcements · comments) → is_crew_member / is_crew_admin
--      · 개인 소유(runs · cross_training_logs · race_interests · profiles) → shares_crew_with
--      · 부모 종속(regular_run_rsvps · run_cheers) → 부모 행의 크루로 판정
--      · 전역 관리(shoe_catalog · support_tickets) → is_platform_admin
--      · anon SELECT 회수 (로그아웃 화면은 auth-gate 로 본문 숨김 → 영향 없음)
-- ---------------------------------------------------------------------

-- profiles : 같은 크루원(또는 본인)만 읽기
drop policy if exists "profiles_select_all" on public.profiles;
drop policy if exists "profiles_select_crew" on public.profiles;
create policy "profiles_select_crew" on public.profiles
  for select to authenticated
  using (id = auth.uid() or public.shares_crew_with(id));
revoke select on table public.profiles from anon;
revoke select (id, display_name, nickname, role, avatar_url, kakao_id,
               garmin_connected, created_at, updated_at) on public.profiles from anon;

-- runs : 본인 + 같은 크루원 기록만
drop policy if exists "runs_select_all" on public.runs;
drop policy if exists "runs_select_crew" on public.runs;
create policy "runs_select_crew" on public.runs
  for select to authenticated
  using (user_id = auth.uid() or public.shares_crew_with(user_id));
revoke select on table public.runs from anon;

-- regular_runs : 크루원 읽기 · 크루 운영진 쓰기
drop policy if exists "regular_runs_select_all" on public.regular_runs;
drop policy if exists "regular_runs_select_crew" on public.regular_runs;
create policy "regular_runs_select_crew" on public.regular_runs
  for select to authenticated
  using (public.is_crew_member(crew_id));

drop policy if exists "regular_runs_insert_admin" on public.regular_runs;
create policy "regular_runs_insert_admin" on public.regular_runs
  for insert to authenticated
  with check (public.is_crew_admin(crew_id) and created_by = auth.uid());

drop policy if exists "regular_runs_update_owner" on public.regular_runs;
create policy "regular_runs_update_owner" on public.regular_runs
  for update to authenticated
  using (public.is_crew_admin(crew_id))
  with check (public.is_crew_admin(crew_id));

drop policy if exists "regular_runs_delete_owner" on public.regular_runs;
create policy "regular_runs_delete_owner" on public.regular_runs
  for delete to authenticated
  using (public.is_crew_admin(crew_id));
revoke select on table public.regular_runs from anon;

-- regular_run_rsvps : regular_runs.crew_id 경유 격리
drop policy if exists "regular_run_rsvps_select_all" on public.regular_run_rsvps;
drop policy if exists "regular_run_rsvps_select_crew" on public.regular_run_rsvps;
create policy "regular_run_rsvps_select_crew" on public.regular_run_rsvps
  for select to authenticated
  using (exists (
    select 1 from public.regular_runs r
     where r.id = run_id and public.is_crew_member(r.crew_id)
  ));

drop policy if exists "regular_run_rsvps_insert_own" on public.regular_run_rsvps;
create policy "regular_run_rsvps_insert_own" on public.regular_run_rsvps
  for insert to authenticated
  with check (
    auth.uid() = user_id
    and exists (
      select 1 from public.regular_runs r
       where r.id = run_id and public.is_crew_member(r.crew_id)
    )
  );

drop policy if exists "regular_run_rsvps_update_own" on public.regular_run_rsvps;
create policy "regular_run_rsvps_update_own" on public.regular_run_rsvps
  for update to authenticated
  using (auth.uid() = user_id)
  with check (
    auth.uid() = user_id
    and exists (
      select 1 from public.regular_runs r
       where r.id = run_id and public.is_crew_member(r.crew_id)
    )
  );
revoke select on table public.regular_run_rsvps from anon;

-- race_interests : 본인 것만 (기존 전체 공개 → 격리)
drop policy if exists "race_interests_select_all" on public.race_interests;
drop policy if exists "race_interests_select_own" on public.race_interests;
create policy "race_interests_select_own" on public.race_interests
  for select to authenticated
  using (user_id = auth.uid());
revoke select on table public.race_interests from anon;

-- announcements : 크루원 읽기 · 크루 운영진 쓰기
drop policy if exists "announcements_select_crew" on public.announcements;
create policy "announcements_select_crew" on public.announcements
  for select to authenticated
  using (public.is_crew_member(crew_id));

drop policy if exists "announcements_insert_admin" on public.announcements;
create policy "announcements_insert_admin" on public.announcements
  for insert to authenticated
  with check (public.is_crew_admin(crew_id) and author_id = auth.uid());

drop policy if exists "announcements_update_admin" on public.announcements;
create policy "announcements_update_admin" on public.announcements
  for update to authenticated
  using (public.is_crew_admin(crew_id))
  with check (public.is_crew_admin(crew_id));

drop policy if exists "announcements_delete_admin" on public.announcements;
create policy "announcements_delete_admin" on public.announcements
  for delete to authenticated
  using (public.is_crew_admin(crew_id));

-- comments : 크루원 읽기 · 본인 작성 · 본인/크루 운영진 삭제
drop policy if exists "comments_select_crew" on public.comments;
create policy "comments_select_crew" on public.comments
  for select to authenticated
  using (public.is_crew_member(crew_id));

drop policy if exists "comments_insert_own" on public.comments;
create policy "comments_insert_own" on public.comments
  for insert to authenticated
  with check (author_id = auth.uid() and public.is_crew_member(crew_id));

drop policy if exists "comments_delete_own_or_admin" on public.comments;
create policy "comments_delete_own_or_admin" on public.comments
  for delete to authenticated
  using (author_id = auth.uid() or public.is_crew_admin(crew_id));

-- run_cheers : runs 경유 격리 (그 기록이 보이는 사람만 응원 읽기/추가)
drop policy if exists "run_cheers_select_crew" on public.run_cheers;
create policy "run_cheers_select_crew" on public.run_cheers
  for select to authenticated
  using (public.can_view_run(run_id));

drop policy if exists "run_cheers_insert_own" on public.run_cheers;
create policy "run_cheers_insert_own" on public.run_cheers
  for insert to authenticated
  with check (user_id = auth.uid() and public.can_view_run(run_id));

-- cross_training_logs : 본인 + 같은 크루원만
drop policy if exists "cross_training_logs_select_crew" on public.cross_training_logs;
create policy "cross_training_logs_select_crew" on public.cross_training_logs
  for select to authenticated
  using (user_id = auth.uid() or public.shares_crew_with(user_id));
revoke select on table public.cross_training_logs from anon;

-- shoe_catalog : 읽기 공용 유지, 쓰기는 플랫폼 운영자만 (기존: ERC 관리자)
drop policy if exists "shoe_catalog_admin_write" on public.shoe_catalog;
create policy "shoe_catalog_admin_write" on public.shoe_catalog
  for all to authenticated
  using (public.is_platform_admin())
  with check (public.is_platform_admin());

-- support_tickets : 본인 · 플랫폼 운영자만
drop policy if exists "support_tickets_select_own" on public.support_tickets;
create policy "support_tickets_select_own" on public.support_tickets
  for select to authenticated
  using (user_id = auth.uid() or public.is_platform_admin());

drop policy if exists "support_tickets_admin_update" on public.support_tickets;
create policy "support_tickets_admin_update" on public.support_tickets
  for update to authenticated
  using (public.is_platform_admin())
  with check (public.is_platform_admin());

drop policy if exists "support_tickets_admin_delete" on public.support_tickets;
create policy "support_tickets_admin_delete" on public.support_tickets
  for delete to authenticated
  using (public.is_platform_admin());

-- 인증샷 비공개 버킷(run-proofs) : 본인 또는 "그 기록 주인이 속한 크루의 owner/admin" 만 열람 (기존: is_admin() = 전역)
drop policy if exists "run_proofs_select_own_or_admin" on storage.objects;
create policy "run_proofs_select_own_or_admin" on storage.objects
  for select to authenticated
  using (
    bucket_id = 'run-proofs'
    and (
      (storage.foldername(name))[1] = (auth.uid())::text
      or public.can_review_user_runs(
        case
          when (storage.foldername(name))[1] ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
            then ((storage.foldername(name))[1])::uuid
        end
      )
    )
  );

-- ---------------------------------------------------------------------
-- 2-6. 새 테이블 RLS + 권한
-- ---------------------------------------------------------------------
alter table public.crews enable row level security;
alter table public.crew_settings enable row level security;
alter table public.crew_destinations enable row level security;
alter table public.crew_memberships enable row level security;
alter table public.crew_subscriptions enable row level security;
alter table public.crew_ai_usage enable row level security;
alter table public.platform_admins enable row level security;

-- crews : 크루원 읽기 · 로그인 사용자 본인 소유로 생성 · 크루 운영진 수정 (요금·소유자·슬러그는 가드 트리거가 고정)
drop policy if exists "crews_select_member" on public.crews;
create policy "crews_select_member" on public.crews
  for select to authenticated
  using (public.is_crew_member(id) or owner_id = auth.uid());

drop policy if exists "crews_insert_own" on public.crews;
create policy "crews_insert_own" on public.crews
  for insert to authenticated
  with check (owner_id = auth.uid());

drop policy if exists "crews_update_admin" on public.crews;
create policy "crews_update_admin" on public.crews
  for update to authenticated
  using (public.is_crew_admin(id))
  with check (public.is_crew_admin(id));

-- crew_settings : 크루원 읽기 · 크루 운영진 쓰기
drop policy if exists "crew_settings_select_member" on public.crew_settings;
create policy "crew_settings_select_member" on public.crew_settings
  for select to authenticated
  using (public.is_crew_member(crew_id));

drop policy if exists "crew_settings_insert_admin" on public.crew_settings;
create policy "crew_settings_insert_admin" on public.crew_settings
  for insert to authenticated
  with check (public.is_crew_admin(crew_id));

drop policy if exists "crew_settings_update_admin" on public.crew_settings;
create policy "crew_settings_update_admin" on public.crew_settings
  for update to authenticated
  using (public.is_crew_admin(crew_id))
  with check (public.is_crew_admin(crew_id));

-- crew_destinations : 크루원 읽기 · 크루 운영진 쓰기
drop policy if exists "crew_destinations_select_member" on public.crew_destinations;
create policy "crew_destinations_select_member" on public.crew_destinations
  for select to authenticated
  using (public.is_crew_member(crew_id));

drop policy if exists "crew_destinations_admin_write" on public.crew_destinations;
create policy "crew_destinations_admin_write" on public.crew_destinations
  for all to authenticated
  using (public.is_crew_admin(crew_id))
  with check (public.is_crew_admin(crew_id));

-- crew_memberships : 같은 크루원 읽기 · 크루장만 역할 변경(가드 트리거) · 본인 탈퇴(owner 제외) · INSERT 정책 없음(RPC 전용)
drop policy if exists "crew_memberships_select_member" on public.crew_memberships;
create policy "crew_memberships_select_member" on public.crew_memberships
  for select to authenticated
  using (user_id = auth.uid() or public.is_crew_member(crew_id));

drop policy if exists "crew_memberships_update_owner" on public.crew_memberships;
create policy "crew_memberships_update_owner" on public.crew_memberships
  for update to authenticated
  using (public.is_crew_owner(crew_id))
  with check (public.is_crew_owner(crew_id));

drop policy if exists "crew_memberships_delete_self" on public.crew_memberships;
create policy "crew_memberships_delete_self" on public.crew_memberships
  for delete to authenticated
  using (user_id = auth.uid() and role <> 'owner');

-- crew_subscriptions : 크루 운영진만 읽기 (쓰기 정책 없음 → service_role 전용)
drop policy if exists "crew_subscriptions_select_admin" on public.crew_subscriptions;
create policy "crew_subscriptions_select_admin" on public.crew_subscriptions
  for select to authenticated
  using (public.is_crew_admin(crew_id));

-- crew_ai_usage : 크루 운영진만 읽기
drop policy if exists "crew_ai_usage_select_admin" on public.crew_ai_usage;
create policy "crew_ai_usage_select_admin" on public.crew_ai_usage
  for select to authenticated
  using (public.is_crew_admin(crew_id));

-- platform_admins : 본인 여부만 읽기
drop policy if exists "platform_admins_select_self" on public.platform_admins;
create policy "platform_admins_select_self" on public.platform_admins
  for select to authenticated
  using (user_id = auth.uid());

-- 테이블 권한
revoke all on public.crews, public.crew_settings, public.crew_destinations,
             public.crew_memberships, public.crew_subscriptions,
             public.crew_ai_usage, public.platform_admins from anon, public;

grant select, insert, update on public.crews to authenticated;
grant select, insert, update on public.crew_settings to authenticated;
grant select, insert, update, delete on public.crew_destinations to authenticated;
grant select, update, delete on public.crew_memberships to authenticated;   -- INSERT 는 RPC 만
grant select on public.crew_subscriptions to authenticated;
grant select on public.crew_ai_usage to authenticated;
grant select on public.platform_admins to authenticated;

grant select, insert, update, delete on public.crews, public.crew_settings,
      public.crew_destinations, public.crew_memberships, public.crew_subscriptions,
      public.crew_ai_usage, public.platform_admins to service_role;

-- =====================================================================
-- PART 3 — v2(멀티 크루) 클라이언트용 RPC · 가드 트리거 · Pro 게이트 · AI 검증
-- =====================================================================

-- ---------------------------------------------------------------------
-- 3-1. 가드 트리거
-- ---------------------------------------------------------------------
-- (a) crews 필드 가드 : 요금·소유자·슬러그는 클라이언트 불변 · 브랜딩(로고/패턴/컬러)은 Pro 만
create or replace function public.crews_guard_fields()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(auth.role(), '') in ('anon', 'authenticated')
     and not public.is_platform_admin() then
    if tg_op = 'INSERT' then
      new.slug := lower(btrim(new.slug));
      new.plan_tier := 'free';
      new.plan_expires_at := null;
      new.max_members := 50;
    else
      new.plan_tier := old.plan_tier;
      new.plan_expires_at := old.plan_expires_at;
      new.max_members := old.max_members;
      new.owner_id := old.owner_id;
      new.slug := old.slug;
      new.created_at := old.created_at;
      if (new.logo_url is distinct from old.logo_url
          or new.pattern_url is distinct from old.pattern_url
          or new.accent_color is distinct from old.accent_color)
         and not public.crew_is_pro(old.id) then
        raise exception '커스텀 로고·패턴·컬러는 크루장 Pro 기능이에요.' using errcode = '42501';
      end if;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists crews_guard_fields on public.crews;
create trigger crews_guard_fields
  before insert or update on public.crews
  for each row execute function public.crews_guard_fields();

-- (b) crews AFTER INSERT → 소유자 멤버십(owner) + 기본 crew_settings 자동 생성
create or replace function public.crews_bootstrap()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.crew_memberships (crew_id, user_id, role, joined_at)
  values (new.id, new.owner_id, 'owner', now())
  on conflict (crew_id, user_id) do update set role = 'owner';

  insert into public.crew_settings (crew_id) values (new.id)
  on conflict (crew_id) do nothing;

  return new;
end;
$$;

drop trigger if exists crews_bootstrap on public.crews;
create trigger crews_bootstrap
  after insert on public.crews
  for each row execute function public.crews_bootstrap();

-- (c) crew_memberships 가드 : 소속 불변 · 역할 변경은 크루장만 · owner 행 역할 불변
create or replace function public.crew_memberships_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(auth.role(), '') in ('anon', 'authenticated') then
    if new.crew_id is distinct from old.crew_id
       or new.user_id is distinct from old.user_id
       or new.joined_at is distinct from old.joined_at then
      raise exception '크루 소속 정보는 바꿀 수 없어요.' using errcode = '42501';
    end if;
    if new.role is distinct from old.role then
      if old.role = 'owner' then
        raise exception '크루장 역할은 바꿀 수 없어요.' using errcode = '42501';
      end if;
      if not public.is_crew_owner(old.crew_id) then
        raise exception '크루장만 운영진을 지정·해제할 수 있어요.' using errcode = '42501';
      end if;
      if new.role not in ('admin', 'member') then
        raise exception '운영진(admin) 또는 크루원(member)만 지정할 수 있어요.' using errcode = '22023';
      end if;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists crew_memberships_guard on public.crew_memberships;
create trigger crew_memberships_guard
  before update on public.crew_memberships
  for each row execute function public.crew_memberships_guard();

-- (d) crew_memberships 정원 가드 (무료 50명 · Pro 무제한)
create or replace function public.crew_memberships_limit()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_limit int;
  v_count int;
begin
  v_limit := public.crew_member_limit(new.crew_id);
  if v_limit is null then
    raise exception '크루를 찾을 수 없어요.' using errcode = 'P0002';
  end if;
  select count(*)::int into v_count
    from public.crew_memberships
   where crew_id = new.crew_id;
  if v_count >= v_limit then
    raise exception '이 크루는 정원(%)이 가득 찼어요. 크루장 Pro로 업그레이드하면 인원 무제한이에요.', v_limit
      using errcode = '23514';
  end if;
  return new;
end;
$$;

drop trigger if exists crew_memberships_limit on public.crew_memberships;
create trigger crew_memberships_limit
  before insert on public.crew_memberships
  for each row execute function public.crew_memberships_limit();

-- ---------------------------------------------------------------------
-- 3-2. 초대코드 헬퍼 (헷갈리는 0·O·1·I 제외, 8자)
-- ---------------------------------------------------------------------
create or replace function public.generate_crew_invite_code()
returns text
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_alpha constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code  text;
begin
  loop
    select string_agg(substr(v_alpha, 1 + floor(random() * length(v_alpha))::int, 1), '')
      into v_code
      from generate_series(1, 8);
    exit when not exists (select 1 from public.crews c where c.invite_code = v_code);
  end loop;
  return v_code;
end;
$$;
revoke all on function public.generate_crew_invite_code() from public, anon, authenticated;
grant execute on function public.generate_crew_invite_code() to service_role;

-- ---------------------------------------------------------------------
-- 3-3. 크루 만들기 · 초대코드 가입 · 미리보기 · 초대코드 재발급
-- ---------------------------------------------------------------------
create or replace function public.create_crew(
  p_name text,
  p_slug text default null,
  p_region text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_name text := btrim(coalesce(p_name, ''));
  v_slug text := lower(btrim(coalesce(p_slug, '')));
  v_code text;
  v_crew public.crews%rowtype;
begin
  if v_uid is null then
    raise exception '로그인이 필요해요.' using errcode = '42501';
  end if;
  if char_length(v_name) not between 1 and 40 then
    raise exception '크루 이름은 1~40자로 적어 주세요.' using errcode = '22023';
  end if;

  if v_slug = '' then
    v_slug := 'crew-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8);
  end if;
  if v_slug !~ '^[a-z0-9][a-z0-9-]{1,39}$' then
    raise exception '크루 주소는 영문 소문자·숫자·하이픈 2~40자로 적어 주세요.' using errcode = '22023';
  end if;

  v_code := public.generate_crew_invite_code();

  begin
    insert into public.crews (slug, name, region, invite_code, owner_id, plan_tier, plan_expires_at, max_members)
    values (v_slug, v_name, nullif(btrim(coalesce(p_region, '')), ''), v_code, v_uid, 'free', null, 50)
    returning * into v_crew;
  exception when unique_violation then
    raise exception '이미 쓰고 있는 크루 주소(@%)예요. 다른 주소를 넣어 주세요.', v_slug using errcode = '23505';
  end;

  -- crews_bootstrap 트리거가 owner 멤버십 + 기본 crew_settings 를 만든다
  return jsonb_build_object(
    'ok', true,
    'crew_id', v_crew.id,
    'slug', v_crew.slug,
    'name', v_crew.name,
    'invite_code', v_crew.invite_code
  );
end;
$$;
revoke all on function public.create_crew(text, text, text) from public, anon;
grant execute on function public.create_crew(text, text, text) to authenticated;

create or replace function public.preview_crew_by_invite_code(p_code text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_code text := upper(btrim(coalesce(p_code, '')));
  v_crew public.crews%rowtype;
begin
  if auth.uid() is null then
    raise exception '로그인이 필요해요.' using errcode = '42501';
  end if;
  select * into v_crew from public.crews where invite_code = v_code;
  if v_crew.id is null then
    return null;
  end if;
  return jsonb_build_object(
    'crew_id', v_crew.id,
    'slug', v_crew.slug,
    'name', v_crew.name,
    'region', v_crew.region,
    'logo_url', v_crew.logo_url,
    'accent_color', v_crew.accent_color,
    'member_count', public.crew_member_count(v_crew.id),
    'already_member', public.is_crew_member(v_crew.id)
  );
end;
$$;
revoke all on function public.preview_crew_by_invite_code(text) from public, anon;
grant execute on function public.preview_crew_by_invite_code(text) to authenticated;

create or replace function public.join_crew_by_invite_code(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_code text := upper(btrim(coalesce(p_code, '')));
  v_crew public.crews%rowtype;
  v_limit int;
begin
  if v_uid is null then
    raise exception '로그인이 필요해요.' using errcode = '42501';
  end if;

  select * into v_crew from public.crews where invite_code = v_code;
  if v_crew.id is null then
    raise exception '초대코드를 확인해 주세요.' using errcode = 'P0002';
  end if;

  if exists (
    select 1 from public.crew_memberships
     where crew_id = v_crew.id and user_id = v_uid
  ) then
    return jsonb_build_object(
      'ok', true, 'joined', false, 'already_member', true,
      'crew_id', v_crew.id, 'slug', v_crew.slug, 'name', v_crew.name
    );
  end if;

  v_limit := public.crew_member_limit(v_crew.id);
  if v_limit is not null and public.crew_member_count(v_crew.id) >= v_limit then
    raise exception '이 크루는 정원(%)이 가득 찼어요.', v_limit using errcode = '23514';
  end if;

  insert into public.crew_memberships (crew_id, user_id, role, joined_at)
  values (v_crew.id, v_uid, 'member', now())
  on conflict (crew_id, user_id) do nothing;

  return jsonb_build_object(
    'ok', true, 'joined', true, 'crew_id', v_crew.id, 'slug', v_crew.slug, 'name', v_crew.name
  );
end;
$$;
revoke all on function public.join_crew_by_invite_code(text) from public, anon;
grant execute on function public.join_crew_by_invite_code(text) to authenticated;

create or replace function public.regenerate_invite_code(p_crew_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_code text;
begin
  if not public.is_crew_admin(p_crew_id) then
    raise exception '크루장·운영진만 초대코드를 바꿀 수 있어요.' using errcode = '42501';
  end if;
  v_code := public.generate_crew_invite_code();
  update public.crews set invite_code = v_code where id = p_crew_id;
  return jsonb_build_object('ok', true, 'crew_id', p_crew_id, 'invite_code', v_code);
end;
$$;
revoke all on function public.regenerate_invite_code(uuid) from public, anon;
grant execute on function public.regenerate_invite_code(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 3-4. 요금제 적용 (Google Play Billing 검증 Edge Function · 플랫폼 운영자 전용)
--      Pro: max_members 100000, 만료 시 crew_member_limit 이 자동으로 50명으로 내려간다
-- ---------------------------------------------------------------------
create or replace function public.apply_crew_plan(
  p_crew_id uuid,
  p_tier text,
  p_expires_at timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tier text := lower(btrim(coalesce(p_tier, '')));
  v_crew public.crews%rowtype;
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_platform_admin() then
    raise exception '서버(service_role) 또는 플랫폼 운영자만 요금제를 바꿀 수 있어요.' using errcode = '42501';
  end if;
  if v_tier not in ('free', 'pro') then
    raise exception 'free 또는 pro 만 지정할 수 있어요.' using errcode = '22023';
  end if;

  update public.crews c
     set plan_tier = v_tier,
         plan_expires_at = case when v_tier = 'pro' then p_expires_at else null end,
         max_members = case when v_tier = 'pro' then 100000 else 50 end
   where c.id = p_crew_id
   returning * into v_crew;

  if v_crew.id is null then
    raise exception '크루를 찾을 수 없어요.' using errcode = 'P0002';
  end if;

  return jsonb_build_object(
    'ok', true, 'crew_id', v_crew.id, 'plan_tier', v_crew.plan_tier,
    'plan_expires_at', v_crew.plan_expires_at, 'max_members', v_crew.max_members,
    'is_pro', public.crew_is_pro(v_crew.id)
  );
end;
$$;
revoke all on function public.apply_crew_plan(uuid, text, timestamptz) from public, anon, authenticated;
grant execute on function public.apply_crew_plan(uuid, text, timestamptz) to service_role;

-- ---------------------------------------------------------------------
-- 3-5. AI 인증샷 자동 검증 결과 반영 (verify-run-proof Edge Function → service_role 전용)
--      pending 기록만 처리 · 월 사용량 1 증가 · 위조 의심은 flagged 로 남겨 운영진이 최종 결정
-- ---------------------------------------------------------------------
create or replace function public.apply_ai_verify_result(
  p_run_id uuid,
  p_decision text,
  p_note text default null,
  p_ai jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row      public.runs%rowtype;
  v_decision text := lower(btrim(coalesce(p_decision, '')));
  v_note     text := nullif(left(btrim(coalesce(p_note, '')), 200), '');
  v_crew     uuid;
  v_month    text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM');
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'service_role 전용이에요.' using errcode = '42501';
  end if;
  if v_decision not in ('verified', 'flagged') then
    raise exception 'verified 또는 flagged 만 반영할 수 있어요.' using errcode = '22023';
  end if;

  update public.runs
     set verify_status = v_decision,
         verify_note   = v_note,
         verified_at   = now(),
         verified_by   = null,
         ai_verification = coalesce(p_ai, ai_verification),
         ai_checked_at = now()
   where id = p_run_id
     and verify_status = 'pending'
   returning * into v_row;

  if v_row.id is null then
    return jsonb_build_object('ok', false, 'error', 'not_pending');
  end if;

  -- 이 기록 주인이 속한 Pro 크루 중 가장 먼저 가입한 크루에 사용량 1건을 붙인다
  select m.crew_id into v_crew
    from public.crew_memberships m
   where m.user_id = v_row.user_id
     and public.crew_is_pro(m.crew_id)
   order by m.joined_at asc
   limit 1;

  if v_crew is not null then
    insert into public.crew_ai_usage (crew_id, month, verify_count)
    values (v_crew, v_month, 1)
    on conflict (crew_id, month) do update
      set verify_count = public.crew_ai_usage.verify_count + 1,
          updated_at = now();
  end if;

  return jsonb_build_object(
    'ok', true,
    'run_id', v_row.id,
    'verify_status', v_row.verify_status,
    'verify_note', v_row.verify_note,
    'crew_id', v_crew,
    'month', v_month
  );
end;
$$;
revoke all on function public.apply_ai_verify_result(uuid, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.apply_ai_verify_result(uuid, text, text, jsonb) to service_role;

notify pgrst, 'reload schema';

commit;

-- =====================================================================
-- PART 4 — (주석 전용 · 자동 실행 안 함) v2 클라이언트 배포·검증 뒤에만 할 정리
-- =====================================================================
-- 1) 전환용 기본값 제거 + NOT NULL 강제 (모든 쓰기가 crew_id 를 보내는 것을 확인한 뒤)
--    alter table public.regular_runs  alter column crew_id drop default;
--    alter table public.announcements alter column crew_id drop default;
--    alter table public.comments      alter column crew_id drop default;
--    alter table public.regular_runs  alter column crew_id set not null;
--    alter table public.announcements alter column crew_id set not null;
--    alter table public.comments      alter column crew_id set not null;
--
-- 2) handle_new_user() 의 "[전환 기간 한정] ERC 자동 가입" 블록 제거 (v2 부터는 초대코드로만 가입)
--
-- 3) 레거시 정리 — profiles.role / is_admin() / profiles_guard_role_* 트리거
--    · 새 클라이언트는 crew_memberships.role · my_crews.role 만 읽는다
--    · is_admin() 은 이 초안 이후 어떤 정책·함수에서도 쓰이지 않는다
--    drop function if exists public.is_admin();
--    alter table public.profiles drop column if exists role;
--
-- 4) 엣지 함수 크루 스코프 수정(코드 배포) — ARCHITECTURE.md 9장 참고
--    regular-run-reminder · announcement-notify · rain-cancel-notify ·
--    morning-weather-notify · send-push(FCM 추가) · delete-account(크루장 탈퇴 가드) 등
-- =====================================================================
