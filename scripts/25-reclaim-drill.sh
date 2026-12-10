#!/usr/bin/env bash
# 25 — Spot reclaim drill. Drains the spot node running the most quote-api replicas while a
# curl loop hits the service through the ingress, shows the pods rescheduling, checks a
# replica is still on on-demand, then uncordons. Fails if any request failed.
# Idempotent: the node is always uncordoned on exit (trap), even if the drill fails.
source "$(dirname "$0")/lib.sh"

NS=quote
SEL=app.kubernetes.io/name=quote-api
URL="$INGRESS_INTERNAL/api/quote"
CURL_LOG=$(mktemp)

kubectl -n "$NS" rollout status deploy/quote-api --timeout=120s >/dev/null \
  || die "quote-api is not deployed; run scripts/20-deploy.sh first"

# Topology spread is only enforced at scheduling time, so an earlier drill (or a real
# reclaim) can leave every replica on on-demand. Re-spread first so the drill means something.
on_spot=$(kubectl -n "$NS" get pods -l "$SEL" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
  | xargs -I{} kubectl get node {} -o jsonpath='{.metadata.labels.acme\.io/capacity}{"\n"}' | grep -c '^spot$' || true)
if [ "$on_spot" -eq 0 ]; then
  log "No replica on spot (left over from an earlier reclaim); restarting to re-apply placement"
  kubectl -n "$NS" rollout restart deploy/quote-api
  kubectl -n "$NS" rollout status deploy/quote-api --timeout=180s
fi

# The spot node hosting the most replicas: the reclaim that hurts the most.
NODE=$(kubectl -n "$NS" get pods -l "$SEL" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
  | sort | uniq -c | sort -rn | awk '{print $2}' \
  | while read -r n; do
      [ "$(kubectl get node "$n" -o jsonpath='{.metadata.labels.acme\.io/capacity}')" = spot ] && { echo "$n"; break; }
    done)
[ -n "$NODE" ] || NODE=$(kubectl get nodes -l acme.io/capacity=spot -o jsonpath='{.items[0].metadata.name}')

cleanup() {
  kill "${CURL_PID:-}" 2>/dev/null || true
  kubectl uncordon "$NODE" >/dev/null 2>&1 && echo "  (uncordoned $NODE)"
  rm -f "$CURL_LOG"
}
trap cleanup EXIT

log "Before: placement"
"$(dirname "$0")/lib/placement.sh"

log "Starting traffic: curl $URL every 0.2s"
( while true; do
    curl -s -o /dev/null -m 3 -w '%{http_code}\n' "$URL" >> "$CURL_LOG" || echo 000 >> "$CURL_LOG"
    sleep 0.2
  done ) &
CURL_PID=$!
sleep 3

log "Simulating spot reclaim: draining $NODE"
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=180s

log "Waiting for replacement pods"
kubectl -n "$NS" rollout status deploy/quote-api --timeout=180s
kubectl -n "$NS" wait --for=condition=Ready pod -l "$SEL" --timeout=120s >/dev/null
sleep 5

log "After: placement ($NODE cordoned)"
"$(dirname "$0")/lib/placement.sh"
kubectl -n "$NS" get events --sort-by=.lastTimestamp \
  --field-selector involvedObject.kind=Pod 2>/dev/null | grep -E 'Killing|Scheduled|Started' | tail -8 | sed 's/^/  /'

kill "$CURL_PID" 2>/dev/null; wait "$CURL_PID" 2>/dev/null || true
total=$(wc -l < "$CURL_LOG" | tr -d ' ')
good=$(grep -c '^200$' "$CURL_LOG" || true)
bad=$((total - good))

log "Uncordoning $NODE (spread is enforced at scheduling time only; pods are not moved back)"
kubectl uncordon "$NODE"

log "Traffic during the drill: $good/$total requests OK, $bad failed"
[ "$bad" -eq 0 ] || { sort "$CURL_LOG" | uniq -c | sed 's/^/  /'; die "requests failed during the reclaim"; }
ok "Service stayed up through the spot reclaim"
