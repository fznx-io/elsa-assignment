# Part 3 — Troubleshooting `troubleshoot/broken-app.yaml`

Result: `troubleshoot/fixed-app.yaml` makes `troubleshoot/verify.sh` print `PASS`. The
`default-deny` NetworkPolicy is kept as is, and no node label or taint is touched.
Every change is marked `# FIX` in the file.

Replay it: `./scripts/30-troubleshoot.sh --from-broken` applies the broken file, shows the
failures, applies the fix and runs `verify.sh`. `./scripts/30-troubleshoot.sh` just applies
the fix and verifies.

## How I approached it

The bugs are layered: each one hides the next. A pod that can't be scheduled never shows
its bad image, and a pod that never starts never shows its bad probes. So I worked one layer
at a time: fix what the events show, re-apply, look again. The same few commands did almost
all the work:

```bash
kubectl -n troubleshoot get pods -o wide
kubectl -n troubleshoot get events --sort-by=.lastTimestamp
kubectl -n troubleshoot describe pod <pod>
```

| # | Object | Symptom | Root cause |
|---|--------|---------|------------|
| 1 | web | `Pending`, `Insufficient memory` | requests/limits `memory: 16Gi` |
| 2 | ai-inference | `Pending`, `didn't match Pod's node affinity/selector` | `nodeSelector` key `node-type` instead of `acme.io/node-type` |
| 3 | ai-inference | `Pending`, `had untolerated taint(s)` | no toleration for `nvidia.com/gpu:NoSchedule` |
| 4 | web | `ContainerCreating`, `FailedMount` | volume references ConfigMap `web-conf`, the real one is `web-config` |
| 5 | web | `ErrImagePull` / `ImagePullBackOff` | tag `nginx:1.25.99` does not exist |
| 6 | web | Running but `0/1`, restarting | probes on port 8080, nginx listens on 80 |
| 7 | web-svc | no endpoints | selector `app: webapp`, pods are `app: web` |
| 8 | web-svc | (masked by 7) connection refused | `targetPort: 8080`, nginx listens on 80 |
| 9 | namespace | smoke test `Couldn't connect to server` | `default-deny` with no allow rules |

---

## 1. web: Pending, `Insufficient memory`

**Symptom**
```
$ kubectl -n troubleshoot get pods -o wide
NAME                            READY   STATUS    RESTARTS   AGE   IP       NODE
ai-inference-75ffc89584-kq69p   0/1     Pending   0          25s   <none>   <none>
web-6d699f8fcd-d42rc            0/1     Pending   0          25s   <none>   <none>
web-6d699f8fcd-pb5gv            0/1     Pending   0          25s   <none>   <none>

$ kubectl -n troubleshoot get events --sort-by=.lastTimestamp
Warning  FailedScheduling  pod/web-6d699f8fcd-d42rc  0/5 nodes are available: 1 node(s) had
  untolerated taint(s), 4 Insufficient memory. preemption: ... Preemption is not helpful
```

**Diagnosis**
```
$ kubectl -n troubleshoot get deploy web -o jsonpath='{.spec.template.spec.containers[0].resources}'
{"limits":{"cpu":"500m","memory":"16Gi"},"requests":{"cpu":"100m","memory":"16Gi"}}

$ kubectl get nodes -o custom-columns=NODE:.metadata.name,MEM:.status.allocatable.memory
k3d-acme-agent-0    10161120Ki      # ~9.7 GiB, every node (k3d nodes share the Docker VM)
```

**Root cause.** A 16 GiB request is larger than any node's allocatable memory, so the
scheduler has nowhere to put the pod. nginx serving one static page needs a few MiB.
This one depends on the machine: on a Docker host with more than 16 GiB, the pod would
schedule and the bug would go unnoticed until real nodes ran out of memory. It is wrong
either way, because the request reserves 16 GiB per replica.

**Fix.** `requests.memory: 32Mi`, `limits.memory: 128Mi`.

## 2 + 3. ai-inference: Pending, wrong label key and no toleration

**Symptom**
```
Warning  FailedScheduling  pod/ai-inference-75ffc89584-kq69p  0/5 nodes are available:
  1 node(s) had untolerated taint(s), 4 node(s) didn't match Pod's node affinity/selector.
```
Two separate reasons are in that one message. 4 nodes fail the selector, and the 5th node,
the GPU node, fails on its taint.

**Diagnosis**
```
$ kubectl -n troubleshoot get deploy ai-inference -o jsonpath='{.spec.template.spec.nodeSelector}'
{"node-type":"gpu"}

$ kubectl get nodes -L node-type -L acme.io/node-type
NAME                STATUS   ROLES           NODE-TYPE   NODE-TYPE
k3d-acme-agent-3    Ready    <none>                      gpu      # only acme.io/node-type is set

$ kubectl get nodes -l acme.io/node-type=gpu -o jsonpath='{.items[0].spec.taints}'
[{"effect":"NoSchedule","key":"nvidia.com/gpu","value":"true"}]
```

