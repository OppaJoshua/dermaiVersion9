-- ============================================================================
-- DermAI Fresh Schema-Only Rebuild — Step 05: Auth & Public Triggers
-- (Hardcoded-URL subscription HTTP triggers intentionally replaced by
--  Vault-backed pg_cron jobs in Step 09.)
-- ============================================================================

-- 1. Auth Triggers
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

DROP TRIGGER IF EXISTS on_auth_user_email_confirmed ON auth.users;
CREATE TRIGGER on_auth_user_email_confirmed
  AFTER UPDATE OF email_confirmed_at ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_user_email_confirmed();

DROP TRIGGER IF EXISTS on_auth_user_deleted ON auth.users;
CREATE TRIGGER on_auth_user_deleted
  AFTER DELETE ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_user_delete();

-- 2. Role, Doctor Profile & Subscription Protection Triggers
DROP TRIGGER IF EXISTS enforce_user_role_protection ON public."user";
CREATE TRIGGER enforce_user_role_protection
  BEFORE INSERT OR UPDATE ON public."user"
  FOR EACH ROW EXECUTE FUNCTION public.enforce_user_role_protection();

DROP TRIGGER IF EXISTS trg_protect_clinic_doctor_columns ON public.clinic_doctor;
CREATE TRIGGER trg_protect_clinic_doctor_columns
  BEFORE UPDATE ON public.clinic_doctor
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_clinic_doctor_columns();

DROP TRIGGER IF EXISTS trg_protect_user_plan_subscription ON public.user_plan_subscription;
CREATE TRIGGER trg_protect_user_plan_subscription
  BEFORE UPDATE ON public.user_plan_subscription
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_user_plan_subscription();

-- 3. Clinic, Doctor Membership, Appointment, Queue & Payment Integrity Triggers
DROP TRIGGER IF EXISTS appointment_doctor_emergency_report ON public.patient_appointment;
CREATE TRIGGER appointment_doctor_emergency_report
  BEFORE UPDATE ON public.patient_appointment
  FOR EACH ROW EXECUTE FUNCTION public.capture_doctor_unavailability_report();

DROP TRIGGER IF EXISTS appointment_hold_availability_guard ON public.patient_appointment;
CREATE TRIGGER appointment_hold_availability_guard
  BEFORE INSERT OR UPDATE ON public.patient_appointment
  FOR EACH ROW
  WHEN ((((new.payment_status)::text = 'pending_hold'::text) AND (new.assigned_doctor_id IS NOT NULL)))
  EXECUTE FUNCTION public.guard_appointment_hold_availability();

DROP TRIGGER IF EXISTS appointment_schedule_block_guard ON public.patient_appointment;
CREATE TRIGGER appointment_schedule_block_guard
  BEFORE INSERT OR UPDATE ON public.patient_appointment
  FOR EACH ROW EXECUTE FUNCTION public.guard_appointment_schedule_block();

DROP TRIGGER IF EXISTS queue_transition_keep_history ON public.appointment_queue_transition;
CREATE TRIGGER queue_transition_keep_history
  BEFORE DELETE OR UPDATE ON public.appointment_queue_transition
  FOR EACH ROW EXECUTE FUNCTION public.guard_appointment_queue_history();

DROP TRIGGER IF EXISTS queue_transition_keep_history_truncate ON public.appointment_queue_transition;
CREATE TRIGGER queue_transition_keep_history_truncate
  BEFORE TRUNCATE ON public.appointment_queue_transition
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_appointment_queue_history();

DROP TRIGGER IF EXISTS trg_appointment_clinic_owner_link ON public.clinic;
CREATE TRIGGER trg_appointment_clinic_owner_link
  BEFORE INSERT OR UPDATE ON public.clinic
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_appointment_clinic_owner();

DROP TRIGGER IF EXISTS trg_appointment_doctor_membership_link ON public.clinic_doctor;
CREATE TRIGGER trg_appointment_doctor_membership_link
  BEFORE INSERT OR DELETE OR UPDATE ON public.clinic_doctor
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_appointment_doctor_membership();

DROP TRIGGER IF EXISTS trg_appointment_payment_ledger ON public.user_payment;
CREATE TRIGGER trg_appointment_payment_ledger
  BEFORE INSERT OR DELETE OR UPDATE ON public.user_payment
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_booking_payment_ledger();

DROP TRIGGER IF EXISTS trg_appointment_protect_checkout_fields ON public.patient_appointment;
CREATE TRIGGER trg_appointment_protect_checkout_fields
  BEFORE INSERT OR UPDATE ON public.patient_appointment
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_appointment_checkout_fields();

DROP TRIGGER IF EXISTS trg_appointment_protect_payment ON public.patient_appointment;
CREATE TRIGGER trg_appointment_protect_payment
  BEFORE INSERT OR UPDATE ON public.patient_appointment
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_appointment_payment_fields();

DROP TRIGGER IF EXISTS trg_appointment_slot_guard ON public.patient_appointment;
CREATE TRIGGER trg_appointment_slot_guard
  BEFORE INSERT OR UPDATE OF appointment_id, clinic_id, assigned_doctor_id, date, "time", batch_time, status, doctor_status, payment_status, payment_hold_expires_at
  ON public.patient_appointment
  FOR EACH ROW EXECUTE FUNCTION public.trg_appointment_slot_guard();

DROP TRIGGER IF EXISTS trg_doctor_cross_clinic_guard ON public.patient_appointment;
CREATE TRIGGER trg_doctor_cross_clinic_guard
  BEFORE INSERT OR UPDATE OF appointment_id, clinic_id, assigned_doctor_id, date, "time", batch_time, status, doctor_status, payment_status, payment_hold_expires_at
  ON public.patient_appointment
  FOR EACH ROW EXECUTE FUNCTION public.prevent_doctor_cross_clinic_double_booking();

-- 4. Notification Sync & Compatibility View Triggers
DROP TRIGGER IF EXISTS trg_sync_user_notification_fields ON public.user_notification;
CREATE TRIGGER trg_sync_user_notification_fields
  BEFORE INSERT OR UPDATE ON public.user_notification
  FOR EACH ROW EXECUTE FUNCTION public.sync_user_notification_fields();

DROP TRIGGER IF EXISTS trg_insert_notifications_view ON public.notifications;
CREATE TRIGGER trg_insert_notifications_view
  INSTEAD OF INSERT ON public.notifications
  FOR EACH ROW EXECUTE FUNCTION public.handle_insert_notifications_view();

DROP TRIGGER IF EXISTS trg_update_notifications_view ON public.notifications;
CREATE TRIGGER trg_update_notifications_view
  INSTEAD OF UPDATE ON public.notifications
  FOR EACH ROW EXECUTE FUNCTION public.handle_update_notifications_view();
