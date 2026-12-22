# beatslab-k8s

Terraform (OpenTofu) config that provisions a Proxmox homelab spanning two
`kubeadm` clusters, used for hands-on CKA/ICA study — cluster 1 for
Kubernetes fundamentals, cluster 2 added to practice an Istio multi-cluster
mesh between them.

## Topology

**Cluster 1** — VLAN 31, `10.0.31.0/24`. 7 VMs, 3-node HA control plane.

| Hostname       | VM ID | IP            | Role          |
|----------------|-------|---------------|---------------|
| k8s-server-1   | 301   | 10.0.31.51/24 | control-plane |
| k8s-server-2   | 302   | 10.0.31.52/24 | control-plane |
| k8s-server-3   | 303   | 10.0.31.53/24 | control-plane |
| k8s-worker-1   | 304   | 10.0.31.54/24 | worker        |
| k8s-worker-2   | 305   | 10.0.31.55/24 | worker        |
| k8s-worker-3   | 306   | 10.0.31.56/24 | worker        |
| k8s-worker-4   | 307   | 10.0.31.57/24 | worker        |

Control-plane HA is fronted by a floating VIP (`control_plane_vip`,
default `10.0.31.59`) advertised at runtime by kube-vip — it isn't attached
to any VM by Terraform.

**Cluster 2** — VLAN 40, `10.0.40.0/24`. 3 VMs, single control-plane (no HA,
so no kube-vip). Deliberately a separate VLAN/subnet from cluster 1: it's the
second network in the Istio multi-primary, multi-network mesh, reachable
from cluster 1 only through an east-west gateway, not flat pod/node routing.

| Hostname       | VM ID | IP            | Role          |
|----------------|-------|---------------|---------------|
| k8s2-server-1  | 401   | 10.0.40.51/24 | control-plane |
| k8s2-worker-1  | 402   | 10.0.40.52/24 | worker        |
| k8s2-worker-2  | 403   | 10.0.40.53/24 | worker        |

Both defined in [main.tf](main.tf), sized via [variables.tf](variables.tf).

## Prerequisites

- A Proxmox host reachable over the API, with an `ubuntu-24.04-server-cloudimg-amd64.img`
  already present at `local:iso/` on the target node
- Terraform >= 1.8 (or OpenTofu) and the [bpg/proxmox](https://registry.terraform.io/providers/bpg/proxmox) provider
- SSH access from the Terraform host to the Proxmox node (used by the provider to import disks)
- An SSH keypair to inject into the VMs via cloud-init

## Usage

```bash
cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars: Proxmox endpoint/token, SSH key, network settings

terraform init
terraform plan
terraform apply
```

Outputs (see [outputs.tf](outputs.tf)) include each VM's ID, IP address, a
ready-to-use `ssh` command per node, and the control-plane VIP.

`terraform.tfvars` holds secrets and is gitignored — never commit it.

## Docs

Runbooks in [docs/](docs/) pick up after `terraform apply`, in order:

1. [cka-cluster-bootstrap.md](docs/cka-cluster-bootstrap.md) — bootstrap the kubeadm HA cluster on the provisioned VMs
2. [cka-kubeadm-cluster-upgrade.md](docs/cka-kubeadm-cluster-upgrade.md) — upgrade the cluster one minor version at a time
3. [cka-deployments-scheduling-practice.md](docs/cka-deployments-scheduling-practice.md) — rolling updates, multi-container pods, scheduling constraints, resource limits
4. [cka-quota-rbac-context-practice.md](docs/cka-quota-rbac-context-practice.md) — resource quotas, RBAC aggregation, kubeconfig contexts
5. [cka-external-dns-cloudflare.md](docs/cka-external-dns-cloudflare.md) - working with externalDNS and cloudflare
6. [nano-vim-editing-cheatsheet.md](docs/nano-vim-editing-cheatsheet.md) — nano vs. vim quick reference for exam-speed YAML editing
7. [ica-install-bookinfo.md](docs/ica-install-bookinfo.md) — install Istio on the cluster and deploy Bookinfo (ICA study plan, Week 13)
8. [cka-services-networking-practice.md](docs/cka-services-networking-practice.md) — Services, Endpoints, DNS, kube-proxy internals, Gateway API, and Ingress path/host/TLS routing
9. [ica-traffic-management-practice.md](docs/ica-traffic-management-practice.md) — Istio VirtualService/DestinationRule routing, canary traffic shifting, fault injection, timeouts/retries, and circuit breaking (ICA study plan)
10. [ica-security-mtls-authz-practice.md](docs/ica-security-mtls-authz-practice.md) — PeerAuthentication mTLS modes, ISTIO_MUTUAL DestinationRules, default-deny AuthorizationPolicy, and JWT-based RequestAuthentication (ICA study plan)
11. [cka-cluster2-bootstrap.md](docs/cka-cluster2-bootstrap.md) — bootstrap cluster 2's single-control-plane kubeadm cluster on VLAN 40
12. [ica-multicluster-mesh-setup.md](docs/ica-multicluster-mesh-setup.md) — join cluster 1 and cluster 2 into one Istio multi-primary, multi-network mesh (shared trust, east-west gateways, cross-cluster Bookinfo)

## Study Plan

[Notion study plan](https://app.notion.com/p/kwiatriot/Kubernetes-Certification-Program-37271b08930781cc9e3fd5289493a86c?source=copy_link)
