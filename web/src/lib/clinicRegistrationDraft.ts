/**
 * Temporary client-side draft & return-intent persistence for /register-clinic.
 *
 * - Return intent is stored in localStorage (30-minute TTL, no PII or tokens) so
 *   both Google OAuth redirects and Email Magic Links (which may open in a new tab)
 *   return the user directly to /register-clinic without forcing patient onboarding.
 * - Form fields and selected File objects are stored in same-origin IndexedDB
 *   (60-minute TTL) so up to 30 MB of PDF/image documents survive auth redirects.
 * - Falls back to sessionStorage (text fields only) if IndexedDB is unavailable.
 * - Cleared immediately after successful clinic registration submission.
 */

const PENDING_AUTH_KEY = "dermai_pending_clinic_registration_auth";
const FALLBACK_TEXT_DRAFT_KEY = "dermai_clinic_reg_text_draft_v1";
const PENDING_AUTH_TTL_MS = 30 * 60 * 1000; // 30 minutes
const DRAFT_TTL_MS = 60 * 60 * 1000; // 60 minutes

const IDB_NAME = "dermai_clinic_reg_draft_v1";
const IDB_STORE = "drafts";
const IDB_KEY = "current";

export interface ClinicRegistrationFormDataDraft {
  name: string;
  email: string;
  phone: string;
  specialization: string;
  servicesOffered: string;
  consultationFee: string;
  description: string;
  operatingDays: string;
  openTime: string;
  closeTime: string;
  address: string;
  latitude: number | null;
  longitude: number | null;
}

export interface ClinicRegistrationDraftPayload {
  formData: ClinicRegistrationFormDataDraft;
  currentStep: number;
  logoFile: File | null;
  businessPermitFile: File | null;
  dtiSecFile: File | null;
  birFile: File | null;
  clinicPhotoFiles: File[];
  autoResumeSubmit: boolean;
  savedAt: number;
}

export interface LoadedClinicRegistrationDraft {
  draft: ClinicRegistrationDraftPayload;
  filesPreserved: boolean;
}

export function markPendingClinicRegistrationAuth(): void {
  try {
    localStorage.setItem(
      PENDING_AUTH_KEY,
      JSON.stringify({ returnTo: "/register-clinic", createdAt: Date.now() })
    );
  } catch {
    // Ignore storage quota / privacy mode errors
  }
}

export function hasPendingClinicRegistrationAuth(): boolean {
  try {
    const raw = localStorage.getItem(PENDING_AUTH_KEY);
    if (!raw) return false;
    const parsed = JSON.parse(raw) as { returnTo?: string; createdAt?: number };
    if (
      parsed?.returnTo !== "/register-clinic" ||
      typeof parsed.createdAt !== "number" ||
      Date.now() - parsed.createdAt > PENDING_AUTH_TTL_MS
    ) {
      localStorage.removeItem(PENDING_AUTH_KEY);
      return false;
    }
    return true;
  } catch {
    try {
      localStorage.removeItem(PENDING_AUTH_KEY);
    } catch {
      // Ignore
    }
    return false;
  }
}

export function clearPendingClinicRegistrationAuth(): void {
  try {
    localStorage.removeItem(PENDING_AUTH_KEY);
  } catch {
    // Ignore
  }
}

function openDraftDb(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    if (typeof indexedDB === "undefined") {
      reject(new Error("IndexedDB unavailable"));
      return;
    }
    const req = indexedDB.open(IDB_NAME, 1);
    req.onupgradeneeded = () => {
      const db = req.result;
      if (!db.objectStoreNames.contains(IDB_STORE)) {
        db.createObjectStore(IDB_STORE);
      }
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error || new Error("Failed to open IndexedDB"));
  });
}

function saveTextFallback(payload: Omit<ClinicRegistrationDraftPayload, "logoFile" | "businessPermitFile" | "dtiSecFile" | "birFile" | "clinicPhotoFiles">): void {
  try {
    sessionStorage.setItem(FALLBACK_TEXT_DRAFT_KEY, JSON.stringify(payload));
  } catch {
    // Ignore storage quota errors
  }
}

