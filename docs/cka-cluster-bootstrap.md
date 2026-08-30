# CKA Homelab: kubeadm HA Cluster Bootstrap

Runbook for turning the 7 Proxmox VMs provisioned by this repo's Terraform into
a working kubeadm cluster with a 3-node HA control plane (stacked etcd), for
CKA study. Matches the exam environment (kubeadm, containerd, manual
bootstrap) rather than a managed distro like k3s.

**This rebuilds from scratch.** If you previously bootstrapped a single
control-plane cluster on `k8s-server`, it can't be upgraded to HA in place —
`--control-plane-endpoint` is baked into every certificate's SAN list at
`kubeadm init` time and there's no supported way to retrofit it. Reset that
node (`sudo kubeadm reset -f`) before re-running step 5 below.

## Topology (from `main.tf`)

| Hostname     | IP            | VM ID | Role          |
|--------------|---------------|-------|---------------|
| k8s-server-1 | 10.0.31.51    | 301   | control-plane |
| k8s-server-2 | 10.0.31.52    | 302   | control-plane |
| k8s-server-3 | 10.0.31.53    | 303   | control-plane |
| k8s-worker-1 | 10.0.31.54    | 304   | worker        |
| k8s-worker-2 | 10.0.31.55    | 305   | worker        |
| k8s-worker-3 | 10.0.31.56    | 306   | worker        |
| k8s-worker-4 | 10.0.31.57    | 307   | worker        |
| —            | 10.0.31.59    | —     | control-plane VIP (kube-vip, no VM) |

Run `tofu apply` to create the 4 new VMs (`k8s-server-2`, `k8s-server-3`,
`k8s-worker-3`, `k8s-worker-4`) before starting. `10.0.31.59` must be a free
address on the VLAN 31 / `10.0.31.0/24` segment, outside any DHCP range —
confirm nothing else on the network answers to it before relying on it.

SSH: `ssh ubuntu@10.0.31.51` etc. — see `outputs.tf` for the full list,
including the new `control_plane_vip` output.

