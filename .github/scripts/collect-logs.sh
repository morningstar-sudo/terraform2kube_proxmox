#!/usr/bin/env bash
# In log của các VM khi CI thất bại.
set -uo pipefail

for ip in 192.168.1.51 192.168.1.52 192.168.1.61; do
  echo "=================== $ip"
  # shellcheck disable=SC2016 # biến được khai triển trong VM
  timeout 60 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 "ubuntu@$ip" '
    cloud-init status --long
    sudo tail -n 80 /var/log/cloud-init-output.log | sed -E "s/[a-z0-9]{6}\.[a-z0-9]{16}|[0-9a-f]{64}/***/g"
    ip -4 -o addr
    sudo journalctl -u keepalived -n 30 --no-pager
    sudo journalctl -u kubelet -n 30 --no-pager
    [ -f ~/.kube/config ] && timeout 20 kubectl get nodes,pods -A -o wide
  '
done

for log in build/*/console.log; do
  echo "=================== $log"
  sudo tail -n 25 "$log"
done
