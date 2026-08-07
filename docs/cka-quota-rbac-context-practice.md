# CKA Homelab: Resource Quotas, RBAC Aggregation, and Context Practice

Runbook for the "namespace resource management + RBAC + kubeconfig" corner
of the CKA syllabus, run against the 3 control-plane / 4 worker cluster from
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md). Everything here is
`kubectl`-only — no SSH to nodes required — so run it from your workstation
kubeconfig or from `k8s-server-1`.

```bash
kubectl get nodes   # sanity check before starting
```

## Checklist

- [ ] Create a ResourceQuota limiting a namespace to 4 CPUs, 8Gi memory, 10 pods
- [ ] Create a LimitRange setting default requests/limits for containers in a namespace
- [ ] Test: try to deploy a pod exceeding the quota — observe rejection
- [ ] Create an aggregated ClusterRole combining view permissions across multiple API groups
- [ ] Practice: `kubectl config set-context`, switch contexts, set default namespace on a context

---

## 0. Namespace for this practice

```bash
kubectl create namespace quota-demo
```

## 1. ResourceQuota — 4 CPUs, 8Gi memory, 10 pods

```yaml
# resourcequota.yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: compute-quota
  namespace: quota-demo
spec:
  hard:
    requests.cpu: "4"
    requests.memory: 8Gi
    limits.cpu: "4"
    limits.memory: 8Gi
    pods: "10"
```

```bash
kubectl apply -f resourcequota.yaml
kubectl describe resourcequota compute-quota -n quota-demo
```

A `ResourceQuota` only constrains what it has a `hard` key for — pods
without both requests *and* limits set are rejected outright once a quota
covering CPU/memory exists in the namespace, which is what step 2's
`LimitRange` is for.

## 2. LimitRange — default container requests/limits

```yaml
# limitrange.yaml
apiVersion: v1
kind: LimitRange
metadata:
  name: default-limits
  namespace: quota-demo
spec:
  limits:
    - type: Container
      defaultRequest:
        cpu: "250m"
        memory: "128Mi"
      default:
        cpu: "500m"
        memory: "256Mi"
```

```bash
kubectl apply -f limitrange.yaml
kubectl describe limitrange default-limits -n quota-demo
```

Any pod created in `quota-demo` without explicit `resources` now gets
`250m`/`128Mi` requests and `500m`/`256Mi` limits injected automatically —
confirm with `kubectl get pod <name> -n quota-demo -o yaml | grep -A4 resources:`
on a plain pod.

## 3. Test — exceed the quota and observe rejection

**CPU/memory rejection** — request more than the whole namespace is allowed.
`kubectl run` dropped its `--requests`/`--limits` flags back when the old
generators were deprecated (pre-1.18), so use a plain pod manifest instead:

```yaml
# quota-buster.yaml
apiVersion: v1
kind: Pod
metadata:
  name: quota-buster
  namespace: quota-demo
spec:
  containers:
    - name: quota-buster
      image: nginx
      resources:
        requests:
          cpu: "5"
          memory: "1Gi"
        limits:
          cpu: "5"
          memory: "1Gi"
```

```bash
kubectl apply -f quota-buster.yaml
```

Expect an immediate `Error from server (Forbidden): ... exceeded quota:
compute-quota, requested: limits.cpu=5,requests.cpu=5, used: ...,
limited: limits.cpu=4,requests.cpu=4`.

**Pod-count rejection** — scale past the `pods: "10"` cap with a
Deployment so the failure shows up as events instead of a client error:

```bash
kubectl create deployment quota-fill -n quota-demo --image=nginx --replicas=11
kubectl get pods -n quota-demo   # only 10 Running/Pending, 11th missing
kubectl describe deployment quota-fill -n quota-demo   # ReplicaSet events show FailedCreate
kubectl get events -n quota-demo --field-selector reason=FailedCreate
```

Cleanup before moving on:

```bash
kubectl delete deployment quota-fill -n quota-demo
kubectl delete pod quota-buster -n quota-demo --ignore-not-found
```

