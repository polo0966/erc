-- ERC (에코러닝크루) 웹앱 — Supabase 스키마
-- 프로젝트: erc-running-club (kmkokevukiwckbyrtcjw)
-- 작성일: 2026-12-24
-- 실행: Supabase SQL Editor에서 이 파일 전체를 실행 (idempotent — 여러 번 실행해도 안전)

create extension if not exists pgcrypto;

-- =====================================================================
-- 1. profiles : 카카오 로그인 사용자 프로필 (auth.users 1:1)
-- =====================================================================
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '크루원',
  nickname text,
  birth_year int check (birth_year is null or birth_year between 1900 and 2100),
  role text not null default 'member' check (role in ('owner', 'admin', 'member')),
  avatar_url text,
  kakao_id text,
  garmin_connected boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- =====================================================================
-- 2. runs : 러닝 기록 (랭킹·피드의 원천 데이터)
-- =====================================================================
create table if not exists public.runs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  run_date date not null default current_date,
  distance_km numeric(6,2) not null check (distance_km > 0),
  duration_sec int not null check (duration_sec > 0),
  pace_sec_per_km int check (pace_sec_per_km is null or pace_sec_per_km > 0),
  source text not null default 'manual',
  external_id text,
  route_polyline jsonb,
  route_coords jsonb,
  notes text,
  created_at timestamptz not null default now()
);
create index if not exists idx_runs_user_date on public.runs (user_id, run_date desc);
create index if not exists idx_runs_date on public.runs (run_date desc);

-- =====================================================================
-- 3. regular_runs : 정기런 (수요일 20:00 · 수자인 버스정류장) · 주말 LSD (토요일 06:00)
-- =====================================================================
create table if not exists public.regular_runs (
  id uuid primary key default gen_random_uuid(),
  run_at timestamptz not null,
  title text not null default '정기런',
  location text not null default '수자인 버스정류장',
  distance_km numeric(5,1),
  pace_group text,
  is_rain_cancelled boolean not null default false,
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (title, run_at)
);
create index if not exists idx_regular_runs_at on public.regular_runs (run_at);

-- =====================================================================
-- 4. regular_run_rsvps : 정기런 참석 여부 + 페이싱 그룹
-- =====================================================================
create table if not exists public.regular_run_rsvps (
  run_id uuid not null references public.regular_runs(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'going' check (status in ('going', 'absent', 'undecided')),
  pace_group text,
  updated_at timestamptz not null default now(),
  primary key (run_id, user_id)
);

-- =====================================================================
-- 5. race_interests : 대회 참가·관심 등록
-- =====================================================================
create table if not exists public.race_interests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  race_key text not null,
  status text not null default 'interested' check (status in ('interested', 'joined')),
  created_at timestamptz not null default now(),
  unique (user_id, race_key)
);
create index if not exists idx_race_interests_race on public.race_interests (race_key);

-- =====================================================================
-- 6. gears : 러닝화 기어 (500km 교체 알림)
-- =====================================================================
create table if not exists public.gears (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  brand text,
  model text,
  distance_km numeric(7,1) not null default 0 check (distance_km >= 0),
  goal_km numeric(6,1) not null default 500 check (goal_km > 0),
  retired boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists idx_gears_user on public.gears (user_id);

-- =====================================================================
-- 7. 트리거: 새 auth.users 행 → profiles 자동 생성 (카카오 메타데이터 반영)
-- =====================================================================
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
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- updated_at 자동 갱신
create or replace function public.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists profiles_touch_updated_at on public.profiles;
create trigger profiles_touch_updated_at
  before update on public.profiles
  for each row execute function public.touch_updated_at();

drop trigger if exists rsvps_touch_updated_at on public.regular_run_rsvps;
create trigger rsvps_touch_updated_at
  before update on public.regular_run_rsvps
  for each row execute function public.touch_updated_at();

-- 페이스(초/km) 자동 계산: duration_sec / distance_km
create or replace function public.set_run_pace()
returns trigger
language plpgsql
as $$
begin
  if new.pace_sec_per_km is null and new.distance_km > 0 then
    new.pace_sec_per_km := round(new.duration_sec / new.distance_km)::int;
  end if;
  return new;
end;
$$;

drop trigger if exists runs_set_pace on public.runs;
create trigger runs_set_pace
  before insert or update of duration_sec, distance_km on public.runs
  for each row execute function public.set_run_pace();

-- =====================================================================
-- 8. 관리자 판별 헬퍼
-- =====================================================================
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role in ('owner', 'admin')
  );
$$;

-- =====================================================================
-- 9. 행 수준 보안 (RLS)
-- =====================================================================
alter table public.profiles enable row level security;
alter table public.runs enable row level security;
alter table public.regular_runs enable row level security;
alter table public.regular_run_rsvps enable row level security;
alter table public.race_interests enable row level security;
alter table public.gears enable row level security;

-- profiles : 크루원 누구나(비로그인 포함) 명단·랭킹 이름 읽기, 본인만 생성/수정
drop policy if exists "profiles_select_all" on public.profiles;
create policy "profiles_select_all" on public.profiles
  for select using (true);

drop policy if exists "profiles_insert_own" on public.profiles;
create policy "profiles_insert_own" on public.profiles
  for insert to authenticated with check (auth.uid() = id);

drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_update_own" on public.profiles
  for update to authenticated using (auth.uid() = id) with check (auth.uid() = id);

-- runs : 랭킹/피드 공개 읽기, 본인 기록만 추가·수정·삭제
drop policy if exists "runs_select_all" on public.runs;
create policy "runs_select_all" on public.runs
  for select using (true);

drop policy if exists "runs_insert_own" on public.runs;
create policy "runs_insert_own" on public.runs
  for insert to authenticated with check (auth.uid() = user_id);

drop policy if exists "runs_update_own" on public.runs;
create policy "runs_update_own" on public.runs
  for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "runs_delete_own" on public.runs;
create policy "runs_delete_own" on public.runs
  for delete to authenticated using (auth.uid() = user_id);

