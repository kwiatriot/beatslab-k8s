locals {
  k8s_nodes = {
    "k8s-server-1" = {
      vm_id      = 301
      ip_address = "10.0.31.51/24"
      role       = "control-plane"
    }
    "k8s-server-2" = {
      vm_id      = 302
      ip_address = "10.0.31.52/24"
      role       = "control-plane"
    },
    "k8s-server-3" = {
      vm_id      = 303
      ip_address = "10.0.31.53/24"
      role       = "control-plane"
    }
    "k8s-worker-1" = {
      vm_id      = 304
      ip_address = "10.0.31.54/24"
      role       = "worker"
    },
    "k8s-worker-2" = {
      vm_id      = 305
      ip_address = "10.0.31.55/24"
      role       = "worker"
    }
    "k8s-worker-3" = {
      vm_id      = 306
      ip_address = "10.0.31.56/24"
      role       = "worker"
    },
    "k8s-worker-4" = {
      vm_id      = 307
      ip_address = "10.0.31.57/24"
      role       = "worker"
    }
  }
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
    vlan_id = 31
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
        gateway = var.vm_gateway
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
