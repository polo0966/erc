-- =====================================================================
-- ERC · 오늘운동 응원(🔥) — public.run_cheers (2026-12-26 · 6차)
--   · 로그인 크루원 전체 읽기
--   · 추가/삭제는 본인 행만 (user_id = auth.uid())
--   · 기록(runs) · 프로필 삭제 시 cascade (delete-account 별도 정리 불필요)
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
