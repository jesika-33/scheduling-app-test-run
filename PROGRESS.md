# Kubernetes Autoscaling Experiment: Technical Report & Teammate Handoff

## 1. Executive Summary & Current Status

This project evaluates three Kubernetes autoscaling strategies on a containerized scheduling web application (`api` + `frontend` + `postgres`) under a controlled burst workload (`10 VUs -> 200 VUs -> 10 VUs` over `105s`):

1. **Run A (`HPA_CPU_70`) — Completed & Verified (`run_A.sh`):** Native Kubernetes Horizontal Pod Autoscaler scaling `deployment/api` based on target CPU utilization (`70%`).
2. **Run C (`STATIC_2`) — Completed & Verified (`run_C.sh`):** Static baseline control pinned to `2` replicas with all autoscalers removed.
3. **Run B (`KEDA_RPS`) — Partially Configured / Handed Off:** Event-driven request-rate scaling via KEDA + Prometheus (`http_requests_total`).

### Are `install.sh` and `setup.sh` only for Runs A and C?

**Yes.** Currently:

* `install.sh` installs system prerequisites (`docker`, `kubectl`, `kind`, `k6`, `jq`, `git`, `make`) required for **Runs A and C**. It does **not** install `helm`, `Prometheus`, or `KEDA`.
* `setup.sh` creates the single-node `kind` cluster (`sched-exp`), installs `ingress-nginx` and `metrics-server`, builds/loads the Docker images (`scheduling-api` and `scheduling-frontend`), applies the manifests in `.rendered-k8s/`, injects bounded SQLAlchemy pool settings (`DB_POOL_SIZE=6`, `DB_MAX_OVERFLOW=4`), and seeds PostgreSQL. This provides everything needed for **Runs A and C**, while **Run B** additionally requires Prometheus scraping `scheduling/api` and KEDA installed in the cluster.

---

## 2. Repository & Script Inventory

| File | Role | Status | Notes |
| :--- | :--- | :--- | :--- |
| `install.sh` | OS-level dependency installer (Ubuntu 24.04) | Ready (Runs A & C) | Installs Docker, `kubectl v1.31.2`, `kind v0.24.0`, `k6 v0.54.0`, `jq`. |
| `setup.sh` | Cluster & application bootstrapper | Ready (Runs A & C) | Creates `kind` cluster `sched-exp`, installs `ingress-nginx` + `metrics-server`, builds/loads images, configures DB pool limits, seeds DB. |
| `run_A.sh` | Experiment Run A (`HPA_CPU_70`) | Ready & Verified | Reseeds DB (`--seed 42`), applies `.rendered-k8s/50-hpa-cpu.yaml`, scales to 2 pods, runs 105s `k6` burst, logs 2s time-series + summary. |
| `run_C.sh` | Experiment Run C (`STATIC_2`) | Ready & Verified | Deletes any `HPA` and `ScaledObject`, reseeds DB (`--seed 42`), pins `deployment/api` to 2 replicas, runs 105s `k6` burst, logs metrics. |
| `summarize.sh` | Data aggregation & RQ1–RQ3 reporter | Ready & Verified | Parses `results/time-series.csv` and `results/<run_id>/k6-summary.json` into `summary_by_run.csv` and `summary_by_policy.csv`. |
| `run_B.sh` | Experiment Run B (`KEDA_RPS`) | Handoff Item | Needs Prometheus `scheduling-api` scrape target finalized and KEDA `ScaledObject` verified on `http_requests_total`. |

---

## 3. Infrastructure & Environment Setup (From Scratch)

### 3.1 EC2 Instance Specification

* **Instance Type:** AWS EC2 `m8i.large` (2 vCPUs, 8 GiB RAM, `x86_64` / `amd64`).
* **OS:** Ubuntu 24.04 LTS.
* **Storage:** At least 20–30 GiB gp3 root volume (for Docker image builds, `kind` node container layers, and Prometheus storage).
* **Security Group:** Inbound SSH (`TCP 22`) from your IP. All `k6` load testing runs locally against `http://127.0.0.1:8080` mapped via `kind` `extraPortMappings` (`hostPort: 8080 -> containerPort: 80`), so port `8080` does not need to be exposed publicly.

