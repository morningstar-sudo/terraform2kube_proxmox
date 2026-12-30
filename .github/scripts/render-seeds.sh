#!/usr/bin/env bash
# Ghi cloud-init của từng node ra build/<node>/, đúng nội dung Terraform sẽ nạp vào Proxmox.
# Cách dùng: render-seeds.sh <node>...
set -euo pipefail

[[ -f ~/.ssh/id_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cp terraform.tfvars.example terraform.tfvars

terraform init -input=false
# Chỉ tạo token và khóa. Không đụng tới Proxmox.
terraform apply -auto-approve -input=false \
  -target=random_password.token_id \
  -target=random_password.token_secret \
  -target=random_id.certificate_key

render() { echo "base64encode(nonsensitive($1))" | terraform console | tr -d '"' | base64 -d; }

for node in "$@"; do
  dir="build/$node"
  mkdir -p "$dir"
  render "local.user_data[\"$node\"]" >"$dir/user-data"
  render "local.network_config[\"$node\"]" >"$dir/network-config"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$node" "$node" >"$dir/meta-data"
  head -1 "$dir/user-data" | grep -qx '#cloud-config'
done
