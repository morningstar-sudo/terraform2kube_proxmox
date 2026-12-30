# Types only. All values live in terraform.tfvars.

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
    error_message = "network_prefix is the subnet size in bits, for example 24."
  }
}

variable "cluster_name" { type = string }
variable "vm_id_start" { type = number }

variable "control_plane_vip" {
  type = string
  validation {
    condition     = can(cidrhost("${var.control_plane_vip}/32", 0))
    error_message = "control_plane_vip must be an IPv4 address without /24."
  }
  validation {
    condition     = !contains(concat(var.control_plane_ips, var.worker_ips), var.control_plane_vip)
    error_message = "control_plane_vip must be a separate IP that no node uses."
  }
}

variable "control_plane_ips" {
  type = list(string)
  validation {
    condition     = contains([1, 3, 5, 7], length(var.control_plane_ips))
    error_message = "Use 1, 3, 5 or 7 control planes: etcd needs an odd number to keep quorum."
  }
  validation {
    condition     = alltrue([for ip in var.control_plane_ips : can(cidrhost("${ip}/32", 0))])
    error_message = "control_plane_ips must be a list of IPv4 addresses without /24."
  }
}

variable "worker_ips" {
  type = list(string)
  validation {
    condition     = alltrue([for ip in var.worker_ips : can(cidrhost("${ip}/32", 0))])
    error_message = "worker_ips must be a list of IPv4 addresses without /24."
  }
  validation {
    condition     = length(distinct(concat(var.control_plane_ips, var.worker_ips))) == length(concat(var.control_plane_ips, var.worker_ips))
    error_message = "Node IPs must be unique."
  }
}

variable "control_plane_size" {
  type = object({ cores = number, memory_mb = number, disk_gb = number })
  validation {
    condition     = var.control_plane_size.cores >= 2 && var.control_plane_size.memory_mb >= 2048
    error_message = "kubeadm requires at least 2 vCPUs and 2048 MB of RAM on control planes."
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
    error_message = "kubernetes_minor looks like v1.37, without the patch number."
  }
}

variable "calico_version" { type = string }
variable "pod_cidr" { type = string }

# Used by ansible/heal.yml, which reads the current values from terraform.tfvars.
variable "heal_enabled" { type = bool }

variable "heal_after_minutes" {
  type = number
  validation {
    condition     = var.heal_after_minutes >= 1
    error_message = "heal_after_minutes must be at least 1."
  }
}
