/**
 * DermAI — Appointment Hold, Payment & Post-Payment Notification Regression Tests
 *
 * Verifies:
 * 1. AppointmentPage uses acquireAppointmentSlotHold as the sole hold-creation path
 *    (zero direct browser inserts into patient_appointment and zero premature
 *    "Appointment Requested" notifications on Proceed to Payment).
 * 2. Synchronous double-click / re-entrancy guards (submitInFlightRef & demoSubmitInFlightRef).
 * 3. Server-side verification gate on PayMongo return and immediate-capture paths.
 * 4. Inline Step 2 error alert rendered near Proceed to Payment.
 * 5. Migration & rebuild SQL enforce queue_number DROP DEFAULT, explicit NULL on
 *    unpaid holds, daily queue_number allocation on verified payment, and
 *    idempotent server-side patient + doctor notifications on marked_paid only.
 */

import fs from "node:fs";
import path from "node:path";

function assert(condition: boolean, message: string) {
  if (!condition) {
    throw new Error(`Assertion Failed: ${message}`);
  }
}

const repoRoot = path.resolve(process.cwd());
const appointmentPagePath = path.join(repoRoot, "web", "src", "pages", "patient", "AppointmentPage.tsx");
const migrationPath = path.join(
  repoRoot,
  "supabase",
  "migrations",
  "20261206213000_fix_appointment_hold_queue_and_payment_notifications.sql"
);
const rebuildTablesPath = path.join(repoRoot, "supabase", "rebuild", "01_base_tables_constraints_indexes.sql");
const rebuildRpcsPath = path.join(repoRoot, "supabase", "rebuild", "03_core_functions_and_rpcs.sql");
const rebuildRunnerPath = path.join(repoRoot, "supabase", "rebuild", "run_clean_rebuild.ps1");

const appointmentSrc = fs.readFileSync(appointmentPagePath, "utf8");
const migrationSrc = fs.readFileSync(migrationPath, "utf8");
const rebuildTablesSrc = fs.readFileSync(rebuildTablesPath, "utf8");
const rebuildRpcsSrc = fs.readFileSync(rebuildRpcsPath, "utf8");
const rebuildRunnerSrc = fs.readFileSync(rebuildRunnerPath, "utf8");

console.log("=== Running DermAI Appointment Hold & Payment Flow Regression Tests ===");

