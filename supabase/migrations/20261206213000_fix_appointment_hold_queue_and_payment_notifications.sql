-- ============================================================================
-- Migration: Fix Appointment Hold Queue Number & Post-Payment Notifications
-- Timestamp: 2026-12-06 21:30:00
-- Target:    DermAI Supabase database
-- ============================================================================
-- Root Cause Addressed:
--   1. public.patient_appointment.queue_number carried `DEFAULT 1`, while
--      public.acquire_appointment_slot_hold() (updated in 20261121) omitted
--      queue_number from its INSERT column list. PostgreSQL supplied 1 for
--      unpaid pending_hold rows, causing trg_appointment_protect_payment to
--      raise ERR_HOLD_QUEUE on every booking attempt.
--   2. public.fulfill_appointment_payment_atomic() did not allocate the daily
--      queue_number on verified payment settlement or emit idempotent
--      post-payment patient/doctor notifications.
--
-- Safety Guarantees:
--   - Preserves trg_appointment_protect_payment (ERR_HOLD_QUEUE guard).
--   - Preserves doctor duty-schedule validation, slot availability, hold
--     expiration, payment-intent protection, and reconciliation logic.
--   - Preserves deadlock-free advisory lock order:
--       (slot_lock_key / doctor_slot_lock_key) -> appointment-day lock -> row lock.
--   - Uses existing public.user_notification table and existing unique index
--     idx_user_notification_idempotency (user_id, metadata->>'idempotency_key')
--     for strict per-appointment idempotency on verified payment only.
-- ============================================================================

-- 1. Remove unsafe DEFAULT 1 from public.patient_appointment.queue_number
--    (unpaid holds must keep queue_number NULL until verified settlement).
ALTER TABLE public.patient_appointment
  ALTER COLUMN queue_number DROP DEFAULT;

