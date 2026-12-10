#!/usr/bin/env bash
# 20 — Install ArgoCD (Helm), then deploy quote-api through an ArgoCD Application that
# syncs charts/quote-api from this repo on GitHub. The app itself is never helm-installed.
# Idempotent: helm upgrade --install + kubectl apply.
source "$(dirname "$0")/lib.sh"

ARGOCD_CHART_VERSION=10.20.6   # ArgoCD v3.6.4

log "Installing ArgoCD (chart $ARGOCD_CHART_VERSION)"
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
helm upgrade --install argocd argo/argo-cd \
  --version "$ARGOCD_CHART_VERSION" \
  --namespace argocd --create-namespace \
  --values platform/argocd/values.yaml \
  --wait --timeout 10m >/dev/null
ok "ArgoCD $(helm -n argocd list -f '^argocd$' -o json | jq -r '.[0].app_version') installed"

log "Applying the quote-api Application"
kubectl apply -f platform/argocd/quote-api-app.yaml

log "Waiting for ArgoCD to sync and the app to become Healthy"
for i in $(seq 1 90); do
  sync=$(kubectl -n argocd get application quote-api -o jsonpath='{.status.sync.status}' 2>/dev/null || true)
  health=$(kubectl -n argocd get application quote-api -o jsonpath='{.status.health.status}' 2>/dev/null || true)
  [ "$sync" = "Synced" ] && [ "$health" = "Healthy" ] && break
  [ $((i % 6)) -eq 0 ] && echo "  sync=${sync:-?} health=${health:-?}"
  sleep 5
done
[ "$sync" = "Synced" ] && [ "$health" = "Healthy" ] || {
  kubectl -n argocd get application quote-api -o yaml | sed -n '/^status:/,$p' | head -40
  die "quote-api did not become Synced/Healthy"
}
kubectl -n quote rollout status deploy/quote-api --timeout=300s
ok "ArgoCD: quote-api Synced / Healthy ($(kubectl -n argocd get application quote-api -o jsonpath='{.status.sync.revision}' | cut -c1-12))"

log "Placement (prefer spot, at least one on on-demand)"
"$(dirname "$0")/lib/placement.sh"

log "Ingress check"
for _ in $(seq 1 30); do
  curl -fsS "$INGRESS_INTERNAL/api/quote" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "$INGRESS_INTERNAL/api/quote"; echo
ok "From your host:  curl http://localhost:${HTTP_PORT}/api/quote"
ok "ArgoCD UI:       http://argocd.localhost:${HTTP_PORT}  (admin / $(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d))"
