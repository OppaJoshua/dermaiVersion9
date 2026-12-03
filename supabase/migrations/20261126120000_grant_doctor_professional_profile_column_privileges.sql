-- ============================================================================
-- Migration: 20261126120000_grant_doctor_professional_profile_column_privileges.sql
-- Description: Grants column-level SELECT and UPDATE on professional profile fields
--              (years_of_experience, subspecialty, affiliations, education, certifications)
--              to authenticated users, and SELECT to anon users.
-- Security:
--   - Does NOT grant table-wide UPDATE or SELECT.
--   - Preserves all existing RLS policies (clinic_doctor_authorized_update
--     restricts updates to own active affiliation where user_id = auth.uid()).
--   - Preserves all triggers and immutable/clinic-controlled columns.
-- ============================================================================

grant select, update (
  years_of_experience,
  subspecialty,
  affiliations,
  education,
  certifications
) on public.clinic_doctor to authenticated;

grant select (
  years_of_experience,
  subspecialty,
  affiliations,
  education,
  certifications
) on public.clinic_doctor to anon;
