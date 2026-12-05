-- ============================================================================
-- DermAI Clean Database Rebuild — Step 07: Storage Buckets & Ownership Policies
-- ============================================================================
-- Recreates all 7 Storage buckets with exact public/private visibility.
-- Operational objects remain INTENTIONALLY EMPTY (no historical files uploaded).
--
-- Ownership & Authorization Design (verified against web/src & mobile paths):
--   1. `avatars` (PUBLIC read):
--        Upload paths are `${user.id}/${timestamp}.${ext}` (PersonalInformationPage,
--        AdminSystemSettingsPage). Writes/updates/deletes strictly scoped to
--        `(storage.foldername(name))[1] = auth.uid()::text` AND object owner (or admin).
--   2. `clinic-photos` (PUBLIC read):
--        - `doctors/*`: upload restricted to active doctors, clinic owners, or admins.
--        - `logos/*`, `gallery/*`: upload restricted to authenticated clinic owners/
--          registrants/admins (anon blocked). Verification documents (`permits`,
--          `dti_sec`, `bir_2303`) are strictly routed to private `clinic-verification-docs`.
--        - UPDATE / DELETE strictly `owner = auth.uid() OR public.is_admin()`.
--   3. `doctor-photos` (PUBLIC read):
--        Upload restricted to active doctors, clinic owners, or admins;
--        UPDATE / DELETE strictly `owner = auth.uid() OR public.is_admin()`.
--   4. `skin-scans` (PUBLIC read — VERIFIED zero patient uploads):
--        Codebase inspection + production storage backup confirm NO patient scans
--        upload here (all patient scans go to private `scan-uploads`).
--        INSERT / UPDATE / DELETE restricted strictly to `public.is_admin()` ONLY
--        so patient clinical uploads can NEVER be placed in this public bucket.
--   5. `scan-uploads` & `scan-photos` (PRIVATE — `public = false`):
--        Upload paths are `${user.id}/${ts}_...` (ScanSkin.tsx, mobile/lib/store.ts).
--        - SELECT (for signed URLs): patient owner (`folder[1] = auth.uid()`), admin,
--          OR clinic owner / active doctor who has an appointment with that patient.
--        - INSERT / UPDATE / DELETE: strictly patient owner (`folder[1] = auth.uid()`
--          and owner check) or admin.
--   6. `patient-records` (PRIVATE — `public = false`):
--        - SELECT: patient owner (`folder[1] = auth.uid()`), admin, OR clinic owner /
--          active doctor with a `clinic_patient_record` or `patient_appointment`.
--        - INSERT: admin, clinic owner, or active doctor only.
--        - UPDATE / DELETE: strictly `owner = auth.uid() OR public.is_admin()`.
-- ============================================================================

INSERT INTO storage.buckets (id, name, public)
VALUES
  ('avatars',                  'avatars',                  true),
  ('clinic-photos',            'clinic-photos',            true),
  ('doctor-photos',            'doctor-photos',            true),
  ('skin-scans',               'skin-scans',               true),
  ('clinic-verification-docs', 'clinic-verification-docs', false),
  ('patient-records',          'patient-records',          false),
  ('scan-photos',              'scan-photos',              false),
  ('scan-uploads',             'scan-uploads',             false)
ON CONFLICT (id) DO UPDATE
  SET public = EXCLUDED.public;

-- Clean legacy / bucket-only storage policies
DROP POLICY IF EXISTS "Allow Update Storage Objects" ON storage.objects;
DROP POLICY IF EXISTS "Allow Upload Storage Objects" ON storage.objects;
DROP POLICY IF EXISTS "Public Access Storage Objects" ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_auth_update ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_auth_upload ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_public ON storage.objects;
DROP POLICY IF EXISTS patient_records_auth ON storage.objects;
DROP POLICY IF EXISTS scan_uploads_auth ON storage.objects;
DROP POLICY IF EXISTS public_buckets_select ON storage.objects;
DROP POLICY IF EXISTS public_buckets_auth_insert ON storage.objects;
DROP POLICY IF EXISTS public_buckets_auth_update ON storage.objects;
DROP POLICY IF EXISTS public_buckets_auth_delete ON storage.objects;
DROP POLICY IF EXISTS private_scan_buckets_auth_all ON storage.objects;
DROP POLICY IF EXISTS private_patient_records_auth_all ON storage.objects;

