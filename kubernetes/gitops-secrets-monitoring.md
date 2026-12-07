# GitOps Delivery, Secret Management & Observability

Declarative application delivery, dynamic secret injection, and lightweight cluster observability built on **ArgoCD**, **OpenBao**, **External Secrets Operator (ESO)**, **VictoriaMetrics**, and **Grafana**.

## 1. Architecture & Data Flow

- **GitOps Control Loop (`sleica-gitops`):** ArgoCD watches the `main` branch (`prune: true`, `selfHeal: true`) and reconciles infrastructure, addons, and workloads automatically.
- **Zero-Secret Git Repository:** Raw credentials never touch Git. OpenBao stores secrets in KV v2 on persistent Raft storage, and ESO syncs them into native Kubernetes `Secret` objects via `ExternalSecret` manifests.
- **Metrics & Alerting Pipeline:** `vmagent` scrapes kubelet, cAdvisor, pods, and `kube-state-metrics` every `30s` into `vmsingle`. `vmalert` evaluates PromQL rules and forwards firing/resolved alerts to `alertmanager`, which posts grouped notifications to Discord.

### GitOps Repository Layout (`sleica-gitops`)

```text
sleica-gitops/
├── bootstrap/
│   └── argocd-apps.yaml               # Root ArgoCD Applications (openbao, ESO, monitoring, app)
├── infrastructure/
│   ├── openbao/
│   │   └── openbao.yaml               # OpenBao StatefulSet (Raft + 1Gi local-path PVC)
│   └── external-secrets/
│       └── cluster-secret-store.yaml  # ClusterSecretStore authenticating to OpenBao
├── addons/
│   └── monitoring/
│       ├── 00-external-secret.yaml    # Syncs secret/monitoring/discord > monitoring-secrets
│       ├── 01-rbac.yaml               # ServiceAccount & ClusterRole for vmagent
│       ├── 02-scrape-and-rules.yaml   # scrape.yml & alerts.yml ConfigMap
│       ├── 03-metrics.yaml            # vmsingle & vmagent Deployments
│       ├── 04-alerting.yaml           # vmalert + alertmanager sidecar Deployment (Discord)
│       ├── 05-grafana.yaml            # Grafana Deployment + MetalLB Service (10.1.1.92)
│       └── 06-kube-state-metrics.yaml # Kubernetes object-state exporter
└── apps/
    └── terminus-blog/                 # Full-stack workload (Postgres, Backend, Frontend, NetPol)
```

## 2. Core Components

### 2.1 GitOps Orchestration (`ArgoCD`)
- **Purpose:** Enforces Git as the single source of truth across 4 ArgoCD applications (`openbao`, `external-secrets-config`, `monitoring`, `terminus-blog`).
- **Key Configuration:** Sync waves ensure `openbao` and `external-secrets-config` reconcile before dependent workloads (`monitoring` and `terminus-blog`) attempt to mount synced secrets.

### 2.2 Secret Management (`OpenBao` + `External Secrets Operator`)
- **Purpose:** Centralizes database passwords, JWT keys, and webhook URLs outside version control.
- **How it works:**
  - **OpenBao (`k8s-worker2`):** Runs `quay.io/openbao/openbao:2.2.0` as a single-replica `StatefulSet` with `storage "raft"` backed by a `1Gi` `local-path` PVC and HTTP listener (`tls_disable = 1` on port `8200`).
  - **ESO:** `ClusterSecretStore` (`openbao-store`) reads the root/service token from `secret/openbao-token` (`namespace: external-secrets`) and reconciles `ExternalSecret` resources every `1h`.

### 2.3 Observability & Alerting (`VictoriaMetrics` + `kube-state-metrics` + `Grafana`)
- **Purpose:** Provides low-RAM metrics ingestion, cluster object telemetry, and real-time Discord incident alerts on `k8s-worker1`.
- **Key Configuration:**
  - **`vmsingle`:** `2d` retention on a `2Gi` `emptyDir` (`128Mi` request / `1024Mi` limit).
  - **`kube-state-metrics`:** Exposes `kube_pod_status_*`, `kube_node_status_*`, and restart counters on `:8080` (`48Mi` request / `160Mi` limit).
  - **`vmalert` + `alertmanager`:** Co-located in one Deployment (`alerting`) so `vmalert` posts directly to `http://localhost:9093`; `alertmanager` mounts `discord-webhook` from `monitoring-secrets` and sends `[FIRING]` / `[RESOLVED]` alerts to Discord.
  - **Grafana (`http://10.1.1.92`):** Pre-provisioned with `VictoriaMetrics` as the default Prometheus datasource.

## 3. Day-2 Operations

### 3.1 Unseal OpenBao After a `k8s-worker2` Restart

```bash
# 1. Unseal OpenBao using Shamir Unseal Key 1
kubectl exec -n openbao openbao-0 -- env BAO_ADDR="[http://127.0.0.1:8200](http://127.0.0.1:8200)" bao operator unseal '<UNSEAL_KEY>'

# 2. Force immediate ExternalSecret reconciliation
kubectl annotate clustersecretstore openbao-store force-sync=$(date +%s) --overwrite
kubectl annotate externalsecret terminus-external-secret -n terminus force-sync=$(date +%s) --overwrite
kubectl annotate externalsecret monitoring-secrets -n monitoring force-sync=$(date +%s) --overwrite
```

### 3.2 Write or Rotate Secrets in OpenBao

```bash
kubectl exec -n openbao openbao-0 -- env BAO_ADDR="[http://127.0.0.1:8200](http://127.0.0.1:8200)" BAO_TOKEN='<TOKEN>' \
  bao kv put secret/monitoring/discord webhook_url='<DISCORD_WEBHOOK_URL>'
```

### 3.3 Trigger Immediate ArgoCD Refresh & Config Reload

```bash
kubectl annotate app monitoring -n argocd argocd.argoproj.io/refresh=hard --overwrite
kubectl rollout restart deployment/vmagent deployment/alerting -n monitoring
```

## 4. Troubleshooting Matrix

| Symptom | Root Cause | Resolution |
| :--- | :--- | :--- |
| `bao` CLI fails with `http: server gave HTTP response to HTTPS client` | `bao` defaults to `https://127.0.0.1:8200`, while `config.hcl` sets `tls_disable = 1`. | Prefix commands with `BAO_ADDR="http://127.0.0.1:8200"`. |
| `Error parsing Seal configuration: Unknown KMS type "static"` | OpenBao v2.2.0 does not support a `static` seal stanza. | Use default Shamir sealing (`bao operator init -key-shares=1 -key-threshold=1`). |
| `read -rs` leaves shell variable empty in `zsh` | In `zsh`, `-s` reads from a coprocess rather than stdin. | Assign variables directly (`VAR='...'`) or use `read -r` without `-s`. |
| Grafana cluster dashboards show `No data` on pod/node panels | Community dashboards require Kubernetes object-state metrics. | Deploy `kube-state-metrics` and add its `:8080` scrape target in `scrape.yml`. |
| `HighContainerMemory` alert spams Discord for `kube-apiserver` | Control-plane API servers routinely consume `600MiB–1.2GiB` RAM. | Exclude `kube-system` from the `512MiB` rule and set a separate `1.5GiB` threshold for `kube-system`. |
| Node CPU/RAM panel jumps above `100%` in Grafana | **Stack series** is enabled, summing independent ~30% node series together. | Set **Stack series** to `Off`, lock Y-axis `0–100`, and switch the legend to **Table** mode. |
