---
title: Prometheus Retention, Cardinality and Long-Term Storage
description: Why Prometheus (Prom++) holds only about a week instead of 30 days, how time and size retention interact, which metrics nothing uses, the Tier 1/2 drop plan with 30-day storage estimates, the Cilium dashboard fix, and research on Thanos downsampling to a future TrueNAS S3 bucket.
---

# Prometheus Retention, Cardinality and Long-Term Storage

> **Status (2026-12-10): Cilium dashboards live; Tier 1 drafted in the working tree, not yet committed.**
>
> **Drafted:**
>
> - Tier 1 metric drops (§4.1): kube-prometheus-stack `kubeApiServer` and `kubelet` ServiceMonitors, plus the Cilium Envoy ServiceMonitor.
> - Grafana Prometheus datasource `timeInterval: 30s` (§4.3).
> - GrafanaDashboard CRs for the Cilium agent and operator dashboards (§6). **Done:** `1a328e961`, synced 2026-12-10.
>
> **Outstanding:**
>
> 1. Commit and roll out, then run the §7 checks after about 1 hour and again after 48 hours.
> 2. Decide on Tier 2 (§4.2), using the measured growth from step 1.
> 3. Set `retentionSize` from the measured growth (§2.3).
> 4. Long term: Thanos with a TrueNAS S3 bucket once nas-01 is on SCALE/CE (§8; see also private: `truenas-core-to-scale-migration.md`).
>
> Log progress in §10.

---

## 1. Summary

- **Prometheus holds about 7–9.5 days, not 2 and not 30.** The 24GiB `retentionSize` is the limit in effect. Blocks grow about **2.3 GB/day**, and every 1–2.5 days the oldest 4–5 GB block is deleted. A 7-day `query_range` returns full data, so the "2 days in Grafana" was not reproducible from the API (§3.1).
- **80% of the 525k series are unused.** No dashboard, PrometheusRule, prometheus-adapter rule, kromgo query or doc in this repo references them.
- **Three things account for most of the ingest:**
  - **cilium-envoy:** 101k series at a 10s scrape is about 38% of all samples, and 7 of those series are used.
  - **apiserver:** 124k series are histograms that nothing reads.
  - **kubelet cAdvisor:** scraped every 10s (the chart default).
- **30-day estimates:**

  | Scenario | 30 days |
  |---|---|
  | Today | ~70 GB |
  | Tier 1 | ~28–35 GB |
  | Tier 1 + 2 | ~24–30 GB |

  These are modelled (§5). Measure after rollout.
- **Keep both retention settings** (§2). Without `retentionSize`, 30 days of data at today's rate (~70 GB) overflows the 32Gi PVC.
- **Prometheus and Prom++ cannot downsample.** Thanos can, but it adds space rather than saving it unless raw retention is shortened. It is worth doing once a TrueNAS S3 bucket exists (§8).

---

## 2. Retention: time vs size

### 2.1 How the two settings interact

`spec.retention: 30d` and `spec.retentionSize: 24GB` become `--storage.tsdb.retention.time=30d` and `--storage.tsdb.retention.size=24GiB`. Whichever limit is hit first deletes data, and it always deletes whole blocks, oldest first.

- **The size unit is binary.** Prometheus reads `24GB` as **24GiB**, so `prometheus_tsdb_retention_limit_bytes` is 25,769,803,776.
- **What counts toward the size:** persisted blocks plus the WAL and head chunks. Temporary compaction output does not count.
- **Block size grows with retention.** With 30d retention, the largest block is 10% of the retention, so 3d (`--storage.tsdb.max-block-duration=3d` in the flags). Compaction writes the new block before deleting its sources, so the PVC needs at least one max-size block of headroom above `retentionSize`.

### 2.2 What happens with only time retention

Time retention only deletes blocks that are entirely older than 30 days. It does nothing while the disk fills. At today's rate, 30 days is about 70 GB, against a 32Gi PVC.

