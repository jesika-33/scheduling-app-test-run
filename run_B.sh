#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RENDER_DIR="${REPO_ROOT}/.rendered-k8s"
RESULTS_DIR="${REPO_ROOT}/results"
mkdir -p "${RESULTS_DIR}"

RUN_ID="${1:-runB_$(date +%Y%m%d_%H%M%S)}"
RUN_DIR="${RESULTS_DIR}/${RUN_ID}"
mkdir -p "${RUN_DIR}"

TS_CSV="${RESULTS_DIR}/time-series.csv"
if [ ! -f "${TS_CSV}" ]; then
  echo "timestamp_utc,run_id,policy,elapsed_s,phase,desired_replicas,ready_replicas,hpa_current_cpu_pct,total_cpu_millicores,avg_cpu_millicores,k6_vus,http_reqs_rate,http_req_duration_p95_ms,http_req_failed_rate" >"${TS_CSV}"
fi

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
MAX_USER_ID="${MAX_USER_ID:-50}"
TARGET_RPS_PER_POD="${TARGET_RPS_PER_POD:-40}"
MIN_REPLICAS="${MIN_REPLICAS:-2}"
MAX_REPLICAS="${MAX_REPLICAS:-10}"
# Service created by `helm install prom prometheus-community/prometheus -n monitoring` (see setup_prometheus.sh).
PROMETHEUS_SERVER_ADDRESS="${PROMETHEUS_SERVER_ADDRESS:-http://prom-prometheus-server.monitoring.svc.cluster.local:80}"
# Must match the job_name added by setup_prometheus.sh. Filtering on it also prevents double counting if
# Prometheus' built-in annotation job (kubernetes-pods) scrapes the same pods.
PROM_JOB="${PROM_JOB:-scheduling-api}"
PROM_QUERY="sum(rate(http_requests_total{namespace=\"scheduling\",job=\"${PROM_JOB}\"}[15s]))"
POLICY_NAME="KEDA_RPS_${TARGET_RPS_PER_POD}"

# Ask Prometheus a question through the Kubernetes API server (no extra pod needed).
prom_query() {
  kubectl get --raw "/api/v1/namespaces/monitoring/services/prom-prometheus-server:80/proxy/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')"
}

# Reseed before each run so booking conflicts/state do not drift across repetitions
API_POD="$(kubectl -n scheduling get pod -l app=api -o jsonpath='{.items[0].metadata.name}')"
kubectl -n scheduling exec "${API_POD}" -- python seed.py --reset --users "${MAX_USER_ID}" --events-per-user 40 --seed 42 >/dev/null

# ---- Preflight: fail loudly. A run that silently proceeds without KEDA would be a STATIC run labelled KEDA_RPS.
if ! kubectl api-resources --api-group=keda.sh 2>/dev/null | grep -q "scaledobjects"; then
  echo "[run_B] ERROR: KEDA is not installed (no keda.sh ScaledObject CRD). Install KEDA first." >&2
  exit 1
