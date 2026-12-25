-- =====================================================================
-- ERC — 수요일 정기런 1시간 전 자동 푸시 스케줄러 (pg_cron + pg_net)
--   · 5분마다 regular-run-reminder Edge Function 호출
--   · 권한: x-erc-cron-secret 헤더 (값은 Supabase Vault 'erc_cron_secret' + Edge Secret ERC_CRON_SECRET)
--   · 함수가 직접 대상(수요일·LSD 제외·우천취소 아님·미발송·1시간 전 창)을 한 번 더 검증한다
-- =====================================================================
create extension if not exists pg_cron;
create extension if not exists pg_net;

-- 이전 같은 이름 잡이 있으면 정리
select cron.unschedule(jobid)
from cron.job
where jobname = 'erc-regular-run-reminder';

select cron.schedule(
  'erc-regular-run-reminder',
  '*/5 * * * *',
  $job$
  select net.http_post(
    url := 'https://kmkokevukiwckbyrtcjw.supabase.co/functions/v1/regular-run-reminder',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-erc-cron-secret', coalesce(
        (select decrypted_secret from vault.decrypted_secrets where name = 'erc_cron_secret' limit 1), ''
      )
    ),
    body := '{}'::jsonb,
    timeout_milliseconds := 10000
  );
  $job$
);
