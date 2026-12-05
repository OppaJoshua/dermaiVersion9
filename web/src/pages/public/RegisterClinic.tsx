import { useState, useRef, useEffect } from "react";
import type { ChangeEvent, FormEvent, DragEvent } from "react";
import { Link, useSearchParams } from "react-router-dom";
import type { Session } from "@supabase/supabase-js";
import { supabase } from "@/lib/supabaseClient";
import { useAuth } from "@/context/AuthContext";
import {
  saveClinicRegistrationDraft,
  loadClinicRegistrationDraft,
  clearClinicRegistrationDraft,
  markPendingClinicRegistrationAuth,
  clearPendingClinicRegistrationAuth,
} from "@/lib/clinicRegistrationDraft";
import { notifyAdminNewClinicApplication } from "@/lib/notificationService";
import {
  ArrowLeft,
  ArrowRight,
  Upload,
  Clock,
  CheckCircle2,
  Building2,
  ImagePlus,
  X,
  FileText,
  Loader2,
  AlertCircle,
  Plus,
  ShieldCheck,
  FileCheck,
  MapPin,
  Phone,
  Mail,
  Check,
  FileBadge,
} from "lucide-react";
import { motion, AnimatePresence } from "framer-motion";
import LocationPickerMap from "@/components/common/LocationPickerMap";
import logo from "@/assets/logo2.png";

const specializations = [
  "General Dermatology",
  "Cosmetic Dermatology",
  "Pediatric Dermatology",
  "Surgical Dermatology",
  "Dermatopathology",
  "Other",
];

const popularServices = [
  "Acne Treatment",
  "Laser Therapy",
  "Chemical Peel",
  "Mole Removal",
  "Skin Biopsy",
  "Eczema Care",
  "Psoriasis Treatment",
  "Anti-Aging / Botox",
  "Scar Treatment",
];

type LegalDocField = "businessPermit" | "dtiSec" | "bir";
type LegalDocErrors = Partial<Record<LegalDocField, string>>;
type ErrorBannerKind = "validation" | "auth" | "session" | "submission";
type SessionRecoveryResult = {
  session: Session | null;
  error: { message?: string; status?: number } | null;
};

const MAX_LEGAL_DOC_BYTES = 10 * 1024 * 1024; // 10 MB
const ALLOWED_LEGAL_DOC_MIME_TYPES = new Set([
  "application/pdf",
  "image/png",
  "image/jpeg",
  "image/jpg",
  "image/webp",
]);
const ALLOWED_LEGAL_DOC_EXTENSIONS = [".pdf", ".png", ".jpg", ".jpeg", ".webp"];

const LEGAL_DOC_LABELS: Record<LegalDocField, string> = {
  businessPermit: "Mayor's / Business Permit",
  dtiSec: "DTI Certificate (Sole Proprietor) or SEC Registration (Corporation)",
  bir: "BIR Certificate of Registration (Form 2303)",
};

const LEGAL_DOC_MISSING_MESSAGES: Record<LegalDocField, string> = {
  businessPermit: "Please upload a scanned copy or photo of your Mayor's / Business Permit.",
  dtiSec: "Please upload your DTI Certificate (Sole Proprietor) or SEC Registration (Corporation).",
  bir: "Please upload your BIR Certificate of Registration (Form 2303).",
};

function validateLegalDocFile(file: File): string | null {
  const lowerName = file.name.toLowerCase();
  const hasAllowedExtension = ALLOWED_LEGAL_DOC_EXTENSIONS.some((ext) =>
    lowerName.endsWith(ext)
  );
  const normalizedMime = (file.type || "").toLowerCase();
  const hasAllowedMime = normalizedMime
    ? ALLOWED_LEGAL_DOC_MIME_TYPES.has(normalizedMime)
    : hasAllowedExtension;

  if (!hasAllowedExtension || !hasAllowedMime) {
    return "Invalid file type. Only PDF, PNG, JPG/JPEG, and WEBP files are accepted.";
  }
  if (file.size <= 0) {
    return "The selected file is empty. Please choose a valid PDF, PNG, JPG, or WEBP file.";
  }
  if (file.size > MAX_LEGAL_DOC_BYTES) {
    return "File exceeds the 10 MB maximum size limit. Please choose a smaller file.";
  }
  return null;
}

interface UploadedDoc {
  file: File;
  name: string;
  size: number;
  dataUrl: string;
  isPdf: boolean;
}

interface PhotoItem {
  id: string;
  file: File;
  name: string;
  size: number;
  dataUrl: string;
}

function readFileAsDataUrl(file: File): Promise<string> {
  return new Promise((resolve) => {
    const reader = new FileReader();
    reader.onload = () => resolve(typeof reader.result === "string" ? reader.result : "");
    reader.onerror = () => resolve("");
    reader.readAsDataURL(file);
  });
}

function formatFileSize(bytes: number): string {
  if (bytes < 1024) return bytes + " B";
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KB";
  return (bytes / (1024 * 1024)).toFixed(1) + " MB";
}

function formatTime12h(timeStr?: string): string {
  if (!timeStr) return "";
  const parts = timeStr.split(":");
  const h = parseInt(parts[0], 10);
  const m = parseInt(parts[1], 10);
  if (isNaN(h)) return timeStr;
  const ampm = h >= 12 ? "PM" : "AM";
  const hour = h % 12 || 12;
  const minute = isNaN(m) ? "00" : String(m).padStart(2, "0");
  return `${hour}:${minute} ${ampm}`;
}

const TIME_SLOT_OPTIONS = [
  { value: "06:00", label: "6:00 AM" },
  { value: "06:30", label: "6:30 AM" },
  { value: "07:00", label: "7:00 AM" },
  { value: "07:30", label: "7:30 AM" },
  { value: "08:00", label: "8:00 AM" },
  { value: "08:30", label: "8:30 AM" },
  { value: "09:00", label: "9:00 AM" },
  { value: "09:30", label: "9:30 AM" },
  { value: "10:00", label: "10:00 AM" },
  { value: "10:30", label: "10:30 AM" },
  { value: "11:00", label: "11:00 AM" },
  { value: "11:30", label: "11:30 AM" },
  { value: "12:00", label: "12:00 PM (Noon)" },
  { value: "12:30", label: "12:30 PM" },
  { value: "13:00", label: "1:00 PM" },
  { value: "13:30", label: "1:30 PM" },
  { value: "14:00", label: "2:00 PM" },
  { value: "14:30", label: "2:30 PM" },
  { value: "15:00", label: "3:00 PM" },
  { value: "15:30", label: "3:30 PM" },
  { value: "16:00", label: "4:00 PM" },
  { value: "16:30", label: "4:30 PM" },
  { value: "17:00", label: "5:00 PM" },
  { value: "17:30", label: "5:30 PM" },
  { value: "18:00", label: "6:00 PM" },
  { value: "18:30", label: "6:30 PM" },
  { value: "19:00", label: "7:00 PM" },
  { value: "19:30", label: "7:30 PM" },
  { value: "20:00", label: "8:00 PM" },
  { value: "20:30", label: "8:30 PM" },
  { value: "21:00", label: "9:00 PM" },
  { value: "21:30", label: "9:30 PM" },
  { value: "22:00", label: "10:00 PM" },
  { value: "22:30", label: "10:30 PM" },
  { value: "23:00", label: "11:00 PM" },
];

const STEPS = [
  { id: 1, title: "Clinic Identity", subtitle: "Brand & Contact", icon: Building2 },
  { id: 2, title: "Location & Schedule", subtitle: "Address & Hours", icon: MapPin },
  { id: 3, title: "Legal Documents", subtitle: "Permits & Review", icon: FileBadge },
];

