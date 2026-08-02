output "vm_ids" {
  description = "Proxmox VM IDs"
  value       = { for k, v in proxmox_virtual_environment_vm.k8s_nodes : k => v.vm_id }
}

output "vm_ip_addresses" {
  description = "Static IP address assigned to each node"
  value       = { for k, v in local.k8s_nodes : k => split("/", v.ip_address)[0] }
}

output "ssh_commands" {
  description = "SSH commands to connect to each node after first boot"
  value       = { for k, v in local.k8s_nodes : k => "ssh ubuntu@${split("/", v.ip_address)[0]}" }
}

output "control_plane_vip" {
  description = "Floating VIP for the HA control-plane endpoint — kube-vip must be configured to advertise this, it is not assigned to any VM"
  value       = var.control_plane_vip
}
