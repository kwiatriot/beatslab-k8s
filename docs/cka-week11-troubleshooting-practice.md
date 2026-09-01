# CKA Homelab: Week 11 — Troubleshooting Practice

Runbook for the Week 11 (8/31–9/6) troubleshooting domain — the single
biggest slice of the CKA exam at 30%. Run against `cluster1` (the 3
control-plane / 4 worker cluster from
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md)).

**Status:** the namespace-scoped scenarios below (Monday's 5, Wednesday's
Service/NetworkPolicy pair, Thursday's PVC pair) are **already deployed and
broken** in the `week11-troubleshoot` namespace as of 2026-08-30 — go
straight to diagnosing them. The cluster-wide scenarios (Tuesday's
control-plane breaks, Wednesday's CoreDNS/kube-proxy breaks, Thursday's
node-pressure/drain/kubelet breaks, Friday's full simulation) are **not**
deployed — they take down the whole cluster (including the Istio/Bookinfo
pods from ICA practice) and can't coexist with each other, so trigger them
one at a time from the commands in each section when you're ready for that
one specifically.

```bash
kubectl config use-context cluster1
kubectl get pods -n week11-troubleshoot   # sanity check before starting
```

## Checklist

- [x] Monday — 5 application-failure scenarios (deployed)
- [x] Wednesday — Service selector mismatch, NetworkPolicy deny-all (deployed)
- [x] Thursday — PVC/StorageClass mismatch, PVC wrong-namespace (deployed)
- [ ] Tuesday — 4 control-plane component breaks (on-demand, one at a time)
- [ ] Wednesday — CoreDNS Corefile typo, kube-proxy down (on-demand)
- [ ] Wednesday — Ingress → missing Service (needs an ingress controller installed first — skipped, see note)
- [ ] Thursday — node MemoryPressure, drain without controller, kubelet down (on-demand)
- [ ] Friday — full 7-task timed simulation (on-demand, run as one block)

---

## Monday — Application Failures (deployed)

Namespace: `week11-troubleshoot`

| Pod | Symptom | What to check |
|---|---|---|
| `scenario1-bad-image` | `ImagePullBackOff` | `kubectl describe pod scenario1-bad-image -n week11-troubleshoot` — bad tag `nginx:doesnotexist` |
| `scenario2-bad-command` | `CrashLoopBackOff` | `kubectl logs scenario2-bad-command -n week11-troubleshoot --previous` |
| `scenario3-oom` | `OOMKilled`, exit 137 | `kubectl describe pod scenario3-oom -n week11-troubleshoot` → Last State |
| `scenario4-missing-cm` | `CreateContainerConfigError` | `kubectl describe pod scenario4-missing-cm -n week11-troubleshoot` — references ConfigMap `app-config-missing` |
| `scenario5-bad-init` | `Init:CrashLoopBackOff` | `kubectl logs scenario5-bad-init -n week11-troubleshoot -c init-setup` |

Work each with the standard framework: `get` → `describe` → `logs`
(`--previous` where relevant) → fix. Fixes, in order:

```bash
# 1 — correct the image tag
kubectl set image pod/scenario1-bad-image nginx=nginx:latest -n week11-troubleshoot
# (pods aren't mutable in-place for most fields; if `set image` is rejected,
#  delete and reapply with the corrected image instead — this is itself
#  useful exam practice: bare Pods can't be patched the way Deployments can)

# 2 — fix the command so it doesn't exit 1
kubectl delete pod scenario2-bad-command -n week11-troubleshoot
# then reapply with: command: ["sh", "-c", "sleep 3600"]

# 3 — raise the memory limit above what stress needs
kubectl delete pod scenario3-oom -n week11-troubleshoot
# then reapply with resources.limits.memory: "100Mi"

# 4 — create the missing ConfigMap
kubectl create configmap app-config-missing -n week11-troubleshoot --from-literal=key=value
# CreateContainerConfigError pods self-heal once the ConfigMap exists — no restart needed

# 5 — fix the init container so it doesn't fail
kubectl delete pod scenario5-bad-init -n week11-troubleshoot
# then reapply with an init command that succeeds, e.g. "sh -c 'echo ok'"
```

## Wednesday — Networking (deployed: scenarios 1 & 2)

**Scenario 1 — Service selector mismatch:**

```bash
kubectl get endpoints web-app-svc -n week11-troubleshoot   # empty
kubectl get deploy web-app -n week11-troubleshoot -o jsonpath='{.spec.template.metadata.labels}'
kubectl get svc web-app-svc -n week11-troubleshoot -o jsonpath='{.spec.selector}'
# fix:
kubectl patch svc web-app-svc -n week11-troubleshoot -p '{"spec":{"selector":{"app":"web-app"}}}'
kubectl get endpoints web-app-svc -n week11-troubleshoot   # now populated
```

**Scenario 2 — NetworkPolicy blocks all ingress:**

```bash
# prove it's blocked first
kubectl run netpol-test --rm -it --image=nicolaka/netshoot -n week11-troubleshoot \
  --restart=Never -- curl -s -m 3 netpol-target-svc

kubectl get networkpolicy -n week11-troubleshoot
kubectl describe networkpolicy deny-all-ingress -n week11-troubleshoot

# fix: allow ingress from within the namespace
kubectl patch networkpolicy deny-all-ingress -n week11-troubleshoot --type=merge -p '
{"spec":{"ingress":[{"from":[{"namespaceSelector":{}}]}]}}'

# re-test — should succeed now
kubectl run netpol-test --rm -it --image=nicolaka/netshoot -n week11-troubleshoot \
  --restart=Never -- curl -s -m 3 netpol-target-svc
```

**Scenario 4 (Ingress → nonexistent Service) — not deployed.** This
cluster has no `IngressClass`/ingress controller registered (only Istio's
gateway, which doesn't reconcile plain `Ingress` objects here), so a plain
`Ingress` resource wouldn't produce the exam's 503 symptom — it just
wouldn't do anything. If you want this one live, say so and I'll stand up
ingress-nginx first; otherwise practice it as a thought exercise: an
`Ingress` whose `backend.service.name` doesn't match any real `Service`
produces a 503 from the controller, fixed by correcting the name.

## Thursday — Storage (deployed: scenarios 1 & 2)

**Scenario 1 — PVC stuck Pending, no matching StorageClass:**

```bash
kubectl get pvc scenario1-orphan-pvc -n week11-troubleshoot
kubectl describe pvc scenario1-orphan-pvc -n week11-troubleshoot   # "storageclass ... not found"

# fix: create a StorageClass named fast-ssd + a matching static PV
cat <<'YAML' | kubectl apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: fast-ssd
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: fast-ssd-pv
spec:
  capacity:
    storage: 1Gi
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: fast-ssd
  hostPath:
    path: /mnt/scenario1-data
YAML

kubectl get pvc scenario1-orphan-pvc -n week11-troubleshoot   # Bound (once a pod consumes it, with WaitForFirstConsumer)
```

**Scenario 2 — pod references a PVC in the wrong namespace:**

```bash
kubectl describe pod scenario2-wrong-ns-pvc -n week11-troubleshoot
# Event: "persistentvolumeclaim "shared-data-pvc" not found"
# (it exists, but in "default", not "week11-troubleshoot")

# fix: create the same-named PVC in the pod's own namespace
kubectl get pvc shared-data-pvc -n default -o yaml | \
  kubectl patch -f - --local -o yaml -p '{"metadata":{"namespace":"week11-troubleshoot"}}' --dry-run=client -o yaml | \
  kubectl apply -f -
# or simpler — just author a fresh PVC manifest with namespace: week11-troubleshoot
```

---

## On-demand — cluster-wide scenarios (trigger one at a time)

These affect the whole cluster, not just the practice namespace, and
several of them (apiserver, kubelet) will cut off `kubectl` itself until
fixed. Tell me which one you want live and I'll trigger just that one;
don't run more than one of these concurrently.

### Tuesday — control-plane component breaks

```bash
# Break kube-scheduler: rename its static pod manifest on a control-plane node
ssh ubuntu@10.0.31.51 "sudo mv /etc/kubernetes/manifests/kube-scheduler.yaml /tmp/"
# observe: new pods stuck Pending (no scheduler to bind them)
# fix:
ssh ubuntu@10.0.31.51 "sudo mv /tmp/kube-scheduler.yaml /etc/kubernetes/manifests/"

# Break kube-controller-manager: bad flag in its static pod manifest
ssh ubuntu@10.0.31.51 "sudo sed -i 's/--leader-elect=true/--leader-elect=true --bogus-flag/' /etc/kubernetes/manifests/kube-controller-manager.yaml"
# observe: Deployments stop reconciling (scale a Deployment, it won't create pods)
# fix: revert the sed, or edit the file back manually

# Break kubelet on a worker
ssh ubuntu@10.0.31.54 "sudo systemctl stop kubelet"
kubectl get nodes   # k8s-worker-1 goes NotReady after ~40s
ssh ubuntu@10.0.31.54 "sudo systemctl start kubelet"

# Break kube-apiserver: syntax error in its static pod manifest (control-plane node)
ssh ubuntu@10.0.31.51 "sudo cp /etc/kubernetes/manifests/kube-apiserver.yaml /tmp/kube-apiserver.yaml.bak"
ssh ubuntu@10.0.31.51 "sudo sed -i 's/- kube-apiserver/- kube-apiserver\n    - --bogus-flag=true/' /etc/kubernetes/manifests/kube-apiserver.yaml"
# observe: kubectl now fails entirely against this node — this is the scary one
# fix (kubectl won't work, must SSH):
ssh ubuntu@10.0.31.51 "sudo cp /tmp/kube-apiserver.yaml.bak /etc/kubernetes/manifests/kube-apiserver.yaml"
```

### Wednesday — CoreDNS / kube-proxy

```bash
# Break CoreDNS: typo a plugin name in the Corefile
kubectl -n kube-system get configmap coredns -o yaml > /tmp/coredns-backup.yaml
kubectl -n kube-system edit configmap coredns   # change "forward" to "fowrard"
kubectl -n kube-system rollout restart deployment coredns
# observe: CoreDNS pods CrashLoopBackOff/Error, cluster-wide DNS resolution breaks
# fix:
kubectl -n kube-system apply -f /tmp/coredns-backup.yaml
kubectl -n kube-system rollout restart deployment coredns

# Break kube-proxy: scale its DaemonSet's pods away (or patch a bad image)
kubectl -n kube-system patch daemonset kube-proxy -p '{"spec":{"template":{"spec":{"containers":[{"name":"kube-proxy","image":"registry.k8s.io/kube-proxy:doesnotexist"}]}}}}'
# observe: Service IPs stop working even though Endpoints exist
# fix: patch back to the real kube-proxy image (check current with `kubectl -n kube-system get ds kube-proxy -o jsonpath='{.spec.template.spec.containers[0].image}'` before breaking it)
```

### Thursday — node pressure / drain / kubelet

```bash
# MemoryPressure: reuse scenario3-oom's approach at larger scale, or just
# stress the node directly
ssh ubuntu@10.0.31.55 "sudo apt-get install -y stress-ng && stress-ng --vm 2 --vm-bytes 90% --timeout 120s &"
kubectl describe node k8s-worker-2   # watch for MemoryPressure condition

# kubectl drain without a controller
kubectl run bare-pod --image=nginx -n week11-troubleshoot
kubectl drain <node-running-bare-pod> --ignore-daemonsets
# expect refusal; retry with --force to see the difference
kubectl drain <node-running-bare-pod> --ignore-daemonsets --force
kubectl uncordon <node-running-bare-pod>

# Node NotReady via kubelet misconfiguration
ssh ubuntu@10.0.31.56 "sudo cp /var/lib/kubelet/config.yaml /tmp/kubelet-config.yaml.bak"
ssh ubuntu@10.0.31.56 "sudo sed -i 's/10.0.31.5[1-3]/10.0.31.99/' /etc/kubernetes/kubelet.conf"
ssh ubuntu@10.0.31.56 "sudo systemctl restart kubelet"
kubectl get nodes   # k8s-worker-3 NotReady, can't reach apiserver
# fix:
ssh ubuntu@10.0.31.56 "sudo cp /tmp/kubelet-config.yaml.bak /var/lib/kubelet/config.yaml"
# (restore /etc/kubernetes/kubelet.conf from the backup you take before editing)
ssh ubuntu@10.0.31.56 "sudo systemctl restart kubelet"
```

### Friday — full timed simulation

Once you've cleared the individual scenarios above, ask me to assemble the
7-task simulation from the study guide as one combined break (missing
Secret, NotReady node, misrouted ConfigMap mount, broken CoreDNS, Service
selector mismatch, bad scheduler flag, and an access-mode-mismatched PVC)
and set a 2-hour timer for it — best done as its own session so it doesn't
collide with the scenarios above.

---

## Cleanup

```bash
kubectl delete namespace week11-troubleshoot
kubectl delete pvc shared-data-pvc -n default
kubectl delete storageclass fast-ssd --ignore-not-found
kubectl delete pv fast-ssd-pv --ignore-not-found
```

## Notes specific to this environment

- `cluster1` also has Istio/Bookinfo pods running in `istio-system` and
  `default` from recent ICA practice — the namespace-scoped scenarios here
  don't touch them, but every on-demand scenario in the section above does
  (they're cluster-wide by nature).
- No default `StorageClass` or CSI provisioner exists on this cluster, so
  Thursday's PVC scenarios use static `hostPath` PVs rather than dynamic
  provisioning — that's a deliberate simplification, not a symptom to
  debug.
- No ingress controller is installed, which is why Wednesday's Ingress
  scenario is a thought exercise rather than deployed — see that section
  for the tradeoff.
