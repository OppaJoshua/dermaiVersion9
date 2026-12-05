-- ============================================================================
-- DermAI Clean Database Rebuild — Step 06: Hardened RLS Policies & Grants
-- ============================================================================
-- Security Architecture:
--   1. RLS enabled on ALL 41 `public` base tables.
--   2. ZERO unrestricted `USING (true)` / `WITH CHECK (true)` write policies
--      for `public`, `anon`, or `authenticated` on any table.
--   3. Permissive + Restrictive policy combinations explicitly verified:
--      - `clinic_doctor`: permissive + restrictive tenant-scoping + column-level
--        non-PII `anon` grants + Feature 1 column grants + schedule guard trigger.
--      - `patient_appointment`: permissive participant-scoped policies (replaces
--        legacy `appt_all_access USING (true)`) + restrictive doctor/delete guards.
--      - `user_notification`: preserves `20261125120000` security lockdown
--        (no direct client INSERT/DELETE; server-validated RPCs only).
--      - `system_audit_log`: NOT publicly readable or writable (admin SELECT only;
--        authenticated self-scoped append-only INSERT; no UPDATE/DELETE).
--      - `public."user"`: NOT readable by `anon` or unrelated patients; scoped to
--        self, admin, or clinical relationship (clinic/doctor for appointed patients).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Enable Row Level Security on ALL public base tables
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT tablename
    FROM pg_tables
    WHERE schemaname = 'public'
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', r.tablename);
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- 2. Reset Table-Level Grants to Least Privilege
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated;
GRANT ALL ON ALL TABLES IN SCHEMA public TO postgres, service_role;

-- Public directory & reference read grants for `anon` (strictly SELECT, non-PII)
GRANT SELECT ON
  public.skin_condition,
  public.skin_condition_care_tip,
  public.skin_condition_image,
  public.skin_condition_symptom,
  public.specializations,
  public.plan,
  public.plan_feature,
  public.clinic,
  public.clinic_photo,
  public.clinic_service_offered,
  public.clinic_operating_hours,
  public.clinic_condition_treated,
  public.doctor_specializations,
  public.system_setting,
  public.app_feature_flag,
  public.admin_broadcast
TO anon;

-- `clinic_doctor`: strict non-PII column-level SELECT for `anon` (excludes email, contact_number)
GRANT SELECT (
  doctor_id, clinic_id, doctor_name, prc_license, photo_url,
  duty_days, duty_start_time, duty_end_time, duty_schedule, status,
  years_of_experience, subspecialty, affiliations, education, certifications,
  created_at, updated_at
) ON TABLE public.clinic_doctor TO anon;

-- `authenticated` grants (every write is strictly gated by RLS + triggers)
GRANT SELECT, INSERT, UPDATE ON public."user" TO authenticated; -- DELETE revoked (cascade via auth.users only)
GRANT SELECT, INSERT, UPDATE, DELETE ON
  public.ai_scan_result,
  public.ai_skin_answer,
  public.patient_questionnaire,
  public.patient_appointment,
  public.clinic,
  public.clinic_photo,
  public.clinic_service_offered,
  public.clinic_operating_hours,
  public.clinic_condition_treated,
  public.clinic_patient_record,
  public.doctor_specializations,
  public.doctor_schedule_block,
  public.doctor_ai_review,
  public.user_saved_clinic,
  public.user_support_ticket,
  public.user_notification_settings,
  public.user_plan_subscription,
  public.admin_broadcast,
  public.admin_scan_review,
  public.admin_alert,
  public.system_setting,
  public.app_feature_flag,
  public.skin_condition,
  public.skin_condition_care_tip,
  public.skin_condition_image,
  public.skin_condition_symptom,
  public.specializations,
  public.plan,
  public.plan_feature
TO authenticated;

-- `clinic_doctor` for authenticated (preserving Feature 1 column privileges + authorized roster management)
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.clinic_doctor TO authenticated;
GRANT SELECT, UPDATE (
  years_of_experience,
  subspecialty,
  affiliations,
  education,
  certifications
) ON TABLE public.clinic_doctor TO authenticated;

-- `system_audit_log`: append-only INSERT + admin-only SELECT for authenticated; ZERO anon access; NO UPDATE/DELETE
GRANT SELECT, INSERT ON public.system_audit_log TO authenticated;

-- `user_payment`: SELECT for owner/clinic/admin; writes strictly via service_role / SECURITY DEFINER RPCs
GRANT SELECT ON public.user_payment TO authenticated;