-- regular_runs : 공개 읽기, 일정 편집(INSERT/UPDATE/DELETE)은 크루장(owner)·운영진(admin)만
--  (2026-12-25 강화 — 일반 member 는 직접 REST 호출로도 수정·삭제 불가)
drop policy if exists "regular_runs_select_all" on public.regular_runs;
create policy "regular_runs_select_all" on public.regular_runs
  for select using (true);

drop policy if exists "regular_runs_insert_own" on public.regular_runs;
drop policy if exists "regular_runs_insert_admin" on public.regular_runs;
create policy "regular_runs_insert_admin" on public.regular_runs
  for insert to authenticated with check (public.is_admin() and created_by = auth.uid());

drop policy if exists "regular_runs_update_owner" on public.regular_runs;
create policy "regular_runs_update_owner" on public.regular_runs
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists "regular_runs_delete_owner" on public.regular_runs;
create policy "regular_runs_delete_owner" on public.regular_runs
  for delete to authenticated
  using (public.is_admin());

-- regular_run_rsvps : 공개 읽기(참가 인원 집계), 본인 것만 쓰기
drop policy if exists "regular_run_rsvps_select_all" on public.regular_run_rsvps;
create policy "regular_run_rsvps_select_all" on public.regular_run_rsvps
  for select using (true);

drop policy if exists "regular_run_rsvps_insert_own" on public.regular_run_rsvps;
create policy "regular_run_rsvps_insert_own" on public.regular_run_rsvps
  for insert to authenticated with check (auth.uid() = user_id);

drop policy if exists "regular_run_rsvps_update_own" on public.regular_run_rsvps;
create policy "regular_run_rsvps_update_own" on public.regular_run_rsvps
  for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "regular_run_rsvps_delete_own" on public.regular_run_rsvps;
create policy "regular_run_rsvps_delete_own" on public.regular_run_rsvps
  for delete to authenticated using (auth.uid() = user_id);

-- race_interests : 공개 읽기, 본인 것만 쓰기
drop policy if exists "race_interests_select_all" on public.race_interests;
create policy "race_interests_select_all" on public.race_interests
  for select using (true);

drop policy if exists "race_interests_insert_own" on public.race_interests;
create policy "race_interests_insert_own" on public.race_interests
  for insert to authenticated with check (auth.uid() = user_id);

drop policy if exists "race_interests_update_own" on public.race_interests;
create policy "race_interests_update_own" on public.race_interests
  for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "race_interests_delete_own" on public.race_interests;
create policy "race_interests_delete_own" on public.race_interests
  for delete to authenticated using (auth.uid() = user_id);

-- gears : 본인 것만 읽기/쓰기
drop policy if exists "gears_own_select" on public.gears;
create policy "gears_own_select" on public.gears
  for select to authenticated using (auth.uid() = user_id);

drop policy if exists "gears_own_insert" on public.gears;
create policy "gears_own_insert" on public.gears
  for insert to authenticated with check (auth.uid() = user_id);

drop policy if exists "gears_own_update" on public.gears;
create policy "gears_own_update" on public.gears
  for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "gears_own_delete" on public.gears;
create policy "gears_own_delete" on public.gears
  for delete to authenticated using (auth.uid() = user_id);

-- =====================================================================
-- 10. 랭킹 뷰 (security_invoker: 조회자 권한으로 RLS 적용)
-- =====================================================================
create or replace view public.monthly_rankings
with (security_invoker = true) as
select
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
group by r.user_id, p.display_name, p.avatar_url, date_trunc('month', r.run_date);

create or replace view public.weekly_rankings
with (security_invoker = true) as
select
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
group by r.user_id, p.display_name, p.avatar_url, date_trunc('week', r.run_date);

-- =====================================================================
-- 11. 권한 (anon: 공개 읽기 / authenticated: 본인 쓰기)
-- =====================================================================
grant usage on schema public to anon, authenticated;

grant select on public.profiles, public.runs, public.regular_runs, public.regular_run_rsvps, public.race_interests
  to anon, authenticated;
grant select on public.monthly_rankings, public.weekly_rankings to anon, authenticated;

grant insert, update, delete on public.profiles, public.runs, public.regular_runs, public.regular_run_rsvps, public.race_interests, public.gears
  to authenticated;
grant select on public.gears to authenticated;

grant execute on function public.is_admin() to anon, authenticated;

-- =====================================================================
-- 11b. Garmin Connect 자동 연동 (OAuth 2.0 + PKCE S256)
--  · 가민 액세스/리프레시 토큰은 Edge Function(service_role)만 읽고 쓴다.
--    anon/authenticated에는 테이블 권한을 전혀 주지 않는다.
-- =====================================================================
alter table public.runs add column if not exists external_id text;
-- 가민 activityId(또는 summaryId) 기반 upsert — NULL은 여러 행 허용, 값이 있으면 유일
create unique index if not exists runs_external_id_key on public.runs (external_id);

create table if not exists public.garmin_connections (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  garmin_user_id text not null unique,
  access_token text not null,
  refresh_token text,
  expires_at timestamptz,
  refresh_token_expires_at timestamptz,
  scope text,
  connected_at timestamptz not null default now(),
  last_synced_at timestamptz,
  updated_at timestamptz not null default now()
);
create index if not exists idx_garmin_connections_garmin_user on public.garmin_connections (garmin_user_id);

-- OAuth PKCE state + code_verifier (15분 유효, 1회용)
create table if not exists public.oauth_states (
  state text primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  code_verifier text not null,
  redirect_after text,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '15 minutes')
);
create index if not exists idx_oauth_states_expires on public.oauth_states (expires_at);

drop trigger if exists garmin_connections_touch_updated_at on public.garmin_connections;
create trigger garmin_connections_touch_updated_at
  before update on public.garmin_connections
  for each row execute function public.touch_updated_at();

alter table public.garmin_connections enable row level security;
alter table public.oauth_states enable row level security;