fi
# Is Prometheus scraping the API pods? (`up` exists as soon as a target is scraped, even before any
# traffic, unlike http_requests_total which only appears after a pod's first request.)
UP_COUNT="$(prom_query "count(up{job=\"${PROM_JOB}\",namespace=\"scheduling\"} == 1)" 2>/dev/null \
  | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null || echo 0)"
if [ "${UP_COUNT}" = "0" ]; then
  echo "[run_B] ERROR: Prometheus is not scraping any API pod (job=\"${PROM_JOB}\"). Run ./setup_prometheus.sh, then check Status > Targets." >&2
  exit 1
fi
echo "[run_B] Prometheus is scraping ${UP_COUNT} API pod(s)."

# Ensure pure request-rate scaling (remove the CPU HPA; its name is api-cpu in 50-hpa-cpu.yaml)
kubectl delete hpa -n scheduling api-cpu --ignore-not-found=true >/dev/null 2>&1 || true

cat <<EOF >"${RUN_DIR}/scaledobject-rps.yaml"
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata:
  name: api-rps
  namespace: scheduling
spec:
  scaleTargetRef:
    name: api
  minReplicaCount: ${MIN_REPLICAS}
  maxReplicaCount: ${MAX_REPLICAS}
  pollingInterval: 5
  cooldownPeriod: 30
  triggers:
    - type: prometheus
      metadata:
        serverAddress: ${PROMETHEUS_SERVER_ADDRESS}
        threshold: "${TARGET_RPS_PER_POD}"
        query: |
          ${PROM_QUERY}
EOF
kubectl apply -f "${RUN_DIR}/scaledobject-rps.yaml"
# KEDA must have created its HPA and be able to read the metric BEFORE the load starts.
kubectl -n scheduling wait --for=condition=Ready scaledobject/api-rps --timeout=60s

kubectl -n scheduling scale deployment/api --replicas="${MIN_REPLICAS}"
kubectl -n scheduling wait --for=condition=ready pod -l app=api --timeout=120s

# Same 105s workload profile as run_A.sh and run_C.sh: 25s @ 10 VUs -> 60s @ 200 VUs -> 20s @ 10 VUs
cat <<EOF >"${RUN_DIR}/spike.js"
import http from 'k6/http';
import { check, sleep } from 'k6';

export const options = {
  scenarios: {
    burst_test: {
      executor: 'ramping-vus',
      startVUs: 10,
      stages: [
        { duration: '25s', target: 10 },
        { duration: '60s', target: 200 },
        { duration: '20s', target: 10 },
      ],
      gracefulRampDown: '5s',
    },
  },
  thresholds: {},
};

const BASE_URL = '${BASE_URL}';
const MAX_USER = Number('${MAX_USER_ID}');

function randInt(min, max) {
  return Math.floor(Math.random() * (max - min + 1)) + min;
}

export default function () {
  const userId = randInt(1, MAX_USER);
  const resAvail = http.get(\`\${BASE_URL}/api/availability?user_id=\${userId}&slot_minutes=60\`);
  check(resAvail, { 'availability 200': (r) => r.status === 200 });

  if (Math.random() < 0.2) {
    const guestId = randInt(1, MAX_USER);
    const hostId = guestId === userId ? (userId === MAX_USER ? 1 : userId + 1) : userId;
    const offsetHours = randInt(24, 240);
    const startDt = new Date(Date.now() + offsetHours * 3600 * 1000);
    startDt.setUTCMinutes(0, 0, 0);
    const endDt = new Date(startDt.getTime() + 60 * 60 * 1000);

    const payload = JSON.stringify({
      host_id: hostId,
      guest_id: guestId,
      start_time: startDt.toISOString(),
      end_time: endDt.toISOString(),
    });
    const resBook = http.post(\`\${BASE_URL}/api/bookings\`, payload, {
      headers: { 'Content-Type': 'application/json' },
    });
    check(resBook, { 'booking 201 or 409': (r) => r.status === 201 || r.status === 409 });
  }

  sleep(0.1);
}
EOF

K6_SUMMARY_JSON="${RUN_DIR}/k6-summary.json"
k6 run --summary-export="${K6_SUMMARY_JSON}" "${RUN_DIR}/spike.js" >"${RUN_DIR}/k6.log" 2>&1 &
K6_PID=$!

START_EPOCH="$(date +%s)"
while kill -0 "${K6_PID}" 2>/dev/null; do
  NOW_EPOCH="$(date +%s)"
  ELAPSED=$((NOW_EPOCH - START_EPOCH))
  TS_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  if [ "${ELAPSED}" -lt 25 ]; then
    PHASE="warmup_10vu"
  elif [ "${ELAPSED}" -lt 85 ]; then
    PHASE="spike_200vu"
  else
    PHASE="cooldown_10vu"
  fi

  DESIRED="$(kubectl -n scheduling get deployment api -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
  READY="$(kubectl -n scheduling get deployment api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
  READY="${READY:-0}"

  TOTAL_MC=0
  POD_COUNT=0
  while IFS= read -r line; do
    CPU_RAW="$(echo "$line" | awk '{print $2}')"
    if [[ "$CPU_RAW" =~ ^[0-9]+m$ ]]; then
      MC="${CPU_RAW%m}"
      TOTAL_MC=$((TOTAL_MC + MC))
      POD_COUNT=$((POD_COUNT + 1))
    fi
  done < <(kubectl -n scheduling top pods -l app=api --no-headers 2>/dev/null || true)

  if [ "${POD_COUNT}" -gt 0 ]; then
    AVG_MC=$((TOTAL_MC / POD_COUNT))
  else
    AVG_MC=0
  fi

  echo "${TS_UTC},${RUN_ID},${POLICY_NAME},${ELAPSED},${PHASE},${DESIRED},${READY},,${TOTAL_MC},${AVG_MC},,,,,," >>"${TS_CSV}"
  sleep 2
done

wait "${K6_PID}" || true

RPS_RATE="$(jq -r '.metrics.http_reqs.rate // 0' "${K6_SUMMARY_JSON}")"
P95_MS="$(jq -r '.metrics.http_req_duration["p(95)"] // 0' "${K6_SUMMARY_JSON}")"
FAIL_RATE="$(jq -r '.metrics.http_req_failed.value // 0' "${K6_SUMMARY_JSON}")"
END_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
FINAL_DESIRED="$(kubectl -n scheduling get deployment api -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
FINAL_READY="$(kubectl -n scheduling get deployment api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
FINAL_READY="${FINAL_READY:-0}"

echo "${END_UTC},${RUN_ID},${POLICY_NAME},105,run_summary,${FINAL_DESIRED},${FINAL_READY},,,,0,${RPS_RATE},${P95_MS},${FAIL_RATE}" >>"${TS_CSV}"

echo "[run_B] Finished ${RUN_ID}. Data written to ${TS_CSV} and ${RUN_DIR}"
