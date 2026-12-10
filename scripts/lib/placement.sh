#!/usr/bin/env bash
# Print quote-api pods with the capacity type of the node they run on, and check that
# at least one replica is on on-demand. Exit 1 if none is.
set -euo pipefail
declare -A cap
while read -r node c; do cap[$node]=$c; done < <(
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.labels.acme\.io/capacity}{"\n"}{end}')
od=0
printf '  %-32s %-11s %-20s %s\n' POD STATUS NODE CAPACITY
while read -r pod phase node deleting; do
  [ -n "$deleting" ] && phase=Terminating
  c="${cap[$node]:-none}"; [ -z "$c" ] && c=none
  [ "$c" = on-demand ] && [ "$phase" = Running ] && od=$((od + 1))
  printf '  %-32s %-11s %-20s %s\n' "$pod" "$phase" "$node" "$c"
done < <(kubectl -n quote get pods -l app.kubernetes.io/name=quote-api \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.phase}{" "}{.spec.nodeName}{" "}{.metadata.deletionTimestamp}{"\n"}{end}')
[ "$od" -ge 1 ] || { echo "  no Running replica on on-demand!" >&2; exit 1; }
