# CKA Homelab: kubeadm Cluster Upgrade Runbook

Runbook for upgrading the kubeadm cluster bootstrapped in
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md) one minor version at a
time (e.g. `v1.34` → `v1.35`), plus certificate-expiry checks and a
namespace-scoped kubeconfig context. Matches CKA exam expectations: manual
`apt`/`kubeadm` upgrade, not a managed distro's auto-upgrade.

## Topology (from `main.tf`)

| Hostname       | IP             | Role          |
|----------------|----------------|---------------|
| k8s-server-1   | 10.0.31.51     | control-plane |
| k8s-server-2   | 10.0.31.52     | control-plane |
| k8s-server-3   | 10.0.31.53     | control-plane |
| k8s-worker-1   | 10.0.31.54     | worker        |
| k8s-worker-2   | 10.0.31.55     | worker        |
| k8s-worker-3   | 10.0.31.56     | worker        |
| k8s-worker-4   | 10.0.31.57     | worker        |
| —              | 10.0.31.59     | control-plane VIP (kube-vip, no VM) |

All commands below assume `ssh ubuntu@<ip>` + `sudo`, and that `kubectl`
control commands (drain/uncordon) are run from a control-plane node or a
workstation with `~/.kube/config` pointed at the cluster (`server:` is the
VIP, `10.0.31.59:6443`).

**kubeadm only supports upgrading one minor version at a time** (`1.34` →
`1.35`, not `1.34` → `1.36`). If you're more than one minor behind, repeat
this whole runbook per minor version.

Set the target once and reuse it in every command below:

```bash
export TARGET_MINOR=1.35
export TARGET_VERSION=v1.35.0   # pin the exact patch after step 2's `apt-cache madison`
```

---

## 0. Pre-flight checks (control plane)

```bash
kubectl get nodes -o wide          # confirm current version on every node
kubectl get pods -A                # confirm nothing is already unhealthy
kubeadm version
```

