output "nodes" {
  description = "IP address and role of each node"
  value       = { for name, node in local.nodes : name => { ip = node.ip, role = node.role } }
}

output "vm_user" {
  description = "User SSH trong VM"
  value       = var.vm_user
}

output "api_server" {
  description = "API server address (virtual IP)"
  value       = "https://${var.control_plane_vip}:6443"
}

output "get_kubeconfig" {
  description = "Command that copies the kubeconfig to this machine"
  value       = "scp ${var.vm_user}@${var.control_plane_ips[0]}:.kube/config ./kubeconfig"
}

output "check_cluster" {
  description = "Command that shows the cluster nodes"
  value       = "ssh ${var.vm_user}@${var.control_plane_ips[0]} kubectl get nodes -o wide"
}
