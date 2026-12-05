-- ============================================================================
-- DermAI Clean Database Rebuild — Step 08: Reference / Lookup Seed Data ONLY
-- ============================================================================
-- Populates ONLY application lookup/reference tables with canonical IDs:
--   - public.skin_condition  (5 conditions)
--   - public.specializations (14 dermatology specializations)
--   - public.plan            (3 subscription plans: Free, Pro, Pro Annual)
--   - public.plan_feature    (13 plan feature items)
--   - public.system_setting  (1 default platform setting)
--
-- Operational tables (user, clinic, clinic_doctor, patient_appointment,
-- ai_scan_result, user_payment, user_plan_subscription, user_notification,
-- system_audit_log, auth.users, storage.objects) remain INTENTIONALLY EMPTY.
-- ============================================================================

-- 1. Skin Conditions (5 canonical DermAI classifier conditions)
INSERT INTO public.skin_condition (condition_id, name, local_name, description, who_affected)
VALUES
  ('00000000-0000-0000-0000-000000000011', 'Vitiligo', 'Pagputi ng balat',
   'A condition causing loss of skin pigment in patches due to destruction of melanocytes.',
   'Can affect anyone regardless of age, though it often starts before age 20. People with a family history of vitiligo or other autoimmune conditions are at higher risk.'),
  ('00000000-0000-0000-0000-000000000012', 'Acne Vulgaris', 'Taghiyawat',
   'A common skin condition involving clogged hair follicles, causing pimples, blackheads, and cysts.',
   'Most common among teenagers due to hormonal changes, but can affect adults as well, especially those with oily skin, hormonal imbalances, or high stress levels.'),
  ('00000000-0000-0000-0000-000000000013', 'Atopic Dermatitis', 'Eksema',
   'A chronic condition causing itchy, inflamed skin, often linked to allergies and asthma.',
   'Often begins in childhood but can occur at any age. Common in people with a family history of allergies, asthma, or hay fever.'),
  ('00000000-0000-0000-0000-000000000014', 'Contact Dermatitis', 'Alerhiya sa balat',
   'Skin inflammation caused by direct contact with an irritant or allergen.',
   'Can affect anyone exposed to irritants or allergens. Common among people who work with cleaning products, chemicals, or wear jewelry containing nickel.'),
  ('00000000-0000-0000-0000-000000000015', 'Melasma', 'Pekas',
   'A condition causing brown or gray-brown patches, usually on the face, often linked to sun exposure and hormones.',
   'More common in women, especially during pregnancy or while taking birth control pills. People with darker skin tones and high sun exposure are at greater risk.')
ON CONFLICT (condition_id) DO NOTHING;

-- 2. Dermatology Specializations (14 canonical lookup entries)
INSERT INTO public.specializations (id, name, description)
VALUES
  ('a46c7841-807f-447d-b117-2bdaa691970c', 'General Dermatology', NULL),
  ('82c0ba6e-8a94-4993-b1e2-839aa1c7b659', 'Clinical Dermatology', NULL),
  ('cab9669c-bbb8-4b3a-bdf2-ee66c2554911', 'Cosmetic Dermatology', NULL),
  ('dc66caba-e170-4e2b-a22a-d5192d8a61fb', 'Aesthetic Dermatology', NULL),
  ('7c8aaefb-5a7b-4a96-b6db-61ec43ab7603', 'Pediatric Dermatology', NULL),
  ('b9c49159-3d7f-4db4-8731-8eca6a8b41d3', 'Dermatologic Surgery', NULL),
  ('7f0c9ca4-06e1-4341-95ea-ec3f109b8269', 'Dermatopathology', NULL),
  ('d7edce33-6804-436d-833a-dd8c2d0ff087', 'Dermatology Oncology', NULL),
  ('3f05c874-91da-45f6-a6f4-d61e59b6c1d7', 'Hair & Scalp Dermatology', NULL),
  ('3ac54090-4bb9-4717-a516-d6b7dc4c6bdb', 'Nail Dermatology', NULL),
  ('5cdbb8ed-d0ce-481d-bf9d-ff441d765710', 'Immunodermatology', NULL),
  ('914b940f-e094-404c-9ea2-37ca40832271', 'Contact Dermatitis & Allergy', NULL),
  ('79f4830b-db4d-4575-a75f-022e43a4c9bf', 'Photodermatology', NULL),
  ('fb57ad6d-f6a0-425e-981e-b06807b73001', 'Dermatology & Venereology', NULL)
