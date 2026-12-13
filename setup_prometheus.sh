#!/usr/bin/env bash
# One-time (idempotent) setup for Run B: make Prometheus scrape the API pods as job "scheduling-api".
# Run after Prometheus (release "prom", namespace "monitoring") and KEDA are installed.
set -euo pipefail

if ! command -v helm >/dev/null 2>&1; then
  echo "[setup_prometheus] helm not found, installing..."
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
fi

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update

helm upgrade --install prom prometheus-community/prometheus \
  --namespace monitoring --create-namespace \
  --wait --timeout=300s

helm repo add kedacore https://kedacore.github.io/charts
helm repo update
helm upgrade --install keda kedacore/keda --namespace keda --create-namespace --wait --timeout=300s
kubectl wait --for=condition=Established crd/scaledobjects.keda.sh --timeout=60s

VALUES="$(mktemp)"
cat >"${VALUES}" <<'YAML'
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
YAML

helm upgrade prom prometheus-community/prometheus \
  --namespace monitoring --reuse-values -f "${VALUES}" --wait --timeout=180s
rm -f "${VALUES}"

echo "[setup_prometheus] Waiting for the first scrape..."
for _ in $(seq 1 30); do
  UP="$(kubectl get --raw '/api/v1/namespaces/monitoring/services/prom-prometheus-server:80/proxy/api/v1/query?query=count(up%7Bjob%3D%22scheduling-api%22%7D%3D%3D1)' \
        | jq -r '.data.result[0].value[1] // "0"')"
  [ "${UP}" != "0" ] && break
  sleep 5
done
echo "[setup_prometheus] API pods being scraped: ${UP}"
[ "${UP}" != "0" ] || { echo "[setup_prometheus] ERROR: no targets up. In Prometheus: Status > Targets." >&2; exit 1; }