-- `user_notification` & `notifications` view: preserves exact `20261125120000` security lockdown
-- (column-level UPDATE only on is_read, read_at, metadata, hidden_at; notifications view revoked from authenticated)
GRANT SELECT ON TABLE public.user_notification TO authenticated;
GRANT UPDATE (is_read, read_at, metadata, hidden_at) ON TABLE public.user_notification TO authenticated;
REVOKE ALL ON TABLE public.notifications FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.notifications TO service_role;
GRANT SELECT ON public.ai_skin_analysis, public.patients, public.profiles TO authenticated;

-- Internal operational tables: ZERO client writes; read-only where explicitly authorized via admin/participant RLS
GRANT SELECT ON public.paymongo_webhook_event TO authenticated;       -- admin-only RLS
GRANT SELECT ON public.appointment_queue_transition TO authenticated; -- participant-only RLS
-- email_outbox, checkout_attempt_log, payment_intent_orphan, subscription_expiry_delivery, subscription_expiry_reminder:
-- intentionally have NO grants for anon or authenticated (service_role / postgres / SECURITY DEFINER RPCs only).

-- ============================================================================
-- 2b. Recursion-Safe RLS Helper Functions (SECURITY DEFINER, Fixed search_path)
-- ============================================================================
-- Breaks mutual RLS recursion (clinic <-> clinic_doctor) and self-referencing
-- WITH CHECK recursion (public.clinic UPDATE, public."user" INSERT/UPSERT)
-- while keeping strict least-privilege EXECUTE grants and preserving exact
-- role authorization semantics.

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

-- ============================================================================
-- 3. Identity & User Profiles (`public."user"`)
-- ============================================================================
DROP POLICY IF EXISTS user_read_all ON public."user";
DROP POLICY IF EXISTS user_select_authorized ON public."user";
CREATE POLICY user_select_authorized ON public."user"
  FOR SELECT TO authenticated
  USING (
    user_id = auth.uid()
    OR public.is_admin()
    -- Clinic owners can view their affiliated doctors
    OR EXISTS (
      SELECT 1
      FROM public.clinic_doctor cd
      JOIN public.clinic c ON c.clinic_id = cd.clinic_id
      WHERE cd.user_id = "user".user_id
        AND c.owner_user_id = auth.uid()
    )
    -- Clinic owners & active doctors can view patients who have an appointment at their clinic
    OR EXISTS (
      SELECT 1
      FROM public.patient_appointment pa
      WHERE pa.user_id = "user".user_id
        AND (
          public.is_clinic_owner(pa.clinic_id)
          OR EXISTS (
            SELECT 1 FROM public.clinic_doctor cd
            WHERE cd.user_id = auth.uid()
              AND lower(coalesce(cd.status, '')) = 'active'
              AND cd.clinic_id = pa.clinic_id
          )
        )
    )
    -- Clinic owners & active doctors can view patients in their clinic_patient_record
    OR EXISTS (
      SELECT 1
      FROM public.clinic_patient_record cpr
      WHERE cpr.patient_user_id = "user".user_id
        AND (public.is_clinic_owner(cpr.clinic_id) OR public.is_clinic_doctor(cpr.clinic_id))
    )
  );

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

-- ============================================================================
-- 4. Clinics & Directory Assets (`clinic`, `clinic_operating_hours`,
--    `clinic_photo`, `clinic_service_offered`, `clinic_condition_treated`)
-- ============================================================================
DROP POLICY IF EXISTS clinic_all_access ON public.clinic;
DROP POLICY IF EXISTS clinic_public_directory_read ON public.clinic;
DROP POLICY IF EXISTS clinic_owner_insert ON public.clinic;
DROP POLICY IF EXISTS clinic_owner_or_admin_update ON public.clinic;
DROP POLICY IF EXISTS clinic_admin_delete ON public.clinic;

CREATE POLICY clinic_public_directory_read ON public.clinic
  FOR SELECT TO anon, authenticated
  USING (
    lower(coalesce(status, '')) IN ('approved', 'verified')
    OR owner_user_id = auth.uid()
    OR public.is_admin()
    OR public.is_affiliated_clinic_doctor(clinic.clinic_id)
  );

CREATE POLICY clinic_owner_insert ON public.clinic
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admin()
    OR (
      owner_user_id = auth.uid()
      AND lower(coalesce(status, 'pending')) = 'pending'
    )
  );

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

CREATE POLICY clinic_admin_delete ON public.clinic
  FOR DELETE TO authenticated
  USING (public.is_admin());

-- `clinic_operating_hours`
DROP POLICY IF EXISTS clinic_hrs_all ON public.clinic_operating_hours;
DROP POLICY IF EXISTS clinic_hrs_public_read ON public.clinic_operating_hours;
DROP POLICY IF EXISTS clinic_hrs_owner_write ON public.clinic_operating_hours;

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

