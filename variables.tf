variable "proxmox_endpoint" {
  description = "Proxmox API URL, e.g. https://192.168.1.10:8006/"
  type        = string
}

variable "proxmox_api_token" {
  description = "Proxmox API token — format: user@realm!tokenid=secret"
  type        = string
  sensitive   = true
}

variable "proxmox_insecure" {
  description = "Skip TLS verification (set to false if Proxmox has a valid certificate)"
  type        = bool
  default     = true
}

variable "proxmox_ssh_username" {
  description = "SSH username for the Proxmox node (used by provider to import disks)"
  type        = string
  default     = "root"
}

variable "proxmox_node" {
  description = "Proxmox node name to deploy VMs on"
  type        = string
  default     = "infra-pve1-prod"
}

variable "ssh_public_key" {
  description = "SSH public key injected into VMs via cloud-init (paste your ~/.ssh/id_*.pub contents)"
  type        = string
}

variable "vm_gateway" {
  description = "Default IPv4 gateway for the VM network (cluster 1, VLAN 31)"
  type        = string
  default     = "10.0.31.1"
}

variable "vm_gateway_cluster2" {
  description = "IPv4 gateway for cluster 2's VM network (VLAN 40) — separate subnet used for the multi-network Istio mesh"
  type        = string
  default     = "10.0.40.1"
}

variable "dns_servers" {
  description = "DNS resolvers for VMs"
  type        = list(string)
  default     = ["1.1.1.1", "8.8.8.8"]
}

variable "vm_cpu_cores" {
  description = "Number of vCPU cores per VM"
  type        = number
  default     = 2
}

variable "vm_memory_mb" {
  description = "RAM per VM in MB"
  type        = number
  default     = 4096
}

variable "vm_disk_size_gb" {
  description = "OS disk size per VM in GB"
  type        = number
  default     = 20
}

variable "control_plane_vip" {
  description = "Floating VIP for the HA control-plane endpoint (kube-vip, ARP mode). Must be a free, unassigned address on the same VLAN/subnet as the nodes, outside any DHCP range — it is not attached to any VM here, kube-vip advertises it at runtime."
  type        = string
  default     = "10.0.31.59"
}
