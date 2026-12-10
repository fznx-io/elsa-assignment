# shellcheck shell=bash
# Sourced by every scripts/NN-*.sh.
# On the host: make sure the toolbox is up and the cluster is ready, then re-run the
# calling script inside the toolbox. Inside the toolbox: set shared variables and helpers.
# Host side must stay bash 3.2 compatible (macOS /bin/bash) and needs only docker.

set -euo pipefail

log()  { printf '\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ✔ %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

if [ -z "${IN_TOOLBOX:-}" ]; then
  REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  cd "$REPO_ROOT"

  docker info >/dev/null 2>&1 || die "Docker is not reachable. Start Docker Desktop / Colima / dockerd and retry."
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 ('docker compose') is required."

  if [ -z "$(docker compose ps -q --status running toolbox 2>/dev/null)" ]; then
    log "toolbox is not running; starting it (docker compose up -d)"
    docker compose up -d
  fi

  log "Waiting for cluster bootstrap (docker compose logs -f toolbox to follow)"
  waited=0
  until docker compose exec -T toolbox test -f /tmp/cluster-ready 2>/dev/null; do
    if docker compose exec -T toolbox test -f /tmp/cluster-failed 2>/dev/null; then
      docker compose logs --tail 40 toolbox
      die "Cluster bootstrap failed (log above). Fix the cause, then: docker compose restart toolbox"
    fi
    waited=$((waited + 5))
    [ "$waited" -le 900 ] || die "Cluster not ready after 15 min. See: docker compose logs toolbox"
    sleep 5
  done

  exec docker compose exec -T toolbox bash "scripts/$(basename "$0")" "$@"
fi

# ---- inside the toolbox ----
cd /work
CLUSTER_NAME="${CLUSTER_NAME:-acme}"
HTTP_PORT="${HTTP_PORT:-8080}"
# The k3d load balancer as seen from the toolbox (same Docker network).
INGRESS_INTERNAL="http://k3d-${CLUSTER_NAME}-serverlb"
export CLUSTER_NAME HTTP_PORT INGRESS_INTERNAL