**Kubernetes version:** pinned to `v1.34` per the single-node version of this
guide. Verify against the current [CKA candidate handbook](https://docs.linuxfoundation.org/tc-docs/certification/lf-candidate-handbook)
before you lock it in.

## Why HA and why stacked etcd

3 control-plane nodes gives you a 3-member etcd cluster, which tolerates 1
node failure while keeping quorum (`(n/2)+1` = 2 of 3 must be up). This is
the **stacked etcd topology** — each control-plane node runs its own etcd
member as a static pod alongside its apiserver, which is what `kubeadm init`
sets up by default and what CKA's "manage etcd" objectives assume. The
alternative (external etcd cluster on separate hosts) is more resilient
operationally but adds 3 more VMs and isn't what the exam tests — skip it here.

There's no cloud load balancer in a homelab, so something has to front the 3
API servers so workers and `kubectl` have one stable address to talk to. This
guide uses **kube-vip** in ARP mode: it runs as a static pod on each
control-plane node (same mechanism as etcd/apiserver — no extra VM needed)
and the pods elect a leader that answers gratuitous ARP for a floating VIP.
HAProxy+keepalived is the more traditional alternative but needs its own
tier; kube-vip collapses that into the nodes you already have.

Every step below has two forms: **Manual**, the command(s) as you'd type them
after `ssh`-ing into one node, and **Loop**, the same thing run
non-interactively across every relevant node from your workstation. Use
Manual the first time through so you actually see what each node is doing;
switch to Loop once you're rebuilding for the third time. The loops assume
the `ubuntu` user has passwordless `sudo` (the cloud-init default on Ubuntu
cloud images) — if `ssh` hangs, that's the first thing to check.

---

## 0. Node groups (define once, from your workstation)

```bash
export CP_NODES="10.0.31.51 10.0.31.52 10.0.31.53"
export WORKER_NODES="10.0.31.54 10.0.31.55 10.0.31.56 10.0.31.57"
export ALL_NODES="$CP_NODES $WORKER_NODES"
```

Sanity check connectivity before anything else:

```bash
for ip in $ALL_NODES; do
  echo "== $ip =="
  ssh ubuntu@$ip "hostnamectl"
done
```

---

## 1. Disable swap

**Manual** (all 7 nodes, run after SSHing in):

```bash
sudo swapoff -a
sudo sed -i '/ swap / s/^/#/' /etc/fstab
free -h   # confirm Swap: 0B
```

**Loop:**

```bash
for ip in $ALL_NODES; do
  echo "== $ip =="
  ssh ubuntu@$ip 'bash -s' <<'EOF'
sudo swapoff -a
sudo sed -i '/ swap / s/^/#/' /etc/fstab
free -h
EOF
done
```

## 2. Kernel modules and sysctl

**Manual** (all 7 nodes):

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

**Loop:**

```bash
for ip in $ALL_NODES; do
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

(the inner heredoc delimiters are renamed to `MOD`/`SYSCTL` so they don't
collide with the outer `EOF` wrapping the whole remote script)

## 3. Install containerd

**Manual** (all 7 nodes):

```bash
sudo apt-get update
sudo apt-get install -y containerd

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

sudo systemctl restart containerd
sudo systemctl enable containerd
```

**Loop:**

```bash
for ip in $ALL_NODES; do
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

**Manual** (all 7 nodes):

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

**Loop:**

```bash
for ip in $ALL_NODES; do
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

## 5. Bring up kube-vip on k8s-server-1 (before `kubeadm init`)

kube-vip has to already be running as a static pod before the first
`kubeadm init`, because `--control-plane-endpoint` needs to be reachable
immediately. It won't fully start until `/etc/kubernetes/admin.conf` exists
(a few seconds into `kubeadm init`) — kubelet just retries the static pod
until then, which is expected.

Even once `admin.conf` exists, kube-vip on this first node still can't come
up on its own: it mounts `admin.conf` to do leader election against the API
server, but `admin.conf`'s `server:` field is the VIP itself
(`10.0.31.59:6443`) — because that's what `--control-plane-endpoint` bakes
into every kubeconfig it generates. kube-vip needs the VIP reachable to win
the leader election, and the VIP only comes up once kube-vip wins the leader
election. Neither side can go first, and it fails silently: the static pod
shows `Running`, but its log fills with
`dial tcp 10.0.31.59:6443: connect: no route to host` instead of doing
anything. Step 6 below includes the one-time fix for this on k8s-server-1
only — it does not recur in step 9, because by the time k8s-server-2/3 join,
the VIP is already live.

Single node only (k8s-server-1) — no loop applies here.

**Manual**, on **k8s-server-1** (10.0.31.51). Find your NIC name first —
`eth0` for this repo's VMs (predictable naming on the `virtio` NIC from
`main.tf`), but confirm with `ip -br addr` since that can vary by image:

```bash
export VIP=10.0.31.59
export INTERFACE=eth0
export K8S_VERSION=v1.34
KVVERSION=$(curl -sL https://api.github.com/repos/kube-vip/kube-vip/releases/latest | grep tag_name | cut -d '"' -f 4)

sudo ctr image pull ghcr.io/kube-vip/kube-vip:$KVVERSION

sudo ctr run --rm --net-host ghcr.io/kube-vip/kube-vip:$KVVERSION vip \
  /kube-vip manifest pod \
  --interface $INTERFACE \
  --address $VIP \
  --controlplane \
  --services \
  --arp \
  --leaderElection | sudo tee /etc/kubernetes/manifests/kube-vip.yaml
```

`--services` isn't strictly required for the control-plane VIP itself, but it
also lets kube-vip announce `LoadBalancer`-type Services via ARP — handy if
you want to practice exposing anything that way later, and it's what
kube-vip's own docs use as the default combination. Flags/subcommand syntax
shift between kube-vip releases — if this doesn't produce a valid pod
manifest, check the current syntax at
[kube-vip.io/docs/installation/static](https://kube-vip.io/docs/installation/static/).

## 6. `kubeadm init` (k8s-server-1 only)

Single node only — no loop applies here.

```bash
sudo kubeadm init \
  --control-plane-endpoint=10.0.31.59:6443 \
  --upload-certs \
  --pod-network-cidr=10.244.0.0/16 \
  --apiserver-advertise-address=10.0.31.51
```

Save **both** join commands it prints:
- the plain `kubeadm join ... --discovery-token-ca-cert-hash ...` (for workers)
- the one with `--control-plane --certificate-key <key>` (for the other two
  control-plane nodes)

**Fix kube-vip's kubeconfig (required, once `kubeadm init` finishes):** point
kube-vip at this node's real IP instead of the VIP, breaking the deadlock
described in step 5. Don't use `127.0.0.1` — the apiserver's cert is only
valid for `10.96.0.1`, `10.0.31.51`, and `10.0.31.59`, not loopback.

```bash
sudo sed 's#server: https://10.0.31.59:6443#server: https://10.0.31.51:6443#' \
  /etc/kubernetes/admin.conf | sudo tee /etc/kubernetes/kube-vip.conf > /dev/null

sudo sed -i 's#path: /etc/kubernetes/admin.conf#path: /etc/kubernetes/kube-vip.conf#' \
  /etc/kubernetes/manifests/kube-vip.yaml
```

Kubelet watches the manifests directory and restarts the static pod
automatically — no `kubectl` or manual restart needed. Confirm it worked:

```bash
sudo tail -f /var/log/pods/kube-system_kube-vip-k8s-server-1_*/kube-vip/0.log
# expect it to stop retrying and go quiet (leader election succeeded)

curl -k https://10.0.31.59:6443/livez   # from your workstation — expect "ok"
```

The certificate key expires after **2 hours**. If you come back later,
regenerate both from k8s-server-1:

```bash
kubeadm token create --print-join-command                 # worker join
sudo kubeadm init phase upload-certs --upload-certs        # new certificate-key
```

## 7. Configure kubeconfig (k8s-server-1)

Single node only — no loop applies here.

```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config

kubectl get nodes   # k8s-server-1 shows NotReady until CNI is installed
```

## 8. Install the CNI (k8s-server-1)

Single node only — no loop applies here; `kubectl apply` reaches the whole
cluster from wherever your kubeconfig points.

```bash
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.0/manifests/calico.yaml
kubectl get pods -n kube-system -l k8s-app=calico-node -w
```

Calico over Flannel because it enforces NetworkPolicy, which Flannel
doesn't, and most CKA NetworkPolicy tasks assume a CNI that does. Flannel is
the lighter-weight alternative worth trying on a separate rebuild if you
just want pod networking with no NetworkPolicy semantics:

```bash
kubectl apply -f https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml
```

---

## 9. Join the other two control-plane nodes

`kubeadm join` does **not** copy static pod manifests, so kube-vip needs to
be placed manually on each joining control-plane node too. Set the join
values you saved from step 6 first:

```bash
export CP_TOKEN=<token>
export CP_HASH=sha256:<hash>
export CP_CERT_KEY=<certificate-key>
export CP2_CP3_NODES="10.0.31.52 10.0.31.53"
```

**Manual**, on each of **k8s-server-2** and **k8s-server-3** in turn:

```bash
# 1. kube-vip static pod (same command as step 5)
export VIP=10.0.31.59
export INTERFACE=eth0    # verify with `ip -br addr`
export K8S_VERSION=v1.34
KVVERSION=$(curl -sL https://api.github.com/repos/kube-vip/kube-vip/releases/latest | grep tag_name | cut -d '"' -f 4)

sudo ctr image pull ghcr.io/kube-vip/kube-vip:$KVVERSION
sudo ctr run --rm --net-host ghcr.io/kube-vip/kube-vip:$KVVERSION vip \
  /kube-vip manifest pod \
  --interface $INTERFACE --address $VIP --controlplane --services --arp --leaderElection | \
  sudo tee /etc/kubernetes/manifests/kube-vip.yaml

# 2. join as an additional control plane
sudo kubeadm join 10.0.31.59:6443 \
  --token <token> \
  --discovery-token-ca-cert-hash sha256:<hash> \
  --control-plane \
  --certificate-key <certificate-key>

# 3. kubeconfig, if you want kubectl to work locally on this node
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
```

**Loop** (from your workstation, runs all three steps above on both
remaining control-plane nodes):

```bash
for ip in $CP2_CP3_NODES; do
  echo "== $ip =="
  ssh ubuntu@$ip \
    VIP=10.0.31.59 INTERFACE=eth0 K8S_VERSION=v1.34 \
    CP_TOKEN=$CP_TOKEN CP_HASH=$CP_HASH CP_CERT_KEY=$CP_CERT_KEY \
    'bash -s' <<'EOF'
KVVERSION=$(curl -sL https://api.github.com/repos/kube-vip/kube-vip/releases/latest | grep tag_name | cut -d '"' -f 4)

sudo ctr image pull ghcr.io/kube-vip/kube-vip:$KVVERSION
sudo ctr run --rm --net-host ghcr.io/kube-vip/kube-vip:$KVVERSION vip \
  /kube-vip manifest pod \
  --interface $INTERFACE --address $VIP --controlplane --services --arp --leaderElection | \
  sudo tee /etc/kubernetes/manifests/kube-vip.yaml

sudo kubeadm join $VIP:6443 \
  --token $CP_TOKEN \
  --discovery-token-ca-cert-hash $CP_HASH \
  --control-plane \
  --certificate-key $CP_CERT_KEY

mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
EOF
done
```

`ssh user@host VAR=val 'cmd'` passes environment variables through to the
remote shell before it runs the heredoc script — needed here since, unlike
steps 1–4, this step depends on values (the token/hash/cert-key) that only
exist after step 6 ran locally on k8s-server-1.

## 10. Join the four workers

**Manual**, on each of **k8s-worker-1/2/3/4**:

```bash
sudo kubeadm join 10.0.31.59:6443 \
  --token <token> \
  --discovery-token-ca-cert-hash sha256:<hash>
```

**Loop:**

```bash
export WORKER_TOKEN=<token>
export WORKER_HASH=sha256:<hash>

for ip in $WORKER_NODES; do
  echo "== $ip =="
  ssh ubuntu@$ip VIP=10.0.31.59 TOKEN=$WORKER_TOKEN HASH=$WORKER_HASH 'bash -s' <<'EOF'
sudo kubeadm join $VIP:6443 --token $TOKEN --discovery-token-ca-cert-hash $HASH
EOF
done
```

---

## 11. Verify

Runs once, from any control-plane node with kubeconfig set up — `kubectl`
already talks to the whole cluster via the API, so there's no loop form here.

```bash
kubectl get nodes -o wide
# expect all 7 nodes STATUS=Ready, k8s-server-1/2/3 with ROLES=control-plane

kubectl get pods -n kube-system -o wide
# 3x etcd-*, 3x kube-apiserver-*, 3x kube-controller-manager-*, 3x kube-scheduler-*, 3x kube-vip-*
```

Check etcd quorum directly — this is the part that's actually new vs. a
single-node cluster, and worth confirming rather than assuming:

```bash
sudo kubectl -n kube-system exec etcd-k8s-server-1 -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  member list -w table
```

Expect 3 members, all `isLeader` false except one.

## 12. Inspect the static pod manifests

**Manual**, on each control-plane node in turn:

```bash
ls -l /etc/kubernetes/manifests/
# etcd.yaml, kube-apiserver.yaml, kube-controller-manager.yaml, kube-scheduler.yaml, kube-vip.yaml

sudo cat /etc/kubernetes/manifests/etcd.yaml
sudo cat /etc/kubernetes/manifests/kube-apiserver.yaml
```

**Loop** (pulls the same manifest from all 3 control-plane nodes back to
your workstation, labeled, so you can diff them side by side):

```bash
for ip in $CP_NODES; do
  echo "===== $ip: etcd.yaml ====="
  ssh ubuntu@$ip 'sudo cat /etc/kubernetes/manifests/etcd.yaml'
done

for ip in $CP_NODES; do
  echo "===== $ip: kube-apiserver.yaml ====="
  ssh ubuntu@$ip 'sudo cat /etc/kubernetes/manifests/kube-apiserver.yaml'
done
```

Now that there are 3 of each, compare the same manifest across the 3
control-plane nodes — `--initial-cluster` in `etcd.yaml` and the
`--advertise-address`/certificate SANs in `kube-apiserver.yaml` are the parts
that differ per node; everything else should be near-identical. Kubelet
watches this directory and reconciles pods from it directly — editing a file
here restarts the static pod with no `kubectl apply` involved, which is
exactly how you'd fix a broken control-plane component on the exam.

---

## 13. LoadBalancer IP pool for Services (kube-vip-cloud-provider)

Step 5 already brought up kube-vip's static pod with `--services --arp`, which
means it's watching for `LoadBalancer`-type Services and will ARP-announce
whatever IP ends up on `spec.loadBalancerIP` — it just doesn't assign that IP
itself. `kube-vip-cloud-provider` is the small IPAM add-on that does: it
watches new `LoadBalancer` Services and fills in `loadBalancerIP` from a pool
you define, so `kubectl get svc` shows an `EXTERNAL-IP` automatically instead
of `<pending>`.

**Manual**, from your workstation (or any node with `kubectl` configured):

```bash
kubectl apply -f manifests/kube-system/kube-vip-cloud-provider.yaml
kubectl apply -f manifests/kube-system/kubevip-configmap.yaml
```

The ConfigMap's `range-global` key is `10.0.31.60-10.0.31.70` — free space on
VLAN 31 between the node IPs (`.51`–`.57`) and the control-plane VIP (`.59`).
Confirm that range is also outside your router's DHCP scope before widening
it, and see `manifests/kube-system/kubevip-configmap.yaml` for how to scope a
range to one namespace instead of cluster-wide (`range-<namespace>` /
`cidr-<namespace>` keys).

Verify:

```bash
kubectl get svc -A --field-selector spec.type=LoadBalancer
# EXTERNAL-IP should populate from the pool within a few seconds
kubectl logs -n kube-system -l app.kubernetes.io/name=kube-vip-cloud-provider --tail=20
```

If `EXTERNAL-IP` stays `<pending>`, check the cloud-provider pod's logs for
`no address pools could be found` — that means the ConfigMap wasn't applied
yet or `range-global` is missing/malformed; it retries with backoff so it can
take up to ~30s to pick up a ConfigMap that landed after the Service did.

---

## Troubleshooting notes specific to this environment

- **Reset and retry:** `sudo kubeadm reset -f` on the affected node, then
  `sudo rm -rf /etc/cni/net.d /var/lib/cni /var/lib/kubelet/* /etc/kubernetes/manifests/kube-vip.yaml`
  before re-running init/join. Needed on all 3 control-plane nodes if you're
  rebuilding from the old single-node cluster. Loop form:
  `for ip in $CP_NODES; do ssh ubuntu@$ip 'sudo kubeadm reset -f'; done`
- **VIP not reachable after init, kube-vip pod shows `Running`:** almost
  certainly the leader-election deadlock described in steps 5/6 — check
  `/var/log/pods/kube-system_kube-vip-k8s-server-1_*/kube-vip/0.log` for
  `dial tcp 10.0.31.59:6443: connect: no route to host` on repeat, and apply
  the `kube-vip.conf` fix from step 6 if you skipped it (e.g. rebuilding
  without rereading the doc).
- **VIP not reachable after init, kube-vip pod not `Running`:** `crictl` isn't
  installed by this guide, so use `sudo ctr -n k8s.io tasks ls` (containerd's
  own CLI) instead to check container state, and confirm `INTERFACE` matched
  the real NIC name (`ip -br addr`) — a wrong interface name is the other
  common cause of a silently-dead VIP.
- **`kubeadm join --control-plane` fails with an expired certificate-key:**
  regenerate it with `sudo kubeadm init phase upload-certs --upload-certs`
  on k8s-server-1 — the 2-hour expiry catches people who set up the guide in
  one sitting and join control planes the next day.
- **VLAN/gateway:** all 7 nodes are on VLAN 31 (`10.0.31.0/24`, gateway `.1`
  per `variables.tf`) — if `kubeadm init`/`join` hangs, confirm the node can
  reach the gateway and DNS (1.1.1.1/8.8.8.8) first.