-- 토큰·state 테이블: 클라이언트 직접 접근 전면 차단 (Edge Function service_role 전용)
revoke all on public.garmin_connections from anon, authenticated;
revoke all on public.oauth_states from anon, authenticated;

-- UI용 안전 상태 뷰: 로그인한 본인 것만, 토큰 컬럼 제외
create or replace view public.garmin_connection_status as
select user_id, connected_at, last_synced_at
from public.garmin_connections
where user_id = auth.uid();
revoke all on public.garmin_connection_status from anon, authenticated;
grant select on public.garmin_connection_status to authenticated;

-- Edge Function(service_role)가 토큰·state·러닝·프로필을 읽고 쓸 수 있게 (service_role은 RLS 우회)
grant select, insert, update, delete on public.garmin_connections, public.oauth_states to service_role;
grant select, insert, update on public.runs to service_role;
grant select, update on public.profiles to service_role;
grant select on public.garmin_connection_status to service_role;

-- =====================================================================
-- 12. 다음 4주 정기런 시드 (수요일 20:00 KST · 수자인 버스정류장)
-- =====================================================================
insert into public.regular_runs (run_at, title, location, distance_km)
select w, '정기런', '수자인 버스정류장', 6.0
from (
  select gs as w
  from generate_series(
    (date_trunc('week', now() at time zone 'Asia/Seoul') + interval '2 days 20 hours') at time zone 'Asia/Seoul',
    (now() at time zone 'Asia/Seoul') + interval '35 days',
    interval '7 days'
  ) as gs
) s
where w > now()
on conflict (title, run_at) do nothing;

-- =====================================================================
-- 13. 문의/버그제보 + 알림 설정/웹 푸시 (2026-12-25 추가)
--    ※ 상세 마이그레이션: supabase/migrations/2026-12-25_support_notifications.sql
-- =====================================================================
create extension if not exists pgcrypto;

create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references public.profiles(id) on delete set null,
  category text not null check (category in ('inquiry', 'bug', 'feature')),
  title text not null check (char_length(title) between 1 and 200),
  body text not null check (char_length(body) between 1 and 5000),
  contact_email text check (contact_email is null or char_length(contact_email) <= 320),
  device_info jsonb not null default '{}'::jsonb,
  page_url text,
  app_version text,
  status text not null default 'open' check (status in ('open', 'in_review', 'answered', 'closed')),
  admin_reply text,
  answered_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_support_tickets_user on public.support_tickets (user_id, created_at desc);
create index if not exists idx_support_tickets_status on public.support_tickets (status, created_at desc);

drop trigger if exists support_tickets_touch_updated_at on public.support_tickets;
create trigger support_tickets_touch_updated_at
  before update on public.support_tickets
  for each row execute function public.touch_updated_at();

alter table public.support_tickets enable row level security;

drop policy if exists "support_tickets_select_own" on public.support_tickets;
create policy "support_tickets_select_own" on public.support_tickets
  for select to authenticated
  using (user_id = auth.uid() or public.is_admin());
drop policy if exists "support_tickets_insert_own" on public.support_tickets;
create policy "support_tickets_insert_own" on public.support_tickets
  for insert to authenticated
  with check (user_id = auth.uid());
drop policy if exists "support_tickets_admin_update" on public.support_tickets;
create policy "support_tickets_admin_update" on public.support_tickets
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());
drop policy if exists "support_tickets_admin_delete" on public.support_tickets;
create policy "support_tickets_admin_delete" on public.support_tickets
  for delete to authenticated
  using (public.is_admin());
revoke all on public.support_tickets from anon;
grant select, insert on public.support_tickets to authenticated;
grant select, insert, update, delete on public.support_tickets to service_role;