export default function RegisterClinic() {
  const [searchParams, setSearchParams] = useSearchParams();
  const {
    session: authSession,
    user: authUser,
    loading: authLoading,
    signInWithGoogle,
    signInWithMagicLink,
  } = useAuth();
  const isAuthenticated = Boolean(authSession?.user?.id || authUser?.id);
  const sessionRecoveryPromiseRef = useRef<Promise<SessionRecoveryResult> | null>(null);
  const hasAutoResumedRef = useRef(false);

  const [currentStep, setCurrentStep] = useState(1);
  const [direction, setDirection] = useState(1); // 1 = forward, -1 = backward
  const [submitted, setSubmitted] = useState(false);
  const [isSubmitting, setIsSubmitting] = useState(false);
  const [submitStatus, setSubmitStatus] = useState("");
  const [errorMessage, setErrorMessage] = useState<string | null>(null);
  const [errorKind, setErrorKind] = useState<ErrorBannerKind>("validation");
  const [docErrors, setDocErrors] = useState<LegalDocErrors>({});

  // Post-form authentication modal & draft resume state
  const [showAuthModal, setShowAuthModal] = useState(false);
  const [authEmail, setAuthEmail] = useState("");
  const [authAgreedToTerms, setAuthAgreedToTerms] = useState(false);
  const [authSubmitting, setAuthSubmitting] = useState(false);
  const [authLinkSent, setAuthLinkSent] = useState(false);
  const [authModalError, setAuthModalError] = useState<string | null>(null);
  const [draftFilesPreserved, setDraftFilesPreserved] = useState(true);
  const [draftLoaded, setDraftLoaded] = useState(false);
  const [pendingAutoSubmit, setPendingAutoSubmit] = useState(false);
  const [draftRestoredNotice, setDraftRestoredNotice] = useState<string | null>(null);

  const showError = (message: string, kind: ErrorBannerKind = "validation") => {
    setErrorKind(kind);
    setErrorMessage(message);
  };

  const clearError = () => {
    setErrorMessage(null);
    setErrorKind("validation");
  };

  const [formData, setFormData] = useState({
    name: "",
    address: "",
    email: "",
    phone: "",
    specialization: specializations[0],
    servicesOffered: "",
    consultationFee: "500",
    description: "",
    operatingDays: "Monday - Saturday",
    openTime: "08:00",
    closeTime: "20:00",
    latitude: null as number | null,
    longitude: null as number | null,
  });

  // Logo state
  const [logoFile, setLogoFile] = useState<File | null>(null);
  const [logoPreview, setLogoPreview] = useState<string | null>(null);
  const logoInputRef = useRef<HTMLInputElement>(null);

  // 1. Business / Mayor's Permit state (Required)
  const [businessPermit, setBusinessPermit] = useState<UploadedDoc | null>(null);
  const permitInputRef = useRef<HTMLInputElement>(null);

  // 2. DTI Certificate or SEC Registration (Required)
  const [dtiSecDoc, setDtiSecDoc] = useState<UploadedDoc | null>(null);
  const dtiSecInputRef = useRef<HTMLInputElement>(null);

  // 3. BIR Certificate of Registration (Form 2303) (Required)
  const [birDoc, setBirDoc] = useState<UploadedDoc | null>(null);
  const birInputRef = useRef<HTMLInputElement>(null);

  // Clinic Facility Photos state (up to 5)
  const [clinicPhotos, setClinicPhotos] = useState<PhotoItem[]>([]);
  const photosInputRef = useRef<HTMLInputElement>(null);

  // Auto-scroll to top when application is submitted successfully
  useEffect(() => {
    if (submitted) {
      window.scrollTo({ top: 0, left: 0, behavior: "instant" });
    }
  }, [submitted]);

  // Logo handlers
  const handleLogoChange = (e: ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;
    setLogoFile(file);
    const reader = new FileReader();
    reader.onload = () => {
      setLogoPreview(reader.result as string);
    };
    reader.readAsDataURL(file);
  };

  const clearLogo = () => {
    setLogoFile(null);
    setLogoPreview(null);
    if (logoInputRef.current) logoInputRef.current.value = "";
  };

  // Generic document parser helper with strict type/size validation & error handling
  const processDocumentFile = (
    file: File,
    field: LegalDocField,
    setter: (doc: UploadedDoc) => void,
    inputRef: React.RefObject<HTMLInputElement | null>
  ) => {
    const validationError = validateLegalDocFile(file);
    if (validationError) {
      if (inputRef.current) inputRef.current.value = "";
      setDocErrors((prev) => ({ ...prev, [field]: validationError }));
      return;
    }

    const isPdf = file.type === "application/pdf" || file.name.toLowerCase().endsWith(".pdf");
    const reader = new FileReader();
    reader.onerror = () => {
      if (inputRef.current) inputRef.current.value = "";
      setDocErrors((prev) => ({
        ...prev,
        [field]: `Could not read your ${LEGAL_DOC_LABELS[field]} file. Please select the file again.`,
      }));
    };
    reader.onload = () => {
      if (typeof reader.result !== "string") {
        if (inputRef.current) inputRef.current.value = "";
        setDocErrors((prev) => ({
          ...prev,
          [field]: `Could not read your ${LEGAL_DOC_LABELS[field]} file. Please select the file again.`,
        }));
        return;
      }
      setter({
        file,
        name: file.name,
        size: file.size,
        dataUrl: reader.result,
        isPdf,
      });
      setDocErrors((prev) => {
        if (!prev[field]) return prev;
        const next = { ...prev };
        delete next[field];
        return next;
      });
      setErrorMessage(null);
      setErrorKind("validation");
    };
    reader.readAsDataURL(file);
  };

  // Business Permit handlers
  const handlePermitChange = (e: ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (file) processDocumentFile(file, "businessPermit", setBusinessPermit, permitInputRef);
  };
  const clearPermit = () => {
    setBusinessPermit(null);
    if (permitInputRef.current) permitInputRef.current.value = "";
  };

  // DTI / SEC handlers
  const handleDtiSecChange = (e: ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (file) processDocumentFile(file, "dtiSec", setDtiSecDoc, dtiSecInputRef);
  };
  const clearDtiSec = () => {
    setDtiSecDoc(null);
    if (dtiSecInputRef.current) dtiSecInputRef.current.value = "";
  };

  // BIR 2303 handlers
  const handleBirChange = (e: ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (file) processDocumentFile(file, "bir", setBirDoc, birInputRef);
  };
  const clearBir = () => {
    setBirDoc(null);
    if (birInputRef.current) birInputRef.current.value = "";
  };

  // Clinic Photos handlers (up to 5)
  const handlePhotosChange = (e: ChangeEvent<HTMLInputElement>) => {
    const files = Array.from(e.target.files || []);
    if (!files.length) return;

    const availableSlots = 5 - clinicPhotos.length;
    if (availableSlots <= 0) {
      setErrorMessage("You can upload a maximum of 5 facility gallery photos.");
      return;
    }

    const filesToAdd = files.slice(0, availableSlots);
    if (files.length > availableSlots) {
      setErrorMessage(`Only ${availableSlots} more photo(s) could be added (max 5).`);
    } else {
      setErrorMessage(null);
      setErrorKind("validation");
    }

    filesToAdd.forEach((file) => {
      const reader = new FileReader();
      reader.onload = () => {
        const item: PhotoItem = {
          id: Math.random().toString(36).substring(2, 9),
          file,
          name: file.name,
          size: file.size,
          dataUrl: reader.result as string,
        };
        setClinicPhotos((prev) => (prev.length < 5 ? [...prev, item] : prev));
      };
      reader.readAsDataURL(file);
    });

    if (photosInputRef.current) photosInputRef.current.value = "";
  };

  const removePhoto = (id: string) => {
    setClinicPhotos((prev) => prev.filter((p) => p.id !== id));
  };

  // Service tag toggle helper
  const togglePopularService = (service: string) => {
    const currentList = formData.servicesOffered
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);

    let nextList: string[];
    if (currentList.includes(service)) {
      nextList = currentList.filter((s) => s !== service);
    } else {
      nextList = [...currentList, service];
    }
    setFormData({ ...formData, servicesOffered: nextList.join(", ") });
  };

  // Step Validation logic
  const validateStep = (stepNumber: number): boolean => {
    clearError();

    if (stepNumber === 1) {
      if (!formData.name.trim()) {
        setErrorMessage("Please enter your clinic name.");
        return false;
      }
      if (!formData.email.trim() || !formData.email.includes("@")) {
        setErrorMessage("Please provide a valid clinic email address.");
        return false;
      }
      if (!formData.phone.trim()) {
        setErrorMessage("Please provide a contact phone number.");
        return false;
      }
      if (formData.phone.trim().length !== 11) {
        setErrorMessage("Phone number must be exactly 11 digits (e.g. 09171234567).");
        return false;
      }
      return true;
    }

    if (stepNumber === 2) {
      if (!formData.address.trim()) {
        setErrorMessage("Please enter the complete clinic address in Cebu.");
        return false;
      }
      if (!formData.operatingDays.trim()) {
        setErrorMessage("Please specify the operating days.");
        return false;
      }
      if (!formData.openTime || !formData.closeTime) {
        setErrorMessage("Please specify both opening and closing hours.");
        return false;
      }
      return true;
    }

    if (stepNumber === 3) {
      const nextDocErrors: LegalDocErrors = {};

      if (!businessPermit) {
        nextDocErrors.businessPermit = LEGAL_DOC_MISSING_MESSAGES.businessPermit;
      } else {
        const fileErr = validateLegalDocFile(businessPermit.file);
        if (fileErr) nextDocErrors.businessPermit = fileErr;
      }

      if (!dtiSecDoc) {
        nextDocErrors.dtiSec = LEGAL_DOC_MISSING_MESSAGES.dtiSec;
      } else {
        const fileErr = validateLegalDocFile(dtiSecDoc.file);
        if (fileErr) nextDocErrors.dtiSec = fileErr;
      }

      if (!birDoc) {
        nextDocErrors.bir = LEGAL_DOC_MISSING_MESSAGES.bir;
      } else {
        const fileErr = validateLegalDocFile(birDoc.file);
        if (fileErr) nextDocErrors.bir = fileErr;
      }

      setDocErrors(nextDocErrors);

      const errorList = Object.values(nextDocErrors).filter(Boolean) as string[];
      if (errorList.length > 0) {
        setErrorMessage(
          errorList.length === 1
            ? errorList[0]
            : "Please upload all three required legal business documents before submitting."
        );
        return false;
      }
      return true;
    }

    return true;
  };

  const handleNextStep = () => {
    if (validateStep(currentStep)) {
      setDirection(1);
      setCurrentStep((prev) => Math.min(prev + 1, 3));
      window.scrollTo({ top: 0, behavior: "smooth" });
    }
  };

  const handlePrevStep = () => {
    setErrorMessage(null);
    setDirection(-1);
    setCurrentStep((prev) => Math.max(prev - 1, 1));
    window.scrollTo({ top: 0, behavior: "smooth" });
  };

  const handleGoToStep = (targetStep: number) => {
    if (targetStep < currentStep) {
      setErrorMessage(null);
      setErrorKind("validation");
      setDirection(-1);
      setCurrentStep(targetStep);
      window.scrollTo({ top: 0, behavior: "smooth" });
    } else if (targetStep > currentStep) {
      for (let s = currentStep; s < targetStep; s++) {
        if (!validateStep(s)) return;
      }
      setDirection(1);
      setCurrentStep(targetStep);
      window.scrollTo({ top: 0, behavior: "smooth" });
    }
  };

  // Private verification document uploader (permits, dti_sec, bir_2303 -> private clinic-verification-docs bucket)
  const uploadVerificationDoc = async (
    file: File,
    folder: "permits" | "dti_sec" | "bir_2303",
    userId: string,
    field: LegalDocField
  ): Promise<{ storedPath: string; objectPath: string }> => {
    const cleanName = file.name.replace(/[^a-zA-Z0-9._-]/g, "_");
    const objectPath = `${userId}/${folder}/${Date.now()}_${cleanName}`;

    const { data: uploadData, error } = await supabase.storage
      .from("clinic-verification-docs")
      .upload(objectPath, file, { upsert: false });

    const uploadedPath = uploadData?.path?.trim();
    if (error || !uploadedPath) {
      throw new Error(
        `Failed to upload ${LEGAL_DOC_LABELS[field]}: ${error?.message || "Storage upload error"}`
      );
    }

    return {
      storedPath: `clinic-verification-docs/${uploadedPath}`,
      objectPath: uploadedPath,
    };
  };

  // Public branding/gallery uploader (logos, gallery -> public clinic-photos bucket)
  const uploadFileToStorage = async (file: File, folder: "logos" | "gallery"): Promise<string> => {
    try {
      const cleanName = file.name.replace(/[^a-zA-Z0-9._-]/g, "_");
      const path = `${folder}/${Date.now()}_${cleanName}`;

      const { data: uploadData, error } = await supabase.storage
        .from("clinic-photos")
        .upload(path, file, { upsert: true });

      if (!error && uploadData) {
        const { data: pubUrl } = supabase.storage
          .from("clinic-photos")
          .getPublicUrl(uploadData.path);
        if (pubUrl?.publicUrl) return pubUrl.publicUrl;
      }
    } catch (err) {
      console.warn(`Storage upload for ${folder}:`, err);
    }

    // Fallback: only if small (< 250KB) use dataURL, otherwise use placeholder to prevent payload limits
    if (file.size < 250 * 1024) {
      return new Promise<string>((resolve) => {
        const reader = new FileReader();
        reader.onload = () => resolve(reader.result as string);
        reader.readAsDataURL(file);
      });
    }

    return `doc://${folder}/${Date.now()}_${file.name}`;
  };

  const resolveAuthenticatedUserId = async (): Promise<
    | { status: "authenticated"; userId: string }
    | { status: "unauthenticated"; message: string }
    | { status: "recovery_failed"; message: string }
  > => {
    const isExpiredOrExpiring = (sess: Session | null | undefined): boolean => {
      if (!sess?.access_token || !sess.user?.id) return true;
      if (!sess.expires_at) return false;
      return sess.expires_at * 1000 <= Date.now() + 60_000;
    };

    const isInvalidSessionError = (
      err: { message?: string; status?: number } | null | undefined
    ): boolean => {
      if (!err) return false;
      const msg = (err.message || "").toLowerCase();
      return (
        msg.includes("auth session missing") ||
        msg.includes("session missing") ||
        msg.includes("invalid_grant") ||
        msg.includes("refresh token not found") ||
        msg.includes("invalid refresh token") ||
        msg.includes("jwt expired")
      );
    };

    const runSingleFlightRecovery = (): Promise<SessionRecoveryResult> => {
      if (sessionRecoveryPromiseRef.current) {
        return sessionRecoveryPromiseRef.current;
      }

      const recoveryPromise: Promise<SessionRecoveryResult> = (async () => {
        try {
          const { data: refreshData, error: refreshErr } =
            await supabase.auth.refreshSession();
          if (refreshData?.session?.user?.id) {
            return { session: refreshData.session, error: null };
          }

          const { data: userData, error: userErr } = await supabase.auth.getUser();
          if (userData?.user?.id) {
            const { data: latestSessionData } = await supabase.auth.getSession();
            if (latestSessionData?.session?.user?.id) {
              return { session: latestSessionData.session, error: null };
            }
          }

          return { session: null, error: refreshErr || userErr || null };
        } catch (err: unknown) {
          return {
            session: null,
            error: {
              message:
                err instanceof Error ? err.message : "Unable to refresh authentication session.",
            },
          };
        }
      })().finally(() => {
        sessionRecoveryPromiseRef.current = null;
      });

      sessionRecoveryPromiseRef.current = recoveryPromise;
      return recoveryPromise;
    };

    let currentSession: Session | null = null;
    let sessionErr: { message?: string; status?: number } | null = null;

    try {
      const res = await supabase.auth.getSession();
      currentSession = res.data?.session ?? null;
      sessionErr = res.error ?? null;
    } catch (err: unknown) {
      sessionErr = {
        message: err instanceof Error ? err.message : "Failed to read authentication session.",
      };
    }

    // 1. Fast path: healthy active session directly from Supabase client
    if (!sessionErr && currentSession?.user?.id && !isExpiredOrExpiring(currentSession)) {
      return { status: "authenticated", userId: currentSession.user.id };
    }

    const contextSession = authSession?.user?.id ? authSession : null;
    const hasSignedInContext = Boolean(contextSession || authUser?.id);
    const shouldAttemptRecovery = Boolean(
      currentSession?.user?.id || sessionErr || hasSignedInContext || authLoading
    );

    // 2. Recoverable path: attempt a single-flight safe session recovery without signing the user out
    if (shouldAttemptRecovery) {
      const recovered = await runSingleFlightRecovery();
      if (recovered.session?.user?.id) {
        return { status: "authenticated", userId: recovered.session.user.id };
      }

      const combinedErr = recovered.error || sessionErr;

      // Fall back to a still-valid AuthContext session if getSession/refresh hit a transient issue
      if (
        contextSession?.user?.id &&
        !isExpiredOrExpiring(contextSession) &&
        !isInvalidSessionError(combinedErr)
      ) {
        return { status: "authenticated", userId: contextSession.user.id };
      }

      if (combinedErr && !isInvalidSessionError(combinedErr)) {
        return {
          status: "recovery_failed",
          message:
            "We couldn't verify or refresh your sign-in session due to a temporary connection issue. Please check your internet connection and try submitting again.",
        };
      }

      if (hasSignedInContext && combinedErr && isInvalidSessionError(combinedErr)) {
        return {
          status: "unauthenticated",
          message:
            "Your sign-in session has expired. Please sign in to your DermAI account again before submitting clinic verification documents.",
        };
      }
    }

    // 3. Genuinely unauthenticated
    return {
      status: "unauthenticated",
      message:
        "Please sign in to your DermAI account before submitting clinic verification documents.",
    };
  };

  // Restore any temporarily saved clinic registration draft (e.g., returning from Google OAuth or Magic Link)
  useEffect(() => {
    let cancelled = false;

    async function restoreDraft() {
      const loaded = await loadClinicRegistrationDraft();
      if (cancelled) return;

      if (!loaded) {
        setDraftLoaded(true);
        return;
      }

      const { draft, filesPreserved } = loaded;
      setFormData(draft.formData);
      setCurrentStep(Math.min(Math.max(draft.currentStep || 3, 1), 3));

      const rebuildDoc = async (file: File | Blob | null): Promise<UploadedDoc | null> => {
        if (!(file instanceof Blob)) return null;
        const asFile =
          file instanceof File ? file : new File([file], "document", { type: file.type });
        if (validateLegalDocFile(asFile)) return null;
        const dataUrl = await readFileAsDataUrl(asFile);
        const isPdf =
          asFile.type === "application/pdf" || asFile.name.toLowerCase().endsWith(".pdf");
        return {
          file: asFile,
          name: asFile.name,
          size: asFile.size,
          dataUrl,
          isPdf,
        };
      };

      const [restoredPermit, restoredDtiSec, restoredBir, restoredLogoPreview, restoredPhotos] =
        await Promise.all([
          rebuildDoc(draft.businessPermitFile),
          rebuildDoc(draft.dtiSecFile),
          rebuildDoc(draft.birFile),
          draft.logoFile instanceof Blob ? readFileAsDataUrl(draft.logoFile) : Promise.resolve(null),
          Promise.all(
            (draft.clinicPhotoFiles || []).slice(0, 5).map(async (f: File | Blob, idx) => {
              if (!(f instanceof Blob)) return null;
              const asFile =
                f instanceof File ? f : new File([f], `photo_${idx + 1}.jpg`, { type: f.type });
              const dataUrl = await readFileAsDataUrl(asFile);
              return {
                id: `restored-photo-${idx}-${Date.now()}`,
                file: asFile,
                name: asFile.name,
                size: asFile.size,
                dataUrl,
              } as PhotoItem;
            })
          ),
        ]);

      if (cancelled) return;

      if (restoredPermit) setBusinessPermit(restoredPermit);
      if (restoredDtiSec) setDtiSecDoc(restoredDtiSec);
      if (restoredBir) setBirDoc(restoredBir);
      if (draft.logoFile instanceof File) {
        setLogoFile(draft.logoFile);
        if (restoredLogoPreview) setLogoPreview(restoredLogoPreview);
      }
      const validPhotos = restoredPhotos.filter((p): p is PhotoItem => Boolean(p));
      if (validPhotos.length > 0) setClinicPhotos(validPhotos);

      const allThreeRestored = Boolean(restoredPermit && restoredDtiSec && restoredBir);
      const isResumeParam = searchParams.get("resume") === "1";

      if (allThreeRestored && (draft.autoResumeSubmit || isResumeParam)) {
        setDraftRestoredNotice(
          "Your clinic information and all 3 required legal documents were preserved across sign-in."
        );
        setPendingAutoSubmit(true);
      } else if (!filesPreserved || !allThreeRestored) {
        setCurrentStep(3);
        setDraftRestoredNotice(
          "Your clinic details were restored, but your browser could not keep the selected files across sign-in. Please re-select your 3 legal documents below and click Submit."
        );
        setPendingAutoSubmit(false);
      }

      setDraftLoaded(true);
    }

    restoreDraft();

    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const executeRegistrationSubmission = async () => {
    if (isSubmitting || submitted) return;
    if (!validateStep(1)) {
      setDirection(-1);
      setCurrentStep(1);
      return;
    }
    if (!validateStep(2)) {
      setDirection(-1);
      setCurrentStep(2);
      return;
    }
    if (!validateStep(3) || !businessPermit || !dtiSecDoc || !birDoc) return;

    clearError();
    setDocErrors({});
    setIsSubmitting(true);
    setSubmitStatus("Verifying your account session...");

    const servicesList = formData.servicesOffered
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);

    const uploadedVerificationObjectPaths: string[] = [];

    try {
      const authCheck = await resolveAuthenticatedUserId();
      if (authCheck.status === "unauthenticated") {
        const saved = await saveClinicRegistrationDraft({
          formData,
          currentStep: 3,
          logoFile,
          businessPermitFile: businessPermit.file,
          dtiSecFile: dtiSecDoc.file,
          birFile: birDoc.file,
          clinicPhotoFiles: clinicPhotos.map((p) => p.file),
          autoResumeSubmit: true,
        });
        setDraftFilesPreserved(saved.filesPreserved);
        if (!authEmail && formData.email.trim()) {
          setAuthEmail(formData.email.trim());
        }
        setAuthModalError(null);
        setAuthLinkSent(false);
        setShowAuthModal(true);
        return;
      }
      if (authCheck.status === "recovery_failed") {
        showError(authCheck.message, "session");
        return;
      }
      const userId = authCheck.userId;
      setShowAuthModal(false);
      setSubmitStatus("Preparing verification package...");
      const feeNum = parseFloat(formData.consultationFee);

      // Parallelize file uploads: legal docs go privately to clinic-verification-docs; logo & gallery stay in public clinic-photos
      setSubmitStatus("Uploading legal verification documents & gallery...");

      const [
        permitUploadRes,
        dtiSecUploadRes,
        birUploadRes,
        logoUploadRes,
        ...photoUploadResList
      ] = await Promise.allSettled([
        uploadVerificationDoc(businessPermit.file, "permits", userId, "businessPermit"),
        uploadVerificationDoc(dtiSecDoc.file, "dti_sec", userId, "dtiSec"),
        uploadVerificationDoc(birDoc.file, "bir_2303", userId, "bir"),
        logoFile ? uploadFileToStorage(logoFile, "logos") : Promise.resolve(null),
        ...clinicPhotos.map((p) => uploadFileToStorage(p.file, "gallery")),
      ]);

      const uploadFailures: LegalDocErrors = {};
      if (permitUploadRes.status === "fulfilled") {
        uploadedVerificationObjectPaths.push(permitUploadRes.value.objectPath);
      } else {
        uploadFailures.businessPermit =
          permitUploadRes.reason instanceof Error
            ? permitUploadRes.reason.message
            : `Failed to upload ${LEGAL_DOC_LABELS.businessPermit}.`;
      }

      if (dtiSecUploadRes.status === "fulfilled") {
        uploadedVerificationObjectPaths.push(dtiSecUploadRes.value.objectPath);
      } else {
        uploadFailures.dtiSec =
          dtiSecUploadRes.reason instanceof Error
            ? dtiSecUploadRes.reason.message
            : `Failed to upload ${LEGAL_DOC_LABELS.dtiSec}.`;
      }

      if (birUploadRes.status === "fulfilled") {
        uploadedVerificationObjectPaths.push(birUploadRes.value.objectPath);
      } else {
        uploadFailures.bir =
          birUploadRes.reason instanceof Error
            ? birUploadRes.reason.message
            : `Failed to upload ${LEGAL_DOC_LABELS.bir}.`;
      }

      const uploadErrorMessages = Object.values(uploadFailures).filter(Boolean) as string[];
      if (uploadErrorMessages.length > 0) {
        setDocErrors(uploadFailures);
        throw new Error(
          uploadErrorMessages.length === 1
            ? uploadErrorMessages[0]
            : `Failed to upload required legal documents: ${uploadErrorMessages.join(" ")}`
        );
      }

      const uploadedPermitUrl =
        permitUploadRes.status === "fulfilled" ? permitUploadRes.value.storedPath.trim() : "";
      const uploadedDtiSecUrl =
        dtiSecUploadRes.status === "fulfilled" ? dtiSecUploadRes.value.storedPath.trim() : "";
      const uploadedBirUrl =
        birUploadRes.status === "fulfilled" ? birUploadRes.value.storedPath.trim() : "";

      if (!uploadedPermitUrl || !uploadedDtiSecUrl || !uploadedBirUrl) {
        throw new Error(
          "All three required legal business documents must finish uploading before clinic registration can be saved."
        );
      }

      const uploadedLogoUrl = logoUploadRes.status === "fulfilled" ? logoUploadRes.value : null;
      const uploadedPhotoUrls: string[] = photoUploadResList
        .map((res) => (res.status === "fulfilled" ? res.value : null))
        .filter((u): u is string => Boolean(u));

      // Ensure the authenticated user has a public.user row so register_new_clinic binds
      // ownership to auth.uid() server-side and executes the patient -> clinic role transition.
      let effectiveOwnerId: string | null = null;
      try {
        const { data: userRow } = await supabase
          .from("user")
          .select("user_id")
          .eq("user_id", userId)
          .maybeSingle();

        if (userRow?.user_id) {
          effectiveOwnerId = userRow.user_id;
        } else {
          const activeUser = authSession?.user || authUser;
          const activeEmail = activeUser?.email || formData.email.trim();
          const activeName =
            activeUser?.user_metadata?.full_name ||
            activeUser?.user_metadata?.name ||
            activeEmail.split("@")[0] ||
            "Clinic Owner";

          const { error: seedUserErr } = await supabase.from("user").upsert({
            user_id: userId,
            email: activeEmail,
            full_name: activeName,
            role: "patient",
            account_status: "active",
          });

          if (!seedUserErr) {
            effectiveOwnerId = userId;
          }
        }
      } catch {
        effectiveOwnerId = null;
      }

      // Call register_new_clinic RPC (binds clinic ownership to auth.uid() on the server)
      setSubmitStatus("Registering clinic in database...");
      let createdClinicId: string | null = null;
      let persistenceErrorMessage: string | null = null;

      let { data: rpcClinicId, error: rpcErr } = await supabase.rpc("register_new_clinic", {
        p_name: formData.name.trim(),
        p_address: formData.address.trim(),
        p_email: formData.email.trim(),
        p_phone: formData.phone.trim(),
        p_specialization: formData.specialization || "General Dermatology",
        p_services: servicesList,
        p_consultation_fee: isNaN(feeNum) ? 500 : feeNum,
        p_description: formData.description.trim() || null,
        p_operating_days: formData.operatingDays || "Monday - Saturday",
        p_open_time: formData.openTime || "08:00",
        p_close_time: formData.closeTime || "17:00",
        p_logo_url: uploadedLogoUrl || logoPreview || null,
        p_business_permit_url: uploadedPermitUrl,
        p_business_permit_name: businessPermit.name,
        p_dti_sec_url: uploadedDtiSecUrl,
        p_dti_sec_name: dtiSecDoc.name,
        p_bir_url: uploadedBirUrl,
        p_bir_name: birDoc.name,
        p_photos: uploadedPhotoUrls,
        p_owner_user_id: effectiveOwnerId,
        p_latitude: formData.latitude ?? null,
        p_longitude: formData.longitude ?? null,
      });

      if (!rpcErr && rpcClinicId) {
        createdClinicId = rpcClinicId;
      } else {
        console.warn("RPC fallback to direct table insert:", rpcErr?.message);
        const insertPayload: Record<string, any> = {
          name: formData.name.trim(),
          address: formData.address.trim(),
          district: formData.address.trim(),
          specialization: formData.specialization || "General Dermatology",
          email: formData.email.trim(),
          phone: formData.phone.trim(),
          consultation_fee: isNaN(feeNum) ? 500 : feeNum,
          description: formData.description.trim() || null,
          logo_url: uploadedLogoUrl || logoPreview || null,
          business_permit_url: uploadedPermitUrl,
          business_permit_name: businessPermit.name,
          dti_sec_url: uploadedDtiSecUrl,
          dti_sec_name: dtiSecDoc.name,
          bir_url: uploadedBirUrl,
          bir_name: birDoc.name,
          latitude: formData.latitude ?? null,
          longitude: formData.longitude ?? null,
          status: "pending",
          owner_user_id: effectiveOwnerId || userId,
        };

        const { data: newClinic, error: clinicErr } = await supabase
          .from("clinic")
          .insert(insertPayload)
          .select("clinic_id")
          .maybeSingle();

        if (clinicErr || !newClinic?.clinic_id) {
          persistenceErrorMessage =
            clinicErr?.message || rpcErr?.message || "Database could not save your clinic record.";
        } else {
          createdClinicId = newClinic.clinic_id;

          if (servicesList.length > 0) {
            await supabase.from("clinic_service_offered").insert(
              servicesList.map((s) => ({
                clinic_id: newClinic.clinic_id,
                service_name: s,
              }))
            );
          }

          if (formData.openTime && formData.closeTime) {
            await supabase.from("clinic_operating_hours").insert({
              clinic_id: newClinic.clinic_id,
              day_of_week: formData.operatingDays || "Monday - Saturday",
              open_time: formData.openTime,
              close_time: formData.closeTime,
            });
          }

          if (uploadedPhotoUrls.length > 0) {
            await supabase.from("clinic_photo").insert(
              uploadedPhotoUrls.map((url, idx) => ({
                clinic_id: newClinic.clinic_id,
                photo_url: url,
                sort_order: idx + 1,
              }))
            );
          }
        }
      }

      if (!createdClinicId) {
        throw new Error(
          `Failed to save clinic registration: ${persistenceErrorMessage || "Please try again."}`
        );
      }

      const clinicId = createdClinicId;

      // Local storage snapshot
      try {
        const existingAppsStr = localStorage.getItem("dermai_clinic_applications");
        const existingApps = existingAppsStr ? JSON.parse(existingAppsStr) : [];
        const appSnapshot = {
          id: clinicId,
          name: formData.name.trim(),
          location: formData.address.trim(),
          address: formData.address.trim(),
          email: formData.email.trim(),
          phone: formData.phone.trim(),
          operatingDays: formData.operatingDays,
          openTime: formData.openTime,
          closeTime: formData.closeTime,
          specialization: formData.specialization,
          servicesOffered: formData.servicesOffered.trim(),
          description: formData.description.trim(),
          logo: uploadedLogoUrl || logoPreview || "",
          businessPermitUrl: uploadedPermitUrl,
          businessPermitName: businessPermit.name,
          dtiSecUrl: uploadedDtiSecUrl,
          dtiSecName: dtiSecDoc.name,
          birUrl: uploadedBirUrl,
          birName: birDoc.name,
          clinicPhotos: uploadedPhotoUrls.length > 0 ? uploadedPhotoUrls : clinicPhotos.map((p) => p.dataUrl),
          latitude: formData.latitude,
          longitude: formData.longitude,
          dateApplied: new Date().toLocaleDateString("en-PH", {
            month: "short",
            day: "numeric",
            year: "numeric",
          }),
          status: "pending",
        };
        localStorage.setItem(
          "dermai_clinic_applications",
          JSON.stringify([appSnapshot, ...existingApps.filter((a: any) => a.id !== clinicId)])
        );
        window.dispatchEvent(new Event("storage"));
        window.dispatchEvent(new CustomEvent("clinicRegistered", { detail: appSnapshot }));
      } catch (storeErr) {
        console.warn("Could not cache application locally:", storeErr);
      }

      // Ensure patient -> clinic role transition & local cache sync
      if (userId) {
        try {
          await supabase
            .from("user")
            .update({ role: "clinic" })
            .eq("user_id", userId);
          localStorage.setItem(`derm_role_${userId}`, "clinic");
        } catch {}
      }

      // Notify admins in real-time
      try {
        await notifyAdminNewClinicApplication(clinicId, {
          name: formData.name.trim(),
          email: formData.email.trim(),
          logo_url: uploadedLogoUrl || logoPreview || "",
        });
      } catch (notifErr) {
        console.warn("Could not dispatch admin clinic notification:", notifErr);
      }

      await clearClinicRegistrationDraft();
      clearPendingClinicRegistrationAuth();
      setDraftRestoredNotice(null);

      window.scrollTo({ top: 0, left: 0, behavior: "instant" });
      setSubmitted(true);
    } catch (err: any) {
      if (uploadedVerificationObjectPaths.length > 0) {
        try {
          await supabase.storage
            .from("clinic-verification-docs")
            .remove(uploadedVerificationObjectPaths);
        } catch (cleanupErr) {
          console.warn("Failed to clean up verification documents after registration error:", cleanupErr);
        }
      }
      const message =
        err instanceof Error && err.message.trim()
          ? err.message
          : "Something went wrong during submission. Please check your connection and try again.";
      console.error("Error submitting clinic registration:", message);
      showError(message, "submission");
    } finally {
      setIsSubmitting(false);
    }
  };

  // Auto-resume submission once authentication completes (either after OAuth/Magic Link return or in-tab session sync)
  useEffect(() => {
    if (authLoading || !isAuthenticated || submitted || isSubmitting) return;

    if (showAuthModal) {
      clearPendingClinicRegistrationAuth();
      setShowAuthModal(false);
      if (businessPermit && dtiSecDoc && birDoc && !hasAutoResumedRef.current) {
        hasAutoResumedRef.current = true;
        void executeRegistrationSubmission();
      }
      return;
    }

    if (
      draftLoaded &&
      pendingAutoSubmit &&
      businessPermit &&
      dtiSecDoc &&
      birDoc &&
      !hasAutoResumedRef.current
    ) {
      hasAutoResumedRef.current = true;
      setPendingAutoSubmit(false);
      clearPendingClinicRegistrationAuth();
      if (searchParams.get("resume") === "1") {
        setSearchParams({}, { replace: true });
      }
      void executeRegistrationSubmission();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [
    authLoading,
    isAuthenticated,
    showAuthModal,
    draftLoaded,
    pendingAutoSubmit,
    businessPermit,
    dtiSecDoc,
    birDoc,
    submitted,
    isSubmitting,
  ]);

  const handleRegister = async (e: FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    if (currentStep < 3) {
      handleNextStep();
      return;
    }
    hasAutoResumedRef.current = false;
    await executeRegistrationSubmission();
  };

  const handleModalGoogleSignIn = async () => {
    if (!authAgreedToTerms) {
      setAuthModalError("Please agree to the DermAI User Agreement and Privacy Policy to continue.");
      return;
    }
    setAuthModalError(null);
    setAuthSubmitting(true);
    try {
      localStorage.setItem("dermai_user_agreement_accepted", new Date().toISOString());
    } catch {}
    markPendingClinicRegistrationAuth();
    const { error } = await signInWithGoogle();
    if (error) {
      setAuthSubmitting(false);
      setAuthModalError(error);
    }
  };

  const handleModalMagicLinkSignIn = async (e: FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    const targetEmail = authEmail.trim();
    if (!targetEmail || !targetEmail.includes("@")) {
      setAuthModalError("Please enter a valid email address for your DermAI account.");
      return;
    }
    if (!authAgreedToTerms) {
      setAuthModalError("Please agree to the DermAI User Agreement and Privacy Policy to continue.");
      return;
    }
    setAuthModalError(null);
    setAuthSubmitting(true);
    try {
      localStorage.setItem("dermai_user_agreement_accepted", new Date().toISOString());
    } catch {}
    markPendingClinicRegistrationAuth();
    const { error } = await signInWithMagicLink(targetEmail);
    setAuthSubmitting(false);
    if (error) {
      setAuthModalError("We couldn't send a sign-in link. Please check your email and try again.");
      return;
    }
    setAuthLinkSent(true);
  };

  // SUCCESS SCREEN
  if (submitted) {
    return (
      <div className="min-h-screen bg-white text-slate-900 flex flex-col items-center justify-center px-4 py-8 sm:py-12 selection:bg-magenta-500 selection:text-white">
        <motion.div
          initial={{ opacity: 0, scale: 0.96, y: 10 }}
          animate={{ opacity: 1, scale: 1, y: 0 }}
          transition={{ duration: 0.35, ease: "easeOut" }}
          className="w-full max-w-lg bg-white rounded-3xl border border-slate-200/80 shadow-2xl shadow-slate-100 p-8 sm:p-10 text-center my-auto"
        >
          <div className="w-20 h-20 rounded-full bg-emerald-50 border border-emerald-100 flex items-center justify-center mx-auto mb-6">
            <CheckCircle2 className="w-10 h-10 text-emerald-500" />
          </div>

          <span className="inline-block px-3 py-1 bg-magenta-50 text-magenta-600 rounded-full text-xs font-semibold tracking-wide uppercase mb-3">
            Verification Pending Review
          </span>

          <h1 className="text-2xl sm:text-3xl font-display font-bold text-slate-900 mb-3">
            Application Received!
          </h1>
          <p className="text-sm text-slate-600 mb-8 leading-relaxed">
            Thank you for submitting <strong>{formData.name}</strong> for accreditation on DermAI. Our administration team will review your Mayor's Permit, DTI/SEC, and BIR Form 2303 credentials.
          </p>

          <div className="bg-slate-50 border border-slate-100 rounded-2xl p-5 mb-8 text-left space-y-3">
            <div className="flex items-start gap-3">
              <Clock className="w-5 h-5 text-magenta-500 shrink-0 mt-0.5" />
              <div>
                <p className="text-xs font-semibold text-slate-800">Processing Timeframe</p>
                <p className="text-xs text-slate-500">Official business verification takes approximately <strong>1 to 2 business days</strong>.</p>
              </div>
            </div>
            <div className="flex items-start gap-3">
              <Mail className="w-5 h-5 text-magenta-500 shrink-0 mt-0.5" />
              <div>
                <p className="text-xs font-semibold text-slate-800">Status Updates & Next Step</p>
                <p className="text-xs text-slate-500">
                  Approval notifications will be emailed to <strong>{formData.email}</strong>. Once approved, you can log in and add your medical doctors to your roster!
                </p>
              </div>
            </div>
          </div>

          <div className="flex flex-col sm:flex-row gap-3">
            <Link
              to="/clinic"
              className="flex-1 inline-flex items-center justify-center gap-2 px-6 py-3.5 bg-magenta-500 text-white rounded-full font-semibold text-sm hover:bg-magenta-600 transition-all shadow-md shadow-magenta-500/20 active:scale-[0.98]"
            >
              Go to Clinic Portal
            </Link>
            <Link
              to="/"
              className="flex-1 inline-flex items-center justify-center gap-2 px-6 py-3.5 bg-slate-100 text-slate-700 rounded-full font-semibold text-sm hover:bg-slate-200 transition-all active:scale-[0.98]"
            >
              Back to Home
            </Link>
          </div>
        </motion.div>
      </div>
    );
  }

  // Slide animation variants
  const slideVariants = {
    enter: (dir: number) => ({
      x: dir > 0 ? 30 : -30,
      opacity: 0,
    }),
    center: {
      x: 0,
      opacity: 1,
    },
    exit: (dir: number) => ({
      x: dir > 0 ? -30 : 30,
      opacity: 0,
    }),
  };

  return (
    <div className="min-h-screen bg-white text-slate-900 flex flex-col justify-between selection:bg-magenta-500 selection:text-white relative">
      {/* SIGN-IN / CREATE ACCOUNT MODAL ON SUBMIT FOR UNAUTHENTICATED VISITORS */}
      <AnimatePresence>
        {showAuthModal && (
          <motion.div
            initial={{ opacity: 0 }}
            animate={{ opacity: 1 }}
            exit={{ opacity: 0 }}
            className="fixed inset-0 z-[9999] bg-slate-900/50 backdrop-blur-sm flex items-center justify-center p-4"
          >
            <motion.div
              initial={{ opacity: 0, scale: 0.96, y: 10 }}
              animate={{ opacity: 1, scale: 1, y: 0 }}
              exit={{ opacity: 0, scale: 0.96, y: 10 }}
              transition={{ duration: 0.2 }}
              className="w-full max-w-md bg-white rounded-3xl border border-slate-200 shadow-2xl p-6 sm:p-7 relative"
            >
              <button
                type="button"
                aria-label="Close sign-in dialog"
                onClick={() => {
                  setShowAuthModal(false);
                  setAuthModalError(null);
                  setAuthLinkSent(false);
                }}
                className="absolute top-4 right-4 p-2 rounded-full text-slate-400 hover:text-slate-700 hover:bg-slate-100 transition-colors cursor-pointer"
              >
                <X className="w-4 h-4" />
              </button>

              <div className="flex items-center gap-2.5 text-magenta-600 mb-2">
                <ShieldCheck className="w-5 h-5 text-magenta-500" />
                <span className="text-xs font-semibold uppercase tracking-wider">
                  Final Step — Verify Clinic Owner Account
                </span>
              </div>

              <h3 className="text-lg font-display font-bold text-slate-900 mb-1.5">
                Sign in or create an account to submit
              </h3>
              <p className="text-xs text-slate-600 leading-relaxed mb-4">
                {draftFilesPreserved
                  ? "Your clinic details and all 3 legal verification documents are saved safely. Sign in to attach ownership to your account and complete submission — no patient profile setup required."
                  : "Your clinic text details are saved. Sign in to attach ownership to your account — no patient profile setup required (you may need to re-select your 3 document files if redirected)."}
              </p>

              {authModalError && (
                <div className="mb-4 p-3 rounded-xl bg-rose-50 border border-rose-200 text-rose-700 text-xs flex items-start gap-2">
                  <AlertCircle className="w-4 h-4 shrink-0 mt-0.5 text-rose-500" />
                  <span>{authModalError}</span>
                </div>
              )}

              {authLinkSent ? (
                <div className="py-4 text-center space-y-3">
                  <div className="w-12 h-12 rounded-full bg-emerald-50 border border-emerald-100 flex items-center justify-center mx-auto">
                    <Mail className="w-6 h-6 text-emerald-600" />
                  </div>
                  <p className="text-sm font-semibold text-slate-900">Check your inbox</p>
                  <p className="text-xs text-slate-600 leading-relaxed">
                    We sent a sign-in link to <strong>{authEmail.trim()}</strong>. Click the link to sign in — your clinic application will resume and submit automatically.
                  </p>
                  <button
                    type="button"
                    onClick={() => setAuthLinkSent(false)}
                    className="text-xs font-semibold text-magenta-600 hover:text-magenta-700 cursor-pointer"
                  >
                    Use a different email
                  </button>
                </div>
              ) : (
                <>
                  {/* Terms & Privacy acceptance */}
                  <div className="flex items-start gap-2.5 mb-4 p-3 rounded-xl bg-slate-50 border border-slate-200/80">
                    <input
                      id="clinic-reg-auth-terms"
                      type="checkbox"
                      checked={authAgreedToTerms}
                      onChange={(e) => {
                        setAuthAgreedToTerms(e.target.checked);
                        if (e.target.checked) setAuthModalError(null);
                      }}
                      className="mt-0.5 h-4 w-4 rounded border-slate-300 text-magenta-600 focus:ring-magenta-500 cursor-pointer accent-[#85134a]"
                    />
                    <label
                      htmlFor="clinic-reg-auth-terms"
                      className="text-xs text-slate-600 leading-relaxed select-none"
                    >
                      I agree to the DermAI{" "}
                      <Link
                        to="/terms-of-service"
                        target="_blank"
                        className="font-semibold text-magenta-600 hover:text-magenta-700 underline"
                      >
                        User Agreement
                      </Link>{" "}
                      and{" "}
                      <Link
                        to="/privacy-policy"
                        target="_blank"
                        className="font-semibold text-magenta-600 hover:text-magenta-700 underline"
                      >
                        Privacy Policy
                      </Link>
                      .
                    </label>
                  </div>

                  <button
                    type="button"
                    disabled={authSubmitting}
                    onClick={handleModalGoogleSignIn}
                    className="w-full flex items-center justify-center gap-2 border border-magenta-200 bg-magenta-50/60 hover:bg-magenta-50 rounded-full py-2.5 text-sm font-semibold text-slate-800 transition-colors cursor-pointer disabled:opacity-60"
                  >
                    {authSubmitting ? (
                      <Loader2 className="w-4 h-4 animate-spin text-magenta-600" />
                    ) : (
                      <svg className="w-4 h-4" viewBox="0 0 24 24" aria-hidden="true">
                        <path fill="#4285F4" d="M23.52 12.27c0-.85-.08-1.67-.22-2.45H12v4.64h6.47c-.28 1.5-1.13 2.78-2.4 3.63v3h3.88c2.27-2.09 3.57-5.17 3.57-8.82Z" />
                        <path fill="#34A853" d="M12 24c3.24 0 5.96-1.07 7.95-2.91l-3.88-3c-1.08.72-2.46 1.15-4.07 1.15-3.13 0-5.78-2.11-6.73-4.96H1.26v3.11C3.24 21.3 7.29 24 12 24Z" />
                        <path fill="#FBBC05" d="M5.27 14.28A7.2 7.2 0 0 1 4.9 12c0-.79.14-1.56.37-2.28V6.61H1.26A11.96 11.96 0 0 0 0 12c0 1.93.46 3.76 1.26 5.39l4.01-3.11Z" />
                        <path fill="#EA4335" d="M12 4.75c1.77 0 3.35.61 4.6 1.8l3.44-3.44C17.95 1.19 15.24 0 12 0 7.29 0 3.24 2.7 1.26 6.61l4.01 3.11C6.22 6.86 8.87 4.75 12 4.75Z" />
                      </svg>
                    )}
                    Continue with Google
                  </button>

                  <div className="flex items-center gap-3 my-4">
                    <span className="flex-1 h-px bg-slate-200" />
                    <span className="text-[11px] text-slate-400">or continue with email</span>
                    <span className="flex-1 h-px bg-slate-200" />
                  </div>

                  <form onSubmit={handleModalMagicLinkSignIn} className="space-y-3">
                    <div>
                      <label
                        htmlFor="clinic-reg-auth-email"
                        className="block text-[11px] font-semibold text-slate-700 uppercase tracking-wider mb-1"
                      >
                        Account Email
                      </label>
                      <input
                        id="clinic-reg-auth-email"
                        type="email"
                        value={authEmail}
                        onChange={(e) => setAuthEmail(e.target.value)}
                        placeholder="owner@yourclinic.com"
                        className="w-full px-3.5 py-2.5 rounded-xl bg-slate-50 border border-slate-200 text-sm text-slate-900 placeholder:text-slate-400 outline-none focus:border-magenta-500 focus:ring-2 focus:ring-magenta-500/10"
                      />
                    </div>
                    <button
                      type="submit"
                      disabled={authSubmitting}
                      className="w-full py-2.5 px-4 rounded-full bg-magenta-500 hover:bg-magenta-600 text-white text-sm font-semibold transition-colors shadow-sm cursor-pointer disabled:opacity-60 flex items-center justify-center gap-2"
                    >
                      {authSubmitting ? (
                        <>
                          <Loader2 className="w-4 h-4 animate-spin" />
                          Sending Sign-In Link...
                        </>
                      ) : (
                        <>
                          Send Sign-In Link &amp; Submit
                          <ArrowRight className="w-4 h-4" />
                        </>
                      )}
                    </button>
                  </form>
                </>
              )}
            </motion.div>
          </motion.div>
        )}
      </AnimatePresence>

      {/* MINIMAL PROCESSING MODAL OVERLAY */}
      <AnimatePresence>
        {isSubmitting && (
          <motion.div
            initial={{ opacity: 0 }}
            animate={{ opacity: 1 }}
            exit={{ opacity: 0 }}
            transition={{ duration: 0.2 }}
            className="fixed inset-0 z-[9998] bg-white/90 backdrop-blur-md flex flex-col items-center justify-center p-6 select-none"
          >
            <motion.div
              initial={{ opacity: 0, scale: 0.95 }}
              animate={{ opacity: 1, scale: 1 }}
              exit={{ opacity: 0, scale: 0.95 }}
              transition={{ duration: 0.25 }}
              className="flex flex-col items-center text-center max-w-sm w-full"
            >
              {/* Subtle Breathing Logo with Ambient Ring */}
              <div className="relative mb-6 flex items-center justify-center">
                <motion.div
                  animate={{
                    scale: [1, 1.25, 1],
                    opacity: [0.25, 0.5, 0.25],
                  }}
                  transition={{
                    duration: 2.2,
                    repeat: Infinity,
                    ease: "easeInOut",
                  }}
                  className="absolute -inset-4 rounded-full bg-magenta-500/15 blur-lg pointer-events-none"
                />
                <motion.img
                  src={logo}
                  alt="DermAI Logo"
                  className="w-16 h-16 object-contain relative z-10"
                  animate={{
                    scale: [0.96, 1.04, 0.96],
                  }}
                  transition={{
                    duration: 2,
                    repeat: Infinity,
                    ease: "easeInOut",
                  }}
                />
              </div>

              {/* Minimal Status Text */}
              <h3 className="text-base font-display font-bold text-slate-900 mb-1">
                Processing Legal Verification
              </h3>
              <p className="text-xs text-slate-500 font-medium mb-6 min-h-[1.25rem] transition-all">
                {submitStatus || "Securing and uploading documents..."}
              </p>

              {/* Minimal Hairline Progress Indicator */}
              <div className="w-48 h-1 bg-slate-100 rounded-full overflow-hidden relative">
                <motion.div
                  className="absolute top-0 bottom-0 left-0 bg-gradient-to-r from-magenta-400 via-magenta-600 to-pink-500 rounded-full"
                  animate={{
                    width: ["20%", "75%", "92%"],
                    x: ["0%", "20%", "0%"],
                  }}
                  transition={{
                    duration: 2.5,
                    repeat: Infinity,
                    ease: "easeInOut",
                  }}
                />
              </div>

              <span className="text-[11px] text-slate-400 mt-4">
                Please keep this window open
              </span>
            </motion.div>
          </motion.div>
        )}
      </AnimatePresence>

      {/* Main Form Container */}
      <main className="max-w-3xl w-full mx-auto px-4 py-8 sm:py-12">
        {/* Page Header */}
        <div className="text-center mb-10">
          <h1 className="text-3xl sm:text-4xl font-display font-bold text-slate-900 mb-2">
            Clinic Verification Form
          </h1>
          <p className="text-slate-500 text-sm">
            Register your clinic facility, upload legal business permits, and get verified on DermAI
          </p>
        </div>

        {/* 3-STEP HORIZONTAL STEPPER */}
        <div className="w-full mb-12 px-2 sm:px-6">
          <div className="grid grid-cols-3 relative">
            {STEPS.map((step, idx) => {
              const isCompleted = currentStep > step.id;
              const isCurrent = currentStep === step.id;

              return (
                <div key={step.id} className="relative flex flex-col items-center text-center">
                  {/* Connector Line to next step */}
                  {idx < STEPS.length - 1 && (
                    <div className="absolute top-4 left-[50%] right-[-50%] h-[2px] -z-0">
                      {isCompleted ? (
                        <div className="h-full bg-magenta-500 w-full rounded-full transition-all duration-300" />
                      ) : isCurrent ? (
                        <div className="h-full bg-slate-100 w-full rounded-full overflow-hidden">
                          <div className="h-full bg-magenta-500 w-1/2 rounded-full" />
                        </div>
                      ) : (
                        <div className="h-full bg-slate-200 w-full rounded-full" />
                      )}
                    </div>
                  )}

                  {/* Step Circle */}
                  <button
                    type="button"
                    onClick={() => handleGoToStep(step.id)}
                    className="relative z-10 flex items-center justify-center cursor-pointer transition-all mb-3.5 focus:outline-none"
                    aria-label={`Go to step ${step.id}`}
                  >
                    {isCompleted ? (
                      <div className="w-8 h-8 rounded-full bg-magenta-500 flex items-center justify-center text-white shadow-sm transition-transform hover:scale-105">
                        <Check className="w-4 h-4 stroke-[3]" />
                      </div>
                    ) : isCurrent ? (
                      <div className="w-8 h-8 rounded-full border-2 border-magenta-500 bg-white flex items-center justify-center shadow-sm transition-transform hover:scale-105">
                        <div className="w-3.5 h-3.5 rounded-full bg-magenta-500" />
                      </div>
                    ) : (
                      <div className="w-8 h-8 rounded-full bg-slate-100 transition-transform hover:scale-105" />
                    )}
                  </button>

                  {/* Step Text Labels */}
                  <div className="w-full px-1">
                    <p
                      className={`text-[10px] sm:text-[11px] font-semibold uppercase tracking-widest ${
                        isCurrent || isCompleted ? "text-magenta-500" : "text-slate-400"
                      }`}
                    >
                      STEP {step.id}
                    </p>
                    <p
                      className={`text-xs sm:text-sm font-display font-bold mt-0.5 leading-snug ${
                        isCurrent || isCompleted ? "text-slate-900" : "text-slate-500"
                      }`}
                    >
                      {step.title}
                    </p>
                    <p
                      className={`text-[11px] sm:text-xs mt-1 font-semibold ${
                        isCompleted
                          ? "text-magenta-600"
                          : isCurrent
                          ? "text-magenta-500"
                          : "text-slate-400 font-normal"
                      }`}
                    >
                      {isCompleted ? "Completed" : isCurrent ? "In Progress" : "Pending"}
                    </p>
                  </div>
                </div>
              );
            })}
          </div>
        </div>

        {/* Restored Draft Notice after Authentication */}
        {draftRestoredNotice && (
          <div
            role="status"
            className="mb-6 p-4 rounded-2xl bg-emerald-50 border border-emerald-200 flex items-start gap-3 text-emerald-800 text-xs font-medium shadow-sm"
          >
            <CheckCircle2 className="w-4 h-4 shrink-0 mt-0.5 text-emerald-600" />
            <div className="flex-1">
              <p>{draftRestoredNotice}</p>
            </div>
            <button
              type="button"
              onClick={() => setDraftRestoredNotice(null)}
              className="text-emerald-500 hover:text-emerald-700 cursor-pointer"
            >
              <X className="w-4 h-4" />
            </button>
          </div>
        )}

        {/* Global Error Alert */}
        {errorMessage && (
          <motion.div
            initial={{ opacity: 0, y: -8 }}
            animate={{ opacity: 1, y: 0 }}
            className="mb-6 p-4 rounded-2xl bg-rose-50 border border-rose-200 flex items-start gap-3 text-rose-700 text-xs font-medium shadow-sm"
          >
            <AlertCircle className="w-4 h-4 shrink-0 mt-0.5 text-rose-500" />
            <div className="flex-1">
              <p className="font-semibold mb-0.5">
                {errorKind === "auth"
                  ? "Account sign-in required:"
                  : errorKind === "session"
                  ? "Unable to verify your session:"
                  : errorKind === "submission"
                  ? "Registration submission failed:"
                  : "Please check the required information:"}
              </p>
              <p>{errorMessage}</p>
              {errorKind === "auth" && (
                <Link
                  to="/login"
                  state={{ from: "/register-clinic" }}
                  className="inline-flex items-center gap-1 mt-2 font-semibold text-magenta-700 underline underline-offset-2 hover:text-magenta-800"
                >
                  Sign in to your DermAI account
                  <ArrowRight className="w-3 h-3" />
                </Link>
              )}
            </div>
            <button
              type="button"
              onClick={clearError}
              className="text-rose-400 hover:text-rose-600 cursor-pointer"
            >
              <X className="w-4 h-4" />
            </button>
          </motion.div>
        )}

        {/* MULTI-STEP CARD CONTAINER */}
        <div className="bg-white rounded-3xl border border-slate-200/80 shadow-sm overflow-hidden">
          <form onSubmit={handleRegister} className="p-6 sm:p-8">
            <AnimatePresence mode="wait" custom={direction}>
              {/* =================================================================== */}
              {/* STEP 1: CLINIC IDENTITY & CONTACT */}
              {/* =================================================================== */}
              {currentStep === 1 && (
                <motion.div
                  key="step-1"
                  custom={direction}
                  variants={slideVariants}
                  initial="enter"
                  animate="center"
                  exit="exit"
                  transition={{ duration: 0.25 }}
                  className="space-y-6"
                >
                  <div className="border-b border-slate-100 pb-4">
                    <div className="flex items-center gap-2.5 text-magenta-600 mb-1">
                      <Building2 className="w-5 h-5 text-magenta-500" />
                      <h2 className="text-lg sm:text-xl font-display font-bold text-slate-900">
                        Clinic Profile & Identity
                      </h2>
                    </div>
                    <p className="text-xs text-slate-500">
                      Provide your official clinic brand name, public contact information, and logo.
                    </p>
                  </div>

                  {/* Clinic Logo */}
                  <div>
                    <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                      Clinic Logo (Optional)
                    </label>
                    <input
                      ref={logoInputRef}
                      type="file"
                      accept="image/png,image/jpeg,image/webp,image/jpg"
                      className="hidden"
                      onChange={handleLogoChange}
                    />
                    {logoPreview ? (
                      <div className="flex items-center gap-4 p-3.5 bg-slate-50 border border-slate-200 rounded-2xl">
                        <img
                          src={logoPreview}
                          alt="Clinic logo preview"
                          className="w-16 h-16 rounded-xl object-cover border border-slate-200 bg-white"
                        />
                        <div className="flex-1 min-w-0">
                          <p className="text-xs font-bold text-slate-900 truncate">
                            {logoFile?.name || "Clinic Logo"}
                          </p>
                          <p className="text-[11px] text-slate-400">
                            {logoFile ? formatFileSize(logoFile.size) : "Ready"}
                          </p>
                        </div>
                        <div className="flex items-center gap-2">
                          <button
                            type="button"
                            onClick={() => logoInputRef.current?.click()}
                            className="text-xs font-semibold text-magenta-600 hover:text-magenta-700 px-3 py-1.5 rounded-lg hover:bg-magenta-50 transition-colors cursor-pointer"
                          >
                            Replace
                          </button>
                          <button
                            type="button"
                            onClick={clearLogo}
                            className="p-1.5 rounded-lg border border-slate-200 hover:bg-rose-50 hover:text-rose-600 text-slate-400 transition-colors cursor-pointer"
                          >
                            <X className="w-4 h-4" />
                          </button>
                        </div>
                      </div>
                    ) : (
                      <button
                        type="button"
                        onClick={() => logoInputRef.current?.click()}
                        className="w-full flex items-center justify-center gap-3 p-5 rounded-2xl border-2 border-dashed border-slate-200 bg-slate-50/50 hover:bg-magenta-50/30 hover:border-magenta-400 transition-all text-slate-500 group cursor-pointer"
                      >
                        <div className="w-10 h-10 rounded-xl bg-white border border-slate-200 flex items-center justify-center group-hover:border-magenta-300 transition-colors">
                          <ImagePlus className="w-5 h-5 text-slate-400 group-hover:text-magenta-600 transition-colors" />
                        </div>
                        <div className="text-left">
                          <span className="block text-xs font-semibold text-slate-900 group-hover:text-magenta-600">
                            Click to upload clinic logo
                          </span>
                          <span className="block text-[11px] text-slate-400">
                            PNG, JPG, WEBP up to 5 MB
                          </span>
                        </div>
                      </button>
                    )}
                  </div>

                  {/* Clinic Name */}
                  <div>
                    <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                      Clinic Business Name <span className="text-rose-500">*</span>
                    </label>
                    <input
                      type="text"
                      required
                      value={formData.name}
                      onChange={(e) => setFormData({ ...formData, name: e.target.value })}
                      placeholder="e.g., Cebu Skin & Laser Center"
                      className="w-full px-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 placeholder:text-slate-400 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all"
                    />
                  </div>

                  {/* Contact Info (2-col) */}
                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                    <div>
                      <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                        Clinic Email <span className="text-rose-500">*</span>
                      </label>
                      <div className="relative">
                        <Mail className="w-4 h-4 text-slate-400 absolute left-3.5 top-3.5 pointer-events-none" />
                        <input
                          type="email"
                          required
                          value={formData.email}
                          onChange={(e) => setFormData({ ...formData, email: e.target.value })}
                          placeholder="clinic@example.com"
                          className="w-full pl-10 pr-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 placeholder:text-slate-400 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all"
                        />
                      </div>
                    </div>

                    <div>
                      <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                        Phone / Contact Number (11 digits) <span className="text-rose-500">*</span>
                      </label>
                      <div className="relative">
                        <Phone className="w-4 h-4 text-slate-400 absolute left-3.5 top-3.5 pointer-events-none" />
                        <input
                          type="tel"
                          required
                          maxLength={11}
                          value={formData.phone}
                          onChange={(e) =>
                            setFormData({
                              ...formData,
                              phone: e.target.value.replace(/\D/g, "").slice(0, 11),
                            })
                          }
                          placeholder="09171234567"
                          className="w-full pl-10 pr-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 placeholder:text-slate-400 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all"
                        />
                      </div>
                    </div>
                  </div>

                  {/* Specialization & Consultation Fee (2-col) */}
                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                    <div>
                      <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                        Primary Specialization <span className="text-rose-500">*</span>
                      </label>
                      <select
                        required
                        value={formData.specialization}
                        onChange={(e) => setFormData({ ...formData, specialization: e.target.value })}
                        className="w-full px-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 outline-none focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 transition-all cursor-pointer"
                      >
                        {specializations.map((s) => (
                          <option key={s} value={s}>
                            {s}
                          </option>
                        ))}
                      </select>
                    </div>

                    <div>
                      <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                        Standard Consultation Fee (₱)
                      </label>
                      <div className="flex items-center border border-slate-200 rounded-xl overflow-hidden bg-white focus-within:border-magenta-500 focus-within:ring-4 focus-within:ring-magenta-500/10 transition-all">
                        <span className="px-3.5 py-3 text-sm text-slate-700 bg-slate-50 border-r border-slate-200 font-bold select-none">
                          ₱
                        </span>
                        <input
                          type="number"
                          min={0}
                          value={formData.consultationFee}
                          onChange={(e) => setFormData({ ...formData, consultationFee: e.target.value })}
                          placeholder="500"
                          className="w-full px-3 py-3 text-sm text-slate-900 placeholder:text-slate-400 bg-transparent outline-none"
                        />
                      </div>
                    </div>
                  </div>
                </motion.div>
              )}

              {/* =================================================================== */}
              {/* STEP 2: LOCATION, HOURS & SERVICES */}
              {/* =================================================================== */}
              {currentStep === 2 && (
                <motion.div
                  key="step-2"
                  custom={direction}
                  variants={slideVariants}
                  initial="enter"
                  animate="center"
                  exit="exit"
                  transition={{ duration: 0.25 }}
                  className="space-y-6"
                >
                  <div className="border-b border-slate-100 pb-4">
                    <div className="flex items-center gap-2.5 text-magenta-600 mb-1">
                      <MapPin className="w-5 h-5 text-magenta-500" />
                      <h2 className="text-lg sm:text-xl font-display font-bold text-slate-900">
                        Location & Operating Schedule
                      </h2>
                    </div>
                    <p className="text-xs text-slate-500">
                      Set your clinic address, map pinpoint, and operating hours for patient discovery.
                    </p>
                  </div>

                  {/* Address */}
                  <div>
                    <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                      Complete Address in Cebu <span className="text-rose-500">*</span>
                    </label>
                    <input
                      type="text"
                      required
                      value={formData.address}
                      onChange={(e) => setFormData({ ...formData, address: e.target.value })}
                      placeholder="e.g., Unit 302 Medical Arts Bldg, Gov. M. Cuenco Ave, Cebu City"
                      className="w-full px-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 placeholder:text-slate-400 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all"
                    />
                  </div>

                  {/* Interactive Map Location Picker */}
                  <div className="rounded-2xl border border-slate-200 bg-slate-50/50 p-4">
                    <div className="flex items-center justify-between mb-2">
                      <span className="text-xs font-semibold text-slate-900 flex items-center gap-1.5">
                        <MapPin className="w-4 h-4 text-magenta-600" />
                        Exact Map Coordinates Pin
                      </span>
                      {formData.latitude && formData.longitude && (
                        <span className="text-[11px] font-semibold text-emerald-700 bg-emerald-50 px-2 py-0.5 rounded-md border border-emerald-200">
                          Pin Set ({formData.latitude.toFixed(4)}, {formData.longitude.toFixed(4)})
                        </span>
                      )}
                    </div>
                    <p className="text-xs text-slate-500 mb-3">
                      Search for your landmark or click on the map below to pinpoint your clinic location:
                    </p>
                    <LocationPickerMap
                      latitude={formData.latitude}
                      longitude={formData.longitude}
                      onChange={(lat, lng, addressSuggestion) => {
                        setFormData((prev) => ({
                          ...prev,
                          latitude: lat,
                          longitude: lng,
                          address: addressSuggestion || prev.address,
                        }));
                      }}
                    />
                  </div>

                  {/* Operating Days & Hours */}
                  <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
                    <div>
                      <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                        Operating Days <span className="text-rose-500">*</span>
                      </label>
                      <input
                        type="text"
                        required
                        value={formData.operatingDays}
                        onChange={(e) => setFormData({ ...formData, operatingDays: e.target.value })}
                        placeholder="Monday - Saturday"
                        className="w-full px-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 placeholder:text-slate-400 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all"
                      />
                    </div>
                    <div>
                      <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                        Opening Time <span className="text-rose-500">*</span>
                      </label>
                      <div className="relative">
                        <Clock className="w-4 h-4 text-slate-400 absolute left-3.5 top-3.5 pointer-events-none" />
                        <select
                          required
                          value={formData.openTime}
                          onChange={(e) => setFormData({ ...formData, openTime: e.target.value })}
                          className="w-full pl-10 pr-4 py-3 rounded-xl border border-slate-200 bg-white text-sm font-semibold text-slate-900 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all cursor-pointer"
                        >
                          {TIME_SLOT_OPTIONS.map((opt) => (
                            <option key={opt.value} value={opt.value}>
                              {opt.label}
                            </option>
                          ))}
                        </select>
                      </div>
                    </div>
                    <div>
                      <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                        Closing Time <span className="text-rose-500">*</span>
                      </label>
                      <div className="relative">
                        <Clock className="w-4 h-4 text-slate-400 absolute left-3.5 top-3.5 pointer-events-none" />
                        <select
                          required
                          value={formData.closeTime}
                          onChange={(e) => setFormData({ ...formData, closeTime: e.target.value })}
                          className="w-full pl-10 pr-4 py-3 rounded-xl border border-slate-200 bg-white text-sm font-semibold text-slate-900 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all cursor-pointer"
                        >
                          {TIME_SLOT_OPTIONS.map((opt) => (
                            <option key={opt.value} value={opt.value}>
                              {opt.label}
                            </option>
                          ))}
                        </select>
                      </div>
                    </div>
                  </div>

                  {/* Services Offered */}
                  <div>
                    <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                      Clinical Services & Treatments Offered
                    </label>
                    <p className="text-[11px] text-slate-400 mb-2">
                      Click tags to quickly add or type custom services separated by commas:
                    </p>

                    <div className="flex flex-wrap gap-1.5 mb-3">
                      {popularServices.map((srv) => {
                        const isSelected = formData.servicesOffered
                          .split(",")
                          .map((s) => s.trim().toLowerCase())
                          .includes(srv.toLowerCase());
                        return (
                          <button
                            type="button"
                            key={srv}
                            onClick={() => togglePopularService(srv)}
                            className={`text-xs px-2.5 py-1 rounded-lg border transition-all cursor-pointer ${
                              isSelected
                                ? "bg-magenta-50 border-magenta-300 text-magenta-700 font-semibold shadow-xs"
                                : "bg-slate-50 border-slate-200 text-slate-700 hover:bg-magenta-50/50 hover:border-magenta-200 hover:text-magenta-700"
                            }`}
                          >
                            {isSelected ? "✓ " : "+ "}
                            {srv}
                          </button>
                        );
                      })}
                    </div>

                    <textarea
                      value={formData.servicesOffered}
                      onChange={(e) => setFormData({ ...formData, servicesOffered: e.target.value })}
                      placeholder="e.g., Acne Treatment, Laser Therapy, Chemical Peel, Mole Removal"
                      rows={2}
                      className="w-full px-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 placeholder:text-slate-400 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all resize-none"
                    />
                  </div>

                  {/* Description */}
                  <div>
                    <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                      About the Clinic (Optional)
                    </label>
                    <textarea
                      value={formData.description}
                      onChange={(e) => setFormData({ ...formData, description: e.target.value })}
                      placeholder="Briefly describe your clinical facility, cutting-edge equipment, or patient care philosophy."
                      rows={2}
                      className="w-full px-4 py-3 rounded-xl border border-slate-200 bg-white text-sm text-slate-900 placeholder:text-slate-400 focus:border-magenta-500 focus:ring-4 focus:ring-magenta-500/10 outline-none transition-all resize-none"
                    />
                  </div>
                </motion.div>
              )}

              {/* =================================================================== */}
              {/* STEP 3: LEGAL BUSINESS DOCUMENTS & GALLERY */}
              {/* =================================================================== */}
              {currentStep === 3 && (
                <motion.div
                  key="step-3"
                  custom={direction}
                  variants={slideVariants}
                  initial="enter"
                  animate="center"
                  exit="exit"
                  transition={{ duration: 0.25 }}
                  className="space-y-6"
                >
                  <div className="border-b border-slate-100 pb-4">
                    <div className="flex items-center gap-2.5 text-magenta-600 mb-1">
                      <FileBadge className="w-5 h-5 text-magenta-500" />
                      <h2 className="text-lg sm:text-xl font-display font-bold text-slate-900">
                        Legal Business Documents & Review
                      </h2>
                    </div>
                    <p className="text-xs text-slate-500">
                      Upload your official business permits (PDF or photo) to verify your clinic legitimacy.
                    </p>
                  </div>

                  {/* 1. Mayor's / Business Permit (Required) */}
                  <div>
                    <div className="flex items-center justify-between mb-2">
                      <label className="block text-xs font-semibold text-slate-700">
                        1. Mayor's / Business Permit <span className="text-rose-500">*</span>
                      </label>
                      {businessPermit && !docErrors.businessPermit && (
                        <span className="text-[11px] font-semibold text-slate-600 flex items-center gap-1">
                          <FileCheck className="w-3.5 h-3.5 text-magenta-600" /> Selected — uploads on submit
                        </span>
                      )}
                    </div>

                    <input
                      ref={permitInputRef}
                      type="file"
                      accept=".pdf,image/png,image/jpeg,image/webp,image/jpg"
                      className="hidden"
                      onChange={handlePermitChange}
                    />

                    {businessPermit ? (
                      <div
                        className={`flex items-center justify-between p-3.5 rounded-2xl border ${
                          docErrors.businessPermit
                            ? "bg-rose-50/40 border-rose-300"
                            : "bg-slate-50 border-slate-200"
                        }`}
                      >
                        <div className="flex items-center gap-3 overflow-hidden">
                          <div className="w-10 h-10 rounded-xl bg-white flex items-center justify-center border border-slate-200 shrink-0">
                            {businessPermit.isPdf ? (
                              <FileText className="w-5 h-5 text-rose-500" />
                            ) : (
                              <FileCheck className="w-5 h-5 text-magenta-600" />
                            )}
                          </div>
                          <div className="truncate">
                            <p className="text-xs font-semibold text-slate-900 truncate">
                              {businessPermit.name}
                            </p>
                            <p className="text-[11px] text-slate-400">
                              {formatFileSize(businessPermit.size)} • {businessPermit.isPdf ? "PDF Document" : "Image File"}
                            </p>
                          </div>
                        </div>
                        <div className="flex items-center gap-2 shrink-0 ml-2">
                          <button
                            type="button"
                            onClick={() => permitInputRef.current?.click()}
                            className="text-xs font-semibold text-magenta-600 hover:text-magenta-700 px-2.5 py-1 rounded-lg hover:bg-magenta-50 transition-colors cursor-pointer"
                          >
                            Replace
                          </button>
                          <button
                            type="button"
                            onClick={clearPermit}
                            className="p-1.5 rounded-lg border border-slate-200 hover:bg-rose-50 hover:text-rose-600 text-slate-400 transition-colors cursor-pointer"
                          >
                            <X className="w-3.5 h-3.5" />
                          </button>
                        </div>
                      </div>
                    ) : (
                      <div
                        onClick={() => permitInputRef.current?.click()}
                        onDragOver={(e: DragEvent) => e.preventDefault()}
                        onDrop={(e: DragEvent) => {
                          e.preventDefault();
                          const f = e.dataTransfer.files?.[0];
                          if (f) processDocumentFile(f, "businessPermit", setBusinessPermit, permitInputRef);
                        }}
                        className={`border-2 border-dashed rounded-2xl p-4 text-center cursor-pointer transition-all group ${
                          docErrors.businessPermit
                            ? "border-rose-300 bg-rose-50/40 hover:border-rose-400"
                            : "border-slate-200 bg-slate-50/50 hover:border-magenta-400 hover:bg-magenta-50/30"
                        }`}
                      >
                        <Upload className="w-6 h-6 text-slate-400 mx-auto mb-1.5 group-hover:text-magenta-600 transition-colors" />
                        <p className="text-xs font-semibold text-slate-900 group-hover:text-magenta-600">
                          Click or drag & drop Mayor's / Business Permit
                        </p>
                        <p className="text-[11px] text-slate-400 mt-0.5">
                          PDF, PNG, JPG, WEBP up to 10 MB
                        </p>
                      </div>
                    )}
                    {docErrors.businessPermit && (
                      <p role="alert" className="mt-1.5 flex items-start gap-1.5 text-xs font-medium text-rose-600">
                        <AlertCircle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                        <span>{docErrors.businessPermit}</span>
                      </p>
                    )}
                  </div>

                  {/* 2. DTI Certificate or SEC Registration (Required) */}
                  <div>
                    <div className="flex items-center justify-between mb-2">
                      <label className="block text-xs font-semibold text-slate-700">
                        2. DTI Certificate (Sole Proprietor) or SEC Registration (Corporation) <span className="text-rose-500">*</span>
                      </label>
                      {dtiSecDoc && !docErrors.dtiSec && (
                        <span className="text-[11px] font-semibold text-slate-600 flex items-center gap-1">
                          <FileCheck className="w-3.5 h-3.5 text-magenta-600" /> Selected — uploads on submit
                        </span>
                      )}
                    </div>

                    <input
                      ref={dtiSecInputRef}
                      type="file"
                      accept=".pdf,image/png,image/jpeg,image/webp,image/jpg"
                      className="hidden"
                      onChange={handleDtiSecChange}
                    />

                    {dtiSecDoc ? (
                      <div
                        className={`flex items-center justify-between p-3.5 rounded-2xl border ${
                          docErrors.dtiSec
                            ? "bg-rose-50/40 border-rose-300"
                            : "bg-slate-50 border-slate-200"
                        }`}
                      >
                        <div className="flex items-center gap-3 overflow-hidden">
                          <div className="w-10 h-10 rounded-xl bg-white flex items-center justify-center border border-slate-200 shrink-0">
                            {dtiSecDoc.isPdf ? (
                              <FileText className="w-5 h-5 text-rose-500" />
                            ) : (
                              <ShieldCheck className="w-5 h-5 text-magenta-600" />
                            )}
                          </div>
                          <div className="truncate">
                            <p className="text-xs font-semibold text-slate-900 truncate">
                              {dtiSecDoc.name}
                            </p>
                            <p className="text-[11px] text-slate-400">
                              {formatFileSize(dtiSecDoc.size)} • {dtiSecDoc.isPdf ? "PDF Document" : "Image File"}
                            </p>
                          </div>
                        </div>
                        <div className="flex items-center gap-2 shrink-0 ml-2">
                          <button
                            type="button"
                            onClick={() => dtiSecInputRef.current?.click()}
                            className="text-xs font-semibold text-magenta-600 hover:text-magenta-700 px-2.5 py-1 rounded-lg hover:bg-magenta-50 transition-colors cursor-pointer"
                          >
                            Replace
                          </button>
                          <button
                            type="button"
                            onClick={clearDtiSec}
                            className="p-1.5 rounded-lg border border-slate-200 hover:bg-rose-50 hover:text-rose-600 text-slate-400 transition-colors cursor-pointer"
                          >
                            <X className="w-3.5 h-3.5" />
                          </button>
                        </div>
                      </div>
                    ) : (
                      <div
                        onClick={() => dtiSecInputRef.current?.click()}
                        onDragOver={(e: DragEvent) => e.preventDefault()}
                        onDrop={(e: DragEvent) => {
                          e.preventDefault();
                          const f = e.dataTransfer.files?.[0];
                          if (f) processDocumentFile(f, "dtiSec", setDtiSecDoc, dtiSecInputRef);
                        }}
                        className={`border-2 border-dashed rounded-2xl p-4 text-center cursor-pointer transition-all group ${
                          docErrors.dtiSec
                            ? "border-rose-300 bg-rose-50/40 hover:border-rose-400"
                            : "border-slate-200 bg-slate-50/50 hover:border-magenta-400 hover:bg-magenta-50/30"
                        }`}
                      >
                        <Upload className="w-6 h-6 text-slate-400 mx-auto mb-1.5 group-hover:text-magenta-600 transition-colors" />
                        <p className="text-xs font-semibold text-slate-900 group-hover:text-magenta-600">
                          Click or drag & drop DTI Certificate or SEC Registration
                        </p>
                        <p className="text-[11px] text-slate-400 mt-0.5">
                          PDF, PNG, JPG, WEBP up to 10 MB
                        </p>
                      </div>
                    )}
                    {docErrors.dtiSec && (
                      <p role="alert" className="mt-1.5 flex items-start gap-1.5 text-xs font-medium text-rose-600">
                        <AlertCircle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                        <span>{docErrors.dtiSec}</span>
                      </p>
                    )}
                  </div>

                  {/* 3. BIR Certificate of Registration (Form 2303) (Required) */}
                  <div>
                    <div className="flex items-center justify-between mb-2">
                      <label className="block text-xs font-semibold text-slate-700">
                        3. BIR Certificate of Registration (Form 2303) <span className="text-rose-500">*</span>
                      </label>
                      {birDoc && !docErrors.bir && (
                        <span className="text-[11px] font-semibold text-slate-600 flex items-center gap-1">
                          <FileCheck className="w-3.5 h-3.5 text-magenta-600" /> Selected — uploads on submit
                        </span>
                      )}
                    </div>

                    <input
                      ref={birInputRef}
                      type="file"
                      accept=".pdf,image/png,image/jpeg,image/webp,image/jpg"
                      className="hidden"
                      onChange={handleBirChange}
                    />

                    {birDoc ? (
                      <div
                        className={`flex items-center justify-between p-3.5 rounded-2xl border ${
                          docErrors.bir
                            ? "bg-rose-50/40 border-rose-300"
                            : "bg-slate-50 border-slate-200"
                        }`}
                      >
                        <div className="flex items-center gap-3 overflow-hidden">
                          <div className="w-10 h-10 rounded-xl bg-white flex items-center justify-center border border-slate-200 shrink-0">
                            {birDoc.isPdf ? (
                              <FileText className="w-5 h-5 text-rose-500" />
                            ) : (
                              <FileCheck className="w-5 h-5 text-emerald-600" />
                            )}
                          </div>
                          <div className="truncate">
                            <p className="text-xs font-semibold text-slate-900 truncate">
                              {birDoc.name}
                            </p>
                            <p className="text-[11px] text-slate-400">
                              {formatFileSize(birDoc.size)} • {birDoc.isPdf ? "PDF Document" : "Image File"}
                            </p>
                          </div>
                        </div>
                        <div className="flex items-center gap-2 shrink-0 ml-2">
                          <button
                            type="button"
                            onClick={() => birInputRef.current?.click()}
                            className="text-xs font-semibold text-magenta-600 hover:text-magenta-700 px-2.5 py-1 rounded-lg hover:bg-magenta-50 transition-colors cursor-pointer"
                          >
                            Replace
                          </button>
                          <button
                            type="button"
                            onClick={clearBir}
                            className="p-1.5 rounded-lg border border-slate-200 hover:bg-rose-50 hover:text-rose-600 text-slate-400 transition-colors cursor-pointer"
                          >
                            <X className="w-3.5 h-3.5" />
                          </button>
                        </div>
                      </div>
                    ) : (
                      <div
                        onClick={() => birInputRef.current?.click()}
                        onDragOver={(e: DragEvent) => e.preventDefault()}
                        onDrop={(e: DragEvent) => {
                          e.preventDefault();
                          const f = e.dataTransfer.files?.[0];
                          if (f) processDocumentFile(f, "bir", setBirDoc, birInputRef);
                        }}
                        className={`border-2 border-dashed rounded-2xl p-4 text-center cursor-pointer transition-all group ${
                          docErrors.bir
                            ? "border-rose-300 bg-rose-50/40 hover:border-rose-400"
                            : "border-slate-200 bg-slate-50/50 hover:border-magenta-400 hover:bg-magenta-50/30"
                        }`}
                      >
                        <Upload className="w-6 h-6 text-slate-400 mx-auto mb-1.5 group-hover:text-magenta-600 transition-colors" />
                        <p className="text-xs font-semibold text-slate-900 group-hover:text-magenta-600">
                          Click or drag & drop BIR 2303 Certificate
                        </p>
                        <p className="text-[11px] text-slate-400 mt-0.5">
                          PDF, PNG, JPG, WEBP up to 10 MB
                        </p>
                      </div>
                    )}
                    {docErrors.bir && (
                      <p role="alert" className="mt-1.5 flex items-start gap-1.5 text-xs font-medium text-rose-600">
                        <AlertCircle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                        <span>{docErrors.bir}</span>
                      </p>
                    )}
                  </div>

                  {/* 4. Clinic Facility Photos Gallery */}
                  <div>
                    <div className="flex items-center justify-between mb-2">
                      <label className="block text-xs font-semibold text-slate-700">
                        4. Facility & Clinic Gallery Photos ({clinicPhotos.length}/5)
                      </label>
                      <span className="text-[11px] text-slate-400">
                        Optional (PNG, JPG up to 5)
                      </span>
                    </div>

                    <input
                      ref={photosInputRef}
                      type="file"
                      accept="image/png,image/jpeg,image/webp,image/jpg"
                      multiple
                      className="hidden"
                      onChange={handlePhotosChange}
                    />

                    <div className="grid grid-cols-3 sm:grid-cols-5 gap-2.5">
                      {clinicPhotos.map((photo, index) => (
                        <div
                          key={photo.id}
                          className="relative aspect-square rounded-2xl overflow-hidden border border-slate-200 bg-slate-100 group shadow-xs"
                        >
                          <img
                            src={photo.dataUrl}
                            alt={`Clinic photo ${index + 1}`}
                            className="w-full h-full object-cover"
                          />
                          <div className="absolute inset-0 bg-black/40 opacity-0 group-hover:opacity-100 transition-opacity flex items-center justify-center">
                            <button
                              type="button"
                              onClick={() => removePhoto(photo.id)}
                              className="p-1.5 bg-rose-500 text-white rounded-full hover:bg-rose-600 transition-colors shadow-sm cursor-pointer"
                            >
                              <X className="w-3.5 h-3.5" />
                            </button>
                          </div>
                          <span className="absolute bottom-1 left-1 px-1.5 py-0.5 bg-black/60 text-white text-[9px] font-bold rounded">
                            #{index + 1}
                          </span>
                        </div>
                      ))}

                      {clinicPhotos.length < 5 && (
                        <button
                          type="button"
                          onClick={() => photosInputRef.current?.click()}
                          className="aspect-square rounded-2xl border-2 border-dashed border-slate-200 bg-slate-50/50 hover:bg-magenta-50/30 hover:border-magenta-400 flex flex-col items-center justify-center text-slate-400 hover:text-magenta-600 transition-all gap-1 cursor-pointer group"
                        >
                          <Plus className="w-5 h-5 group-hover:scale-110 transition-transform" />
                          <span className="text-[10px] font-bold">Add Photo</span>
                        </button>
                      )}
                    </div>
                  </div>

                  {/* Summary Recap Card */}
                  <div className="rounded-2xl bg-slate-50 border border-slate-200/80 p-5 space-y-3">
                    <p className="text-xs font-display font-bold text-slate-900 uppercase tracking-wider">
                      Application Summary Review
                    </p>
                    <div className="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-2.5 text-xs">
                      <div>
                        <span className="text-slate-400 block text-[11px]">Clinic Business Name:</span>
                        <span className="font-semibold text-slate-900">{formData.name || "—"}</span>
                      </div>
                      <div>
                        <span className="text-slate-400 block text-[11px]">Specialization:</span>
                        <span className="font-semibold text-slate-900">{formData.specialization}</span>
                      </div>
                      <div>
                        <span className="text-slate-400 block text-[11px]">Official Email & Phone:</span>
                        <span className="font-semibold text-slate-900">{formData.phone} • {formData.email}</span>
                      </div>
                      <div>
                        <span className="text-slate-400 block text-[11px]">Operating Hours:</span>
                        <span className="font-semibold text-slate-900">
                          {formData.operatingDays} ({formatTime12h(formData.openTime)} – {formatTime12h(formData.closeTime)})
                        </span>
                      </div>
                      <div className="sm:col-span-2">
                        <span className="text-slate-400 block text-[11px]">Complete Address:</span>
                        <span className="font-semibold text-slate-900">{formData.address || "—"}</span>
                      </div>
                    </div>
                  </div>

                  {/* Review Notice */}
                  <div className="rounded-xl bg-magenta-50/70 border border-magenta-100 p-3.5 flex items-start gap-2.5 text-xs text-slate-700">
                    <Clock className="w-4 h-4 text-magenta-500 shrink-0 mt-0.5" />
                    <p>
                      By submitting this registration, you confirm that all entered details and business documents are authentic. Once approved, you can log in to add your medical doctors and manage patient bookings.
                    </p>
                  </div>
                </motion.div>
              )}
            </AnimatePresence>

            {/* ACTION FOOTER CONTROLS */}
            <div className="pt-8 mt-8 border-t border-slate-100 flex items-center justify-between gap-3">
              {currentStep > 1 ? (
                <button
                  type="button"
                  onClick={handlePrevStep}
                  disabled={isSubmitting}
                  className="inline-flex items-center gap-2 px-5 py-3.5 rounded-full border-2 border-slate-200 text-slate-700 font-semibold text-sm hover:bg-slate-50 transition-all cursor-pointer active:scale-[0.96]"
                >
                  <ArrowLeft className="w-4 h-4" />
                  Back
                </button>
              ) : (
                <div />
              )}

              {currentStep < 3 ? (
                <button
                  key="register-clinic-next-step"
                  type="button"
                  onClick={handleNextStep}
                  className="inline-flex items-center gap-2 px-6 py-3.5 rounded-full bg-magenta-500 text-white font-semibold text-sm hover:bg-magenta-600 transition-all shadow-lg shadow-magenta-500/20 cursor-pointer active:scale-[0.96] ml-auto"
                >
                  Next Step
                  <ArrowRight className="w-4 h-4" />
                </button>
              ) : (
                <button
                  key="register-clinic-submit"
                  type="submit"
                  disabled={isSubmitting}
                  className="inline-flex items-center justify-center gap-2 px-8 py-3.5 rounded-full bg-magenta-500 text-white font-semibold text-sm hover:bg-magenta-600 disabled:opacity-60 disabled:cursor-not-allowed transition-all shadow-lg shadow-magenta-500/20 active:scale-[0.96] ml-auto cursor-pointer"
                >
                  {isSubmitting ? (
                    <>
                      <Loader2 className="w-4 h-4 animate-spin" />
                      <span>{submitStatus || "Submitting application..."}</span>
                    </>
                  ) : (
                    <>
                      <ShieldCheck className="w-4 h-4" />
                      <span>Submit for Verification</span>
                    </>
                  )}
                </button>
              )}
            </div>
          </form>
        </div>
      </main>

      {/* Minimal Footer */}
      <footer className="w-full text-center py-6 text-xs text-slate-400 border-t border-slate-100 bg-white">
        © {new Date().getFullYear()} DermAI Philippines. Professional Clinic Verification Network.
      </footer>
    </div>
  );
}