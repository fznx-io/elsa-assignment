# syntax=docker/dockerfile:1
# ---- build: resolve dependencies into a self-contained virtualenv ----
FROM python:3.14.11-slim AS build
ENV PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
RUN python -m venv /venv
COPY requirements.txt /tmp/
RUN /venv/bin/pip install --only-binary=:all: -r /tmp/requirements.txt \
 && /venv/bin/pip uninstall -y pip

# ---- runtime: no pip cache, no build tools, non-root ----
FROM python:3.14.11-slim
ENV PATH=/venv/bin:$PATH PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
# No package manager at runtime: pip is not needed to run the app, and its vendored
# setuptools code was the only HIGH finding Trivy reported for this image.
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin app \
 && rm -rf /usr/local/lib/python3.*/site-packages/pip /usr/local/lib/python3.*/site-packages/pip-*.dist-info \
           /usr/local/lib/python3.*/ensurepip /usr/local/bin/pip*
COPY --from=build /venv /venv
WORKDIR /srv
COPY app.py ./
USER 10001:10001
EXPOSE 8080
# One process per pod: the GIL caps a Python process at ~1 CPU, so we scale with replicas
# (HPA), which also keeps prometheus_client in plain single-process mode.
# On SIGTERM uvicorn stops accepting and lets in-flight requests finish (pod grace is 30s).
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8080", \
     "--workers", "1", "--no-access-log", "--timeout-graceful-shutdown", "20"]
