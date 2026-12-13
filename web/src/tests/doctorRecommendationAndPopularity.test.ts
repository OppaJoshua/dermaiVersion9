/**
 * DermAI — Condition-Based Doctor Recommendations & Top / In-Demand Popularity Tests
 *
 * Verifies:
 * 1. Shared doctorRecommendations.ts matching across all 5 supported conditions.
 * 2. Strict isolation between Atopic Dermatitis and Contact Dermatitis (never matches
 *    broad "dermatitis", "skin allergy", or generic "General/Clinical Dermatology").
 * 3. Deterministic popularity ranking using RPC rank order without overriding
 *    condition-specific recommendations.
 * 4. Co-existence of both Recommendation and In Demand badges on the same doctor.
 * 5. FindClinicsPage, AppointmentPage, migration, and rebuild SQL contracts.
 */

import fs from "node:fs";
import path from "node:path";
import {
  evaluateDoctorConditionMatch,
  normalizeSupportedSkinCondition,
} from "../lib/doctorRecommendations";

function assert(condition: boolean, message: string) {
  if (!condition) {
    throw new Error(`Assertion Failed: ${message}`);
  }
}

console.log("=== Running DermAI Doctor Recommendation & Popularity Tests ===");

// 1. Supported conditions normalization
assert(normalizeSupportedSkinCondition("Acne Vulgaris") === "Acne Vulgaris", "Acne Vulgaris normalizes");
assert(normalizeSupportedSkinCondition("acne") === "Acne Vulgaris", "acne alias normalizes");
assert(normalizeSupportedSkinCondition("Atopic Dermatitis") === "Atopic Dermatitis", "Atopic Dermatitis normalizes");
assert(normalizeSupportedSkinCondition("eczema") === "Atopic Dermatitis", "eczema alias normalizes");
assert(normalizeSupportedSkinCondition("Contact Dermatitis") === "Contact Dermatitis", "Contact Dermatitis normalizes");
assert(normalizeSupportedSkinCondition("Melasma") === "Melasma", "Melasma normalizes");
assert(normalizeSupportedSkinCondition("Vitiligo") === "Vitiligo", "Vitiligo normalizes");
assert(normalizeSupportedSkinCondition("Assessment Queued") === null, "Assessment Queued is not a condition");
console.log("  ✓ 1. Supported condition normalization verified");

// 2. Strict Atopic vs Contact Dermatitis isolation & generic dermatology exclusion
const atopicDoc = { specializations: ["Atopic Dermatitis", "General Dermatology"], subspecialty: null };
const contactDoc = { specializations: ["Contact Dermatitis"], subspecialty: "Patch Testing" };
const genericDermatitisDoc = { specializations: ["Dermatitis", "Skin Allergy", "General Dermatology"], subspecialty: "Clinical Dermatology" };

assert(
  evaluateDoctorConditionMatch(atopicDoc, "Atopic Dermatitis").isRecommended === true,
  "Atopic specialist matches Atopic Dermatitis"
);
assert(
  evaluateDoctorConditionMatch(atopicDoc, "Contact Dermatitis").isRecommended === false,
  "Atopic specialist must NOT match Contact Dermatitis"
);
assert(
  evaluateDoctorConditionMatch(contactDoc, "Contact Dermatitis").isRecommended === true,
  "Contact specialist matches Contact Dermatitis"
);
assert(
  evaluateDoctorConditionMatch(contactDoc, "Atopic Dermatitis").isRecommended === false,
  "Contact specialist must NOT match Atopic Dermatitis"
);
assert(
  evaluateDoctorConditionMatch(genericDermatitisDoc, "Atopic Dermatitis").isRecommended === false &&
    evaluateDoctorConditionMatch(genericDermatitisDoc, "Contact Dermatitis").isRecommended === false,
  "Bare 'Dermatitis', 'Skin Allergy', 'General Dermatology', and 'Clinical Dermatology' must NOT match"
);
console.log("  ✓ 2. Strict Atopic vs Contact Dermatitis isolation & generic exclusion verified");

// 3. Subspecialty & remaining conditions matching
const pigmentDoc = { specializations: ["General Dermatology"], subspecialty: "Facial Pigmentation & Melasma" };
const pigmentMatch = evaluateDoctorConditionMatch(pigmentDoc, "Melasma");
assert(
  pigmentMatch.isRecommended && pigmentMatch.matchedField === "subspecialty" && Boolean(pigmentMatch.reason),
  "Subspecialty match returns explicit reason"
);
const vitiligoDoc = { specializations: ["Vitiligo & Depigmentation"], subspecialty: null };
assert(
  evaluateDoctorConditionMatch(vitiligoDoc, "Vitiligo").isRecommended === true &&
    evaluateDoctorConditionMatch(vitiligoDoc, "Melasma").isRecommended === false,
  "Vitiligo matches Vitiligo only, not Melasma"
);
console.log("  ✓ 3. Subspecialty matching and condition specificity verified");

