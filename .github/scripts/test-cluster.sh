#!/usr/bin/env bash
# Dựng cụm từ các seed trong build/ bằng VM QEMU, kiểm tra cụm, rồi phá node để thử heal.yml.
set -euo pipefail
# shellcheck source=.github/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

step() { echo; echo "=== [$((SECONDS / 60)) phút] $*"; }

step "Chuẩn bị runner"
nproc; free -m; df -h /
sudo apt-get update -q
sudo apt-get install -yq qemu-system-x86 qemu-utils cloud-image-utils
curl -fsSL https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img -o "$BUILD/noble.img"
sudo ip link add br0 type bridge
sudo ip addr add 192.168.1.1/24 dev br0
sudo ip link set br0 up
sudo sysctl -qw net.ipv4.ip_forward=1
sudo iptables -t nat -A POSTROUTING -s 192.168.1.0/24 ! -d 192.168.1.0/24 -j MASQUERADE
# Docker trên runner đặt FORWARD thành DROP.
sudo iptables -I FORWARD -i br0 -j ACCEPT
sudo iptables -I FORWARD -o br0 -j ACCEPT

step "Dựng 3 control plane"
for node in k8s-cp-1 k8s-cp-2 k8s-cp-3; do create_vm $node; done
for node in k8s-cp-1 k8s-cp-2 k8s-cp-3; do wait_bootstrapped $node; done

step "Dựng worker"
create_vm k8s-worker-1
wait_bootstrapped k8s-worker-1

all_ready() { [[ $(on "$1" kubectl get nodes --no-headers | grep -cw Ready) == "${#NODES[@]}" ]]; }
holds_vip() { on "$1" ip -4 -o addr | grep -F " $VIP/" >/dev/null; }
api_on_vip() { curl -skf -m 5 -o /dev/null "https://$VIP:6443/readyz"; }

step "Mọi node Ready, IP đúng và không nhận nhầm VIP"
on k8s-cp-1 kubectl get nodes -o wide
all_ready k8s-cp-1
for node in "${NODES[@]}"; do
  ip=$(on k8s-cp-1 "kubectl get node $node -o jsonpath='{.status.addresses[?(@.type==\"InternalIP\")].address}'")
  [[ $ip == "${IP[$node]}" ]]
done
on k8s-cp-1 kubectl -n kube-system rollout status daemonset/calico-node --timeout=300s
on k8s-cp-1 kubectl -n kube-system rollout status deployment/coredns --timeout=300s

step "Mạng pod, Service và DNS"
on k8s-cp-1 kubectl create deployment web --image=registry.k8s.io/e2e-test-images/agnhost:2.53 -- /agnhost netexec --http-port=8080
on k8s-cp-1 kubectl expose deployment web --port=80 --target-port=8080
on k8s-cp-1 kubectl rollout status deployment/web --timeout=300s
service_ip=$(on k8s-cp-1 "kubectl get service web -o jsonpath='{.spec.clusterIP}'")
# Pod nằm trên worker, gọi từ cp-2 nên phải đi qua mạng Calico.
eventually 60 on k8s-cp-2 curl -fsS -m 5 "http://$service_ip/hostname"
eventually 60 on k8s-cp-1 kubectl exec deployment/web -- /agnhost connect web.default.svc.cluster.local:80 --timeout=5s

step "API server trên cp-1 hỏng: VIP chuyển đi, rồi quay về khi cp-1 sống lại"
eventually 30 holds_vip k8s-cp-1
on k8s-cp-1 sudo mv /etc/kubernetes/manifests/kube-apiserver.yaml /root/
eventually 120 holds_vip k8s-cp-2
eventually 60 api_on_vip
on k8s-cp-2 kubectl get nodes
on k8s-cp-1 sudo mv /root/kube-apiserver.yaml /etc/kubernetes/manifests/
eventually 180 holds_vip k8s-cp-1
eventually 60 api_on_vip

# -w: "Ready" không khớp với "NotReady"
not_ready() { on "$1" kubectl get node "$2" --no-headers | grep -w NotReady >/dev/null; }

# Rút điện một node rồi để heal.yml dựng lại. Hỏi cụm qua một node khác.
heal_after_losing() {
  local lost=$1 via=$2 old_uid
  old_uid=$(on "$via" "kubectl get node $lost -o jsonpath='{.metadata.uid}'")
  kill_vm "$lost"
  eventually 180 not_ready "$via" "$lost"
  sleep 65
  ansible-playbook "$ROOT/ansible/heal.yml" -e not_ready_minutes=1 \
    -e terraform_bin="$ROOT/.github/scripts/fake-terraform.sh"
  on "$via" kubectl get nodes -o wide
  all_ready "$via"
  [[ $(on "$via" "kubectl get node $lost -o jsonpath='{.metadata.uid}'") != "$old_uid" ]]
}

step "Mất worker: heal.yml dựng lại đúng node đó"
heal_after_losing k8s-worker-1 k8s-cp-1
on k8s-cp-1 kubectl rollout status deployment/web --timeout=300s

step "Mất cp-1: heal.yml dựng lại, cp-1 mới phải join vào cụm cũ"
heal_after_losing k8s-cp-1 k8s-cp-2
members=$(on k8s-cp-1 kubectl -n kube-system exec etcd-k8s-cp-1 -- etcdctl \
  --cacert /etc/kubernetes/pki/etcd/ca.crt --cert /etc/kubernetes/pki/etcd/server.crt \
  --key /etc/kubernetes/pki/etcd/server.key member list)
echo "$members"
[[ $(grep -c ', started, ' <<<"$members") == 3 ]]
# Dữ liệu cũ còn nguyên, nên đây vẫn là cụm cũ.
on k8s-cp-1 kubectl get deployment web
eventually 60 holds_vip k8s-cp-1

step "Chạy lại heal.yml khi cụm khỏe: không thay đổi gì"
ansible-playbook "$ROOT/ansible/heal.yml" -e terraform_bin="$ROOT/.github/scripts/fake-terraform.sh" | tee "$BUILD/heal.log"
grep -Eq 'localhost .*changed=0 .*failed=0' "$BUILD/heal.log"

step "Đạt tất cả"