## 4. Aggregated ClusterRole across multiple API groups

Build a `multi-view` ClusterRole out of two narrower ClusterRoles (one for
`apps`, one for `batch`) using the aggregation label pattern that the
built-in `view`/`edit`/`admin` roles use internally.

```yaml
# aggregated-clusterroles.yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: view-apps
  labels:
    rbac.example.com/aggregate-to-multiview: "true"
rules:
  - apiGroups: ["apps"]
    resources: ["deployments", "replicasets", "statefulsets", "daemonsets"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: view-batch
  labels:
    rbac.example.com/aggregate-to-multiview: "true"
rules:
  - apiGroups: ["batch"]
    resources: ["jobs", "cronjobs"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: multi-view
aggregationRule:
  clusterRoleSelectors:
    - matchLabels:
        rbac.example.com/aggregate-to-multiview: "true"
rules: []   # the control plane fills this in from the matching ClusterRoles above
```

```bash
kubectl apply -f aggregated-clusterroles.yaml

# confirm the control plane merged the rules in
kubectl get clusterrole multi-view -o yaml
```

`rules` on `multi-view` starts empty and is populated asynchronously by the
`kube-controller-manager`'s `ClusterRoleAggregation` controller — if it
still shows `[]` seconds after apply, re-check the label key/value matches
exactly between the selector and the two source ClusterRoles.

Sanity-check with `kubectl auth can-i` and a bound ServiceAccount:

```bash
kubectl create serviceaccount multi-viewer -n quota-demo
kubectl create clusterrolebinding multi-viewer-binding \
  --clusterrole=multi-view \
  --serviceaccount=quota-demo:multi-viewer

kubectl auth can-i list deployments --as=system:serviceaccount:quota-demo:multi-viewer
kubectl auth can-i list jobs --as=system:serviceaccount:quota-demo:multi-viewer
kubectl auth can-i delete deployments --as=system:serviceaccount:quota-demo:multi-viewer   # expect "no"
```

## 5. Practice — `kubectl config set-context`

```bash
# see what's already there
kubectl config get-contexts

# create a new context pointed at quota-demo (adjust --cluster/--user to
# match what `kubectl config view` actually shows for your kubeconfig)
kubectl config set-context quota-practice \
  --cluster=kubernetes \
  --user=kubernetes-admin \
  --namespace=quota-demo

# switch to it
kubectl config use-context quota-practice
kubectl config current-context
kubectl get pods   # no -n flag needed, defaults to quota-demo

# change the default namespace on the *current* context without recreating it
kubectl config set-context --current --namespace=default

# switch back to whatever context you started from
kubectl config use-context <original-context-name>
```

---

## Cleanup

```bash
kubectl delete clusterrolebinding multi-viewer-binding
kubectl delete clusterrole multi-view view-apps view-batch
kubectl config delete-context quota-practice
kubectl delete namespace quota-demo
```

## Troubleshooting notes specific to this environment

- **`kubectl run --requests=...` rejected with a validation error, not a
  quota error:** older `kubectl` versions don't support `--requests`/
  `--limits` on `kubectl run`; fall back to a one-off pod manifest with
  `resources:` set explicitly instead.
- **Pod exceeding quota fails silently instead of erroring:** check whether
  it went through a controller (Deployment/ReplicaSet) rather than a bare
  `kubectl run` — controller-created pods fail admission the same way, but
  the error lands in `kubectl describe`/events on the ReplicaSet, not as a
  client-side error message.
- **`multi-view` ClusterRole `rules: []` never fills in:** `aggregationRule`
  only merges rules from ClusterRoles matching the label selector *at the
  time they exist* — if `multi-view` was applied before `view-apps`/
  `view-batch`, that's fine (the controller re-syncs), but a typo in the
  label key (`rbac.example.com/...` vs whatever you used) will silently
  match nothing.
- **`kubectl config set-context` with wrong `--cluster`/`--user`:** these
  must match names already present in `kubectl config view`, not the
  context name itself — a common mix-up is passing the desired *context*
  name into `--cluster`.
