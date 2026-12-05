-- ============================================================================
-- DermAI Clean Database Rebuild — Step 03: Core Functions & Production RPCs
-- Includes sanitized production functions (no hardcoded old project URLs)
-- plus doctor contact/linking and alternate-doctor/queue RPCs.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.acquire_appointment_slot_hold(p_clinic_id uuid, p_doctor_id uuid DEFAULT NULL::uuid, p_date timestamp with time zone DEFAULT NULL::timestamp with time zone, p_time character varying DEFAULT NULL::character varying, p_batch_time character varying DEFAULT NULL::character varying, p_patient_name text DEFAULT NULL::text, p_patient_email text DEFAULT NULL::text, p_patient_contact text DEFAULT NULL::text, p_patient_address text DEFAULT NULL::text, p_patient_gender text DEFAULT NULL::text, p_patient_birthdate date DEFAULT NULL::date, p_emergency_contact_name text DEFAULT NULL::text, p_emergency_contact_phone text DEFAULT NULL::text, p_emergency_contact_relationship text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_clinic_note text DEFAULT NULL::text, p_questionnaire_answers jsonb DEFAULT NULL::jsonb, p_skin_photo_url text DEFAULT NULL::text, p_ai_condition_name text DEFAULT NULL::text, p_ai_confidence numeric DEFAULT NULL::numeric, p_condition_id uuid DEFAULT NULL::uuid, p_primary_scan_id uuid DEFAULT NULL::uuid, p_hold_duration_minutes integer DEFAULT 10, p_user_id uuid DEFAULT NULL::uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_auth_uid uuid;
  v_is_service_role boolean;
  v_is_admin boolean;
  v_user_id uuid;
  v_cal_date date;
  v_time_clean varchar(20);
  v_lock_key bigint;
  v_slot_lock_key bigint;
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
  v_time_clean := left(trim(coalesce(p_time, p_batch_time, '')), 5);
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

  -- 4. Reap genuinely EXPIRED holds (database clock: payment_hold_expires_at <= v_now)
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
          (
            payment_status in ('pending_hold', 'failed')
            and (payment_hold_expires_at is null or payment_hold_expires_at <= v_now)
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
  --    Ordering guarantees:
  --      1. Confirmed bookings ('paid', 'exempt', etc.) sort first (0).
  --      2. Any active hold belonging to ANOTHER patient (user_id is distinct from v_user_id)
  --         or with a different doctor scope (assigned_doctor_id is distinct from p_doctor_id)
  --         sorts BEFORE (0) the caller's own same-scope hold (1), so a conflicting reservation
  --         can never be masked by the caller's own row.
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
      payment_status in ('pending_hold', 'failed')
      and (payment_hold_expires_at is null or payment_hold_expires_at <= v_now)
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
    -- A. Idempotent retry: SAME user, SAME doctor scope, still-active hold (does not extend expiration)
    if v_active.user_id = v_user_id
       and v_active.payment_status in ('pending_hold', 'failed')
       and (v_active.payment_hold_expires_at is not null and v_active.payment_hold_expires_at > v_now)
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

  -- 7. Insert the new temporary hold with tightly scoped internal context
  begin
    perform set_config('app.internal_payment_context', 'true', true);

    insert into public.patient_appointment (
      user_id, clinic_id, assigned_doctor_id, date, time, batch_time,
      status, doctor_status, queue_number,
      patient_name, patient_email, patient_contact, patient_address, patient_gender, patient_birthdate,
      emergency_contact_name, emergency_contact_phone, emergency_contact_relationship,
      notes, clinic_note, questionnaire_answers, skin_photo_url,
      ai_condition_name, ai_confidence, condition_id, primary_scan_id,
      payment_status, payment_amount, payment_reference, payment_hold_expires_at,
      schedule_sent_to_doctor, check_in_status
    ) values (
      v_user_id,
      p_clinic_id,
      p_doctor_id,
      p_date,
      coalesce(nullif(trim(p_time), ''), v_time_clean || ':00'),
      coalesce(nullif(trim(p_batch_time), ''), v_time_clean),
      'pending',
      'pending-review',
      null,
      p_patient_name, p_patient_email, p_patient_contact, p_patient_address, p_patient_gender, p_patient_birthdate,
      p_emergency_contact_name, p_emergency_contact_phone, p_emergency_contact_relationship,
      p_notes,
      coalesce(nullif(trim(p_clinic_note), ''), 'Consultation slot held pending payment confirmation (10m).'),
      p_questionnaire_answers, p_skin_photo_url,
      p_ai_condition_name, p_ai_confidence, p_condition_id, p_primary_scan_id,
      'pending_hold', v_consultation_fee, v_ref, v_hold_expires_at,
      false, 'scheduled'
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
    'clinic_name', coalesce(v_clinic_name, 'Clinic'),
    'is_existing_hold', false
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.appointment_availability_snapshot(p_clinic_id uuid, p_doctor_id uuid, p_date date, p_exclude_appointment_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare result jsonb; groups jsonb:='[]'; g jsonb; s jsonb; slots jsonb; blocked boolean; n integer; free_n integer;
 a timestamptz; z timestamptz;
begin
 result:=public.appointment_availability_without_blocks(p_clinic_id,p_doctor_id,p_date,p_exclude_appointment_id);
 for g in select value from jsonb_array_elements(result->'groups') loop
  slots:='[]'; n:=0; free_n:=0;
  for s in select value from jsonb_array_elements(g->'slots') loop
   a:=(p_date+(s->>'slotTime')::time) at time zone 'Asia/Manila';
   z:=a+make_interval(mins=>(s->>'durationMinutes')::integer);
   select exists(select 1 from public.doctor_schedule_block b where b.clinic_id=p_clinic_id and b.doctor_id=p_doctor_id
    and b.state='active' and b.starts_at<z and b.ends_at>a) into blocked;
   if blocked then n:=n+1; end if;
   s:=s||jsonb_build_object('isBlocked',blocked,'isAvailable',(s->>'isAvailable')::boolean and not blocked);
   if (s->>'isAvailable')::boolean then free_n:=free_n+1; end if;
   slots:=slots||jsonb_build_array(s);
  end loop;
  groups:=groups||jsonb_build_array(g||jsonb_build_object('slots',slots,'blockedSlots',n,
   'remainingCapacity',least((g->>'remainingCapacity')::integer,free_n)));
 end loop;
 return result||jsonb_build_object('groups',groups);
end $$;

CREATE OR REPLACE FUNCTION public.appointment_availability_without_blocks(p_clinic_id uuid, p_doctor_id uuid, p_date date, p_exclude_appointment_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare c jsonb; d jsonb; sched jsonb; shifts jsonb; sh jsonb; hours jsonb;
 groups jsonb:='[]'; slots jsonb; candidates integer[]; active jsonb; item jsonb;
 day_name text:=to_char(p_date,'FMDay'); v_now timestamptz:=clock_timestamp();
 interval_n integer; capacity_n integer; possible integer; booked integer;
 start_n integer; end_n integer; minute_n integer; stop_n integer; max_n integer;
 interval_source text; capacity_source text; occupied boolean; own_hold boolean; past boolean;
 slot_time text; end_time text; shift_id text; label_text text; next_expiry timestamptz;
begin
 if auth.uid() is null then raise exception 'ERR_FORBIDDEN: Sign in to check appointment availability'; end if;
 if p_date is null or p_doctor_id is null then raise exception 'ERR_SCHEDULE_INPUT: Select a doctor and date'; end if;
 select to_jsonb(x) into c from public.clinic x where x.clinic_id=p_clinic_id and lower(x.status) in ('active','approved');
 select to_jsonb(x) into d from public.clinic_doctor x where x.doctor_id=p_doctor_id and x.clinic_id=p_clinic_id and lower(x.status)='active' and x.user_id is not null;
 if c is null or d is null then raise exception 'ERR_DOCTOR_CLINIC: Selected doctor is not active in this clinic'; end if;
 sched:=d->'duty_schedule';
 if jsonb_typeof(sched)='string' then sched:=(sched#>>'{}')::jsonb; end if;
 if jsonb_typeof(sched) is distinct from 'object' then
  raise exception 'ERR_SCHEDULE_CONFIG: Save the doctor duty schedule before booking';
 end if;
 if jsonb_typeof(d->'duty_days')='array' then
  if jsonb_array_length(d->'duty_days')>0 and not exists(
   select 1 from jsonb_array_elements_text(d->'duty_days') x where left(lower(x),3)=left(lower(day_name),3)) then
   return jsonb_build_object('groups','[]'::jsonb,'next_refresh_at',null);
  end if;
 end if;
 if jsonb_typeof(sched->'weeklyShifts')='object' then
  select value into shifts from jsonb_each(sched->'weeklyShifts') where left(lower(key),3)=left(lower(day_name),3);
 else
  select value into shifts from jsonb_each(coalesce(sched,'{}')) where left(lower(key),3)=left(lower(day_name),3);
  if jsonb_typeof(shifts)='object' then shifts:=jsonb_build_array(shifts); end if;
 end if;
 if jsonb_typeof(shifts) is distinct from 'array' then shifts:='[]'; end if;
 select coalesce(jsonb_agg(to_jsonb(h)),'[]') into hours from public.clinic_operating_hours h
  where h.clinic_id=p_clinic_id and public.appointment_day_matches(h.day_of_week,p_date);
 if jsonb_array_length(hours)=0 then return jsonb_build_object('groups','[]'::jsonb,'next_refresh_at',null); end if;
 select coalesce(jsonb_agg(jsonb_build_object('minute',coalesce(public.appointment_clock_minutes(a.batch_time),public.appointment_clock_minutes(a.time),
   extract(hour from a.date at time zone 'Asia/Manila')::integer*60+extract(minute from a.date at time zone 'Asia/Manila')::integer),
   'own_hold',a.user_id=auth.uid() and a.payment_status='pending_hold')),'[]'),
   min(a.payment_hold_expires_at) filter(where a.payment_status='pending_hold') into active,next_expiry
 from public.patient_appointment a where a.clinic_id=p_clinic_id and a.assigned_doctor_id=p_doctor_id
  and a.appointment_id is distinct from p_exclude_appointment_id
  and (a.date at time zone 'Asia/Manila')::date=p_date
  and public.appointment_reservation_active(a.status,a.doctor_status,a.payment_status,a.payment_hold_expires_at,v_now);
 for sh in select value from jsonb_array_elements(shifts) loop
  start_n:=public.appointment_clock_minutes(sh->>'startTime'); end_n:=public.appointment_clock_minutes(sh->>'endTime');
  if start_n is null or end_n is null or end_n<=start_n then raise exception 'ERR_SCHEDULE_CONFIG: Invalid saved shift times'; end if;
  interval_source:='shift';
  interval_n:=nullif(sh->>'slotIntervalMinutes','')::integer;
  if interval_n is null then interval_n:=nullif(sched->>'slotIntervalMinutes','')::integer; interval_source:='doctor'; end if;
  if interval_n is null then interval_n:=nullif(c->>'slot_interval_minutes','')::integer; interval_source:='clinic'; end if;
  if interval_n is null or interval_n<=0 then
   raise exception 'ERR_SCHEDULE_CONFIG: Save a valid appointment interval in the doctor duty schedule before booking';
  end if;
  candidates:=array[]::integer[];
  for minute_n in select generate_series(start_n,end_n-interval_n,interval_n) loop
   stop_n:=minute_n+interval_n;
   if exists(select 1 from jsonb_array_elements(hours) h where minute_n>=public.appointment_clock_minutes(h->>'open_time') and stop_n<=public.appointment_clock_minutes(h->>'close_time'))
    and not exists(select 1 from jsonb_array_elements(case when jsonb_typeof(sh->'breaks')='array' then sh->'breaks' else '[]'::jsonb end) b where minute_n<public.appointment_clock_minutes(b->>'endTime') and stop_n>public.appointment_clock_minutes(b->>'startTime')) then
    candidates:=array_append(candidates,minute_n);
   end if;
  end loop;
  possible:=cardinality(candidates); capacity_n:=possible; capacity_source:='clinic';
  max_n:=nullif(sh->>'maxPatientsPerShift','')::integer;
  if max_n is not null then capacity_source:='shift'; else
   max_n:=coalesce(nullif(sched->>'maxPatientsPerShift','')::integer,nullif(sched->>'maxPatientsPerDay','')::integer);
   if max_n is not null then capacity_source:='doctor'; end if;
  end if;
  if max_n is not null then
   if max_n<=0 then raise exception 'ERR_SCHEDULE_CONFIG: Invalid saved shift capacity'; end if;
   capacity_n:=least(capacity_n,max_n);
  end if;
  select count(*) into booked from jsonb_array_elements(active) a where (a->>'minute')::integer>=start_n and (a->>'minute')::integer<end_n;
  slots:='[]'; shift_id:=coalesce(sh->>'id',sh->>'shiftId',day_name||':'||start_n||':'||end_n);
  label_text:=coalesce(sh->>'label',sh->>'shiftLabel','Duty Shift');
  foreach minute_n in array candidates loop
   slot_time:=to_char(make_time(minute_n/60,minute_n%60,0),'HH24:MI');
   stop_n:=minute_n+interval_n; end_time:=to_char(make_time(stop_n/60,stop_n%60,0),'HH24:MI');
   select coalesce(bool_or(not coalesce((a->>'own_hold')::boolean,false)),false),coalesce(bool_or((a->>'own_hold')::boolean),false)
    into occupied,own_hold from jsonb_array_elements(active) a where (a->>'minute')::integer=minute_n;
   past:=((p_date+make_time(minute_n/60,minute_n%60,0)) at time zone 'Asia/Manila')<=v_now;
   slots:=slots||jsonb_build_array(jsonb_build_object('shiftId',shift_id,'shiftLabel',label_text,'slotIndex',cardinality(candidates[1:array_position(candidates,minute_n)]),
    'slotTime',slot_time,'endTime',end_time,'timeRange',to_char(make_time(minute_n/60,minute_n%60,0),'FMHH12:MI AM')||' – '||to_char(make_time(stop_n/60,stop_n%60,0),'FMHH12:MI AM'),
    'label',to_char(make_time(minute_n/60,minute_n%60,0),'FMHH12:MI AM'),'durationMinutes',interval_n,
    'isBooked',occupied,'isPast',past,'isCapacityFull',booked>=capacity_n,'isAvailable',not past and not occupied and (own_hold or booked<capacity_n),'canResume',own_hold and not occupied));
  end loop;
  groups:=groups||jsonb_build_array(jsonb_build_object('shift',sh||jsonb_build_object('id',shift_id,'label',label_text),
   'effectiveSettings',jsonb_build_object('interval',interval_n,'intervalSource',interval_source,'capacity',capacity_n,'capacitySource',capacity_source,'possibleSlots',possible,'effectiveCapacity',capacity_n),
   'totalBooked',booked,'remainingCapacity',greatest(0,capacity_n-booked),'isCapacityReached',booked>=capacity_n,'slots',slots));
 end loop;
 return jsonb_build_object('groups',groups,'next_refresh_at',next_expiry);
end $$;

CREATE OR REPLACE FUNCTION public.appointment_clock_minutes(p_value text) RETURNS integer
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare m text[]; h integer; n integer;
begin
 m:=regexp_match(trim(p_value),'^([0-9]{1,2}):([0-9]{2})(:[0-9]{2})?\s*(AM|PM)?','i');
 if m is null then return null; end if;
 h:=m[1]::integer; n:=m[2]::integer;
 if n>59 then return null; end if;
 if m[4] is not null then
  if h not between 1 and 12 then return null; end if;
  h:=h%12+case when upper(m[4])='PM' then 12 else 0 end;
 elsif h>23 then return null;
 end if;
 return h*60+n;
end $$;

CREATE OR REPLACE FUNCTION public.appointment_day_matches(p_days text, p_day date) RETURNS boolean
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare names text[]:=array['mon','tue','wed','thu','fri','sat','sun']; s text; a text[];
 first_day integer; last_day integer; target integer:=extract(isodow from p_day)::integer;
begin
 if lower(trim(p_days)) in ('all week','every day','everyday','daily','7 days') then return true; end if;
 for s in select regexp_split_to_table(lower(replace(replace(p_days,'–','-'),'—','-')),'[,;/+]') loop
  a:=regexp_split_to_array(trim(s),'\s*-\s*|\s+to\s+');
  first_day:=array_position(names,left(trim(a[1]),3));
  last_day:=case when array_length(a,1)>1 then array_position(names,left(trim(a[2]),3)) else first_day end;
  if first_day is not null and last_day is not null and
   ((first_day<=last_day and target between first_day and last_day) or
    (first_day>last_day and (target>=first_day or target<=last_day))) then return true; end if;
 end loop;
 return false;
end $$;

CREATE OR REPLACE FUNCTION public.appointment_reservation_active(p_status text, p_doctor_status text, p_payment_status text, p_expires timestamp with time zone, p_now timestamp with time zone) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
 select coalesce(p_status in ('pending','confirmed') and p_doctor_status is distinct from 'rejected'
  and (p_payment_status is null or p_payment_status in ('paid','exempt')
   or (p_payment_status='pending_hold' and p_expires>p_now)),false);
$$;

CREATE OR REPLACE FUNCTION public.can_manage_doctor_blocks(p_clinic uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
 select auth.uid() is not null and exists(select 1 from public.clinic c join public."user" u on u.user_id=c.owner_user_id
  where c.clinic_id=p_clinic and c.owner_user_id=auth.uid() and c.status='approved' and u.account_status='active');
$$;

CREATE OR REPLACE FUNCTION public.cancel_appointment_hold(p_appointment_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_user_id uuid;
  v_is_service_role boolean;
  v_is_admin boolean;
  v_appt record;
  v_rows_updated integer := 0;
begin
  if p_appointment_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'error', 'ERR_INVALID_PARAMS',
      'message', 'Missing appointment ID.'
    );
  end if;

  v_user_id := auth.uid();
  v_is_service_role := (coalesce(auth.role(), '') = 'service_role');
  begin
    v_is_admin := public.is_admin();
  exception when others then
    v_is_admin := false;
  end;

  if v_user_id is null and not v_is_service_role and not v_is_admin then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_UNAUTHORIZED',
      'error', 'ERR_UNAUTHORIZED',
      'message', 'You must be signed in to cancel a reservation hold.'
    );
  end if;

  select appointment_id, user_id, status, payment_status, clinic_id, clinic_note
  into v_appt
  from public.patient_appointment
  where appointment_id = p_appointment_id
  for update;

  if v_appt.appointment_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_NOT_FOUND',
      'error', 'ERR_NOT_FOUND',
      'message', 'Appointment not found.'
    );
  end if;

  if v_appt.payment_status = 'paid' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_ALREADY_PAID',
      'error', 'ERR_ALREADY_PAID',
      'message', 'Cannot cancel hold: appointment is already paid.'
    );
  end if;

  if v_appt.payment_status not in ('pending_hold', 'failed') and v_appt.status not in ('pending') then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_STATUS',
      'error', 'ERR_INVALID_STATUS',
      'message', 'Appointment is not in an active temporary hold state.'
    );
  end if;

  if v_appt.user_id is not null then
    if (v_user_id is null or v_user_id <> v_appt.user_id) and not v_is_admin and not v_is_service_role then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_FORBIDDEN',
        'error', 'ERR_FORBIDDEN',
        'message', 'Unauthorized to cancel another patient''s hold.'
      );
    end if;
  else
    if not v_is_admin and not v_is_service_role then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_FORBIDDEN',
        'error', 'ERR_FORBIDDEN',
        'message', 'Unauthorized to cancel unassigned clinic hold.'
      );
    end if;
  end if;

  begin
    perform set_config('app.internal_payment_context', 'true', true);

    update public.patient_appointment
    set status = 'cancelled',
        payment_status = 'cancelled',
        clinic_note = coalesce(clinic_note || ' | ', '') || 'Slot hold cancelled by patient.'
    where appointment_id = p_appointment_id
      and payment_status in ('pending_hold', 'failed');

    get diagnostics v_rows_updated = row_count;
    perform set_config('app.internal_payment_context', '', true);
  exception when others then
    perform set_config('app.internal_payment_context', '', true);
    raise;
  end;

  if v_rows_updated = 0 then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_CONCURRENT_STATE_CHANGE',
      'error', 'ERR_CONCURRENT_STATE_CHANGE',
      'message', 'Appointment state changed concurrently; hold could not be cancelled.'
    );
  end if;

  return jsonb_build_object(
    'success', true,
    'appointment_id', p_appointment_id,
    'clinic_id', v_appt.clinic_id,
    'message', 'Hold successfully cancelled.'
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.cancel_appointment_hold(p_appointment_id uuid, p_gateway_verified boolean, p_verified_intent_id text DEFAULT NULL::text, p_verified_intent_status text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare
  v_appt record;
  v_pay record;
  v_gateway_verified boolean := false;
  v_raw_intent text := null;
  v_raw_intent_status text := null;
  v_verified_intent text := null;
  v_target_ledger_status text := null;
  v_has_gateway_ref boolean := false;
  v_has_pi_ref boolean := false;
  v_has_active_checkout_state boolean := false;
  v_intent_owned_by_appt boolean := false;
  v_settled_or_recon_count integer := 0;
  v_unverified_active_count integer := 0;
  v_verified_active_ids uuid[] := array[]::uuid[];
  v_res jsonb;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and not (
       session_user in ('postgres', 'supabase_admin')
       and nullif(current_setting('request.jwt.claim.role', true), '') is null
     ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'error', 'ERR_FORBIDDEN',
      'message', 'Gateway-verified hold cancellation requires service_role.'
    );
  end if;

  if p_appointment_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'error', 'ERR_INVALID_PARAMS',
      'message', 'Missing appointment ID.'
    );
  end if;

  v_gateway_verified := (coalesce(p_gateway_verified, false) is true);
  v_raw_intent := nullif(trim(p_verified_intent_id), '');
  v_raw_intent_status := nullif(lower(trim(p_verified_intent_status)), '');

  if not v_gateway_verified then
    if v_raw_intent is not null or v_raw_intent_status is not null then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INVALID_PARAMS',
        'error', 'ERR_INVALID_PARAMS',
        'message', 'Verified intent parameters cannot be provided when p_gateway_verified is false.'
      );
    end if;
    v_verified_intent := null;
    v_target_ledger_status := null;
  else
    v_verified_intent := v_raw_intent;
    v_target_ledger_status := coalesce(v_raw_intent_status, 'cancelled');

    if v_verified_intent is not null and v_verified_intent !~ '^pi_[A-Za-z0-9_-]{1,128}$' then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INVALID_PARAMS',
        'error', 'ERR_INVALID_PARAMS',
        'message', 'Verified PaymentIntent ID must be a valid PayMongo pi_* identifier.'
      );
    end if;

    if v_target_ledger_status not in ('cancelled', 'failed') then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INVALID_PARAMS',
        'error', 'ERR_INVALID_PARAMS',
        'message', 'Verified PaymentIntent status must be terminal (cancelled or failed).'
      );
    end if;
  end if;

  select appointment_id, payment_status, payment_reference, checkout_status,
         checkout_claim_id, checkout_claim_expires_at,
         checkout_uncertain_at, checkout_uncertain_reason
  into v_appt
  from public.patient_appointment
  where appointment_id = p_appointment_id
  for update;

  if v_appt.appointment_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_NOT_FOUND',
      'error', 'ERR_NOT_FOUND',
      'message', 'Appointment not found.'
    );
  end if;

  if v_appt.payment_status = 'paid' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_ALREADY_PAID',
      'error', 'ERR_ALREADY_PAID',
      'message', 'Cannot cancel hold: appointment is already paid.'
    );
  end if;

  -- Lock relevant ledger rows after locking patient_appointment to prevent races
  for v_pay in
    select payment_id, status, paymongo_payment_id, paymongo_payment_intent_id
    from public.user_payment
    where appointment_id = p_appointment_id
      and status in ('pending', 'processing', 'success', 'reconciliation_required')
    for update
  loop
    if v_pay.status in ('success', 'reconciliation_required') then
      v_settled_or_recon_count := v_settled_or_recon_count + 1;
    elsif v_pay.status in ('pending', 'processing') then
      if v_gateway_verified
         and v_verified_intent is not null
         and (
           v_pay.paymongo_payment_id = v_verified_intent
           or v_pay.paymongo_payment_intent_id = v_verified_intent
         )
         and (
           v_pay.paymongo_payment_intent_id is null
           or v_pay.paymongo_payment_intent_id = v_verified_intent
         ) then
        v_verified_active_ids := array_append(v_verified_active_ids, v_pay.payment_id);
      else
        v_unverified_active_count := v_unverified_active_count + 1;
      end if;
    end if;
  end loop;

  -- Always protect settled ('success') and administrative reconciliation ('reconciliation_required') payments
  if v_settled_or_recon_count > 0 or v_appt.checkout_status = 'reconciliation_required' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_PAYMENT_PROCESSING',
      'error', 'ERR_PAYMENT_PROCESSING',
      'message', 'Payment has succeeded or is pending reconciliation; hold cannot be cancelled.'
    );
  end if;

  -- Reject if ANY pending/processing row does not belong to the exact verified intent
  -- (covers p_gateway_verified = false as well as older/unrelated rows under p_gateway_verified = true)
  if v_unverified_active_count > 0 then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_PAYMENT_PROCESSING',
      'error', 'ERR_PAYMENT_PROCESSING',
      'message', 'An unresolved or unverified pending/processing payment exists for this appointment; hold cannot be cancelled.'
    );
  end if;

  v_has_gateway_ref := (
    v_appt.payment_reference is not null
    and v_appt.payment_reference not in ('', 'NONE')
    and v_appt.payment_reference not like 'SIM-%'
    and upper(v_appt.payment_reference) not like 'HOLD-%'
  );
  v_has_pi_ref := (
    v_appt.payment_reference is not null
    and left(v_appt.payment_reference, 3) = 'pi_'
  );
  v_has_active_checkout_state := (
    v_appt.checkout_status not in ('idle', 'cancelled')
    or v_appt.checkout_claim_id is not null
    or (v_appt.checkout_claim_expires_at is not null and v_appt.checkout_claim_expires_at > now())
    or v_appt.checkout_uncertain_at is not null
    or v_appt.checkout_uncertain_reason is not null
  );

  if not v_gateway_verified then
    -- Unverified cancellation is allowed ONLY with no active/uncertain checkout state,
    -- no active stored gateway reference, and no pending/processing/success/reconciliation_required ledger row.
    if v_has_active_checkout_state or v_has_gateway_ref then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_GATEWAY_CHECK_REQUIRED',
        'error', 'ERR_GATEWAY_CHECK_REQUIRED',
        'message', 'Authoritative gateway verification is required before cancelling an active or uncertain checkout hold.'
      );
    end if;
  else
    -- Verified cancellation requires the verified PayMongo pi_* intent ID belonging to this appointment
    if v_verified_intent is null then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_GATEWAY_CHECK_REQUIRED',
        'error', 'ERR_GATEWAY_CHECK_REQUIRED',
        'message', 'p_verified_intent_id is required when p_gateway_verified is true.'
      );
    end if;

    if v_has_pi_ref and v_verified_intent is distinct from v_appt.payment_reference then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_GATEWAY_CHECK_REQUIRED',
        'error', 'ERR_GATEWAY_CHECK_REQUIRED',
        'message', 'Verified PaymentIntent does not match the appointment payment reference.'
      );
    end if;

    if exists (
      select 1
      from public.user_payment
      where (paymongo_payment_id = v_verified_intent or paymongo_payment_intent_id = v_verified_intent)
        and appointment_id is distinct from p_appointment_id
    ) or exists (
      select 1
      from public.payment_intent_orphan
      where paymongo_payment_id = v_verified_intent
        and appointment_id is distinct from p_appointment_id
    ) then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INTENT_OWNERSHIP_CONFLICT',
        'error', 'ERR_INTENT_OWNERSHIP_CONFLICT',
        'message', 'PaymentIntent belongs to another appointment; hold cannot be cancelled.'
      );
    end if;

    v_intent_owned_by_appt := (
      v_appt.payment_reference = v_verified_intent
      or exists (
        select 1
        from public.user_payment
        where appointment_id = p_appointment_id
          and (paymongo_payment_id = v_verified_intent or paymongo_payment_intent_id = v_verified_intent)
      )
    );

    if not v_intent_owned_by_appt then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_GATEWAY_CHECK_REQUIRED',
        'error', 'ERR_GATEWAY_CHECK_REQUIRED',
        'message', 'Verified PaymentIntent is not associated with this appointment.'
      );
    end if;
  end if;

  -- Delegate hold cancellation directly to MAIN's preserved 1-arg cancel_appointment_hold(uuid)
  v_res := public.cancel_appointment_hold(p_appointment_id);

  if coalesce((v_res->>'success')::boolean, false) is true then
    -- Atomically transition ONLY verified pending/processing rows matching p_verified_intent_id
    -- in the exact same transaction as appointment cancellation (rolls back if 1-arg fails)
    if coalesce(array_length(v_verified_active_ids, 1), 0) > 0 then
      update public.user_payment
      set status = v_target_ledger_status
      where payment_id = any(v_verified_active_ids)
        and appointment_id = p_appointment_id
        and status in ('pending', 'processing');
    end if;

    update public.patient_appointment
    set checkout_claim_id = null,
        checkout_claim_expires_at = null,
        checkout_uncertain_at = null,
        checkout_uncertain_reason = null,
        checkout_status = 'cancelled'
    where appointment_id = p_appointment_id;
  end if;

  return v_res;
