# elsa-assignment

DevOps take-home: a local multi-node Kubernetes "production" (k3d, spot / on-demand / GPU
nodepools) driven entirely from Docker Compose.

## Quick start

```bash
git clone https://github.com/fznx-io/elsa-assignment && cd elsa-assignment
docker compose up -d
./scripts/run-all.sh
```

Only Docker (with Compose v2) is needed on the host. Everything else runs in the toolbox container.

> Work in progress: full write-up (architecture, script reference, decisions, troubleshooting) to follow.
