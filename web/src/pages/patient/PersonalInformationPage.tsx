import React, { useState, useEffect } from "react";
import { useNavigate, useSearchParams } from "react-router-dom";
import { User, Mail, Phone, Calendar, MapPin, Save, UserCircle } from "lucide-react";
import { motion } from "framer-motion";
import { useAuth, isPatientProfileComplete } from "../../context/AuthContext";
import { supabase } from "../../lib/supabaseClient";
import { logAuditEvent } from "../../utils/auditLogger";

interface UserProfile {
  fullName: string;
  email: string;
  contactNumber: string;
  gender: string;
  birthdate: string;
  district: string;
  address: string;
  profilePicture?: string;
}

const cebuDistricts = [
  "Cebu City",
  "Mandaue City",
  "Lapu-Lapu City",
  "Talisay City",
  "Consolacion",
  "Liloan",
  "Minglanilla",
  "Naga City",
  "Carcar City",
  "Danao City",
  "Toledo City",
  "Other",
];

const EMPTY_PROFILE: UserProfile = {
  fullName: "",
  email: "",
  contactNumber: "",
  gender: "",
  birthdate: "",
  district: "",
  address: "",
  profilePicture: undefined,
};

export default function PatientPersonalInformation() {
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const { session, user: _authUser, role, isProfileComplete, setIsProfileComplete } = useAuth();
  const isFirstTimeParam = searchParams.get("first_time") === "1" || searchParams.get("incomplete") === "1";
  const [profile, setProfile] = useState<UserProfile>(EMPTY_PROFILE);
  const [selectedFile, setSelectedFile] = useState<File | null>(null);
  const [isLoading, setIsLoading] = useState(true);
  const [isSaving, setIsSaving] = useState(false);
  const [message, setMessage] = useState<{ type: "success" | "error"; text: string } | null>(null);

  const isCurrentProfileComplete = isPatientProfileComplete({
    fullName: profile.fullName,
    contactNumber: profile.contactNumber,
    gender: profile.gender,
    birthdate: profile.birthdate,
    district: profile.district,
    address: profile.address,
  });

  const isPatient = role === "patient" || !role;
  const showIncompleteBanner = isPatient && (isFirstTimeParam || !isProfileComplete || !isCurrentProfileComplete);

  useEffect(() => {
    let cancelled = false;

    async function loadUserProfile() {
      if (!session?.user) {
        setIsLoading(false);
        return;
      }

      const email = session.user.email || "";
      const meta = session.user.user_metadata || {};
      const fallbackName = meta.full_name || meta.name || email.split("@")[0] || "";
      const fallbackPicture = meta.avatar_url || meta.picture || undefined;

      try {
        const { data: dbUser, error: _error } = await supabase
          .from("user")
          .select("full_name, email, phone, gender, birthdate, district, address, avatar_url")
          .eq("user_id", session.user.id)
          .maybeSingle();

        if (cancelled) return;

        // Try to read local stored extended profile info (contact, gender, birthdate, district, address)
        const localSaved = localStorage.getItem(`derm_profile_${session.user.id}`);
        const parsed = localSaved ? JSON.parse(localSaved) : {};

        setProfile({
          fullName: dbUser?.full_name || meta.full_name || fallbackName,
          email: dbUser?.email || email,
          contactNumber: dbUser?.phone || meta.phone || parsed.contactNumber || "",
          gender: dbUser?.gender || meta.gender || parsed.gender || "",
          birthdate: dbUser?.birthdate || meta.birthdate || meta.birthday || parsed.birthdate || "",
          district: dbUser?.district || meta.district || parsed.district || "",
          address: dbUser?.address || meta.address || parsed.address || "",
          profilePicture: dbUser?.avatar_url || parsed.profilePicture || meta.avatar_url || fallbackPicture,
        });
      } catch (err) {
        console.error("Error loading profile:", err);
        if (!cancelled) {
          setProfile((prev) => ({
            ...prev,
            email,
            fullName: fallbackName,
            profilePicture: fallbackPicture,
          }));
        }
      } finally {
        if (!cancelled) setIsLoading(false);
      }
    }

    loadUserProfile();

    return () => {
      cancelled = true;
    };
  }, [session]);

  const handleChange = (e: React.ChangeEvent<HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement>) => {
    const { name, value } = e.target;
    if (name === "contactNumber") {
      setProfile((prev) => ({ ...prev, contactNumber: value.replace(/\D/g, "").slice(0, 11) }));
      return;
    }
    setProfile((prev) => ({ ...prev, [name]: value }));
  };

  const handleFileChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;

    if (file.size > 1024 * 1024 * 5) {
      setMessage({ type: "error", text: "Image size should be less than 5MB" });
      return;
    }

    setSelectedFile(file);
    const reader = new FileReader();
    reader.onloadend = () => {
      setProfile((prev) => ({ ...prev, profilePicture: reader.result as string }));
    };
    reader.readAsDataURL(file);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!profile.fullName.trim()) {
      setMessage({ type: "error", text: "Please enter your full name." });
      return;
    }
    if (!profile.contactNumber.trim()) {
      setMessage({ type: "error", text: "Please enter your contact number." });
      return;
    }
    if (profile.contactNumber.trim().length !== 11) {
      setMessage({ type: "error", text: "Contact number must be exactly 11 digits (e.g. 09123456789)." });
      return;
    }
    if (!profile.gender) {
      setMessage({ type: "error", text: "Please select your gender." });
      return;
    }
    if (!profile.birthdate) {
      setMessage({ type: "error", text: "Please provide your birthdate." });
      return;
    }
    if (!profile.district) {
      setMessage({ type: "error", text: "Please select your district." });
      return;
    }
    if (!profile.address.trim()) {
      setMessage({ type: "error", text: "Please enter your complete address." });
      return;
    }

    setIsSaving(true);
    setMessage(null);

    try {
      if (!session?.user) {
        setMessage({
          type: "error",
          text: "Your session has expired. Please sign in again before saving your personal information.",
        });
        return;
      }

      let finalAvatarUrl: string | null = profile.profilePicture || null;

      // 1. If user uploaded a new image file, upload to Supabase Storage "avatars" bucket
      if (selectedFile) {
        try {
          const ext = selectedFile.name.split(".").pop() || "png";
          const filePath = `${session.user.id}/${Date.now()}.${ext}`;
          const { error: uploadError } = await supabase.storage
            .from("avatars")
            .upload(filePath, selectedFile, { upsert: true });

          if (!uploadError) {
            const { data: publicData } = supabase.storage
              .from("avatars")
              .getPublicUrl(filePath);
            if (publicData?.publicUrl) {
              finalAvatarUrl = publicData.publicUrl;
            }
          } else {
            console.warn("Avatar storage upload failed:", uploadError.message);
          }
        } catch (uploadErr) {
          console.warn("Avatar upload error:", uploadErr);
        }
      }

      // 2. Update user in Supabase public.user
      const { data: updatedUser, error: dbError } = await supabase
        .from("user")
        .update({
          full_name: profile.fullName.trim(),
          phone: profile.contactNumber.trim() || null,
          gender: profile.gender || null,
          birthdate: profile.birthdate || null,
          district: profile.district || null,
          address: profile.address.trim() || null,
          avatar_url: finalAvatarUrl,
        })
        .eq("user_id", session.user.id)
        .select("user_id")
        .maybeSingle();

      if (dbError || !updatedUser) {
        console.error("Could not update public.user:", dbError || "No matching profile row updated.");
        setMessage({
          type: "error",
          text: "We couldn't save your personal information to your account. Please refresh the page and try again.",
        });
        return;
      }

      if (finalAvatarUrl && finalAvatarUrl !== profile.profilePicture) {
        setProfile((prev) => ({ ...prev, profilePicture: finalAvatarUrl || undefined }));
      }

      // 3. Persist extended profile details locally for this user
      try {
        localStorage.setItem(
          `derm_profile_${session.user.id}`,
          JSON.stringify({
            fullName: profile.fullName.trim(),
            contactNumber: profile.contactNumber.trim(),
            gender: profile.gender,
            birthdate: profile.birthdate,
            district: profile.district,
            address: profile.address.trim(),
            profilePicture: finalAvatarUrl,
            profile_completed: true,
          })
        );
      } catch {}
      try {
        localStorage.setItem(
          "dermai_patient_profile",
          JSON.stringify({
            fullName: profile.fullName.trim(),
            profilePicture: finalAvatarUrl,
            location: profile.district || profile.address.trim(),
            userId: session.user.id,
          })
        );
      } catch {}

      // 4. Sync metadata to Supabase auth user
      try {
        const { error: metaError } = await supabase.auth.updateUser({
          data: {
            full_name: profile.fullName.trim(),
            gender: profile.gender,
            birthdate: profile.birthdate,
            birthday: profile.birthdate,
            phone: profile.contactNumber.trim(),
            district: profile.district,
            address: profile.address.trim(),
            avatar_url: finalAvatarUrl,
            profile_completed: true,
          },
        });
        if (metaError) {
          console.warn("Could not sync auth user metadata:", metaError.message);
        }
      } catch (metaErr) {
        console.warn("Auth user metadata sync error:", metaErr);
      }

      // 5. Update auth state and notify layout / listeners immediately
      setIsProfileComplete(true);
      window.dispatchEvent(new Event("derm_profile_updated"));
      window.dispatchEvent(new Event("storage"));

      // 6. Record audit log entry
      logAuditEvent({
        userId: session.user.id,
        role: "patient",
        category: "User",
        action: "Profile Updated",
        target: "Personal Profile",
        details: `${profile.fullName.trim()} updated their personal profile details.`,
        performerName: profile.fullName.trim() || session.user.email?.split("@")[0],
        metadata: {
          district: profile.district,
          gender: profile.gender,
          hasAvatar: Boolean(finalAvatarUrl),
        },
      }).catch(() => {});

      if (showIncompleteBanner) {
        setMessage({ type: "success", text: "Profile completed successfully! Redirecting to Dashboard..." });
        setTimeout(() => {
          navigate("/dashboard", { replace: true });
        }, 800);
      } else {
        setMessage({ type: "success", text: "Profile updated successfully!" });
        setTimeout(() => setMessage(null), 3000);
      }
    } catch {
      setMessage({ type: "error", text: "Something went wrong while saving. Please try again." });
    } finally {
      setIsSaving(false);
    }
  };

  if (isLoading) {
    return (
      <div className="max-w-4xl mx-auto py-8 px-4 sm:px-6 lg:px-8 flex items-center justify-center min-h-75">
        <div className="w-8 h-8 border-2 border-magenta-200 border-t-magenta-600 rounded-full animate-spin" />
      </div>
    );
  }

  return (
    <div className="max-w-4xl mx-auto py-8 px-4 sm:px-6 lg:px-8">
      <div className="mb-6">
        <h1 className="text-2xl font-bold text-gray-900">Personal Information</h1>
        <p className="text-gray-500 text-sm mt-1">Manage your profile details and contact information.</p>
      </div>

      {showIncompleteBanner && (
        <motion.div
          initial={{ opacity: 0, y: -10 }}
          animate={{ opacity: 1, y: 0 }}
          className="mb-6 p-4 rounded-2xl bg-magenta-50/90 border border-magenta-200/90 flex items-start gap-3.5 shadow-xs"
        >
          <div className="w-9 h-9 rounded-xl bg-magenta-600 text-white flex items-center justify-center shrink-0 mt-0.5 shadow-xs">
            <UserCircle className="w-5 h-5" />
          </div>
          <div className="flex-1">
            <h2 className="text-sm font-bold text-gray-900">Complete Your Personal Information</h2>
            <p className="text-xs text-gray-600 leading-relaxed mt-0.5">
              Please complete your required personal information before continuing to use DermAI.
            </p>
          </div>
        </motion.div>
      )}

      <motion.div
        initial={{ opacity: 0, y: 20 }}
        animate={{ opacity: 1, y: 0 }}
        className="bg-white rounded-2xl border border-gray-100 shadow-sm overflow-hidden"
      >
        <div className="p-6 sm:p-8">
          <form onSubmit={handleSubmit} className="space-y-6">
            {/* Profile Picture Upload Section */}
            <div className="flex flex-col sm:flex-row items-center gap-6 pb-6 border-b border-gray-100">
              <div className="relative group">
                <div className="w-24 h-24 rounded-full ring-4 ring-magenta-50 overflow-hidden bg-gray-100 flex items-center justify-center">
                  {profile.profilePicture ? (
                    <img
                      src={profile.profilePicture}
                      alt="Profile"
                      className="w-full h-full object-cover"
                    />
                  ) : (
                    <UserCircle className="w-12 h-12 text-gray-300" />
                  )}
                </div>
                <label className="absolute inset-0 flex items-center justify-center bg-black/40 text-white rounded-full opacity-0 group-hover:opacity-100 transition-opacity cursor-pointer">
                  <span className="text-xs font-medium">Change</span>
                  <input
                    type="file"
                    accept="image/*"
                    onChange={handleFileChange}
                    className="hidden"
                  />
                </label>
              </div>
              <div>
                <h3 className="text-lg font-semibold text-gray-900">Profile Picture</h3>
                <p className="text-sm text-gray-500 mb-2">PNG, JPG or GIF. Max 2MB.</p>
                <div className="flex gap-2">
                  <label className="cursor-pointer bg-white border border-gray-200 hover:bg-gray-50 text-gray-700 px-4 py-2 rounded-lg text-sm font-medium transition-colors inline-block">
                    Upload New
                    <input
                      type="file"
                      accept="image/*"
                      onChange={handleFileChange}
                      className="hidden"
                    />
                  </label>
                  {profile.profilePicture && (
                    <button
                      type="button"
                      onClick={() => setProfile((prev) => ({ ...prev, profilePicture: undefined }))}
                      className="text-red-500 hover:text-red-600 px-4 py-2 text-sm font-medium transition-colors"
                    >
                      Remove
                    </button>
                  )}
                </div>
              </div>
            </div>

            <div className="grid grid-cols-1 md:grid-cols-2 gap-6">
              {/* Full Name */}
              <div className="space-y-2">
                <label className="text-sm font-medium text-gray-700 flex items-center gap-2">
                  <User className="w-4 h-4 text-magenta-500" />
                  Full Name
                  <span className="text-red-500">*</span>
                </label>
                <input
                  type="text"
                  name="fullName"
                  value={profile.fullName}
                  onChange={handleChange}
                  required
                  className="w-full px-4 py-2.5 rounded-xl border border-gray-200 focus:outline-none focus:ring-2 focus:ring-magenta-500/20 focus:border-magenta-500 transition-all"
                  placeholder="Enter your full name"
                />
              </div>

              {/* Email (Reflected from Google Login / Supabase Auth) */}
              <div className="space-y-2">
                <label className="text-sm font-medium text-gray-700 flex items-center gap-2">
                  <Mail className="w-4 h-4 text-magenta-500" />
                  Email Address
                  <span className="text-[11px] text-gray-400 font-normal">(Linked to your account)</span>
                </label>
                <input
                  type="email"
                  name="email"
                  value={profile.email}
                  disabled
                  className="w-full px-4 py-2.5 rounded-xl border border-gray-200 text-gray-600 bg-gray-50 cursor-not-allowed"
                  placeholder="name@example.com"
                />
              </div>

              {/* Contact Number */}
              <div className="space-y-2">
                <label className="text-sm font-medium text-gray-700 flex items-center gap-2">
                  <Phone className="w-4 h-4 text-magenta-500" />
                  Contact Number
                  <span className="text-red-500">*</span>
                </label>
                <input
                  type="tel"
                  name="contactNumber"
                  maxLength={11}
                  value={profile.contactNumber}
                  onChange={handleChange}
                  required
                  className="w-full px-4 py-2.5 rounded-xl border border-gray-200 focus:outline-none focus:ring-2 focus:ring-magenta-500/20 focus:border-magenta-500 transition-all"
                  placeholder="09123456789"
                />
              </div>

              {/* Gender */}
              <div className="space-y-2">
                <label className="text-sm font-medium text-gray-700 flex items-center gap-2">
                  <UserCircle className="w-4 h-4 text-magenta-500" />
                  Gender
                  <span className="text-red-500">*</span>
                </label>
                <select
                  name="gender"
                  value={profile.gender}
                  onChange={handleChange}
                  required
                  className="w-full px-4 py-2.5 rounded-xl border border-gray-200 focus:outline-none focus:ring-2 focus:ring-magenta-500/20 focus:border-magenta-500 transition-all appearance-none bg-white"
                >
                  <option value="">Select Gender</option>
                  <option value="Male">Male</option>
                  <option value="Female">Female</option>
                  <option value="Non-binary">Non-binary</option>
                  <option value="Prefer not to say">Prefer not to say</option>
                </select>
              </div>

              {/* Birthdate */}
              <div className="space-y-2">
                <label className="text-sm font-medium text-gray-700 flex items-center gap-2">
                  <Calendar className="w-4 h-4 text-magenta-500" />
                  Birthdate
                  <span className="text-red-500">*</span>
                </label>
                <input
                  type="date"
                  name="birthdate"
                  value={profile.birthdate}
                  onChange={handleChange}
                  required
                  className="w-full px-4 py-2.5 rounded-xl border border-gray-200 focus:outline-none focus:ring-2 focus:ring-magenta-500/20 focus:border-magenta-500 transition-all"
                />
              </div>

              {/* District */}
              <div className="space-y-2">
                <label className="text-sm font-medium text-gray-700 flex items-center gap-2">
                  <MapPin className="w-4 h-4 text-magenta-500" />
                  District
                  <span className="text-red-500">*</span>
                </label>
                <select
                  name="district"
                  value={profile.district}
                  onChange={handleChange}
                  required
                  className="w-full px-4 py-2.5 rounded-xl border border-gray-200 focus:outline-none focus:ring-2 focus:ring-magenta-500/20 focus:border-magenta-500 transition-all appearance-none bg-white"
                >
                  <option value="">Select District</option>
                  {cebuDistricts.map((d) => (
                    <option key={d} value={d}>{d}</option>
                  ))}
                </select>
              </div>

              {/* Address */}
              <div className="space-y-2 md:col-span-2">
                <label className="text-sm font-medium text-gray-700 flex items-center gap-2">
                  <MapPin className="w-4 h-4 text-magenta-500" />
                  Complete Address
                  <span className="text-red-500">*</span>
                </label>
                <textarea
                  name="address"
                  value={profile.address}
                  onChange={handleChange}
                  rows={3}
                  required
                  className="w-full px-4 py-2.5 rounded-xl border border-gray-200 focus:outline-none focus:ring-2 focus:ring-magenta-500/20 focus:border-magenta-500 transition-all resize-none"
                  placeholder="Street, City, Province, ZIP"
                />
              </div>
            </div>

            {message && (
              <div className={`p-4 rounded-xl text-sm ${message.type === 'success' ? 'bg-green-50 text-green-700 border border-green-100' : 'bg-red-50 text-red-700 border border-red-100'}`}>
                {message.text}
              </div>
            )}

            <div className="flex justify-end pt-4 border-t border-gray-100">
              <button
                type="submit"
                disabled={isSaving}
                className="flex items-center gap-2 bg-magenta-600 hover:bg-magenta-700 disabled:bg-magenta-300 text-white font-semibold px-8 py-3 rounded-xl transition-all shadow-md shadow-magenta-500/20 cursor-pointer"
              >
                {isSaving ? (
                  <div className="w-5 h-5 border-2 border-white/30 border-t-white rounded-full animate-spin" />
                ) : (
                  <Save className="w-4 h-4" />
                )}
                {isSaving ? "Saving..." : "Save Changes"}
              </button>
            </div>
          </form>
        </div>
      </motion.div>
    </div>
  );
}