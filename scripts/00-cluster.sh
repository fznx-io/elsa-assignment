#!/usr/bin/env bash
# 00 — Cluster bootstrap. Runs automatically as the toolbox's command on `docker compose up -d`.
#   * k3d cluster "$CLUSTER_NAME": 1 server + 4 agents, host port $HTTP_PORT -> ingress :80
#   * joins the toolbox to the k3d network and writes a kubeconfig that targets the server LB
#   * runs troubleshoot/prepare.sh (spot x2, on-demand x1, GPU x1 labels/taints)
# Idempotent: an existing cluster is started (if stopped) and re-labeled, never recreated.
source "$(dirname "$0")/lib.sh"

K3S_IMAGE="rancher/k3s:v1.37.3-k3s1"
LB="k3d-${CLUSTER_NAME}-serverlb"

bootstrap() {
  if k3d cluster get "$CLUSTER_NAME" >/dev/null 2>&1; then
    log "Cluster '$CLUSTER_NAME' exists; making sure it is running"
    k3d cluster start "$CLUSTER_NAME" --wait --timeout 300s
  else
    log "Creating k3d cluster '$CLUSTER_NAME' (1 server + 4 agents, ingress on host port $HTTP_PORT)"
    k3d cluster create "$CLUSTER_NAME" \
      --image "$K3S_IMAGE" \
      --servers 1 --agents 4 \
      --port "${HTTP_PORT}:80@loadbalancer" \
      --k3s-arg "--tls-san=${LB}@server:*" \
      --kubeconfig-update-default=false --kubeconfig-switch-context=false \
      --wait --timeout 300s
  fi

  # Reach the API server over the k3d Docker network instead of a random host port.
  if ! docker inspect -f '{{json .NetworkSettings.Networks}}' "$(hostname)" | grep -q "\"k3d-${CLUSTER_NAME}\""; then
    docker network connect "k3d-${CLUSTER_NAME}" "$(hostname)"
  fi
  mkdir -p "$(dirname "$KUBECONFIG")"
  k3d kubeconfig get "$CLUSTER_NAME" \
    | sed -E "s#server: https://[^[:space:]]+#server: https://${LB}:6443#" > "$KUBECONFIG"
  chmod 600 "$KUBECONFIG"

  log "Waiting for all nodes to be Ready"
  until kubectl get nodes >/dev/null 2>&1; do sleep 2; done
  kubectl wait --for=condition=Ready node --all --timeout=300s

  log "Running troubleshoot/prepare.sh"
  sh troubleshoot/prepare.sh
  ok "Cluster ready"
}

if [ "${1:-}" = "--bootstrap" ]; then
  rm -f /tmp/cluster-ready /tmp/cluster-failed
  # Separate process so `set -e` stays in force (it is ignored inside an `if` condition).
  if bash "$0"; then touch /tmp/cluster-ready; else touch /tmp/cluster-failed; fi
  # Keep the toolbox alive for `docker compose exec`.
  exec sleep infinity
fi

bootstrap
