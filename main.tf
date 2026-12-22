locals {
  # Cluster 1 — VLAN 31, 10.0.31.0/24. 3-node HA control plane (kube-vip VIP).
  cluster1_nodes = {
    "k8s-server-1" = {
      vm_id      = 301
      ip_address = "10.0.31.51/24"
      role       = "control-plane"
      vlan_id    = 31
      gateway    = var.vm_gateway
    }
    "k8s-server-2" = {
      vm_id      = 302
      ip_address = "10.0.31.52/24"
      role       = "control-plane"
      vlan_id    = 31
      gateway    = var.vm_gateway
    },
    "k8s-server-3" = {
      vm_id      = 303
      ip_address = "10.0.31.53/24"
      role       = "control-plane"
      vlan_id    = 31
      gateway    = var.vm_gateway
    }
    "k8s-worker-1" = {
      vm_id      = 304
      ip_address = "10.0.31.54/24"
      role       = "worker"
      vlan_id    = 31
      gateway    = var.vm_gateway
    },
    "k8s-worker-2" = {
      vm_id      = 305
      ip_address = "10.0.31.55/24"
      role       = "worker"
      vlan_id    = 31
      gateway    = var.vm_gateway
    }
    "k8s-worker-3" = {
      vm_id      = 306
      ip_address = "10.0.31.56/24"
      role       = "worker"
      vlan_id    = 31
      gateway    = var.vm_gateway
    },
    "k8s-worker-4" = {
      vm_id      = 307
      ip_address = "10.0.31.57/24"
      role       = "worker"
      vlan_id    = 31
      gateway    = var.vm_gateway
    }
  }

  # Cluster 2 — VLAN 40, 10.0.40.0/24. Single control-plane node, no kube-vip
  # (no HA to front). Separate network/subnet from cluster 1 on purpose: this
  # is the "multi-network" side of the Istio multi-primary mesh, so cluster 2
  # only needs to be reachable through the east-west gateway, not routed flat
  # with cluster 1's pod/node network.
  cluster2_nodes = {
    "k8s2-server-1" = {
      vm_id      = 401
      ip_address = "10.0.40.51/24"
      role       = "control-plane"
      vlan_id    = 40
      gateway    = var.vm_gateway_cluster2
    }
    "k8s2-worker-1" = {
      vm_id      = 402
      ip_address = "10.0.40.52/24"
      role       = "worker"
      vlan_id    = 40
      gateway    = var.vm_gateway_cluster2
    },
    "k8s2-worker-2" = {
      vm_id      = 403
      ip_address = "10.0.40.53/24"
      role       = "worker"
      vlan_id    = 40
      gateway    = var.vm_gateway_cluster2
    }
  }

  k8s_nodes = merge(local.cluster1_nodes, local.cluster2_nodes)
}

resource "proxmox_virtual_environment_vm" "k8s_nodes" {
  for_each = local.k8s_nodes

  name        = each.key
  description = "k8s ${each.value.role} — CKA homelab"
  node_name   = var.proxmox_node
  vm_id       = each.value.vm_id
  on_boot     = false
  tags        = ["k8s", each.value.role]

  cpu {
    cores   = var.vm_cpu_cores
    sockets = 1
    type    = "x86-64-v2-AES"
  }

  memory {
    dedicated = var.vm_memory_mb
  }

  # Boot disk — Proxmox imports the cloud image into local-lvm on first apply
  disk {
    datastore_id = "local-lvm"
    file_id      = "local:iso/ubuntu-24.04-server-cloudimg-amd64.img"
    interface    = "virtio0"
    size         = var.vm_disk_size_gb
    discard      = "on"
    iothread     = true
  }

  network_device {
    bridge  = "vmbr0"
    model   = "virtio"
    vlan_id = each.value.vlan_id
  }

  # Serial device required for cloud-init console output
  serial_device {}

  operating_system {
    type = "l26"
  }

  # Cloud-init: sets hostname, static IP, SSH key, and default user
  initialization {
    ip_config {
      ipv4 {
        address = each.value.ip_address
        gateway = each.value.gateway
      }
    }

    dns {
      servers = var.dns_servers
    }

    user_account {
      username = "ubuntu"
      keys     = [var.ssh_public_key]
    }
  }

  # Prevent re-apply churn when Proxmox normalises the SSH key string
  lifecycle {
    ignore_changes = [initialization[0].user_account[0].keys]
  }
}
