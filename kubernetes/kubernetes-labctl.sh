#!/usr/bin/env bash
set -euo pipefail

MGMT_NET="incusbr0"
IMAGE="images:ubuntu/26.04/cloud"
PROFILE="kubernetes-lab"

usage() {
  cat << EOF
Usage:
  $0 up <NAME_PREFIX> <START_OCTET> [cont_COUNT] [WORKER_COUNT] [OPTIONS]
  $0 stop <NAME_PREFIX>
  $0 stop --all
  $0 start <NAME_PREFIX>
  $0 start --all
  $0 rm <NAME_PREFIX>
  $0 rm --all
  $0 ls

Arguments (for 'up'):
  NAME_PREFIX   Node prefix -> <PREFIX>-cont1..N, <PREFIX>-worker1..N
  START_OCTET   Last IPv4 octet for HA API VIP (10.1.1.<OCTET>);
                cont nodes use +1..+cont_COUNT, workers use +11..+10+WORKER_COUNT
  cont_COUNT    Odd number of control-plane nodes (default: 3)
  WORKER_COUNT  Number of worker nodes (default: 3)

Options (for 'up'):
  --cont-ram <SIZE>       Control-plane RAM limit (default: 1536MiB)
  --cont-disk <SIZE>      Control-plane root disk size (default: 15GiB)
  --cont-cpu <COUNT>      Control-plane vcpu limit (default: 2)
  --worker-ram <SIZE>     Worker RAM limit (default: 1536MiB)
  --worker-disk <SIZE>    Worker root disk size (default: 15GiB)
  --worker-cpu <COUNT>    Worker vcpu limit (default: 2)

Examples:
  $0 up k8s 70 3 3 --cont-ram 2GiB --cont-disk 20GiB --worker-ram 2GiB --worker-disk 25GiB
  $0 stop k8s
  $0 stop --all
EOF
  exit 1
}

cleanup_container() {
  local CT="$1"
  local IP
  IP=$(incus list "^${CT}$" --format csv -c 4 | cut -d' ' -f1 | cut -d'/' -f1 || true)
  echo "Removing container: ${CT}..."
  incus rm "$CT" --force >/dev/null 2>&1 || true
  [[ -n "$IP" ]] && ssh-keygen -R "$IP" >/dev/null 2>&1 || true
}

cmd_ls() {
  incus list type=container
}

