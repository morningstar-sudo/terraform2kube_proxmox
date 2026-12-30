#!/usr/bin/env bash
# Stands in for terraform when CI runs heal.yml: same command interface, but it recreates
# a QEMU VM instead of a VM on Proxmox.
set -euo pipefail
# shellcheck source=.github/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

case $1 in
  output)
    for node in "${NODES[@]}"; do
      role=worker
      if [[ $node == *-cp-* ]]; then role=control-plane; fi
      jq -n --arg n "$node" --arg ip "${IP[$node]}" --arg role "$role" '{($n): {ip: $ip, role: $role}}'
    done | jq -s '{nodes: {value: add}, vm_user: {value: "ubuntu"}}'
    ;;
  console)
    # The same double encoding that terraform console prints for jsonencode().
    jq -nc --arg key "$HOME/.ssh/id_ed25519" '{heal: true, minutes: 1, key: $key} | tojson'
    ;;
  plan)
    for arg in "$@"; do
      if [[ $arg == -target=* ]]; then echo "${arg#-target=}"; fi
    done >"$BUILD/plan"
    ;;
  show)
    jq -R '{address: ., change: {actions: ["delete", "create"]}}' "$BUILD/plan" | jq -s '{resource_changes: .}'
    ;;
  apply)
    node=$(sed -n 's/^proxmox_virtual_environment_vm\.node\["\(.*\)"\]$/\1/p' "$BUILD/plan")
    kill_vm "$node"
    create_vm "$node"
    wait_bootstrapped "$node"
    ;;
esac
