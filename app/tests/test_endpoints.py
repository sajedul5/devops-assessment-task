import json
import logging

import pytest
from fastapi.testclient import TestClient

from app.config import Settings, load_settings
from app.logging_setup import JsonFormatter
from app.main import create_app


def make_settings(**overrides) -> Settings:
    base = dict(
        port=8080,
        log_level="INFO",
        app_env="test",
        app_version="9.9.9",
        api_key=None,
        chaos_enabled=False,
        shutdown_timeout=5,
    )
    base.update(overrides)
    return Settings(**base)


@pytest.fixture
def client():
    with TestClient(create_app(make_settings())) as c:
        yield c


def test_root_returns_message_status_and_version(client):
    r = client.get("/")
    assert r.status_code == 200
    assert r.json() == {"message": "Hello from DevOps Task!", "status": "running", "version": "9.9.9"}


def test_health_ok(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


def test_metrics_exposes_counters_and_histogram(client):
    client.get("/")
    client.get("/")
    body = client.get("/metrics").text
    assert 'http_requests_total{method="GET",path="/",status="200"} 2.0' in body
    assert "http_request_duration_seconds_bucket" in body
    assert "http_request_errors_total" in body


def test_unknown_paths_collapse_to_single_label(client):
    client.get("/does-not-exist-1")
    client.get("/does-not-exist-2")
    body = client.get("/metrics").text
    assert 'http_requests_total{method="GET",path="other",status="404"} 2.0' in body
    assert "does-not-exist" not in body


def test_simulate_error_disabled_by_default(client):
    assert client.get("/simulate/error").status_code == 404


def test_simulate_error_counts_as_error():
    with TestClient(create_app(make_settings(chaos_enabled=True))) as c:
        assert c.get("/simulate/error").status_code == 500
        body = c.get("/metrics").text
    assert 'http_request_errors_total{method="GET",path="/simulate/error"} 1.0' in body


def test_simulate_error_requires_api_key_when_configured():
    with TestClient(create_app(make_settings(chaos_enabled=True, api_key="s3cret"))) as c:
        assert c.get("/simulate/error").status_code == 401
        assert c.get("/simulate/error", headers={"X-Api-Key": "s3cret"}).status_code == 500


def test_settings_from_env(monkeypatch):
    monkeypatch.setenv("PORT", "9000")
    monkeypatch.setenv("LOG_LEVEL", "debug")
    monkeypatch.setenv("APP_ENV", "staging")
    monkeypatch.setenv("CHAOS_ENABLED", "true")
    s = load_settings()
    assert (s.port, s.log_level, s.app_env, s.chaos_enabled) == (9000, "DEBUG", "staging", True)


def test_json_log_format():
    record = logging.LogRecord("app", logging.INFO, __file__, 1, "request", None, None)
    record.path = "/"
    record.status = 200
    line = json.loads(JsonFormatter().format(record))
    assert line["level"] == "info" and line["msg"] == "request"
    assert line["path"] == "/" and line["status"] == 200


def test_setup_logging_emits_json_to_stdout(capsys):
    from app.logging_setup import setup_logging

    setup_logging("INFO")
    logging.getLogger("app").info("hello", extra={"env": "test"})
    line = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert line["msg"] == "hello" and line["env"] == "test"
    assert logging.getLogger("uvicorn.access").disabled


def test_exception_is_logged_in_json():
    try:
        raise ValueError("boom")
    except ValueError:
        import sys

        record = logging.LogRecord("app", logging.ERROR, __file__, 1, "failed", None, sys.exc_info())
    assert "ValueError: boom" in json.loads(JsonFormatter().format(record))["exc"]
