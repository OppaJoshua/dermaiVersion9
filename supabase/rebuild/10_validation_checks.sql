-- ============================================================================
-- DermAI Clean Database Rebuild — Step 10: Post-Rebuild Read-Only Validation
-- Run with `--read-only` after executing Steps 00–08 (and optional Step 09).
-- ============================================================================

-- 1. Verify all public tables have RLS enabled (expect 0 rows returned)
SELECT c.relname AS table_without_rls
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind = 'r'
  AND NOT c.relrowsecurity;

-- 2. Verify ZERO unrestricted write policies (USING true / WITH CHECK true) for non-service_role
SELECT schemaname, tablename, policyname, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname IN ('public', 'storage')
  AND cmd IN ('INSERT', 'UPDATE', 'DELETE', 'ALL')
  AND NOT ('service_role' = ANY(roles) AND array_length(roles, 1) = 1)
  AND (
    trim(coalesce(qual, '')) = 'true'
    OR trim(coalesce(with_check, '')) = 'true'
  )
ORDER BY schemaname, tablename, policyname;

-- 3. Verify system_audit_log is NOT publicly readable/writable and is append-only for authenticated
SELECT
  has_table_privilege('anon', 'public.system_audit_log', 'SELECT') AS anon_sel,
  has_table_privilege('anon', 'public.system_audit_log', 'INSERT') AS anon_ins,
  has_table_privilege('authenticated', 'public.system_audit_log', 'UPDATE') AS auth_upd,
  has_table_privilege('authenticated', 'public.system_audit_log', 'DELETE') AS auth_del;

-- 4. Verify every SECURITY DEFINER function in public has search_path explicitly set (expect 0 rows)
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.prosecdef = true
  AND (p.proconfig IS NULL OR NOT EXISTS (
    SELECT 1 FROM unnest(p.proconfig) cfg WHERE cfg ILIKE 'search_path=%'
  ));

-- 5. Verify all 37 codebase-invoked RPCs exist (expect 0 missing)
WITH expected_rpcs(name) AS (
  VALUES
    ('acquire_appointment_slot_hold'), ('cancel_appointment_hold'), ('claim_checkout_intent'),
    ('claim_email_outbox'), ('claim_next_email_outbox_batch'), ('claim_subscription_expiry_delivery'),
    ('commit_checkout_intent'), ('dispatch_admin_broadcast'), ('dispatch_authorized_notification'),
    ('dispatch_maintenance_alert'), ('finalize_email_outbox'), ('fulfill_appointment_payment_atomic'),
    ('get_admin_skin_scan_distribution'), ('get_authorized_clinic_doctor_contacts'),
    ('get_available_alternate_doctors'), ('get_cebu_skin_condition_distribution'),
    ('get_clinic_public_doctor_schedules'), ('get_in_demand_doctor_ids'),
    ('get_my_active_appointment_hold'), ('get_next_queue_number'),
    ('get_occupied_appointment_slots'), ('get_or_link_my_doctor_affiliations'),
    ('get_owned_doctor_other_shifts'), ('hide_broadcast_for_user'), ('invite_doctor'),
    ('notify_admins_subscription_expired'), ('notify_support_ticket_status'),
    ('process_simulated_appointment_payment'), ('record_hidden_notification_marker'),
    ('record_orphaned_intent'), ('register_new_clinic'), ('release_checkout_claim'),
    ('release_expired_appointment_holds'), ('resolve_orphaned_intent'),
    ('save_authorized_doctor_duty_schedule'), ('set_clinic_status'), ('soft_delete_user_notification')
)
SELECT e.name AS missing_rpc
FROM expected_rpcs e
WHERE NOT EXISTS (
  SELECT 1
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = e.name
);

-- 6. Verify Feature 1 column privileges on clinic_doctor, permissive authenticated policies (F1),
--    and exact 20261125120000 notification lockdown grants (F4)
SELECT
  col,
  has_column_privilege('anon', 'public.clinic_doctor', col, 'SELECT') AS anon_sel,
  has_column_privilege('authenticated', 'public.clinic_doctor', col, 'SELECT') AS auth_sel,
  has_column_privilege('authenticated', 'public.clinic_doctor', col, 'UPDATE') AS auth_upd
FROM unnest(ARRAY[
  'years_of_experience', 'subspecialty', 'affiliations', 'education', 'certifications',
  'prc_license', 'email', 'contact_number', 'status'
]) AS col;

SELECT tablename, policyname, permissive, cmd, roles
FROM pg_policies
WHERE schemaname = 'public' AND tablename = 'clinic_doctor'
ORDER BY permissive DESC, policyname;

SELECT
  has_column_privilege('authenticated', 'public.user_notification', 'is_read', 'UPDATE') AS notif_upd_is_read,
  has_column_privilege('authenticated', 'public.user_notification', 'title', 'UPDATE') AS notif_upd_title_must_be_false,
  has_table_privilege('authenticated', 'public.notifications', 'SELECT') AS notif_view_sel_must_be_false;

-- 7. Verify Feature 2 RPC signature & restricted ACL
SELECT
  p.proname,
  pg_get_function_identity_arguments(p.oid) AS args,
  pg_get_function_result(p.oid) AS result_type,
  p.prosecdef,
  p.proacl::text AS acl
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public' AND p.proname = 'get_in_demand_doctor_ids';

-- 8. Verify 8 Storage buckets (7 original + private clinic-verification-docs), exact visibility, and 0 objects
SELECT id, public, (SELECT count(*) FROM storage.objects o WHERE o.bucket_id = b.id) AS object_count
FROM storage.buckets b
ORDER BY id;

-- 9. Verify reference data seeded & operational tables empty
SELECT 'ref:skin_condition' AS check_name, count(*) AS cnt FROM public.skin_condition
UNION ALL SELECT 'ref:specializations', count(*) FROM public.specializations
UNION ALL SELECT 'ref:plan', count(*) FROM public.plan
UNION ALL SELECT 'ref:plan_feature', count(*) FROM public.plan_feature
UNION ALL SELECT 'ref:system_setting', count(*) FROM public.system_setting
UNION ALL SELECT 'op:auth.users', count(*) FROM auth.users
UNION ALL SELECT 'op:public.user', count(*) FROM public."user"
UNION ALL SELECT 'op:public.clinic', count(*) FROM public.clinic
UNION ALL SELECT 'op:public.clinic_doctor', count(*) FROM public.clinic_doctor
UNION ALL SELECT 'op:public.patient_appointment', count(*) FROM public.patient_appointment
UNION ALL SELECT 'op:public.ai_scan_result', count(*) FROM public.ai_scan_result
UNION ALL SELECT 'op:public.user_payment', count(*) FROM public.user_payment
UNION ALL SELECT 'op:public.user_plan_subscription', count(*) FROM public.user_plan_subscription
UNION ALL SELECT 'op:public.user_notification', count(*) FROM public.user_notification
UNION ALL SELECT 'op:public.system_audit_log', count(*) FROM public.system_audit_log;
