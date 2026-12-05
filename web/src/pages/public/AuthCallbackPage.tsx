import { useEffect, useState } from "react";
import { useNavigate, Link, useSearchParams } from "react-router-dom";
import { supabase } from "../../lib/supabaseClient";
import { useAuth } from "../../context/AuthContext";
import { hasPendingClinicRegistrationAuth } from "../../lib/clinicRegistrationDraft";
import logo from "@/assets/logo2.png";
import { motion } from "framer-motion";
import { AlertCircle, ArrowRight } from "lucide-react";

const ROLE_HOME: Record<string, string> = {
  patient: "/dashboard",
  doctor: "/doctor",
  clinic: "/clinic",
  admin: "/admin",
};

export default function AuthCallbackPage() {
  const { session, role, roleLoading, isProfileComplete } = useAuth();
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const [error, setError] = useState<string | null>(null);
  const [isProcessing, setIsProcessing] = useState(true);

  useEffect(() => {
    let isMounted = true;

    async function handleAuthExchange() {
      // 1. Check for explicit error query parameters from Supabase / Google
      const errorParam = searchParams.get("error");
      const errorDesc = searchParams.get("error_description");
      if (errorParam || errorDesc) {
        if (isMounted) {
          setError(errorDesc || errorParam || "Authentication link is invalid or has expired.");
          setIsProcessing(false);
        }
        return;
      }

      const code = searchParams.get("code");

      if (code) {
        try {
          // Explicitly exchange the PKCE auth code for a session
          const { error: exchangeErr } = await supabase.auth.exchangeCodeForSession(code);
          if (exchangeErr) {
            console.warn("PKCE code exchange notice:", exchangeErr.message);
            // Verify if a valid session exists regardless
            const { data: currentSession } = await supabase.auth.getSession();
            if (!currentSession.session && isMounted) {
              setError("This sign-in link is invalid or has expired. Please request a new one.");
              setIsProcessing(false);
              return;
            }
          }
        } catch (err: any) {
          console.error("Code exchange exception:", err);
        }
      }

      // 2. Poll briefly (up to 1.5 seconds) for session & role propagation
      let activeSession = (await supabase.auth.getSession()).data.session;
      if (!activeSession) {
        for (let i = 0; i < 3; i++) {
          await new Promise((res) => setTimeout(res, 500));
          activeSession = (await supabase.auth.getSession()).data.session;
          if (activeSession) break;
        }
      }

      if (!activeSession && isMounted) {
        setError("This sign-in link is invalid or has expired. Please request a new one.");
      }

      if (isMounted) {
        setIsProcessing(false);
      }
    }

    handleAuthExchange();

    return () => {
      isMounted = false;
    };
  }, [searchParams]);

  useEffect(() => {
    if (isProcessing || error) return;
    if (!session) return;
    if (roleLoading || !role) return;

    let destination = ROLE_HOME[role] ?? "/dashboard";
    const isPendingClinicReg = hasPendingClinicRegistrationAuth();
    if (isPendingClinicReg && role !== "admin" && role !== "doctor") {
      // Allow clinic applicants to return directly to /register-clinic without patient onboarding
      destination = "/register-clinic?resume=1";
    } else if (role === "patient" && !isProfileComplete) {
      destination = "/dashboard/profile?first_time=1";
    }

    const timer = setTimeout(() => {
      navigate(destination, { replace: true });
    }, 400);

    return () => clearTimeout(timer);
  }, [session, role, roleLoading, isProfileComplete, isProcessing, error, navigate]);

  return (
    <div className="min-h-screen bg-white flex items-center justify-center p-4">
      {error ? (
        <motion.div
          initial={{ opacity: 0, scale: 0.96 }}
          animate={{ opacity: 1, scale: 1 }}
          className="max-w-sm w-full bg-white rounded-2xl border border-slate-100 p-6 text-center shadow-xl shadow-slate-900/5 space-y-4"
        >
          <div className="w-12 h-12 rounded-full bg-rose-50 border border-rose-100 flex items-center justify-center mx-auto text-rose-500">
            <AlertCircle className="w-6 h-6" />
          </div>

          <div>
            <h2 className="text-base font-bold text-slate-900">
              {error.toLowerCase().includes("database") || error.toLowerCase().includes("failed") || error.toLowerCase().includes("error") ? "Sign-in Notice" : "Link Expired"}
            </h2>
            <p className="text-xs text-slate-500 leading-relaxed mt-1">{error}</p>
          </div>

          <Link
            to="/login"
            className="inline-flex items-center justify-center gap-1.5 w-full py-2.5 px-4 rounded-xl bg-slate-900 hover:bg-slate-800 text-white text-xs font-semibold transition-colors shadow-xs"
          >
            <span>Return to Sign In</span>
            <ArrowRight className="w-3.5 h-3.5" />
          </Link>
        </motion.div>
      ) : (
        /* Minimalist Centered Logo Animation */
        <motion.div
          initial={{ opacity: 0, scale: 0.9 }}
          animate={{
            opacity: [0.75, 1, 0.75],
            scale: [0.96, 1.04, 0.96],
          }}
          transition={{
            duration: 1.8,
            repeat: Infinity,
            ease: "easeInOut",
          }}
          className="w-20 h-20 flex items-center justify-center"
        >
          <img
            src={logo}
            alt="DermAI Logo"
            className="w-full h-full object-contain"
          />
        </motion.div>
      )}
    </div>
  );
}