1. **The disk fills in about 13 days.** Head/WAL writes and compactions fail with `no space left on device`, and ingestion stops. A restart can crash-loop during WAL replay, and failed compactions leave `*.tmp` directories behind.
2. **Recovery is manual.** Either expand the PVC (Longhorn supports online expansion), or exec in and delete the oldest block directories.
3. **The only warning** is `KubePersistentVolumeFillingUp` from the kube-prometheus-stack default rules.

**Keep both.** `retentionSize` is the safety net and `retention` is the target.

### 2.3 Sizing rule for this PVC

- **The ceiling for `retentionSize`** is PVC size minus one max-size block minus head/WAL margin. On the 32Gi PVC that is about **27GiB**. It is 24GiB today.
- **After Tier 1:** a 3d block is about 3 GB, so 27GiB still leaves ~5GiB of headroom.
- **When to raise it:** only once §7 has measured the real daily growth. Raise it if 30 days lands between 24 and 27GiB.
- **If 30 days needs more than 27GiB,** either expand the PVC or apply Tier 2.

---

## 3. Measurements (2026-12-10 ~15:45 UTC)

Prom++ `deckhouse/prompp:0.8.20` (it reports itself as Prometheus v2.55.1), on a 32Gi `longhorn-fast` PVC.

### 3.1 What is on disk

| Item | Value |
|---|---|
| Blocks on disk | 6 blocks, 17.8 GB (`df`: 17G used of 32G) |
| Oldest sample (`prometheus_tsdb_lowest_timestamp`) | 2026-12-03 00:00 UTC (~7.6 days) |
| Head series | 524,702 |
| Ingest (`rate(prometheus_tsdb_head_samples_appended_total[10m])`) | ~28.3k samples/s |
| Block growth between deletions | 2.32 GB/day (Dec 7 00:46 → Dec 9 00:46: 19.34 → 23.99 GB) |
| Size-retention deletions (3h sampling) | Dec 3 ~01–03, Dec 5 ~01–03, Dec 6 ~19–21, Dec 9 ~01–03, Dec 9 ~19–21 UTC; each drops 4.5–5 GB once blocks reach ~24–25 GB |
| Bytes per sample | ~0.95 B, including the index |

**The "2 days" report:** `count(up offset 1d..7d)` returns 127–129 at every offset, and 7-day range queries for node CPU, container CPU/memory, `apiserver_request_total` and `kube_pod_info` all return complete series in 1–8s. The datasource talks to `prometheus-operated:9090` directly, with no time limits. If a dashboard really shows 2 days, it is specific to that dashboard. For example, `up` went from 127 to 129 targets around Dec 8 21:00 UTC, so a dashboard built on those new targets would show exactly 2 days.

### 3.2 Series and samples by job

| Job | Series | Interval | Samples/s | Series used |
|---|---|---|---|---|
| apiserver | 197–236k* | 30s | ~7.9k | 30k |
| cilium-envoy | 101.5k | **10s** | ~10.2k | **7** |
| kubelet `/metrics/cadvisor` | 36.2k | **10s** | ~3.6k | (kubelet total 20k) |
| kubelet `/metrics` + `/metrics/probes` | 18k | 30s | ~0.6k | |
| kube-state-metrics | 28.9k | 30s | ~0.95k | 11k |
| node-exporter | 15k | 30s | ~0.5k | 9.8k |
| cilium-agent | 10.6k | 10s | ~1.06k | 73 (2.1k with the Cilium dashboard) |
| longhorn-backend | 10.8k | 30s | ~0.36k | 0.7k |
| everything else | ~100k | mostly 30s | ~2.5k | ~25k |

\* The apiserver series count changes between scrapes. There are 3 apiservers, and the watch-cache histograms come and go.

### 3.3 How "used" was decided

A metric counts as used if its name, or its histogram base name without `_bucket`/`_sum`/`_count`, appears in any of these:

- all 63 GrafanaDashboards (ConfigMaps, inline JSON and grafana.com downloads)
- every `expr`/`record` in all 50 PrometheusRules
- prometheus-adapter and kromgo config
- anything under `docs/`, `kubernetes/` or `.claude/`