### 3.2 Step-by-Step Deployment for Runs A and C

1. **Clone the repository and make scripts executable:**

   ```bash
   cd ~/scheduling-app
   chmod +x install.sh setup.sh run_A.sh run_C.sh summarize.sh
   ```

2. **Install host dependencies (`install.sh`):**

   ```bash
   ./install.sh
   newgrp docker
   ```

   *(If `newgrp docker` opens a subshell or you reconnect via SSH, verify `docker ps` works without `sudo` before continuing.)*

3. **Provision the `kind` cluster and deploy the application (`setup.sh`):**

   ```bash
   ./setup.sh
   ```

   Verify all pods in `scheduling`, `ingress-nginx`, and `kube-system` are `Running` and `Ready`, and verify `kubectl top pods -n scheduling` returns CPU/memory metrics (`metrics-server` typically takes 15–30 seconds after rollout to populate initial metrics).

4. **Execute Run A (`HPA_CPU_70`) and Run C (`STATIC_2`):**

   ```bash
   # Run A (CPU HPA)
   ./run_A.sh runA_1

   # Run C (Static 2 Replicas)
   ./run_C.sh runC_1
   ```

   Each script automatically:
   * Cleans up conflicting autoscalers (`run_A.sh` deletes `ScaledObject`s and applies `50-hpa-cpu.yaml`; `run_C.sh` deletes all `HPA` and `ScaledObject` resources).
   * Resets and reseeds PostgreSQL (`python seed.py --reset --users 50 --events-per-user 40 --seed 42`) so booking conflict rates (`HTTP 409`) remain deterministic across runs.
   * Scales `deployment/api` to `2` replicas and waits until all pods pass readiness probes.
   * Runs `k6` (`25s` warmup at `10 VUs` -> `60s` spike at `200 VUs` -> `20s` cooldown at `10 VUs`, `5s` graceful ramp-down).
   * Appends 2-second polling rows plus a final `run_summary` row to `results/time-series.csv`, and saves `k6-summary.json`, `k6.log`, and `spike.js` under `results/<run_id>/`.

5. **Aggregate Results (`summarize.sh`):**

   ```bash
   ./summarize.sh
   ```

   Generates:
   * `results/summary_by_run.csv`
   * `results/summary_by_policy.csv`

---

## 4. What Worked vs. What Did Not Work (Lessons Learned)

Documenting these findings prevents repeating dead-end debugging steps:

### 4.1 What Worked

* **Deterministic Database Reseeding (`--seed 42`) Before Every Run:** Calling `seed.py --reset` prior to `k6` execution eliminated state drift (accumulated bookings inflating `409 Conflict` ratios over consecutive runs).
* **Bounded SQLAlchemy Connection Pools per Pod (`DB_POOL_SIZE=6`, `DB_MAX_OVERFLOW=4`):** Injecting these environment variables in `setup.sh` caps each pod at `10` PostgreSQL connections (`10 pods * 10 connections = 100 max`), preventing PostgreSQL connection exhaustion during scale-out.
* **Mutual Exclusion Cleanup Between Runs:** Explicitly deleting `ScaledObject` in `run_A.sh` and deleting both `HPA` and `ScaledObject` in `run_C.sh` prevented dual-controller thrashing.
* **`k6 v0.54.0` JSON Summary Extraction:** In `k6 v0.54.0`, `--summary-export` uses `.metrics.http_reqs.rate`, `.metrics.http_req_duration["p(95)"]`, and `.metrics.http_req_failed.value` (unlike older `k6` versions that nested metrics under `.values`). Both `run_A.sh` and `run_C.sh` use the exact `v0.54.0` schema.
* **`metrics-server` with `--kubelet-insecure-tls` and `--metric-resolution=15s`:** Required in `kind` clusters so `kubectl top pods` and CPU HPA can read container CPU utilization without self-signed kubelet cert errors.

### 4.2 What Did Not Work & Pitfalls Avoided

