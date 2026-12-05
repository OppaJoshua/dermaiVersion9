-- ============================================================================
-- DermAI Clean Database Rebuild — Step 04: Feature & Security Overlay Order
-- ============================================================================
-- After executing Steps 00-03, apply the following EXISTING reviewed migrations
-- from `supabase/migrations/` in THIS EXACT ORDER:
--
--   01. supabase/migrations/20261026_admin_skin_scan_distribution.sql
--   02. supabase/migrations/20261026_cebu_skin_condition_distribution.sql
--   03. supabase/migrations/20261102_clinic_events_admin_notification_trigger.sql
--   04. supabase/migrations/20261102_doctor_completed_review_notification_trigger.sql
--   05. supabase/migrations/20261114220000_restore_email_outbox_system.sql
--   06. supabase/migrations/20261115_phase_a_b_notification_persistence_idempotency.sql
--   07. supabase/migrations/20261121_doctor_self_duty_schedule_management.sql
--   08. supabase/migrations/20261125120000_notification_security_lockdown.sql
--   09. supabase/migrations/20261126110000_add_doctor_professional_profile_fields.sql
--   10. supabase/migrations/20261126120000_grant_doctor_professional_profile_column_privileges.sql
--   11. supabase/migrations/20261127100000_get_in_demand_doctor_ids_rpc.sql
--
-- IMPORTANT: DO NOT run `supabase/migrations/rollback_phase_a_b_safe.sql`.
-- Each migration is idempotent and applies the latest security-hardened RPCs:
--   - Analytics RPCs (admin & Cebu skin scan distributions)
--   - Admin clinic & doctor review notification triggers
--   - Atomic email outbox with claim_token fencing
--   - Notification persistence, idempotency & security lockdown
--   - Doctor self-service duty schedule management & guard triggers
--   - Feature 1: Doctor professional profile columns + column-level grants
--   - Feature 2: Zero-argument get_in_demand_doctor_ids() RPC
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Post-Overlay Security & View Normalization (fixes legacy patterns reintroduced
-- by existing reviewed migrations without altering historical migration files):
--   1. Re-enable security_invoker = true on public.ai_skin_analysis recreated by 20261026.
--   2. Append compatibility columns to public.profiles (preserving exact 9-column
--      prefix from 20261026_*) with security_invoker = true.
--   3. Restrict get_cebu_skin_condition_distribution / get_admin_skin_scan_distribution
--      to active platform admins / service_role (no anon bypass, no hardcoded email).
--   4. Pin SET search_path = public, pg_temp and remove hardcoded admin email
--      from the 3 SECURITY DEFINER notification triggers from 20261102_*.
-- ----------------------------------------------------------------------------
ALTER VIEW public.ai_skin_analysis SET (security_invoker = true);

CREATE OR REPLACE VIEW public.profiles
WITH (security_invoker = true) AS
SELECT
  user_id,
  full_name,
  email,
  role,
  district,
  district AS municipality,
  address,
  account_status,
  created_at,
  user_id AS patient_id,
  user_id AS id,
  split_part(trim(both FROM full_name), ' '::text, 1) AS first_name,
  NULLIF(
    trim(both FROM substr(trim(both FROM full_name), length(split_part(trim(both FROM full_name), ' '::text, 1)) + 1)),
    ''::text
  ) AS last_name,
  avatar_url,
  avatar_url AS profile_picture,
  phone,
  gender,
  birthdate
FROM public."user";

CREATE OR REPLACE FUNCTION public.get_cebu_skin_condition_distribution()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  result jsonb;
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' AND NOT public.is_admin() THEN
    RAISE EXCEPTION 'Active administrator access required'
      USING errcode = '42501';
  END IF;

  SELECT coalesce(jsonb_agg(to_jsonb(grouped)), '[]'::jsonb)
    INTO result
  FROM (
    SELECT
      patient.district,
      patient.address,
      condition.name AS condition,
      count(*)::int AS scan_count
    FROM public.ai_scan_result AS scan
    LEFT JOIN public."user" AS patient ON patient.user_id = scan.user_id
    LEFT JOIN public.skin_condition AS condition ON condition.condition_id = scan.condition_id
    GROUP BY patient.district, patient.address, condition.name
  ) AS grouped;

  RETURN result;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_admin_skin_scan_distribution()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  RETURN public.get_cebu_skin_condition_distribution();
END;
$$;

REVOKE ALL ON FUNCTION public.get_cebu_skin_condition_distribution() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cebu_skin_condition_distribution() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_admin_skin_scan_distribution() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_skin_scan_distribution() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.notify_admin_on_new_clinic_application()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin_record record;
  v_clinic_name text;
  v_body text;
  v_metadata jsonb;
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.status = NEW.status THEN
    RETURN NEW;
  END IF;

  IF NEW.status IS NOT NULL AND NEW.status NOT IN ('pending', 'submitted') THEN
    RETURN NEW;
  END IF;

  v_clinic_name := trim(coalesce(NEW.name, 'New Clinic'));
  IF lower(v_clinic_name) NOT ILIKE 'clinic %' THEN
    v_body := 'Clinic ' || v_clinic_name || ' has submitted a new application for platform approval.';
  ELSE
    v_body := v_clinic_name || ' has submitted a new application for platform approval.';
  END IF;

  v_metadata := jsonb_build_object(
    'clinic_id', NEW.clinic_id,
    'clinic_name', v_clinic_name,
    'category', 'clinic',
    'link', '/admin/clinic-management',
    'logo_url', NEW.logo_url,
    'priority', 'high'
  );

  FOR v_admin_record IN
    SELECT user_id FROM public."user"
    WHERE role = 'admin' AND lower(coalesce(account_status, 'active')) = 'active'
  LOOP
    INSERT INTO public.user_notification (
      user_id, type, subtype, title, body, message, metadata, is_read, created_at
    ) VALUES (
      v_admin_record.user_id, 'clinic', 'new_clinic_application',
      'New Clinic Application Submitted', v_body, v_body, v_metadata, false, now()
    );
  END LOOP;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.notify_admin_on_doctor_completed_review()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin_record record;
  v_doc_name text;
  v_patient_name text;
  v_body text;
  v_metadata jsonb;
