import { useState, useEffect, useMemo, useRef } from "react";
import { createPortal } from "react-dom";
import {
  X,
  Loader2,
  Check,
  Clock,
  Calendar,
  MapPin,
  Stethoscope,
  Info,
  Building2,
  AlertCircle,
  ChevronLeft,
  ChevronRight,
  ChevronDown,
} from "lucide-react";
import { supabase } from "@/lib/supabaseClient";
import { logAuditEvent } from "@/utils/auditLogger";
import { sendAuthorizedNotification } from "@/lib/notificationService";
import { DoctorAvatar } from "@/components/common/DoctorAvatar";
import {
  formatTime12h,
  normalizeDayName,
  timeToMinutes,
  parseDoctorSchedule,
  isDoctorOnDutyOnDay,
  generateDaySlotsForDoctor,
  getManilaNowParts,
  getManilaCalendarDate,
} from "@/lib/schedulingService";
import {
  useSlotAvailabilityRealtime,
  broadcastSlotChange,
  fetchAuthoritativeOccupiedSlots,
  type OccupiedSlotRecord,
  type BroadcastSlotChangePayload,
} from "@/lib/slotAvailabilityRealtime";
import {
  SlotAvailabilityTracker,
  classifyHoldFailure,
  doctorScopesOverlap,
} from "@/lib/slotAvailabilityState";
import type {
  ConsultationSlot,
  DayShiftSlotsGroup,
  DoctorWeeklySchedule,
} from "@/lib/schedulingService";

export interface ModalAppointmentDetails {
  id: string;
  clinicId?: string | number;
  clinicName: string;
  doctor?: string;
  assignedDoctorName?: string;
  assignedDoctorId?: string;
  previousDoctorId?: string;
  previousDoctorName?: string;
  doctorStatus?: "pending-review" | "approved" | "rejected" | string;
  status?: string;
  doctorNote?: string;
  doctorDiagnosis?: string;
  aiConditionName?: string;
  date?: string;
  time?: string;
  paymentAmount?: number;
  paymentReference?: string;
  paymentStatus?: string;
  doctorReviewedAt?: string;
  createdAt?: string;
  patientName?: string;
  patientEmail?: string;
  userId?: string;
  questionnaireAnswers?: any;
  appointmentHistory?: any[];
}

export interface SelectAlternateDoctorModalProps {
  isOpen: boolean;
  onClose: () => void;
  appointment: ModalAppointmentDetails | null;
  clinicId?: string | number;
  appointmentId?: string;
  onSuccess?: (newDoctorName: string) => void;
}

interface AvailableDateOption {
  dateStr: string;
  displayDay: string;
  displayDate: string;
  weekday: string;
  isAvailable: boolean;
  reason?: string;
  availableCount: number;
  slots: ConsultationSlot[];
}

interface DoctorRow {
  doctor_id: string;
  clinic_id: string;
  user_id?: string | null;
  doctor_name: string;
  email?: string | null;
  contact_number?: string | null;
  prc_license?: string | null;
  photo_url?: string | null;
  duty_days?: string[] | string | null;
  duty_start_time?: string | null;
  duty_end_time?: string | null;
  duty_schedule?: any;
  status?: string | null;
  specialization?: string | null;
  specializations?: string[] | null;
  doctor_specializations?: any;
  user?: { avatar_url?: string | null } | null;
  avatar_url?: string | null;
  weekly_schedule?: DoctorWeeklySchedule;
}

interface ClinicRow {
  clinic_id: string;
  name: string;
  address?: string | null;
  phone?: string | null;
  owner_user_id?: string | null;
  logo_url?: string | null;
  consultation_fee?: number | string | null;
}

// Helper: Extract normalized duty days for a doctor
function getDoctorDutyDays(doc: DoctorRow): string[] {
  if (Array.isArray(doc.duty_days) && doc.duty_days.length > 0) {
    return doc.duty_days.map(normalizeDayName).filter(Boolean);
  }
  if (typeof doc.duty_days === "string" && doc.duty_days.trim()) {
    return doc.duty_days.split(",").map((s) => normalizeDayName(s.trim())).filter(Boolean);
  }
  if (doc.duty_schedule) {
    try {
      const sched = typeof doc.duty_schedule === "string" ? JSON.parse(doc.duty_schedule) : doc.duty_schedule;
      if (sched && typeof sched === "object") {
        const shifts = sched.weeklyShifts || sched;
        return Object.keys(shifts).map(normalizeDayName).filter(Boolean);
      }
    } catch { }
  }
  return [];
}

// Helper: Validate doctor has working duty hours
function isDoctorDutyValid(doc: DoctorRow): boolean {
  const dutyDays = getDoctorDutyDays(doc);
  if (dutyDays.length === 0) return false;

  if (doc.duty_start_time && doc.duty_end_time) {
    const startMin = timeToMinutes(doc.duty_start_time);
    let endMin = timeToMinutes(doc.duty_end_time);
    if (endMin <= startMin) endMin = startMin + 8 * 60;
    return endMin > startMin;
  }
  return true;
}

