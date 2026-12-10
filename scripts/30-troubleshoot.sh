#!/usr/bin/env bash
# 30 — Part 3. Applies troubleshoot/fixed-app.yaml and runs the provided verify.sh (must print PASS).
#   ./scripts/30-troubleshoot.sh --from-broken   first applies broken-app.yaml and shows the
#                                                failing state, to replay the exercise.
# Idempotent: kubectl apply; verify.sh recreates its own smoke Job.
source "$(dirname "$0")/lib.sh"

NS=troubleshoot
if [ "${1:-}" = "--from-broken" ]; then
  log "Applying troubleshoot/broken-app.yaml"
  kubectl apply -f troubleshoot/broken-app.yaml
  sleep 20
  kubectl -n "$NS" get pods -o wide
  kubectl -n "$NS" get events --sort-by=.lastTimestamp | grep -E 'Warning' | tail -6 || true
fi

log "Applying troubleshoot/fixed-app.yaml"
kubectl apply -f troubleshoot/fixed-app.yaml
kubectl -n "$NS" rollout status deploy/web --timeout=180s
kubectl -n "$NS" rollout status deploy/ai-inference --timeout=180s

log "Running troubleshoot/verify.sh"
out=$(sh troubleshoot/verify.sh 2>&1) || { echo "$out"; die "verify.sh failed"; }
echo "$out"
echo "$out" | tail -1 | grep -qx PASS || die "verify.sh did not print PASS"
kubectl -n "$NS" get pods -o wide
ok "Part 3: verify.sh PASS"