CREATE POLICY clinic_hrs_owner_write ON public.clinic_operating_hours
  FOR ALL TO authenticated
  USING (public.is_clinic_owner(clinic_id) OR public.is_admin())
  WITH CHECK (public.is_clinic_owner(clinic_id) OR public.is_admin());

-- `clinic_photo`
DROP POLICY IF EXISTS clinic_photo_all ON public.clinic_photo;
DROP POLICY IF EXISTS clinic_photo_public_read ON public.clinic_photo;
DROP POLICY IF EXISTS clinic_photo_owner_write ON public.clinic_photo;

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

CREATE POLICY clinic_photo_owner_write ON public.clinic_photo
  FOR ALL TO authenticated
  USING (public.is_clinic_owner(clinic_id) OR public.is_admin())
  WITH CHECK (public.is_clinic_owner(clinic_id) OR public.is_admin());

-- `clinic_service_offered`
DROP POLICY IF EXISTS clinic_svc_all ON public.clinic_service_offered;
DROP POLICY IF EXISTS clinic_svc_public_read ON public.clinic_service_offered;
DROP POLICY IF EXISTS clinic_svc_owner_write ON public.clinic_service_offered;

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

CREATE POLICY clinic_svc_owner_write ON public.clinic_service_offered
  FOR ALL TO authenticated
  USING (public.is_clinic_owner(clinic_id) OR public.is_admin())
  WITH CHECK (public.is_clinic_owner(clinic_id) OR public.is_admin());

-- `clinic_condition_treated`
DROP POLICY IF EXISTS cond_treated_public_read ON public.clinic_condition_treated;
DROP POLICY IF EXISTS cond_treated_owner_all ON public.clinic_condition_treated;

CREATE POLICY cond_treated_public_read ON public.clinic_condition_treated
  FOR SELECT TO anon, authenticated
  USING (true);

CREATE POLICY cond_treated_owner_all ON public.clinic_condition_treated
  FOR ALL TO authenticated
  USING (public.is_clinic_owner(clinic_id) OR public.is_admin())
  WITH CHECK (public.is_clinic_owner(clinic_id) OR public.is_admin());

-- ============================================================================
-- 5. Doctors, Specializations & Schedules (`clinic_doctor`,
--    `doctor_specializations`, `specializations`, `doctor_schedule_block`)
-- ============================================================================
-- Remove legacy permissive catch-all on clinic_doctor and define explicit
-- PERMISSIVE policies for `authenticated` to pair with Step 04 (`20261121`)
-- restrictive policies (`clinic_doctor_authorized_insert/update/delete`,
-- `clinic_owner_roster_reads`, `doctor_own_affiliation_reads`) and the
-- Step 05 `trg_protect_clinic_doctor_columns` guard trigger.
DROP POLICY IF EXISTS clinic_doctor_all ON public.clinic_doctor;
DROP POLICY IF EXISTS clinic_doctor_authenticated_select ON public.clinic_doctor;
DROP POLICY IF EXISTS clinic_doctor_public_approved_schedule_read ON public.clinic_doctor;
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
      AND public.is_clinic_directory_approved(clinic_id)
    )
  );

-- Override Step 04 (20261121) anon schedule-read policy with recursion-safe helper
CREATE POLICY clinic_doctor_public_approved_schedule_read ON public.clinic_doctor
  FOR SELECT TO anon
  USING (
    lower(coalesce(status, 'active')) <> 'inactive'
    AND public.is_clinic_publicly_approved(clinic_id)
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

-- Restrictive tenant-scoping read guards (parity with 20261022130000 & 20261022140000)
DROP POLICY IF EXISTS clinic_owner_roster_reads ON public.clinic_doctor;
CREATE POLICY clinic_owner_roster_reads ON public.clinic_doctor
  AS RESTRICTIVE FOR SELECT TO public
  USING (
    public.current_role_name() IS DISTINCT FROM 'clinic'
    OR public.is_clinic_owner(clinic_id)
  );

DROP POLICY IF EXISTS doctor_own_affiliation_reads ON public.clinic_doctor;
CREATE POLICY doctor_own_affiliation_reads ON public.clinic_doctor
  AS RESTRICTIVE FOR SELECT TO public
  USING (
    public.current_role_name() IS DISTINCT FROM 'doctor'
    OR user_id = auth.uid()
  );

-- `doctor_specializations`
DROP POLICY IF EXISTS doc_spec_public_read ON public.doctor_specializations;
DROP POLICY IF EXISTS doc_spec_write ON public.doctor_specializations;
DROP POLICY IF EXISTS doc_spec_authorized_write ON public.doctor_specializations;

CREATE POLICY doc_spec_public_read ON public.doctor_specializations
  FOR SELECT TO anon, authenticated
  USING (true);

CREATE POLICY doc_spec_authorized_write ON public.doctor_specializations
  FOR ALL TO authenticated
  USING (
    public.is_admin()
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_specializations.doctor_id
        AND public.is_clinic_owner(cd.clinic_id)
    )
  )
  WITH CHECK (
    public.is_admin()
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_specializations.doctor_id
        AND public.is_clinic_owner(cd.clinic_id)
    )
  );

