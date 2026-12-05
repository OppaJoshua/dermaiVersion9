"""
DERMAI - FastAPI Main Application
AI inference API for skin condition classification
"""

import os
os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "2")

from contextlib import asynccontextmanager
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse

from app.config import ALLOWED_ORIGINS, DEBUG, MODEL_PATH, CLASS_NAMES, validate_config
from app.services.model_loader import model_loader
from app.services.skin_validator import skin_validator
from app.routers import predict as predict_router
from app.schemas.prediction import HealthResponse


# ============================================
# LIFESPAN — Load model ONCE at startup
# ============================================

@asynccontextmanager
async def lifespan(app: FastAPI):
    """Load model at startup, cleanup at shutdown"""
    print("=" * 70)
    print("=== DERMAI - Starting FastAPI AI Backend ===")
    print("=" * 70)
    
    # Validate config
    validate_config()
    print("  [OK] Config validated")
    print(f"   Model: {MODEL_PATH}")
    print(f"   Classes: {CLASS_NAMES}")
    
    # Load skin validator first (it's the pre-check)
    print("\n[..] Loading human-skin validator...")
    skin_validator.load()

    # Load the skin-condition classifier
    print("\n[..] Loading skin-condition classifier...")
    model_loader.load()
    
    print("=" * 70)
    print("=== API ready to serve requests! ===")
    print("=" * 70)
    
    yield  # App runs here
    
    # Cleanup (optional)
    print("[..] Shutting down DERMAI AI Backend")


# ============================================
# APP INITIALIZATION
# ============================================

app = FastAPI(
    title="DERMAI AI API",
    description="AI inference API for skin condition classification using ResNet50",
    version="1.0.0",
    debug=DEBUG,
    lifespan=lifespan,
)

def _sanitize_error(err):
    clean = dict(err)
    if "ctx" in clean:
        clean["ctx"] = {k: str(v) for k, v in clean["ctx"].items()}
    return clean

@app.exception_handler(RequestValidationError)
async def validation_exception_handler(request, exc):
    print("=== [422 VALIDATION ERROR] ===")
    print("URL:", request.url)
    print("Content-Type:", request.headers.get("content-type"))
    sanitized = [_sanitize_error(e) for e in exc.errors()]
    return JSONResponse(status_code=422, content={"detail": sanitized})

# CORS — allow verified frontend origins (wildcard regex restricted to local DEBUG mode)
_cors_kwargs = {
    "allow_origins": ALLOWED_ORIGINS,
    "allow_credentials": True,
    "allow_methods": ["*"],
    "allow_headers": ["*"],
}
if DEBUG:
    _cors_kwargs["allow_origin_regex"] = ".*"

app.add_middleware(CORSMiddleware, **_cors_kwargs)


# ============================================
# ROUTES
# ============================================

# Include prediction router
app.include_router(predict_router.router)


@app.get("/", tags=["Root"])
async def root():
    """Root endpoint"""
    return {
        "service": "DERMAI AI API",
        "version": "1.0.0",
        "docs": "/docs",
        "health": "/health",
        "predict": "POST /predict",
    }


@app.get("/health", response_model=HealthResponse, tags=["Health"])
async def health():
    """Health check endpoint — requires both ResNet50 classifier and skin validator"""
    classifier_loaded = model_loader._model is not None
    validator_loaded = skin_validator._model is not None
    both_loaded = classifier_loaded and validator_loaded

    payload = {
        "status": "healthy" if both_loaded else "loading",
        "model_loaded": both_loaded,
        "classifier_loaded": classifier_loaded,
        "skin_validator_loaded": validator_loaded,
        "model_path": str(MODEL_PATH),
        "classes": CLASS_NAMES,
        "version": "1.0.0",
    }
    return JSONResponse(status_code=200 if both_loaded else 503, content=payload)


# ============================================
# MAIN — For direct `python main.py` run
# ============================================

if __name__ == "__main__":
    import uvicorn
    from app.config import HOST, PORT
    
    uvicorn.run(
        "app.main:app",
        host=HOST,
        port=PORT,
        reload=DEBUG,
    )