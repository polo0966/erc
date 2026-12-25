-- =====================================================================
-- ERC — 정기런(수요일 20:00) · 주말 LSD(토요일 06:00) 매주 자동 생성 (2026-12-26)
-- =====================================================================
-- · pg_cron 'erc-ensure-upcoming-runs' 이 매일 00:05 KST(15:05 UTC) 실행 →
--   public.ensure_upcoming_regular_runs()
-- · 다음 2주 정기런(수요일 20:00 KST · 제목 '정기런' · 수자인 버스정류장 · 6km)과
--   주말 LSD(토요일 06:00 KST · 제목 '주말 LSD' · 수자인 버스정류장 · 20km)를 만든다.
-- · 중복 방지(운영진 수정 존중): 같은 ISO 주(월~일, KST) 안에 같은 종류
--   (제목에 LSD 포함 vs 미포함) 행이 이미 있으면 만들지 않는다.
--   → 운영진이 일정을 다른 요일(수→목, 토→일)·시간으로 옮기거나 제목·장소·
--     거리를 바꾸거나 우천취소를 켜 둬도 그 주에는 다시 만들지 않는다.
-- · 일정 수정·삭제·등록 권한은 그대로 owner/admin 전용 (regular_runs RLS · is_admin()).
-- · 주말 LSD 는 자동 푸시 대상이 아니다 (regular-run-reminder Edge Function 이
--   제목 ILIKE '%LSD%' 행을 SQL·코드 이중 차단 · reminder_sent_at 항상 NULL 유지).
-- · 이름 통일: 기존 '수요일 정기런' 행 → '정기런', 컬럼 기본값도 '정기런' 으로 변경.
-- =====================================================================

-- 1) 기존 행 · 기본값 제목 통일 ('수요일 정기런' → '정기런') -------------------
update public.regular_runs
   set title = '정기런'
 where title = '수요일 정기런';

alter table public.regular_runs alter column title set default '정기런';

-- 2) RLS 보강: TRUNCATE·REFERENCES·TRIGGER 는 RLS 대상이 아니므로 anon/authenticated 에서 회수
revoke truncate, references, trigger on public.regular_runs from anon, authenticated;

-- 3) 자동 생성 함수 -----------------------------------------------------------
create or replace function public.ensure_upcoming_regular_runs()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now      timestamptz := now();
  v_mon      date;                 -- 이번 주 월요일 (KST · ISO 주 기준)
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
  -- 동시 실행(cron · 수동 호출) 직렬화 — 겹쳐도 중복 INSERT 없음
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
      continue when v_cand <= v_now;     -- 이미 지난 회차는 건너뛴다

      v_found := v_found + 1;

      -- 같은 ISO 주(월~일 · KST) 안에 같은 종류의 정기런이 있으면 건너뛴다
      v_wk_start := (date_trunc('week', v_d)::date)::timestamp at time zone 'Asia/Seoul';
      v_wk_end   := ((date_trunc('week', v_d)::date) + 7)::timestamp at time zone 'Asia/Seoul';

      select exists (
        select 1
          from public.regular_runs r
         where r.run_at >= v_wk_start
           and r.run_at <  v_wk_end
           and (case when v_spec.is_lsd
                     then r.title ilike '%LSD%'
                     else r.title not ilike '%LSD%' end)
      ) into v_exists;

      continue when v_exists;

      insert into public.regular_runs (run_at, title, location, distance_km)
      values (v_cand, v_spec.title, '수자인 버스정류장', v_spec.km)
      on conflict (title, run_at) do nothing;

      if found then
        v_added := v_added + 1;
      end if;
    end loop;
  end loop;

  return v_added;
end;
$$;

revoke all on function public.ensure_upcoming_regular_runs() from public, anon, authenticated;
grant execute on function public.ensure_upcoming_regular_runs() to service_role;

comment on function public.ensure_upcoming_regular_runs() is
  '다음 2주 정기런(수 20:00 KST · 제목 정기런 · 6km) · 주말 LSD(토 06:00 KST · 제목 주말 LSD · 20km)를 같은 ISO 주(월~일 KST)에 같은 종류 행이 없을 때만 만든다. pg_cron erc-ensure-upcoming-runs 가 매일 00:05 KST 호출.';

-- 4) pg_cron — 매일 00:05 KST (15:05 UTC) --------------------------------------
create extension if not exists pg_cron;

select cron.unschedule(jobid) from cron.job where jobname = 'erc-ensure-upcoming-runs';

select cron.schedule(
  'erc-ensure-upcoming-runs',
  '5 15 * * *',
  $job$select public.ensure_upcoming_regular_runs();$job$
);

-- 5) 바로 한 번 실행 — 다음 2주 정기런 · 주말 LSD 채움 ---------------------------
select public.ensure_upcoming_regular_runs();