-- `specializations` (admin-only writes; fixing legacy permissive spec_admin_write)
DROP POLICY IF EXISTS spec_public_read ON public.specializations;
DROP POLICY IF EXISTS spec_admin_write ON public.specializations;

CREATE POLICY spec_public_read ON public.specializations
  FOR SELECT TO anon, authenticated
  USING (true);

CREATE POLICY spec_admin_write ON public.specializations
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- `doctor_schedule_block`
DROP POLICY IF EXISTS doctor_schedule_block_select ON public.doctor_schedule_block;
DROP POLICY IF EXISTS doctor_schedule_block_write ON public.doctor_schedule_block;

CREATE POLICY doctor_schedule_block_select ON public.doctor_schedule_block
  FOR SELECT TO authenticated
  USING (
    public.is_admin()
    OR public.is_clinic_owner(clinic_id)
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_schedule_block.doctor_id
        AND cd.user_id = auth.uid()
    )
  );

CREATE POLICY doctor_schedule_block_write ON public.doctor_schedule_block
  FOR ALL TO authenticated
  USING (
    public.is_admin()
    OR public.is_clinic_owner(clinic_id)
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_schedule_block.doctor_id
        AND cd.user_id = auth.uid()
        AND lower(coalesce(cd.status, '')) = 'active'
    )
  )
  WITH CHECK (
    public.is_admin()
    OR public.is_clinic_owner(clinic_id)
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_schedule_block.doctor_id
        AND cd.user_id = auth.uid()
        AND lower(coalesce(cd.status, '')) = 'active'
    )
  );

-- ============================================================================
-- 6. Appointments & Queue Transitions (`patient_appointment`,
--    `appointment_queue_transition`)
-- ============================================================================
-- Remove legacy permissive `appt_all_access USING (true)` and replace with explicit
-- participant-scoped permissive policies + restrictive defense-in-depth guards.
DROP POLICY IF EXISTS appt_all_access ON public.patient_appointment;
DROP POLICY IF EXISTS appointment_participant_read ON public.patient_appointment;
DROP POLICY IF EXISTS appointment_participant_read_scope ON public.patient_appointment;
DROP POLICY IF EXISTS appointment_participant_insert_scope ON public.patient_appointment;
DROP POLICY IF EXISTS appointment_participant_update_scope ON public.patient_appointment;
DROP POLICY IF EXISTS appointment_participant_delete_scope ON public.patient_appointment;
DROP POLICY IF EXISTS doctor_appointment_read_scope ON public.patient_appointment;
DROP POLICY IF EXISTS appt_participant_select ON public.patient_appointment;
DROP POLICY IF EXISTS appt_participant_insert ON public.patient_appointment;
DROP POLICY IF EXISTS appt_participant_update ON public.patient_appointment;
DROP POLICY IF EXISTS appt_participant_delete ON public.patient_appointment;

CREATE POLICY appt_participant_select ON public.patient_appointment
  FOR SELECT TO authenticated
  USING (
    auth.uid() IS NOT NULL
    AND (
      user_id = auth.uid()
      OR public.is_admin()
      OR public.is_clinic_owner(clinic_id)
      OR EXISTS (
        SELECT 1 FROM public.clinic_doctor cd
        WHERE cd.user_id = auth.uid()
          AND lower(coalesce(cd.status, '')) = 'active'
          AND cd.clinic_id = patient_appointment.clinic_id
          AND (
            patient_appointment.assigned_doctor_id IS NULL
            OR patient_appointment.assigned_doctor_id = cd.doctor_id
            OR patient_appointment.assigned_doctor_id = auth.uid()
          )
      )
    )
  );

CREATE POLICY appt_participant_insert ON public.patient_appointment
  FOR INSERT TO authenticated
  WITH CHECK (
    auth.uid() IS NOT NULL
    AND (
      user_id = auth.uid()
      OR public.is_admin()
      OR public.is_clinic_owner(clinic_id)
    )
  );

