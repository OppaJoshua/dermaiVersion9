-- ============================================================================
-- DermAI Presentation Recovery — Step 06: Post-Restore Read-Only Validation
-- Execute with `--read-only` against yxlxaipkeofmnlqkgllm after restore.
-- ============================================================================

-- 1. Verify expected restored row counts (match Dec 1 production backup)
SELECT 'auth.users (expect 22)'               AS check_item, count(*) AS actual FROM auth.users
UNION ALL SELECT 'auth.identities (expect 22)',             count(*) FROM auth.identities
UNION ALL SELECT 'public.user (expect 21)',                 count(*) FROM public."user"
UNION ALL SELECT 'public.clinic (expect 5)',                count(*) FROM public.clinic
UNION ALL SELECT 'public.clinic_doctor (expect 8)',         count(*) FROM public.clinic_doctor
UNION ALL SELECT 'public.doctor_specializations (expect 18)', count(*) FROM public.doctor_specializations
UNION ALL SELECT 'public.clinic_photo (expect 3)',          count(*) FROM public.clinic_photo
UNION ALL SELECT 'public.clinic_service_offered (expect 17)', count(*) FROM public.clinic_service_offered
UNION ALL SELECT 'public.clinic_operating_hours (expect 4)', count(*) FROM public.clinic_operating_hours
UNION ALL SELECT 'public.patient_appointment (expect 13)',  count(*) FROM public.patient_appointment
UNION ALL SELECT 'public.ai_scan_result (expect 23)',       count(*) FROM public.ai_scan_result
UNION ALL SELECT 'public.ai_skin_answer (expect 345)',      count(*) FROM public.ai_skin_answer
UNION ALL SELECT 'public.user_payment (expect 20)',         count(*) FROM public.user_payment
UNION ALL SELECT 'public.user_plan_subscription (expect 4)', count(*) FROM public.user_plan_subscription
UNION ALL SELECT 'public.skin_condition (expect 5)',        count(*) FROM public.skin_condition
UNION ALL SELECT 'public.specializations (expect 14)',      count(*) FROM public.specializations
UNION ALL SELECT 'public.plan (expect 3)',                  count(*) FROM public.plan
UNION ALL SELECT 'public.plan_feature (expect 13)',         count(*) FROM public.plan_feature
UNION ALL SELECT 'public.system_audit_log (expect 1016)',   count(*) FROM public.system_audit_log
UNION ALL SELECT 'public.user_notification (expect <=500)', count(*) FROM public.user_notification;

-- 2. Verify user role distribution (expect admin=1, clinic=5, doctor=5, patient=10)
SELECT role, count(*) AS cnt FROM public."user" GROUP BY role ORDER BY role;

-- 3. Verify ZERO remaining references to paused prod ref `yxteeadjgavejpiriewj` in rewritten tables
SELECT 'clinic' AS tbl, count(*) AS leftover_old_urls FROM public.clinic
  WHERE coalesce(logo_url,'') || coalesce(business_permit_url,'') || coalesce(dti_sec_url,'') || coalesce(bir_url,'') LIKE '%yxteeadjgavejpiriewj%'
UNION ALL SELECT 'clinic_doctor', count(*) FROM public.clinic_doctor WHERE coalesce(photo_url,'') LIKE '%yxteeadjgavejpiriewj%'
UNION ALL SELECT 'clinic_photo',  count(*) FROM public.clinic_photo  WHERE coalesce(photo_url,'') LIKE '%yxteeadjgavejpiriewj%'
UNION ALL SELECT 'user',          count(*) FROM public."user"        WHERE coalesce(avatar_url,'') LIKE '%yxteeadjgavejpiriewj%';

-- 4. Verify Feature 2 In-Demand RPC works (expect Dr. Nathan Bayutas: 739dfe77-ab4f-469e-8a05-30378833d7a4)
SELECT * FROM public.get_in_demand_doctor_ids();

-- 5. Verify Storage buckets & uploaded object counts (expect 127 objects across avatars=5, clinic-photos=64, scan-uploads=58)
SELECT b.id, b.public, count(o.id) AS object_count
FROM storage.buckets b
LEFT JOIN storage.objects o ON o.bucket_id = b.id
GROUP BY b.id, b.public
ORDER BY b.id;

-- 6. Verify critical RLS policies exist on clinic_doctor (must include permissive policies for authenticated!)
SELECT tablename, policyname, permissive, cmd, roles
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN ('clinic_doctor', 'user_notification', 'patient_appointment', 'clinic', 'user')
ORDER BY tablename, policyname;
