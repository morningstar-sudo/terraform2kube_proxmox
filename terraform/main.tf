locals {
  control_planes = {
    for i, ip in var.control_plane_ips : "${var.cluster_name}-cp-${i + 1}" => {
      role  = "control-plane"
      ip    = ip
      vm_id = var.vm_id_start + i + 1
      size  = var.control_plane_size
      # VRRP priority: cp-1 holds the VIP first, then cp-2, cp-3...
      priority = 100 - i
      # Control planes join one at a time; each waits for the previous one.
      previous_ip = i == 0 ? "" : var.control_plane_ips[i - 1]
    }
  }

  workers = {
    for i, ip in var.worker_ips : "${var.cluster_name}-worker-${i + 1}" => {
      role        = "worker"
      ip          = ip
      vm_id       = var.vm_id_start + i + 11
      size        = var.worker_size
      priority    = 0
      previous_ip = ""
    }
  }

  nodes = merge(local.control_planes, local.workers)

  # Strip CR in case the file was converted to CRLF on Windows: bash would fail.
  bootstrap_script = replace(file("${path.module}/scripts/bootstrap.sh"), "\r\n", "\n")

  # Never put the node list or node count in here: the seed of a running node
  # cannot change, so doing that would make it impossible to add nodes later.
  user_data = {
    for name, node in local.nodes : name => "#cloud-config\n${yamlencode({
      manage_etc_hosts = true
      ssh_pwauth       = false
      users = [{
        name                = var.vm_user
        groups              = ["sudo"]
        shell               = "/bin/bash"
        sudo                = "ALL=(ALL) NOPASSWD:ALL"
        ssh_authorized_keys = [trimspace(file(pathexpand(var.ssh_public_key_file)))]
      }]
      write_files = [
        {
          path        = "/etc/k8s-bootstrap.env"
          permissions = "0600"
          content     = <<-EOT
            ROLE=${node.role}
            NODE_IP=${node.ip}
            VIP=${var.control_plane_vip}
            VRRP_PRIORITY=${node.priority}
            PREVIOUS_CP_IP=${node.previous_ip}
            JOIN_TOKEN=${random_password.token_id.result}.${random_password.token_secret.result}
            CERT_KEY=${node.role == "control-plane" ? random_id.certificate_key.hex : ""}
            KUBERNETES_MINOR=${var.kubernetes_minor}
            CALICO_VERSION=${var.calico_version}
            POD_CIDR=${var.pod_cidr}
            VM_USER=${var.vm_user}
          EOT
        },
        {
          path        = "/usr/local/sbin/k8s-bootstrap.sh"
          permissions = "0755"
          content     = local.bootstrap_script
        },
      ]
      # Keep a single command: cloud-init only sees the exit code of the last one.
      runcmd = [["/usr/local/sbin/k8s-bootstrap.sh"]]
    })}"
  }

  network_config = {
    for name, node in local.nodes : name => yamlencode({
      version = 2
      ethernets = {
        lan = {
          match       = { name = "en*" } # each VM has a single network card
          addresses   = ["${node.ip}/${var.network_prefix}"]
          routes      = [{ to = "default", via = var.gateway }]
          nameservers = { addresses = var.dns_servers }
        }
      }
    })
  }
}

# kubeadm join tokens look like [a-z0-9]{6}.[a-z0-9]{16}
resource "random_password" "token_id" {
  length  = 6
  upper   = false
  special = false
}

resource "random_password" "token_secret" {
  length  = 16
  upper   = false
  special = false
}

# Encrypts certificates while they are copied between control planes (32 bytes, hex).
resource "random_id" "certificate_key" {
  byte_length = 32
}

resource "proxmox_virtual_environment_vm" "node" {
  for_each = local.nodes

  name      = each.key
  node_name = var.proxmox_node
  vm_id     = each.value.vm_id
  tags      = ["k8s", "terraform"]

  # proxmox_cloudinit_bootstrap starts the VM after attaching the seed.
  started         = false
  on_boot         = true
  stop_on_destroy = true

  clone {
    vm_id   = var.template_vm_id
    full    = true
    retries = 5 # parallel clones may compete for the template lock
  }

  cpu {
    cores = each.value.size.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.size.memory_mb
  }

  disk {
    datastore_id = var.vm_storage
    interface    = var.disk_interface
    size         = each.value.size.disk_gb
    discard      = "on"
  }

  # Empty CD drive for the seed.
  cdrom {
    interface = "ide0"
    file_id   = "none"
  }

  network_device {
    bridge  = var.bridge
    vlan_id = var.vlan_id
  }

  agent {
    enabled = true
  }

  boot_order = [var.disk_interface]

  lifecycle {
    ignore_changes = [started]
  }
}

# Applies cloud-init, starts the VM and waits. A failure in bootstrap.sh fails the apply.
resource "proxmox_cloudinit_bootstrap" "control_plane" {
  for_each = local.control_planes

  vm_id          = proxmox_virtual_environment_vm.node[each.key].vm_id
  datastore_id   = var.iso_storage
  timeout        = 2400
  user_data      = local.user_data[each.key]
  network_config = local.network_config[each.key]

  lifecycle {
    # When the VM is replaced, seed the new one.
    replace_triggered_by = [proxmox_virtual_environment_vm.node[each.key].id]
  }
}

resource "proxmox_cloudinit_bootstrap" "worker" {
  for_each = local.workers

  # Workers start only after every control plane is done. Otherwise workers waiting
  # for the API server could take all 10 of Terraform's parallel slots.
  depends_on = [proxmox_cloudinit_bootstrap.control_plane]

  vm_id          = proxmox_virtual_environment_vm.node[each.key].vm_id
  datastore_id   = var.iso_storage
  timeout        = 2400
  user_data      = local.user_data[each.key]
  network_config = local.network_config[each.key]

  lifecycle {
    replace_triggered_by = [proxmox_virtual_environment_vm.node[each.key].id]
  }
}
