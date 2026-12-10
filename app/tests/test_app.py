import os
import time

os.environ["QUOTE_CPU_MS"] = "100"

import app as quote_app  # noqa: E402

from fastapi.testclient import TestClient  # noqa: E402

client = TestClient(quote_app.app)


def test_health_and_ready():
    assert client.get("/healthz").status_code == 200
    assert client.get("/readyz").status_code == 200


def test_quote_returns_json_and_does_cpu_work():
    start = time.process_time()
    resp = client.get("/api/quote")
    cpu = time.process_time() - start
    assert resp.status_code == 200
    assert resp.json()["quote"] in quote_app.QUOTES
    assert 0.05 < cpu < 0.3, f"expected ~100ms CPU, got {cpu:.3f}s"


def test_metrics_exposes_custom_series():
    client.get("/api/quote")
    client.get("/nope")
    body = client.get("/metrics").text
    assert "quotes_served_total" in body
    assert 'http_requests_total{code="200",method="GET",path="/api/quote"}' in body
    assert 'path="other"' in body
    assert "/nope" not in body
    assert "http_request_duration_seconds_bucket" in body
