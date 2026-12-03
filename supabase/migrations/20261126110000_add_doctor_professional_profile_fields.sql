-- ============================================================================
-- Migration: 20261126110000_add_doctor_professional_profile_fields.sql
-- Description: Adds professional credentials and background fields to clinic_doctor.
-- Safe & Non-breaking: All columns are nullable with default NULL.
-- ============================================================================

alter table public.clinic_doctor
  add column if not exists years_of_experience integer default null,
  add column if not exists subspecialty text default null,
  add column if not exists affiliations text default null,
  add column if not exists education text default null,
  add column if not exists certifications text default null;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conname = 'clinic_doctor_years_of_experience_check'
      and conrelid = 'public.clinic_doctor'::regclass
  ) then
    alter table public.clinic_doctor
      add constraint clinic_doctor_years_of_experience_check
      check (years_of_experience is null or (years_of_experience >= 0 and years_of_experience <= 75));
  end if;
end $$;

comment on column public.clinic_doctor.years_of_experience is 'Total years of active clinical practice in dermatology (0-75)';
comment on column public.clinic_doctor.subspecialty is 'Clinical subspecialties (e.g. Pediatric Dermatology, Dermatopathology, Mohs Surgery)';
comment on column public.clinic_doctor.affiliations is 'Professional medical societies and hospital affiliations';
comment on column public.clinic_doctor.education is 'Medical school, residency training, and academic background';
comment on column public.clinic_doctor.certifications is 'Board certifications, diplomates, and fellowships';
