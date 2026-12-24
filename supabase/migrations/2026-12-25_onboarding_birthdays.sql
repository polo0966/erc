-- =====================================================================
-- ERC (에코러닝크루) — 2026-12-25
--   가입 온보딩(약관 동의 · 기본 정보) + 크루원 생일(월/일) 달력 표시
--
--   1) profile_contacts : 비공개 연락처(이메일·휴대폰) — 본인만 SELECT/INSERT/UPDATE/DELETE
--   2) profiles 컬럼 추가 : birth_month / birth_day / birthday_public / 약관 동의 시각 / 온보딩 완료 시각
--   3) crew_birthdays 뷰 : 생일 공개(ON) 크루원의 user_id · display_name · birth_month · birth_day 만 노출
--      (authenticated 전용, anon 차단)
--   4) my_profile 뷰 : 본인( auth.uid() )의 온보딩·생일·약관 상태만 노출 (설정 > 내 정보 · 생일 수정)
--   5) profiles 컬럼 권한 축소 : 생일·약관·온보딩 컬럼은 테이블 직접 SELECT 차단(뷰로만)
--   6) delete-account(service_role) 용 profile_contacts 권한
--
--   idempotent — 여러 번 실행해도 안전
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) profile_contacts : 비공개 연락처 (본인 전용)
-- ---------------------------------------------------------------------
create table if not exists public.profile_contacts (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text,
  phone text,
  updated_at timestamptz not null default now()
);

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

-- anon / public 완전 차단
revoke all on public.profile_contacts from anon, public;
grant select, insert, update, delete on public.profile_contacts to authenticated;
grant select, insert, update, delete on public.profile_contacts to service_role;

-- ---------------------------------------------------------------------
-- 2) profiles : 온보딩·생일 컬럼 추가 (민감 연락처는 절대 추가하지 않는다)
-- ---------------------------------------------------------------------
alter table public.profiles
  add column if not exists birth_month smallint,
  add column if not exists birth_day smallint,
  add column if not exists birthday_public boolean not null default true,
  add column if not exists terms_agreed_at timestamptz,
  add column if not exists privacy_agreed_at timestamptz,
  add column if not exists location_terms_agreed_at timestamptz,
  add column if not exists onboarding_completed_at timestamptz;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'profiles_birth_month_check'
      and conrelid = 'public.profiles'::regclass
  ) then
    alter table public.profiles
      add constraint profiles_birth_month_check
      check (birth_month is null or (birth_month between 1 and 12));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conname = 'profiles_birth_day_check'
      and conrelid = 'public.profiles'::regclass
  ) then
    alter table public.profiles
      add constraint profiles_birth_day_check
      check (birth_day is null or (birth_day between 1 and 31));
  end if;
end
$$;

-- ---------------------------------------------------------------------
-- 3) crew_birthdays : 달력에 표시할 공개 생일만 (연락처 컬럼 없음)
--    · birthday_public = true AND birth_month/day 가 모두 있는 크루원
--    · authenticated 전용, anon 차단
-- ---------------------------------------------------------------------
create or replace view public.crew_birthdays as
select
  p.id as user_id,
  p.display_name,
  p.birth_month,
  p.birth_day
from public.profiles p
where p.birthday_public = true
  and p.birth_month is not null
  and p.birth_day is not null;

revoke all on public.crew_birthdays from anon, public;
grant select on public.crew_birthdays to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 4) my_profile : 본인만 보는 온보딩·생일·약관 상태
-- ---------------------------------------------------------------------
create or replace view public.my_profile as
select
  p.id,
  p.birth_month,
  p.birth_day,
  p.birthday_public,
  p.terms_agreed_at,
  p.privacy_agreed_at,
  p.location_terms_agreed_at,
  p.onboarding_completed_at
from public.profiles p
where p.id = auth.uid();

revoke all on public.my_profile from anon, public;
grant select on public.my_profile to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 5) profiles 컬럼 단위 SELECT 권한 축소
--    · 기존 공개 정책(profiles_select_all)은 그대로 유지 — 랭킹·이름은 누구나 읽는다.
--    · 다만 생일·약관·온보딩 컬럼은 다른 크루원(및 anon)이 profiles 테이블에서 직접
--      읽지 못하게 한다. 공개 생일은 crew_birthdays, 본인 값은 my_profile 로만.
-- ---------------------------------------------------------------------
revoke select on public.profiles from anon, authenticated;
grant select (
  id, display_name, nickname, birth_year, role, avatar_url, kakao_id,
  garmin_connected, created_at, updated_at
) on public.profiles to anon, authenticated;

-- service_role(Edge Functions) 은 기존 권한 유지 + 삭제 보강
grant select, update, delete on public.profiles to service_role;

-- ---------------------------------------------------------------------
-- 6) PostgREST 스키마 캐시 갱신
-- ---------------------------------------------------------------------
notify pgrst, 'reload schema';
