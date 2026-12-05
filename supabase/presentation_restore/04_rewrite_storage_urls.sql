-- ============================================================================
-- DermAI Presentation Recovery — Step 04: Rewrite Stored Project URLs
-- Rewrites the 17 stored Storage URLs from paused prod (yxteeadjgavejpiriewj)
-- to target replacement (yxlxaipkeofmnlqkgllm) AFTER uploading the 127 files.
-- ============================================================================

BEGIN;

-- 1. public.clinic (logo_url, business_permit_url, dti_sec_url, bir_url)
UPDATE public.clinic
SET
  logo_url            = replace(logo_url,            'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co'),
  business_permit_url = replace(business_permit_url, 'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co'),
  dti_sec_url         = replace(dti_sec_url,         'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co'),
  bir_url             = replace(bir_url,             'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co')
WHERE coalesce(logo_url, '')            LIKE '%yxteeadjgavejpiriewj%'
   OR coalesce(business_permit_url, '') LIKE '%yxteeadjgavejpiriewj%'
   OR coalesce(dti_sec_url, '')         LIKE '%yxteeadjgavejpiriewj%'
   OR coalesce(bir_url, '')             LIKE '%yxteeadjgavejpiriewj%';

-- 2. public.clinic_doctor (photo_url)
UPDATE public.clinic_doctor
SET photo_url = replace(photo_url, 'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co')
WHERE photo_url LIKE '%yxteeadjgavejpiriewj%';

-- 3. public.clinic_photo (photo_url)
UPDATE public.clinic_photo
SET photo_url = replace(photo_url, 'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co')
WHERE photo_url LIKE '%yxteeadjgavejpiriewj%';

-- 4. public."user" (avatar_url / profile_image)
UPDATE public."user"
SET avatar_url = replace(avatar_url, 'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co')
WHERE avatar_url LIKE '%yxteeadjgavejpiriewj%';

-- 5. auth.users (raw_user_meta_data avatar_url/picture if pointing to old project storage)
UPDATE auth.users
SET raw_user_meta_data = replace(raw_user_meta_data::text, 'https://yxteeadjgavejpiriewj.supabase.co', 'https://yxlxaipkeofmnlqkgllm.supabase.co')::jsonb
WHERE raw_user_meta_data::text LIKE '%yxteeadjgavejpiriewj%';

-- 6. Default system_setting entry (if empty)
INSERT INTO public.system_setting (key, value, description)
VALUES ('platform_contact_email', '"dermaisupport@gmail.com"'::jsonb, 'Administrator destination email for platform alerts')
ON CONFLICT (key) DO NOTHING;

COMMIT;