cmd_stop() {
  [[ $# -eq 1 ]] || usage
  local TARGET="$1" FOUND=0

  for CT in $(incus list type=container --format csv -c n); do
    if [[ "$TARGET" == "--all" || "$TARGET" == "-a" ]]; then
      if incus config show "$CT" 2>/dev/null | grep -q -- "- ${PROFILE}$"; then
        echo "Stopping container: ${CT}..."
        incus stop "$CT" --force >/dev/null 2>&1 || true
        FOUND=1
      fi
    elif [[ "$CT" =~ ^${TARGET}-(cont|worker)[0-9]+$ ]]; then
      echo "Stopping container: ${CT}..."
      incus stop "$CT" --force >/dev/null 2>&1 || true
      FOUND=1
    fi
  done

  (( FOUND == 0 )) && echo "No matching containers found." || echo "Stop complete."
}

cmd_start() {
  [[ $# -eq 1 ]] || usage
  local TARGET="$1" FOUND=0

  for CT in $(incus list type=container --format csv -c n); do
    if [[ "$TARGET" == "--all" || "$TARGET" == "-a" ]]; then
      if incus config show "$CT" 2>/dev/null | grep -q -- "- ${PROFILE}$"; then
        echo "Starting container: ${CT}..."
        incus start "$CT" >/dev/null 2>&1 || true
        FOUND=1
      fi
    elif [[ "$CT" =~ ^${TARGET}-(cont|worker)[0-9]+$ ]]; then
      echo "Starting container: ${CT}..."
      incus start "$CT" >/dev/null 2>&1 || true
      FOUND=1
    fi
  done

  (( FOUND == 0 )) && echo "No matching containers found." || echo "Start complete."
}

cmd_rm() {
  [[ $# -eq 1 ]] || usage
  local TARGET="$1" FOUND=0

  for CT in $(incus list type=container --format csv -c n); do
    if [[ "$TARGET" == "--all" || "$TARGET" == "-a" ]]; then
      incus config show "$CT" 2>/dev/null | grep -q -- "- ${PROFILE}$" && { cleanup_container "$CT"; FOUND=1; }
    elif [[ "$CT" =~ ^${TARGET}-(cont|worker)[0-9]+$ ]]; then
      cleanup_container "$CT"; FOUND=1
    fi
  done

  (( FOUND == 0 )) && echo "No matching containers found." || echo "Cleanup complete."
}

cmd_up() {
  local POSITIONAL=()
  local cont_cpu=2 cont_RAM="1536MiB" cont_DISK="15GiB"
  local WORKER_cpu=2 WORKER_RAM="1536MiB" WORKER_DISK="15GiB"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cont-ram)        [[ $# -ge 2 ]] || usage; cont_RAM="$2"; shift 2 ;;
      --cont-ram=*)      cont_RAM="${1#*=}"; shift ;;
      --cont-disk)       [[ $# -ge 2 ]] || usage; cont_DISK="$2"; shift 2 ;;
      --cont-disk=*)     cont_DISK="${1#*=}"; shift ;;
      --cont-cpu)        [[ $# -ge 2 ]] || usage; cont_cpu="$2"; shift 2 ;;
      --cont-cpu=*)      cont_cpu="${1#*=}"; shift ;;
      --worker-ram)      [[ $# -ge 2 ]] || usage; WORKER_RAM="$2"; shift 2 ;;
      --worker-ram=*)    WORKER_RAM="${1#*=}"; shift ;;
      --worker-disk)     [[ $# -ge 2 ]] || usage; WORKER_DISK="$2"; shift 2 ;;
      --worker-disk=*)   WORKER_DISK="${1#*=}"; shift ;;
      --worker-cpu)      [[ $# -ge 2 ]] || usage; WORKER_cpu="$2"; shift 2 ;;
      --worker-cpu=*)    WORKER_cpu="${1#*=}"; shift ;;
      -h|--help)         usage ;;
      -*)                echo "Error: Unknown option '$1'"; usage ;;
      *)                 POSITIONAL+=("$1"); shift ;;
    esac
  done

  set -- "${POSITIONAL[@]}"
  [[ $# -ge 2 && $# -le 4 ]] || usage

  local PREFIX="$1"
  local START_OCTET="$2"
  local cont_COUNT="${3:-3}"
  local WORKER_COUNT="${4:-3}"

  (( START_OCTET >= 2 && START_OCTET <= 240 )) || { echo "Error: START_OCTET must be 2..240"; exit 1; }
  (( cont_COUNT >= 1 && cont_COUNT % 2 == 1 ))    || { echo "Error: cont_COUNT must be an odd integer"; exit 1; }
  (( START_OCTET + 10 + WORKER_COUNT <= 254 )) || { echo "Error: IP octet exceeds 254"; exit 1; }

  local VIP_IP="10.1.1.${START_OCTET}"
  local NODES=()

  for i in $(seq 1 "$cont_COUNT"); do
    NODES+=("${PREFIX}-cont${i}:$((START_OCTET + i)):${cont_cpu}:${cont_RAM}:${cont_DISK}")
  done
  for i in $(seq 1 "$WORKER_COUNT"); do
    NODES+=("${PREFIX}-worker${i}:$((START_OCTET + 10 + i)):${WORKER_cpu}:${WORKER_RAM}:${WORKER_DISK}")
  done

  for entry in "${NODES[@]}"; do
    IFS=: read -r NAME OCTET _ <<< "$entry"
    incus info "$NAME" >/dev/null 2>&1 && { echo "Error: '$NAME' exists"; exit 1; }
    incus list --format csv -c 4 | grep -q "10\.1\.1\.${OCTET}/" && { echo "Error: 10.1.1.${OCTET} in use"; exit 1; }
  done

  # Configure Incus profile with required kernel modules and /dev/kmsg for kubelet
  local VALID_MODS=()
  for m in br_netfilter dummy geneve gre ip6table_filter ip6table_mangle ip6table_nat ip6table_raw ip6_tables ipip iptable_filter iptable_mangle iptable_nat iptable_raw ip_tables ip_vs ip_vs_dh ip_vs_fo ip_vs_lblc ip_vs_lblcr ip_vs_lc ip_vs_nq ip_vs_ovf ip_vs_rr ip_vs_sed ip_vs_sh ip_vs_wlc ip_vs_wrr nf_conntrack nf_conntrack_netlink nf_tables nft_compat overlay vxlan wireguard xt_addrtype xt_comment xt_conntrack xt_mark xt_MASQUERADE xt_multiport xt_nat xt_owner xt_physdev xt_set xt_statistic xt_tcpudp; do
    modprobe --dry-run "$m" >/dev/null 2>&1 && VALID_MODS+=("$m")
  done

  # Mount /usr/lib/modules directly (avoids Ubuntu merged-/usr /lib symlink failure) if host dir exists
  local KERNEL_REL MOD_DEVICE=""
  KERNEL_REL="$(uname -r)"
  if [[ -d "/usr/lib/modules/${KERNEL_REL}" ]]; then
    MOD_DEVICE=$(cat << EOF
  kernel-modules:
    type: disk
    source: /usr/lib/modules/${KERNEL_REL}
    path: /usr/lib/modules/${KERNEL_REL}
    readonly: "true"
EOF
)
  fi

  incus profile show "$PROFILE" >/dev/null 2>&1 || incus profile create "$PROFILE"
  cat << EOF | incus profile edit "$PROFILE"
description: Kubernetes Lab Container Profile
config:
  security.nesting: "true"
  security.privileged: "true"
  linux.kernel_modules: "$(IFS=,; echo "${VALID_MODS[*]}")"
  raw.lxc: |
    lxc.apparmor.profile = unconfined
    lxc.mount.auto = proc:rw sys:rw
devices:
  eth0:
    name: ens3
    network: ${MGMT_NET}
    type: nic
  tun:
    type: unix-char
    source: /dev/net/tun
    path: /dev/net/tun
  kmsg:
    type: unix-char
    source: /dev/kmsg
    path: /dev/kmsg
${MOD_DEVICE}
  root:
    path: /
    pool: default
    size: 15GiB
    type: disk
EOF

  local HOST_PUBKEY HOSTS_BLOCK="127.0.0.1 localhost\n${VIP_IP} ${PREFIX}-vip\n"
  HOST_PUBKEY=$(cat ~/.ssh/id_*.pub 2>/dev/null | head -n1 || true)

  for entry in "${NODES[@]}"; do
    IFS=: read -r NAME IP_LAST cpu MEM DISK <<< "$entry"
    HOSTS_BLOCK+="10.1.1.${IP_LAST} ${NAME}\n"

    echo "Launching ${NAME} (10.1.1.${IP_LAST} | cpu=${cpu}, RAM=${MEM}, Disk=${DISK})..."
    incus launch "$IMAGE" "$NAME" -p "$PROFILE" \
      -c limits.cpu="$cpu" \
      -c limits.memory="$MEM" \
      -d root,size="$DISK" \
      -c cloud-init.user-data="$(cat <<EOF
#cloud-config
hostname: ${NAME}
fqdn: ${NAME}
manage_etc_hosts: false
users:
  - default
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${HOST_PUBKEY}
packages:
  - openssh-server
  - python3
write_files:
  - path: /etc/sysctl.d/99-ping.conf
    content: |
      net.ipv4.ping_group_range = 0 2147483647
runcmd:
  - [ systemctl, enable, --now, ssh ]
  - [ sysctl, -p, /etc/sysctl.d/99-ping.conf ]
  - [ setcap, "cap_net_raw+ep", /usr/bin/ping ]
EOF
)" \
      -c cloud-init.network-config="$(cat <<EOF
network:
  version: 2
  ethernets:
    ens3:
      dhcp4: false
      addresses: [10.1.1.${IP_LAST}/24]
      routes: [{to: default, via: 10.1.1.1}]
      nameservers: {addresses: [1.1.1.1, 8.8.8.8]}
EOF
)"
  done

  for entry in "${NODES[@]}"; do
    NAME="${entry%%:*}"
    echo "Waiting for cloud-init on ${NAME}..."
    incus exec "$NAME" -- cloud-init status --wait >/dev/null
    printf "%b" "$HOSTS_BLOCK" | incus exec "$NAME" -- tee /etc/hosts >/dev/null
  done

  echo "Done. HA VIP reserved: ${VIP_IP}"
}

[[ $# -eq 0 ]] && usage
case "$1" in
  up) shift; cmd_up "$@" ;;
  stop|halt) shift; cmd_stop "$@" ;;
  start) shift; cmd_start "$@" ;;
  rm|delete|clean) shift; cmd_rm "$@" ;;
  ls|list|status) cmd_ls ;;
  *) cmd_up "$@" ;;
esac