Results: 105,758 series used (20.1%) and 419,136 unused (79.9%). Only 5 small unused metrics appear in the repo at all (`kube_pod_created`, a few longhorn/unpoller/smartctl gauges).

**Not covered:** ad-hoc Explore queries and anything outside the cluster that queries Prometheus. The Home Assistant power-cycle trigger uses `kube_node_status_condition`, which stays.

### 3.4 Flat vs changing series

A series whose value never changes compresses to almost nothing. Measured with `changes(label_replace(<sel>, "n", "$1", "__name__", "(.+)")[1h:1m])`. The `label_replace` keeps the metric name; without it you get "vector cannot contain metrics with the same labelset".

| Selector | Flat 1h | Changing 1h |
|---|---|---|
| apiserver Tier 1 drop set | 48.9k | 74.2k |
| cilium-envoy (all) | 93.2k | 8.5k |
| kubelet cAdvisor | 33.9k | 10.6k |
| Everything | 322k | 190k |

---

## 4. Drop plan

### 4.1 Tier 1 (drafted)

Every metric matched below was checked against the unused list. The only matches outside it are `up` and `count:up1`, which metric relabeling never touches.

| Change | Where | Series | Samples/s |
|---|---|---|---|
| Envoy: drop all `envoy_.+_bucket`, keep `envoy_(server_.+\|http_downstream_(cx\|rq)_.+\|listener_downstream_cx_.+\|cluster_upstream_(cx\|rq)_(total\|active\|connect_fail\|destroy_local\|destroy_remote\|xx\|timeout\|retry))`, interval 10s → 30s | `kube-system/cilium` `envoy.prometheus.serviceMonitor` | −95.5k (101.5k → ~6.1k) | −9.95k |
| apiserver: drop 11 unused histogram families plus `kubernetes_feature_enabled` | kube-prometheus-stack `kubeApiServer.serviceMonitor.metricRelabelings` | −123.9k | −4.13k |
| cAdvisor interval 10s → 30s (no metric loss) | `kubelet.serviceMonitor.cAdvisorInterval` | 0 | −2.41k |
| kubelet: drop `prober_probe_duration_seconds_bucket` and `kubernetes_feature_enabled` | `kubelet.serviceMonitor.probesMetricRelabelings` / `metricRelabelings` | −5.1k | −0.17k |
| **Total** | | **≈ −224k (525k → ~300k)** | **≈ −16.7k (28.3k → ~11.6k)** |

Notes:

- **Chart defaults are carried over.** Overriding `kubeApiServer.serviceMonitor.metricRelabelings` or `kubelet.serviceMonitor.metricRelabelings` replaces the chart defaults. The defaults that still matter (thinning of the `apiserver_request*` and storage-operation buckets) were copied in. The default `watch_events_dispatch` thinning rule is gone because that histogram is now dropped entirely. `cAdvisorMetricRelabelings` is left at the chart default.
- **The Envoy allowlist keeps what the Gateway reset investigation needs:** connection create/destroy and upstream request counters (`docs/gateway-ecmp-stream-resets.md`).
- **cilium-agent and cilium-operator stay at 10s.** The Cilium Metrics dashboard uses `rate(...[1m])` 50 times. At a 30s scrape a 1m window holds only 1–2 samples, and panels would show gaps. Moving them to 30s would save only ~0.77k samples/s.
- **cAdvisor at 30s is safe for every current consumer.** Recording rules use `irate/rate[5m]`, the Compute Resources dashboards use `$__rate_interval`, and the only `[1m]` windows in any dashboard are on Prometheus and Grafana self-metrics.

### 4.2 Tier 2 (optional, not drafted)