end;
$_$;

CREATE OR REPLACE FUNCTION public.capture_doctor_unavailability_report() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare v_doctor uuid;
begin
 if NEW.doctor_unavailability_reported_at is not distinct from OLD.doctor_unavailability_reported_at then return NEW; end if;
 if NEW.doctor_unavailability_reported_at is null or NEW.doctor_status is distinct from 'rejected' or NEW.doctor_reviewed_at is null
  or NEW.doctor_reviewed_at is not distinct from OLD.doctor_reviewed_at or nullif(trim(NEW.doctor_note),'') is null then
  raise exception 'An emergency report requires a new rejection with its reason' using errcode='42501';
 end if;
 select cd.doctor_id into strict v_doctor from public.clinic_doctor cd
 where cd.user_id=auth.uid() and cd.clinic_id=NEW.clinic_id and lower(cd.status)='active'
  and (NEW.assigned_doctor_id is null or cd.doctor_id=NEW.assigned_doctor_id);
 if NEW.date is null then raise exception 'A scheduled appointment is required for an emergency report'; end if;
 NEW.doctor_unavailability_reported_at:=clock_timestamp();
 insert into public.doctor_schedule_block(clinic_id,doctor_id,schedule_date,block_scope,state,starts_at,reason,
  source_appointment_id,source_reviewed_at,requested_by)
 values(NEW.clinic_id,v_doctor,(NEW.date at time zone 'Asia/Manila')::date,'slot','requested',NEW.date,NEW.doctor_note,
  NEW.appointment_id,NEW.doctor_reviewed_at,auth.uid()) on conflict do nothing;
 return NEW;
exception when no_data_found or too_many_rows then
 raise exception 'Only the assigned active doctor may report an emergency' using errcode='42501';
end $$;

