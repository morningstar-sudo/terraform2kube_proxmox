# Cụm Kubernetes trên Proxmox bằng Terraform

Ngày: 2026-12-30. Trạng thái: đã duyệt.

## Mục đích

Chạy `terraform apply` là có một cụm Kubernetes thuần (kubeadm) trên Proxmox. Mọi thứ trong VM tự cài khi khởi động lần đầu.

Giả định: đây là cụm lab để học (suy ra từ tên thư mục `learn`).

**Không gồm:** ingress, storage, monitoring, nâng cấp cụm.

## Các cách đã cân nhắc

| Quyết định | Đã chọn | Đã loại |
|---|---|---|
| Cài k8s | Terraform + cloud-init tự cài (người dùng chọn) | Script bash qua SSH; Ansible |
| Tạo VM Ubuntu | ISO autoinstall → 1 template → clone (người dùng chọn) | Mỗi node một ISO: sửa gì cũng phải tạo và upload lại |
| Hệ điều hành | Ubuntu 24.04 (người dùng chọn) | |
| Control plane | 3 node HA (người dùng chọn), IP ảo bằng `keepalived` | kube-vip: vướng quyền `admin.conf` khi `kubeadm init` |
| Nạp cloud-init | `proxmox_cloudinit_bootstrap`: qua API, chờ cloud-init xong và báo lỗi | Snippet: cần SSH vào Proxmox, không chờ kết quả |

## Luồng chạy

**Làm một lần: tạo template**
1. Tạo ISO 24.04 bằng autoinstall generator (người dùng tự làm, ngoài phạm vi code).
2. Tạo VM, boot ISO. VM cài xong tự tắt.
3. Gỡ ISO khỏi ổ CD và chuyển VM thành template. Không bật VM trước bước này, vì cloud-init sẽ chạy mất lần đầu.

**Mỗi lần dựng cụm: `terraform apply`**
1. Clone template thành 3 control plane và 5 worker, chưa bật máy.
2. Nạp seed cloud-init riêng cho từng node rồi bật máy.
3. Mọi node: tắt swap, bật `overlay`, `br_netfilter` và `ip_forward`, cài containerd (cgroup systemd) cùng kubeadm, kubelet, kubectl.
4. cp-1: giữ IP ảo, `kubeadm init`, cài Calico. Nếu IP ảo đã có API server thì join thay vì init.
5. cp-2, cp-3: lần lượt join, mỗi node chờ node đứng trước.
6. Worker: khởi động sau khi mọi control plane xong, rồi `kubeadm join` qua IP ảo.
7. Terraform in ra lệnh `scp` để lấy kubeconfig.

## Cấu trúc file

```
terraform\/                    main.tf (gồm cloud-init), variables.tf, outputs.tf, tests\/
  terraform.tfvars            file duy nhất cần chỉnh, không commit
  scripts\/bootstrap.sh        cài k8s trong VM, rẽ nhánh theo vai trò
ansible\/heal.yml              kiểm tra node, dựng lại đúng node hỏng
ansible\/rebuild-node.yml      các bước dựng lại một node
.github\/                      CI: kiểm tra nhanh, dựng cụm thật bằng QEMU
```

## Tự dựng lại node

Chỉ dựng lại khi đúng một node hỏng từ 5 phút trở lên và phần còn lại của cụm khỏe. Terraform lập plan trước; plan chỉ được đụng tới node đó. Với control plane: gỡ thành viên etcd cũ và đưa lại chứng chỉ trước khi tạo VM mới.

## Cấu hình mặc định

| Mục | Giá trị |
|---|---|
| Node | 3 control plane và 5 worker, mỗi máy 2 vCPU, 4 GB RAM, đĩa 30 GB |
| Mạng | IP tĩnh khai báo trong `terraform.tfvars`, bridge `vmbr0` |
| Kubernetes | 1.37, repo `pkgs.k8s.io`, giữ phiên bản bằng `apt-mark hold` |
| Calico | v3.33.1 |
| Pod CIDR | `10.244.0.0/16`, tránh trùng LAN `192.168.x.x` |
| containerd | gói của Ubuntu 24.04 (2.2) |
| Provider | `bpg/proxmox` 0.127 |

## Ràng buộc

- Template dùng layout `direct`, không dùng LVM, để đĩa tự giãn khi clone lớn hơn template.
- Template phải có `qemu-guest-agent`, và đã xóa cấu hình cloud-init, netplan của trình cài đặt cùng machine-id.
- Storage nhận seed phải cho phép loại nội dung `iso`.
- VM cần ra được Internet.
- Đổi cấu hình cloud-init sau khi dựng thì phải thay VM. Cách thay control plane nằm trong README.
- Mọi VM nằm trên một máy Proxmox, nên HA không bảo vệ khi máy đó hỏng.

## Quyết định của người viết, cần xem lại

- **Kubernetes 1.37 thay vì 1.38:** Calico 3.33 chỉ công bố test với 1.35 đến 1.37.
- **Join token không hết hạn:** để sau này tăng số worker chỉ cần `terraform apply`.
- **Worker join không xác minh CA:** tránh phải lưu private key của CA trong state.
- Token nằm trong Terraform state và trong từng VM. Hai điểm trên chấp nhận được với lab trong mạng riêng, không dùng cho production.

## Kiểm tra

- GitHub Actions: kiểm tra tĩnh, test quyết định của `heal.yml`, và dựng cụm thật bằng QEMU rồi phá node.
- Người dùng chạy trên Proxmox thật: cài ISO, `terraform apply`, rồi `kubectl get nodes` phải thấy mọi node `Ready`.