create table if not exists public.notification_preferences (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  push_enabled boolean not null default false,
  garmin_sync boolean not null default true,
  regular_run_reminders boolean not null default true,
  crew_social boolean not null default true,
  inquiry_replies boolean not null default true,
  morning_weather boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
drop trigger if exists notification_preferences_touch_updated_at on public.notification_preferences;
create trigger notification_preferences_touch_updated_at
  before update on public.notification_preferences
  for each row execute function public.touch_updated_at();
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
grant select, insert, update on public.notification_preferences to authenticated;
grant select, insert, update, delete on public.notification_preferences to service_role;

create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  user_agent text,
  platform text,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_push_subscriptions_user on public.push_subscriptions (user_id);
drop trigger if exists push_subscriptions_touch_updated_at on public.push_subscriptions;
create trigger push_subscriptions_touch_updated_at
  before update on public.push_subscriptions
  for each row execute function public.touch_updated_at();
alter table public.push_subscriptions enable row level security;
drop policy if exists "push_subscriptions_own_select" on public.push_subscriptions;
create policy "push_subscriptions_own_select" on public.push_subscriptions
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "push_subscriptions_own_insert" on public.push_subscriptions;
create policy "push_subscriptions_own_insert" on public.push_subscriptions
  for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "push_subscriptions_own_update" on public.push_subscriptions;
create policy "push_subscriptions_own_update" on public.push_subscriptions
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "push_subscriptions_own_delete" on public.push_subscriptions;
create policy "push_subscriptions_own_delete" on public.push_subscriptions
  for delete to authenticated using (user_id = auth.uid());
revoke all on public.push_subscriptions from anon;
grant select, insert, update, delete on public.push_subscriptions to authenticated;
grant select, insert, update, delete on public.push_subscriptions to service_role;

-- =====================================================================
-- 14. 가민 토큰 자동 갱신 상태 + 회원 탈퇴 권한 + 네이티브 푸시 토큰 (2026-12-25 추가)
--    ※ 상세 마이그레이션: supabase/migrations/2026-12-25_token_refresh_account_deletion.sql
-- =====================================================================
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

create or replace view public.garmin_connection_status as
select user_id, connected_at, last_synced_at, status, expires_at, refresh_token_expires_at, last_refresh_at
from public.garmin_connections
where user_id = auth.uid();
revoke all on public.garmin_connection_status from anon, authenticated;
grant select on public.garmin_connection_status to authenticated, service_role;

-- delete-account(service_role) 삭제 권한
grant select, insert, update, delete on public.runs to service_role;
grant select, update, delete on public.profiles to service_role;
grant select, delete on public.regular_run_rsvps, public.race_interests, public.gears to service_role;
grant select, delete on public.support_tickets to service_role;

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

-- =====================================================================
-- 15. Strava OAuth 2.0 + 웹훅 자동 연동 (2026-12-25 추가)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-25_strava_oauth.sql
-- =====================================================================
create table if not exists public.strava_connections (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  athlete_id bigint not null unique,
  access_token text not null,
  refresh_token text not null,
  expires_at timestamptz not null,
  scope text,
  status text not null default 'active' check (status in ('active', 'reconnect_required')),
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
revoke all on public.strava_connections from anon, authenticated, public;
grant select, insert, update, delete on public.strava_connections to service_role;

create or replace view public.strava_connection_status as
select user_id, connected_at, last_synced_at, status, expires_at, scope
from public.strava_connections
where user_id = auth.uid();
revoke all on public.strava_connection_status from anon, public;
grant select on public.strava_connection_status to authenticated, service_role;

-- =====================================================================
-- 16. 가입 온보딩 · 약관 동의 · 크루원 생일(월/일) (2026-12-25 추가)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-25_onboarding_birthdays.sql
-- =====================================================================
create table if not exists public.profile_contacts (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text,
  phone text,
  birth_year smallint check (birth_year is null or birth_year between 1900 and 2026),
  updated_at timestamptz not null default now()
);
alter table public.profile_contacts add column if not exists birth_year smallint;
drop constraint if exists profile_contacts_birth_year_check on public.profile_contacts;
alter table public.profile_contacts
  add constraint profile_contacts_birth_year_check
  check (birth_year is null or birth_year between 1900 and 2026);
drop trigger if exists profile_contacts_touch_updated_at on public.profile_contacts;
create trigger profile_contacts_touch_updated_at
  before update on public.profile_contacts
  for each row execute function public.touch_updated_at();
alter table public.profile_contacts enable row level security;
drop policy if exists "profile_contacts_own_select" on public.profile_contacts;
create policy "profile_contacts_own_select" on public.profile_contacts
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "profile_contacts_own_insert" on public.profile_contacts;
create policy "profile_contacts_own_insert" on public.profile_contacts
  for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "profile_contacts_own_update" on public.profile_contacts;
create policy "profile_contacts_own_update" on public.profile_contacts
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "profile_contacts_own_delete" on public.profile_contacts;
create policy "profile_contacts_own_delete" on public.profile_contacts
  for delete to authenticated using (user_id = auth.uid());
revoke all on public.profile_contacts from anon, public;
grant select, insert, update, delete on public.profile_contacts to authenticated;
grant select, insert, update, delete on public.profile_contacts to service_role;

alter table public.profiles
  add column if not exists birth_month smallint,
  add column if not exists birth_day smallint,
  add column if not exists birthday_public boolean not null default true,
  add column if not exists terms_agreed_at timestamptz,
  add column if not exists privacy_agreed_at timestamptz,
  add column if not exists location_terms_agreed_at timestamptz,
  add column if not exists onboarding_completed_at timestamptz;

create or replace view public.crew_birthdays as
select p.id as user_id, p.display_name, p.birth_month, p.birth_day
from public.profiles p
where p.birthday_public = true
  and p.birth_month is not null
  and p.birth_day is not null;
revoke all on public.crew_birthdays from anon, public;
grant select on public.crew_birthdays to authenticated, service_role;

create or replace view public.my_profile as
select p.id, p.birth_month, p.birth_day, p.birthday_public,
       p.terms_agreed_at, p.privacy_agreed_at, p.location_terms_agreed_at, p.onboarding_completed_at
from public.profiles p
where p.id = auth.uid();
revoke all on public.my_profile from anon, public;
grant select on public.my_profile to authenticated, service_role;

revoke select on public.profiles from anon, authenticated;
grant select (
  id, display_name, nickname, role, avatar_url, kakao_id,
  garmin_connected, created_at, updated_at
) on public.profiles to anon, authenticated;
-- 출생연도는 민감정보(나이) — 공개 profiles 에서는 SELECT 권한도 회수(비공개 테이블: profile_contacts.birth_year)
revoke select (birth_year) on public.profiles from anon, authenticated;
grant select, update, delete on public.profiles to service_role;

-- =====================================================================
-- 17. 가민 GPS 경로 실루엣 · 정기런 일정 편집 권한 (2026-12-25 추가)
--     ※ 상세 마이그레이션:
--        supabase/migrations/2026-12-25_runs_gps_route.sql
--        supabase/migrations/2026-12-25_regular_runs_admin_edit.sql
-- =====================================================================
-- runs.route_polyline : 가민 activityDetails 샘플에서 추출한 정규화 실루엣
--   [[x,y],...] (0..1 · 북쪽이 위 · 종횡비 보존 · 원본 위경도 미저장). GPS 없는 기록은 NULL.
alter table public.runs add column if not exists route_polyline jsonb;
alter table public.runs drop constraint if exists runs_route_polyline_shape;
alter table public.runs
  add constraint runs_route_polyline_shape
  check (
    route_polyline is null
    or (
      jsonb_typeof(route_polyline) = 'array'
      and jsonb_array_length(
        case when jsonb_typeof(route_polyline) = 'array' then route_polyline else '[]'::jsonb end
      ) between 2 and 200
      and jsonb_typeof(route_polyline -> 0) = 'array'
      and jsonb_typeof(route_polyline -> -1) = 'array'
    )
  );
comment on column public.runs.route_polyline is
  '가민 GPS 경로에서 추출한 정규화 실루엣 [[x,y],...] (0..1 · 북쪽이 위 · 종횡비 보존). GPS 없는 기록은 NULL';

-- runs.route_coords : 다크 카드 실제 지도 배경용 단순화 실좌표 [[lat,lng],...]
--   최대 140점 · 소수 5자리 · lat -90..90 · lng -180..180 · 크루장 승인(출발지 노출 허용)
--   ※ 상세 마이그레이션: supabase/migrations/2026-12-25_runs_route_coords.sql
alter table public.runs add column if not exists route_coords jsonb;
create or replace function public.runs_route_coords_valid(v jsonb) returns boolean
language sql immutable
as $$
  select v is null or (
    jsonb_typeof(v) = 'array'
    and jsonb_array_length(v) between 2 and 140
    and not exists (
      select 1
      from jsonb_array_elements(v) as e
      where case
        when jsonb_typeof(e) is distinct from 'array' then true
        when jsonb_array_length(e) <> 2 then true
        when jsonb_typeof(e -> 0) is distinct from 'number' then true
        when jsonb_typeof(e -> 1) is distinct from 'number' then true
        else (e ->> 0)::numeric not between -90 and 90
          or (e ->> 1)::numeric not between -180 and 180
      end
    )
  )
$$;
alter table public.runs drop constraint if exists runs_route_coords_shape;
alter table public.runs
  add constraint runs_route_coords_shape
  check (public.runs_route_coords_valid(route_coords));
comment on column public.runs.route_coords is
  '가민 GPS 경로에서 추출한 단순화 실제 좌표 [[lat,lng],...] (최대 140점 · 소수 5자리 · lat -90..90 · lng -180..180). 다크 카드 실제 지도 배경용. GPS 없는 기록은 NULL';

-- 크루장 부트스트랩: owner/admin 이 한 명도 없으면 가장 먼저 가입한 계정(앱 개설자)을 owner 로 지정
update public.profiles
set role = 'owner'
where id = (select id from public.profiles order by created_at asc limit 1)
  and not exists (select 1 from public.profiles where role in ('owner', 'admin'));

-- 운영진(admin) 지정 — 2026-12-25 크루장 요청: 김현우(Sean KIM) 한 명만 해당(이름 일치 확인).
--   ※ '최재훈'은 아직 public.profiles 에 없어 아무도 지정하지 않음.
update public.profiles
set role = 'admin'
where id = 'c1d650bd-a6e8-4223-a70d-641c4d5698d1'
  and (display_name ilike '%김현우%' or nickname ilike '%김현우%')
  and role = 'member';

-- =====================================================================
-- ERC 오늘운동 피드 — 기기명 · 운동 유형 · 시작 시각 (2026-12-26)
--   ※ 상세 마이그레이션: supabase/migrations/2026-12-26_runs_device_and_type.sql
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

-- =====================================================================
-- ERC 기어 — 공식 제품 사진 + shoe_catalog (2026-12-26)
--   ※ 상세 마이그레이션: supabase/migrations/2026-12-26_gears_photo_url.sql
-- =====================================================================
create table if not exists public.shoe_catalog (
  id uuid primary key default gen_random_uuid(),
  brand text not null,
  model text not null,
  colorway text,
  aliases text[] not null default '{}',
  default_goal_km numeric(6,1) not null default 500 check (default_goal_km > 0),
  photo_url text,
  source text not null default 'curated' check (source in ('curated', 'search_cache')),
  verified boolean not null default true,
  created_at timestamptz not null default now()
);
create index if not exists idx_shoe_catalog_brand_model on public.shoe_catalog (brand, model);
alter table public.shoe_catalog enable row level security;
drop policy if exists "shoe_catalog_select_authenticated" on public.shoe_catalog;
create policy "shoe_catalog_select_authenticated" on public.shoe_catalog
  for select to authenticated using (true);
drop policy if exists "shoe_catalog_admin_write" on public.shoe_catalog;
create policy "shoe_catalog_admin_write" on public.shoe_catalog
  for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select on public.shoe_catalog to authenticated;
grant insert, update, delete on public.shoe_catalog to authenticated, service_role;

alter table public.gears add column if not exists photo_url text;
alter table public.gears add column if not exists catalog_id uuid references public.shoe_catalog(id) on delete set null;
comment on column public.gears.photo_url is
  '러닝화 사진 URL — 공식 제품 사진 상대경로(./assets/shoes/…) 또는 gear-photos 버킷 공개 URL. 없으면 NULL';
comment on column public.gears.catalog_id is
  '러닝화 카탈로그(public.shoe_catalog) 연결. 직접 입력한 신발은 NULL';

insert into public.shoe_catalog (brand, model, colorway, aliases, default_goal_km, photo_url, source, verified)
select v.brand, v.model, v.colorway, v.aliases, v.default_goal_km, v.photo_url, 'curated', true
from (values
  ('아디다스', '아디제로 에보 SL 2', '에키텐',
     array['에보슬2', '에보슬 2', '에키텐', '에보sl2', 'evo sl 2', 'evo sl2']::text[],
     650.0::numeric, './assets/shoes/evo-sl-2-ekiden.jpg'),
  ('나이키', '보메로 플러스', '올화이트',
     array['보메로', '보메로 플러스', '올화이트', '올흰', 'vomero plus', 'vomero']::text[],
     1000.0::numeric, './assets/shoes/vomero-plus-white.jpg'),
  ('리닝', '적토 9', '블랙',
     array['적토', '적토9', '적토끼9', '적토끼 9', '레드헤어 9', 'red hare 9']::text[],
     650.0::numeric, './assets/shoes/red-hare-9-black.jpg'),
  ('써코니', '엔돌핀 스피드 4', '파랑',
     array['엔돌핀', '엔돌핀스피드4', '엔돌핀 스피드 4', '스피드4', 'endorphin speed 4']::text[],
     1000.0::numeric, './assets/shoes/endorphin-speed-4-blue.jpg'),
  ('아식스', '슈퍼블라스트 3', '보라',
     array['슈블3', '슈블', '슈퍼블라스트', '슈퍼블라스트3', 'superblast 3']::text[],
     650.0::numeric, './assets/shoes/superblast-3-purple.jpg'),
  ('아디다스', '아디제로 아디오스 프로 4', '레드',
     array['프로4', '아디오스프로4', '아디오스 프로 4', '아디오스', 'adios pro 4']::text[],
     1000.0::numeric, './assets/shoes/adios-pro-4-red.jpg'),
  ('아디다스', '아디제로 타쿠미 센 11', '핑크',
     array['타쿠미센', '타쿠미센11', '타쿠미 센 11', '타쿠미', 'takumi sen 11']::text[],
     1000.0::numeric, './assets/shoes/takumi-sen-11-pink.jpg'),
  ('아식스', '노바블라스트 5', '형광',
     array['노바5', '노바', '노바블라스트', '노바블라스트5', 'novablast 5']::text[],
     1000.0::numeric, './assets/shoes/novablast-5-neon.jpg'),
  ('나이키', '줌X 알파플라이 넥스트% 1', '보라',
     array['알파플라이', '알파플라이1', '알파플라이 보라', 'alphafly', 'alphafly next%']::text[],
     643.7::numeric, './assets/shoes/alphafly-1-purple.jpg'),
  ('아식스', '노바블라스트 5', '네이비',
     array['노바5', '노바', '노바블라스트', '노바블라스트5', 'novablast 5']::text[],
     500.0::numeric, './assets/shoes/novablast-5-navy.jpg'),
  ('아디다스', '아디제로 에보 SL', '블랙',
     array['에보슬', '에보 sl', '에보슬1', 'evo sl', 'evo sl 1']::text[],
     643.7::numeric, './assets/shoes/evo-sl-1-black.jpg')
) as v(brand, model, colorway, aliases, default_goal_km, photo_url)
where not exists (
  select 1 from public.shoe_catalog c
  where c.brand = v.brand
    and c.model = v.model
    and c.colorway is not distinct from v.colorway
);

update public.gears g
set catalog_id = c.id,
    photo_url = coalesce(g.photo_url, c.photo_url)
from public.shoe_catalog c
where g.user_id = 'a52f4f03-acaa-46eb-b192-abb5fee07648'
  and g.catalog_id is null
  and c.brand = g.brand
  and c.model || ' (' || c.colorway || ')' = g.model;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('gear-photos', 'gear-photos', true, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "gear_photos_select" on storage.objects;
create policy "gear_photos_select" on storage.objects
  for select using (bucket_id = 'gear-photos');
drop policy if exists "gear_photos_insert_own" on storage.objects;
create policy "gear_photos_insert_own" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "gear_photos_update_own" on storage.objects;
create policy "gear_photos_update_own" on storage.objects
  for update to authenticated
  using (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "gear_photos_delete_own" on storage.objects;
create policy "gear_photos_delete_own" on storage.objects
  for delete to authenticated
  using (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text);

-- =====================================================================
-- 16. 크루 공지 · 댓글 · 정기런 1시간 전 알림 · 러닝 후 신발 배정 (2026-12-26 추가)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-26_announcements_comments_regular_run_reminder.sql
--     ※ 스케줄러: supabase/migrations/2026-12-26_regular_run_reminder_cron.sql (pg_cron + pg_net · 5분마다)
-- =====================================================================
-- =====================================================================
-- ERC — 크루 공지 · 댓글 · 수요일 정기런 1시간 전 알림 (2026-12-26)
-- =====================================================================
-- 1) regular_runs.reminder_sent_at : 수요일 정기런 1시간 전 자동 푸시 중복 방지
-- 2) announcements : 크루 공지 (owner/admin 작성, 로그인 크루원 전체 읽기)
-- 3) comments      : 댓글 (오늘운동 기록 'run' · 공지 'announcement')
-- ※ 주말 LSD(제목에 'LSD' 포함) 행은 자동 푸시 대상에서 제외 (Edge Function 에서도 이중 차단)
-- =====================================================================

-- 1) 정기런 1시간 전 자동 푸시 발송 표시 -------------------------------------
alter table public.regular_runs add column if not exists reminder_sent_at timestamptz;
comment on column public.regular_runs.reminder_sent_at is
  '수요일 정기런 1시간 전 자동 푸시 발송 시각 (NULL=미발송 · 값이 있으면 다시 보내지 않음). 주말 LSD 는 항상 NULL 유지';

