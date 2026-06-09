locals {
  ubuntu_cloud_image_url = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"

  k3s_nodes = {
    "k3s-server" = {
      vm_id      = 300
      ip_address = "10.0.31.51/24"
      role       = "control-plane"
    }
    "k3s-agent" = {
      vm_id      = 301
      ip_address = "10.0.31.52/24"
      role       = "worker"
    }
  }
}

# Download Ubuntu 24.04 cloud image to Proxmox local ISO storage.
# This runs once; subsequent applies skip it if the file already exists.
resource "proxmox_download_file" "ubuntu_noble_cloud_image" {
  content_type        = "iso"
  datastore_id        = "local"
  node_name           = var.proxmox_node
  url                 = local.ubuntu_cloud_image_url
  file_name           = "noble-server-cloudimg-amd64.img"
  overwrite_unmanaged = true
}

resource "proxmox_virtual_environment_vm" "k3s_nodes" {
  for_each = local.k3s_nodes

  name        = each.key
  description = "k3s ${each.value.role} — KCNA homelab"
  node_name   = var.proxmox_node
  vm_id       = each.value.vm_id
  on_boot     = false
  tags        = ["k8s", "k3s", each.value.role]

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
    file_id      = proxmox_download_file.ubuntu_noble_cloud_image.id
    interface    = "virtio0"
    size         = var.vm_disk_size_gb
    discard      = "on"
    iothread     = true
  }

  network_device {
    bridge = "vmbr0"
    model  = "virtio"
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
