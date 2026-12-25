-- =====================================================================
-- ERC — 수동 기록 인증 사진 + 검증 상태 · 운영진 전용 검토(설정 → 운영진 관리) (v1.08 · 2026-12-26)
-- =====================================================================
-- 1) public.runs 에 인증 사진·검증 컬럼 추가
--      · proof_photo_url : run-proofs 버킷의 저장 경로 `{uid}/{run_id}.jpg` (비공개 버킷 → 서명 URL 로만 열람)
--      · verify_status   : 'auto' | 'pending' | 'verified' | 'flagged' | 'rejected' (기본 'verified')
--          - garmin / strava / apple_health 자동 연동 기록  → 'auto'  (인증 사진 불필요)
--          - 수동 기록 + 인증 사진 첨부                     → 'pending' (검토 대기)
--          - 수동 기록 + 사진 없음(구버전 클라이언트)        → 'verified'
--          - 밤 12시 자동 검증에서 의심 표시                 → 'flagged' (운영진 관리 탭에만 노출)
--          - 운영진 승인                                    → 'verified'
--          - 운영진 반려                                    → 'rejected' (순위표 계산에서 제외)
--      · verify_note     : 한 줄 사유 (운영진 관리 탭에만 노출 · 일반 크루원 비공개)
--      · verified_at / verified_by : 검증 시각 / 처리자(운영진)
-- 2) 일반 크루원이 verify_* · proof_photo_url 을 직접 바꾸지 못하게 트리거로 고정
-- 3) storage bucket 'run-proofs' (비공개 · 5MB · 본인 폴더만 쓰기, 본인·운영진만 읽기)
-- 4) 운영진 전용 RPC
--      · admin_flagged_runs()                 — flagged(먼저) + pending 목록 (비운영진 42501)
--      · admin_review_run(p_run_id, p_decision, p_note) — 'verified' 승인 | 'rejected' 반려
--      · admin_flag_run(p_run_id, p_note)     — 밤 12시 자동 검증(운영진/서비스) 의심 표시
-- 5) 랭킹 뷰(monthly_rankings · weekly_rankings) 는 verify_status = 'rejected' 기록만 제외
--    ('auto' · 'pending' · 'verified' · 'flagged' 는 그대로 반영 → 반려 전까지 순위 유지)
-- 6) 정기런 · 주말 LSD 기본 거리 변경
--      · 정기런  6.0 → 7.0 km
--      · 주말 LSD 20.0 → 15.0 km
--    (ensure_upcoming_regular_runs() 함수 + 다가오는 일정 행 반영)
-- =====================================================================

-- 1) runs 컬럼 ------------------------------------------------------------
alter table public.runs add column if not exists proof_photo_url text;
alter table public.runs add column if not exists verify_status text not null default 'verified';
alter table public.runs add column if not exists verify_note text;
alter table public.runs add column if not exists verified_at timestamptz;
alter table public.runs add column if not exists verified_by uuid references auth.users(id) on delete set null;

alter table public.runs drop constraint if exists runs_verify_status_check;
alter table public.runs
  add constraint runs_verify_status_check
  check (verify_status in ('auto', 'pending', 'verified', 'flagged', 'rejected'));

alter table public.runs drop constraint if exists runs_proof_photo_url_len;
alter table public.runs
  add constraint runs_proof_photo_url_len
  check (proof_photo_url is null or char_length(proof_photo_url) between 1 and 300);

alter table public.runs drop constraint if exists runs_verify_note_len;
alter table public.runs
  add constraint runs_verify_note_len
  check (verify_note is null or char_length(verify_note) <= 200);

create index if not exists idx_runs_verify_queue on public.runs (verify_status, created_at desc)
  where verify_status in ('pending', 'flagged');

comment on column public.runs.proof_photo_url is
  '수동 기록 인증 사진 경로 — 비공개 버킷 run-proofs/{auth.uid()}/{run_id}.jpg. 워치 자동 연동은 NULL';
comment on column public.runs.verify_status is
  '검증 상태 — auto(워치 자동) | pending(수동·사진 첨부·검토 대기) | verified(인증) | flagged(의심·운영진 전용) | rejected(반려·순위 제외)';
comment on column public.runs.verify_note is
  '검증 한 줄 사유 (운영진 관리 탭에서만 노출 · 일반 크루원 비공개)';
comment on column public.runs.verified_at is '운영진 검토 처리 시각';
comment on column public.runs.verified_by is '운영진 검토 처리자 (auth.users.id)';

-- 기존 행: 워치 자동 연동(garmin / strava / apple_health) → 'auto', 수동 기록은 'verified' 유지
update public.runs
   set verify_status = 'auto'
 where source <> 'manual'
   and verify_status = 'verified';

