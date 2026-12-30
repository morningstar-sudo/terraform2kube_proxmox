# Kubernetes cluster on Proxmox with Terraform

Date: 2026-12-30. Status: approved, then extended on the same day with HA, Ansible, CI and `init.sh`.

## Purpose

Run `./init.sh` to get a plain Kubernetes cluster (kubeadm) on Proxmox, or to repair the one that is already there.

Assumption: this is a learning lab (inferred from the `learn` folder name).

**Out of scope:** ingress, storage, monitoring dashboards, cluster upgrades, building the VM template.

## Approaches considered

| Decision | Chosen | Rejected |
|---|---|---|
| Installing k8s | Terraform plus cloud-init, unattended (user's choice) | Bash over SSH; Ansible |
| Creating Ubuntu VMs | Autoinstall ISO → one template → clones (user's choice) | One ISO per node: every change means rebuilding and uploading ISOs |
| Operating system | Ubuntu 24.04 (user's choice) | |
| Control plane | 3-node HA (user's choice), virtual IP managed by `keepalived` | kube-vip: runs into `admin.conf` permissions during `kubeadm init` |
| Applying cloud-init | `proxmox_cloudinit_bootstrap`: uses the API, waits for cloud-init, reports errors | Snippets: need SSH to Proxmox and do not wait for the result |
| Repairing nodes | Ansible detects, Terraform rebuilds (user's choice) | |

## How a cluster is built

1. Terraform clones the template into 3 control planes and 5 workers, powered off.
2. Each node gets its own cloud-init seed and is started.
3. Every node disables swap, sets kernel options, and installs containerd (systemd cgroups), kubeadm, kubelet and kubectl.
4. cp-1 takes the virtual IP, runs `kubeadm init` and installs Calico. If the virtual IP already has an API server, it joins instead.
5. cp-2 and cp-3 join in turn; each waits for the previous one.
6. Workers start after all control planes are done and join through the virtual IP.

## Rebuilding a node

A node is rebuilt only when it is the only one with a problem, it has been down for at least `heal_after_minutes` (5 by default), and the rest of the cluster is healthy. Terraform plans first, and the plan may only touch that node. For a control plane, the old etcd member is removed and the certificates are uploaded again before the new VM is created.

## What `init.sh` decides

It asks Proxmox through `terraform plan`:

- Every VM would be created: there is no cluster, so build one. Stop if an API server already answers on the chosen IPs.
- Any VM already exists: run `ansible/heal.yml`. Never run a full `terraform apply`.

## Layout

```
init.sh                       entry point
terraform/                    main.tf (includes cloud-init), variables.tf, outputs.tf, tests/
  terraform.tfvars            the only file to edit, never committed
  scripts/bootstrap.sh        installs k8s inside the VM, depending on the role
ansible/heal.yml              checks the nodes and rebuilds the broken one
ansible/rebuild-node.yml      the steps to rebuild one node
tests/                        tests for init.sh
.github/                      CI: quick checks, and a real cluster on QEMU
```

## Defaults

| Item | Value |
|---|---|
| Nodes | 3 control planes and 5 workers, each with 2 vCPUs, 4 GB of RAM and a 30 GB disk |
| Network | static IPs from `terraform.tfvars`, bridge `vmbr0` |
| Kubernetes | 1.37 from `pkgs.k8s.io`, pinned with `apt-mark hold` |
| Calico | v3.33.1 |
| Pod CIDR | `10.244.0.0/16`, to avoid clashing with `192.168.x.x` LANs |
| containerd | the Ubuntu 24.04 package (2.2) |
| Provider | `bpg/proxmox` 0.127 |

## Constraints

- The template uses the `direct` layout, not LVM, so the disk grows when a clone is larger than the template.
- The template has `qemu-guest-agent`, and `cloud-init clean` was run at the end of its installation.
- The datastore that receives the seeds must allow `iso` content.
- VMs need Internet access.
- Changing cloud-init after a build means replacing the VM.
- All VMs run on one Proxmox host, so HA does not protect against losing that host.

## Decisions made by the author

- **Kubernetes 1.37 instead of 1.38:** Calico 3.33 is only tested with 1.35 to 1.37.
- **The join token never expires:** so workers can be added later with `terraform apply`.
- **Nodes join without verifying the CA:** this avoids keeping the CA private key in the Terraform state.
- The token and certificate key are stored in the Terraform state and on the VMs. This is acceptable for a lab on a private network, not for production.

## Verification

- GitHub Actions: static checks, tests of the decisions made by `init.sh` and `heal.yml`, and a real cluster on QEMU in which nodes are killed and rebuilt.
- The user, on a real Proxmox host: run `./init.sh`, then `kubectl get nodes` must show every node as `Ready`.
