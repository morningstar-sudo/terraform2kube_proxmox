# Chỉ khai báo kiểu dữ liệu. Giá trị nằm hết trong terraform.tfvars.

variable "proxmox_endpoint" { type = string }

variable "proxmox_api_token" {
  type      = string
  sensitive = true
}

variable "proxmox_insecure" { type = bool }
variable "proxmox_node" { type = string }
variable "template_vm_id" { type = number }
variable "vm_storage" { type = string }
variable "iso_storage" { type = string }
variable "disk_interface" { type = string }

variable "bridge" { type = string }
variable "vlan_id" { type = number }
variable "gateway" { type = string }
variable "dns_servers" { type = list(string) }

variable "network_prefix" {
  type = number
  validation {
    condition     = var.network_prefix >= 1 && var.network_prefix <= 32
    error_message = "network_prefix là số bit của subnet, ví dụ 24."
  }
}

variable "cluster_name" { type = string }
variable "vm_id_start" { type = number }

variable "control_plane_vip" {
  type = string
  validation {
    condition     = can(cidrhost("${var.control_plane_vip}/32", 0))
    error_message = "control_plane_vip phải là một IPv4, không kèm /24."
  }
  validation {
    condition     = !contains(concat(var.control_plane_ips, var.worker_ips), var.control_plane_vip)
    error_message = "control_plane_vip phải là IP riêng, không trùng IP của node nào."
  }
}

variable "control_plane_ips" {
  type = list(string)
  validation {
    condition     = contains([1, 3, 5, 7], length(var.control_plane_ips))
    error_message = "Số control plane phải là 1, 3, 5 hoặc 7: etcd cần số lẻ để giữ quorum."
  }
  validation {
    condition     = alltrue([for ip in var.control_plane_ips : can(cidrhost("${ip}/32", 0))])
    error_message = "control_plane_ips phải là danh sách IPv4, không kèm /24."
  }
}

variable "worker_ips" {
  type = list(string)
  validation {
    condition     = alltrue([for ip in var.worker_ips : can(cidrhost("${ip}/32", 0))])
    error_message = "worker_ips phải là danh sách IPv4, không kèm /24."
  }
  validation {
    condition     = length(distinct(concat(var.control_plane_ips, var.worker_ips))) == length(concat(var.control_plane_ips, var.worker_ips))
    error_message = "IP của các node không được trùng nhau."
  }
}

variable "control_plane_size" {
  type = object({ cores = number, memory_mb = number, disk_gb = number })
  validation {
    condition     = var.control_plane_size.cores >= 2 && var.control_plane_size.memory_mb >= 2048
    error_message = "kubeadm yêu cầu control plane có ít nhất 2 vCPU và 2048 MB RAM."
  }
}

variable "worker_size" {
  type = object({ cores = number, memory_mb = number, disk_gb = number })
}

variable "vm_user" { type = string }
variable "ssh_public_key_file" { type = string }

variable "kubernetes_minor" {
  type = string
  validation {
    condition     = can(regex("^v1\\.[0-9]+$", var.kubernetes_minor))
    error_message = "kubernetes_minor có dạng v1.37, không kèm số patch."
  }
}

variable "calico_version" { type = string }
variable "pod_cidr" { type = string }
