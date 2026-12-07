# High-Availability Kubernetes Lab on Incus

A 6-node High-Availability Kubernetes cluster running inside privileged Incus system containers, provisioned via `kubernetes-labctl.sh` and deployed with Kubespray, Calico CNI, `kube-vip`, and MetalLB.

## 1. Architecture & Network Allocation (`10.1.1.0/24` on `incusbr0`)

| Role / Component | Hostname | IP / CIDR | vCPU | RAM | Disk | Notes |
| :--- | :--- | :--- | :---: | :---: | :---: | :--- |
| **API Control-Plane VIP** | `k8s-vip` | `10.1.1.70` | — | — | — | Managed by `kube-vip` (ARP L2) |
| **Control Plane + etcd** | `k8s-cont1` | `10.1.1.71` | 2 | 3 GiB | 15 GiB | Stacked `etcd` member 1 |
| **Control Plane + etcd** | `k8s-cont2` | `10.1.1.72` | 2 | 3 GiB | 15 GiB | Stacked `etcd` member 2 |
| **Control Plane + etcd** | `k8s-cont3` | `10.1.1.73` | 2 | 3 GiB | 15 GiB | Stacked `etcd` member 3 |
| **Worker Node** | `k8s-worker1` | `10.1.1.81` | 2 | 3 GiB | 20 GiB | Monitoring & cluster addons |
| **Worker Node** | `k8s-worker2` | `10.1.1.82` | 2 | 3 GiB | 20 GiB | Stateful workloads (OpenBao, Postgres) |
| **Worker Node** | `k8s-worker3` | `10.1.1.83` | 2 | 3 GiB | 20 GiB | Application workloads |
| **Pod Network (Calico)** | — | `10.233.64.0/18` | — | — | — | VXLAN encapsulation |
| **Service Network** | — | `10.233.0.0/18` | — | — | — | `kube-proxy` (`iptables` mode) |
| **MetalLB LoadBalancer Pool** | — | `10.1.1.90–10.1.1.99` | — | — | — | Layer 2 ARP advertisement |

### Lab Directory Structure

```text
kubernetes/
├── kubernetes-labctl.sh      # Incus profile & container lifecycle manager
├── cluster/
│   ├── artifacts/            # Generated admin.conf kubeconfig
│   ├── credentials/          # Generated cluster PKI & tokens
│   ├── group_vars/           # Kubespray overrides (k8s-cluster.yml, addons.yml)
│   └── inventory.ini         # Ansible node inventory
├── kubespray/                # Upstream Kubespray playbooks
└── venv/                     # Python virtual environment for Ansible
```

## 2. Core Components

### 2.1 Host Kernel & Incus Profile (`kubernetes-labctl.sh`)
- **Purpose:** Configures the Linux host and Incus container profile (`kubernetes-lab`) so nested containers can run `kubelet`, `containerd`, and Calico CNI.
- **Key Configuration:**
  - Host loads Netfilter, IPVS, `overlay`, `br_netfilter`, and `vxlan` modules via `/etc/modules-load.d/k8s-incus.conf` and raises `fs.inotify.max_user_watches = 524288`.
  - Incus profile sets `security.nesting=true`, `security.privileged=true`, `limits.memory.swap=true`, `lxc.apparmor.profile=unconfined`, `lxc.mount.auto=proc:rw sys:rw`, and passes `/dev/net/tun`, `/dev/kmsg`, and `/usr/lib/modules/$(uname -r)` read-only.

### 2.2 Control-Plane HA (`kube-vip`) & Service Routing (`MetalLB`)
- **Purpose:** Provides a single resilient API endpoint (`10.1.1.70:6443`) across all three control-plane nodes and assigns LAN IPs (`10.1.1.90–99`) to `LoadBalancer` Services.
- **Key Configuration (`k8s-cluster.yml` & `addons.yml`):**
  - `kube_vip_enabled: true`, `kube_vip_arp_enabled: true`, `kube_vip_controlplane_enabled: true`, `kube_vip_services_enabled: false`.
  - `kube_proxy_strict_arp: true` (required for MetalLB L2 speaker ARP responses).
  - `kube_proxy_conntrack_max_per_core: 0` and `kube_proxy_conntrack_min: 0` (prevents `kube-proxy` from failing on read-only container `/proc/sys/net/netfilter/nf_conntrack_max`).

## 3. Deployment Workflow

```bash
# 1. Provision 3 control-plane + 3 worker containers on incusbr0
./kubernetes-labctl.sh up k8s 70 3 3 \
  --cont-ram 2GiB --cont-disk 15GiB \
  --worker-ram 2GiB --worker-disk 20GiB

# 2. Deploy Kubernetes via Kubespray
source venv/bin/activate
cd kubespray
ansible-playbook -i ../cluster/inventory.ini -b cluster.yml
cd ..

# 3. Configure host kubectl against the HA VIP
mkdir -p ~/.kube
cp cluster/artifacts/admin.conf ~/.kube/config
chmod 600 ~/.kube/config
kubectl config set-cluster cluster.local --server=[https://10.1.1.70:6443](https://10.1.1.70:6443)
```

## 4. Day-2 Operations

- **Control-Plane Failover Test:** Stop the control-plane container currently holding `10.1.1.70` (`incus stop k8s-cont2`), confirm `kubectl get nodes` continues responding after VIP ARP failover, then restart with `incus start k8s-cont2`.
- **Live Memory Scaling:** Resize container RAM limits without rebooting:
  ```bash
  incus config set k8s-worker1 limits.memory=3GiB
  ```
- **Cluster Teardown:** Run `./kubernetes-labctl.sh rm k8s` to delete all cluster containers and purge stale SSH `known_hosts` entries.

## 5. Troubleshooting Matrix

| Symptom | Root Cause | Resolution |
| :--- | :--- | :--- |
| `modprobe: ERROR: could not insert 'ip_vs_*': Function not implemented` | Containers share host `/proc/modules` and cannot load kernel modules directly. | Load modules on the host (`sudo modprobe -a ...`) and expose them in `linux.kernel_modules`. |
| `Initialize LXC: Cgroup controller is missing` | `limits.memory.swap.priority` is cgroup v1-only; modern distros use cgroup v2. | Unset `limits.memory.swap.priority` and keep only `limits.memory.swap=true`. |
| `kube-proxy` `CrashLoopBackOff`: `nf_conntrack_max: permission denied` | Containers cannot write global kernel conntrack sysctls. | Set `kube_proxy_conntrack_max_per_core: 0` and `kube_proxy_conntrack_min: 0` in `k8s-cluster.yml`. |
| `speaker` `CreateContainerConfigError`: `secret "memberlist" not found` | Secret creation skipped when running Kubespray with `--tags=metallb` standalone. | Create `secret/memberlist` in `metallb-system` using `openssl rand -base64 128`. |