1. **Unbounded Container Crashes (`Exit Code 137`) & Connection Pool Timeouts Under 200 VUs:**
   * *Problem:* Earlier runs suffered `QueuePool` timeouts and liveness/readiness probe failures under 200-VU spikes, causing pods to restart (`Exit Code 137`) mid-test.
   * *Resolution:* Tuned `DB_POOL_SIZE=6` / `DB_MAX_OVERFLOW=4` and increased probe timeouts (`timeoutSeconds=3`) so pods stay alive under saturation.
   * *Remaining observation in `runC_check`:* Under static 2-pod saturation (`STATIC_2`), `ready_replicas` still dropped from `2 -> 1 -> 0` late in the spike/cooldown (`t=65s` to `t=134s`) because 2 pods could not keep up with 200 VUs + readiness probes, whereas HPA scaled out to absorb the load.
2. **Node CPU Request Saturation on `m8i.large` (2 vCPUs = `2000m`):**
   * *Problem:* With `kind` control-plane components, `ingress-nginx`, `metrics-server`, `postgres`, `frontend`, `api`, `prometheus`, and `keda` running on a single 2-vCPU node, allocated CPU requests reached `1950m (97%)`. When `HPA` requested `10` `api` replicas (`runA_check`), only `4–5` replicas could become `Ready` (`max_desired=10`, `max_ready=5`), while the remaining pods stayed `Pending` due to `Insufficient cpu`.
   * *Implication:* On an `m8i.large`, either keep `api` container CPU requests small (e.g., `50m–100m`) and cap `maxReplicas` at `5–6`, or move to a 4-vCPU instance (`m8i.xlarge`) if you want all `10` replicas scheduled simultaneously.
3. **Wrong `jq` Paths for `k6 v0.54.0`:**
   * *Problem:* Older `jq` queries (`.metrics.http_reqs.values.rate`) returned `null`/`0`.
   * *Resolution:* Fixed in `run_A.sh` and `run_C.sh` to `.metrics.http_reqs.rate` and `.metrics.http_req_failed.value`.
4. **Assuming `curl` Exists Inside the `api` Container:**
   * *Problem:* `kubectl exec <api-pod> -- curl ...` fails (`executable file not found in $PATH`).
   * *Resolution:* Use `python3 -c "import urllib.request; ..."` when inspecting `http://127.0.0.1:8000/metrics` from inside the `api` container.
5. **Prometheus Service Name & Default Scrape Config Mismatch (Run B Blocker):**
   * *Problem 1:* Installing `prometheus-community/prometheus` with release name `prom` creates the Kubernetes Service `prom-prometheus-server.monitoring.svc.cluster.local:80` (not `prom-server`).
   * *Problem 2:* While `http://127.0.0.1:8000/metrics` inside the `api` pod **does** expose `http_requests_total`, `http_request_duration_seconds`, `http_requests_in_progress`, and `bookings_total`, querying `sum(http_requests_total)` on `prom-prometheus-server` returned `result: []`. The default Prometheus scrape config was not scraping port `8000` on pods in the `scheduling` namespace.

---

## 5. Verification Results Collected So Far (`runA_check` vs. `runC_check`)

Both verification runs (`runA_check` and `runC_check`) completed and logged to `results/time-series.csv`:

| Metric | `runA_check` (`HPA_CPU_70`) | `runC_check` (`STATIC_2`) | Notes |
| :--- | :--- | :--- | :--- |
| **Initial Replicas** | `2` desired / `2` ready | `2` desired / `2` ready | Identical starting state |
| **First Scale-Up Triggered** | `elapsed_s = 31s` (`6s` into spike) | Never (`desired = 2` throughout) | HPA jumped `2 -> 4 -> 7 -> 10` desired |
| **Peak Desired / Ready Pods** | `10` desired / `5` ready | `2` desired / `2` ready (`0` late) | Ready pods capped at 5 on 2-vCPU node; `STATIC_2` pods failed readiness late in spike |
| **Peak Total API CPU** | `1370m` (`291m` avg/pod) | `732m` (`366m` avg/pod) | Higher per-pod CPU pressure on `STATIC_2` |
| **Throughput (`http_reqs`)** | `16,857` reqs (`137.36 req/s`) | `11,437` reqs (`84.72 req/s`) | `HPA_CPU_70` delivered **+62.1% higher throughput** |
| **Latency `p95` (`http_req_duration`)** | `606.05 ms` (`med 50.81 ms`) | `281.23 ms` (`med 49.24 ms`) | Both had ~55–60s max outliers during peak saturation |
| **HTTP Failure Rate (`http_req_failed`)** | `6.97%` (`1,175 / 16,857`) | `5.67%` (`649 / 11,437`) | Application check pass rate: `99.86%` (Run A) vs `99.69%` (Run C) |