CREATE POLICY appt_participant_update ON public.patient_appointment
  FOR UPDATE TO authenticated
  USING (
    auth.uid() IS NOT NULL
    AND (
      user_id = auth.uid()
      OR public.is_admin()
      OR public.is_clinic_owner(clinic_id)
      OR EXISTS (
        SELECT 1 FROM public.clinic_doctor cd
        WHERE cd.user_id = auth.uid()
          AND lower(coalesce(cd.status, '')) = 'active'
          AND cd.clinic_id = patient_appointment.clinic_id
          AND (
            patient_appointment.assigned_doctor_id IS NULL
            OR patient_appointment.assigned_doctor_id = cd.doctor_id
            OR patient_appointment.assigned_doctor_id = auth.uid()
          )
      )
    )
  )
  WITH CHECK (
    auth.uid() IS NOT NULL
    AND (
      user_id = auth.uid()
      OR public.is_admin()
      OR public.is_clinic_owner(clinic_id)
      OR EXISTS (
        SELECT 1 FROM public.clinic_doctor cd
        WHERE cd.user_id = auth.uid()
          AND lower(coalesce(cd.status, '')) = 'active'
          AND cd.clinic_id = patient_appointment.clinic_id
          AND (
            patient_appointment.assigned_doctor_id IS NULL
            OR patient_appointment.assigned_doctor_id = cd.doctor_id
            OR patient_appointment.assigned_doctor_id = auth.uid()
          )
      )
    )
  );

CREATE POLICY appt_participant_delete ON public.patient_appointment
  FOR DELETE TO authenticated
  USING (
    payment_status IS NULL
    AND auth.uid() IS NOT NULL
    AND (
      user_id = auth.uid()
      OR public.is_admin()
      OR public.is_clinic_owner(clinic_id)
    )
  );

-- Restrictive defense-in-depth guards (ANDed with permissive policies above)
CREATE POLICY doctor_appointment_read_scope ON public.patient_appointment
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    auth.uid() IS NOT NULL
    AND (
      public.current_role_name()::text IS DISTINCT FROM 'doctor'
      OR EXISTS (
        SELECT 1 FROM public.clinic_doctor cd
        WHERE cd.user_id = auth.uid()
          AND lower(coalesce(cd.status, '')) = 'active'
          AND cd.clinic_id = patient_appointment.clinic_id
          AND (
            patient_appointment.assigned_doctor_id IS NULL
            OR patient_appointment.assigned_doctor_id = cd.doctor_id
            OR patient_appointment.assigned_doctor_id = auth.uid()
          )
      )
    )
  );

CREATE POLICY appointment_participant_delete_scope ON public.patient_appointment
  AS RESTRICTIVE FOR DELETE TO authenticated
  USING (payment_status IS NULL);

-- `appointment_queue_transition`
DROP POLICY IF EXISTS appt_queue_transition_participant_read ON public.appointment_queue_transition;
CREATE POLICY appt_queue_transition_participant_read ON public.appointment_queue_transition
  FOR SELECT TO authenticated
  USING (
    public.is_admin()
    OR EXISTS (
      SELECT 1 FROM public.patient_appointment pa
      WHERE pa.appointment_id = appointment_queue_transition.appointment_id
        AND (
          pa.user_id = auth.uid()
          OR public.is_clinic_owner(pa.clinic_id)
          OR EXISTS (
            SELECT 1 FROM public.clinic_doctor cd
            WHERE cd.user_id = auth.uid()
              AND cd.clinic_id = pa.clinic_id
              AND lower(coalesce(cd.status, '')) = 'active'
          )
        )
    )
  );

-- ============================================================================
-- 7. Audit Log (`system_audit_log` — NOT publicly readable or writable)
-- ============================================================================
DROP POLICY IF EXISTS audit_admin_read ON public.system_audit_log;
DROP POLICY IF EXISTS audit_insert_all ON public.system_audit_log;
DROP POLICY IF EXISTS audit_authenticated_insert ON public.system_audit_log;

CREATE POLICY audit_admin_read ON public.system_audit_log
  FOR SELECT TO authenticated
  USING (public.is_admin());

CREATE POLICY audit_authenticated_insert ON public.system_audit_log
  FOR INSERT TO authenticated
  WITH CHECK (
    auth.uid() IS NOT NULL
    AND (user_id = auth.uid() OR public.is_admin())
  );

