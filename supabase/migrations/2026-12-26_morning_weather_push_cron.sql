-- =====================================================================
-- ERC — 아침 날씨 푸시 스케줄러 (pg_cron + pg_net · 매일 08:00 KST = 23:00 UTC)
--   · morning-weather-notify Edge Function 호출 (verify_jwt=false)
--   · 권한: x-erc-cron-secret 헤더 (값은 Supabase Vault 'erc_cron_secret' + Edge Secret ERC_CRON_SECRET)
--   · 함수가 직접 대상(morning_weather=true · push_enabled=true · 활성 구독)을 한 번 더 검증한다
-- =====================================================================
create extension if not exists pg_cron;
create extension if not exists pg_net;

-- 이전 같은 이름 잡이 있으면 정리
select cron.unschedule(jobid)
from cron.job
where jobname = 'erc-morning-weather-notify';

select cron.schedule(
  'erc-morning-weather-notify',
  '0 23 * * *',
  $job$
  select net.http_post(
    url := 'https://kmkokevukiwckbyrtcjw.supabase.co/functions/v1/morning-weather-notify',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-erc-cron-secret', coalesce(
        (select decrypted_secret from vault.decrypted_secrets where name = 'erc_cron_secret' limit 1), ''
      )
    ),
    body := '{}'::jsonb,
    timeout_milliseconds := 15000
  );
  $job$
);
