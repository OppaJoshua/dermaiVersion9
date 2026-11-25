-- ============================================================================
-- Migration: 20261125120000_notification_security_lockdown.sql
-- Description: Comprehensive notification security remediation, table & view RLS lockdown,
--              narrowly-scoped server-side notification RPCs, and set_clinic_status hardening.
--
-- Security Controls Applied:
--   1. Hardened set_clinic_status:
--      - Enforces is_admin() OR auth.role() = 'service_role' check (fail-closed).
--      - Prevents unauthenticated and non-admin privilege escalation.
--      - Execution strictly REVOKED from anon and PUBLIC; GRANTED to authenticated, service_role.
--
--   2. user_notification Table Access Lockdown:
--      - Direct table INSERT, UPDATE, DELETE strictly REVOKED from anon, PUBLIC, and authenticated.
--      - Only SELECT and column-level UPDATE (is_read, read_at, metadata, hidden_at) granted to authenticated.
--      - RLS policies ensure authenticated users can only view their own rows (or admin) and update their own rows.
--
--   3. notifications View Security Invoker:
--      - View altered to security_invoker = true so view queries cannot bypass table RLS.
--      - Execution / table access revoked from anon, PUBLIC, and authenticated.
--
--   4. Narrowly-Scoped Authoritative RPCs:
--      - notify_support_ticket_status: Verifies ticket status in DB and resolves recipient from ticket owner.
--      - _resolve_broadcast_audience: Internal security-definer helper for server-side recipient resolution.
--      - dispatch_admin_broadcast: Enforces admin check and fans out broadcast announcements server-side.
--      - dispatch_maintenance_alert: Formats maintenance notice server-side and fans out to active users.
--      - notify_admins_subscription_expired: Verifies subscription expiration in DB before notifying admins.
--      - record_hidden_notification_marker: Allows authenticated users to safely soft-delete synthetic items.
--
--   5. Hardened dispatch_authorized_notification (Case A/B Tightening):
--      - Single 8-argument overload with distinct p_recipient_user_id and p_recipient_doctor_id.
--      - Case A (accept) & Case B (decline) restricted strictly to assigned doctor, clinic owner, admin, or service_role.
--      - Branch-doctor impersonation loophole eliminated.
-- ============================================================================
-- ---------------------------------------------------------------------
-- 1. set_clinic_status: admin/service_role only (was anon-executable, no caller check)
-- ---------------------------------------------------------------------
create or replace function public.set_clinic_status(
  target_clinic_id uuid,
  new_status character varying,
  reason text default null::text
)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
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
        v_owner_id, 'system', 'clinic_approval', 'ðŸŽ‰ Clinic Application Approved!',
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

revoke all on function public.set_clinic_status(uuid, character varying, text) from public, anon;
grant execute on function public.set_clinic_status(uuid, character varying, text) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 2. user_notification: privileges + RLS
-- ---------------------------------------------------------------------
revoke all on table public.user_notification from public, anon, authenticated;

-- Column-level grants survive REVOKE ALL ON TABLE; remove any that remain.
do $$
declare r record;
begin
  for r in
    select distinct grantee, privilege_type, column_name
    from information_schema.column_privileges
    where table_schema = 'public' and table_name = 'user_notification'
      and grantee in ('anon', 'authenticated', 'PUBLIC')
  loop
    execute format('revoke %s (%I) on public.user_notification from %s',
      r.privilege_type, r.column_name,
      case when r.grantee = 'PUBLIC' then 'public' else quote_ident(r.grantee) end);
  end loop;
end $$;

grant select on table public.user_notification to authenticated;
grant update (is_read, read_at, metadata, hidden_at) on table public.user_notification to authenticated;
grant all on table public.user_notification to service_role;

drop policy if exists notif_insert_auth on public.user_notification;
drop policy if exists notif_user_read on public.user_notification;
drop policy if exists notif_user_update on public.user_notification;
drop policy if exists notif_user_delete on public.user_notification;
drop policy if exists notif_select_own_or_admin on public.user_notification;
drop policy if exists notif_update_own on public.user_notification;

create policy notif_select_own_or_admin on public.user_notification
  for select to authenticated
  using (user_id = auth.uid() or public.is_admin());

create policy notif_update_own on public.user_notification
  for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- ---------------------------------------------------------------------
-- 3. notifications view: was owner-privileged (bypassed RLS) and anon-writable
-- ---------------------------------------------------------------------
alter view public.notifications set (security_invoker = true);
revoke all on table public.notifications from public, anon, authenticated;
grant all on table public.notifications to service_role;

