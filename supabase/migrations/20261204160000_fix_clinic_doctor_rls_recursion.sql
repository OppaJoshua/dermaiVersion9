-- ============================================================================
-- Migration: 20261204160000_fix_clinic_doctor_rls_recursion.sql
-- Target:    Replacement Supabase (dermai-checkout-test-fresh)
-- Purpose:   Eliminate SQLSTATE 42P17 RLS infinite recursion across:
--              1. Cross-table cycle: public.clinic <-> public.clinic_doctor
--                 (and cascading clinic_operating_hours, clinic_photo,
--                  clinic_service_offered, public."user", patient_appointment,
--                  doctor_ai_review, doctor_schedule_block,
--                  appointment_queue_transition, doctor_specializations,
--                  and storage.objects policies).
--              2. Self-referencing WITH CHECK cycles:
--                 - public.clinic UPDATE (clinic_owner_or_admin_update)
--                 - public."user" INSERT/UPSERT (user_insert_own)
--              3. Security hardening on clinic_owner_or_admin_update:
--                 also enforces immutability of clinic.verified (boolean)
--                 alongside clinic.status and clinic.owner_user_id for
--                 non-admin clinic owners.
--              4. Prevents 42501 permission denied for anon on
--                 clinic_doctor.user_id when reading clinic directory tables.
--
-- Scope:     5 narrowly scoped SECURITY DEFINER helpers + 8 policy updates.
--            Does NOT disable RLS, modify table grants, alter restrictive
--            policies, or change storage.objects policies.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Narrowly Scoped SECURITY DEFINER Helpers
--    - Fixed search_path (pg_catalog, public)
--    - Explicit postgres ownership (BYPASSRLS)
--    - REVOKE ALL FROM PUBLIC + least-privilege EXECUTE grants
-- ----------------------------------------------------------------------------

-- 1a. Affiliated doctor membership check for clinic directory & asset SELECTs.
--     Preserves exact original semantics (no status='active' filter; returns
--     FALSE immediately when auth.uid() IS NULL so anon leaks zero data and
--     never triggers 42501 on clinic_doctor.user_id).
CREATE OR REPLACE FUNCTION public.is_affiliated_clinic_doctor(target_clinic_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT auth.uid() IS NOT NULL
    AND target_clinic_id IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.clinic_doctor cd
      WHERE cd.clinic_id = target_clinic_id
        AND cd.user_id = auth.uid()
    );
$$;

