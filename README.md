# Infrastructure & Platform Engineering Notes

Operational runbooks, architecture references, and troubleshooting logs across storage, cloud provisioning, and Kubernetes infrastructure.

## Domains & Runbooks

| Domain | Runbook | Stack / Scope |
| :--- | :--- | :--- |
| **Ceph** | [`ceph/maintenance-and-flags.md`](ceph/maintenance-and-flags.md) | `cephadm`, CRUSH `primary-affinity`, host maintenance mode, and OSD cluster flags |
| **OpenStack** | [`openstack/terraform-k3s-cluster.md`](openstack/terraform-k3s-cluster.md) | Kolla-Ansible OpenStack, Terraform OpenStack provider, security groups, and `cloud-init` K3s |
| **Kubernetes** | [`kubernetes/ha-incus-kubespray.md`](kubernetes/ha-incus-kubespray.md) | 6-node Incus cluster, Kubespray, Calico CNI, `kube-vip` HA VIP, MetalLB, and `etcd` recovery |
| **Kubernetes** | [`kubernetes/gitops-secrets-monitoring.md`](kubernetes/gitops-secrets-monitoring.md) | ArgoCD GitOps, OpenBao (Raft) + External Secrets Operator, VictoriaMetrics, and Discord alerts |

## Repository Conventions

- **Domain-first layout:** Notes are grouped by technology folder (`ceph/`, `openstack/`, `kubernetes/`) rather than chronological dates so future labs slot in cleanly.
- **Component-first structure:** Each document covers architecture, core component responsibilities, deployment workflows, day-2 operations, and a symptom-to-resolution troubleshooting matrix.