// 1. No broken direct browser-insert fallback in AppointmentPage
assert(
  !appointmentSrc.includes("executeAppointmentCreation"),
  "AppointmentPage must not retain the broken direct browser-insert fallback executeAppointmentCreation"
);
assert(
  !/\.from\(["']patient_appointment["']\)\s*\.insert\(/.test(appointmentSrc),
  "AppointmentPage must never directly insert into patient_appointment from the browser"
);
assert(
  appointmentSrc.includes("acquireAppointmentSlotHold("),
  "AppointmentPage must keep acquireAppointmentSlotHold as the authorized hold path"
);
console.log("  ✓ 1. Authorized RPC hold path enforced; zero direct browser inserts");

// 2. No premature client-side 'Appointment Requested' notifications or fake bookings
assert(
  !appointmentSrc.includes("Appointment Requested"),
  "AppointmentPage must never emit premature 'Appointment Requested' notifications before payment"
);
assert(
  !appointmentSrc.includes("createPatientNotification"),
  "AppointmentPage must not create client-side booking notifications during hold acquisition"
);
assert(
  !appointmentSrc.includes("createDoctorAppointmentNotification"),
  "AppointmentPage must not create client-side doctor notifications during hold acquisition"
);
console.log("  ✓ 2. Zero premature client-side patient/doctor notifications");

// 3. Synchronous double-click guards on both submission and checkout initialization
assert(
  appointmentSrc.includes("submitInFlightRef = useRef(false)") &&
    appointmentSrc.includes("if (submitInFlightRef.current || submitting)"),
  "handleSubmitAppointment must enforce a synchronous submitInFlightRef double-click guard"
);
assert(
  appointmentSrc.includes("demoSubmitInFlightRef = useRef(false)") &&
    appointmentSrc.includes("if (demoSubmitInFlightRef.current || demoSimulating)"),
  "handleDemoSimulateSuccess must enforce a synchronous demoSubmitInFlightRef double-click guard"
);
console.log("  ✓ 3. Synchronous submitInFlightRef & demoSubmitInFlightRef double-click guards verified");

// 4. Server-side payment verification remains authoritative on return & immediate success
assert(
  appointmentSrc.includes('action: "verify_payment_intent"') &&
    appointmentSrc.includes("const fulfillmentRejected = Boolean(data?.fulfillment && data.fulfillment.fulfilled === false);") &&
    appointmentSrc.includes('if (!vErr && status === "succeeded" && !fulfillmentRejected)'),
  "handlePayMongoReturn must require server-side verification and fulfillment acceptance before showing receipt"
);
assert(
  appointmentSrc.includes("if (verifyErr || verifyData?.fulfillment?.fulfilled === false)"),
  "Immediate succeeded path must also require server-side verify_payment_intent fulfillment"
);
console.log("  ✓ 4. Authoritative server-side payment verification gates verified");

// 5. Inline error banner near Proceed to Payment button
const actionBtnIdx = appointmentSrc.indexOf("{/* Action Buttons */}");
const proceedBtnIdx = appointmentSrc.indexOf("onClick={() => handleSubmitAppointment()}", actionBtnIdx);
assert(actionBtnIdx > 0 && proceedBtnIdx > actionBtnIdx, "Action Buttons section and Proceed button must exist");
const actionRegion = appointmentSrc.slice(actionBtnIdx, proceedBtnIdx);
assert(
  actionRegion.includes("submitError") && actionRegion.includes('role="alert"'),
  "Step 2 Action Buttons area must render submitError visibly near Proceed to Payment"
);
console.log("  ✓ 5. Inline submission error display near Proceed to Payment verified");

// 6. Database migration and rebuild SQL invariants
assert(
  migrationSrc.includes("ALTER TABLE public.patient_appointment") &&
    migrationSrc.includes("ALTER COLUMN queue_number DROP DEFAULT"),
  "Migration must drop unsafe DEFAULT 1 on public.patient_appointment.queue_number"
);
assert(
  migrationSrc.includes("status, doctor_status, queue_number, schedule_sent_to_doctor, check_in_status") &&
    migrationSrc.includes("'pending', 'pending-review', null, false, 'scheduled'"),
  "acquire_appointment_slot_hold must explicitly insert queue_number = NULL"
);
assert(
  migrationSrc.includes("select coalesce(max(queue_number), 0) + 1") &&
    migrationSrc.includes("payment_hold_expires_at = null") &&
    migrationSrc.includes("queue_number = v_queue") &&
    migrationSrc.includes("if v_updated_rows = 1 then") &&
    migrationSrc.includes("'appointment_payment_confirmed:' || p_appointment_id::text") &&
    migrationSrc.includes("'doc_appt_req_' || p_appointment_id::text"),
  "fulfill_appointment_payment_atomic must allocate daily queue_number and emit idempotent notifications on marked_paid only"
);
assert(
  !/queue_number\s+integer\s+DEFAULT\s+1/i.test(rebuildTablesSrc),
  "Canonical rebuild 01_base_tables_constraints_indexes.sql must not retain queue_number DEFAULT 1"
);
assert(
  rebuildRpcsSrc.includes("'appointment_payment_confirmed:' || p_appointment_id::text") &&
    rebuildRunnerSrc.includes("20261206213000_fix_appointment_hold_queue_and_payment_notifications.sql"),
  "Canonical rebuild SQL and runner must include the migration and updated fulfillment RPC"
);
console.log("  ✓ 6. Migration and canonical rebuild SQL invariants verified");

console.log("=== All Appointment Hold & Payment Flow Regression Tests Passed! ===");
