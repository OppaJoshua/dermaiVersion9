-- ============================================================================
-- Migration: 20261204183000_fix_user_role_escalation.sql
-- Target:    Replacement Supabase (yxlxaipkeofmnlqkgllm / dermai-checkout-test-fresh)
-- Purpose:   Close authenticated user role & account_status escalation via
--            UPDATE public."user" with two defense-in-depth layers:
--              1. Convert public.enforce_user_role_protection() from
--                 SECURITY DEFINER to SECURITY INVOKER (fixed search_path) so
--                 current_user reflects the actual caller ('authenticated' vs
--                 'postgres'/'service_role'/trusted SECURITY DEFINER RPCs),
--                 and enforce null-safe comparisons (NEW.role IS DISTINCT FROM
--                 OLD.role and NEW.account_status IS DISTINCT FROM
--                 OLD.account_status) so NULL -> privileged/suspended changes
--                 cannot bypass protection.
--              2. Harden RLS policy user_update_own WITH CHECK using null-safe
--                 public.user_role_and_status_unchanged() plus a narrowly
--                 scoped SECURITY DEFINER helper
--                 public.user_can_transition_to_clinic_role() that preserves
--                 ONLY the verified patient -> clinic owner transition without
--                 allowing any account_status change.
--
-- Scope:     1 helper null-safety refinement + 1 new SECURITY DEFINER helper +
--            1 RLS policy update (user_update_own) + 1 trigger function fix.
--            Zero changes to user_insert_own, user_select_authorized, table
--            grants, restrictive policies, or existing data.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Null-Safe Helper for Unchanged Role & Account Status
--    Uses IS NOT DISTINCT FROM on both role and account_status so unchanged
--    values (including NULL -> NULL) pass while any change (including
--    NULL -> 'admin' or NULL -> 'suspended') is rejected.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.user_role_and_status_unchanged(
  new_role text,
  new_account_status text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public."user" existing_u
      WHERE existing_u.user_id = auth.uid()
        AND existing_u.role::text IS NOT DISTINCT FROM new_role
        AND existing_u.account_status::text IS NOT DISTINCT FROM new_account_status
    );
$$;

ALTER FUNCTION public.user_role_and_status_unchanged(text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.user_role_and_status_unchanged(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.user_role_and_status_unchanged(text, text) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. Narrowly Scoped Helper for Legitimate Patient -> Clinic Owner Transition
--    Preserves RegisterClinic.tsx direct fallback while requiring:
--      * existing role = 'patient'
--      * proposed role = 'clinic'
--      * unchanged account_status (IS NOT DISTINCT FROM)
--      * an existing public.clinic row owned by auth.uid()
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.user_can_transition_to_clinic_role(
  new_role text,
  new_account_status text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT auth.uid() IS NOT NULL
    AND new_role = 'clinic'
    AND EXISTS (
      SELECT 1
      FROM public."user" existing_u
      WHERE existing_u.user_id = auth.uid()
        AND existing_u.role::text = 'patient'
        AND existing_u.account_status::text IS NOT DISTINCT FROM new_account_status
    )
    AND EXISTS (
      SELECT 1
      FROM public.clinic c
      WHERE c.owner_user_id = auth.uid()
    );
$$;

ALTER FUNCTION public.user_can_transition_to_clinic_role(text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.user_can_transition_to_clinic_role(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.user_can_transition_to_clinic_role(text, text) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 3. Harden RLS UPDATE Policy on public."user" (Defense-in-Depth Layer 1)
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS user_update_own ON public."user";
CREATE POLICY user_update_own ON public."user"
  FOR UPDATE TO authenticated
  USING (user_id = auth.uid() OR public.is_admin())
  WITH CHECK (
    public.is_admin()
    OR (
      user_id = auth.uid()
      AND (
        public.user_role_and_status_unchanged(role::text, account_status::text)
        OR public.user_can_transition_to_clinic_role(role::text, account_status::text)
      )
    )
  );

-- ----------------------------------------------------------------------------
-- 4. Fix public.enforce_user_role_protection() Trigger (Defense-in-Depth Layer 2)
--    * SECURITY INVOKER so current_user is 'authenticated' for direct client
--      writes and 'postgres' inside SECURITY DEFINER server RPCs
--      (register_new_clinic, invite_doctor, set_clinic_status, handle_new_user,
--      handle_user_email_confirmed).
--    * Strict null-safe comparisons (no OLD... IS NOT NULL bypass).
--    * Patient -> clinic transition strictly rejects simultaneous
--      account_status changes.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enforce_user_role_protection()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_existing record;
BEGIN
  IF current_user NOT IN ('postgres', 'service_role', 'supabase_admin', 'supabase_auth_admin')
     AND NOT public.is_admin()
  THEN
    IF TG_OP = 'INSERT' THEN
      -- On UPSERT conflict, allow matching existing role/status; on brand-new INSERT, force active patient only
      SELECT u.role, u.account_status INTO v_existing
      FROM public."user" u
      WHERE u.user_id = NEW.user_id;

      IF FOUND THEN
        IF NEW.role IS DISTINCT FROM v_existing.role THEN
          RAISE EXCEPTION 'Only administrators can modify user roles'
            USING ERRCODE = '42501';
        END IF;
        IF NEW.account_status IS DISTINCT FROM v_existing.account_status THEN
          RAISE EXCEPTION 'Only administrators can modify account status'
            USING ERRCODE = '42501';
        END IF;
      ELSE
        IF lower(coalesce(NEW.role, 'patient')) <> 'patient' THEN
          RAISE EXCEPTION 'Users cannot self-assign privileged roles on registration'
            USING ERRCODE = '42501';
        END IF;
        IF lower(coalesce(NEW.account_status, 'active')) <> 'active' THEN
          RAISE EXCEPTION 'Users cannot set non-active account status on registration'
            USING ERRCODE = '42501';
        END IF;
      END IF;
    ELSIF TG_OP = 'UPDATE' THEN
      IF NEW.account_status IS DISTINCT FROM OLD.account_status THEN
        RAISE EXCEPTION 'Only administrators can modify account status'
          USING ERRCODE = '42501';
      END IF;
      IF NEW.role IS DISTINCT FROM OLD.role THEN
        -- Permit patient -> clinic ONLY when authenticated user already owns a clinic row
        -- by immutable user_id and account_status is unchanged (verified above).
        IF OLD.role = 'patient'
           AND NEW.role = 'clinic'
           AND NEW.account_status IS NOT DISTINCT FROM OLD.account_status
           AND auth.uid() IS NOT NULL
           AND OLD.user_id = auth.uid()
           AND EXISTS (
             SELECT 1 FROM public.clinic c WHERE c.owner_user_id = auth.uid()
           )
        THEN
          NULL;
        ELSE
          RAISE EXCEPTION 'Only administrators can modify user roles'
            USING ERRCODE = '42501';
        END IF;
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.enforce_user_role_protection() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.enforce_user_role_protection() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.enforce_user_role_protection() TO authenticated, service_role;

COMMIT;
