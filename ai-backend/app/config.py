"""
DERMAI - AI Backend Configuration
Central config for paths, settings, class mappings
"""

import os
from pathlib import Path
from dotenv import load_dotenv

# ============================================
# PATHS & ENVIRONMENT
# ============================================

# Base directory (ai-backend/)
BASE_DIR = Path(__file__).resolve().parent.parent

# Load environment variables
if (BASE_DIR / ".env").exists():
    load_dotenv(BASE_DIR / ".env")
load_dotenv()

# Model path
MODEL_PATH = BASE_DIR / os.getenv("MODEL_PATH", "models/unfreeze_best.h5").lstrip("./")

# ============================================
# SERVER CONFIGURATION
# ============================================

HOST = os.getenv("HOST", "0.0.0.0")
PORT = int(os.getenv("PORT", 8000))
DEBUG = os.getenv("DEBUG", "True").lower() == "true"

# CORS origins (comma-separated)
# Local dev (DEBUG=True) preserves localhost/LAN origins; production (DEBUG=False)
# strictly uses only explicitly configured ALLOWED_ORIGINS.
_LOCAL_DEFAULT_ORIGINS = (
    "http://localhost:5173",
    "http://localhost:5174",
    "http://127.0.0.1:5173",
    "http://127.0.0.1:5174",
    "http://localhost:3000",
    "http://localhost:8081",
    "http://localhost:8082",
    "http://127.0.0.1:8081",
    "http://192.168.100.42:8081",
)

_raw_allowed_origins = os.getenv("ALLOWED_ORIGINS")
if _raw_allowed_origins is not None:
    ALLOWED_ORIGINS = [
        origin.strip().rstrip("/")
        for origin in _raw_allowed_origins.split(",")
        if origin.strip()
    ]
elif DEBUG:
    ALLOWED_ORIGINS = list(_LOCAL_DEFAULT_ORIGINS)
else:
    ALLOWED_ORIGINS = []

if DEBUG:
    for _default_origin in _LOCAL_DEFAULT_ORIGINS:
        if _default_origin not in ALLOWED_ORIGINS:
            ALLOWED_ORIGINS.append(_default_origin)

# ============================================
# MODEL CONFIGURATION
# ============================================

INPUT_SIZE = (224, 224)

# Class names in the EXACT order the model outputs them
# This order matches training: sorted alphabetically from flow_from_directory
CLASS_NAMES = [
    "Acne_Vulgaris",        # index 0
    "Atopic_Dermatitis",    # index 1
    "Contact_Dermatitis",   # index 2
    "Melasma",              # index 3
    "Vitiligo",             # index 4
]

# Human-readable display names
DISPLAY_NAMES = {
    "Acne_Vulgaris": "Acne Vulgaris",
    "Atopic_Dermatitis": "Atopic Dermatitis",
    "Contact_Dermatitis": "Contact Dermatitis",
    "Melasma": "Melasma",
    "Vitiligo": "Vitiligo",
}

# Mapping to Supabase skin_condition.condition_id (UUIDs from your schema)
# Used by frontend when saving results
CONDITION_UUIDS = {
    "Acne_Vulgaris":       "00000000-0000-0000-0000-000000000012",
    "Atopic_Dermatitis":   "00000000-0000-0000-0000-000000000013",
    "Contact_Dermatitis":  "00000000-0000-0000-0000-000000000014",
    "Melasma":             "00000000-0000-0000-0000-000000000015",
    "Vitiligo":            "00000000-0000-0000-0000-000000000011",
}

# ============================================
# CONFIDENCE THRESHOLDS
# ============================================

CONFIDENCE_HIGH = int(os.getenv("CONFIDENCE_HIGH", 80))
CONFIDENCE_MEDIUM = int(os.getenv("CONFIDENCE_MEDIUM", 60))


def get_confidence_level(confidence: float) -> str:
    """Convert numeric confidence to level string"""
    if confidence >= CONFIDENCE_HIGH:
        return "high"
    elif confidence >= CONFIDENCE_MEDIUM:
        return "medium"
    return "low"


# ============================================
# VALIDATION
# ============================================

def validate_config():
    """Check that required files exist at startup"""
    if not MODEL_PATH.exists():
        raise FileNotFoundError(f"Model not found at: {MODEL_PATH}")
    
    if len(CLASS_NAMES) != 5:
        raise ValueError(f"Expected 5 classes, got {len(CLASS_NAMES)}")
    
    return True


# ============================================
# HUMAN-SKIN VALIDATOR CONFIGURATION
# ============================================

# Path to the trained skin validator model
SKIN_VALIDATOR_PATH = BASE_DIR / "models" / "skin_validator_final.h5"

# Threshold for accepting an image as human skin.
# Tested on the test set: 99.70% accuracy, 0% FNR, 0.67% FPR.
# 0.5 is the natural midpoint of the sigmoid output.
SKIN_VALIDATOR_THRESHOLD = float(os.getenv("SKIN_VALIDATOR_THRESHOLD", "0.5"))

# ============================================
# CALIBRATION & CONFIDENCE FALLBACK
# ============================================

# Post-hoc temperature scaling configuration (Platt scaling / Guo et al., 2017)
# Fitted strictly on validation data NLL (T=1.492)
CALIBRATION_ENABLED: bool = (
    os.getenv("CALIBRATION_ENABLED", "true").lower() == "true"
)

try:
    CALIBRATION_TEMPERATURE: float = float(
        os.getenv("CALIBRATION_TEMPERATURE", "1.492")
    )
    if CALIBRATION_TEMPERATURE <= 0:
        raise ValueError("CALIBRATION_TEMPERATURE must be strictly positive (> 0)")
except (ValueError, TypeError) as e:
    # Safe fallback if environment contains invalid or non-positive temperature
    CALIBRATION_TEMPERATURE = 1.492

# Fallback classifier confidence threshold (calibrated confidence gate)
# Evaluated on primary close-up image. Predictions < 60.0% are rejected.
CLASSIFIER_CONFIDENCE_FALLBACK: float = float(
    os.getenv("CLASSIFIER_CONFIDENCE_FALLBACK", "60.0")
)

