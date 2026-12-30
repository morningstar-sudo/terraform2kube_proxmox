# shellcheck shell=bash
# Shared functions: QEMU VMs play the part of Proxmox. IPs match terraform.tfvars.example.
# shellcheck disable=SC2034 # these variables are used by the scripts that source this file

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BUILD="$ROOT/build"
VIP=192.168.1.50
NODES=(k8s-cp-1 k8s-cp-2 k8s-cp-3 k8s-worker-1)
declare -A IP=([k8s-cp-1]=192.168.1.51 [k8s-cp-2]=192.168.1.52 [k8s-cp-3]=192.168.1.53 [k8s-worker-1]=192.168.1.61)
declare -A RAM=([k8s-cp-1]=1900 [k8s-cp-2]=1900 [k8s-cp-3]=1900 [k8s-worker-1]=1200)
declare -A TAP=([k8s-cp-1]=tap1 [k8s-cp-2]=tap2 [k8s-cp-3]=tap3 [k8s-worker-1]=tap4)

on() { # on <node> <command>...
  local ip=${IP[$1]}; shift
  ssh -n -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ConnectTimeout=5 "ubuntu@$ip" "$@"
}

# Retries a command until it succeeds or time runs out: eventually <seconds> <command>...
eventually() {
  local deadline=$((SECONDS + $1)); shift
  until "$@"; do
    if ((SECONDS > deadline)); then
      echo "Timed out: $*"
      return 1
    fi
    sleep 5
  done
}

# Creates a brand-new VM from the image and the Terraform seed. Overwrites the old disk, if any.
create_vm() {
  local node=$1 dir="$BUILD/$1" tap=${TAP[$1]}
  cloud-localds --network-config="$dir/network-config" "$dir/seed.iso" "$dir/user-data" "$dir/meta-data"
  qemu-img create -q -f qcow2 -b "$BUILD/noble.img" -F qcow2 "$dir/disk.qcow2" 30G
  ip link show "$tap" &>/dev/null || sudo ip tuntap add "$tap" mode tap
  sudo ip link set "$tap" master br0 up
  sudo qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m "${RAM[$node]}" -display none -daemonize \
    -pidfile "$dir/qemu.pid" -serial "file:$dir/console.log" \
    -drive "file=$dir/disk.qcow2,if=virtio,cache=unsafe" -cdrom "$dir/seed.iso" \
    -netdev "tap,id=n0,ifname=$tap,script=no,downscript=no" \
    -device "virtio-net-pci,netdev=n0,mac=52:54:00:00:00:0${tap#tap}"
}

# Cuts the power of a VM. Safe to call twice.
kill_vm() {
  sudo pkill -9 -F "$BUILD/$1/qemu.pid" qemu-system || true
  while sudo pgrep -F "$BUILD/$1/qemu.pid" qemu-system >/dev/null; do sleep 1; done
}

# The Proxmox provider also reads result.json to decide whether cloud-init succeeded.
wait_bootstrapped() {
  local errors line last="" deadline=$((SECONDS + 1500))
  echo "$1: waiting for SSH"
  eventually 240 on "$1" true 2>/dev/null
  # Print each step of bootstrap.sh as it happens, so a long wait does not look stuck.
  until on "$1" test -f /run/cloud-init/result.json; do
    line=$(on "$1" "sudo grep -F '[k8s-bootstrap]' /var/log/cloud-init-output.log | tail -n 1" || true)
    if [[ -n $line && $line != "$last" ]]; then
      echo "$1: ${line#*] }"
      last=$line
    fi
    if ((SECONDS > deadline)); then
      echo "Timed out: cloud-init on $1"
      return 1
    fi
    sleep 5
  done
  errors=$(on "$1" cat /run/cloud-init/result.json | jq -c '.v1.errors')
  echo "$1: cloud-init errors = $errors"
  [[ $errors == "[]" ]]
}
