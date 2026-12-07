# Declarative K3s Cluster on OpenStack via Terraform

Automated provisioning of a multi-node K3s Kubernetes cluster on OpenStack (Kolla-Ansible) using the Terraform OpenStack provider and `cloud-init` user-data bootstrapping.

## 1. Architecture & Topology

- **Provisioning Engine:** Terraform (`terraform-provider-openstack/openstack ~> 3.0`) authenticates directly via sourced OpenStack environment variables (`OS_AUTH_URL`, `OS_USERNAME`, `OS_PASSWORD`, `OS_PROJECT_NAME`).
- **Compute Footprint:** 1 control-plane VM (`k8s-control-1`) + `count` worker VMs (`k8s-worker-1..N`) using a lightweight `m1.k3s` flavor (`1 vCPU`, `1024 MiB RAM`, `10 GiB Disk`) on Ubuntu 24.04 (`ubuntu-noble`).
- **Bootstrap Flow:** `cloud-init` installs K3s server on `k8s-control-1` first; worker VMs poll `https://<CONTROL_IP>:6443/ping` via `user_data` until the API server is reachable before joining with `K3S_TOKEN`.

### Directory Layout

```text
k8s-terraform/
├── main.tf         # Security group, control-plane VM, worker VMs (count), and IP outputs
└── kubeconfig.tf   # Optional SSH retrieval and local ~/.kube/config setup
```

## 2. Core Components

### 2.1 OpenStack Flavor & Nested Lab Networking
- **Purpose:** Fits a 3-node Kubernetes cluster on resource-constrained OpenStack compute nodes and routes external provider traffic (`10.2.2.0/24`).
- **Key Configuration:**
  - Flavor `m1.k3s`: `1 vCPU`, `1024 MiB RAM`, `10 GiB` ephemeral root disk.
  - Nested Incus provider bridge (`10.2.2.1/24` with NAT enabled, Incus DHCP disabled so Neutron DHCP assigns VM IPs) and a persistent systemd unit (`br-ex-route.service`) binding `10.2.2.254/24` to `br-ex`.

### 2.2 Security Group (`openstack_networking_secgroup_v2.k8s_sg`)
- **Purpose:** Permits inter-node control plane (`6443/tcp`), kubelet (`10250/tcp`), Flannel VXLAN (`8472/udp`), and NodePort (`30000-32767/tcp`) traffic across cluster nodes.
- **Key Configuration:** Ingress rules for IPv4 TCP (`1-65535`), UDP (`1-65535`), and ICMP from `0.0.0.0/0` scoped to lab networks.

### 2.3 Automated Bootstrap (`user_data` + `depends_on`)
- **Purpose:** Eliminates manual SSH configuration after VM creation.
- **How it works:**
  - `openstack_compute_instance_v2.control` runs `get.k3s.io` with `server --write-kubeconfig-mode=644 --tls-san=$(hostname -I | awk '{print $1}')`.
  - `openstack_compute_instance_v2.worker` uses `depends_on = [openstack_compute_instance_v2.control]` and loops on `curl -kfsS https://<control_ip>:6443/ping` before executing the agent installer.

## 3. Deployment Workflow

```bash
# 1. Load OpenStack credentials and create the lightweight flavor
source ~/kolla-venv/bin/activate
source /etc/kolla/admin-openrc.sh
openstack flavor create --id auto --ram 1024 --disk 10 --vcpus 1 --public m1.k3s

# 2. Initialize and apply Terraform
cd ~/k8s-terraform
terraform init
terraform apply -auto-approve

# 3. Fetch kubeconfig from the control-plane VM and rewrite 127.0.0.1
CONTROL_IP=$(terraform output -raw control_ip)
mkdir -p ~/.kube
ssh -o StrictHostKeyChecking=no ubuntu@"$CONTROL_IP" "sudo cat /etc/rancher/k3s/k3s.yaml" \
  | sed "s/127.0.0.1/${CONTROL_IP}/g" > ~/.kube/config

kubectl get nodes -o wide
```

## 4. Day-2 Operations

- **Scale worker nodes:** Change `count = 2` to `count = 3` in `main.tf` and run `terraform apply -auto-approve`.
- **Inspect assigned VM IPs:** Run `terraform output`.
- **Tear down entire environment:** Run `terraform destroy -auto-approve` to delete all VMs and security groups cleanly.

## 5. Troubleshooting Matrix

| Symptom | Root Cause | Resolution |
| :--- | :--- | :--- |
| Worker VM fails to join if booted faster than control plane | K3s API on port `6443` is not yet listening when worker `user_data` runs. | Include an `until curl -kfsS https://<CONTROL_IP>:6443/ping` wait loop before `get.k3s.io`. |
| `kubectl` fails with `x509: certificate is valid for 127.0.0.1, not <CONTROL_IP>` | K3s server TLS certificate lacked the VM's Neutron floating/provider IP. | Pass `--tls-san=$(hostname -I \| awk '{print $1}')` in `INSTALL_K3S_EXEC`. |
| Controller loses connectivity to VM `10.2.2.x` IPs after host reboot | Open vSwitch bridge `br-ex` loses its manual IP assignment on restart. | Persist `ip addr replace 10.2.2.254/24 dev br-ex` via a systemd oneshot service. |
