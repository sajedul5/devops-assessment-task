"""Runtime configuration, read only from environment variables (12-factor)."""

from __future__ import annotations

import os
from dataclasses import dataclass


@dataclass(frozen=True)
class Settings:
    port: int
    log_level: str
    app_env: str
    app_version: str
    # Sensitive value. Comes from a Kubernetes Secret / env file, never from the repo.
    # When set, /simulate/error requires the header "X-Api-Key: <value>".
    api_key: str | None
    # Enables /simulate/error (used to demo alerts and the error-spike runbook).
    chaos_enabled: bool
    # Seconds uvicorn waits for in-flight requests after SIGTERM.
    shutdown_timeout: int


def load_settings() -> Settings:
    return Settings(
        port=int(os.getenv("PORT", "8080")),
        log_level=os.getenv("LOG_LEVEL", "INFO").upper(),
        app_env=os.getenv("APP_ENV", "local"),
        app_version=os.getenv("APP_VERSION", "0.0.0-dev"),
        api_key=os.getenv("API_KEY") or None,
        chaos_enabled=os.getenv("CHAOS_ENABLED", "false").lower() in ("1", "true", "yes"),
        shutdown_timeout=int(os.getenv("SHUTDOWN_TIMEOUT", "10")),
    )
