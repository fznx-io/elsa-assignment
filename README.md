# elsa-assignment

[![golden-rule](https://github.com/fznx-io/elsa-assignment/actions/workflows/golden-rule.yml/badge.svg)](https://github.com/fznx-io/elsa-assignment/actions/workflows/golden-rule.yml)
[![quote-api](https://github.com/fznx-io/elsa-assignment/actions/workflows/ci.yml/badge.svg)](https://github.com/fznx-io/elsa-assignment/actions/workflows/ci.yml)

A local "production" cluster: k3d with spot, on-demand and GPU nodepools, driven entirely
from Docker Compose. It runs a small Python API deployed by ArgoCD from this repo, a spot
reclaim drill, a troubleshooting exercise, and a GitLab → GitHub Actions migration.

Image: **`ghcr.io/fznx-io/quote-api:<git-sha>`** (public, amd64 + arm64, cosign-signed).

## Quick start

```bash
git clone https://github.com/fznx-io/elsa-assignment && cd elsa-assignment
docker compose up -d
./scripts/run-all.sh
```

The host only needs Docker with Compose v2. A fresh run takes about 3–6 minutes, most of it
image pulls. Then:

```bash
curl http://localhost:8080/api/quote      # the app, through the ingress
# browse http://argocd.localhost:8080       # ArgoCD UI (admin password is printed by 20-deploy.sh)
./scripts/99-teardown.sh                  # delete the cluster and stop compose
```

The [`golden-rule`](.github/workflows/golden-rule.yml) workflow runs those exact three
commands, then `run-all.sh` a second time to prove the scripts can be re-run safely. It runs
on clean x86 **and** ARM runners on every push, standing in for the reviewer.

## Architecture

```mermaid
flowchart TB
  user(["curl localhost:8080"])
  subgraph compose["docker compose up -d"]
    toolbox["toolbox container<br/>kubectl · helm · terraform · k6 · k3d<br/>./scripts bind-mounted"]
  end
  subgraph gh["GitHub"]
    ci["Actions: test · Semgrep · Trivy<br/>build · cosign sign"]
    repo["repo: charts/quote-api"]
    ghcr[("GHCR<br/>quote-api:git-sha")]
  end
  subgraph k3d["k3d cluster 'acme': 1 server + 4 agents, created by the toolbox via docker.sock"]
    lb["k3d serverlb<br/>host :8080 → :80"]
    subgraph platform["platform, kept off spot: server-0 + on-demand node"]
      traefik["Traefik × 2"]
      argocd["ArgoCD"]
    end
    svc["Service quote-api<br/>HPA 3–10 · PDB"]
    subgraph spot["spot nodepool: agent-0, agent-1"]
      p1["quote-api"]
      p2["quote-api"]
    end
    subgraph od["on-demand nodepool: agent-2"]
      p3["quote-api"]
    end
    subgraph gpu["GPU nodepool: agent-3, tainted"]
      ai["ai-inference (Part 3)"]
    end
  end
  toolbox -- "k3d cluster create · prepare.sh<br/>kubectl · helm" --> k3d
  user --> lb --> traefik --> svc --> p1 & p2 & p3
  ci -- "push image" --> ghcr
  ci -- "commit image.tag" --> repo
  argocd -- "pull chart every 60s" --> repo
  argocd -. "sync" .-> svc
```

- **Request path:** `localhost:8080` → k3d load balancer → k3s ServiceLB → Traefik (2
  replicas, kept off spot) → `quote-api` Service → pods.
- **Deploy path:** push → CI tests, scans, builds and signs the image → CI commits the new
  SHA into `charts/quote-api/values.yaml` → ArgoCD syncs it. CI has no cluster credentials.
- **Placement:** 2 replicas on spot and 1 on on-demand. Nothing from Part 2 lands on the GPU
  node or the server.

<details>
<summary><b>Bonus: the same service in production on AWS</b></summary>

```mermaid
flowchart LR
  users(["Users"]) --> cf["Cloudflare<br/>DNS · WAF · CDN cache"]
  cf --> alb["ALB<br/>(AWS Load Balancer Controller)"]
  subgraph aws["AWS account · VPC across 3 AZs"]
    alb --> ing
    subgraph eks["EKS"]
      ing["Ingress / Target groups"] --> svc["quote-api pods<br/>HPA + PDB + spread"]
      subgraph np["Karpenter NodePools"]
        sys["system: on-demand<br/>CoreDNS · ArgoCD · controllers"]
        gen["general: spot preferred,<br/>on-demand fallback"]
        gpuNp["gpu: g5/g6, spot preferred,<br/>taint nvidia.com/gpu"]
      end
      eso["External Secrets Operator"]
      otel["OTel Collector"]
      argo["ArgoCD"]
    end
    rds[("RDS Postgres<br/>Multi-AZ")]
    sm["Secrets Manager"]
    amp["Managed Prometheus<br/>+ Grafana"]
    cw["CloudWatch Logs"]
  end
  svc --> rds
  eso --> sm
  svc -. "metrics · traces" .-> otel --> amp
  svc -. logs .-> cw
  gh["GitHub Actions<br/>(OIDC → IAM role)"] -- "image" --> ecr[("ECR / GHCR")]
  argo -- "pull chart" --> git[("Git repo")]
  svc -. pull .-> ecr
```

The local harness mirrors this: spot/on-demand/GPU nodepools, ArgoCD pull-based deploys,
and an ingress with no single point of failure. EKS swaps in an ALB, Karpenter, IRSA or Pod
Identity, and managed data and observability services.
</details>

## Script reference

Every script runs from the host, re-executes itself inside the toolbox container, and is
safe to re-run.

| Script | What it does | When |
|---|---|---|
| `00-cluster.sh` | Creates k3d `acme` (1 server + 4 agents, host `:8080` → ingress), joins the toolbox to the k3d network, runs `troubleshoot/prepare.sh` | Automatically on `docker compose up -d`; re-running repairs or relabels |
| `10-platform.sh` | Traefik → 2 replicas off spot, with a PDB; moves system pods off the GPU node if they landed there before the taint | Once, after the cluster |
| `20-deploy.sh` | Installs ArgoCD (Helm), applies the `quote-api` Application, waits for Synced/Healthy, prints placement, curls the app, prints ArgoCD URL and password | Part 2 |
| `25-reclaim-drill.sh` | Drains the spot node with the most replicas under a 5 req/s curl loop, shows the rescheduling, checks a replica is still on on-demand, uncordons. **Fails on any failed request** | Part 2, any time after 20 |
| `30-troubleshoot.sh` | Applies `troubleshoot/fixed-app.yaml` and runs `verify.sh` (must print PASS). `--from-broken` replays the broken state first | Part 3 |
| `run-all.sh` | Runs `00`–`89` in order | The Golden Rule |
| `99-teardown.sh` | Deletes the k3d cluster and stops compose (`docker compose down` alone leaves k3d's containers) | When done |

Write-ups: [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) (Part 3) ·
[`MIGRATION-NOTES.md`](MIGRATION-NOTES.md) (Part 4) · [`OPS-ANSWERS.md`](OPS-ANSWERS.md)
(Part 7) · [`AI-USAGE.md`](AI-USAGE.md).

## Design decisions and trade-offs

**Harness**
- **k3d, not kind.** Agents are just containers, and k3s enforces NetworkPolicy out of the
  box. Also, `prepare.sh` picks workers by an *empty* control-plane label value: k3s sets
  that label to `true`, but kind sets it to `""`, so prepare.sh would label kind's control
  plane as spot.
- **The toolbox creates the cluster through the host's Docker socket.** That's what makes
  `docker compose up -d` alone produce a 5-node cluster. The toolbox reaches the API server
  over k3d's Docker network, not through a random host port. The scripts wait for the
  bootstrap, so `run-all.sh` can be typed straight after `up -d`.

**App (Part 1)**
- **Python, FastAPI and uvicorn, one process per pod.** Python's GIL limits a process to
  about 1 CPU, so it scales with replicas (HPA) rather than worker processes. That also keeps
  Prometheus metrics simple.
- **The CPU cost is fixed at startup.** The app measures how many loop iterations take
  ~100ms of CPU time on that machine, then does exactly that much work per quote. It doesn't
  sleep, and it doesn't use a wall-clock busy loop that would do less work as pods compete
  for CPU. That keeps a load test honest.
- **At most 2 quotes are computed at once per pod; extra requests queue.** More would add no
  throughput, only contention that slows `/healthz` until liveness probes kill healthy pods
  under load. Measured: `/healthz` takes about 0.1s with 40 quotes in flight, versus 0.5s
  with 8 before the limit.

**Placement (Part 2)**
- **Rules:**
  - required node affinity `capacity ∈ {spot, on-demand}`;
  - preferred affinity for spot (weight 100);
  - spread across the capacity label, `maxSkew: 1`, hard;
  - spread across nodes, soft.
- **Why the hard capacity spread:** with 3 replicas, the second one can never join the first
  on spot, so at least one replica always runs on on-demand.
- **Why the per-node spread is soft:** a hard one would leave evicted pods Pending during a
  drain, because Kubernetes still counts the cordoned node as an empty slot.
- **`nodeTaintsPolicy: Honor`** removes drained nodes from the count, so if every spot node
  is reclaimed at once, all pods fall back to on-demand instead of going Pending. I tested
  this by draining both spot nodes.
- **Trade-off:** `maxSkew: 1` makes scale-out about 50/50 spot and on-demand (5 and 5 at 10
  replicas). That costs more than "prefer spot" alone, which suits a high-priority service.
  A cost-first service would use a larger skew, or `minDomains`.
- **Other choices:**
  - The chart sets no `replicas`, so ArgoCD and the HPA don't fight over the count.
  - The PDB uses `maxUnavailable: 1` and `unhealthyPodEvictionPolicy: AlwaysAllow`.
  - A `preStop` sleep keeps a pod serving until Traefik has dropped its endpoint.
- **Traefik is the ingress:** it comes with k3s, and ingress-nginx was retired in March 2026.
  k3s ships it as a single replica that could sit on a spot node, so `10-platform.sh` makes it
  2 replicas off spot.
- **Images are deployed through Git:** CI commits the new SHA into the chart. It's auditable,
  `git revert` rolls back, and CI has no cluster credentials. ArgoCD Image Updater would avoid
  the bot commits but adds a component.
- **ArgoCD deploys from GitHub `main`, not from your local clone.** Local edits to the chart
  won't deploy until they're pushed. That's how GitOps works, but it's worth knowing when
  experimenting.

**Cut, and why**
- **Parts 5 and 6:** not done. I picked Part 4 because the GitLab → GitHub Actions migration
  is real work on your platform team, and spent the time on making its gates provably block.
- **TLS on the local ingress, ArgoCD managing itself, the descheduler, SSO:** they add moving
  parts without proving anything new on a laptop. In production the descheduler would
  rebalance pods after a reclaim. Locally, `25-reclaim-drill.sh` re-spreads before draining.
- **CoreDNS and metrics-server HA:** k3s manages these and resets edits on restart.
  `quote-api` traffic doesn't depend on DNS, which Traefik bypasses by routing to pod IPs, so
  the drill isn't affected. In production they'd run on the on-demand system nodepool.

## Troubleshooting on the reviewer's machine

| Symptom | Cause | Fix |
|---|---|---|
| `run-all.sh` says "Docker is not reachable" | Docker Desktop, Colima or OrbStack isn't running | Start it and re-run |
| `port is already allocated` for 8080, or bootstrap fails | Something else uses 8080 | `echo HTTP_PORT=18080 > .env && ./scripts/99-teardown.sh && docker compose up -d && ./scripts/run-all.sh`. The port is set when the cluster is created, hence the teardown |
| Pods `Pending` / `Insufficient memory`, very slow ArgoCD, OOM kills | Docker VM too small. The stack uses ~2.5 GB idle. Colima's default (2 CPU / 2 GB) is not enough | Give Docker ≥ 4 CPU / 6 GB (Docker Desktop → Resources, or `colima start --cpu 4 --memory 6`), then tear down and re-run |
| Linux: k3s nodes crash-loop, `too many open files` | inotify limits too low for 5 k3s nodes | `sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288` |
| Rootless Docker / non-default socket: bootstrap can't reach Docker | The socket isn't at `/var/run/docker.sock` | `echo DOCKER_SOCK=/run/user/$(id -u)/docker.sock >> .env` |
| Anything else during bootstrap | — | `docker compose logs toolbox`. After fixing, `docker compose restart toolbox` re-runs the bootstrap |

Apple Silicon and x86 both work. Every image (k3s, toolbox, quote-api) is multi-arch, and CI
runs the whole flow on both architectures.
