-- ============================================================================
-- DermAI Clean Database Rebuild — Step 01: Base Tables, Constraints & Indexes
-- Unified 41 base tables combining Production Backup + Codebase/Target schema
-- ============================================================================

CREATE TABLE public.email_outbox (
    outbox_id uuid DEFAULT gen_random_uuid() NOT NULL,
    idempotency_key text NOT NULL,
    email_type text NOT NULL,
    recipient_email text NOT NULL,
    user_id uuid,
    appointment_id uuid,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    max_attempts integer DEFAULT 3 NOT NULL,
    claim_token uuid,
    last_attempt_at timestamp with time zone,
    lease_expires_at timestamp with time zone,
    error_details text,
    sent_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT email_outbox_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'sent'::text, 'failed'::text])))
);

CREATE TABLE public.admin_broadcast (
    broadcast_id uuid DEFAULT gen_random_uuid() NOT NULL,
    title character varying(200) NOT NULL,
    message text NOT NULL,
    audience character varying(50) NOT NULL,
    sent_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT admin_broadcast_audience_check CHECK (((audience)::text = ANY ((ARRAY['all'::character varying, 'patients'::character varying, 'clinics'::character varying, 'doctors'::character varying])::text[])))
);

CREATE TABLE public.admin_scan_review (
    review_id uuid DEFAULT gen_random_uuid() NOT NULL,
    analysis_id uuid NOT NULL,
    reviewed_by uuid,
    review_status character varying(20) NOT NULL,
    review_notes text,
    reviewed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT admin_scan_review_review_status_check CHECK (((review_status)::text = ANY ((ARRAY['valid'::character varying, 'flagged'::character varying, 'invalid'::character varying])::text[])))
);

CREATE TABLE public.ai_scan_result (
    analysis_id uuid DEFAULT gen_random_uuid() NOT NULL,
    confidence_score numeric(5,2) NOT NULL,
    status character varying(20) DEFAULT 'pending'::character varying NOT NULL,
    body_part character varying(100),
    scanned_at timestamp with time zone DEFAULT now() NOT NULL,
    referral_suggested boolean DEFAULT false NOT NULL,
    photo_url text,
    photo_url_wide text,
    questionnaire_answers jsonb,
    user_id uuid NOT NULL,
    condition_id uuid,
    CONSTRAINT ai_scan_result_status_check CHECK (((status)::text = ANY ((ARRAY['completed'::character varying, 'pending'::character varying, 'failed'::character varying, 'valid'::character varying, 'flagged'::character varying, 'invalid'::character varying])::text[])))
);

CREATE TABLE public.ai_skin_answer (
    answer_id uuid DEFAULT gen_random_uuid() NOT NULL,
    question_key character varying(100) NOT NULL,
    answer_value text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    analysis_id uuid NOT NULL
);

CREATE TABLE public.appointment_queue_transition (
    transition_id uuid DEFAULT gen_random_uuid() NOT NULL,
    appointment_id uuid NOT NULL,
    clinic_id uuid NOT NULL,
    previous_doctor_id uuid,
    new_doctor_id uuid,
    previous_date timestamp with time zone,
    new_date timestamp with time zone,
    previous_queue_number integer,
    new_queue_number integer NOT NULL,
    changed_by uuid,
    changed_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);

CREATE TABLE public.checkout_attempt_log (
    log_id uuid DEFAULT gen_random_uuid() NOT NULL,
    appointment_id uuid NOT NULL,
    attempt_id uuid NOT NULL,
    attempt_sequence integer DEFAULT 1 NOT NULL,
    claim_id text,
    intent_id text,
    idempotency_key text NOT NULL,
    payment_method text NOT NULL,
    payload_hash text NOT NULL,
    event text NOT NULL,
    status text NOT NULL,
    reason text,
    metadata jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.clinic (
    clinic_id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(200) NOT NULL,
    district character varying(100),
    city character varying(100),
    specialization character varying(100),
    status character varying(20) DEFAULT 'pending'::character varying NOT NULL,
    latitude numeric(10,7),
    longitude numeric(10,7),
    verified boolean DEFAULT false NOT NULL,
    email character varying(100),
    phone character varying(30),
    address text,
    description text,
    consultation_fee numeric(10,2),
    logo_url text,
    business_permit_url text,
    business_permit_name text,
    dti_sec_url text,
    dti_sec_name text,
    bir_url text,
    bir_name text,
    prc_license_file_url text,
    prc_license_file_name text,
    owner_user_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT clinic_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'approved'::character varying, 'rejected'::character varying, 'suspended'::character varying])::text[])))
);

