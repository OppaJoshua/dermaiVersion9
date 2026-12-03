-- ============================================================================
-- Migration: 20261127100000_get_in_demand_doctor_ids_rpc.sql
-- Description: Top / In-Demand Doctors aggregate RPC.
-- Security:
--   - SECURITY DEFINER with fixed search_path = public, pg_temp.
--   - Returns ONLY qualifying doctor_id values (no appointment counts, no patient PII).
--   - REVOKE ALL from PUBLIC; GRANT EXECUTE only to anon, authenticated, service_role.
--   - Criteria:
--       * Hardcoded minimum: COUNT(DISTINCT a.appointment_id) >= 3 (not caller-controlled)
--       * Explicit doctor status: lower(cd.status) = 'active' (no null fallback)
--       * Explicit clinic status: lower(c.status) = 'approved' (no null fallback)
--       * Explicit appointment payment: lower(a.payment_status) = 'paid'
--       * Explicit appointment status: lower(a.status) IN ('confirmed', 'completed')
--       * Rolling 90-day window: COALESCE(date, created_at) >= NOW() - INTERVAL '90 days'
-- ============================================================================

DROP FUNCTION IF EXISTS public.get_in_demand_doctor_ids(int);
DROP FUNCTION IF EXISTS public.get_in_demand_doctor_ids();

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
    AND lower(a.payment_status) = 'paid'
    AND lower(a.status) IN ('confirmed', 'completed')
    AND coalesce(a.date, a.created_at) >= (now() - interval '90 days')
  GROUP BY cd.doctor_id
  HAVING count(DISTINCT a.appointment_id) >= 3;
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
