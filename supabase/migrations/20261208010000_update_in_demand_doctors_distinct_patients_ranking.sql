-- ============================================================================
-- Migration: 20261208010000_update_in_demand_doctors_distinct_patients_ranking.sql
-- Description: Refine public.get_in_demand_doctor_ids() to require at least 3
--              distinct patients (COUNT(DISTINCT a.user_id) >= 3) on paid,
--              confirmed/completed, non-rejected appointments in the last 90 days,
--              and return qualifying doctor_ids in deterministic popularity order.
-- Security:
--   - Preserves RETURNS TABLE(doctor_id uuid) contract (no counts, no PII).
--   - Preserves SECURITY DEFINER with fixed search_path = public, pg_temp.
--   - Preserves REVOKE ALL FROM PUBLIC and GRANT EXECUTE to anon, authenticated,
--     service_role, and supabase_read_only_user (when role exists).
--   - Preserves existing index idx_patient_appointment_demand_metric.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_in_demand_doctor_ids()
RETURNS TABLE(doctor_id uuid)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT cd.doctor_id
  FROM public.clinic_doctor cd
  JOIN public.clinic c
    ON c.clinic_id = cd.clinic_id
  JOIN public.patient_appointment a
    ON a.assigned_doctor_id = cd.doctor_id
   AND a.clinic_id = cd.clinic_id
  WHERE cd.doctor_id IS NOT NULL
    AND lower(cd.status) = 'active'
    AND lower(c.status) = 'approved'
    AND a.user_id IS NOT NULL
    AND lower(a.payment_status) = 'paid'
    AND lower(a.status) IN ('confirmed', 'completed')
    AND (a.doctor_status IS NULL OR lower(a.doctor_status) <> 'rejected')
    AND coalesce(a.date, a.created_at) >= (now() - interval '90 days')
  GROUP BY cd.doctor_id
  HAVING count(DISTINCT a.user_id) >= 3
  ORDER BY
    count(DISTINCT a.user_id) DESC,
    count(DISTINCT a.appointment_id) DESC,
    cd.doctor_id ASC;
$$;

REVOKE ALL ON FUNCTION public.get_in_demand_doctor_ids() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_in_demand_doctor_ids() TO anon, authenticated, service_role;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supabase_read_only_user') THEN
    GRANT EXECUTE ON FUNCTION public.get_in_demand_doctor_ids() TO supabase_read_only_user;
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_patient_appointment_demand_metric
ON public.patient_appointment (assigned_doctor_id, clinic_id, payment_status, status, date);
