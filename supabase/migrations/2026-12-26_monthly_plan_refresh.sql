-- =====================================================================
-- ERC — 매월 1일 전달 러닝 기록 스냅샷 · 훈련 일정 자동 정리 (v1.15 · 2026-12-26)
-- =====================================================================
-- 1) public.monthly_training_snapshots (본인 전용 RLS)
--      · 한 회원의 한 달(YYYY-MM) 요약: 총 km · 러닝 횟수 · 주평균 km · 최선 추정 VDOT · 최선 기록일
--      · SELECT: 본인 행만 (user_id = auth.uid()) · 쓰기는 아래 SECURITY DEFINER 함수/service_role 만
-- 2) public.vdot_from_run(dist_km, duration_sec) — VDOT 추정(다니엘스 공식 · 20~85 클램프)
-- 3) public.refresh_monthly_training_snapshots(p_month default null)
--      · p_month 없으면 KST 기준 '전달(지난달)' 전체 runs 를 회원별로 요약해 upsert
--      · 반려(rejected) 기록 제외 · 최선 VDOT 은 3km 이상 기록에서만
-- 4) pg_cron 'erc-monthly-plan-refresh' — 매일 15:10 UTC(00:10 KST) 실행하되
--      KST 날짜가 1일일 때만 refresh_monthly_training_snapshots() 호출
--      (매월 말일 15:10 UTC = 다음 달 1일 00:10 KST 공식 → 윤달·30/31일 모두 정확)
-- =====================================================================

-- 1) 테이블 --------------------------------------------------------------------
create table if not exists public.monthly_training_snapshots (
  user_id uuid not null references public.profiles(id) on delete cascade,
  month text not null check (month ~ '^[0-9]{4}-[0-9]{2}$'),
  total_km numeric(8,2) not null default 0,
  run_count integer not null default 0,
  weekly_avg_km numeric(8,2) not null default 0,
  best_vdot numeric(5,1),
  best_run_date date,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (user_id, month)
);
create index if not exists idx_monthly_training_snapshots_month
  on public.monthly_training_snapshots (month);

comment on table public.monthly_training_snapshots is
  '매월 1일 전달(지난달) 러닝 요약 스냅샷 — 훈련 일정 자동 정리용. 본인 행만 조회 가능.';
comment on column public.monthly_training_snapshots.month is '대상 월 (YYYY-MM · KST)';
comment on column public.monthly_training_snapshots.weekly_avg_km is '전달 총 거리 ÷ (그 달 일수 ÷ 7)';
comment on column public.monthly_training_snapshots.best_vdot is '전달 3km 이상 기록 중 최선 추정 VDOT (다니엘스 공식 · 20~85)';

drop trigger if exists monthly_training_snapshots_touch_updated_at on public.monthly_training_snapshots;
create trigger monthly_training_snapshots_touch_updated_at
  before update on public.monthly_training_snapshots
  for each row execute function public.touch_updated_at();

-- 2) 본인 전용 RLS --------------------------------------------------------------
alter table public.monthly_training_snapshots enable row level security;

revoke all on public.monthly_training_snapshots from anon, authenticated;
revoke truncate, references, trigger on public.monthly_training_snapshots from anon, authenticated;
grant select on public.monthly_training_snapshots to authenticated;
grant select, insert, update, delete on public.monthly_training_snapshots to service_role;

drop policy if exists "monthly_training_snapshots_select_own" on public.monthly_training_snapshots;
create policy "monthly_training_snapshots_select_own" on public.monthly_training_snapshots
  for select to authenticated
  using (user_id = auth.uid());

-- 3) VDOT 추정 헬퍼 (프론트 calcVDOT 과 동일한 다니엘스 공식) ----------------------
create or replace function public.vdot_from_run(p_dist_km numeric, p_duration_sec integer)
returns numeric
language plpgsql
immutable
set search_path = public
as $$
declare
  t_min double precision;
  v     double precision;
  pct   double precision;
  vo2   double precision;
  vdot  double precision;