function loadTextFallback(): ClinicRegistrationDraftPayload | null {
  try {
    const raw = sessionStorage.getItem(FALLBACK_TEXT_DRAFT_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as {
      formData?: ClinicRegistrationFormDataDraft;
      currentStep?: number;
      autoResumeSubmit?: boolean;
      savedAt?: number;
    };
    if (
      !parsed?.formData ||
      typeof parsed.savedAt !== "number" ||
      Date.now() - parsed.savedAt > DRAFT_TTL_MS
    ) {
      sessionStorage.removeItem(FALLBACK_TEXT_DRAFT_KEY);
      return null;
    }
    return {
      formData: parsed.formData,
      currentStep: typeof parsed.currentStep === "number" ? parsed.currentStep : 3,
      logoFile: null,
      businessPermitFile: null,
      dtiSecFile: null,
      birFile: null,
      clinicPhotoFiles: [],
      autoResumeSubmit: Boolean(parsed.autoResumeSubmit),
      savedAt: parsed.savedAt,
    };
  } catch {
    return null;
  }
}

export async function saveClinicRegistrationDraft(
  payload: Omit<ClinicRegistrationDraftPayload, "savedAt">
): Promise<{ filesPreserved: boolean }> {
  const record: ClinicRegistrationDraftPayload = {
    ...payload,
    savedAt: Date.now(),
  };

  // Always save lightweight text fallback in sessionStorage
  saveTextFallback({
    formData: record.formData,
    currentStep: record.currentStep,
    autoResumeSubmit: record.autoResumeSubmit,
    savedAt: record.savedAt,
  });

  try {
    const db = await openDraftDb();
    await new Promise<void>((resolve, reject) => {
      const tx = db.transaction(IDB_STORE, "readwrite");
      tx.objectStore(IDB_STORE).put(record, IDB_KEY);
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error || new Error("IndexedDB write failed"));
      tx.onabort = () => reject(tx.error || new Error("IndexedDB write aborted"));
    });
    db.close();
    return { filesPreserved: true };
  } catch {
    return { filesPreserved: false };
  }
}

export async function loadClinicRegistrationDraft(): Promise<LoadedClinicRegistrationDraft | null> {
  try {
    const db = await openDraftDb();
    const record = await new Promise<ClinicRegistrationDraftPayload | undefined>(
      (resolve, reject) => {
        const tx = db.transaction(IDB_STORE, "readonly");
        const req = tx.objectStore(IDB_STORE).get(IDB_KEY);
        req.onsuccess = () => resolve(req.result as ClinicRegistrationDraftPayload | undefined);
        req.onerror = () => reject(req.error || new Error("IndexedDB read failed"));
      }
    );
    db.close();

    if (record && typeof record.savedAt === "number") {
      if (Date.now() - record.savedAt > DRAFT_TTL_MS) {
        await clearClinicRegistrationDraft();
        return null;
      }
      const hasAllFiles = Boolean(
        record.businessPermitFile instanceof Blob &&
          record.dtiSecFile instanceof Blob &&
          record.birFile instanceof Blob
      );
      return {
        draft: record,
        filesPreserved: hasAllFiles,
      };
    }
  } catch {
    // Fall through to text fallback
  }

  const fallback = loadTextFallback();
  if (!fallback) return null;
  return {
    draft: fallback,
    filesPreserved: false,
  };
}

export async function clearClinicRegistrationDraft(): Promise<void> {
  try {
    sessionStorage.removeItem(FALLBACK_TEXT_DRAFT_KEY);
  } catch {
    // Ignore
  }

  try {
    const db = await openDraftDb();
    await new Promise<void>((resolve) => {
      const tx = db.transaction(IDB_STORE, "readwrite");
      tx.objectStore(IDB_STORE).delete(IDB_KEY);
      tx.oncomplete = () => resolve();
      tx.onerror = () => resolve();
      tx.onabort = () => resolve();
    });
    db.close();
  } catch {
    // Ignore
  }
}