-- 2) 트리거: INSERT 시 상태 지정 · UPDATE 시 일반 크루원 필드 보호 ----------------
create or replace function public.runs_verify_before_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.source in ('garmin', 'strava', 'apple_health') then
    -- 워치 자동 연동 기록은 인증 사진이 필요 없다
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

drop trigger if exists runs_verify_on_insert on public.runs;
create trigger runs_verify_on_insert
  before insert on public.runs
  for each row execute function public.runs_verify_before_insert();

create or replace function public.runs_verify_guard_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- 운영진(owner/admin) · service_role · 직접 SQL(postgres) 은 통과
  if coalesce(auth.role(), '') not in ('anon', 'authenticated') or public.is_admin() then
    return new;
  end if;
  -- 일반 크루원은 본인 기록의 검증 필드를 직접 바꿀 수 없다 (운영진 RPC 로만 변경)
  new.verify_status := old.verify_status;
  new.verify_note := old.verify_note;
  new.verified_at := old.verified_at;
  new.verified_by := old.verified_by;
  new.proof_photo_url := old.proof_photo_url;
  return new;
end;
$$;

drop trigger if exists runs_verify_guard_update on public.runs;
create trigger runs_verify_guard_update
  before update on public.runs
  for each row execute function public.runs_verify_guard_update();

-- 3) storage bucket 'run-proofs' (비공개) -----------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('run-proofs', 'run-proofs', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "run_proofs_select_own_or_admin" on storage.objects;
create policy "run_proofs_select_own_or_admin" on storage.objects
  for select to authenticated
  using (
    bucket_id = 'run-proofs'
    and ((storage.foldername(name))[1] = (auth.uid())::text or public.is_admin())
  );

drop policy if exists "run_proofs_insert_own" on storage.objects;
create policy "run_proofs_insert_own" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'run-proofs' and (storage.foldername(name))[1] = (auth.uid())::text);

drop policy if exists "run_proofs_update_own" on storage.objects;
create policy "run_proofs_update_own" on storage.objects
  for update to authenticated
  using (bucket_id = 'run-proofs' and (storage.foldername(name))[1] = (auth.uid())::text)
  with check (bucket_id = 'run-proofs' and (storage.foldername(name))[1] = (auth.uid())::text);

drop policy if exists "run_proofs_delete_own" on storage.objects;
create policy "run_proofs_delete_own" on storage.objects
  for delete to authenticated
  using (bucket_id = 'run-proofs' and (storage.foldername(name))[1] = (auth.uid())::text);

-- 4) 운영진 전용 RPC --------------------------------------------------------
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
  if not public.is_admin() then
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
   order by case when r.verify_status = 'flagged' then 0 else 1 end,
            r.created_at desc
   limit 300;
end;
$$;
revoke all on function public.admin_flagged_runs() from public, anon;
grant execute on function public.admin_flagged_runs() to authenticated;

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
  if not public.is_admin() then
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

  if v_row.id is null then
    raise exception '해당 기록을 찾을 수 없어요.' using errcode = 'P0002';
  end if;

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

-- 밤 12시 자동 검증(의심 기록 표시)용 — 운영진 또는 service_role
create or replace function public.admin_flag_run(p_run_id uuid, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row  public.runs%rowtype;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not public.is_admin() and coalesce(auth.role(), '') <> 'service_role' then
    raise exception '운영진만 표시할 수 있어요.' using errcode = '42501';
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
         verified_by   = auth.uid()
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

-- 5) 랭킹 뷰: 반려(rejected) 기록만 제외 --------------------------------------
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
where r.verify_status <> 'rejected'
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
where r.verify_status <> 'rejected'
group by r.user_id, p.display_name, p.avatar_url, date_trunc('week', r.run_date);

-- 6) 정기런 기본 7km · 주말 LSD 기본 15km -------------------------------------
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
      ('wed', 2, time '20:00', '정기런',    7.0::numeric, false),
      ('lsd', 5, time '06:00', '주말 LSD', 15.0::numeric, true)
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
  '다음 2주 정기런(수 20:00 KST · 제목 정기런 · 7km) · 주말 LSD(토 06:00 KST · 제목 주말 LSD · 15km)를 같은 ISO 주(월~일 KST)에 같은 종류 행이 없을 때만 만든다. pg_cron erc-ensure-upcoming-runs 가 매일 00:05 KST 호출.';

-- 다가오는 일정 행 기본 거리 반영 (운영진이 직접 바꾼 값은 건드리지 않도록 이전 기본값만)
update public.regular_runs
   set distance_km = 15.0
 where run_at > now()
   and title ilike '%LSD%'
   and distance_km = 20.0;

update public.regular_runs
   set distance_km = 7.0
 where run_at > now()
   and title not ilike '%LSD%'
   and distance_km = 6.0;