-- 2) 크루 공지 ---------------------------------------------------------------
create table if not exists public.announcements (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references public.profiles(id) on delete cascade,
  title text not null,
  body text not null,
  pinned boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.announcements drop constraint if exists announcements_title_len;
alter table public.announcements
  add constraint announcements_title_len check (char_length(title) between 1 and 120);
alter table public.announcements drop constraint if exists announcements_body_len;
alter table public.announcements
  add constraint announcements_body_len check (char_length(body) between 1 and 4000);
create index if not exists idx_announcements_pinned_created
  on public.announcements (pinned desc, created_at desc);

drop trigger if exists announcements_touch_updated_at on public.announcements;
create trigger announcements_touch_updated_at
  before update on public.announcements
  for each row execute function public.touch_updated_at();

alter table public.announcements enable row level security;

drop policy if exists "announcements_select_crew" on public.announcements;
create policy "announcements_select_crew" on public.announcements
  for select to authenticated using (true);

drop policy if exists "announcements_insert_admin" on public.announcements;
create policy "announcements_insert_admin" on public.announcements
  for insert to authenticated
  with check (public.is_admin() and author_id = auth.uid());

drop policy if exists "announcements_update_admin" on public.announcements;
create policy "announcements_update_admin" on public.announcements
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists "announcements_delete_admin" on public.announcements;
create policy "announcements_delete_admin" on public.announcements
  for delete to authenticated using (public.is_admin());

revoke all on public.announcements from anon;
grant select, insert, update, delete on public.announcements to authenticated;
grant select, insert, update, delete on public.announcements to service_role;

comment on table public.announcements is '크루 공지 (작성·수정·삭제는 owner/admin, 읽기는 로그인 크루원 전체)';

-- 3) 댓글 --------------------------------------------------------------------
create table if not exists public.comments (
  id uuid primary key default gen_random_uuid(),
  target_type text not null check (target_type in ('run', 'announcement')),
  target_id uuid not null,
  author_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 500),
  created_at timestamptz not null default now()
);
create index if not exists idx_comments_target
  on public.comments (target_type, target_id, created_at);
