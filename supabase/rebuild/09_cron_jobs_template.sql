-- ============================================================================
-- DermAI Clean Database Rebuild — Step 09: pg_cron Jobs Template
-- Target Project: https://yxlxaipkeofmnlqkgllm.supabase.co
-- ============================================================================
-- PREREQUISITES:
--   1. Deploy Edge Functions (`subscription-expiry`, `subscription-reminder-2weeks`,
--      `email-outbox-worker`) to yxlxaipkeofmnlqkgllm.
--   2. Store cron secret values in Supabase Vault BEFORE running:
--        SELECT vault.create_secret('<YOUR_SECRET>', 'email_outbox_cron_secret');
--        SELECT vault.create_secret('<YOUR_SECRET>', 'subscription_expiry_cron_secret');
--      (Never commit or hardcode real secret tokens in SQL files.)
-- ============================================================================

-- Remove any prior jobs with the same names
SELECT cron.unschedule(jobid)
FROM cron.job
WHERE jobname IN (
  'dermai-subscription-expiry',
  'dermai-subscription-reminder-2weeks',
  'dermai-email-outbox-worker'
);

-- 1. Subscription expiry processor (every 5 minutes)
SELECT cron.schedule(
  'dermai-subscription-expiry',
  '*/5 * * * *',
  $$
  SELECT net.http_post(
    url := 'https://yxlxaipkeofmnlqkgllm.supabase.co/functions/v1/subscription-expiry',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'subscription_expiry_cron_secret' LIMIT 1)
    ),
    body := '{}'::jsonb
  );
  $$
);

-- 2. Subscription 2-week renewal reminder (daily at 00:00 UTC)
SELECT cron.schedule(
  'dermai-subscription-reminder-2weeks',
  '0 0 * * *',
  $$
  SELECT net.http_post(
    url := 'https://yxlxaipkeofmnlqkgllm.supabase.co/functions/v1/subscription-reminder-2weeks',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'subscription_expiry_cron_secret' LIMIT 1)
    ),
    body := '{}'::jsonb
  );
  $$
);

-- 3. Email outbox worker (every 5 minutes)
SELECT cron.schedule(
  'dermai-email-outbox-worker',
  '*/5 * * * *',
  $$
  SELECT net.http_post(
    url := 'https://yxlxaipkeofmnlqkgllm.supabase.co/functions/v1/email-outbox-worker',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'email_outbox_cron_secret' LIMIT 1)
    ),
    body := '{}'::jsonb
  );
  $$
);
