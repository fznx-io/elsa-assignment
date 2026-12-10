#!/usr/bin/env bash
# 99 — Delete the k3d cluster and stop the toolbox. Not run by run-all.sh.
# (`docker compose down` alone leaves the k3d containers running: k3d created them, not compose.)
set -euo pipefail
cd "$(dirname "$0")/.."
CLUSTER="${CLUSTER_NAME:-acme}"
# Detach the toolbox from the k3d network first, otherwise k3d cannot delete the network.
docker network disconnect -f "k3d-${CLUSTER}" "$(docker compose ps -q toolbox 2>/dev/null || echo none)" 2>/dev/null || true
docker compose run --rm --no-deps -T toolbox k3d cluster delete "$CLUSTER"
docker compose down --remove-orphans
