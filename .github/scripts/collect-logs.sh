#!/usr/bin/env bash
# Prints the VM logs when CI fails, with tokens and keys masked.
set -uo pipefail
# shellcheck source=.github/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

uptime; free -m; df -h /
top -b -n 1 -o %CPU | head -n 15
for node in "${NODES[@]}"; do
  echo "=================== $node"
  # shellcheck disable=SC2016 # variables expand inside the VM
  on "$node" '
    cloud-init status --long
    sudo tail -n 80 /var/log/cloud-init-output.log
    ip -4 -o addr
    sudo journalctl -u keepalived -n 30 --no-pager
    sudo journalctl -u kubelet -n 30 --no-pager
    [ -f ~/.kube/config ] && timeout 20 kubectl get nodes,pods -A -o wide
  ' | sed -E 's/[a-z0-9]{6}\.[a-z0-9]{16}|[0-9a-f]{64}/***/g'
  sudo tail -n 15 "$BUILD/$node/console.log"
done
