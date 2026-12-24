-- ERC (에코러닝크루) 웹앱 — 문의/버그제보 + 알림 설정/웹 푸시 테이블
-- 프로젝트: erc-running-club (kmkokevukiwckbyrtcjw)
-- 작성일: 2026-12-25
-- 실행: Supabase SQL Editor 또는 Management API에서 전체 실행 (idempotent — 여러 번 실행해도 안전)

create extension if not exists pgcrypto;

-- =====================================================================
-- 1. support_tickets : 문의하기 / 수정 요청 / 버그 제보
--    · 본인 글만 SELECT/INSERT. 상태·운영자 답변은 service_role/admin이 관리.
-- =====================================================================
create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references public.profiles(id) on delete set null,
  category text not null check (category in ('inquiry', 'bug', 'feature')),
  title text not null check (char_length(title) between 1 and 200),
  body text not null check (char_length(body) between 1 and 5000),
  contact_email text check (contact_email is null or char_length(contact_email) <= 320),
  device_info jsonb not null default '{}'::jsonb,
  page_url text,
  app_version text,
  status text not null default 'open' check (status in ('open', 'in_review', 'answered', 'closed')),
  admin_reply text,
  answered_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_support_tickets_user on public.support_tickets (user_id, created_at desc);
create index if not exists idx_support_tickets_status on public.support_tickets (status, created_at desc);

drop trigger if exists support_tickets_touch_updated_at on public.support_tickets;
create trigger support_tickets_touch_updated_at
  before update on public.support_tickets
  for each row execute function public.touch_updated_at();

alter table public.support_tickets enable row level security;

drop policy if exists "support_tickets_select_own" on public.support_tickets;
create policy "support_tickets_select_own" on public.support_tickets
  for select to authenticated
  using (user_id = auth.uid() or public.is_admin());

drop policy if exists "support_tickets_insert_own" on public.support_tickets;
create policy "support_tickets_insert_own" on public.support_tickets
  for insert to authenticated
  with check (user_id = auth.uid());

-- 이용자는 수정/삭제 불가(접수된 문의는 운영 기록으로 보존). 운영진만 답변·상태 변경.
drop policy if exists "support_tickets_admin_update" on public.support_tickets;
create policy "support_tickets_admin_update" on public.support_tickets
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists "support_tickets_admin_delete" on public.support_tickets;
create policy "support_tickets_admin_delete" on public.support_tickets
  for delete to authenticated
  using (public.is_admin());

revoke all on public.support_tickets from anon;
grant select, insert on public.support_tickets to authenticated;
grant select, insert, update, delete on public.support_tickets to service_role;

-- =====================================================================
-- 2. notification_preferences : 설정 > 알림 설정 (사용자별 1행)
-- =====================================================================
create table if not exists public.notification_preferences (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  push_enabled boolean not null default false,
  garmin_sync boolean not null default true,
  regular_run_reminders boolean not null default true,
  crew_social boolean not null default true,
  inquiry_replies boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

drop trigger if exists notification_preferences_touch_updated_at on public.notification_preferences;
create trigger notification_preferences_touch_updated_at
  before update on public.notification_preferences
  for each row execute function public.touch_updated_at();

alter table public.notification_preferences enable row level security;

drop policy if exists "notification_preferences_own_select" on public.notification_preferences;
create policy "notification_preferences_own_select" on public.notification_preferences
  for select to authenticated using (user_id = auth.uid());

drop policy if exists "notification_preferences_own_insert" on public.notification_preferences;
create policy "notification_preferences_own_insert" on public.notification_preferences
  for insert to authenticated with check (user_id = auth.uid());

drop policy if exists "notification_preferences_own_update" on public.notification_preferences;
create policy "notification_preferences_own_update" on public.notification_preferences
  for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

revoke all on public.notification_preferences from anon;
grant select, insert, update on public.notification_preferences to authenticated;
grant select, insert, update, delete on public.notification_preferences to service_role;

-- =====================================================================
-- 3. push_subscriptions : 웹 푸시 구독 (Web Push API 표준 필드)
--    · endpoint/p256dh/auth는 브라우저 PushSubscription.toJSON() 값.
--    · 실제 발송은 Edge Function(send-push, service_role)이 VAPID 키로 처리.
-- =====================================================================
create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  user_agent text,
  platform text,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_push_subscriptions_user on public.push_subscriptions (user_id);

drop trigger if exists push_subscriptions_touch_updated_at on public.push_subscriptions;
create trigger push_subscriptions_touch_updated_at
  before update on public.push_subscriptions
  for each row execute function public.touch_updated_at();

alter table public.push_subscriptions enable row level security;

drop policy if exists "push_subscriptions_own_select" on public.push_subscriptions;
create policy "push_subscriptions_own_select" on public.push_subscriptions
  for select to authenticated using (user_id = auth.uid());

drop policy if exists "push_subscriptions_own_insert" on public.push_subscriptions;
create policy "push_subscriptions_own_insert" on public.push_subscriptions
  for insert to authenticated with check (user_id = auth.uid());

drop policy if exists "push_subscriptions_own_update" on public.push_subscriptions;
create policy "push_subscriptions_own_update" on public.push_subscriptions
  for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

drop policy if exists "push_subscriptions_own_delete" on public.push_subscriptions;
create policy "push_subscriptions_own_delete" on public.push_subscriptions
  for delete to authenticated using (user_id = auth.uid());

revoke all on public.push_subscriptions from anon;
grant select, insert, update, delete on public.push_subscriptions to authenticated;
grant select, insert, update, delete on public.push_subscriptions to service_role;
