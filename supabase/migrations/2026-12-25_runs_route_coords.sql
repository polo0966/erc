-- =====================================================================
-- ERC 가민 GPS 실제 지도 배경용 경로 좌표 (2026-12-25)
-- =====================================================================
-- · garmin-webhook 이 activityDetails 푸시의 samples[].latitudeInDegree /
--   longitudeInDegree 에서 단순화한 실제 위·경도 좌표([[lat, lng], ...])를
--   runs.route_coords 에 저장한다. 인증 카드(다크 카드)의 실제 지도 배경
--   (CartoDB Dark Matter · OSM) 위에 오렌지 경로를 그리는 데에만 쓴다.
-- · 크루장 승인(2026-12-25): "러닝은 출발지 노출되어도 돼" → "실제 지도도 깔고싶은데"
-- · 형식: [[lat, lng], ...] · 최대 140점 · 소수 5자리 반올림(약 1m 정밀도)
--   · lat ∈ [-90, 90], lng ∈ [-180, 180] · 연속 중복점 제거
-- · 기존 route_polyline(정규화 실루엣)은 그대로 두어 지도 배경을 끄거나
--   타일을 못 불러올 때 즉시 실루엣으로 그린다.
-- · 러닝머신·실내 러닝 등 GPS 가 없는 기록, 수동 입력 기록은 NULL.
-- · 연결 해제(garmin-disconnect) 또는 회원 탈퇴 시 삭제/초기화된다.
-- =====================================================================

alter table public.runs add column if not exists route_coords jsonb;

-- [[lat, lng], ...] 형태·개수(2~140)·좌표 범위 검증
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

-- runs 는 기존에 anon/authenticated 에게 테이블 단위 SELECT/INSERT/UPDATE/DELETE,
-- service_role(Edge Function) 에게 전체 권한이 있으므로 새 컬럼은 추가 grant 가 필요 없다.
grant select, insert, update, delete on public.runs to service_role;