-- ============================================================================
-- 8. AI Scans, Questionnaires, Reviews & Patient Records
-- ============================================================================
-- `ai_scan_result`
DROP POLICY IF EXISTS scan_owner_read ON public.ai_scan_result;
DROP POLICY IF EXISTS scan_owner_insert ON public.ai_scan_result;
DROP POLICY IF EXISTS scan_owner_update ON public.ai_scan_result;
DROP POLICY IF EXISTS scan_owner_delete ON public.ai_scan_result;
DROP POLICY IF EXISTS scan_admin_update ON public.ai_scan_result;

CREATE POLICY scan_owner_read ON public.ai_scan_result
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());

CREATE POLICY scan_owner_insert ON public.ai_scan_result
  FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid());

CREATE POLICY scan_owner_update ON public.ai_scan_result
  FOR UPDATE TO authenticated
  USING (user_id = auth.uid() OR public.is_admin())
  WITH CHECK (user_id = auth.uid() OR public.is_admin());

CREATE POLICY scan_owner_delete ON public.ai_scan_result
  FOR DELETE TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());

-- `ai_skin_answer`
DROP POLICY IF EXISTS answer_admin_all ON public.ai_skin_answer;
DROP POLICY IF EXISTS answer_owner_insert ON public.ai_skin_answer;
DROP POLICY IF EXISTS answer_owner_read ON public.ai_skin_answer;

CREATE POLICY answer_admin_all ON public.ai_skin_answer
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

CREATE POLICY answer_owner_read ON public.ai_skin_answer
  FOR SELECT TO authenticated
  USING (
    public.is_admin()
    OR EXISTS (
      SELECT 1 FROM public.ai_scan_result s
      WHERE s.analysis_id = ai_skin_answer.analysis_id AND s.user_id = auth.uid()
    )
  );

CREATE POLICY answer_owner_insert ON public.ai_skin_answer
  FOR INSERT TO authenticated
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.ai_scan_result s
      WHERE s.analysis_id = ai_skin_answer.analysis_id AND s.user_id = auth.uid()
    )
  );

-- `patient_questionnaire`
DROP POLICY IF EXISTS questionnaire_owner_read ON public.patient_questionnaire;
DROP POLICY IF EXISTS questionnaire_owner_insert ON public.patient_questionnaire;
DROP POLICY IF EXISTS questionnaire_owner_delete ON public.patient_questionnaire;
DROP POLICY IF EXISTS questionnaire_admin_all ON public.patient_questionnaire;

CREATE POLICY questionnaire_owner_read ON public.patient_questionnaire
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());

CREATE POLICY questionnaire_owner_insert ON public.patient_questionnaire
  FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid());

CREATE POLICY questionnaire_owner_delete ON public.patient_questionnaire
  FOR DELETE TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());

CREATE POLICY questionnaire_admin_all ON public.patient_questionnaire
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- `admin_scan_review`
DROP POLICY IF EXISTS scan_review_admin_only ON public.admin_scan_review;
CREATE POLICY scan_review_admin_only ON public.admin_scan_review
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- `doctor_ai_review`
DROP POLICY IF EXISTS "Admins can read doctor_ai_review" ON public.doctor_ai_review;
DROP POLICY IF EXISTS "Authenticated users can upsert doctor_ai_review" ON public.doctor_ai_review;
DROP POLICY IF EXISTS doctor_ai_review_select ON public.doctor_ai_review;
DROP POLICY IF EXISTS doctor_ai_review_doctor_or_admin_write ON public.doctor_ai_review;

CREATE POLICY doctor_ai_review_select ON public.doctor_ai_review
  FOR SELECT TO authenticated
  USING (
    public.is_admin()
    OR patient_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_ai_review.doctor_id
        AND cd.user_id = auth.uid()
    )
  );

CREATE POLICY doctor_ai_review_doctor_or_admin_write ON public.doctor_ai_review
  FOR ALL TO authenticated
  USING (
    public.is_admin()
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_ai_review.doctor_id
        AND cd.user_id = auth.uid()
        AND lower(coalesce(cd.status, '')) = 'active'
    )
  )
  WITH CHECK (
    public.is_admin()
    OR EXISTS (
      SELECT 1 FROM public.clinic_doctor cd
      WHERE cd.doctor_id = doctor_ai_review.doctor_id
        AND cd.user_id = auth.uid()
        AND lower(coalesce(cd.status, '')) = 'active'
    )
  );

-- `clinic_patient_record`
DROP POLICY IF EXISTS pt_rec_clinic_manage ON public.clinic_patient_record;
DROP POLICY IF EXISTS pt_rec_patient_read ON public.clinic_patient_record;

