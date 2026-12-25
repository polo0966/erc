-- =====================================================================
-- ERC — 러닝화 목표 수명 정리 + 적토끼 9 울트라 이름 변경 (v1.08 · 2026-12-26)
-- =====================================================================
-- · 카본 플레이트(카본 로드) 레이싱화 = 500km
--     - 아디다스 아디제로 아디오스 프로 4  (EnergyRods 2.0 · 카본)
--     - 나이키 줌X 알파플라이 넥스트% 1     (풀렝스 카본 플레이트 + 줌에어)
-- · 그 외 (노카본 · 나일론 플레이트 · 글라스파이버 로드 · TPU 등) = 1000km
--     - 아디제로 에보 SL 2 (에키텐) / 에보 SL (블랙)  : 플레이트 없음
--     - 보메로 플러스                                   : 플레이트 없음
--     - 적토끼 9 울트라 (리닝 Red Hare 9 ULTRA)         : 플레이트 없음 (유리섬유 윙)
--     - 엔돌핀 스피드 4                                 : 나일론 플레이트 (카본 아님)
--     - 슈퍼블라스트 3 / 노바블라스트 5 (형광·네이비)     : 플레이트 없음
--     - 아디제로 타쿠미 센 11                           : 유리섬유 EnergyRods 2.0 (카본 아님)
-- · '적토 9' → '적토끼 9 울트라' 로 표기 변경 (기존 사진 URL 유지)
-- =====================================================================

-- 1) 내 gears (마카 a52f4f03-acaa-46eb-b192-abb5fee07648) -------------------
update public.gears
   set goal_km = 500
 where model ilike '%아디오스 프로 4%'
    or model ilike '%알파플라이%';

update public.gears
   set goal_km = 1000
 where not (model ilike '%아디오스 프로 4%' or model ilike '%알파플라이%');

-- 2) 공용 카탈로그 shoe_catalog ---------------------------------------------
update public.shoe_catalog
   set default_goal_km = 500
 where model ilike '%아디오스 프로 4%'
    or model ilike '%알파플라이%';

update public.shoe_catalog
   set default_goal_km = 1000
 where not (model ilike '%아디오스 프로 4%' or model ilike '%알파플라이%');

-- 3) 적토 9 → 적토끼 9 울트라 (사진 URL 유지 · 별칭에 기존 검색어 유지) -------
update public.gears
   set model = '적토끼 9 울트라 (블랙)'
 where model = '적토 9 (블랙)';

update public.shoe_catalog
   set model = '적토끼 9 울트라',
       aliases = (
         select array_agg(distinct a order by a)
           from unnest(
             coalesce(aliases, '{}'::text[])
             || array['적토 9', '적토9', '적토끼9', '적토끼 9', '적토끼 9 울트라', '적토 9 울트라', 'red hare 9 ultra', '레드헤어 9 울트라']::text[]
           ) as a
       )
 where model = '적토 9'
   and photo_url ilike '%red-hare-9-black%';