**Root cause.**
- **Selector:** it uses the label key `node-type`, which no node has. The GPU node is labeled
  `acme.io/node-type=gpu`.
- **Taint:** even with the right selector, the pod doesn't tolerate the GPU node's taint
  `nvidia.com/gpu=true:NoSchedule`. That is the taint's job: keeping ordinary workloads off
  expensive GPU nodes.

A selector says "only there". A toleration says "allowed there". A GPU workload needs both.

**Fix.**
```yaml
nodeSelector:
  acme.io/node-type: gpu
tolerations:
  - key: nvidia.com/gpu
    operator: Exists      # matches the taint with or without a value (see handoff notes)
    effect: NoSchedule
```
Result: `ai-inference-...  1/1 Running  k3d-acme-agent-3`, the GPU node.

## 4. web: ContainerCreating, `FailedMount`

This appeared once the pods could be scheduled.

**Symptom**
```
Warning  FailedMount  pod/web-6bf6fcb47b-49qp7  MountVolume.SetUp failed for volume "html" :
  configmap "web-conf" not found
```

**Diagnosis**
```
$ kubectl -n troubleshoot get configmap
NAME               DATA   AGE
kube-root-ca.crt   1      2m22s
web-config         1      2m22s

$ kubectl -n troubleshoot get deploy web -o jsonpath='{.spec.template.spec.volumes}'
[{"configMap":{"defaultMode":420,"name":"web-conf"},"name":"html"}]
```

**Root cause.** A typo: the volume references `web-conf`, but the ConfigMap is `web-config`.
The kubelet won't start a container whose ConfigMap volume can't be mounted. The pod sits in
`ContainerCreating` and retries forever, and nothing ever crashes, which makes it easy to miss.

**Fix.** `configMap.name: web-config`.

## 5. web: `ErrImagePull`, tag does not exist

**Symptom**
```
Warning  Failed  pod/web-548d556dc6-2v6r6  Failed to pull image "nginx:1.25.99": ... failed to
  resolve reference "docker.io/library/nginx:1.25.99": docker.io/library/nginx:1.25.99: not found
Normal   BackOff pod/web-548d556dc6-2v6r6  Back-off pulling image "nginx:1.25.99"
```

**Diagnosis.** `not found`, as opposed to `unauthorized` or a timeout, means the registry is
reachable but the tag doesn't exist. To confirm without a cluster:
`curl -s -o /dev/null -w '%{http_code}' https://hub.docker.com/v2/repositories/library/nginx/tags/1.25.99`
returns `404`.

**Root cause.** nginx 1.25 ended at 1.25.5, so `1.25.99` never existed.

**Fix.** `nginx:1.30.9-alpine`, the current stable line. Bumping to the next 1.25 tag would
only swap a missing image for an end-of-life one.

## 6. web: Running but never Ready, then restarted

**Symptom**
```
web-86d7f99df5-n5q69   0/1   Running   2 (5s ago)   46s
Warning  Unhealthy  Readiness probe failed: Get "http://10.42.1.8:8080/": connect: connection refused
Warning  Unhealthy  Liveness probe failed: Get "http://10.42.1.8:8080/": connect: connection refused
Normal   Killing    Container nginx failed liveness probe, will be restarted
```

**Diagnosis.** Check what nginx actually listens on:
```
$ kubectl -n troubleshoot exec web-86d7f99df5-n5q69 -- sh -c 'grep -h listen /etc/nginx/conf.d/*.conf; netstat -tln'
    listen       80;
tcp        0      0 0.0.0.0:80              0.0.0.0:*               LISTEN
```

**Root cause.** Both probes target port 8080, but the container listens on 80. The readiness
probe failing keeps the pod out of the Service. The liveness probe failing makes the kubelet
restart a perfectly healthy nginx every ~15s.

**Fix.** Name the container port (`name: http`, `containerPort: 80`) and point both probes
at `port: http`. That way the port number is written in one place only.

## 7 + 8. web-svc: no endpoints, wrong targetPort

**Symptom**
```
$ ./troubleshoot/verify.sh
[6/7] Service must have ready endpoints...
FAIL: Service 'web-svc' has no endpoints (selector/targetPort?)

$ kubectl -n troubleshoot get endpointslices -l kubernetes.io/service-name=web-svc
NAME            ADDRESSTYPE   PORTS     ENDPOINTS   AGE
web-svc-p5q6t   IPv4          <unset>   <unset>     4m11s
```

**Diagnosis**
```
$ kubectl -n troubleshoot get svc web-svc -o jsonpath='selector={.spec.selector} targetPort={.spec.ports[0].targetPort}'
selector={"app":"webapp"} targetPort=8080

$ kubectl -n troubleshoot get pods -l app=webapp
No resources found in troubleshoot namespace.
$ kubectl -n troubleshoot get pods -l app=web --show-labels
web-8887577d5-mswq4   1/1   Running   ...   app=web,pod-template-hash=8887577d5
```