-- ---------------------------------------------------------------------
-- 4a. Support ticket status notification (admin -> ticket owner)
-- ---------------------------------------------------------------------
create or replace function public.notify_support_ticket_status(p_ticket_id uuid, p_status text)
returns uuid
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_ticket record;
  v_status text;
  v_db_status text;
  v_subtype text;
  v_title text;
  v_body text;
  v_key text;
  v_notif uuid;
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    raise exception 'Access denied: Only platform administrators can issue support ticket status notifications'
      using errcode = '42501';
  end if;

  v_status := lower(trim(coalesce(p_status, '')));
  if v_status = 'in-progress' then v_status := 'in_progress'; end if;
  if v_status = 'closed' then v_status := 'resolved'; end if;
  if v_status not in ('in_progress', 'resolved') then
    raise exception 'Unsupported support ticket notification status: %', p_status;
  end if;

  select t.ticket_id, t.user_id, t.subject, t.status, t.updated_at
  into v_ticket
  from public.user_support_ticket t
  where t.ticket_id = p_ticket_id;

  if not found then
    raise exception 'Support ticket % does not exist', p_ticket_id;
  end if;

  v_db_status := lower(coalesce(v_ticket.status, ''));
  if v_status = 'resolved' and v_db_status not in ('closed', 'resolved') then
    raise exception 'Support ticket % is not resolved (status=%)', p_ticket_id, v_ticket.status;
  end if;
  if v_status = 'in_progress' and v_db_status not in ('open', 'pending', 'in_progress', 'in-progress') then
    raise exception 'Support ticket % is not in progress (status=%)', p_ticket_id, v_ticket.status;
  end if;

  if v_ticket.user_id is null
     or not exists (select 1 from public."user" u where u.user_id = v_ticket.user_id) then
    return null;
  end if;

  if v_status = 'in_progress' then
    v_subtype := 'ticket_in_progress';
    v_title := 'Support Ticket In Progress';
    v_body := 'Your support ticket #' || v_ticket.ticket_id::text || ' (''' || coalesce(v_ticket.subject, 'Support Ticket')
              || ''') is now being processed by our support team.';
  else
    v_subtype := 'ticket_resolved';
    v_title := 'Support Ticket Resolved';
    v_body := 'Your support ticket #' || v_ticket.ticket_id::text || ' (''' || coalesce(v_ticket.subject, 'Support Ticket')
              || ''') has been resolved.';
  end if;

  v_key := 'ticket_' || v_status || '_' || v_ticket.ticket_id::text || '_'
           || coalesce(floor(extract(epoch from v_ticket.updated_at))::bigint::text, '0');

  insert into public.user_notification (user_id, type, subtype, title, body, message, is_read, metadata, created_at)
  values (
    v_ticket.user_id, 'support_ticket', v_subtype, v_title, v_body, v_body, false,
    jsonb_build_object('category', 'support', 'ticket_id', v_ticket.ticket_id, 'idempotency_key', v_key),
    now()
  )
  on conflict (user_id, ((metadata->>'idempotency_key')))
  where (metadata->>'idempotency_key') is not null and trim(metadata->>'idempotency_key') <> ''
  do nothing
  returning notif_id into v_notif;

  if v_notif is null then
    select notif_id into v_notif from public.user_notification
    where user_id = v_ticket.user_id and metadata->>'idempotency_key' = v_key limit 1;
  end if;

  return v_notif;
end;
$function$;

-- ---------------------------------------------------------------------
-- 4b. Shared audience resolver (mirrors resolveActiveAudienceUserIds semantics)
-- ---------------------------------------------------------------------
create or replace function public._resolve_broadcast_audience(p_audience text)
returns table(user_id uuid)
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $function$
  with norm as (
    select lower(trim(coalesce(p_audience, 'all'))) as a
  ), flags as (
    select
      (a in ('all', 'all users') or a in ('patient', 'patients')) as want_patients,
      (a in ('all', 'all users') or a in ('clinic', 'clinics')) as want_clinics,
      (a in ('all', 'all users') or a in ('doctor', 'doctors')) as want_doctors
    from norm
  ), candidates as (
    select u.user_id from public."user" u, flags f
    where f.want_patients and u.role = 'patient' and u.account_status <> 'suspended' and u.account_status <> 'inactive'
    union
    select u.user_id from public."user" u, flags f
    where f.want_clinics and u.role = 'clinic' and u.account_status <> 'suspended' and u.account_status <> 'inactive'
    union
    select c.owner_user_id from public.clinic c, flags f
    where f.want_clinics and c.owner_user_id is not null and c.status <> 'rejected'
    union
    select u.user_id from public."user" u, flags f
    where f.want_doctors and u.role = 'doctor' and u.account_status <> 'suspended' and u.account_status <> 'inactive'
    union
    select cd.user_id from public.clinic_doctor cd, flags f
    where f.want_doctors and cd.user_id is not null
      and lower(coalesce(cd.status, '')) not in ('inactive', 'suspended', 'archived')
  )
  select c.user_id from candidates c
  where exists (select 1 from public."user" u where u.user_id = c.user_id);
$function$;

revoke all on function public._resolve_broadcast_audience(text) from public, anon, authenticated;
grant execute on function public._resolve_broadcast_audience(text) to service_role;

-- ---------------------------------------------------------------------
-- 4c. Admin broadcast fan-out (content + audience read from admin_broadcast row)
-- ---------------------------------------------------------------------
create or replace function public.dispatch_admin_broadcast(p_broadcast_id uuid)
returns integer
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_b record;
  v_audience text;
  v_count integer := 0;
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    raise exception 'Access denied: Only platform administrators can dispatch broadcasts'
      using errcode = '42501';
  end if;

  select b.broadcast_id, b.title, b.message, b.audience into v_b
  from public.admin_broadcast b where b.broadcast_id = p_broadcast_id;
  if not found then
    raise exception 'Broadcast % does not exist', p_broadcast_id;
  end if;

  v_audience := lower(trim(coalesce(v_b.audience, 'all')));
  if v_audience not in ('all', 'patients', 'clinics', 'doctors') then
    raise exception 'Invalid broadcast audience: %', v_b.audience;
  end if;

  select count(*) into v_count from public._resolve_broadcast_audience(v_audience);

  insert into public.user_notification (user_id, type, subtype, title, body, message, is_read, metadata, created_at)
  select r.user_id, 'broadcast', 'admin_announcement', trim(v_b.title), trim(v_b.message), trim(v_b.message), false,
         jsonb_build_object(
           'broadcast_id', v_b.broadcast_id,
           'sender_name', 'Platform Administrator',
           'audience', v_audience,
           'priority', 'normal',
           'idempotency_key', 'broadcast_' || v_b.broadcast_id::text || '_' || r.user_id::text
         ),
         now()
  from public._resolve_broadcast_audience(v_audience) r
  on conflict (user_id, ((metadata->>'idempotency_key')))
  where (metadata->>'idempotency_key') is not null and trim(metadata->>'idempotency_key') <> ''
  do nothing;

  return v_count;
end;
$function$;

-- ---------------------------------------------------------------------
-- 4d. System maintenance alert fan-out (server builds body)
-- ---------------------------------------------------------------------
create or replace function public.dispatch_maintenance_alert(
  p_scheduled_window text,
  p_estimated_downtime text,
  p_instructions text default null
)
returns integer
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_instructions text;
  v_body text;
  v_count integer := 0;
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    raise exception 'Access denied: Only platform administrators can dispatch maintenance alerts'
      using errcode = '42501';
  end if;

  if p_scheduled_window is null or trim(p_scheduled_window) = ''
     or p_estimated_downtime is null or trim(p_estimated_downtime) = '' then
    raise exception 'Scheduled window and estimated downtime are required';
  end if;

  v_instructions := nullif(trim(coalesce(p_instructions, '')), '');
  if v_instructions is null then
    v_instructions := 'Some features such as booking and online consultations may be temporarily unavailable. Please complete any active sessions.';
  end if;
  v_body := 'The system will undergo scheduled maintenance on ' || p_scheduled_window
            || '. Estimated downtime: ' || p_estimated_downtime || '. ' || v_instructions;

  select count(*) into v_count from public._resolve_broadcast_audience('all');

  insert into public.user_notification (user_id, type, subtype, title, body, message, is_read, metadata, created_at)
  select r.user_id, 'system', 'maintenance_alert', 'System Maintenance Notice', v_body, v_body, false,
         jsonb_build_object(
           'priority', 'high',
           'level', 'warning',
           'sender_name', 'Platform Administrator',
           'scheduled_window', p_scheduled_window,
           'estimated_downtime', p_estimated_downtime,
           'idempotency_key', 'maint_' || p_scheduled_window || '_' || r.user_id::text
         ),
         now()
  from public._resolve_broadcast_audience('all') r
  on conflict (user_id, ((metadata->>'idempotency_key')))
  where (metadata->>'idempotency_key') is not null and trim(metadata->>'idempotency_key') <> ''
  do nothing;

  return v_count;
end;
$function$;

-- ---------------------------------------------------------------------
-- 4e. Admin alert for an actually-expired patient subscription
-- ---------------------------------------------------------------------
create or replace function public.notify_admins_subscription_expired(p_user_id uuid)
returns integer
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_sub record;
  v_name text;
  v_body text;
  v_period text;
  v_count integer := 0;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    if v_caller is null then
      raise exception 'Access denied: Authentication required' using errcode = '42501';
    end if;
    if v_caller <> p_user_id and not public.is_admin() then
      raise exception 'Access denied: Caller cannot report subscription expiry for another user'
        using errcode = '42501';
    end if;
  end if;

  select s.subscription_id, s.current_period_end into v_sub
  from public.user_plan_subscription s
  where s.user_id = p_user_id
    and (lower(coalesce(s.status, '')) = 'expired'
         or (s.current_period_end is not null and s.current_period_end < now()))
  order by s.current_period_end desc nulls last, s.updated_at desc nulls last
  limit 1;

  if not found then
    raise exception 'No expired subscription found for user %', p_user_id;
  end if;

  select coalesce(nullif(trim(u.full_name), ''), nullif(trim(u.email), ''), 'User #' || left(p_user_id::text, 8))
  into v_name
  from public."user" u where u.user_id = p_user_id;
  v_name := coalesce(v_name, 'User #' || left(p_user_id::text, 8));

  v_body := 'Subscription for ' || v_name || ' has expired and was automatically downgraded to the Free plan.';
  v_period := coalesce(floor(extract(epoch from v_sub.current_period_end))::bigint::text, '0');

  with ins as (
    insert into public.user_notification (user_id, type, subtype, title, body, message, is_read, metadata, created_at)
    select a.user_id, 'subscription', 'admin_subscription_expired', 'Patient Subscription Expired', v_body, v_body, false,
           jsonb_build_object(
             'category', 'subscription',
             'user_id', p_user_id,
             'subscription_id', v_sub.subscription_id,
             'idempotency_key', 'sub_expired_' || v_sub.subscription_id::text || '_' || v_period || '_' || a.user_id::text
           ),
           now()
    from public."user" a
    where a.role = 'admin'
    on conflict (user_id, ((metadata->>'idempotency_key')))
    where (metadata->>'idempotency_key') is not null and trim(metadata->>'idempotency_key') <> ''
    do nothing
    returning 1
  )
  select count(*) into v_count from ins;

  return v_count;
end;
$function$;

-- ---------------------------------------------------------------------
-- 4f. Self-only hidden marker for synthetic / shared notifications
-- ---------------------------------------------------------------------
create or replace function public.record_hidden_notification_marker(
  p_hidden_id text,
  p_aliases text[] default '{}'::text[],
  p_metadata jsonb default '{}'::jsonb
)
returns uuid
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_key text;
  v_meta jsonb;
  v_notif uuid;
begin
  if v_caller is null then
    raise exception 'Access denied: Authentication required' using errcode = '42501';
  end if;
  if p_hidden_id is null or trim(p_hidden_id) = '' or length(p_hidden_id) > 512 then
    raise exception 'A valid hidden notification identifier is required';
  end if;
  if coalesce(array_length(p_aliases, 1), 0) > 50 then
    raise exception 'Too many hidden aliases';
  end if;
  if p_metadata is not null and jsonb_typeof(p_metadata) <> 'object' then
    raise exception 'Hidden marker metadata must be a JSON object';
  end if;
  if pg_column_size(coalesce(p_metadata, '{}'::jsonb)) > 16384 then
    raise exception 'Hidden marker metadata is too large';
  end if;

  v_key := 'hide_synthetic_' || p_hidden_id || '_' || v_caller::text;
  v_meta := (coalesce(p_metadata, '{}'::jsonb) - 'idempotency_key' - 'hidden_at' - 'hidden_synthetic_id' - 'hidden_aliases')
            || jsonb_build_object(
                 'hidden_synthetic_id', p_hidden_id,
                 'hidden_aliases', to_jsonb(coalesce(p_aliases, '{}'::text[])),
                 'hidden_at', to_jsonb(now()),
                 'idempotency_key', v_key
               );

  insert into public.user_notification (user_id, title, body, message, type, is_read, metadata, created_at)
  values (
    v_caller, 'Hidden Synthetic', 'User soft-deleted synthetic notification',
    'User soft-deleted synthetic notification', 'synthetic_hidden', true, v_meta, now()
  )
  on conflict (user_id, ((metadata->>'idempotency_key')))
  where (metadata->>'idempotency_key') is not null and trim(metadata->>'idempotency_key') <> ''
  do nothing
  returning notif_id into v_notif;

  if v_notif is null then
    select notif_id into v_notif from public.user_notification
    where user_id = v_caller and metadata->>'idempotency_key' = v_key limit 1;
  end if;

  return v_notif;
end;
$function$;

-- Grants for the new client-callable RPCs
revoke all on function public.notify_support_ticket_status(uuid, text) from public, anon;
revoke all on function public.dispatch_admin_broadcast(uuid) from public, anon;
revoke all on function public.dispatch_maintenance_alert(text, text, text) from public, anon;
revoke all on function public.notify_admins_subscription_expired(uuid) from public, anon;
revoke all on function public.record_hidden_notification_marker(text, text[], jsonb) from public, anon;
grant execute on function public.notify_support_ticket_status(uuid, text) to authenticated, service_role;
grant execute on function public.dispatch_admin_broadcast(uuid) to authenticated, service_role;
grant execute on function public.dispatch_maintenance_alert(text, text, text) to authenticated, service_role;
grant execute on function public.notify_admins_subscription_expired(uuid) to authenticated, service_role;
grant execute on function public.record_hidden_notification_marker(text, text[], jsonb) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 5. dispatch_authorized_notification â€” Case A/B: remove same-branch-doctor callers
--    (full definition appended below, identical except the two caller predicates)
-- ---------------------------------------------------------------------


drop function if exists public.dispatch_authorized_notification(uuid, text, text, text, text, jsonb, timestamptz);
drop function if exists public.dispatch_authorized_notification(uuid, text, text, text, text, jsonb, timestamptz, uuid);

CREATE OR REPLACE FUNCTION public.dispatch_authorized_notification(p_recipient_user_id uuid DEFAULT NULL::uuid, p_title text DEFAULT NULL::text, p_message text DEFAULT NULL::text, p_type text DEFAULT NULL::text, p_subtype text DEFAULT NULL::text, p_metadata jsonb DEFAULT '{}'::jsonb, p_created_at timestamp with time zone DEFAULT now(), p_recipient_doctor_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_caller_id uuid;
  v_caller_role text;
  v_resolved_recipient_user_id uuid := null;
  v_matched_doctor_id uuid := null;
  v_matched_doctor_user_id uuid := null;
  v_matched_doctor_clinic_id uuid := null;
  v_matched_doctor_status text := null;
  v_is_unlinked_invited_doctor boolean := false;
  v_is_authorized boolean := false;
  v_is_admin_caller boolean := false;
  v_is_admin_recipient boolean := false;
  v_is_appt_protected_event boolean := false;
  v_notif_id uuid;
  v_idempotency_key text;
  v_appt_id_text text;
  v_appt_id uuid;
  v_clinic_id_text text;
  v_clinic_id uuid;
  v_analysis_id_text text;
  v_analysis_id uuid;
  v_ticket_id_text text;
  v_ticket_id uuid;
  v_has_appt_record boolean := false;
  v_appt_record record;
begin
  v_has_appt_record := false;
  select
    null::uuid as appointment_id,
    null::uuid as patient_user_id,
    null::uuid as target_branch_id,
    null::uuid as assigned_doctor_id,
    null::varchar as appt_status,
    null::varchar as doctor_status,
    null::uuid as clinic_owner_user_id
  into v_appt_record;

  v_caller_id := auth.uid();
  v_caller_role := auth.role();

  -- Enforce unambiguous recipient target contract: exactly one of p_recipient_user_id or p_recipient_doctor_id
  if p_recipient_user_id is null and p_recipient_doctor_id is null then
    raise exception 'Recipient user_id is required';
  end if;

  if p_recipient_user_id is not null and p_recipient_doctor_id is not null then
    raise exception 'Ambiguous recipient: specify either p_recipient_user_id or p_recipient_doctor_id, not both';
  end if;

  if p_recipient_doctor_id is not null then
    select cd.doctor_id, cd.user_id, cd.clinic_id, cd.status
    into v_matched_doctor_id, v_matched_doctor_user_id, v_matched_doctor_clinic_id, v_matched_doctor_status
    from public.clinic_doctor cd
    where cd.doctor_id = p_recipient_doctor_id;

    if not found then
      raise exception 'Access denied: Target doctor affiliation % does not exist', p_recipient_doctor_id;
    end if;
  else
    -- Do not reinterpret a clinic_doctor.doctor_id passed into p_recipient_user_id
    v_resolved_recipient_user_id := p_recipient_user_id;
  end if;

  v_is_appt_protected_event := (
    p_type in (
      'appointment-confirmed', 'appointment-rejected', 'appointment-declined', 'appointment-completed',
      'consultation-completed', 'appointment_request', 'appointment-request', 'new-booking',
      'bookings_and_reselections', 'appointment-delegated', 'appointment-reminder',
      'appointment-note', 'appointment-chat', 'appointment', 'appointment_update', 'clinic_verified'
    )
    or coalesce(p_subtype, '') in (
      'doctor-accepted', 'doctor-approved', 'confirmed', 'doctor-declined', 'schedule-conflict',
      'appointment-completed', 'consultation-completed', 'appointment_request', 'appointment-request',
      'new-booking', 'new-consultation', 'alternate_doctor_selected', 'reassigned',
      'clinic_assignment_requested', 'reminder_24h'
    )
  );

  if v_caller_role = 'service_role' then
    v_is_authorized := true;
  end if;

  if not v_is_authorized then
    if v_caller_id is null then
      raise exception 'Access denied: Authentication required';
    end if;

    if p_type in ('payment', 'payment-confirmed', 'payment-received') or p_subtype in ('payment', 'payment-confirmed') then
      raise exception 'Access denied: Payment notifications can only be generated by verified server-side payment processors';
    end if;

    if p_type in ('clinic_verified', 'clinic_approved') or p_subtype in ('clinic_verified', 'clinic_approved') then
      select exists (
        select 1 from public."user" u
        where u.user_id = v_caller_id and u.role = 'admin'
      ) into v_is_admin_caller;

      if not v_is_admin_caller then
        raise exception 'Access denied: Only verified platform administrators can issue clinic verification notices';
      end if;
    end if;

    select exists (
      select 1 from public."user" u
      where u.user_id = v_caller_id and u.role = 'admin'
    ) into v_is_admin_caller;

    -- 1. Platform Administrator caller
    if v_is_admin_caller then
      v_is_authorized := true;
    end if;

    -- 2. Self-notification (strictly for direct user recipients and non-appointment-protected events)
    if not v_is_authorized
       and p_recipient_doctor_id is null
       and v_resolved_recipient_user_id is not null
       and v_caller_id = v_resolved_recipient_user_id then
      if p_type = 'broadcast' or p_subtype = 'admin_announcement' then
        raise exception 'Access denied: Cannot dispatch broadcast notices';
      end if;

      if p_type in ('appointment-confirmed', 'appointment-rejected', 'appointment-completed', 'clinic_verified') then
        raise exception 'Access denied: Privileged notification type % cannot be dispatched via self-notification', p_type;
      end if;

      if p_type = 'scan-completed' or p_subtype = 'ai_analysis' then
        v_analysis_id_text := trim(coalesce(p_metadata->>'analysis_id', p_metadata->>'analysisId', ''));
        if v_analysis_id_text = '' or v_analysis_id_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
          raise exception 'Access denied: AI scan completion notifications require a valid analysis_id belonging to the caller';
        end if;

        v_analysis_id := v_analysis_id_text::uuid;
        if not exists (
          select 1 from public.ai_scan_result
          where analysis_id = v_analysis_id and user_id = v_caller_id
        ) then
          raise exception 'Access denied: AI scan result does not exist or does not belong to caller';
        end if;

        v_is_authorized := true;

      elsif p_type = 'support' or p_subtype = 'support_ticket' then
        v_ticket_id_text := trim(coalesce(p_metadata->>'ticket_id', p_metadata->>'ticketId', ''));
        if v_ticket_id_text = '' or v_ticket_id_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
          raise exception 'Access denied: Support notifications require a valid ticket_id belonging to the caller';
        end if;

        v_ticket_id := v_ticket_id_text::uuid;
        if not exists (
          select 1 from public.user_support_ticket
          where ticket_id = v_ticket_id and user_id = v_caller_id
        ) then
          raise exception 'Access denied: Support ticket does not exist or does not belong to caller';
        end if;

        v_is_authorized := true;
      elsif not v_is_appt_protected_event then
        v_is_authorized := true;
      end if;
    end if;

    -- 3. User notifying Platform Administrators
    if not v_is_authorized and p_recipient_doctor_id is null and v_resolved_recipient_user_id is not null then
      select exists (
        select 1 from public."user" u
        where u.user_id = v_resolved_recipient_user_id and u.role = 'admin'
      ) into v_is_admin_recipient;

      if v_is_admin_recipient then
        if p_type = 'clinic' and p_subtype = 'new_clinic_application' then
          v_clinic_id_text := trim(coalesce(p_metadata->>'clinic_id', ''));
          if v_clinic_id_text <> '' and v_clinic_id_text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
            v_clinic_id := v_clinic_id_text::uuid;
            if exists (
              select 1 from public.clinic
              where clinic_id = v_clinic_id and owner_user_id = v_caller_id
            ) then
              v_is_authorized := true;
            end if;
          end if;
        elsif p_type = 'support' or p_subtype = 'support_ticket' then
          v_ticket_id_text := trim(coalesce(p_metadata->>'ticket_id', p_metadata->>'ticketId', ''));
          if v_ticket_id_text = '' or v_ticket_id_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
            raise exception 'Access denied: Support notifications require a valid ticket_id belonging to the caller';
          end if;

          v_ticket_id := v_ticket_id_text::uuid;
          if not exists (
            select 1 from public.user_support_ticket
            where ticket_id = v_ticket_id and user_id = v_caller_id
          ) then
            raise exception 'Access denied: Support ticket does not exist or does not belong to caller';
          end if;

          v_is_authorized := true;
        elsif p_type = 'scan' and p_subtype = 'doctor_completed_review' then
          v_appt_id_text := trim(coalesce(p_metadata->>'appointment_id', ''));
          if v_appt_id_text <> '' and v_appt_id_text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
            v_appt_id := v_appt_id_text::uuid;
            if exists (
              select 1 from public.patient_appointment pa
              where pa.appointment_id = v_appt_id
                and pa.status = 'completed'
                and (pa.assigned_doctor_id = v_caller_id or exists (
                  select 1 from public.clinic_doctor cd
                  where cd.doctor_id = pa.assigned_doctor_id and cd.user_id = v_caller_id
                ))
            ) then
              v_is_authorized := true;
            end if;
          end if;
        end if;
      end if;
    end if;

    -- 4. Appointment-related cross-user or self-reminder notification (Doctor <-> Patient <-> Clinic Owner)
    -- Validates appointment, caller permissions, target clinic, and exact assigned doctor BEFORE resolving clinic_doctor.user_id
    if not v_is_authorized and p_metadata is not null then
      v_appt_id_text := trim(coalesce(p_metadata->>'appointment_id', p_metadata->>'appointmentId', ''));
      if v_appt_id_text <> '' and v_appt_id_text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
        v_appt_id := v_appt_id_text::uuid;

        select
          pa.appointment_id,
          pa.user_id as patient_user_id,
          pa.clinic_id as target_branch_id,
          pa.assigned_doctor_id,
          pa.status as appt_status,
          pa.doctor_status,
          c.owner_user_id as clinic_owner_user_id
        into v_appt_record
        from public.patient_appointment pa
        left join public.clinic c on c.clinic_id = pa.clinic_id
        where pa.appointment_id = v_appt_id;

        if found then
          v_has_appt_record := true;
          declare
            v_caller_is_patient boolean := (v_appt_record.patient_user_id = v_caller_id);
            v_caller_is_clinic_owner boolean := (
              v_appt_record.clinic_owner_user_id = v_caller_id
              or public.is_clinic_owner(v_appt_record.target_branch_id)
            );
            v_caller_is_assigned_doctor boolean := (
              v_appt_record.assigned_doctor_id = v_caller_id or exists (
                select 1 from public.clinic_doctor cd
                where cd.doctor_id = v_appt_record.assigned_doctor_id
                  and cd.clinic_id = v_appt_record.target_branch_id
                  and cd.user_id = v_caller_id
              )
            );
            v_caller_is_branch_doctor boolean := exists (
              select 1 from public.clinic_doctor cd
              where cd.clinic_id = v_appt_record.target_branch_id and cd.user_id = v_caller_id
            );
            v_recipient_is_patient boolean := (
              p_recipient_doctor_id is null
              and v_resolved_recipient_user_id is not null
              and v_appt_record.patient_user_id = v_resolved_recipient_user_id
            );
            v_recipient_is_clinic_owner boolean := (
              p_recipient_doctor_id is null
              and v_resolved_recipient_user_id is not null
              and v_appt_record.clinic_owner_user_id = v_resolved_recipient_user_id
            );
            -- Strict assigned doctor verification: ONLY the exact assigned doctor of the appointment in that clinic branch
            v_recipient_is_assigned_doctor boolean := (
              v_appt_record.assigned_doctor_id is not null
              and (
                (
                  p_recipient_doctor_id is not null
                  and v_matched_doctor_id = v_appt_record.assigned_doctor_id
                  and v_matched_doctor_clinic_id = v_appt_record.target_branch_id
                )
                or (
                  p_recipient_doctor_id is null
                  and v_resolved_recipient_user_id is not null
                  and (
                    v_appt_record.assigned_doctor_id = v_resolved_recipient_user_id
                    or exists (
                      select 1 from public.clinic_doctor cd
                      where cd.doctor_id = v_appt_record.assigned_doctor_id
                        and cd.clinic_id = v_appt_record.target_branch_id
                        and cd.user_id = v_resolved_recipient_user_id
                    )
                  )
                )
              )
            );
          begin
            -- Case A: Doctor accepts appointment (or patient self-schedules after payment)
            if p_type in ('appointment-confirmed', 'appointment-scheduled') or p_subtype in ('doctor-accepted', 'doctor-approved', 'confirmed') then
              if (
                (v_caller_is_assigned_doctor or v_caller_is_clinic_owner)
                and (v_recipient_is_patient or v_recipient_is_clinic_owner or (v_caller_is_assigned_doctor and v_recipient_is_assigned_doctor))
                and (v_appt_record.doctor_status = 'approved' or v_appt_record.appt_status in ('confirmed', 'scheduled'))
              ) or (
                v_caller_is_patient
                and v_recipient_is_patient
                and p_type = 'appointment-scheduled'
                and v_appt_record.appt_status not in ('cancelled', 'rejected')
              ) then
                v_is_authorized := true;
              else
                raise exception 'Access denied: Appointment confirmation requires approved doctor status and valid participant roles';
              end if;

            -- Case B: Doctor rejects / declines appointment
            elsif p_type in ('appointment-rejected', 'appointment-declined') or p_subtype in ('doctor-declined', 'schedule-conflict') then
              if (v_caller_is_assigned_doctor or v_caller_is_clinic_owner)
                and (v_recipient_is_patient or v_recipient_is_clinic_owner)
                and (v_appt_record.doctor_status = 'rejected' or v_appt_record.appt_status in ('pending', 'rejected', 'cancelled')) then
                v_is_authorized := true;
              else
                raise exception 'Access denied: Appointment decline notice requires rejected doctor status and valid participant roles';
              end if;

            -- Case C: Consultation completed
            elsif p_type in ('appointment-completed', 'consultation-completed') or p_subtype in ('appointment-completed', 'consultation-completed') then
              if (v_caller_is_assigned_doctor or v_caller_is_clinic_owner)
                and (v_recipient_is_patient or v_recipient_is_clinic_owner)
                and (v_appt_record.appt_status = 'completed') then
                v_is_authorized := true;
              else
                raise exception 'Access denied: Consultation completed notice requires completed appointment status and valid participant roles';
              end if;

            -- Case D: New appointment request / booking created / alternate doctor selected / delegated
            -- Strictly authorizes ONLY the actual assigned doctor (or clinic owner), never an arbitrary doctor in the branch
            elsif p_type in ('appointment_request', 'appointment-request', 'new-booking', 'bookings_and_reselections', 'appointment-delegated')
               or p_subtype in ('appointment_request', 'appointment-request', 'new-booking', 'new-consultation', 'alternate_doctor_selected', 'reassigned') then
              if (v_caller_is_patient or v_caller_is_clinic_owner)
                and (v_recipient_is_assigned_doctor or v_recipient_is_clinic_owner)
                and (v_appt_record.appt_status not in ('cancelled', 'rejected')) then
                v_is_authorized := true;
              else
                raise exception 'Access denied: Appointment request notice requires active booking and valid participant roles';
              end if;

            -- Case E: General appointment communication between related parties (only assigned doctor, patient, or clinic owner)
            elsif p_type in ('appointment-reminder', 'appointment-note', 'appointment-chat', 'appointment', 'appointment_update') then
              if (v_appt_record.appt_status in ('cancelled', 'rejected')) then
                raise exception 'Access denied: Cannot dispatch communication for cancelled or rejected appointment';
              end if;
              if (v_caller_is_patient or v_caller_is_assigned_doctor or v_caller_is_clinic_owner)
                and (v_recipient_is_patient or v_recipient_is_assigned_doctor or v_recipient_is_clinic_owner) then
                v_is_authorized := true;
              else
                raise exception 'Access denied: Caller and recipient are not verified participants in this appointment';
              end if;
            else
              raise exception 'Access denied: Unsupported appointment notification type %', p_type;
            end if;
          end;
        end if;
      end if;
    end if;

    -- 5. Clinic-related notification (Clinic Owner <-> Associated Branch Doctors, NEVER Doctor <-> Doctor)
    if not v_is_authorized and p_metadata is not null and not v_has_appt_record then
      v_clinic_id_text := trim(coalesce(p_metadata->>'clinic_id', p_metadata->>'clinicId', ''));
      if v_clinic_id_text <> '' and v_clinic_id_text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
        v_clinic_id := v_clinic_id_text::uuid;
        if exists (
          select 1 from public.clinic c
          where c.clinic_id = v_clinic_id
            and (
              (
                c.owner_user_id = v_caller_id
                and (
                  (
                    p_recipient_doctor_id is not null
                    and v_matched_doctor_id = p_recipient_doctor_id
                    and v_matched_doctor_clinic_id = v_clinic_id
                  )
                  or (
                    p_recipient_doctor_id is null
                    and v_resolved_recipient_user_id is not null
                    and exists (
                      select 1 from public.clinic_doctor cd
                      where cd.clinic_id = v_clinic_id
                        and cd.user_id = v_resolved_recipient_user_id
                    )
                  )
                )
              )
              or
              (
                p_recipient_doctor_id is null
                and v_resolved_recipient_user_id is not null
                and c.owner_user_id = v_resolved_recipient_user_id
                and exists (
                  select 1 from public.clinic_doctor cd
                  where cd.clinic_id = v_clinic_id
                    and cd.user_id = v_caller_id
                )
              )
            )
        ) then
          v_is_authorized := true;
        end if;
      end if;
    end if;
  end if;

  if not v_is_authorized then
    raise exception 'Access denied: Caller % has no verified authorization to dispatch % notification to recipient %',
      v_caller_id, p_type, coalesce(p_recipient_user_id, p_recipient_doctor_id);
  end if;

  if p_title is null or trim(p_title) = '' then
    raise exception 'Notification title is required';
  end if;
  if p_message is null or trim(p_message) = '' then
    raise exception 'Notification message is required';
  end if;

  -- Now that authorization has succeeded, resolve p_recipient_doctor_id -> clinic_doctor.user_id
  if p_recipient_doctor_id is not null then
    if v_matched_doctor_user_id is not null then
      v_resolved_recipient_user_id := v_matched_doctor_user_id;
    else
      v_is_unlinked_invited_doctor := true;
      v_resolved_recipient_user_id := null;
    end if;
  end if;

  -- If the authorized recipient is an invited doctor whose user_id is still NULL,
  -- return NULL cleanly without inserting a broken foreign-key reference into user_notification.
  if v_is_unlinked_invited_doctor and v_resolved_recipient_user_id is null then
    return null;
  end if;

  if v_resolved_recipient_user_id is null
     or not exists (select 1 from public."user" u where u.user_id = v_resolved_recipient_user_id) then
    raise exception 'Access denied: Target recipient user account % does not exist', coalesce(v_resolved_recipient_user_id, p_recipient_user_id);
  end if;

  if p_metadata is not null then
    v_idempotency_key := trim(coalesce(p_metadata->>'idempotency_key', ''));
  end if;

  if v_has_appt_record and v_caller_role <> 'service_role' and not v_is_admin_caller then
    if p_type in ('appointment-confirmed', 'appointment-scheduled') or p_subtype in ('doctor-accepted', 'doctor-approved', 'confirmed') then
      if v_resolved_recipient_user_id = v_appt_record.patient_user_id then
        p_title := 'Confirmed Appointment';
      elsif v_resolved_recipient_user_id = v_appt_record.clinic_owner_user_id then
        p_title := 'Doctor Accepted Appointment';
      end if;
    elsif p_type in ('appointment-rejected', 'appointment-declined') or p_subtype in ('doctor-declined', 'schedule-conflict') then
      if v_resolved_recipient_user_id = v_appt_record.patient_user_id then
        p_title := 'Doctor Unavailable - Reassignment Required';
      elsif v_resolved_recipient_user_id = v_appt_record.clinic_owner_user_id then
        p_title := 'Doctor Declined Appointment';
      end if;
    elsif p_type in ('appointment-completed', 'consultation-completed') then
      p_title := 'Consultation Completed';
    end if;

    if v_idempotency_key is null or v_idempotency_key = '' then
      v_idempotency_key := 'appt_' || p_type || '_' || v_appt_record.appointment_id::text || '_' || v_resolved_recipient_user_id::text;
      p_metadata := jsonb_set(coalesce(p_metadata, '{}'::jsonb), '{idempotency_key}', to_jsonb(v_idempotency_key));
    end if;
  end if;

  insert into public.user_notification (
    user_id,
    title,
    body,
    message,
    type,
    subtype,
    metadata,
    created_at
  ) values (
    v_resolved_recipient_user_id,
    p_title,
    p_message,
    p_message,
    p_type,
    p_subtype,
    coalesce(p_metadata, '{}'::jsonb),
    least(coalesce(p_created_at, now()), now())
  )
  on conflict (user_id, ((metadata->>'idempotency_key')))
  where (metadata->>'idempotency_key') is not null
    and trim(metadata->>'idempotency_key') <> ''
  do nothing
  returning notif_id into v_notif_id;

  if v_notif_id is null and v_idempotency_key is not null and v_idempotency_key <> '' then
    select notif_id into v_notif_id
    from public.user_notification
    where user_id = v_resolved_recipient_user_id
      and (metadata->>'idempotency_key') = v_idempotency_key
    limit 1;
  end if;

  return v_notif_id;
end;
$function$;

revoke all on function public.dispatch_authorized_notification(uuid, text, text, text, text, jsonb, timestamptz, uuid) from public, anon;
grant execute on function public.dispatch_authorized_notification(uuid, text, text, text, text, jsonb, timestamptz, uuid) to authenticated, service_role;
