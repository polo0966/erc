-- =====================================================================
-- ERC 가민 GPS 경로 실루엣 (2026-12-25)
-- =====================================================================
-- · garmin-webhook 이 activityDetails 푸시의 samples[].latitudeInDegree /
--   longitudeInDegree 에서 "정규화된 실루엣"만 뽑아 runs.route_polyline 에 저장한다.
--   원본 위도·경도 좌표는 DB/API 어디에도 남기지 않는다 (집·출발지 노출 방지).
-- · 형식: [[x, y], ...] · x, y ∈ [0..1] · x=동쪽, y=북쪽이 위(y=1 이 북쪽)
--   · 경도에 cos(평균 위도) 를 곱한 균등 스케일로 종횡비를 보존하고 단위 정사각형 중앙 정렬
--   · 소수 4자리 반올림 · 최대 200점(garmin-webhook 은 140점 이하로 단순화)
-- · 러닝머신·실내 러닝 등 GPS 가 없는 기록, 수동 입력 기록은 NULL.
-- =====================================================================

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
  '가민 GPS 경로에서 추출한 정규화 실루엣 [[x,y],...] (0..1 · 북쪽이 위 · 종횡비 보존 · 원본 좌표 미저장). GPS 없는 기록은 NULL';

-- runs 는 기존에 anon/authenticated 에게 테이블 단위 SELECT/INSERT/UPDATE/DELETE,
-- service_role(Edge Function) 에게 전체 권한이 있으므로 새 컬럼은 추가 grant 가 필요 없다.
grant select, insert, update, delete on public.runs to service_role;