-- 2. Update public.acquire_appointment_slot_hold() to explicitly insert
--    queue_number = NULL while preserving all 20261121 schedule & hold guards.
CREATE OR REPLACE FUNCTION public.acquire_appointment_slot_hold(
  p_clinic_id uuid,
  p_doctor_id uuid DEFAULT NULL::uuid,
  p_date timestamp with time zone DEFAULT NULL::timestamp with time zone,
  p_time character varying DEFAULT NULL::character varying,
  p_batch_time character varying DEFAULT NULL::character varying,
  p_patient_name text DEFAULT NULL::text,
  p_patient_email text DEFAULT NULL::text,
  p_patient_contact text DEFAULT NULL::text,
  p_patient_address text DEFAULT NULL::text,
  p_patient_gender text DEFAULT NULL::text,
  p_patient_birthdate date DEFAULT NULL::date,
  p_emergency_contact_name text DEFAULT NULL::text,
  p_emergency_contact_phone text DEFAULT NULL::text,
  p_emergency_contact_relationship text DEFAULT NULL::text,
  p_notes text DEFAULT NULL::text,
  p_clinic_note text DEFAULT NULL::text,
  p_questionnaire_answers jsonb DEFAULT NULL::jsonb,
  p_skin_photo_url text DEFAULT NULL::text,
  p_ai_condition_name text DEFAULT NULL::text,
  p_ai_confidence numeric DEFAULT NULL::numeric,
  p_condition_id uuid DEFAULT NULL::uuid,
  p_primary_scan_id uuid DEFAULT NULL::uuid,
  p_hold_duration_minutes integer DEFAULT 10,
  p_user_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
declare
  v_auth_uid uuid;
  v_is_service_role boolean;
  v_is_admin boolean;
  v_user_id uuid;
  v_cal_date date;
  v_time_clean varchar(20);
  v_slot_start_min integer;
  v_lock_key bigint;
  v_slot_lock_key bigint;
  v_doc_row record;
  v_active record;
  v_consultation_fee decimal(10,2);
  v_clinic_name text;
  v_appt_id uuid;
  v_ref text;
  v_hold_expires_at timestamptz;
  v_now timestamptz;
begin
  -- 1. Security & authentication resolution
  v_auth_uid := auth.uid();
  v_is_service_role := (coalesce(auth.role(), '') = 'service_role');
  begin
    v_is_admin := public.is_admin();
  exception when others then
    v_is_admin := false;
  end;

  if v_auth_uid is not null then
    if p_user_id is not null and p_user_id <> v_auth_uid and not v_is_admin and not v_is_service_role then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_FORBIDDEN',
        'error', 'ERR_FORBIDDEN',
        'message', 'You cannot create an appointment hold for another patient.'
      );
    end if;
    v_user_id := coalesce(p_user_id, v_auth_uid);
  else
    if (v_is_service_role or v_is_admin) and p_user_id is not null then
      v_user_id := p_user_id;
    else
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_UNAUTHORIZED',
        'error', 'ERR_UNAUTHORIZED',
        'message', 'Authentication required to acquire an appointment slot hold.'
      );
    end if;
  end if;

  v_now := now();

  -- 2. Normalisation (Asia/Manila calendar date, database clock for expiry)
  v_cal_date := (p_date at time zone 'Asia/Manila')::date;
  v_time_clean := left(trim(coalesce(p_time, p_batch_time, '08:00')), 5);
  v_slot_start_min := public.parse_appointment_time_minutes(coalesce(p_time, p_batch_time, '08:00'), p_date);
  v_hold_expires_at := v_now + (coalesce(p_hold_duration_minutes, 10) * interval '1 minute');

  -- 3. Concurrency locks in deterministic ascending key order (LEAST -> GREATEST)
  v_lock_key := hashtext(concat(
    coalesce(p_clinic_id::text, ''),
    coalesce(p_doctor_id::text, 'unassigned'),
    v_cal_date::text,
    v_time_clean
  ));
  v_slot_lock_key := hashtext(concat(
    'slot-wide|',
    coalesce(p_clinic_id::text, ''),
    v_cal_date::text,
    v_time_clean
  ));
  perform pg_advisory_xact_lock(least(v_lock_key, v_slot_lock_key));
  if v_lock_key <> v_slot_lock_key then
    perform pg_advisory_xact_lock(greatest(v_lock_key, v_slot_lock_key));
  end if;

  -- 3B. Lock target doctor affiliation FOR SHARE and validate latest duty schedule (Full Appointment Duration)
  if p_doctor_id is not null then
    select
      cd.doctor_id,
      cd.doctor_name,
      cd.status,
      cd.duty_days,
      cd.duty_schedule,
      cd.duty_start_time,
      cd.duty_end_time
    into v_doc_row
    from public.clinic_doctor cd
    where cd.doctor_id = p_doctor_id
      and cd.clinic_id = p_clinic_id
    for share of cd;

    if v_doc_row.doctor_id is null or lower(coalesce(v_doc_row.status, 'active')) = 'inactive' then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_OUTSIDE_DOCTOR_SCHEDULE',
        'error', 'ERR_OUTSIDE_DOCTOR_SCHEDULE',
        'message', 'The selected doctor is not active or available at this clinic branch.'
      );
    end if;

    if not public.is_slot_within_doctor_duty_schedule(
      v_doc_row.duty_days,
      v_doc_row.duty_schedule,
      v_doc_row.duty_start_time,
      v_doc_row.duty_end_time,
      v_cal_date,
      v_slot_start_min,
      null,
      null,
      null,
      30
    ) then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_OUTSIDE_DOCTOR_SCHEDULE',
        'error', 'ERR_OUTSIDE_DOCTOR_SCHEDULE',
        'message', 'This doctor''s duty schedule was recently updated and the selected consultation slot is no longer within their available duty hours. Please select another available time.'
      );
    end if;
  end if;

  -- 4. Reap genuinely EXPIRED holds (database clock)
  -- Holds with active external payment intents (pi_...) are protected and not reaped here
  begin
    perform set_config('app.internal_payment_context', 'true', true);

    with expired_candidates as (
      select appointment_id
      from public.patient_appointment
      where clinic_id = p_clinic_id
        and ((date at time zone 'Asia/Manila')::date = v_cal_date)
        and (left(trim(coalesce(time, batch_time, '')), 5) = v_time_clean)
        and (
          p_doctor_id is null
          or assigned_doctor_id is null
          or assigned_doctor_id = p_doctor_id
        )
        and status not in ('cancelled', 'rejected')
        and (
          (payment_status = 'failed' and payment_hold_expires_at is not null and payment_hold_expires_at <= v_now)
          or (
            payment_status = 'pending_hold'
            and payment_hold_expires_at is not null
            and payment_hold_expires_at <= v_now
            and (payment_reference is null or payment_reference like 'SIM-%')
          )
          or (
            payment_status in ('pending_hold', 'failed')
            and payment_hold_expires_at is not null
            and payment_hold_expires_at <= (v_now - interval '1 hour')
          )
          or payment_status in ('expired', 'cancelled')
        )
      order by appointment_id
      for update
    )
    update public.patient_appointment pa
    set status = 'cancelled',
        payment_status = case
          when pa.payment_status = 'cancelled' then 'cancelled'
          else 'expired'
        end,
        clinic_note = case
          when pa.payment_status in ('pending_hold', 'failed')
            then coalesce(pa.clinic_note || ' | ', '') || 'Expired hold released by subsequent booking attempt.'
          else pa.clinic_note
        end
    from expired_candidates ec
    where pa.appointment_id = ec.appointment_id;

    perform set_config('app.internal_payment_context', '', true);
  exception when others then
    perform set_config('app.internal_payment_context', '', true);
    raise;
  end;

  -- 5. Evaluate ALL remaining active occupants of this slot
  select appointment_id, user_id, payment_status, payment_hold_expires_at,
         payment_reference, payment_amount, assigned_doctor_id
  into v_active
  from public.patient_appointment
  where clinic_id = p_clinic_id
    and ((date at time zone 'Asia/Manila')::date = v_cal_date)
    and (left(trim(coalesce(time, batch_time, '')), 5) = v_time_clean)
    and (
      p_doctor_id is null
      or assigned_doctor_id is null
      or assigned_doctor_id = p_doctor_id
    )
    and status not in ('cancelled', 'rejected')
    and (doctor_status is null or doctor_status <> 'rejected')
    and coalesce(payment_status, 'paid') not in ('expired', 'cancelled')
    and not (
      (payment_status = 'failed' and payment_hold_expires_at is not null and payment_hold_expires_at <= v_now)
      or (
        payment_status = 'pending_hold'
        and payment_hold_expires_at is not null
        and payment_hold_expires_at <= v_now
        and (payment_reference is null or payment_reference like 'SIM-%')
      )
      or (
        payment_status in ('pending_hold', 'failed')
        and payment_hold_expires_at is not null
        and payment_hold_expires_at <= (v_now - interval '1 hour')
      )
    )
  order by
    case when coalesce(payment_status, 'paid') not in ('pending_hold', 'failed') then 0 else 1 end,
    case
      when user_id is distinct from v_user_id
        or (assigned_doctor_id is distinct from p_doctor_id)
        then 0
      else 1
    end,
    created_at desc
  limit 1;

  if v_active.appointment_id is not null then
    -- A. Idempotent retry: SAME user, SAME doctor scope, still-active hold
    if v_active.user_id = v_user_id
       and v_active.payment_status in ('pending_hold', 'failed')
       and (
         v_active.payment_hold_expires_at is null
         or v_active.payment_hold_expires_at > v_now
         or (v_active.payment_reference is not null and v_active.payment_reference not like 'SIM-%')
       )
       and (v_active.assigned_doctor_id is not distinct from p_doctor_id) then
      select name into v_clinic_name from public.clinic where clinic_id = p_clinic_id;
      return jsonb_build_object(
        'success', true,
        'appointment_id', v_active.appointment_id,
        'payment_reference', coalesce(v_active.payment_reference, 'SIM-HOLD-' || upper(to_char(v_now, 'YYYYMMDD'))),
        'payment_amount', coalesce(v_active.payment_amount, 500.00),
        'fee', coalesce(v_active.payment_amount, 500.00),
        'currency', 'PHP',
        'hold_expires_at', v_active.payment_hold_expires_at,
        'hold_duration_minutes', coalesce(p_hold_duration_minutes, 10),
        'payment_status', v_active.payment_status,
        'clinic_name', coalesce(v_clinic_name, 'Clinic'),
        'is_existing_hold', true
      );
    end if;

    -- B. Anything else is a hard conflict; never release or alter another patient's hold
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_SLOT_UNAVAILABLE',
      'error', 'ERR_SLOT_UNAVAILABLE',
      'message', 'This consultation slot has just been reserved by another patient. Please select another available time.'
    );
  end if;

  -- 6. Authoritative consultation fee and clinic name
  select coalesce(consultation_fee, 500.00), name
  into v_consultation_fee, v_clinic_name
  from public.clinic
  where clinic_id = p_clinic_id;

  if v_consultation_fee is null then
    v_consultation_fee := 500.00;
  end if;

  v_ref := 'SIM-HOLD-' || upper(to_char(v_now, 'YYYYMMDD')) || '-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));

  -- 7. Insert the new temporary hold with explicit queue_number = NULL
  begin
    perform set_config('app.internal_payment_context', 'true', true);

    insert into public.patient_appointment (
      clinic_id, assigned_doctor_id, user_id, date, time, batch_time,
      status, doctor_status, queue_number, schedule_sent_to_doctor, check_in_status,
      patient_name, patient_email, patient_contact, patient_address,
      patient_gender, patient_birthdate, emergency_contact_name,
      emergency_contact_phone, emergency_contact_relationship, notes,
      clinic_note, questionnaire_answers, skin_photo_url, ai_condition_name,
      ai_confidence, condition_id, primary_scan_id, payment_status,
      payment_amount, payment_reference, payment_hold_expires_at, created_at
    ) values (
      p_clinic_id, p_doctor_id, v_user_id, p_date, v_time_clean, v_time_clean,
      'pending', 'pending-review', null, false, 'scheduled',
      p_patient_name, p_patient_email, p_patient_contact, p_patient_address,
      p_patient_gender, p_patient_birthdate, p_emergency_contact_name,
      p_emergency_contact_phone, p_emergency_contact_relationship, p_notes,
      coalesce(p_clinic_note, 'Temporary slot hold acquired pending upfront payment.'),
      p_questionnaire_answers, p_skin_photo_url, p_ai_condition_name,
      p_ai_confidence, p_condition_id, p_primary_scan_id, 'pending_hold',
      v_consultation_fee, v_ref, v_hold_expires_at, v_now
    )
    returning appointment_id into v_appt_id;

    perform set_config('app.internal_payment_context', '', true);
  exception when others then
    perform set_config('app.internal_payment_context', '', true);
    raise;
  end;

  return jsonb_build_object(
    'success', true,
    'appointment_id', v_appt_id,
    'payment_reference', v_ref,
    'payment_amount', v_consultation_fee,
    'fee', v_consultation_fee,
    'currency', 'PHP',
    'hold_expires_at', v_hold_expires_at,
    'hold_duration_minutes', coalesce(p_hold_duration_minutes, 10),
    'payment_status', 'pending_hold',
    'clinic_name', coalesce(v_clinic_name, 'Clinic')
  );
