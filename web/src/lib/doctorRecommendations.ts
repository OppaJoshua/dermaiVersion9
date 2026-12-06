/**
 * Strict, explainable doctor recommendation matching for Patient Appointment Booking.
 *
 * Design & Clinical Safety Rules:
 * - Matches ONLY on explicit, verifiable doctor specialization or subspecialty text
 *   for DermAI's five supported preliminary AI screening conditions.
 * - Strictly distinguishes Atopic Dermatitis from Contact Dermatitis (never matches
 *   on the broad standalone word "dermatitis").
 * - Never treats "General Dermatology" or "Clinical Dermatology" alone as a
 *   condition-specific recommendation.
 * - Never fabricates matches or overrides doctor availability/booking eligibility.
 * - Output is purely informational alongside a preliminary AI screening result—never
 *   a clinical diagnosis or guarantee of treatment suitability.
 */

export type SupportedSkinCondition =
  | "Acne Vulgaris"
  | "Atopic Dermatitis"
  | "Contact Dermatitis"
  | "Melasma"
  | "Vitiligo";

export interface DoctorRecommendationInput {
  specializations?: string[] | null;
  specialization?: string | null;
  subspecialty?: string | null;
}

export interface DoctorRecommendationMatch {
  isRecommended: boolean;
  canonicalCondition: SupportedSkinCondition | null;
  matchedField: "specialization" | "subspecialty" | null;
  matchedValue: string | null;
  reason: string | null;
}

export const PRELIMINARY_RECOMMENDATION_DISCLAIMER =
  "Based on listed doctor specialization or subspecialty and your preliminary AI screening result — not a clinical diagnosis or guarantee of treatment suitability.";

const CONDITION_ALIASES: Record<string, SupportedSkinCondition> = {
  "acne vulgaris": "Acne Vulgaris",
  acne_vulgaris: "Acne Vulgaris",
  acne: "Acne Vulgaris",
  "atopic dermatitis": "Atopic Dermatitis",
  atopic_dermatitis: "Atopic Dermatitis",
  eczema: "Atopic Dermatitis",
  "contact dermatitis": "Contact Dermatitis",
  contact_dermatitis: "Contact Dermatitis",
  melasma: "Melasma",
  vitiligo: "Vitiligo",
};

/**
 * Strict, condition-specific phrases matched with word boundaries.
 * Deliberately excludes bare "dermatitis", "skin allergy", "general dermatology",
 * and "clinical dermatology" to prevent false positives and inflated matches.
 */
const STRICT_CONDITION_TERMS: Record<SupportedSkinCondition, readonly string[]> = {
  "Acne Vulgaris": [
    "acne vulgaris",
    "acne scars",
    "acne scarring",
    "cystic acne",
    "hormonal acne",
    "comedonal acne",
    "acneiform",
    "acne",
  ],
  "Atopic Dermatitis": [
    "atopic dermatitis",
    "atopic eczema",
    "pediatric eczema",
    "eczema",
    "atopic skin",
  ],
  "Contact Dermatitis": [
    "allergic contact dermatitis",
    "irritant contact dermatitis",
    "contact dermatitis",
    "contact allergy",
    "patch testing",
  ],
  Melasma: [
    "melasma",
    "hyperpigmentation",
    "facial pigmentation",
    "pigmentary disorders",
    "pigmentary disorder",
    "dyschromia",
    "chloasma",
  ],
  Vitiligo: [
    "vitiligo",
    "depigmentation",
    "hypopigmentation",
    "leukoderma",
  ],
};

const GENERIC_NON_SPECIFIC_SPECIALIZATIONS = new Set([
  "general dermatology",
  "clinical dermatology",
]);

function escapeRegex(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function normalizeWhitespace(value: string): string {
  return value.trim().replace(/\s+/g, " ");
}

function containsStrictPhrase(text: string, terms: readonly string[]): boolean {
  const normalized = normalizeWhitespace(text).toLowerCase();
  if (!normalized) return false;
  return terms.some((term) => {
    const pattern = new RegExp(`\\b${escapeRegex(term)}\\b`, "i");
    return pattern.test(normalized);
  });
}

export function normalizeSupportedSkinCondition(
  conditionName?: string | null
): SupportedSkinCondition | null {
  if (!conditionName || typeof conditionName !== "string") return null;
  const cleaned = normalizeWhitespace(conditionName).toLowerCase();
  if (!cleaned) return null;
  if (cleaned === "skin assessment" || cleaned === "assessment queued") return null;
  return CONDITION_ALIASES[cleaned] || null;
}

function extractSpecializationList(doctor: DoctorRecommendationInput): string[] {
  const rawList: string[] = [];
  if (Array.isArray(doctor.specializations)) {
    for (const item of doctor.specializations) {
      if (typeof item === "string" && item.trim()) {
        rawList.push(normalizeWhitespace(item));
      }
    }
  }
  if (rawList.length === 0 && typeof doctor.specialization === "string" && doctor.specialization.trim()) {
    for (const part of doctor.specialization.split(",")) {
      const cleaned = normalizeWhitespace(part);
      if (cleaned) rawList.push(cleaned);
    }
  }
  return Array.from(new Set(rawList));
}

function extractSubspecialtySegments(subspecialty?: string | null): string[] {
  if (!subspecialty || typeof subspecialty !== "string") return [];
  return subspecialty
    .split(/[,;\n]+/)
    .map((segment) => normalizeWhitespace(segment))
    .filter(Boolean);
}

/**
 * Evaluates whether a doctor has an explicit, defensible specialization or subspecialty
 * match for the patient's selected preliminary AI skin screening condition.
 */
export function evaluateDoctorConditionMatch(
  doctor: DoctorRecommendationInput | null | undefined,
  conditionName?: string | null
): DoctorRecommendationMatch {
  const canonicalCondition = normalizeSupportedSkinCondition(conditionName);
  if (!doctor || !canonicalCondition) {
    return {
      isRecommended: false,
      canonicalCondition,
      matchedField: null,
      matchedValue: null,
      reason: null,
    };
  }

  const strictTerms = STRICT_CONDITION_TERMS[canonicalCondition];

  // 1. Check structured specializations first (excluding generic General/Clinical Dermatology)
  const specializations = extractSpecializationList(doctor);
  for (const spec of specializations) {
    if (GENERIC_NON_SPECIFIC_SPECIALIZATIONS.has(spec.toLowerCase())) {
      continue;
    }
    if (containsStrictPhrase(spec, strictTerms)) {
      return {
        isRecommended: true,
        canonicalCondition,
        matchedField: "specialization",
        matchedValue: spec,
        reason: `Listed specialization: ${spec}`,
      };
    }
  }

  // 2. Check explicit doctor-entered subspecialty text
  const subspecialtySegments = extractSubspecialtySegments(doctor.subspecialty);
  for (const segment of subspecialtySegments) {
    if (GENERIC_NON_SPECIFIC_SPECIALIZATIONS.has(segment.toLowerCase())) {
      continue;
    }
    if (containsStrictPhrase(segment, strictTerms)) {
      return {
        isRecommended: true,
        canonicalCondition,
        matchedField: "subspecialty",
        matchedValue: segment,
        reason: `Listed subspecialty: ${segment}`,
      };
    }
  }

  return {
    isRecommended: false,
    canonicalCondition,
    matchedField: null,
    matchedValue: null,
    reason: null,
  };
}
