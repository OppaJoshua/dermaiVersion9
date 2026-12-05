-- ============================================================================
-- DermAI Presentation Recovery — Step 03b: Compatibility RLS Patch
-- Ensures authenticated patients, doctors, clinics, and admins can ALL log in
-- and use DermAI cleanly without hitting the F1/F4/F5 blockers found in review.
-- Executed AFTER Step 04 migrations (`20261121`, `20261125120000`, `20261126120000`)
-- and Step 06 RLS.
-- ============================================================================

-- 1. Fix F1: Add required PERMISSIVE policies for `authenticated` on `public.clinic_doctor`
--    (Pairs with `20261121` restrictive guards `clinic_doctor_authorized_insert/update/delete`
--     and `clinic_owner_roster_reads` / `doctor_own_affiliation_reads`.)
DROP POLICY IF EXISTS clinic_doctor_all ON public.clinic_doctor;
DROP POLICY IF EXISTS clinic_doctor_authenticated_select ON public.clinic_doctor;
DROP POLICY IF EXISTS clinic_doctor_authenticated_insert ON public.clinic_doctor;
DROP POLICY IF EXISTS clinic_doctor_authenticated_update ON public.clinic_doctor;
DROP POLICY IF EXISTS clinic_doctor_authenticated_delete ON public.clinic_doctor;

CREATE POLICY clinic_doctor_authenticated_select ON public.clinic_doctor
  FOR SELECT TO authenticated
  USING (
    public.is_admin()
    OR public.is_clinic_owner(clinic_id)
    OR user_id = auth.uid()
    OR (
      lower(coalesce(status, '')) = 'active'
      AND EXISTS (
        SELECT 1 FROM public.clinic c
        WHERE c.clinic_id = clinic_doctor.clinic_id
          AND lower(coalesce(c.status, '')) IN ('approved', 'verified')
      )
    )
  );

CREATE POLICY clinic_doctor_authenticated_insert ON public.clinic_doctor
  FOR INSERT TO authenticated
  WITH CHECK (public.is_clinic_owner(clinic_id) OR public.is_admin());

CREATE POLICY clinic_doctor_authenticated_update ON public.clinic_doctor
  FOR UPDATE TO authenticated
  USING (
    public.is_admin()
    OR public.is_clinic_owner(clinic_id)
    OR (user_id IS NOT NULL AND user_id = auth.uid() AND lower(coalesce(status, '')) = 'active')
  )
  WITH CHECK (
    public.is_admin()
    OR public.is_clinic_owner(clinic_id)
    OR (user_id IS NOT NULL AND user_id = auth.uid() AND lower(coalesce(status, '')) = 'active')
  );

CREATE POLICY clinic_doctor_authenticated_delete ON public.clinic_doctor
  FOR DELETE TO authenticated
  USING (public.is_clinic_owner(clinic_id) OR public.is_admin());

-- 2. Fix F4: Restore exact `20261125120000` notification lockdown column-level grants
REVOKE ALL ON TABLE public.user_notification FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.user_notification TO authenticated;
GRANT UPDATE (is_read, read_at, metadata, hidden_at) ON TABLE public.user_notification TO authenticated;
GRANT ALL ON TABLE public.user_notification TO service_role;

REVOKE ALL ON TABLE public.notifications FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.notifications TO service_role;

-- 3. Fix F2: Prevent brand-new non-patient INSERT into public."user" while allowing
--    existing doctor/clinic/admin UPSERT with unchanged role
DROP POLICY IF EXISTS user_insert_own ON public."user";
CREATE POLICY user_insert_own ON public."user"
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admin()
    OR (
      user_id = auth.uid()
      AND (
        (lower(coalesce(role, 'patient')) = 'patient'
         AND lower(coalesce(account_status, 'active')) = 'active')
        OR EXISTS (
          SELECT 1 FROM public."user" existing_u
          WHERE existing_u.user_id = auth.uid()
            AND existing_u.role = "user".role
            AND existing_u.account_status IS NOT DISTINCT FROM "user".account_status
        )
      )
    )
  );
