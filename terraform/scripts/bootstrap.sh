#!/usr/bin/env bash
# Runs once inside the VM, on first boot, started by cloud-init.
# Log: /var/log/cloud-init-output.log
set -euo pipefail

# shellcheck source=/dev/null
source /etc/k8s-bootstrap.env
export DEBIAN_FRONTEND=noninteractive
export KUBECONFIG=/etc/kubernetes/admin.conf

log() { echo "[k8s-bootstrap] $*"; }

# The network or apt may not be ready right after boot.
retry() {
  local i
  for i in {1..20}; do
    "$@" && return 0
    log "Attempt $i failed: $*"
    sleep 10
  done
  return 1
}

api_ready() { curl -skf -m 5 -o /dev/null "https://$1:6443/readyz"; }

wait_api() {
  local deadline=$((SECONDS + 1500))
  log "Waiting for the API server at $1"
  until api_ready "$1"; do
    if ((SECONDS > deadline)); then
      log "Timed out waiting for $1"
      return 1
    fi
    sleep 5
  done
}

# Keeps the VIP on a healthy control plane. A node with a broken API server loses
# 50 points instead of dropping out, so cp-1 can take the VIP before it has an API server.
start_keepalived() {
  local interface
  interface=$(ip -4 route show default | awk '{print $5; exit}')
  cat >/etc/keepalived/keepalived.conf <<CONF
global_defs {
  enable_script_security
  script_user root
}
vrrp_script api_server {
  script "/usr/bin/curl -skf -m 2 -o /dev/null https://127.0.0.1:6443/readyz"
  interval 3
  timeout 3
  fall 3
  rise 2
  weight -50
}
vrrp_instance api_vip {
  state BACKUP
  interface $interface
  virtual_router_id ${VIP##*.}
  priority $VRRP_PRIORITY
  advert_int 1
  virtual_ipaddress {
    $VIP/32
  }
  track_script {
    api_server
  }
}
CONF
  systemctl enable keepalived
  systemctl restart keepalived
}

log "Preparing the kernel and disabling swap"
swapoff -a
sed -i -E '/^[^#].*\sswap\s/s/^/#/' /etc/fstab
printf 'overlay\nbr_netfilter\n' >/etc/modules-load.d/k8s.conf
modprobe overlay
modprobe br_netfilter
cat >/etc/sysctl.d/99-k8s.conf <<CONF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
CONF
sysctl --system >/dev/null

log "Installing containerd and kubeadm $KUBERNETES_MINOR"
repo="https://pkgs.k8s.io/core:/stable:/$KUBERNETES_MINOR/deb"
install -d -m 0755 /etc/apt/keyrings
retry curl -fsSL "$repo/Release.key" -o /etc/apt/keyrings/kubernetes.asc
chmod 0644 /etc/apt/keyrings/kubernetes.asc
echo "deb [signed-by=/etc/apt/keyrings/kubernetes.asc] $repo/ /" >/etc/apt/sources.list.d/kubernetes.list
retry apt-get update -o APT::Update::Error-Mode=any
retry apt-get install -y -o DPkg::Lock::Timeout=300 containerd kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl

mkdir -p /etc/containerd
containerd config default | sed 's/SystemdCgroup = false/SystemdCgroup = true/' >/etc/containerd/config.toml
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml
# Pin the node IP, otherwise kubelet may pick the VIP.
echo "KUBELET_EXTRA_ARGS=--node-ip=$NODE_IP" >/etc/default/kubelet
systemctl enable containerd kubelet
systemctl restart containerd

if [[ $ROLE == worker ]]; then
  wait_api "$VIP"
  kubeadm join "$VIP:6443" \
    --token "$JOIN_TOKEN" \
    --discovery-token-unsafe-skip-ca-verification
else
  retry apt-get install -y -o DPkg::Lock::Timeout=300 keepalived
  version=$(kubeadm version -o short)
  retry kubeadm config images pull --kubernetes-version "$version"

  # If the VIP already has an API server the cluster is running: a replaced cp-1 must join it, not create a new one.
  if [[ -z $PREVIOUS_CP_IP ]] && ! api_ready "$VIP"; then
    log "Creating the cluster"
    start_keepalived
    retry bash -c "ip -4 addr | grep -qF ' $VIP/'"
    kubeadm init \
      --kubernetes-version "$version" \
      --control-plane-endpoint "$VIP:6443" \
      --apiserver-advertise-address "$NODE_IP" \
      --pod-network-cidr "$POD_CIDR" \
      --token "$JOIN_TOKEN" \
      --token-ttl 0 \
      --upload-certs \
      --certificate-key "$CERT_KEY"

    log "Installing Calico $CALICO_VERSION"
    retry kubectl apply --server-side -f \
      "https://raw.githubusercontent.com/projectcalico/calico/$CALICO_VERSION/manifests/calico.yaml"
    # Take the IP from Kubernetes, otherwise Calico may pick the VIP.
    retry kubectl -n kube-system set env daemonset/calico-node \
      IP_AUTODETECTION_METHOD=kubernetes-internal-ip
  else
    wait_api "$VIP"
    if [[ -n $PREVIOUS_CP_IP ]]; then wait_api "$PREVIOUS_CP_IP"; fi
    log "Joining the cluster as a control plane"
    kubeadm join "$VIP:6443" \
      --token "$JOIN_TOKEN" \
      --discovery-token-unsafe-skip-ca-verification \
      --control-plane \
      --apiserver-advertise-address "$NODE_IP" \
      --certificate-key "$CERT_KEY"
    start_keepalived
  fi

  home=$(getent passwd "$VM_USER" | cut -d: -f6)
  install -d -m 0700 -o "$VM_USER" -g "$VM_USER" "$home/.kube"
  install -m 0600 -o "$VM_USER" -g "$VM_USER" "$KUBECONFIG" "$home/.kube/config"
fi

log "Waiting for the node to become Ready"
KUBECONFIG=/etc/kubernetes/kubelet.conf
retry kubectl wait --for=condition=Ready "node/$(hostname)" --timeout=30s
log "Xong"
