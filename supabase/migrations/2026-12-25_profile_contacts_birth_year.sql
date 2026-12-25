-- =====================================================================
-- ERC (에코러닝크루) — 2026-12-25
--   가입 온보딩 · 내 정보 수정: 생일(월/일) → 생년월일(년/월/일)
--
--   1) profile_contacts(본인 전용 비공개 테이블)에 birth_year smallint 추가
--      · CHECK 1900 <= birth_year <= 2026
--      · RLS(본인만 SELECT/INSERT/UPDATE/DELETE)는 기존 그대로 → 출생연도도 본인만 읽는다
--   2) profiles / crew_birthdays 에는 생년월일을 절대 넣지 않는다 (달력에는 월/일만)
--   3) 초기 스키마부터 있던 공개 profiles.birth_year 컬럼은 anon/authenticated SELECT 권한을 회수
--      (값은 모두 null이지만 공개 프로필 조회에서 연도가 새지 않도록 차단)
--   4) profiles.birth_month · birth_day, crew_birthdays 은 그대로 유지
--
--   idempotent — 여러 번 실행해도 안전
-- =====================================================================

alter table public.profile_contacts
  add column if not exists birth_year smallint;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'profile_contacts_birth_year_check'
      and conrelid = 'public.profile_contacts'::regclass
  ) then
    alter table public.profile_contacts
      add constraint profile_contacts_birth_year_check
      check (birth_year is null or (birth_year between 1900 and 2026));
  end if;
end
$$;

-- 공개 프로필(profiles) 컬럼 단위 SELECT 권한에서 birth_year 제거
revoke select (birth_year) on public.profiles from anon, authenticated;

-- PostgREST 스키마 캐시 갱신
notify pgrst, 'reload schema';
