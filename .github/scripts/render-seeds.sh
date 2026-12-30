#!/usr/bin/env bash
# Writes the cloud-init of each node to build/<node>/, exactly as Terraform would send it to Proxmox.
set -euo pipefail
# shellcheck source=.github/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$ROOT/terraform"

[[ -f ~/.ssh/id_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cp terraform.tfvars.example terraform.tfvars

terraform init -input=false
# Creates only the token and the key. Does not contact Proxmox.
terraform apply -auto-approve -input=false \
  -target=random_password.token_id \
  -target=random_password.token_secret \
  -target=random_id.certificate_key

render() { echo "base64encode(nonsensitive($1))" | terraform console | tr -d '"' | base64 -d; }

for node in "${NODES[@]}"; do
  dir="$BUILD/$node"
  mkdir -p "$dir"
  render "local.user_data[\"$node\"]" >"$dir/user-data"
  render "local.network_config[\"$node\"]" >"$dir/network-config"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$node" "$node" >"$dir/meta-data"
  head -1 "$dir/user-data" | grep -qx '#cloud-config'
done