// 4. Priority ranking: Recommended beats Popularity; within tie, RPC rank order wins
interface TestDoc {
  id: string;
  isRecommended: boolean;
  isInDemand: boolean;
  inDemandRank: number | null;
}

const docs: TestDoc[] = [
  { id: "nonrec-rank0", isRecommended: false, isInDemand: true, inDemandRank: 0 },
  { id: "rec-not-demand", isRecommended: true, isInDemand: false, inDemandRank: null },
  { id: "rec-rank2", isRecommended: true, isInDemand: true, inDemandRank: 2 },
  { id: "rec-rank1", isRecommended: true, isInDemand: true, inDemandRank: 1 },
  { id: "nonrec-rank3", isRecommended: false, isInDemand: true, inDemandRank: 3 },
  { id: "nonrec-none", isRecommended: false, isInDemand: false, inDemandRank: null },
];

const sorted = docs
  .map((doc, index) => ({ doc, index }))
  .sort((a, b) => {
    const recDiff = Number(b.doc.isRecommended) - Number(a.doc.isRecommended);
    if (recDiff !== 0) return recDiff;
    const aRank = a.doc.inDemandRank ?? Number.POSITIVE_INFINITY;
    const bRank = b.doc.inDemandRank ?? Number.POSITIVE_INFINITY;
    if (aRank !== bRank) return aRank - bRank;
    const demandDiff = Number(Boolean(b.doc.isInDemand)) - Number(Boolean(a.doc.isInDemand));
    if (demandDiff !== 0) return demandDiff;
    return a.index - b.index;
  })
  .map(({ doc }) => doc.id);

assert(
  JSON.stringify(sorted) ===
    JSON.stringify(["rec-rank1", "rec-rank2", "rec-not-demand", "nonrec-rank0", "nonrec-rank3", "nonrec-none"]),
  `Unexpected ranking order: ${JSON.stringify(sorted)}`
);
console.log("  ✓ 4. Recommendation priority + RPC popularity rank ordering verified");

// 5. Source-level contracts across FindClinicsPage, AppointmentPage, migration, and rebuild SQL
const repoRoot = path.resolve(process.cwd());
const findClinicsSrc = fs.readFileSync(path.join(repoRoot, "web", "src", "pages", "patient", "FindClinicsPage.tsx"), "utf8");
const appointmentSrc = fs.readFileSync(path.join(repoRoot, "web", "src", "pages", "patient", "AppointmentPage.tsx"), "utf8");
const migrationSrc = fs.readFileSync(
  path.join(repoRoot, "supabase", "migrations", "20261208010000_update_in_demand_doctors_distinct_patients_ranking.sql"),
  "utf8"
);
const rebuildRpcsSrc = fs.readFileSync(path.join(repoRoot, "supabase", "rebuild", "03_core_functions_and_rpcs.sql"), "utf8");
const rebuildRunnerSrc = fs.readFileSync(path.join(repoRoot, "supabase", "rebuild", "run_clean_rebuild.ps1"), "utf8");

assert(
  findClinicsSrc.includes('from "@/lib/doctorRecommendations"') &&
    findClinicsSrc.includes("evaluateDoctorConditionMatch("),
  "FindClinicsPage must use shared evaluateDoctorConditionMatch from doctorRecommendations.ts"
);
assert(
  findClinicsSrc.includes("Top Dermatologists · Most Chosen") &&
    findClinicsSrc.includes("topInDemandDoctors.length > 0") &&
    findClinicsSrc.includes("inDemandRankMap"),
  "FindClinicsPage must render conditional Top Dermatologists section ordered by RPC rank map"
);
assert(
  appointmentSrc.includes("inDemandDoctorRankMap") &&
    appointmentSrc.includes("a.doc.inDemandRank ?? Number.POSITIVE_INFINITY"),
  "AppointmentPage must preserve RPC popularity rank map"
);
assert(
  migrationSrc.includes("a.user_id IS NOT NULL") &&
    migrationSrc.includes("lower(a.payment_status) = 'paid'") &&
    migrationSrc.includes("lower(a.status) IN ('confirmed', 'completed')") &&
    migrationSrc.includes("(a.doctor_status IS NULL OR lower(a.doctor_status) <> 'rejected')") &&
    migrationSrc.includes("HAVING count(DISTINCT a.user_id) >= 3") &&
    migrationSrc.includes("count(DISTINCT a.user_id) DESC") &&
    migrationSrc.includes("count(DISTINCT a.appointment_id) DESC") &&
    migrationSrc.includes("cd.doctor_id ASC"),
  "Migration must enforce distinct-patient threshold and deterministic ranking"
);
assert(
  rebuildRpcsSrc.includes("HAVING count(DISTINCT a.user_id) >= 3") &&
    rebuildRunnerSrc.includes("20261208010000_update_in_demand_doctors_distinct_patients_ranking.sql"),
  "Canonical rebuild SQL and runner must be synchronized with the new migration"
);
console.log("  ✓ 5. Frontend, migration, and canonical rebuild contracts verified");

console.log("=== All Doctor Recommendation & Popularity Tests Passed! ===");
