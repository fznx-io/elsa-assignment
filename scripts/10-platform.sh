#!/usr/bin/env bash
# 10 — Platform tweaks on top of stock k3s. Idempotent.
#   * Traefik: 2 replicas off spot nodes + PDB, so a spot reclaim cannot take ingress down
#   * CoreDNS / metrics-server / local-path: if they were scheduled on the GPU node before
#     prepare.sh tainted it (NoSchedule does not evict), restart them so they move off it
source "$(dirname "$0")/lib.sh"

log "Traefik: 2 replicas, off spot (HelmChartConfig)"
until kubectl get crd helmchartconfigs.helm.cattle.io >/dev/null 2>&1; do sleep 2; done
kubectl apply -f platform/traefik-config.yaml
# k3s's helm-controller re-renders Traefik asynchronously: wait for the new spec, then the rollout.
for _ in $(seq 1 60); do
  [ "$(kubectl -n kube-system get deploy traefik -o jsonpath='{.spec.replicas}' 2>/dev/null)" = "2" ] && break
  sleep 5
done
kubectl -n kube-system rollout status deploy/traefik --timeout=180s

gpu_nodes=$(kubectl get nodes -l acme.io/node-type=gpu -o jsonpath='{.items[*].metadata.name}')
for d in coredns metrics-server local-path-provisioner; do
  on_gpu=""
  for n in $gpu_nodes; do
    if kubectl -n kube-system get pods -o wide --no-headers | grep "^$d-" | grep -qw "$n"; then on_gpu=1; fi
  done
  if [ -n "$on_gpu" ]; then
    log "$d is on the GPU node; restarting it so it reschedules elsewhere"
    kubectl -n kube-system rollout restart "deploy/$d"
    kubectl -n kube-system rollout status "deploy/$d" --timeout=180s
  fi
done

kubectl -n kube-system get pods -o wide --no-headers | awk '{printf "  %-45s %s\n", $1, $7}'
ok "Platform ready"