---

## 6. Teammate Handoff Guide: Completing Run B (`KEDA_RPS`)

### 6.1 Current State of Prometheus & KEDA on the EC2 Node

* `helm`, `monitoring` namespace (`prom-prometheus-server`), and `keda` namespace (`keda-operator`, `keda-operator-metrics-apiserver`) are already installed on the active `sched-exp` cluster.
* The FastAPI `api` container already exposes `http_requests_total` at `http://<pod-ip>:8000/metrics`.

### 6.2 Exact Steps to Finish `run_B.sh`

1. **Add an explicit `scheduling-api` scrape job to `prom-prometheus-server`:**

   ```bash
   cat <<'EOF' > /tmp/prom-values.yaml
   extraScrapeConfigs: |
     - job_name: 'scheduling-api'
       scrape_interval: 5s
       kubernetes_sd_configs:
         - role: pod
           namespaces:
             names:
               - scheduling
       relabel_configs:
         - source_labels: [__meta_kubernetes_pod_label_app]
           action: keep
           regex: api
         - source_labels: [__meta_kubernetes_pod_ip]
           target_label: __address__
           replacement: $1:8000
         - source_labels: [__meta_kubernetes_namespace]
           target_label: namespace
         - source_labels: [__meta_kubernetes_pod_name]
           target_label: pod
   EOF

   helm upgrade prom prometheus-community/prometheus \
     --namespace monitoring \
     --reuse-values \
     -f /tmp/prom-values.yaml \
     --wait --timeout=180s
   ```

2. **Verify Prometheus is ingesting `http_requests_total`:**

   ```bash
   kubectl -n monitoring run prom-check --rm -i --restart=Never --image=curlimages/curl:8.10.1 -- \
     curl -sG "http://prom-prometheus-server.monitoring.svc.cluster.local:80/api/v1/query" \
     --data-urlencode 'query=sum(http_requests_total{namespace="scheduling"})'
   echo ""
   ```

   Confirm `"result"` is non-empty before proceeding.

3. **Configure `run_B.sh` with the verified Prometheus endpoint and query:**
   * Set `PROMETHEUS_SERVER_ADDRESS="http://prom-prometheus-server.monitoring.svc.cluster.local:80"`.
   * Use the KEDA `ScaledObject` trigger query:

     ```promql
     sum(rate(http_requests_total{namespace="scheduling"}[15s]))
     ```

   * Set `MAX_REPLICAS=5` (or `6`) if staying on `m8i.large` so KEDA target replicas match schedulable node CPU capacity.
   * Keep the exact same `k6` 105-second profile (`25s @ 10 VUs -> 60s @ 200 VUs -> 20s @ 10 VUs`), `seed.py --reset --seed 42` reset step, `time-series.csv` schema, and `jq` summary extraction used in `run_A.sh` and `run_C.sh`.

4. **Run formal repetitions across all three policies and summarize:**

   ```bash
   for i in 1 2 3; do
     ./run_A.sh "runA_${i}"
     ./run_B.sh   "runB_${i}"
     ./run_C.sh   "runC_${i}"
   done

   ./summarize.sh
   ```

   *(Tip: Back up or archive `results/time-series.csv` before running the formal 3x3 batch so `runA_check` and `runC_check` are not mixed into `summary_by_policy.csv`.)*
