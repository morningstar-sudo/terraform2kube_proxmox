# Kubernetes cluster on Proxmox

[![CI](https://github.com/morningstar-sudo/terraform2kube_proxmox/actions/workflows/ci.yml/badge.svg)](https://github.com/morningstar-sudo/terraform2kube_proxmox/actions/workflows/ci.yml)

- **`init.sh`** does everything: it builds a cluster if there is none, otherwise it checks the cluster and rebuilds a dead node.
- **`terraform/`** clones an Ubuntu 24.04 template into 3 control planes and 5 workers (configurable). Each VM installs containerd and kubeadm and joins the cluster on first boot. The pod network is Calico.
- **`ansible/`** checks the nodes. If one is broken, it rebuilds exactly that node.

The API server uses a virtual IP (`control_plane_vip`) managed by `keepalived`. When a control plane dies, the IP moves to another one. With 3 control planes, the cluster survives losing 1.

All VMs run on one Proxmox host (`proxmox_node`), so the whole cluster goes down with that host.

## Requirements

1. **An Ubuntu 24.04 template** on Proxmox that:
   - has `qemu-guest-agent` installed;
   - ran `cloud-init clean --logs --machine-id` and was not booted afterwards;
   - has the installer ISO removed, no Proxmox cloud-init drive, and a free `ide0` slot;
   - uses the `direct` storage layout (not LVM), so the disk grows to `disk_gb`.
2. **A Proxmox API token**: see the [provider documentation](https://registry.terraform.io/providers/bpg/proxmox/latest/docs#api-token-authentication).
3. **A datastore** (`iso_storage`) that allows "ISO image" content.
4. **On the machine that runs the commands (WSL or Linux):** Terraform 1.9 or later, plus `sudo apt install ansible-core jq curl`.
5. Unused IPs for every node and for the virtual IP, and Internet access from the VMs.
6. **Resources** for the default configuration: 16 vCPUs, 32 GB of RAM and 240 GB of disk.

## Usage

**`terraform/terraform.tfvars` is the only file to edit.**

```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars   # then edit terraform.tfvars
./init.sh
```

`init.sh` asks Proxmox whether the cluster VMs exist, then picks one of these:

| Situation | Action |
|---|---|
| No VM exists | Build a cluster, check it, and save `kubeconfig` in the repository root |
| The cluster exists | Run `heal.yml`: check the nodes and rebuild a dead one |
| An API server answers on the chosen IPs, but the Terraform state does not know it | Stop instead of building over it |

The script does not ask for confirmation. It creates an SSH key if there is none, but it does not install Terraform or Ansible.

To run the steps yourself, use `terraform init` and `terraform apply` in `terraform/`.

## Checking and rebuilding nodes

`init.sh` already does this. To run it on its own, from the repository root:

```bash
ansible-playbook ansible/heal.yml -e heal=false   # check only
ansible-playbook ansible/heal.yml                 # check, and rebuild a broken node
```

Two settings in `terraform.tfvars` control this. Changes take effect immediately, without `terraform apply`:

- `heal_enabled`: set it to `false` to only report problems.
- `heal_after_minutes`: how long a node must be down before it is rebuilt.

A node is broken when it has been `NotReady` for at least `heal_after_minutes` or is missing from the cluster. **Rebuilding deletes the VM and creates a new one, so data on that node's disk is lost.**

The playbook fails without repairing anything when:

- two or more nodes have problems, which usually points to the network, storage or the Proxmox host;
- no control plane answers;
- a control plane is broken and fewer than 2 healthy ones remain;
- the Terraform plan touches anything other than that node.

**Set `heal_enabled = false` before you shut a node down for maintenance**, or the node will be rebuilt.

To check every 5 minutes, add this to `crontab -e` with your own path:

```
*/5 * * * * cd /path/to/repo && flock -n /tmp/heal.lock ansible-playbook ansible/heal.yml >> $HOME/heal.log 2>&1
```

Schedule `heal.yml`, not `init.sh`: after a deliberate `terraform destroy`, `init.sh` would build the cluster again. The machine that runs the schedule must stay on, sit outside the cluster, and have the Terraform state and the SSH key. WSL shuts down when idle, so it is a poor choice for this.

## When a build fails

Read the log inside the VM: `sudo less /var/log/cloud-init-output.log`

If the very first build fails, the quickest fix is `terraform destroy` followed by `./init.sh`. If the cluster is running and only one node failed, run `./init.sh` again.

## Changing the cluster

Run these in `terraform/`:

- **Add workers:** append IPs to `worker_ips`, then run `terraform apply`.
- **Remove a worker:** run `kubectl drain` and `kubectl delete node` for the last worker, drop the last IP from the list, then run `terraform apply`.
- **Add control planes** (3 to 5): run the command below on a control plane, append 2 IPs to `control_plane_ips`, then run `terraform apply` within 2 hours.
  ```bash
  sudo bash -c '. /etc/k8s-bootstrap.env; kubeadm init phase upload-certs --upload-certs --certificate-key $CERT_KEY'
  ```
- **Change IPs, the virtual IP, the user, the SSH key or versions:** run `terraform destroy`, then `./init.sh`. All data in the old cluster is lost.

## Security

This setup is meant for a lab on a private network. The join token never expires. The token and the certificate key are stored in `terraform.tfstate` and on the VMs. Nodes join without verifying the CA. Ansible does not check host keys, because a rebuilt node has a new one.

## Continuous integration

GitHub Actions runs on every push:

- **Quick checks:** `terraform fmt`, `validate`, `terraform test`, `shellcheck`, `ansible-lint`, and tests of what `init.sh` and `heal.yml` decide in each situation.
- **Real cluster:** 3 control planes and 1 worker on Ubuntu 24.04 VMs, using the exact cloud-init that Terraform generates. Three jobs run in parallel, each on its own cluster: pod network, DNS and virtual IP failover; cutting the power of the worker; cutting the power of cp-1. In the last two, `heal.yml` must rebuild the node.

CI has no Proxmox server, so it does **not** cover cloning the template or applying the seed through the Proxmox API.