CREATE OR REPLACE FUNCTION public.claim_checkout_intent(p_appointment_id uuid, p_claim_id text, p_payment_method text, p_payload_hash text, p_lease_seconds integer DEFAULT 60) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_appt record;
  v_now timestamptz := now();
  v_lease interval;
  v_expires_at timestamptz;
  v_attempt_id uuid;
  v_idempotency_key text;
  v_seq integer := 1;
  v_has_committed_intent boolean := false;
  v_prior_pay_status text;
  v_event_name text;
  v_next_status text;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and not (
       session_user in ('postgres', 'supabase_admin')
       and nullif(current_setting('request.jwt.claim.role', true), '') is null
     ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'message', 'Checkout claim requires service_role authorization.'
    );
  end if;

  if p_appointment_id is null
     or p_claim_id is null or trim(p_claim_id) = ''
     or p_payment_method is null or trim(p_payment_method) = ''
     or p_payload_hash is null or trim(p_payload_hash) = '' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'message', 'Appointment ID, claim ID, payment method, and payload hash are required.'
    );
  end if;

  v_lease := (greatest(coalesce(p_lease_seconds, 60), 5) || ' seconds')::interval;
  v_expires_at := v_now + v_lease;

  select appointment_id, user_id, clinic_id, payment_amount, payment_status,
         status, payment_hold_expires_at, payment_reference, checkout_claim_id,
         checkout_attempt_id, checkout_status, checkout_claim_expires_at,
         checkout_idempotency_key, checkout_payload_hash, checkout_payment_method,
         checkout_uncertain_at
  into v_appt
  from public.patient_appointment
  where appointment_id = p_appointment_id
  for update;

  if v_appt.appointment_id is null then
    return jsonb_build_object('success', false, 'code', 'ERR_NOT_FOUND', 'message', 'Appointment not found.');
  end if;

  if v_appt.payment_status = 'paid' then
    return jsonb_build_object('success', false, 'code', 'ERR_ALREADY_PAID', 'message', 'Appointment is already paid.');
  end if;

  -- Explicitly block exempt appointments from entering checkout without changing appointment state
  if v_appt.payment_status = 'exempt' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_PAYMENT_EXEMPT',
      'message', 'Appointment is payment-exempt and does not require checkout.'
    );
  end if;

  if v_appt.payment_status in ('cancelled', 'expired')
     or v_appt.status in ('cancelled', 'rejected', 'completed')
     or (v_appt.payment_hold_expires_at is not null and v_appt.payment_hold_expires_at <= v_now) then
    return jsonb_build_object('success', false, 'code', 'ERR_HOLD_EXPIRED', 'message', 'Reservation hold has expired or was cancelled.');
  end if;

  if v_appt.checkout_status = 'reconciliation_required' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_CHECKOUT_COMMITTED',
      'message', 'Checkout is pending administrative reconciliation.',
      'payment_reference', v_appt.payment_reference
    );
  end if;

  -- Active lease mutex & same-claim re-entry
  if v_appt.checkout_claim_id is not null
     and v_appt.checkout_claim_expires_at is not null
     and v_appt.checkout_claim_expires_at > v_now then
    if v_appt.checkout_claim_id = p_claim_id then
      select coalesce(max(attempt_sequence), 0) + 1 into v_seq
      from public.checkout_attempt_log
      where attempt_id = v_appt.checkout_attempt_id;

      insert into public.checkout_attempt_log (
        appointment_id, attempt_id, attempt_sequence, claim_id, intent_id, idempotency_key,
        payment_method, payload_hash, event, status, reason
      ) values (
        p_appointment_id, v_appt.checkout_attempt_id, v_seq, p_claim_id, v_appt.payment_reference,
        coalesce(v_appt.checkout_idempotency_key, 'dermai_appt_' || p_appointment_id::text),
        p_payment_method, p_payload_hash,
        'reentry_renewed', v_appt.checkout_status, 'Active lease renewed by same claim holder.'
      );

      update public.patient_appointment
      set checkout_claim_expires_at = v_expires_at
      where appointment_id = p_appointment_id;

      return jsonb_build_object(
        'success', true,
        'code', 'OK',
        'appointment_id', p_appointment_id,
        'user_id', v_appt.user_id,
        'clinic_id', v_appt.clinic_id,
        'payment_amount', v_appt.payment_amount,
        'payment_status', v_appt.payment_status,
        'payment_reference', v_appt.payment_reference,
        'claim_id', p_claim_id,
        'attempt_id', v_appt.checkout_attempt_id,
        'idempotency_key', v_appt.checkout_idempotency_key,
        'checkout_idempotency_key', v_appt.checkout_idempotency_key,
        'claim_expires_at', v_expires_at,
        'is_reentry', true
      );
    else
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_CLAIM_IN_PROGRESS',
        'message', 'Another checkout request is currently acquiring a payment intent.',
        'claim_expires_at', v_appt.checkout_claim_expires_at
      );
    end if;
  end if;

  -- Crash recovery for expired in_flight lease
  if v_appt.checkout_status = 'in_flight'
     and (v_appt.checkout_claim_expires_at is null or v_appt.checkout_claim_expires_at <= v_now) then
    select coalesce(max(attempt_sequence), 0) + 1 into v_seq
    from public.checkout_attempt_log
    where attempt_id = v_appt.checkout_attempt_id;

    insert into public.checkout_attempt_log (
      appointment_id, attempt_id, attempt_sequence, claim_id, idempotency_key,
      payment_method, payload_hash, event, status, reason
    ) values (
      p_appointment_id, coalesce(v_appt.checkout_attempt_id, gen_random_uuid()), v_seq, v_appt.checkout_claim_id,
      coalesce(v_appt.checkout_idempotency_key, 'unknown'),
      coalesce(v_appt.checkout_payment_method, p_payment_method),
      coalesce(v_appt.checkout_payload_hash, p_payload_hash),
      'crash_detected', 'uncertain', 'Lease expired while attempt was in_flight.'
    );

    update public.patient_appointment
    set checkout_status = 'uncertain',
        checkout_uncertain_reason = 'lease_expired_during_in_flight',
        checkout_uncertain_at = v_now
    where appointment_id = p_appointment_id;

    v_appt.checkout_status := 'uncertain';
    v_appt.checkout_uncertain_at := v_now;
  end if;

  v_has_committed_intent := (
    v_appt.checkout_status = 'committed'
    or (v_appt.payment_reference is not null
        and v_appt.payment_reference not in ('', 'NONE')
        and v_appt.payment_reference not like 'SIM-%'
        and upper(v_appt.payment_reference) not like 'HOLD-%')
  );

  -- Committed-intent re-entry: allows exclusive verification/reuse or recovery after gateway failure/cancellation
  if v_has_committed_intent then
    if v_appt.checkout_payment_method is not null and v_appt.checkout_payment_method <> p_payment_method then
      select status into v_prior_pay_status
      from public.user_payment
      where (paymongo_payment_id = v_appt.payment_reference
             or paymongo_payment_intent_id = v_appt.payment_reference)
        and (appointment_id is null or appointment_id = p_appointment_id)
      order by
        case when status in ('success', 'reconciliation_required') then 0 else 1 end,
        created_at desc
      limit 1;

      if coalesce(v_prior_pay_status, '') not in ('failed', 'cancelled') then
        return jsonb_build_object(
          'success', false,
          'code', 'ERR_METHOD_SWITCH_BLOCKED',
          'message', 'Cannot switch payment methods while a payment intent is still unresolved. Complete checkout, retry with the original method, or cancel first.',
          'pending_method', v_appt.checkout_payment_method,
          'payment_reference', v_appt.payment_reference
        );
      end if;
    end if;

    if v_appt.checkout_payload_hash is not null
       and (v_appt.checkout_payment_method is null or v_appt.checkout_payment_method = p_payment_method)
       and v_appt.checkout_payload_hash <> p_payload_hash then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_PAYLOAD_MISMATCH',
        'message', 'Payload parameters do not match the committed checkout attempt.',
        'attempt_id', v_appt.checkout_attempt_id
      );
    end if;

    v_attempt_id := coalesce(v_appt.checkout_attempt_id, gen_random_uuid());
    v_idempotency_key := coalesce(
      v_appt.checkout_idempotency_key,
      'dermai_appt_' || replace(p_appointment_id::text, '-', '') || '_' || substr(md5(random()::text || clock_timestamp()::text), 1, 10)
    );
    v_event_name := 'committed_reentry';
    v_next_status := 'committed';

  -- Uncertain attempt recovery within 24h gateway idempotency window
  elsif v_appt.checkout_status = 'uncertain' then
    if v_appt.checkout_uncertain_at is not null and (v_now - v_appt.checkout_uncertain_at) > interval '24 hours' then
      select coalesce(max(attempt_sequence), 0) + 1 into v_seq
      from public.checkout_attempt_log
      where attempt_id = v_appt.checkout_attempt_id;

      insert into public.checkout_attempt_log (
        appointment_id, attempt_id, attempt_sequence, claim_id, idempotency_key,
        payment_method, payload_hash, event, status, reason
      ) values (
        p_appointment_id, coalesce(v_appt.checkout_attempt_id, gen_random_uuid()), v_seq, p_claim_id,
        coalesce(v_appt.checkout_idempotency_key, 'unknown'), p_payment_method, p_payload_hash,
        'retention_expired', 'reconciliation_required', 'Attempt exceeded 24-hour gateway cache window.'
      );

      update public.patient_appointment
      set checkout_status = 'reconciliation_required'
      where appointment_id = p_appointment_id;

      return jsonb_build_object(
        'success', false,
        'code', 'ERR_IDEMPOTENCY_EXPIRED',
        'message', 'Checkout attempt exceeded the 24-hour gateway idempotency retention window and cannot be safely replayed. Please cancel this reservation or contact clinic support.',
        'uncertain_at', v_appt.checkout_uncertain_at
      );
    end if;

    if v_appt.checkout_payment_method is not null and v_appt.checkout_payment_method <> p_payment_method then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_METHOD_SWITCH_BLOCKED',
        'message', 'Cannot switch payment methods while previous checkout attempt is uncertain. Replay or cancel the existing attempt first.',
        'pending_method', v_appt.checkout_payment_method,
        'attempt_id', v_appt.checkout_attempt_id,
        'idempotency_key', v_appt.checkout_idempotency_key
      );
    end if;

    if v_appt.checkout_payload_hash is not null and v_appt.checkout_payload_hash <> p_payload_hash then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_PAYLOAD_MISMATCH',
        'message', 'Payload parameters do not match the pending uncertain attempt.',
        'attempt_id', v_appt.checkout_attempt_id
      );
    end if;

    v_attempt_id := coalesce(v_appt.checkout_attempt_id, gen_random_uuid());
    v_idempotency_key := coalesce(
      v_appt.checkout_idempotency_key,
      'dermai_appt_' || replace(p_appointment_id::text, '-', '') || '_' || substr(md5(random()::text || clock_timestamp()::text), 1, 10)
    );
    v_event_name := 'retry_replayed';
    v_next_status := 'in_flight';

  -- Fresh attempt from idle / cancelled
  else
    v_attempt_id := gen_random_uuid();
    v_idempotency_key := 'dermai_appt_' || replace(p_appointment_id::text, '-', '') || '_' || substr(md5(random()::text || clock_timestamp()::text), 1, 10);
    v_event_name := 'claim_acquired';
    v_next_status := 'in_flight';
  end if;

  select coalesce(max(attempt_sequence), 0) + 1 into v_seq
  from public.checkout_attempt_log
  where attempt_id = v_attempt_id;

  insert into public.checkout_attempt_log (
    appointment_id, attempt_id, attempt_sequence, claim_id, intent_id, idempotency_key,
    payment_method, payload_hash, event, status, reason
  ) values (
    p_appointment_id, v_attempt_id, v_seq, p_claim_id,
    case when v_has_committed_intent then v_appt.payment_reference else null end,
    v_idempotency_key, p_payment_method, p_payload_hash,
    v_event_name, v_next_status, 'Lease acquired for checkout intent processing.'
  );

  update public.patient_appointment
  set checkout_claim_id = p_claim_id,
      checkout_attempt_id = v_attempt_id,
      checkout_status = v_next_status,
      checkout_claim_expires_at = v_expires_at,
      checkout_idempotency_key = v_idempotency_key,
      checkout_payment_method = case
        when v_has_committed_intent and coalesce(v_prior_pay_status, '') not in ('failed', 'cancelled')
          then coalesce(v_appt.checkout_payment_method, p_payment_method)
        else p_payment_method
      end,
      checkout_payload_hash = case
        when v_has_committed_intent and coalesce(v_prior_pay_status, '') not in ('failed', 'cancelled')
          then coalesce(v_appt.checkout_payload_hash, p_payload_hash)
        else p_payload_hash
      end
  where appointment_id = p_appointment_id;

  return jsonb_build_object(
    'success', true,
    'code', 'OK',
    'appointment_id', p_appointment_id,
    'user_id', v_appt.user_id,
    'clinic_id', v_appt.clinic_id,
    'payment_amount', v_appt.payment_amount,
    'payment_status', v_appt.payment_status,
    'payment_reference', v_appt.payment_reference,
    'claim_id', p_claim_id,
    'attempt_id', v_attempt_id,
    'idempotency_key', v_idempotency_key,
    'checkout_idempotency_key', v_idempotency_key,
    'claim_expires_at', v_expires_at,
    'is_retry', (v_appt.checkout_status = 'uncertain' or v_has_committed_intent)
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.claim_email_outbox(p_idempotency_key text, p_email_type text, p_recipient_email text, p_user_id uuid, p_appointment_id uuid, p_payload jsonb DEFAULT '{}'::jsonb, p_lease_seconds integer DEFAULT 120) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_row record;
  v_now timestamptz := now();
  v_lease_expiry timestamptz := v_now + (p_lease_seconds || ' seconds')::interval;
  v_new_token uuid := gen_random_uuid();
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' AND NOT is_admin() THEN
    RETURN jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'message', 'Unauthorized: Only service_role or admin can claim outbox tasks.'
    );
  END IF;

  IF p_idempotency_key IS NULL OR p_recipient_email IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'message', 'Missing required parameters for email outbox claim.'
    );
  END IF;

  -- Step 1: Insert pending record if not present
  INSERT INTO public.email_outbox (
    idempotency_key, email_type, recipient_email, user_id, appointment_id, payload, status
  ) VALUES (
    p_idempotency_key, p_email_type, p_recipient_email, p_user_id, p_appointment_id, p_payload, 'pending'
  )
  ON CONFLICT (idempotency_key) DO NOTHING;

  -- Step 2: Acquire exclusive row lock
  SELECT * INTO v_row
  FROM public.email_outbox
  WHERE idempotency_key = p_idempotency_key
  FOR UPDATE;

  -- Step 3: Skip if already sent
  IF v_row.status = 'sent' THEN
    RETURN jsonb_build_object(
      'success', true,
      'claim_acquired', false,
      'status', 'sent',
      'outbox_id', v_row.outbox_id,
      'message', 'Email has already been sent.'
    );
  END IF;

  -- Step 4: Skip if processing within active lease
  IF v_row.status = 'processing' AND v_row.lease_expires_at IS NOT NULL AND v_row.lease_expires_at > v_now THEN
    RETURN jsonb_build_object(
      'success', true,
      'claim_acquired', false,
      'status', 'processing',
      'outbox_id', v_row.outbox_id,
      'message', 'Email is currently being processed by another worker within lease window.'
    );
  END IF;

  -- Step 5: Dead-letter barrier
  IF (v_row.status = 'failed' OR (v_row.status = 'processing' AND v_row.lease_expires_at IS NOT NULL AND v_row.lease_expires_at <= v_now))
     AND v_row.attempts >= v_row.max_attempts THEN
    UPDATE public.email_outbox
    SET status = 'failed',
        error_details = coalesce(error_details || ' | ', '') || 'Maximum delivery attempts exceeded (' || attempts::text || '/' || max_attempts::text || '). Moved to dead-letter state.',
        lease_expires_at = NULL,
        claim_token = NULL,
        updated_at = v_now
    WHERE outbox_id = v_row.outbox_id;

    RETURN jsonb_build_object(
      'success', false,
      'claim_acquired', false,
      'status', 'failed',
      'outbox_id', v_row.outbox_id,
      'message', 'Maximum delivery attempts exceeded. Moved to failed state.'
    );
  END IF;

  -- Step 6: Acquire claim with fresh fencing token
  UPDATE public.email_outbox
  SET status = 'processing',
      attempts = attempts + 1,
      claim_token = v_new_token,
      last_attempt_at = v_now,
      lease_expires_at = v_lease_expiry,
      updated_at = v_now
  WHERE outbox_id = v_row.outbox_id;

  RETURN jsonb_build_object(
    'success', true,
    'claim_acquired', true,
    'status', 'processing',
    'outbox_id', v_row.outbox_id,
    'claim_token', v_new_token,
    'attempts', v_row.attempts + 1
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_next_email_outbox_batch(p_batch_size integer DEFAULT 10, p_lease_seconds integer DEFAULT 120) RETURNS SETOF public.email_outbox
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_now timestamptz := now();
  v_lease_expiry timestamptz := v_now + (p_lease_seconds || ' seconds')::interval;
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' AND NOT is_admin() THEN
    RAISE EXCEPTION 'ERR_FORBIDDEN: Only service_role or admin can claim outbox batches.';
  END IF;

  -- Sweep expired processing records reaching max attempts directly to 'failed'
  UPDATE public.email_outbox
  SET status = 'failed',
      error_details = coalesce(error_details || ' | ', '') || 'Processing lease expired after reaching maximum attempts (' || attempts::text || '/' || max_attempts::text || '). Moved to dead-letter state.',
      lease_expires_at = NULL,
      claim_token = NULL,
      updated_at = v_now
  WHERE status = 'processing'
    AND lease_expires_at IS NOT NULL
    AND lease_expires_at <= v_now
    AND attempts >= max_attempts;

  RETURN QUERY
  WITH candidate AS (
    SELECT o.outbox_id
    FROM public.email_outbox o
    LEFT JOIN public.patient_appointment a ON a.appointment_id = o.appointment_id
    WHERE (
      o.status = 'pending'
      OR (o.status = 'failed' AND o.attempts < o.max_attempts)
      OR (o.status = 'processing' AND o.lease_expires_at IS NOT NULL AND o.lease_expires_at <= v_now AND o.attempts < o.max_attempts)
    )
    AND o.status <> 'sent'
    AND (
      -- Route 1: Appointment Receipts (Preserves existing appointment payment guards)
      (
        o.appointment_id IS NOT NULL 
        AND a.appointment_id IS NOT NULL 
        AND a.payment_status = 'paid' 
        AND a.status NOT IN ('cancelled', 'rejected')
      )
      OR
      -- Route 2: Subscription Receipts
      (
        o.appointment_id IS NULL 
        AND o.email_type = 'subscription_payment_receipt'
      )
    )
    ORDER BY o.created_at ASC
    LIMIT p_batch_size
    FOR UPDATE OF o SKIP LOCKED
  )
  UPDATE public.email_outbox u
  SET status = 'processing',
      attempts = attempts + 1,
      claim_token = gen_random_uuid(),
      last_attempt_at = v_now,
      lease_expires_at = v_lease_expiry,
      updated_at = v_now
  FROM candidate c
  WHERE u.outbox_id = c.outbox_id
  RETURNING u.*;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_subscription_expiry_delivery(p_subscription_id uuid, p_period_end timestamp with time zone, p_user_id uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  claimed_count INTEGER;
BEGIN
  INSERT INTO public.subscription_expiry_delivery (
    subscription_id,
    period_end,
    user_id
  )
  VALUES (
    p_subscription_id,
    p_period_end,
    p_user_id
  )
  ON CONFLICT (subscription_id, period_end) DO NOTHING;

  UPDATE public.subscription_expiry_delivery
  SET
    email_status = 'sending',
    attempt_count = attempt_count + 1,
    updated_at = pg_catalog.now(),
    last_error = 'SAFE_TO_RETRY_BEFORE_SMTP'
  WHERE subscription_id = p_subscription_id
    AND period_end = p_period_end
    AND user_id = p_user_id
    AND (
      email_status IN ('pending', 'failed')
      OR (
        email_status = 'sending'
        AND last_error = 'SAFE_TO_RETRY_BEFORE_SMTP'
        AND updated_at < pg_catalog.now() - INTERVAL '15 minutes'
      )
    );

  GET DIAGNOSTICS claimed_count = ROW_COUNT;

  RETURN claimed_count = 1;
END;
$$;

CREATE OR REPLACE FUNCTION public.commit_checkout_intent(p_appointment_id uuid, p_claim_id text, p_attempt_id uuid, p_intent_id text, p_method text, p_amount numeric, p_clinic_id uuid, p_user_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_appt record;
  v_pay_rec record;
  v_target_user_id uuid;
  v_target_clinic_id uuid;
  v_match_count integer := 0;
  v_matched_pay_id uuid := null;
  v_matched_paymongo_payment_id text := null;
  v_matched_status text := null;
  v_matched_appt_id uuid := null;
  v_prior_ref_status text;
  v_rows integer := 0;
  v_pay_rows integer := 0;
  v_seq integer := 1;
  v_err_msg text;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and not (
       session_user in ('postgres', 'supabase_admin')
       and nullif(current_setting('request.jwt.claim.role', true), '') is null
     ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'message', 'Checkout commit requires service_role authorization.'
    );
  end if;

  if p_appointment_id is null
     or p_claim_id is null or trim(p_claim_id) = ''
     or p_attempt_id is null
     or p_intent_id is null or trim(p_intent_id) = ''
     or p_method is null or trim(p_method) = '' then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'message', 'Appointment ID, claim ID, attempt ID, intent ID, and payment method are required.'
    );
  end if;

  if p_amount is null or p_amount <= 0 or round(p_amount, 2) <= 0 then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_AMOUNT',
      'message', 'Payment amount must be strictly greater than zero.'
    );
  end if;

  select appointment_id, user_id, clinic_id, payment_amount, payment_status, status,
         payment_reference, checkout_claim_id, checkout_attempt_id, checkout_status,
         checkout_claim_expires_at, checkout_idempotency_key, checkout_payload_hash
  into v_appt
  from public.patient_appointment
  where appointment_id = p_appointment_id
  for update;

  if v_appt.appointment_id is null then
    return jsonb_build_object('success', false, 'code', 'ERR_NOT_FOUND', 'message', 'Appointment not found.');
  end if;

  if v_appt.payment_status = 'paid' then
    return jsonb_build_object('success', false, 'code', 'ERR_ALREADY_PAID', 'message', 'Appointment is already paid.');
  end if;

  if v_appt.payment_status = 'exempt' then
    return jsonb_build_object('success', false, 'code', 'ERR_PAYMENT_EXEMPT', 'message', 'Appointment is payment-exempt and cannot commit payment.');
  end if;

  if v_appt.payment_status in ('cancelled', 'expired')
     or v_appt.status in ('cancelled', 'rejected', 'completed') then
    return jsonb_build_object('success', false, 'code', 'ERR_INVALID_STATE', 'message', 'Appointment is cancelled, expired, rejected, or completed.');
  end if;

  if v_appt.checkout_status = 'reconciliation_required' then
    return jsonb_build_object('success', false, 'code', 'ERR_RECONCILIATION_REQUIRED', 'message', 'Checkout is pending administrative reconciliation.');
  end if;

  if v_appt.checkout_status not in ('in_flight', 'committed') then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_CHECKOUT_STATE',
      'message', 'Checkout state must be in_flight or committed before intent commit.'
    );
  end if;

  if v_appt.checkout_claim_id is distinct from p_claim_id
     or v_appt.checkout_attempt_id is distinct from p_attempt_id
     or v_appt.checkout_claim_expires_at is null
     or v_appt.checkout_claim_expires_at <= now() then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_CLAIM_LOST',
      'message', 'Checkout claim lease was lost, replaced, or expired before commit.',
      'current_claim_id', v_appt.checkout_claim_id,
      'claim_expires_at', v_appt.checkout_claim_expires_at
    );
  end if;

  if v_appt.payment_amount is null
     or v_appt.payment_amount <= 0
     or round(p_amount, 2) <> round(v_appt.payment_amount, 2) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_AMOUNT_MISMATCH',
      'message', 'Supplied payment amount does not match the appointment expected fee.',
      'expected_amount', v_appt.payment_amount,
      'supplied_amount', p_amount
    );
  end if;

  v_target_user_id := coalesce(p_user_id, v_appt.user_id);
  v_target_clinic_id := coalesce(p_clinic_id, v_appt.clinic_id);

  if v_appt.user_id is not null and p_user_id is not null and v_appt.user_id <> p_user_id then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTEGRITY_MISMATCH',
      'message', 'Checkout user does not match appointment owner.'
    );
  end if;

  if v_appt.clinic_id is not null and p_clinic_id is not null and v_appt.clinic_id <> p_clinic_id then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTEGRITY_MISMATCH',
      'message', 'Checkout clinic does not match appointment clinic.'
    );
  end if;

  if v_appt.payment_reference is not null
     and v_appt.payment_reference like 'pi_%'
     and v_appt.payment_reference <> p_intent_id then
    select status into v_prior_ref_status
    from public.user_payment
    where (paymongo_payment_id = v_appt.payment_reference
           or paymongo_payment_intent_id = v_appt.payment_reference)
      and (appointment_id is null or appointment_id = p_appointment_id)
    order by
      case when status in ('success', 'reconciliation_required') then 0 else 1 end,
      created_at desc
    limit 1;

    if coalesce(v_prior_ref_status, 'processing') not in ('failed', 'cancelled') then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INTENT_CONFLICT',
        'message', 'Existing active payment intent must be confirmed failed or cancelled before committing a new intent.'
      );
    end if;
  end if;

  if exists (
    select 1 from public.patient_appointment
    where payment_reference = p_intent_id
      and appointment_id <> p_appointment_id
  ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTEGRITY_MISMATCH',
      'message', 'Payment intent is already linked to another appointment.'
    );
  end if;

  -- Serialize commits referencing the same p_intent_id across appointments because
  -- user_payment.paymongo_payment_intent_id does not have its own unique index on MAIN.
  perform pg_advisory_xact_lock(hashtext('user_payment_intent:' || p_intent_id));

  for v_pay_rec in
    select payment_id, appointment_id, user_id, clinic_id, status,
           paymongo_payment_id, paymongo_payment_intent_id
    from public.user_payment
    where paymongo_payment_id = p_intent_id
       or paymongo_payment_intent_id = p_intent_id
    order by payment_id
    for update
  loop
    v_match_count := v_match_count + 1;

    if v_pay_rec.appointment_id is not null and v_pay_rec.appointment_id <> p_appointment_id then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INTEGRITY_MISMATCH',
        'message', 'Payment reference already belongs to a different appointment.'
      );
    end if;

    if v_target_user_id is not null and v_pay_rec.user_id is not null and v_pay_rec.user_id <> v_target_user_id then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INTEGRITY_MISMATCH',
        'message', 'Payment reference already belongs to a different user.'
      );
    end if;

    if v_target_clinic_id is not null and v_pay_rec.clinic_id is not null and v_pay_rec.clinic_id <> v_target_clinic_id then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_INTEGRITY_MISMATCH',
        'message', 'Payment reference already belongs to a different clinic.'
      );
    end if;

    if v_pay_rec.status = 'success' then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_ALREADY_PAID',
        'message', 'Payment intent has already been fulfilled as successful.'
      );
    end if;

    if v_pay_rec.status = 'reconciliation_required' then
      return jsonb_build_object(
        'success', false,
        'code', 'ERR_RECONCILIATION_REQUIRED',
        'message', 'Payment ledger record requires administrative reconciliation and cannot be modified.'
      );
    end if;

    v_matched_pay_id := v_pay_rec.payment_id;
    v_matched_paymongo_payment_id := v_pay_rec.paymongo_payment_id;
    v_matched_status := v_pay_rec.status;
    v_matched_appt_id := v_pay_rec.appointment_id;
  end loop;

  if v_match_count > 1 then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTENT_CONFLICT',
      'message', 'Multiple payment ledger rows already exist for this PaymentIntent ID.'
    );
  end if;

  -- Reject if an existing non-processing row matched via paymongo_payment_intent_id
  -- already carries a different non-null paymongo_payment_id (e.g. a real pay_* ID),
  -- while allowing safe in-place reuse of an owned 'processing' or NULL-payment_id row.
  if v_matched_pay_id is not null
     and v_matched_paymongo_payment_id is not null
     and v_matched_paymongo_payment_id <> p_intent_id
     and not (
       v_matched_status = 'processing'
       and v_matched_appt_id = p_appointment_id
     ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTENT_CONFLICT',
      'message', 'An existing payment ledger record with a different paymongo_payment_id already references this PaymentIntent.'
    );
  end if;

  -- Atomic subtransaction: any write failure rolls back patient_appointment, user_payment, and checkout_attempt_log
  begin
    update public.patient_appointment
    set payment_reference = p_intent_id,
        checkout_status = 'committed',
        checkout_claim_id = null,
        checkout_claim_expires_at = null,
        checkout_uncertain_at = null,
        checkout_uncertain_reason = null
    where appointment_id = p_appointment_id
      and checkout_claim_id = p_claim_id
      and checkout_attempt_id = p_attempt_id;

    get diagnostics v_rows = row_count;
    if v_rows <> 1 then
      raise exception 'ERR_COMMIT_FAILED: Failed to lock and commit appointment row.';
    end if;

    if v_matched_pay_id is not null then
      -- Reuse matching owned row directly without inserting a duplicate ledger row
      update public.user_payment
      set status = 'processing',
          paymongo_payment_id = coalesce(paymongo_payment_id, p_intent_id),
          paymongo_payment_intent_id = coalesce(paymongo_payment_intent_id, p_intent_id),
          reference_number = coalesce(reference_number, coalesce(paymongo_payment_id, p_intent_id)),
          appointment_id = coalesce(appointment_id, p_appointment_id),
          user_id = coalesce(user_id, v_target_user_id),
          clinic_id = coalesce(clinic_id, v_target_clinic_id)
      where payment_id = v_matched_pay_id
        and (appointment_id is null or appointment_id = p_appointment_id)
        and (user_id is null or v_target_user_id is null or user_id = v_target_user_id)
        and (clinic_id is null or v_target_clinic_id is null or clinic_id = v_target_clinic_id)
        and status not in ('success', 'reconciliation_required');

      get diagnostics v_pay_rows = row_count;
    else
      -- Matches MAIN's existing idx_user_payment_paymongo_payment_id partial index directly
      insert into public.user_payment (
        amount, payment_date, method, status, user_id,
        reference_number, paymongo_payment_id, paymongo_payment_intent_id,
        appointment_id, clinic_id, payment_type
      ) values (
        round(p_amount, 2), now(), p_method, 'processing', v_target_user_id,
        p_intent_id, p_intent_id, p_intent_id,
        p_appointment_id, v_target_clinic_id, 'appointment_consultation'
      )
      on conflict (paymongo_payment_id) where paymongo_payment_id is not null do update set
        status = case
          when public.user_payment.status in ('success', 'reconciliation_required')
            then public.user_payment.status
          else 'processing'
        end,
        paymongo_payment_intent_id = coalesce(public.user_payment.paymongo_payment_intent_id, excluded.paymongo_payment_intent_id),
        appointment_id = coalesce(public.user_payment.appointment_id, excluded.appointment_id),
        user_id = coalesce(public.user_payment.user_id, excluded.user_id),
        clinic_id = coalesce(public.user_payment.clinic_id, excluded.clinic_id)
      where (public.user_payment.appointment_id is null or public.user_payment.appointment_id = excluded.appointment_id)
        and (public.user_payment.user_id is null or excluded.user_id is null or public.user_payment.user_id = excluded.user_id)
        and (public.user_payment.clinic_id is null or excluded.clinic_id is null or public.user_payment.clinic_id = excluded.clinic_id)
        and public.user_payment.status not in ('success', 'reconciliation_required');

      get diagnostics v_pay_rows = row_count;
    end if;

    if v_pay_rows <> 1 then
      raise exception 'ERR_INTEGRITY_MISMATCH: Payment reference ownership or terminal-status conflict during ledger upsert.';
    end if;

    select coalesce(max(attempt_sequence), 0) + 1 into v_seq
    from public.checkout_attempt_log
    where attempt_id = p_attempt_id;

    insert into public.checkout_attempt_log (
      appointment_id, attempt_id, attempt_sequence, claim_id, intent_id, idempotency_key,
      payment_method, payload_hash, event, status, reason
    ) values (
      p_appointment_id, p_attempt_id, v_seq, p_claim_id, p_intent_id,
      coalesce(v_appt.checkout_idempotency_key, 'unknown'),
      p_method,
      coalesce(v_appt.checkout_payload_hash, 'unknown'),
      'intent_committed', 'committed', 'Payment intent committed and tracked successfully.'
    );
  exception when others then
    get stacked diagnostics v_err_msg = message_text;
    -- All DML inside the subtransaction block above is automatically rolled back
    return jsonb_build_object(
      'success', false,
      'code', case
        when v_err_msg like 'ERR_COMMIT_FAILED%' then 'ERR_COMMIT_FAILED'
        else 'ERR_INTEGRITY_MISMATCH'
      end,
      'message', v_err_msg
    );
  end;

  return jsonb_build_object(
    'success', true,
    'code', 'OK',
    'appointment_id', p_appointment_id,
    'payment_reference', p_intent_id,
    'checkout_status', 'committed'
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.confirm_appointment_payment(p_appointment_id uuid, p_payment_id text DEFAULT NULL::text, p_payment_method text DEFAULT NULL::text, p_amount numeric DEFAULT NULL::numeric, p_clinic_id uuid DEFAULT NULL::uuid, p_doctor_id uuid DEFAULT NULL::uuid, p_user_id uuid DEFAULT NULL::uuid, p_patient_email text DEFAULT NULL::text, p_payment_intent_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare v_before public.patient_appointment%rowtype; v_row public.patient_appointment%rowtype;
 v_ledger public.user_payment%rowtype; v_count integer; v_queue integer; v_doc_uid uuid; v_day date;
begin
 if coalesce(auth.role(),'')<>'service_role' then raise exception 'ERR_FORBIDDEN: Verified server payment handler required'; end if;
 if p_payment_id is null or left(p_payment_id,4)<>'pay_' or p_payment_intent_id is null or left(p_payment_intent_id,3)<>'pi_'
   or p_amount is null or p_amount::text in ('NaN','Infinity','-Infinity') or p_amount<=0 or p_amount<>round(p_amount,2)
   or p_user_id is null or p_clinic_id is null then raise exception 'ERR_PAYMENT_INPUT: Invalid verified payment evidence'; end if;
 perform pg_advisory_xact_lock(hashtextextended('appointment-payment:'||p_payment_id,0));
 select * into v_before from public.patient_appointment where appointment_id=p_appointment_id;
 if not found then raise exception 'ERR_NOT_FOUND: Saved appointment is missing'; end if;
 v_day:=(v_before.date at time zone 'Asia/Manila')::date;
 -- Same lock order as hold acquisition: day scope, then row. Recheck after locking.
 perform pg_advisory_xact_lock(hashtextextended('appointment-day:'||v_before.clinic_id::text||':'||coalesce(v_before.assigned_doctor_id::text,'unassigned')||':'||coalesce(v_day::text,'none'),0));
 select * into v_row from public.patient_appointment where appointment_id=p_appointment_id for update;
 if v_row.clinic_id is distinct from v_before.clinic_id or v_row.assigned_doctor_id is distinct from v_before.assigned_doctor_id
   or v_row.date is distinct from v_before.date then raise exception 'ERR_RETRY: Appointment changed while confirming payment'; end if;
 if v_row.user_id is distinct from p_user_id or v_row.clinic_id is distinct from p_clinic_id then
   raise exception 'ERR_PAYMENT_LINK: Patient or clinic mismatch';
 end if;
 select count(*) into v_count from public.user_payment where paymongo_payment_id=p_payment_id;
 if v_count>1 then raise exception 'ERR_PAYMENT_HISTORY: Duplicate historical payment references require manual review'; end if;
 select * into v_ledger from public.user_payment where paymongo_payment_id=p_payment_id;
 if found and (v_ledger.appointment_id is distinct from p_appointment_id or v_ledger.user_id is distinct from p_user_id
   or v_ledger.clinic_id is distinct from p_clinic_id or v_ledger.amount is distinct from p_amount
   or v_ledger.status<>'success' or v_ledger.paymongo_payment_intent_id is distinct from p_payment_intent_id) then
   raise exception 'ERR_PAYMENT_REUSE: Existing ledger does not match this appointment';
 end if;
 if exists(select 1 from public.patient_appointment where payment_reference=p_payment_id and appointment_id<>p_appointment_id) then
   raise exception 'ERR_PAYMENT_REUSE: Reference belongs to another appointment';
 end if;
 if v_row.payment_status='paid' then
   if v_row.payment_reference is distinct from p_payment_id or v_row.payment_amount is distinct from p_amount or v_ledger.payment_id is null then
     raise exception 'ERR_ALREADY_PAID: Conflicting or incomplete paid history';
   end if;
   return jsonb_build_object('success',true,'already_processed',true,'appointment_id',p_appointment_id,'payment_status','paid','status',v_row.status,'queue_number',v_row.queue_number);
 end if;
 if v_row.status not in ('pending','confirmed') or v_row.doctor_status='rejected' or v_row.payment_status is distinct from 'pending_hold'
    or v_row.payment_hold_expires_at is null or v_row.payment_hold_expires_at<=clock_timestamp()
    or v_row.date is null or v_row.date<=clock_timestamp() then
   raise exception 'ERR_APPOINTMENT_STATE: Only a valid, unexpired, future held booking can accept first settlement';
 end if;
 if v_row.payment_reference is distinct from p_payment_intent_id then raise exception 'ERR_PAYMENT_INTENT: Verified intent differs from bound checkout'; end if;
 if v_row.assigned_doctor_id is distinct from p_doctor_id then raise exception 'ERR_PAYMENT_DOCTOR: Checkout doctor differs from saved assignment'; end if;
 if p_doctor_id is not null and not exists(select 1 from public.clinic_doctor where doctor_id=p_doctor_id and clinic_id=p_clinic_id and lower(status)='active') then
   raise exception 'ERR_PAYMENT_DOCTOR: Assigned doctor is not active in this clinic';
 end if;
 if v_row.payment_amount is null or v_row.payment_amount<=0 or v_row.payment_amount is distinct from p_amount then
   raise exception 'ERR_PAYMENT_AMOUNT: Verified amount differs from the reserved clinic fee';
 end if;
 if v_row.queue_number is not null then raise exception 'ERR_HOLD_QUEUE: Held appointment already has a queue number'; end if;
 select coalesce(max(queue_number),0)+1 into v_queue from public.patient_appointment
 where clinic_id=p_clinic_id and assigned_doctor_id is not distinct from v_row.assigned_doctor_id
   and (date at time zone 'Asia/Manila')::date=v_day and queue_number>0;
 update public.patient_appointment set payment_status='paid',paid_at=clock_timestamp(),payment_reference=p_payment_id,
   payment_hold_expires_at=null,queue_number=v_queue,schedule_sent_to_doctor=true,
   clinic_note=concat_ws(' | ',nullif(clinic_note,''),'Paid Online ('||coalesce(p_payment_method,'Online Payment')||' Ref: '||p_payment_id||')')
 where appointment_id=p_appointment_id;
 if v_ledger.payment_id is null then
   insert into public.user_payment(user_id,appointment_id,clinic_id,amount,method,status,payment_type,
     reference_number,paymongo_payment_id,paymongo_payment_intent_id,payment_date)
   values(p_user_id,p_appointment_id,p_clinic_id,p_amount,coalesce(p_payment_method,'Online Payment'),'success',
     'appointment_consultation',p_payment_id,p_payment_id,p_payment_intent_id,clock_timestamp());
 end if;
 -- Optional notifications cannot undo a verified payment; duplicate calls return above.
 begin
   insert into public.user_notification(user_id,type,subtype,title,body,metadata,is_read)
   values(p_user_id,'appointment-scheduled','payment_confirmed','Appointment Payment Confirmed',
     'Your consultation payment was verified. Your doctor will review the appointment.',
     jsonb_build_object('appointment_id',p_appointment_id,'clinic_id',p_clinic_id,'queue_number',v_queue),false);
   select user_id into v_doc_uid from public.clinic_doctor where doctor_id=v_row.assigned_doctor_id;
   if v_doc_uid is not null then
     insert into public.user_notification(user_id,type,subtype,title,body,metadata,is_read)
     values(v_doc_uid,'appointment_request','new_booking','New Appointment Booking','A paid appointment is awaiting your review.',
       jsonb_build_object('appointment_id',p_appointment_id,'clinic_id',p_clinic_id,'patient_id',p_user_id,
         'link','/doctor/appointments?review='||p_appointment_id::text),false);
   end if;
 exception when others then raise warning 'Optional booking notification failed (SQLSTATE %)',SQLSTATE;
 end;
 return jsonb_build_object('success',true,'already_processed',false,'appointment_id',p_appointment_id,
   'payment_status','paid','status',v_row.status,'queue_number',v_queue,'payment_reference',p_payment_id,'amount',p_amount);
end $$;

CREATE OR REPLACE FUNCTION public.confirm_doctor_schedule_block(p_clinic_id uuid, p_doctor_id uuid, p_date date, p_scope text, p_reason text, p_slot_time text DEFAULT NULL::text, p_shift_id text DEFAULT NULL::text, p_request_id uuid DEFAULT NULL::uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare v_id uuid; snapshot jsonb; g jsonb; s jsonb; a timestamptz; z timestamptz; request_row public.doctor_schedule_block%rowtype;
begin
 if not public.can_manage_doctor_blocks(p_clinic_id) then raise exception 'Only the authorized clinic owner can confirm schedule blocks' using errcode='42501'; end if;
 if p_date is null or p_date<(clock_timestamp() at time zone 'Asia/Manila')::date or nullif(trim(p_reason),'') is null then raise exception 'A current/future date and reason are required'; end if;
 if not exists(select 1 from public.clinic_doctor where doctor_id=p_doctor_id and clinic_id=p_clinic_id and lower(status)='active' and user_id is not null) then raise exception 'Doctor is not active in this clinic'; end if;
 perform pg_advisory_xact_lock(hashtextextended('appointment-day:'||p_clinic_id::text||':'||p_doctor_id::text||':'||p_date::text,0));
 if p_request_id is not null then
  select * into request_row from public.doctor_schedule_block where block_id=p_request_id for update;
  if not found or request_row.clinic_id<>p_clinic_id or request_row.doctor_id<>p_doctor_id or request_row.schedule_date<>p_date then raise exception 'Emergency report does not match this doctor and date'; end if;
  if request_row.state='active' then return request_row.block_id; end if;
  if request_row.state<>'requested' then raise exception 'This emergency report is no longer pending'; end if;
 end if;
 if p_scope='day' then
  a:=p_date::timestamp at time zone 'Asia/Manila'; z:=(p_date+1)::timestamp at time zone 'Asia/Manila';
 elsif p_scope in ('slot','shift') then
  snapshot:=public.appointment_availability_without_blocks(p_clinic_id,p_doctor_id,p_date,null);
  if p_scope='shift' then
   select value into g from jsonb_array_elements(snapshot->'groups') where value->'shift'->>'id'=p_shift_id;
   if g is null then raise exception 'Choose a saved shift'; end if;
   a:=(p_date+(g->'shift'->>'startTime')::time) at time zone 'Asia/Manila';
   z:=(p_date+(g->'shift'->>'endTime')::time) at time zone 'Asia/Manila';
  else
   select slot into s from jsonb_array_elements(snapshot->'groups') grp cross join lateral jsonb_array_elements(grp->'slots') slot where slot->>'slotTime'=p_slot_time limit 1;
   if s is null then raise exception 'Choose a slot from the saved doctor schedule'; end if;
   a:=(p_date+(s->>'slotTime')::time) at time zone 'Asia/Manila'; z:=a+make_interval(mins=>(s->>'durationMinutes')::integer);
  end if;
 else raise exception 'Choose slot, shift or day'; end if;
 if p_request_id is null then
  insert into public.doctor_schedule_block(clinic_id,doctor_id,schedule_date,block_scope,state,starts_at,ends_at,reason,requested_by,confirmed_by,confirmed_at)
  values(p_clinic_id,p_doctor_id,p_date,p_scope,'active',a,z,trim(p_reason),auth.uid(),auth.uid(),clock_timestamp()) returning block_id into v_id;
 else
  update public.doctor_schedule_block set block_scope=p_scope,state='active',starts_at=a,ends_at=z,reason=trim(p_reason),confirmed_by=auth.uid(),confirmed_at=clock_timestamp() where block_id=p_request_id returning block_id into v_id;
 end if;
 return v_id;
end $$;

CREATE OR REPLACE FUNCTION public.current_role_name() RETURNS character varying
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select role from "user" where user_id = auth.uid();
$$;

CREATE OR REPLACE FUNCTION public.enforce_user_role_protection()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_existing record;
BEGIN
  IF current_user NOT IN ('postgres', 'service_role', 'supabase_admin', 'supabase_auth_admin')
     AND NOT public.is_admin()
  THEN
    IF TG_OP = 'INSERT' THEN
      -- On UPSERT conflict, allow matching existing role/status; on brand-new INSERT, force active patient only
      SELECT u.role, u.account_status INTO v_existing
      FROM public."user" u
      WHERE u.user_id = NEW.user_id;

      IF FOUND THEN
        IF NEW.role IS DISTINCT FROM v_existing.role THEN
          RAISE EXCEPTION 'Only administrators can modify user roles'
            USING ERRCODE = '42501';
        END IF;
        IF NEW.account_status IS DISTINCT FROM v_existing.account_status THEN
          RAISE EXCEPTION 'Only administrators can modify account status'
            USING ERRCODE = '42501';
        END IF;
      ELSE
        IF lower(coalesce(NEW.role, 'patient')) <> 'patient' THEN
          RAISE EXCEPTION 'Users cannot self-assign privileged roles on registration'
            USING ERRCODE = '42501';
        END IF;
        IF lower(coalesce(NEW.account_status, 'active')) <> 'active' THEN
          RAISE EXCEPTION 'Users cannot set non-active account status on registration'
            USING ERRCODE = '42501';
        END IF;
      END IF;
    ELSIF TG_OP = 'UPDATE' THEN
      IF NEW.account_status IS DISTINCT FROM OLD.account_status THEN
        RAISE EXCEPTION 'Only administrators can modify account status'
          USING ERRCODE = '42501';
      END IF;
      IF NEW.role IS DISTINCT FROM OLD.role THEN
        -- Permit patient -> clinic ONLY when authenticated user already owns a clinic row
        -- by immutable user_id and account_status is unchanged (verified above).
        IF OLD.role = 'patient'
           AND NEW.role = 'clinic'
           AND NEW.account_status IS NOT DISTINCT FROM OLD.account_status
           AND auth.uid() IS NOT NULL
           AND OLD.user_id = auth.uid()
           AND EXISTS (
             SELECT 1 FROM public.clinic c WHERE c.owner_user_id = auth.uid()
           )
        THEN
          NULL;
        ELSE
          RAISE EXCEPTION 'Only administrators can modify user roles'
            USING ERRCODE = '42501';
        END IF;
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.enforce_user_role_protection() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.enforce_user_role_protection() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.enforce_user_role_protection() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.finalize_email_outbox(p_outbox_id uuid, p_success boolean, p_error text DEFAULT NULL::text, p_claim_token uuid DEFAULT NULL::uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_now timestamptz := now();
  v_current_status text;
  v_rows_affected integer;
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' AND NOT is_admin() THEN
    RETURN jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'message', 'Unauthorized: Only service_role or admin can finalize outbox tasks.'
    );
  END IF;

  -- Strict Enforcement: Claim token is mandatory
  IF p_claim_token IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'message', 'Missing required claim token for fenced outbox finalization.'
    );
  END IF;

  SELECT status INTO v_current_status
  FROM public.email_outbox
  WHERE outbox_id = p_outbox_id;

  IF v_current_status IS NULL THEN
    RETURN jsonb_build_object('success', false, 'code', 'ERR_NOT_FOUND', 'message', 'Outbox task not found.');
  END IF;

  -- Terminal state check: An already 'sent' email can never be overwritten
  IF v_current_status = 'sent' THEN
    RETURN jsonb_build_object(
      'success', true,
      'status', 'sent',
      'message', 'Email is already finalized as sent. State preserved.'
    );
  END IF;

  -- Strict atomic conditional update: requires exact claim_token and status='processing'
  IF p_success THEN
    UPDATE public.email_outbox
    SET status = 'sent',
        sent_at = v_now,
        lease_expires_at = NULL,
        claim_token = NULL,
        error_details = NULL,
        updated_at = v_now
    WHERE outbox_id = p_outbox_id
      AND status = 'processing'
      AND claim_token = p_claim_token;
  ELSE
    UPDATE public.email_outbox
    SET status = 'failed',
        lease_expires_at = NULL,
        claim_token = NULL,
        error_details = p_error,
        updated_at = v_now
    WHERE outbox_id = p_outbox_id
      AND status = 'processing'
      AND claim_token = p_claim_token;
  END IF;

  GET DIAGNOSTICS v_rows_affected = ROW_COUNT;

  IF v_rows_affected = 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'code', 'ERR_LEASE_LOST',
      'message', 'Finalization rejected: claim token mismatch, lease expired and claimed by another worker, or task already finalized.'
    );
  END IF;

  RETURN jsonb_build_object('success', true, 'status', CASE WHEN p_success THEN 'sent' ELSE 'failed' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.fulfill_appointment_payment_atomic(p_paymongo_payment_id text, p_payment_intent_id text, p_appointment_id uuid, p_user_id uuid, p_amount numeric, p_payment_method text DEFAULT 'gcash'::text, p_currency text DEFAULT 'PHP'::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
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
  v_cal_date date;
  v_time_clean varchar(20);
  v_locked_cal_date date;
  v_locked_time_clean varchar(20);
  v_lock_key bigint;
  v_slot_lock_key bigint;
  v_locked_first boolean;
  v_locked_second boolean;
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

  -- 2A. Pre-read slot coordinates to acquire slot advisory locks BEFORE the row lock.
  --     Acquiring advisory locks (in LEAST -> GREATEST order) before SELECT ... FOR UPDATE
  --     matches the lock acquisition order in acquire_appointment_slot_hold() and prevents deadlocks.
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
  perform pg_advisory_xact_lock(least(v_lock_key, v_slot_lock_key));
  if v_lock_key <> v_slot_lock_key then
    perform pg_advisory_xact_lock(greatest(v_lock_key, v_slot_lock_key));
  end if;

  -- 2B. Lock appointment row with SELECT ... FOR UPDATE to serialize concurrent fulfillment/cancellation
  select appointment_id, user_id, clinic_id, payment_status, status, clinic_note,
         payment_hold_expires_at, payment_amount, patient_name, patient_email,
         date, time, batch_time, assigned_doctor_id, payment_reference, doctor_status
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
  -- If they changed concurrently between 2A and 2B, acquire the updated slot advisory locks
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
    v_locked_first := pg_try_advisory_xact_lock(least(v_lock_key, v_slot_lock_key));
    if v_lock_key <> v_slot_lock_key then
      v_locked_second := pg_try_advisory_xact_lock(greatest(v_lock_key, v_slot_lock_key));
    else
      v_locked_second := true;
    end if;

    if not (v_locked_first and v_locked_second) then
      raise exception using
        errcode = '40001',
        message = 'ERR_CONCURRENT_SLOT_CHANGE: Appointment slot coordinates changed concurrently; retry payment fulfillment.';
    end if;
  end if;

  -- 2C. Authoritative Clinic and Doctor Name Resolution
  select name into v_clinic_name from public.clinic where clinic_id = v_appt.clinic_id;
  if v_appt.assigned_doctor_id is not null then
    select doctor_name into v_doctor_name from public.clinic_doctor where doctor_id = v_appt.assigned_doctor_id;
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

  -- 5. Idempotency Check: Appointment already paid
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
    'is_overpayment', v_is_overpayment,
    'overpayment_amount', v_overpayment_diff,
    'earned_fee', v_earned_fee,
    'captured_amount', p_amount,
    'payment_reference', p_paymongo_payment_id
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.get_appointment_availability(p_clinic_id uuid, p_doctor_id uuid, p_date date) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
 select public.appointment_availability_snapshot(p_clinic_id,p_doctor_id,p_date,null);
$$;

CREATE OR REPLACE FUNCTION public.get_in_demand_doctor_ids() RETURNS TABLE(doctor_id uuid)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  SELECT cd.doctor_id
  FROM public.clinic_doctor cd
  JOIN public.clinic c 
    ON c.clinic_id = cd.clinic_id
  JOIN public.patient_appointment a 
    ON a.assigned_doctor_id = cd.doctor_id 
   AND a.clinic_id = cd.clinic_id
  WHERE cd.doctor_id IS NOT NULL
    AND lower(cd.status) = 'active'
    AND lower(c.status) = 'approved'
    AND lower(a.payment_status) = 'paid'
    AND lower(a.status) IN ('confirmed', 'completed')
    AND coalesce(a.date, a.created_at) >= (now() - interval '90 days')
  GROUP BY cd.doctor_id
  HAVING count(DISTINCT a.appointment_id) >= 3;
$$;

CREATE OR REPLACE FUNCTION public.get_my_active_appointment_hold(p_clinic_id uuid DEFAULT NULL::uuid) RETURNS TABLE(appointment_id uuid, clinic_id uuid, assigned_doctor_id uuid, slot_date date, slot_time text, payment_hold_expires_at timestamp with time zone, db_now timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_user_id uuid := auth.uid();
  v_now timestamptz := now();
begin
  if v_user_id is null then
    return;
  end if;

  return query
  select
    pa.appointment_id,
    pa.clinic_id,
    pa.assigned_doctor_id,
    (pa.date at time zone 'Asia/Manila')::date as slot_date,
    left(trim(coalesce(pa.time, pa.batch_time, '')), 5) as slot_time,
    pa.payment_hold_expires_at,
    v_now as db_now
  from public.patient_appointment pa
  where pa.user_id = v_user_id
    and (p_clinic_id is null or pa.clinic_id = p_clinic_id)
    and pa.payment_status in ('pending_hold', 'failed')
    and pa.payment_hold_expires_at is not null
    and pa.payment_hold_expires_at > v_now
    and pa.status not in ('cancelled', 'rejected')
    and (pa.doctor_status is null or pa.doctor_status <> 'rejected')
  order by pa.payment_hold_expires_at desc
  limit 1;
end;
$$;

CREATE OR REPLACE FUNCTION public.get_occupied_appointment_slots(p_clinic_id uuid, p_date date, p_doctor_id uuid DEFAULT NULL::uuid) RETURNS TABLE(slot_time character varying, slot_date date, assigned_doctor_id uuid, clinic_id uuid, occupancy_type character varying, payment_hold_expires_at timestamp with time zone, db_now timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_today_manila date;
begin
  if p_clinic_id is null or p_date is null then
    return;
  end if;

  if not exists (select 1 from public.clinic c where c.clinic_id = p_clinic_id) then
    return;
  end if;

  v_today_manila := (timezone('Asia/Manila', now()))::date;

  if p_date < (v_today_manila - interval '365 days')::date
     or p_date > (v_today_manila + interval '730 days')::date then
    return;
  end if;

  return query
  select distinct on (occ.slot_time, occ.assigned_doctor_id)
    occ.slot_time,
    occ.slot_date,
    occ.assigned_doctor_id,
    occ.clinic_id,
    occ.occupancy_type,
    occ.payment_hold_expires_at,
    occ.db_now
  from (
    select
      left(trim(coalesce(pa.time, pa.batch_time, '')), 5)::varchar as slot_time,
      (pa.date at time zone 'Asia/Manila')::date as slot_date,
      pa.assigned_doctor_id as assigned_doctor_id,
      pa.clinic_id as clinic_id,
      case
        when pa.payment_status in ('pending_hold', 'failed')
         and pa.payment_hold_expires_at is not null
         and pa.payment_hold_expires_at > now()
          then 'reserved'::varchar
        else 'booked'::varchar
      end as occupancy_type,
      case
        when pa.payment_status in ('pending_hold', 'failed') then pa.payment_hold_expires_at
        else null
      end as payment_hold_expires_at,
      now() as db_now
    from public.patient_appointment pa
    where pa.clinic_id = p_clinic_id
      and ((pa.date at time zone 'Asia/Manila')::date = p_date)
      -- doctor-specific view still includes unassigned (clinic-wide) occupancy
      and (p_doctor_id is null or pa.assigned_doctor_id = p_doctor_id or pa.assigned_doctor_id is null)
      and pa.status not in ('cancelled', 'rejected')
      and (pa.doctor_status is null or pa.doctor_status <> 'rejected')
      and not (
        pa.payment_status is not null
        and pa.payment_status in ('expired', 'cancelled')
      )
      -- expired holds (database clock) never occupy a slot
      and not (
        pa.payment_status is not null
        and pa.payment_status in ('pending_hold', 'failed')
        and (pa.payment_hold_expires_at is null or pa.payment_hold_expires_at <= now())
      )
  ) occ
  -- BOOKED beats RESERVED for the same slot/doctor scope
  order by occ.slot_time, occ.assigned_doctor_id,
           case when occ.occupancy_type = 'booked' then 0 else 1 end,
           occ.payment_hold_expires_at desc nulls last;
end;
$$;

CREATE OR REPLACE FUNCTION public.get_owned_doctor_other_shifts(target_doctor_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare target_user_id uuid; target_clinic_id uuid;
begin
  select cd.user_id, cd.clinic_id into target_user_id, target_clinic_id
  from public.clinic_doctor cd
  join public.clinic c on c.clinic_id = cd.clinic_id
  where cd.doctor_id = target_doctor_id and c.owner_user_id = auth.uid();
  if not found then
    raise exception 'Doctor is not affiliated with a clinic you own' using errcode = '42501';
  end if;
  if target_user_id is null then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'clinic_id', cd.clinic_id, 'doctor_id', cd.doctor_id,
      'duty_days', cd.duty_days, 'duty_start_time', cd.duty_start_time,
      'duty_end_time', cd.duty_end_time, 'duty_schedule', cd.duty_schedule,
      'clinic', jsonb_build_object('name', c.name)
    )) from public.clinic_doctor cd
    join public.clinic c on c.clinic_id = cd.clinic_id
    where cd.user_id = target_user_id and cd.clinic_id <> target_clinic_id
      and lower(cd.status) = 'active'
  ), '[]'::jsonb);
end;
$$;

CREATE OR REPLACE FUNCTION public.guard_appointment_hold_availability() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare snapshot jsonb; day_n date:=(NEW.date at time zone 'Asia/Manila')::date; scope text; scopes text[];
begin
 if not public.appointment_reservation_active(NEW.status,NEW.doctor_status,NEW.payment_status,NEW.payment_hold_expires_at,clock_timestamp()) then return NEW; end if;
 scope:='appointment-day:'||NEW.clinic_id::text||':'||NEW.assigned_doctor_id::text||':'||day_n::text;
 if TG_OP='UPDATE' then
  if NEW.date is not distinct from OLD.date and NEW.time is not distinct from OLD.time and NEW.batch_time is not distinct from OLD.batch_time
   and NEW.assigned_doctor_id is not distinct from OLD.assigned_doctor_id and NEW.clinic_id is not distinct from OLD.clinic_id
   and public.appointment_reservation_active(OLD.status,OLD.doctor_status,OLD.payment_status,OLD.payment_hold_expires_at,clock_timestamp()) then return NEW; end if;
  scopes:=array[scope,'appointment-day:'||OLD.clinic_id::text||':'||coalesce(OLD.assigned_doctor_id::text,'unassigned')||':'||(OLD.date at time zone 'Asia/Manila')::date::text];
  -- UPDATE has already locked a row. Never wait here behind settlement's day
  -- lock while it waits for that row: return a bounded, retryable conflict.
  for scope in select distinct x from unnest(scopes) x order by x loop
   if not pg_try_advisory_xact_lock(hashtextextended(scope,0)) then
    raise exception 'ERR_QUEUE_CONTENTION: Appointment scope is busy; retry the reschedule' using errcode='40001';
   end if;
  end loop;
 else perform pg_advisory_xact_lock(hashtextextended(scope,0));
 end if;
 perform 1 from public.clinic_doctor where doctor_id=NEW.assigned_doctor_id for share;
 snapshot:=public.appointment_availability_snapshot(NEW.clinic_id,NEW.assigned_doctor_id,day_n,NEW.appointment_id);
 if not exists(select 1 from jsonb_array_elements(snapshot->'groups') g cross join lateral jsonb_array_elements(g->'slots') s
  where (s->>'isAvailable')::boolean and not (s->>'canResume')::boolean
   and public.appointment_clock_minutes(s->>'slotTime')=coalesce(public.appointment_clock_minutes(NEW.batch_time),public.appointment_clock_minutes(NEW.time))) then
  raise exception 'ERR_SLOT_UNAVAILABLE: The appointment slot is unavailable or the shift is at capacity';
 end if;
 return NEW;
end $$;

CREATE OR REPLACE FUNCTION public.guard_appointment_queue_history() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
begin
 raise exception 'Appointment queue transition history is append-only' using errcode='42501';
end $$;

CREATE OR REPLACE FUNCTION public.guard_appointment_schedule_block() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare day_n date:=(NEW.date at time zone 'Asia/Manila')::date; duration_n integer; snapshot jsonb; start_n timestamptz;
begin
 if NEW.assigned_doctor_id is null or NEW.date is null or NEW.status not in ('pending','confirmed') or NEW.doctor_status='rejected' then return NEW; end if;
 if TG_OP='UPDATE' and NEW.assigned_doctor_id is not distinct from OLD.assigned_doctor_id and NEW.date is not distinct from OLD.date
  and NEW.time is not distinct from OLD.time and NEW.batch_time is not distinct from OLD.batch_time and OLD.doctor_status is distinct from 'rejected' then return NEW; end if;
 if not pg_try_advisory_xact_lock(hashtextextended('appointment-day:'||NEW.clinic_id::text||':'||NEW.assigned_doctor_id::text||':'||day_n::text,0)) then
  raise exception 'Appointment scope is busy; retry' using errcode='40001';
 end if;
 if TG_OP='UPDATE' and OLD.user_id=auth.uid() and OLD.doctor_status='rejected' and NEW.assigned_doctor_id is distinct from OLD.assigned_doctor_id then
  snapshot:=public.appointment_availability_snapshot(NEW.clinic_id,NEW.assigned_doctor_id,day_n,NEW.appointment_id);
  if not exists(select 1 from jsonb_array_elements(snapshot->'groups') g cross join lateral jsonb_array_elements(g->'slots') s
   where (s->>'isAvailable')::boolean and not coalesce((s->>'canResume')::boolean,false)
    and public.appointment_clock_minutes(s->>'slotTime')=coalesce(public.appointment_clock_minutes(NEW.batch_time),public.appointment_clock_minutes(NEW.time))) then
   raise exception 'ERR_SLOT_UNAVAILABLE: Select an available alternate doctor schedule';
  end if;
  return NEW;
 end if;
 if not exists(select 1 from public.doctor_schedule_block where clinic_id=NEW.clinic_id and doctor_id=NEW.assigned_doctor_id and state='active' and schedule_date=day_n) then return NEW; end if;
 start_n:=(day_n+make_time(coalesce(public.appointment_clock_minutes(NEW.batch_time),public.appointment_clock_minutes(NEW.time),extract(hour from NEW.date at time zone 'Asia/Manila')::integer*60+extract(minute from NEW.date at time zone 'Asia/Manila')::integer)/60,
  coalesce(public.appointment_clock_minutes(NEW.batch_time),public.appointment_clock_minutes(NEW.time),extract(hour from NEW.date at time zone 'Asia/Manila')::integer*60+extract(minute from NEW.date at time zone 'Asia/Manila')::integer)%60,0)) at time zone 'Asia/Manila';
 if exists(select 1 from public.doctor_schedule_block where clinic_id=NEW.clinic_id and doctor_id=NEW.assigned_doctor_id and state='active' and starts_at<=start_n and ends_at>start_n) then raise exception 'ERR_DOCTOR_BLOCKED: Clinic has marked this schedule unavailable'; end if;
 snapshot:=public.appointment_availability_without_blocks(NEW.clinic_id,NEW.assigned_doctor_id,day_n,NEW.appointment_id);
 select (s->>'durationMinutes')::integer into duration_n from jsonb_array_elements(snapshot->'groups') g cross join lateral jsonb_array_elements(g->'slots') s where s->>'slotTime'=to_char(start_n at time zone 'Asia/Manila','HH24:MI') limit 1;
 if duration_n is not null and exists(select 1 from public.doctor_schedule_block where clinic_id=NEW.clinic_id and doctor_id=NEW.assigned_doctor_id and state='active' and starts_at<start_n+make_interval(mins=>duration_n) and ends_at>start_n) then raise exception 'ERR_DOCTOR_BLOCKED: Clinic has marked this schedule unavailable'; end if;
 return NEW;
end $$;

CREATE OR REPLACE FUNCTION public.handle_insert_notifications_view() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  INSERT INTO public.user_notification (
    user_id,
    type,
    subtype,
    title,
    body,
    message,
    metadata,
    is_read
  ) VALUES (
    NEW.user_id,
    COALESCE(NEW.type, 'TICKET_UPDATE'),
    NEW.subtype,
    NEW.title,
    COALESCE(NEW.body, NEW.message),
    COALESCE(NEW.message, NEW.body),
    NEW.metadata,
    COALESCE(NEW.is_read, false)
  );
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  matched_doctor_id uuid;
  matched_clinic_id uuid;
  assigned_role varchar(20) := 'patient';
  user_full_name text;
  v_email text := lower(trim(coalesce(new.email, '')));
  v_email_confirmed boolean := (new.email_confirmed_at is not null);
begin
  -- 1. Never auto-assign admin from email; first admin is provisioned strictly via
  --    owner-controlled 08b_bootstrap_first_admin_template.sql.
  --    Only link pre-registered clinic or invited doctor rows when email is confirmed.
  if v_email_confirmed and v_email <> '' then
    select clinic_id into matched_clinic_id
    from public.clinic
    where lower(trim(email)) = v_email
      and (owner_user_id is null or owner_user_id = new.id)
    limit 1;

    if matched_clinic_id is not null then
      assigned_role := 'clinic';
    else
      select doctor_id into matched_doctor_id
      from public.clinic_doctor
      where lower(trim(email)) = v_email
        and lower(trim(coalesce(status, ''))) = 'active'
        and (user_id is null or user_id = new.id)
      limit 1;

      if matched_doctor_id is not null then
        assigned_role := 'doctor';
      end if;
    end if;
  end if;

  -- 2. Extract full name safely (never reads role from user metadata)
  user_full_name := coalesce(
    new.raw_user_meta_data->>'full_name',
    new.raw_user_meta_data->>'name',
    split_part(coalesce(new.email, 'User'), '@', 1),
    'User'
  );

  -- 3. Clean up orphaned user record only when email ownership is confirmed
  if v_email_confirmed and v_email <> '' then
    delete from public."user"
    where lower(trim(email)) = v_email
      and user_id <> new.id
      and role <> 'admin';
  end if;

  -- 4. Upsert user record
  insert into public."user" (user_id, full_name, email, role, google_id, account_status)
  values (
    new.id,
    user_full_name,
    coalesce(new.email, ''),
    assigned_role,
    new.raw_app_meta_data->>'provider_id',
    'active'
  )
  on conflict (user_id) do update
    set
      email = excluded.email,
      role = case
        when public."user".role = 'admin' then 'admin'
        when matched_clinic_id is not null then 'clinic'
        when matched_doctor_id is not null then 'doctor'
        else public."user".role
      end,
      full_name = coalesce(user_full_name, public."user".full_name);

  -- 5. Link confirmed clinic ownership
  if matched_clinic_id is not null then
    update public.clinic
    set owner_user_id = new.id
    where clinic_id = matched_clinic_id
      and owner_user_id is null;
  end if;

  -- 6. Link confirmed invited doctor affiliation(s)
  if matched_doctor_id is not null and assigned_role = 'doctor' then
    perform set_config('app.authorized_doctor_link_rpc', 'true', true);
    update public.clinic_doctor
    set user_id = new.id,
        updated_at = now()
    where lower(trim(email)) = v_email
      and lower(trim(coalesce(status, ''))) = 'active'
      and user_id is null;
    perform set_config('app.authorized_doctor_link_rpc', '', true);
  end if;

  return new;
exception when others then
  perform set_config('app.authorized_doctor_link_rpc', '', true);
  return new;
end;
$$;

-- Link pre-invited doctors / pending clinics cleanly once email confirmation completes
CREATE OR REPLACE FUNCTION public.handle_user_email_confirmed() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_email text := lower(trim(coalesce(new.email, '')));
  v_clinic_id uuid;
  v_has_doctor boolean := false;
begin
  if old.email_confirmed_at is not null or new.email_confirmed_at is null or v_email = '' then
    return new;
  end if;

  select clinic_id into v_clinic_id
  from public.clinic
  where lower(trim(email)) = v_email
    and owner_user_id is null
  limit 1;

  if v_clinic_id is not null then
    update public.clinic set owner_user_id = new.id where clinic_id = v_clinic_id and owner_user_id is null;
    update public."user" set role = 'clinic' where user_id = new.id and role = 'patient';
  else
    select exists (
      select 1 from public.clinic_doctor
      where lower(trim(email)) = v_email
        and lower(trim(coalesce(status, ''))) = 'active'
        and user_id is null
    ) into v_has_doctor;

    if v_has_doctor then
      perform set_config('app.authorized_doctor_link_rpc', 'true', true);
      update public.clinic_doctor
      set user_id = new.id, updated_at = now()
      where lower(trim(email)) = v_email
        and lower(trim(coalesce(status, ''))) = 'active'
        and user_id is null;
      perform set_config('app.authorized_doctor_link_rpc', '', true);

      update public."user" set role = 'doctor' where user_id = new.id and role = 'patient';
    end if;
  end if;

  return new;
exception when others then
  perform set_config('app.authorized_doctor_link_rpc', '', true);
  return new;
end;
$$;

CREATE OR REPLACE FUNCTION public.handle_user_delete() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  delete from public."user" where user_id = old.id;
  return old;
exception when others then
  return old;
end;
$$;

CREATE OR REPLACE FUNCTION public.invite_doctor(target_clinic_id uuid, doctor_email character varying, doctor_full_name character varying, doctor_prc_license character varying, doctor_specialization character varying) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  new_doctor_id    uuid;
  existing_user_id uuid;
  spec_id          uuid;
begin
  if not (is_clinic_owner(target_clinic_id) or is_admin()) then
    raise exception 'Not authorized to invite doctors for this clinic';
  end if;

  select user_id into existing_user_id from "user" where email = doctor_email;

  insert into clinic_doctor (clinic_id, doctor_name, email, prc_license, status, user_id)
  values (target_clinic_id, doctor_full_name, doctor_email, doctor_prc_license, 'Active', existing_user_id)
  returning doctor_id into new_doctor_id;

  if doctor_specialization is not null and trim(doctor_specialization) <> '' then
    select id into spec_id from specializations where lower(name) = lower(trim(doctor_specialization));
    if spec_id is null then
      insert into specializations (name)
      values (trim(doctor_specialization))
      returning id into spec_id;
    end if;

    insert into doctor_specializations (doctor_id, specialization_id)
    values (new_doctor_id, spec_id)
    on conflict do nothing;
  end if;

  if existing_user_id is not null then
    update "user" set role = 'doctor' where user_id = existing_user_id and role = 'patient';
  end if;

  return new_doctor_id;
end;
$$;

CREATE OR REPLACE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from "user"
    where user_id = auth.uid()
      and role = 'admin'
      and account_status = 'active'
  );
$$;

CREATE OR REPLACE FUNCTION public.is_clinic_doctor(target_clinic_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1 from public.clinic_doctor
    where clinic_id = target_clinic_id
      and user_id = auth.uid()
      and lower(coalesce(status, '')) = 'active'
  );
$$;

CREATE OR REPLACE FUNCTION public.is_clinic_owner(target_clinic_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from clinic
    where clinic_id = target_clinic_id
      and owner_user_id = auth.uid()
  );
$$;

CREATE OR REPLACE FUNCTION public.list_doctor_schedule_blocks(p_clinic_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
begin
 if not public.can_manage_doctor_blocks(p_clinic_id) then raise exception 'Authorized clinic owner required' using errcode='42501'; end if;
 return coalesce((select jsonb_agg(to_jsonb(b)||jsonb_build_object('affected_appointments',coalesce((
  select jsonb_agg(jsonb_build_object('appointment_id',a.appointment_id,'patient_name',a.patient_name,'date',a.date,'doctor_status',a.doctor_status))
  from public.patient_appointment a where b.state='active' and a.clinic_id=b.clinic_id and a.assigned_doctor_id=b.doctor_id
   and a.status in ('pending','confirmed') and a.date>=b.starts_at and a.date<b.ends_at),'[]'::jsonb)) order by b.requested_at desc)
 from public.doctor_schedule_block b where b.clinic_id=p_clinic_id and b.state in ('active','requested')),'[]');
end $$;

CREATE OR REPLACE FUNCTION public.prevent_doctor_cross_clinic_double_booking() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_doctor_user_id uuid;
  v_conflict_count int;
  v_cal_date date;
  v_time_clean varchar(20);
  v_cross_lock bigint;
begin
  select user_id into v_doctor_user_id
  from public.clinic_doctor
  where doctor_id = NEW.assigned_doctor_id;

  if v_doctor_user_id is not null
     and NEW.status not in ('cancelled', 'rejected')
     and (NEW.doctor_status is null or NEW.doctor_status <> 'rejected') then

    v_cal_date := (NEW.date at time zone 'Asia/Manila')::date;
    v_time_clean := left(trim(coalesce(NEW.time, NEW.batch_time, '')), 5);

    -- Level 2 advisory lock: serialize cross-clinic booking attempts for this doctor
    v_cross_lock := hashtext(concat('doctor-cross-clinic|', v_doctor_user_id::text, '|', v_cal_date::text, '|', v_time_clean));
    perform pg_advisory_xact_lock(v_cross_lock);

    select count(*) into v_conflict_count
    from public.patient_appointment pa
    join public.clinic_doctor cd on cd.doctor_id = pa.assigned_doctor_id
    where cd.user_id = v_doctor_user_id
      and pa.appointment_id <> coalesce(NEW.appointment_id, '00000000-0000-0000-0000-000000000000'::uuid)
      and ((pa.date at time zone 'Asia/Manila')::date = v_cal_date)
      and (left(trim(coalesce(pa.time, pa.batch_time, '')), 5) = v_time_clean)
      and pa.status not in ('cancelled', 'rejected')
      and (pa.doctor_status is null or pa.doctor_status <> 'rejected')
      and coalesce(pa.payment_status, 'paid') not in ('expired', 'cancelled')
      and not (
        pa.payment_status in ('pending_hold', 'failed')
        and (pa.payment_hold_expires_at is null or pa.payment_hold_expires_at <= now())
      );

    if v_conflict_count > 0 then
      raise exception 'Doctor is already scheduled for an appointment at another branch at this date and time.';
    end if;
  end if;

  return NEW;
end;
$$;

CREATE OR REPLACE FUNCTION public.record_orphaned_intent(p_appointment_id uuid, p_paymongo_payment_id text, p_amount numeric, p_claim_id text DEFAULT NULL::text, p_idempotency_key text DEFAULT NULL::text, p_cancellation_error text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_id uuid;
  v_existing_paymongo_id text;
  v_existing_appt uuid;
  v_row_count integer := 0;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and not (
       session_user in ('postgres', 'supabase_admin')
       and nullif(current_setting('request.jwt.claim.role', true), '') is null
     ) then
    return jsonb_build_object('success', false, 'code', 'ERR_FORBIDDEN', 'message', 'service_role required.');
  end if;

  if p_appointment_id is null
     or p_paymongo_payment_id is null or trim(p_paymongo_payment_id) = ''
     or p_amount is null or p_amount <= 0 or round(p_amount, 2) <= 0 then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'message', 'Valid appointment ID, PayMongo payment ID, and strictly positive amount are required.'
    );
  end if;

  if not exists (
    select 1 from public.patient_appointment
    where appointment_id = p_appointment_id
  ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_NOT_FOUND',
      'message', 'Referenced appointment does not exist.'
    );
  end if;

  select paymongo_payment_id, appointment_id
  into v_existing_paymongo_id, v_existing_appt
  from public.payment_intent_orphan
  where paymongo_payment_id = p_paymongo_payment_id
  for update;

  if v_existing_paymongo_id is not null and v_existing_appt is distinct from p_appointment_id then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTEGRITY_MISMATCH',
      'message', 'Orphaned PaymentIntent already belongs to another or deleted appointment.'
    );
  end if;

  insert into public.payment_intent_orphan (
    appointment_id, paymongo_payment_id, amount, currency, status,
    cancellation_error, claim_id, idempotency_key, created_at, updated_at
  ) values (
    p_appointment_id, p_paymongo_payment_id, round(p_amount, 2), 'PHP', 'pending_cancellation',
    p_cancellation_error, p_claim_id, p_idempotency_key, now(), now()
  )
  on conflict (paymongo_payment_id) do update set
    cancellation_error = coalesce(excluded.cancellation_error, public.payment_intent_orphan.cancellation_error),
    updated_at = now()
  where public.payment_intent_orphan.appointment_id = excluded.appointment_id
  returning orphan_id into v_id;

  get diagnostics v_row_count = row_count;
  if v_row_count <> 1 or v_id is null then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INTEGRITY_MISMATCH',
      'message', 'Failed to record orphaned PaymentIntent due to appointment conflict.'
    );
  end if;

  return jsonb_build_object(
    'success', true,
    'orphan_id', v_id,
    'paymongo_payment_id', p_paymongo_payment_id
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.register_clinic(clinic_name character varying, clinic_district character varying, clinic_specialization character varying, clinic_latitude numeric, clinic_longitude numeric) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  new_clinic_id uuid;
begin
  insert into clinic (name, district, specialization, status, latitude, longitude, owner_user_id)
  values (clinic_name, clinic_district, clinic_specialization, 'pending', clinic_latitude, clinic_longitude, auth.uid())
  returning clinic_id into new_clinic_id;

  return new_clinic_id;
end;
$$;

CREATE OR REPLACE FUNCTION public.register_new_clinic(p_name text, p_address text, p_email text, p_phone text, p_specialization text DEFAULT 'General Dermatology'::text, p_services text[] DEFAULT ARRAY[]::text[], p_consultation_fee numeric DEFAULT 500, p_description text DEFAULT NULL::text, p_operating_days text DEFAULT 'Monday - Saturday'::text, p_open_time time without time zone DEFAULT '08:00:00'::time without time zone, p_close_time time without time zone DEFAULT '17:00:00'::time without time zone, p_logo_url text DEFAULT NULL::text, p_business_permit_url text DEFAULT NULL::text, p_business_permit_name text DEFAULT NULL::text, p_dti_sec_url text DEFAULT NULL::text, p_dti_sec_name text DEFAULT NULL::text, p_bir_url text DEFAULT NULL::text, p_bir_name text DEFAULT NULL::text, p_photos text[] DEFAULT ARRAY[]::text[], p_owner_user_id uuid DEFAULT NULL::uuid, p_latitude numeric DEFAULT NULL::numeric, p_longitude numeric DEFAULT NULL::numeric) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_clinic_id uuid;
  v_svc text;
  v_photo text;
  v_idx int := 1;
  v_effective_owner_id uuid;
begin
  -- Bind clinic ownership strictly to authenticated caller unless admin/service_role
  if public.is_admin() or coalesce(auth.role(), '') = 'service_role' then
    v_effective_owner_id := coalesce(p_owner_user_id, auth.uid());
    if v_effective_owner_id is null and p_email is not null then
      select user_id into v_effective_owner_id from public."user" where lower(trim(email)) = lower(trim(p_email)) limit 1;
    end if;
  else
    v_effective_owner_id := auth.uid();
  end if;

  if v_effective_owner_id is not null and not exists (select 1 from "user" where user_id = v_effective_owner_id) then
    v_effective_owner_id := null;
  end if;

  insert into clinic (
    name,
    address,
    district,
    specialization,
    email,
    phone,
    consultation_fee,
    description,
    logo_url,
    business_permit_url,
    business_permit_name,
    dti_sec_url,
    dti_sec_name,
    bir_url,
    bir_name,
    latitude,
    longitude,
    status,
    owner_user_id
  ) values (
    p_name,
    p_address,
    p_address,
    coalesce(p_specialization, 'General Dermatology'),
    p_email,
    p_phone,
    p_consultation_fee,
    p_description,
    p_logo_url,
    p_business_permit_url,
    p_business_permit_name,
    p_dti_sec_url,
    p_dti_sec_name,
    p_bir_url,
    p_bir_name,
    p_latitude,
    p_longitude,
    'pending',
    v_effective_owner_id
  )
  returning clinic_id into v_clinic_id;

  if p_services is not null and array_length(p_services, 1) > 0 then
    foreach v_svc in array p_services loop
      if trim(v_svc) <> '' then
        insert into clinic_service_offered (clinic_id, service_name)
        values (v_clinic_id, trim(v_svc));
      end if;
    end loop;
  end if;

  insert into clinic_operating_hours (clinic_id, day_of_week, open_time, close_time)
  values (
    v_clinic_id,
    coalesce(p_operating_days, 'Monday - Saturday'),
    coalesce(p_open_time, '08:00'::time),
    coalesce(p_close_time, '17:00'::time)
  );

  if p_photos is not null and array_length(p_photos, 1) > 0 then
    foreach v_photo in array p_photos loop
      if trim(v_photo) <> '' then
        insert into clinic_photo (clinic_id, photo_url, sort_order)
        values (v_clinic_id, trim(v_photo), v_idx);
        v_idx := v_idx + 1;
      end if;
    end loop;
  end if;

  if v_effective_owner_id is not null then
    update "user" set role = 'clinic' where user_id = v_effective_owner_id and role = 'patient';
  end if;

  return v_clinic_id;
end;
$$;

CREATE OR REPLACE FUNCTION public.release_checkout_claim(p_appointment_id uuid, p_claim_id text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_appt record;
  v_seq integer := 1;
  v_is_reconciliation boolean := false;
  v_has_committed_intent boolean := false;
  v_is_uncertain boolean := false;
  v_target_status text;
  v_log_event text;
  v_log_reason text;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and not (
       session_user in ('postgres', 'supabase_admin')
       and nullif(current_setting('request.jwt.claim.role', true), '') is null
     ) then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'message', 'Checkout claim release requires service_role authorization.'
    );
  end if;

  if p_appointment_id is null or p_claim_id is null or trim(p_claim_id) = '' then
    return jsonb_build_object('success', false, 'code', 'ERR_INVALID_PARAMS', 'message', 'Appointment ID and claim ID are required.');
  end if;

  select appointment_id, checkout_claim_id, checkout_attempt_id, checkout_status,
         checkout_uncertain_at, checkout_uncertain_reason, payment_reference,
         checkout_idempotency_key, checkout_payment_method, checkout_payload_hash
  into v_appt
  from public.patient_appointment
  where appointment_id = p_appointment_id
  for update;

  if v_appt.appointment_id is null then
    return jsonb_build_object('success', false, 'code', 'ERR_NOT_FOUND', 'message', 'Appointment not found.');
  end if;

  if v_appt.checkout_claim_id is distinct from p_claim_id then
    return jsonb_build_object('success', false, 'code', 'ERR_CLAIM_MISMATCH', 'message', 'Caller does not own active claim lease.');
  end if;

  v_is_reconciliation := (v_appt.checkout_status = 'reconciliation_required');

  v_has_committed_intent := (
    v_appt.checkout_status = 'committed'
    or (v_appt.payment_reference is not null
        and v_appt.payment_reference not in ('', 'NONE')
        and v_appt.payment_reference not like 'SIM-%'
        and upper(v_appt.payment_reference) not like 'HOLD-%')
  );

  -- Detect both direct 'uncertain' state and uncertain attempts temporarily replayed as 'in_flight'
  v_is_uncertain := (
    v_appt.checkout_status = 'uncertain'
    or v_appt.checkout_uncertain_at is not null
    or v_appt.checkout_uncertain_reason is not null
    or (
      v_appt.checkout_attempt_id is not null
      and exists (
        select 1
        from public.checkout_attempt_log l
        where l.attempt_id = v_appt.checkout_attempt_id
          and (
            l.status = 'uncertain'
            or l.event in ('crash_detected', 'retry_replayed', 'uncertain_claim_released')
          )
      )
    )
  );

  if v_is_reconciliation then
    v_target_status := 'reconciliation_required';
    v_log_event := 'reconciliation_claim_released';
    v_log_reason := 'Released lease while preserving reconciliation_required state.';
  elsif v_has_committed_intent then
    v_target_status := 'committed';
    v_log_event := 'reentry_claim_released';
    v_log_reason := 'Released re-verification lease while preserving committed payment intent.';
  elsif v_is_uncertain then
    v_target_status := 'uncertain';
    v_log_event := 'uncertain_claim_released';
    v_log_reason := 'Released lease while preserving uncertain attempt state, idempotency key, and payload hash.';
  else
    v_target_status := 'idle';
    v_log_event := 'preflight_released';
    v_log_reason := 'Clean pre-uncertain preflight abort or deterministic gateway rejection.';
  end if;

  if v_appt.checkout_attempt_id is not null then
    select coalesce(max(attempt_sequence), 0) + 1 into v_seq
    from public.checkout_attempt_log
    where attempt_id = v_appt.checkout_attempt_id;

    insert into public.checkout_attempt_log (
      appointment_id, attempt_id, attempt_sequence, claim_id, intent_id, idempotency_key,
      payment_method, payload_hash, event, status, reason
    ) values (
      p_appointment_id, v_appt.checkout_attempt_id, v_seq, p_claim_id, v_appt.payment_reference,
      coalesce(v_appt.checkout_idempotency_key, 'preflight_none'),
      coalesce(v_appt.checkout_payment_method, 'unknown'),
      coalesce(v_appt.checkout_payload_hash, 'none'),
      v_log_event, v_target_status, v_log_reason
    );
  end if;

  if v_target_status in ('reconciliation_required', 'committed') then
    update public.patient_appointment
    set checkout_claim_id = null,
        checkout_claim_expires_at = null
    where appointment_id = p_appointment_id
      and checkout_claim_id = p_claim_id;
  elsif v_target_status = 'uncertain' then
    -- Preserve attempt_id, idempotency_key, payload_hash, payment_method, and uncertain metadata
    update public.patient_appointment
    set checkout_claim_id = null,
        checkout_claim_expires_at = null,
        checkout_status = 'uncertain',
        checkout_uncertain_at = coalesce(checkout_uncertain_at, now()),
        checkout_uncertain_reason = coalesce(checkout_uncertain_reason, 'claim_released_while_uncertain')
    where appointment_id = p_appointment_id
      and checkout_claim_id = p_claim_id;
  else
    update public.patient_appointment
    set checkout_claim_id = null,
        checkout_claim_expires_at = null,
        checkout_status = 'idle',
        checkout_attempt_id = null,
        checkout_idempotency_key = null,
        checkout_payload_hash = null,
        checkout_payment_method = null
    where appointment_id = p_appointment_id
      and checkout_claim_id = p_claim_id;
  end if;

  return jsonb_build_object(
    'success', true,
    'appointment_id', p_appointment_id,
    'checkout_status', v_target_status
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.release_expired_appointment_holds() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_count integer := 0;
  v_is_service_role boolean;
  v_is_admin boolean;
begin
  v_is_service_role := (coalesce(auth.role(), '') = 'service_role');
  begin
    v_is_admin := public.is_admin();
  exception when others then
    v_is_admin := false;
  end;

  if not v_is_service_role and not v_is_admin then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_FORBIDDEN',
      'error', 'ERR_FORBIDDEN',
      'message', 'Only service role or administrators may invoke hold cleanup.'
    );
  end if;

  begin
    perform set_config('app.internal_payment_context', 'true', true);

    with expired_candidates as (
      select appointment_id
      from public.patient_appointment
      where payment_status in ('pending_hold', 'failed')
        and (payment_hold_expires_at is null or payment_hold_expires_at <= now())
        and status not in ('cancelled', 'rejected', 'completed')
      order by appointment_id
      for update
    ),
    expired_appts as (
      update public.patient_appointment pa
      set status = 'cancelled',
          payment_status = 'expired',
          clinic_note = coalesce(pa.clinic_note || ' | ', '') || 'Reservation hold expired without payment.'
      from expired_candidates ec
      where pa.appointment_id = ec.appointment_id
      returning pa.appointment_id
    )
    select count(*) into v_count from expired_appts;

    perform set_config('app.internal_payment_context', '', true);
  exception when others then
    perform set_config('app.internal_payment_context', '', true);
    raise;
  end;

  return jsonb_build_object(
    'success', true,
    'released_count', v_count
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.remove_doctor_schedule_block(p_block_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare b public.doctor_schedule_block%rowtype;
begin
 select * into b from public.doctor_schedule_block where block_id=p_block_id;
 if not found or not public.can_manage_doctor_blocks(b.clinic_id) then raise exception 'Authorized clinic owner required' using errcode='42501'; end if;
 perform pg_advisory_xact_lock(hashtextextended('appointment-day:'||b.clinic_id::text||':'||b.doctor_id::text||':'||b.schedule_date::text,0));
 update public.doctor_schedule_block set state=case when state='requested' then 'dismissed' else 'removed' end,removed_by=auth.uid(),removed_at=clock_timestamp()
 where block_id=p_block_id and state in ('active','requested');
end $$;

CREATE OR REPLACE FUNCTION public.resolve_orphaned_intent(p_paymongo_payment_id text, p_status text, p_cancellation_error text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_row_count integer := 0;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and not (
       session_user in ('postgres', 'supabase_admin')
       and nullif(current_setting('request.jwt.claim.role', true), '') is null
     ) then
    return jsonb_build_object('success', false, 'code', 'ERR_FORBIDDEN', 'message', 'service_role required.');
  end if;

  if p_paymongo_payment_id is null
     or trim(p_paymongo_payment_id) = ''
     or p_status is null
     or p_status not in ('pending_cancellation', 'cancelled', 'failed_cancellation', 'reconciled') then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_INVALID_PARAMS',
      'message', 'Valid PayMongo payment ID and non-null allowed orphan status are required.'
    );
  end if;

  update public.payment_intent_orphan
  set status = p_status,
      cancellation_error = case when p_cancellation_error is not null then p_cancellation_error else cancellation_error end,
      updated_at = now(),
      resolved_at = case when p_status in ('cancelled', 'reconciled') then coalesce(resolved_at, now()) else resolved_at end
  where paymongo_payment_id = p_paymongo_payment_id;

  get diagnostics v_row_count = row_count;
  if v_row_count <> 1 then
    return jsonb_build_object(
      'success', false,
      'code', 'ERR_NOT_FOUND',
      'updated', false,
      'paymongo_payment_id', p_paymongo_payment_id,
      'message', 'Orphaned PaymentIntent record not found.'
    );
  end if;

  return jsonb_build_object(
    'success', true,
    'updated', true,
    'paymongo_payment_id', p_paymongo_payment_id,
    'status', p_status
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.set_clinic_status(target_clinic_id uuid, new_status character varying, reason text DEFAULT NULL::text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
    v_owner_id uuid;
    v_clinic_name varchar(200);
    v_clinic_email varchar(100);
begin
    -- Validate target status
    if new_status not in ('approved', 'rejected', 'pending') then
        raise exception 'Invalid clinic status: %', new_status
            using errcode = '22023';
    end if;

    -- Update clinic table atomically (as postgres security definer)
    update public.clinic
    set status = new_status,
        verified = (new_status = 'approved'),
        updated_at = now()
    where clinic_id = target_clinic_id
    returning owner_user_id, name, email
    into v_owner_id, v_clinic_name, v_clinic_email;

    if not found then
        return false;
    end if;

    -- If owner_user_id is not linked yet, find the user by clinic email and link it
    if v_owner_id is null and v_clinic_email is not null then
        select user_id into v_owner_id
        from public."user"
        where lower(trim(email)) = lower(trim(v_clinic_email))
        limit 1;

        if v_owner_id is not null then
            update public.clinic
            set owner_user_id = v_owner_id
            where clinic_id = target_clinic_id;
        end if;
    end if;

    -- If approved, update user role to clinic and send approval notification
    if v_owner_id is not null and new_status = 'approved' then
        update public."user"
        set role = 'clinic'
        where user_id = v_owner_id
          and role <> 'admin';

        insert into public.user_notification
            (user_id, type, subtype, title, body, is_read)
        values (
            v_owner_id,
            'system',
            'clinic_approval',
            'Clinic Application Approved!',
            'Congratulations! Your clinic "' ||
                coalesce(v_clinic_name, 'Clinic') ||
                '" has been verified and approved by DermAI Admin. All clinic tools are now active.',
            false
        );

    elsif v_owner_id is not null and new_status = 'rejected' then
        insert into public.user_notification
            (user_id, type, subtype, title, body, is_read)
        values (
            v_owner_id,
            'system',
            'clinic_rejection',
            'Clinic Application Status Update',
            'Your application for "' ||
                coalesce(v_clinic_name, 'Clinic') ||
                '" was not approved. Reason: ' ||
                coalesce(reason, 'Requirements were incomplete.'),
            false
        );
    end if;

    return true;
end;
$$;

CREATE OR REPLACE FUNCTION public.sync_user_notification_fields() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF NEW.body IS NULL AND NEW.message IS NOT NULL THEN
    NEW.body := NEW.message;
  ELSIF NEW.message IS NULL AND NEW.body IS NOT NULL THEN
    NEW.message := NEW.body;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_appointment_slot_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_cal_date date;
  v_time_clean varchar(20);
  v_conflict_id uuid;
  v_slot_wide_lock_key bigint;
  v_prev_internal_ctx text;
begin
  v_time_clean := left(trim(coalesce(NEW.time, NEW.batch_time, '')), 5);
  v_cal_date := (NEW.date at time zone 'Asia/Manila')::date;

  if NEW.status not in ('cancelled', 'rejected') and (NEW.doctor_status is null or NEW.doctor_status <> 'rejected') then
    -- 0. Acquire Level 1 slot-wide transaction lock (matches acquire_appointment_slot_hold)
    v_slot_wide_lock_key := hashtext(concat(
      'slot-wide|',
      coalesce(NEW.clinic_id::text, ''),
      v_cal_date::text,
      v_time_clean
    ));
    perform pg_advisory_xact_lock(v_slot_wide_lock_key);

    -- 1A. Reap any expired or stale holds on the target slot before conflict and unique-index checks
    v_prev_internal_ctx := coalesce(current_setting('app.internal_payment_context', true), '');
    begin
      perform set_config('app.internal_payment_context', 'true', true);

      with expired_slot_holds as (
        select appointment_id
        from public.patient_appointment
        where ((date at time zone 'Asia/Manila')::date = v_cal_date)
          and (left(trim(coalesce(time, batch_time, '')), 5) = v_time_clean)
          and (
            clinic_id = NEW.clinic_id
            or (NEW.assigned_doctor_id is not null and assigned_doctor_id = NEW.assigned_doctor_id)
          )
          and status not in ('cancelled', 'rejected')
          and (
            (
              payment_status in ('pending_hold', 'failed')
              and (payment_hold_expires_at is null or payment_hold_expires_at <= now())
            )
            or payment_status in ('expired', 'cancelled')
          )
          and appointment_id <> coalesce(NEW.appointment_id, '00000000-0000-0000-0000-000000000000'::uuid)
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
              then coalesce(pa.clinic_note || ' | ', '') || 'Expired hold released by subsequent schedule update.'
            else pa.clinic_note
          end
      from expired_slot_holds esh
      where pa.appointment_id = esh.appointment_id;

      perform set_config('app.internal_payment_context', v_prev_internal_ctx, true);
    exception when others then
      perform set_config('app.internal_payment_context', v_prev_internal_ctx, true);
      raise;
    end;

    -- 1B. Bidirectional conflict check (unassigned <-> doctor-specific aware)
    select appointment_id into v_conflict_id
    from public.patient_appointment
    where clinic_id = NEW.clinic_id
      and (
        NEW.assigned_doctor_id is null
        or assigned_doctor_id is null
        or assigned_doctor_id = NEW.assigned_doctor_id
      )
      and ((date at time zone 'Asia/Manila')::date = v_cal_date)
      and (left(trim(coalesce(time, batch_time, '')), 5) = v_time_clean)
      and status not in ('cancelled', 'rejected')
      and (doctor_status is null or doctor_status <> 'rejected')
      and not (
        payment_status is not null
        and payment_status in ('expired', 'cancelled')
      )
      and not (
        payment_status is not null
        and payment_status in ('pending_hold', 'failed')
        and (payment_hold_expires_at is null or payment_hold_expires_at <= now())
      )
      and appointment_id <> coalesce(NEW.appointment_id, '00000000-0000-0000-0000-000000000000'::uuid)
    limit 1;

    if v_conflict_id is not null then
      if NEW.assigned_doctor_id is not null then
        raise exception 'ERR_DUPLICATE_SLOT: The time slot % on % is already reserved or booked for this doctor.', v_time_clean, v_cal_date;
      else
        raise exception 'ERR_DUPLICATE_SLOT: The unassigned consultation slot % on % is already reserved for this clinic.', v_time_clean, v_cal_date;
      end if;
    end if;
  end if;

  return NEW;
end;
$$;

CREATE OR REPLACE FUNCTION public.trg_protect_appointment_checkout_fields() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_is_service_role boolean;
  v_is_dba_session boolean;
begin
  -- Authentic PostgREST service_role JWT
  v_is_service_role := (coalesce(auth.role(), '') = 'service_role');
  if v_is_service_role then
    return NEW;
  end if;

  -- Direct DBA / maintenance SQL session (never PostgREST authenticator, never SET LOCAL ROLE)
  v_is_dba_session := (
    current_user in ('postgres', 'supabase_admin')
    and session_user in ('postgres', 'supabase_admin')
    and nullif(current_setting('request.jwt.claim.role', true), '') is null
  );
  if v_is_dba_session then
    return NEW;
  end if;

  -- Deliberately ignores app.internal_payment_context and is_admin() so client or
  -- authenticated-RPC sessions cannot bypass checkout_* immutability guarantees.

  if TG_OP = 'INSERT' then
    if NEW.checkout_status is null then
      NEW.checkout_status := 'idle';
    elsif NEW.checkout_status <> 'idle' then
      raise exception 'ERR_FORBIDDEN: Direct initialization of checkout_status to % is prohibited.', NEW.checkout_status;
    end if;

    if NEW.checkout_claim_id is not null or
       NEW.checkout_claim_expires_at is not null or
       NEW.checkout_attempt_id is not null or
       NEW.checkout_idempotency_key is not null or
       NEW.checkout_payload_hash is not null or
       NEW.checkout_payment_method is not null or
       NEW.checkout_uncertain_reason is not null or
       NEW.checkout_uncertain_at is not null then
      raise exception 'ERR_FORBIDDEN: Direct initialization of checkout state machine fields is prohibited.';
    end if;
  elsif TG_OP = 'UPDATE' then
    if NEW.checkout_status is distinct from OLD.checkout_status or
       NEW.checkout_claim_id is distinct from OLD.checkout_claim_id or
       NEW.checkout_claim_expires_at is distinct from OLD.checkout_claim_expires_at or
       NEW.checkout_attempt_id is distinct from OLD.checkout_attempt_id or
       NEW.checkout_idempotency_key is distinct from OLD.checkout_idempotency_key or
       NEW.checkout_payload_hash is distinct from OLD.checkout_payload_hash or
       NEW.checkout_payment_method is distinct from OLD.checkout_payment_method or
       NEW.checkout_uncertain_reason is distinct from OLD.checkout_uncertain_reason or
       NEW.checkout_uncertain_at is distinct from OLD.checkout_uncertain_at then
      raise exception 'ERR_FORBIDDEN: Direct client modification of checkout state is prohibited.';
    end if;
  end if;

  return NEW;
end;
$$;

CREATE OR REPLACE FUNCTION public.trg_protect_appointment_clinic_owner() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
begin
 if current_user in ('postgres','supabase_admin','service_role') or public.is_admin() then return NEW; end if;
 if TG_OP='INSERT' then
   if NEW.owner_user_id is not null and NEW.owner_user_id is distinct from auth.uid() then
     raise exception 'ERR_FORBIDDEN: Cannot register a clinic for another owner';
   end if;
 else
   if auth.uid() is null or OLD.owner_user_id is distinct from auth.uid() then
     raise exception 'ERR_FORBIDDEN: Clinic settings and consultation fees require the verified owner';
   end if;
   if NEW.owner_user_id is distinct from OLD.owner_user_id then
     raise exception 'ERR_FORBIDDEN: Clinic ownership transfers require trusted administration';
   end if;
 end if;
 return NEW;
end $$;

CREATE OR REPLACE FUNCTION public.trg_protect_appointment_doctor_membership() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare v_owner boolean;
begin
 if current_user in ('postgres','supabase_admin','service_role') or public.is_admin() then
   if TG_OP='DELETE' then return OLD; end if;
   return NEW;
 end if;
 if TG_OP='INSERT' then
   if auth.uid() is null or not exists(select 1 from public.clinic c where c.clinic_id=NEW.clinic_id and c.owner_user_id=auth.uid()) then
     raise exception 'ERR_FORBIDDEN: Only the verified clinic owner can add a doctor affiliation';
   end if;
   return NEW;
 end if;
 select exists(select 1 from public.clinic c where c.clinic_id=OLD.clinic_id and c.owner_user_id=auth.uid()) into v_owner;
 if TG_OP='DELETE' then
   if not coalesce(v_owner,false) then raise exception 'ERR_FORBIDDEN: Only the verified clinic owner can remove an affiliation'; end if;
   return OLD;
 end if;
 if NEW.doctor_id is distinct from OLD.doctor_id or NEW.clinic_id is distinct from OLD.clinic_id then
   raise exception 'ERR_FORBIDDEN: Affiliation identifiers and clinic are immutable';
 end if;
 if coalesce(v_owner,false) then return NEW; end if;
 -- An affiliated doctor may still update their existing profile/duty settings.
 if auth.uid() is not null and OLD.user_id=auth.uid() and NEW.user_id is not distinct from OLD.user_id
   and NEW.status is not distinct from OLD.status then return NEW; end if;
 raise exception 'ERR_FORBIDDEN: Affiliation ownership and status require the verified clinic owner';
end $$;

CREATE OR REPLACE FUNCTION public.trg_protect_appointment_payment_fields() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare v_queue_manager boolean; v_clinical_manager boolean;
begin
  if NEW.payment_status = 'pending_hold' and NEW.queue_number is not null then
    raise exception 'ERR_HOLD_QUEUE: Unpaid holds cannot consume queue numbers';
  end if;
  if current_user in ('postgres','supabase_admin','service_role') then return NEW; end if;
  select public.is_admin() or exists (select 1 from public.clinic c
    where c.clinic_id=NEW.clinic_id and c.owner_user_id=auth.uid()) into v_queue_manager;
  select coalesce(v_queue_manager,false) or exists(select 1 from public.clinic_doctor cd
    where cd.user_id=auth.uid() and cd.clinic_id=NEW.clinic_id and lower(cd.status)='active'
      and (NEW.assigned_doctor_id is null or NEW.assigned_doctor_id=cd.doctor_id or NEW.assigned_doctor_id=auth.uid()))
    into v_clinical_manager;
  if not coalesce(v_clinical_manager,false) then
    if TG_OP='INSERT' then
      if NEW.status<>'pending' or (NEW.doctor_status is not null and NEW.doctor_status<>'pending-review')
        or NEW.doctor_note is not null or NEW.doctor_reviewed_at is not null then
        raise exception 'ERR_FORBIDDEN: Patients cannot fabricate clinical approval';
      end if;
    elsif ((NEW.status is distinct from OLD.status and NEW.status in ('confirmed','completed'))
      or (NEW.doctor_status is distinct from OLD.doctor_status and NEW.doctor_status in ('approved','rejected'))
      or NEW.doctor_note is distinct from OLD.doctor_note or NEW.doctor_reviewed_at is distinct from OLD.doctor_reviewed_at)
   /* DERMAI_PATIENT_RESELECTION: preserve the existing selection workflow */
   and not coalesce((OLD.user_id=auth.uid() and OLD.status='pending' and OLD.doctor_status='rejected'
    and (OLD.payment_status is null or OLD.payment_status='paid')
    and OLD.doctor_reviewed_at>clock_timestamp()-interval '24 hours' and OLD.doctor_reviewed_at<=clock_timestamp()
    and coalesce(OLD.questionnaire_answers->>'patient_requested_clinic_reassign','false')<>'true'
    and coalesce(OLD.questionnaire_answers->>'patient_privilege_waived','false')<>'true'
    and NEW.status='pending' and NEW.doctor_status='pending-review' and NEW.doctor_note is null and NEW.doctor_reviewed_at is null
    and NEW.date>clock_timestamp() and NEW.assigned_doctor_id is not null and NEW.assigned_doctor_id is distinct from OLD.assigned_doctor_id
    and exists(select 1 from public.clinic_doctor cd where cd.doctor_id=NEW.assigned_doctor_id and cd.clinic_id=OLD.clinic_id and cd.user_id is not null and lower(cd.status)='active')),false) then
      raise exception 'ERR_FORBIDDEN: Clinical decisions require an authorized doctor or clinic';
    end if;
    if (TG_OP='INSERT' or NEW.clinic_note is distinct from OLD.clinic_note)
      and coalesce(NEW.clinic_note,'') ~* '(paid online|payment verified|gcash ref|maya ref|payment.*success)' then
      raise exception 'ERR_FORBIDDEN: Browser notes cannot assert verified payment';
    end if;
  end if;
  if TG_OP='INSERT' then
    if NEW.payment_status is not null or NEW.payment_amount is not null or NEW.payment_reference is not null
       or NEW.payment_hold_expires_at is not null or NEW.paid_at is not null then
      raise exception 'ERR_FORBIDDEN: Payment fields may only be written by trusted payment RPCs';
    end if;
    if NEW.queue_number is not null and not coalesce(v_queue_manager,false) then
      raise exception 'ERR_FORBIDDEN: Patients cannot assign queue numbers';
    end if;
  else
    if NEW.user_id is distinct from OLD.user_id or NEW.clinic_id is distinct from OLD.clinic_id then
      raise exception 'ERR_FORBIDDEN: Appointment ownership and clinic are immutable';
    end if;
    if NEW.payment_status is distinct from OLD.payment_status or NEW.payment_amount is distinct from OLD.payment_amount
       or NEW.payment_reference is distinct from OLD.payment_reference or NEW.paid_at is distinct from OLD.paid_at
       or NEW.payment_hold_expires_at is distinct from OLD.payment_hold_expires_at then
      raise exception 'ERR_FORBIDDEN: Payment fields may only be written by trusted payment RPCs';
    end if;
    if NEW.queue_number is distinct from OLD.queue_number and not coalesce(v_queue_manager,false) then
      raise exception 'ERR_FORBIDDEN: Queue changes require verified clinic ownership';
    end if;
  end if;
  if NEW.assigned_doctor_id is not null and (TG_OP='INSERT' or NEW.assigned_doctor_id is distinct from OLD.assigned_doctor_id)
     and not exists (select 1 from public.clinic_doctor cd where cd.doctor_id=NEW.assigned_doctor_id and cd.clinic_id=NEW.clinic_id) then
    raise exception 'ERR_DOCTOR_CLINIC: Doctor does not belong to this appointment clinic';
  end if;
  return NEW;
end $$;

CREATE OR REPLACE FUNCTION public.trg_protect_booking_payment_ledger() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
begin
  if current_user in ('postgres','supabase_admin','service_role') then
    if TG_OP='DELETE' then return OLD; end if;
    return NEW;
  end if;
  if TG_OP<>'INSERT' and (OLD.appointment_id is not null or OLD.payment_type in ('appointment_consultation','appointment_booking','appointment_consultation_simulated')) then
    raise exception 'ERR_FORBIDDEN: Appointment payment ledger is server-owned';
  end if;
  if TG_OP<>'DELETE' and (NEW.appointment_id is not null or NEW.payment_type in ('appointment_consultation','appointment_booking','appointment_consultation_simulated')) then
    raise exception 'ERR_FORBIDDEN: Appointment payment ledger is server-owned';
  end if;
  if TG_OP='DELETE' then return OLD; end if;
  return NEW;
end $$;

CREATE OR REPLACE FUNCTION public.trg_reconcile_paid_queue_scope() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
declare v_day date; v_scope_changed boolean; v_next integer;
begin
 -- First settlement continues to allocate through the existing service-only RPC.
 -- No-op retries, cancellation and clinical review without a scope/queue change
 -- preserve the original number and produce no extra transition record.
 if OLD.payment_status is distinct from 'paid' or NEW.payment_status is distinct from 'paid' then return NEW; end if;
 v_day:=(NEW.date at time zone 'Asia/Manila')::date;
 v_scope_changed:=NEW.assigned_doctor_id is distinct from OLD.assigned_doctor_id
  or v_day is distinct from (OLD.date at time zone 'Asia/Manila')::date
  or NEW.clinic_id is distinct from OLD.clinic_id;
 if not v_scope_changed and NEW.queue_number is not distinct from OLD.queue_number then return NEW; end if;
 if NEW.clinic_id is distinct from OLD.clinic_id then
  raise exception 'Paid queue moves cannot transfer an appointment to another clinic' using errcode='42501';
 end if;
 if v_day is null or not isfinite(NEW.date) then raise exception 'A paid queue move requires a valid schedule date'; end if;

 -- UPDATE has already locked this row. Waiting for the destination day lock
 -- would invert payment confirmation's day -> row order. Fail/retry instead;
 -- callers retry the entire failed statement, never a payment or a new booking.
 if not pg_try_advisory_xact_lock(hashtextextended('appointment-day:'||NEW.clinic_id::text||':'||
   coalesce(NEW.assigned_doctor_id::text,'unassigned')||':'||v_day::text,0)) then
  raise exception 'Appointment queue is busy; retry the assignment' using errcode='40001';
 end if;
 if NEW.queue_number is null or NEW.queue_number<=0 or exists(
  select 1 from public.patient_appointment a where a.appointment_id<>NEW.appointment_id
   and a.clinic_id=NEW.clinic_id and a.assigned_doctor_id is not distinct from NEW.assigned_doctor_id
   and (a.date at time zone 'Asia/Manila')::date=v_day
   and a.queue_number=NEW.queue_number
 ) then
  -- Match confirmation's MAX(positive queue)+1 scope, including historical rows.
  -- Unpaid holds have NULL queues and therefore do not consume a number.
  select coalesce(max(a.queue_number),0)+1 into v_next from public.patient_appointment a
   where a.appointment_id<>NEW.appointment_id and a.clinic_id=NEW.clinic_id
   and a.assigned_doctor_id is not distinct from NEW.assigned_doctor_id
   and (a.date at time zone 'Asia/Manila')::date=v_day and a.queue_number>0;
  NEW.queue_number:=v_next;
 end if;
 insert into public.appointment_queue_transition(appointment_id,clinic_id,previous_doctor_id,new_doctor_id,
  previous_date,new_date,previous_queue_number,new_queue_number,changed_by)
 values(NEW.appointment_id,NEW.clinic_id,OLD.assigned_doctor_id,NEW.assigned_doctor_id,
  OLD.date,NEW.date,OLD.queue_number,NEW.queue_number,auth.uid());
 return NEW;
end $$;

-- Additional RPCs from schema.sql
create or replace function get_available_alternate_doctors(
  target_clinic_id uuid,
  declined_doctor_id uuid default null
)
returns setof clinic_doctor
language sql
security definer
stable
set search_path = public
as $$
  select *
  from clinic_doctor
  where clinic_id = target_clinic_id
    and (declined_doctor_id is null or doctor_id != declined_doctor_id)
    and lower(status) = 'active';
$$;

create or replace function public.get_next_queue_number(
  p_clinic_id uuid,
  p_doctor_id uuid default null,
  p_date timestamptz default now()
) returns integer
language plpgsql
security definer
stable
set search_path = public, pg_temp
as $$
declare
  v_cal_date date;
  v_next_q integer;
begin
  -- Resolve calendar date in clinic timezone (Asia/Manila, UTC+8)
  v_cal_date := (p_date at time zone 'Asia/Manila')::date;

  select coalesce(max(queue_number), 0) + 1
  into v_next_q
  from patient_appointment
  where clinic_id = p_clinic_id
    and (
      (p_doctor_id is not null and assigned_doctor_id = p_doctor_id) or
      (p_doctor_id is null and (assigned_doctor_id is null or assigned_doctor_id = p_doctor_id))
    )
    and ((date at time zone 'Asia/Manila')::date = v_cal_date);

  return coalesce(v_next_q, 1);
end;
$$;


-- ============================================================================
-- Doctor Contact & Self-Linking RPCs (Required by Web AuthContext & Doctor UI)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_authorized_clinic_doctor_contacts(
  p_clinic_id uuid DEFAULT NULL,
  p_doctor_id uuid DEFAULT NULL
)
RETURNS TABLE (
  doctor_id uuid,
  clinic_id uuid,
  user_id uuid,
  email text,
  contact_number text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_jwt_role text := coalesce(auth.role(), current_setting('request.jwt.claim.role', true), '');
  v_app_role text := public.current_role_name();
  v_is_admin boolean := false;
BEGIN
  IF v_jwt_role = 'service_role' OR current_user IN ('postgres', 'supabase_admin') OR v_app_role = 'admin' THEN
    v_is_admin := true;
  END IF;

  IF NOT v_is_admin AND v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required to access doctor contact information.'
      USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    cd.doctor_id,
    cd.clinic_id,
    cd.user_id,
    cd.email::text,
    cd.contact_number::text
  FROM public.clinic_doctor cd
  WHERE (p_clinic_id IS NULL OR cd.clinic_id = p_clinic_id)
    AND (p_doctor_id IS NULL OR cd.doctor_id = p_doctor_id)
    AND (
      v_is_admin
      OR cd.user_id = v_uid
      OR EXISTS (
        SELECT 1
        FROM public.clinic c
        WHERE c.clinic_id = cd.clinic_id
          AND c.owner_user_id = v_uid
      )
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_authorized_clinic_doctor_contacts(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_authorized_clinic_doctor_contacts(uuid, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_or_link_my_doctor_affiliations()
RETURNS TABLE (
  doctor_id uuid,
  clinic_id uuid,
  user_id uuid,
  doctor_name varchar,
  email varchar,
  status varchar,
  created_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_auth_email text;
  v_email_confirmed_at timestamptz;
  v_user_role text;
  v_account_status text;
BEGIN
  IF v_uid IS NULL THEN
    RETURN;
  END IF;

  SELECT u.role, lower(coalesce(u.account_status, 'active'))
  INTO v_user_role, v_account_status
  FROM public."user" u
  WHERE u.user_id = v_uid;

  -- Never link inactive accounts, admins, clinic owners, or non-doctor accounts
  IF v_account_status <> 'active'
     OR v_user_role IS DISTINCT FROM 'doctor'
     OR EXISTS (SELECT 1 FROM public.clinic c WHERE c.owner_user_id = v_uid) THEN
    RETURN;
  END IF;

  SELECT lower(trim(au.email)), au.email_confirmed_at
  INTO v_auth_email, v_email_confirmed_at
  FROM auth.users au
  WHERE au.id = v_uid;

  IF v_email_confirmed_at IS NOT NULL AND coalesce(v_auth_email, '') <> '' THEN
    BEGIN
      PERFORM set_config('app.authorized_doctor_link_rpc', 'true', true);

      UPDATE public.clinic_doctor cd
      SET user_id = v_uid,
          updated_at = now()
      WHERE cd.user_id IS NULL
        AND lower(trim(coalesce(cd.status, ''))) = 'active'
        AND lower(trim(cd.email)) = v_auth_email;

      PERFORM set_config('app.authorized_doctor_link_rpc', '', true);
    EXCEPTION WHEN OTHERS THEN
      PERFORM set_config('app.authorized_doctor_link_rpc', '', true);
      RAISE;
    END;
  END IF;

  RETURN QUERY
  SELECT
    cd.doctor_id,
    cd.clinic_id,
    cd.user_id,
    cd.doctor_name,
    cd.email,
    cd.status,
    cd.created_at
  FROM public.clinic_doctor cd
  WHERE cd.user_id = v_uid
  ORDER BY cd.created_at ASC NULLS LAST, cd.doctor_id ASC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_or_link_my_doctor_affiliations() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_or_link_my_doctor_affiliations() TO authenticated, service_role;

-- Safe view triggers for public.notifications compatibility view
CREATE OR REPLACE FUNCTION public.handle_insert_notifications_view()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
  INSERT INTO public.user_notification (
    notif_id, user_id, clinic_id, patient_id, type, subtype, title, body, message, metadata, is_read, read_at, hidden_at, created_at
  ) VALUES (
    coalesce(NEW.notif_id, NEW.id, gen_random_uuid()),
    NEW.user_id,
    NEW.clinic_id,
    NEW.patient_id,
    NEW.type,
    NEW.subtype,
    NEW.title,
    coalesce(NEW.body, NEW.message),
    coalesce(NEW.message, NEW.body),
    coalesce(NEW.metadata, '{}'::jsonb),
    coalesce(NEW.is_read, false),
    NEW.read_at,
    NEW.hidden_at,
    coalesce(NEW.created_at, now())
  );
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.handle_update_notifications_view()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.user_notification
  SET
    is_read = coalesce(NEW.is_read, is_read),
    read_at = coalesce(NEW.read_at, read_at),
    hidden_at = coalesce(NEW.hidden_at, hidden_at)
  WHERE notif_id = OLD.notif_id;
  RETURN NEW;
END;
$$;

-- ============================================================================
-- Guard Triggers for Feature 1 (Doctor Profile Isolation) & F9 (Subscriptions)
-- ============================================================================

-- F5: Prevent doctors from modifying clinic-controlled fields on public.clinic_doctor
CREATE OR REPLACE FUNCTION public.trg_protect_clinic_doctor_columns()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_user IN ('postgres', 'service_role')
     OR coalesce(auth.role(), '') = 'service_role'
     OR public.is_admin()
     OR public.is_clinic_owner(OLD.clinic_id)
     OR current_setting('app.authorized_doctor_link_rpc', true) = 'true' THEN
    RETURN NEW;
  END IF;

  -- Active doctors may ONLY edit their 5 Feature 1 professional profile fields + photo_url + updated_at
  IF NEW.doctor_id IS DISTINCT FROM OLD.doctor_id
     OR NEW.clinic_id IS DISTINCT FROM OLD.clinic_id
     OR NEW.user_id IS DISTINCT FROM OLD.user_id
     OR NEW.doctor_name IS DISTINCT FROM OLD.doctor_name
     OR NEW.email IS DISTINCT FROM OLD.email
     OR NEW.contact_number IS DISTINCT FROM OLD.contact_number
     OR NEW.prc_license IS DISTINCT FROM OLD.prc_license
     OR NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'Doctors may only update professional background fields and profile photo; identity, license, affiliation, and status are managed by clinic administrators.'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

-- F9: Prevent non-admin users from tampering with subscription tier, dates, or payment amounts
CREATE OR REPLACE FUNCTION public.trg_protect_user_plan_subscription()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_user IN ('postgres', 'service_role')
     OR coalesce(auth.role(), '') = 'service_role'
     OR public.is_admin() THEN
    RETURN NEW;
  END IF;

  -- Block any mutation to plan, billing period, amounts, or gateway references
  IF NEW.user_id IS DISTINCT FROM OLD.user_id
     OR NEW.plan_id IS DISTINCT FROM OLD.plan_id
     OR NEW.billing_cycle IS DISTINCT FROM OLD.billing_cycle
     OR NEW.started_at IS DISTINCT FROM OLD.started_at
     OR NEW.current_period_start IS DISTINCT FROM OLD.current_period_start
     OR NEW.current_period_end IS DISTINCT FROM OLD.current_period_end
     OR NEW.renews_at IS DISTINCT FROM OLD.renews_at
     OR NEW.base_amount IS DISTINCT FROM OLD.base_amount
     OR NEW.vat_amount IS DISTINCT FROM OLD.vat_amount
     OR NEW.total_amount IS DISTINCT FROM OLD.total_amount
     OR NEW.amount_paid IS DISTINCT FROM OLD.amount_paid
     OR NEW.paymongo_customer_id IS DISTINCT FROM OLD.paymongo_customer_id
     OR NEW.paymongo_plan_id IS DISTINCT FROM OLD.paymongo_plan_id
     OR NEW.paymongo_subscription_id IS DISTINCT FROM OLD.paymongo_subscription_id THEN
    RAISE EXCEPTION 'Subscription plan, billing period, and payment amounts can only be updated by verified server-side payment fulfillment.'
      USING ERRCODE = '42501';
  END IF;

  -- Allow status change ONLY from active -> expired when period has genuinely elapsed
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NOT (OLD.status = 'active' AND NEW.status = 'expired' AND OLD.current_period_end IS NOT NULL AND OLD.current_period_end <= now()) THEN
      RAISE EXCEPTION 'Only verified payment fulfillment or expiration can change subscription status.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;