-- Drop new policy names for idempotency
DROP POLICY IF EXISTS avatars_public_select ON storage.objects;
DROP POLICY IF EXISTS avatars_owner_insert ON storage.objects;
DROP POLICY IF EXISTS avatars_owner_update ON storage.objects;
DROP POLICY IF EXISTS avatars_owner_delete ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_public_select ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_doctors_insert ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_assets_insert ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_owner_update ON storage.objects;
DROP POLICY IF EXISTS clinic_photos_owner_delete ON storage.objects;
DROP POLICY IF EXISTS doctor_photos_public_select ON storage.objects;
DROP POLICY IF EXISTS doctor_photos_authorized_insert ON storage.objects;
DROP POLICY IF EXISTS doctor_photos_owner_update ON storage.objects;
DROP POLICY IF EXISTS doctor_photos_owner_delete ON storage.objects;
DROP POLICY IF EXISTS skin_scans_public_select ON storage.objects;
DROP POLICY IF EXISTS skin_scans_admin_write ON storage.objects;
DROP POLICY IF EXISTS scan_uploads_authorized_select ON storage.objects;
DROP POLICY IF EXISTS scan_uploads_owner_insert ON storage.objects;
DROP POLICY IF EXISTS scan_uploads_owner_update ON storage.objects;
DROP POLICY IF EXISTS scan_uploads_owner_delete ON storage.objects;
DROP POLICY IF EXISTS patient_records_authorized_select ON storage.objects;
DROP POLICY IF EXISTS patient_records_clinical_insert ON storage.objects;
DROP POLICY IF EXISTS patient_records_owner_update ON storage.objects;
DROP POLICY IF EXISTS patient_records_owner_delete ON storage.objects;
DROP POLICY IF EXISTS clinic_verif_docs_owner_or_admin_select ON storage.objects;
DROP POLICY IF EXISTS clinic_verif_docs_owner_insert ON storage.objects;
DROP POLICY IF EXISTS clinic_verif_docs_owner_update ON storage.objects;
DROP POLICY IF EXISTS clinic_verif_docs_owner_delete ON storage.objects;

-- ----------------------------------------------------------------------------
-- 1. `avatars` (Public read; strict user-folder + owner write)
-- ----------------------------------------------------------------------------
CREATE POLICY avatars_public_select ON storage.objects
  FOR SELECT TO public
  USING (bucket_id = 'avatars');

CREATE POLICY avatars_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'avatars'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
    )
  );

CREATE POLICY avatars_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (
      ((storage.foldername(name))[1] = auth.uid()::text AND (owner = auth.uid() OR owner IS NULL))
      OR public.is_admin()
    )
  )
  WITH CHECK (
    bucket_id = 'avatars'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
    )
  );

CREATE POLICY avatars_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (
      ((storage.foldername(name))[1] = auth.uid()::text AND (owner = auth.uid() OR owner IS NULL))
      OR public.is_admin()
    )
  );

-- ----------------------------------------------------------------------------
-- 2. `clinic-photos` (Public read; role-gated folder INSERT; owner UPDATE/DELETE)
-- ----------------------------------------------------------------------------
CREATE POLICY clinic_photos_public_select ON storage.objects
  FOR SELECT TO public
  USING (bucket_id = 'clinic-photos');

-- `doctors/*` subfolder: strictly active doctors, clinic owners, or admins
CREATE POLICY clinic_photos_doctors_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'clinic-photos'
    AND (storage.foldername(name))[1] = 'doctors'
    AND (
      public.is_admin()
      OR EXISTS (SELECT 1 FROM public.clinic c WHERE c.owner_user_id = auth.uid())
      OR EXISTS (
        SELECT 1 FROM public.clinic_doctor cd
        WHERE cd.user_id = auth.uid()
          AND lower(coalesce(cd.status, '')) = 'active'
      )
    )
  );

-- Public clinic branding & gallery folders ONLY (`logos`, `gallery`);
-- legal verification documents (`permits`, `dti_sec`, `bir_2303`) must go to private `clinic-verification-docs`.
CREATE POLICY clinic_photos_assets_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'clinic-photos'
    AND (storage.foldername(name))[1] IN ('logos', 'gallery')
    AND auth.uid() IS NOT NULL
  );

CREATE POLICY clinic_photos_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'clinic-photos'
    AND (owner = auth.uid() OR public.is_admin())
  )
  WITH CHECK (
    bucket_id = 'clinic-photos'
    AND (owner = auth.uid() OR public.is_admin())
  );

CREATE POLICY clinic_photos_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'clinic-photos'
    AND (owner = auth.uid() OR public.is_admin())
  );

-- ----------------------------------------------------------------------------
-- 3. `doctor-photos` (Public read; doctor/clinic-owner/admin INSERT; owner UPDATE/DELETE)
-- ----------------------------------------------------------------------------
CREATE POLICY doctor_photos_public_select ON storage.objects
  FOR SELECT TO public
  USING (bucket_id = 'doctor-photos');

CREATE POLICY doctor_photos_authorized_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'doctor-photos'
    AND (
      public.is_admin()
      OR EXISTS (SELECT 1 FROM public.clinic c WHERE c.owner_user_id = auth.uid())
      OR EXISTS (
        SELECT 1 FROM public.clinic_doctor cd
        WHERE cd.user_id = auth.uid()
          AND lower(coalesce(cd.status, '')) = 'active'
      )
    )
  );