create index if not exists idx_comments_author
  on public.comments (author_id);

alter table public.comments enable row level security;

drop policy if exists "comments_select_crew" on public.comments;
create policy "comments_select_crew" on public.comments
  for select to authenticated using (true);

drop policy if exists "comments_insert_own" on public.comments;
create policy "comments_insert_own" on public.comments
  for insert to authenticated with check (author_id = auth.uid());

drop policy if exists "comments_delete_own_or_admin" on public.comments;
create policy "comments_delete_own_or_admin" on public.comments
  for delete to authenticated using (author_id = auth.uid() or public.is_admin());

revoke all on public.comments from anon;
grant select, insert, delete on public.comments to authenticated;
grant select, insert, update, delete on public.comments to service_role;

comment on table public.comments is '오늘운동(run)·공지(announcement) 댓글 (본인 작성·본인/운영진 삭제)';

-- 4) service_role 권한 — delete-account · Edge Function(admin client)이 쓰는 테이블
--    (regular_runs · regular_run_rsvps · gears 는 service_role 권한이 빠져 있어 보강)
grant select, insert, update, delete on public.announcements to service_role;
grant select, insert, update, delete on public.comments to service_role;
grant select, insert, update, delete on public.regular_runs to service_role;
grant select, insert, update, delete on public.regular_run_rsvps to service_role;
grant select, insert, update, delete on public.gears to service_role;

