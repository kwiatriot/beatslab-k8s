# ICA Runbook: Install Istio & Deploy Bookinfo

Runbook for the Week 13 Tuesday homelab session in the
[ICA study plan](https://app.notion.com/p/kwiatriot/ICA-Istio-Certified-Associate-37271b08930781f3a245d13896f33885) —
install Istio on the kubeadm cluster from
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md) and deploy Bookinfo to
confirm sidecar injection works end to end.

Runs entirely from your workstation against the cluster's kubeconfig
(`~/.kube/config` pointed at the `10.0.31.59:6443` VIP) — no SSH into any
node required. **Exam pins Istio to v1.29**; the install step below pins the
download to match rather than pulling whatever `latest` resolves to that day.
(This doc initially said v1.26, then briefly v1.30 — the certification is
actually pinned to v1.29, currently 1.29.6. Reconfirm against the
[release notes](https://istio.io/latest/news/releases/) before locking in a
patch version, same as the CKA doc does for the Kubernetes version.)

---

## 0. Prerequisites

- `kubectl` already configured against the cluster (step 7 of
  `cka-cluster-bootstrap.md`) and passing `kubectl get nodes`
- All 7 nodes `Ready` with the CNI installed (step 8 of the same doc) —
  Istio's own pods need pod networking up first

## 1. Download istioctl matching Istio v1.29

```bash
curl -L https://istio.io/downloadIstio | ISTIO_VERSION=1.29.6 sh -
export PATH="$PWD/istio-1.29.6/bin:$PATH"
istioctl version --remote=false
```

Check the [Istio release notes](https://istio.io/latest/news/releases/) for
the current 1.29.x patch before running this — bump `ISTIO_VERSION` (and the
matching path in the `export`) to whatever patch is latest, since the exam
tracks the minor version (1.29) not a specific patch.

## 2. Install Istio demo profile

```bash
istioctl install --set profile=demo -y
```

The `demo` profile installs the ingress **and** egress gateways plus
relaxed resource requests — meant for learning/demoing, not production. It's
what the study plan's later weeks (Gateways, ServiceEntry/egress) assume is
already present, so use it here rather than `default`.

## 3. Verify the install

```bash
istioctl verify-install
```

Confirms every resource istioctl just applied (CRDs, `istiod` Deployment,
ingress/egress gateway Deployments) actually reached the cluster in the
expected shape — separate from step 6's sidecar-injection check, which
verifies the *data plane* side instead.

## 4. Label default namespace for auto sidecar injection

```bash
kubectl label namespace default istio-injection=enabled
kubectl get namespace -L istio-injection
```

This label is what `istiod`'s mutating webhook checks before injecting the
`istio-proxy` sidecar into a pod at creation time — it only affects pods
created *after* the label is applied, not anything already running.

## 5. Deploy Bookinfo sample app

```bash
kubectl apply -f samples/bookinfo/platform/kube/bookinfo.yaml
kubectl get pods -w
```

`samples/` ships inside the istioctl download from step 1
(`istio-1.29.6/samples/bookinfo/...`) — run this from that directory, or
reference the full path.

## 6. Verify sidecar injection

```bash
kubectl get pods
```

Expect `2/2` under `READY` for every Bookinfo pod (`details`, `productpage`,
`ratings`, `reviews-v1/v2/v3`) — one container is the app, the other is the
injected `istio-proxy` sidecar. `1/1` here means the namespace label from
step 4 didn't take before these pods were created; delete the pods (their
Deployments will recreate them) rather than reapplying the YAML.

## 7. Confirm the app works internally

```bash
kubectl exec "$(kubectl get pod -l app=ratings -o jsonpath='{.items[0].metadata.name}')" \
  -c ratings -- curl -sS productpage:9080/productpage | grep -o "<title>.*</title>"
```

Expect `<title>Simple Bookstore App</title>`. This confirms east-west traffic
between meshed pods works over their sidecars — `-c ratings` targets the app
container specifically since the pod now has two containers per step 6, and
`curl` here is going straight through the mesh (pod-to-Service DNS) rather
than through the ingress gateway, which is Wednesday's task.

## 8. Delete/uninstall a version

Two different things can need deleting: the Istio control plane running
*in the cluster*, and an old istioctl *download on your workstation*. Useful
when bumping to a new minor version (this doc has moved 1.26 → 1.30 → 1.29
as the actual pinned exam version got nailed down) — clear out the old one
so `istioctl` on your `PATH` and the control plane in the cluster don't
drift apart.

**Remove Istio from the cluster:**

```bash
istioctl uninstall --purge -y
kubectl delete namespace istio-system
```

`--purge` removes cluster-scoped resources (CRDs, mutating/validating
webhooks, cluster roles) in addition to the control plane itself, not just
the `istiod`/gateway Deployments — without it, stale CRDs and the injection
webhook can linger and interfere with a fresh install. `-y` skips the
confirmation prompt (same convention as `install`). The `istio-system`
namespace itself isn't removed by `uninstall`, hence the second command.

If you're running multiple control plane **revisions** side by side (the
canary-upgrade pattern from Week 17), target just one with `-r`/`--revision`
instead of tearing down everything:

```bash
istioctl uninstall --revision canary -y
```

**Remove an old istioctl download locally**, once nothing on your `PATH`
still needs it:

```bash
rm -rf ./istio-1.30.3
```

`istio.io/downloadIstio` doesn't install anything system-wide — each version
just unpacks into its own `istio-<version>/` directory in the current
working directory — so "uninstalling" a version locally is just deleting
that directory and removing it from `PATH`/`export` in your shell profile if
you'd pinned it there.

---

## Troubleshooting notes

- **`istioctl install` hangs or times out:** check `kubectl get pods -n
  istio-system` — a `Pending` `istiod` or gateway pod usually means the
  `demo` profile's resource requests don't fit on the worker nodes; check
  `kubectl describe pod -n istio-system <pod>` for `Insufficient cpu/memory`.
- **Pods stay `1/1` after the namespace label:** the webhook only fires at
  pod creation. Confirm the label actually landed
  (`kubectl get ns default -o jsonpath='{.metadata.labels}'`), then recycle
  the pods (`kubectl delete pod -l app=<name>` or roll the Deployment) rather
  than re-`apply`-ing `bookinfo.yaml`, which won't touch already-running pods.
- **`istioctl verify-install` reports missing CRDs:** usually means step 2
  was interrupted partway through — rerun `istioctl install --set
  profile=demo -y`, it's idempotent.
- **`curl` in step 7 hangs or connection-refuses:** confirms envoy sidecar
  isn't ready yet — `kubectl get pods` and wait for `2/2`/`Running` on all
  Bookinfo pods before retrying, or check `kubectl logs <pod> -c
  istio-proxy` for the sidecar's own startup errors.
