output "nodes" {
  description = "IP của từng node"
  value       = { for name, node in local.nodes : name => node.ip }
}

output "api_server" {
  description = "Địa chỉ API server (IP ảo)"
  value       = "https://${var.control_plane_vip}:6443"
}

output "get_kubeconfig" {
  description = "Lệnh lấy kubeconfig về máy"
  value       = "scp ${var.vm_user}@${var.control_plane_ips[0]}:.kube/config ./kubeconfig"
}

output "check_cluster" {
  description = "Lệnh kiểm tra cụm"
  value       = "ssh ${var.vm_user}@${var.control_plane_ips[0]} kubectl get nodes -o wide"
}
