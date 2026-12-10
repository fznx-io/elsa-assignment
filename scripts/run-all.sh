#!/usr/bin/env bash
# Run every numbered task script in order (00, 20, 25, 30, ...). Each one is idempotent.
# Host-side runner: each script re-executes itself inside the toolbox container.
set -euo pipefail
cd "$(dirname "$0")"

for s in [0-8][0-9]-*.sh; do
  printf '\n\033[1;35m######## %s ########\033[0m\n' "$s"
  bash "./$s"
done
printf '\n\033[1;32mAll scripts finished.\033[0m\n'
