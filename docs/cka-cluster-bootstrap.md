# CKA Homelab: kubeadm Cluster Bootstrap

Runbook for turning the 3 Proxmox VMs provisioned by this repo's Terraform into a
working kubeadm cluster, for CKA study. Matches the exam environment (kubeadm,
containerd, manual bootstrap) rather than a managed distro like k3s.

## Topology (from `main.tf`)

| Hostname       | IP             | Role          |
|----------------|----------------|---------------|
| k8s-server     | 10.0.31.51     | control-plane |
| k8s-worker-1   | 10.0.31.52     | worker        |
| k8s-worker-2   | 10.0.31.53     | worker        |

SSH: `ssh ubuntu@10.0.31.51` etc. (key auth via cloud-init, see `outputs.tf` for
the exact commands).

**Kubernetes version:** this guide pins `v1.34`. Current stable upstream is
1.36 (released 2026-06-09); the CKA exam usually runs one or two minors behind
latest. Check the [CKA candidate handbook](https://docs.linuxfoundation.org/tc-docs/certification/lf-candidate-handbook)
for the version actually on the exam before you lock this in — swap
`K8S_VERSION` below if it's changed.

---

## 0. Convenience: run a command on all three nodes

From your workstation, with the VMs up and SSH reachable:

```bash
export NODES="10.0.31.51 10.0.31.52 10.0.31.53"

# example: run a one-liner on every node
for ip in $NODES; do
  echo "== $ip =="
  ssh ubuntu@$ip "hostnamectl"
done
```

Steps 1–4 below are identical on all three nodes — either loop them with the
pattern above (wrap the block in a heredoc script and `ssh ubuntu@$ip 'bash -s' < script.sh`),
or open three terminals and run them by hand so you actually build the muscle
memory for the exam.

---

## 1. Disable swap (all nodes)

```bash
sudo swapoff -a
sudo sed -i '/ swap / s/^/#/' /etc/fstab
free -h   # confirm Swap: 0B
```

## 2. Kernel modules and sysctl (all nodes)

```bash
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF

sudo modprobe overlay
sudo modprobe br_netfilter

cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF

sudo sysctl --system
```

## 3. Install containerd (all nodes)

```bash
sudo apt-get update
sudo apt-get install -y containerd

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml
```

Set the cgroup driver to `systemd` — this is the single most common kubeadm-init
failure if skipped, since kubelet on Ubuntu 24.04 defaults to systemd cgroups
too and the two must match:

```bash
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

sudo systemctl restart containerd
sudo systemctl enable containerd
```

## 4. Install kubeadm, kubelet, kubectl — pinned (all nodes)

```bash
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
```

---

## 5. `kubeadm init` (control plane only — k8s-server, 10.0.31.51)

```bash
sudo kubeadm init \
  --pod-network-cidr=10.244.0.0/16 \
  --apiserver-advertise-address=10.0.31.51 \
  --control-plane-endpoint=10.0.31.51
```

Save the `kubeadm join ...` command it prints at the end (worker + optional
control-plane join tokens) — you'll need it in step 8. Tokens expire after 24h;
regenerate with `kubeadm token create --print-join-command` if you come back later.

## 6. Configure kubeconfig (control plane only)

```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config

kubectl get nodes   # k8s-server shows NotReady until CNI is installed
```

## 7. Install the CNI (control plane only)

Flannel, matching the `10.244.0.0/16` CIDR from step 5:

```bash
kubectl apply -f https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml
```

Calico alternative (worth trying separately later — it's what most CKA
NetworkPolicy questions assume, since Flannel doesn't enforce NetworkPolicy):

```bash
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.0/manifests/calico.yaml
```

Wait for it to settle:

```bash
kubectl get pods -n kube-flannel -w    # or -n calico-system
```

## 8. Join the workers (k8s-worker-1, k8s-worker-2)

On each worker, run the `kubeadm join` command saved from step 5, as root:

```bash
sudo kubeadm join 10.0.31.51:6443 \
  --token <token> \
  --discovery-token-ca-cert-hash sha256:<hash>
```

If you lost the token, regenerate it from the control plane:

```bash
kubeadm token create --print-join-command
```

## 9. Verify

From the control plane:

```bash
kubectl get nodes -o wide
# expect: k8s-server, k8s-worker-1, k8s-worker-2 all STATUS=Ready

kubectl get pods -A
kubectl get cs   # component statuses, if still present in your version
```

## 10. Inspect the static pod manifests (control plane)

```bash
ls -l /etc/kubernetes/manifests/
# etcd.yaml, kube-apiserver.yaml, kube-controller-manager.yaml, kube-scheduler.yaml

sudo cat /etc/kubernetes/manifests/kube-apiserver.yaml
sudo cat /etc/kubernetes/manifests/etcd.yaml
```

Worth doing deliberately for CKA prep: these are exactly what you'll edit
live to fix a broken control plane (kubelet watches this directory and
reconciles pods from it automatically — no `kubectl apply` needed, just
edit the file and the static pod restarts).

---

## Troubleshooting notes specific to this environment

- **Reset and retry:** `kubeadm init`/`join` failures are common on first pass.
  `sudo kubeadm reset -f` on the affected node, clean up
  `sudo rm -rf /etc/cni/net.d /var/lib/cni /var/lib/kubelet/*`, then re-run.
- **VLAN/gateway:** nodes are on VLAN 31 (`10.0.31.0/24`, gateway `.1` per
  `variables.tf`) — if `kubeadm init` hangs on the container-runtime check,
  confirm the node can actually reach the gateway and DNS (1.1.1.1/8.8.8.8).
- **Cloud-init `ubuntu` user:** kubeadm commands need root — either `sudo` per
  command (used throughout above) or `sudo -i` for a longer session.