-- 5) 러닝 후 신발 배정 (garmin_sync 푸시 ?assign_gear=<run_id> → 신발 선택)
--    · runs.gear_id : 이 러닝을 반영한 러닝화(public.gears.id). NULL = 미배정
alter table public.runs add column if not exists gear_id uuid references public.gears(id) on delete set null;
create index if not exists idx_runs_gear on public.runs (gear_id);
comment on column public.runs.gear_id is
  '러닝 기록에 반영한 러닝화(public.gears.id). NULL = 미배정 — 자동 연동 푸시 후 신발 선택 시 배정 + 거리 1회 가산';

-- 한 번만 반영(idempotent): runs.gear_id 가 NULL 일 때만 배정하고 그때 한 번만 gears.distance_km 를 더한다
create or replace function public.assign_run_gear(p_run_id uuid, p_gear_id uuid)
returns table (ok boolean, applied boolean, gear_distance_km numeric, reason text)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_run record;
  v_gear record;
  v_new numeric(7,1);
begin
  if v_uid is null then
    return query select false, false, null::numeric, 'not_authenticated'; return;
  end if;
  select r.id, r.user_id, r.distance_km, r.gear_id into v_run from public.runs r where r.id = p_run_id;
  if not found then
    return query select false, false, null::numeric, 'run_not_found'; return;
  end if;
  if v_run.user_id <> v_uid then
    return query select false, false, null::numeric, 'forbidden'; return;
  end if;
  select g.id, g.user_id, g.distance_km, g.retired into v_gear from public.gears g where g.id = p_gear_id;
  if not found then
    return query select false, false, null::numeric, 'gear_not_found'; return;
  end if;
  if v_gear.user_id <> v_uid then
    return query select false, false, null::numeric, 'forbidden'; return;
  end if;
  if v_gear.retired then
    return query select false, false, v_gear.distance_km, 'gear_retired'; return;
  end if;
  if v_run.gear_id is not null then
    return query select true, false, v_gear.distance_km, 'already_assigned'; return;
  end if;
  update public.runs r set gear_id = p_gear_id where r.id = p_run_id and r.gear_id is null;
  if not found then
    return query select true, false, v_gear.distance_km, 'already_assigned'; return;
  end if;
  v_new := round((coalesce(v_gear.distance_km, 0) + coalesce(v_run.distance_km, 0))::numeric, 1);
  update public.gears g set distance_km = v_new where g.id = p_gear_id;
  return query select true, true, v_new, 'assigned';
end;
$$;
revoke all on function public.assign_run_gear(uuid, uuid) from public, anon;
grant execute on function public.assign_run_gear(uuid, uuid) to authenticated, service_role;

-- =====================================================================
-- 12) 오늘운동 응원(🔥) — public.run_cheers (2026-12-26 · 6차)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-26_run_cheers.sql
-- =====================================================================
create table if not exists public.run_cheers (
  run_id uuid not null references public.runs(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (run_id, user_id)
);
create index if not exists idx_run_cheers_run on public.run_cheers (run_id);
create index if not exists idx_run_cheers_user on public.run_cheers (user_id);

alter table public.run_cheers enable row level security;

drop policy if exists "run_cheers_select_crew" on public.run_cheers;
create policy "run_cheers_select_crew" on public.run_cheers
  for select to authenticated using (true);

drop policy if exists "run_cheers_insert_own" on public.run_cheers;
create policy "run_cheers_insert_own" on public.run_cheers
  for insert to authenticated with check (user_id = auth.uid());

drop policy if exists "run_cheers_delete_own" on public.run_cheers;
create policy "run_cheers_delete_own" on public.run_cheers
  for delete to authenticated using (user_id = auth.uid());

revoke all on public.run_cheers from anon;
revoke truncate, references, trigger on public.run_cheers from authenticated;
grant select, insert, delete on public.run_cheers to authenticated;
grant select, insert, update, delete on public.run_cheers to service_role;

comment on table public.run_cheers is '오늘운동(runs) 응원 🔥 — 로그인 크루원 전체 읽기, 본인 행만 추가/삭제 (2026-12-26 · 6차)';

-- =====================================================================
-- 13) 정기런 · 주말 LSD 매주 자동 생성 — public.ensure_upcoming_regular_runs() + pg_cron (2026-12-26 · 7차)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-26_auto_regular_runs.sql
--     ※ 스케줄러: pg_cron 'erc-ensure-upcoming-runs' — 매일 00:05 KST (15:05 UTC)
--     ※ 같은 ISO 주(월~일 KST) 안에 같은 종류(LSD 포함/미포함) 행이 있으면 만들지 않는다
--       (운영진이 다른 요일·시간으로 옮기거나 제목·우천취소를 바꿔도 중복 생성 없음)
-- =====================================================================
update public.regular_runs set title = '정기런' where title = '수요일 정기런';
alter table public.regular_runs alter column title set default '정기런';
revoke truncate, references, trigger on public.regular_runs from anon, authenticated;

