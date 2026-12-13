# Changes since `progress.zip` (handover for Run B)

## Files changed or added

| File | Status | What changed |
| --- | --- | --- |
| `run_B.sh` | **replaced** | See "run_B.sh fixes" below |
| `setup_prometheus.sh` | **new** | One-time setup for Run B: installs metrics-server (if missing), Prometheus with a `scheduling-api` scrape job, and KEDA. Needs `helm`, `kubectl`, `jq`. Safe to re-run. |
| `setup.sh` | *not changed* | Fix for a race (see "Known issues") |
| `run_A.sh`, `run_C.sh`, `summarize.sh`, k8s manifests, app code | *not changed* | |

## run_B.sh fixes

1. Prometheus address: was `prometheus-operated…:9090` (does not exist with the Helm chart); now `prom-prometheus-server.monitoring.svc.cluster.local:80`.
2. Query label: was `job="api"`; the scrape job is `scheduling-api`, so KEDA would have read nothing. Query now `sum(rate(http_requests_total{namespace="scheduling",job="scheduling-api"}[15s]))`.
3. No silent static run: if KEDA is missing, the script now exits with an error. Before, it only warned and ran with no autoscaler, recording a static run as `KEDA_RPS_40`.
4. Preflight: checks Prometheus is scraping the API pods and waits for the ScaledObject to be Ready before k6 starts.
5. Clear error if there is no Running API pod (before: a jsonpath error).
6. Removed the deprecated `metricName` from the ScaledObject.

## How to run (fresh machine)

`install.sh` -> `setup.sh` -> `setup_prometheus.sh` -> `./run_B.sh runB_check`.

## First test result (`runB_check`, on a laptop under WSL, pilot only)

The pipeline works end to end: KEDA scaled 2 -> 3 -> 6 -> 7, the CSV and the k6 summary are consistent (159.6 req/s, p95 427 ms, 7.7% "failed").

## Known issues to fix before the formal batch

1. **Threshold 40 req/s/pod is too low.** The 10-VU warmup already sends about 108 req/s, so KEDA scaled up at t=14 s, before the spike. `summarize.sh` would then report a time-to-scale of about 1 s (an artifact), and B starts the spike with 3 pods while A and C start with 2. Raise the threshold above the warmup load per pod (about 54) and calibrate it, or lower the warmup load for all three policies.
2. **Max replicas must match Run A.** `50-hpa-cpu.yaml` has `maxReplicas: 10` and `run_B.sh` defaults to 10. The 2-vCPU EC2 node only fits about 5 Ready pods. If you cap B, cap A at the same number.
3. **"Failure rate" counts HTTP 409 (booking conflict) as failed.** Real unexpected errors were 21 of 18,522 (about 0.11%). It inflates A, B and C equally; use check failures in the report.
4. **One pod stayed not ready** (ready 7 -> 6 and never recovered, desired stayed 7) and some requests took about 54 s. Check `kubectl get pods -n scheduling` for restarts.
5. **KEDA scales on served req/s**, which drops when the pods saturate, so B may under-scale (the k6 load is closed-loop).
6. Run the formal batch on the **EC2 machine**, not the laptop; back up `results/time-series.csv` first so check runs are not mixed into `summary_by_policy.csv`.