CREATE TABLE public.clinic_condition_treated (
    cc_id uuid DEFAULT gen_random_uuid() NOT NULL,
    clinic_id uuid NOT NULL,
    condition_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.clinic_doctor (
    doctor_id uuid DEFAULT gen_random_uuid() NOT NULL,
    clinic_id uuid NOT NULL,
    user_id uuid,
    doctor_name character varying(100) NOT NULL,
    email character varying(100) NOT NULL,
    contact_number character varying(30),
    prc_license character varying(50) NOT NULL,
    photo_url text,
    duty_days text[] DEFAULT ARRAY['Monday'::text, 'Tuesday'::text, 'Wednesday'::text, 'Thursday'::text, 'Friday'::text],
    duty_start_time character varying(10) DEFAULT '09:00'::character varying,
    duty_end_time character varying(10) DEFAULT '17:00'::character varying,
    duty_schedule jsonb,
    status character varying(20) DEFAULT 'Active'::character varying NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    years_of_experience integer,
    subspecialty text,
    affiliations text,
    education text,
    certifications text,
    CONSTRAINT clinic_doctor_status_check CHECK (((status)::text = ANY ((ARRAY['Active'::character varying, 'Inactive'::character varying])::text[]))),
    CONSTRAINT clinic_doctor_years_of_experience_check CHECK (((years_of_experience IS NULL) OR ((years_of_experience >= 0) AND (years_of_experience <= 75))))
);

CREATE TABLE public.clinic_operating_hours (
    schedule_id uuid DEFAULT gen_random_uuid() NOT NULL,
    day_of_week character varying(100) NOT NULL,
    open_time time without time zone NOT NULL,
    close_time time without time zone NOT NULL,
    clinic_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.clinic_patient_record (
    record_id uuid DEFAULT gen_random_uuid() NOT NULL,
    record_name character varying(200) NOT NULL,
    record_type character varying(50) NOT NULL,
    file_path text,
    uploaded_at timestamp with time zone DEFAULT now() NOT NULL,
    patient_user_id uuid NOT NULL,
    clinic_id uuid NOT NULL
);

CREATE TABLE public.clinic_photo (
    photo_id uuid DEFAULT gen_random_uuid() NOT NULL,
    photo_url text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    clinic_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.clinic_service_offered (
    service_id uuid DEFAULT gen_random_uuid() NOT NULL,
    service_name character varying(200) NOT NULL,
    clinic_id uuid NOT NULL
);

CREATE TABLE public.doctor_schedule_block (
    block_id uuid DEFAULT gen_random_uuid() NOT NULL,
    clinic_id uuid NOT NULL,
    doctor_id uuid NOT NULL,
    schedule_date date NOT NULL,
    block_scope text NOT NULL,
    state text NOT NULL,
    starts_at timestamp with time zone NOT NULL,
    ends_at timestamp with time zone,
    reason text NOT NULL,
    source_appointment_id uuid,
    source_reviewed_at timestamp with time zone,
    requested_by uuid NOT NULL,
    requested_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    confirmed_by uuid,
    confirmed_at timestamp with time zone,
    removed_by uuid,
    removed_at timestamp with time zone,
    CONSTRAINT doctor_schedule_block_block_scope_check CHECK ((block_scope = ANY (ARRAY['slot'::text, 'shift'::text, 'day'::text]))),
    CONSTRAINT doctor_schedule_block_check CHECK (((state <> 'active'::text) OR ((ends_at IS NOT NULL) AND (ends_at > starts_at) AND (confirmed_by IS NOT NULL) AND (confirmed_at IS NOT NULL)))),
    CONSTRAINT doctor_schedule_block_reason_check CHECK ((length(TRIM(BOTH FROM reason)) > 0)),
    CONSTRAINT doctor_schedule_block_state_check CHECK ((state = ANY (ARRAY['requested'::text, 'active'::text, 'dismissed'::text, 'removed'::text])))
);

CREATE TABLE public.doctor_specializations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    doctor_id uuid NOT NULL,
    specialization_id uuid NOT NULL
);

CREATE TABLE public.user_notification (
    notif_id uuid DEFAULT gen_random_uuid() NOT NULL,
    type character varying(50) NOT NULL,
    subtype character varying(50),
    title character varying(200) NOT NULL,
    body text,
    is_read boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid NOT NULL,
    message text,
    metadata jsonb
);

CREATE TABLE public.patient_appointment (
    appointment_id uuid DEFAULT gen_random_uuid() NOT NULL,
    date timestamp with time zone,
    "time" character varying(20),
    status character varying(20) DEFAULT 'pending'::character varying NOT NULL,
    patient_name character varying(100),
    patient_email character varying(100),
    patient_contact character varying(30),
    patient_address text,
    patient_gender character varying(30),
    patient_birthdate date,
    emergency_contact_name character varying(100),
    emergency_contact_phone character varying(30),
    emergency_contact_relationship character varying(50),
    notes text,
    clinic_note text,
    skin_photo_url text,
    ai_condition_name character varying(200),
    ai_confidence numeric(5,2),
    questionnaire_answers jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    assigned_doctor_id uuid,
    schedule_sent_to_doctor boolean DEFAULT false NOT NULL,
    doctor_status character varying(30),
    doctor_note text,
    doctor_reviewed_at timestamp with time zone,
    user_id uuid NOT NULL,
    clinic_id uuid NOT NULL,
    condition_id uuid,
    queue_number integer DEFAULT 1,
    batch_time character varying(20),
    check_in_status character varying(30) DEFAULT 'scheduled'::character varying,
    primary_scan_id uuid,
    payment_status character varying(30),
    payment_hold_expires_at timestamp with time zone,
    payment_amount numeric(10,2),
    payment_reference text,
    paid_at timestamp with time zone,
    doctor_unavailability_reported_at timestamp with time zone,
    checkout_status text DEFAULT 'idle'::text NOT NULL,
    checkout_attempt_id uuid,
    checkout_payment_method text,
    checkout_payload_hash text,
    checkout_uncertain_reason text,
    checkout_uncertain_at timestamp with time zone,
    checkout_claim_id text,
    checkout_claim_expires_at timestamp with time zone,
    checkout_idempotency_key text,
    CONSTRAINT chk_patient_appointment_checkout_status CHECK ((checkout_status = ANY (ARRAY['idle'::text, 'in_flight'::text, 'uncertain'::text, 'committed'::text, 'cancelled'::text, 'reconciliation_required'::text]))),
    CONSTRAINT patient_appointment_check_in_status_check CHECK (((check_in_status)::text = ANY (ARRAY['scheduled'::text, 'arrived'::text, 'in-consultation'::text, 'completed'::text, 'no-show'::text]))),
    CONSTRAINT patient_appointment_doctor_status_check CHECK (((doctor_status)::text = ANY ((ARRAY['pending-review'::character varying, 'approved'::character varying, 'rejected'::character varying])::text[]))),
    CONSTRAINT patient_appointment_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'confirmed'::character varying, 'cancelled'::character varying, 'completed'::character varying])::text[])))
);

ALTER TABLE ONLY public.patient_appointment REPLICA IDENTITY FULL;

CREATE TABLE public.payment_intent_orphan (
    orphan_id uuid DEFAULT gen_random_uuid() NOT NULL,
    appointment_id uuid,
    paymongo_payment_id text NOT NULL,
    amount numeric NOT NULL,
    currency text DEFAULT 'PHP'::text NOT NULL,
    status text DEFAULT 'pending_cancellation'::text NOT NULL,
    cancellation_error text,
    claim_id text,
    idempotency_key text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    resolved_at timestamp with time zone,
    CONSTRAINT chk_payment_intent_orphan_status CHECK ((status = ANY (ARRAY['pending_cancellation'::text, 'cancelled'::text, 'failed_cancellation'::text, 'reconciled'::text]))),
    CONSTRAINT payment_intent_orphan_amount_check CHECK ((amount > (0)::numeric))
);