BEGIN
  IF NEW.final_diagnosis IS NULL OR trim(NEW.final_diagnosis) = '' THEN
    RETURN NEW;
  END IF;

  v_doc_name := trim(coalesce(NEW.doctor_name, 'Doctor'));
  IF lower(v_doc_name) = 'doctor' THEN
    v_doc_name := 'Doctor';
  ELSIF NOT (v_doc_name ILIKE 'dr.%' OR v_doc_name ILIKE 'dr %') THEN
    v_doc_name := 'Dr. ' || v_doc_name;
  END IF;

  v_patient_name := coalesce(NEW.patient_name, 'Patient');
  v_body := v_doc_name || ' completed the review for ' || v_patient_name || '. Final Diagnosis: ' || NEW.final_diagnosis;

  v_metadata := jsonb_build_object(
    'appointment_id', NEW.appointment_id,
    'category', 'scan',
    'link', '/admin/doctor-ai-review',
    'doctor_name', v_doc_name,
    'patient_name', v_patient_name,
    'final_diagnosis', NEW.final_diagnosis,
    'ai_prediction', NEW.ai_prediction,
    'confidence', NEW.confidence,
    'priority', 'normal'
  );

  FOR v_admin_record IN
    SELECT user_id FROM public."user"
    WHERE role = 'admin' AND lower(coalesce(account_status, 'active')) = 'active'
  LOOP
    INSERT INTO public.user_notification (
      user_id, type, subtype, title, body, message, metadata, is_read, created_at
    ) VALUES (
      v_admin_record.user_id, 'scan', 'doctor_completed_review',
      'Doctor Completed Review', v_body, v_body, v_metadata, false, now()
    );
  END LOOP;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.notify_admin_on_patient_appointment_completed()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin_record record;
  v_doc_name text;
  v_patient_name text;
  v_diag text;
  v_body text;
  v_metadata jsonb;
BEGIN
  v_diag := coalesce(NEW.final_diagnosis, NEW.doctor_diagnosis);
  IF v_diag IS NULL AND NEW.doctor_note IS NOT NULL THEN
    v_diag := substring(NEW.doctor_note FROM 'Diagnosis:\s*([^|\n]+)');
    IF v_diag IS NULL THEN
      v_diag := NEW.doctor_note;
    END IF;
  END IF;

  IF NEW.status = 'completed' AND v_diag IS NOT NULL AND trim(v_diag) <> '' AND coalesce(NEW.doctor_status, '') <> 'pending-review' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.user_notification
      WHERE metadata->>'appointment_id' = NEW.appointment_id::text
        AND subtype = 'doctor_completed_review'
    ) THEN
      SELECT coalesce(doctor_name, 'Doctor') INTO v_doc_name
      FROM public.clinic_doctor
      WHERE doctor_id = NEW.assigned_doctor_id;

      v_doc_name := trim(coalesce(v_doc_name, 'Doctor'));
      IF lower(v_doc_name) = 'doctor' THEN
        v_doc_name := 'Doctor';
      ELSIF NOT (v_doc_name ILIKE 'dr.%' OR v_doc_name ILIKE 'dr %') THEN
        v_doc_name := 'Dr. ' || v_doc_name;
      END IF;

      v_patient_name := coalesce(NEW.patient_name, 'Patient');
      v_body := v_doc_name || ' completed the review for ' || v_patient_name || '. Final Diagnosis: ' || v_diag;

      v_metadata := jsonb_build_object(
        'appointment_id', NEW.appointment_id,
        'category', 'scan',
        'link', '/admin/doctor-ai-review',
        'doctor_name', v_doc_name,
        'patient_name', v_patient_name,
        'final_diagnosis', v_diag,
        'ai_prediction', NEW.ai_condition_name,
        'confidence', NEW.ai_confidence,
        'priority', 'normal'
      );

      FOR v_admin_record IN
        SELECT user_id FROM public."user"
        WHERE role = 'admin' AND lower(coalesce(account_status, 'active')) = 'active'
      LOOP
        INSERT INTO public.user_notification (
          user_id, type, subtype, title, body, message, metadata, is_read, created_at
        ) VALUES (
          v_admin_record.user_id, 'scan', 'doctor_completed_review',
          'Doctor Completed Review', v_body, v_body, v_metadata, false, now()
        );
      END LOOP;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- Also include process_simulated_appointment_payment (test-mode demo fallback)

create or replace function public.process_simulated_appointment_payment(
  p_appointment_id uuid,
  p_simulated_outcome varchar default 'success',
  p_simulated_method varchar default 'Simulated Card'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    raise exception 'ERR_FORBIDDEN: Simulated appointment payment is disabled in production.';
  end if;

  return jsonb_build_object(
    'success', false,
    'code', 'ERR_SIMULATION_DISABLED',
    'error', 'ERR_SIMULATION_DISABLED',
    'message', 'Simulated appointment payment is permanently disabled. Payments must be processed through PayMongo.'
  );
end;
$$;

REVOKE ALL ON FUNCTION public.process_simulated_appointment_payment(uuid, varchar, varchar) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.process_simulated_appointment_payment(uuid, varchar, varchar) TO authenticated, service_role;