**Root cause.**
- **Selector:** it is `app: webapp`, but the pods are labeled `app: web`, so the Service
  selects nothing.
- **targetPort:** `8080` is a second, independent bug. While the selector selected nothing,
  this one couldn't show. Once the selector matched, traffic would have gone to pod port
  8080 and been refused, because nginx listens on 80. I found it by reading the Service
  next to the container spec rather than waiting for the next failure.

**Fix.** `selector: {app: web}` and `targetPort: http`, the named port from #6.
```
$ kubectl -n troubleshoot get endpointslices -l kubernetes.io/service-name=web-svc
NAME            ADDRESSTYPE   PORTS   ENDPOINTS              AGE
web-svc-p5q6t   IPv4          80      10.42.1.9,10.42.0.10   4m18s
```

## 9. NetworkPolicy: smoke test cannot connect

**Symptom**
```
[7/7] In-cluster smoke test through the Service...
--- smoke-test logs ---
curl: (7) Failed to connect to web-svc.troubleshoot.svc.cluster.local port 80 after 0 ms: Couldn't connect to server
FAIL: smoke test failed (check NetworkPolicy/DNS/Service path)
```

**Diagnosis.** The Service has endpoints now, so the blocker sits between the client and
the pods.
```
$ kubectl -n troubleshoot get networkpolicy
NAME           POD-SELECTOR   AGE
default-deny   <none>         5m          # podSelector {} = every pod; Ingress + Egress; no rules

# a throwaway pod with the smoke-client label, same path as the Job:
$ kubectl -n troubleshoot run dnsprobe --rm -i --restart=Never --image=busybox:1.36 \
    -l app=smoke-client -- sh -c 'wget -q -T 3 -O- http://web-svc'
wget: can't connect to remote host (10.43.238.30): Connection refused
```

**Root cause.** `default-deny` selects every pod in the namespace for both Ingress and
Egress and allows nothing. Traffic only flows where another policy explicitly allows it.

**Fix: least privilege, with `default-deny` untouched.** Two new policies:
- **`smoke-client-egress`:** pods labeled `app=smoke-client` may send DNS queries to
  kube-dns in `kube-system` only (UDP and TCP 53; TCP for large or truncated answers), and
  may reach `app=web` on TCP 80.
- **`web-ingress`:** `app=web` accepts TCP 80 from `app=smoke-client` only.

Policies match pod IPs after the Service's address translation, so a pod-selector rule for
`app=web` also covers traffic sent to `web-svc`.

**Checked both directions:**
```
# smoke-client label -> allowed
$ kubectl -n troubleshoot run smoke-like ... -l app=smoke-client -- wget -q -T 3 -O- http://web-svc
<html><body><h1>TROUBLESHOOT-OK</h1></body></html>

# no label, same namespace -> still blocked
$ kubectl -n troubleshoot run intruder ... -- wget -q -T 3 -O- http://web-svc
wget: can't connect to remote host (10.43.238.30): Connection refused

# another namespace -> still blocked
$ kubectl -n quote run intruder ... -- wget -q -T 3 -O- http://web-svc.troubleshoot
wget: can't connect to remote host (10.43.238.30): Connection refused
```

**A finding about k3s.** k3s enforces NetworkPolicy with an embedded kube-router. Under
`default-deny`, I found that **in-cluster egress was not actually blocked**: a pod in
`troubleshoot` could still resolve DNS and reach pods in other namespaces by pod IP. External
egress and all ingress were blocked. So on this cluster, `web-ingress` alone turns the smoke
test green.

I still ship the egress rules. The policy declares `Egress`, and Calico, Cilium or the VPC
CNI's policy engine in production would block the DNS query and the call to `web`. Then the
smoke test would fail with `Could not resolve host` instead of `Couldn't connect`. A fix that
only works because the local CNI is lenient isn't a fix.

---

## Handoff notes (outside broken-app.yaml)

- **`prepare.sh` only works on clusters that label control-plane nodes with a non-empty value.**
  It treats a node as a worker when its `node-role.kubernetes.io/control-plane` label value is
  empty. k3s sets that label to `"true"`, so the server is excluded correctly. kind and kubeadm
  set it to `""`, so prepare.sh would label the control-plane node as spot. One more reason
  the harness uses k3d.
- **The two GPU taints don't match.** Part 3's node is tainted `nvidia.com/gpu=true:NoSchedule`,
  while Part 5 specifies `nvidia.com/gpu:NoSchedule` with no value. A toleration using
  `operator: Equal, value: "true"` would match only the first. `operator: Exists` matches both.
- **System pods can sit on the GPU node.** CoreDNS or metrics-server can be scheduled on the
  GPU node before prepare.sh taints it, and `NoSchedule` doesn't evict them.
  `scripts/10-platform.sh` restarts them so they move off.