CREATE POLICY pt_rec_clinic_manage ON public.clinic_patient_record
  FOR ALL TO authenticated
  USING (public.is_clinic_owner(clinic_id) OR public.is_clinic_doctor(clinic_id) OR public.is_admin())
  WITH CHECK (public.is_clinic_owner(clinic_id) OR public.is_clinic_doctor(clinic_id) OR public.is_admin());

CREATE POLICY pt_rec_patient_read ON public.clinic_patient_record
  FOR SELECT TO authenticated
  USING (patient_user_id = auth.uid());

-- ============================================================================
-- 9. Payments, Subscriptions, Saved Clinics, Tickets & Settings
-- ============================================================================
-- `user_payment`
DROP POLICY IF EXISTS pay_admin_all ON public.user_payment;
DROP POLICY IF EXISTS pay_owner_read ON public.user_payment;
DROP POLICY IF EXISTS appointment_ledger_owner_read ON public.user_payment;
DROP POLICY IF EXISTS appointment_ledger_read_scope ON public.user_payment;

CREATE POLICY pay_admin_all ON public.user_payment
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

CREATE POLICY appointment_ledger_owner_read ON public.user_payment
  FOR SELECT TO authenticated
  USING (
    user_id = auth.uid()
    OR public.is_admin()
    OR public.is_clinic_owner(clinic_id)
  );

CREATE POLICY appointment_ledger_read_scope ON public.user_payment
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    appointment_id IS NULL
    OR (
      auth.uid() IS NOT NULL
      AND (
        user_id = auth.uid()
        OR public.is_admin()
        OR public.is_clinic_owner(clinic_id)
      )
    )
  );

-- `user_plan_subscription` (F9: paid upgrades strictly via service_role / admin;
-- client UPDATE restricted by `trg_protect_user_plan_subscription` to cancel/resume/expiry only)
DROP POLICY IF EXISTS sub_admin_all ON public.user_plan_subscription;
DROP POLICY IF EXISTS sub_admin_insert ON public.user_plan_subscription;
DROP POLICY IF EXISTS sub_owner_cancel ON public.user_plan_subscription;
DROP POLICY IF EXISTS sub_owner_insert ON public.user_plan_subscription;
DROP POLICY IF EXISTS sub_owner_read ON public.user_plan_subscription;

CREATE POLICY sub_owner_read ON public.user_plan_subscription
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());

CREATE POLICY sub_admin_insert ON public.user_plan_subscription
  FOR INSERT TO authenticated
  WITH CHECK (public.is_admin());

CREATE POLICY sub_owner_cancel ON public.user_plan_subscription
  FOR UPDATE TO authenticated
  USING (user_id = auth.uid() OR public.is_admin())
  WITH CHECK ((user_id = auth.uid() AND status::text IN ('active', 'expired')) OR public.is_admin());

CREATE POLICY sub_admin_all ON public.user_plan_subscription
  FOR DELETE TO authenticated
  USING (public.is_admin());

-- `user_saved_clinic`
DROP POLICY IF EXISTS saved_clinic_owner ON public.user_saved_clinic;
CREATE POLICY saved_clinic_owner ON public.user_saved_clinic
  FOR ALL TO authenticated
  USING (user_id = auth.uid() OR public.is_admin())
  WITH CHECK (user_id = auth.uid() OR public.is_admin());

-- `user_notification_settings`
DROP POLICY IF EXISTS notif_settings_owner ON public.user_notification_settings;
CREATE POLICY notif_settings_owner ON public.user_notification_settings
  FOR ALL TO authenticated
  USING (user_id = auth.uid() OR public.is_admin())
  WITH CHECK (user_id = auth.uid() OR public.is_admin());

-- `user_support_ticket`
DROP POLICY IF EXISTS ticket_select_own_or_admin ON public.user_support_ticket;
DROP POLICY IF EXISTS ticket_insert_own ON public.user_support_ticket;
DROP POLICY IF EXISTS ticket_update_admin ON public.user_support_ticket;
DROP POLICY IF EXISTS ticket_delete_admin ON public.user_support_ticket;

CREATE POLICY ticket_select_own_or_admin ON public.user_support_ticket
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());

CREATE POLICY ticket_insert_own ON public.user_support_ticket
  FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid());

CREATE POLICY ticket_update_admin ON public.user_support_ticket
  FOR UPDATE TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

CREATE POLICY ticket_delete_admin ON public.user_support_ticket
  FOR DELETE TO authenticated
  USING (public.is_admin());

