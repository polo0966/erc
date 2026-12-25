-- =====================================================================
-- ERC 기어 — 공식 제품 사진 + shoe_catalog (2026-12-26)
-- =====================================================================
-- 1) public.shoe_catalog : 러닝화 카탈로그 (기어 탭 자동완성 · 공식 사진 · 기본 목표 수명 · 한국어 별칭)
--                          · authenticated 크루원 읽기(select) · 쓰기는 is_admin() 만
-- 2) public.gears.photo_url / catalog_id : 러닝화 사진 주소 + 카탈로그 연결
--                          · 공식 사진은 사이트 정적 자산 상대경로 './assets/shoes/<file>.jpg'
--                          · 내 사진으로 바꾸면 storage 공개 URL 로 덮어씀
-- 3) storage bucket 'gear-photos' : 크루원이 내 사진으로 사진을 바꿀 때 (public read, 본인 폴더만 쓰기)
--                          · 경로: gear-photos/{auth.uid()}/{gear_id}.jpg
-- 4) 마카(a52f4f03-acaa-46eb-b192-abb5fee07648) 러닝화 11켤레 공식 사진 · 카탈로그 연결
-- =====================================================================

-- (1) shoe_catalog -----------------------------------------------------
create table if not exists public.shoe_catalog (
  id uuid primary key default gen_random_uuid(),
  brand text not null,
  model text not null,
  colorway text,
  aliases text[] not null default '{}',
  default_goal_km numeric(6,1) not null default 500 check (default_goal_km > 0),
  photo_url text,
  source text not null default 'curated' check (source in ('curated', 'search_cache')),
  verified boolean not null default true,
  created_at timestamptz not null default now()
);
create index if not exists idx_shoe_catalog_brand_model on public.shoe_catalog (brand, model);

alter table public.shoe_catalog enable row level security;

drop policy if exists "shoe_catalog_select_authenticated" on public.shoe_catalog;
create policy "shoe_catalog_select_authenticated" on public.shoe_catalog
  for select to authenticated using (true);

drop policy if exists "shoe_catalog_admin_write" on public.shoe_catalog;
create policy "shoe_catalog_admin_write" on public.shoe_catalog
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

grant select on public.shoe_catalog to authenticated;
grant insert, update, delete on public.shoe_catalog to authenticated, service_role;

-- (2) gears columns ----------------------------------------------------
alter table public.gears add column if not exists photo_url text;
alter table public.gears add column if not exists catalog_id uuid references public.shoe_catalog(id) on delete set null;

comment on column public.gears.photo_url is
  '러닝화 사진 URL — 공식 제품 사진 상대경로(./assets/shoes/…) 또는 gear-photos 버킷 공개 URL. 없으면 NULL';
comment on column public.gears.catalog_id is
  '러닝화 카탈로그(public.shoe_catalog) 연결. 직접 입력한 신발은 NULL';

-- (3) seed 11 curated catalog rows --------------------------------------
insert into public.shoe_catalog (brand, model, colorway, aliases, default_goal_km, photo_url, source, verified)
select v.brand, v.model, v.colorway, v.aliases, v.default_goal_km, v.photo_url, 'curated', true
from (values
  ('아디다스', '아디제로 에보 SL 2', '에키텐',
     array['에보슬2', '에보슬 2', '에키텐', '에보sl2', 'evo sl 2', 'evo sl2']::text[],
     650.0::numeric, './assets/shoes/evo-sl-2-ekiden.jpg'),
  ('나이키', '보메로 플러스', '올화이트',
     array['보메로', '보메로 플러스', '올화이트', '올흰', 'vomero plus', 'vomero']::text[],
     1000.0::numeric, './assets/shoes/vomero-plus-white.jpg'),
  ('리닝', '적토 9', '블랙',
     array['적토', '적토9', '적토끼9', '적토끼 9', '레드헤어 9', 'red hare 9']::text[],
     650.0::numeric, './assets/shoes/red-hare-9-black.jpg'),
  ('써코니', '엔돌핀 스피드 4', '파랑',
     array['엔돌핀', '엔돌핀스피드4', '엔돌핀 스피드 4', '스피드4', 'endorphin speed 4']::text[],
     1000.0::numeric, './assets/shoes/endorphin-speed-4-blue.jpg'),
  ('아식스', '슈퍼블라스트 3', '보라',
     array['슈블3', '슈블', '슈퍼블라스트', '슈퍼블라스트3', 'superblast 3']::text[],
     650.0::numeric, './assets/shoes/superblast-3-purple.jpg'),
  ('아디다스', '아디제로 아디오스 프로 4', '레드',
     array['프로4', '아디오스프로4', '아디오스 프로 4', '아디오스', 'adios pro 4']::text[],
     1000.0::numeric, './assets/shoes/adios-pro-4-red.jpg'),
  ('아디다스', '아디제로 타쿠미 센 11', '핑크',
     array['타쿠미센', '타쿠미센11', '타쿠미 센 11', '타쿠미', 'takumi sen 11']::text[],
     1000.0::numeric, './assets/shoes/takumi-sen-11-pink.jpg'),
  ('아식스', '노바블라스트 5', '형광',
     array['노바5', '노바', '노바블라스트', '노바블라스트5', 'novablast 5']::text[],
     1000.0::numeric, './assets/shoes/novablast-5-neon.jpg'),
  ('나이키', '줌X 알파플라이 넥스트% 1', '보라',
     array['알파플라이', '알파플라이1', '알파플라이 보라', 'alphafly', 'alphafly next%']::text[],
     643.7::numeric, './assets/shoes/alphafly-1-purple.jpg'),
  ('아식스', '노바블라스트 5', '네이비',
     array['노바5', '노바', '노바블라스트', '노바블라스트5', 'novablast 5']::text[],
     500.0::numeric, './assets/shoes/novablast-5-navy.jpg'),
  ('아디다스', '아디제로 에보 SL', '블랙',
     array['에보슬', '에보 sl', '에보슬1', 'evo sl', 'evo sl 1']::text[],
     643.7::numeric, './assets/shoes/evo-sl-1-black.jpg')
) as v(brand, model, colorway, aliases, default_goal_km, photo_url)
where not exists (
  select 1 from public.shoe_catalog c
  where c.brand = v.brand
    and c.model = v.model
    and c.colorway is not distinct from v.colorway
);

-- (4) link 마카's 11 gears rows to catalog + official photo ---------------
update public.gears g
set catalog_id = c.id,
    photo_url = coalesce(g.photo_url, c.photo_url)
from public.shoe_catalog c
where g.user_id = 'a52f4f03-acaa-46eb-b192-abb5fee07648'
  and g.catalog_id is null
  and c.brand = g.brand
  and c.model || ' (' || c.colorway || ')' = g.model;

-- (5) storage bucket gear-photos ---------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('gear-photos', 'gear-photos', true, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "gear_photos_select" on storage.objects;
create policy "gear_photos_select" on storage.objects
  for select using (bucket_id = 'gear-photos');

drop policy if exists "gear_photos_insert_own" on storage.objects;
create policy "gear_photos_insert_own" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "gear_photos_update_own" on storage.objects;
create policy "gear_photos_update_own" on storage.objects
  for update to authenticated
  using (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "gear_photos_delete_own" on storage.objects;
create policy "gear_photos_delete_own" on storage.objects
  for delete to authenticated
  using (bucket_id = 'gear-photos' and (storage.foldername(name))[1] = auth.uid()::text);
