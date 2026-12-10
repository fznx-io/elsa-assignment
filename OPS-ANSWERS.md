# Part 7 — Ops answers

## 1. EKS 1.33 → 1.35 with zero downtime

The EKS control plane moves one minor version at a time, so this is two hops. Nodes may run
up to 3 minors behind the control plane, so they only need to be rolled once, at the end.

1. **Prepare, in staging first.**
   - Check EKS Upgrade Insights, and scan manifests and Helm releases with `pluto`.
   - Confirm every controller supports 1.35: Karpenter, the AWS Load Balancer Controller,
     the mesh, ArgoCD.
   - Audit PDBs (no `maxUnavailable: 0`) and look for single-replica workloads.
2. **Control plane → 1.34.** Then update CoreDNS, VPC CNI and the EBS/EFS CSI drivers to
   versions compatible with it. Smoke-test.
3. **Control plane → 1.35**, then the same add-ons again.
4. **Nodes → 1.35 AMIs.**
   - With Karpenter: bump the EC2NodeClass AMI alias. Drift replaces nodes within the
     NodePool disruption budgets and the PDBs.
   - Order: system pool, then general, then GPU.
5. **kube-proxy last**, so it is never newer than the kubelets.

**Top risks**
1. **Removed APIs or controllers that don't support 1.35.** The control plane can't be
   downgraded. Mitigate with the pre-checks, staging, and blue/green clusters for truly
   risky jumps.
2. **The node rollout causing an outage.** PDBs that are too strict stall it; ones that are
   too loose, or single replicas, drop traffic. Long GPU jobs get killed. Mitigate with
   budgets, `karpenter.sh/do-not-disrupt`, and watching SLOs during the roll.
3. **Add-on and networking problems.** VPC CNI running out of IPs during the surge, CoreDNS
   config drift, CSI volumes stuck attached. Mitigate with prefix delegation, spare subnet
   space, and add-on versions pinned in IaC.

## 2. Spot reclaims paging at 3 AM

Page on user impact and on failures nothing will fix by itself. A spot node going away is
expected, and automation handles it.

- **Handle interruptions gracefully.** Karpenter, or Node Termination Handler, consumes the
  2-minute EC2 interruption notice, then cordons, drains and deletes the node. A node that
  is deleted never goes `Unreachable`, so most of the storm disappears at the source.
- **Scope the node alert.** Unreachable or NotReady **on-demand and system** nodes page
  immediately. For spot nodes (joined on `kube_node_labels` capacity type), page only after
  **15 minutes**. A reclaimed node is gone in about 2; one still unreachable after 15 is a
  real fault.
- **Inhibit, don't silence.** A `SpotInterruptionReceived` info alert, from Karpenter's
  interruption metric or the EventBridge event, inhibits node alerts for that node in
  Alertmanager. A node that dies **without** an interruption notice still pages. That's the
  failure we must not miss.
- **Alert per nodepool, not per node.** Group by nodepool, and alert when more than 30% of a
  pool is unreachable. A mass reclaim becomes one page, not 40.
- **Page on what users feel:** SLO burn rate (errors, latency), pods Pending for more than
  10 minutes, Karpenter failing to launch nodes, PDBs blocking drains.
- **Review page volume weekly.** Any page that needed no action gets fixed or downgraded.

## 3. Cloudflare-fronted site, mobile LCP 5s

1. **Split the LCP.** Use PageSpeed or CrUX field data, plus WebPageTest on a mobile
   profile. If TTFB is 1.5s or more, the HTML is the problem. If TTFB is fast, it's the LCP
   resource.
2. **Read the headers.** Run `curl -sI -A '<mobile UA>' https://site/` twice and look at
   `cf-cache-status`, `cache-control`, `age`, `vary` and `set-cookie`.
   - `DYNAMIC`: Cloudflare doesn't cache HTML by default, only static file extensions.
   - `MISS` twice, or `BYPASS`: something is defeating the cache.
   - `HIT` with a growing `age`: caching works, so go to step 5.
3. **Check the Cloudflare rules:**
   - a Cache Rule marking the marketing paths "Eligible for cache", with an Edge TTL;
   - rule order and expression mistakes (wrong hostname, wrong path);
   - a bypass-on-cookie rule tripped by an analytics or consent cookie that every visitor has;
   - legacy Page Rules, a Worker in front, Development Mode left on;
   - `utm_*` and `gclid` query strings splitting the cache key (ignore them in the cache key);
   - `Vary: User-Agent` splitting mobile from desktop.
4. **Check the origin:**
   - HTML sent with `Cache-Control: private/no-store` or `max-age=0`: fix with `s-maxage`
     plus `stale-while-revalidate`, or an Edge TTL override;
   - `Set-Cookie` on every page, which makes it uncacheable;
   - the origin's own TTFB, bypassing Cloudflare:
     `curl --resolve site:443:<origin-ip> -w '%{time_starttransfer}'`;
   - Tiered Cache, and the HTML hit ratio in Cloudflare Analytics.
5. **If HTML is a fast `HIT`, the problem is the page itself:** an oversized hero image (AVIF
   via Polish or Image Resizing, `fetchpriority=high`, a preload), render-blocking CSS/JS,
   web fonts, client-side rendering. Confirm in lab tests, then in 28 days of field data.

## 4. Application secrets on EKS

**External Secrets Operator (ESO) + AWS Secrets Manager**
- Secrets live in Secrets Manager, with KMS encryption, rotation, versions and a CloudTrail
  audit of every read.
- ESO syncs them into namespaced Kubernetes Secrets. Each cluster authenticates with Pod
  Identity or IRSA, scoped by IAM to its own paths (`prod/<team>/*`).
- Git holds only the `ExternalSecret` manifests, which fits ArgoCD.
- Costs: a runtime dependency on AWS (cached, with a refresh interval) and about $0.40 per
  secret per month. The value still lands in a Kubernetes Secret, so rely on EKS's KMS
  envelope encryption and tight RBAC.

**SOPS or Sealed Secrets (encrypted in Git)**
- Simple, no cloud dependency, reviewed in PRs.
- Across several clusters it hurts. Sealed Secrets keys are per cluster, so the same secret
  is sealed N times, and losing a key loses its secrets.
- Rotation means re-encrypting and committing. Reads aren't audited. Anyone who once held a
  decryption key can read the Git history forever.

**Pick ESO + Secrets Manager.** With multiple production clusters, one audited source of
truth with rotation and IAM scoping beats managing per-cluster keys, and nothing secret
lives in Git.
- Use one `ClusterSecretStore` and one IAM role per cluster and environment, with a
  `refreshInterval` of about 1h.
- Restart pods with Reloader after a rotation.
- Use the Secrets Store CSI driver only where a value must never become a Kubernetes Secret.