| Candidate | Series | Where it would go |
|---|---|---|
| Unused cAdvisor metrics: `container_(blkio_device_usage_total\|memory_failures_total\|processes\|creation_time_seconds\|memory_pgsteal_total\|memory_pgscan_total\|memory_file_writeback_bytes\|memory_events_high_total\|sockets\|memory_max_usage_bytes\|memory_total_inactive_file_bytes\|memory_usage_bytes\|memory_workingset_refault_(file\|anon)_total\|memory_kernel_usage\|start_time_seconds\|memory_failcnt\|oom_events_total\|memory_events_max_total\|memory_total_active_file_bytes\|threads\|health_state\|memory_file_dirty_bytes)` | 17.7k | `kubelet.serviceMonitor.cAdvisorMetricRelabelings`. This means copying the whole default list (§9). |
| `container_pressure_*` (PSI) | 4.2k | **Keep** for the k8s-04 freeze work and noisy-neighbour analysis |
| Longhorn `longhorn_(rest_client\|workqueue)_.+` | 8.4k | Longhorn ServiceMonitor `metricRelabelings` |
| `unpoller_dpi_application_present` | 2.1k | unpoller ServiceMonitor |
| kube-state-metrics `kube_secret_(type\|metadata_resource_version\|created\|owner)`, `kube_replicaset_.+`, `kube_pod_tolerations` | 10.5k | `kube-state-metrics.metricDenylist`. There are 1,349 ReplicaSets, mostly old revisions. |
| kube-scheduler / kube-controller-manager unused buckets (`scheduler_plugin_execution_duration_seconds`, `informer_processing_latency_seconds`, `scheduler_event_handling_duration_seconds`, `workqueue_work_duration_seconds`, `rest_client_(rate_limiter_duration_seconds\|request_size_bytes\|response_size_bytes)`, `scheduler_queueing_hint_*`, `scheduler_framework_extension_point_*`), plus `kubernetes_feature_enabled` | 7.9k | `kubeScheduler` / `kubeControllerManager` `serviceMonitor.metricRelabelings` (chart default `[]`) |
| Grafana `grafana_(apiserver_.+\|http_response_size_bytes\|storage_server_.+\|folder_.+)_bucket`, `grafana_feature_toggles_info` | 3.4k | Grafana ServiceMonitor |
| **Total** | **≈ 50k** (~1.7k samples/s) | |

**A bigger lever, not recommended for now:** raising the global scrape interval from 30s to 60s would roughly halve everything again, at the cost of resolution.

### 4.3 Grafana datasource

`jsonData.timeInterval: 30s` on the `prometheus` GrafanaDatasource. Without it Grafana assumes a 15s scrape, so `$__rate_interval` comes out at 60s, which is only 2 samples at a 30s scrape. With it, `$__rate_interval` is ≥120s.

---

## 5. Storage estimates

**Cost model.** Fitted to the observed 2.32 GB/day (26.85 kB/s). There are 19.2k flat samples/s and 7.6k changing samples/s. At ~0.3 B per flat sample, a changing sample costs ~2.8 B, with the index folded in.

**Where Tier 1 savings come from.** Most of the apiserver drop set changes, so it is expensive. Envoy is mostly flat, but at 10s it is the largest sample source. Tier 1 saves ~57% of bytes. Changing the flat-sample cost between 0.2 and 0.3 B moves this by about 1 percentage point.

| Scenario | Series | Samples/s | GB/day | 30 days | Days that fit in 24GiB |
|---|---|---|---|---|---|
| Today | 525k | 28.3k | 2.32 | **~70 GB** (65 GiB), so an ~80Gi PVC | 7–9.5 (observed) |
| Tier 1 | ~300k | ~11.6k | ~1.0 (0.95–1.15) | **~28–35 GB** | ~22–25 |
| Tier 1 + 2 | ~250k | ~9.9k | ~0.84 (0.8–1.0) | **~24–30 GB** | ~26–30. 30 with `retentionSize: 27GB` |

**How the change plays out on disk.** Older blocks keep their old size until they age out, so the window grows gradually. It reaches its new steady state about 30 days after rollout, or when the last pre-change block is deleted by size.

---

## 6. Cilium dashboards