-- ============================================================================
-- 10. Reference / Config / Broadcasts & Service-Role Operational Tables
-- ============================================================================
-- `plan` & `plan_feature`
DROP POLICY IF EXISTS plan_public_read ON public.plan;
DROP POLICY IF EXISTS plan_admin_all ON public.plan;
CREATE POLICY plan_public_read ON public.plan FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY plan_admin_all ON public.plan FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS plan_feat_public_read ON public.plan_feature;
DROP POLICY IF EXISTS plan_feat_admin_all ON public.plan_feature;
CREATE POLICY plan_feat_public_read ON public.plan_feature FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY plan_feat_admin_all ON public.plan_feature FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

-- `skin_condition*`
DROP POLICY IF EXISTS skin_cond_public_read ON public.skin_condition;
DROP POLICY IF EXISTS skin_cond_admin_write ON public.skin_condition;
CREATE POLICY skin_cond_public_read ON public.skin_condition FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY skin_cond_admin_write ON public.skin_condition FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS skin_tip_public_read ON public.skin_condition_care_tip;
DROP POLICY IF EXISTS skin_tip_admin_write ON public.skin_condition_care_tip;
CREATE POLICY skin_tip_public_read ON public.skin_condition_care_tip FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY skin_tip_admin_write ON public.skin_condition_care_tip FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS skin_img_public_read ON public.skin_condition_image;
DROP POLICY IF EXISTS skin_img_admin_write ON public.skin_condition_image;
CREATE POLICY skin_img_public_read ON public.skin_condition_image FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY skin_img_admin_write ON public.skin_condition_image FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS skin_sym_public_read ON public.skin_condition_symptom;
DROP POLICY IF EXISTS skin_sym_admin_write ON public.skin_condition_symptom;
CREATE POLICY skin_sym_public_read ON public.skin_condition_symptom FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY skin_sym_admin_write ON public.skin_condition_symptom FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

-- `system_setting`, `app_feature_flag`, `admin_broadcast`, `admin_alert`
DROP POLICY IF EXISTS "Anyone can read system settings" ON public.system_setting;
DROP POLICY IF EXISTS "Authenticated users can update system settings" ON public.system_setting;
DROP POLICY IF EXISTS "Admins can manage system settings" ON public.system_setting;
CREATE POLICY "Anyone can read system settings" ON public.system_setting FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY "Admins can manage system settings" ON public.system_setting FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS feature_flag_read ON public.app_feature_flag;
DROP POLICY IF EXISTS feature_flag_admin_manage ON public.app_feature_flag;
CREATE POLICY feature_flag_read ON public.app_feature_flag FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY feature_flag_admin_manage ON public.app_feature_flag FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS broadcast_public_read ON public.admin_broadcast;
DROP POLICY IF EXISTS broadcast_admin_all ON public.admin_broadcast;
CREATE POLICY broadcast_public_read ON public.admin_broadcast FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY broadcast_admin_all ON public.admin_broadcast FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS alert_admin_all ON public.admin_alert;
CREATE POLICY alert_admin_all ON public.admin_alert FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

-- Internal service-role / admin-only operational tables
DROP POLICY IF EXISTS "Service role has full access to email outbox" ON public.email_outbox;
CREATE POLICY "Service role has full access to email outbox" ON public.email_outbox
  FOR ALL TO service_role USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS checkout_attempt_log_service_role_select ON public.checkout_attempt_log;
DROP POLICY IF EXISTS checkout_attempt_log_service_role_insert ON public.checkout_attempt_log;
CREATE POLICY checkout_attempt_log_service_role_select ON public.checkout_attempt_log FOR SELECT TO service_role USING (true);
CREATE POLICY checkout_attempt_log_service_role_insert ON public.checkout_attempt_log FOR INSERT TO service_role WITH CHECK (true);

DROP POLICY IF EXISTS payment_intent_orphan_service_role_all ON public.payment_intent_orphan;
CREATE POLICY payment_intent_orphan_service_role_all ON public.payment_intent_orphan FOR ALL TO service_role USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS "Admins can view webhook logs" ON public.paymongo_webhook_event;
CREATE POLICY "Admins can view webhook logs" ON public.paymongo_webhook_event FOR SELECT TO authenticated USING (public.is_admin());

DROP POLICY IF EXISTS sub_expiry_delivery_service_role_all ON public.subscription_expiry_delivery;
CREATE POLICY sub_expiry_delivery_service_role_all ON public.subscription_expiry_delivery FOR ALL TO service_role USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS sub_expiry_reminder_service_role_all ON public.subscription_expiry_reminder;
CREATE POLICY sub_expiry_reminder_service_role_all ON public.subscription_expiry_reminder FOR ALL TO service_role USING (true) WITH CHECK (true);