begin
  if p_dist_km is null or p_duration_sec is null or p_dist_km <= 0 or p_duration_sec <= 0 then
    return null;
  end if;
  t_min := p_duration_sec / 60.0;
  v     := (p_dist_km * 1000.0) / t_min;
  pct   := 0.8 + 0.1894393 * exp(-0.012778 * t_min) + 0.2989558 * exp(-0.1932605 * t_min);
  vo2   := -4.60 + 0.182258 * v + 0.000104 * v * v;
  vdot  := vo2 / pct;
  if vdot is null or vdot = 'NaN'::double precision then
    return null;
  end if;
  return round(greatest(20.0, least(85.0, vdot))::numeric, 1);
end;
$$;

-- 4) 전달 러닝 요약 갱신 --------------------------------------------------------
create or replace function public.refresh_monthly_training_snapshots(p_month text default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_kst_now     timestamp := now() at time zone 'Asia/Seoul';
  v_month_start date;
  v_month_end   date;
  v_month       text;
  v_days        integer;
  v_weeks       numeric;
  v_count       integer := 0;
  v_rec         record;
begin
  if p_month is not null and p_month ~ '^[0-9]{4}-[0-9]{2}$' then
    v_month := p_month;
    v_month_start := (p_month || '-01')::date;
  else
    v_month_start := (date_trunc('month', v_kst_now::timestamp) - interval '1 month')::date;
    v_month := to_char(v_month_start, 'YYYY-MM');
  end if;
  v_month_end := (v_month_start + interval '1 month')::date;
  v_days  := (v_month_end - v_month_start);
  v_weeks := v_days / 7.0;

  for v_rec in
    select r.user_id,
           round(sum(r.distance_km), 2) as total_km,
           count(*)::int as run_count
      from public.runs r
     where r.run_date >= v_month_start
       and r.run_date <  v_month_end
       and r.verify_status <> 'rejected'
     group by r.user_id
  loop
    insert into public.monthly_training_snapshots
      (user_id, month, total_km, run_count, weekly_avg_km, best_vdot, best_run_date)
    values (
      v_rec.user_id,
      v_month,
      v_rec.total_km,
      v_rec.run_count,
      round(v_rec.total_km / v_weeks, 2),
      (select max(public.vdot_from_run(r2.distance_km, r2.duration_sec))
         from public.runs r2
        where r2.user_id = v_rec.user_id
          and r2.run_date >= v_month_start
          and r2.run_date <  v_month_end
          and r2.verify_status <> 'rejected'
          and r2.distance_km >= 3),
      (select r3.run_date
         from public.runs r3
        where r3.user_id = v_rec.user_id
          and r3.run_date >= v_month_start
          and r3.run_date <  v_month_end
          and r3.verify_status <> 'rejected'
          and r3.distance_km >= 3
        order by public.vdot_from_run(r3.distance_km, r3.duration_sec) desc nulls last, r3.run_date desc
        limit 1)
    )
    on conflict (user_id, month) do update
      set total_km      = excluded.total_km,
          run_count     = excluded.run_count,
          weekly_avg_km = excluded.weekly_avg_km,
          best_vdot     = excluded.best_vdot,
          best_run_date = excluded.best_run_date,
          updated_at    = now();

    v_count := v_count + 1;
  end loop;

  return v_count;
end;
$$;

revoke all on function public.refresh_monthly_training_snapshots(text) from public, anon, authenticated;
grant execute on function public.refresh_monthly_training_snapshots(text) to service_role;

comment on function public.refresh_monthly_training_snapshots(text) is
  'KST 전달(지난달 또는 p_month YYYY-MM) 러닝을 회원별로 요약해 monthly_training_snapshots 에 upsert. pg_cron erc-monthly-plan-refresh 가 매월 1일 00:10 KST 호출.';

-- 5) pg_cron — 매일 00:10 KST(15:10 UTC) 중 KST 1일일 때만 실행 ---------------------
create extension if not exists pg_cron;

select cron.unschedule(jobid) from cron.job where jobname = 'erc-monthly-plan-refresh';

select cron.schedule(
  'erc-monthly-plan-refresh',
  '10 15 * * *',
  $job$
  select public.refresh_monthly_training_snapshots()
   where extract(day from (now() at time zone 'Asia/Seoul'))::int = 1;
  $job$
);

notify pgrst, 'reload schema';