**Problem.** `dashboards.enabled: true` (agent) and `operator.dashboards.enabled: true` make the Cilium chart create the ConfigMaps `cilium-dashboard` and `cilium-operator-dashboard` in `kube-system`. They carry `grafana_dashboard: "1"`, which only the k8s-sidecar reads. This Grafana is run by grafana-operator, which imports `GrafanaDashboard` CRs only, and the sidecar label is deliberately ignored (`grafana_dashboard_ignored`). So the dashboards never loaded.

**Fix (`1a328e961`, live 2026-12-10).** `kubernetes/apps/kube-system/cilium/app/grafanadashboard.yaml` adds two `GrafanaDashboard`s (`cilium`, `cilium-operator`). They use `configMapRef` to the chart's ConfigMaps, with `allowCrossNamespaceImport: true` and the `DS_PROMETHEUS` mapping, the same pattern as spegel and fluent-bit.

- **The label filters match the scraped series:**
  - Agent dashboard: `k8s_app="cilium"`, present on `cilium_version{job="cilium-agent"}`.
  - Operator dashboard: `io_cilium_app="operator"`, present on the cilium-operator job (966 series).
- **No bootstrap risk.** The grafana-operator CRDs are installed in the bootstrap CRD stage (`bootstrap/helmfile.d/00-crds.yaml`), so the `cilium` Kustomization can't fail on a missing CRD.
- **Cost.** The dashboards read 41 cilium-agent metrics (~2.1k series) and no `envoy_*` metrics, so Tier 1 doesn't affect them.
- **Same problem elsewhere.** `external-secrets/external-secrets-dashboard` is also a sidecar-only ConfigMap with no CR. Hubble metrics and dashboards are not enabled.

---

## 7. Verification after rollout

Port-forward with `kubectl -n observability port-forward svc/kube-prometheus-stack-prometheus 9090` and run these:

| Check | Query | Expect |
|---|---|---|
| Total series | `sum(scrape_samples_post_metric_relabeling)` | ~300k (was ~490–525k) |
| Ingest | `rate(prometheus_tsdb_head_samples_appended_total[10m])` | ~11–12k/s (was 28.3k) |
| Per job | `sum by (job) (scrape_samples_post_metric_relabeling{job=~"apiserver\|cilium-envoy\|kubelet"})` | apiserver ~75–110k, cilium-envoy ~6k |
| cAdvisor interval | `600 / avg(count_over_time(up{job="kubelet",metrics_path="/metrics/cadvisor"}[10m]))` | 30 |
| Daily growth (48h+ after rollout, between deletions) | `deriv(prometheus_tsdb_storage_blocks_bytes[24h]) * 86400 / 1e9` | ~0.9–1.2 GB/day |
| Window | `(time() - prometheus_tsdb_lowest_timestamp / 1000) / 86400` | climbs toward 30 |
| Size deletions | `increase(prometheus_tsdb_size_retentions_total[1d])` | becomes 0 once the window is time-bound |
| Dashboards | Grafana → "Cilium Metrics", "Cilium Operator" | panels populated |
| Alerts | Alertmanager | no new `KubeAPIErrorBudgetBurn` / `absent` noise |

---

## 8. Long-term storage: downsampling and Thanos

### 8.1 What Prometheus / Prom++ can do

- **No downsampling.** Neither Prometheus nor Prom++ can lower the resolution of older data.
- **No per-metric retention.** One retention applies to everything.
- **Compaction is not downsampling.** Local compaction (2h blocks merged up to 3d) only rewrites the index and merges chunks.
- **Recording rules don't help here.** They create extra series but can't expire the raw ones sooner.

### 8.2 Thanos model

| Component | Role |
|---|---|
| **Sidecar** (in the Prometheus pod, `spec.thanos`) | Uploads each 2h block to object storage and serves recent data over gRPC (StoreAPI) |
| **Store Gateway** | Serves blocks from the bucket |
| **Query** (+ optional Query Frontend) | PromQL across sidecar and store, with dedup and `--query.auto-downsampling`. Grafana's datasource points here. |
| **Compactor** (must be a singleton per bucket) | Compacts the bucket, downsamples raw → **5m after 40h** and 5m → **1h after 10 days**, and applies `--retention.resolution-raw`, `--retention.resolution-5m` and `--retention.resolution-1h` (default `0d` = forever) |

