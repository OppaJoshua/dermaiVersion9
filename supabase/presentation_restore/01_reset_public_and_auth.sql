-- ============================================================================
-- DermAI Presentation Recovery — Step 01: Target-Guarded Reset (public + auth)
-- Target Project: dermai-checkout-test-fresh (yxlxaipkeofmnlqkgllm) ONLY
-- ============================================================================
-- DESTRUCTIVE TO EXISTING DISPOSABLE DATA IN yxlxaipkeofmnlqkgllm ONLY.
-- Runs inside a single atomic transaction (`BEGIN; ... COMMIT;`).
-- Does NOT run `DELETE FROM storage.objects` (blocked by Supabase Storage
-- `protect_objects_delete` trigger); disposable Storage objects are cleared
-- via the Storage API if desired.
-- ============================================================================

BEGIN;

-- 1. Defense-in-depth Target Identity & Production Tripwire Guard
DO $$
DECLARE
  v_confirmed_ref text := coalesce(current_setting('app.restore_target_ref', true), '');
  v_prod_hits integer := 0;
BEGIN
  IF current_database() <> 'postgres' THEN
    RAISE EXCEPTION 'ABORT: Unexpected database: %', current_database();
  END IF;

  IF v_confirmed_ref = 'yxteeadjgavejpiriewj' THEN
    RAISE EXCEPTION 'ABORT: Refusing to modify paused production project yxteeadjgavejpiriewj.';
  END IF;

  IF v_confirmed_ref <> 'yxlxaipkeofmnlqkgllm' THEN
    RAISE EXCEPTION 'ABORT: Target project ref not confirmed. Run via supabase/presentation_restore/run_presentation_restore.ps1 (must SET LOCAL app.restore_target_ref = ''yxlxaipkeofmnlqkgllm'').';
  END IF;

  IF to_regclass('public.clinic') IS NOT NULL THEN
    EXECUTE $q$
      SELECT count(*) FROM public.clinic
      WHERE coalesce(logo_url, '') ILIKE '%yxteeadjgavejpiriewj%'
         OR coalesce(business_permit_url, '') ILIKE '%yxteeadjgavejpiriewj%'
    $q$ INTO v_prod_hits;
    IF v_prod_hits > 0 THEN
      RAISE EXCEPTION 'ABORT: Production project URL marker detected in public.clinic (% rows).', v_prod_hits;
    END IF;
  END IF;

  IF to_regclass('cron.job') IS NOT NULL THEN
    EXECUTE $q$
      SELECT count(*) FROM cron.job
      WHERE coalesce(command, '') ILIKE '%yxteeadjgavejpiriewj%'
    $q$ INTO v_prod_hits;
    IF v_prod_hits > 0 THEN
      RAISE EXCEPTION 'ABORT: Production project URL marker detected in cron.job (% rows).', v_prod_hits;
    END IF;
  END IF;
END $$;

-- 2. Ensure required extensions exist (idempotent; no old cron jobs imported)
CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA vault;

-- 3. Drop custom triggers on auth.users BEFORE loading restored auth rows
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
DROP TRIGGER IF EXISTS on_auth_user_deleted ON auth.users;

-- 4. Clear disposable test Auth records (preserving auth.schema_migrations)
DELETE FROM auth.mfa_amr_claims;
DELETE FROM auth.sessions;
DELETE FROM auth.refresh_tokens;
DELETE FROM auth.flow_state;
DELETE FROM auth.one_time_tokens;
DELETE FROM auth.identities;
DELETE FROM auth.users;

-- 5. Recreate spotless public schema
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
