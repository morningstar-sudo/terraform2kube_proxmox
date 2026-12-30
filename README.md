# Cụm Kubernetes trên Proxmox

[![CI](https://github.com/morningstar-sudo/terraform2kube_proxmox/actions/workflows/ci.yml/badge.svg)](https://github.com/morningstar-sudo/terraform2kube_proxmox/actions/workflows/ci.yml)

- **`terraform/`** clone template Ubuntu 24.04 thành 3 control plane và 5 worker (chỉnh được). Mỗi VM tự cài containerd, kubeadm và tham gia cụm ở lần khởi động đầu tiên. Mạng pod dùng Calico.
- **`ansible/`** kiểm tra trạng thái các node. Node nào hỏng thì dựng lại đúng node đó.

API server dùng một IP ảo (`control_plane_vip`) do `keepalived` quản lý. Khi một control plane chết, IP này tự chuyển sang node khác. Với 3 control plane, cụm chịu được mất 1.

Mọi VM nằm trên cùng một máy Proxmox (`proxmox_node`), nên máy đó hỏng thì cả cụm dừng.

## Cần có trước

1. **Template Ubuntu 24.04** trên Proxmox:
   - Đã cài `qemu-guest-agent`.
   - Đã chạy `cloud-init clean --logs --machine-id` và chưa khởi động lại sau đó.
   - Đã gỡ ISO cài đặt, không có ổ cloud-init của Proxmox, và cổng `ide0` trống.
   - Dùng layout `direct` (không LVM), để đĩa tự giãn theo `disk_gb`.
2. **API token** của Proxmox: xem [hướng dẫn của provider](https://registry.terraform.io/providers/bpg/proxmox/latest/docs#api-token-authentication).
3. **Storage** ở `iso_storage` cho phép loại nội dung "ISO image".
4. **Trên máy chạy lệnh (WSL hoặc Linux):** Terraform 1.9 trở lên, Ansible (`sudo apt install ansible-core`) và một SSH key (`ssh-keygen -t ed25519`).
5. Các IP trong `terraform.tfvars`, kể cả IP ảo, còn trống và VM ra được Internet.
6. **Tài nguyên** cho cấu hình mặc định: 16 vCPU, 32 GB RAM, 240 GB đĩa.

## Dựng cụm

**Chỉ cần chỉnh một file: `terraform/terraform.tfvars`.**

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # rồi chỉnh terraform.tfvars
terraform init
terraform apply
```

`apply` chỉ kết thúc khi mọi node đã `Ready`. Sau đó chạy các lệnh nó in ra:

```bash
terraform output -raw check_cluster    # lệnh xem trạng thái node
terraform output -raw get_kubeconfig   # lệnh lấy kubeconfig về máy
```

## Theo dõi và tự dựng lại node

Chạy ở thư mục gốc của repo:

```bash
ansible-playbook ansible/heal.yml -e heal=false   # chỉ kiểm tra
ansible-playbook ansible/heal.yml                 # kiểm tra và dựng lại node hỏng
```

Node được coi là hỏng khi `NotReady` từ 5 phút trở lên (`-e not_ready_minutes=...`) hoặc không còn trong cụm. **Dựng lại nghĩa là xóa VM và tạo VM mới, nên dữ liệu nằm trên đĩa của node đó sẽ mất.**

Playbook không tự sửa mà báo lỗi khi:

- Có từ 2 node trở lên cùng gặp vấn đề. Thường là do mạng, storage hoặc máy Proxmox.
- Không control plane nào trả lời.
- Một control plane hỏng nhưng còn dưới 2 control plane khỏe.
- Plan của Terraform đụng tới thứ khác ngoài node đó.

**Trước khi tự tắt một node để bảo trì, hãy tạm dừng lịch chạy**, nếu không node đó sẽ bị dựng lại.

Để chạy mỗi 5 phút, thêm vào `crontab -e`, sửa lại đường dẫn:

```
*/5 * * * * cd /duong/dan/repo && flock -n /tmp/heal.lock ansible-playbook ansible/heal.yml >> $HOME/heal.log 2>&1
```

Máy chạy lịch phải luôn bật, nằm ngoài cụm, có Terraform state và SSH key. WSL tự tắt khi không dùng nên không hợp để chạy lịch lâu dài.

## Khi dựng cụm bị lỗi

Xem log trong VM: `sudo less /var/log/cloud-init-output.log`

Nếu lỗi ngay lần dựng đầu tiên, cách nhanh nhất là `terraform destroy` rồi `terraform apply`. Nếu cụm đang chạy và chỉ một node lỗi, dùng `heal.yml` ở trên.

## Thay đổi cụm

Chạy trong `terraform/`:

- **Thêm worker:** thêm IP vào cuối `worker_ips` rồi `terraform apply`.
- **Bớt worker:** chạy `kubectl drain` và `kubectl delete node` cho worker cuối, bỏ IP cuối danh sách rồi `terraform apply`.
- **Thêm control plane** (3 lên 5): chạy lệnh dưới đây trên một control plane, thêm 2 IP vào cuối `control_plane_ips` rồi `terraform apply` trong vòng 2 giờ.
  ```bash
  sudo bash -c '. /etc/k8s-bootstrap.env; kubeadm init phase upload-certs --upload-certs --certificate-key $CERT_KEY'
  ```
- **Đổi IP, IP ảo, user, SSH key hoặc phiên bản:** phải `terraform destroy` rồi `terraform apply`. Cụm cũ mất hết dữ liệu.

## Bảo mật

Cấu hình này dành cho lab trong mạng riêng. Join token không hết hạn. Token và khóa chứng chỉ nằm trong `terraform.tfstate` và trong từng VM. Worker không xác minh CA khi join. Ansible không kiểm tra host key, vì node dựng lại có key mới.

## Kiểm tra tự động

GitHub Actions chạy mỗi khi push:

- **Kiểm tra nhanh:** `terraform fmt`, `validate`, `terraform test`, `shellcheck`, `ansible-lint` và các tình huống `heal.yml` được phép hoặc không được phép dựng lại node.
- **Dựng cụm thật:** 3 control plane và 1 worker trong VM Ubuntu 24.04, dùng đúng cloud-init mà Terraform sinh ra. Sau đó kiểm tra mạng pod, DNS, chuyển IP ảo, rồi rút điện một worker và cp-1 để `heal.yml` dựng lại.

CI không có máy chủ Proxmox nên **không** kiểm tra được bước clone template và nạp seed qua API của Proxmox.
