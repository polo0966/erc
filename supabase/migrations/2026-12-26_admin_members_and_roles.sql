-- =====================================================================
-- ERC — 운영진 관리 '크루원' 탭 · 가입자 목록 · 운영진 지정/해제 (v1.15 · 2026-12-26)
-- =====================================================================
-- 1) public.admin_list_members()
--      · 호출자가 owner(크루장) 또는 admin(운영진) 인지 auth.uid() 로 검증 (is_admin())
--      · 반환: user_id · display_name · nickname · avatar_url · role · created_at ·
--              garmin_connected · run_count · last_run_date
--      · 일반 크루원(member) · anon 호출 차단 (42501)
-- 2) public.admin_set_member_role(target_user_id uuid, new_role text)
--      · 호출자가 owner(크루장) 인지 검증 — admin(운영진) 도 호출 불가 (42501)
--      · owner 자신은 강등 불가 · new_role 은 'admin' | 'member' 만 허용
-- 3) profiles.role 직접 수정 차단 트리거 (보안)
--      · profiles_update_own RLS 는 본인 행의 모든 컬럼(role 포함)을 허용하므로,
--        일반 크루원이 REST 로 스스로 owner/admin 이 되는 것을 막는다
--      · INSERT: anon/authenticated 컨텍스트에서는 role 강제 'member'
--      · UPDATE: owner/admin 이 아닌 호출자(또는 admin 이 owner 변경)는 42501
-- 4) REVOKE ALL / GRANT EXECUTE ... TO authenticated 최소 권한
-- =====================================================================

-- 1) 가입자 목록 RPC (크루장 · 운영진) -----------------------------------------
create or replace function public.admin_list_members()
returns table (
  user_id uuid,
  display_name text,
  nickname text,
  avatar_url text,
  role text,
  created_at timestamptz,
  garmin_connected boolean,
  run_count int,
  last_run_date date
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception '운영진만 볼 수 있어요.' using errcode = '42501';
  end if;

  return query
  select p.id as user_id,
         coalesce(nullif(btrim(p.display_name), ''), nullif(btrim(p.nickname), ''), '크루원')::text as display_name,
         p.nickname,
         p.avatar_url,
         coalesce(p.role, 'member')::text as role,
         p.created_at,
         coalesce(p.garmin_connected, false) as garmin_connected,
         coalesce(r.run_count, 0)::int as run_count,
         r.last_run_date
    from public.profiles p
    left join lateral (
      select count(*)::int as run_count,
             max(ru.run_date) as last_run_date
        from public.runs ru
       where ru.user_id = p.id
         and ru.verify_status <> 'rejected'
    ) r on true
   order by case p.role when 'owner' then 0 when 'admin' then 1 else 2 end,
            p.created_at asc nulls last,
            p.display_name asc;
end;
$$;

revoke all on function public.admin_list_members() from public, anon;
grant execute on function public.admin_list_members() to authenticated;

comment on function public.admin_list_members() is
  '운영진 관리 → 크루원 탭: 가입자 목록(역할·가입일·가민 연동·러닝 횟수·최근 러닝). 크루장(owner)·운영진(admin)만 호출 가능.';

-- 2) 운영진 지정 / 해제 RPC (크루장 전용) ---------------------------------------
create or replace function public.admin_set_member_role(target_user_id uuid, new_role text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_caller_role text;
  v_target_role text;
  v_new         text := lower(btrim(coalesce(new_role, '')));
begin
  select p.role into v_caller_role
    from public.profiles p
   where p.id = auth.uid();

  if v_caller_role is distinct from 'owner' then
    raise exception '크루장만 운영진을 지정·해제할 수 있어요.' using errcode = '42501';
  end if;

  if v_new not in ('admin', 'member') then
    raise exception '운영진(admin) 또는 크루원(member)만 지정할 수 있어요.' using errcode = '22023';
  end if;

  if target_user_id is null then
    raise exception '대상 크루원을 찾을 수 없어요.' using errcode = '22023';
  end if;

  select p.role into v_target_role
    from public.profiles p
   where p.id = target_user_id
   for update;

  if v_target_role is null then
    raise exception '해당 크루원을 찾을 수 없어요.' using errcode = 'P0002';
  end if;

  if v_target_role = 'owner' or target_user_id = auth.uid() then
    raise exception '크루장 자신의 역할은 바꿀 수 없어요.' using errcode = '22023';
  end if;

  if v_target_role = v_new then
    return jsonb_build_object('ok', true, 'user_id', target_user_id, 'role', v_new, 'changed', false);
  end if;

  update public.profiles
     set role = v_new
   where id = target_user_id;

  return jsonb_build_object(
    'ok', true,
    'user_id', target_user_id,
    'role', v_new,
    'changed', true,
    'previous_role', v_target_role
  );
end;
$$;

revoke all on function public.admin_set_member_role(uuid, text) from public, anon;
grant execute on function public.admin_set_member_role(uuid, text) to authenticated;

comment on function public.admin_set_member_role(uuid, text) is
  '크루장(owner) 전용: 대상 크루원을 운영진(admin)으로 지정하거나 크루원(member)으로 해제. 크루장 자신은 변경 불가.';

-- 3) profiles.role 직접 수정 차단 트리거 ----------------------------------------
create or replace function public.profiles_guard_role_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.role is not distinct from old.role then
    return new;
  end if;

  -- service_role · postgres(SQL 편집기) · 마이그레이션은 통과
  if coalesce(auth.role(), '') not in ('anon', 'authenticated') then
    return new;
  end if;

  if old.role = 'owner' then
    raise exception '크루장의 역할은 바꿀 수 없어요.' using errcode = '42501';
  end if;

  if new.role not in ('admin', 'member') then
    raise exception '운영진(admin) 또는 크루원(member)만 지정할 수 있어요.' using errcode = '22023';
  end if;

  if not exists (
    select 1 from public.profiles p where p.id = auth.uid() and p.role = 'owner'
  ) then
    raise exception '크루장만 역할을 바꿀 수 있어요.' using errcode = '42501';
  end if;

  return new;
end;
$$;

drop trigger if exists profiles_guard_role_update on public.profiles;
create trigger profiles_guard_role_update
  before update on public.profiles
  for each row execute function public.profiles_guard_role_update();

create or replace function public.profiles_guard_role_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(auth.role(), '') in ('anon', 'authenticated') then
    new.role := 'member';
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_guard_role_insert on public.profiles;
create trigger profiles_guard_role_insert
  before insert on public.profiles
  for each row execute function public.profiles_guard_role_insert();

notify pgrst, 'reload schema';
