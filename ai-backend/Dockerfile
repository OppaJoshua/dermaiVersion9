# ==============================================================================
# DermAI AI Backend — Google Cloud Run Container Image
# ==============================================================================
# Build context: ai-backend/
# Note: Both .h5 models are kept out of Git (.gitignore) and packaged strictly
#       into the private Artifact Registry image during Cloud Build.
# ==============================================================================

FROM python:3.10-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    TF_CPP_MIN_LOG_LEVEL=2

# Minimal system libraries required by opencv-python-headless, Pillow, and TensorFlow
RUN apt-get update && apt-get install -y --no-install-recommends \
    libglib2.0-0 \
    libgomp1 \
    libgl1 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Install Python dependencies first for layer caching
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

# Copy application source and the two required pre-trained HDF5 models explicitly
# (.env and credentials are NEVER copied into the image)
COPY app/ ./app/
COPY models/unfreeze_best.h5 ./models/unfreeze_best.h5
COPY models/skin_validator_final.h5 ./models/skin_validator_final.h5

# Non-root runtime user
RUN useradd --create-home --shell /usr/sbin/nologin appuser \
    && chown -R appuser:appuser /app
USER appuser

# Production defaults matching verified local calibration (overridable via Cloud Run env vars)
ENV HOST=0.0.0.0 \
    PORT=8080 \
    DEBUG=false \
    MODEL_PATH=models/unfreeze_best.h5 \
    SKIN_VALIDATOR_THRESHOLD=0.65 \
    CALIBRATION_ENABLED=true \
    CALIBRATION_TEMPERATURE=1.492 \
    CLASSIFIER_CONFIDENCE_FALLBACK=60.0 \
    CONFIDENCE_HIGH=80 \
    CONFIDENCE_MEDIUM=60

EXPOSE 8080

# Single Uvicorn worker bound to 0.0.0.0 and Cloud Run's PORT (default 8080)
CMD ["sh", "-c", "uvicorn app.main:app --host 0.0.0.0 --port ${PORT:-8080} --workers 1"]
