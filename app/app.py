"""quote-api: a random motivational quote with a fixed ~100ms of CPU work per request."""

import os
import random
import time

from flask import Flask, Response, jsonify, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest

QUOTES = [
    "The best way out is always through. - Robert Frost",
    "It always seems impossible until it's done. - Nelson Mandela",
    "Well done is better than well said. - Benjamin Franklin",
    "What we fear doing most is usually what we most need to do. - Tim Ferriss",
    "Simplicity is prerequisite for reliability. - Edsger Dijkstra",
    "Hope is not a strategy. - Google SRE book",
    "Make it work, make it right, make it fast. - Kent Beck",
    "A journey of a thousand miles begins with a single step. - Lao Tzu",
]

REQUESTS = Counter("http_requests_total", "HTTP requests", ["method", "path", "code"])
QUOTES_SERVED = Counter("quotes_served_total", "Quotes returned by /api/quote")
LATENCY = Histogram(
    "http_request_duration_seconds", "Request latency", ["path"],
    buckets=(0.05, 0.1, 0.15, 0.2, 0.3, 0.5, 0.75, 1, 2, 5),
)
WORK_UNITS = Gauge("quote_cpu_work_units", "Loop iterations of CPU work per quote (calibrated at startup)")

KNOWN_PATHS = {"/healthz", "/readyz", "/metrics", "/api/quote"}
TARGET_CPU_SECONDS = float(os.environ.get("QUOTE_CPU_MS", "100")) / 1000


def burn(units: int) -> int:
    """Pure-Python arithmetic: holds the GIL, so it is real CPU work, not sleep."""
    acc = 0
    for i in range(units):
        acc = (acc + i * i) % 1_000_003
    return acc


def calibrate(target: float) -> int:
    """Find the loop count that costs `target` seconds of CPU time on this machine.

    Measured with process_time (CPU time, not wall clock), and done once: every request
    then does the same fixed amount of work, so latency rises honestly under contention
    instead of the app shortening its work to hit a wall-clock target.
    """
    probe = 200_000
    start = time.process_time()
    burn(probe)
    elapsed = max(time.process_time() - start, 1e-6)
    return max(1, int(probe * target / elapsed))


WORK = calibrate(TARGET_CPU_SECONDS)
WORK_UNITS.set(WORK)

app = Flask(__name__)


@app.before_request
def _start_timer():
    request.environ["start"] = time.perf_counter()


@app.after_request
def _record(resp):
    path = request.path if request.path in KNOWN_PATHS else "other"  # bound label cardinality
    LATENCY.labels(path).observe(time.perf_counter() - request.environ["start"])
    REQUESTS.labels(request.method, path, str(resp.status_code)).inc()
    return resp


@app.get("/healthz")
def healthz():
    return jsonify(status="ok")


@app.get("/readyz")
def readyz():
    # Ready once the module (and calibration) has loaded; nothing external to check.
    return jsonify(status="ready", work_units=WORK)


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)


@app.get("/api/quote")
def quote():
    burn(WORK)
    QUOTES_SERVED.inc()
    return jsonify(quote=random.choice(QUOTES), host=os.environ.get("HOSTNAME", "local"))
