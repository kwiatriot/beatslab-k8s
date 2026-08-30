# Cluster 2 Bootstrap: Single-Control-Plane kubeadm Cluster

Runbook for turning the 3 Proxmox VMs on VLAN 40 (`10.0.40.0/22`) into a
second, independent `kubeadm` cluster — the second half of the Istio
multi-cluster mesh set up in
[ica-multicluster-mesh-setup.md](ica-multicluster-mesh-setup.md). Same
`kubeadm`/containerd/Calico stack as
[cka-cluster-bootstrap.md](cka-cluster-bootstrap.md), just without the HA
control plane — one control-plane node is enough here since this cluster's
job is to prove a mesh works across two clusters, not to practice etcd
quorum a second time. Calico here (not Flannel) matches cluster 1, which
was rebuilt on Calico after that doc was written — see cluster 1's own step
8 for why Calico is the one that actually enforces NetworkPolicy.

## Topology (from `main.tf`)

| Hostname      | IP            | VM ID | Role          |
|---------------|---------------|-------|---------------|
| k8s2-server-1 | 10.0.40.51    | 401   | control-plane |
| k8s2-worker-1 | 10.0.40.52    | 402   | worker        |
| k8s2-worker-2 | 10.0.40.53    | 403   | worker        |

Run `tofu apply` to create these 3 VMs before starting — they're additive to
cluster 1's 7, so the plan should show `3 to add, 0 to change, 0 to destroy`.
SSH: `ssh ubuntu@10.0.40.51` etc. — see `outputs.tf` for the full list.

No floating VIP here: with a single control-plane node there's no HA to
front, so the cluster's API endpoint is just `10.0.40.51:6443` — the node's
own IP. If you later grow this cluster to 3 control-plane nodes, add a
kube-vip VIP the same way cluster 1 does and rebuild per the warning at the
top of `cka-cluster-bootstrap.md` (the endpoint is baked into cert SANs at
`kubeadm init` time, no in-place retrofit).

**Kubernetes version:** `v1.34`, same pin as cluster 1 — the two clusters
don't need matching versions for Istio's multi-cluster mesh to work, but
keeping them aligned removes one variable while debugging.

**Pod network CIDR:** reuses `10.244.0.0/16`, same as cluster 1. This is
safe specifically because the two clusters sit on separate, non-routed
networks (VLAN 31 vs. 40) and Istio's east-west gateway forwards
cross-cluster traffic over mTLS-wrapped SNI on port 15443 rather than
routing pod IPs directly — the overlapping CIDR never has to be told apart
on the wire. Don't reuse this shortcut if you ever flatten the two VLANs
into one routed network.

---

## 0. Node groups

```bash
export CLUSTER2_CP="10.0.40.51"
export CLUSTER2_WORKERS="10.0.40.52 10.0.40.53"
export CLUSTER2_ALL="$CLUSTER2_CP $CLUSTER2_WORKERS"

for ip in $CLUSTER2_ALL; do
  echo "== $ip =="
  ssh ubuntu@$ip "hostnamectl"
done
```

## 1. Disable swap

```bash
for ip in $CLUSTER2_ALL; do
  echo "== $ip =="
  ssh ubuntu@$ip 'bash -s' <<'EOF'
sudo swapoff -a
sudo sed -i '/ swap / s/^/#/' /etc/fstab
free -h
EOF
done
```

## 2. Kernel modules and sysctl

```bash
for ip in $CLUSTER2_ALL; do
  echo "== $ip =="
  ssh ubuntu@$ip 'bash -s' <<'EOF'
cat <<MOD | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
MOD

sudo modprobe overlay
sudo modprobe br_netfilter

cat <<SYSCTL | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
SYSCTL

sudo sysctl --system
EOF
done
```

## 3. Install containerd

```bash
for ip in $CLUSTER2_ALL; do
  echo "== $ip =="
  ssh ubuntu@$ip 'bash -s' <<'EOF'
sudo apt-get update
sudo apt-get install -y containerd

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

sudo systemctl restart containerd
sudo systemctl enable containerd
EOF
done
```