Check the [Kubernetes release notes](https://kubernetes.io/releases/) /
changelog for the target minor for deprecated APIs before upgrading —
`kubectl convert` and `kubectl api-resources` can help spot anything your
manifests use that's going away.

## 1. Back up etcd (safety net, control plane)

etcd is stacked and replicated across all three control-plane nodes, so a
snapshot from any single member reflects the whole cluster's state — no need
to repeat this on `k8s-server-2`/`k8s-server-3`. Run it on `k8s-server-1`:

```bash
sudo apt-get install -y etcd-client   # provides etcdctl, if not already present

sudo ETCDCTL_API=3 etcdctl snapshot save /root/etcd-backup-$(date +%F).db \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key

sudo ETCDCTL_API=3 etcdctl snapshot status /root/etcd-backup-$(date +%F).db --write-out=table
```

Copy the snapshot off the node (`scp`) before proceeding — it's your rollback
path if `kubeadm upgrade apply` goes wrong.

---

## 2. Upgrade the first control-plane node (k8s-server-1)

### 2.1 Point apt at the new minor's repo and install the new kubeadm

The bootstrap doc pinned the apt repo to `core:/stable:/v1.34`, so it needs
to move to the target minor too, not just the package version:

```bash
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${TARGET_MINOR}/deb/ /" | \
  sudo tee /etc/apt/sources.list.d/kubernetes.list

curl -fsSL https://pkgs.k8s.io/core:/stable:/v${TARGET_MINOR}/deb/Release.key | \
  sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

sudo apt-get update

# find the exact package version available for TARGET_VERSION
apt-cache madison kubeadm

sudo apt-mark unhold kubeadm
sudo apt-get install -y kubeadm=${TARGET_VERSION#v}-*
sudo apt-mark hold kubeadm

kubeadm version
```

### 2.2 Plan, then apply

```bash
sudo kubeadm upgrade plan
sudo kubeadm upgrade apply ${TARGET_VERSION}
```

Confirm the prompt, and let it finish — this upgrades the control plane
static pods (`kube-apiserver`, `kube-controller-manager`, `kube-scheduler`,
`etcd`) and cluster config in place.

### 2.3 Drain, upgrade kubelet/kubectl, uncordon

```bash
kubectl drain k8s-server-1 --ignore-daemonsets

sudo apt-mark unhold kubelet kubectl
sudo apt-get install -y kubelet=${TARGET_VERSION#v}-* kubectl=${TARGET_VERSION#v}-*
sudo apt-mark hold kubelet kubectl

sudo systemctl daemon-reload
sudo systemctl restart kubelet

kubectl uncordon k8s-server-1
kubectl get nodes   # k8s-server-1 should show TARGET_VERSION and Ready
```

---

## 2.4 Upgrade the remaining control-plane nodes (k8s-server-2, k8s-server-3)

One at a time — never drain more than one control-plane node simultaneously,
or you lose etcd quorum and the API server becomes unreachable.

Repeat this whole block for `k8s-server-2` (10.0.31.52) and `k8s-server-3`
(10.0.31.53):

```bash
kubectl drain k8s-server-2 --ignore-daemonsets

ssh ubuntu@10.0.31.52

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${TARGET_MINOR}/deb/ /" | \
  sudo tee /etc/apt/sources.list.d/kubernetes.list

curl -fsSL https://pkgs.k8s.io/core:/stable:/v${TARGET_MINOR}/deb/Release.key | \
  sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

sudo apt-get update
sudo apt-mark unhold kubeadm
sudo apt-get install -y kubeadm=${TARGET_VERSION#v}-*
sudo apt-mark hold kubeadm

# NOT `upgrade apply` — that only runs on the first control-plane node.
# This upgrades this node's static pods (including its local etcd member)
# and pulls in the cluster config kubeadm already applied in step 2.2.
sudo kubeadm upgrade node

sudo apt-mark unhold kubelet kubectl
sudo apt-get install -y kubelet=${TARGET_VERSION#v}-* kubectl=${TARGET_VERSION#v}-*
sudo apt-mark hold kubelet kubectl

sudo systemctl daemon-reload
sudo systemctl restart kubelet
exit   # back to control plane / workstation

kubectl uncordon k8s-server-2
kubectl get nodes   # k8s-server-2 should show TARGET_VERSION and Ready
```

---

## 3. Upgrade each worker node

Repeat this block for `k8s-worker-1` (10.0.31.54) through `k8s-worker-4`
(10.0.31.57), one at a time — never drain more than one simultaneously, or
you lose capacity for anything that isn't replicated.

### 3.1 Drain (from the control plane / your workstation)

```bash
kubectl drain k8s-worker-1 --ignore-daemonsets --delete-emptydir-data
```

### 3.2 On the worker: update apt repo, upgrade kubeadm, upgrade node config

```bash
ssh ubuntu@10.0.31.54

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${TARGET_MINOR}/deb/ /" | \
  sudo tee /etc/apt/sources.list.d/kubernetes.list

curl -fsSL https://pkgs.k8s.io/core:/stable:/v${TARGET_MINOR}/deb/Release.key | \
  sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

sudo apt-get update
sudo apt-mark unhold kubeadm
sudo apt-get install -y kubeadm=${TARGET_VERSION#v}-*
sudo apt-mark hold kubeadm

sudo kubeadm upgrade node
```

### 3.3 Upgrade kubelet/kubectl, restart, uncordon

```bash
sudo apt-mark unhold kubelet kubectl
sudo apt-get install -y kubelet=${TARGET_VERSION#v}-* kubectl=${TARGET_VERSION#v}-*
sudo apt-mark hold kubelet kubectl

sudo systemctl daemon-reload
sudo systemctl restart kubelet
exit   # back to control plane / workstation

kubectl uncordon k8s-worker-1
```

Then repeat 3.1–3.3 for `k8s-worker-2` (10.0.31.55), `k8s-worker-3`
(10.0.31.56), and `k8s-worker-4` (10.0.31.57).

## 4. Verify

```bash
kubectl get nodes -o wide     # all seven nodes at TARGET_VERSION, STATUS=Ready
kubectl get pods -A           # nothing crashlooping post-upgrade
kubeadm version
```

---

## 5. Certificate expiry check

Certs are per-node, so run this on each of `k8s-server-1`, `k8s-server-2`,
and `k8s-server-3` — good practice right after an upgrade, and worth a
recurring calendar check (kubeadm certs default to 1-year validity, renewed
automatically on `kubeadm upgrade apply` / `kubeadm upgrade node`):

```bash
sudo kubeadm certs check-expiration
```

If anything is close to expiring outside of an upgrade cycle, on that same
node:

```bash
sudo kubeadm certs renew all
sudo systemctl restart kubelet
```

(Static control-plane pods will pick up renewed certs automatically since
kubelet reconciles from `/etc/kubernetes/manifests/`.)

---

## 6. New kubeconfig context with a default namespace

Useful once you've got more than one cluster/context in `~/.kube/config`, or
just to stop typing `-n <namespace>` on every command for this homelab.

From your workstation, using the admin kubeconfig pulled in step 6 of the
bootstrap doc (`~/.kube/config`, or wherever you copied
`/etc/kubernetes/admin.conf`):

```bash
# confirm what's already there
kubectl config get-contexts

# create/point a context at this cluster with a specific default namespace
kubectl config set-context cka-homelab \
  --cluster=kubernetes \
  --user=kubernetes-admin \
  --namespace=default

# switch to it
kubectl config use-context cka-homelab

# verify
kubectl config current-context
kubectl config view --minify | grep namespace
```

If `--cluster`/`--user` names differ from `kubernetes`/`kubernetes-admin` in
your kubeconfig (check with `kubectl config view`), substitute the actual
names shown there. To change the namespace later without recreating the
context:

```bash
kubectl config set-context --current --namespace=<other-namespace>
```

---

## Troubleshooting notes specific to this environment

- **`apt-get install kubeadm=<version>` fails with "no candidate":** the apt
  repo is minor-version-pinned (`core:/stable:/v1.34` vs `v1.35`) — you
  updated the version string but not the repo URL. Re-check
  `/etc/apt/sources.list.d/kubernetes.list` matches `TARGET_MINOR`.
- **`kubeadm upgrade apply` refuses to run:** it checks that all control
  plane components are healthy first. `kubectl get pods -n kube-system` and
  fix any crashlooping component before retrying.
- **Node stuck `NotReady` after kubelet restart:** check
  `sudo journalctl -u kubelet -f` — a common cause after upgrade is a
  cgroup-driver or containerd-version mismatch; confirm containerd is new
  enough for the target kubelet (`containerd --version`).
- **Rollback:** kubeadm has no built-in downgrade path. If step 2 fails
  badly on `k8s-server-1`, prefer restoring service via the two healthy
  control-plane nodes over fighting a half-upgraded one — etcd quorum
  survives losing one of three. Only fall back to restoring the etcd
  snapshot from step 1 and re-imaging if quorum itself is broken (e.g. you
  hit this mid-upgrade on more than one control-plane node at once).