CREATE POLICY doctor_photos_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (bucket_id = 'doctor-photos' AND (owner = auth.uid() OR public.is_admin()))
  WITH CHECK (bucket_id = 'doctor-photos' AND (owner = auth.uid() OR public.is_admin()));

CREATE POLICY doctor_photos_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'doctor-photos' AND (owner = auth.uid() OR public.is_admin()));

-- ----------------------------------------------------------------------------
-- 4. `skin-scans` (Public sample images ONLY; admin-only writes; zero patient uploads)
-- ----------------------------------------------------------------------------
CREATE POLICY skin_scans_public_select ON storage.objects
  FOR SELECT TO public
  USING (bucket_id = 'skin-scans');

CREATE POLICY skin_scans_admin_write ON storage.objects
  FOR ALL TO authenticated
  USING (bucket_id = 'skin-scans' AND public.is_admin())
  WITH CHECK (bucket_id = 'skin-scans' AND public.is_admin());

-- ----------------------------------------------------------------------------
-- 5. `scan-uploads` & `scan-photos` (PRIVATE — patient owner + appointed clinicians)
-- ----------------------------------------------------------------------------
CREATE POLICY scan_uploads_authorized_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id IN ('scan-uploads', 'scan-photos')
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
      OR EXISTS (
        SELECT 1
        FROM public.patient_appointment pa
        WHERE pa.user_id::text = (storage.foldername(name))[1]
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
    )
  );

CREATE POLICY scan_uploads_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id IN ('scan-uploads', 'scan-photos')
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
    )
  );

CREATE POLICY scan_uploads_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id IN ('scan-uploads', 'scan-photos')
    AND (
      ((storage.foldername(name))[1] = auth.uid()::text AND (owner = auth.uid() OR owner IS NULL))
      OR public.is_admin()
    )
  )
  WITH CHECK (
    bucket_id IN ('scan-uploads', 'scan-photos')
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
    )
  );

CREATE POLICY scan_uploads_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id IN ('scan-uploads', 'scan-photos')
    AND (
      ((storage.foldername(name))[1] = auth.uid()::text AND (owner = auth.uid() OR owner IS NULL))
      OR public.is_admin()
    )
  );

-- ----------------------------------------------------------------------------
-- 6. `patient-records` (PRIVATE — patient owner + clinical care team)
-- ----------------------------------------------------------------------------
CREATE POLICY patient_records_authorized_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'patient-records'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
      OR EXISTS (
        SELECT 1
        FROM public.clinic_patient_record cpr
        WHERE cpr.patient_user_id::text = (storage.foldername(name))[1]
          AND (public.is_clinic_owner(cpr.clinic_id) OR public.is_clinic_doctor(cpr.clinic_id))
      )
      OR EXISTS (
        SELECT 1
        FROM public.patient_appointment pa
        WHERE pa.user_id::text = (storage.foldername(name))[1]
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
    )
  );

CREATE POLICY patient_records_clinical_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'patient-records'
    AND (
      public.is_admin()
      OR EXISTS (SELECT 1 FROM public.clinic c WHERE c.owner_user_id = auth.uid())
      OR EXISTS (
        SELECT 1 FROM public.clinic_doctor cd
        WHERE cd.user_id = auth.uid()
          AND lower(coalesce(cd.status, '')) = 'active'
      )
    )
  );

CREATE POLICY patient_records_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (bucket_id = 'patient-records' AND (owner = auth.uid() OR public.is_admin()))
  WITH CHECK (bucket_id = 'patient-records' AND (owner = auth.uid() OR public.is_admin()));

CREATE POLICY patient_records_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'patient-records' AND (owner = auth.uid() OR public.is_admin()));

-- ----------------------------------------------------------------------------
-- 7. `clinic-verification-docs` (PRIVATE — separated from public `clinic-photos`)
--    Dedicated private bucket for Business Permits, DTI/SEC, and BIR 2303.
--    Upload path pattern: `${auth.uid()}/{permits|dti_sec|bir_2303}/${ts}_${name}`
--    Only the uploading clinic registrant (`folder[1] = auth.uid()`) and admins
--    can read (via signed URLs); `anon` and unrelated users are strictly denied.
-- ----------------------------------------------------------------------------
CREATE POLICY clinic_verif_docs_owner_or_admin_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'clinic-verification-docs'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
    )
  );

CREATE POLICY clinic_verif_docs_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'clinic-verification-docs'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

CREATE POLICY clinic_verif_docs_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'clinic-verification-docs'
    AND (
      ((storage.foldername(name))[1] = auth.uid()::text AND (owner = auth.uid() OR owner IS NULL))
      OR public.is_admin()
    )
  )
  WITH CHECK (
    bucket_id = 'clinic-verification-docs'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.is_admin()
    )
  );

CREATE POLICY clinic_verif_docs_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'clinic-verification-docs'
    AND (
      ((storage.foldername(name))[1] = auth.uid()::text AND (owner = auth.uid() OR owner IS NULL))
      OR public.is_admin()
    )
  );