## 4. Install kubeadm, kubelet, kubectl — pinned

```bash
for ip in $CLUSTER2_ALL; do
  echo "== $ip =="
  ssh ubuntu@$ip 'bash -s' <<'EOF'
export K8S_VERSION=v1.34

sudo apt-get update
sudo apt-get install -y apt-transport-https ca-certificates curl gpg

sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key | \
  sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" | \
  sudo tee /etc/apt/sources.list.d/kubernetes.list

sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl

kubeadm version
EOF
done
```

---

## 5. `kubeadm init` (k8s2-server-1 only)

```bash
ssh ubuntu@10.0.40.51 'bash -s' <<'EOF'
sudo kubeadm init \
  --pod-network-cidr=10.244.0.0/16 \
  --apiserver-advertise-address=10.0.40.51
EOF
```

No `--control-plane-endpoint` or `--upload-certs` — those only matter for
the multi-control-plane join flow cluster 1 uses. Save the plain
`kubeadm join ... --discovery-token-ca-cert-hash ...` command it prints; the
two workers need it in step 7.

## 6. Configure kubeconfig and install the CNI

```bash
ssh ubuntu@10.0.40.51 'bash -s' <<'EOF'
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config

kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.0/manifests/calico.yaml
EOF
```

Pull the kubeconfig to your workstation as a separate context rather than
overwriting cluster 1's — the mesh setup doc needs both contexts available
at once:

```bash
scp ubuntu@10.0.40.51:~/.kube/config /tmp/k8s2-admin.conf
KUBECONFIG=~/.kube/config:/tmp/k8s2-admin.conf kubectl config view --flatten > /tmp/merged.conf
mv /tmp/merged.conf ~/.kube/config
kubectl config rename-context kubernetes-admin@kubernetes cluster1   # if not already renamed
kubectl config rename-context kubernetes-admin@kubernetes cluster2   # run against /tmp/k8s2-admin.conf's context name instead if it differs
kubectl config get-contexts
```

Adjust the two `rename-context` calls to whatever context names actually
show up in `kubectl config get-contexts` — both kubeconfigs default to the
same `kubernetes-admin@kubernetes` name, which is why one of them needs
renaming before the merge, not after.

## 7. Join the two workers

```bash
export WORKER_TOKEN=<token>
export WORKER_HASH=sha256:<hash>

for ip in $CLUSTER2_WORKERS; do
  echo "== $ip =="
  ssh ubuntu@$ip TOKEN=$WORKER_TOKEN HASH=$WORKER_HASH 'bash -s' <<'EOF'
sudo kubeadm join 10.0.40.51:6443 --token $TOKEN --discovery-token-ca-cert-hash $HASH
EOF
done
```

## 8. Verify

```bash
kubectl --context=cluster2 get nodes -o wide
# expect all 3 nodes STATUS=Ready, k8s2-server-1 ROLES=control-plane
```

---

## Troubleshooting notes specific to this environment

- **Reset and retry:** same as cluster 1 —
  `sudo kubeadm reset -f && sudo rm -rf /etc/cni/net.d /var/lib/cni /var/lib/kubelet/*`
  on the affected node before re-running init/join.
- **Join token expired:** regenerate from k8s2-server-1 with
  `kubeadm token create --print-join-command` (no certificate-key needed
  here — that's only for control-plane joins, and this cluster only has one
  control-plane node).
- **VLAN/gateway:** all 3 nodes are on VLAN 40 (`10.0.40.0/22`, gateway
  `10.0.40.1` per `variables.tf`'s `vm_gateway_cluster2`) — if `kubeadm
  init`/`join` hangs, confirm the node can reach its gateway and DNS first.
- **Cross-VLAN reachability:** the mesh setup doc assumes routing between
  VLAN 31 and VLAN 40 already works at the network layer (router/firewall) —
  confirm with `ping`/`curl` between a cluster 1 and cluster 2 node before
  troubleshooting anything Istio-side.
