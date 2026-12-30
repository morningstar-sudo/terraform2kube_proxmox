# Cụm Kubernetes trên Proxmox bằng Terraform

[![CI](https://github.com/morningstar-sudo/terraform2kube_proxmox/actions/workflows/ci.yml/badge.svg)](https://github.com/morningstar-sudo/terraform2kube_proxmox/actions/workflows/ci.yml)

`terraform apply` clone template Ubuntu 24.04 thành 3 control plane và 5 worker (chỉnh được). Mỗi VM tự cài containerd, kubeadm và tham gia cụm ở lần khởi động đầu tiên. Mạng pod dùng Calico.

API server dùng một IP ảo (`control_plane_vip`) do `keepalived` quản lý. Khi một control plane chết, IP này tự chuyển sang node khác. Với 3 control plane, cụm chịu được mất 1.

Mọi VM nằm trên cùng một máy Proxmox (`proxmox_node`), nên máy đó hỏng thì cả cụm dừng.

**Chỉ cần chỉnh một file: `terraform.tfvars`.**

## Cần có trước

1. **Template Ubuntu 24.04** trên Proxmox:
   - Đã cài `qemu-guest-agent`.
   - Đã chạy `cloud-init clean --logs --machine-id` và chưa khởi động lại sau đó.
   - Đã gỡ ISO cài đặt, không có ổ cloud-init của Proxmox, và cổng `ide0` trống.
   - Dùng layout `direct` (không LVM), để đĩa tự giãn theo `disk_gb`.
2. **API token** của Proxmox: xem [hướng dẫn của provider](https://registry.terraform.io/providers/bpg/proxmox/latest/docs#api-token-authentication).
3. **Storage** ở `iso_storage` cho phép loại nội dung "ISO image".
4. **Trong WSL:** Terraform 1.9 trở lên và một SSH key (`ssh-keygen -t ed25519`).
5. Các IP trong `terraform.tfvars`, kể cả IP ảo, còn trống và VM ra được Internet.
6. **Tài nguyên** cho cấu hình mặc định: 16 vCPU, 32 GB RAM, 240 GB đĩa.

## Chạy

```bash
cp terraform.tfvars.example terraform.tfvars   # rồi chỉnh terraform.tfvars
terraform init
terraform apply
```

`apply` chỉ kết thúc khi mọi node đã `Ready`. Sau đó chạy các lệnh nó in ra:

```bash
terraform output -raw check_cluster    # lệnh xem trạng thái node
terraform output -raw get_kubeconfig   # lệnh lấy kubeconfig về máy
```

## Khi có lỗi

Xem log trong VM: `sudo less /var/log/cloud-init-output.log`

cloud-init chỉ chạy ở lần khởi động đầu, nên sửa xong phải tạo lại VM:

```bash
terraform apply -replace='proxmox_virtual_environment_vm.node["k8s-worker-1"]'
```

Với một worker từng vào cụm, chạy `kubectl delete node k8s-worker-1` trước. Nếu lỗi ngay lần dựng đầu tiên, cách nhanh nhất là `terraform destroy` rồi `terraform apply`.

### Thay một control plane đang hỏng

Ví dụ với `k8s-cp-2`. Chạy trên một control plane còn khỏe:

```bash
# Xóa node và thành viên etcd cũ
kubectl delete node k8s-cp-2
etcd() { kubectl -n kube-system exec etcd-k8s-cp-1 -- etcdctl --cacert /etc/kubernetes/pki/etcd/ca.crt \
  --cert /etc/kubernetes/pki/etcd/server.crt --key /etc/kubernetes/pki/etcd/server.key "$@"; }
etcd member list
etcd member remove <ID của k8s-cp-2>

# Đưa lại chứng chỉ lên cụm (bản cũ tự xóa sau 2 giờ)
sudo bash -c '. /etc/k8s-bootstrap.env; kubeadm init phase upload-certs --upload-certs --certificate-key $CERT_KEY'
```

Sau đó chạy `terraform apply -replace='proxmox_virtual_environment_vm.node["k8s-cp-2"]'`.

## Thay đổi cụm

- **Thêm control plane** (3 lên 5): chạy lệnh `upload-certs` ở trên, thêm 2 IP vào cuối `control_plane_ips` rồi `terraform apply` trong vòng 2 giờ.
- **Thêm worker:** thêm IP vào cuối `worker_ips` rồi `terraform apply`.
- **Bớt worker:** chạy `kubectl drain` và `kubectl delete node` cho worker cuối, bỏ IP cuối danh sách rồi `terraform apply`.
- **Đổi IP, IP ảo, user, SSH key hoặc phiên bản:** phải `terraform destroy` rồi `terraform apply`. Cụm cũ mất hết dữ liệu.

## Bảo mật

Cấu hình này dành cho lab trong mạng riêng. Join token không hết hạn. Token và khóa chứng chỉ nằm trong `terraform.tfstate` và trong từng VM. Worker không xác minh CA khi join.

## Kiểm tra tự động

GitHub Actions chạy mỗi khi push:

- **Kiểm tra tĩnh:** `terraform fmt`, `validate`, `terraform test` và `shellcheck`.
- **Dựng cụm thật:** 2 control plane và 1 worker trong VM Ubuntu 24.04, dùng đúng cloud-init mà Terraform sinh ra. Sau đó kiểm tra node, mạng pod, DNS và việc chuyển IP ảo.

CI không có máy chủ Proxmox nên **không** kiểm tra được bước clone template và nạp seed qua API của Proxmox.