Thanos caveats from the [compactor docs](https://thanos.io/tip/components/compact.md/):

- **Downsampling "doesn't save you any space."** It adds a 5m and a 1h copy of each block. The win comes from **short raw retention plus long downsampled retention**, and from fast long-range queries.
- **Each resolution's retention must be longer than the next downsampling step** (≥10 days for raw), or data is deleted before it is downsampled.
- **Retention runs only after compaction and downsampling succeed.** A stuck compactor means nothing is deleted.
- **Compactor disk:** plan about 100GB for a "medium" bucket. Here, 2 weeks of raw is about 13–16 GB, so a 30–50Gi PVC is enough.

From the [sidecar docs](https://thanos.io/tip/components/sidecar.md/):

- **Local compaction must be off:** min-block-duration = max-block-duration = 2h. The exception is Prometheus ≥ 3.9 with sidecar ≥ 0.42, where the operator coordinates through a shipper meta file instead.
- **Every Prometheus needs unique `external_labels`.**
- **Keep local retention ≥ 3× the block duration (6h+).** Use more, so data stays queryable through a NAS outage.

### 8.3 Prom++ compatibility

| Item | Finding |
|---|---|
| Version the operator sees | `version: v2.55.1` (the override in the HelmRelease). That is < 3.9.0, so the operator **disables local compaction** (2h/2h blocks) when `objectStorageConfig` is set. This needs verifying on Prom++: it keeps its own head format, and its flags currently show `max-block-duration=3d`. |
| Known bug | [deckhouse/prompp#176](https://github.com/deckhouse/prompp/issues/176): recent data missing through Thanos Query, from the remote-read chunk iterator reusing one XOR chunk. **Fixed by [#583](https://github.com/deckhouse/prompp/pull/583), shipped in v0.8.19** (2026-11-13). We run 0.8.20. |
| Prom++ compaction | Maintainers' advice in #176: set `PROMPP_FEATURES=disable_block_compaction`, through a `containers:` override of the `prometheus` container env in `prometheusSpec`. One reporter said it didn't fix #176, but that was the chunk bug fixed above. |
| Verdict | Plausible on ≥0.8.19, but test it. Enable the sidecar, then compare the last 2–4 hours in Thanos Query against Prom++ directly across a couple of head rotations, looking for the #176 symptom of gaps that clear after ~2h. |

### 8.4 Object storage on nas-01

- **R2 is ruled out for now** by choice. R2 credentials already exist for CNPG backups (`database/cloudnative-pg/cluster/objectstore.yaml`).
- **TrueNAS CORE 13's built-in S3 (MinIO) service** is deprecated and does not carry over to SCALE/CE (private: `truenas-core-to-scale-migration.md` §4).
- **TrueNAS apps catalog (checked 2026-12-10):**
  - **MinIO (Stable)** was removed 2026-07-09 and MinIO (Enterprise) 2026-10-05. The MinIO GitHub repo was archived 2026-04-25.
  - **Garage** is in the **Community** train. It is a lightweight S3 server built for self-hosting; set it up single-node with `replication_factor = 1` on a ZFS dataset.
  - **RustFS and SeaweedFS** have no catalog app that I could confirm. RustFS is the closest MinIO drop-in and could run as a custom app.
- **Thanos needs only basic S3** (GET/PUT/LIST/DELETE plus multipart). Garage's S3 API should be enough. Verify with `thanos tools bucket verify` and a test upload.
- **Hardening:** a dedicated dataset, a bucket per consumer, and a key scoped to the Thanos bucket only. Keep the bucket on the same pool snapshot schedule, or exclude it, since it is reproducible-ish metrics data.

### 8.5 Sizing for this cluster (after Tier 1, ~1 GB/day raw)

Rough figures. The 5m blocks hold 5 aggregates (count, sum, min, max, counter) per 5-minute window, about 50% of raw at a 30s scrape. The 1h blocks are about 5–8%.

| Retention policy | Raw | 5m | 1h | Bucket total |
|---|---|---|---|---|
| raw 14d / 5m 90d / 1h 1y | ~14 GB | ~45 GB | ~25 GB | **~85 GB** |
| raw 30d / 5m 1y / 1h 2y | ~30 GB | ~180 GB | ~50 GB | **~260 GB** |

**Local Prom++ with the sidecar** could drop to `retention: 3d`, `retentionSize: 8GB` on the existing PVC.

**Extra pods (rough):**

| Component | Memory | Storage |
|---|---|---|
| Sidecar | 64–128Mi | |
| Query | 256–512Mi | |
| Store gateway | 0.5–1Gi | 5–10Gi PVC |
| Compactor | 0.5–1Gi, spiky | 30–50Gi PVC |

**Images:** `quay.io/thanos/thanos` (v0.42.5 latest on 2026-12-10). The ghcr.io package carries only `main-*` dev builds, so this is a quay exception to the ghcr preference.

**Charts:** there is no official Thanos chart. Bitnami images are behind a paywall now, so app-template per component is the most consistent fit for this repo.

### 8.6 Outline plan (after the TrueNAS migration)

1. Create a Garage bucket and key on nas-01, plus a 1Password item → ExternalSecret `thanos` → Secret `thanos-secret` with key `objstore.yml`, following the repo convention of one ES named after the app.
2. kube-prometheus-stack:
   - `prometheusSpec.thanos.objectStorageConfig: {name: thanos-secret, key: objstore.yml}`
   - `prometheusSpec.externalLabels: {cluster: main}`
   - `prometheus.thanosService.enabled: true`
   - `thanosServiceMonitor.enabled: true`
   - Prom++ env `PROMPP_FEATURES=disable_block_compaction`
3. Deploy Query, Store Gateway and Compactor (start with raw 14d / 5m 90d / 1h 1y).
4. Point the Grafana `prometheus` datasource at Thanos Query, or add a second `thanos` datasource first and compare.
5. Run the #176 gap test (§8.3). Then lower local retention to 3d and update §2.

**Alternative:** VictoriaMetrics single-node as a remote_write target. The OSS version has no downsampling or per-metric retention (both are Enterprise), but it typically stores 2–4× smaller than Prometheus TSDB, and it fits next to the existing VictoriaLogs. It is simpler than Thanos if "30–90 days at full resolution" is the real goal.

---

## 9. Reproducing the analysis

The scripts ran from a scratch directory with a port-forward to `127.0.0.1:19090`. Key calls:

- **Cardinality:** `curl "$P/api/v1/status/tsdb?limit=100000"` gives `seriesCountByMetricName`, `labelValueCountByLabelName` and `headStats`.
- **Series per job/metric:** `count by (__name__, job) ({__name__=~".+"})`.
- **Interval per job:** `600 / avg by (job) (count_over_time(up[10m]))`.
- **Dashboard sources:** `kubectl get grafanadashboards -A -o json`, then:
  - `configMapRef` → `kubectl get cm`
  - `spec.json` → inline
  - `spec.url` → `curl`
- **Rule exprs:** `kubectl get prometheusrules -A -o json | jq '.items[].spec.groups[].rules[] | .expr, .record'`.
- **Used set:** tokenise all of the above with `[a-zA-Z_:][a-zA-Z0-9_:]*`. A metric is used if its name, or its name without `_bucket|_sum|_count`, is a token.
- **Chart defaults:** `helm show values oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version <v> | yq '.kubelet.serviceMonitor.cAdvisorMetricRelabelings'`. Re-check these on chart upgrades, because the copied defaults in §4.1 won't follow upstream changes.

---

## 10. Change log

| Date (UTC) | Change |
|---|---|
| 2026-12-10 | Investigation (§3). Tier 1 drops and datasource `timeInterval` drafted in the working tree. Thanos/TrueNAS S3 research (§8). |
| 2026-12-10 | Cilium GrafanaDashboards committed (`1a328e961`) and synced by grafana-operator. |
