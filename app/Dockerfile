# syntax=docker/dockerfile:1.7

# ---------- Stage 1: install dependencies ----------
# Same Python minor (3.13) and libc (Debian 13) as the runtime image, so the
# compiled wheel (pydantic-core) is ABI compatible.
FROM python:3.13-slim-trixie@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 AS build

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /build
COPY requirements.txt .
# --target gives a plain folder we can copy into distroless (no venv symlinks
# to a python binary that does not exist in the final image).
RUN pip install --target /build/deps -r requirements.txt

COPY src/app /build/app/app
# Pre-compile bytecode: the runtime filesystem is read-only.
RUN python -m compileall -q /build/deps /build/app

# ---------- Stage 2: minimal runtime ----------
# Distroless: no shell, no package manager, runs as uid 65532 ("nonroot").
FROM gcr.io/distroless/python3-debian13:nonroot@sha256:72de1dda9d4c52c370e2ef2d93c28e3e1a8193c92058b7dfa42bace38a83d114

ARG APP_VERSION=0.0.0-dev
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small FastAPI service with Prometheus metrics and JSON logs" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.source="https://github.com/sajedul5/devops-assessment-task" \
      org.opencontainers.image.licenses="NOASSERTION"

ENV PYTHONPATH=/app/deps:/app \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    APP_VERSION=${APP_VERSION} \
    PORT=8080

WORKDIR /app
COPY --from=build --chown=0:0 /build/deps /app/deps
COPY --from=build --chown=0:0 /build/app /app

USER 65532:65532
EXPOSE 8080

# No curl/wget in distroless, so the check uses the Python interpreter itself.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python3", "-c", "import os,urllib.request; urllib.request.urlopen('http://127.0.0.1:%s/health' % os.environ.get('PORT','8080'), timeout=2)"]

# Exec form: python is PID 1 and receives SIGTERM directly.
ENTRYPOINT ["python3", "-m", "app"]
