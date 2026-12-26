#!/usr/bin/env bash

set -euo pipefail



# --- Configuration ---

IMAGE_URL="https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2"

IMG_DIR="/var/lib/libvirt/images"

BASE_IMG="${IMG_DIR}/almalinux9-base.qcow2"

SNAP_NAME="clean-k8s"

SSH_KEY="/root/.ssh/k8s_lab_ed25519"

SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i ${SSH_KEY}"

K8S_MINOR="v1.31"



NODES=("k8s-cp" "k8s-w1" "k8s-w2")

IPS=("192.168.122.10" "192.168.122.11" "192.168.122.12")

CP_IP="192.168.122.10"



log() { echo -e "\n\033[1;34m[INFO]\033[0m $1"; }

err() { echo -e "\n\033[1;31m[ERROR]\033[0m $1" >&2; exit 1; }



[[ $EUID -eq 0 ]] || err "Please run this script as root."



install_host_deps() {

  log "Installing KVM/libvirt, cloud-utils, and kubectl on host..."

  dnf install -y qemu-kvm libvirt virt-install curl jq bash-completion

  systemctl enable --now libvirtd



  if ! command -v kubectl &>/dev/null; then

    K8S_VER=$(curl -fsSL https://dl.k8s.io/release/stable.txt)

    curl -fsSLO "https://dl.k8s.io/release/${K8S_VER}/bin/linux/amd64/kubectl"

    install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl

    rm -f kubectl

  fi



  if ! grep -q "alias k=kubectl" /root/.bashrc 2>/dev/null; then

    cat <<'EOF' >> /root/.bashrc

source <(kubectl completion bash)

alias k=kubectl

complete -o default -F __start_kubectl k

EOF

  fi



  if [[ ! -f "${SSH_KEY}" ]]; then

    ssh-keygen -t ed25519 -N "" -f "${SSH_KEY}" >/dev/null

  fi

}



download_base_image() {

  mkdir -p "${IMG_DIR}"

  if [[ -f "${BASE_IMG}" ]]; then

    log "Base image already exists at ${BASE_IMG}."

  else

    log "Downloading AlmaLinux 9 Cloud Image..."

    curl -fsSL -o "${BASE_IMG}" "${IMAGE_URL}"

  fi

}



create_vms() {

  local PUB_KEY

  PUB_KEY=$(cat "${SSH_KEY}.pub")



  for i in "${!NODES[@]}"; do

    local NODE="${NODES[$i]}"

    local IP="${IPS[$i]}"

    local DISK="${IMG_DIR}/${NODE}.qcow2"

    local SEED="${IMG_DIR}/${NODE}-seed.iso"



    if virsh dominfo "${NODE}" &>/dev/null; then

      log "VM ${NODE} already exists, skipping creation."

      continue

    fi



    log "Creating VM ${NODE} (${IP})..."

    qemu-img create -f qcow2 -b "${BASE_IMG}" -F qcow2 "${DISK}" 20G >/dev/null



    cat <<EOF > /tmp/meta-data-${NODE}

instance-id: ${NODE}

local-hostname: ${NODE}

EOF



    cat <<EOF > /tmp/user-data-${NODE}

#cloud-config

hostname: ${NODE}

fqdn: ${NODE}.lab.local

manage_etc_hosts: false

ssh_pwauth: true

disable_root: false

chpasswd:

  list: |

    root:redhat

  expire: false

ssh_authorized_keys:

  - ${PUB_KEY}

users:

  - name: root

    ssh_authorized_keys:

      - ${PUB_KEY}

write_files:

  - path: /etc/NetworkManager/system-connections/static.nmconnection

    permissions: '0600'

    content: |

      [connection]

      id=static

      type=ethernet

      interface-name=eth0

      autoconnect=true

      [ipv4]

      method=manual

      addresses=${IP}/24

      gateway=192.168.122.1

      dns=8.8.8.8;1.1.1.1;

  - path: /etc/hosts

    content: |

      127.0.0.1 localhost

      192.168.122.10 k8s-cp

      192.168.122.11 k8s-w1

      192.168.122.12 k8s-w2

runcmd:

  - nmcli con reload && nmcli con up static || true

EOF



    cp "/tmp/user-data-${NODE}" /tmp/user-data && cp "/tmp/meta-data-${NODE}" /tmp/meta-data && genisoimage -output "${SEED}" -volid cidata -joliet -rock /tmp/user-data /tmp/meta-data >/dev/null 2>&1 && rm -f /tmp/user-data /tmp/meta-data

    rm -f "/tmp/user-data-${NODE}" "/tmp/meta-data-${NODE}"



    virt-install --name "${NODE}" --memory 2048 --vcpus 2 --os-variant rhel9.0 --disk path="${DISK}",format=qcow2 --disk path="${SEED}",device=cdrom --network network=default,model=virtio --graphics none --noautoconsole --import >/dev/null

  done

}



wait_for_ssh() {

  for i in "${!NODES[@]}"; do

    local NODE="${NODES[$i]}"

    local IP="${IPS[$i]}"

    log "Waiting for SSH on ${NODE} (${IP})..."

    for attempt in $(seq 1 40); do

      if ssh ${SSH_OPTS} "root@${IP}" "true" &>/dev/null; then

        echo "  -> ${NODE} is reachable."

        break

      fi

      sleep 5

      [[ $attempt -eq 40 ]] && err "Timed out waiting for SSH on ${NODE} (${IP})."

    done

  done

}



bootstrap_k8s_nodes() {

  for i in "${!NODES[@]}"; do

    local NODE="${NODES[$i]}"

    local IP="${IPS[$i]}"

    log "Installing containerd, kubeadm, kubelet, and kubectl on ${NODE}..."

    ssh ${SSH_OPTS} "root@${IP}" bash -s <<EOF

set -euo pipefail

swapoff -a

sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab || true



setenforce 0 || true

sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config



cat <<'MOD' > /etc/modules-load.d/k8s.conf

overlay

br_netfilter

MOD

modprobe overlay

modprobe br_netfilter



cat <<'SYS' > /etc/sysctl.d/k8s.conf

net.bridge.bridge-nf-call-iptables  = 1

net.bridge.bridge-nf-call-ip6tables = 1

net.ipv4.ip_forward                 = 1

SYS

sysctl --system >/dev/null



# Add Docker CE repo for containerd.io

cat <<'REPO' > /etc/yum.repos.d/docker-ce.repo

[docker-ce-stable]

name=Docker CE Stable - \$basearch

baseurl=https://download.docker.com/linux/rhel/9/\$basearch/stable

enabled=1

gpgcheck=1

gpgkey=https://download.docker.com/linux/rhel/gpg

REPO



# Add Kubernetes repo

cat <<'KREPO' > /etc/yum.repos.d/kubernetes.repo

[kubernetes]

name=Kubernetes

baseurl=https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/rpm/

enabled=1

gpgcheck=1

gpgkey=https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/rpm/repodata/repomd.xml.key

KREPO



dnf install -y containerd.io conntrack-tools kubelet kubeadm kubectl --disableexcludes=kubernetes >/dev/null



mkdir -p /etc/containerd

containerd config default > /etc/containerd/config.toml

sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

systemctl enable --now containerd

systemctl enable --now kubelet

EOF

  done

}



init_cluster() {

  log "Initializing Kubernetes control-plane on k8s-cp (${CP_IP})..."

  ssh ${SSH_OPTS} "root@${CP_IP}" bash -s <<'EOF'

set -euo pipefail

kubeadm init --apiserver-advertise-address=192.168.122.10 --pod-network-cidr=192.168.0.0/16

mkdir -p /root/.kube

cp -f /etc/kubernetes/admin.conf /root/.kube/config

EOF



  log "Copying kubeconfig to host (/root/.kube/config)..."

  mkdir -p /root/.kube

  scp ${SSH_OPTS} "root@${CP_IP}:/etc/kubernetes/admin.conf" /root/.kube/config

  chmod 600 /root/.kube/config



  log "Installing Calico CNI..."

  kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.2/manifests/calico.yaml



  log "Generating join command and joining worker nodes..."

  local JOIN_CMD

  JOIN_CMD=$(ssh ${SSH_OPTS} "root@${CP_IP}" "kubeadm token create --print-join-command")



  for W_IP in "192.168.122.11" "192.168.122.12"; do

    log "Joining worker ${W_IP}..."

    ssh ${SSH_OPTS} "root@${W_IP}" "${JOIN_CMD}"

  done



  log "Waiting for all nodes to become Ready..."

  kubectl wait --for=condition=Ready nodes --all --timeout=180s

  kubectl get nodes -o wide

}



take_clean_snapshots() {

  log "Creating '${SNAP_NAME}' baseline snapshot on all 3 VMs..."

  for NODE in "${NODES[@]}"; do

    virsh snapshot-create-as "${NODE}" "${SNAP_NAME}" "Clean Kubernetes baseline" --atomic >/dev/null

  done

  log "Snapshots created! Run './k8s-vm-lab.sh reset' anytime to restore."

}



reset_cluster() {

  log "Reverting all 3 VMs to '${SNAP_NAME}' snapshot..."

  for NODE in "${NODES[@]}"; do

    virsh snapshot-revert "${NODE}" "${SNAP_NAME}" --running >/dev/null

  done

  sleep 5

  kubectl get nodes -o wide

  log "Cluster reset complete!"

}



destroy_cluster() {

  log "Destroying all 3 VMs, snapshots, and disk images..."

  for NODE in "${NODES[@]}"; do

    if virsh dominfo "${NODE}" &>/dev/null; then

      for SNAP in $(virsh snapshot-list --name "${NODE}" 2>/dev/null); do

        virsh snapshot-delete "${NODE}" "${SNAP}" >/dev/null 2>&1 || true

      done

      virsh destroy "${NODE}" >/dev/null 2>&1 || true

      virsh undefine "${NODE}" --remove-all-storage >/dev/null 2>&1 || true

    fi

    rm -f "${IMG_DIR}/${NODE}.qcow2" "${IMG_DIR}/${NODE}-seed.iso"

  done

  log "All lab VMs deleted. (Base image kept at ${BASE_IMG} for fast reinstalls.)"

}



case "${1:-}" in

  install)

    install_host_deps

    download_base_image

    create_vms

    wait_for_ssh

    bootstrap_k8s_nodes

    init_cluster

    take_clean_snapshots

    log "Done! Run 'source /root/.bashrc' to enable 'k' alias and completion."

    ;;

  reset)

    reset_cluster

    ;;

  destroy)

    destroy_cluster

    ;;

  *)

    echo "Usage: $0 {install|reset|destroy}"

    exit 1

    ;;

esac
