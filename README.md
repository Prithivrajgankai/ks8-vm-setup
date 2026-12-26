
# Kubernetes Practice Lab (KVM / libvirt)



Automated Bash script (`ks8-vm-lab.sh`) to provision a **3-node Kubernetes cluster** on **RHEL 9 / RHEL 10** using KVM/libvirt VMs, AlmaLinux 9 cloud images, `kubeadm`, and Calico CNI.



Built for rapid reinstalls after server wipes and **instant resets** via libvirt snapshots so you can practice Kubernetes concepts repeatedly from a clean baseline.



---



## Cluster Architecture



| Node | Role | IP Address | vCPU | RAM | Disk |

| :--- | :--- | :--- | :--- | :--- | :--- |

| `k8s-cp` | Control Plane | `192.168.122.10` | 2 | 2 GB | 20 GB |

| `k8s-w1` | Worker | `192.168.122.11` | 2 | 2 GB | 20 GB |

| `k8s-w2` | Worker | `192.168.122.12` | 2 | 2 GB | 20 GB |



* **Base OS (Host):** RHEL 9 / RHEL 10 (`qemu-kvm`, `libvirt`, `virt-install`, `genisoimage`)

* **Guest OS (VMs):** AlmaLinux 9 GenericCloud (no Red Hat subscription required inside VMs)

* **Container Runtime:** `containerd` (with `SystemdCgroup = true`)

* **Kubernetes Version:** `v1.31` (installed via `pkgs.k8s.io`)

* **CNI:** Calico `v3.28.2`

* **Snapshot Name:** `clean-k8s`



---



## Prerequisites



1. **Host Hardware:** Minimum 6 vCPU, 8 GB RAM, 60 GB free disk space (for 3 VMs + base image).

2. **Virtualization:** KVM enabled on the host (`libvirtd` running, `default` NAT network active).

3. **Host Packages:** `qemu-kvm`, `libvirt`, `virt-install`, `genisoimage` (or `mkisofs`), `curl`, `jq`, `bash-completion`.

4. **System Clock:** Ensure NTP / system date is accurate before running (required for SSL downloads):

   ```bash

   date

   timedatectl set-ntp true && systemctl restart chronyd