export function SelectAlternateDoctorModal({
  isOpen,
  onClose,
  appointment,
  clinicId: propClinicId,
  appointmentId: propAppointmentId,
  onSuccess,
}: SelectAlternateDoctorModalProps) {
  const [loading, setLoading] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  // Dynamic authentic data fetched from Supabase
  const [clinicData, setClinicData] = useState<ClinicRow | null>(null);
  const [paymentAmount, setPaymentAmount] = useState<number | null>(null);
  const [aiCondition, setAiCondition] = useState<string>("");
  const [previousDoctor, setPreviousDoctor] = useState<{ id: string; name: string; note: string } | null>(null);
  const [availableDoctors, setAvailableDoctors] = useState<DoctorRow[]>([]);

  // Real clinic operating settings & schedule defaults
  const [clinicSettings, setClinicSettings] = useState<{
    openTime: string;
    closeTime: string;
    operatingDays?: string;
    slotIntervalMinutes: number;
  }>({
    openTime: "08:00",
    closeTime: "17:00",
    operatingDays: "Monday - Saturday",
    slotIntervalMinutes: 30,
  });

  // Real-time occupied bookings & holds for target clinic
  const [existingBookings, setExistingBookings] = useState<any[]>([]);
  const [bookingsRefreshKey, setBookingsRefreshKey] = useState(0);

  // Authoritative slot availability tracker for the currently viewed date/doctor
  const fetchBookingsSeqRef = useRef<number>(0);
  const availabilityTrackerRef = useRef<SlotAvailabilityTracker>(new SlotAvailabilityTracker());

  // Selection states
  const [selectedDoctorId, setSelectedDoctorId] = useState<string | null>(null);
  const [isDoctorDropdownOpen, setIsDoctorDropdownOpen] = useState(false);
  const doctorDropdownRef = useRef<HTMLDivElement>(null);
  const [selectedDate, setSelectedDate] = useState<string>("");
  const [selectedTime, setSelectedTime] = useState<string>("");
  const [slotConflictWarning, setSlotConflictWarning] = useState<string | null>(null);

  // Close doctor dropdown on click outside
  useEffect(() => {
    function handleClickOutside(e: MouseEvent) {
      if (doctorDropdownRef.current && !doctorDropdownRef.current.contains(e.target as Node)) {
        setIsDoctorDropdownOpen(false);
      }
    }
    if (isDoctorDropdownOpen) {
      document.addEventListener("mousedown", handleClickOutside);
      return () => document.removeEventListener("mousedown", handleClickOutside);
    }
  }, [isDoctorDropdownOpen]);

  // Reset dropdown when modal closes
  useEffect(() => {
    if (!isOpen) {
      setIsDoctorDropdownOpen(false);
      setSelectedDoctorId(null);
      setSelectedDate("");
      setSelectedTime("");
    }
  }, [isOpen]);

  // Calendar month state for standard 7-column calendar grid
  const [calendarMonth, setCalendarMonth] = useState<Date>(() => {
    const now = new Date();
    return new Date(now.getFullYear(), now.getMonth(), 1);
  });

  // Keep calendarMonth aligned when selectedDate changes
  useEffect(() => {
    if (selectedDate) {
      const [y, m] = selectedDate.split("-").map(Number);
      if (!isNaN(y) && !isNaN(m)) {
        setCalendarMonth((prev) => {
          if (prev.getFullYear() === y && prev.getMonth() === m - 1) {
            return prev;
          }
          return new Date(y, m - 1, 1);
        });
      }
    }
  }, [selectedDate]);

  // Keep tracker view synchronized with selected clinic, date, and doctor
  useEffect(() => {
    const scopeKey = propClinicId ? String(propClinicId) : (appointment?.clinicId ? String(appointment.clinicId) : "");
    if (!selectedDate) return;
    availabilityTrackerRef.current.setView(selectedDate, selectedDoctorId, scopeKey);
    const visibleForSelectedDate = availabilityTrackerRef.current.visible();
    if (visibleForSelectedDate.length > 0) {
      setExistingBookings((prev) => {
        const otherDates = prev.filter((b) => getManilaCalendarDate(b.date) !== selectedDate);
        return [...otherDates, ...visibleForSelectedDate];
      });
    }
  }, [selectedDate, selectedDoctorId, propClinicId, appointment?.clinicId]);

  // Clear slot conflict warning when modal closes, date changes, or doctor changes
  useEffect(() => {
    setSlotConflictWarning(null);
  }, [isOpen, selectedDate, selectedDoctorId]);

  // Supabase Realtime multi-patient slot availability synchronization & active polling
  useSlotAvailabilityRealtime({
    clinicId: propClinicId ? String(propClinicId) : (appointment?.clinicId ? String(appointment.clinicId) : null),
    selectedDate,
    doctorId: selectedDoctorId,
    enabled: isOpen && !!(propClinicId || appointment?.clinicId),
    pollingIntervalMs: 5000,
    onRefresh: (payload?: BroadcastSlotChangePayload) => {
      const scopeKey = propClinicId ? String(propClinicId) : (appointment?.clinicId ? String(appointment.clinicId) : "");
      if (selectedDate) {
        availabilityTrackerRef.current.setView(selectedDate, selectedDoctorId, scopeKey);
      }

      if (payload && payload.slotTime && payload.date) {
        const payloadDate = getManilaCalendarDate(payload.date);
        const timeClean = payload.slotTime.slice(0, 5);

        if (
          (payload.changeType === "hold_acquired" || payload.changeType === "payment_completed") &&
          selectedDate === payloadDate &&
          selectedTime === timeClean &&
          doctorScopesOverlap(payload.doctorId, selectedDoctorId)
        ) {
          setSelectedTime("");
          setSlotConflictWarning(null);
        }

        const changed = availabilityTrackerRef.current.applyEvent({
          date: payloadDate,
          slotTime: timeClean,
          doctorId: payload.doctorId,
          changeType: payload.changeType,
          timestamp: payload.timestamp,
        });
        if (changed && selectedDate === payloadDate) {
          const visibleForSelectedDate = availabilityTrackerRef.current.visible();
          setExistingBookings((prev) => {
            const otherDates = prev.filter((b) => getManilaCalendarDate(b.date) !== selectedDate);
            return [...otherDates, ...visibleForSelectedDate];
          });
        }
      }

      setBookingsRefreshKey((k) => k + 1);
    },
  });

  // Live timer tick every 10 seconds for countdown
  const [now, setNow] = useState(Date.now());
  useEffect(() => {
    if (!isOpen) return;
    const interval = setInterval(() => setNow(Date.now()), 10000);
    return () => clearInterval(interval);
  }, [isOpen]);

  // Lock body scroll while open
  useEffect(() => {
    if (!isOpen) return;
    const originalOverflow = document.body.style.overflow;
    document.body.style.overflow = "hidden";
    return () => {
      document.body.style.overflow = originalOverflow;
    };
  }, [isOpen]);

  // Load authentic clinic and doctor roster from Supabase strictly for the current appointment's clinic
  useEffect(() => {
    if (!isOpen || (!appointment && !propAppointmentId)) return;

    let isMounted = true;
    async function loadAuthenticData() {
      setLoading(true);
      setErrorMsg(null);

      try {
        const apptId = propAppointmentId || appointment?.id;
        let targetClinicId = propClinicId ? String(propClinicId) : (appointment?.clinicId ? String(appointment.clinicId) : null);
        let prevDocId = appointment?.previousDoctorId || appointment?.assignedDoctorId;
        let authenticDoctorNote = appointment?.doctorNote || "";
        let clinicOpen = "08:00";
        let clinicClose = "17:00";
        let clinicDays = "Monday - Saturday";
        let slotInterval = 30;

        // 1. Fetch fresh appointment record directly from Supabase to ensure authentic clinic_id, decline note & timestamp
        if (apptId) {
          const { data: freshAppt } = await supabase
            .from("patient_appointment")
            .select(`
              appointment_id,
              clinic_id,
              assigned_doctor_id,
              doctor_status,
              doctor_note,
              doctor_reviewed_at,
              created_at,
              date,
              time,
              payment_amount,
              ai_condition_name,
              questionnaire_answers
            `)
            .eq("appointment_id", apptId)
            .maybeSingle();

          if (freshAppt) {
            if (freshAppt.clinic_id) {
              targetClinicId = String(freshAppt.clinic_id);
            }
            if (freshAppt.assigned_doctor_id) {
              prevDocId = freshAppt.assigned_doctor_id;
            }
            if (freshAppt.doctor_note) {
              authenticDoctorNote = freshAppt.doctor_note;
            }

            if (freshAppt.payment_amount !== null && freshAppt.payment_amount !== undefined) {
              setPaymentAmount(Number(freshAppt.payment_amount));
            }
            if (freshAppt.ai_condition_name) {
              setAiCondition(freshAppt.ai_condition_name);
            }
          }
        }

        // 2. Fetch authentic Clinic Info and Operating Hours strictly for targetClinicId
        if (targetClinicId) {
          const [{ data: cRow }, { data: opHours }] = await Promise.all([
            supabase
              .from("clinic")
              .select("clinic_id, name, address, phone, owner_user_id, logo_url, consultation_fee")
              .eq("clinic_id", targetClinicId)
              .maybeSingle(),
            supabase
              .from("clinic_operating_hours")
              .select("day_of_week, open_time, close_time")
              .eq("clinic_id", targetClinicId),
          ]);

          if (cRow && isMounted) {
            setClinicData(cRow);
          }

          // Resolve clinic operating settings
          clinicOpen = "08:00";
          clinicClose = "17:00";
          clinicDays = "Monday - Saturday";
          slotInterval = 30;

          try {
            const rawSett = localStorage.getItem("dermai_clinic_settings");
            if (rawSett) {
              const s = JSON.parse(rawSett);
              if (s.openTime) clinicOpen = s.openTime;
              if (s.closeTime) clinicClose = s.closeTime;
              if (s.operatingDays) clinicDays = s.operatingDays;
              if (s.slotIntervalMinutes) slotInterval = Number(s.slotIntervalMinutes);
            }
          } catch { }

          if (Array.isArray(opHours) && opHours.length > 0) {
            const h0 = opHours[0];
            if (h0.open_time) clinicOpen = String(h0.open_time).slice(0, 5);
            if (h0.close_time) clinicClose = String(h0.close_time).slice(0, 5);
            if (h0.day_of_week) clinicDays = h0.day_of_week;
          }

          if (isMounted) {
            setClinicSettings({
              openTime: clinicOpen,
              closeTime: clinicClose,
              operatingDays: clinicDays,
              slotIntervalMinutes: slotInterval,
            });
          }
        }

        // 3. Resolve Previous Doctor Name and Note dynamically from Supabase
        let resolvedPrevDocName = appointment?.previousDoctorName || appointment?.assignedDoctorName || appointment?.doctor || "";
        if (prevDocId) {
          try {
            const { data: prevDocRow } = await supabase
              .from("clinic_doctor")
              .select("doctor_id, doctor_name")
              .eq("doctor_id", prevDocId)
              .maybeSingle();

            if (prevDocRow?.doctor_name) {
              resolvedPrevDocName = prevDocRow.doctor_name;
            }
          } catch { }
        }

        if (isMounted) {
          setPreviousDoctor({
            id: prevDocId || "",
            name: resolvedPrevDocName || "",
            note: authenticDoctorNote || "",
          });
        }

        // 4. Query live clinic_doctor belonging strictly to this clinic_id via authorized RPC
        let doctorList: DoctorRow[] = [];
        let rpcAuthoritativeHandled = false;
        let rpcEligibilityBlocked = false;
        if (targetClinicId) {
          try {
            const { data: rpcDocs, error: rpcErr } = await supabase.rpc("get_available_alternate_doctors", {
              target_clinic_id: targetClinicId,
              declined_doctor_id: prevDocId || null,
              target_appointment_id: apptId || null,
            });
            if (!rpcErr && Array.isArray(rpcDocs)) {
              // Authoritative response (including an empty array [] when no alternate doctors exist)
              doctorList = rpcDocs;
              rpcAuthoritativeHandled = true;
            } else if (rpcErr) {
              const code = String(rpcErr.code || "");
              const msg = String(rpcErr.message || "");
              const isMissingRpc =
                code === "PGRST202" ||
                code === "42883" ||
                msg.includes("Could not find the function") ||
                msg.includes("get_available_alternate_doctors");
              if (!isMissingRpc) {
                // Fail closed on 42501 / eligibility / expired window / refund errors — never fall back to direct table query
                rpcAuthoritativeHandled = true;
                rpcEligibilityBlocked = true;
                if (isMounted) {
                  setErrorMsg(
                    msg.replace(/^ERROR:\s*/i, "").replace(/^ERR_[A-Z0-9_]+:\s*/i, "") ||
                      "This appointment is not eligible for alternate doctor reselection."
                  );
                }
              }
            }
          } catch { }

          // Only fall back to non-PII schedule query if the RPC itself is not deployed (PGRST202 / 42883)
          if (!rpcAuthoritativeHandled && !rpcEligibilityBlocked) {
            let query = supabase
              .from("clinic_doctor")
              .select(`
                doctor_id,
                clinic_id,
                doctor_name,
                prc_license,
                photo_url,
                status,
                duty_days,
                duty_start_time,
                duty_end_time,
                duty_schedule,
                doctor_specializations (
                  specialization_id,
                  specializations (
                    id,
                    name
                  )
                )
              `)
              .eq("clinic_id", targetClinicId);

            if (prevDocId) {
              query = query.neq("doctor_id", prevDocId);
            }

            const { data: docRows } = await query;
            if (Array.isArray(docRows) && docRows.length > 0) {
              doctorList = docRows;
            }
          }

          // Fetch doctor_specializations junction records for any doctors that don't have them loaded
          if (doctorList.length > 0) {
            const docIdsNeedingSpecs = doctorList
              .filter((d: any) => !Array.isArray(d.doctor_specializations) || d.doctor_specializations.length === 0)
              .map((d: any) => d.doctor_id)
              .filter(Boolean);

            if (docIdsNeedingSpecs.length > 0) {
              try {
                const { data: specRows, error: specErr } = await supabase
                  .from("doctor_specializations")
                  .select(`
                    doctor_id,
                    specialization_id,
                    specializations (
                      id,
                      name
                    )
                  `)
                  .in("doctor_id", docIdsNeedingSpecs);

                if (!specErr && Array.isArray(specRows) && specRows.length > 0) {
                  const specsByDocId = new Map<string, any[]>();
                  for (const row of specRows as any[]) {
                    const dId = String(row.doctor_id);
                    if (!specsByDocId.has(dId)) {
                      specsByDocId.set(dId, []);
                    }
                    specsByDocId.get(dId)!.push(row);
                  }

                  doctorList = doctorList.map((d: any) => {
                    const dId = String(d.doctor_id);
                    if (specsByDocId.has(dId)) {
                      return {
                        ...d,
                        doctor_specializations: specsByDocId.get(dId),
                      };
                    }
                    return d;
                  });
                }
              } catch (err) {
                console.warn("[SelectAlternateDoctorModal] Could not fetch doctor_specializations:", err);
              }
            }
          }
        }

        // Check localStorage cache (from ClinicDoctorsPage / AppointmentPage)
        const localCachedDoctors: any[] = [];
        try {
          for (let i = 0; i < localStorage.length; i++) {
            const k = localStorage.key(i);
            if (k && k.startsWith("dermai_clinic_doctors")) {
              const val = localStorage.getItem(k);
              if (val) {
                const parsed = JSON.parse(val);
                if (Array.isArray(parsed)) {
                  localCachedDoctors.push(...parsed);
                }
              }
            }
          }
        } catch { }

        // 5. Fallback to localStorage only if RPC was not deployed and database returned no doctors
        if (!rpcAuthoritativeHandled && !rpcEligibilityBlocked && doctorList.length === 0) {
          try {
            const rawDocs = localStorage.getItem("dermai_clinic_doctors");
            if (rawDocs) {
              const parsedDocs = JSON.parse(rawDocs);
              if (Array.isArray(parsedDocs)) {
                doctorList = parsedDocs.filter((d: any) => {
                  const matchClinic = !d.clinic_id || String(d.clinic_id) === String(targetClinicId);
                  const isNotDeclined = !prevDocId || String(d.doctor_id || d.id) !== String(prevDocId);
                  return matchClinic && isNotDeclined;
                }).map((d: any) => ({
                  doctor_id: String(d.doctor_id || d.id),
                  clinic_id: String(d.clinic_id || targetClinicId),
                  doctor_name: d.doctor_name || d.name || "Specialist",
                  prc_license: d.prc_license || d.prcLicense || null,
                  specialization: d.specialization || "Dermatology Specialist",
                  specializations: Array.isArray(d.specializations) ? d.specializations : undefined,
                  photo_url: d.photo_url || d.photo || null,
                  duty_days: d.duty_days || d.dutyDays || null,
                  duty_start_time: d.duty_start_time || d.dutyStartTime || null,
                  duty_end_time: d.duty_end_time || d.dutyEndTime || null,
                  duty_schedule: d.duty_schedule || d.dutySchedule || null,
                  status: d.status || "active",
                }));
              }
            }
          } catch { }
        }

        // 6. Active & Availability Constraints and Real Specialization Resolution
        let filtered: DoctorRow[] = doctorList
          .filter((d) => {
            if (String(d.clinic_id) !== String(targetClinicId)) return false;
            if (prevDocId && String(d.doctor_id) === String(prevDocId)) return false;

            const isActive = String(d.status || "active").toLowerCase() === "active" && (d as any).is_active !== false;
            if (!isActive) return false;

            const dutyDays = getDoctorDutyDays(d);
            const hasDutyDays = dutyDays.length > 0;
            const hasValidHours = isDoctorDutyValid(d);
            return hasDutyDays && hasValidHours;
          })
          .map((d: any) => {
            // Find match in localCachedDoctors
            const localMatch = localCachedDoctors.find((cd: any) => {
              if (cd.doctor_id && d.doctor_id && String(cd.doctor_id) === String(d.doctor_id)) return true;
              if (cd.id && d.doctor_id && String(cd.id) === String(d.doctor_id)) return true;
              if (cd.doctor_name && d.doctor_name && String(cd.doctor_name).toLowerCase().trim() === String(d.doctor_name).toLowerCase().trim()) return true;
              if (cd.name && d.doctor_name && String(cd.name).toLowerCase().trim() === String(d.doctor_name).toLowerCase().trim()) return true;
              return false;
            });

            // Real specializations extraction (junction table, local cache, or fields) matching AppointmentPage
            let resolvedSpecializations: string[] = [];

            // 1. From doctor_specializations junction table join
            if (Array.isArray(d.doctor_specializations) && d.doctor_specializations.length > 0) {
              resolvedSpecializations = d.doctor_specializations
                .map((ds: any) => {
                  const specObj = Array.isArray(ds?.specializations) ? ds.specializations[0] : ds?.specializations;
                  return specObj?.name || ds?.name;
                })
                .map((s: any) => String(s || "").trim())
                .filter(Boolean);
            }

            // 2. From localMatch (Clinic roster cache from ClinicDoctorsPage / AppointmentPage)
            if (resolvedSpecializations.length === 0 && localMatch) {
              if (Array.isArray(localMatch.specializations) && localMatch.specializations.length > 0) {
                resolvedSpecializations = localMatch.specializations
                  .map((s: any) => (typeof s === "string" ? s : s?.name))
                  .map((s: any) => String(s || "").trim())
                  .filter(Boolean);
              } else if (localMatch.specialization && typeof localMatch.specialization === "string") {
                resolvedSpecializations = localMatch.specialization
                  .split(",")
                  .map((s: string) => s.trim())
                  .filter(Boolean);
              }
            }

            // 3. From d.specializations array
            if (resolvedSpecializations.length === 0 && Array.isArray(d.specializations) && d.specializations.length > 0) {
              resolvedSpecializations = d.specializations
                .map((s: any) => (typeof s === "string" ? s : s?.name))
                .map((s: any) => String(s || "").trim())
                .filter(Boolean);
            }

            // 4. From d.specialization string (if not generic placeholder)
            if (resolvedSpecializations.length === 0 && d.specialization && typeof d.specialization === "string") {
              const parts = d.specialization
                .split(/[,•|/]/)
                .map((s: string) => s.trim())
                .filter(Boolean);
              if (parts.length > 0 && parts[0].toLowerCase() !== "general dermatology") {
                resolvedSpecializations = parts;
              }
            }

            // 5. Default fallback only if genuinely no specializations exist
            if (resolvedSpecializations.length === 0) {
              resolvedSpecializations = ["General Dermatology"];
            }

            const rawSchedObj = d.duty_schedule;
            const parsedSchedule = parseDoctorSchedule(
              rawSchedObj,
              d.duty_days,
              d.duty_start_time || clinicOpen,
              d.duty_end_time || clinicClose
            );

            return {
              ...d,
              specializations: resolvedSpecializations,
              specialization: resolvedSpecializations.join(", "),
              weekly_schedule: parsedSchedule,
            };
          });

        if (isMounted) {
          setAvailableDoctors(filtered);
          setSelectedDoctorId((prev) => {
            if (prev && filtered.some((d) => d.doctor_id === prev)) {
              return prev;
            }
            return null;
          });
        }
      } catch (err: any) {
        console.error("[SelectAlternateDoctorModal] Data load error:", err);
        if (isMounted) setErrorMsg("Unable to load alternate doctors. Please try again.");
      } finally {
        if (isMounted) setLoading(false);
      }
    }

    loadAuthenticData();
    return () => {
      isMounted = false;
    };
  }, [isOpen, appointment, propClinicId, propAppointmentId]);

  // Fetch real-time active bookings for the clinic to enforce double-booking prevention & holds
  useEffect(() => {
    if (!isOpen) return;
    const targetClinicId = propClinicId ? String(propClinicId) : (appointment?.clinicId ? String(appointment.clinicId) : null);
    if (!targetClinicId) return;

    let cancelled = false;
    const currentSeq = ++fetchBookingsSeqRef.current;

    async function fetchBookings() {
      try {
        const currentApptId = propAppointmentId || appointment?.id;
        let multiDateBookings: any[] = [];

        // 1. Fetch multi-date appointments from Supabase for calendar horizon badges
        const { data: apptRows, error: apptErr } = await supabase
          .from("patient_appointment")
          .select("appointment_id, date, time, batch_time, queue_number, status, doctor_status, assigned_doctor_id, clinic_id, payment_status, payment_hold_expires_at")
          .eq("clinic_id", targetClinicId)
          .neq("status", "cancelled")
          .neq("status", "rejected");

        if (!apptErr && Array.isArray(apptRows)) {
          multiDateBookings = apptRows.filter(
            (b: any) => String(b.appointment_id || b.id) !== String(currentApptId)
          );
        }

        // 2. Fetch authoritative occupied slots via RPC for selectedDate
        let visibleForSelectedDate: OccupiedSlotRecord[] | null = null;
        if (targetClinicId && selectedDate) {
          availabilityTrackerRef.current.setView(selectedDate, selectedDoctorId, String(targetClinicId));
          const fetchStartedAt = Date.now();
          try {
            const rpcData = await fetchAuthoritativeOccupiedSlots({
              clinicId: targetClinicId,
              date: selectedDate,
              doctorId: null,
            });
            const rpcFiltered = rpcData.filter(
              (b) => !b.appointment_id || String(b.appointment_id) !== String(currentApptId)
            );
            if (!cancelled) {
              visibleForSelectedDate = availabilityTrackerRef.current.applyAuthoritative(
                rpcFiltered,
                fetchStartedAt,
                { forDate: selectedDate, scopeKey: String(targetClinicId) }
              );
            }
          } catch {
            if (!cancelled) {
              visibleForSelectedDate = availabilityTrackerRef.current.visible();
            }
          }
        }

        if (!cancelled && currentSeq === fetchBookingsSeqRef.current) {
          if (selectedDate && visibleForSelectedDate) {
            const otherDates = multiDateBookings.filter(
              (b) => getManilaCalendarDate(b.date) !== selectedDate
            );
            setExistingBookings([...otherDates, ...visibleForSelectedDate]);
          } else {
            setExistingBookings(multiDateBookings);
          }
        }
      } catch (err) {
        console.warn("[SelectAlternateDoctorModal] Failed to fetch active bookings:", err);
      }
    }

    fetchBookings();
    return () => {
      cancelled = true;
    };
  }, [isOpen, propClinicId, appointment?.clinicId, appointment?.id, propAppointmentId, bookingsRefreshKey, selectedDate, selectedDoctorId]);

  // Dynamic 24-Hour Countdown calculation from declined_at
  const { isExpired, hoursRemaining, minutesRemaining } = useMemo(() => {
    if (!appointment) return { isExpired: false, hoursRemaining: 24, minutesRemaining: 0 };

    const qa = appointment.questionnaireAnswers;
    const declinedAtStr =
      appointment.doctorReviewedAt ||
      qa?.declined_at ||
      qa?.appointment_history?.findLast?.((h: any) =>
        String(h.action || "").includes("decline") || String(h.action || "").includes("reject")
      )?.timestamp ||
      appointment.createdAt ||
      new Date().toISOString();

    const declinedTime = new Date(declinedAtStr).getTime();
    const validDeclinedTime = isNaN(declinedTime) ? Date.now() : declinedTime;
    const expiresAt = validDeclinedTime + 24 * 3600 * 1000;
    const remainingMs = expiresAt - now;

    if (remainingMs <= 0) {
      return { isExpired: true, hoursRemaining: 0, minutesRemaining: 0 };
    }

    const hrs = Math.floor(remainingMs / (1000 * 60 * 60));
    const mins = Math.floor((remainingMs % (1000 * 60 * 60)) / (1000 * 60));
    return { isExpired: false, hoursRemaining: hrs, minutesRemaining: mins };
  }, [appointment, now]);

  // Selected doctor details
  const selectedDoctor = useMemo(() => {
    return availableDoctors.find((d) => d.doctor_id === selectedDoctorId) || null;
  }, [availableDoctors, selectedDoctorId]);

  // Helper: Extract doctor specializations list matching AppointmentPage format
  const getDoctorSpecializationsList = (doc: DoctorRow | null | undefined): string[] => {
    if (!doc) return [];
    if (Array.isArray(doc.specializations) && doc.specializations.length > 0) {
      return doc.specializations.map((s) => String(s).trim()).filter(Boolean);
    }
    if (doc.specialization && typeof doc.specialization === "string") {
      const parts = doc.specialization
        .split(/[,•|/]/)
        .map((s) => s.trim())
        .filter(Boolean);
      if (parts.length > 0) return parts;
    }
    return ["General Dermatology"];
  };

  // Selected doctor specializations parsed into list
  const selectedDoctorSpecializations = useMemo(() => {
    return getDoctorSpecializationsList(selectedDoctor);
  }, [selectedDoctor]);

  // Standard 7-column calendar grid mapping logic (42 cells) exactly like AppointmentPage.tsx
  const calendarGridDays = useMemo(() => {
    const year = calendarMonth.getFullYear();
    const month = calendarMonth.getMonth();
    const firstDay = new Date(year, month, 1);
    const startDayOffset = (firstDay.getDay() + 6) % 7;
    const gridStart = new Date(firstDay);
    gridStart.setDate(firstDay.getDate() - startDayOffset);

    const now = new Date();
    const todayStr = `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, "0")}-${String(now.getDate()).padStart(2, "0")}`;
    const maxDate = new Date();
    maxDate.setDate(maxDate.getDate() + 60);

    const clinicSchedule = {
      openTime: clinicSettings.openTime,
      closeTime: clinicSettings.closeTime,
      operatingDays: clinicSettings.operatingDays,
    };

    return Array.from({ length: 42 }, (_, i) => {
      const d = new Date(gridStart);
      d.setDate(gridStart.getDate() + i);
      const dateStr = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
      const inCurrentMonth = d.getMonth() === month;
      const isPast = dateStr < todayStr;
      const isTooFar = d > maxDate;
      const isToday = dateStr === todayStr;

      const dayOfWeek = d.toLocaleDateString("en-US", { weekday: "long" });

      // Availability based strictly on the selected doctor's schedule
      const isSelectedDocOnDuty = selectedDoctor
        ? isDoctorOnDutyOnDay(selectedDoctor, dayOfWeek, clinicSchedule)
        : false;

      const isDisabled = isPast || isTooFar || !isSelectedDocOnDuty;

      return {
        dateStr,
        dayNum: d.getDate(),
        dayOfWeek,
        inCurrentMonth,
        isPast,
        isDisabled,
        isToday,
        hasDoctorsOnDuty: isSelectedDocOnDuty,
      };
    });
  }, [calendarMonth, selectedDoctor, clinicSettings.openTime, clinicSettings.closeTime, clinicSettings.operatingDays]);

  // Formatted date preview for selected date
  const formattedPreviewDate = useMemo(() => {
    if (!selectedDate) return "Select date";
    try {
      const [y, m, d] = selectedDate.split("-").map(Number);
      const dt = new Date(y, m - 1, d);
      return dt.toLocaleDateString("en-US", {
        weekday: "short",
        month: "short",
        day: "numeric",
        year: "numeric",
      });
    } catch {
      return selectedDate;
    }
  }, [selectedDate]);

  // Dynamically compute upcoming consultation dates for the selected doctor with real slot availability
  const availableUpcomingDates = useMemo<AvailableDateOption[]>(() => {
    if (!selectedDoctor) return [];

    const manilaNow = getManilaNowParts();
    const baseYear = manilaNow.year;
    const baseMonth = manilaNow.month;
    const baseDay = manilaNow.day;
    const currentMinutesNow = manilaNow.totalMinutes;
    const todayDateStr = manilaNow.dateKey;

    const clinicSchedule = {
      openTime: clinicSettings.openTime,
      closeTime: clinicSettings.closeTime,
      operatingDays: clinicSettings.operatingDays,
    };

    const clinicDefaults = {
      defaultSlotIntervalMinutes: clinicSettings.slotIntervalMinutes || 30,
      openTime: clinicSettings.openTime,
      closeTime: clinicSettings.closeTime,
      operatingDays: clinicSettings.operatingDays,
    };

    const docSchedule =
      selectedDoctor.weekly_schedule ||
      parseDoctorSchedule(
        selectedDoctor.duty_schedule,
        selectedDoctor.duty_days,
        selectedDoctor.duty_start_time || clinicSettings.openTime,
        selectedDoctor.duty_end_time || clinicSettings.closeTime
      );

    const dates: AvailableDateOption[] = [];

    // Horizon: 60 upcoming days
    for (let i = 0; i <= 60; i++) {
      const dt = new Date(Date.UTC(baseYear, baseMonth - 1, baseDay + i, 12, 0, 0));
      const y = dt.getUTCFullYear();
      const m = String(dt.getUTCMonth() + 1).padStart(2, "0");
      const d = String(dt.getUTCDate()).padStart(2, "0");
      const dateStr = `${y}-${m}-${d}`;

      const weekday = dt.toLocaleDateString("en-US", { weekday: "long", timeZone: "UTC" });
      const displayDay = dt.toLocaleDateString("en-US", { weekday: "short", timeZone: "UTC" });
      const displayDate = dt.toLocaleDateString("en-US", { month: "short", day: "numeric", timeZone: "UTC" });

      const isToday = dateStr === todayDateStr;

      // 1. Verify doctor is on duty and clinic is open on this day of week
      const onDuty = isDoctorOnDutyOnDay(selectedDoctor, weekday, clinicSchedule);
      if (!onDuty) {
        dates.push({
          dateStr,
          displayDay,
          displayDate,
          weekday,
          isAvailable: false,
          reason: "Off Duty",
          availableCount: 0,
          slots: [],
        });
        continue;
      }

      // 2. Filter existing bookings for this doctor and date
      const bookingsForDate = existingBookings.filter((b) => {
        if (!b.date) return false;
        const bDateStr = getManilaCalendarDate(b.date);
        return bDateStr === dateStr;
      });

      // 3. Generate slots using unified generateDaySlotsForDoctor
      const dayGroups: DayShiftSlotsGroup[] = generateDaySlotsForDoctor({
        doctorSchedule: docSchedule,
        dayOfWeek: weekday,
        doctorId: selectedDoctor.doctor_id,
        clinicDefaults,
        existingAppointments: bookingsForDate,
        isToday,
        currentMinutesNow,
      });

      const daySlots = dayGroups.flatMap((g) => g.slots);
      const availableSlots = daySlots.filter((s) => s.isAvailable);

      if (availableSlots.length === 0) {
        dates.push({
          dateStr,
          displayDay,
          displayDate,
          weekday,
          isAvailable: false,
          reason: isToday ? "Passed" : "Fully Booked",
          availableCount: 0,
          slots: daySlots,
        });
      } else {
        dates.push({
          dateStr,
          displayDay,
          displayDate,
          weekday,
          isAvailable: true,
          availableCount: availableSlots.length,
          slots: daySlots,
        });
      }
    }

    return dates;
  }, [selectedDoctor, clinicSettings, existingBookings]);

  // Auto-select earliest available date on doctor change or initial load
  useEffect(() => {
    if (!selectedDoctor) {
      setSelectedDate("");
      return;
    }

    const clinicSchedule = {
      openTime: clinicSettings.openTime,
      closeTime: clinicSettings.closeTime,
      operatingDays: clinicSettings.operatingDays,
    };

    // If a valid date is already selected and doctor is on duty, preserve user selection
    if (selectedDate) {
      try {
        const [y, m, d] = selectedDate.split("-").map(Number);
        const cand = new Date(y, m - 1, d);
        const dayOfWeek = cand.toLocaleDateString("en-US", { weekday: "long" });
        const manilaNow = getManilaNowParts();
        const isPast = selectedDate < manilaNow.dateKey;
        if (!isPast && isDoctorOnDutyOnDay(selectedDoctor, dayOfWeek, clinicSchedule)) {
          return;
        }
      } catch { }
    }

    // Otherwise find the first available upcoming date
    const firstAvail = availableUpcomingDates.find((d) => d.isAvailable);
    if (firstAvail) {
      setSelectedDate(firstAvail.dateStr);
    } else if (availableUpcomingDates.length > 0) {
      setSelectedDate(availableUpcomingDates[0].dateStr);
    }
  }, [selectedDoctor?.doctor_id, clinicSettings, availableUpcomingDates]);

  // Consultation time slots for the selected date (looks up existing or evaluates on-the-fly)
  const selectedDateRecord = useMemo<AvailableDateOption | null>(() => {
    const existing = availableUpcomingDates.find((d) => d.dateStr === selectedDate);
    if (existing) return existing;
    if (!selectedDoctor || !selectedDate) return null;

    try {
      const parsed = new Date(selectedDate);
      if (isNaN(parsed.getTime())) return null;
      const weekday = parsed.toLocaleDateString("en-US", { weekday: "long", timeZone: "UTC" });
      const displayDate = parsed.toLocaleDateString("en-US", { month: "short", day: "numeric", timeZone: "UTC" });
      const displayDay = parsed.toLocaleDateString("en-US", { weekday: "short", timeZone: "UTC" });

      const clinicSchedule = {
        openTime: clinicSettings.openTime,
        closeTime: clinicSettings.closeTime,
        operatingDays: clinicSettings.operatingDays,
      };
      if (!isDoctorOnDutyOnDay(selectedDoctor, weekday, clinicSchedule)) {
        return {
          dateStr: selectedDate,
          displayDay,
          displayDate,
          weekday,
          isAvailable: false,
          reason: "Off Duty",
          availableCount: 0,
          slots: [],
        };
      }

      const manilaNow = getManilaNowParts();
      const isToday = selectedDate === manilaNow.dateKey;
      const docSchedule =
        selectedDoctor.weekly_schedule ||
        parseDoctorSchedule(
          selectedDoctor.duty_schedule,
          selectedDoctor.duty_days,
          selectedDoctor.duty_start_time || clinicSettings.openTime,
          selectedDoctor.duty_end_time || clinicSettings.closeTime
        );

      const clinicDefaults = {
        defaultSlotIntervalMinutes: clinicSettings.slotIntervalMinutes || 30,
        openTime: clinicSettings.openTime,
        closeTime: clinicSettings.closeTime,
        operatingDays: clinicSettings.operatingDays,
      };

      const bookingsForDate = existingBookings.filter((b) => {
        if (!b.date) return false;
        return getManilaCalendarDate(b.date) === selectedDate;
      });

      const dayGroups = generateDaySlotsForDoctor({
        doctorSchedule: docSchedule,
        dayOfWeek: weekday,
        doctorId: selectedDoctor.doctor_id,
        clinicDefaults,
        existingAppointments: bookingsForDate,
        isToday,
        currentMinutesNow: manilaNow.totalMinutes,
      });

      const daySlots = dayGroups.flatMap((g) => g.slots);
      const availableSlots = daySlots.filter((s) => s.isAvailable);

      return {
        dateStr: selectedDate,
        displayDay,
        displayDate,
        weekday,
        isAvailable: availableSlots.length > 0,
        reason: availableSlots.length === 0 ? "Fully Booked" : undefined,
        availableCount: availableSlots.length,
        slots: daySlots,
      };
    } catch {
      return null;
    }
  }, [availableUpcomingDates, selectedDate, selectedDoctor, clinicSettings, existingBookings]);

  const availableTimeSlots = useMemo<ConsultationSlot[]>(() => {
    return selectedDateRecord?.slots || [];
  }, [selectedDateRecord]);

  // Detect if currently selectedTime was just occupied by another patient
  useEffect(() => {
    if (!selectedTime || availableTimeSlots.length === 0) return;
    const currentSlot = availableTimeSlots.find((s) => s.slotTime === selectedTime);
    if (currentSlot && !currentSlot.isAvailable) {
      setSelectedTime("");
      setSlotConflictWarning(null);
    }
  }, [availableTimeSlots, selectedTime]);

  // Auto-select first available time slot if none selected and no active conflict warning
  useEffect(() => {
    if (slotConflictWarning) return;
    if (availableTimeSlots.length > 0) {
      const currentValid = availableTimeSlots.some((s) => s.slotTime === selectedTime && s.isAvailable);
      if (!currentValid && !selectedTime) {
        const firstAvail = availableTimeSlots.find((s) => s.isAvailable);
        if (firstAvail) {
          setSelectedTime(firstAvail.slotTime);
        }
      }
    } else {
      setSelectedTime("");
    }
  }, [availableTimeSlots, selectedTime, slotConflictWarning]);

  // Submission handler
  const handleConfirmAssign = async () => {
    if (!appointment || !selectedDoctor) return;
    if (isExpired) {
      setErrorMsg("The 24-hour doctor re-selection window has expired. The clinic will automatically assign an available doctor.");
      return;
    }
    if (!selectedDate || !selectedTime) {
      setErrorMsg("Please select an available consultation date and time slot.");
      return;
    }

    setSubmitting(true);
    setErrorMsg(null);

    try {
      const targetClinicId = propClinicId ? String(propClinicId) : (appointment?.clinicId ? String(appointment.clinicId) : null);

      // Pre-confirmation double-booking guard: verify slot is still available authoritatively in real-time
      if (targetClinicId && selectedDoctor) {
        try {
          const checkStartedAt = Date.now();
          const authoritativeSlots = await fetchAuthoritativeOccupiedSlots({
            clinicId: targetClinicId,
            date: selectedDate,
            doctorId: selectedDoctor.doctor_id,
          });

          const currentApptId = propAppointmentId || appointment?.id;
          const otherAuthoritativeSlots = authoritativeSlots.filter(
            (s) => !s.appointment_id || String(s.appointment_id) !== String(currentApptId)
          );
          const isDoubleBooked = otherAuthoritativeSlots.some((s) => {
            const sDate = getManilaCalendarDate(s.date);
            const sTime = (s.time || s.batch_time || "").slice(0, 5);
            return sDate === selectedDate && sTime === selectedTime && doctorScopesOverlap(s.assigned_doctor_id, selectedDoctor.doctor_id);
          });

          if (isDoubleBooked) {
            availabilityTrackerRef.current.setView(selectedDate, selectedDoctor.doctor_id, String(targetClinicId));
            const nextVisible = availabilityTrackerRef.current.applyAuthoritative(
              otherAuthoritativeSlots,
              checkStartedAt,
              { forDate: selectedDate, scopeKey: String(targetClinicId) }
            );
            setExistingBookings((prev) => {
              const otherDates = prev.filter((b) => getManilaCalendarDate(b.date) !== selectedDate);
              return [...otherDates, ...nextVisible];
            });
            setSelectedTime("");
            setErrorMsg("This consultation slot was just reserved or booked by another patient. Please select another available schedule.");
            setBookingsRefreshKey((prev) => prev + 1);
            setSubmitting(false);
            return;
          }
        } catch (chkErr) {
          console.warn("[SelectAlternateDoctorModal] Pre-confirmation slot check warning:", chkErr);
        }
      }

      const scheduledDateTimeIso = `${selectedDate}T${selectedTime}:00`;
      const currentQa = appointment.questionnaireAnswers;
      const baseQa: Record<string, any> =
        currentQa && typeof currentQa === "object" && !Array.isArray(currentQa)
          ? { ...currentQa }
          : {};

      const historyEntry = {
        action: "alternate_doctor_selected",
        actor: "patient",
        timestamp: new Date().toISOString(),
        details: "Patient selected alternate doctor without additional charge.",
        previousDoctorId: previousDoctor?.id || appointment.assignedDoctorId,
        newDoctorId: selectedDoctor.doctor_id,
        newDoctorName: selectedDoctor.doctor_name,
        date: selectedDate,
        time: selectedTime,
      };

      const nextQa = {
        ...baseQa,
        reassigned_at: new Date().toISOString(),
        reassigned_by: "patient",
        previous_doctor_id: previousDoctor?.id || appointment.assignedDoctorId,
        is_paid: true,
        reselection_status: "reselected",
        reselection_required: false,
        doctor_declined: false,
        workflow_status: "pending_doctor_review",
        appointment_history: [
          ...(Array.isArray(baseQa.appointment_history) ? baseQa.appointment_history : []),
          historyEntry,
        ],
      };

      const updatePayload: Record<string, any> = {
        assigned_doctor_id: selectedDoctor.doctor_id,
        status: "pending",
        doctor_status: "pending-review",
        schedule_sent_to_doctor: true,
        date: scheduledDateTimeIso,
        time: `${selectedTime}:00`,
        batch_time: selectedTime,
        clinic_note: `Reassigned to Dr. ${selectedDoctor.doctor_name} by patient at no additional charge.`,
        doctor_note: null,
        doctor_reviewed_at: null,
        questionnaire_answers: nextQa,
      };

      // 1. Update public.patient_appointment
      let { error: updateError } = await supabase
        .from("patient_appointment")
        .update(updatePayload)
        .eq("appointment_id", appointment.id);

      if (updateError && classifyHoldFailure(updateError.code, updateError.message) !== "slot_conflict") {
        const fallbackRes = await supabase
          .from("patient_appointment")
          .update({
            assigned_doctor_id: selectedDoctor.doctor_id,
            status: "pending",
            doctor_status: "pending-review",
            date: scheduledDateTimeIso,
            clinic_note: updatePayload.clinic_note,
            doctor_note: null,
            doctor_reviewed_at: null,
            questionnaire_answers: nextQa,
          })
          .eq("appointment_id", appointment.id);
        updateError = fallbackRes.error;
      }

      if (updateError) {
        if (classifyHoldFailure(updateError.code, updateError.message) === "slot_conflict") {
          availabilityTrackerRef.current.applyEvent({
            date: selectedDate,
            slotTime: selectedTime,
            doctorId: selectedDoctor.doctor_id,
            changeType: "hold_acquired",
          });
          const visibleForSelectedDate = availabilityTrackerRef.current.visible();
          setExistingBookings((prev) => {
            const otherDates = prev.filter((b) => getManilaCalendarDate(b.date) !== selectedDate);
            return [...otherDates, ...visibleForSelectedDate];
          });
          setSelectedTime("");
          setBookingsRefreshKey((prev) => prev + 1);
          throw new Error("This consultation slot was just reserved or booked by another patient. Please select another available schedule.");
        }
        throw new Error(updateError.message || "Failed to update appointment record.");
      }

      // Immediately record re-selection resolution in localStorage and mark rejection notifications as read/resolved
      try {
        const rawReselected = localStorage.getItem("dermai_reselected_appointments");
        const reselectedMap = rawReselected ? JSON.parse(rawReselected) : {};
        reselectedMap[String(appointment.id)] = {
          appointmentId: String(appointment.id),
          newDoctorId: selectedDoctor.doctor_id,
          newDoctorName: selectedDoctor.doctor_name,
          date: selectedDate,
          time: selectedTime,
          status: "pending_doctor_review",
          resolvedAt: new Date().toISOString(),
        };
        localStorage.setItem("dermai_reselected_appointments", JSON.stringify(reselectedMap));
      } catch { }

      // Suppress / mark associated 'Re-selection Required' / 'appointment-rejected' notifications as resolved/read in Supabase & local cache
      try {
        const { data: sessionData } = await supabase.auth.getSession();
        const effectivePatientUserId = appointment.userId || sessionData?.session?.user?.id;
        if (effectivePatientUserId) {
          try {
            const readKey = `dermai_read_notifs_${effectivePatientUserId}`;
            const existingRead: string[] = JSON.parse(localStorage.getItem(readKey) || "[]");
            const syntheticRejId = `appt-rejected-${appointment.id}`;
            if (!existingRead.includes(syntheticRejId)) {
              existingRead.push(syntheticRejId);
            }
            if (appointment.doctorReviewedAt) {
              const stamp = new Date(appointment.doctorReviewedAt).getTime();
              const stampId = `appt-rejected-${appointment.id}-${stamp}`;
              if (!existingRead.includes(stampId)) {
                existingRead.push(stampId);
              }
            }
            localStorage.setItem(readKey, JSON.stringify(existingRead));
          } catch { }

          await supabase
            .from("user_notification")
            .update({ is_read: true })
            .eq("user_id", effectivePatientUserId)
            .or("type.in.(appointment-rejected,appointment_rejected,reselection_required,doctor-declined),subtype.in.(doctor-declined,doctor_declined,rejected,declined,schedule-conflict,reselection_required)");
        }
      } catch (suppressErr) {
        console.warn("[SelectAlternateDoctorModal] Notification suppression warning:", suppressErr);
      }

      if (targetClinicId) {
        broadcastSlotChange(targetClinicId, {
          date: selectedDate,
          doctorId: selectedDoctor.doctor_id,
          slotTime: selectedTime,
          type: "payment_completed",
        });
      }

      // 2. Deliver to Doctor Portal: Dispatch authorized notification passing explicit recipientDoctorId (validated & resolved server-side)
      if (selectedDoctor.doctor_id) {
        try {
          await sendAuthorizedNotification({
            recipientDoctorId: selectedDoctor.doctor_id,
            type: "appointment-delegated",
            subtype: "new-consultation",
            title: "New consultation request assigned for your review",
            body: `New consultation request assigned for your review from patient ${appointment.patientName || "Patient"}.`,
            metadata: {
              appointment_id: appointment.id,
              appointmentId: appointment.id,
              clinic_id: targetClinicId || appointment.clinicId || null,
              new_doctor_id: selectedDoctor.doctor_id,
              new_doctor_name: selectedDoctor.doctor_name,
              idempotency_key: `alt_doc_delegated_${appointment.id}_${selectedDoctor.doctor_id}`,
            },
          });
        } catch (notifErr) {
          console.warn("[SelectAlternateDoctorModal] Doctor notification dispatch warning:", notifErr);
        }
      }

      // 3. Deliver to Clinic Portal: Send notification to clinic owner under bookings_and_reselections
      const clinicOwnerUserId = clinicData?.owner_user_id;
      if (clinicOwnerUserId) {
        // Resolve patient details & avatar from user table for display in the clinic notification
        let patientAvatarUrl: string | null = null;
        let patientFirstName: string | null = null;
        let patientLastName: string | null = null;
        const patientUserId = appointment.userId || null;
        if (patientUserId) {
          try {
            const { data: patientProfile } = await supabase
              .from("user")
              .select("avatar_url, full_name")
              .eq("user_id", patientUserId)
              .maybeSingle();
            if (patientProfile) {
              if (patientProfile.avatar_url) patientAvatarUrl = patientProfile.avatar_url;
              if (patientProfile.full_name) {
                const parts = patientProfile.full_name.trim().split(/\s+/);
                patientFirstName = parts[0] || null;
                patientLastName = parts.slice(1).join(" ") || null;
              }
            }
          } catch { }
        }
        const cleanPatientName = (patientFirstName && patientLastName)
          ? `${patientFirstName} ${patientLastName}`
          : (appointment.patientName || "Patient").replace(/^patient\s+/i, "").trim() || "Patient";
        try {
          await sendAuthorizedNotification({
            userId: clinicOwnerUserId,
            type: "bookings_and_reselections",
            subtype: "alternate_doctor_selected",
            title: "Alternate Doctor Selected",
            body: `Patient ${cleanPatientName} has selected Dr. ${selectedDoctor.doctor_name.replace(/^dr\.\s*/i, "")} as their alternate doctor.`,
            metadata: {
              category: "bookings_and_reselections",
              type: "bookings_and_reselections",
              subtype: "alternate_doctor_selected",
              clinic_id: appointment.clinicId || null,
              patient_id: patientUserId || null,
              patient_name: cleanPatientName,
              patient_first_name: patientFirstName,
              patient_last_name: patientLastName,
              patient_avatar: patientAvatarUrl,
              appointment_id: appointment.id,
              new_doctor_name: selectedDoctor.doctor_name,
              new_doctor_id: selectedDoctor.doctor_id,
              idempotency_key: `alt_doc_clinic_${appointment.id}_${selectedDoctor.doctor_id}_${clinicOwnerUserId}`,
            },
          });
        } catch (clinicNotifErr) {
          console.warn("[SelectAlternateDoctorModal] Clinic notification dispatch warning:", clinicNotifErr);
        }
      }

      // 4. Record Audit Log via logAuditEvent
      try {
        await logAuditEvent({
          userId: appointment.userId,
          role: "patient",
          category: "appointment",
          action: "Alternate Doctor Selected",
          target: `Appointment #${appointment.id.slice(0, 8)}`,
          details: `Patient re-assigned appointment to Dr. ${selectedDoctor.doctor_name} without additional charge.`,
          performerName: appointment.patientName || "Patient",
          metadata: {
            appointmentId: appointment.id,
            clinicId: appointment.clinicId,
            clinicName: appointment.clinicName,
            previousDoctorId: previousDoctor?.id,
            newDoctorId: selectedDoctor.doctor_id,
            newDoctorName: selectedDoctor.doctor_name,
            newDate: selectedDate,
            newTime: selectedTime,
          },
        });
      } catch (auditErr) {
        console.warn("[SelectAlternateDoctorModal] Audit log warning:", auditErr);
      }

      // 5. Synchronize localStorage cache for instant cross-portal reactivity
      try {
        const rawLocal = localStorage.getItem("dermai_clinic_appointments");
        if (rawLocal) {
          const parsed = JSON.parse(rawLocal);
          if (Array.isArray(parsed)) {
            const nextLocal = parsed.map((a: any) =>
              a.id === appointment.id || a.appointment_id === appointment.id
                ? {
                  ...a,
                  status: "pending",
                  doctorStatus: "pending-review",
                  assignedDoctorId: selectedDoctor.doctor_id,
                  assignedDoctorName: selectedDoctor.doctor_name,
                  doctor: `Dr. ${selectedDoctor.doctor_name.replace(/^dr\.\s*/i, "")}`,
                  doctorNote: null,
                  doctorReviewedAt: null,
                  clinicNote: `Reassigned to Dr. ${selectedDoctor.doctor_name} by patient at no additional charge.`,
                  date: selectedDate,
                  time: formatTime12h(selectedTime),
                  batchTime: selectedTime,
                  questionnaireAnswers: nextQa,
                  appointmentHistory: nextQa.appointment_history,
                }
                : a
            );
            localStorage.setItem("dermai_clinic_appointments", JSON.stringify(nextLocal));
          }
        }
      } catch { }

      // Immediately close modal before triggering parent refresh and cross-portal events
      onClose();
      if (onSuccess) {
        onSuccess(selectedDoctor.doctor_name);
      }

      // Dispatch cross-portal update events
      window.dispatchEvent(new CustomEvent("dermai_appointments_updated"));
      window.dispatchEvent(new CustomEvent("dermai_notifications_updated"));
      window.dispatchEvent(new Event("storage"));
    } catch (err: any) {
      console.error("[SelectAlternateDoctorModal] Confirmation error:", err);
      setErrorMsg(err?.message || "Failed to confirm alternate doctor. Please try again.");
    } finally {
      setSubmitting(false);
    }
  };

  const handleHandOverToClinic = async () => {
    if (!appointment) return;
    setSubmitting(true);
    setErrorMsg(null);

    try {
      const currentQa = appointment.questionnaireAnswers;
      const baseQa: Record<string, any> =
        currentQa && typeof currentQa === "object" && !Array.isArray(currentQa)
          ? { ...currentQa }
          : {};

      const historyEntry = {
        action: "patient_requested_clinic_reassign",
        actor: "patient",
        timestamp: new Date().toISOString(),
        details: "Patient requested clinic to manually assign an available doctor, waiving the remaining 24-hour self-selection window.",
        previousDoctorId: previousDoctor?.id || appointment.assignedDoctorId,
      };

      const nextQa = {
        ...baseQa,
        patient_requested_clinic_reassign: true,
        patient_privilege_waived: true,
        privilege_waived_at: new Date().toISOString(),
        appointment_history: [
          ...(Array.isArray(baseQa.appointment_history) ? baseQa.appointment_history : []),
          historyEntry,
        ],
      };

      const updatePayload: Record<string, any> = {
        status: "pending",
        doctor_status: "pending-review",
        clinic_note: "Patient requested clinic to assign an available specialist (waived 24-hour self-selection window).",
        questionnaire_answers: nextQa,
      };

      // 1. Update public.patient_appointment
      const { error: updateError } = await supabase
        .from("patient_appointment")
        .update(updatePayload)
        .eq("appointment_id", appointment.id);

      if (updateError) {
        throw new Error(updateError.message || "Failed to submit request to clinic.");
      }

      // 2. Notify clinic owner via authorized notification RPC
      const clinicOwnerUserId = clinicData?.owner_user_id;
      if (clinicOwnerUserId) {
        try {
          await sendAuthorizedNotification({
            userId: clinicOwnerUserId,
            type: "appointment",
            subtype: "clinic_assignment_requested",
            title: "Doctor Assignment Requested by Patient",
            body: `Patient ${appointment.patientName || "Patient"} requested the clinic to assign an alternate doctor for appointment #${appointment.id.slice(0, 8)}.`,
            metadata: {
              appointment_id: appointment.id,
              appointmentId: appointment.id,
              clinic_id: appointment.clinicId || clinicData?.clinic_id || null,
              patient_id: appointment.userId || null,
              patient_name: appointment.patientName || "Patient",
              category: "appointment",
              type: "appointment",
              subtype: "clinic_assignment_requested",
              idempotency_key: `clinic_assign_req_${appointment.id}_${clinicOwnerUserId}`,
            },
          });
        } catch (clinicNotifErr) {
          console.warn("[SelectAlternateDoctorModal] Clinic notification dispatch warning:", clinicNotifErr);
        }
      }

      // 3. Log Audit
      try {
        await logAuditEvent({
          userId: appointment.userId,
          role: "patient",
          category: "appointment",
          action: "Patient Handed Over Assignment to Clinic",
          target: `Appointment #${appointment.id.slice(0, 8)}`,
          details: "Patient requested clinic to assign a doctor and waived the remaining 24-hour privilege window.",
          performerName: appointment.patientName || "Patient",
          metadata: {
            appointmentId: appointment.id,
            clinicId: appointment.clinicId,
            clinicName: appointment.clinicName,
          },
        });
      } catch (auditErr) {
        console.warn("[SelectAlternateDoctorModal] Audit log warning:", auditErr);
      }

      // 4. Update localStorage
      try {
        const rawLocal = localStorage.getItem("dermai_clinic_appointments");
        if (rawLocal) {
          const parsed = JSON.parse(rawLocal);
          if (Array.isArray(parsed)) {
            const nextLocal = parsed.map((a: any) =>
              a.id === appointment.id || a.appointment_id === appointment.id
                ? {
                  ...a,
                  status: "pending",
                  doctorStatus: "pending-review",
                  clinicNote: updatePayload.clinic_note,
                  questionnaireAnswers: nextQa,
                  appointmentHistory: nextQa.appointment_history,
                }
                : a
            );
            localStorage.setItem("dermai_clinic_appointments", JSON.stringify(nextLocal));
          }
        }
      } catch { }

      window.dispatchEvent(new CustomEvent("dermai_appointments_updated"));
      window.dispatchEvent(new CustomEvent("dermai_notifications_updated"));
      window.dispatchEvent(new Event("storage"));

      if (onSuccess) {
        onSuccess("Clinic Assignment Requested");
      }
      onClose();
    } catch (err: any) {
      console.error("[SelectAlternateDoctorModal] Handover error:", err);
      setErrorMsg(err?.message || "Failed to submit request. Please try again.");
    } finally {
      setSubmitting(false);
    }
  };

  if (!isOpen || !appointment) return null;

  const paidAmountFormatted = (() => {
    const rawAmt = paymentAmount ?? appointment.paymentAmount ?? clinicData?.consultation_fee;
    if (rawAmt !== undefined && rawAmt !== null && !isNaN(Number(rawAmt)) && Number(rawAmt) > 0) {
      return `₱${Number(rawAmt).toLocaleString("en-PH", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
    }
    return "Paid upfront";
  })();

  const previousDoctorDisplayName = previousDoctor?.name
    ? previousDoctor.name.toLowerCase().startsWith("dr.")
      ? previousDoctor.name
      : `Dr. ${previousDoctor.name}`
    : appointment.doctor
      ? appointment.doctor.toLowerCase().startsWith("dr.")
        ? appointment.doctor
        : `Dr. ${appointment.doctor}`
      : "Your assigned doctor";

  return createPortal(
    <div
      className="fixed inset-0 z-[9999] flex items-end sm:items-center justify-center p-0 sm:p-6 bg-gray-950/50 overflow-y-auto"
      onClick={(e) => {
        if (e.target === e.currentTarget && !submitting) onClose();
      }}
    >
      <div className="relative z-[10000] bg-white rounded-t-2xl sm:rounded-2xl max-w-2xl w-full shadow-xl border border-gray-200 overflow-hidden sm:my-auto max-h-[94vh] sm:max-h-[90vh] flex flex-col">
        {/* Modal Header */}
        <div className="px-5 sm:px-6 py-3.5 sm:py-4 bg-white border-b border-gray-200 flex items-start justify-between gap-3 shrink-0">
          <div className="min-w-0">
            <p className="text-[10px] font-bold tracking-widest text-magenta-700 uppercase">Doctor re-selection</p>
            <h2 className="mt-0.5 text-lg sm:text-xl font-display font-semibold tracking-tight text-gray-900">
              Select alternate doctor
            </h2>
            <p className="text-xs text-gray-500 mt-0.5 leading-normal">
              Choose an available dermatologist from this clinic for your pre-paid consultation review.
            </p>
          </div>

          <div className="flex items-center gap-2 shrink-0">
            {/* Countdown */}
            <div className="flex items-center gap-2 rounded-lg border border-red-200 bg-red-50 px-2.5 py-1">
              <Clock className="w-3.5 h-3.5 text-red-600 shrink-0" />
              {isExpired ? (
                <p className="text-xs font-medium text-red-700">Window expired</p>
              ) : (
                <div className="leading-tight">
                  <p className="text-[9px] uppercase tracking-wide text-red-600 font-semibold">Time left</p>
                  <p className="text-xs font-bold text-red-900 tabular-nums">
                    {hoursRemaining}h {minutesRemaining}m
                  </p>
                </div>
              )}
            </div>

            <button
              type="button"
              onClick={onClose}
              disabled={submitting}
              className="p-1.5 rounded-lg text-gray-400 hover:text-gray-700 hover:bg-gray-100 transition cursor-pointer disabled:opacity-50"
              aria-label="Close modal"
            >
              <X className="w-4 h-4" />
            </button>
          </div>
        </div>

        {/* Modal Body (Scrollable) */}
        <div className="px-5 sm:px-6 py-4 sm:py-5 space-y-4 sm:space-y-5 overflow-y-auto grow bg-white">
          {errorMsg && (
            <p role="alert" className="rounded-lg bg-red-50 border border-red-200 px-3.5 py-2.5 text-xs sm:text-sm font-medium text-red-800">
              {errorMsg}
            </p>
          )}

          {/* Original booking */}
          <section className="rounded-xl border border-gray-200 bg-gray-50/50 overflow-hidden">
            <div className="flex items-center justify-between flex-wrap gap-2 px-3.5 py-2 border-b border-gray-200 bg-gray-100/50">
              <h3 className="text-[11px] font-bold uppercase tracking-wider text-gray-500">Your booking</h3>
              <span className="inline-flex items-center gap-1.5 px-2 py-0.5 rounded-md text-[11px] font-medium bg-white border border-gray-200 text-gray-800 shadow-2xs">
                <span className="w-1.5 h-1.5 rounded-full bg-emerald-500" />
                {paidAmountFormatted.startsWith("₱") ? `Paid upfront · ${paidAmountFormatted}` : paidAmountFormatted}
              </span>
            </div>

            <div className="px-3.5 py-3 space-y-2.5">
              <dl className="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-2 text-xs">
                <div className="flex items-start gap-2">
                  <MapPin className="w-3.5 h-3.5 text-gray-400 mt-0.5 shrink-0" />
                  <div className="min-w-0">
                    <dt className="text-[10px] uppercase font-semibold text-gray-400">Clinic &amp; location</dt>
                    <dd className="font-semibold text-gray-900 mt-0.5 truncate">{appointment.clinicName}</dd>
                    {clinicData?.address && (
                      <dd className="text-gray-500 text-[11px] leading-tight line-clamp-1 mt-0.5" title={clinicData.address}>
                        {clinicData.address}
                      </dd>
                    )}
                  </div>
                </div>

                <div className="flex items-start gap-2">
                  <Stethoscope className="w-3.5 h-3.5 text-gray-400 mt-0.5 shrink-0" />
                  <div className="min-w-0">
                    <dt className="text-[10px] uppercase font-semibold text-gray-400">Clinical concern / condition</dt>
                    <dd className="font-semibold text-gray-900 mt-0.5 truncate">
                      {aiCondition || appointment.aiConditionName || appointment.doctorDiagnosis || "General Skin Consultation"}
                    </dd>
                  </div>
                </div>
              </dl>

              {/* Previous Doctor Status Box with Authentic Decline Note */}
              <div className="flex items-start gap-2 rounded-lg bg-red-50/80 border border-red-200/90 px-3 py-2 text-xs">
                <Info className="w-3.5 h-3.5 text-red-600 mt-0.5 shrink-0" />
                <div className="min-w-0">
                  <p className="font-semibold text-red-900 text-xs">
                    {previousDoctorDisplayName} couldn't take this booking
                  </p>
                  <p className="text-red-700 text-[11px] leading-tight mt-0.5">
                    {previousDoctor?.note ? `"${previousDoctor.note}"` : "Doctor was unable to accommodate this consultation schedule."}
                  </p>
                </div>
              </div>
            </div>
          </section>

          {/* Step 1: Select Doctor (Compact Dropdown matching reference) */}
          <section>
            <div className="flex items-center justify-between gap-4 mb-2">
              <div className="flex items-center gap-2">
                <span className="w-5 h-5 rounded-full bg-gray-900 text-white text-[11px] font-bold flex items-center justify-center shrink-0">
                  1
                </span>
                <div>
                  <h3 className="text-xs sm:text-sm font-bold text-gray-900">Select doctor</h3>
                  <p className="text-[11px] text-gray-500">
                    Select a certified specialist from this clinic to handle your consultation.
                  </p>
                </div>
              </div>
              <span className="inline-flex items-center gap-1.5 text-[11px] font-bold text-emerald-700 bg-emerald-50 border border-emerald-200 px-2.5 py-0.5 rounded-full shrink-0 shadow-2xs">
                <span className="w-1.5 h-1.5 rounded-full bg-emerald-500" />
                {availableDoctors.length} available
              </span>
            </div>

            {loading ? (
              <div className="p-6 text-center border border-gray-200 rounded-xl">
                <Loader2 className="w-5 h-5 text-magenta-600 animate-spin mx-auto mb-1.5" />
                <p className="text-xs text-gray-600">Loading clinic specialists...</p>
              </div>
            ) : availableDoctors.length === 0 ? (
              <div className="p-5 text-center border border-dashed border-gray-300 rounded-xl bg-gray-50/50 space-y-3">
                <div>
                  <p className="text-xs sm:text-sm font-semibold text-gray-900">No alternate doctors currently available</p>
                  <p className="text-[11px] text-gray-600 mt-1 max-w-md mx-auto leading-relaxed">
                    This clinic currently has no other available specialists for this schedule. You can transfer the assignment privilege to the clinic now so their staff can arrange a doctor or contact you without waiting for the 24-hour timer to expire.
                  </p>
                </div>
                <button
                  type="button"
                  onClick={handleHandOverToClinic}
                  disabled={submitting}
                  className="inline-flex items-center justify-center gap-2 px-4 py-2 rounded-xl bg-magenta-600 hover:bg-magenta-700 text-white text-xs font-semibold shadow-xs transition-colors cursor-pointer disabled:opacity-50"
                >
                  {submitting ? (
                    <>
                      <Loader2 className="w-3.5 h-3.5 animate-spin" />
                      <span>Requesting clinic...</span>
                    </>
                  ) : (
                    <>
                      <Building2 className="w-3.5 h-3.5" />
                      <span>Let Clinic Reassign / Contact Me</span>
                    </>
                  )}
                </button>
              </div>
            ) : (
              <div ref={doctorDropdownRef} className="relative w-full">
                {/* Compact Dropdown Trigger Button */}
                <button
                  type="button"
                  disabled={availableDoctors.length === 0}
                  onClick={() => setIsDoctorDropdownOpen((prev) => !prev)}
                  className={`w-full flex items-center justify-between p-2.5 sm:p-3 rounded-xl sm:rounded-2xl border bg-white transition-all text-left group ${
                    isDoctorDropdownOpen
                      ? "border-[#801336] ring-2 ring-[#801336]/10 shadow-xs"
                      : availableDoctors.length > 0
                        ? "border-pink-200/90 hover:border-pink-300 hover:bg-pink-50/20 cursor-pointer shadow-2xs"
                        : "border-pink-200/80 shadow-2xs cursor-default"
                  }`}
                >
                  {selectedDoctor ? (
                    <div className="flex items-center gap-2.5 sm:gap-3 min-w-0 flex-1">
                      <div className="w-10 h-10 sm:w-11 sm:h-11 rounded-full border-2 border-pink-300 p-0.5 shrink-0 flex items-center justify-center bg-white shadow-2xs">
                        <DoctorAvatar
                          doctorId={selectedDoctor.doctor_id}
                          userId={selectedDoctor.user_id || undefined}
                          doctor={selectedDoctor}
                          name={selectedDoctor.doctor_name}
                          className="w-full h-full rounded-full object-cover"
                        />
                      </div>
                      <div className="min-w-0 flex-1">
                        <span className="font-bold text-gray-900 text-xs sm:text-sm block truncate">
                          Dr. {selectedDoctor.doctor_name.replace(/^dr\.\s*/i, "")}
                        </span>
                        <p className="text-[11px] text-magenta-700 font-medium truncate mt-0.5">
                          {selectedDoctorSpecializations.join(", ")}
                        </p>
                      </div>
                    </div>
                  ) : (
                    <div className="flex items-center gap-2.5 sm:gap-3 min-w-0 flex-1 py-0.5">
                      <div className="w-10 h-10 sm:w-11 sm:h-11 rounded-full border-2 border-dashed border-pink-300 p-0.5 shrink-0 flex items-center justify-center bg-pink-50/50 text-[#801336]">
                        <Stethoscope className="w-5 h-5" />
                      </div>
                      <div className="min-w-0 flex-1">
                        <span className="font-bold text-gray-900 text-xs sm:text-sm block truncate">
                          Select an attending doctor
                        </span>
                        <p className="text-[11px] text-gray-500 mt-0.5 truncate">
                          {availableDoctors.length > 0
                            ? `${availableDoctors.length} ${availableDoctors.length === 1 ? "doctor" : "doctors"} available · Click to choose`
                            : "Click to choose an attending specialist"}
                        </p>
                      </div>
                    </div>
                  )}

                  {availableDoctors.length > 0 && (
                    <ChevronDown
                      className={`w-4 h-4 text-gray-400 shrink-0 ml-2.5 transition-transform duration-200 ${
                        isDoctorDropdownOpen ? "rotate-180 text-[#801336]" : "group-hover:text-gray-600"
                      }`}
                    />
                  )}
                </button>

                {/* Dropdown Popover */}
                {isDoctorDropdownOpen && availableDoctors.length > 0 && (
                  <div className="absolute left-0 right-0 top-full mt-1.5 max-h-60 overflow-y-auto rounded-xl sm:rounded-2xl border border-gray-100 bg-white shadow-2xl z-50 p-1.5 divide-y divide-gray-50 animate-in fade-in slide-in-from-top-1 duration-150">
                    {availableDoctors.map((doc) => {
                      const isSelected = selectedDoctorId === doc.doctor_id;
                      const specsText = getDoctorSpecializationsList(doc).join(", ");

                      return (
                        <button
                          key={doc.doctor_id}
                          type="button"
                          onClick={() => {
                            setSelectedDoctorId(doc.doctor_id);
                            setSelectedTime("");
                            setSlotConflictWarning(null);
                            setIsDoctorDropdownOpen(false);
                          }}
                          className={`w-full flex items-center justify-between p-2 sm:p-2.5 rounded-xl transition-all text-left cursor-pointer ${
                            isSelected
                              ? "bg-magenta-50/80 text-magenta-900 font-semibold"
                              : "hover:bg-gray-50 text-gray-800"
                          }`}
                        >
                          <div className="flex items-center gap-2.5 min-w-0 flex-1">
                            <DoctorAvatar
                              doctorId={doc.doctor_id}
                              userId={doc.user_id || undefined}
                              doctor={doc}
                              name={doc.doctor_name}
                              className="w-8 h-8 sm:w-9 sm:h-9 rounded-full border border-pink-200 shrink-0 object-cover"
                            />
                            <div className="min-w-0 flex-1">
                              <p className="text-xs sm:text-sm font-bold text-gray-900 truncate">
                                Dr. {doc.doctor_name.replace(/^dr\.\s*/i, "")}
                              </p>
                              <p className="text-[10px] sm:text-[11px] text-magenta-700 font-medium truncate mt-0.5">
                                {specsText}
                              </p>
                            </div>
                          </div>

                          <div className="w-5 flex items-center justify-end shrink-0 ml-2">
                            {isSelected && (
                              <Check className="w-4 h-4 text-magenta-600 stroke-[3]" />
                            )}
                          </div>
                        </button>
                      );
                    })}
                  </div>
                )}
              </div>
            )}
          </section>

          {/* Step 2: Slot Picker (Standard 7-Column Calendar Grid & Time Slots) */}
          <section>
            <div className="flex items-center gap-2.5 mb-2.5">
              <span className={`w-5 h-5 rounded-full text-[11px] font-bold flex items-center justify-center shrink-0 ${
                selectedDoctor ? "bg-gray-900 text-white" : "bg-gray-200 text-gray-600"
              }`}>
                2
              </span>
              <div>
                <h3 className={`text-xs sm:text-sm font-bold ${selectedDoctor ? "text-gray-900" : "text-gray-600"}`}>
                  {selectedDoctor ? `Pick a schedule with Dr. ${selectedDoctor.doctor_name.replace(/^dr\.\s*/i, "")}` : "Pick a schedule"}
                </h3>
                <p className="text-[11px] text-gray-500">
                  {selectedDoctor
                    ? "Available days and hours follow this doctor's weekly duty schedule."
                    : "Available days and hours will appear once an attending doctor is selected."}
                </p>
              </div>
            </div>

            {selectedDoctor ? (

              <div className="bg-white rounded-2xl sm:rounded-3xl border border-gray-200/90 p-3.5 sm:p-4.5 shadow-xs space-y-4">
                {/* Minimal Landscape Calendar Card (Compact for modal) */}
                <div className="space-y-2.5 sm:space-y-3">

                  {/* Month Title & Prev/Next Navigation */}
                  <div className="flex items-center justify-between gap-3 pb-2.5 border-b border-gray-100">
                    <div>
                      <h3 className="text-sm sm:text-base font-bold text-gray-900 flex items-center gap-2">
                        <Calendar className="w-4 h-4 text-magenta-600" />
                        <span>{calendarMonth.toLocaleDateString("en-US", { month: "long", year: "numeric" })}</span>
                      </h3>
                      <p className="text-[11px] sm:text-xs text-gray-500 mt-0.5">
                        Selected: <strong className="text-magenta-700 font-bold">{formattedPreviewDate}</strong>
                      </p>
                    </div>

                    <div className="flex items-center gap-1.5">
                      <button
                        type="button"
                        onClick={() => {
                          const prev = new Date(calendarMonth.getFullYear(), calendarMonth.getMonth() - 1, 1);
                          const now = new Date();
                          if (prev.getFullYear() > now.getFullYear() || (prev.getFullYear() === now.getFullYear() && prev.getMonth() >= now.getMonth())) {
                            setCalendarMonth(prev);
                          }
                        }}
                        className="px-2 py-1 sm:px-2.5 sm:py-1.5 rounded-lg sm:rounded-xl border border-gray-200 bg-white hover:bg-gray-50 text-gray-700 text-xs font-semibold flex items-center gap-1 transition-colors cursor-pointer"
                        title="Previous month"
                      >
                        <ChevronLeft className="w-3.5 h-3.5" />
                        <span>Prev</span>
                      </button>
                      <button
                        type="button"
                        onClick={() => {
                          const next = new Date(calendarMonth.getFullYear(), calendarMonth.getMonth() + 1, 1);
                          setCalendarMonth(next);
                        }}
                        className="px-2 py-1 sm:px-2.5 sm:py-1.5 rounded-lg sm:rounded-xl border border-gray-200 bg-white hover:bg-gray-50 text-gray-700 text-xs font-semibold flex items-center gap-1 transition-colors cursor-pointer"
                        title="Next month"
                      >
                        <span>Next</span>
                        <ChevronRight className="w-3.5 h-3.5" />
                      </button>
                    </div>
                  </div>

                  {/* Weekday Headers */}
                  <div className="grid grid-cols-7 text-center">
                    {["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].map((d) => (
                      <span
                        key={d}
                        className="text-[10px] sm:text-[11px] font-bold py-0.5 uppercase tracking-wider text-gray-400"
                      >
                        {d}
                      </span>
                    ))}
                  </div>

                  {/* Minimal Landscape Calendar Grid */}
                  <div className="grid grid-cols-7 gap-1 sm:gap-1.5">
                    {calendarGridDays.map((cell, idx) => {
                      const isSelected = selectedDate === cell.dateStr;
                      const isToday = cell.isToday;
                      const isAvailable = !cell.isPast && cell.inCurrentMonth && cell.hasDoctorsOnDuty;
                      const isDisabled = cell.isDisabled || !cell.inCurrentMonth || !isAvailable;

                      return (
                        <button
                          key={idx}
                          type="button"
                          disabled={isDisabled}
                          onClick={() => {
                            if (!isDisabled) {
                              setSelectedDate(cell.dateStr);
                              setSlotConflictWarning(null);
                            }
                          }}
                          className={`min-h-[46px] sm:min-h-[50px] p-1.5 sm:p-2 rounded-xl border text-left transition-all relative flex flex-col justify-between ${isSelected
                            ? "border-2 border-magenta-600 bg-magenta-50/90 ring-2 ring-magenta-500/20 shadow-xs cursor-pointer"
                            : isDisabled
                              ? "border-[#f2e5eb] bg-[#faf4f6] text-[#c4b0b8] cursor-not-allowed select-none"
                              : isToday
                                ? "border-magenta-300 bg-pink-50/40 hover:border-magenta-400 hover:bg-pink-50/60 hover:shadow-2xs cursor-pointer"
                                : "border-pink-200/90 bg-white hover:border-magenta-400 hover:bg-pink-50/20 hover:shadow-2xs cursor-pointer"
                            }`}
                        >
                          {/* Top row: Date Number & Today / Selected indicator */}
                          <div className="flex items-center justify-between w-full">
                            <span
                              className={`text-xs sm:text-[13px] font-bold leading-none ${isSelected
                                ? "text-magenta-900"
                                : isToday && !isDisabled
                                  ? "text-magenta-700"
                                  : isDisabled
                                    ? "text-[#c4b0b8]"
                                    : "text-gray-900"
                                }`}
                            >
                              {cell.dayNum}
                            </span>

                            {isToday && (
                              <span
                                className={`text-[7px] sm:text-[8px] font-bold px-1 sm:px-1.5 py-0.5 rounded-full leading-none ${isDisabled
                                  ? "bg-[#f0e2e8] text-[#aa939d]"
                                  : "bg-magenta-100 text-magenta-700"
                                  }`}
                              >
                                Today
                              </span>
                            )}

                            {isSelected && !isToday && (
                              <span className="w-1.5 h-1.5 rounded-full bg-magenta-600" />
                            )}
                          </div>

                          {/* Empty alignment spacer to keep date numbers aligned at top */}
                          <div className="min-h-[4px] sm:min-h-[6px]" aria-hidden="true" />
                        </button>
                      );
                    })}
                  </div>

                  {/* Minimal Calendar Legend */}
                  <div className="flex items-center justify-between pt-2 border-t border-gray-100 text-[9px] sm:text-[10px] text-gray-500">
                    <div className="flex items-center gap-2.5 sm:gap-3">
                      <span className="flex items-center gap-1.5">
                        <span className="w-3 h-3 rounded-md border border-pink-200/90 bg-white inline-block shadow-2xs" /> Available
                      </span>
                      <span className="flex items-center gap-1.5">
                        <span className="w-3 h-3 rounded-md border border-[#f2e5eb] bg-[#faf4f6] inline-block" /> Not Available
                      </span>
                    </div>
                    <span className="flex items-center gap-1.5 font-semibold text-magenta-700">
                      <span className="w-2.5 h-2.5 rounded-full bg-magenta-600 inline-block ring-1 ring-magenta-200" /> Selected Date
                    </span>
                  </div>
                </div>

                <div className="h-px bg-gray-100" />

                {/* Time slot selection */}
                <div>
                  <div className="flex items-center justify-between gap-2 mb-2.5">
                    <label className="flex items-center gap-1.5 text-xs font-semibold uppercase tracking-wider text-gray-500">
                      <Clock className="w-3.5 h-3.5 text-magenta-600" />
                      Time slot
                    </label>
                    <span className="text-[11px] text-gray-500">
                      {clinicSettings.slotIntervalMinutes}m intervals
                    </span>
                  </div>

                  {slotConflictWarning && (
                    <div className="mb-3.5 p-3 sm:p-3.5 rounded-xl bg-amber-50 border border-amber-300 text-amber-900 text-xs sm:text-[13px] flex items-start gap-2.5 shadow-xs animate-in fade-in slide-in-from-top-1 duration-200">
                      <AlertCircle className="w-4 h-4 text-amber-600 shrink-0 mt-0.5" />
                      <span className="flex-1 font-medium">{slotConflictWarning}</span>
                      <button
                        type="button"
                        onClick={() => setSlotConflictWarning(null)}
                        className="text-amber-700 hover:text-amber-900 font-bold text-xs cursor-pointer"
                      >
                        ✕
                      </button>
                    </div>
                  )}

                  {availableTimeSlots.length === 0 ? (
                    <div className="p-4 rounded-xl border border-dashed border-gray-200 bg-gray-50/60 text-center">
                      <p className="text-xs text-gray-600 font-medium">
                        No consultation slots available for this doctor on the selected date.
                      </p>
                      <p className="text-[11px] text-gray-400 mt-0.5">
                        Please pick another highlighted date from the schedule above.
                      </p>
                    </div>
                  ) : (
                    <div className="grid grid-cols-2 sm:grid-cols-4 gap-2.5 max-h-48 overflow-y-auto pr-1 scrollbar-thin">
                      {availableTimeSlots.map((slot) => {
                        const isTimeSelected = selectedTime === slot.slotTime;
                        const isAvail = slot.isAvailable;
                        const isSlotReserved = Boolean(slot.occupancyType === "reserved" || slot.isReserved);
                        const isSlotBooked = Boolean(slot.occupancyType === "booked" || (slot.isBooked && !slot.isReserved));

                        return (
                          <button
                            key={slot.slotTime}
                            type="button"
                            disabled={!isAvail}
                            onClick={() => {
                              if (isAvail) {
                                setSelectedTime(slot.slotTime);
                                setSlotConflictWarning(null);
                              }
                            }}
                            className={`py-2.5 px-3 rounded-xl border text-left transition-all relative flex items-center justify-between gap-1.5 focus:outline-none focus-visible:ring-2 focus-visible:ring-magenta-500 focus-visible:ring-offset-1 ${isSlotReserved
                              ? "bg-amber-50/85 border-amber-300 text-amber-900 cursor-not-allowed select-none pointer-events-none opacity-85 shadow-none"
                              : isSlotBooked
                                ? "bg-rose-50/60 border-rose-200 text-rose-900 cursor-not-allowed select-none pointer-events-none opacity-75 shadow-none"
                                : !isAvail
                                  ? "bg-slate-50/70 border-gray-200 text-gray-400 cursor-not-allowed select-none pointer-events-none opacity-60 shadow-none"
                                  : isTimeSelected
                                    ? "bg-magenta-600 border-magenta-600 text-white font-bold shadow-xs cursor-pointer"
                                    : "bg-white border-gray-200 text-gray-800 hover:border-magenta-300 hover:bg-magenta-50/30 cursor-pointer shadow-2xs"
                              }`}
                            title={
                              isSlotReserved
                                ? "Temporarily reserved by another patient for checkout"
                                : isSlotBooked
                                  ? "Already booked by another patient"
                                  : !isAvail
                                    ? slot.isPast
                                      ? "Time slot has passed"
                                      : slot.isCapacityFull
                                        ? "Shift capacity full"
                                        : "Unavailable"
                                    : `${slot.timeRange} (Available)`
                            }
                          >
                            <span
                              className={`text-xs font-bold leading-tight tabular-nums ${isSlotReserved
                                ? "text-amber-950/70"
                                : isTimeSelected
                                  ? "text-white"
                                  : !isAvail
                                    ? "text-gray-400"
                                    : "text-gray-900"
                                }`}
                            >
                              {slot.label || formatTime12h(slot.slotTime)}
                            </span>

                            {isSlotReserved ? (
                              <span className="text-[9px] font-bold px-2 py-0.5 rounded-full bg-amber-100 text-amber-800 border border-amber-300 uppercase tracking-wide shrink-0">
                                Reserved
                              </span>
                            ) : isSlotBooked ? (
                              <span className="text-[9px] font-bold px-1.5 py-0.5 rounded-full bg-rose-100 text-rose-700 border border-rose-200 uppercase tracking-wide shrink-0">
                                Booked
                              </span>
                            ) : slot.isPast ? (
                              <span className="text-[9px] font-bold px-1.5 py-0.5 rounded-full bg-gray-100 text-gray-500 border border-gray-200 uppercase tracking-wide shrink-0">
                                Passed
                              </span>
                            ) : slot.isCapacityFull ? (
                              <span className="text-[9px] font-bold px-1.5 py-0.5 rounded-full bg-amber-100 text-amber-700 border border-amber-200 uppercase tracking-wide shrink-0">
                                Full
                              </span>
                            ) : isTimeSelected ? (
                              <span className="w-4 h-4 rounded-full bg-white text-magenta-700 flex items-center justify-center text-[10px] shrink-0 font-black shadow-2xs">
                                ✓
                              </span>
                            ) : (
                              <span className="w-2 h-2 rounded-full bg-emerald-500 shrink-0" title="Available" />
                            )}
                          </button>
                        );
                      })}
                    </div>
                  )}
                </div>
              </div>
            ) : (
              <div className="p-4 sm:p-5 text-center border border-dashed border-gray-200 rounded-xl sm:rounded-2xl bg-gray-50/50 flex flex-col items-center justify-center space-y-1.5 min-h-[130px]">
                <div className="w-8 h-8 rounded-full bg-pink-50 border border-pink-200/80 flex items-center justify-center text-[#801336]">
                  <Stethoscope className="w-4 h-4" />
                </div>
                <p className="text-xs font-bold text-gray-800">
                  Select an attending doctor
                </p>
                <p className="text-gray-500 text-[11px] max-w-xs">
                  Choose an attending doctor from the dropdown above to view available consultation dates and slots.
                </p>
              </div>
            )}
          </section>

        </div>

        {/* Modal Footer / Action Bar */}
        <div className="px-6 py-4 border-t border-gray-200 bg-white flex flex-col-reverse sm:flex-row items-center justify-end gap-3 shrink-0">
          <button
            type="button"
            onClick={onClose}
            disabled={submitting}
            className="w-full sm:w-auto px-5 py-2.5 rounded-lg border border-gray-300 bg-white text-sm font-medium text-gray-800 hover:bg-gray-50 transition cursor-pointer disabled:opacity-50"
          >
            Cancel
          </button>

          <button
            type="button"
            onClick={handleConfirmAssign}
            disabled={submitting || isExpired || !selectedDoctor || !selectedDate || !selectedTime}
            className="w-full sm:w-auto px-6 py-2.5 rounded-lg bg-magenta-600 hover:bg-magenta-700 text-white text-sm font-semibold shadow-sm transition-colors flex items-center justify-center gap-2 cursor-pointer disabled:opacity-50 disabled:cursor-not-allowed"
          >
            {submitting ? (
              <>
                <Loader2 className="w-4 h-4 animate-spin" />
                <span>Confirming & assigning...</span>
              </>
            ) : (
              <span>
                {selectedDoctor
                  ? `Confirm & assign to Dr. ${selectedDoctor.doctor_name.replace(/^dr\.\s*/i, "")}`
                  : "Confirm & assign doctor"}
              </span>
            )}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
}

export default SelectAlternateDoctorModal;
