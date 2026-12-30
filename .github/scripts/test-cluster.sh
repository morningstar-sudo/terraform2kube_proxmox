#!/usr/bin/env bash
# Dựng cụm từ các seed trong build/ bằng VM QEMU, rồi kiểm tra cụm hoạt động.
# IP lấy theo terraform.tfvars.example.
set -euo pipefail

VIP=192.168.1.50
CP1=192.168.1.51
CP2=192.168.1.52
WORKER=192.168.1.61
IMAGE_URL=https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)

on() { local ip=$1; shift; "${SSH[@]}" "ubuntu@$ip" "$@"; }
step() { echo; echo "=== $*"; }

# Chạy lệnh lặp lại cho tới khi đạt hoặc hết giờ: eventually <giây> <lệnh>...
eventually() {
  local deadline=$((SECONDS + $1)); shift
  until "$@"; do
    if ((SECONDS > deadline)); then
      echo "Hết giờ: $*"
      return 1
    fi
    sleep 5
  done
}

step "Chuẩn bị runner"
free -g; df -h /; nproc
sudo apt-get update -q
sudo apt-get install -yq qemu-system-x86 qemu-utils cloud-image-utils
curl -fsSL "$IMAGE_URL" -o build/noble.img
sudo ip link add br0 type bridge
sudo ip addr add 192.168.1.1/24 dev br0
sudo ip link set br0 up
sudo sysctl -qw net.ipv4.ip_forward=1
sudo iptables -t nat -A POSTROUTING -s 192.168.1.0/24 ! -d 192.168.1.0/24 -j MASQUERADE
# Docker trên runner đặt FORWARD thành DROP.
sudo iptables -I FORWARD -i br0 -j ACCEPT
sudo iptables -I FORWARD -o br0 -j ACCEPT

boot() { # boot <node> <RAM MB> <số thứ tự>
  local dir="build/$1"
  cloud-localds --network-config="$dir/network-config" "$dir/seed.iso" "$dir/user-data" "$dir/meta-data"
  qemu-img create -q -f qcow2 -b ../noble.img -F qcow2 "$dir/disk.qcow2" 30G
  sudo ip tuntap add "tap$3" mode tap
  sudo ip link set "tap$3" master br0 up
  sudo qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m "$2" -display none -daemonize \
    -drive "file=$dir/disk.qcow2,if=virtio" -cdrom "$dir/seed.iso" \
    -netdev "tap,id=n0,ifname=tap$3,script=no,downscript=no" \
    -device "virtio-net-pci,netdev=n0,mac=52:54:00:00:00:0$3" \
    -serial "file:$dir/console.log"
}

# Provider Proxmox cũng đọc result.json để biết cloud-init thành công hay không.
bootstrapped() {
  local ip=$1 errors
  eventually 180 on "$ip" true
  eventually 1500 on "$ip" test -f /run/cloud-init/result.json
  errors=$(on "$ip" cat /run/cloud-init/result.json | jq -c '.v1.errors')
  echo "$ip cloud-init errors: $errors"
  [[ $errors == "[]" ]]
}

step "Dựng control plane"
boot k8s-cp-1 2560 1
boot k8s-cp-2 2560 2
bootstrapped $CP1
bootstrapped $CP2

step "Dựng worker"
boot k8s-worker-1 1536 3
bootstrapped $WORKER

step "Mọi node Ready, IP đúng và không nhận nhầm VIP"
on $CP1 kubectl get nodes -o wide
[[ $(on $CP1 kubectl get nodes --no-headers | grep -cw Ready) == 3 ]]
ips=$(on $CP1 "kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type==\"InternalIP\")].address}'")
[[ $ips == "$CP1 $CP2 $WORKER" ]]
on $CP1 kubectl -n kube-system rollout status daemonset/calico-node --timeout=300s
on $CP1 kubectl -n kube-system rollout status deployment/coredns --timeout=300s

step "Mạng pod, Service và DNS"
on $CP1 kubectl create deployment web --image=registry.k8s.io/e2e-test-images/agnhost:2.53 -- /agnhost netexec --http-port=8080
on $CP1 kubectl expose deployment web --port=80 --target-port=8080
on $CP1 kubectl rollout status deployment/web --timeout=300s
service_ip=$(on $CP1 "kubectl get service web -o jsonpath='{.spec.clusterIP}'")
# Pod nằm trên worker, gọi từ cp-2 nên phải đi qua mạng Calico.
eventually 60 on $CP2 curl -fsS -m 5 "http://$service_ip/hostname"
eventually 60 on $CP1 kubectl exec deployment/web -- /agnhost connect web.default.svc.cluster.local:80 --timeout=5s

step "API server trên cp-1 hỏng: VIP phải chuyển sang cp-2"
holds_vip() { on "$1" ip -4 -o addr | grep -qF " $VIP/"; }
api_on_vip() { curl -skf -m 5 -o /dev/null "https://$VIP:6443/readyz"; }
eventually 30 holds_vip $CP1
on $CP1 sudo mv /etc/kubernetes/manifests/kube-apiserver.yaml /root/
eventually 120 holds_vip $CP2
eventually 60 api_on_vip
on $CP2 kubectl get nodes

step "API server trên cp-1 sống lại: VIP quay về cp-1"
on $CP1 sudo mv /root/kube-apiserver.yaml /etc/kubernetes/manifests/
eventually 180 holds_vip $CP1
eventually 60 api_on_vip

step "Cụm hoạt động đúng"
