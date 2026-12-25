-- =====================================================================
-- 정기런 일정 편집 권한 — 크루장(owner) · 운영진(admin) 전용 (2026-12-25)
-- =====================================================================
-- · 앱의 '일정 수정' 시트는 profiles.role 이 owner/admin 인 크루원에게만 보인다.
-- · DB 에서도 직접 REST 호출로 일반 member 가 일정을 바꾸지 못하도록 RLS 를 조인다.
--   - 기존 정책은 created_by = auth.uid() 인 일반 크루원도 수정/삭제할 수 있었다.
--   - UPDATE/DELETE/INSERT 모두 public.is_admin() (role in ('owner','admin')) 만 허용.
-- · 크루장 부트스트랩: owner/admin 이 한 명도 없으면 가장 먼저 가입한 계정(앱 개설자)을
--   owner 로 지정한다. (이미 owner/admin 이 있으면 아무 것도 바꾸지 않는다 — idempotent)
-- =====================================================================

update public.profiles
set role = 'owner'
where id = (select id from public.profiles order by created_at asc limit 1)
  and not exists (select 1 from public.profiles where role in ('owner', 'admin'));

drop policy if exists "regular_runs_update_owner" on public.regular_runs;
create policy "regular_runs_update_owner" on public.regular_runs
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists "regular_runs_delete_owner" on public.regular_runs;
create policy "regular_runs_delete_owner" on public.regular_runs
  for delete to authenticated
  using (public.is_admin());

drop policy if exists "regular_runs_insert_own" on public.regular_runs;
drop policy if exists "regular_runs_insert_admin" on public.regular_runs;
create policy "regular_runs_insert_admin" on public.regular_runs
  for insert to authenticated
  with check (public.is_admin() and created_by = auth.uid());

-- 운영진(admin) 지정 — 2026-12-25 크루장 요청: 김현우(Sean KIM) 한 명만 해당(이름 일치 확인).
--   ※ '최재훈'은 아직 public.profiles 에 없어 아무도 지정하지 않음.
update public.profiles
set role = 'admin'
where id = 'c1d650bd-a6e8-4223-a70d-641c4d5698d1'
  and (display_name ilike '%김현우%' or nickname ilike '%김현우%')
  and role = 'member';