end;
$function$;

REVOKE ALL ON FUNCTION public.acquire_appointment_slot_hold(
  uuid, uuid, timestamptz, varchar, varchar, text, text, text, text, text, date,
  text, text, text, text, text, jsonb, text, text, decimal, uuid, uuid, integer, uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.acquire_appointment_slot_hold(
  uuid, uuid, timestamptz, varchar, varchar, text, text, text, text, text, date,
  text, text, text, text, text, jsonb, text, text, decimal, uuid, uuid, integer, uuid
) TO authenticated, service_role;

-- 3. Update public.fulfill_appointment_payment_atomic() to:
--    a) Allocate daily queue_number upon verified settlement using the exact
--       confirm_appointment_payment() rule (clinic_id + assigned_doctor_id +
--       Asia/Manila date, serialized via appointment-day advisory lock).
--    b) Clear payment_hold_expires_at when transitioning to 'paid'.
--    c) Emit idempotent patient & assigned-doctor notifications into
--       public.user_notification ONLY on the single marked_paid transition
--       (never on pending_hold, failed, cancelled, expired, reconciliation,
--       or idempotent_skip replays).
CREATE OR REPLACE FUNCTION public.fulfill_appointment_payment_atomic(
  p_paymongo_payment_id text,
  p_payment_intent_id text,
  p_appointment_id uuid,
  p_user_id uuid,
  p_amount numeric,
  p_payment_method text DEFAULT 'gcash'::text,
  p_currency text DEFAULT 'PHP'::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
declare
  v_slot_meta record;
  v_appt record;
  v_existing_pay record;
  v_conflict_appt_id uuid;
  v_now timestamptz := now();
  v_is_expired boolean;
  v_pay_summary text;
  v_recon_note text;
  v_target_user_id uuid;
  v_is_overpayment boolean := false;
  v_overpayment_diff decimal := 0.00;
  v_earned_fee decimal := 0.00;
  v_clinic_name text;
  v_doctor_name text;
  v_doctor_user_id uuid;
  v_cal_date date;
  v_time_clean varchar(20);
  v_locked_cal_date date;
  v_locked_time_clean varchar(20);
  v_lock_key bigint;
  v_slot_lock_key bigint;
  v_day_lock_key bigint;
  v_locked_first boolean;
  v_locked_second boolean;
  v_locked_day boolean;
  v_queue integer;
  v_updated_rows integer := 0;
  v_patient_idem_key text;
  v_doctor_idem_key text;
  v_patient_body text;
  v_doctor_body text;
begin
  -- 1. Strict Security Barrier: Callable strictly by service_role or active platform administrators
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'message', 'Unauthorized: Only service_role or admin can execute atomic payment fulfillment.'
    );
  end if;

  if p_paymongo_payment_id is null or p_appointment_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'message', 'Missing required parameters: paymongo_payment_id and appointment_id are mandatory.'
    );
  end if;

  -- 1B. Currency Validation: Reject any currency other than PHP
  if upper(coalesce(p_currency, 'PHP')) <> 'PHP' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_CURRENCY',
      'message', 'Unsupported currency: ' || p_currency || '. Only PHP is accepted for consultation payments.'
    );
  end if;

  -- 2A. Pre-read slot coordinates to acquire advisory locks BEFORE the row lock.
  --     Lock order matches acquire_appointment_slot_hold() + guard_appointment_hold_availability()
  --     and serializes queue allocation with confirm_appointment_payment():
  --       1. Slot locks (LEAST -> GREATEST)
  --       2. Appointment-day queue lock
  --       3. Row lock (SELECT ... FOR UPDATE)
  select appointment_id, clinic_id, assigned_doctor_id, date, time, batch_time
  into v_slot_meta
  from public.patient_appointment
  where appointment_id = p_appointment_id;

  if v_slot_meta.appointment_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_NOT_FOUND',
      'message', 'Appointment not found.'
    );
  end if;

  v_cal_date := (v_slot_meta.date at time zone 'Asia/Manila')::date;
  v_time_clean := left(trim(coalesce(v_slot_meta.time, v_slot_meta.batch_time, '08:00')), 5);
  v_lock_key := hashtext(concat(
    coalesce(v_slot_meta.clinic_id::text, ''),
    coalesce(v_slot_meta.assigned_doctor_id::text, 'unassigned'),
    v_cal_date::text,
    v_time_clean
  ));
  v_slot_lock_key := hashtext(concat(
    'slot-wide|',
    coalesce(v_slot_meta.clinic_id::text, ''),
    v_cal_date::text,
    v_time_clean
  ));
  v_day_lock_key := hashtextextended(
    'appointment-day:' || coalesce(v_slot_meta.clinic_id::text, '') || ':' ||
    coalesce(v_slot_meta.assigned_doctor_id::text, 'unassigned') || ':' ||
    coalesce(v_cal_date::text, 'none'),
    0
  );

  perform pg_advisory_xact_lock(least(v_lock_key, v_slot_lock_key));
  if v_lock_key <> v_slot_lock_key then
    perform pg_advisory_xact_lock(greatest(v_lock_key, v_slot_lock_key));
  end if;
  perform pg_advisory_xact_lock(v_day_lock_key);

  -- 2B. Lock appointment row with SELECT ... FOR UPDATE to serialize concurrent fulfillment/cancellation
  select appointment_id, user_id, clinic_id, payment_status, status, clinic_note,
         payment_hold_expires_at, payment_amount, patient_name, patient_email,
         date, time, batch_time, assigned_doctor_id, payment_reference, doctor_status,
         queue_number
  into v_appt
  from public.patient_appointment
  where appointment_id = p_appointment_id
  for update;

  if v_appt.appointment_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_NOT_FOUND',
      'message', 'Appointment not found.'
    );
  end if;

  -- Verify locked row coordinates still match the pre-read slot coordinates.
  -- If they changed concurrently between 2A and 2B, acquire the updated advisory locks
  -- non-blockingly in deterministic order (or abort with serialization_failure if contended)
  -- so we never block on an advisory lock while already holding a row lock.
  v_locked_cal_date := (v_appt.date at time zone 'Asia/Manila')::date;
  v_locked_time_clean := left(trim(coalesce(v_appt.time, v_appt.batch_time, '08:00')), 5);

  if v_appt.clinic_id is distinct from v_slot_meta.clinic_id
     or v_appt.assigned_doctor_id is distinct from v_slot_meta.assigned_doctor_id
     or v_locked_cal_date is distinct from v_cal_date
     or v_locked_time_clean is distinct from v_time_clean then
    v_cal_date := v_locked_cal_date;
    v_time_clean := v_locked_time_clean;
    v_lock_key := hashtext(concat(
      coalesce(v_appt.clinic_id::text, ''),
      coalesce(v_appt.assigned_doctor_id::text, 'unassigned'),
      v_cal_date::text,
      v_time_clean
    ));
    v_slot_lock_key := hashtext(concat(
      'slot-wide|',
      coalesce(v_appt.clinic_id::text, ''),
      v_cal_date::text,
      v_time_clean
    ));
    v_day_lock_key := hashtextextended(
      'appointment-day:' || coalesce(v_appt.clinic_id::text, '') || ':' ||
      coalesce(v_appt.assigned_doctor_id::text, 'unassigned') || ':' ||
      coalesce(v_cal_date::text, 'none'),
      0
    );
    v_locked_first := pg_try_advisory_xact_lock(least(v_lock_key, v_slot_lock_key));
    if v_lock_key <> v_slot_lock_key then
      v_locked_second := pg_try_advisory_xact_lock(greatest(v_lock_key, v_slot_lock_key));
    else
      v_locked_second := true;
    end if;
    v_locked_day := pg_try_advisory_xact_lock(v_day_lock_key);

    if not (v_locked_first and v_locked_second and v_locked_day) then
      raise exception using
        errcode = '40001',
        message = 'ERR_CONCURRENT_SLOT_CHANGE: Appointment slot coordinates changed concurrently; retry payment fulfillment.';
    end if;
  end if;

  -- 2C. Authoritative Clinic and Doctor Resolution
  select name into v_clinic_name from public.clinic where clinic_id = v_appt.clinic_id;
  if v_appt.assigned_doctor_id is not null then
    select doctor_name, user_id
    into v_doctor_name, v_doctor_user_id
    from public.clinic_doctor
    where doctor_id = v_appt.assigned_doctor_id
      and clinic_id = v_appt.clinic_id;
  end if;

  -- 3. Validate ownership and payment amount
  if v_appt.user_id is not null and p_user_id is not null and v_appt.user_id <> p_user_id then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_USER_MISMATCH',
      'message', 'Payment user does not match trusted appointment owner.'
    );
  end if;

  v_target_user_id := coalesce(v_appt.user_id, p_user_id);
  if v_target_user_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_USER_REQUIRED',
      'message', 'Cannot fulfill payment: user_id is missing from both appointment record and payment payload.'
    );
  end if;

  -- 3B. Fee Completeness & Overpayment Logic
  v_earned_fee := coalesce(v_appt.payment_amount, p_amount);
  if v_appt.payment_amount is not null and v_appt.payment_amount > 0 then
    if p_amount < v_appt.payment_amount then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INSUFFICIENT_AMOUNT',
        'message', 'Captured amount ₱' || p_amount::text || ' is less than required appointment fee ₱' || v_appt.payment_amount::text
      );
    elsif (p_amount - v_appt.payment_amount) > 0.01 then
      v_is_overpayment := true;
      v_overpayment_diff := p_amount - v_appt.payment_amount;
      v_earned_fee := v_appt.payment_amount;
    end if;
  end if;

  -- 3C. Cross-Appointment Reference Isolation Guard
  if exists (
    select 1 from public.patient_appointment
    where payment_reference = p_paymongo_payment_id
      and appointment_id <> p_appointment_id
  ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTEGRITY_MISMATCH',
      'message', 'Payment reference already associated with another appointment.'
    );
  end if;

  -- 4. Check existing payment in user_payment for idempotency and reference isolation
  select payment_id, status, appointment_id, user_id, amount
  into v_existing_pay
  from public.user_payment
  where paymongo_payment_id = p_paymongo_payment_id;

  -- Reuse the processing row created during checkout.
  IF v_existing_pay.payment_id IS NULL
     AND p_payment_intent_id IS NOT NULL THEN

    SELECT payment_id, status, appointment_id, user_id, amount
    INTO v_existing_pay
    FROM public.user_payment
    WHERE paymongo_payment_intent_id = p_payment_intent_id
      AND appointment_id = p_appointment_id
      AND user_id = v_target_user_id
      AND status = 'processing'
    ORDER BY payment_date DESC
    LIMIT 1;

  END IF;

  if v_existing_pay.payment_id is not null then
    if v_existing_pay.appointment_id is not null and v_existing_pay.appointment_id <> p_appointment_id then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INTEGRITY_MISMATCH',
        'message', 'Payment reference already associated with a different appointment.'
      );
    end if;
    if v_target_user_id is not null and v_existing_pay.user_id is not null and v_existing_pay.user_id <> v_target_user_id then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INTEGRITY_MISMATCH',
        'message', 'Payment reference already associated with a different user.'
      );
    end if;
  end if;

  -- 5. Idempotency Check: Appointment already paid (never re-allocate queue or re-notify)
  if v_appt.payment_status = 'paid' then
    return jsonb_build_object(
      'success', true,
      'action', 'idempotent_skip',
      'status', 'paid',
      'appointment_id', p_appointment_id,
      'clinic_id', v_appt.clinic_id,
      'clinic_name', coalesce(v_clinic_name, 'DermAI Partner Clinic'),
      'doctor_name', coalesce(v_doctor_name, 'Attending Dermatologist'),
      'patient_email', v_appt.patient_email,
      'patient_name', v_appt.patient_name,
      'appointment_date', v_appt.date,
      'appointment_time', coalesce(v_appt.time, v_appt.batch_time),
      'queue_number', v_appt.queue_number,
      'earned_fee', v_earned_fee,
      'captured_amount', p_amount,
      'payment_reference', coalesce(v_appt.payment_reference, p_paymongo_payment_id)
    );
  end if;

  -- 6A. Evaluate Hold Expiration & Cancellation State (database clock)
  v_is_expired := (
    v_appt.payment_status = 'expired'
    or (
      v_appt.payment_status in ('pending_hold', 'failed')
      and v_appt.payment_hold_expires_at is not null
      and v_appt.payment_hold_expires_at <= v_now
    )
  );

  if v_appt.payment_status = 'cancelled' or v_appt.status = 'cancelled' or v_is_expired then
    v_recon_note := coalesce(v_appt.clinic_note || ' | ', '') ||
      '[RECONCILIATION REQUIRED] Captured ₱' || p_amount::text || ' via ' || p_payment_method ||
      ' (Ref: ' || p_paymongo_payment_id || ') after hold was ' ||
      case when v_is_expired then 'expired' else coalesce(v_appt.payment_status, 'cancelled') end ||
      '. Slot was not reactivated.';

    begin
      perform set_config('app.internal_payment_context', 'true', true);

      update public.patient_appointment
      set payment_reference = p_paymongo_payment_id,
          status = case
            when v_is_expired then 'cancelled'
            else status
          end,
          payment_status = case
            when payment_status = 'cancelled' then 'cancelled'
            when v_is_expired then 'expired'
            else payment_status
          end,
          clinic_note = v_recon_note
      where appointment_id = p_appointment_id;

      perform set_config('app.internal_payment_context', '', true);
    exception when others then
      perform set_config('app.internal_payment_context', '', true);
      raise;
    end;

    if v_existing_pay.payment_id is not null then
      update public.user_payment
      set status = 'reconciliation_required',
          amount = p_amount
      where payment_id = v_existing_pay.payment_id;
    else
      insert into public.user_payment (
        amount,
        payment_date, method, status, user_id,
        reference_number, paymongo_payment_id, paymongo_payment_intent_id,
        appointment_id, clinic_id, payment_type
      ) values (
        p_amount,
        v_now, p_payment_method, 'reconciliation_required', v_target_user_id,
        p_paymongo_payment_id, p_paymongo_payment_id, p_payment_intent_id,
        p_appointment_id, v_appt.clinic_id, 'appointment_consultation'
      );
    end if;

    insert into public.system_audit_log (
      user_id, user_type, log_type, action, target, details, performer_name
    ) values (
      v_target_user_id,
      'patient',
      'appointment',
      case when v_is_expired then 'Payment Captured On Expired Appointment' else 'Payment Captured On Cancelled Appointment' end,
      'Appointment #' || p_appointment_id::text,
      'Payment ' || p_paymongo_payment_id || ' (₱' || p_amount::text || ') captured for appointment ' || p_appointment_id::text || ' after hold was ' || case when v_is_expired then 'expired' else 'cancelled' end || '. Flagged for administrative reconciliation.',
      'Database Atomic Payment RPC'
    );

    return jsonb_build_object(
      'success', true,
      'action', 'reconciliation_required',
      'status', case when v_is_expired then 'expired' else 'cancelled' end,
      'appointment_id', p_appointment_id
    );
  end if;

  -- 6B. Slot-Level Concurrency & Anti-Collision Barrier (doctor + unassigned aware, excluding doctor-rejected rows)
  select appointment_id into v_conflict_appt_id
  from public.patient_appointment
  where clinic_id = v_appt.clinic_id
    and (
      v_appt.assigned_doctor_id is null
      or assigned_doctor_id is null
      or assigned_doctor_id = v_appt.assigned_doctor_id
    )
    and ((date at time zone 'Asia/Manila')::date = (v_appt.date at time zone 'Asia/Manila')::date)
    and (left(trim(coalesce(time, batch_time, '')), 5) = left(trim(coalesce(v_appt.time, v_appt.batch_time, '')), 5))
    and payment_status in ('paid', 'exempt')
    and status not in ('cancelled', 'rejected')
    and (doctor_status is null or doctor_status <> 'rejected')
    and appointment_id <> p_appointment_id
  limit 1;

  if v_conflict_appt_id is not null then
    v_recon_note := coalesce(v_appt.clinic_note || ' | ', '') ||
      '[RECONCILIATION REQUIRED] Captured ₱' || p_amount::text || ' via ' || p_payment_method ||
      ' (Ref: ' || p_paymongo_payment_id || ') but slot was already booked by appointment ' || v_conflict_appt_id::text ||
      '. Slot was not double-booked.';

    begin
      perform set_config('app.internal_payment_context', 'true', true);

      update public.patient_appointment
      set payment_reference = p_paymongo_payment_id,
          status = 'cancelled',
          payment_status = 'cancelled',
          clinic_note = v_recon_note
      where appointment_id = p_appointment_id;

      perform set_config('app.internal_payment_context', '', true);
    exception when others then
      perform set_config('app.internal_payment_context', '', true);
      raise;
    end;

    if v_existing_pay.payment_id is not null then
      update public.user_payment
      set status = 'reconciliation_required',
          amount = p_amount
      where payment_id = v_existing_pay.payment_id;
    else
      insert into public.user_payment (
        amount,
        payment_date, method, status, user_id,
        reference_number, paymongo_payment_id, paymongo_payment_intent_id,
        appointment_id, clinic_id, payment_type
      ) values (
        p_amount,
        v_now, p_payment_method, 'reconciliation_required', v_target_user_id,
        p_paymongo_payment_id, p_paymongo_payment_id, p_payment_intent_id,
        p_appointment_id, v_appt.clinic_id, 'appointment_consultation'
      );
    end if;

    insert into public.system_audit_log (
      user_id, user_type, log_type, action, target, details, performer_name
    ) values (
      v_target_user_id,
      'patient',
      'appointment',
      'Payment Captured On Colliding Appointment Slot',
      'Appointment #' || p_appointment_id::text,
      'Payment ' || p_paymongo_payment_id || ' (₱' || p_amount::text || ') was captured for appointment ' || p_appointment_id::text || ', but slot was already booked by appointment ' || v_conflict_appt_id::text || '. Slot collision prevented and payment routed to reconciliation.',
      'Database Atomic Payment RPC'
    );

    return jsonb_build_object(
      'success', true,
      'action', 'reconciliation_required',
      'status', 'cancelled',
      'appointment_id', p_appointment_id,
      'conflict_appointment_id', v_conflict_appt_id,
      'message', 'Slot was already confirmed by another appointment. Payment routed to reconciliation.'
    );
  end if;

  -- 7. NORMAL FULFILLMENT BRANCH (Atomic)
  --    Enforce unpaid-hold queue invariant and allocate daily queue number using
  --    the exact trusted confirm_appointment_payment() rule.
  if v_appt.queue_number is not null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_HOLD_QUEUE',
      'message', 'Held appointment already has a queue number.'
    );
  end if;

  select coalesce(max(queue_number), 0) + 1
  into v_queue
  from public.patient_appointment
  where clinic_id = v_appt.clinic_id
    and assigned_doctor_id is not distinct from v_appt.assigned_doctor_id
    and (date at time zone 'Asia/Manila')::date = v_cal_date
    and queue_number > 0;

  v_pay_summary := coalesce(v_appt.clinic_note || ' | ', '') || 'Paid Online (' || p_payment_method || ' Ref: ' || p_paymongo_payment_id || ')';

  if v_is_overpayment then
    v_pay_summary := v_pay_summary || ' | [OVERPAYMENT DETECTED] Excess: ₱' || v_overpayment_diff::text || ' (Captured ₱' || p_amount::text || ' vs Expected ₱' || v_appt.payment_amount::text || '). Requires clinic review/refund.';

    insert into public.system_audit_log (
      user_id, user_type, log_type, action, target, details, performer_name
    ) values (
      v_target_user_id,
      'patient',
      'appointment',
      'Consultation Payment Overpayment Detected',
      'Appointment #' || p_appointment_id::text,
      'Appointment ' || p_appointment_id::text || ' received overpayment of ₱' || v_overpayment_diff::text || ' (captured ₱' || p_amount::text || ' vs expected ₱' || v_appt.payment_amount::text || ').',
      'Database Atomic Payment RPC'
    );
  end if;

  begin
    perform set_config('app.internal_payment_context', 'true', true);

    update public.patient_appointment
    set payment_status = 'paid',
        payment_reference = p_paymongo_payment_id,
        payment_amount = v_earned_fee,
        paid_at = v_now,
        payment_hold_expires_at = null,
        queue_number = v_queue,
        clinic_note = v_pay_summary,
        status = case
          when coalesce(doctor_status, 'pending-review') = 'approved'
            then 'confirmed'
          else 'pending'
        end,
        schedule_sent_to_doctor = true,
        doctor_status = coalesce(doctor_status, 'pending-review')
    where appointment_id = p_appointment_id
      and payment_status in ('pending_hold', 'failed');

    get diagnostics v_updated_rows = row_count;

    perform set_config('app.internal_payment_context', '', true);
  exception when others then
    perform set_config('app.internal_payment_context', '', true);
    raise;
  end;

  if v_existing_pay.payment_id is not null then
    update public.user_payment
    set status = 'success',
        amount = p_amount,
        reference_number = p_paymongo_payment_id,
        paymongo_payment_id = p_paymongo_payment_id,
        paymongo_payment_intent_id = coalesce(
          p_payment_intent_id,
          paymongo_payment_intent_id
        ),
        appointment_id = p_appointment_id,
        user_id = v_target_user_id,
        clinic_id = v_appt.clinic_id
    where payment_id = v_existing_pay.payment_id;
  else
    insert into public.user_payment (
      amount,
      payment_date, method, status, user_id,
      reference_number, paymongo_payment_id, paymongo_payment_intent_id,
      appointment_id, clinic_id, payment_type
    ) values (
      p_amount,
      v_now, p_payment_method, 'success', v_target_user_id,
      p_paymongo_payment_id, p_paymongo_payment_id, p_payment_intent_id,
      p_appointment_id, v_appt.clinic_id, 'appointment_consultation'
    );
  end if;

  -- 7B. Idempotent Post-Payment Notifications (ONLY on first verified paid transition).
  --     Uses existing public.user_notification table and existing unique index
  --     idx_user_notification_idempotency (user_id, metadata->>'idempotency_key').
  --     Wrapped in an exception handler so notification errors can never roll back verified payment.
  if v_updated_rows = 1 then
    begin
      v_patient_idem_key := 'appointment_payment_confirmed:' || p_appointment_id::text;
      v_patient_body := 'Your consultation payment of ₱' ||
        trim(to_char(v_earned_fee, 'FM999,999,990.00')) || ' for ' ||
        coalesce(v_clinic_name, 'the clinic') || ' on ' ||
        to_char(v_cal_date, 'Mon DD, YYYY') || ' at ' || v_time_clean ||
        ' has been verified (Queue #' || v_queue::text || '). Your doctor will review your appointment.';

      if not exists (
        select 1
        from public.user_notification
        where user_id = v_target_user_id
          and metadata ->> 'idempotency_key' = v_patient_idem_key
      ) then
        begin
          insert into public.user_notification (
            user_id, clinic_id, patient_id, type, subtype, title, body, message,
            metadata, is_read, created_at
          ) values (
            v_target_user_id,
            v_appt.clinic_id,
            v_target_user_id,
            'appointment-scheduled',
            'payment_confirmed',
            'Payment Received & Appointment Booked',
            v_patient_body,
            v_patient_body,
            jsonb_build_object(
              'idempotency_key', v_patient_idem_key,
              'appointment_id', p_appointment_id,
              'clinic_id', v_appt.clinic_id,
              'clinic_name', coalesce(v_clinic_name, 'DermAI Partner Clinic'),
              'doctor_id', v_appt.assigned_doctor_id,
              'doctor_name', coalesce(v_doctor_name, 'Attending Dermatologist'),
              'queue_number', v_queue,
              'payment_reference', p_paymongo_payment_id,
              'amount', v_earned_fee,
              'category', 'appointment',
              'link', '/patient/appointments'
            ),
            false,
            v_now
          );
        exception when unique_violation then
          null;
        end;
      end if;

      if v_doctor_user_id is not null then
        v_doctor_idem_key := 'doc_appt_req_' || p_appointment_id::text || '_' ||
          coalesce(v_appt.assigned_doctor_id::text, v_doctor_user_id::text);
        v_doctor_body := 'A new paid patient appointment has been assigned to you for review.';

        if not exists (
          select 1
          from public.user_notification
          where user_id = v_doctor_user_id
            and metadata ->> 'idempotency_key' = v_doctor_idem_key
        ) then
          begin
            insert into public.user_notification (
              user_id, clinic_id, patient_id, type, subtype, title, body, message,
              metadata, is_read, created_at
            ) values (
              v_doctor_user_id,
              v_appt.clinic_id,
              v_target_user_id,
              'appointment_request',
              'appointment_request',
              'To Review New Appointment',
              v_doctor_body,
              v_doctor_body,
              jsonb_build_object(
                'idempotency_key', v_doctor_idem_key,
                'appointment_id', p_appointment_id,
                'appointmentId', p_appointment_id,
                'clinic_id', v_appt.clinic_id,
                'clinicId', v_appt.clinic_id,
                'clinic_name', coalesce(v_clinic_name, 'Clinic'),
                'branch_name', coalesce(v_clinic_name, 'Clinic'),
                'patient_id', v_target_user_id,
                'patientId', v_target_user_id,
                'patient_name', coalesce(v_appt.patient_name, 'Patient'),
                'queue_number', v_queue,
                'category', 'appointment',
                'type', 'appointment_request',
                'link', '/doctor/clinics/' || v_appt.clinic_id::text || '/patients/' || v_target_user_id::text || '?appointmentId=' || p_appointment_id::text
              ),
              false,
              v_now
            );
          exception when unique_violation then
            null;
          end;
        end if;
      end if;
    exception when others then
      raise warning 'Optional post-payment booking notification failed (SQLSTATE %): %', SQLSTATE, SQLERRM;
    end;
  end if;

  return jsonb_build_object(
    'success', true,
    'action', 'marked_paid',
    'status', 'paid',
    'appointment_id', p_appointment_id,
    'clinic_id', v_appt.clinic_id,
    'clinic_name', coalesce(v_clinic_name, 'DermAI Partner Clinic'),
    'doctor_name', coalesce(v_doctor_name, 'Attending Dermatologist'),
    'patient_email', v_appt.patient_email,
    'patient_name', v_appt.patient_name,
    'appointment_date', v_appt.date,
    'appointment_time', coalesce(v_appt.time, v_appt.batch_time),
    'queue_number', v_queue,
    'is_overpayment', v_is_overpayment,
    'overpayment_amount', v_overpayment_diff,
    'earned_fee', v_earned_fee,
    'captured_amount', p_amount,
    'payment_reference', p_paymongo_payment_id
  );
end;
$function$;

REVOKE ALL ON FUNCTION public.fulfill_appointment_payment_atomic(
  text, text, uuid, uuid, numeric, text, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fulfill_appointment_payment_atomic(
  text, text, uuid, uuid, numeric, text, text
) TO authenticated, service_role;
