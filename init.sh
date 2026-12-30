#!/usr/bin/env bash
# No cluster yet: build one. Cluster exists: check it and rebuild a dead node if there is one.
# Configuration: terraform/terraform.tfvars. Run: ./init.sh
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tfvars="$root/terraform/terraform.tfvars"

log() { echo; echo "==> $*"; }
die() { echo; echo "ERROR: $*" >&2; exit 1; }

# --- Check requirements --------------------------------------------------------
missing=()
for tool in terraform ansible-playbook jq curl ssh ssh-keygen flock; do
  command -v "$tool" >/dev/null || missing+=("$tool")
done
((${#missing[@]} == 0)) || die "Missing tools: ${missing[*]}
  Terraform: https://developer.hashicorp.com/terraform/install
  Others:    sudo apt install ansible-core jq curl openssh-client util-linux"

[[ -f $tfvars ]] || die "$tfvars does not exist.
  Run: cp terraform/terraform.tfvars.example terraform/terraform.tfvars, then edit it."
if grep -q 'REPLACE-WITH-SECRET' "$tfvars"; then
  die "proxmox_api_token is not set in $tfvars"
fi

exec 9>"$root/.init.lock"
flock -n 9 || die "init.sh is already running."

public_key=$(sed -nE 's/^ssh_public_key_file *= *"([^"]+)".*/\1/p' "$tfvars")
public_key=${public_key/#\~/$HOME}
private_key=${public_key%.pub}
if [[ ! -f $public_key ]]; then
  [[ ! -e $private_key ]] || die "$private_key exists but $public_key is missing"
  log "Creating SSH key $private_key"
  mkdir -p "$(dirname "$private_key")"
  ssh-keygen -q -t ed25519 -N '' -f "$private_key"
fi

heal() { ansible-playbook "$root/ansible/heal.yml" --private-key "$private_key" "$@"; }

# --- Does the cluster exist? --------------------------------------------------
cd "$root/terraform"
log "Asking Proxmox whether the cluster exists"
terraform init -input=false >/dev/null
trap 'rm -f init.tfplan' EXIT # the plan contains the token
terraform plan -input=false -out=init.tfplan >/dev/null
plan=$(terraform show -json init.tfplan)

# The plan was compared with Proxmox, so any VM that need not be created really exists.
existing=$(jq '[.resource_changes[] | select(.type == "proxmox_virtual_environment_vm")
  | select(.change.actions != ["create"] and .change.actions != ["delete"])] | length' <<<"$plan")

if ((existing > 0)); then
  log "Cluster found ($existing VMs). Checking it and rebuilding a dead node if needed"
  heal
  log "The cluster is healthy."
  exit 0
fi

# Empty state but an API server answers: another state manages that cluster, do not build over it.
mapfile -t addresses < <(jq -r '.variables | .control_plane_vip.value, .control_plane_ips.value[]' <<<"$plan")
for ip in "${addresses[@]}"; do
  if curl -sk -m 5 -o /dev/null "https://$ip:6443/"; then
    die "An API server is running at $ip but the Terraform state does not know this cluster.
  Restore terraform.tfstate, or change the IPs in terraform.tfvars."
  fi
done

# --- Build a new cluster ------------------------------------------------------
log "No cluster yet. Building one (may take 15 to 40 minutes)"
terraform apply -input=false init.tfplan || die "Building the cluster failed.
  Check /var/log/cloud-init-output.log in the failed VM. To start over:
  cd terraform && terraform destroy, then run ./init.sh again"

log "Checking the new cluster"
heal -e heal=false

control_plane=$(jq -r '.variables.control_plane_ips.value[0]' <<<"$plan")
user=$(jq -r '.variables.vm_user.value' <<<"$plan")
(umask 077 && ssh -n -i "$private_key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o LogLevel=ERROR "$user@$control_plane" cat .kube/config >"$root/kubeconfig")
log "Done. Use the cluster with: kubectl --kubeconfig $root/kubeconfig get nodes"
