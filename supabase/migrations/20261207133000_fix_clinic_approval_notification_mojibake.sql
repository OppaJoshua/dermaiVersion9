-- ============================================================================
-- Migration: Fix Clinic Approval Notification Mojibake
-- Timestamp: 2026-12-07 13:30:00
-- ============================================================================
-- Root Cause:
--   20261125120000_notification_security_lockdown.sql defined
--   public.set_clinic_status() with a mojibake-encoded emoji prefix
--   ('ðŸŽ‰ Clinic Application Approved!') instead of clean UTF-8 text.
--
-- Fix:
--   1. Recreate public.set_clinic_status() with identical security checks,
--      logic, and grants, using clean text 'Clinic Application Approved!'.
--   2. Repair any existing clinic_approval rows in public.user_notification
--      whose title contains the corrupted UTF-8 sequence (bytes c3b0c5b8c5bde280b0).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.set_clinic_status(
  target_clinic_id uuid,
  new_status character varying,
  reason text DEFAULT NULL::text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_owner_id uuid;
  v_clinic_email varchar(100);
  v_clinic_name varchar(200);
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    raise exception 'Access denied: Only active platform administrators can change clinic status'
      using errcode = '42501';
  end if;

  update clinic set status = new_status
  where clinic_id = target_clinic_id
  returning owner_user_id, email, name into v_owner_id, v_clinic_email, v_clinic_name;

  if not found then
    return false;
  end if;

  if v_owner_id is null and v_clinic_email is not null then
    select user_id into v_owner_id from "user" where lower(trim(email)) = lower(trim(v_clinic_email)) limit 1;
    if v_owner_id is not null then
      update clinic set owner_user_id = v_owner_id where clinic_id = target_clinic_id;
    end if;
  end if;

  if new_status = 'approved' then
    if v_owner_id is not null then
      update "user" set role = 'clinic' where user_id = v_owner_id and role != 'admin';
      insert into user_notification (user_id, type, subtype, title, body, is_read)
      values (
        v_owner_id, 'system', 'clinic_approval', 'Clinic Application Approved!',
        'Congratulations! Your clinic "' || coalesce(v_clinic_name, 'Clinic') || '" has been verified and approved by DermAI Admin. All clinic tools are now active.',
        false
      );
    end if;
  elsif new_status = 'rejected' then
    if v_owner_id is not null then
      insert into user_notification (user_id, type, subtype, title, body, is_read)
      values (
        v_owner_id, 'system', 'clinic_rejection', 'Clinic Application Status Update',
        'Your application for "' || coalesce(v_clinic_name, 'Clinic') || '" was not approved. Reason: ' || coalesce(reason, 'Requirements were incomplete.'),
        false
      );
    end if;
  end if;

  return true;
end;
$function$;

REVOKE ALL ON FUNCTION public.set_clinic_status(uuid, character varying, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_clinic_status(uuid, character varying, text) TO authenticated, service_role;

-- Repair any existing clinic_approval notifications carrying the corrupted
-- UTF-8 mojibake sequence (hex c3b0c5b8c5bde280b0) without hardcoding IDs.
UPDATE public.user_notification
SET title = trim(replace(title, convert_from(decode('c3b0c5b8c5bde280b0', 'hex'), 'UTF8'), ''))
WHERE subtype = 'clinic_approval'
  AND position(convert_from(decode('c3b0c5b8c5bde280b0', 'hex'), 'UTF8') in title) > 0;