ON CONFLICT (id) DO NOTHING;

-- 3. Subscription Plans (3 canonical plans: Free, Pro monthly, Pro Annual)
INSERT INTO public.plan (plan_id, name, description, price, billing_type, scan_limit, status)
VALUES
  ('00000000-0000-0000-0000-000000000001', 'Free',
   'Essential AI scans and basic clinic directory', 0.00, 'monthly', 3, 'active'),
  ('00000000-0000-0000-0000-000000000003', 'Pro',
   'Get unlimited AI-powered skin scans with an affordable monthly subscription designed for everyday users.', 177.68, 'monthly', -1, 'active'),
  ('00000000-0000-0000-0000-000000000004', 'Pro (Annual)',
   'Get unlimited access to all Pro features with annual billing and enjoy 16% savings.', 1784.82, 'yearly', -1, 'active')
ON CONFLICT (plan_id) DO NOTHING;

-- 4. Subscription Plan Features (13 rows)
INSERT INTO public.plan_feature (feature_id, feature_text, plan_id)
VALUES
  ('a33b8c1a-87b3-43fe-9655-b3aed264f23d', '3 AI Skin Scans per billing cycle', '00000000-0000-0000-0000-000000000001'),
  ('9e2bf457-572e-4168-8092-674d9e26c0a2', 'Limited Nearby Clinic Suggestions', '00000000-0000-0000-0000-000000000001'),
  ('b2c43645-1df2-41f9-a20d-bf6d416b622b', 'Limited AI Skin Analysis Results', '00000000-0000-0000-0000-000000000001'),
  ('de539f34-affb-4b0d-add7-e44d8dc13fbf', 'Access to Clinic Directory', '00000000-0000-0000-0000-000000000001'),
  ('6c714297-fce9-498d-9929-6dfbd227db3d', 'Unlimited AI Skin Scans', '00000000-0000-0000-0000-000000000003'),
  ('880a72b3-3212-44d8-85ee-83d532dd6cce', 'Unlimited Nearby Clinic Suggestions', '00000000-0000-0000-0000-000000000003'),
  ('186c8209-6b12-4350-93db-32b1e24266cc', 'Unlimited AI Skin Analysis Results', '00000000-0000-0000-0000-000000000003'),
  ('167b0166-7694-4a6f-a153-d82c1ce10e0e', 'Access to Clinic Directory', '00000000-0000-0000-0000-000000000003'),
  ('5226ab62-eba8-4399-a589-a0ced407c5be', 'Unlimited AI Skin Scans', '00000000-0000-0000-0000-000000000004'),
  ('37c623f1-4157-4e84-816f-6d26f101b242', 'Unlimited Nearby Clinic Suggestions', '00000000-0000-0000-0000-000000000004'),
  ('903b1342-efad-4d71-bb8a-b86d14bf195b', 'Unlimited AI Skin Analysis Results', '00000000-0000-0000-0000-000000000004'),
  ('ce7689f3-02bb-4a01-ba8e-3214c8bc15ab', 'Access to Clinic Directory', '00000000-0000-0000-0000-000000000004'),
  ('c19851e1-92b6-4a7a-92bc-d86dc0b80aba', 'Save 16% vs monthly billing', '00000000-0000-0000-0000-000000000004')
ON CONFLICT (feature_id) DO NOTHING;

-- 5. Default System Settings (1 row)
INSERT INTO public.system_setting (key, value, description)
VALUES
  ('platform_contact_email', '"dermaisupport@gmail.com"'::jsonb, 'Administrator destination email for platform alerts')
ON CONFLICT (key) DO NOTHING;