ALTER FUNCTION public.is_affiliated_clinic_doctor(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_affiliated_clinic_doctor(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_affiliated_clinic_doctor(uuid) TO anon, authenticated, service_role;

-- 1b. Approved/verified clinic status check for authenticated clinic_doctor reads.
--     Preserves exact original predicate from clinic_doctor_authenticated_select.
CREATE OR REPLACE FUNCTION public.is_clinic_directory_approved(target_clinic_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT target_clinic_id IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.clinic c
      WHERE c.clinic_id = target_clinic_id
        AND lower(coalesce(c.status, '')) IN ('approved', 'verified')
    );
$$;

ALTER FUNCTION public.is_clinic_directory_approved(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_clinic_directory_approved(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_clinic_directory_approved(uuid) TO authenticated, service_role;

-- 1c. Publicly approved clinic check for anon clinic_doctor schedule reads.
--     Preserves exact original predicate from clinic_doctor_public_approved_schedule_read.
CREATE OR REPLACE FUNCTION public.is_clinic_publicly_approved(target_clinic_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT target_clinic_id IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.clinic c
      WHERE c.clinic_id = target_clinic_id
        AND lower(coalesce(c.status, 'approved')) = 'approved'
    );
$$;

ALTER FUNCTION public.is_clinic_publicly_approved(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_clinic_publicly_approved(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_clinic_publicly_approved(uuid) TO anon, service_role;

-- 1d. Immutable clinic-field check for non-admin clinic owner UPDATEs.
--     Prevents self-approval (status), toggling verified (boolean), or
--     ownership transfer (owner_user_id) without self-referencing public.clinic
--     inside UPDATE WITH CHECK.
CREATE OR REPLACE FUNCTION public.clinic_owner_immutable_fields_unchanged(
  target_clinic_id uuid,
  new_status text,
  new_verified boolean,
  new_owner_user_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT auth.uid() IS NOT NULL
    AND target_clinic_id IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.clinic c0
      WHERE c0.clinic_id = target_clinic_id
        AND c0.owner_user_id = auth.uid()
        AND c0.status::text IS NOT DISTINCT FROM new_status
        AND c0.verified IS NOT DISTINCT FROM new_verified
        AND c0.owner_user_id IS NOT DISTINCT FROM new_owner_user_id
    );
$$;

ALTER FUNCTION public.clinic_owner_immutable_fields_unchanged(uuid, text, boolean, uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.clinic_owner_immutable_fields_unchanged(uuid, text, boolean, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.clinic_owner_immutable_fields_unchanged(uuid, text, boolean, uuid) TO authenticated, service_role;

-- 1e. Immutable role/account_status check for safe authenticated profile UPSERTs.
--     Preserves existing doctor/clinic/admin profile upserts with unchanged
--     role and account_status without self-referencing public."user" inside
--     INSERT WITH CHECK.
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
        AND existing_u.role::text = new_role
        AND existing_u.account_status::text IS NOT DISTINCT FROM new_account_status
    );
$$;

ALTER FUNCTION public.user_role_and_status_unchanged(text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.user_role_and_status_unchanged(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.user_role_and_status_unchanged(text, text) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. Update `public."user"` INSERT Policy (Break user -> user Self-Recursion)
-- ----------------------------------------------------------------------------

DROP POLICY IF EXISTS user_insert_own ON public."user";
CREATE POLICY user_insert_own ON public."user"
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admin()
    OR (
      user_id = auth.uid()
      AND (
        -- Brand-new client insert may ONLY create an active patient row
        (
          lower(coalesce(role, 'patient')) = 'patient'
          AND lower(coalesce(account_status, 'active')) = 'active'
        )
        -- Allow UPSERT conflict path for existing doctor/clinic/admin ONLY with unchanged role & status
        OR public.user_role_and_status_unchanged(role::text, account_status::text)
      )
    )
  );

-- ----------------------------------------------------------------------------
-- 3. Update `public.clinic` & Directory Asset Policies
--    (Break clinic -> clinic_doctor & clinic -> clinic Recursion)
-- ----------------------------------------------------------------------------

DROP POLICY IF EXISTS clinic_public_directory_read ON public.clinic;
CREATE POLICY clinic_public_directory_read ON public.clinic
  FOR SELECT TO anon, authenticated
  USING (
    lower(coalesce(status, '')) IN ('approved', 'verified')
    OR owner_user_id = auth.uid()
    OR public.is_admin()
    OR public.is_affiliated_clinic_doctor(clinic.clinic_id)
  );

DROP POLICY IF EXISTS clinic_owner_or_admin_update ON public.clinic;
CREATE POLICY clinic_owner_or_admin_update ON public.clinic
  FOR UPDATE TO authenticated
  USING (owner_user_id = auth.uid() OR public.is_admin())
  WITH CHECK (
    public.is_admin()
    OR (
      owner_user_id = auth.uid()
      -- Non-admins cannot self-approve, toggle verified flag, or transfer clinic ownership
      AND public.clinic_owner_immutable_fields_unchanged(
        clinic.clinic_id,
        clinic.status::text,
        clinic.verified,
        clinic.owner_user_id
      )
    )
  );

DROP POLICY IF EXISTS clinic_hrs_public_read ON public.clinic_operating_hours;
CREATE POLICY clinic_hrs_public_read ON public.clinic_operating_hours
  FOR SELECT TO anon, authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.clinic c
      WHERE c.clinic_id = clinic_operating_hours.clinic_id
        AND (
          lower(coalesce(c.status, '')) IN ('approved', 'verified')
          OR c.owner_user_id = auth.uid()
          OR public.is_admin()
          OR public.is_affiliated_clinic_doctor(c.clinic_id)
        )
    )
  );

DROP POLICY IF EXISTS clinic_photo_public_read ON public.clinic_photo;
CREATE POLICY clinic_photo_public_read ON public.clinic_photo
  FOR SELECT TO anon, authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.clinic c
      WHERE c.clinic_id = clinic_photo.clinic_id
        AND (
          lower(coalesce(c.status, '')) IN ('approved', 'verified')
          OR c.owner_user_id = auth.uid()
          OR public.is_admin()
          OR public.is_affiliated_clinic_doctor(c.clinic_id)
        )
    )
  );

DROP POLICY IF EXISTS clinic_svc_public_read ON public.clinic_service_offered;
CREATE POLICY clinic_svc_public_read ON public.clinic_service_offered
  FOR SELECT TO anon, authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.clinic c
      WHERE c.clinic_id = clinic_service_offered.clinic_id
        AND (
          lower(coalesce(c.status, '')) IN ('approved', 'verified')
          OR c.owner_user_id = auth.uid()
          OR public.is_admin()
          OR public.is_affiliated_clinic_doctor(c.clinic_id)
        )
    )
  );

-- ----------------------------------------------------------------------------
-- 4. Update `public.clinic_doctor` Permissive SELECT Policies
--    (Break clinic_doctor -> clinic Recursion for Authenticated & Anon;
--     All Restrictive Tenant-Scoping & Write Policies Preserved Unchanged)
-- ----------------------------------------------------------------------------

DROP POLICY IF EXISTS clinic_doctor_authenticated_select ON public.clinic_doctor;
CREATE POLICY clinic_doctor_authenticated_select ON public.clinic_doctor
  FOR SELECT TO authenticated
  USING (
    public.is_admin()
    OR public.is_clinic_owner(clinic_id)
    OR user_id = auth.uid()
    OR (
      lower(coalesce(status, '')) = 'active'
      AND public.is_clinic_directory_approved(clinic_id)
    )
  );

DROP POLICY IF EXISTS clinic_doctor_public_approved_schedule_read ON public.clinic_doctor;
CREATE POLICY clinic_doctor_public_approved_schedule_read ON public.clinic_doctor
  FOR SELECT TO anon
  USING (
    lower(coalesce(status, 'active')) <> 'inactive'
    AND public.is_clinic_publicly_approved(clinic_id)
  );

COMMIT;
