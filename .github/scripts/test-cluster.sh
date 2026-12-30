#!/usr/bin/env bash
# Builds a cluster from the seeds in build/ on QEMU VMs, then runs one scenario:
#   network             pod network, DNS and virtual IP failover
#   lose-worker         cut the power of the worker, heal.yml must rebuild it
#   lose-control-plane  cut the power of cp-1, heal.yml must rebuild it
set -euo pipefail
# shellcheck source=.github/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

scenario=${1:?usage: test-cluster.sh network|lose-worker|lose-control-plane}

step() { echo; echo "=== [$((SECONDS / 60)) min] $*"; }

step "Prepare the runner"
nproc; free -m; df -h /
sudo apt-get update -q
sudo apt-get install -yq qemu-system-x86 qemu-utils cloud-image-utils
curl -fsSL https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img -o "$BUILD/noble.img"
# The runner is small: merge identical memory pages of the VMs.
echo 1 | sudo tee /sys/kernel/mm/ksm/run >/dev/null
echo 2000 | sudo tee /sys/kernel/mm/ksm/pages_to_scan >/dev/null
sudo ip link add br0 type bridge
sudo ip addr add 192.168.1.1/24 dev br0
sudo ip link set br0 up
sudo sysctl -qw net.ipv4.ip_forward=1
sudo iptables -t nat -A POSTROUTING -s 192.168.1.0/24 ! -d 192.168.1.0/24 -j MASQUERADE
# Docker sets the FORWARD policy to DROP on the runner.
sudo iptables -I FORWARD -i br0 -j ACCEPT
sudo iptables -I FORWARD -o br0 -j ACCEPT

step "Build 3 control planes"
for node in k8s-cp-1 k8s-cp-2 k8s-cp-3; do create_vm $node; done
for node in k8s-cp-1 k8s-cp-2 k8s-cp-3; do wait_bootstrapped $node; done

free -m; df -h /

step "Build the worker"
create_vm k8s-worker-1
wait_bootstrapped k8s-worker-1

all_ready() { [[ $(on "$1" kubectl get nodes --no-headers | grep -cw Ready) == "${#NODES[@]}" ]]; }
holds_vip() { on "$1" ip -4 -o addr | grep -F " $VIP/" >/dev/null; }
api_on_vip() { curl -skf -m 5 -o /dev/null "https://$VIP:6443/readyz"; }

step "All nodes are Ready, with their own IP and not the VIP"
on k8s-cp-1 kubectl get nodes -o wide
all_ready k8s-cp-1
for node in "${NODES[@]}"; do
  ip=$(on k8s-cp-1 "kubectl get node $node -o jsonpath='{.status.addresses[?(@.type==\"InternalIP\")].address}'")
  [[ $ip == "${IP[$node]}" ]]
done
on k8s-cp-1 kubectl -n kube-system rollout status daemonset/calico-node --timeout=300s
on k8s-cp-1 kubectl -n kube-system rollout status deployment/coredns --timeout=300s

deploy_web() {
  step "Deploy a web app"
  on k8s-cp-1 kubectl create deployment web --image=registry.k8s.io/e2e-test-images/agnhost:2.53 -- /agnhost netexec --http-port=8080
  on k8s-cp-1 kubectl expose deployment web --port=80 --target-port=8080
  on k8s-cp-1 kubectl rollout status deployment/web --timeout=300s
}

test_network() {
  step "Pod network, Service and DNS"
  local service_ip
  service_ip=$(on k8s-cp-1 "kubectl get service web -o jsonpath='{.spec.clusterIP}'")
  # The pod runs on the worker, so a call from cp-2 must cross the Calico network.
  eventually 60 on k8s-cp-2 curl -fsS -m 5 "http://$service_ip/hostname"
  eventually 60 on k8s-cp-1 kubectl exec deployment/web -- /agnhost connect web.default.svc.cluster.local:80 --timeout=5s

  step "API server fails on cp-1: the VIP moves away, then returns when cp-1 recovers"
  eventually 30 holds_vip k8s-cp-1
  on k8s-cp-1 sudo mv /etc/kubernetes/manifests/kube-apiserver.yaml /root/
  eventually 120 holds_vip k8s-cp-2
  eventually 60 api_on_vip
  on k8s-cp-2 kubectl get nodes
  on k8s-cp-1 sudo mv /root/kube-apiserver.yaml /etc/kubernetes/manifests/
  eventually 180 holds_vip k8s-cp-1
  eventually 60 api_on_vip
}

# -w: "Ready" does not match "NotReady"
not_ready() { on "$1" kubectl get node "$2" --no-headers | grep -w NotReady >/dev/null; }

# Cuts the power of a node and lets heal.yml rebuild it. Queries the cluster through another node.
heal_after_losing() {
  local lost=$1 via=$2 old_uid
  old_uid=$(on "$via" "kubectl get node $lost -o jsonpath='{.metadata.uid}'")
  kill_vm "$lost"
  eventually 180 not_ready "$via" "$lost"
  sleep 65
  ansible-playbook "$ROOT/ansible/heal.yml" \
    -e terraform_bin="$ROOT/.github/scripts/fake-terraform.sh"
  on "$via" kubectl get nodes -o wide
  all_ready "$via"
  [[ $(on "$via" "kubectl get node $lost -o jsonpath='{.metadata.uid}'") != "$old_uid" ]]
}

lose_worker() {
  step "Lose the worker: heal.yml rebuilds exactly that node"
  heal_after_losing k8s-worker-1 k8s-cp-1
  on k8s-cp-1 kubectl rollout status deployment/web --timeout=300s
}

lose_control_plane() {
  local members
  step "Lose cp-1: heal.yml rebuilds it, and the new cp-1 must join the old cluster"
  heal_after_losing k8s-cp-1 k8s-cp-2
  members=$(on k8s-cp-1 kubectl -n kube-system exec etcd-k8s-cp-1 -- etcdctl \
    --cacert /etc/kubernetes/pki/etcd/ca.crt --cert /etc/kubernetes/pki/etcd/server.crt \
    --key /etc/kubernetes/pki/etcd/server.key member list)
  echo "$members"
  [[ $(grep -c ', started, ' <<<"$members") == 3 ]]
  # The old data is still there, so this is still the same cluster.
  on k8s-cp-1 kubectl get deployment web
  eventually 60 holds_vip k8s-cp-1
}

heal_healthy_cluster() {
  step "Run heal.yml again on a healthy cluster: nothing changes"
  ansible-playbook "$ROOT/ansible/heal.yml" -e terraform_bin="$ROOT/.github/scripts/fake-terraform.sh" | tee "$BUILD/heal.log"
  grep -Eq 'localhost .*changed=0 .*failed=0' "$BUILD/heal.log"
}

deploy_web
case $scenario in
  network) test_network ;;
  lose-worker) lose_worker; heal_healthy_cluster ;;
  lose-control-plane) lose_control_plane; heal_healthy_cluster ;;
  *) echo "Unknown scenario: $scenario"; exit 1 ;;
esac

step "All checks passed"