CREATE TABLE public.paymongo_webhook_event (
    event_id text NOT NULL,
    event_type text NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    processed_at timestamp with time zone,
    status text DEFAULT 'received'::text NOT NULL,
    error_message text,
    payload jsonb,
    CONSTRAINT paymongo_webhook_event_status_check CHECK ((status = ANY (ARRAY['received'::text, 'processing'::text, 'processed'::text, 'failed'::text, 'ignored'::text])))
);

CREATE TABLE public.plan (
    plan_id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(100) NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    price numeric(10,2) NOT NULL,
    billing_type character varying(20) NOT NULL,
    scan_limit integer NOT NULL,
    status character varying(20) DEFAULT 'active'::character varying NOT NULL,
    CONSTRAINT plan_billing_type_check CHECK (((billing_type)::text = ANY ((ARRAY['monthly'::character varying, 'yearly'::character varying])::text[])))
);

CREATE TABLE public.plan_feature (
    feature_id uuid DEFAULT gen_random_uuid() NOT NULL,
    feature_text text NOT NULL,
    plan_id uuid NOT NULL
);

CREATE TABLE public.skin_condition (
    condition_id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(200) NOT NULL,
    local_name character varying(200),
    description text,
    who_affected text
);

CREATE TABLE public.skin_condition_care_tip (
    tip_id uuid DEFAULT gen_random_uuid() NOT NULL,
    tip_text text NOT NULL,
    condition_id uuid NOT NULL
);

CREATE TABLE public.skin_condition_image (
    image_id uuid DEFAULT gen_random_uuid() NOT NULL,
    image_url text NOT NULL,
    condition_id uuid NOT NULL
);

CREATE TABLE public.skin_condition_symptom (
    symptom_id uuid DEFAULT gen_random_uuid() NOT NULL,
    symptom_type character varying(100) NOT NULL,
    condition_id uuid NOT NULL
);

CREATE TABLE public.specializations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(200) NOT NULL,
    description text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.subscription_expiry_delivery (
    subscription_id uuid NOT NULL,
    period_end timestamp with time zone NOT NULL,
    user_id uuid NOT NULL,
    email_status text DEFAULT 'pending'::text NOT NULL,
    notification_created boolean DEFAULT false NOT NULL,
    attempt_count integer DEFAULT 0 NOT NULL,
    last_error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    email_sent_at timestamp with time zone,
    CONSTRAINT subscription_expiry_delivery_attempt_count_check CHECK ((attempt_count >= 0)),
    CONSTRAINT subscription_expiry_delivery_email_status_check CHECK ((email_status = ANY (ARRAY['pending'::text, 'sending'::text, 'sent'::text, 'failed'::text])))
);

CREATE TABLE public.subscription_expiry_reminder (
    reminder_id uuid DEFAULT gen_random_uuid() NOT NULL,
    subscription_id uuid NOT NULL,
    user_id uuid NOT NULL,
    period_end timestamp with time zone NOT NULL,
    email_status text DEFAULT 'pending'::text NOT NULL,
    reminder_sent_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT subscription_expiry_reminder_status_check CHECK ((email_status = ANY (ARRAY['pending'::text, 'sending'::text, 'sent'::text, 'failed'::text])))
);

CREATE TABLE public.system_audit_log (
    log_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_type character varying(50) NOT NULL,
    action character varying(200) NOT NULL,
    log_type character varying(50) NOT NULL,
    details text,
    "timestamp" timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid,
    target character varying(255),
    performer_name character varying(255)
);

CREATE TABLE public."user" (
    user_id uuid NOT NULL,
    full_name character varying(100) NOT NULL,
    email character varying(100) NOT NULL,
    role character varying(20) DEFAULT 'patient'::character varying NOT NULL,
    google_id character varying(100),
    phone character varying(30),
    gender character varying(30),
    birthdate date,
    district character varying(100),
    address text,
    avatar_url text,
    account_status character varying(20) DEFAULT 'active'::character varying NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    free_scans_used integer DEFAULT 0 NOT NULL,
    CONSTRAINT user_account_status_check CHECK (((account_status)::text = ANY ((ARRAY['active'::character varying, 'suspended'::character varying, 'inactive'::character varying])::text[]))),
    CONSTRAINT user_role_check CHECK (((role)::text = ANY ((ARRAY['patient'::character varying, 'doctor'::character varying, 'clinic'::character varying, 'admin'::character varying])::text[])))
);

