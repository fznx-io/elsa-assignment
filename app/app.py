"""quote-api: a random motivational quote with a fixed ~100ms of CPU work per request."""

import os
import random
import subprocess
import time

import anyio
from fastapi import FastAPI, Request, Response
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
# The GIL gives one process ~1 CPU, so burning more quotes at once adds no throughput,
# only GIL contention that would starve /healthz. Extra requests queue here instead.
QUOTE_LIMITER = anyio.CapacityLimiter(int(os.environ.get("QUOTE_CONCURRENCY", "2")))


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

app = FastAPI(title="quote-api", docs_url=None, redoc_url=None, openapi_url=None)


@app.middleware("http")
async def record_metrics(request: Request, call_next):
    start = time.perf_counter()
    response = await call_next(request)
    path = request.url.path if request.url.path in KNOWN_PATHS else "other"  # bound cardinality
    LATENCY.labels(path).observe(time.perf_counter() - start)
    REQUESTS.labels(request.method, path, str(response.status_code)).inc()
    return response


@app.get("/healthz")
async def healthz():
    return {"status": "ok"}


@app.get("/readyz")
async def readyz():
    # Ready once the module (and calibration) has loaded; nothing external to check.
    return {"status": "ready", "work_units": WORK}


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/api/quote")
async def quote():
    # The burn runs in a worker thread so the event loop (and /healthz, /metrics) stays
    # responsive while quotes are being computed.
    await anyio.to_thread.run_sync(burn, WORK, limiter=QUOTE_LIMITER)
    QUOTES_SERVED.inc()
    return {"quote": random.choice(QUOTES), "host": os.environ.get("HOSTNAME", "local")}


# GATE DEMO (never merged): a planted command-injection bug to prove the SAST gate fails.
@app.get("/debug/ping")
def ping(host: str):
    return {"out": subprocess.run(f"ping -c1 {host}", shell=True, capture_output=True, text=True).stdout}
