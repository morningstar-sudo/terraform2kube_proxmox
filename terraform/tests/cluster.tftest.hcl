# Run with: terraform test. The Proxmox provider is mocked, so no server is needed.
mock_provider "proxmox" {}

variables {
  proxmox_endpoint    = "https://192.168.1.10:8006/"
  proxmox_api_token   = "terraform@pve!provider=test"
  cluster_name        = "k8s"
  vm_id_start         = 8000
  network_prefix      = 24
  control_plane_vip   = "192.168.1.50"
  control_plane_ips   = ["192.168.1.51", "192.168.1.52", "192.168.1.53"]
  worker_ips          = ["192.168.1.61", "192.168.1.62", "192.168.1.63", "192.168.1.64", "192.168.1.65"]
  ssh_public_key_file = "tests/fake_key.pub"
}

run "ha_3_control_planes_5_workers" {
  assert {
    condition = (
      length(proxmox_virtual_environment_vm.node) == 8 &&
      length(proxmox_cloudinit_bootstrap.control_plane) == 3 &&
      length(proxmox_cloudinit_bootstrap.worker) == 5
    )
    error_message = "Expected 3 control planes and 5 workers."
  }

  assert {
    condition = (
      proxmox_virtual_environment_vm.node["k8s-cp-3"].vm_id == 8003 &&
      proxmox_virtual_environment_vm.node["k8s-worker-5"].vm_id == 8015
    )
    error_message = "VM IDs are not in the expected order."
  }

  assert {
    condition     = length(random_id.certificate_key.hex) == 64
    error_message = "The kubeadm certificate key must be 32 bytes long."
  }

  assert {
    condition     = !strcontains(nonsensitive(local.user_data["k8s-worker-1"]), random_id.certificate_key.hex)
    error_message = "Workers must not receive the control plane certificate key."
  }
}

# The seed of a running node cannot change, so adding nodes must not alter existing seeds.
run "adding_nodes_keeps_existing_seeds" {
  variables {
    control_plane_ips = ["192.168.1.51", "192.168.1.52", "192.168.1.53", "192.168.1.54", "192.168.1.55"]
    worker_ips        = ["192.168.1.61", "192.168.1.62", "192.168.1.63", "192.168.1.64", "192.168.1.65", "192.168.1.66"]
  }

  assert {
    condition = alltrue([
      for name in ["k8s-cp-1", "k8s-cp-2", "k8s-cp-3", "k8s-worker-1"] : alltrue([
        for ip in ["192.168.1.54", "192.168.1.55", "192.168.1.66"] : !strcontains(nonsensitive(local.user_data[name]), ip)
      ])
    ])
    error_message = "Seeds of existing nodes must not contain the IPs of new nodes."
  }
}

run "single_control_plane" {
  command = plan
  variables { control_plane_ips = ["192.168.1.51"] }
}

run "reject_even_control_planes" {
  command = plan
  variables { control_plane_ips = ["192.168.1.51", "192.168.1.52"] }
  expect_failures = [var.control_plane_ips]
}

run "reject_duplicate_ip" {
  command = plan
  variables { worker_ips = ["192.168.1.51"] }
  expect_failures = [var.worker_ips]
}

run "reject_vip_used_by_node" {
  command = plan
  variables { control_plane_vip = "192.168.1.61" }
  expect_failures = [var.control_plane_vip]
}
