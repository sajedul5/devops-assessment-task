"""DevOps task web service: /, /health, /metrics."""

from __future__ import annotations

import logging
import time
from contextlib import asynccontextmanager

import uvicorn
from fastapi import FastAPI, Header, HTTPException, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, CollectorRegistry, Counter, Histogram, generate_latest

from .config import Settings, load_settings
from .logging_setup import setup_logging

log = logging.getLogger("app")


def create_app(settings: Settings | None = None) -> FastAPI:
    settings = settings or load_settings()

    # A private registry per app instance keeps tests isolated.
    registry = CollectorRegistry()
    requests_total = Counter(
        "http_requests_total", "Total HTTP requests.", ["method", "path", "status"], registry=registry
    )
    errors_total = Counter(
        "http_request_errors_total", "Total HTTP requests that returned 5xx.", ["method", "path"], registry=registry
    )
    latency = Histogram(
        "http_request_duration_seconds",
        "HTTP request latency in seconds.",
        ["method", "path"],
        buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0),
        registry=registry,
    )

    @asynccontextmanager
    async def lifespan(_: FastAPI):
        log.info("starting", extra={"env": settings.app_env, "version": settings.app_version})
        yield
        # Runs after uvicorn received SIGTERM and drained in-flight requests.
        log.info("shutdown complete")

    app = FastAPI(
        title="devops-task",
        version=settings.app_version,
        lifespan=lifespan,
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
    )
    app.state.settings = settings

    @app.middleware("http")
    async def observe(request: Request, call_next):
        start = time.perf_counter()
        status = 500
        try:
            response = await call_next(request)
            status = response.status_code
            return response
        finally:
            elapsed = time.perf_counter() - start
            # Use the route template (e.g. "/items/{id}"), never the raw URL, so
            # label cardinality stays bounded. Unmatched paths collapse to "other".
            route = request.scope.get("route")
            path = getattr(route, "path", "other")
            if path != "/metrics":
                requests_total.labels(request.method, path, str(status)).inc()
                latency.labels(request.method, path).observe(elapsed)
                if status >= 500:
                    errors_total.labels(request.method, path).inc()
            level = logging.ERROR if status >= 500 else logging.INFO
            if path not in ("/health", "/metrics") or status >= 400:
                log.log(
                    level,
                    "request",
                    extra={
                        "method": request.method,
                        "path": path,
                        "status": status,
                        "duration_ms": round(elapsed * 1000, 2),
                        "client_ip": request.client.host if request.client else None,
                    },
                )

    @app.get("/")
    async def root():
        return {"message": "Hello from DevOps Task!", "status": "running", "version": settings.app_version}

    @app.get("/health")
    async def health():
        # The service has no downstream dependencies, so "process is serving
        # requests" is the right signal for both liveness and readiness.
        return {"status": "ok"}

    @app.get("/metrics")
    async def metrics():
        return Response(generate_latest(registry), media_type=CONTENT_TYPE_LATEST)

    @app.get("/simulate/error")
    async def simulate_error(x_api_key: str | None = Header(default=None)):
        if not settings.chaos_enabled:
            raise HTTPException(status_code=404)
        if settings.api_key and x_api_key != settings.api_key:
            raise HTTPException(status_code=401, detail="invalid api key")
        log.error("simulated failure requested")
        return JSONResponse(status_code=500, content={"error": "simulated failure"})

    return app


def run() -> None:
    settings = load_settings()
    setup_logging(settings.log_level)
    # uvicorn installs SIGTERM/SIGINT handlers: it stops accepting connections,
    # waits up to timeout_graceful_shutdown for in-flight requests, then runs the
    # lifespan shutdown hook.
    uvicorn.run(
        create_app(settings),
        host="0.0.0.0",  # noqa: S104 - container must listen on all interfaces
        port=settings.port,
        log_config=None,
        access_log=False,
        timeout_graceful_shutdown=settings.shutdown_timeout,
        server_header=False,
    )


if __name__ == "__main__":
    run()
