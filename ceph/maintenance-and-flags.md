# Ceph Cluster Maintenance & OSD Flags

Operational procedures for zero-downtime Ceph host maintenance, primary read-traffic shifting, and cluster-wide OSD flag management on `cephadm`-managed clusters.

## 1. Architecture & Maintenance Mechanics

- **Replication Policy (`size=3`, `min_size=2`):** Every Placement Group (PG) stores 3 replicas across distinct hosts. Taking 1 host offline leaves 2 active replicas, preserving client read/write availability without I/O errors.
- **Primary Affinity (`PRI-AFF`):** Clients always read from and write through the **Primary OSD** of a PG's acting set. Lowering `primary-affinity` to `0` shifts Primary leadership to healthy hosts *before* stopping daemons, avoiding latency spikes during abrupt re-peering.
- **Short vs. Long Maintenance:** Short maintenance (reboots, kernel patches) keeps CRUSH weights intact (`1.0`) and pauses auto-evacuation via `noout`. Long maintenance (disk/chassis replacement) drains data off the host by setting its CRUSH subtree weight to `0`.

## 2. Core Components & Controls

### 2.1 Host Maintenance Mode (`ceph orch host maintenance`)
- **Purpose:** Safely stops all Ceph daemons (`mon`, `mgr`, `osd`) on a target host after verifying quorum and PG redundancy remain intact.
- **How it works:** Runs pre-flight safety checks, sets host-scoped `{NOUP, NODOWN, NOIN, NOOUT}` flags, stops systemd units on the target host, and marks the host status as `Maintenance`.
- **Operational Impact:** Triggers `HEALTH_WARN` (`1 host is in maintenance mode`, `2 osds down`, `undersized+degraded` PGs) while client I/O continues uninterrupted.

### 2.2 Cluster-Wide OSD Flags (`ceph osd set / unset`)

| Flag | Function | When to Use |
| :--- | :--- | :--- |
| **`noout`** | Prevents MONs from marking down OSDs as `out` (`reweight 0`) after 10 minutes. | Routine node maintenance or host reboots to prevent unnecessary data rebalancing. |
| **`nodown`** | Ignores OSD heartbeat failure reports, keeping OSDs marked as `up`. | Temporary Cluster Network flapping to avoid false OSD markdowns. |
| **`noin`** | Prevents newly booted OSDs from automatically joining the cluster (`reweight 0`). | Adding multiple new OSDs to control data placement gradually. |
| **`noup`** | Prevents booting OSD daemons from marking themselves `up` to MONs. | Post-blackout recovery so OSDs stabilize before serving client traffic. |
| **`norecover`** | Halts all background PG recovery operations. | Extreme I/O contention to prioritize client traffic over recovery. |
| **`norebalance`** | Pauses data rebalancing across OSDs. | Adjusting CRUSH weights or capacity during peak production hours. |
| **`nobackfill`** | Suspends full PG data replication to new or restored OSDs. | Paired with `noout` during host upgrades or large disk replacements. |
| **`noscrub`** | Disables daily lightweight PG metadata scrubbing. | High disk I/O latency or active slow ops during peak hours. |
| **`nodeep-scrub`** | Disables intensive bit-by-bit PG checksum verification. | Peak production hours to prevent disk bandwidth saturation. |
| **`pause`** | Freezes all client read and write operations cluster-wide. | Critical emergencies (core network migration or preventing data corruption). |

## 3. Day-2 Maintenance Workflows

### 3.1 Short Maintenance (Host Reboot / Patching)

```bash
# 1. Shift Primary PG leadership off all OSDs on the target host
for osd in $(ceph orch ps --hostname <HOST> --daemon-type osd | awk 'NR>1 {print $1}'); do
  ceph osd primary-affinity "$osd" 0
done

# 2. Verify PRI-AFF is 0 across target OSDs, then enter maintenance mode
ceph osd tree
ceph orch host maintenance enter <HOST>

# 3. After reboot, exit maintenance mode and restore primary-affinity
ceph orch host maintenance exit <HOST>
for osd in $(ceph orch ps --hostname <HOST> --daemon-type osd | awk 'NR>1 {print $1}'); do
  ceph osd primary-affinity "$osd" 1.0
done
```

### 3.2 Long Maintenance (Full Host Data Evacuation)

```bash
# 1. Throttle recovery so client traffic takes priority
ceph config set osd osd_max_backfills 1
ceph config set osd osd_recovery_max_active 1

# 2. Drain all data off the host subtree and wait for HEALTH_OK
ceph osd crush reweight-subtree <HOST> 0
ceph -s

# 3. Confirm zero PGs rely solely on the host before powering off
ceph osd safe-to-destroy $(ceph orch ps --hostname <HOST> --daemon-type osd | awk 'NR>1 {print $1}')
```

## 4. Troubleshooting Matrix

| Symptom | Root Cause | Resolution |
| :--- | :--- | :--- |
| `HEALTH_WARN: 1 host is in maintenance mode` after `maintenance enter` | Expected state while OSDs on the maintenance host are stopped (`size=3, min_size=2` still serves I/O). | Complete maintenance and run `ceph orch host maintenance exit <HOST>` to restore `HEALTH_OK`. |
| Cluster saturates disk I/O after a rebooted node rejoins | All OSDs immediately backfill stale PGs at default concurrency. | Set `noout` + `nobackfill` before maintenance, or throttle `osd_max_backfills=1`. |