CREATE TABLE public.user_notification_settings (
    user_id uuid NOT NULL,
    appointment_reminders boolean DEFAULT true NOT NULL,
    scan_alert boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.user_payment (
    payment_id uuid DEFAULT gen_random_uuid() NOT NULL,
    amount numeric(10,2) NOT NULL,
    payment_date timestamp with time zone DEFAULT now() NOT NULL,
    method character varying(50) NOT NULL,
    status character varying(50) NOT NULL,
    user_id uuid NOT NULL,
    plan_id uuid,
    billing_cycle character varying(20),
    reference_number text,
    paymongo_payment_id text,
    paymongo_payment_intent_id text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    billing_address text,
    payment_mobile_number text,
    appointment_id uuid,
    clinic_id uuid,
    payment_type character varying(50),
    CONSTRAINT user_payment_status_check CHECK (((status)::text = ANY ((ARRAY['success'::character varying, 'failed'::character varying, 'pending'::character varying, 'processing'::character varying, 'cancelled'::character varying, 'reconciliation_required'::character varying])::text[])))
);

CREATE TABLE public.user_plan_subscription (
    subscription_id uuid DEFAULT gen_random_uuid() NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    renews_at timestamp with time zone,
    status character varying(20) NOT NULL,
    billing_cycle character varying(20) NOT NULL,
    user_id uuid NOT NULL,
    plan_id uuid NOT NULL,
    current_period_start timestamp with time zone,
    current_period_end timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    cancel_at_period_end boolean DEFAULT false NOT NULL,
    cancelled_at timestamp with time zone,
    payment_method text,
    payment_full_name text,
    payment_email text,
    billing_address text,
    payment_mobile_number text,
    CONSTRAINT user_plan_subscription_billing_cycle_check CHECK (((billing_cycle)::text = ANY ((ARRAY['monthly'::character varying, 'yearly'::character varying])::text[]))),
    CONSTRAINT user_plan_subscription_status_check CHECK (((status)::text = ANY ((ARRAY['active'::character varying, 'expired'::character varying, 'cancelled'::character varying])::text[])))
);

CREATE TABLE public.user_saved_clinic (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    saved_at timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid NOT NULL,
    clinic_id uuid NOT NULL
);

CREATE TABLE public.user_support_ticket (
    ticket_id uuid DEFAULT gen_random_uuid() NOT NULL,
    subject character varying(200) NOT NULL,
    message text NOT NULL,
    status character varying(20) DEFAULT 'open'::character varying NOT NULL,
    category text DEFAULT 'General'::text,
    priority text DEFAULT 'medium'::text,
    response text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid NOT NULL,
    resolved_at timestamp with time zone,
    CONSTRAINT user_support_ticket_status_check CHECK ((lower((status)::text) = ANY (ARRAY['pending'::text, 'open'::text, 'in_progress'::text, 'resolved'::text, 'closed'::text])))
);

ALTER TABLE ONLY public.user_support_ticket REPLICA IDENTITY FULL;

-- Primary Keys, Unique Constraints, and Check Constraints
ALTER TABLE ONLY public.admin_broadcast
    ADD CONSTRAINT admin_broadcast_pkey PRIMARY KEY (broadcast_id);

ALTER TABLE ONLY public.admin_scan_review
    ADD CONSTRAINT admin_scan_review_pkey PRIMARY KEY (review_id);

ALTER TABLE ONLY public.ai_scan_result
    ADD CONSTRAINT ai_scan_result_pkey PRIMARY KEY (analysis_id);

ALTER TABLE ONLY public.ai_skin_answer
    ADD CONSTRAINT ai_skin_answer_pkey PRIMARY KEY (answer_id);

ALTER TABLE ONLY public.appointment_queue_transition
    ADD CONSTRAINT appointment_queue_transition_pkey PRIMARY KEY (transition_id);

ALTER TABLE ONLY public.checkout_attempt_log
    ADD CONSTRAINT checkout_attempt_log_pkey PRIMARY KEY (log_id);

ALTER TABLE ONLY public.clinic_condition_treated
    ADD CONSTRAINT clinic_condition_treated_pkey PRIMARY KEY (cc_id);

ALTER TABLE ONLY public.clinic_doctor
    ADD CONSTRAINT clinic_doctor_pkey PRIMARY KEY (doctor_id);

ALTER TABLE ONLY public.clinic_operating_hours
    ADD CONSTRAINT clinic_operating_hours_pkey PRIMARY KEY (schedule_id);

ALTER TABLE ONLY public.clinic_patient_record
    ADD CONSTRAINT clinic_patient_record_pkey PRIMARY KEY (record_id);

ALTER TABLE ONLY public.clinic_photo
    ADD CONSTRAINT clinic_photo_pkey PRIMARY KEY (photo_id);

ALTER TABLE ONLY public.clinic
    ADD CONSTRAINT clinic_pkey PRIMARY KEY (clinic_id);

ALTER TABLE ONLY public.clinic_service_offered
    ADD CONSTRAINT clinic_service_offered_pkey PRIMARY KEY (service_id);

ALTER TABLE public.patient_appointment
    ADD CONSTRAINT dermai_appointment_payment_state CHECK (((payment_status IS NULL) OR ((payment_status)::text = ANY ((ARRAY['pending_hold'::character varying, 'paid'::character varying, 'failed'::character varying, 'cancelled'::character varying, 'expired'::character varying, 'exempt'::character varying])::text[])))) NOT VALID;

ALTER TABLE ONLY public.doctor_schedule_block
    ADD CONSTRAINT doctor_schedule_block_pkey PRIMARY KEY (block_id);

ALTER TABLE ONLY public.doctor_specializations
    ADD CONSTRAINT doctor_specializations_doctor_id_specialization_id_key UNIQUE (doctor_id, specialization_id);

ALTER TABLE ONLY public.doctor_specializations
    ADD CONSTRAINT doctor_specializations_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.email_outbox
    ADD CONSTRAINT email_outbox_idempotency_key_key UNIQUE (idempotency_key);

ALTER TABLE ONLY public.email_outbox
    ADD CONSTRAINT email_outbox_pkey PRIMARY KEY (outbox_id);

ALTER TABLE ONLY public.patient_appointment
    ADD CONSTRAINT patient_appointment_pkey PRIMARY KEY (appointment_id);

ALTER TABLE ONLY public.payment_intent_orphan
    ADD CONSTRAINT payment_intent_orphan_paymongo_payment_id_key UNIQUE (paymongo_payment_id);

ALTER TABLE ONLY public.payment_intent_orphan
    ADD CONSTRAINT payment_intent_orphan_pkey PRIMARY KEY (orphan_id);

ALTER TABLE ONLY public.paymongo_webhook_event
    ADD CONSTRAINT paymongo_webhook_event_pkey PRIMARY KEY (event_id);

ALTER TABLE ONLY public.plan_feature
    ADD CONSTRAINT plan_feature_pkey PRIMARY KEY (feature_id);

ALTER TABLE ONLY public.plan
    ADD CONSTRAINT plan_pkey PRIMARY KEY (plan_id);

ALTER TABLE ONLY public.skin_condition_care_tip
    ADD CONSTRAINT skin_condition_care_tip_pkey PRIMARY KEY (tip_id);

ALTER TABLE ONLY public.skin_condition_image
    ADD CONSTRAINT skin_condition_image_pkey PRIMARY KEY (image_id);

ALTER TABLE ONLY public.skin_condition
    ADD CONSTRAINT skin_condition_pkey PRIMARY KEY (condition_id);

ALTER TABLE ONLY public.skin_condition_symptom
    ADD CONSTRAINT skin_condition_symptom_pkey PRIMARY KEY (symptom_id);

ALTER TABLE ONLY public.specializations
    ADD CONSTRAINT specializations_name_key UNIQUE (name);

ALTER TABLE ONLY public.specializations
    ADD CONSTRAINT specializations_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.subscription_expiry_delivery
    ADD CONSTRAINT subscription_expiry_delivery_period_unique UNIQUE (subscription_id, period_end);

ALTER TABLE ONLY public.subscription_expiry_reminder
    ADD CONSTRAINT subscription_expiry_reminder_cycle_unique UNIQUE (subscription_id, period_end);

ALTER TABLE ONLY public.subscription_expiry_reminder
    ADD CONSTRAINT subscription_expiry_reminder_pkey PRIMARY KEY (reminder_id);

ALTER TABLE ONLY public.system_audit_log
    ADD CONSTRAINT system_audit_log_pkey PRIMARY KEY (log_id);

ALTER TABLE ONLY public.clinic_condition_treated
    ADD CONSTRAINT uq_clinic_condition UNIQUE (clinic_id, condition_id);

ALTER TABLE ONLY public."user"
    ADD CONSTRAINT user_email_key UNIQUE (email);

ALTER TABLE ONLY public.user_notification
    ADD CONSTRAINT user_notification_pkey PRIMARY KEY (notif_id);

ALTER TABLE ONLY public.user_notification_settings
    ADD CONSTRAINT user_notification_settings_pkey PRIMARY KEY (user_id);

ALTER TABLE ONLY public.user_payment
    ADD CONSTRAINT user_payment_pkey PRIMARY KEY (payment_id);

ALTER TABLE ONLY public."user"
    ADD CONSTRAINT user_pkey PRIMARY KEY (user_id);

ALTER TABLE ONLY public.user_plan_subscription
    ADD CONSTRAINT user_plan_subscription_pkey PRIMARY KEY (subscription_id);

ALTER TABLE ONLY public.user_saved_clinic
    ADD CONSTRAINT user_saved_clinic_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.user_saved_clinic
    ADD CONSTRAINT user_saved_clinic_user_id_clinic_id_key UNIQUE (user_id, clinic_id);

ALTER TABLE ONLY public.user_support_ticket
    ADD CONSTRAINT user_support_ticket_pkey PRIMARY KEY (ticket_id);

-- Foreign Key Constraints
ALTER TABLE ONLY public.admin_scan_review
    ADD CONSTRAINT admin_scan_review_analysis_id_fkey FOREIGN KEY (analysis_id) REFERENCES public.ai_scan_result(analysis_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.admin_scan_review
    ADD CONSTRAINT admin_scan_review_reviewed_by_fkey FOREIGN KEY (reviewed_by) REFERENCES public."user"(user_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.ai_scan_result
    ADD CONSTRAINT ai_scan_result_condition_id_fkey FOREIGN KEY (condition_id) REFERENCES public.skin_condition(condition_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.ai_scan_result
    ADD CONSTRAINT ai_scan_result_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.ai_skin_answer
    ADD CONSTRAINT ai_skin_answer_analysis_id_fkey FOREIGN KEY (analysis_id) REFERENCES public.ai_scan_result(analysis_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.appointment_queue_transition
    ADD CONSTRAINT appointment_queue_transition_appointment_id_fkey FOREIGN KEY (appointment_id) REFERENCES public.patient_appointment(appointment_id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.clinic_condition_treated
    ADD CONSTRAINT clinic_condition_treated_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.clinic_condition_treated
    ADD CONSTRAINT clinic_condition_treated_condition_id_fkey FOREIGN KEY (condition_id) REFERENCES public.skin_condition(condition_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.clinic_doctor
    ADD CONSTRAINT clinic_doctor_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.clinic_doctor
    ADD CONSTRAINT clinic_doctor_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.clinic_operating_hours
    ADD CONSTRAINT clinic_operating_hours_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.clinic
    ADD CONSTRAINT clinic_owner_user_id_fkey FOREIGN KEY (owner_user_id) REFERENCES public."user"(user_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.clinic_patient_record
    ADD CONSTRAINT clinic_patient_record_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.clinic_patient_record
    ADD CONSTRAINT clinic_patient_record_patient_user_id_fkey FOREIGN KEY (patient_user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.clinic_photo
    ADD CONSTRAINT clinic_photo_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.clinic_service_offered
    ADD CONSTRAINT clinic_service_offered_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.doctor_schedule_block
    ADD CONSTRAINT doctor_schedule_block_source_appointment_id_fkey FOREIGN KEY (source_appointment_id) REFERENCES public.patient_appointment(appointment_id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.doctor_specializations
    ADD CONSTRAINT doctor_specializations_doctor_id_fkey FOREIGN KEY (doctor_id) REFERENCES public.clinic_doctor(doctor_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.doctor_specializations
    ADD CONSTRAINT doctor_specializations_specialization_id_fkey FOREIGN KEY (specialization_id) REFERENCES public.specializations(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.email_outbox
    ADD CONSTRAINT email_outbox_appointment_id_fkey FOREIGN KEY (appointment_id) REFERENCES public.patient_appointment(appointment_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.email_outbox
    ADD CONSTRAINT email_outbox_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.patient_appointment
    ADD CONSTRAINT patient_appointment_assigned_doctor_id_fkey FOREIGN KEY (assigned_doctor_id) REFERENCES public.clinic_doctor(doctor_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.patient_appointment
    ADD CONSTRAINT patient_appointment_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.patient_appointment
    ADD CONSTRAINT patient_appointment_condition_id_fkey FOREIGN KEY (condition_id) REFERENCES public.skin_condition(condition_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.patient_appointment
    ADD CONSTRAINT patient_appointment_primary_scan_id_fkey FOREIGN KEY (primary_scan_id) REFERENCES public.ai_scan_result(analysis_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.patient_appointment
    ADD CONSTRAINT patient_appointment_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.payment_intent_orphan
    ADD CONSTRAINT payment_intent_orphan_appointment_id_fkey FOREIGN KEY (appointment_id) REFERENCES public.patient_appointment(appointment_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.plan_feature
    ADD CONSTRAINT plan_feature_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.plan(plan_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.skin_condition_care_tip
    ADD CONSTRAINT skin_condition_care_tip_condition_id_fkey FOREIGN KEY (condition_id) REFERENCES public.skin_condition(condition_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.skin_condition_image
    ADD CONSTRAINT skin_condition_image_condition_id_fkey FOREIGN KEY (condition_id) REFERENCES public.skin_condition(condition_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.skin_condition_symptom
    ADD CONSTRAINT skin_condition_symptom_condition_id_fkey FOREIGN KEY (condition_id) REFERENCES public.skin_condition(condition_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.subscription_expiry_delivery
    ADD CONSTRAINT subscription_expiry_delivery_subscription_id_fkey FOREIGN KEY (subscription_id) REFERENCES public.user_plan_subscription(subscription_id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.subscription_expiry_delivery
    ADD CONSTRAINT subscription_expiry_delivery_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.system_audit_log
    ADD CONSTRAINT system_audit_log_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.user_notification_settings
    ADD CONSTRAINT user_notification_settings_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.user_notification
    ADD CONSTRAINT user_notification_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.user_payment
    ADD CONSTRAINT user_payment_appointment_id_fkey FOREIGN KEY (appointment_id) REFERENCES public.patient_appointment(appointment_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.user_payment
    ADD CONSTRAINT user_payment_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.user_payment
    ADD CONSTRAINT user_payment_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.plan(plan_id) ON DELETE SET NULL;

ALTER TABLE ONLY public.user_payment
    ADD CONSTRAINT user_payment_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.user_plan_subscription
    ADD CONSTRAINT user_plan_subscription_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES public.plan(plan_id);

ALTER TABLE ONLY public.user_plan_subscription
    ADD CONSTRAINT user_plan_subscription_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.user_saved_clinic
    ADD CONSTRAINT user_saved_clinic_clinic_id_fkey FOREIGN KEY (clinic_id) REFERENCES public.clinic(clinic_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.user_saved_clinic
    ADD CONSTRAINT user_saved_clinic_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.user_support_ticket
    ADD CONSTRAINT user_support_ticket_user_id_fkey FOREIGN KEY (user_id) REFERENCES public."user"(user_id) ON DELETE CASCADE;

-- Indexes
CREATE UNIQUE INDEX dermai_linked_paymongo_payment_once ON public.user_payment USING btree (paymongo_payment_id) WHERE ((appointment_id IS NOT NULL) AND (paymongo_payment_id IS NOT NULL));

CREATE INDEX doctor_block_active_scope ON public.doctor_schedule_block USING btree (clinic_id, doctor_id, schedule_date) WHERE (state = 'active'::text);

CREATE UNIQUE INDEX doctor_block_report_once ON public.doctor_schedule_block USING btree (source_appointment_id, source_reviewed_at) WHERE (source_appointment_id IS NOT NULL);

CREATE INDEX idx_adm_scan_aid ON public.admin_scan_review USING btree (analysis_id);

CREATE INDEX idx_adm_scan_uid ON public.admin_scan_review USING btree (reviewed_by);

CREATE INDEX idx_ai_ans_aid ON public.ai_skin_answer USING btree (analysis_id);

CREATE INDEX idx_ai_scan_result_user_id ON public.ai_scan_result USING btree (user_id);

CREATE INDEX idx_ai_scan_uid ON public.ai_scan_result USING btree (user_id);

CREATE INDEX idx_checkout_attempt_log_appt ON public.checkout_attempt_log USING btree (appointment_id);

CREATE INDEX idx_checkout_attempt_log_attempt ON public.checkout_attempt_log USING btree (attempt_id);

CREATE INDEX idx_checkout_attempt_log_intent ON public.checkout_attempt_log USING btree (intent_id) WHERE (intent_id IS NOT NULL);

CREATE INDEX idx_checkout_attempt_log_key ON public.checkout_attempt_log USING btree (idempotency_key);

CREATE INDEX idx_clinic_cond_cid ON public.clinic_condition_treated USING btree (clinic_id);

CREATE INDEX idx_clinic_cond_condid ON public.clinic_condition_treated USING btree (condition_id);

CREATE INDEX idx_clinic_doc_cid ON public.clinic_doctor USING btree (clinic_id);

CREATE INDEX idx_clinic_doc_email ON public.clinic_doctor USING btree (email);

CREATE INDEX idx_clinic_doc_uid ON public.clinic_doctor USING btree (user_id);

CREATE INDEX idx_clinic_doctor_active_user_clinic ON public.clinic_doctor USING btree (user_id, clinic_id, doctor_id) WHERE (lower((status)::text) = 'active'::text);

CREATE INDEX idx_clinic_hrs_cid ON public.clinic_operating_hours USING btree (clinic_id);

CREATE INDEX idx_clinic_owner_uid ON public.clinic USING btree (owner_user_id);

CREATE INDEX idx_clinic_photo_cid ON public.clinic_photo USING btree (clinic_id);

CREATE INDEX idx_clinic_pt_rec_cid ON public.clinic_patient_record USING btree (clinic_id);

CREATE INDEX idx_clinic_pt_rec_puid ON public.clinic_patient_record USING btree (patient_user_id);

CREATE INDEX idx_clinic_svc_cid ON public.clinic_service_offered USING btree (clinic_id);

CREATE INDEX idx_doc_spec_did ON public.doctor_specializations USING btree (doctor_id);

CREATE INDEX idx_doc_spec_sid ON public.doctor_specializations USING btree (specialization_id);

CREATE INDEX idx_email_outbox_appointment_id ON public.email_outbox USING btree (appointment_id);

CREATE INDEX idx_email_outbox_idempotency_key ON public.email_outbox USING btree (idempotency_key);

CREATE INDEX idx_email_outbox_status ON public.email_outbox USING btree (status);

CREATE UNIQUE INDEX idx_one_active_subscription_per_user ON public.user_plan_subscription USING btree (user_id) WHERE ((status)::text = 'active'::text);

CREATE INDEX idx_patient_appointment_demand_metric ON public.patient_appointment USING btree (assigned_doctor_id, clinic_id, payment_status, status, date);

CREATE INDEX idx_patient_appointment_primary_scan_id ON public.patient_appointment USING btree (primary_scan_id);

CREATE INDEX idx_patient_appointment_user_id ON public.patient_appointment USING btree (user_id);

CREATE INDEX idx_payment_intent_orphan_appt ON public.payment_intent_orphan USING btree (appointment_id);

CREATE INDEX idx_payment_intent_orphan_status ON public.payment_intent_orphan USING btree (status);

CREATE INDEX idx_paymongo_webhook_status_received ON public.paymongo_webhook_event USING btree (status, received_at DESC);

CREATE INDEX idx_pt_appt_assigned_doc ON public.patient_appointment USING btree (assigned_doctor_id);

CREATE INDEX idx_pt_appt_cid ON public.patient_appointment USING btree (clinic_id);

CREATE INDEX idx_pt_appt_uid ON public.patient_appointment USING btree (user_id);

CREATE INDEX idx_skin_cond_img_cid ON public.skin_condition_image USING btree (condition_id);

CREATE INDEX idx_skin_cond_sym_cid ON public.skin_condition_symptom USING btree (condition_id);

CREATE INDEX idx_skin_cond_tip_cid ON public.skin_condition_care_tip USING btree (condition_id);

CREATE INDEX idx_sys_audit_uid ON public.system_audit_log USING btree (user_id);

CREATE UNIQUE INDEX idx_unique_exclusive_doctor_slot ON public.patient_appointment USING btree (clinic_id, assigned_doctor_id, (((date AT TIME ZONE 'Asia/Manila'::text))::date), "left"(TRIM(BOTH FROM COALESCE("time", batch_time, ''::character varying)), 5)) WHERE (((status)::text <> ALL ((ARRAY['cancelled'::character varying, 'rejected'::character varying])::text[])) AND ((doctor_status IS NULL) OR ((doctor_status)::text <> 'rejected'::text)) AND ((COALESCE(payment_status, 'paid'::character varying))::text <> ALL ((ARRAY['expired'::character varying, 'cancelled'::character varying])::text[])) AND (assigned_doctor_id IS NOT NULL));

CREATE UNIQUE INDEX idx_unique_exclusive_unassigned_slot ON public.patient_appointment USING btree (clinic_id, (((date AT TIME ZONE 'Asia/Manila'::text))::date), "left"(TRIM(BOTH FROM COALESCE("time", batch_time, ''::character varying)), 5)) WHERE (((status)::text <> ALL ((ARRAY['cancelled'::character varying, 'rejected'::character varying])::text[])) AND ((doctor_status IS NULL) OR ((doctor_status)::text <> 'rejected'::text)) AND ((COALESCE(payment_status, 'paid'::character varying))::text <> ALL ((ARRAY['expired'::character varying, 'cancelled'::character varying])::text[])) AND (assigned_doctor_id IS NULL));

CREATE INDEX idx_user_notif_uid ON public.user_notification USING btree (user_id);

CREATE INDEX idx_user_notification_user_id ON public.user_notification USING btree (user_id);

CREATE UNIQUE INDEX idx_user_payment_paymongo_payment_id ON public.user_payment USING btree (paymongo_payment_id) WHERE (paymongo_payment_id IS NOT NULL);

CREATE INDEX idx_user_payment_uid ON public.user_payment USING btree (user_id);

CREATE INDEX idx_user_payment_user_id ON public.user_payment USING btree (user_id);

CREATE UNIQUE INDEX idx_user_plan_sub_uid ON public.user_plan_subscription USING btree (user_id);

CREATE INDEX idx_user_ticket_uid ON public.user_support_ticket USING btree (user_id);

-- Column Comments
COMMENT ON COLUMN public.clinic_doctor.years_of_experience IS 'Total years of active clinical practice in dermatology (0-75)';

COMMENT ON COLUMN public.clinic_doctor.subspecialty IS 'Clinical subspecialties (e.g. Pediatric Dermatology, Dermatopathology, Mohs Surgery)';

COMMENT ON COLUMN public.clinic_doctor.affiliations IS 'Professional medical societies and hospital affiliations';

COMMENT ON COLUMN public.clinic_doctor.education IS 'Medical school, residency training, and academic background';

COMMENT ON COLUMN public.clinic_doctor.certifications IS 'Board certifications, diplomates, and fellowships';


-- ============================================================================
-- Additional Codebase-Required Tables (from local migrations & target schema)
-- ============================================================================

-- 1. public.system_setting (Admin Preferences & Platform Config)
CREATE TABLE IF NOT EXISTS public.system_setting (
  key text PRIMARY KEY,
  value jsonb NOT NULL,
  description text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- 2. public.app_feature_flag (Platform feature flags)
CREATE TABLE IF NOT EXISTS public.app_feature_flag (
  flag_key text PRIMARY KEY,
  is_enabled boolean NOT NULL DEFAULT false,
  description text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- 3. public.admin_alert (Mobile & Admin alert feed compatibility)
CREATE TABLE IF NOT EXISTS public.admin_alert (
  notif_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  type varchar(50),
  title varchar(255),
  message text,
  is_read boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- 4. public.doctor_ai_review (AI-vs-Doctor validation records on completed consultations)
CREATE TABLE IF NOT EXISTS public.doctor_ai_review (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  appointment_id uuid UNIQUE NOT NULL,
  patient_id uuid REFERENCES public."user"(user_id) ON DELETE SET NULL,
  doctor_id uuid REFERENCES public.clinic_doctor(doctor_id) ON DELETE SET NULL,
  patient_name text,
  doctor_name text,
  ai_prediction text,
  confidence smallint CHECK (confidence IS NULL OR (confidence >= 0 AND confidence <= 100)),
  final_diagnosis text NOT NULL,
  validation_result text CHECK (validation_result IN ('Correct', 'Wrong')),
  doctor_notes text,
  reviewed_at timestamptz NOT NULL DEFAULT now(),
  is_direct_consultation boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS doctor_ai_review_appointment_id_idx ON public.doctor_ai_review (appointment_id);
CREATE INDEX IF NOT EXISTS doctor_ai_review_reviewed_at_idx ON public.doctor_ai_review (reviewed_at DESC);
CREATE INDEX IF NOT EXISTS doctor_ai_review_validation_result_idx ON public.doctor_ai_review (validation_result);

-- 5. public.patient_questionnaire (Standalone pre-screening submissions)
CREATE TABLE IF NOT EXISTS public.patient_questionnaire (
  submission_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public."user"(user_id) ON DELETE CASCADE,
  analysis_id uuid REFERENCES public.ai_scan_result(analysis_id) ON DELETE SET NULL,
  answers jsonb NOT NULL,
  mapping_version varchar(20) NOT NULL DEFAULT '1.0.0',
  support_results jsonb NOT NULL,
  supporting_findings text[] DEFAULT ARRAY[]::text[],
  safety_alert_level varchar(20) NOT NULL DEFAULT 'none'
    CHECK (safety_alert_level IN ('none', 'urgent', 'emergency')),
  safety_alert_info jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_patient_questionnaire_user_id ON public.patient_questionnaire (user_id);
CREATE INDEX IF NOT EXISTS idx_patient_questionnaire_analysis_id ON public.patient_questionnaire (analysis_id);
CREATE INDEX IF NOT EXISTS idx_patient_questionnaire_created_at ON public.patient_questionnaire (created_at DESC);

-- ============================================================================
-- Reconciled Columns on Shared Tables (Preserving BOTH Production + Codebase)
-- ============================================================================

-- patient_appointment: ensure diagnosis, walk-in, and reschedule columns exist
ALTER TABLE public.patient_appointment
  ADD COLUMN IF NOT EXISTS final_diagnosis text,
  ADD COLUMN IF NOT EXISTS doctor_diagnosis text,
  ADD COLUMN IF NOT EXISTS is_walk_in boolean DEFAULT false,
  ADD COLUMN IF NOT EXISTS meeting_link text,
  ADD COLUMN IF NOT EXISTS appointment_history jsonb,
  ADD COLUMN IF NOT EXISTS needs_patient_reschedule boolean DEFAULT false,
  ADD COLUMN IF NOT EXISTS reschedule_requested boolean DEFAULT false,
  ADD COLUMN IF NOT EXISTS reschedule_date date,
  ADD COLUMN IF NOT EXISTS reschedule_time varchar(50),
  ADD COLUMN IF NOT EXISTS reschedule_reason text;

-- user_notification: ensure Phase A/B & lockdown columns exist
ALTER TABLE public.user_notification
  ADD COLUMN IF NOT EXISTS id uuid,
  ADD COLUMN IF NOT EXISTS clinic_id uuid REFERENCES public.clinic(clinic_id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS patient_id uuid REFERENCES public."user"(user_id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS read_at timestamptz,
  ADD COLUMN IF NOT EXISTS hidden_at timestamptz;

CREATE INDEX IF NOT EXISTS idx_user_notification_user_visible
  ON public.user_notification (user_id, created_at DESC)
  WHERE hidden_at IS NULL;

-- user_payment: ensure VAT & payment accounting columns exist alongside billing fields
ALTER TABLE public.user_payment
  ADD COLUMN IF NOT EXISTS base_amount numeric(10,2),
  ADD COLUMN IF NOT EXISTS vat_amount numeric(10,2),
  ADD COLUMN IF NOT EXISTS total_amount numeric(10,2),
  ADD COLUMN IF NOT EXISTS amount_paid numeric(10,2),
  ADD COLUMN IF NOT EXISTS overpayment_amount numeric(10,2) DEFAULT 0,
  ADD COLUMN IF NOT EXISTS updated_at timestamptz DEFAULT now();

-- user_plan_subscription: ensure VAT & PayMongo subscription reference columns exist
ALTER TABLE public.user_plan_subscription
  ADD COLUMN IF NOT EXISTS base_amount numeric(10,2),
  ADD COLUMN IF NOT EXISTS vat_amount numeric(10,2),
  ADD COLUMN IF NOT EXISTS total_amount numeric(10,2),
  ADD COLUMN IF NOT EXISTS amount_paid numeric(10,2),
  ADD COLUMN IF NOT EXISTS paymongo_customer_id text,
  ADD COLUMN IF NOT EXISTS paymongo_plan_id text,
  ADD COLUMN IF NOT EXISTS paymongo_subscription_id text;

-- clinic_doctor: ensure Feature 1 professional profile columns & check constraint exist
ALTER TABLE public.clinic_doctor
  ADD COLUMN IF NOT EXISTS years_of_experience integer DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS subspecialty text DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS affiliations text DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS education text DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS certifications text DEFAULT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'clinic_doctor_years_of_experience_check'
      AND conrelid = 'public.clinic_doctor'::regclass
  ) THEN
    ALTER TABLE public.clinic_doctor
      ADD CONSTRAINT clinic_doctor_years_of_experience_check
      CHECK (years_of_experience IS NULL OR (years_of_experience >= 0 AND years_of_experience <= 75));
  END IF;
END $$;

-- Feature 2 performance index on patient_appointment
CREATE INDEX IF NOT EXISTS idx_patient_appointment_demand_metric
  ON public.patient_appointment (assigned_doctor_id, clinic_id, payment_status, status, date);

-- Realtime publication tables (idempotent)
DO $$
DECLARE
  v_tbl text;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY['clinic_doctor', 'patient_appointment', 'user_notification', 'user_support_ticket'] LOOP
    BEGIN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_tbl);
    EXCEPTION WHEN duplicate_object THEN
      NULL;
    END;
  END LOOP;
END $$;