create or replace function public.ensure_upcoming_regular_runs()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now      timestamptz := now();
  v_mon      date;
  v_spec     record;
  v_i        integer;
  v_d        date;
  v_cand     timestamptz;
  v_wk_start timestamptz;
  v_wk_end   timestamptz;
  v_exists   boolean;
  v_found    integer;
  v_added    integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('public.ensure_upcoming_regular_runs', 0));
  v_mon := date_trunc('week', (v_now at time zone 'Asia/Seoul'))::date;
  for v_spec in
    select * from (values
      ('wed', 2, time '20:00', '정기런',    6.0::numeric, false),
      ('lsd', 5, time '06:00', '주말 LSD', 20.0::numeric, true)
    ) as t(kind, dow_offset, at_time, title, km, is_lsd)
  loop
    v_found := 0;
    for v_i in 0..2 loop
      exit when v_found >= 2;
      v_d    := v_mon + v_spec.dow_offset + (v_i * 7);
      v_cand := (v_d + v_spec.at_time) at time zone 'Asia/Seoul';
      continue when v_cand <= v_now;
      v_found := v_found + 1;
      v_wk_start := (date_trunc('week', v_d)::date)::timestamp at time zone 'Asia/Seoul';
      v_wk_end   := ((date_trunc('week', v_d)::date) + 7)::timestamp at time zone 'Asia/Seoul';
      select exists (
        select 1 from public.regular_runs r
         where r.run_at >= v_wk_start and r.run_at < v_wk_end
           and (case when v_spec.is_lsd then r.title ilike '%LSD%' else r.title not ilike '%LSD%' end)
      ) into v_exists;
      continue when v_exists;
      insert into public.regular_runs (run_at, title, location, distance_km)
      values (v_cand, v_spec.title, '수자인 버스정류장', v_spec.km)
      on conflict (title, run_at) do nothing;
      if found then v_added := v_added + 1; end if;
    end loop;
  end loop;
  return v_added;
end;
$$;
revoke all on function public.ensure_upcoming_regular_runs() from public, anon, authenticated;
grant execute on function public.ensure_upcoming_regular_runs() to service_role;

-- =====================================================================
-- 14) 아침 날씨 푸시 — notification_preferences.morning_weather + pg_cron (2026-12-26 · v1.14)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-26_morning_weather_push.sql
--     ※ 스케줄러: supabase/migrations/2026-12-26_morning_weather_push_cron.sql
--       pg_cron 'erc-morning-weather-notify' — 매일 08:00 KST (23:00 UTC)
--     ※ Edge Function morning-weather-notify — morning_weather=true · push_enabled=true ·
--       활성 구독 사용자만 발송 (Open-Meteo 에코델타시티 기온·강수확률·강수량·미세먼지)
-- =====================================================================
alter table public.notification_preferences
  add column if not exists morning_weather boolean not null default false;
comment on column public.notification_preferences.morning_weather is
  '아침 날씨 푸시(매일 08:00 KST · 에코델타시티 기온·강수·미세먼지) 수신 여부 — 기본 OFF. 본인 행만 수정 가능.';
revoke truncate, references, trigger on public.notification_preferences from anon, authenticated;

-- =====================================================================
-- 15) 운영진 관리 '크루원' 탭 · 운영진 지정/해제 + 매월 1일 전달 러닝 스냅샷 (2026-12-26 · v1.15)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-26_admin_members_and_roles.sql
--       · public.admin_list_members() — 크루장·운영진 전용 가입자 목록(역할·가입일·가민 연동·러닝 횟수·최근 러닝)
--       · public.admin_set_member_role(target_user_id uuid, new_role text) — 크루장(owner) 전용 · admin/member 만 · 크루장 자신 강등 불가
--       · profiles.role 보호 트리거(profiles_guard_role_update / profiles_guard_role_insert) — 일반 크루원의 role 직접 수정 차단
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-26_monthly_plan_refresh.sql
--       · public.monthly_training_snapshots (본인 전용 RLS · SELECT own) — 전달 총 km·횟수·주평균 km·최선 추정 VDOT
--       · public.vdot_from_run(dist_km, duration_sec) · public.refresh_monthly_training_snapshots(p_month)
--       · pg_cron 'erc-monthly-plan-refresh' — 매일 15:10 UTC(00:10 KST) 중 KST 1일일 때만 실행
-- =====================================================================
notify pgrst, 'reload schema';

-- =====================================================================
-- 16) 다종목(비러닝) 운동 기록 — public.cross_training_logs (2026-12-26 · v1.16)
--     ※ 상세 마이그레이션: supabase/migrations/2026-12-26_cross_training_logs.sql
--     · 순수 러닝(public.runs)과 완전 분리 — monthly_rankings / weekly_rankings / 러닝화(gear_id) 매칭 /
--       CTL·ATL·TSB 계산에 절대 섞이지 않는다.
--     · Garmin 웹훅(garmin-webhook)이 비러닝 활동을 external_id = 'garmin:<activityId>' 로 멱등 upsert.
--     · 수동 추가(source='manual')는 본인이 직접 추가·삭제 (러닝 순위표와 별도 집계).
--     · RLS: SELECT authenticated(크루원 전체 · 오늘운동 피드) · INSERT/UPDATE/DELETE 본인 행만 · anon 차단.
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

notify pgrst, 'reload schema';
