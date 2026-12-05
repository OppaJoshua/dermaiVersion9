-- ============================================================================
-- DermAI Fresh Schema-Only Rebuild — Step 00: Extensions & Atomic Reset
-- Target Project: dermai-checkout-test-fresh (yxlxaipkeofmnlqkgllm) ONLY
-- ============================================================================
-- DESTRUCTIVE TO EXISTING DISPOSABLE TEST DATA IN yxlxaipkeofmnlqkgllm ONLY.
-- Runs inside a single atomic transaction (`BEGIN; ... COMMIT;`).
--
-- IMPORTANT:
--   - Does NOT run `DELETE FROM storage.objects` (blocked on Supabase Storage v2
--     by `protect_objects_delete` trigger). Empty disposable Storage objects via
--     the Storage API / Dashboard before or after Step 00 if needed.
--   - Preserves Supabase-managed schemas (`auth`, `storage`, `realtime`, `vault`)
--     and their internal migration tables (`auth.schema_migrations`, `storage.migrations`).
--   - Refuses to execute unless `SET LOCAL app.rebuild_target_ref = 'yxlxaipkeofmnlqkgllm'`
--     is set inside the transaction by `supabase/rebuild/run_clean_rebuild.ps1`.
-- ============================================================================

BEGIN;

-- 1. Target-Project Identity & Production-Marker Tripwire Guard
DO $$
DECLARE
  v_confirmed_ref text := coalesce(current_setting('app.rebuild_target_ref', true), '');
  v_prod_hits integer := 0;
BEGIN
  IF current_database() <> 'postgres' THEN
    RAISE EXCEPTION 'ABORT: Unexpected database name: % (expected postgres).', current_database();
  END IF;

  IF v_confirmed_ref = 'yxteeadjgavejpiriewj' THEN
    RAISE EXCEPTION 'ABORT: Refusing destructive reset against paused production project yxteeadjgavejpiriewj.';
  END IF;

  IF v_confirmed_ref <> 'yxlxaipkeofmnlqkgllm' THEN
    RAISE EXCEPTION 'ABORT: Target project ref not confirmed. Execute via supabase/rebuild/run_clean_rebuild.ps1 (must SET LOCAL app.rebuild_target_ref = ''yxlxaipkeofmnlqkgllm'').';
  END IF;

  IF to_regclass('public.clinic') IS NOT NULL THEN
    EXECUTE $q$
      SELECT count(*) FROM public.clinic
      WHERE coalesce(logo_url, '') ILIKE '%yxteeadjgavejpiriewj%'
         OR coalesce(business_permit_url, '') ILIKE '%yxteeadjgavejpiriewj%'
    $q$ INTO v_prod_hits;
    IF v_prod_hits > 0 THEN
      RAISE EXCEPTION 'ABORT: Production project marker (yxteeadjgavejpiriewj) detected in public.clinic (% rows).', v_prod_hits;
    END IF;
  END IF;

  IF to_regclass('public.clinic_doctor') IS NOT NULL THEN
    EXECUTE $q$
      SELECT count(*) FROM public.clinic_doctor
      WHERE coalesce(photo_url, '') ILIKE '%yxteeadjgavejpiriewj%'
    $q$ INTO v_prod_hits;
    IF v_prod_hits > 0 THEN
      RAISE EXCEPTION 'ABORT: Production project marker (yxteeadjgavejpiriewj) detected in public.clinic_doctor (% rows).', v_prod_hits;
    END IF;
  END IF;

  IF to_regclass('cron.job') IS NOT NULL THEN
    EXECUTE $q$
      SELECT count(*) FROM cron.job
      WHERE coalesce(command, '') ILIKE '%yxteeadjgavejpiriewj%'
    $q$ INTO v_prod_hits;
    IF v_prod_hits > 0 THEN
      RAISE EXCEPTION 'ABORT: Production project marker (yxteeadjgavejpiriewj) detected in cron.job (% rows).', v_prod_hits;
    END IF;
  END IF;
END $$;

-- 2. Enable required extensions (idempotent)
CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "pg_cron" WITH SCHEMA pg_catalog;
CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA vault;

-- 3. Drop custom triggers on auth.users before resetting public schema
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
DROP TRIGGER IF EXISTS on_auth_user_email_confirmed ON auth.users;
DROP TRIGGER IF EXISTS on_auth_user_deleted ON auth.users;

-- 4. Clear disposable test Auth data (keeps auth.schema_migrations intact)
DELETE FROM auth.mfa_amr_claims;
DELETE FROM auth.sessions;
DELETE FROM auth.refresh_tokens;
DELETE FROM auth.flow_state;
DELETE FROM auth.one_time_tokens;
DELETE FROM auth.identities;
DELETE FROM auth.users;

-- 5. Recreate spotless `public` schema with standard Supabase grants
DROP SCHEMA IF EXISTS public CASCADE;
CREATE SCHEMA public;

GRANT USAGE ON SCHEMA public TO postgres, anon, authenticated, service_role;
GRANT ALL ON SCHEMA public TO postgres, service_role;

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT ALL ON TABLES TO postgres, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT ALL ON SEQUENCES TO postgres, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT ALL ON FUNCTIONS TO postgres, service_role;

COMMIT;
