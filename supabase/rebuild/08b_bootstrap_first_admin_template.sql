-- ============================================================================
-- DermAI Fresh Schema-Only Rebuild — Step 08b: One-Time First-Admin Bootstrap
-- ============================================================================
-- OWNER-CONTROLLED, SINGLE-USE TEMPLATE — DO NOT EXPOSE TO CLIENTS.
--
-- Prerequisites:
--   1. Complete Steps 00–08 of the fresh rebuild on `yxlxaipkeofmnlqkgllm`.
--   2. In Supabase Dashboard (`yxlxaipkeofmnlqkgllm`) -> Authentication -> Users ->
--      "Add user" -> create the owner's administrator account with
--      "Auto Confirm User" enabled.
--   3. Replace `<OWNER_ADMIN_EMAIL>` below with that exact confirmed email and
--      execute ONCE via Supabase SQL Editor or `npx supabase db query --remote=yxlxaipkeofmnlqkgllm`.
--
-- Safety Guards:
--   - Refuses to execute if an active admin already exists (single-use).
--   - Refuses to promote an unconfirmed Auth user (`email_confirmed_at IS NULL`).
--   - Never hardcodes any email into `handle_new_user()` or client-callable RPCs.
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_target_email text := lower(trim('<OWNER_ADMIN_EMAIL>'));
  v_existing_admins integer;
  v_auth_user record;
BEGIN
  IF v_target_email = '' OR v_target_email = '<owner_admin_email>' THEN
    RAISE EXCEPTION 'ABORT: Replace <OWNER_ADMIN_EMAIL> with the confirmed administrator email created in Supabase Dashboard.';
  END IF;

  SELECT count(*) INTO v_existing_admins
  FROM public."user"
  WHERE role = 'admin'
    AND lower(coalesce(account_status, 'active')) = 'active';

  IF v_existing_admins > 0 THEN
    RAISE EXCEPTION 'ABORT: First-admin bootstrap already completed (% active admin(s) exist).', v_existing_admins;
  END IF;

  SELECT id, email, email_confirmed_at, raw_user_meta_data
  INTO v_auth_user
  FROM auth.users
  WHERE lower(trim(email)) = v_target_email
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ABORT: No auth.users record found for %. Create the user in Supabase Dashboard first.', v_target_email;
  END IF;

  IF v_auth_user.email_confirmed_at IS NULL THEN
    RAISE EXCEPTION 'ABORT: Auth user % is not email-confirmed. Confirm the account before promoting to admin.', v_target_email;
  END IF;

  INSERT INTO public."user" (user_id, full_name, email, role, account_status)
  VALUES (
    v_auth_user.id,
    coalesce(v_auth_user.raw_user_meta_data->>'full_name', 'DermAI Administrator'),
    v_auth_user.email,
    'admin',
    'active'
  )
  ON CONFLICT (user_id) DO UPDATE
    SET role = 'admin',
        account_status = 'active',
        email = EXCLUDED.email;

  INSERT INTO public.system_audit_log (user_id, user_type, log_type, action, target, details, performer_name)
  VALUES (
    v_auth_user.id,
    'admin',
    'system',
    'First Admin Bootstrapped',
    'Platform',
    'Owner-controlled one-time first-admin bootstrap completed.',
    'System Bootstrap'
  );
END $$;

COMMIT;
