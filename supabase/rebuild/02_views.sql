-- ============================================================================
-- DermAI Clean Database Rebuild — Step 02: Compatibility Views
-- All views use security_invoker = true so caller RLS policies are enforced.
-- ============================================================================

CREATE OR REPLACE VIEW public.notifications
WITH (security_invoker = true) AS
SELECT
  COALESCE(id, notif_id) AS id,
  notif_id,
  user_id,
  clinic_id,
  patient_id,
  type,
  subtype,
  title,
  body,
  COALESCE(message, body) AS message,
  metadata,
  is_read,
  read_at,
  hidden_at,
  created_at
FROM public.user_notification;

CREATE OR REPLACE VIEW public.ai_skin_analysis
WITH (security_invoker = true) AS
SELECT
  analysis_id,
  confidence_score,
  status,
  body_part,
  scanned_at,
  referral_suggested,
  photo_url,
  photo_url_wide,
  questionnaire_answers,
  user_id,
  condition_id
FROM public.ai_scan_result;

CREATE OR REPLACE VIEW public.patients
WITH (security_invoker = true) AS
SELECT
  user_id,
  user_id AS patient_id,
  user_id AS id,
  full_name,
  split_part(trim(both FROM full_name), ' '::text, 1) AS first_name,
  NULLIF(
    trim(both FROM substr(trim(both FROM full_name), length(split_part(trim(both FROM full_name), ' '::text, 1)) + 1)),
    ''::text
  ) AS last_name,
  email,
  phone,
  gender,
  birthdate,
  district,
  address,
  avatar_url,
  avatar_url AS profile_picture,
  account_status,
  created_at
FROM public."user"
WHERE lower(coalesce(role, 'patient')) = 'patient';

-- Initial 9-column definition matches 20261026_* migrations exactly (name, type, order)
-- so CREATE OR REPLACE VIEW in Step 04 succeeds cleanly; compatibility columns are
-- appended in 04_feature_overlay_order_and_extras.sql after 20261026_* runs.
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
  created_at
FROM public."user";
