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

notify pgrst, 'reload schema';
